use futures_util::{SinkExt, StreamExt};
use relativityd::config::{CommonArgs, DaemonConfig};
use relativityd::harness::{HarnessRegistry, HarnessSpec};
use relativityd::mux::Hub;
use relativityd::store::SqliteStore;
use relativityd::transport::ws::build_router;
use serde_json::{json, Value};
use std::fs;
use std::net::SocketAddr;
use std::path::Path;
use std::process::Command;
use std::sync::Arc;
use std::time::Duration;
use tempfile::tempdir;
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::HeaderValue;
use tokio_tungstenite::tungstenite::Message;

const MOCK_ACP_PY: &str = r#"
import json, os, sys

sessions = {}
counter = 0
req_counter = 0

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

while True:
    line = sys.stdin.readline()
    if not line:
        break
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    if "id" not in msg or "method" not in msg:
        continue
    mid = msg["id"]
    method = msg["method"]
    params = msg.get("params") or {}

    if method == "initialize":
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "protocolVersion": 1,
                "agentInfo": {"name": "MockACP", "version": "1.0.0"},
                "agentCapabilities": {"loadSession": True}
            }
        })
    elif method == "session/new":
        counter += 1
        sid = f"mock_sess_{os.getpid()}_{counter}"
        sessions[sid] = {
            "cwd": params.get("cwd"),
            "additionalDirectories": params.get("additionalDirectories", []),
            "resumed": False,
        }
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "available_commands_update", "availableCommands": []}
            }
        })
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "sessionId": sid,
                "configOptions": [{"id": "model", "currentValue": "mock-model"}],
                "modes": {"currentModeId": "default"},
                "_processCwd": os.getcwd(),
                "_processPid": os.getpid()
            }
        })
    elif method == "session/resume":
        sid = params["sessionId"]
        sessions.setdefault(sid, {"cwd": params.get("cwd"), "additionalDirectories": []})
        sessions[sid]["resumed"] = True
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "sessionId": sid,
                "configOptions": [{"id": "model", "currentValue": "mock-model"}],
                "modes": {"currentModeId": "default"}
            }
        })
    elif method == "session/load":
        sid = params["sessionId"]
        if sid == "external":
            with open(os.path.join(params["cwd"],"history.json")) as source:
                history = json.load(source)
            for update in history["items"]:
                payload = {"sessionId":sid,"update":update}
                if update is None:
                    del payload["sessionId"]
                send({"jsonrpc":"2.0","method":"session/update","params":payload})
            if history["fail"]:
                send({"jsonrpc":"2.0","id":mid,"error":{"code":-32002,"message":"load failed"}})
            else:
                send({"jsonrpc":"2.0","id":mid,"result":{"sessionId":sid}})
            continue
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "REPLAYED"}}
            }
        })
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": sid}})
    elif method == "session/prompt":
        sid = params["sessionId"]
        prompt = params.get("prompt") or []
        text = prompt[0].get("text", "") if prompt else ""
        if sid == "external" and text == "reject":
            assert prompt == [{"type":"text","text":"reject"}]
            send({"jsonrpc":"2.0","id":mid,"error":{"code":-32602,"message":"rejected"}})
            continue
        if "PERM" in text:
            req_counter += 1
            perm_id = f"mock-front:{req_counter}"
            send({
                "jsonrpc": "2.0",
                "id": perm_id,
                "method": "session/request_permission",
                "params": {
                    "sessionId": sid,
                    "toolCall": {
                        "sessionUpdate": "tool_call",
                        "toolCallId": "tc_1",
                        "name": "run_command",
                        "status": "pending",
                        "title": "echo mock"
                    },
                    "options": [
                        {"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                        {"optionId": "deny", "name": "Deny", "kind": "reject_once"}
                    ]
                }
            })
            # Wait for daemon permission response
            chosen = "none"
            outcome_type = "none"
            while True:
                rline = sys.stdin.readline()
                if not rline:
                    break
                rline = rline.strip()
                if not rline:
                    continue
                rmsg = json.loads(rline)
                if rmsg.get("id") == perm_id:
                    oc = (rmsg.get("result") or {}).get("outcome") or {}
                    outcome_type = oc.get("outcome", "missing")
                    chosen = oc.get("optionId", "missing")
                    break
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": f"PERM_DONE:{outcome_type}:{chosen}"}
                    }
                }
            })
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        else:
            info = sessions.get(sid, {})
            summary = f"OK|cwd={info.get('cwd')}|add={len(info.get('additionalDirectories', []))}|resumed={info.get('resumed')}"
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "update": {"sessionUpdate": "session_info_update", "title": "Mock Title"}
                }
            })
            for chunk in [summary, "CHUNK2", "CHUNK3"]:
                send({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": sid,
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": chunk}
                        }
                    }
                })
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
    elif method == "session/close":
        send({"jsonrpc": "2.0", "id": mid, "result": {}})
    else:
        send({"jsonrpc": "2.0", "id": mid, "result": {}})
"#;

type WsStream =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

struct TestClient {
    ws: WsStream,
    next_id: i64,
    buffered_notifs: Vec<Value>,
}

impl TestClient {
    async fn connect_header(addr: SocketAddr, token: &str) -> Self {
        let url = format!("ws://{addr}/ws/v2");
        let mut req = url.into_client_request().unwrap();
        req.headers_mut().insert(
            "Authorization",
            HeaderValue::from_str(&format!("Bearer {token}")).unwrap(),
        );
        let (ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
        Self {
            ws,
            next_id: 1,
            buffered_notifs: Vec::new(),
        }
    }

    async fn connect_first_frame_auth(addr: SocketAddr, token: &str) -> Self {
        let url = format!("ws://{addr}/ws/v2");
        let (ws, _) = tokio_tungstenite::connect_async(url).await.unwrap();
        let mut cli = Self {
            ws,
            next_id: 1,
            buffered_notifs: Vec::new(),
        };
        let res = cli
            .call("x-relativity/auth", json!({ "token": token }))
            .await;
        assert_eq!(res["authenticated"], json!(true));
        cli
    }

    async fn send_rpc(&mut self, method: &str, params: Value) -> i64 {
        let id = self.next_id;
        self.next_id += 1;
        let msg = json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        });
        self.ws
            .send(Message::Text(msg.to_string().into()))
            .await
            .unwrap();
        id
    }

    async fn wait_response(&mut self, id: i64) -> Value {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            let frame = tokio::time::timeout(remaining, self.ws.next())
                .await
                .expect("timed out waiting for RPC response")
                .expect("ws closed unexpectedly")
                .expect("ws error");
            if let Message::Text(txt) = frame {
                let v: Value = serde_json::from_str(&txt).unwrap();
                if v.get("id").and_then(|x| x.as_i64()) == Some(id) {
                    if let Some(err) = v.get("error") {
                        panic!("RPC id={id} returned error: {err}");
                    }
                    return v["result"].clone();
                }
                self.buffered_notifs.push(v);
            }
        }
    }

    async fn wait_raw_response(&mut self, id: i64) -> Value {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            let frame = tokio::time::timeout(remaining, self.ws.next())
                .await
                .expect("timed out waiting for raw RPC response")
                .expect("ws closed")
                .expect("ws error");
            if let Message::Text(txt) = frame {
                let v: Value = serde_json::from_str(&txt).unwrap();
                if v.get("id").and_then(|x| x.as_i64()) == Some(id) {
                    return v;
                }
                self.buffered_notifs.push(v);
            }
        }
    }

    async fn call(&mut self, method: &str, params: Value) -> Value {
        let id = self.send_rpc(method, params).await;
        self.wait_response(id).await
    }

    async fn next_notif_matching<F>(&mut self, timeout_secs: u64, pred: F) -> Value
    where
        F: Fn(&Value) -> bool,
    {
        if let Some(pos) = self.buffered_notifs.iter().position(&pred) {
            return self.buffered_notifs.remove(pos);
        }
        let deadline = tokio::time::Instant::now() + Duration::from_secs(timeout_secs);
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            let frame = tokio::time::timeout(remaining, self.ws.next())
                .await
                .expect("timed out waiting for matching notification")
                .expect("ws closed")
                .expect("ws error");
            if let Message::Text(txt) = frame {
                let v: Value = serde_json::from_str(&txt).unwrap();
                if pred(&v) {
                    return v;
                }
                self.buffered_notifs.push(v);
            }
        }
    }

    async fn drain_for(&mut self, ms: u64) -> Vec<Value> {
        let deadline = tokio::time::Instant::now() + Duration::from_millis(ms);
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                break;
            }
            match tokio::time::timeout(remaining, self.ws.next()).await {
                Ok(Some(Ok(Message::Text(txt)))) => {
                    if let Ok(v) = serde_json::from_str::<Value>(&txt) {
                        self.buffered_notifs.push(v);
                    }
                }
                _ => break,
            }
        }
        std::mem::take(&mut self.buffered_notifs)
    }
}

async fn start_mock_server(
    dir: &Path,
    max_events: usize,
) -> (SocketAddr, DaemonConfig, Arc<Hub>, tokio::task::JoinHandle<()>) {
    let mock_path = dir.join("mock_acp.py");
    fs::write(&mock_path, MOCK_ACP_PY).unwrap();

    let mut config = DaemonConfig::from_args(CommonArgs {
        host: Some("127.0.0.1".into()),
        port: Some(0),
        config_dir: Some(dir.join("cfg")),
        data_dir: Some(dir.join("data")),
        token: Some("test-token-123".into()),
        rotate_token: false,
    })
    .unwrap();
    config.max_events_per_session = max_events;
    config.workspace_roots = vec![dir.to_path_buf()];

    let registry = HarnessRegistry::with_custom(vec![HarnessSpec::simple(
        "agy",
        "Mock AGY",
        "python3",
        vec![mock_path.display().to_string()],
        true,
        Some("mock".to_string()),
    )]);

    let store = SqliteStore::open(&config.db_path).unwrap();
    let hub = Hub::start(config.clone(), registry, store);
    let app = build_router(hub.clone());
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let handle = tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    (addr, config, hub, handle)
}

#[tokio::test]
async fn e2e_two_tier_subscriptions_after_seq_and_resync_required() {
    let dir = tempdir().unwrap();
    let (addr, _cfg, _hub, server) = start_mock_server(dir.path(), 4).await;

    let mut cli_a = TestClient::connect_header(addr, "test-token-123").await;
    let mut cli_b = TestClient::connect_first_frame_auth(addr, "test-token-123").await;

    let new_res = cli_a
        .call(
            "session/new",
            json!({
                "cwd": dir.path().display().to_string(),
                "mcpServers": []
            }),
        )
        .await;
    let sid = new_res["sessionId"].as_str().unwrap().to_string();

    // Before subscribing, cli_a prompts once -> events persisted in SQLite (user_message + title + 3 chunks)
    let prompt_res = cli_a
        .call(
            "session/prompt",
            json!({
                "sessionId": sid,
                "prompt": [{"type": "text", "text": "hello"}]
            }),
        )
        .await;
    assert_eq!(prompt_res["stopReason"], json!("end_turn"));

    // cli_b did NOT subscribe -> must only have summaryChanged, zero session/update
    let b_notifs = cli_b.drain_for(150).await;
    assert!(b_notifs
        .iter()
        .any(|n| n["method"] == "x-relativity/session.summaryChanged"));
    assert!(!b_notifs.iter().any(|n| n["method"] == "session/update"));

    // cli_a subscribes with afterSeq=0 -> because max_events=4 and >4 events happened,
    // wait: afterSeq=0 NEVER triggers ResyncRequired (only afterSeq > 0 triggers window miss).
    let sub1 = cli_a
        .call(
            "x-relativity/session.subscribe",
            json!({ "sessionId": sid, "afterSeq": 0 }),
        )
        .await;
    assert_eq!(sub1["resyncRequired"], json!(false));
    let latest_seq = sub1["latestSeq"].as_u64().unwrap();
    assert!(latest_seq >= 5);

    let replayed = cli_a.drain_for(150).await;
    let updates: Vec<&Value> = replayed
        .iter()
        .filter(|n| n["method"] == "session/update")
        .collect();
    assert_eq!(updates.len(), 4); // trimmed to max_events = 4
    let seqs: Vec<u64> = updates
        .iter()
        .map(|u| u["params"]["_meta"]["relativitySeq"].as_u64().unwrap())
        .collect();
    assert_eq!(seqs, vec![latest_seq - 3, latest_seq - 2, latest_seq - 1, latest_seq]);

    // Disconnect cli_a, run another prompt on cli_b, then reconnect cli_a with stale afterSeq=1 -> resyncRequired=true
    drop(cli_a);
    let _ = cli_b
        .call(
            "session/prompt",
            json!({
                "sessionId": sid,
                "prompt": [{"type": "text", "text": "second"}]
            }),
        )
        .await;

    let mut cli_a2 = TestClient::connect_header(addr, "test-token-123").await;
    let sub_stale = cli_a2
        .call(
            "x-relativity/session.subscribe",
            json!({ "sessionId": sid, "afterSeq": 1 }),
        )
        .await;
    assert_eq!(sub_stale["resyncRequired"], json!(true));

    // Reconnect with recent afterSeq = latest_seq (right before second prompt's first event? No, second prompt emitted 5 events, max_events=4)
    // Now call with afterSeq = new_latest - 2 -> incremental replay of last 2 events!
    let new_latest = sub_stale["latestSeq"].as_u64().unwrap();
    let sub_inc = cli_a2
        .call(
            "x-relativity/session.subscribe",
            json!({ "sessionId": sid, "afterSeq": new_latest - 2 }),
        )
        .await;
    assert_eq!(sub_inc["resyncRequired"], json!(false));
    let inc_notifs = cli_a2.drain_for(150).await;
    let inc_seqs: Vec<u64> = inc_notifs
        .iter()
        .filter(|n| n["method"] == "session/update")
        .map(|u| u["params"]["_meta"]["relativitySeq"].as_u64().unwrap())
        .collect();
    assert_eq!(inc_seqs, vec![new_latest - 1, new_latest]);

    server.abort();
}

#[tokio::test]
async fn e2e_concurrent_permission_arbiter_cas() {
    let dir = tempdir().unwrap();
    let (addr, _cfg, _hub, server) = start_mock_server(dir.path(), 500).await;

    let mut cli_a = TestClient::connect_header(addr, "test-token-123").await;
    let mut cli_b = TestClient::connect_header(addr, "test-token-123").await;

    let new_res = cli_a
        .call(
            "session/new",
            json!({
                "cwd": dir.path().display().to_string(),
                "mcpServers": []
            }),
        )
        .await;
    let sid = new_res["sessionId"].as_str().unwrap().to_string();
    cli_a
        .call(
            "x-relativity/session.subscribe",
            json!({ "sessionId": sid, "afterSeq": 0 }),
        )
        .await;
    let _ = cli_a.drain_for(100).await;

    // Start prompt requiring permission (do not await response yet!)
    let prompt_req_id = cli_a
        .send_rpc(
            "session/prompt",
            json!({
                "sessionId": sid,
                "prompt": [{"type": "text", "text": "PERM test"}]
            }),
        )
        .await;

    // Both clients must receive x-relativity/permission.requested
    let req_a = cli_a
        .next_notif_matching(5, |v| v["method"] == "x-relativity/permission.requested")
        .await;
    let req_b = cli_b
        .next_notif_matching(5, |v| v["method"] == "x-relativity/permission.requested")
        .await;
    let ap_id = req_a["params"]["approvalId"].as_str().unwrap().to_string();
    assert_eq!(req_b["params"]["approvalId"], json!(ap_id));

    // Race cli_a (allow) and cli_b (deny) concurrently
    let resp_a_fut = cli_a.call(
        "x-relativity/permission.respond",
        json!({ "approvalId": ap_id, "sessionId": sid, "optionId": "allow", "resolvedBy": "macOS" }),
    );
    let resp_b_fut = cli_b.call(
        "x-relativity/permission.respond",
        json!({ "approvalId": ap_id, "sessionId": sid, "optionId": "deny", "resolvedBy": "iOS" }),
    );
    let (resp_a, resp_b) = tokio::join!(resp_a_fut, resp_b_fut);

    let a_won = resp_a["applied"] == json!(true);
    let b_won = resp_b["applied"] == json!(true);
    assert_ne!(a_won, b_won, "exactly one client must win CAS");
    if a_won {
        assert_eq!(resp_b["reason"], json!("alreadyResolved"));
    } else {
        assert_eq!(resp_a["reason"], json!("alreadyResolved"));
    }

    // Both clients receive permission.resolved
    let _ = cli_a
        .next_notif_matching(5, |v| v["method"] == "x-relativity/permission.resolved")
        .await;
    let _ = cli_b
        .next_notif_matching(5, |v| v["method"] == "x-relativity/permission.resolved")
        .await;

    // Prompt completes and mock ACP echoes the nested outcome & winning optionId
    let prompt_done = cli_a.wait_response(prompt_req_id).await;
    assert_eq!(prompt_done["stopReason"], json!("end_turn"));

    let msg_notif = cli_a
        .next_notif_matching(5, |v| {
            v["method"] == "session/update"
                && v["params"]["update"]["sessionUpdate"] == "agent_message_chunk"
        })
        .await;
    let expected_opt = if a_won { "allow" } else { "deny" };
    assert_eq!(
        msg_notif["params"]["update"]["content"]["text"],
        json!(format!("PERM_DONE:selected:{expected_opt}"))
    );

    server.abort();
}

fn init_temp_git_repo(repo: &Path) {
    fs::create_dir_all(repo).unwrap();
    assert!(Command::new("git").arg("-C").arg(repo).arg("init").status().unwrap().success());
    assert!(Command::new("git").arg("-C").arg(repo).args(["config", "user.email", "t@e.com"]).status().unwrap().success());
    assert!(Command::new("git").arg("-C").arg(repo).args(["config", "user.name", "T"]).status().unwrap().success());
    fs::write(repo.join("README.md"), "# repo\n").unwrap();
    assert!(Command::new("git").arg("-C").arg(repo).args(["add", "."]).status().unwrap().success());
    assert!(Command::new("git").arg("-C").arg(repo).args(["commit", "-m", "init"]).status().unwrap().success());
}

#[tokio::test]
async fn e2e_chat_local_worktree_and_daemon_restart_resume() {
    let dir = tempdir().unwrap();
    let repo = dir.path().join("repo_a");
    let extra = dir.path().join("shared_lib");
    init_temp_git_repo(&repo);
    fs::create_dir_all(&extra).unwrap();

    let (addr, cfg, hub, server) = start_mock_server(dir.path(), 500).await;
    let mut cli = TestClient::connect_header(addr, "test-token-123").await;

    // 1. Chat session -> uses scratch_dir
    let chat_res = cli
        .call(
            "session/new",
            json!({
                "mcpServers": [],
                "_meta": { "harnessId": "agy", "sessionKind": "chat" }
            }),
        )
        .await;
    let expected_chat_cwd = fs::canonicalize(&cfg.scratch_dir).unwrap().display().to_string();
    assert_eq!(
        chat_res["sessionSummary"]["cwd"],
        json!(expected_chat_cwd)
    );
    assert_eq!(chat_res["sessionSummary"]["sessionKind"], json!("chat"));

    // 2. Workspace + local mode -> passes additionalDirectories
    let local_res = cli
        .call(
            "session/new",
            json!({
                "cwd": repo.display().to_string(),
                "additionalDirectories": [extra.display().to_string()],
                "mcpServers": [],
                "_meta": {
                    "harnessId": "agy",
                    "sessionKind": "workspace",
                    "workspaceId": "ws-1",
                    "executionMode": "local"
                }
            }),
        )
        .await;
    let local_sid = local_res["sessionId"].as_str().unwrap().to_string();
    cli.call(
        "x-relativity/session.subscribe",
        json!({ "sessionId": local_sid, "afterSeq": 0 }),
    )
    .await;
    let _ = cli.drain_for(100).await;
    cli.call(
        "session/prompt",
        json!({
            "sessionId": local_sid,
            "prompt": [{"type": "text", "text": "ping"}]
        }),
    )
    .await;
    let local_chunk = cli
        .next_notif_matching(5, |v| {
            v["method"] == "session/update"
                && v["params"]["update"]["sessionUpdate"] == "agent_message_chunk"
        })
        .await;
    let local_text = local_chunk["params"]["update"]["content"]["text"]
        .as_str()
        .unwrap();
    assert!(local_text.contains("add=1"), "got: {local_text}");
    assert!(local_text.contains("resumed=False"), "got: {local_text}");

    // 3. Workspace + worktree mode -> uses existing git worktree directly without auto-creating/deleting branches
    let wt_res = cli
        .call(
            "session/new",
            json!({
                "mcpServers": [],
                "_meta": {
                    "harnessId": "agy",
                    "sessionKind": "workspace",
                    "workspaceId": "ws-1",
                    "executionMode": "worktree",
                    "sourceRepoPath": repo.display().to_string()
                }
            }),
        )
        .await;
    let wt_sid = wt_res["sessionId"].as_str().unwrap().to_string();
    let wt_cwd = wt_res["sessionSummary"]["cwd"].as_str().unwrap().to_string();
    let expected_wt_cwd = fs::canonicalize(&repo).unwrap().display().to_string();
    assert_eq!(wt_cwd, expected_wt_cwd);
    assert_eq!(wt_res["sessionSummary"]["executionMode"], json!("worktree"));
    assert_eq!(wt_res["sessionSummary"]["worktreeBranch"], json!("main"));
    assert!(Path::new(&wt_cwd).is_dir());

    // Refuse cleanup on user-owned worktree outside daemon worktrees_dir
    let clean_err_id = cli
        .send_rpc(
            "x-relativity/worktree.cleanup",
            json!({ "sessionId": wt_sid, "force": true }),
        )
        .await;
    let clean_err = cli.wait_raw_response(clean_err_id).await;
    assert_eq!(clean_err["error"]["code"], json!(-32002));
    assert!(repo.is_dir());

    // 4. Simulate Daemon restart: drop server & hub, start a brand new Hub against same SQLite DB
    drop(cli);
    server.abort();
    drop(hub);

    let (addr2, _cfg2, _hub2, server2) = start_mock_server(dir.path(), 500).await;
    let mut cli2 = TestClient::connect_header(addr2, "test-token-123").await;
    cli2.call(
        "x-relativity/session.subscribe",
        json!({ "sessionId": local_sid, "afterSeq": 0 }),
    )
    .await;
    let _ = cli2.drain_for(100).await;

    let res_after_restart = cli2
        .call(
            "session/prompt",
            json!({
                "sessionId": local_sid,
                "prompt": [{"type": "text", "text": "after restart"}]
            }),
        )
        .await;
    assert_eq!(res_after_restart["stopReason"], json!("end_turn"));

    let resumed_chunk = cli2
        .next_notif_matching(5, |v| {
            v["method"] == "session/update"
                && v["params"]["update"]["sessionUpdate"] == "agent_message_chunk"
        })
        .await;
    let resumed_text = resumed_chunk["params"]["update"]["content"]["text"]
        .as_str()
        .unwrap();
    assert!(
        resumed_text.contains("resumed=True"),
        "expected supervisor to auto-call session/resume after restart, got: {resumed_text}"
    );

    server2.abort();
}

#[tokio::test]
#[ignore = "requires local agy >= 1.5.25 binary and signed-in credentials"]
async fn live_agy_acp_e2e() {
    let dir = tempdir().unwrap();
    let config = DaemonConfig::from_args(CommonArgs {
        host: Some("127.0.0.1".into()),
        port: Some(0),
        config_dir: Some(dir.path().join("cfg")),
        data_dir: Some(dir.path().join("data")),
        token: Some("live-token".into()),
        rotate_token: false,
    })
    .unwrap();

    let registry = HarnessRegistry::discover_default();
    assert!(
        registry.get("agy").map(|h| h.available).unwrap_or(false),
        "agy CLI must be available on PATH"
    );

    let store = SqliteStore::open(&config.db_path).unwrap();
    let hub = Hub::start(config, registry, store);
    let app = build_router(hub);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });

    let mut cli = TestClient::connect_header(addr, "live-token").await;
    let host_info = cli.call("x-relativity/host.info", json!({})).await;
    assert_eq!(host_info["harnesses"][0]["id"], json!("agy"));

    let new_res = cli
        .call(
            "session/new",
            json!({
                "mcpServers": [],
                "_meta": { "harnessId": "agy", "sessionKind": "chat" }
            }),
        )
        .await;
    let sid = new_res["sessionId"].as_str().unwrap().to_string();

    let sub = cli
        .call(
            "x-relativity/session.subscribe",
            json!({ "sessionId": sid, "afterSeq": 0 }),
        )
        .await;
    assert_eq!(sub["subscribed"], json!(true));
    let _ = cli.drain_for(200).await;

    let prompt_id = cli
        .send_rpc(
            "session/prompt",
            json!({
                "sessionId": sid,
                "prompt": [{"type": "text", "text": "Reply with exactly: LIVE_DAEMON_OK"}]
            }),
        )
        .await;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(45);
    let mut got_seq_update = false;
    let mut got_done = false;
    while tokio::time::Instant::now() < deadline {
        let frame = tokio::time::timeout(Duration::from_secs(30), cli.ws.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        if let Message::Text(txt) = frame {
            let v: Value = serde_json::from_str(&txt).unwrap();
            if v["method"] == "session/update" {
                if v["params"]["_meta"]["relativitySeq"].as_u64().is_some() {
                    got_seq_update = true;
                }
            } else if v.get("id").and_then(|x| x.as_i64()) == Some(prompt_id) {
                assert_eq!(v["result"]["stopReason"], json!("end_turn"));
                got_done = true;
                break;
            }
        }
    }
    assert!(got_seq_update, "expected session/update with _meta.relativitySeq");
    assert!(got_done, "expected prompt completion");

    let close_res = cli.call("session/close", json!({ "sessionId": sid })).await;
    assert!(close_res.is_object());

    server.abort();
}

#[tokio::test]
async fn admin_harness_crud_probe_and_http_console_e2e() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let dir = tempdir().unwrap();
    let script = dir.path().join("custom-acp");
    std::fs::write(&script, "#!/bin/sh\necho 'custom-acp 2.1.0'\n").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    let cfg_dir = dir.path().join("cfg");
    let data_dir = dir.path().join("data");
    let config = DaemonConfig::from_args(CommonArgs {
        host: Some("127.0.0.1".into()),
        port: Some(0),
        config_dir: Some(cfg_dir.clone()),
        data_dir: Some(data_dir),
        token: Some("admin-test-tok".into()),
        rotate_token: false,
    })
    .unwrap();

    let registry = HarnessRegistry::load_or_discover(&cfg_dir);
    let store = SqliteStore::open(&config.db_path).unwrap();
    let hub = Hub::start(config, registry, store);
    let app = build_router(hub);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });

    // Verify HTTP /admin serves the upgraded Harness of Harnesses HTML
    let mut http_stream = tokio::net::TcpStream::connect(addr).await.unwrap();
    http_stream
        .write_all(b"GET /admin HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        .await
        .unwrap();
    let mut http_buf = Vec::new();
    http_stream.read_to_end(&mut http_buf).await.unwrap();
    let http_str = String::from_utf8_lossy(&http_buf);
    assert!(http_str.starts_with("HTTP/1.1 200 OK"));
    assert!(http_str.contains("ACP Harnesses"));
    assert!(http_str.contains("/home/user/.local/bin/agy"));
    assert!(http_str.contains("Provide an absolute path or a binary name on PATH."));

    // Verify HTTP GET /api/v2/admin/harnesses with bearer token
    let mut api_stream = tokio::net::TcpStream::connect(addr).await.unwrap();
    api_stream
        .write_all(
            b"GET /api/v2/admin/harnesses HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer admin-test-tok\r\nConnection: close\r\n\r\n",
        )
        .await
        .unwrap();
    let mut api_buf = Vec::new();
    api_stream.read_to_end(&mut api_buf).await.unwrap();
    let api_str = String::from_utf8_lossy(&api_buf);
    assert!(api_str.starts_with("HTTP/1.1 200 OK"));
    assert!(api_str.contains("\"presets\""));

    // Verify JSON-RPC probe -> upsert -> list -> reload -> delete
    let mut cli = TestClient::connect_header(addr, "admin-test-tok").await;
    let probe_res = cli
        .call(
            "x-relativity/admin.harnesses.probe",
            json!({ "command": script.display().to_string(), "versionArgs": ["--version"] }),
        )
        .await;
    assert_eq!(probe_res["available"], json!(true));
    assert_eq!(probe_res["version"], json!("custom-acp 2.1.0"));

    let upsert_res = cli
        .call(
            "x-relativity/admin.harnesses.upsert",
            json!({
                "id": "custom-acp",
                "name": "Custom ACP",
                "command": script.display().to_string(),
                "args": ["acp"],
                "env": { "FOO": "bar" },
                "enabled": true,
                "versionArgs": ["--version"]
            }),
        )
        .await;
    assert_eq!(upsert_res["harness"]["id"], json!("custom-acp"));
    assert_eq!(upsert_res["harness"]["available"], json!(true));
    assert_eq!(upsert_res["harness"]["source"], json!("config"));
    assert!(cfg_dir.join("harnesses.toml").exists());

    let list_res = cli.call("x-relativity/admin.harnesses.list", json!({})).await;
    let listed = list_res["harnesses"].as_array().unwrap();
    assert!(listed.iter().any(|h| h["id"] == "custom-acp" && h["available"] == true));

    let reload_res = cli.call("x-relativity/admin.harnesses.reload", json!({})).await;
    assert!(reload_res["harnesses"].as_array().is_some());

    let del_res = cli
        .call("x-relativity/admin.harnesses.delete", json!({ "id": "custom-acp" }))
        .await;
    assert_eq!(del_res["deleted"], json!(true));

    server.abort();
}

#[tokio::test]
async fn e2e_session_rename_and_delete_with_tombstone() {
    let dir = tempdir().unwrap();
    let (addr, _cfg, hub, server) = start_mock_server(dir.path(), 500).await;
    let mut cli = TestClient::connect_header(addr, "test-token-123").await;

    let res = cli
        .call(
            "session/new",
            json!({
                "mcpServers": [],
                "_meta": { "harnessId": "agy", "sessionKind": "chat" }
            }),
        )
        .await;
    let sid = res["sessionId"].as_str().unwrap().to_string();
    let _ = cli.drain_for(100).await;

    // 1. Rename session and verify summaryChanged broadcast + persistence against auto-title
    let rename_res = cli
        .call(
            "x-relativity/session.rename",
            json!({ "sessionId": sid, "title": "Renamed Kernel Investigation" }),
        )
        .await;
    assert_eq!(rename_res["session"]["title"], json!("Renamed Kernel Investigation"));

    let notes = cli.drain_for(150).await;
    assert!(notes.iter().any(|n| {
        n["method"] == "x-relativity/session.summaryChanged"
            && n["params"]["session"]["sessionId"] == json!(sid)
            && n["params"]["session"]["title"] == json!("Renamed Kernel Investigation")
    }));

    hub.store
        .update_session_title(&sid, "Late Auto Title")
        .unwrap();
    let list_res = cli
        .call("x-relativity/sessions.list", json!({ "includeClosed": true }))
        .await;
    let sessions = list_res["sessions"].as_array().unwrap();
    let found = sessions
        .iter()
        .find(|s| s["sessionId"] == json!(sid))
        .unwrap();
    assert_eq!(found["title"], json!("Renamed Kernel Investigation"));

    // 2. Delete session -> removes row, emits session.deleted, blocks subscribe, idempotent retry
    let del_res = cli
        .call("x-relativity/session.delete", json!({ "sessionId": sid }))
        .await;
    assert_eq!(del_res["deleted"], json!(true));

    let del_notes = cli.drain_for(150).await;
    assert!(del_notes.iter().any(|n| {
        n["method"] == "x-relativity/session.deleted"
            && n["params"]["sessionId"] == json!(sid)
    }));

    let sub_err_id = cli
        .send_rpc("x-relativity/session.subscribe", json!({ "sessionId": sid, "afterSeq": 0 }))
        .await;
    let sub_err = cli.wait_raw_response(sub_err_id).await;
    assert_eq!(sub_err["error"]["code"], json!(-32002));

    let list_after = cli
        .call("x-relativity/sessions.list", json!({ "includeClosed": true }))
        .await;
    assert!(!list_after["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .any(|s| s["sessionId"] == json!(sid)));

    let del_retry = cli
        .call("x-relativity/session.delete", json!({ "sessionId": sid }))
        .await;
    assert_eq!(del_retry["deleted"], json!(true));

    server.abort();
}

#[tokio::test]
async fn e2e_workspace_sync_and_broadcast() {
    let dir = tempdir().unwrap();
    let (addr, cfg, _hub, server) = start_mock_server(dir.path(), 500).await;
    let mut cli_mac = TestClient::connect_header(addr, "test-token-123").await;
    let mut cli_ios = TestClient::connect_header(addr, "test-token-123").await;

    let empty = cli_ios.call("x-relativity/workspaces.list", json!({})).await;
    assert_eq!(empty["workspaces"].as_array().unwrap().len(), 0);

    let upsert_res = cli_mac
        .call(
            "x-relativity/workspaces.upsert",
            json!({
                "workspace": {
                    "id": "ws-dfly",
                    "hostId": "ignored-client-host",
                    "displayName": "DragonFly gfx",
                    "directories": [
                        { "id": "d1", "path": "/home/dev/dfly-gpu/DragonFlyBSD" },
                        { "id": "d2", "path": "/home/dev/dfly-gpu" },
                        { "id": "d3", "path": "/home/dev/dfly-amdgpu/DragonFlyBSD" }
                    ],
                    "accentColor": "purple",
                    "icon": "terminal.fill",
                    "pinned": true,
                    "sortOrder": 0,
                    "defaultExecutionMode": "worktree",
                    "defaultHarnessId": "agy"
                }
            }),
        )
        .await;
    assert_eq!(upsert_res["workspace"]["hostId"], json!(cfg.host_id));
    assert_eq!(
        upsert_res["workspace"]["directories"].as_array().unwrap().len(),
        3
    );

    let ios_notes = cli_ios.drain_for(150).await;
    assert!(ios_notes.iter().any(|n| {
        n["method"] == "x-relativity/workspaces.changed"
            && n["params"]["workspaces"].as_array().map(|a| a.len()) == Some(1)
            && n["params"]["workspaces"][0]["directories"]
                .as_array()
                .map(|a| a.len())
                == Some(3)
    }));

    let ios_listed = cli_ios.call("x-relativity/workspaces.list", json!({})).await;
    assert_eq!(ios_listed["workspaces"].as_array().unwrap().len(), 1);
    assert_eq!(
        ios_listed["workspaces"][0]["directories"].as_array().unwrap().len(),
        3
    );

    let del_res = cli_mac
        .call("x-relativity/workspaces.delete", json!({ "workspaceId": "ws-dfly" }))
        .await;
    assert_eq!(del_res["deleted"], json!(true));

    let ios_del_notes = cli_ios.drain_for(150).await;
    assert!(ios_del_notes.iter().any(|n| {
        n["method"] == "x-relativity/workspaces.changed"
            && n["params"]["workspaces"].as_array().map(|a| a.is_empty()) == Some(true)
    }));

    let after_del = cli_ios.call("x-relativity/workspaces.list", json!({})).await;
    assert!(after_del["workspaces"].as_array().unwrap().is_empty());

    server.abort();
}

#[tokio::test]
async fn e2e_downstream_acp_process_cwd_matches_session_cwd() {
    let dir = tempdir().unwrap();
    let dir_a = dir.path().join("workspace_a");
    let dir_b = dir.path().join("workspace_b");
    fs::create_dir_all(&dir_a).unwrap();
    fs::create_dir_all(&dir_b).unwrap();
    let canon_a = fs::canonicalize(&dir_a).unwrap().display().to_string();
    let canon_b = fs::canonicalize(&dir_b).unwrap().display().to_string();

    let (addr, _cfg, _hub, server) = start_mock_server(dir.path(), 500).await;
    let mut cli = TestClient::connect_header(addr, "test-token-123").await;

    let res_a1 = cli
        .call(
            "session/new",
            json!({
                "cwd": dir_a.display().to_string(),
                "mcpServers": [],
                "_meta": { "harnessId": "agy", "sessionKind": "workspace" }
            }),
        )
        .await;
    assert_eq!(res_a1["_processCwd"], json!(canon_a));
    let pid_a1 = res_a1["_processPid"].as_i64().unwrap();

    let res_b = cli
        .call(
            "session/new",
            json!({
                "cwd": dir_b.display().to_string(),
                "mcpServers": [],
                "_meta": { "harnessId": "agy", "sessionKind": "workspace" }
            }),
        )
        .await;
    assert_eq!(res_b["_processCwd"], json!(canon_b));
    let pid_b = res_b["_processPid"].as_i64().unwrap();
    assert_ne!(pid_a1, pid_b);
    let sid_b = res_b["sessionId"].as_str().unwrap().to_string();

    let res_a2 = cli
        .call(
            "session/new",
            json!({
                "cwd": dir_a.display().to_string(),
                "mcpServers": [],
                "_meta": { "harnessId": "agy", "sessionKind": "workspace" }
            }),
        )
        .await;
    assert_eq!(res_a2["_processCwd"], json!(canon_a));
    assert_eq!(res_a2["_processPid"].as_i64().unwrap(), pid_a1);

    let prompt_id = cli
        .send_rpc(
            "session/prompt",
            json!({
                "sessionId": sid_b,
                "prompt": [{"type": "text", "text": "PERM test"}]
            }),
        )
        .await;
    let req_note = cli
        .next_notif_matching(5, |n| n["method"] == "x-relativity/permission.requested")
        .await;
    let approval_id = req_note["params"]["approvalId"].as_str().unwrap().to_string();
    assert_eq!(req_note["params"]["sessionId"], json!(sid_b));

    let resolve_res = cli
        .call(
            "x-relativity/permission.respond",
            json!({ "approvalId": approval_id, "optionId": "allow_once" }),
        )
        .await;
    assert_eq!(resolve_res["applied"], json!(true));

    let prompt_res = cli.wait_response(prompt_id).await;
    assert_eq!(prompt_res["stopReason"], json!("end_turn"));

    server.abort();
}

#[tokio::test]
async fn paged_websocket_reconnects_without_replay_or_abnormal_close() {
    let dir = tempdir().unwrap();
    let (addr, _config, hub, server) = start_mock_server(dir.path(), 5000).await;
    let session = "long";
    hub.store
        .sync_discovered_session(session, "agy", "/tmp", None, None)
        .unwrap();
    for index in 0..=600 {
        let role = if index % 2 == 0 {
            "user_message_chunk"
        } else {
            "agent_message_chunk"
        };
        let event = json!({"update":{"sessionUpdate":role,"content":{"text":index.to_string()}}});
        hub.store
            .append_event(session, "session/update", &event, 5000)
            .unwrap();
    }
    let mut client = TestClient::connect_header(addr, "test-token-123").await;
    let sub = client
        .call(
            "x-relativity/session.subscribe",
            json!({"sessionId":session,"paged":true}),
        )
        .await;
    assert_eq!(sub["history"]["messages"].as_array().unwrap().len(), 30);
    assert!(client.buffered_notifs.is_empty());
    client.ws.close(None).await.unwrap();
    let close = tokio::time::timeout(Duration::from_secs(2), client.ws.next())
        .await
        .unwrap();
    assert!(matches!(close, Some(Ok(Message::Close(_)))), "{close:?}");
    let answer = json!({"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"after disconnect"}}});
    hub.store
        .append_event(session, "session/update", &answer, 5000)
        .unwrap();
    let mut other = TestClient::connect_header(addr, "test-token-123").await;
    let resumed = other
        .call(
            "x-relativity/session.subscribe",
            json!({
                "sessionId":session,"paged":true,"afterSeq":sub["history"]["throughSeq"]
            }),
        )
        .await;
    assert_eq!(resumed["history"]["messages"].as_array().unwrap().len(), 1);
    assert_eq!(
        resumed["history"]["messages"][0]["text"],
        "after disconnect"
    );
    server.abort();
}

#[tokio::test]
async fn acp_reloads_external_changes_and_commits_only_complete_history() {
    let dir = tempdir().unwrap();
    let (addr, _, hub, server) = start_mock_server(dir.path(), 4).await;
    let mut client = TestClient::connect_header(addr, "test-token-123").await;
    let sid = "external";
    hub.store
        .sync_discovered_session(sid, "agy", dir.path().to_str().unwrap(), None, None)
        .unwrap();
    let params = json!({"sessionId":sid});
    let fixture = dir.path().join("history.json");
    let write = |items: Value, fail: bool| {
        fs::write(&fixture, json!({"items":items,"fail":fail}).to_string()).unwrap()
    };
    let user = |text: &str| json!({"sessionUpdate":"user_message_chunk","content":{"text":text}});
    let answer =
        |text: &str| json!({"sessionUpdate":"agent_message_chunk","content":{"text":text}});
    write(json!([user("original"), answer("obsolete")]), false);
    client.call("session/load", params.clone()).await;
    let sub = client
        .call(
            "x-relativity/session.subscribe",
            json!({"sessionId":sid,"paged":true,"cacheFirst":true}),
        )
        .await;
    let initial = &sub["history"];
    assert_eq!(initial["messages"][1]["text"], "obsolete");
    let mut replay = vec![user("from official app")];
    replay.extend((0..800).map(|_| answer("a")));
    write(json!(replay), false);
    client
        .call("x-relativity/session.refresh", params.clone())
        .await;
    client
        .next_notif_matching(2, |n| n["method"] == "x-relativity/session.historyChanged")
        .await;
    let page = client
        .call(
            "x-relativity/session.history",
            json!({"sessionId":sid,"afterSeq":initial["throughSeq"]}),
        )
        .await;
    assert_eq!(page["delta"], false);
    assert_eq!(page["messages"][0]["text"], "from official app");
    assert_eq!(page["messages"][1]["text"], "a".repeat(800));
    assert_eq!(page["messages"].as_array().unwrap().len(), 2);
    assert!(!client
        .buffered_notifs
        .iter()
        .any(|n| n["method"] == "session/update"));
    client
        .call("x-relativity/session.refresh", params.clone())
        .await;
    let unchanged = client
        .call("x-relativity/session.history", params.clone())
        .await;
    assert_eq!(unchanged, page);
    // Some ACP agents report usage after responding to session/load.
    hub.store.append_event(sid,"session/update",
        &json!({"sessionId":sid,"update":{"sessionUpdate":"usage_update","used":42,"size":100}}),4).unwrap();
    client
        .call("x-relativity/session.refresh", params.clone())
        .await;
    let with_usage = client
        .call("x-relativity/session.history", params.clone())
        .await;
    assert_eq!(with_usage["generation"], page["generation"]);
    assert_eq!(with_usage["usage"]["used"], 42);
    write(json!([user("incomplete")]), true);
    let id = client.send_rpc("session/load", params.clone()).await;
    assert!(client.wait_raw_response(id).await["error"].is_object());
    let kept = client
        .call("x-relativity/session.history", params.clone())
        .await;
    assert_eq!(kept, with_usage);
    write(json!([null]), false);
    let id = client.send_rpc("session/load", params.clone()).await;
    assert!(client.wait_raw_response(id).await["error"].is_object());
    assert_eq!(
        client
            .call("x-relativity/session.history", params.clone())
            .await,
        kept
    );
    write(json!([]), false);
    client.call("session/load", params.clone()).await;
    let cleared = client
        .call("x-relativity/session.history", params.clone())
        .await;
    assert_eq!(cleared["messages"], json!([]));
    assert!(cleared["generation"].as_i64() > page["throughSeq"].as_i64());
    let id = client
        .send_rpc(
            "session/prompt",
            json!({"sessionId":sid,"prompt":[{"type":"text","text":"reject"}]}),
        )
        .await;
    assert_eq!(
        client.wait_raw_response(id).await["error"]["message"],
        "rejected"
    );
    let corrected = client
        .call("x-relativity/session.history", json!({"sessionId":sid}))
        .await;
    assert_eq!(corrected["messages"], json!([]));
    server.abort();
}
