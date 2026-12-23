use futures_util::{SinkExt, StreamExt};
use relativityd::{
    acp::codec::RpcId,
    config::{CommonArgs, DaemonConfig},
    harness::{HarnessRegistry, HarnessSpec},
    mux::Hub,
    store::SqliteStore,
};
use serde_json::{json, Value};
use std::{path::Path, sync::Arc, time::Duration};
use tokio::{
    net::{UnixListener, UnixStream},
    time::timeout,
};
use tokio_tungstenite::{accept_async, tungstenite::Message, WebSocketStream};

fn hub(dir: &Path, socket: &Path) -> Arc<Hub> {
    let config = DaemonConfig::from_args(CommonArgs {
        host: Some("127.0.0.1".into()),
        port: Some(0),
        config_dir: Some(dir.join("cfg")),
        data_dir: Some(dir.join("data")),
        token: Some("local-test".into()),
        rotate_token: false,
    })
    .unwrap();
    let mut spec = HarnessSpec::simple("codex", "Codex", "must-not-execute", vec![], true, None);
    spec.env
        .insert("CODEX_HOME".into(), socket.display().to_string());
    let store = SqliteStore::open(&config.db_path).unwrap();
    Hub::start(config, HarnessRegistry::with_custom(vec![spec]), store)
}
async fn call(h: &Hub, m: &str, p: Value) -> Value {
    let r = timeout(
        Duration::from_secs(15),
        h.handle_client_request("apple", RpcId::Int(1), m, p),
    )
    .await
    .unwrap();
    assert!(r.error.is_none(), "{m}: {:?}", r.error);
    r.result.unwrap()
}
type Socket = WebSocketStream<UnixStream>;
async fn receive(ws: &mut Socket) -> Value {
    let data = ws.next().await.unwrap().unwrap();
    serde_json::from_slice(&data.into_data()).unwrap()
}
async fn send(ws: &mut Socket, msg: Value) {
    ws.send(Message::Text(msg.to_string().into()))
        .await
        .unwrap();
}
async fn next_event(rx: &mut tokio::sync::mpsc::Receiver<String>, key: &str) -> Value {
    timeout(Duration::from_secs(3), async {
        loop {
            let msg = rx.recv().await.unwrap();
            if msg.contains(key) {
                return serde_json::from_str(&msg).unwrap();
            }
        }
    })
    .await
    .unwrap()
}
#[tokio::test]
async fn shared_thread_history_live_turn_approval_and_cancel() {
    const REPLY: &str = r#"<send_user_message_question_reply>
[{"questionItemId":"[\"request_user_input_async\",\"call_q\",0]","question":"Which?","answer":"B"}]
</send_user_message_question_reply>"#;
    let tmp = tempfile::tempdir().unwrap();
    let cwd = tmp.path().to_owned();
    std::fs::write(cwd.join("linux_fence.c"), b"int i;\r\n").unwrap();
    let control = tmp.path().join("app-server-control");
    std::fs::create_dir(&control).unwrap();
    let listener = UnixListener::bind(control.join("app-server-control.sock")).unwrap();
    let h = hub(tmp.path(), tmp.path());
    let mut rx = h.register_client("apple".into()).await;
    let server = tokio::spawn(async move {
        let mut ws = accept_async(listener.accept().await.unwrap().0)
            .await
            .unwrap();
        let thread = json!({"id":"shared","sessionId":"different","cwd":cwd,"name":"From CLI","projectId":"native","updatedAt":1760000000,"turns":[{"id":"old","status":"completed","items":[{"id":"u","type":"userMessage","content":[{"type":"text","text":"[source](linux_fence.c#L73)"},{"type":"image","url":"data:image/png;base64,YWJj"}]},{"id":"a","type":"agentMessage","text":"history"}]}]});
        loop {
            let q = receive(&mut ws).await;
            let id = &q["id"];
            let p = &q["params"];
            if id == "approval" {
                assert_eq!(q["result"]["decision"], "accept");
                continue;
            }
            let result = match q["method"].as_str().unwrap() {
                "initialize" => json!({"userAgent":"codex"}),
                "initialized" => continue,
                "model/list" => {
                    json!({"data":[{"id":"test","displayName":"Test","supportedReasoningEfforts":[{"reasoningEffort":"high"}]}]})
                }
                "project/list" => json!({"data":[{"id":"native","name":"Kernel"}]}),
                "thread/list" => json!({"data":[],"nextCursor":null}),
                "thread/loaded/list" => json!({"data":["shared"]}),
                "thread/read" => {
                    assert_eq!(p["threadId"], "shared");
                    json!({"thread":thread})
                }
                "thread/resume" => {
                    assert_eq!(p["threadId"], "shared");
                    assert!(p.get("cwd").is_none());
                    json!({"thread":thread,"model":"test","reasoningEffort":"high","turnsBackwardsCursor":"before"})
                }
                "thread/turns/list" => {
                    assert_eq!(p["itemsView"], "full");
                    assert_eq!(p["sortDirection"], "desc");
                    assert_eq!(p["cursor"], "before");
                    json!({"data":[{"id":"earlier","items":[{"type":"agentMessage","text":"earlier"}]}]})
                }
                "thread/settings/update" => {
                    assert_eq!(p, &json!({"threadId":"shared","effort":"high"}));
                    json!({})
                }
                "turn/settings/update" => {
                    assert_eq!(p, &json!({"threadId":"shared","turnId":"t","model":"test"}));
                    json!({"status":"applied"})
                }
                "thread/section/move" => {
                    assert_eq!(p, &json!({"threadId":"shared","sectionId":"reports"}));
                    json!({})
                }
                "turn/steer" => {
                    assert_eq!(p["expectedTurnId"], "t");
                    assert_eq!(p["input"][0]["text"], REPLY);
                    json!({})
                }
                "turn/start" => {
                    assert_eq!(p["threadId"], "shared");
                    assert_eq!(p["input"][0]["text"], "continue");
                    assert_eq!(
                        p["input"][1],
                        json!({"type":"image","url":"data:image/png;base64,YWJj"})
                    );
                    let link = p["input"][2]["text"].as_str().unwrap();
                    let file = link
                        .split("](<")
                        .nth(1)
                        .unwrap()
                        .split(">)")
                        .next()
                        .unwrap();
                    assert_eq!(std::fs::read(file).unwrap(), [0, 1, 255]);
                    assert!(file.ends_with("报告.pdf"));
                    assert_eq!(p["model"], "test");
                    assert_eq!(p["effort"], "high");
                    send(&mut ws, json!({"id":id,"result":{"turn":{"id":"t"}}})).await;
                    send(&mut ws,json!({"method":"turn/started","params":{"threadId":"shared","turn":{"id":"t"}}})).await;
                    send(&mut ws,json!({"method":"turn/completed","params":{"threadId":"shared","turn":{"id":"old"}}})).await;
                    send(&mut ws,json!({"method":"item/agentMessage/delta","params":{"threadId":"other","itemId":"a","delta":"foreign"}})).await;
                    send(&mut ws,json!({"method":"item/agentMessage/delta","params":{"threadId":"shared","itemId":"b","delta":"answer"}})).await;
                    send(&mut ws,json!({"method":"item/completed","params":{"threadId":"shared","item":{"type":"agentMessage","id":"b","text":"answer"}}})).await;
                    send(
                        &mut ws,
                        json!({"method":"item/completed","params":{"threadId":"shared","turnId":"t",
                            "item":{"type":"agentMessage","id":"call_q","text":"Which?\n- A\n- B",
                            "questions":[{"title":"Which?","options":["A","B"]}]}}}),
                    )
                    .await;
                    send(&mut ws,json!({"method":"item/started","params":{"threadId":"shared","turnId":"t","item":{"id":"tool","type":"commandExecution","status":"inProgress","command":"build"}}})).await;
                    for delta in ["第一行", "\nsecond line"] {
                        send(&mut ws,json!({"method":"item/commandExecution/outputDelta","params":{"threadId":"shared","turnId":"t","itemId":"tool","delta":delta}})).await;
                    }
                    send(&mut ws,json!({"id":"approval","method":"item/commandExecution/requestApproval","params":{"threadId":"shared","turnId":"t","itemId":"c","command":"pwd"}})).await;
                    continue;
                }
                "turn/interrupt" => {
                    assert_eq!(p["turnId"], "t");
                    send(&mut ws,json!({"method":"turn/completed","params":{"threadId":"shared","turn":{"id":"t","status":"interrupted"}}})).await;
                    send(&mut ws, json!({"id":id,"result":{}})).await;
                    break;
                }
                other => panic!("unexpected {other}"),
            };
            send(&mut ws, json!({"id":id,"result":result})).await;
        }
    });
    let list = call(&h, "x-relativity/sessions.list", json!({})).await;
    assert_eq!(list["sessions"][0]["sessionId"], "shared");
    assert_eq!(list["sessions"][0]["projectName"], "Kernel");
    call(
        &h,
        "x-relativity/session.subscribe",
        json!({"sessionId":"shared","afterSeq":88}),
    )
    .await;
    let history = next_event(&mut rx, "history_replace").await;
    assert!(!history.to_string().contains("YWJj"));
    let page = call(
        &h,
        "x-relativity/session.history",
        json!({"sessionId":"shared"}),
    )
    .await;
    let user = &page["messages"][1];
    assert_eq!(user["text"], "[source](linux_fence.c#L73)");
    let chunk = call(
        &h,
        "x-relativity/session.attachment",
        json!({"sessionId":"shared","id":user["id"],"path":user["images"][0],"offset":0}),
    )
    .await;
    assert_eq!(chunk["data"], "YWJj");
    let source = call(
        &h,
        "x-relativity/session.attachment",
        json!({"sessionId":"shared","id":user["id"],"path":"linux_fence.c","offset":0}),
    )
    .await;
    assert_eq!(source["data"], "aW50IGk7DQo=");
    assert_eq!(
        history["params"]["update"]["items"][0]["content"]["text"],
        "earlier"
    );
    assert_eq!(
        history["params"]["update"]["items"][2]["content"]["text"],
        "history"
    );
    call(
        &h,
        "session/set_config_option",
        json!({"sessionId":"shared","configId":"reasoning_effort","value":"high"}),
    )
    .await;
    let h2 = h.clone();
    let prompt = tokio::spawn(async move {
        call(
            &h2,
            "session/prompt",
            json!({"sessionId":"shared","prompt":[{"type":"text","text":"continue"},{"type":"image","mimeType":"image/png","data":"YWJj"},{"type":"resource","resource":{"uri":"file:///报告.pdf","mimeType":"application/pdf","blob":"AAH/"}}]}),
        )
        .await
    });
    let mut answers = 0;
    let approval = loop {
        let msg = timeout(Duration::from_secs(5), rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(!msg.contains("foreign"));
        if msg.contains("\"answer\"") {
            answers += 1;
        }
        if msg.contains("permission.requested") {
            break serde_json::from_str::<Value>(&msg).unwrap();
        }
    };
    assert_eq!(answers, 1);
    let page = call(
        &h,
        "x-relativity/session.history",
        json!({"sessionId":"shared"}),
    )
    .await;
    let tools: Vec<_> = page["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|row| row["itemId"] == "tool")
        .collect();
    assert_eq!(tools.len(), 1);
    assert_eq!(tools[0]["toolCall"]["title"], "build");
    assert_eq!(tools[0]["hasDetail"], true);
    assert!(tools[0]["toolCall"].get("rawOutput").is_none());
    let full = call(
        &h,
        "x-relativity/session.message",
        json!({"sessionId":"shared","id":tools[0]["id"]}),
    )
    .await;
    assert_eq!(full["toolCall"]["rawOutput"], "第一行\nsecond line");
    for (action, key) in [("setTurnModel", "test"), ("moveToSection", "reports")] {
        let params = json!({"sessionId":"shared","action":action,"key":key,"threadId":"foreign","turnId":"stale"});
        let response = call(&h, "x-relativity/codex.action", params).await;
        assert_eq!(response["rows"], json!([]));
    }
    let question = page["messages"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["itemId"] == "call_q")
        .unwrap();
    assert_eq!(question["questions"][0]["options"], json!(["A", "B"]));
    let rejected = h
        .handle_client_request(
            "apple",
            RpcId::Int(9),
            "x-relativity/permission.respond",
            json!({"approvalId":approval["params"]["approvalId"],"optionId":"invented"}),
        )
        .await;
    assert!(rejected.error.is_some());
    assert_eq!(h.arbiter.list_pending(Some("shared")).unwrap().len(), 1);
    call(
        &h,
        "x-relativity/permission.respond",
        json!({"approvalId":approval["params"]["approvalId"],"optionId":"accept"}),
    )
    .await;
    call(
        &h,
        "session/prompt",
        json!({"sessionId":"shared","prompt":[{"type":"text","text":REPLY}]}),
    )
    .await;
    call(&h, "session/cancel", json!({"sessionId":"shared"})).await;
    prompt.await.unwrap();
    server.await.unwrap();
}

// Two independent clients of the same managed socket, without a model request.
#[tokio::test]
#[ignore = "requires the user's running Codex App Server and CLI; creates a disposable thread"]
async fn live_shared_codex() {
    use std::process::Stdio;
    let tmp = tempfile::tempdir().unwrap();
    let home = std::env::var_os("CODEX_HOME")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| {
            std::path::PathBuf::from(std::env::var_os("HOME").unwrap()).join(".codex")
        });
    let h = hub(tmp.path(), &home);
    let mut rx = h.register_client("apple".into()).await;
    let mut proxy = tokio::process::Command::new("codex")
        .args(["app-server", "proxy"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let stream = tokio::io::join(proxy.stdout.take().unwrap(), proxy.stdin.take().unwrap());
    let (mut ws, _) = tokio_tungstenite::client_async("ws://localhost/", stream)
        .await
        .unwrap();
    async fn cli(
        ws: &mut WebSocketStream<
            tokio::io::Join<tokio::process::ChildStdout, tokio::process::ChildStdin>,
        >,
        method: &str,
        params: Value,
    ) -> Value {
        let id = uuid::Uuid::new_v4().to_string();
        ws.send(Message::Text(
            json!({"id":id,"method":method,"params":params})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
        loop {
            let frame = timeout(Duration::from_secs(12), ws.next())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            if !frame.is_text() {
                continue;
            }
            let mut msg: Value = serde_json::from_slice(&frame.into_data()).unwrap();
            if msg["id"] == id {
                assert!(msg.get("error").is_none(), "{method}: {}", msg["error"]);
                return msg["result"].take();
            }
        }
    }
    cli(&mut ws,"initialize",json!({"clientInfo":{"name":"relativity_test","version":"1"},"capabilities":{"experimentalApi":true}})).await;
    ws.send(Message::Text(
        json!({"method":"initialized"}).to_string().into(),
    ))
    .await
    .unwrap();
    let cwd = tmp.path().canonicalize().unwrap();
    let thread = cli(
        &mut ws,
        "thread/start",
        json!({"cwd":cwd,"sandbox":"read-only","approvalPolicy":"never"}),
    )
    .await;
    let id = thread["thread"]["id"].as_str().unwrap();
    eprintln!("Disposable Codex thread {id}");
    cli(
        &mut ws,
        "thread/shellCommand",
        json!({"threadId":id, "command":"printf relativity-local-fixture", "timeoutMs":3000}),
    )
    .await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    cli(
        &mut ws,
        "thread/name/set",
        json!({"threadId":id,"name":"Relativity local fixture"}),
    )
    .await;
    for attempt in 1..=10 {
        let result = call(
            &h,
            "session/list",
            json!({"cwd":cwd,"_meta":{"harnessId":"codex"}}),
        )
        .await;
        if result["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|s| s["sessionId"] == id)
        {
            break;
        }
        if attempt == 10 {
            let read = cli(
                &mut ws,
                "thread/read",
                json!({"threadId":id,"includeTurns":true}),
            )
            .await;
            let list = cli(&mut ws, "thread/list", json!({"cwd":cwd})).await;
            eprintln!(
                "Source: {} ephemeral: {} turns: {:?} direct count: {:?}",
                read["thread"]["source"],
                read["thread"]["ephemeral"],
                read["thread"]["turns"].as_array().map(Vec::len),
                list["data"].as_array().map(Vec::len)
            );
            panic!("missing CLI thread");
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    call(
        &h,
        "x-relativity/session.subscribe",
        json!({"sessionId":id}),
    )
    .await;
    let history = next_event(&mut rx, "history_replace").await;
    assert!(
        history.to_string().contains("relativity-local-fixture"),
        "missing CLI message"
    );
    let summary = h.store.get_session(id).unwrap().unwrap();
    assert!(summary.config_options.unwrap().as_array().unwrap().len() >= 2);
    call(
        &h,
        "x-relativity/session.rename",
        json!({"sessionId":id,"title":"Shared through Relativity"}),
    )
    .await;
    let read = cli(&mut ws, "thread/read", json!({"threadId":id})).await;
    assert_eq!(read["thread"]["name"], "Shared through Relativity");
    cli(
        &mut ws,
        "thread/name/set",
        json!({"threadId":id,"name":"Updated by CLI"}),
    )
    .await;
    next_event(&mut rx, "Updated by CLI").await;
    assert_eq!(
        h.store.get_session(id).unwrap().unwrap().title,
        "Updated by CLI"
    );
    call(&h, "session/close", json!({"sessionId":id})).await;
    cli(&mut ws, "thread/archive", json!({"threadId":id})).await;
    let created = call(&h, "session/new", json!({"cwd":cwd,"_meta":{"harnessId":"codex","workspaceId":"fixture","sessionKind":"workspace"}})).await;
    let new_id = created["sessionId"].as_str().unwrap();
    eprintln!("Disposable Relativity thread {new_id}");
    assert_eq!(created["sessionSummary"]["workspaceId"], "fixture");
    call(
        &h,
        "x-relativity/session.subscribe",
        json!({"sessionId":new_id}),
    )
    .await;
    let loaded = cli(&mut ws, "thread/loaded/list", json!({})).await;
    assert!(loaded["data"]
        .as_array()
        .unwrap()
        .iter()
        .any(|id| id == new_id));
    cli(
        &mut ws,
        "thread/shellCommand",
        json!({"threadId":new_id,"command":"printf peer-live-update","timeoutMs":3000}),
    )
    .await;
    let event = next_event(&mut rx, "peer-live-update").await;
    assert_eq!(event["params"]["sessionId"], new_id);
    next_event(&mut rx, r#""runState":"idle""#).await;
    let peer = cli(&mut ws, "thread/resume", json!({"threadId":new_id})).await;
    assert_eq!(peer["thread"]["id"], new_id);
    call(&h, "session/close", json!({"sessionId":new_id})).await;
    cli(&mut ws, "thread/archive", json!({"threadId":new_id})).await;
    proxy.kill().await.unwrap();
    if let Ok(expected) = std::env::var("RELATIVITY_EXPECT_THREAD") {
        let list = call(&h, "x-relativity/sessions.list", json!({})).await;
        assert!(list["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|s| s["sessionId"] == expected));
        eprintln!("Found expected existing session in Relativity");
    }
}

#[tokio::test]
async fn unavailable_server_never_spawns_an_acp_process() {
    let tmp = tempfile::tempdir().unwrap();
    let h = hub(tmp.path(), tmp.path());
    let response = h
        .handle_client_request(
            "apple",
            RpcId::Int(1),
            "session/new",
            json!({"cwd":tmp.path(),"_meta":{"harnessId":"codex"}}),
        )
        .await;
    assert!(response.error.unwrap().message.contains("Codex App Server"));
    assert!(h.store.list_sessions(false).unwrap().is_empty());
}

#[test]
fn codex_titles_follow_peer_renames_after_reconnect() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteStore::open(&dir.path().join("sessions.db")).unwrap();
    store
        .sync_discovered_session("thread", "codex", "/tmp", Some("Original"), None)
        .unwrap();
    store.rename_session("thread", "Local").unwrap();
    store.update_session_title("thread", "Live").unwrap();
    assert_eq!(store.get_session("thread").unwrap().unwrap().title, "Live");
    store
        .sync_discovered_session("thread", "codex", "/tmp", Some("Offline rename"), None)
        .unwrap();
    assert_eq!(
        store.get_session("thread").unwrap().unwrap().title,
        "Offline rename"
    );
}

#[tokio::test]
async fn paged_subscription_survives_a_slow_reader_and_trimmed_events() {
    let tmp = tempfile::tempdir().unwrap();
    let h = hub(tmp.path(), tmp.path());
    let mut rx = h.register_client("apple".into()).await;
    h.store
        .sync_discovered_session("s", "agy", "/tmp", None, None)
        .unwrap();
    let append = |update: Value| {
        h.store
            .append_event(
                "s",
                "session/update",
                &json!({"sessionId":"s","update":update}),
                600,
            )
            .unwrap()
            .0
    };
    for n in 1..=1646 {
        append(
            json!({"sessionUpdate":if n%2==0 {"agent_message_chunk"} else {"user_message_chunk"},"content":{"text":n.to_string()}}),
        );
    }
    append(json!({"sessionUpdate":"user_message_chunk","content":{"text":"where?"}}));
    append(json!({"sessionUpdate":"agent_thought_chunk","content":{"text":"thinking"}}));
    for _ in 0..15 {
        append(json!({"sessionUpdate":"agent_message_chunk","content":{"text":"答"}}));
    }
    append(json!({"sessionUpdate":"usage_update","used":123}));
    let sub = call(
        &h,
        "x-relativity/session.subscribe",
        json!({"sessionId":"s","paged":true}),
    )
    .await;
    assert!(rx.is_empty() && !rx.is_closed());
    let page = &sub["history"];
    assert_eq!(page["throughSeq"], 1664);
    assert_eq!(page["messages"].as_array().unwrap().len(), 30);
    assert_eq!(page["messages"][27]["text"], "where?");
    assert_eq!(page["messages"][29]["text"], "答".repeat(15));
    assert_eq!(page["usage"]["used"], 123);
    let mut cursor = page["olderCursor"].clone();
    let mut count = 30;
    while !cursor.is_null() {
        let older = call(
            &h,
            "x-relativity/session.history",
            json!({"sessionId":"s","before":cursor}),
        )
        .await;
        let batch = older["messages"].as_array().unwrap();
        assert!(!batch.is_empty() && batch.len() <= 30);
        assert!(batch.last().unwrap()["position"].as_i64() < cursor.as_i64());
        count += batch.len();
        cursor = older["olderCursor"].clone();
    }
    assert_eq!(count, 1649);
    for _ in 0..800 {
        let seq = append(json!({"sessionUpdate":"agent_message_chunk","content":{"text":"!"}}));
        h.broadcast_session_subscribers(
            "s",
            "session/update",
            json!({"sessionId":"s","_meta":{"relativitySeq":seq}}),
        )
        .await;
    }
    assert_eq!(rx.len(), 1);
    next_event(&mut rx, "historyChanged").await;
    let delta = call(
        &h,
        "x-relativity/session.history",
        json!({"sessionId":"s","afterSeq":1664}),
    )
    .await;
    assert_eq!(delta["throughSeq"], 2464);
    assert_eq!(delta["messages"][0]["id"], page["messages"][29]["id"]);
    assert_eq!(
        delta["messages"][0]["text"],
        "答".repeat(15) + &"!".repeat(800)
    );
    let tool = append(
        json!({"sessionUpdate":"tool_call","toolCallId":"x","title":"Edit","rawInput":{"file":"a"}}),
    );
    append(json!({"sessionUpdate":"agent_message_chunk","content":{"text":"done"}}));
    append(
        json!({"sessionUpdate":"tool_call_update","toolCallId":"x","status":"completed","rawOutput":"x".repeat(200000),"content":[{"type":"diff","newText":"new"}]}),
    );
    let summary = call(
        &h,
        "x-relativity/session.history",
        json!({"sessionId":"s","afterSeq":tool}),
    )
    .await;
    assert!(summary.to_string().len() < 4096);
    let item = &summary["messages"][0];
    assert_eq!(item["toolCall"]["status"], "completed");
    assert_eq!(item["hasDetail"], true);
    let full = call(
        &h,
        "x-relativity/session.message",
        json!({"sessionId":"s","id":item["id"]}),
    )
    .await;
    assert_eq!(full["toolCall"]["rawInput"]["file"], "a");
    assert_eq!(full["toolCall"]["diffText"], "new");
    assert_eq!(
        full["toolCall"]["rawOutput"].as_str().unwrap().len(),
        200000
    );
}

#[tokio::test]
async fn codex_paged_resume_defers_older_turns() {
    let tmp = tempfile::tempdir().unwrap();
    let control = tmp.path().join("app-server-control");
    std::fs::create_dir(&control).unwrap();
    let listener = UnixListener::bind(control.join("app-server-control.sock")).unwrap();
    let h = hub(tmp.path(), tmp.path());
    let _rx = h.register_client("apple".into()).await;
    h.store
        .sync_discovered_session("shared", "codex", "/tmp", None, None)
        .unwrap();
    let (allow, mut ready) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let mut ws = accept_async(listener.accept().await.unwrap().0)
            .await
            .unwrap();
        loop {
            let q = receive(&mut ws).await;
            let result = match q["method"].as_str().unwrap() {
                "initialize" => json!({"userAgent":"codex"}),
                "initialized" => continue,
                "model/list" => json!({"data":[]}),
                "thread/resume" => {
                    json!({"thread":{"id":"shared","turns":[{"items":[{"type":"agentMessage","text":"now"}]}]},"turnsBackwardsCursor":"before"})
                }
                "thread/turns/list" => {
                    ready.try_recv().unwrap();
                    assert_eq!(q["params"]["cursor"], "before");
                    send(&mut ws,json!({"id":q["id"],"result":{"data":[{"items":[{"type":"agentMessage","text":"then"},{"type":"fileChange","id":"edit","changes":[{"path":"a","diff":"@@".repeat(10000)}]}]}]}})).await;
                    break;
                }
                other => panic!("{other}"),
            };
            send(&mut ws, json!({"id":q["id"],"result":result})).await;
        }
    });
    let sub = call(
        &h,
        "x-relativity/session.subscribe",
        json!({"sessionId":"shared","paged":true}),
    )
    .await;
    assert_eq!(sub["history"]["messages"][0]["text"], "now");
    allow.send(()).unwrap();
    let older = call(
        &h,
        "x-relativity/session.history",
        json!({"sessionId":"shared","before":sub["history"]["olderCursor"]}),
    )
    .await;
    assert_eq!(older["messages"][0]["text"], "then");
    assert!(older["olderCursor"].is_null());
    assert!(older.to_string().len() < 4096);
    let item = &older["messages"][1];
    let full = call(
        &h,
        "x-relativity/session.message",
        json!({"sessionId":"shared","id":item["id"]}),
    )
    .await;
    assert!(full["toolCall"]["diffText"]
        .as_str()
        .unwrap()
        .contains("@@"));
    let forward = call(
        &h,
        "x-relativity/session.history",
        json!({"sessionId":"shared","after":item["position"]}),
    )
    .await;
    assert_eq!(forward["messages"][0]["text"], "now");
    server.await.unwrap();
}

#[tokio::test]
async fn migration_restart_and_long_history_survive_raw_event_retention() {
    let tmp = tempfile::tempdir().unwrap();
    let h = hub(tmp.path(), tmp.path());
    let path = h.config.db_path.clone();
    h.store
        .sync_discovered_session("long", "agy", "/tmp", None, None)
        .unwrap();
    for n in 1..=5010 {
        h.store.append_event("long","session/update",&json!({"update":{"sessionUpdate":if n%2==0{"user_message_chunk"}else{"agent_message_chunk"},"content":{"text":n.to_string()}}}),5000).unwrap();
    }
    let page = call(
        &h,
        "x-relativity/session.history",
        json!({"sessionId":"long","before":3}),
    )
    .await;
    assert_eq!(page["messages"][0]["text"], "1");
    let delta = call(
        &h,
        "x-relativity/session.history",
        json!({"sessionId":"long","afterSeq":1}),
    )
    .await;
    assert_eq!(delta["delta"], false);
    assert_eq!(delta["messages"].as_array().unwrap().len(), 30);
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch("DROP TABLE messages;DROP TABLE history_state;")
        .unwrap();
    for _ in 0..2 {
        let store = SqliteStore::open(&path).unwrap();
        assert_eq!(
            db.query_row("SELECT count(*) FROM messages", [], |row| row
                .get::<_, usize>(0))
                .unwrap(),
            5000
        );
        drop(store);
    }
    h.store.delete_session("long").unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM messages", [], |row| row
            .get::<_, usize>(0))
            .unwrap(),
        0
    );
}

#[tokio::test]
async fn long_text_has_a_bounded_preview_and_full_detail() {
    let tmp = tempfile::tempdir().unwrap();
    let h = hub(tmp.path(), tmp.path());
    let mut rx = h.register_client("reader".into()).await;
    let _apple = h.register_client("apple".into()).await;
    h.store
        .sync_discovered_session("reader", "agy", "/tmp", None, None)
        .unwrap();
    h.handle_client_request(
        "reader",
        RpcId::Int(2),
        "x-relativity/session.subscribe",
        json!({"sessionId":"reader","paged":true}),
    )
    .await
    .result
    .unwrap();
    h.store.append_event("reader","session/update",&json!({"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"x".repeat(80000)}}}),5).unwrap();
    h.broadcast_session_subscribers("reader", "session/update", json!({}))
        .await;
    let page = call(
        &h,
        "x-relativity/session.history",
        json!({"sessionId":"reader"}),
    )
    .await;
    assert!(page.to_string().len() < 4096);
    let full = call(
        &h,
        "x-relativity/session.message",
        json!({"sessionId":"reader","id":page["messages"][0]["id"]}),
    )
    .await;
    assert_eq!(full["text"].as_str().unwrap().len(), 80000);
    next_event(&mut rx, "historyChanged").await;
}

#[tokio::test]
async fn active_thread_reconciles_official_edits_rollbacks_and_stream_corrections() {
    let tmp = tempfile::tempdir().unwrap();
    let control = tmp.path().join("app-server-control");
    std::fs::create_dir(&control).unwrap();
    let listener = UnixListener::bind(control.join("app-server-control.sock")).unwrap();
    let h = hub(tmp.path(), tmp.path());
    let mut rx = h.register_client("apple".into()).await;
    h.store
        .sync_discovered_session("shared", "codex", "/tmp", None, None)
        .unwrap();
    let (go, run) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let mut ws = accept_async(listener.accept().await.unwrap().0)
            .await
            .unwrap();
        let mut version = 0;
        let mut run = Some(run);
        loop {
            let q = receive(&mut ws).await;
            let result = match q["method"].as_str().unwrap() {
                "initialize" => json!({"userAgent":"codex"}),
                "initialized" => continue,
                "model/list" => json!({"data":[]}),
                "thread/resume" => {
                    version += 1;
                    let mut items = vec![
                        json!({"type":"agentMessage","id":"a","text":if version==1{"old"}else{"edited"}}),
                    ];
                    if version == 1 {
                        items.push(json!({"id":"b","type":"agentMessage","text":"removed"}));
                    }
                    if version == 3 {
                        items.push(items[0].clone());
                    }
                    if version == 4 {
                        items.push(json!({"id":"bad","type":"agentMessage"}));
                    }
                    if version == 5 {
                        send(
                            &mut ws,
                            json!({"id":q["id"],"result":{"thread":{"id":"shared"}}}),
                        )
                        .await;
                        break;
                    }
                    json!({"thread":{"id":"shared","turns":[{"id":"turn1","items":items}]}})
                }
                other => panic!("{other}"),
            };
            send(&mut ws, json!({"id":q["id"],"result":result})).await;
            if version == 2 {
                run.take().unwrap().await.unwrap();
                send(&mut ws,json!({"method":"item/completed","params":{"threadId":"shared","turnId":"turn1","item":{"id":"a","type":"agentMessage","text":"final"}}})).await;
                for (key, text) in [("c", "wrong"), ("d", "other"), ("c", "!")] {
                    send(&mut ws,json!({"method":"item/agentMessage/delta","params":{"threadId":"shared","turnId":"turn2","itemId":key,"delta":text}})).await;
                }
                send(&mut ws,json!({"method":"item/completed","params":{"threadId":"shared","turnId":"turn2","item":{"id":"c","type":"agentMessage","text":"correct"}}})).await;
                send(&mut ws,json!({"method":"turn/completed","params":{"threadId":"shared","turn":{"id":"turn2"}}})).await;
            }
        }
    });
    let p = json!({"sessionId":"shared","paged":true});
    let first = call(&h, "x-relativity/session.subscribe", p.clone()).await;
    let old = &first["history"]["messages"][0];
    assert_eq!(old["itemId"], "a");
    assert_eq!(old["turnId"], "turn1");
    let second = call(&h, "x-relativity/session.subscribe", p.clone()).await;
    let items = &second["history"]["messages"];
    assert_eq!(items.as_array().unwrap().len(), 1);
    assert_eq!(items[0]["id"], old["id"]);
    assert_eq!(items[0]["text"], "edited");
    while rx.try_recv().is_ok() {}
    go.send(()).unwrap();
    next_event(&mut rx, "summaryChanged").await;
    let live = call(&h, "x-relativity/session.history", p.clone()).await;
    let messages = live["messages"].as_array().unwrap();
    assert_eq!(
        messages
            .iter()
            .map(|m| m["text"].as_str().unwrap())
            .collect::<Vec<_>>(),
        vec!["final", "correct", "other"]
    );
    assert_eq!(messages[1]["turnId"], "turn2");
    for _ in 0..3 {
        let failed = h
            .handle_client_request(
                "apple",
                RpcId::Int(5),
                "x-relativity/session.refresh",
                p.clone(),
            )
            .await;
        assert!(failed.error.is_some());
        let kept = call(&h, "x-relativity/session.history", p.clone()).await;
        assert_eq!(live["messages"], kept["messages"]);
    }
    timeout(Duration::from_secs(10), server)
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn paged_resume_reads_the_head_before_replacing_history() {
    let tmp = tempfile::tempdir().unwrap();
    let control = tmp.path().join("app-server-control");
    std::fs::create_dir(&control).unwrap();
    let listener = UnixListener::bind(control.join("app-server-control.sock")).unwrap();
    let h = hub(tmp.path(), tmp.path());
    let _rx = h.register_client("apple".into()).await;
    h.store
        .sync_discovered_session("shared", "codex", "/tmp", None, None)
        .unwrap();
    let server = tokio::spawn(async move {
        let mut ws = accept_async(listener.accept().await.unwrap().0)
            .await
            .unwrap();
        let mut loads = 0;
        loop {
            let q = receive(&mut ws).await;
            let p = &q["params"];
            let result = match q["method"].as_str().unwrap() {
                "initialize" => json!({}),
                "initialized" => continue,
                "model/list" => json!({"data":[]}),
                "thread/resume" => {
                    assert_eq!(p["excludeTurns"], true);
                    loads += 1;
                    json!({"thread":{"id":"shared","turns":[],"status":{"type":"active"}},"itemsBackwardsCursor":"head"})
                }
                "thread/turns/list" => {
                    assert_eq!(p["limit"], 1);
                    assert_eq!(p["itemsView"], "notLoaded");
                    json!({"data":[{"id":"live","status":"inProgress"}]})
                }
                "thread/items/list" => {
                    assert_eq!(p["sortDirection"], "desc");
                    assert_eq!(p["limit"], 6);
                    match p["cursor"].as_str().unwrap() {
                        "head" if loads == 2 => {
                            send(&mut ws,json!({"id":q["id"],"error":{"code":-32000,"message":"Failed to read"}})).await;
                            break;
                        }
                        "head" => {
                            // A single history frame can contain several pasted screenshots.
                            let image = format!("data:image/png;base64,{}", "A".repeat(5 << 20));
                            let mut content = vec![json!({"type":"text","text":"latest"})];
                            for _ in 0..5 {
                                content.push(json!({"type":"image","url":image}));
                            }
                            json!({"data":[{"turnId":"live","item":{"type":"userMessage","id":"two","content":content}}],"nextCursor":"before"})
                        }
                        "before" => {
                            json!({"data":[{"turnId":"old","item":{"type":"agentMessage","id":"one","text":"earlier"}}]})
                        }
                        other => panic!("{other}"),
                    }
                }
                "turn/interrupt" => {
                    assert_eq!(p["turnId"], "live");
                    json!({})
                }
                other => panic!("{other}"),
            };
            send(&mut ws, json!({"id":q["id"],"result":result})).await;
        }
    });
    let params = json!({"sessionId":"shared","paged":true});
    let sub = call(&h, "x-relativity/session.subscribe", params.clone()).await;
    let page = &sub["history"];
    assert_eq!(page["messages"][0]["text"], "latest");
    assert_eq!(page["messages"][0]["images"].as_array().unwrap().len(), 5);
    assert_eq!(page["olderCursor"], 0);
    let older = call(
        &h,
        "x-relativity/session.history",
        json!({"sessionId":"shared","before":0}),
    )
    .await;
    assert_eq!(older["messages"][0]["text"], "earlier");
    assert_eq!(older["messages"][0]["position"], -1);
    assert!(older["olderCursor"].is_null());
    call(&h, "session/cancel", params.clone()).await;
    let failed = h
        .handle_client_request(
            "apple",
            RpcId::Int(1),
            "x-relativity/session.refresh",
            params.clone(),
        )
        .await;
    assert!(failed.error.is_some());
    let kept = call(&h, "x-relativity/session.history", params).await;
    assert_eq!(kept["messages"].as_array().unwrap().len(), 2);
    server.await.unwrap();
}

#[tokio::test]
async fn report_attachments_are_scoped_to_the_authorized_workspace() {
    let tmp = tempfile::tempdir().unwrap();
    let base = tmp.path().canonicalize().unwrap();
    let cwd = base.join("dfly-drm");
    let reports = base.join("dfly-drm-local");
    let extra = base.join("extra");
    let unrelated = base.join("dfly-drm-local-other");
    for dir in [&cwd, &reports, &extra, &unrelated, &base.join("cfg")] {
        std::fs::create_dir(dir).unwrap();
    }
    let archive = reports.join("axge-tx.patch");
    let outside = unrelated.join("outside.patch");
    std::fs::write(&archive, b"saved").unwrap();
    std::fs::write(&outside, b"outside").unwrap();
    std::fs::write(
        base.join("cfg/daemon.toml"),
        format!(
            r#"[attachment_roots]
{cwd:?} = [{reports:?}]
[[attachment_archives]]
session_id = "drm"
message_id = 'codex:["tx","result"]'
[attachment_archives.files]
"/tmp/axge/axge-tx.patch" = {archive:?}
"/tmp/axge/unmentioned.patch" = {archive:?}
"/tmp/axge/outside.patch" = {outside:?}
"#
        ),
    )
    .unwrap();
    let h = hub(&base, &base);
    let report = reports.join("ownership.md");
    let sites = reports.join("sites.md");
    let note = extra.join("note.md");
    let other = unrelated.join("other.md");
    let hidden = reports.join(".env");
    let unlinked = reports.join("private.md");
    let link = reports.join("link.md");
    for path in [&report, &sites, &note, &other, &hidden, &unlinked] {
        std::fs::write(path, b"abc").unwrap();
    }
    std::os::unix::fs::symlink(&other, &link).unwrap();
    let escape = reports.join("../dfly-drm-local-other/other.md");
    let output = reports.join("水波如何记住过去.pdf");
    std::fs::write(&output, b"abc").unwrap();
    let mut text = [&report, &sites, &note, &other, &hidden, &link, &escape]
        .map(|path| format!("- [报告]({})", path.display()))
        .join("\n");
    text.push_str(&format!(
        "\n\n:codex-file-citation{{path=\"{}\" purpose=\"output\"}}",
        output.display()
    ));
    for (session, root) in [
        ("drm", &cwd),
        ("other", &base.join("cfg")),
        ("same-root", &cwd),
    ] {
        h.store
            .upsert_session(&relativityd::store::NewSessionRecord {
                session_id: session.into(),
                harness_id: "codex".into(),
                session_kind: "workspace".into(),
                workspace_id: None,
                execution_mode: "local".into(),
                cwd: root.display().to_string(),
                additional_directories: vec![extra.display().to_string()],
                source_repo_path: None,
                worktree_branch: None,
                worktree_base_ref: None,
                title: "drm(4)".into(),
                config_options: None,
                modes: None,
                run_state: "idle".into(),
            })
            .unwrap();
        h.store
            .append_event(
                session,
                "session/update",
                &json!({"update":{"sessionUpdate":"agent_message_chunk","content":{"text":text}}}),
                5000,
            )
            .unwrap();
        let page = call(
            &h,
            "x-relativity/session.history",
            json!({"sessionId":session}),
        )
        .await;
        let id = &page["messages"][0]["id"];
        assert!(id.is_string());
        for path in [
            &report, &sites, &note, &other, &hidden, &unlinked, &link, &escape, &output,
        ] {
            let reply = h
                .handle_client_request(
                    "apple",
                    RpcId::Int(1),
                    "x-relativity/session.attachment",
                    json!({"sessionId":session,"id":id,"path":path,"offset":0}),
                )
                .await;
            if path == &note
                || (root == &cwd && (path == &report || path == &sites || path == &output))
            {
                assert!(
                    reply.error.is_none(),
                    "{session} {path:?}: {:?}",
                    reply.error
                );
                assert_eq!(reply.result.unwrap()["data"], "YWJj");
            } else {
                assert_eq!(reply.error.unwrap().code, -32602, "{session} {path:?}");
            }
        }
        for item in ["result", "different"] {
            let links = "- [独立 TX 补丁]( /tmp/axge/axge-tx.patch )\n- [other](/tmp/other/axge-tx.patch)\n- [outside](/tmp/axge/outside.patch)";
            h.store
                .append_event(
                    session,
                    "session/update",
                    &json!({"update":{
                        "sessionUpdate":"agent_message_chunk", "turnId":"tx", "itemId":item,
                        "content":{"text":links}
                    }}),
                    5000,
                )
                .unwrap();
            let key = format!("codex:{}", json!(["tx", item]));
            for path in [
                "/tmp/axge/axge-tx.patch",
                "/tmp/other/axge-tx.patch",
                "/tmp/axge/unmentioned.patch",
                "/tmp/axge/outside.patch",
            ] {
                let reply = h
                    .handle_client_request(
                        "apple",
                        RpcId::Int(2),
                        "x-relativity/session.attachment",
                        json!({"sessionId":session,"id":key,"path":path,"offset":1}),
                    )
                    .await;
                if session == "drm" && item == "result" && path == "/tmp/axge/axge-tx.patch" {
                    assert!(reply.error.is_none(), "{:?}", reply.error);
                    assert_eq!(reply.result.unwrap(), json!({"total":5,"data":"YXZlZA=="}));
                } else {
                    assert_eq!(reply.error.unwrap().code, -32602, "{session} {item} {path}");
                }
            }
        }
    }
}

#[tokio::test]
async fn codex_independent_calls_and_connection_metadata() {
    let dir = tempfile::tempdir().unwrap();
    let control = dir.path().join("app-server-control");
    std::fs::create_dir(&control).unwrap();
    let listener = UnixListener::bind(control.join("app-server-control.sock")).unwrap();
    let h = hub(dir.path(), dir.path());
    let server = async {
        let mut ws = accept_async(listener.accept().await.unwrap().0)
            .await
            .unwrap();
        let init = receive(&mut ws).await;
        send(
            &mut ws,
            json!({"id":init["id"],"result":{"userAgent":"test/1"}}),
        )
        .await;
        assert_eq!(receive(&mut ws).await["method"], "initialized");
        let models = receive(&mut ws).await;
        send(&mut ws, json!({"id":models["id"],"result":{"data":[]}})).await;
        let a = receive(&mut ws).await;
        let b = receive(&mut ws).await;
        for request in [b, a] {
            send(&mut ws,json!({"id":request["id"],"result":{"data":[],"nextCursor":request["params"]["cursor"]}})).await;
        }
        std::future::pending::<()>().await;
    };
    let client = async {
        let list = |cursor| {
            h.supervisor
                .call_in_cwd("codex", "", "session/list", json!({"cursor":cursor}))
        };
        let (a, b) = tokio::join!(list("one"), list("two"));
        assert_eq!(a.unwrap()["nextCursor"], "one");
        assert_eq!(b.unwrap()["nextCursor"], "two");
        let capabilities = call(&h, "x-relativity/codex.capabilities", json!({})).await;
        assert_eq!(capabilities["userAgent"], "test/1");
    };
    timeout(Duration::from_secs(3), async {
        tokio::select! {()=server=>panic!(),()=client=>{}}
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn reconnect_refreshes_the_active_thread_and_preserves_native_request_ids() {
    let tmp = tempfile::tempdir().unwrap();
    let control = tmp.path().join("app-server-control");
    std::fs::create_dir(&control).unwrap();
    let listener = UnixListener::bind(control.join("app-server-control.sock")).unwrap();
    let h = hub(tmp.path(), tmp.path());
    h.store
        .sync_discovered_session("shared", "codex", "/tmp", None, None)
        .unwrap();
    let mut events = h.register_client("apple".into()).await;
    let (resume_tx, resume_rx) = tokio::sync::oneshot::channel();
    let server = async {
        for pass in 0..2 {
            let mut ws = accept_async(listener.accept().await.unwrap().0)
                .await
                .unwrap();
            loop {
                let request = receive(&mut ws).await;
                let result = match request["method"].as_str().unwrap() {
                    "initialize" => json!({"userAgent":"test"}),
                    "initialized" => continue,
                    "model/list" => json!({"data":[]}),
                    "thread/resume" => {
                        if pass == 1 {
                            send(&mut ws,json!({"id":731,"method":"item/tool/requestUserInput","params":{"threadId":"shared","questions":[{"id":"key","question":"Which?"}]}})).await;
                        }
                        json!({"thread":{"id":"shared","turns":[{"id":"live","status":"inProgress","items":[]}]}})
                    }
                    unexpected => panic!("unexpected request {unexpected}"),
                };
                send(&mut ws, json!({"id":request["id"],"result":result})).await;
                if request["method"] == "thread/resume" {
                    break;
                }
            }
            if pass == 0 {
                ws.close(None).await.unwrap();
            } else {
                assert_eq!(
                    receive(&mut ws).await,
                    json!({"id":731,"result":{"answers":{"key":{"answers":["iPad"]}}}})
                );
            }
        }
        resume_tx.send(()).unwrap();
    };
    let client = async {
        call(
            &h,
            "x-relativity/session.subscribe",
            json!({"sessionId":"shared","paged":true}),
        )
        .await;
        assert_eq!(
            h.store.get_session("shared").unwrap().unwrap().run_state,
            "running"
        );
        let question = next_event(&mut events, "permission.requested").await;
        let ack=call(&h,"x-relativity/permission.respond",json!({"approvalId":question["params"]["approvalId"],"optionId":"accept","answers":{"key":["iPad"]}})).await;
        assert_eq!(ack["applied"], true);
        resume_rx.await.unwrap();
    };
    timeout(Duration::from_secs(8), async {
        tokio::join!(server, client);
    })
    .await
    .unwrap();
}
