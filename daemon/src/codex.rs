use crate::acp::codec::RpcId;
use crate::acp::supervisor::{DownstreamEvent, ProcessKey, SupervisorError as Error};
use crate::harness::HarnessRegistry;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    path::PathBuf,
    sync::Arc,
    time::Duration,
};
use tokio::{
    net::UnixStream,
    sync::{mpsc, oneshot, Mutex},
    time::timeout,
};
use tokio_tungstenite::{client_async, tungstenite::Message, WebSocketStream};
use tracing::warn;

pub(crate) fn socket_path(env: &HashMap<String, String>) -> Option<PathBuf> {
    codex_home(env).map(|home| home.join("app-server-control/app-server-control.sock"))
}
fn codex_home(env: &HashMap<String, String>) -> Option<PathBuf> {
    env.get("CODEX_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("CODEX_HOME").map(PathBuf::from))
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".codex")))
}
type Result<T> = std::result::Result<T, Error>;
fn invalid(message: &str) -> Error {
    Error::Rpc {
        code: -32602,
        message: message.into(),
        data: None,
    }
}
fn str_field<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key]
        .as_str()
        .ok_or_else(|| invalid(&format!("Missing Codex field: {key}")))
}
struct Call {
    method: String,
    params: Value,
    reply: oneshot::Sender<Result<Value>>,
}

// One connection per host. Dropping it never shuts down the user's server.
#[derive(Clone, Default)]
pub(crate) struct Client(Arc<Mutex<Option<mpsc::Sender<Call>>>>);
impl Client {
    pub async fn disconnect(&self) {
        self.0.lock().await.take();
    }
    pub async fn call(
        &self,
        registry: &HarnessRegistry,
        events: &mpsc::UnboundedSender<DownstreamEvent>,
        method: &str,
        params: Value,
    ) -> Result<Value> {
        let spec = registry
            .get("codex")
            .filter(|s| s.enabled)
            .ok_or_else(|| Error::HarnessUnavailable("Codex is disabled".into()))?;
        let mut slot = self.0.lock().await;
        if slot.as_ref().is_none_or(|s| s.is_closed()) {
            let path =
                socket_path(&spec.env).ok_or_else(|| invalid("Missing CODEX_HOME and HOME"))?;
            let socket = timeout(Duration::from_secs(5), async {
                let stream = UnixStream::connect(&path).await.map_err(|e| {
                    Error::HarnessUnavailable(format!("Codex App Server {}: {e}", path.display()))
                })?;
                let (ws, _) = client_async("ws://localhost/", stream)
                    .await
                    .map_err(|e| Error::HarnessUnavailable(format!("Codex handshake: {e}")))?;
                Ok::<_, Error>(ws)
            })
            .await
            .map_err(|_| Error::TransportClosed)??;
            let (tx, rx) = mpsc::channel(64);
            let client = Connection {
                desktop_state: codex_home(&spec.env)
                    .ok_or_else(|| invalid("Missing Codex home"))?
                    .join(".codex-global-state.json"),
                socket,
                events: events.clone(),
                next: 0,
                models: vec![],
                threads: HashMap::new(),
                approvals: HashMap::new(),
            };
            tokio::spawn(client.run(rx));
            *slot = Some(tx);
        }
        let tx = slot.as_ref().ok_or(Error::TransportClosed)?.clone();
        drop(slot);
        let (reply, rx) = oneshot::channel();
        tx.send(Call {
            method: method.into(),
            params,
            reply,
        })
        .await
        .map_err(|_| Error::TransportClosed)?;
        match rx.await {
            Ok(Err(Error::TransportClosed)) | Err(_) => Err(Error::Rpc {
                code: -32002,
                message: "Codex App Server connection closed or timed out".into(),
                data: None,
            }),
            Ok(result) => result,
        }
    }
}

#[derive(Default)]
struct Thread {
    fresh: bool,
    turn: Option<String>,
    model: String,
    effort: String,
    streamed: HashSet<String>,
}
impl Thread {
    fn from_response(res: &Value) -> Self {
        Self {
            model: res["model"].as_str().unwrap_or_default().into(),
            effort: res["reasoningEffort"].as_str().unwrap_or_default().into(),
            ..Self::default()
        }
    }
}
struct Connection {
    desktop_state: PathBuf,
    socket: WebSocketStream<UnixStream>,
    events: mpsc::UnboundedSender<DownstreamEvent>,
    next: u64,
    models: Vec<Value>,
    threads: HashMap<String, Thread>,
    approvals: HashMap<String, (String, Value)>,
}
fn key() -> ProcessKey {
    ProcessKey {
        harness_id: "codex".into(),
        cwd: String::new(),
    }
}
impl Connection {
    async fn run(mut self, mut rx: mpsc::Receiver<Call>) {
        if let Err(e) = self.serve(&mut rx).await {
            warn!(error=%e,"Codex App Server disconnected");
        }
        rx.close();
        if self
            .events
            .send(DownstreamEvent::ProcessExited { process_key: key() })
            .is_err()
        {
            tracing::debug!("Hub dropped before Codex connection closed");
        }
    }
    async fn serve(&mut self, rx: &mut mpsc::Receiver<Call>) -> Result<()> {
        self.rpc(
            "initialize",
            json!({"capabilities":{"experimentalApi":true},"clientInfo":{"name":"relativityd","version":env!("CARGO_PKG_VERSION")}}),
        )
        .await?;
        self.send(json!({"method":"initialized"})).await?;
        match self.rpc("model/list", json!({})).await {
            Ok(models) => self.models = models["data"].as_array().cloned().unwrap_or_default(),
            Err(Error::Rpc { message, .. }) => warn!(%message,"Codex model list unavailable"),
            Err(e) => return Err(e),
        }
        loop {
            tokio::select! {
                call = rx.recv() => {
                    let Some(call) = call else { return Ok(()) };
                    let result = self.handle(&call.method, call.params).await;
                    let closed = matches!(result, Err(Error::TransportClosed));
                    if call.reply.send(result).is_err() {
                        tracing::debug!("Codex caller disconnected");
                    }
                    if closed { return Err(Error::TransportClosed); }
                }
                msg = self.receive() => self.event(msg?).await?,
            }
        }
    }
    async fn send(&mut self, value: Value) -> Result<()> {
        self.socket
            .send(Message::Text(value.to_string().into()))
            .await
            .map_err(|_| Error::TransportClosed)
    }
    async fn receive(&mut self) -> Result<Value> {
        loop {
            let frame = self
                .socket
                .next()
                .await
                .ok_or(Error::TransportClosed)?
                .map_err(|_| Error::TransportClosed)?;
            match frame {
                Message::Text(text) => {
                    return serde_json::from_str(&text).map_err(|_| Error::TransportClosed)
                }
                Message::Close(_) => return Err(Error::TransportClosed),
                Message::Ping(_) => self
                    .socket
                    .flush()
                    .await
                    .map_err(|_| Error::TransportClosed)?,
                _ => continue,
            }
        }
    }
    // Only RPC acknowledgments serialize. Turns run asynchronously, including turns
    // started in the CLI. Dispatch server notifications even while awaiting replies.
    async fn rpc(&mut self, method: &str, params: Value) -> Result<Value> {
        self.next += 1;
        let id = self.next;
        timeout(Duration::from_secs(30), async {
            self.send(json!({"id":id,"method":method,"params":params}))
                .await?;
            loop {
                let mut msg = self.receive().await?;
                if msg.get("method").is_some() {
                    // The creating RPC owns the workspace and scratch-session metadata.
                    if msg["method"] == "thread/started"
                        && matches!(method, "thread/start" | "thread/fork")
                    {
                        continue;
                    }
                    self.event(msg).await?;
                    continue;
                }
                if msg["id"] != id {
                    continue;
                }
                if let Some(err) = msg.get("error") {
                    return Err(Error::Rpc {
                        code: err["code"].as_i64().unwrap_or(-32603),
                        message: err["message"]
                            .as_str()
                            .unwrap_or("Codex request failed")
                            .into(),
                        data: err.get("data").cloned(),
                    });
                }
                return Ok(msg["result"].take());
            }
        })
        .await
        .map_err(|_| Error::TransportClosed)?
    }
    fn notify(&self, method: &str, params: Value) -> Result<()> {
        self.events
            .send(DownstreamEvent::Notification {
                process_key: key(),
                method: method.into(),
                params,
            })
            .map_err(|_| Error::TransportClosed)
    }
    fn update(&self, id: &str, update: Value) -> Result<()> {
        self.notify("session/update", json!({"sessionId":id,"update":update}))
    }
    fn state(&self, id: &str, state: &str) -> Result<()> {
        self.notify("codex/state", json!({"sessionId":id,"state":state}))
    }
    async fn resolve_projects(&mut self, sessions: &mut [Value]) -> Result<()> {
        let desktop = match tokio::fs::read(&self.desktop_state).await {
            Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|err| {
                tracing::warn!(%err,"Cannot parse Codex project assignments");
                Value::Null
            }),
            Err(err) => {
                if err.kind() != std::io::ErrorKind::NotFound {
                    tracing::warn!(%err,"Cannot read Codex project assignments");
                }
                Value::Null
            }
        };
        let mut projects = vec![];
        if sessions.iter().any(|s| s["projectId"].is_string()) {
            let mut cursor = Value::Null;
            loop {
                match self
                    .rpc("project/list", json!({"limit":100,"cursor":cursor}))
                    .await
                {
                    Ok(mut page) => {
                        if let Some(data) = page["data"].as_array_mut() {
                            projects.append(data);
                        }
                        if !page["nextCursor"].is_string() || page["nextCursor"] == cursor {
                            break;
                        }
                        cursor = page["nextCursor"].take();
                    }
                    Err(Error::Rpc { code, .. }) => {
                        tracing::debug!(code, "Project list unavailable");
                        break;
                    }
                    Err(err) => return Err(err),
                }
            }
        }
        assign_projects(sessions, &desktop, &Value::Array(projects));
        Ok(())
    }
    async fn handle(&mut self, method: &str, p: Value) -> Result<Value> {
        if method == "session/list" {
            let mut args =
                json!({"limit":100,"sourceKinds":["cli","vscode","appServer"],"modelProviders":[]});
            for name in ["cursor", "cwd"] {
                if let Some(value) = p.get(name) {
                    args[name] = value.clone();
                }
            }
            let list = self.rpc("thread/list", args).await?;
            let mut sessions: Vec<_> = list["data"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(summary)
                .collect();
            // A running thread can be visible to the CLI before it has a searchable rollout.
            if p["cursor"].is_null() {
                let loaded = self.rpc("thread/loaded/list", json!({})).await?;
                for id in loaded["data"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                {
                    if sessions.iter().any(|s| s["sessionId"] == id) {
                        continue;
                    }
                    let res = match self
                        .rpc("thread/read", json!({"threadId":id,"includeTurns":false}))
                        .await
                    {
                        Ok(read) => read,
                        Err(Error::Rpc { message, .. }) => {
                            tracing::debug!(%message,"Thread unloaded during discovery");
                            continue;
                        }
                        Err(e) => return Err(e),
                    };
                    if let Some(s) = summary(&res["thread"]) {
                        if p["cwd"].is_null() || s["cwd"] == p["cwd"] {
                            sessions.push(s);
                        }
                    }
                }
            }
            self.resolve_projects(&mut sessions).await?;
            return Ok(json!({"sessions":sessions,"nextCursor":list["nextCursor"]}));
        }
        if method == "approval" {
            let token = str_field(&p, "id")?;
            let (sid, id) = self
                .approvals
                .remove(token)
                .ok_or_else(|| invalid("Codex approval expired"))?;
            let decision = match p["result"]["outcome"]["optionId"].as_str() {
                Some("accept") => "accept",
                Some("decline") => "decline",
                _ => "cancel",
            };
            self.send(json!({"id":id,"result":{"decision":decision}}))
                .await?;
            return Ok(json!({"sessionId":sid}));
        }
        if method == "session/new" {
            let mut args = json!({"cwd":p["cwd"]});
            if let Some(dirs) = p.get("additionalDirectories") {
                args["config"] = json!({"sandbox_workspace_write":{"writable_roots":dirs}});
            }
            let response = self.rpc("thread/start", args).await?;
            let id = str_field(&response["thread"], "id")?;
            let state = Thread {
                fresh: true,
                ..Thread::from_response(&response)
            };
            let config = options(&state, &self.models);
            self.threads.insert(id.into(), state);
            return Ok(json!({"sessionId":id,"configOptions":config}));
        }
        let id = str_field(&p, "sessionId")?;
        match method {
            "session/older" => {
                let (items, cursor) = self.older(id, &p["cursor"]).await?;
                Ok(json!({"items":items,"cursor":cursor}))
            }
            "session/ensure" if self.threads.contains_key(id) => Ok(Value::Null),
            // Newly created threads have no rollout until the first turn.
            "session/load" | "session/resume" if self.threads.get(id).is_some_and(|t| t.fresh) => {
                let t = &self.threads[id];
                self.snapshot(id, json!({"sessionUpdate":"history_replace","items":[]}))
                    .await?;
                Ok(json!({"sessionId":id,"configOptions":options(t,&self.models)}))
            }
            "session/load" | "session/resume" | "session/ensure" => {
                let paged = method != "session/load" || p["paged"] == true;
                let res = self
                    .rpc("thread/resume", json!({"threadId":id,"excludeTurns":paged}))
                    .await?;
                if res["thread"]["id"] != id {
                    return Err(invalid("Codex resumed a different thread"));
                }
                let mut cursor = history_cursor(&res);
                if !paged {
                    let items = self.legacy_history(id, cursor).await?;
                    return self.attach(res, items, None).await;
                }
                // With excludeTurns the backwards cursor includes the newest item.
                // Older servers may still send inline turns with a continuation.
                let mut items = Vec::new();
                if paged && res["thread"]["turns"].as_array().is_some_and(Vec::is_empty) {
                    while let Some(anchor) = cursor {
                        (items, cursor) = self.older(id, &anchor).await?;
                        if !items.is_empty() {
                            break;
                        }
                    }
                }
                self.attach(res, items, cursor).await
            }
            "session/fork" => {
                let res = self.rpc("thread/fork", json!({"threadId":id})).await?;
                let cursor = history_cursor(&res);
                self.attach(res, vec![], cursor).await
            }
            "session/rename" => {
                self.rpc("thread/name/set", json!({"threadId":id,"name":p["title"]}))
                    .await
            }
            "session/close" => {
                if self.threads.contains_key(id) {
                    self.rpc("thread/unsubscribe", json!({"threadId":id}))
                        .await?;
                    self.threads.remove(id);
                }
                Ok(json!({}))
            }
            "session/cancel" => {
                let turn = self
                    .threads
                    .get(id)
                    .and_then(|t| t.turn.clone())
                    .ok_or_else(|| invalid("No active Codex turn"))?;
                self.rpc("turn/interrupt", json!({"threadId":id,"turnId":turn}))
                    .await
            }
            "session/prompt" => {
                let input = inputs(&p["prompt"])?;
                let t = self
                    .threads
                    .get(id)
                    .ok_or_else(|| invalid("Codex thread is not attached"))?;
                if let Some(turn) = &t.turn {
                    let args = json!({"threadId":id,"expectedTurnId":turn,"input":input});
                    self.rpc("turn/steer", args).await?;
                } else {
                    let mut args = json!({"threadId":id,"input":input});
                    if !t.model.is_empty() {
                        args["model"] = json!(t.model);
                    }
                    if !t.effort.is_empty() {
                        args["effort"] = json!(t.effort);
                    }
                    let ack = self.rpc("turn/start", args).await?;
                    if let Some(t) = self.threads.get_mut(id) {
                        t.turn = ack["turn"]["id"].as_str().map(String::from);
                    }
                    self.state(id, "running")?;
                }
                Ok(json!({"accepted":true}))
            }
            "session/set_config_option" => {
                let field = str_field(&p, "configId")?;
                let value = str_field(&p, "value")?;
                let t = self
                    .threads
                    .get_mut(id)
                    .ok_or_else(|| invalid("Codex thread is not attached"))?;
                let opts = options(t, &self.models);
                if !opts.iter().any(|o| {
                    o["id"] == field
                        && o["options"]
                            .as_array()
                            .is_some_and(|a| a.iter().any(|v| v["value"] == value))
                }) {
                    return Err(invalid("Invalid Codex model or effort"));
                }
                if field == "model" {
                    t.model = value.into();
                    t.effort = self
                        .models
                        .iter()
                        .find(|m| m["id"] == value)
                        .and_then(|m| m["defaultReasoningEffort"].as_str())
                        .unwrap_or_default()
                        .into();
                } else {
                    t.effort = value.into();
                }
                Ok(json!({"configOptions":options(t,&self.models)}))
            }
            _ => Err(invalid("Unsupported Codex operation")),
        }
    }
    async fn older(&mut self, id: &str, cursor: &Value) -> Result<(Vec<Value>, Option<Value>)> {
        let anchor = str_field(cursor, "anchor")?;
        let mut args = json!({"threadId":id,"cursor":anchor,"sortDirection":"desc","limit":30});
        let method = if cursor["items"] == true {
            "thread/items/list"
        } else {
            args["itemsView"] = json!("full");
            "thread/turns/list"
        };
        let page = self.rpc(method, args).await?;
        let mut items = vec![];
        let entries = page["data"]
            .as_array()
            .ok_or_else(|| invalid("Missing Codex history page"))?;
        for entry in entries.iter().rev() {
            if let Some(turn_items) = entry["items"].as_array() {
                for item in turn_items {
                    if let Some(update) = item_update(item, entry["id"].as_str())? {
                        items.push(update);
                    }
                }
            } else if let Some(update) = item_update(&entry["item"], entry["turnId"].as_str())? {
                items.push(update);
            }
        }
        if page["nextCursor"] == anchor {
            return Err(invalid("Repeated Codex history cursor"));
        }
        let next = page["nextCursor"]
            .as_str()
            .map(|s| json!({"anchor":s,"items":cursor["items"]}));
        Ok((items, next))
    }
    async fn legacy_history(&mut self, id: &str, mut cursor: Option<Value>) -> Result<Vec<Value>> {
        let mut pages = vec![];
        while let Some(anchor) = cursor {
            let (items, next) = self.older(id, &anchor).await?;
            cursor = next;
            pages.push(items);
        }
        Ok(pages.into_iter().rev().flatten().collect())
    }
    async fn snapshot(&self, id: &str, update: Value) -> Result<()> {
        let (reply, committed) = oneshot::channel();
        self.events
            .send(DownstreamEvent::NativeHistory {
                session_id: id.to_owned(),
                update,
                reply,
            })
            .map_err(|_| Error::TransportClosed)?;
        committed
            .await
            .map_err(|_| Error::TransportClosed)?
            .map_err(|err| Error::Rpc {
                code: err.code,
                message: err.message,
                data: err.data,
            })
    }
    async fn attach(
        &mut self,
        res: Value,
        mut items: Vec<Value>,
        cursor: Option<Value>,
    ) -> Result<Value> {
        let thread = &res["thread"];
        let id = str_field(thread, "id")?;
        let mut state = Thread::from_response(&res);
        let turns = thread["turns"]
            .as_array()
            .ok_or_else(|| invalid("Missing Codex turns"))?;
        for turn in turns {
            if turn["status"] == "inProgress" {
                state.turn = turn["id"].as_str().map(String::from);
            }
            for item in turn["items"]
                .as_array()
                .ok_or_else(|| invalid("Missing Codex turn items"))?
            {
                if let Some(update) = item_update(item, turn["id"].as_str())? {
                    items.push(update);
                }
            }
        }
        if turns.is_empty() && thread["status"]["type"] == "active" {
            let latest = self.rpc("thread/turns/list", json!({
                "threadId": id, "limit": 1, "sortDirection": "desc", "itemsView": "notLoaded"
            })).await?;
            let last = &latest["data"][0];
            if last["status"] == "inProgress" {
                state.turn = Some(str_field(last, "id")?.to_owned());
            }
        }
        let config = options(&state, &self.models);
        self.snapshot(
            id,
            json!({"sessionUpdate":"history_replace","items":items,"cursor":cursor}),
        )
        .await?;
        self.state(
            id,
            if state.turn.is_some() {
                "running"
            } else {
                "idle"
            },
        )?;
        self.threads.insert(id.into(), state);
        Ok(json!({"sessionId":id,"configOptions":config}))
    }
    async fn event(&mut self, msg: Value) -> Result<()> {
        let method = msg["method"].as_str().unwrap_or_default();
        let p = &msg["params"];
        let id = p["threadId"].as_str().unwrap_or_default();
        if let Some(request) = msg.get("id") {
            if self.threads.contains_key(id)
                && matches!(
                    method,
                    "item/commandExecution/requestApproval" | "item/fileChange/requestApproval"
                )
            {
                let token = uuid::Uuid::new_v4().to_string();
                self.approvals
                    .insert(token.clone(), (id.into(), request.clone()));
                let title = p["command"]
                    .as_str()
                    .or_else(|| p["reason"].as_str())
                    .unwrap_or(method);
                let params = json!({
                    "sessionId":id,
                    "toolCall":{"name":method,"title":title,"rawInput":p},
                    "options":[
                        {"optionId":"accept","name":"Allow once","kind":"allow_once"},
                        {"optionId":"decline","name":"Decline","kind":"reject_once"}
                    ]
                });
                self.events
                    .send(DownstreamEvent::ServerRequest {
                        process_key: key(),
                        id: RpcId::Str(token),
                        method: "session/request_permission".into(),
                        params,
                    })
                    .map_err(|_| Error::TransportClosed)?;
            } else {
                self.send(json!({"id":request,"error":{"code":-32601,"message":"Unsupported Codex request"}})).await?;
            }
            return Ok(());
        }
        if method == "thread/started" {
            if let Some(s) = summary(&p["thread"]) {
                self.notify("codex/discovered", s)?;
            }
            return Ok(());
        }
        let Some(t) = self.threads.get_mut(id) else {
            return Ok(());
        };
        match method {
            "turn/started" => {
                t.fresh = false;
                t.turn = p["turn"]["id"].as_str().map(str::to_owned);
                t.streamed.clear();
                self.state(id, "running")?;
            }
            "turn/completed" => {
                t.turn = None;
                t.streamed.clear();
                if let Some(message) = p["turn"]["error"]["message"].as_str() {
                    self.update(id, chunk("agent_message_chunk", message))?;
                }
                self.state(id, "idle")?;
            }
            "thread/name/updated" => self.update(
                id,
                json!({"sessionUpdate":"session_info_update","title":p["threadName"]}),
            )?,
            "thread/settings/updated" => {
                let s = &p["threadSettings"];
                if let Some(model) = s["model"].as_str() {
                    t.model = model.to_owned();
                }
                if let Some(e) = s["effort"].as_str() {
                    t.effort = e.to_owned();
                }
                let config = options(t, &self.models);
                self.notify("codex/config", json!({"sessionId":id,"options":config}))?;
            }
            "item/agentMessage/delta" | "item/reasoning/summaryTextDelta" | "item/plan/delta" => {
                if let Some(delta) = p["delta"].as_str() {
                    t.streamed
                        .insert(p["itemId"].as_str().unwrap_or_default().into());
                    let mut update = chunk(
                        if method == "item/agentMessage/delta" {
                            "agent_message_chunk"
                        } else {
                            "agent_thought_chunk"
                        },
                        delta,
                    );
                    update["itemId"] = p["itemId"].clone();
                    update["turnId"] = p["turnId"].as_str().or(t.turn.as_deref()).into();
                    self.update(id, update)?;
                }
            }
            "item/started" | "item/completed" => {
                let item = &p["item"];
                let item_id = item["id"].as_str().unwrap_or_default();
                let started = method == "item/started";
                if started {
                    match item["type"].as_str() {
                        Some("userMessage") => {
                            t.streamed.insert(item_id.into());
                        }
                        Some("agentMessage" | "reasoning" | "plan") => return Ok(()),
                        _ => {}
                    }
                }
                if let Some(mut update) =
                    item_update(item, p["turnId"].as_str().or(t.turn.as_deref()))?
                {
                    if !started {
                        update["complete"] = json!(true);
                    }
                    if !started && t.streamed.remove(item_id) {
                        // Final text replaces the streamed draft. Legacy readers already saw the chunks.
                        update["replaceDraft"] = json!(true);
                    }
                    self.update(id, update)?;
                }
            }
            "thread/tokenUsage/updated" => {
                let usage = &p["tokenUsage"];
                let update = json!({
                    "sessionUpdate":"usage_update",
                    "used":usage["last"]["totalTokens"],
                    "size":usage["modelContextWindow"]
                });
                self.update(id, update)?;
            }
            "serverRequest/resolved" => {
                let token = self
                    .approvals
                    .iter()
                    .find(|(_, (sid, rid))| sid == id && rid == &p["requestId"])
                    .map(|(k, _)| k.clone());
                if let Some(token) = token {
                    self.approvals.remove(&token);
                    self.notify("codex/resolved", json!({"sessionId":id,"token":token}))?;
                }
            }
            _ => {}
        }
        Ok(())
    }
}
// Some desktop versions store membership separately from thread/list. Never infer it from cwd.
fn assign_projects(sessions: &mut [Value], desktop: &Value, projects: &Value) {
    for session in sessions {
        let Some(id) = session["sessionId"].as_str() else {
            continue;
        };
        let assignment = &desktop["thread-project-assignments"][id];
        let local = &desktop["local-projects"];
        let project = if let Some(key) = session["projectId"].as_str().filter(|s| !s.is_empty()) {
            key
        } else {
            if desktop["projectless-thread-ids"]
                .as_array()
                .is_some_and(|ids| ids.contains(&session["sessionId"]))
                || assignment["projectKind"] != "local"
            {
                continue;
            }
            let Some(key) = assignment["projectId"].as_str().filter(|s| !s.is_empty()) else {
                continue;
            };
            if !local[key]["name"].is_string() {
                continue;
            }
            key
        };
        let name = projects
            .as_array()
            .into_iter()
            .flatten()
            .find(|p| p["id"] == project)
            .and_then(|p| p["name"].as_str())
            .or_else(|| local[project]["name"].as_str());
        let name = json!(name);
        session["projectId"] = json!(project);
        session["projectName"] = name;
    }
}

fn summary(thread: &Value) -> Option<Value> {
    if thread["ephemeral"] == true || thread["parentThreadId"].is_string() {
        return None;
    }
    let id = thread["id"].as_str()?;
    let cwd = thread["cwd"].as_str()?;
    let title = thread["name"]
        .as_str()
        .filter(|s| !s.is_empty())
        .or_else(|| thread["preview"].as_str())
        .unwrap_or_default()
        .chars()
        .take(120)
        .collect::<String>();
    let updated = thread["updatedAt"]
        .as_i64()
        .and_then(|t| chrono::DateTime::from_timestamp(t, 0))
        .map(|t| t.to_rfc3339());
    Some(
        json!({"sessionId":id,"cwd":cwd,"title":title,"updatedAt":updated,"projectId":thread["projectId"]}),
    )
}
fn options(t: &Thread, models: &[Value]) -> Vec<Value> {
    let mut choices = vec![];
    let mut efforts = vec![];
    for m in models {
        if m["hidden"] == true {
            continue;
        }
        if let Some(name) = m["id"].as_str() {
            choices.push(json!({"value":name,"name":m["displayName"].as_str().unwrap_or(name)}));
            if name == t.model {
                for option in m["supportedReasoningEfforts"]
                    .as_array()
                    .into_iter()
                    .flatten()
                {
                    if let Some(value) = option["reasoningEffort"].as_str() {
                        efforts.push(json!({"value":value,"name":value}));
                    }
                }
            }
        }
    }
    let mut result = vec![];
    for (id, name, current, values) in [
        ("model", "Model", &t.model, choices),
        ("reasoning_effort", "Reasoning effort", &t.effort, efforts),
    ] {
        if !values.is_empty() {
            result.push(json!({"id":id,"category":id,"name":name,"type":"select","currentValue":current,"options":values}));
        }
    }
    result
}
fn inputs(blocks: &Value) -> Result<Vec<Value>> {
    let blocks = blocks
        .as_array()
        .filter(|a| !a.is_empty())
        .ok_or_else(|| invalid("Empty prompt"))?;
    blocks
        .iter()
        .map(|block| match block["type"].as_str() {
            Some("text") => {
                let text = str_field(block, "text")?;
                Ok(json!({"type":"text","text":text,"text_elements":[]}))
            }
            Some("image") => {
                let mime = str_field(block, "mimeType")?;
                let data = str_field(block, "data")?;
                Ok(json!({"type":"image","url":format!("data:{mime};base64,{data}")}))
            }
            _ => Err(invalid("Codex supports text and image inputs only")),
        })
        .collect()
}
fn chunk(kind: &str, text: &str) -> Value {
    json!({"sessionUpdate":kind,"content":{"type":"text","text":text}})
}
fn history_cursor(res: &Value) -> Option<Value> {
    res["itemsBackwardsCursor"]
        .as_str()
        .or_else(|| res["turnsBackwardsCursor"].as_str())
        .map(|anchor| json!({"anchor":anchor,"items":res["itemsBackwardsCursor"].is_string()}))
}

fn item_update(item: &Value, turn: Option<&str>) -> Result<Option<Value>> {
    let kind = str_field(item, "type")?;
    let mut update = match kind {
        "agentMessage" => {
            let mut message = chunk("agent_message_chunk", str_field(item, "text")?);
            if let Some(questions) = item["questions"].as_array().filter(|q| !q.is_empty()) {
                message["questions"] = json!(questions);
            }
            message
        }
        "userMessage" => crate::workspace::attachment::user_message(
            item["content"]
                .as_array()
                .ok_or_else(|| invalid("Missing Codex message content"))?,
        ),
        "reasoning" => chunk(
            "agent_thought_chunk",
            &item["summary"]
                .as_array()
                .ok_or_else(|| invalid("Missing Codex message content"))?
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join("\n"),
        ),
        "plan" => chunk("agent_thought_chunk", str_field(item, "text")?),
        "commandExecution"
        | "fileChange"
        | "mcpToolCall"
        | "webSearch"
        | "dynamicToolCall"
        | "collabAgentToolCall" => {
            let status = match item["status"].as_str() {
                Some("failed" | "declined" | "cancelled") => "failed",
                Some("inProgress") => "in_progress",
                _ => "completed",
            };
            let title = item["command"]
                .as_str()
                .or_else(|| item["tool"].as_str())
                .or_else(|| item["query"].as_str())
                .unwrap_or(kind);
            let tool_kind = match kind {
                "commandExecution" => "execute",
                "fileChange" => "edit",
                _ => "other",
            };
            let mut update = json!({
                "sessionUpdate":"tool_call","toolCallId":str_field(item, "id")?,
                "name":kind,"kind":tool_kind,"title":title,"status":status,
                "rawInput":item["arguments"],
                "rawOutput":item.get("aggregatedOutput").or_else(||item.get("result"))
            });
            if let Some(changes) = item["changes"].as_array() {
                let diff = changes
                    .iter()
                    .filter_map(|c| {
                        Some(format!("{}\n{}", c["path"].as_str()?, c["diff"].as_str()?))
                    })
                    .collect::<Vec<_>>()
                    .join("\n");
                update["content"] = json!([{"type":"diff","newText":diff}]);
            }
            update
        }
        _ => return Ok(None),
    };
    update["itemId"] = item["id"].clone();
    update["turnId"] = turn.into();
    Ok(Some(update))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::sqlite::SqliteStore;

    #[test]
    fn async_questions_survive_live_and_native_history() {
        let dir = tempfile::tempdir().unwrap();
        let store = SqliteStore::open(&dir.path().join("history.db")).unwrap();
        store
            .sync_discovered_session("s", "codex", "/tmp", None, None)
            .unwrap();
        let questions = json!([{"title":"Choose","options":["A","B"]},{"title":"Why?"}]);
        let item = json!({"type":"agentMessage","id":"call_1","text":"Choose\n- A\n- B",
            "questions":questions});
        let update = item_update(&item, Some("turn")).unwrap().unwrap();
        store
            .append_event("s", "session/update", &json!({"update":update}), 10)
            .unwrap();
        let live = store.history("s", &json!({})).unwrap();
        assert_eq!(live["messages"][0]["questions"], questions);
        store
            .native_history("s", None, &json!({"items":[update]}))
            .unwrap();
        let page = store.history("s", &json!({})).unwrap();
        assert_eq!(page["messages"][0]["questions"], questions);
        assert_eq!(page["messages"][0]["text"], item["text"]);
    }

    #[test]
    fn input_images_survive_snapshots_and_are_scoped_to_the_message() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("history.db");
        let store = SqliteStore::open(&db).unwrap();
        store
            .sync_discovered_session("s", "codex", "/tmp", None, None)
            .unwrap();
        let legacy = "看图\n\n[Attachments: paste-20ED65BD-F7E3-47B2-BF3F-0061B2BCE164.png]";
        let item = json!({"type":"userMessage","id":"u","content":[
            {"type":"text","text":legacy},{"type":"image","url":"data:image/png;base64,YWJj"}]});
        let update = item_update(&item, Some("turn")).unwrap().unwrap();
        assert_eq!(update["content"]["text"], "看图");
        store
            .append_event("s", "session/update", &json!({"update":update}), 10)
            .unwrap();
        let live = store.history("s", &json!({})).unwrap();
        assert!(!live.to_string().contains("YWJj"));
        let key = live["messages"][0]["id"].as_str().unwrap();
        let path = live["messages"][0]["images"][0].as_str().unwrap();
        assert_eq!(
            store.input_image("s", key, path, 1).unwrap()["data"],
            "YmM="
        );
        let page = json!({"items":[update]});
        store.native_history("s", None, &page).unwrap();
        drop(store);
        let store = SqliteStore::open(&db).unwrap();
        assert_eq!(
            store.input_image("s", key, path, 0).unwrap()["data"],
            "YWJj"
        );
        assert!(store.input_image("other", key, path, 0).is_err());
        assert!(store.input_image("s", "other", path, 0).is_err());
        assert!(store.input_image("s", key, "/tmp/a.png", 0).is_err());
        store
            .native_history("s", None, &json!({"items":[]}))
            .unwrap();
        assert!(store.input_image("s", key, path, 0).is_err());
        let plain = json!({"type":"userMessage","content":[{"type":"text","text":legacy}]});
        assert_eq!(
            item_update(&plain, None).unwrap().unwrap()["content"]["text"],
            legacy
        );
    }

    #[test]
    fn project_assignments_are_explicit() {
        let desktop = json!({"local-projects":{"p":{"name":"Kernel"}},
            "thread-project-assignments":{"one":{"projectKind":"local","projectId":"p"}},
            "projectless-thread-ids":[]});
        let mut rows = vec![
            json!({"sessionId":"one","cwd":"/src"}),
            json!({"sessionId":"two","cwd":"/src"}),
        ];
        assign_projects(&mut rows, &desktop, &Value::Null);
        assert_eq!(rows[0]["projectName"], "Kernel");
        assert!(rows[1]["projectId"].is_null());
        let mut canonical = summary(&json!({"id":"one","cwd":"/src","projectId":"z"})).unwrap();
        assign_projects(
            std::slice::from_mut(&mut canonical),
            &desktop,
            &json!([{"id":"z","name":"IO"}]),
        );
        assert_eq!(canonical["projectName"], "IO");
    }
}
