mod actions;
mod inputs;
mod requests;
use crate::acp::codec::RpcId;
use crate::acp::supervisor::{DownstreamEvent, ProcessKey, SupervisorError as Error};
use crate::harness::HarnessRegistry;
use futures_util::{SinkExt, StreamExt};
pub(crate) use inputs::{prepare_inputs, upload_root};
use requests::{request_result, Request};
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
use tokio_tungstenite::{
    client_async_with_config,
    tungstenite::{protocol::WebSocketConfig, Message},
    WebSocketStream,
};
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
            let socket = open(&path).await?;
            let (tx, rx) = mpsc::channel(64);
            let desktop = codex_home(&spec.env)
                .ok_or_else(|| invalid("Missing Codex home"))?
                .join(".codex-global-state.json");
            tokio::spawn(run(path, desktop, events.clone(), socket, rx));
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
    generation: u64,
    turn: Option<String>,
    model: String,
    effort: String,
    streamed: HashSet<String>,
    live_output: HashMap<String, String>,
}
impl Thread {
    fn tool_progress(&mut self, method: &str, p: &Value) -> Option<Value> {
        let item = p["itemId"].as_str().filter(|s| !s.is_empty())?;
        let turn = p["turnId"].as_str()?;
        if self.turn.as_deref() != Some(turn) {
            return None;
        }
        let mut update = json!({"sessionUpdate":"tool_call_update","itemId":item,"toolCallId":item,"turnId":turn});
        match method {
            "item/fileChange/patchUpdated" => {
                update["content"] = diff_content(p["changes"].as_array()?)
            }
            "item/mcpToolCall/progress" => update["rawOutput"] = json!(p["message"].as_str()?),
            "item/commandExecution/outputDelta" | "item/fileChange/outputDelta" => {
                // Only retain a live tail. The completed item supplies the authoritative output.
                let delta = p["delta"].as_str()?;
                let output = self.live_output.entry(item.to_owned()).or_default();
                output.push_str(delta);
                if output.len() > 8192 {
                    let mut cut = output.len() - 8192;
                    while !output.is_char_boundary(cut) {
                        cut += 1;
                    }
                    *output = output[cut..].to_owned();
                }
                update["rawOutput"] = json!(output);
            }
            _ => return None,
        }
        Some(update)
    }

    fn from_response(res: &Value) -> Self {
        Self {
            model: res["model"].as_str().unwrap_or_default().into(),
            effort: res["reasoningEffort"].as_str().unwrap_or_default().into(),
            ..Self::default()
        }
    }
}
struct Outbound {
    message: Value,
    response: oneshot::Sender<Result<Value>>,
}

async fn pump(
    mut socket: WebSocketStream<UnixStream>,
    mut outbound: mpsc::Receiver<Outbound>,
    incoming: mpsc::Sender<Value>,
) -> Result<()> {
    let mut next = 0u64;
    let mut pending = HashMap::new();
    loop {
        tokio::select! {
            packet = outbound.recv() => {
                let Some(Outbound {mut message, response}) = packet else { return Ok(()) };
                if response.is_closed() {continue;}
                let request = message.get("method").is_some() && message.get("params").is_some();
                if request {
                    next += 1;
                    message["id"] = json!(next);
                }
                timeout(Duration::from_secs(10), socket.send(Message::Text(message.to_string().into())))
                    .await.map_err(|_|Error::TransportClosed)?.map_err(|_|Error::TransportClosed)?;
                if request {
                    pending.insert(next,response);
                    pending.retain(|_, reply| !reply.is_closed());
                } else if response.send(Ok(Value::Null)).is_err() {
                    tracing::debug!("Codex writer dropped");
                }
            }
            frame = socket.next() => match frame {
                Some(Ok(Message::Text(text))) => {
                    let mut msg:Value = serde_json::from_str(&text).map_err(|_|Error::TransportClosed)?;
                    if msg.get("method").is_some() {
                        incoming.try_send(msg).map_err(|_|Error::TransportClosed)?;
                    } else if let Some(reply) = msg["id"].as_u64().and_then(|id|pending.remove(&id)) {
                        let result = if let Some(err) = msg.get("error") {
                            Err(Error::Rpc {
                                code: err["code"].as_i64().unwrap_or(-32603),
                                message: err["message"].as_str().unwrap_or("Codex request failed").into(),
                                data: err.get("data").cloned(),
                            })
                        } else { Ok(msg["result"].take()) };
                        if reply.send(result).is_err() {tracing::debug!("Late Codex response");}
                    }
                }
                Some(Ok(Message::Ping(_))) => socket.flush().await.map_err(|_|Error::TransportClosed)?,
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => return Err(Error::TransportClosed),
                _ => {}
            }
        }
    }
}

struct Connection {
    desktop_state: PathBuf,
    outbound: mpsc::Sender<Outbound>,
    events: mpsc::UnboundedSender<DownstreamEvent>,
    identity: Value,
    models: Vec<Value>,
    threads: Mutex<HashMap<String, Thread>>,
    approvals: Mutex<HashMap<String, Request>>,
    loading: Mutex<HashMap<String, Vec<Value>>>,
}

fn key() -> ProcessKey {
    ProcessKey {
        harness_id: "codex".into(),
        cwd: String::new(),
        history_reader: false,
    }
}

async fn open(path: &std::path::Path) -> Result<WebSocketStream<UnixStream>> {
    timeout(Duration::from_secs(5), async {
        let stream = UnixStream::connect(path).await.map_err(|e| {
            Error::HarnessUnavailable(format!("Codex App Server {}: {e}", path.display()))
        })?;
        // Codex sends a whole history page, including inline images, in one frame.
        let mut config = WebSocketConfig::default();
        config.max_frame_size = config.max_message_size;
        client_async_with_config("ws://localhost/", stream, Some(config))
            .await
            .map(|(socket, _)| socket)
            .map_err(|e| Error::HarnessUnavailable(format!("Codex handshake: {e}")))
    })
    .await
    .map_err(|_| Error::TransportClosed)?
}

async fn run(
    path: PathBuf,
    desktop_state: PathBuf,
    events: mpsc::UnboundedSender<DownstreamEvent>,
    mut socket: WebSocketStream<UnixStream>,
    mut rx: mpsc::Receiver<Call>,
) {
    let mut restore = HashSet::new();
    loop {
        let (outbound, packets) = mpsc::channel(64);
        let (incoming, notifications) = mpsc::channel(256);
        let mut connection = Connection {
            desktop_state: desktop_state.clone(),
            outbound,
            events: events.clone(),
            identity: Value::Null,
            models: vec![],
            threads: Mutex::default(),
            approvals: Mutex::default(),
            loading: Mutex::default(),
        };
        let result = {
            let serving = connection.serve(&mut rx, notifications, &restore);
            tokio::pin!(serving);
            tokio::select! {
                // Drain replies already received before EOF. Never resend a mutation.
                result=pump(socket,packets,incoming)=>serving.await.and(result),
                result=&mut serving=>result,
            }
        };
        if let Err(error) = result {
            warn!(%error,"Codex App Server disconnected");
        }
        for (token, Request { thread: id, .. }) in connection.approvals.into_inner() {
            if events
                .send(DownstreamEvent::Notification {
                    process_key: key(),
                    method: "codex/resolved".into(),
                    params: json!({"sessionId":id,"token":token,"disconnected":true}),
                })
                .is_err()
            {
                return;
            }
        }
        if rx.is_closed() {
            return;
        }
        if !connection.identity.is_null() {
            restore = connection.threads.into_inner().into_keys().collect();
        }
        if restore.is_empty() {
            return;
        }
        let mut delay = 1;
        let retry = |seconds| {
            let path = &path;
            async move {
                tokio::time::sleep(Duration::from_secs(seconds)).await;
                open(path).await
            }
        };
        let mut reconnect = Box::pin(retry(delay));
        loop {
            tokio::select! {
                call=rx.recv()=> {
                    let Some(call)=call else{return};
                    if call.reply.send(Err(Error::TransportClosed)).is_err(){tracing::debug!("Codex caller disconnected");}
                }
                result=&mut reconnect=>match result {
                    Ok(ws)=>{socket=ws;break;}
                    Err(error)=>{warn!(%error,"Cannot reconnect to Codex");delay=(delay*2).min(30);reconnect.set(retry(delay));}
                }
            }
        }
    }
}

impl Connection {
    async fn serve(
        &mut self,
        rx: &mut mpsc::Receiver<Call>,
        mut notifications: mpsc::Receiver<Value>,
        restore: &HashSet<String>,
    ) -> Result<()> {
        self.identity=self.rpc("initialize",json!({"capabilities":{"experimentalApi":true},"clientInfo":{"name":"relativityd","version":env!("CARGO_PKG_VERSION")}})).await?;
        self.send(json!({"method":"initialized"})).await?;
        let mut cursor = Value::Null;
        let mut seen = HashSet::new();
        loop {
            let args = if cursor.is_null() {
                json!({})
            } else {
                json!({"cursor":cursor})
            };
            match self.rpc("model/list", args).await {
                Ok(mut page) => {
                    if let Some(data) = page["data"].as_array_mut() {
                        self.models.append(data);
                    }
                    let Some(next) = page["nextCursor"].as_str() else {
                        break;
                    };
                    if !seen.insert(next.to_string()) {
                        break;
                    }
                    cursor = json!(next);
                }
                Err(Error::Rpc { message, .. }) => {
                    warn!(%message,"Codex model list unavailable");
                    break;
                }
                Err(error) => return Err(error),
            }
        }
        let mut calls = futures_util::stream::FuturesUnordered::new();
        let mut gates = HashMap::new();
        for id in restore {
            let (reply, _) = oneshot::channel();
            let gate = Arc::new(Mutex::new(()));
            gates.insert(id.clone(), Arc::downgrade(&gate));
            calls.push(self.dispatch(
                Call {
                    method: "session/resume".into(),
                    params: json!({"sessionId":id}),
                    reply,
                },
                Some(gate),
            ));
        }
        loop {
            tokio::select! {
                call=rx.recv(), if calls.len()<64=>{
                    let Some(call)=call else{return Ok(())};
                    gates.retain(|_,gate|gate.strong_count()>0);
                    let key = match call.method.as_str() {
                        "approval" => call.params["id"].as_str(),
                        "session/older" | "session/cancel" => None,
                        _ => call.params["sessionId"].as_str(),
                    };
                    let gate=key.map(|id|{
                        let gate=gates.get(id).and_then(std::sync::Weak::upgrade).unwrap_or_default();
                        gates.insert(id.to_owned(),Arc::downgrade(&gate));
                        gate
                    });
                    calls.push(self.dispatch(call,gate));
                }
                Some(())=calls.next(),if !calls.is_empty()=>{}
                msg=notifications.recv()=>{
                    let Some(msg)=msg else {
                        while calls.next().await.is_some() {}
                        return Err(Error::TransportClosed);
                    };
                    let id=msg["params"]["threadId"].as_str().unwrap_or_default();
                    if let Some(buffer)=self.loading.lock().await.get_mut(id) {
                        buffer.push(msg);
                        continue;
                    }
                    self.event(msg).await?;
                }
            }
        }
    }

    async fn dispatch(&self, call: Call, gate: Option<Arc<Mutex<()>>>) {
        let _guard = match gate {
            Some(lock) => Some(lock.lock_owned().await),
            None => None,
        };
        let id = call.params["sessionId"]
            .as_str()
            .unwrap_or_default()
            .to_owned();
        let loading = matches!(
            call.method.as_str(),
            "session/resume" | "session/load" | "session/ensure"
        );
        if loading {
            self.loading.lock().await.insert(id.clone(), vec![]);
        }
        let result = self.handle(&call.method, call.params).await;
        if loading {
            let buffered = self.loading.lock().await.remove(&id).unwrap_or_default();
            for msg in buffered {
                if let Err(error) = self.event(msg).await {
                    warn!(%error,"Codex replay failed");
                }
            }
        }
        if let Err(Err(error)) = call.reply.send(result) {
            warn!(%error,"Codex background call failed");
        }
    }

    async fn send(&self, message: Value) -> Result<Value> {
        let (response, reply) = oneshot::channel();
        self.outbound
            .send(Outbound { message, response })
            .await
            .map_err(|_| Error::TransportClosed)?;
        reply.await.map_err(|_| Error::TransportClosed)?
    }
    async fn rpc(&self, method: &str, params: Value) -> Result<Value> {
        timeout(
            Duration::from_secs(30),
            self.send(json!({"method":method,"params":params})),
        )
        .await
        .map_err(|_| Error::Rpc {
            code: -32002,
            message: format!("Codex {method} timed out"),
            data: None,
        })?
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
    async fn resolve_projects(&self, sessions: &mut [Value]) -> Result<()> {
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
    async fn edit_queue_input(&self, id: &str, key: &str, text: &str) -> Result<Value> {
        let mut cursor = Value::Null;
        let mut seen = HashSet::new();
        loop {
            let mut page = self
                .rpc(
                    "thread/queue/list",
                    json!({"threadId":id,"cursor":cursor,"limit":50}),
                )
                .await?;
            for row in page["data"].as_array_mut().into_iter().flatten() {
                if row["id"] != key {
                    continue;
                }
                let mut input = row["input"].take();
                let mut texts = input
                    .as_array_mut()
                    .into_iter()
                    .flatten()
                    .filter(|block| block["type"] == "text");
                let first = texts.next();
                if texts.next().is_some()
                    || first.as_ref().is_some_and(|block| {
                        block["text_elements"]
                            .as_array()
                            .is_some_and(|a| !a.is_empty())
                    })
                {
                    return Err(invalid(
                        "Editing structured text would change its formatting",
                    ));
                }
                if let Some(block) = first {
                    block["text"] = json!(text);
                } else {
                    input
                        .as_array_mut()
                        .ok_or_else(|| invalid("Missing queued input"))?
                        .insert(0, json!({"type":"text","text":text,"text_elements":[]}));
                }
                return Ok(input);
            }
            let Some(next) = page["nextCursor"].as_str() else {
                return Err(invalid("Queued message no longer exists"));
            };
            if !seen.insert(next.to_owned()) {
                return Err(invalid("Repeated queue cursor"));
            }
            cursor = json!(next);
        }
    }
    // Resolve host-controlled selectors against current inventory before any mutation.
    async fn resolve_action(&self, action: &str, p: &Value, args: &mut Value) -> Result<()> {
        let cwd = &p["cwd"];
        match action {
            "remoteClients" => {
                let status = self.rpc("remoteControl/status/read", Value::Null).await?;
                args["environmentId"] = json!(status["environmentId"]
                    .as_str()
                    .filter(|id| !id.is_empty())
                    .ok_or_else(|| invalid("Remote control has no active environment"))?);
            }
            "enableSkill" | "disableSkill" => {
                let list = self.rpc("skills/list", json!({"cwds":[cwd]})).await?;
                if !list["data"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .flat_map(|group| group["skills"].as_array().into_iter().flatten())
                    .any(|skill| skill["path"] == args["path"])
                {
                    return Err(invalid("Skill unavailable in this workspace"));
                }
            }
            "selectVoice" => {
                let list = self.rpc("account/voiceSettings/read", json!({})).await?;
                if !list["voices"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .any(|option| option["voice"] == args["voice"])
                {
                    return Err(invalid("Voice unavailable for this account"));
                }
            }
            "defaultProvider" => {
                let list = self.rpc("modelProvider/list", json!({})).await?;
                if list["canChangeDefault"] != true
                    || !list["data"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .any(|provider| provider["id"] == args["providerId"])
                {
                    return Err(invalid(
                        "Default provider cannot be changed to this selection",
                    ));
                }
            }
            "pluginDetails" | "installedPluginDetails" => {
                let id = str_field(p, "key")?;
                let rpc = if action == "pluginDetails" {
                    "plugin/list"
                } else {
                    "plugin/installed"
                };
                let catalog = self.rpc(rpc, json!({"cwds":[cwd]})).await?;
                for group in catalog["marketplaces"].as_array().into_iter().flatten() {
                    if let Some(plugin) = group["plugins"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .find(|item| item["id"] == id)
                    {
                        args["pluginName"] = json!(str_field(plugin, "name")?);
                        if let Some(path) = group["path"].as_str() {
                            args["marketplacePath"] = json!(path);
                        } else {
                            args["remoteMarketplaceName"] = json!(str_field(group, "name")?);
                        }
                        return Ok(());
                    }
                }
                return Err(invalid("Plugin unavailable in this workspace"));
            }
            _ => {}
        }
        Ok(())
    }
    async fn handle(&self, method: &str, p: Value) -> Result<Value> {
        if method == "codex/capabilities" {
            return Ok(
                json!({"userAgent":self.identity["userAgent"],"experimentalApi":true,"models":self.models}),
            );
        }
        if method == "codex/action" {
            let id = str_field(&p, "sessionId")?;
            let action = str_field(&p, "action")?;
            let (rpc, mut args) = actions::operation(action, id, str_field(&p, "cwd")?, &p)?;
            self.resolve_action(action, &p, &mut args).await?;
            if action == "editQueued" {
                args["input"] = self
                    .edit_queue_input(
                        id,
                        str_field(&args, "queuedSubmissionId")?,
                        str_field(&p, "text")?,
                    )
                    .await?;
            }
            if matches!(action, "archive" | "revert" | "review") {
                let read = self
                    .rpc("thread/read", json!({"threadId":id,"includeTurns":false}))
                    .await?;
                if !matches!(
                    read["thread"]["status"]["type"].as_str(),
                    Some("idle" | "notLoaded")
                ) {
                    return Err(invalid("Wait until the turn finishes"));
                }
                if action == "revert" {
                    let page=self.rpc("thread/turns/list",json!({"threadId":id,"limit":1,"sortDirection":"desc","itemsView":"notLoaded"})).await?;
                    if page["data"][0]["id"] != args["beforeTurnId"] {
                        return Err(invalid(
                            "History changed. Reload the conversation before reverting",
                        ));
                    }
                }
            }
            if matches!(action, "setModel" | "setTurnModel")
                && !self
                    .models
                    .iter()
                    .any(|m| m["id"] == args["model"] && m["hidden"] != true)
            {
                return Err(invalid("Unknown Codex model"));
            }
            if action == "setTurnModel" {
                let turn = self
                    .threads
                    .lock()
                    .await
                    .get(id)
                    .and_then(|thread| thread.turn.clone())
                    .ok_or_else(|| invalid("No active Codex turn"))?;
                args["turnId"] = json!(turn);
            }
            let result = self.rpc(rpc, args).await.map_err(|error| match error {
                Error::Rpc { code: -32601, .. } => Error::Rpc {
                    code: -32601,
                    message: format!("This Codex host does not support {rpc}"),
                    data: None,
                },
                other => other,
            })?;
            match action {
                "search" => {
                    for matched in result["data"].as_array().into_iter().flatten() {
                        if let Some(row) = summary(&matched["thread"]) {
                            self.notify("codex/discovered", row)?;
                        }
                    }
                }
                "archive" => {
                    self.threads.lock().await.remove(id);
                }
                "restore" => {
                    if let Some(row) = summary(&result["thread"]) {
                        self.notify("codex/discovered", row)?;
                    }
                }
                "setModel" => {
                    if let Some(t) = self.threads.lock().await.get_mut(id) {
                        t.model = str_field(&p, "key")?.to_owned();
                        t.effort.clear();
                        self.notify(
                            "codex/config",
                            json!({"sessionId":id,"options":options(t,&self.models)}),
                        )?;
                    }
                }
                "setTurnModel" if result["status"] != "applied" => {
                    return Err(invalid("The active turn is no longer available"))
                }
                "enableSkill" | "disableSkill"
                    if result["effectiveEnabled"] != (action == "enableSkill") =>
                {
                    return Err(invalid("Host policy prevented the requested skill change"))
                }
                "stopTerminal" if result["terminated"] == false => {
                    return Err(invalid("Terminal was not stopped"))
                }
                _ => {}
            }
            return Ok(actions::display(action, &result));
        }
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
                let mut cursor = Value::Null;
                let mut seen = HashSet::new();
                loop {
                    let query = if cursor.is_null() {
                        json!({})
                    } else {
                        json!({"cursor":cursor})
                    };
                    let loaded = self.rpc("thread/loaded/list", query).await?;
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
                    let Some(next) = loaded["nextCursor"].as_str() else {
                        break;
                    };
                    if !seen.insert(next.to_owned()) {
                        return Err(invalid("Repeated loaded thread cursor"));
                    }
                    cursor = json!(next);
                }
            }
            self.resolve_projects(&mut sessions).await?;
            return Ok(json!({"sessions":sessions,"nextCursor":list["nextCursor"]}));
        }
        if method == "approval" {
            let token = str_field(&p, "id")?;
            let request = self
                .approvals
                .lock()
                .await
                .get(token)
                .cloned()
                .ok_or_else(|| invalid("Codex approval expired"))?;
            let sid = request.thread;
            let choice = p["result"]["outcome"]["optionId"]
                .as_str()
                .unwrap_or("cancel");
            let result = request_result(&request.method, &request.params, choice, &p["answers"])?;
            self.send(json!({"id":request.id,"result":result})).await?;
            self.approvals.lock().await.remove(token);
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
            self.threads.lock().await.insert(id.into(), state);
            return Ok(json!({"sessionId":id,"configOptions":config}));
        }
        let id = str_field(&p, "sessionId")?;
        match method {
            "session/older" => {
                let (items, cursor) = self.older(id, &p["cursor"]).await?;
                Ok(json!({"items":items,"cursor":cursor}))
            }
            "session/ensure" if self.threads.lock().await.contains_key(id) => Ok(Value::Null),
            // Newly created threads have no rollout until the first turn.
            "session/load" | "session/resume"
                if self.threads.lock().await.get(id).is_some_and(|t| t.fresh) =>
            {
                let config = options(&self.threads.lock().await[id], &self.models);
                self.snapshot(id, json!({"sessionUpdate":"history_replace","items":[]}))
                    .await?;
                Ok(json!({"sessionId":id,"configOptions":config}))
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
                if self.threads.lock().await.contains_key(id) {
                    self.rpc("thread/unsubscribe", json!({"threadId":id}))
                        .await?;
                    self.threads.lock().await.remove(id);
                }
                Ok(json!({}))
            }
            "session/cancel" => {
                let turn = self
                    .threads
                    .lock()
                    .await
                    .get(id)
                    .and_then(|t| t.turn.clone())
                    .ok_or_else(|| invalid("No active Codex turn"))?;
                self.rpc("turn/interrupt", json!({"threadId":id,"turnId":turn}))
                    .await
            }
            "session/prompt" => {
                let input = p["input"]
                    .as_array()
                    .filter(|v| !v.is_empty())
                    .ok_or_else(|| invalid("Missing prepared Codex input"))?;
                let threads = self.threads.lock().await;
                let t = threads
                    .get(id)
                    .ok_or_else(|| invalid("Codex thread is not attached"))?;
                if let Some(turn) = &t.turn {
                    let args = json!({"threadId":id,"expectedTurnId":turn,"input":input});
                    drop(threads);
                    self.rpc("turn/steer", args).await?;
                } else {
                    let mut args = json!({"threadId":id,"input":input});
                    if !t.model.is_empty() {
                        args["model"] = json!(t.model);
                    }
                    if !t.effort.is_empty() {
                        args["effort"] = json!(t.effort);
                    }
                    let generation = t.generation;
                    drop(threads);
                    let ack = self.rpc("turn/start", args).await?;
                    if let Some(t) = self
                        .threads
                        .lock()
                        .await
                        .get_mut(id)
                        .filter(|t| t.generation == generation)
                    {
                        t.turn = ack["turn"]["id"].as_str().map(String::from);
                        self.state(id, "running")?;
                    }
                }
                Ok(json!({"accepted":true}))
            }
            "session/set_config_option" => {
                let field = str_field(&p, "configId")?;
                let value = str_field(&p, "value")?;
                let mut threads = self.threads.lock().await;
                let t = threads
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
                let setting = if field == "model" { "model" } else { "effort" };
                drop(threads);
                let result = self
                    .rpc(
                        "thread/settings/update",
                        json!({"threadId":id,(setting):value}),
                    )
                    .await;
                match result {
                    Err(Error::Rpc { code: -32601, .. }) => {
                        warn!("Host lacks persistent settings, applying to future turns locally")
                    }
                    other => {
                        other?;
                    }
                }
                let mut threads = self.threads.lock().await;
                let t = threads
                    .get_mut(id)
                    .ok_or_else(|| invalid("Codex thread detached while saving settings"))?;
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
    async fn older(&self, id: &str, cursor: &Value) -> Result<(Vec<Value>, Option<Value>)> {
        let anchor = str_field(cursor, "anchor")?;
        let mut args = json!({"threadId":id,"cursor":anchor,"sortDirection":"desc","limit":6});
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
    async fn legacy_history(&self, id: &str, mut cursor: Option<Value>) -> Result<Vec<Value>> {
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
        &self,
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
        self.threads.lock().await.insert(id.into(), state);
        Ok(json!({"sessionId":id,"configOptions":config}))
    }
    async fn event(&self, msg: Value) -> Result<()> {
        let method = msg["method"].as_str().unwrap_or_default();
        let p = &msg["params"];
        let id = p["threadId"]
            .as_str()
            .or_else(|| p["conversationId"].as_str())
            .unwrap_or_default();
        if let Some(request) = msg.get("id") {
            if self.threads.lock().await.contains_key(id)
                && (method != "mcpServer/elicitation/request" || p["mode"] == "form")
                && matches!(
                    method,
                    "item/commandExecution/requestApproval"
                        | "item/fileChange/requestApproval"
                        | "item/tool/requestUserInput"
                        | "item/permissions/requestApproval"
                        | "execCommandApproval"
                        | "applyPatchApproval"
                        | "mcpServer/elicitation/request"
                )
            {
                let token = uuid::Uuid::new_v4().to_string();
                self.approvals.lock().await.insert(
                    token.clone(),
                    Request {
                        thread: id.into(),
                        id: request.clone(),
                        method: method.into(),
                        params: p.clone(),
                    },
                );
                let title = p["command"]
                    .as_str()
                    .or_else(|| p["reason"].as_str())
                    .or_else(|| p["questions"][0]["question"].as_str())
                    .or_else(|| p["message"].as_str())
                    .unwrap_or(method);
                let mut visible = p.clone();
                if let Some(map) = visible.as_object_mut() {
                    map.remove("_meta");
                }
                let params = json!({
                    "sessionId":id,
                    "toolCall":{"name":method,"title":title,"rawInput":visible},
                    "options":requests::request_options(method,p)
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
        let mut threads = self.threads.lock().await;
        let Some(t) = threads.get_mut(id) else {
            return Ok(());
        };
        match method {
            "turn/started" => {
                t.generation += 1;
                t.fresh = false;
                t.turn = p["turn"]["id"].as_str().map(str::to_owned);
                t.streamed.clear();
                t.live_output.clear();
                self.state(id, "running")?;
            }
            "turn/completed" => {
                if let (Some(current), Some(done)) = (t.turn.as_deref(), p["turn"]["id"].as_str()) {
                    if current != done {
                        return Ok(());
                    }
                }
                t.generation += 1;
                t.turn = None;
                t.streamed.clear();
                t.live_output.clear();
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
                if let Some(e) = s.get("effort") {
                    t.effort = e.as_str().unwrap_or_default().to_owned();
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
            "item/fileChange/patchUpdated"
            | "item/mcpToolCall/progress"
            | "item/commandExecution/outputDelta"
            | "item/fileChange/outputDelta" => {
                if let Some(update) = t.tool_progress(method, p) {
                    self.update(id, update)?;
                }
            }
            "item/started" | "item/completed" => {
                let item = &p["item"];
                let item_id = item["id"].as_str().unwrap_or_default();
                let started = method == "item/started";
                if !started {
                    t.live_output.remove(item_id);
                }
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
            "hook/started"
            | "hook/completed"
            | "item/autoApprovalReview/started"
            | "item/autoApprovalReview/completed"
            | "autoApprovalReview/strictReviewRequired"
            | "warning"
            | "guardianWarning"
            | "error"
            | "model/rerouted"
            | "thread/goal/updated"
            | "thread/goal/cleared" => {
                if let (Some(turn), Some(current)) = (p["turnId"].as_str(), t.turn.as_deref()) {
                    if turn != current {
                        return Ok(());
                    }
                }
                if let Some(update) = activity(method, p) {
                    self.update(id, update)?;
                }
            }
            "turn/plan/updated" | "turn/diff/updated" => {
                let diff = method == "turn/diff/updated";
                let key = format!("relativity:{method}");
                let mut update = json!({"sessionUpdate":"tool_call","toolCallId":key,"itemId":key,
                    "turnId":p["turnId"],"name":method,"kind":if diff{"edit"}else{"other"},
                    "title":if diff{"Changes"}else{"Plan"},"status":"completed"});
                if diff {
                    update["content"] = json!([{"type":"diff","newText":p["diff"]}]);
                } else {
                    let steps = p["plan"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|entry| {
                            Some(format!(
                                "{} · {}",
                                entry["status"].as_str()?,
                                entry["step"].as_str()?
                            ))
                        })
                        .collect::<Vec<_>>();
                    update["rawOutput"] = json!(steps.join("\n"));
                }
                self.update(id, update)?;
            }
            "thread/status/changed" if p["status"]["type"] == "idle" && t.turn.is_none() => {
                self.state(id, "idle")?
            }
            "thread/closed" | "thread/archived" | "thread/deleted" => {
                threads.remove(id);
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
                let mut approvals = self.approvals.lock().await;
                let token = approvals
                    .iter()
                    .find(|(_, request)| request.thread == id && request.id == p["requestId"])
                    .map(|(k, _)| k.clone());
                if let Some(token) = token {
                    approvals.remove(&token);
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
fn chunk(kind: &str, text: &str) -> Value {
    json!({"sessionUpdate":kind,"content":{"type":"text","text":text}})
}
fn history_cursor(res: &Value) -> Option<Value> {
    res["itemsBackwardsCursor"]
        .as_str()
        .or_else(|| res["turnsBackwardsCursor"].as_str())
        .map(|anchor| json!({"anchor":anchor,"items":res["itemsBackwardsCursor"].is_string()}))
}

fn diff_content(changes: &[Value]) -> Value {
    let diff = changes
        .iter()
        .filter_map(|c| Some(format!("{}\n{}", c["path"].as_str()?, c["diff"].as_str()?)))
        .collect::<Vec<_>>()
        .join("\n");
    json!([{"type":"diff","newText":diff}])
}

// Project only display fields. Hook entries and approval actions can contain private input.
fn activity(method: &str, p: &Value) -> Option<Value> {
    let mut status = "completed";
    let mut key = format!("relativity:{method}");
    let (title, detail) = match method {
        "hook/started" | "hook/completed" => {
            let run = &p["run"];
            key = format!("relativity:hook:{}", run["id"].as_str()?);
            let state = run["status"].as_str()?;
            status = match state {
                "running" => "in_progress",
                "completed" => "completed",
                "blocked" | "failed" | "stopped" => "failed",
                _ => return None,
            };
            ("Hook", format!("{} · {state}", run["eventName"].as_str()?))
        }
        "item/autoApprovalReview/started" | "item/autoApprovalReview/completed" => {
            key = format!("relativity:review:{}", p["reviewId"].as_str()?);
            let state = p["review"]["status"].as_str()?;
            status = match state {
                "inProgress" => "in_progress",
                "approved" => "completed",
                "denied" | "timedOut" | "aborted" => "failed",
                _ => return None,
            };
            ("Approval review", state.to_owned())
        }
        "autoApprovalReview/strictReviewRequired" => {
            ("Approval review", "Strict review required".into())
        }
        "model/rerouted" => (
            "Model rerouted",
            format!("{} → {}", p["fromModel"].as_str()?, p["toModel"].as_str()?),
        ),
        "warning" | "guardianWarning" => {
            key.push_str(&uuid::Uuid::new_v4().to_string());
            (
                if method == "warning" {
                    "Warning"
                } else {
                    "Guardian warning"
                },
                p["message"].as_str()?.to_owned(),
            )
        }
        // Non-retryable errors are carried by turn/completed.
        "error" if p["willRetry"] == true => {
            ("Retrying", p["error"]["message"].as_str()?.to_owned())
        }
        "thread/goal/updated" => (
            "Goal",
            format!(
                "{} · {}",
                p["goal"]["status"].as_str()?,
                p["goal"]["objective"].as_str()?
            ),
        ),
        "thread/goal/cleared" => ("Goal", "Goal cleared".into()),
        _ => return None,
    };
    Some(
        json!({"sessionUpdate":"tool_call","toolCallId":key,"itemId":key,"turnId":p["turnId"],
        "name":method,"kind":"other","status":status,"title":title,"rawOutput":detail}),
    )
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
                update["content"] = diff_content(changes);
            }
            update
        }
        _ => {
            // Keep unknown items visible without persisting opaque server payloads.
            let title = match kind {
                "hookPrompt" => "Hook prompt",
                "functionCallOutput" => item["name"].as_str().unwrap_or("Function output"),
                "subAgentActivity" => item["agentPath"].as_str().unwrap_or("Subagent"),
                "imageView" => item["path"].as_str().unwrap_or("View image"),
                "sleep" => "Wait",
                "imageGeneration" => "Generate image",
                "enteredReviewMode" => "Review started",
                "exitedReviewMode" => "Review finished",
                "contextCompaction" => "Context compacted",
                _ => "Unsupported Codex item",
            };
            let detail = match kind {
                "enteredReviewMode" | "exitedReviewMode" => item["review"].as_str(),
                "subAgentActivity" => item["agentThreadId"].as_str(),
                "functionCallOutput" => item["output"].as_str(),
                _ => None,
            };
            json!({"sessionUpdate":"tool_call","toolCallId":item["id"],"name":kind,"kind":"other","title":title,"status":"completed","rawOutput":detail})
        }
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
#[cfg(test)]
mod native_contract {
    use super::*;

    #[test]
    fn document_input_preserves_bytes_and_rejects_untrusted_paths() {
        let root = tempfile::tempdir().unwrap();
        let scoped = upload_root(root.path(), "session").unwrap();
        assert!(upload_root(root.path(), "../other").is_err());
        let blocks = json!([{"type":"resource","resource":{"uri":"file:///研究 记录.pdf","mimeType":"application/pdf","blob":"AAH/"}}]);
        let prepared = prepare_inputs(&blocks, &scoped).unwrap();
        let text = prepared.input[0]["text"].as_str().unwrap();
        let path = text
            .split("](<")
            .nth(1)
            .unwrap()
            .split(">)")
            .next()
            .unwrap();
        assert!(std::path::Path::new(path).starts_with(&scoped));
        assert_eq!(std::fs::read(path).unwrap(), [0, 1, 255]);
        assert!(!text.contains("AAH/"));
        let read = crate::workspace::attachment::chunk(
            root.path(),
            std::iter::once(scoped.as_path()),
            text,
            path,
            None,
            0,
        )
        .unwrap();
        assert_eq!(read["data"], "AAH/");
        let other = upload_root(root.path(), "other").unwrap();
        assert!(crate::workspace::attachment::chunk(
            PathBuf::from("/tmp").as_path(),
            std::iter::once(other.as_path()),
            text,
            path,
            None,
            0
        )
        .is_err());
        drop(prepared);
        assert_eq!(std::fs::read_dir(&scoped).unwrap().count(), 0);
        for uri in [
            "file:///../x",
            "file:///abc/def",
            "file:///.hidden",
            "file:///x\ny",
            "file:///",
        ] {
            let invalid = json!([{"type":"resource","resource":{"uri":uri,"blob":"YQ=="}}]);
            assert!(prepare_inputs(&invalid, &scoped).is_err());
        }
        assert!(prepare_inputs(
            &json!([{"type":"localImage","path":"/etc/passwd"}]),
            &scoped
        )
        .is_err());
    }

    #[test]
    fn native_question_ids_survive_reordered_answers() {
        let params =
            json!({"questions":[{"id":"beta","question":"B?"},{"id":"alpha","question":"A?"}]});
        assert!(request_result(
            "item/tool/requestUserInput",
            &params,
            "accept",
            &json!({"beta":["B"]})
        )
        .is_err());
        let reply = request_result(
            "item/tool/requestUserInput",
            &params,
            "accept",
            &json!({"alpha":["A"],"beta":["B"]}),
        )
        .unwrap();
        assert_eq!(
            reply,
            json!({"answers":{"beta":{"answers":["B"]},"alpha":{"answers":["A"]}}})
        );
    }
    #[test]
    fn extra_items_keep_identity_without_dumping_opaque_payloads() {
        for kind in [
            "hookPrompt",
            "functionCallOutput",
            "subAgentActivity",
            "imageView",
            "sleep",
            "imageGeneration",
            "enteredReviewMode",
            "exitedReviewMode",
            "contextCompaction",
            "futureKind",
        ] {
            let item = json!({"type":kind,"id":"i","opaque":"do-not-copy"});
            let row = item_update(&item, Some("t")).unwrap().unwrap();
            assert_eq!(row["itemId"], "i");
            assert_eq!(row["turnId"], "t");
            assert!(!row.to_string().contains("do-not-copy"));
        }
    }
}

#[cfg(test)]
mod live_progress {
    use super::*;
    #[tokio::test]
    async fn notices_stay_in_their_thread_and_never_change_the_selected_model() {
        let (outbound, _messages) = mpsc::channel(1);
        let (events, mut incoming) = mpsc::unbounded_channel();
        let thread = Thread {
            turn: Some("current".into()),
            model: "chosen".into(),
            ..Thread::default()
        };
        let connection = Connection {
            desktop_state: PathBuf::new(),
            outbound,
            events,
            identity: Value::Null,
            models: vec![],
            threads: Mutex::new(HashMap::from([("shared".into(), thread)])),
            approvals: Mutex::default(),
            loading: Mutex::default(),
        };
        for packet in [
            json!({"method":"warning","params":{"threadId":null,"message":"other"}}),
            json!({"method":"guardianWarning","params":{"threadId":"other","message":"other"}}),
            json!({"method":"model/rerouted","params":{"threadId":"shared","turnId":"old","fromModel":"a","toModel":"b"}}),
            json!({"method":"error","params":{"threadId":"shared","turnId":"current","willRetry":false,"error":{"message":"already on completion"}}}),
        ] {
            connection.event(packet).await.unwrap();
        }
        assert!(incoming.try_recv().is_err());
        for (method, mut params, expected) in [
            (
                "model/rerouted",
                json!({"fromModel":"a","toModel":"b"}),
                "a → b",
            ),
            ("warning", json!({"message":"read only"}), "read only"),
            (
                "guardianWarning",
                json!({"message":"check first"}),
                "check first",
            ),
            (
                "error",
                json!({"willRetry":true,"error":{"message":"retry pending","additionalDetails":"PRIVATE"}}),
                "retry pending",
            ),
            (
                "thread/goal/updated",
                json!({"goal":{"status":"active","objective":"fix it"}}),
                "fix it",
            ),
            ("thread/goal/cleared", json!({}), "cleared"),
            (
                "autoApprovalReview/strictReviewRequired",
                json!({}),
                "Strict review",
            ),
        ] {
            params["threadId"] = json!("shared");
            params["turnId"] = json!("current");
            connection
                .event(json!({"method":method,"params":params}))
                .await
                .unwrap();
            let DownstreamEvent::Notification { params, .. } = incoming.try_recv().unwrap() else {
                panic!("Missing timeline event")
            };
            assert_eq!(params["sessionId"], "shared");
            assert_eq!(params["update"]["sessionUpdate"], "tool_call");
            assert!(params.to_string().contains(expected));
            assert!(!params.to_string().contains("PRIVATE"));
        }
        assert_eq!(connection.threads.lock().await["shared"].model, "chosen");
    }

    #[test]
    fn hook_and_review_updates_share_identity_and_exclude_private_payloads() {
        for (prefix, started, done) in [
            (
                "hook",
                json!({"run":{"id":"h","eventName":"Stop","status":"running","sourcePath":"PRIVATE"}}),
                json!({"run":{"id":"h","eventName":"Stop","status":"blocked","entries":["PRIVATE"]}}),
            ),
            (
                "item/autoApprovalReview",
                json!({"reviewId":"r","review":{"status":"inProgress"},"action":"PRIVATE"}),
                json!({"reviewId":"r","review":{"status":"denied"},"action":"PRIVATE"}),
            ),
        ] {
            let first = activity(&format!("{prefix}/started"), &started).unwrap();
            let last = activity(&format!("{prefix}/completed"), &done).unwrap();
            assert_eq!(first["itemId"], last["itemId"]);
            assert_eq!(first["status"], "in_progress");
            assert_eq!(last["status"], "failed");
            assert!(!first.to_string().contains("PRIVATE"));
            assert!(!last.to_string().contains("PRIVATE"));
        }
        assert!(activity("hook/started", &json!({})).is_none());
    }

    #[test]
    fn deltas_are_bounded_and_nested_tool_updates_are_independent() {
        let mut thread = Thread {
            turn: Some("t".into()),
            ..Thread::default()
        };
        let progress =
            |thread: &mut Thread, method: &str, p: Value| thread.tool_progress(method, &p).unwrap();
        let command = "item/commandExecution/outputDelta";
        let patch = "item/fileChange/patchUpdated";
        let mcp = "item/mcpToolCall/progress";
        let data = json!({"itemId":"a","turnId":"t","delta":"甲".repeat(6000)});
        let update = progress(&mut thread, command, data);
        let output = update["rawOutput"].as_str().unwrap();
        assert!(output.len() <= 8192);
        assert!(output.ends_with("甲甲"));
        assert_eq!(update["turnId"], "t");
        assert_eq!(update["toolCallId"], "a");
        assert_eq!(
            progress(
                &mut thread,
                mcp,
                json!({"turnId":"t","itemId":"b","message":"running"})
            )["rawOutput"],
            "running"
        );
        let change = progress(
            &mut thread,
            patch,
            json!({"turnId":"t","itemId":"c","changes":[{"path":"main.rs","diff":"@@ added"}]}),
        );
        assert_eq!(change["content"][0]["newText"], "main.rs\n@@ added");
        assert!(thread
            .tool_progress(
                command,
                &json!({"itemId":"a","turnId":"old","delta":"wrong"})
            )
            .is_none());
        assert!(thread
            .tool_progress(command, &json!({"turnId":"t","delta":"unknown"}))
            .is_none());
    }
}

#[cfg(test)]
mod action_contract {
    use super::*;

    #[tokio::test]
    async fn remote_controls_and_writes_require_current_host_inventory() {
        let (outbound, mut messages) = mpsc::channel(4);
        let (events, _incoming) = mpsc::unbounded_channel();
        let connection = Connection {
            desktop_state: PathBuf::new(),
            outbound,
            events,
            identity: Value::Null,
            models: vec![],
            threads: Mutex::default(),
            approvals: Mutex::default(),
            loading: Mutex::default(),
        };
        let server = async {
            let replies = [
                ("skills/list", json!({"data":[]})),
                (
                    "skills/list",
                    json!({"data":[{"skills":[{"path":"/repo/SKILL.md","name":"listed"}]}]}),
                ),
                ("skills/config/write", json!({"effectiveEnabled":true})),
                ("account/voiceSettings/read", json!({"voices":[]})),
                ("remoteControl/status/read", json!({"environmentId":"host"})),
                (
                    "remoteControl/client/list",
                    json!({"data":[{"clientId":"secret","displayName":"Test phone","platform":"iOS"}]}),
                ),
                (
                    "modelProvider/list",
                    json!({"canChangeDefault":false,"data":[{"id":"cloud"}]}),
                ),
                (
                    "plugin/list",
                    json!({"marketplaces":[{"path":"/repo/market.json","plugins":[{"name":"Kit","id":"kit@local"}]}]}),
                ),
                (
                    "plugin/read",
                    json!({"plugin":{"summary":{"name":"Kit"},"mcpServers":["Test"]}}),
                ),
            ];
            for (method, response) in replies {
                let packet = messages.recv().await.unwrap();
                assert_eq!(packet.message["method"], method);
                let args = &packet.message["params"];
                match method {
                    "skills/config/write" => {
                        assert_eq!(args, &json!({"path":"/repo/SKILL.md","enabled":true}))
                    }
                    "remoteControl/client/list" => assert_eq!(args["environmentId"], "host"),
                    "plugin/read" => assert_eq!(
                        args,
                        &json!({"marketplacePath":"/repo/market.json","pluginName":"Kit"})
                    ),
                    _ => {}
                }
                packet.response.send(Ok(response)).unwrap();
            }
        };
        let client = async {
            let action = |name: &str, key: &str| {
                connection.handle("codex/action",json!({"sessionId":"shared","cwd":"/repo","action":name,"key":key,"environmentId":"other","marketplacePath":"/other"}))
            };
            assert!(action("enableSkill", "/other/SKILL.md").await.is_err());
            action("enableSkill", "/repo/SKILL.md").await.unwrap();
            assert!(action("selectVoice", "unknown").await.is_err());
            let page = action("remoteClients", "").await.unwrap();
            assert_eq!(page["rows"][0]["title"], "Test phone");
            assert!(!page.to_string().contains("secret"));
            assert!(action("defaultProvider", "cloud").await.is_err());
            let plugin = action("pluginDetails", "kit@local").await.unwrap();
            assert!(plugin.to_string().contains("Test"));
        };
        timeout(Duration::from_secs(2), async {
            tokio::join!(server, client)
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn edits_keep_rich_inputs_and_settings_reach_the_active_server() {
        let (outbound, mut messages) = mpsc::channel(4);
        let (events, _incoming) = mpsc::unbounded_channel();
        let connection = Connection {
            desktop_state: PathBuf::new(),
            outbound,
            events,
            identity: Value::Null,
            models: vec![
                json!({"id":"test","supportedReasoningEfforts":[{"reasoningEffort":"high"}]}),
            ],
            threads: Mutex::new(HashMap::from([(
                "shared".into(),
                Thread {
                    turn: Some("t".into()),
                    model: "test".into(),
                    ..Thread::default()
                },
            )])),
            approvals: Mutex::default(),
            loading: Mutex::default(),
        };
        let server = async {
            let rich = json!([{"type":"text","text":"old","text_elements":[]},{"type":"image","fileId":"image-id"}]);
            let replies = [
                ("thread/queue/list", json!({"nextCursor":"next","data":[]})),
                (
                    "thread/queue/list",
                    json!({"data":[{"id":"q","input":rich}]}),
                ),
                ("thread/queue/update", json!({})),
                ("thread/settings/update", json!({})),
                (
                    "turn/settings/update",
                    json!({"status":"targetUnavailable"}),
                ),
                ("thread/section/move", json!({})),
            ];
            for (method, response) in replies {
                let outbound = messages.recv().await.unwrap();
                assert_eq!(outbound.message["method"], method);
                let args = &outbound.message["params"];
                assert_eq!(args["threadId"], "shared");
                match method {
                    "thread/queue/update" => {
                        assert_eq!(args["input"][0]["text"], "new");
                        assert_eq!(args["input"][1], rich[1]);
                    }
                    "thread/settings/update" => assert_eq!(args["effort"], "high"),
                    "turn/settings/update" => assert_eq!(args["turnId"], "t"),
                    "thread/section/move" => assert_eq!(args["sectionId"], "reports"),
                    _ => {}
                }
                outbound.response.send(Ok(response)).unwrap();
            }
        };
        let client = async {
            let action = |name: &str, key: &str| {
                connection.handle("codex/action",json!({"sessionId":"shared","cwd":"/repo","action":name,"key":key,"turnId":"foreign","text":"new"}))
            };
            action("editQueued", "q").await.unwrap();
            connection
                .handle(
                    "session/set_config_option",
                    json!({"sessionId":"shared","configId":"reasoning_effort","value":"high"}),
                )
                .await
                .unwrap();
            assert!(action("setTurnModel", "test").await.is_err());
            action("moveToSection", "reports").await.unwrap();
        };
        timeout(Duration::from_secs(2), async {
            tokio::join!(server, client)
        })
        .await
        .unwrap();
    }
}
