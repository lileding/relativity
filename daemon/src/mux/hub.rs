mod claude;
use crate::acp::codec::{
    permission_cancelled_result, permission_selected_result, JsonRpcNotification, JsonRpcResponse,
    RpcError, RpcId,
};
use crate::acp::supervisor::{canonicalize_cwd, AcpSupervisor, DownstreamEvent, ProcessKey};
use crate::admin::agy_cli;
use crate::config::DaemonConfig;
use crate::harness::HarnessRegistry;
use crate::mux::ApprovalArbiter;
use crate::store::{
    ApprovalResolutionOutcome, EventReplay, NewSessionRecord, SqliteStore, WorkspaceRecordRow,
};
use crate::workspace::{fs as ws_fs, worktree};
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio::sync::{mpsc, oneshot, Mutex, RwLock};
use tracing::{debug, info, warn};

pub const CLIENT_QUEUE_CAPACITY: usize = 512;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HubStateSnapshot {
    pub host_id: String,
    pub host_name: String,
    pub daemon_version: String,
    pub os: String,
    pub arch: String,
    pub connected_clients: usize,
    pub harnesses: Vec<crate::harness::HarnessSpec>,
    pub workspace_roots: Vec<String>,
    pub scratch_dir: String,
}

enum Delivery {
    Events,
    Ready,
    Notified,
}

struct ClientSlot {
    tx: mpsc::Sender<String>,
    subscriptions: HashMap<String, Delivery>,
}

pub struct Hub {
    pub config: DaemonConfig,
    pub registry: HarnessRegistry,
    pub store: SqliteStore,
    pub supervisor: AcpSupervisor,
    pub arbiter: ApprovalArbiter,
    clients: RwLock<HashMap<String, ClientSlot>>,
    session_gates: Mutex<HashMap<String, Arc<RwLock<()>>>>,
    barrier_tx: mpsc::UnboundedSender<oneshot::Sender<()>>,
}

impl Hub {
    pub fn start(config: DaemonConfig, registry: HarnessRegistry, store: SqliteStore) -> Arc<Self> {
        let _ = store.reset_running_on_startup();
        let _ = std::fs::create_dir_all(&config.scratch_dir);
        let default_cwd = PathBuf::from(canonicalize_cwd(&config.scratch_dir.display().to_string()));
        let (event_tx, event_rx) = mpsc::unbounded_channel();
        let (barrier_tx, barrier_rx) = mpsc::unbounded_channel();
        let supervisor = AcpSupervisor::new(registry.clone(), default_cwd, event_tx);
        let arbiter = ApprovalArbiter::new(store.clone());

        let hub = Arc::new(Self {
            config,
            registry,
            store,
            supervisor,
            arbiter,
            clients: RwLock::new(HashMap::new()),
            session_gates: Mutex::new(HashMap::new()),
            barrier_tx,
        });

        let hub_bg = hub.clone();
        tokio::spawn(async move {
            hub_bg.run_downstream_loop(event_rx, barrier_rx).await;
        });

        hub
    }

    pub async fn snapshot(&self) -> HubStateSnapshot {
        let connected_clients = self.clients.read().await.len();
        HubStateSnapshot {
            host_id: self.config.host_id.clone(),
            host_name: self.config.host_name.clone(),
            daemon_version: env!("CARGO_PKG_VERSION").to_string(),
            os: std::env::consts::OS.to_string(),
            arch: std::env::consts::ARCH.to_string(),
            connected_clients,
            harnesses: self.registry.list(),
            workspace_roots: self
                .config
                .workspace_roots
                .iter()
                .map(|p| p.display().to_string())
                .collect(),
            scratch_dir: self.config.scratch_dir.display().to_string(),
        }
    }

    pub async fn register_client(&self, client_id: String) -> mpsc::Receiver<String> {
        let (tx, rx) = mpsc::channel(CLIENT_QUEUE_CAPACITY);
        let mut guard = self.clients.write().await;
        guard.insert(
            client_id,
            ClientSlot {
                tx,
                subscriptions: HashMap::new(),
            },
        );
        rx
    }

    pub async fn unregister_client(&self, client_id: &str) {
        let mut guard = self.clients.write().await;
        guard.remove(client_id);
    }

    pub async fn send_json_to_client(&self, client_id: &str, value: &Value) {
        let Ok(line) = serde_json::to_string(value) else {
            return;
        };
        let mut slow = false;
        {
            let guard = self.clients.read().await;
            if let Some(slot) = guard.get(client_id) {
                match slot.tx.try_send(line) {
                    Ok(()) => {}
                    Err(mpsc::error::TrySendError::Full(_))
                    | Err(mpsc::error::TrySendError::Closed(_)) => {
                        slow = true;
                    }
                }
            }
        }
        if slow {
            warn!(client_id = %client_id, "disconnecting slow or closed WS client");
            self.unregister_client(client_id).await;
        }
    }

    pub async fn broadcast_all(&self, method: &str, params: Value) {
        let notif = JsonRpcNotification {
            jsonrpc: "2.0".to_string(),
            method: method.to_string(),
            params: Some(params),
        };
        let Ok(line) = serde_json::to_string(&notif) else {
            return;
        };
        let mut drop_ids = Vec::new();
        {
            let guard = self.clients.read().await;
            for (cid, slot) in guard.iter() {
                if slot.tx.try_send(line.clone()).is_err() {
                    drop_ids.push(cid.clone());
                }
            }
        }
        if !drop_ids.is_empty() {
            let mut guard = self.clients.write().await;
            for cid in drop_ids {
                warn!(client_id = %cid, "dropping slow WS client during global broadcast");
                guard.remove(&cid);
            }
        }
    }

    pub async fn broadcast_session_subscribers(
        &self,
        session_id: &str,
        method: &str,
        mut params: Value,
    ) {
        crate::workspace::attachment::strip_input_data(&mut params);
        let mut legacy = None;
        let mut guard = self.clients.write().await;
        guard.retain(|client, slot| {
            let Some(delivery) = slot.subscriptions.get_mut(session_id) else { return true };
            let output = match delivery {
                Delivery::Events if params["update"]["replaceDraft"] == true => return true,
                Delivery::Events => legacy.get_or_insert_with(|| json!({
                    "jsonrpc":"2.0","method":method,"params":params
                }).to_string()).clone(),
                Delivery::Notified => return true,
                Delivery::Ready => {
                    // A paged reader only needs one wake-up between snapshot requests.
                    *delivery = Delivery::Notified;
                    json!({"jsonrpc":"2.0","method":"x-relativity/session.historyChanged","params":{"sessionId":session_id}}).to_string()
                }
            };
            if slot.tx.try_send(output).is_err() {
                warn!(client_id = %client, "dropping slow WS client during session broadcast");
                return false;
            }
            true
        });
    }

    async fn flush_event_barrier(&self) {
        let (tx, rx) = oneshot::channel();
        if self.barrier_tx.send(tx).is_ok() {
            let _ = rx.await;
        }
    }

    async fn run_downstream_loop(
        self: Arc<Self>,
        mut event_rx: mpsc::UnboundedReceiver<DownstreamEvent>,
        mut barrier_rx: mpsc::UnboundedReceiver<oneshot::Sender<()>>,
    ) {
        loop {
            tokio::select! {
                biased;
                maybe_ev = event_rx.recv() => {
                    let Some(ev) = maybe_ev else { break };
                    self.handle_downstream_event(ev).await;
                }
                maybe_barrier = barrier_rx.recv() => {
                    if let Some(tx) = maybe_barrier {
                        // Drain all currently queued events before resolving barrier
                        while let Ok(ev) = event_rx.try_recv() {
                            self.handle_downstream_event(ev).await;
                        }
                        let _ = tx.send(());
                    }
                }
            }
        }
    }

    async fn handle_downstream_event(&self, ev: DownstreamEvent) {
        match ev {
            DownstreamEvent::NativeHistory {
                session_id,
                update,
                reply,
            } => {
                let outcome = self
                    .store
                    .native_history(&session_id, None, &update)
                    .map_err(|e| RpcError::new(-32603, e.to_string()));
                if outcome.is_ok() {
                    self.broadcast_session_subscribers(
                        &session_id,
                        "session/update",
                        json!({"sessionId":session_id,"update":update}),
                    )
                    .await;
                }
                if reply.send(outcome).is_err() {
                    debug!("Codex reader disconnected");
                }
            }
            DownstreamEvent::Replay {
                session_id,
                file,
                after,
                result,
                reply,
            } => {
                let cursor = result["cursorId"].as_str();
                let unchanged = after.is_some()
                    && after.as_deref() == cursor
                    && file.metadata().is_ok_and(|meta| meta.len() == 0);
                let commit = if unchanged {
                    Ok(())
                } else if after.is_some() || cursor.is_some() {
                    self.store.commit_replay(
                        &session_id,
                        file,
                        self.config.max_events_per_session,
                        after.as_deref(),
                        cursor,
                    )
                } else {
                    self.store
                        .replace_acp(&session_id, file, self.config.max_events_per_session)
                };
                let outcome = commit
                    .map(|()| result)
                    .map_err(|e| RpcError::new(-32603, e.to_string()));
                if outcome.is_ok() && !unchanged {
                    self.broadcast_session_subscribers(
                        &session_id,
                        "x-relativity/session.historyChanged",
                        json!({"sessionId":session_id}),
                    )
                    .await;
                }
                if reply.send(outcome).is_err() {
                    debug!("History reader disconnected");
                }
            }
            DownstreamEvent::Notification {
                process_key,
                method,
                params,
            } => {
                if process_key.harness_id == "codex" && method.starts_with("codex/") {
                    if let Err(e) = self.codex_event(&method, &params).await {
                        warn!(error=?e, "Could not apply Codex event");
                    }
                } else if method == "session/update" {
                    if process_key.harness_id == "claude" {
                        if let Err(error) = self.claude_config_update(&params).await {
                            warn!(?error, "Cannot update Claude session settings");
                        }
                    }
                    self.handle_session_update(params).await;
                } else {
                    debug!(method = %method, "unhandled downstream notification");
                }
            }
            DownstreamEvent::ServerRequest {
                process_key,
                id,
                method,
                params,
            } => {
                if process_key.harness_id == "claude"
                    && method == claude::FORM
                    && params["mode"] == "form"
                {
                    let form = json!({
                        "sessionId":params["sessionId"],
                        "toolCall":{"name":claude::FORM,"title":params["message"],"rawInput":params},
                        "options":[{"optionId":"accept","name":"Submit","kind":"allow_once"},
                                   {"optionId":"decline","name":"Decline","kind":"reject_once"}]
                    });
                    self.handle_permission_request(&process_key, id, form).await;
                } else if method == "session/request_permission" {
                    self.handle_permission_request(&process_key, id, params)
                        .await;
                } else {
                    warn!(method = %method, "unsupported downstream server request");
                    let _ = self
                        .supervisor
                        .send_error_to_process(
                            &process_key,
                            id,
                            RpcError::new(-32601, format!("unsupported client method: {method}")),
                        )
                        .await;
                }
            }
            DownstreamEvent::ProcessExited { process_key } => {
                self.handle_process_exited(&process_key).await;
            }
        }
    }

    fn discover_codex(&self, item: &Value) -> Result<bool, RpcError> {
        let id = require_str(item, "sessionId")?;
        let inserted = self
            .store
            .sync_discovered_session(
                id,
                "codex",
                require_str(item, "cwd")?,
                item["title"].as_str(),
                item["updatedAt"].as_str(),
            )
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        let changed = self
            .store
            .sync_project(id, "codex", item)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        Ok(inserted || changed)
    }

    async fn codex_event(&self, method: &str, params: &Value) -> Result<(), RpcError> {
        let id = require_str(params, "sessionId")?;
        match method {
            "codex/discovered" => {
                if !self.discover_codex(params)? {
                    return Ok(());
                }
            }
            "codex/state" => self
                .store
                .update_session_run_state(id, require_str(params, "state")?)
                .map_err(|e| RpcError::new(-32603, e.to_string()))?,
            "codex/config" => self
                .store
                .update_session_config(id, params.get("options"), None)
                .map_err(|e| RpcError::new(-32603, e.to_string()))?,
            "codex/resolved" => {
                for pending in self
                    .arbiter
                    .list_pending(Some(id))
                    .map_err(|e| RpcError::new(-32603, e))?
                {
                    if pending.upstream_rpc_id == params["token"]
                        && matches!(
                            self.arbiter
                                .respond(&pending.approval_id, "external", "codex")
                                .map_err(|e| RpcError::new(-32603, e))?,
                            ApprovalResolutionOutcome::Resolved(_)
                        )
                    {
                        self.broadcast_all("x-relativity/permission.resolved",json!({"approvalId":pending.approval_id,"sessionId":id,"resolvedBy":"codex","status":"resolved"})).await;
                        self.store
                            .update_session_run_state(id, "running")
                            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
                    }
                }
            }
            _ => return Ok(()),
        }
        self.broadcast_session_summary(id).await;
        Ok(())
    }

    async fn handle_session_update(&self, params: Value) {
        let session_id = params
            .get("sessionId")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        if session_id.is_empty() {
            return;
        }
        if self.store.is_session_deleted(&session_id).unwrap_or(false) {
            return;
        }

        let mut summary_dirty = false;
        if let Some(update) = params.get("update") {
            if update.get("sessionUpdate").and_then(|v| v.as_str()) == Some("session_info_update") {
                if let Some(title) = update.get("title").and_then(|v| v.as_str()) {
                    if !title.trim().is_empty() {
                        let _ = self.store.update_session_title(&session_id, title.trim());
                        summary_dirty = true;
                    }
                }
            }
        }

        match self.store.append_event(
            &session_id,
            "session/update",
            &params,
            self.config.max_events_per_session,
        ) {
            Ok((seq, ts)) => {
                let mut enriched = params;
                if let Some(obj) = enriched.as_object_mut() {
                    let meta = obj
                        .entry("_meta".to_string())
                        .or_insert_with(|| Value::Object(serde_json::Map::new()));
                    if let Some(meta_obj) = meta.as_object_mut() {
                        meta_obj.insert("relativitySeq".to_string(), Value::from(seq));
                        meta_obj.insert("ts".to_string(), Value::from(ts));
                    }
                }
                self.broadcast_session_subscribers(&session_id, "session/update", enriched)
                    .await;
                if summary_dirty {
                    self.broadcast_session_summary(&session_id).await;
                }
            }
            Err(err) => {
                warn!(session_id = %session_id, error = %err, "failed to persist session/update");
            }
        }
    }

    async fn handle_permission_request(&self, process_key: &ProcessKey, id: RpcId, params: Value) {
        let session_id = params
            .get("sessionId")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();

        match self.arbiter.register_permission_request(&id, &params) {
            Ok(rec) => {
                let _ = self
                    .store
                    .update_session_run_state(&session_id, "waitingApproval");
                self.broadcast_session_summary(&session_id).await;
                self.broadcast_all(
                    "x-relativity/permission.requested",
                    json!({
                        "approvalId": rec.approval_id,
                        "sessionId": rec.session_id,
                        "harnessId": process_key.harness_id,
                        "toolName": rec.tool_name,
                        "toolCall": rec.tool_call,
                        "options": rec.options,
                        "createdAt": rec.created_at
                    }),
                )
                .await;
            }
            Err(err) => {
                warn!(session_id = %session_id, error = %err, "failed to register permission request");
                let _ = self
                    .supervisor
                    .send_response_to_process(process_key, id, permission_cancelled_result())
                    .await;
            }
        }
    }

    async fn handle_process_exited(&self, process_key: &ProcessKey) {
        info!(harness = %process_key.harness_id, cwd = %process_key.cwd, "downstream ACP process exited");
        let sessions = self.store.list_sessions(false).unwrap_or_default();
        for s in sessions {
            if s.harness_id == process_key.harness_id
                && (process_key.harness_id == "codex"
                    || canonicalize_cwd(&s.cwd) == process_key.cwd)
                && (s.run_state == "running" || s.run_state == "waitingApproval")
            {
                let canceled = self.arbiter.cancel_for_session(&s.session_id).unwrap_or_default();
                for ap in canceled {
                    self.broadcast_all(
                        "x-relativity/permission.resolved",
                        json!({
                            "approvalId": ap.approval_id,
                            "sessionId": ap.session_id,
                            "optionId": Value::Null,
                            "resolvedBy": "process_exited",
                            "status": "canceled"
                        }),
                    )
                    .await;
                }
                let _ = self.store.update_session_run_state(&s.session_id, "crashed");
                self.broadcast_session_summary(&s.session_id).await;
            }
        }
    }

    async fn broadcast_session_summary(&self, session_id: &str) {
        if let Ok(Some(summary)) = self.store.get_session(session_id) {
            self.broadcast_all(
                "x-relativity/session.summaryChanged",
                json!({ "session": summary }),
            )
            .await;
        }
    }

    pub async fn handle_client_request(
        &self,
        client_id: &str,
        id: RpcId,
        method: &str,
        params: Value,
    ) -> JsonRpcResponse {
        let res = match method {
            "x-relativity/host.info" => Ok(json!(self.snapshot().await)),
            "x-relativity/codex.action" => self.rpc_codex_action(params).await,
            "x-relativity/codex.capabilities" => self.supervisor
                .call_in_cwd("codex", "", "codex/capabilities", json!({}))
                .await
                .map_err(|error| error.to_rpc_error()),
            "x-relativity/workspaces.browse" => self.rpc_workspaces_browse(params),
            "x-relativity/workspaces.list" => self.rpc_workspaces_list(),
            "x-relativity/workspaces.upsert" => self.rpc_workspaces_upsert(params).await,
            "x-relativity/workspaces.delete" => self.rpc_workspaces_delete(params).await,
            "x-relativity/sessions.list" => self.rpc_sessions_list(params).await,
            "x-relativity/session.rename" => self.rpc_session_rename(params).await,
            "x-relativity/session.delete" => self.rpc_session_delete(params).await,
            "x-relativity/session.refresh" => self.refresh_session(client_id, &params).await,
            "x-relativity/session.history" => self.rpc_history(client_id, &params).await,
            "x-relativity/session.message" => self.rpc_message(&params),
            "x-relativity/session.attachment" => self.rpc_attachment(params).await,
            "x-relativity/session.subscribe" => self.rpc_session_subscribe(client_id, params).await,
            "x-relativity/session.unsubscribe" => {
                self.rpc_session_unsubscribe(client_id, params).await
            }
            "x-relativity/permission.respond" => self.rpc_permission_respond(client_id, params).await,
            "x-relativity/workspace.gitDiff" => self.rpc_workspace_git_diff(params),
            "x-relativity/workspace.readFile" => self.rpc_workspace_read_file(params),
            "x-relativity/worktree.list" => self.rpc_worktree_list(params),
            "x-relativity/worktree.cleanup" => self.rpc_worktree_cleanup(params),
            "x-relativity/admin.inventory" => Ok(json!(agy_cli::get_inventory(&self.registry.agy_command()))),
            "x-relativity/admin.toggle" => self.rpc_admin_toggle(params),
            "x-relativity/admin.harnesses.list" => Ok(self.admin_harnesses_payload()),
            "x-relativity/admin.harnesses.upsert" => self.rpc_admin_harnesses_upsert(params).await,
            "x-relativity/admin.harnesses.delete" => self.rpc_admin_harnesses_delete(params).await,
            "x-relativity/admin.harnesses.probe" => self.rpc_admin_harnesses_probe(params),
            "x-relativity/admin.harnesses.reload" => {
                let harnesses = self.registry.reload();
                Ok(json!({ "harnesses": harnesses }))
            }

            // Standard ACP v1 methods routed through Daemon
            "initialize" => Ok(json!({
                "protocolVersion": 1,
                "agentInfo": {
                    "name": "Relativity Daemon (relativityd)",
                    "version": env!("CARGO_PKG_VERSION")
                },
                "agentCapabilities": {
                    "loadSession": true,
                    "promptCapabilities": {
                        "image": true,
                        "audio": false,
                        "embeddedContext": true
                    },
                    "sessionCapabilities": {
                        "list": {},
                        "load": {},
                        "resume": {},
                        "close": {},
                        "fork": {},
                        "additionalDirectories": {}
                    }
                }
            })),
            "session/new" => self.rpc_session_new(params).await,
            "session/list" => self.rpc_acp_session_list(params).await,
            "session/load" => self.rpc_session_load(client_id, params).await,
            "session/resume" => self.rpc_session_resume(params).await,
            "session/close" => self.rpc_session_close(params).await,
            "session/fork" => self.rpc_session_fork(params).await,
            "session/prompt" => self.rpc_session_prompt(client_id, params).await,
            "session/cancel" => self.rpc_session_cancel(params).await,
            "session/set_mode" => self.rpc_session_set_mode(params).await,
            "session/set_config_option" => self.rpc_session_set_config_option(params).await,
            _ => Err(RpcError::new(-32601, format!("method not found: {method}"))),
        };

        match res {
            Ok(val) => JsonRpcResponse::ok(id, val),
            Err(err) => JsonRpcResponse::err(id, err),
        }
    }

    fn rpc_workspaces_browse(&self, params: Value) -> Result<Value, RpcError> {
        let path_opt = params.get("path").and_then(|v| v.as_str());
        let resp = ws_fs::browse_directory(path_opt, &self.config.workspace_roots)
            .map_err(|e| RpcError::new(-32602, e.to_string()))?;
        Ok(json!(resp))
    }

    fn rpc_workspaces_list(&self) -> Result<Value, RpcError> {
        let workspaces = self
            .store
            .list_workspaces(&self.config.host_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        Ok(json!({ "workspaces": workspaces }))
    }

    async fn rpc_workspaces_upsert(&self, params: Value) -> Result<Value, RpcError> {
        let ws_val = params.get("workspace").unwrap_or(&params);
        let id = require_str(ws_val, "id")?.to_string();
        let display_name = require_str(ws_val, "displayName")?.to_string();
        let directories = ws_val
            .get("directories")
            .cloned()
            .filter(|v| v.as_array().map(|a| !a.is_empty()).unwrap_or(false))
            .ok_or_else(|| {
                RpcError::new(-32602, "workspace directories must be a non-empty array")
            })?;
        let accent_color = ws_val
            .get("accentColor")
            .and_then(|v| v.as_str())
            .unwrap_or("blue")
            .to_string();
        let icon = ws_val
            .get("icon")
            .and_then(|v| v.as_str())
            .unwrap_or("folder.fill")
            .to_string();
        let pinned = ws_val
            .get("pinned")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let sort_order = ws_val
            .get("sortOrder")
            .and_then(|v| v.as_i64())
            .unwrap_or(0);
        let default_execution_mode = ws_val
            .get("defaultExecutionMode")
            .and_then(|v| v.as_str())
            .map(String::from);
        let default_harness_id = ws_val
            .get("defaultHarnessId")
            .and_then(|v| v.as_str())
            .map(String::from);

        let row = WorkspaceRecordRow {
            id,
            host_id: self.config.host_id.clone(),
            display_name,
            directories,
            accent_color,
            icon,
            pinned,
            sort_order,
            default_execution_mode,
            default_harness_id,
            updated_at: String::new(),
            deleted_at: None,
        };
        let saved = self
            .store
            .upsert_workspace(&self.config.host_id, &row)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        let all = self
            .store
            .list_workspaces(&self.config.host_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        self.broadcast_all(
            "x-relativity/workspaces.changed",
            json!({ "workspaces": all }),
        )
        .await;
        Ok(json!({ "workspace": saved }))
    }

    async fn rpc_workspaces_delete(&self, params: Value) -> Result<Value, RpcError> {
        let workspace_id = params
            .get("workspaceId")
            .or_else(|| params.get("id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| RpcError::new(-32602, "missing string field: workspaceId"))?
            .to_string();

        let deleted = self
            .store
            .delete_workspace(&workspace_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        if deleted {
            let all = self
                .store
                .list_workspaces(&self.config.host_id)
                .map_err(|e| RpcError::new(-32603, e.to_string()))?;
            self.broadcast_all(
                "x-relativity/workspaces.changed",
                json!({ "workspaces": all }),
            )
            .await;
        }
        Ok(json!({ "deleted": true, "workspaceId": workspace_id }))
    }

    async fn refresh_codex(&self) -> Result<(), RpcError> {
        let mut params = json!({});
        loop {
            let page = self
                .supervisor
                .call_default("codex", "session/list", params.clone())
                .await
                .map_err(|e| e.to_rpc_error())?;
            if let Some(items) = page["sessions"].as_array() {
                for item in items {
                    self.discover_codex(item)?;
                }
            }
            let Some(next) = page["nextCursor"].as_str().filter(|s| !s.is_empty()) else {
                break;
            };
            if params["cursor"] == next {
                return Err(RpcError::new(-32603, "Codex returned a repeated cursor"));
            }
            params["cursor"] = json!(next);
        }
        Ok(())
    }

    async fn rpc_sessions_list(&self, params: Value) -> Result<Value, RpcError> {
        if self
            .registry
            .get("claude")
            .is_some_and(|spec| spec.enabled && spec.available)
        {
            if let Err(error) = self.discover_claude().await {
                warn!(
                    ?error,
                    "Claude discovery unavailable; listing cached sessions"
                );
            }
        }
        if self.registry.get("codex").is_some_and(|spec| spec.enabled) {
            if let Err(e) = self.refresh_codex().await {
                warn!(error=?e,"Codex discovery unavailable; listing cached sessions");
            }
        }
        let include_closed = params
            .get("includeClosed")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let sessions = self
            .store
            .list_sessions(include_closed)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        let pending_approvals = self
            .arbiter
            .list_pending(None)
            .map_err(|e| RpcError::new(-32603, e))?;
        Ok(json!({
            "sessions": sessions,
            "pendingApprovals": pending_approvals
        }))
    }

    async fn rpc_codex_action(&self, mut params: Value) -> Result<Value, RpcError> {
        let id = require_str(&params, "sessionId")?.to_owned();
        let session = self.store.get_session(&id)
            .map_err(|error| RpcError::new(-32603, error.to_string()))?
            .filter(|record| record.harness_id == "codex")
            .ok_or_else(|| RpcError::new(-32602, "Unknown Codex session"))?;
        let action = require_str(&params, "action")?.to_owned();
        if matches!(action.as_str(), "revert" | "archive") && session.run_state != "idle" {
            return Err(RpcError::new(-32602, "Wait until the turn finishes"));
        }
        params["cwd"] = json!(session.cwd);
        let result = self.supervisor.call_in_cwd("codex", &session.cwd, "codex/action", params)
            .await.map_err(|error| error.to_rpc_error())?;
        if action == "revert" {
            self.supervisor.call_in_cwd("codex", &session.cwd, "session/resume", json!({"sessionId":id}))
                .await.map_err(|error| error.to_rpc_error())?;
        }
        Ok(result)
    }

    async fn rpc_attachment(&self, params: Value) -> Result<Value, RpcError> {
        let data = self.config.data_dir.clone();
        let attachment_roots = self.config.attachment_roots.clone();
        let archived = self
            .config
            .attachment_archives
            .iter()
            .filter(|entry| {
                params["sessionId"] == entry.session_id && params["id"] == entry.message_id
            })
            .find_map(|entry| entry.files.get(params["path"].as_str()?))
            .cloned();
        let store = self.store.clone();
        tokio::task::spawn_blocking(move || {
            let session = require_str(&params, "sessionId")?;
            let id = require_str(&params, "id")?;
            let path = require_str(&params, "path")?;
            let offset = params["offset"]
                .as_u64()
                .ok_or_else(|| RpcError::new(-32602, "Invalid attachment offset"))?;
            let record = store
                .get_session(session)
                .map_err(|e| RpcError::new(-32603, e.to_string()))?
                .ok_or_else(|| RpcError::new(-32602, "Unknown session"))?;
            let message = store
                .message(session, id)
                .map_err(|e| RpcError::new(-32602, e.to_string()))?;
            match message["role"].as_str() {
                Some("user")
                    if message["images"]
                        .as_array()
                        .is_some_and(|images| images.iter().any(|name| name == path)) =>
                {
                    return store
                        .input_image(session, id, path, offset)
                        .map_err(|_| RpcError::new(-32602, "Input image unavailable"));
                }
                Some("assistant" | "user") => {}
                _ => return Err(RpcError::new(-32602, "Expected a chat message")),
            }
            let cwd = Path::new(&record.cwd);
            let configured = attachment_roots.get(cwd).into_iter().flatten();
            let uploads = if record.harness_id == "codex" && message["role"] == "user" {
                crate::codex::upload_root(&data, session).ok()
            } else {
                None
            };
            let extra_roots = record
                .additional_directories
                .iter()
                .map(Path::new)
                .chain(configured.map(PathBuf::as_path))
                .chain(uploads.as_deref());
            crate::workspace::attachment::chunk(
                cwd,
                extra_roots,
                message["text"].as_str().unwrap_or_default(),
                path,
                archived.as_deref(),
                offset,
            )
            .map_err(|e| RpcError::new(-32602, e.to_string()))
        })
        .await
        .map_err(|e| RpcError::new(-32603, e.to_string()))?
    }

    fn rpc_message(&self, params: &Value) -> Result<Value, RpcError> {
        let id = require_str(params, "sessionId")?;
        let key = require_str(params, "id")?;
        self.store
            .message(id, key)
            .map_err(|e| RpcError::new(-32603, e.to_string()))
    }

    async fn rpc_history(&self, client: &str, params: &Value) -> Result<Value, RpcError> {
        let id = require_str(params, "sessionId")?;
        if let Some(before) = params["before"].as_i64() {
            // Only fetch a native page when the local index has no earlier rows.
            while let Some(source) = self
                .store
                .older_source(id, before)
                .map_err(|e| RpcError::new(-32603, e.to_string()))?
            {
                let cursor: Value = serde_json::from_str(&source)
                    .map_err(|e| RpcError::new(-32603, e.to_string()))?;
                let page = self
                    .supervisor
                    .call_default(
                        "codex",
                        "session/older",
                        json!({"sessionId":id,"cursor":cursor}),
                    )
                    .await
                    .map_err(|e| e.to_rpc_error())?;
                self.store
                    .native_history(id, Some(&source), &page)
                    .map_err(|e| RpcError::new(-32603, e.to_string()))?;
            }
        } else if params["after"].is_null() {
            // Arm before the SQLite snapshot. A racing commit is either in it or wakes us again.
            if let Some(delivery @ Delivery::Notified) = self
                .clients
                .write()
                .await
                .get_mut(client)
                .and_then(|slot| slot.subscriptions.get_mut(id))
            {
                *delivery = Delivery::Ready;
            }
        }
        self.store
            .history(id, params)
            .map_err(|e| RpcError::new(-32603, e.to_string()))
    }

    async fn rpc_session_subscribe(
        &self,
        client_id: &str,
        params: Value,
    ) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?;
        if self.store.is_session_deleted(session_id).unwrap_or(false) {
            return Err(RpcError::new(
                -32002,
                format!("session has been deleted: {session_id}"),
            ));
        }
        let after_seq = params.get("afterSeq").and_then(|v| v.as_u64()).unwrap_or(0);

        {
            let mut guard = self.clients.write().await;
            if let Some(slot) = guard.get_mut(client_id) {
                let delivery = if params["paged"] == true {
                    Delivery::Notified
                } else {
                    Delivery::Events
                };
                slot.subscriptions.insert(session_id.to_string(), delivery);
            }
        }

        if params["paged"] == true && params["cacheFirst"] == true {
            return self.paged_subscription(client_id, &params).await;
        }

        if let Some(summary) = self
            .store
            .get_session(session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?
            .filter(|s| s.harness_id == "codex")
        {
            let result = self
                .supervisor
                .call_in_cwd(
                    "codex",
                    &summary.cwd,
                    "session/load",
                    json!({"sessionId":session_id,"paged":params["paged"]}),
                )
                .await
                .map_err(|e| e.to_rpc_error())?;
            self.flush_event_barrier().await;
            if !result.is_null() {
                self.store
                .update_session_config(session_id, result.get("configOptions"), None)
                .map_err(|e| RpcError::new(-32603, e.to_string()))?;
                self.broadcast_session_summary(session_id).await;
            }
            if params["paged"] == true {
                return self.paged_subscription(client_id, &params).await;
            }
            let pending = self
                .arbiter
                .list_pending(Some(session_id))
                .map_err(|e| RpcError::new(-32603, e))?;
            return Ok(
                json!({"subscribed":true,"sessionId":session_id,"resyncRequired":false,"latestSeq":summary.latest_seq,"pendingApprovals":pending}),
            );
        }

        if params["paged"] == true {
            return self.paged_subscription(client_id, &params).await;
        }
        let replay = self
            .store
            .events_after(session_id, after_seq)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;

        let pending_approvals = self
            .arbiter
            .list_pending(Some(session_id))
            .unwrap_or_default();

        match replay {
            EventReplay::Events { events, latest_seq } => {
                for ev in events {
                    let msg = json!({
                        "jsonrpc": "2.0",
                        "method": ev.method,
                        "params": ev.payload
                    });
                    self.send_json_to_client(client_id, &msg).await;
                }
                Ok(json!({
                    "subscribed": true,
                    "sessionId": session_id,
                    "resyncRequired": false,
                    "latestSeq": latest_seq,
                    "pendingApprovals": pending_approvals
                }))
            }
            EventReplay::ResyncRequired { latest_seq } => Ok(json!({
                "subscribed": true,
                "sessionId": session_id,
                "resyncRequired": true,
                "latestSeq": latest_seq,
                "pendingApprovals": pending_approvals
            })),
        }
    }

    async fn paged_subscription(&self, client: &str, params: &Value) -> Result<Value, RpcError> {
        let id = require_str(params, "sessionId")?;
        let page = self.rpc_history(client, params).await?;
        let pending = self
            .arbiter
            .list_pending(Some(id))
            .map_err(|e| RpcError::new(-32603, e))?;
        Ok(
            json!({"subscribed":true,"sessionId":id,"resyncRequired":false,
            "latestSeq":page["throughSeq"],"pendingApprovals":pending,"history":page,"canRefresh":true}),
        )
    }

    async fn rpc_session_unsubscribe(
        &self,
        client_id: &str,
        params: Value,
    ) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?;
        let mut guard = self.clients.write().await;
        if let Some(slot) = guard.get_mut(client_id) {
            slot.subscriptions.remove(session_id);
        }
        Ok(json!({ "unsubscribed": true, "sessionId": session_id }))
    }

    async fn rpc_permission_respond(
        &self,
        client_id: &str,
        params: Value,
    ) -> Result<Value, RpcError> {
        let approval_id = require_str(&params, "approvalId")?;
        let option_id = require_str(&params, "optionId")?;
        let resolved_by = params
            .get("resolvedBy")
            .and_then(|v| v.as_str())
            .unwrap_or(client_id);

        // A failed socket write must not consume the approval in SQLite.
        let pending = self.arbiter.list_pending(None)
            .map_err(|error| RpcError::new(-32603, error))?
            .into_iter().find(|entry| entry.approval_id == approval_id);
        let Some(pending) = pending else {
            return Ok(json!({"applied":false,"reason":"alreadyResolved"}));
        };
        let session = self.store.get_session(&pending.session_id)
            .map_err(|error| RpcError::new(-32603, error.to_string()))?
            .ok_or_else(|| RpcError::new(-32602, "Unknown approval session"))?;
        let response = if session.harness_id == "claude" && pending.tool_name == claude::FORM {
            match option_id {
                "accept" => json!({"action":"accept","content":crate::elicitation::content(
                    &pending.tool_call["rawInput"], &params["answers"])?}),
                "decline" | "cancel" => json!({"action":option_id}),
                _ => return Err(RpcError::new(-32602, "Invalid form action")),
            }
        } else {
            permission_selected_result(option_id)
        };
        let rpc_id: RpcId = serde_json::from_value(pending.upstream_rpc_id)
            .map_err(|error| RpcError::new(-32603, error.to_string()))?;
        if session.harness_id == "codex" {
            self.supervisor.call_in_cwd("codex", &session.cwd, "approval", json!({
                "id":rpc_id,"result":permission_selected_result(option_id),
                "answers":params["answers"]
            })).await.map_err(|error| error.to_rpc_error())?;
        }
        match self
            .arbiter
            .respond(approval_id, option_id, resolved_by)
            .map_err(|e| RpcError::new(-32603, e))?
        {
            ApprovalResolutionOutcome::Resolved(rec) => {
                if session.harness_id != "codex" {
                    self.supervisor
                        .send_response_for_session(
                            &session.harness_id,
                            &rec.session_id,
                            &session.cwd,
                            rpc_id,
                            response,
                        )
                        .await
                        .map_err(|error| error.to_rpc_error())?;
                }
                let _ = self
                    .store
                    .update_session_run_state(&rec.session_id, "running");
                self.broadcast_session_summary(&rec.session_id).await;
                self.broadcast_all(
                    "x-relativity/permission.resolved",
                    json!({
                        "approvalId": rec.approval_id,
                        "sessionId": rec.session_id,
                        "optionId": option_id,
                        "resolvedBy": resolved_by,
                        "status": "resolved"
                    }),
                )
                .await;

                Ok(json!({
                    "applied": true,
                    "approvalId": rec.approval_id,
                    "optionId": option_id,
                    "resolvedBy": resolved_by
                }))
            }
            ApprovalResolutionOutcome::AlreadyResolved => Ok(json!({
                "applied": false,
                "reason": "alreadyResolved"
            })),
            ApprovalResolutionOutcome::NotFound => Ok(json!({
                "applied": false,
                "reason": "notFound"
            })),
        }
    }

    fn rpc_workspace_git_diff(&self, params: Value) -> Result<Value, RpcError> {
        let cwd = require_str(&params, "cwd")?;
        let resp = ws_fs::git_diff(cwd).map_err(|e| RpcError::new(-32602, e.to_string()))?;
        Ok(json!(resp))
    }

    fn rpc_workspace_read_file(&self, params: Value) -> Result<Value, RpcError> {
        let cwd = require_str(&params, "cwd")?;
        let path = require_str(&params, "path")?;
        let start_line = params
            .get("startLine")
            .and_then(|v| v.as_u64())
            .map(|n| n as usize);
        let end_line = params
            .get("endLine")
            .and_then(|v| v.as_u64())
            .map(|n| n as usize);
        let resp = ws_fs::read_file(cwd, path, start_line, end_line)
            .map_err(|e| RpcError::new(-32602, e.to_string()))?;
        Ok(json!(resp))
    }

    fn rpc_worktree_list(&self, params: Value) -> Result<Value, RpcError> {
        let ws_filter = params.get("workspaceId").and_then(|v| v.as_str());
        let repo_filter = params.get("sourceRepoPath").and_then(|v| v.as_str());
        let worktrees = worktree::list_worktrees(
            &self.store,
            &self.config.worktrees_dir,
            ws_filter,
            repo_filter,
        );
        Ok(json!({ "worktrees": worktrees }))
    }

    fn rpc_worktree_cleanup(&self, params: Value) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?;
        let delete_branch = params
            .get("deleteBranch")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let force = params
            .get("force")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        match worktree::cleanup_worktree(
            &self.store,
            &self.config.worktrees_dir,
            session_id,
            delete_branch,
            force,
        ) {
            Ok(()) => Ok(json!({ "cleaned": true, "sessionId": session_id })),
            Err(worktree::WorktreeError::DirtyWorktree { dirty_files }) => Err(RpcError::with_data(
                -32010,
                "worktree has uncommitted changes",
                json!({ "dirtyFiles": dirty_files }),
            )),
            Err(worktree::WorktreeError::NotFound(msg)) => Err(RpcError::new(-32002, msg)),
            Err(e) => Err(RpcError::new(-32603, e.to_string())),
        }
    }

    pub fn admin_harnesses_payload(&self) -> Value {
        json!({
            "harnesses": self.registry.list(),
            "presets": HarnessRegistry::presets(),
            "configPath": self.registry.config_path(),
        })
    }

    async fn rpc_admin_harnesses_upsert(&self, params: Value) -> Result<Value, RpcError> {
        let cfg: crate::harness::HarnessConfig = serde_json::from_value(params)
            .map_err(|e| RpcError::new(-32602, format!("invalid harness config: {e}")))?;
        let spec = self
            .registry
            .upsert_harness(cfg)
            .map_err(|e| RpcError::new(-32602, e))?;
        self.supervisor.drop_harness(&spec.id).await;
        Ok(json!({
            "harness": spec,
            "harnesses": self.registry.list(),
        }))
    }

    async fn rpc_admin_harnesses_delete(&self, params: Value) -> Result<Value, RpcError> {
        let id = require_str(&params, "id")?.to_string();
        let deleted = self
            .registry
            .delete_harness(&id)
            .map_err(|e| RpcError::new(-32602, e))?;
        self.supervisor.drop_harness(&id).await;
        Ok(json!({
            "deleted": deleted,
            "harnesses": self.registry.list(),
        }))
    }

    fn rpc_admin_harnesses_probe(&self, params: Value) -> Result<Value, RpcError> {
        if let Some(id) = params.get("id").and_then(|v| v.as_str()) {
            let spec = self
                .registry
                .get(id)
                .ok_or_else(|| RpcError::new(-32602, format!("unknown harness id: {id}")))?;
            let probe = self
                .registry
                .probe_adhoc(&spec.command, &spec.version_args, &spec.env);
            return Ok(json!(probe));
        }
        let command = require_str(&params, "command")?;
        let version_args: Vec<String> = params
            .get("versionArgs")
            .and_then(|v| serde_json::from_value(v.clone()).ok())
            .unwrap_or_default();
        let env: std::collections::HashMap<String, String> = params
            .get("env")
            .and_then(|v| serde_json::from_value(v.clone()).ok())
            .unwrap_or_default();
        Ok(json!(self.registry.probe_adhoc(command, &version_args, &env)))
    }

    fn rpc_admin_toggle(&self, params: Value) -> Result<Value, RpcError> {
        let kind = require_str(&params, "kind")?;
        let name = require_str(&params, "name")?;
        let enabled = params
            .get("enabled")
            .and_then(|v| v.as_bool())
            .ok_or_else(|| RpcError::new(-32602, "missing boolean field: enabled"))?;

        let res = agy_cli::toggle_item(&self.registry.agy_command(), kind, name, enabled)
            .map_err(|e| RpcError::new(-32603, e))?;
        Ok(json!(res))
    }

    async fn rpc_session_new(&self, params: Value) -> Result<Value, RpcError> {
        let meta = params.get("_meta").cloned().unwrap_or(Value::Null);
        let harness_id = meta
            .get("harnessId")
            .and_then(|v| v.as_str())
            .unwrap_or("agy")
            .to_string();
        let session_kind = meta
            .get("sessionKind")
            .and_then(|v| v.as_str())
            .unwrap_or("workspace")
            .to_string();
        let workspace_id = meta
            .get("workspaceId")
            .and_then(|v| v.as_str())
            .map(String::from);
        let req_exec_mode = meta
            .get("executionMode")
            .and_then(|v| v.as_str())
            .unwrap_or("local")
            .to_string();
        let req_source_repo = meta
            .get("sourceRepoPath")
            .and_then(|v| v.as_str())
            .map(String::from);
        let mcp_servers = params
            .get("mcpServers")
            .cloned()
            .unwrap_or_else(|| json!([]));

        let (
            cwd,
            additional_directories,
            execution_mode,
            source_repo_path,
            worktree_branch,
            worktree_base_ref,
        ) = if session_kind == "chat" {
            let _ = std::fs::create_dir_all(&self.config.scratch_dir);
            (
                canonicalize_cwd(&self.config.scratch_dir.display().to_string()),
                Vec::new(),
                "local".to_string(),
                None,
                None,
                None,
            )
        } else if req_exec_mode == "worktree" {
            let repo_path = req_source_repo
                .or_else(|| params.get("cwd").and_then(|v| v.as_str()).map(String::from))
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    RpcError::new(-32602, "worktree mode requires sourceRepoPath or cwd")
                })?;
            let (is_git, current_branch) = ws_fs::probe_git_repo(Path::new(&repo_path));
            if !is_git {
                return Err(RpcError::new(
                    -32602,
                    format!("path is not a git repository: {repo_path}"),
                ));
            }
            let canonical_str = canonicalize_cwd(&repo_path);

            (
                canonical_str.clone(),
                Vec::new(),
                "worktree".to_string(),
                Some(canonical_str),
                current_branch,
                None,
            )
        } else {
            let raw_cwd = params
                .get("cwd")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| RpcError::new(-32602, "missing field: cwd"))?;
            let cwd_str = canonicalize_cwd(raw_cwd);
            let mut seen = HashSet::new();
            seen.insert(cwd_str.clone());
            let mut add_dirs = Vec::new();
            if let Some(arr) = params.get("additionalDirectories").and_then(|v| v.as_array()) {
                for val in arr {
                    if let Some(raw) = val.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                        let canon = canonicalize_cwd(raw);
                        if seen.insert(canon.clone()) {
                            add_dirs.push(canon);
                        }
                    }
                }
            }
            (cwd_str, add_dirs, "local".to_string(), None, None, None)
        };

        let mut downstream_params = json!({
            "cwd": cwd,
            "mcpServers": mcp_servers,
        });
        if !additional_directories.is_empty() {
            downstream_params["additionalDirectories"] = json!(additional_directories);
        }

        let result = self
            .supervisor
            .call_in_cwd(&harness_id, &cwd, "session/new", downstream_params)
            .await
            .map_err(|e| e.to_rpc_error())?;

        let session_id = result
            .get("sessionId")
            .and_then(|v| v.as_str())
            .ok_or_else(|| RpcError::new(-32603, "downstream session/new missing sessionId"))?
            .to_string();

        self.supervisor
            .mark_session_attached(&harness_id, &cwd, &session_id)
            .await;

        let default_title = if session_kind == "chat" {
            "New Chat"
        } else {
            "New Conversation"
        };
        let _summary = self
            .store
            .upsert_session(&NewSessionRecord {
                session_id: session_id.clone(),
                harness_id,
                session_kind,
                workspace_id,
                execution_mode,
                cwd,
                additional_directories,
                source_repo_path,
                worktree_branch,
                worktree_base_ref,
                title: default_title.to_string(),
                config_options: result.get("configOptions").cloned(),
                modes: result.get("modes").cloned(),
                run_state: "idle".to_string(),
            })
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;

        self.flush_event_barrier().await;
        let summary = self
            .store
            .get_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?
            .ok_or_else(|| RpcError::new(-32603, "session disappeared after upsert"))?;

        self.broadcast_all(
            "x-relativity/session.summaryChanged",
            json!({ "session": summary }),
        )
        .await;

        let mut enriched_result = result;
        if let Some(obj) = enriched_result.as_object_mut() {
            obj.insert("sessionSummary".to_string(), json!(summary));
        }
        Ok(enriched_result)
    }

    async fn rpc_acp_session_list(&self, params: Value) -> Result<Value, RpcError> {
        let harness_id = params
            .get("_meta")
            .and_then(|m| m.get("harnessId"))
            .and_then(|v| v.as_str())
            .unwrap_or("agy")
            .to_string();
        let list_cwd = params
            .get("cwd")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let mut res = if let Some(cwd) = list_cwd {
            self.supervisor
                .call_in_cwd(&harness_id, &cwd, "session/list", params)
                .await
        } else {
            self.supervisor
                .call_default(&harness_id, "session/list", params)
                .await
        }
        .map_err(|e| e.to_rpc_error())?;

        if harness_id == "claude" {
            if let Some(items) = res["sessions"].as_array_mut() {
                items.retain(|item| self.allowed_claude_session(item));
            }
        }
        if let Some(arr) = res.get("sessions").and_then(|v| v.as_array()) {
            for item in arr {
                let Some(sid) = item.get("sessionId").and_then(|v| v.as_str()) else {
                    continue;
                };
                if self.store.is_session_deleted(sid).unwrap_or(false) {
                    continue;
                }
                let cwd = item.get("cwd").and_then(|v| v.as_str()).unwrap_or("");
                let title = item.get("title").and_then(|v| v.as_str());
                let updated = item.get("updatedAt").and_then(|v| v.as_str());
                let inserted = self
                    .store
                    .sync_discovered_session(sid, &harness_id, cwd, title, updated)
                    .map_err(|e| RpcError::new(-32603, e.to_string()))?;
                let changed = self
                    .store
                    .sync_project(sid, &harness_id, item)
                    .map_err(|e| RpcError::new(-32603, e.to_string()))?;
                if inserted || changed {
                    self.broadcast_session_summary(sid).await;
                }
            }
        }
        if let Some(obj) = res.as_object_mut() {
            if let Some(Value::Array(arr)) = obj.get_mut("sessions") {
                arr.retain(|item| {
                    item.get("sessionId")
                        .and_then(|v| v.as_str())
                        .map(|sid| !self.store.is_session_deleted(sid).unwrap_or(false))
                        .unwrap_or(true)
                });
            }
        }
        Ok(res)
    }

    // A replay must not consume notifications from an in-flight ACP prompt.
    // Prompt readers can still steer each other. Approvals and cancellation never wait here.
    async fn session_gate(&self, id: &str) -> Arc<RwLock<()>> {
        self.session_gates
            .lock()
            .await
            .entry(id.to_owned())
            .or_default()
            .clone()
    }

    async fn refresh_session(&self, client_id: &str, params: &Value) -> Result<Value, RpcError> {
        let id = require_str(params, "sessionId")?;
        let summary = self
            .store
            .get_session(id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?
            .ok_or_else(|| RpcError::new(-32002, "Unknown session"))?;
        if summary.harness_id != "codex"
            && (summary.run_state == "running" || summary.pending_approval_count > 0)
        {
            return Err(RpcError::new(-32011, "Session is busy"));
        }
        self.rpc_session_load(client_id, json!({"sessionId":id,"paged":true}))
            .await?;
        Ok(json!({"refreshed":true}))
    }

    async fn rpc_session_load(&self, client_id: &str, params: Value) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?.to_string();
        if self.store.is_session_deleted(&session_id).unwrap_or(false) {
            return Err(RpcError::new(
                -32002,
                format!("session has been deleted: {session_id}"),
            ));
        }
        let existing = self
            .store
            .get_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        let harness_id = existing
            .as_ref()
            .map(|s| s.harness_id.clone())
            .unwrap_or_else(|| "agy".to_string());
        let raw_cwd = params
            .get("cwd")
            .and_then(|v| v.as_str())
            .map(String::from)
            .or_else(|| existing.as_ref().map(|s| s.cwd.clone()))
            .unwrap_or_else(|| self.config.scratch_dir.display().to_string());
        let cwd = canonicalize_cwd(&raw_cwd);

        let gate = self.session_gate(&session_id).await;
        let _load = gate
            .try_write()
            .map_err(|_| RpcError::new(-32011, "Session is busy"))?;

        if let Some(session) = existing.as_ref().filter(|s| s.harness_id == "claude") {
            return self.read_claude(session).await;
        }
        if existing.is_none() {
            self.store
                .upsert_session(&NewSessionRecord {
                    session_id: session_id.clone(),
                    harness_id: harness_id.clone(),
                    session_kind: "workspace".to_string(),
                    workspace_id: None,
                    execution_mode: "local".to_string(),
                    cwd: cwd.clone(),
                    additional_directories: vec![],
                    source_repo_path: None,
                    worktree_branch: None,
                    worktree_base_ref: None,
                    title: "Imported Conversation".to_string(),
                    config_options: None,
                    modes: None,
                    run_state: "idle".to_string(),
                })
                .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        }

        let mut downstream_params = json!({
            "sessionId": session_id,
            "cwd": cwd,
            "mcpServers": params.get("mcpServers").cloned().unwrap_or_else(|| json!([]))
        });
        if harness_id == "codex" {
            downstream_params["paged"] = params["paged"].clone();
        }
        let call_res = self
            .supervisor
            .call_in_cwd(&harness_id, &cwd, "session/load", downstream_params)
            .await;

        self.flush_event_barrier().await;
        let result = call_res.map_err(|e| e.to_rpc_error())?;
        self.supervisor
            .mark_session_attached(&harness_id, &cwd, &session_id)
            .await;
        if result.get("configOptions").is_some() || result.get("modes").is_some() {
            self.store
                .update_session_config(
                    &session_id,
                    result.get("configOptions"),
                    result.get("modes"),
                )
                .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        }
        if harness_id != "codex" && params["paged"] != true {
            let legacy = self.clients.read().await.get(client_id).and_then(|slot| {
                matches!(slot.subscriptions.get(&session_id), Some(Delivery::Events))
                    .then(|| slot.tx.clone())
            });
            if let Some(tx) = legacy {
                if let EventReplay::Events { events, .. } = self
                    .store
                    .events_after(&session_id, 0)
                    .map_err(|e| RpcError::new(-32603, e.to_string()))?
                {
                    for event in events {
                        let frame =
                            json!({"jsonrpc":"2.0","method":event.method,"params":event.payload});
                        tx.send(frame.to_string())
                            .await
                            .map_err(|_| RpcError::new(-32002, "Client disconnected"))?;
                    }
                }
            }
        }
        self.broadcast_session_summary(&session_id).await;
        Ok(result)
    }

    async fn rpc_session_resume(&self, params: Value) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?.to_string();
        let existing = self
            .store
            .get_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        if let Some(session) = &existing {
            claude::writable(session)?;
        }
        let harness_id = existing
            .as_ref()
            .map(|s| s.harness_id.clone())
            .unwrap_or_else(|| "agy".to_string());
        let raw_cwd = params
            .get("cwd")
            .and_then(|v| v.as_str())
            .map(String::from)
            .or_else(|| existing.as_ref().map(|s| s.cwd.clone()))
            .unwrap_or_else(|| self.config.scratch_dir.display().to_string());
        let cwd = canonicalize_cwd(&raw_cwd);

        let res = self
            .supervisor
            .call_in_cwd(
                &harness_id,
                &cwd,
                "session/resume",
                json!({
                    "sessionId": session_id,
                    "cwd": cwd,
                    "mcpServers": params.get("mcpServers").cloned().unwrap_or_else(|| json!([]))
                }),
            )
            .await
            .map_err(|e| e.to_rpc_error())?;

        self.supervisor
            .mark_session_attached(&harness_id, &cwd, &session_id)
            .await;
        self.store
            .update_session_config(&session_id, res.get("configOptions"), res.get("modes"))
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        if harness_id == "claude" && existing.is_some_and(|session| session.closed) {
            self.store
                .reopen_session(&session_id)
                .map_err(|e| RpcError::new(-32603, e.to_string()))?;
            self.broadcast_session_summary(&session_id).await;
        }
        Ok(res)
    }

    async fn rpc_session_rename(&self, params: Value) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?.to_string();
        let raw_title = require_str(&params, "title")?;
        let trimmed = raw_title.trim();
        if trimmed.is_empty() {
            return Err(RpcError::new(-32602, "title cannot be empty"));
        }
        if self.store.is_session_deleted(&session_id).unwrap_or(false) {
            return Err(RpcError::new(
                -32002,
                format!("session has been deleted: {session_id}"),
            ));
        }
        if self
            .store
            .get_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?
            .is_some_and(|s| s.harness_id == "codex")
        {
            self.supervisor
                .call_default(
                    "codex",
                    "session/rename",
                    json!({"sessionId":session_id,"title":trimmed}),
                )
                .await
                .map_err(|e| e.to_rpc_error())?;
        }
        let summary = self
            .store
            .rename_session(&session_id, trimmed)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?
            .ok_or_else(|| RpcError::new(-32002, format!("session not found: {session_id}")))?;

        self.broadcast_all(
            "x-relativity/session.summaryChanged",
            json!({ "session": summary }),
        )
        .await;
        Ok(json!({ "session": summary }))
    }

    async fn rpc_session_delete(&self, params: Value) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?.to_string();
        let existing = self
            .store
            .get_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;

        let Some(summary) = existing else {
            if self.store.is_session_deleted(&session_id).unwrap_or(false) {
                return Ok(json!({ "deleted": true, "sessionId": session_id }));
            }
            return Err(RpcError::new(
                -32002,
                format!("session not found: {session_id}"),
            ));
        };

        if summary.run_state == "running" || summary.pending_approval_count > 0 {
            return Err(RpcError::new(
                -32011,
                "cannot delete a conversation while it is running or awaiting approval",
            ));
        }

        if !summary.read_only {
            if let Err(error) = self
                .supervisor
                .call_in_cwd(
                    &summary.harness_id,
                    &summary.cwd,
                    "session/close",
                    json!({ "sessionId": session_id }),
                )
                .await
            {
                warn!(?error, "Closing deleted session failed");
            }
        }
        self.supervisor
            .unmark_session_attached(&summary.harness_id, &summary.cwd, &session_id)
            .await;
        {
            let mut guard = self.session_gates.lock().await;
            guard.remove(&session_id);
        }
        {
            let mut clients = self.clients.write().await;
            for slot in clients.values_mut() {
                slot.subscriptions.remove(&session_id);
            }
        }

        self.store
            .delete_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        self.broadcast_all(
            "x-relativity/session.deleted",
            json!({ "sessionId": session_id }),
        )
        .await;
        Ok(json!({ "deleted": true, "sessionId": session_id }))
    }

    async fn rpc_session_close(&self, params: Value) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?.to_string();
        let existing = self
            .store
            .get_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        if let Some(session) = &existing {
            claude::writable(session)?;
        }
        let harness_id = existing
            .as_ref()
            .map(|s| s.harness_id.clone())
            .unwrap_or_else(|| "agy".to_string());
        let cwd = existing.as_ref().map(|s| s.cwd.as_str()).unwrap_or("");

        let res = self
            .supervisor
            .call_in_cwd(
                &harness_id,
                cwd,
                "session/close",
                json!({ "sessionId": session_id }),
            )
            .await
            .map_err(|e| e.to_rpc_error())?;

        self.supervisor
            .unmark_session_attached(&harness_id, cwd, &session_id)
            .await;
        let _ = self.store.mark_session_closed(&session_id);
        self.broadcast_session_summary(&session_id).await;
        Ok(res)
    }

    async fn rpc_session_fork(&self, params: Value) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?.to_string();
        let existing = self
            .store
            .get_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?;
        let harness_id = existing
            .as_ref()
            .map(|s| s.harness_id.clone())
            .unwrap_or_else(|| "agy".to_string());
        let cwd = existing
            .as_ref()
            .map(|s| s.cwd.clone())
            .unwrap_or_else(|| canonicalize_cwd(&self.config.scratch_dir.display().to_string()));
        let mut params = params;
        if harness_id == "claude" {
            params = json!({"sessionId":session_id, "cwd":cwd, "mcpServers":[]});
        } else if let Some(s) = &existing {
            let _ = self
                .supervisor
                .ensure_session_attached(&harness_id, &session_id, &s.cwd)
                .await
                .map_err(|e| e.to_rpc_error())?;
        }
        let res = self
            .supervisor
            .call_in_cwd(&harness_id, &cwd, "session/fork", params)
            .await
            .map_err(|e| e.to_rpc_error())?;
        if let Some(new_sid) = res.get("sessionId").and_then(|v| v.as_str()) {
            self.supervisor
                .mark_session_attached(&harness_id, &cwd, new_sid)
                .await;
            if let Some(src) = existing {
                self.store
                    .upsert_session(&NewSessionRecord {
                        session_id: new_sid.to_string(),
                        harness_id,
                        session_kind: src.session_kind,
                        workspace_id: src.workspace_id,
                        execution_mode: "local".to_string(),
                        cwd: src.cwd,
                        additional_directories: src.additional_directories,
                        source_repo_path: None,
                        worktree_branch: None,
                        worktree_base_ref: None,
                        title: format!("{} (Fork)", src.title),
                        config_options: res.get("configOptions").cloned().or(src.config_options),
                        modes: res.get("modes").cloned().or(src.modes),
                        run_state: "idle".to_string(),
                    })
                    .map_err(|e| RpcError::new(-32603, e.to_string()))?;
                self.broadcast_session_summary(new_sid).await;
            }
        }
        Ok(res)
    }

    async fn rpc_session_prompt(&self, client_id: &str, params: Value) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?.to_string();
        let summary = self
            .store
            .get_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?
            .ok_or_else(|| RpcError::new(-32002, format!("session not found: {session_id}")))?;

        let gate = self.session_gate(&session_id).await;
        claude::writable(&summary)?;
        if summary.harness_id == "claude" {
            claude::validate_prompt(&params)?;
        }
        let prompt_guard = gate.read().await;
        if let Some(resume_res) = self
            .supervisor
            .ensure_session_attached(&summary.harness_id, &session_id, &summary.cwd)
            .await
            .map_err(|e| e.to_rpc_error())?
        {
            let _ = self.store.update_session_config(
                &session_id,
                resume_res.get("configOptions"),
                resume_res.get("modes"),
            );
        }

        if summary.harness_id == "codex" {
            let root = crate::codex::upload_root(&self.config.data_dir, &session_id)
                .map_err(|error| error.to_rpc_error())?;
            let mut prepared = tokio::task::spawn_blocking(move || {
                crate::codex::prepare_inputs(&params["prompt"], &root)
            })
            .await
            .map_err(|error| RpcError::new(-32603, error.to_string()))?
            .map_err(|error| error.to_rpc_error())?;
            let mut request = json!({"sessionId":session_id});
            request["input"] = Value::Array(std::mem::take(&mut prepared.input));
            let result = self.supervisor
                .call_in_cwd("codex", &summary.cwd, "session/prompt", request)
                .await
                .map_err(|error| error.to_rpc_error());
            // A lost acknowledgement does not prove the host rejected the turn.
            if result.is_ok() || matches!(&result, Err(error) if error.code == -32002) {
                prepared.commit();
            }
            return result;
        }

        // Persist user prompt event so reconnects see the prompt in sequence
        if let Some(blocks) = params["prompt"].as_array() {
            let mut update = crate::workspace::attachment::user_message(blocks);
            update["messageId"] = json!(uuid::Uuid::new_v4().to_string());
            self.handle_session_update(json!({"sessionId":session_id,"update":update}))
                .await;
        }

        let _ = self
            .store
            .update_session_run_state(&session_id, "running");
        self.broadcast_session_summary(&session_id).await;

        let call_res = self
            .supervisor
            .call_in_cwd(&summary.harness_id, &summary.cwd, "session/prompt", params)
            .await;

        self.flush_event_barrier().await;
        let _ = self
            .store
            .update_session_run_state(&session_id, "idle");
        self.broadcast_session_summary(&session_id).await;

        drop(prompt_guard);
        // The ACP user echo is optimistic. A failed turn may have persisted some
        // input upstream, so check the harness instead of guessing what to undo.
        if call_res.is_err() {
            if let Err(error) = self
                .refresh_session(client_id, &json!({"sessionId":session_id}))
                .await
            {
                warn!(%session_id, ?error, "Could not reconcile failed ACP prompt");
            }
        }
        call_res.map_err(|e| e.to_rpc_error())
    }

    async fn rpc_session_cancel(&self, params: Value) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?.to_string();
        let summary = self
            .store
            .get_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?
            .ok_or_else(|| RpcError::new(-32002, format!("session not found: {session_id}")))?;

        claude::writable(&summary)?;
        let canceled = self.arbiter.cancel_for_session(&session_id).unwrap_or_default();
        for ap in canceled {
            if let Ok(rpc_id) = serde_json::from_value::<RpcId>(ap.upstream_rpc_id.clone()) {
                let _ = self
                    .supervisor
                    .send_response_for_session(
                        &summary.harness_id,
                        &session_id,
                        &summary.cwd,
                        rpc_id,
                        if summary.harness_id == "claude" && ap.tool_name == claude::FORM {
                            json!({"action":"cancel"})
                        } else {
                            permission_cancelled_result()
                        },
                    )
                    .await;
            }
            self.broadcast_all(
                "x-relativity/permission.resolved",
                json!({
                    "approvalId": ap.approval_id,
                    "sessionId": ap.session_id,
                    "optionId": Value::Null,
                    "resolvedBy": "session_canceled",
                    "status": "canceled"
                }),
            )
            .await;
        }

        let res = self
            .supervisor
            .call_in_cwd(&summary.harness_id, &summary.cwd, "session/cancel", params)
            .await
            .map_err(|e| e.to_rpc_error())?;
        if summary.harness_id == "claude" {
            return Ok(res);
        }

        let _ = self.store.update_session_run_state(&session_id, "idle");
        self.broadcast_session_summary(&session_id).await;
        Ok(res)
    }

    async fn rpc_session_set_mode(&self, params: Value) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?.to_string();
        let summary = self
            .store
            .get_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?
            .ok_or_else(|| RpcError::new(-32002, format!("session not found: {session_id}")))?;
        claude::writable(&summary)?;

        let _ = self
            .supervisor
            .ensure_session_attached(&summary.harness_id, &session_id, &summary.cwd)
            .await
            .map_err(|e| e.to_rpc_error())?;

        let res = self
            .supervisor
            .call_in_cwd(
                &summary.harness_id,
                &summary.cwd,
                "session/set_mode",
                params.clone(),
            )
            .await
            .map_err(|e| e.to_rpc_error())?;

        if let Some(mode_id) = params.get("modeId").and_then(|v| v.as_str()) {
            if let Some(mut modes) = summary.modes.clone() {
                if let Some(obj) = modes.as_object_mut() {
                    obj.insert("currentModeId".to_string(), Value::from(mode_id));
                }
                let _ = self
                    .store
                    .update_session_config(&session_id, None, Some(&modes));
                self.broadcast_session_summary(&session_id).await;
            }
        }
        Ok(res)
    }

    async fn rpc_session_set_config_option(&self, params: Value) -> Result<Value, RpcError> {
        let session_id = require_str(&params, "sessionId")?.to_string();
        let summary = self
            .store
            .get_session(&session_id)
            .map_err(|e| RpcError::new(-32603, e.to_string()))?
            .ok_or_else(|| RpcError::new(-32002, format!("session not found: {session_id}")))?;
        claude::writable(&summary)?;

        let _ = self
            .supervisor
            .ensure_session_attached(&summary.harness_id, &session_id, &summary.cwd)
            .await
            .map_err(|e| e.to_rpc_error())?;

        let res = self
            .supervisor
            .call_in_cwd(
                &summary.harness_id,
                &summary.cwd,
                "session/set_config_option",
                params,
            )
            .await
            .map_err(|e| e.to_rpc_error())?;

        if let Some(cfg_opts) = res.get("configOptions") {
            let _ = self
                .store
                .update_session_config(&session_id, Some(cfg_opts), None);
            self.broadcast_session_summary(&session_id).await;
        }
        Ok(res)
    }
}

fn require_str<'a>(val: &'a Value, field: &str) -> Result<&'a str, RpcError> {
    val.get(field)
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| RpcError::new(-32602, format!("missing string field: {field}")))
}
