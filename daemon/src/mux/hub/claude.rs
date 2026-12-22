use super::{Hub, RpcError};
use crate::store::SessionSummary;
use serde_json::{json, Value};
use std::{collections::HashSet, path::Path};

pub(super) const FORM: &str = "elicitation/create";

impl Hub {
    pub(super) async fn claude_config_update(
        &self,
        params: &Value,
    ) -> Result<(), crate::store::sqlite::StoreError> {
        let Some(id) = params["sessionId"].as_str() else {
            return Ok(());
        };
        let update = &params["update"];
        match update["sessionUpdate"].as_str() {
            Some("config_option_update") if update["configOptions"].is_array() => {
                self.store
                    .update_session_config(id, Some(&update["configOptions"]), None)?;
            }
            Some("current_mode_update") if update["currentModeId"].is_string() => {
                let Some(mut modes) = self.store.get_session(id)?.and_then(|s| s.modes) else {
                    return Ok(());
                };
                modes["currentModeId"] = update["currentModeId"].clone();
                self.store.update_session_config(id, None, Some(&modes))?;
            }
            _ => return Ok(()),
        }
        self.broadcast_session_summary(id).await;
        Ok(())
    }

    pub(super) async fn discover_claude(&self) -> Result<(), RpcError> {
        let mut params = json!({"_meta":{"harnessId":"claude"}});
        let mut cursors = HashSet::new();
        loop {
            let page = self.rpc_acp_session_list(params.clone()).await?;
            let Some(cursor) = page["nextCursor"].as_str().filter(|v| !v.is_empty()) else {
                return Ok(());
            };
            if !cursors.insert(cursor.to_owned()) {
                return Err(RpcError::new(-32603, "Repeated Claude session cursor"));
            }
            params["cursor"] = json!(cursor);
        }
    }

    pub(super) fn allowed_claude_session(&self, item: &Value) -> bool {
        let Some(cwd) = item["cwd"]
            .as_str()
            .map(Path::new)
            .filter(|p| p.is_absolute() && p.is_dir())
            .and_then(|p| p.canonicalize().ok())
        else {
            return false;
        };
        self.config
            .workspace_roots
            .iter()
            .any(|root| root.canonicalize().is_ok_and(|root| cwd.starts_with(root)))
    }

    pub(super) async fn read_claude(&self, session: &SessionSummary) -> Result<Value, RpcError> {
        let id = &session.session_id;
        let cursor = if session.read_only {
            self.store
                .claude_cursor(id)
                .map_err(|e| RpcError::new(-32603, e.to_string()))?
        } else {
            None
        };
        let mut request = json!({"sessionId":id,"cwd":session.cwd,"replayFrom":{"type":"start"}});
        if let Some(cursor) = cursor {
            request["replayFrom"] = json!({"type":"cursor","cursorId":cursor});
        }
        // A separate reader avoids sending history through the live writer.
        let read = |params| {
            self.supervisor
                .call_default("claude", "_session/read", params)
        };
        let result = match read(request.clone()).await {
            Err(crate::acp::supervisor::SupervisorError::Rpc {
                code: -32602,
                data: Some(data),
                ..
            }) if request["replayFrom"]["type"] == "cursor"
                && data["reason"] == "invalid_cursor" =>
            {
                request["replayFrom"] = json!({"type":"start"});
                read(request).await
            }
            Err(crate::acp::supervisor::SupervisorError::Rpc {
                code: -32002,
                data: Some(data),
                ..
            }) if !session.read_only
                && data["sessionId"] == *id
                && self
                    .store
                    .history(id, &json!({"limit":1}))
                    .map_err(|e| RpcError::new(-32603, e.to_string()))?["messages"]
                    .as_array()
                    .is_some_and(Vec::is_empty) =>
            {
                // Claude creates the transcript on the first turn, not on session/new.
                Ok(json!({}))
            }
            result => result,
        };
        result.map_err(|e| e.to_rpc_error())
    }
}

pub(super) fn writable(session: &SessionSummary) -> Result<(), RpcError> {
    if session.read_only {
        return Err(RpcError::new(
            -32011,
            "External Claude session is read-only. Fork to continue.",
        ));
    }
    Ok(())
}

pub(super) fn validate_prompt(params: &Value) -> Result<(), RpcError> {
    for block in params["prompt"]
        .as_array()
        .ok_or_else(|| RpcError::new(-32602, "Missing Claude prompt"))?
    {
        let resource = &block["resource"];
        let mime = if block["type"] == "image" {
            &block["mimeType"]
        } else if block["type"] == "resource" && resource["blob"].is_string() {
            &resource["mimeType"]
        } else {
            continue;
        };
        let mime = mime
            .as_str()
            .unwrap_or("")
            .split(';')
            .next()
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        if !matches!(
            mime.as_str(),
            "image/jpeg"
                | "image/png"
                | "image/webp"
                | "image/gif"
                | "application/pdf"
                | "application/json"
                | "application/xml"
                | "application/javascript"
                | "application/typescript"
                | "application/x-yaml"
                | "application/yaml"
                | "application/toml"
                | "application/x-sh"
                | "application/sql"
                | "application/graphql"
        ) && !mime.starts_with("text/")
            && !mime.ends_with("+json")
            && !mime.ends_with("+xml")
        {
            return Err(RpcError::new(
                -32602,
                format!("Unsupported Claude attachment type: {mime}"),
            ));
        }
    }
    Ok(())
}
