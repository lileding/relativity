use crate::acp::codec::{parse_jsonrpc_line, JsonRpcMessage, JsonRpcResponse, RpcError};
use crate::admin::agy_cli;
use crate::admin::console::ADMIN_CONSOLE_HTML;
use crate::mux::Hub;
use crate::workspace::worktree;
use axum::extract::ws::{Message, WebSocket};
use axum::extract::{State, WebSocketUpgrade};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;
use tower_http::cors::CorsLayer;
use tracing::{debug, info};
use uuid::Uuid;

pub fn build_router(hub: Arc<Hub>) -> Router {
    Router::new()
        .route("/healthz", get(healthz))
        .route("/api/v2/info", get(api_info))
        .route("/ws/v2", get(ws_upgrade))
        .route("/admin", get(admin_console))
        .route(
            "/api/v2/admin/harnesses",
            get(admin_harnesses_list).post(admin_harnesses_upsert),
        )
        .route("/api/v2/admin/harnesses/delete", post(admin_harnesses_delete))
        .route("/api/v2/admin/harnesses/probe", post(admin_harnesses_probe))
        .route("/api/v2/admin/harnesses/reload", post(admin_harnesses_reload))
        .route("/api/v2/admin/inventory", get(admin_inventory))
        .route("/api/v2/admin/toggle", post(admin_toggle))
        .route("/api/v2/admin/worktrees", get(admin_worktrees))
        .route(
            "/api/v2/admin/worktrees/cleanup",
            post(admin_worktrees_cleanup),
        )
        .layer(CorsLayer::permissive())
        .with_state(hub)
}

async fn healthz() -> impl IntoResponse {
    Json(json!({ "ok": true }))
}

async fn admin_console() -> Html<&'static str> {
    Html(ADMIN_CONSOLE_HTML)
}

async fn api_info(State(hub): State<Arc<Hub>>, headers: HeaderMap) -> Response {
    if !is_authorized(&headers, &hub.config.api_token) {
        return unauthorized_response();
    }
    Json(hub.snapshot().await).into_response()
}

async fn admin_harnesses_list(State(hub): State<Arc<Hub>>, headers: HeaderMap) -> Response {
    if !is_authorized(&headers, &hub.config.api_token) {
        return unauthorized_response();
    }
    Json(hub.admin_harnesses_payload()).into_response()
}

async fn admin_harnesses_upsert(
    State(hub): State<Arc<Hub>>,
    headers: HeaderMap,
    Json(body): Json<crate::harness::HarnessConfig>,
) -> Response {
    if !is_authorized(&headers, &hub.config.api_token) {
        return unauthorized_response();
    }
    match hub.registry.upsert_harness(body) {
        Ok(spec) => {
            hub.supervisor.drop_harness(&spec.id).await;
            Json(json!({
                "harness": spec,
                "harnesses": hub.registry.list(),
            }))
            .into_response()
        }
        Err(err) => (StatusCode::BAD_REQUEST, Json(json!({ "error": err }))).into_response(),
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeleteHarnessPayload {
    id: String,
}

async fn admin_harnesses_delete(
    State(hub): State<Arc<Hub>>,
    headers: HeaderMap,
    Json(body): Json<DeleteHarnessPayload>,
) -> Response {
    if !is_authorized(&headers, &hub.config.api_token) {
        return unauthorized_response();
    }
    match hub.registry.delete_harness(&body.id) {
        Ok(deleted) => {
            hub.supervisor.drop_harness(&body.id).await;
            Json(json!({
                "deleted": deleted,
                "harnesses": hub.registry.list(),
            }))
            .into_response()
        }
        Err(err) => (StatusCode::BAD_REQUEST, Json(json!({ "error": err }))).into_response(),
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ProbeHarnessPayload {
    id: Option<String>,
    command: Option<String>,
    #[serde(default)]
    version_args: Vec<String>,
    #[serde(default)]
    env: std::collections::HashMap<String, String>,
}

async fn admin_harnesses_probe(
    State(hub): State<Arc<Hub>>,
    headers: HeaderMap,
    Json(body): Json<ProbeHarnessPayload>,
) -> Response {
    if !is_authorized(&headers, &hub.config.api_token) {
        return unauthorized_response();
    }
    if let Some(id) = body.id {
        let Some(spec) = hub.registry.get(&id) else {
            return (
                StatusCode::NOT_FOUND,
                Json(json!({ "error": format!("unknown harness id: {id}") })),
            )
                .into_response();
        };
        let res = hub
            .registry
            .probe_adhoc(&spec.command, &spec.version_args, &spec.env);
        return Json(res).into_response();
    }
    let Some(cmd) = body.command.filter(|c| !c.trim().is_empty()) else {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "error": "command is required" })),
        )
            .into_response();
    };
    let res = hub.registry.probe_adhoc(&cmd, &body.version_args, &body.env);
    Json(res).into_response()
}

async fn admin_harnesses_reload(State(hub): State<Arc<Hub>>, headers: HeaderMap) -> Response {
    if !is_authorized(&headers, &hub.config.api_token) {
        return unauthorized_response();
    }
    let harnesses = hub.registry.reload();
    Json(json!({ "harnesses": harnesses })).into_response()
}

async fn admin_inventory(State(hub): State<Arc<Hub>>, headers: HeaderMap) -> Response {
    if !is_authorized(&headers, &hub.config.api_token) {
        return unauthorized_response();
    }
    let inv = agy_cli::get_inventory(&hub.registry.agy_command());
    Json(inv).into_response()
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct TogglePayload {
    kind: String,
    name: String,
    enabled: bool,
}

async fn admin_toggle(
    State(hub): State<Arc<Hub>>,
    headers: HeaderMap,
    Json(body): Json<TogglePayload>,
) -> Response {
    if !is_authorized(&headers, &hub.config.api_token) {
        return unauthorized_response();
    }
    match agy_cli::toggle_item(
        &hub.registry.agy_command(),
        &body.kind,
        &body.name,
        body.enabled,
    ) {
        Ok(res) => Json(res).into_response(),
        Err(err) => (StatusCode::BAD_REQUEST, Json(json!({ "error": err }))).into_response(),
    }
}

async fn admin_worktrees(State(hub): State<Arc<Hub>>, headers: HeaderMap) -> Response {
    if !is_authorized(&headers, &hub.config.api_token) {
        return unauthorized_response();
    }
    let worktrees = worktree::list_worktrees(&hub.store, &hub.config.worktrees_dir, None, None);
    Json(json!({ "worktrees": worktrees })).into_response()
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CleanupPayload {
    session_id: String,
    #[serde(default = "default_true")]
    delete_branch: bool,
    #[serde(default)]
    force: bool,
}

fn default_true() -> bool {
    true
}

async fn admin_worktrees_cleanup(
    State(hub): State<Arc<Hub>>,
    headers: HeaderMap,
    Json(body): Json<CleanupPayload>,
) -> Response {
    if !is_authorized(&headers, &hub.config.api_token) {
        return unauthorized_response();
    }
    match worktree::cleanup_worktree(
        &hub.store,
        &hub.config.worktrees_dir,
        &body.session_id,
        body.delete_branch,
        body.force,
    ) {
        Ok(()) => Json(json!({ "cleaned": true, "sessionId": body.session_id })).into_response(),
        Err(worktree::WorktreeError::DirtyWorktree { dirty_files }) => (
            StatusCode::CONFLICT,
            Json(json!({
                "error": "worktree has uncommitted changes",
                "dirtyFiles": dirty_files
            })),
        )
            .into_response(),
        Err(worktree::WorktreeError::NotFound(msg)) => {
            (StatusCode::NOT_FOUND, Json(json!({ "error": msg }))).into_response()
        }
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
    }
}

async fn ws_upgrade(
    ws: WebSocketUpgrade,
    State(hub): State<Arc<Hub>>,
    headers: HeaderMap,
) -> Response {
    let header_authed = is_authorized(&headers, &hub.config.api_token);
    if headers.contains_key("authorization") && !header_authed {
        return unauthorized_response();
    }
    ws.on_upgrade(move |socket| handle_ws_connection(socket, hub, header_authed))
}

async fn handle_ws_connection(socket: WebSocket, hub: Arc<Hub>, initially_authed: bool) {
    let (mut ws_sink, mut ws_stream) = socket.split();
    let mut authed = initially_authed;

    if !authed {
        // Require x-relativity/auth within 5 seconds
        let auth_wait = tokio::time::timeout(Duration::from_secs(5), ws_stream.next()).await;
        match auth_wait {
            Ok(Some(Ok(Message::Text(txt)))) => {
                if let Ok(JsonRpcMessage::Request(req)) = parse_jsonrpc_line(&txt) {
                    if req.method == "x-relativity/auth" {
                        let tok = req
                            .params
                            .as_ref()
                            .and_then(|p| p.get("token"))
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        if tok == hub.config.api_token {
                            authed = true;
                            let resp = JsonRpcResponse::ok(req.id, json!({ "authenticated": true }));
                            if let Ok(s) = serde_json::to_string(&resp) {
                                let _ = ws_sink.send(Message::Text(s.into())).await;
                            }
                        } else {
                            let resp = JsonRpcResponse::err(
                                req.id,
                                RpcError::new(-32000, "invalid bearer token"),
                            );
                            if let Ok(s) = serde_json::to_string(&resp) {
                                let _ = ws_sink.send(Message::Text(s.into())).await;
                            }
                            return;
                        }
                    }
                }
                if !authed {
                    return;
                }
            }
            _ => return,
        }
    }

    let client_id = format!("cli_{}", &Uuid::new_v4().simple().to_string()[..8]);
    info!(client_id = %client_id, "WS client connected");
    let mut rx = hub.register_client(client_id.clone()).await;

    // Direct response channel for immediate request replies
    let (reply_tx, mut reply_rx) = mpsc::channel::<String>(256);

    let writer_task = tokio::spawn(async move {
        let mut ping_interval = tokio::time::interval(Duration::from_secs(15));
        ping_interval.tick().await;
        loop {
            tokio::select! {
                maybe_out = rx.recv() => {
                    match maybe_out {
                        Some(text) => {
                            if ws_sink.send(Message::Text(text.into())).await.is_err() {
                                break;
                            }
                        }
                        None => break,
                    }
                }
                maybe_reply = reply_rx.recv() => {
                    match maybe_reply {
                        Some(text) => {
                            if ws_sink.send(Message::Text(text.into())).await.is_err() {
                                break;
                            }
                        }
                        None => break,
                    }
                }
                _ = ping_interval.tick() => {
                    if ws_sink.send(Message::Ping(Vec::new().into())).await.is_err() {
                        break;
                    }
                }
            }
        }
        // Tungstenite queues the peer's close acknowledgement on the read half.
        if let Err(error) = ws_sink.flush().await {
            debug!(%error, "Could not flush WebSocket close acknowledgement");
        }
    });

    while let Some(msg_res) = ws_stream.next().await {
        let Ok(msg) = msg_res else { break };
        match msg {
            Message::Text(txt) => {
                match parse_jsonrpc_line(&txt) {
                    Ok(JsonRpcMessage::Request(req)) => {
                        // Spawn every request concurrently so long-running `session/prompt`
                        // never blocks `x-relativity/permission.respond`, `session/cancel`, or steering!
                        let hub_req = hub.clone();
                        let cid = client_id.clone();
                        let rtx = reply_tx.clone();
                        tokio::spawn(async move {
                            let resp = hub_req
                                .handle_client_request(
                                    &cid,
                                    req.id,
                                    &req.method,
                                    req.params.unwrap_or(Value::Null),
                                )
                                .await;
                            if let Ok(line) = serde_json::to_string(&resp) {
                                let _ = rtx.send(line).await;
                            }
                        });
                    }
                    Ok(JsonRpcMessage::Notification(notif)) => {
                        debug!(method = %notif.method, "ignoring client notification");
                    }
                    Ok(JsonRpcMessage::Response(_)) => {}
                    Err(err) => {
                        let resp = JsonRpcResponse::err(
                            crate::acp::codec::RpcId::Int(0),
                            RpcError::new(-32700, format!("parse error: {err}")),
                        );
                        if let Ok(line) = serde_json::to_string(&resp) {
                            let _ = reply_tx.send(line).await;
                        }
                    }
                }
            }
            Message::Close(_) => break,
            Message::Ping(_) | Message::Pong(_) | Message::Binary(_) => {}
        }
    }

    hub.unregister_client(&client_id).await;
    drop(reply_tx);
    let _ = writer_task.await;
    info!(client_id = %client_id, "WS client disconnected");
}

fn is_authorized(headers: &HeaderMap, expected_token: &str) -> bool {
    let Some(val) = headers.get("authorization").and_then(|v| v.to_str().ok()) else {
        return false;
    };
    let Some(token) = val.strip_prefix("Bearer ").or_else(|| val.strip_prefix("bearer ")) else {
        return false;
    };
    token.trim() == expected_token
}

fn unauthorized_response() -> Response {
    (
        StatusCode::UNAUTHORIZED,
        Json(json!({ "error": "unauthorized" })),
    )
        .into_response()
}
