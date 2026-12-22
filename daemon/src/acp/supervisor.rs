use crate::acp::codec::{
    parse_jsonrpc_line, JsonRpcMessage, JsonRpcNotification, JsonRpcRequest, JsonRpcResponse,
    RpcError, RpcId,
};
use crate::harness::{HarnessRegistry, HarnessSpec};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::Arc;
use thiserror::Error;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::{mpsc, oneshot, Mutex};
use tracing::{debug, info, warn};

#[derive(Debug, Error)]
pub enum SupervisorError {
    #[error("unknown or unavailable harness: {0}")]
    HarnessUnavailable(String),
    #[error("failed to spawn process: {0}")]
    SpawnFailed(String),
    #[error("acp rpc error ({code}): {message}")]
    Rpc {
        code: i64,
        message: String,
        data: Option<Value>,
    },
    #[error("downstream transport closed")]
    TransportClosed,
}

impl SupervisorError {
    pub fn to_rpc_error(&self) -> RpcError {
        match self {
            SupervisorError::HarnessUnavailable(msg) => RpcError::new(-32602, msg.clone()),
            SupervisorError::SpawnFailed(msg) => RpcError::new(-32001, msg.clone()),
            SupervisorError::Rpc {
                code,
                message,
                data,
            } => RpcError {
                code: *code,
                message: message.clone(),
                data: data.clone(),
            },
            SupervisorError::TransportClosed => {
                RpcError::new(-32002, "downstream ACP process closed")
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ProcessKey {
    pub harness_id: String,
    pub cwd: String,
    pub(crate) history_reader: bool,
}

pub fn canonicalize_cwd(cwd: &str) -> String {
    let trimmed = cwd.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    std::fs::canonicalize(Path::new(trimmed))
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| trimmed.to_string())
}

#[derive(Debug)]
pub enum DownstreamEvent {
    NativeHistory {
        session_id: String,
        update: Value,
        reply: oneshot::Sender<Result<(), RpcError>>,
    },
    Replay {
        session_id: String,
        file: File,
        after: Option<String>,
        result: Value,
        reply: oneshot::Sender<Result<Value, RpcError>>,
    },
    Notification {
        process_key: ProcessKey,
        method: String,
        params: Value,
    },
    ServerRequest {
        process_key: ProcessKey,
        id: RpcId,
        method: String,
        params: Value,
    },
    ProcessExited {
        process_key: ProcessKey,
    },
}

struct PendingCall {
    reply: oneshot::Sender<Result<Value, RpcError>>,
    replay: Option<(String, BufWriter<File>)>,
    after: Option<String>,
    error: Option<RpcError>,
}

struct HarnessProcess {
    harness_id: String,
    stdin_tx: mpsc::UnboundedSender<String>,
    next_id: AtomicI64,
    pending: Mutex<HashMap<i64, PendingCall>>,
    attached_sessions: Mutex<HashSet<String>>,
    alive: AtomicBool,
    init_result: Mutex<Value>,
}

fn filter_claude_options(result: &mut Value) {
    if let Some(options) = result
        .get_mut("configOptions")
        .and_then(Value::as_array_mut)
    {
        options.retain(|option| {
            option["type"] == "select"
                && option["currentValue"].is_string()
                && option["options"].as_array().is_some_and(|values| {
                    values
                        .iter()
                        .all(|v| v["value"].is_string() && v["name"].is_string())
                })
        });
    }
}

impl HarnessProcess {
    async fn call(&self, method: &str, params: Value) -> Result<Value, SupervisorError> {
        if !self.alive.load(Ordering::SeqCst) {
            return Err(SupervisorError::TransportClosed);
        }
        if self.harness_id == "claude" && method == "session/cancel" {
            let line = json!({"jsonrpc":"2.0","method":method,"params":params}).to_string();
            self.stdin_tx
                .send(line)
                .map_err(|_| SupervisorError::TransportClosed)?;
            return Ok(json!({}));
        }
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let (tx, rx) = oneshot::channel();
        let replay = if matches!(method, "session/load" | "_session/read") {
            let sid = params["sessionId"]
                .as_str()
                .ok_or_else(|| SupervisorError::Rpc {
                    code: -32602,
                    message: "Missing sessionId".into(),
                    data: None,
                })?;
            let file =
                tempfile::tempfile().map_err(|e| SupervisorError::SpawnFailed(e.to_string()))?;
            Some((sid.to_owned(), BufWriter::new(file)))
        } else {
            None
        };
        self.pending.lock().await.insert(
            id,
            PendingCall {
                reply: tx,
                replay,
                after: params["replayFrom"]["cursorId"]
                    .as_str()
                    .filter(|_| method == "_session/read")
                    .map(str::to_owned),
                error: None,
            },
        );
        let req = JsonRpcRequest {
            jsonrpc: "2.0".to_string(),
            id: RpcId::Int(id),
            method: method.to_string(),
            params: Some(params),
        };
        let line = serde_json::to_string(&req).map_err(|e| {
            SupervisorError::SpawnFailed(format!("failed to serialize request: {e}"))
        })?;
        if self.stdin_tx.send(line).is_err() {
            let mut guard = self.pending.lock().await;
            guard.remove(&id);
            return Err(SupervisorError::TransportClosed);
        }
        match rx.await {
            Ok(Ok(val)) => Ok(val),
            Ok(Err(err)) => Err(SupervisorError::Rpc {
                code: err.code,
                message: err.message,
                data: err.data,
            }),
            Err(_) => Err(SupervisorError::TransportClosed),
        }
    }

    fn send_response(&self, id: RpcId, result: Value) -> Result<(), SupervisorError> {
        if !self.alive.load(Ordering::SeqCst) {
            return Err(SupervisorError::TransportClosed);
        }
        let resp = JsonRpcResponse::ok(id, result);
        let line = serde_json::to_string(&resp).map_err(|e| {
            SupervisorError::SpawnFailed(format!("failed to serialize response: {e}"))
        })?;
        self.stdin_tx
            .send(line)
            .map_err(|_| SupervisorError::TransportClosed)
    }

    fn send_error(&self, id: RpcId, error: RpcError) -> Result<(), SupervisorError> {
        if !self.alive.load(Ordering::SeqCst) {
            return Err(SupervisorError::TransportClosed);
        }
        let resp = JsonRpcResponse::err(id, error);
        let line = serde_json::to_string(&resp).map_err(|e| {
            SupervisorError::SpawnFailed(format!("failed to serialize error response: {e}"))
        })?;
        self.stdin_tx
            .send(line)
            .map_err(|_| SupervisorError::TransportClosed)
    }
}

#[derive(Clone)]
pub struct AcpSupervisor {
    codex: crate::codex::Client,
    registry: HarnessRegistry,
    default_cwd: PathBuf,
    processes: Arc<Mutex<HashMap<ProcessKey, Arc<HarnessProcess>>>>,
    session_routes: Arc<Mutex<HashMap<String, ProcessKey>>>,
    spawn_lock: Arc<Mutex<()>>,
    event_tx: mpsc::UnboundedSender<DownstreamEvent>,
}

impl AcpSupervisor {
    pub fn new(
        registry: HarnessRegistry,
        default_cwd: PathBuf,
        event_tx: mpsc::UnboundedSender<DownstreamEvent>,
    ) -> Self {
        Self {
            codex: crate::codex::Client::default(),
            registry,
            default_cwd,
            processes: Arc::new(Mutex::new(HashMap::new())),
            session_routes: Arc::new(Mutex::new(HashMap::new())),
            spawn_lock: Arc::new(Mutex::new(())),
            event_tx,
        }
    }

    fn resolve_key(&self, harness_id: &str, cwd: &str) -> ProcessKey {
        let canonical = canonicalize_cwd(cwd);
        let resolved_cwd = if canonical.is_empty() {
            canonicalize_cwd(&self.default_cwd.display().to_string())
        } else {
            canonical
        };
        ProcessKey {
            harness_id: harness_id.to_string(),
            cwd: resolved_cwd,
            history_reader: false,
        }
    }

    async fn get_or_spawn(
        &self,
        key: &ProcessKey,
    ) -> Result<Arc<HarnessProcessHandle>, SupervisorError> {
        let harness_id = key.harness_id.as_str();
        {
            let guard = self.processes.lock().await;
            if let Some(proc_arc) = guard.get(key) {
                if proc_arc.alive.load(Ordering::SeqCst) {
                    return Ok(Arc::new(HarnessProcessHandle {
                        inner: proc_arc.clone(),
                    }));
                }
            }
        }

        let _spawn_guard = self.spawn_lock.lock().await;
        {
            let guard = self.processes.lock().await;
            if let Some(proc_arc) = guard.get(key) {
                if proc_arc.alive.load(Ordering::SeqCst) {
                    return Ok(Arc::new(HarnessProcessHandle {
                        inner: proc_arc.clone(),
                    }));
                }
            }
        }

        let spec = self
            .registry
            .get(harness_id)
            .ok_or_else(|| SupervisorError::HarnessUnavailable(harness_id.to_string()))?;
        if !spec.enabled {
            return Err(SupervisorError::HarnessUnavailable(format!(
                "harness '{}' is disabled",
                harness_id
            )));
        }
        if !spec.available {
            return Err(SupervisorError::HarnessUnavailable(format!(
                "harness '{}' is unavailable{}",
                harness_id,
                spec.probe_error
                    .as_deref()
                    .map(|e| format!(": {e}"))
                    .unwrap_or_default()
            )));
        }

        let proc_arc = self.spawn_process(&spec, key).await?;
        {
            let mut guard = self.processes.lock().await;
            guard.insert(key.clone(), proc_arc.clone());
        }
        Ok(Arc::new(HarnessProcessHandle { inner: proc_arc }))
    }

    async fn spawn_process(
        &self,
        spec: &HarnessSpec,
        key: &ProcessKey,
    ) -> Result<Arc<HarnessProcess>, SupervisorError> {
        let executable = spec.resolved_command.as_deref().unwrap_or(&spec.command);
        let spawn_dir = if !key.cwd.is_empty() && Path::new(&key.cwd).is_dir() {
            PathBuf::from(&key.cwd)
        } else {
            let _ = std::fs::create_dir_all(&self.default_cwd);
            self.default_cwd.clone()
        };
        info!(
            harness = %spec.id,
            cmd = %executable,
            args = ?spec.args,
            cwd = %spawn_dir.display(),
            "spawning downstream ACP process"
        );

        let mut cmd = Command::new(executable);
        cmd.args(&spec.args);
        cmd.current_dir(&spawn_dir);
        for (k, v) in &spec.env {
            cmd.env(k, v);
        }
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);

        let mut child = cmd
            .spawn()
            .map_err(|e| SupervisorError::SpawnFailed(format!("{}: {e}", spec.command)))?;

        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| SupervisorError::SpawnFailed("missing child stdin".into()))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| SupervisorError::SpawnFailed("missing child stdout".into()))?;
        let stderr = child.stderr.take();

        let (stdin_tx, mut stdin_rx) = mpsc::unbounded_channel::<String>();
        let proc_arc = Arc::new(HarnessProcess {
            harness_id: spec.id.clone(),
            stdin_tx,
            next_id: AtomicI64::new(1),
            pending: Mutex::new(HashMap::new()),
            attached_sessions: Mutex::new(HashSet::new()),
            alive: AtomicBool::new(true),
            init_result: Mutex::new(Value::Null),
        });

        // Writer task
        tokio::spawn(async move {
            let mut stdin = stdin;
            while let Some(line) = stdin_rx.recv().await {
                if stdin.write_all(line.as_bytes()).await.is_err() {
                    break;
                }
                if stdin.write_all(b"\n").await.is_err() {
                    break;
                }
                if stdin.flush().await.is_err() {
                    break;
                }
            }
        });

        // Stderr log task
        if let Some(err_stream) = stderr {
            let hid = spec.id.clone();
            tokio::spawn(async move {
                let mut reader = BufReader::new(err_stream).lines();
                while let Ok(Some(line)) = reader.next_line().await {
                    if !line.trim().is_empty() {
                        debug!(harness = %hid, stderr = %line, "downstream acp stderr");
                    }
                }
            });
        }

        // Reader + process exit task
        let reader_proc = proc_arc.clone();
        let event_tx = self.event_tx.clone();
        let processes_map = self.processes.clone();
        let routes_map = self.session_routes.clone();
        let hid = spec.id.clone();
        let exit_key = key.clone();
        tokio::spawn(async move {
            let mut lines = BufReader::new(stdout).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                match parse_jsonrpc_line(trimmed) {
                    Ok(JsonRpcMessage::Response(resp)) => {
                        if let RpcId::Int(id_num) = resp.id {
                            if let Some(pending) = reader_proc.pending.lock().await.remove(&id_num)
                            {
                                let reply = pending.reply;
                                let result = if let Some(err) = resp.error.or(pending.error) {
                                    Err(err)
                                } else if let Some((session_id, writer)) = pending.replay {
                                    match (resp.result, writer.into_inner()) {
                                        (Some(value), Ok(file))
                                            if value.is_object()
                                                && value
                                                    .get("sessionId")
                                                    .is_none_or(|sid| sid == &session_id) =>
                                        {
                                            // Queue the commit at the exact response boundary, ahead of live traffic.
                                            if event_tx
                                                .send(DownstreamEvent::Replay {
                                                    session_id,
                                                    file,
                                                    after: pending.after,
                                                    result: value,
                                                    reply,
                                                })
                                                .is_err()
                                            {
                                                break;
                                            }
                                            continue;
                                        }
                                        (_, Err(err)) => {
                                            Err(RpcError::new(-32603, err.to_string()))
                                        }
                                        _ => Err(RpcError::new(
                                            -32603,
                                            "Invalid session/load response",
                                        )),
                                    }
                                } else {
                                    Ok(resp.result.unwrap_or(Value::Null))
                                };
                                if reply.send(result).is_err() {
                                    debug!("ACP caller disconnected");
                                }
                            }
                        }
                    }
                    Ok(JsonRpcMessage::Notification(JsonRpcNotification {
                        method,
                        params,
                        ..
                    })) => {
                        let mut params = params.unwrap_or(Value::Null);
                        if method == "session/update" {
                            if hid == "claude"
                                && params["update"]["sessionUpdate"] == "config_option_update"
                            {
                                filter_claude_options(&mut params["update"]);
                            }
                            let mut pending = reader_proc.pending.lock().await;
                            if params["sessionId"].as_str().is_none_or(str::is_empty) {
                                for call in
                                    pending.values_mut().filter(|call| call.replay.is_some())
                                {
                                    call.error = Some(RpcError::new(
                                        -32603,
                                        "Missing ACP replay session ID",
                                    ));
                                }
                                continue;
                            }
                            if let Some(call) = pending.values_mut().find(|call| {
                                call.replay
                                    .as_ref()
                                    .is_some_and(|(sid, _)| params["sessionId"] == *sid)
                            }) {
                                if let Some((_, file)) = &mut call.replay {
                                    if !params["update"]["sessionUpdate"].is_string() {
                                        call.error =
                                            Some(RpcError::new(-32603, "Invalid replay update"));
                                    } else if let Err(err) = writeln!(file, "{trimmed}") {
                                        call.error = Some(RpcError::new(-32603, err.to_string()));
                                    }
                                }
                                continue;
                            }
                        }
                        if event_tx
                            .send(DownstreamEvent::Notification {
                                process_key: exit_key.clone(),
                                method,
                                params,
                            })
                            .is_err()
                        {
                            break;
                        }
                    }
                    Ok(JsonRpcMessage::Request(req)) => {
                        let _ = event_tx.send(DownstreamEvent::ServerRequest {
                            process_key: exit_key.clone(),
                            id: req.id,
                            method: req.method,
                            params: req.params.unwrap_or(Value::Null),
                        });
                    }
                    Err(err) => {
                        for call in reader_proc
                            .pending
                            .lock()
                            .await
                            .values_mut()
                            .filter(|c| c.replay.is_some())
                        {
                            call.error = Some(RpcError::new(-32603, "Malformed ACP replay"));
                        }
                        warn!(harness = %hid, error = %err, "failed to parse downstream JSON-RPC line");
                    }
                }
            }

            reader_proc.alive.store(false, Ordering::SeqCst);
            let _ = child.wait().await;
            {
                let mut pending = reader_proc.pending.lock().await;
                for (_, tx) in pending.drain() {
                    if tx
                        .reply
                        .send(Err(RpcError::new(-32002, "downstream ACP process exited")))
                        .is_err()
                    {
                        debug!("ACP caller disconnected");
                    }
                }
            }
            {
                let mut map = processes_map.lock().await;
                if let Some(current) = map.get(&exit_key) {
                    if Arc::ptr_eq(current, &reader_proc) {
                        map.remove(&exit_key);
                    }
                }
            }
            {
                let mut routes = routes_map.lock().await;
                routes.retain(|_, v| v != &exit_key);
            }
            // A reader owns no active turns or pending approvals in this directory.
            if !exit_key.history_reader
                && event_tx
                    .send(DownstreamEvent::ProcessExited {
                        process_key: exit_key,
                    })
                    .is_err()
            {
                debug!("ACP event receiver disconnected");
            }
        });

        let mut capabilities = json!({
            "fs": { "readTextFile": false, "writeTextFile": false },
            "terminal": false
        });
        if spec.id == "claude" {
            capabilities["session"] = json!({"cursors":{}});
            capabilities["elicitation"] = json!({"form":{}});
        }
        let init_res = proc_arc
            .call(
                "initialize",
                json!({
                    "protocolVersion": 1,
                    "clientInfo": {
                        "name": "Relativity",
                        "version": env!("CARGO_PKG_VERSION")
                    },
                    "clientCapabilities": capabilities
                }),
            )
            .await?;

        {
            let mut guard = proc_arc.init_result.lock().await;
            *guard = init_res;
        }

        Ok(proc_arc)
    }

    pub async fn call_in_cwd(
        &self,
        harness_id: &str,
        cwd: &str,
        method: &str,
        params: Value,
    ) -> Result<Value, SupervisorError> {
        if harness_id == "codex" {
            return self
                .codex
                .call(&self.registry, &self.event_tx, method, params)
                .await;
        }
        let mut key = self.resolve_key(harness_id, cwd);
        // Claude forbids reading an open session on its writer connection, even for New Chat.
        key.history_reader =
            harness_id == "claude" && matches!(method, "_session/read" | "session/list");
        let proc_handle = self.get_or_spawn(&key).await?;
        if method == "session/load"
            && proc_handle.inner.init_result.lock().await["agentCapabilities"]["loadSession"]
                != true
        {
            return Err(SupervisorError::Rpc {
                code: -32601,
                message: "Harness does not support session/load".into(),
                data: None,
            });
        }
        if method == "_session/read"
            && proc_handle.inner.init_result.lock().await["_meta"]["sessionRead"]["supported"]
                != true
        {
            return Err(SupervisorError::Rpc {
                code: -32601,
                message: "Update Claude ACP to enable read-only history".into(),
                data: None,
            });
        }
        let mut params = params;
        if harness_id == "claude" && matches!(method, "session/new" | "session/fork") {
            // Start interactive sessions with permission prompts. Resume preserves the chosen mode.
            params["configOptions"] = json!([{"configId":"mode","value":"default"}]);
        }
        let mut result = proc_handle.inner.call(method, params).await?;
        if harness_id == "claude" {
            filter_claude_options(&mut result);
        }
        Ok(result)
    }

    pub async fn call_default(
        &self,
        harness_id: &str,
        method: &str,
        params: Value,
    ) -> Result<Value, SupervisorError> {
        let default_str = self.default_cwd.display().to_string();
        self.call_in_cwd(harness_id, &default_str, method, params)
            .await
    }

    pub async fn drop_harness(&self, harness_id: &str) {
        if harness_id == "codex" {
            self.codex.disconnect().await;
            return;
        }
        let removed: Vec<(ProcessKey, Arc<HarnessProcess>)> = {
            let mut guard = self.processes.lock().await;
            let keys: Vec<ProcessKey> = guard
                .keys()
                .filter(|k| k.harness_id == harness_id)
                .cloned()
                .collect();
            keys.into_iter()
                .filter_map(|k| guard.remove(&k).map(|p| (k, p)))
                .collect()
        };
        if !removed.is_empty() {
            let mut routes = self.session_routes.lock().await;
            routes.retain(|_, v| v.harness_id != harness_id);
        }
        for (_, proc_arc) in removed {
            proc_arc.alive.store(false, Ordering::SeqCst);
            let mut pending = proc_arc.pending.lock().await;
            for (_, tx) in pending.drain() {
                if tx
                    .reply
                    .send(Err(RpcError::new(
                        -32002,
                        "harness configuration updated; process recycled",
                    )))
                    .is_err()
                {
                    debug!("ACP caller disconnected");
                }
            }
        }
    }

    pub async fn mark_session_attached(&self, harness_id: &str, cwd: &str, session_id: &str) {
        let key = self.resolve_key(harness_id, cwd);
        {
            let guard = self.processes.lock().await;
            if let Some(p) = guard.get(&key) {
                let mut attached = p.attached_sessions.lock().await;
                attached.insert(session_id.to_string());
            }
        }
        let mut routes = self.session_routes.lock().await;
        routes.insert(session_id.to_string(), key);
    }

    pub async fn unmark_session_attached(&self, harness_id: &str, cwd: &str, session_id: &str) {
        let mapped_key = {
            let mut routes = self.session_routes.lock().await;
            routes.remove(session_id)
        };
        let key = mapped_key.unwrap_or_else(|| self.resolve_key(harness_id, cwd));
        let guard = self.processes.lock().await;
        if let Some(p) = guard.get(&key) {
            let mut attached = p.attached_sessions.lock().await;
            attached.remove(session_id);
        }
    }

    pub async fn ensure_session_attached(
        &self,
        harness_id: &str,
        session_id: &str,
        cwd: &str,
    ) -> Result<Option<Value>, SupervisorError> {
        if harness_id == "codex" {
            let result = self
                .call_in_cwd(
                    harness_id,
                    cwd,
                    "session/ensure",
                    json!({"sessionId":session_id}),
                )
                .await?;
            return Ok((!result.is_null()).then_some(result));
        }
        let key = self.resolve_key(harness_id, cwd);
        let proc_handle = self.get_or_spawn(&key).await?;
        {
            let attached = proc_handle.inner.attached_sessions.lock().await;
            if attached.contains(session_id) {
                let mut routes = self.session_routes.lock().await;
                routes.insert(session_id.to_string(), key);
                return Ok(None);
            }
        }
        let mut res = proc_handle
            .inner
            .call(
                "session/resume",
                json!({
                    "sessionId": session_id,
                    "cwd": key.cwd,
                    "mcpServers": []
                }),
            )
            .await?;
        if harness_id == "claude" {
            filter_claude_options(&mut res);
        }
        {
            let mut attached = proc_handle.inner.attached_sessions.lock().await;
            attached.insert(session_id.to_string());
        }
        {
            let mut routes = self.session_routes.lock().await;
            routes.insert(session_id.to_string(), key);
        }
        Ok(Some(res))
    }

    pub async fn send_response_to_process(
        &self,
        key: &ProcessKey,
        id: RpcId,
        result: Value,
    ) -> Result<(), SupervisorError> {
        if key.harness_id == "codex" {
            self.codex
                .call(
                    &self.registry,
                    &self.event_tx,
                    "approval",
                    json!({"id":id,"result":result}),
                )
                .await?;
            return Ok(());
        }
        let guard = self.processes.lock().await;
        let proc_arc = guard.get(key).ok_or(SupervisorError::TransportClosed)?;
        proc_arc.send_response(id, result)
    }

    pub async fn send_error_to_process(
        &self,
        key: &ProcessKey,
        id: RpcId,
        error: RpcError,
    ) -> Result<(), SupervisorError> {
        let guard = self.processes.lock().await;
        let proc_arc = guard.get(key).ok_or(SupervisorError::TransportClosed)?;
        proc_arc.send_error(id, error)
    }

    pub async fn send_response_for_session(
        &self,
        harness_id: &str,
        session_id: &str,
        fallback_cwd: &str,
        id: RpcId,
        result: Value,
    ) -> Result<(), SupervisorError> {
        let key = {
            let routes = self.session_routes.lock().await;
            routes.get(session_id).cloned()
        }
        .unwrap_or_else(|| self.resolve_key(harness_id, fallback_cwd));
        self.send_response_to_process(&key, id, result).await
    }
}

pub struct HarnessProcessHandle {
    inner: Arc<HarnessProcess>,
}

impl HarnessProcessHandle {
    pub async fn init_result(&self) -> Value {
        self.inner.init_result.lock().await.clone()
    }
}
