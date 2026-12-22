use relativityd::{
    acp::codec::RpcId,
    config::{CommonArgs, DaemonConfig},
    harness::{HarnessRegistry, HarnessSpec},
    mux::Hub,
    store::SqliteStore,
};
use serde_json::{json, Value};
use std::{fs, path::Path, sync::Arc, time::Duration};
use tokio::time::timeout;

const AGENT: &str = r#"
import sys,json,os
opened=set()
def send(**msg):
 print(json.dumps(dict(jsonrpc="2.0",**msg)),flush=True)
def update(text):
 send(method="session/update",params=dict(sessionId="external",update=dict(sessionUpdate="agent_message_chunk",messageId=text,content=dict(type="text",text=text))))
for line in sys.stdin:
 msg=json.loads(line)
 m=msg.get("method")
 p=msg.get("params",{})
 mid=msg.get("id")
 result={}
 if m in ("session/new","session/fork"):
  assert p["configOptions"]==[dict(configId="mode",value="default")]
 if m=="initialize":
  caps=p["clientCapabilities"]
  result={"_meta":{"sessionRead":{"supported":True}},"agentCapabilities":{"loadSession":True}}
 elif m=="session/list":
  assert "form" in caps["elicitation"] and "cursors" in caps["session"]
  if not p.get("cursor"):
   result=dict(sessions=[dict(sessionId="outside",cwd="/")],nextCursor="second")
  else:
   assert p["cursor"]=="second"
   result=dict(sessions=[dict(sessionId="external",cwd=sys.argv[1],title="Terminal")])
 elif m=="_session/read":
  if p["sessionId"] in opened:
   send(id=mid,error=dict(code=-32600,message="The session is open or changing on this connection.",data=dict(reason="session_already_open",sessionId=p["sessionId"])))
   continue
  if p["sessionId"]=="owned":
   send(id=mid,error=dict(code=-32002,message="Resource not found",data={"sessionId":"owned"}))
   continue
  marker=p["replayFrom"].get("cursorId")
  if marker=="b":
   update("discard")
   send(id=mid,error=dict(code=-32602,message="invalid",data={"reason":"invalid_cursor"}))
   continue
  if marker=="a":
   update("second")
   result=dict(cursorId="b")
  else:
   update("first")
   result=dict(cursorId="a")
 elif m in ("session/resume","session/load","session/close"):
  assert p["sessionId"]!="external"
  if m=="session/close": opened.discard(p["sessionId"])
  else: opened.add(p["sessionId"])
  result=dict(sessionId=p["sessionId"])
 elif m=="session/fork":
  assert p["cwd"]==sys.argv[1] and p["mcpServers"]==[]
  opened.add("branch")
  result=dict(sessionId="branch")
 elif m=="session/new":
  opened.add("owned")
  result=dict(sessionId="owned",configOptions=[dict(id="model",name="Model",type="select",currentValue="sonnet",options=[dict(name="Sonnet",value="sonnet")]),dict(id="toggle",type="boolean",currentValue=True)])
 elif m=="session/prompt":
  prompt=mid
  if p["prompt"][0].get("text")=="ask":
   send(id="form",method="elicitation/create",params=dict(mode="form",sessionId="owned",message="Pick",requestedSchema=dict(type="object",required=["a"],properties=dict(a=dict(type="array",items=dict(anyOf=[dict(const="A"),dict(const="B")]))))))
   continue
  if p["prompt"][0].get("text")=="wait":
   send(method="session/update",params=dict(sessionId="owned",update=dict(sessionUpdate="agent_message_chunk",content=dict(type="text",text="ready"))))
   continue
  result=dict(stopReason="end_turn")
 elif mid=="form":
  assert msg["result"]==dict(action="accept",content={"a":["A","B"]})
  send(id=prompt,result=dict(stopReason="end_turn"))
  continue
 elif m=="session/cancel":
  assert "id" not in msg
  send(id=prompt,result=dict(stopReason="cancelled"))
  continue
 elif m=="session/set_config_option":
  send(method="session/update",params=dict(sessionId="owned",update=dict(sessionUpdate="current_mode_update",currentModeId="plan")))
  result=dict(configOptions=[dict(id=p["configId"],type="select",currentValue=p["value"],name="Model",options=[])])
 else:
  raise Exception(msg)
 send(id=mid,result=result)
"#;

fn server(path: &Path) -> Arc<Hub> {
    let script = path.join("agent.py");
    fs::write(&script, AGENT).unwrap();
    let mut cfg = DaemonConfig::from_args(CommonArgs {
        host: Some("127.0.0.1".into()),
        port: Some(0),
        config_dir: Some(path.join("config")),
        data_dir: Some(path.join("data")),
        token: Some("test-only-claude".into()),
        rotate_token: false,
    })
    .unwrap();
    cfg.workspace_roots = vec![path.into()];
    let store = SqliteStore::open(&cfg.db_path).unwrap();
    let spec = HarnessSpec::simple(
        "claude",
        "Claude Code",
        "python3",
        vec![script.display().to_string(), path.display().to_string()],
        true,
        None,
    );
    Hub::start(cfg, HarnessRegistry::with_custom(vec![spec]), store)
}
async fn call(hub: &Hub, method: &str, params: Value) -> Value {
    let response = timeout(
        Duration::from_secs(6),
        hub.handle_client_request("test", RpcId::Int(1), method, params),
    )
    .await
    .unwrap();
    assert!(response.error.is_none(), "{method}: {:?}", response.error);
    response.result.unwrap()
}
#[tokio::test]
async fn external_is_read_only_and_replays_transactionally() {
    let dir = tempfile::tempdir().unwrap();
    let hub = server(&dir.path().canonicalize().unwrap());
    let list = call(&hub, "x-relativity/sessions.list", json!({})).await;
    assert_eq!(list["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(list["sessions"][0]["readOnly"], true);
    let session = json!({"sessionId":"external"});
    for method in [
        "session/prompt",
        "session/resume",
        "session/set_mode",
        "session/cancel",
        "session/set_config_option",
    ] {
        let res = hub
            .handle_client_request("test", RpcId::Int(2), method, session.clone())
            .await;
        assert!(res.error.unwrap().message.contains("read-only"), "{method}");
    }
    for count in [1, 2, 1] {
        call(&hub, "x-relativity/session.refresh", session.clone()).await;
        let page = call(&hub, "x-relativity/session.history", session.clone()).await;
        assert_eq!(page["messages"].as_array().unwrap().len(), count, "{page}");
        assert_eq!(page["messages"][0]["text"], "first");
        assert_eq!(page["hasMore"], false);
    }
    assert_eq!(
        call(&hub, "session/fork", session).await["sessionId"],
        "branch"
    );
    assert_eq!(
        call(
            &hub,
            "session/prompt",
            json!({"sessionId":"branch","prompt":[{"type":"text","text":"hello"}]})
        )
        .await["stopReason"],
        "end_turn"
    );
}

#[tokio::test]
async fn new_chat_can_refresh_while_open_in_the_default_directory() {
    let dir = tempfile::tempdir().unwrap();
    let hub = server(&dir.path().canonicalize().unwrap());
    let _events = hub.register_client("test".into()).await;
    let new = call(
        &hub,
        "session/new",
        json!({"mcpServers":[],"_meta":{"sessionKind":"chat","harnessId":"claude"}}),
    )
    .await;
    let id = &new["sessionId"];
    let sub = call(
        &hub,
        "x-relativity/session.subscribe",
        json!({"sessionId":id,"paged":true,"cacheFirst":true,"afterSeq":0}),
    )
    .await;
    assert_eq!(sub["canRefresh"], true);
    let session = json!({"sessionId":id});
    let refresh = || call(&hub, "x-relativity/session.refresh", session.clone());
    assert_eq!(refresh().await["refreshed"], true);
    call(&hub, "session/close", session.clone()).await;
    call(&hub, "session/resume", session.clone()).await;
    assert_eq!(refresh().await["refreshed"], true);
}

#[tokio::test]
async fn resumed_conversation_returns_to_the_sidebar() {
    let dir = tempfile::tempdir().unwrap();
    let hub = server(&dir.path().canonicalize().unwrap());
    let new = call(
        &hub,
        "session/new",
        json!({"_meta":{"harnessId":"claude"},"cwd":dir.path()}),
    )
    .await;
    let session = json!({"sessionId":new["sessionId"]});
    for (method, visible) in [("session/close", false), ("session/resume", true)] {
        call(&hub, method, session.clone()).await;
        let list = call(&hub, "x-relativity/sessions.list", json!({})).await;
        let present = list["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|item| item["sessionId"] == session["sessionId"]);
        assert_eq!(present, visible, "{method}");
    }
}

#[tokio::test]
async fn owned_handles_forms_config_cancel_and_attachments() {
    let dir = tempfile::tempdir().unwrap();
    let hub = server(&dir.path().canonicalize().unwrap());
    let mut events = hub.register_client("test".into()).await;
    let new = call(
        &hub,
        "session/new",
        json!({"_meta":{"harnessId":"claude"},"cwd":dir.path()}),
    )
    .await;
    assert_eq!(new["configOptions"].as_array().unwrap().len(), 1);
    call(
        &hub,
        "x-relativity/session.refresh",
        json!({"sessionId":"owned"}),
    )
    .await;
    let cfg = call(
        &hub,
        "session/set_config_option",
        json!({"sessionId":"owned","configId":"model","value":"opus"}),
    )
    .await;
    assert_eq!(cfg["configOptions"][0]["currentValue"], "opus");
    let zip=hub.handle_client_request("test",RpcId::Int(5),"session/prompt",json!({"sessionId":"owned","prompt":[{"type":"resource","resource":{"mimeType":"application/zip","blob":"YWJj"}}]})).await;
    assert_eq!(zip.error.unwrap().code, -32602);
    for text in ["ask", "wait"] {
        let prompt = call(
            &hub,
            "session/prompt",
            json!({"sessionId":"owned","prompt":[{"type":"text","text":text}]}),
        );
        let interact = async {
            loop {
                let frame: Value = serde_json::from_str(&events.recv().await.unwrap()).unwrap();
                if text == "ask" && frame["method"] == "x-relativity/permission.requested" {
                    let id = &frame["params"]["approvalId"];
                    let mut answer =
                        json!({"approvalId":id,"optionId":"accept","answers":{"a":["X"]}});
                    assert!(hub
                        .handle_client_request(
                            "test",
                            RpcId::Int(2),
                            "x-relativity/permission.respond",
                            answer.clone()
                        )
                        .await
                        .error
                        .is_some());
                    answer["answers"]["a"] = json!(["A", "B"]);
                    for applied in [true, false] {
                        assert_eq!(
                            call(&hub, "x-relativity/permission.respond", answer.clone()).await
                                ["applied"],
                            applied
                        );
                    }
                    break;
                }
                if text == "wait" && frame["params"]["session"]["runState"] == "running" {
                    call(&hub, "session/cancel", json!({"sessionId":"owned"})).await;
                    break;
                }
            }
        };
        let (result, ()) = timeout(Duration::from_secs(8), async {
            tokio::join!(prompt, interact)
        })
        .await
        .unwrap();
        assert_eq!(
            result["stopReason"],
            if text == "ask" {
                "end_turn"
            } else {
                "cancelled"
            }
        );
    }
}
