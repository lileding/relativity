use crate::acp::codec::RpcId;
use crate::store::{ApprovalRecord, ApprovalResolutionOutcome, SqliteStore};
use serde_json::Value;
use uuid::Uuid;

#[derive(Clone)]
pub struct ApprovalArbiter {
    store: SqliteStore,
}

impl ApprovalArbiter {
    pub fn new(store: SqliteStore) -> Self {
        Self { store }
    }

    pub fn register_permission_request(
        &self,
        rpc_id: &RpcId,
        params: &Value,
    ) -> Result<ApprovalRecord, String> {
        let session_id = params
            .get("sessionId")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let tool_call = params.get("toolCall").cloned().unwrap_or(Value::Null);
        let options = params
            .get("options")
            .cloned()
            .unwrap_or_else(|| Value::Array(Vec::new()));
        let tool_name = tool_call
            .get("name")
            .or_else(|| tool_call.get("title"))
            .and_then(|v| v.as_str())
            .unwrap_or("tool")
            .to_string();

        let approval_id = format!("ap_{}", &Uuid::new_v4().simple().to_string()[..12]);
        let rpc_id_val = serde_json::to_value(rpc_id).unwrap_or(Value::Null);

        self.store
            .insert_pending_approval(
                &approval_id,
                &session_id,
                &rpc_id_val,
                &tool_name,
                &tool_call,
                &options,
            )
            .map_err(|e| e.to_string())
    }

    pub fn respond(
        &self,
        approval_id: &str,
        option_id: &str,
        resolved_by: &str,
    ) -> Result<ApprovalResolutionOutcome, String> {
        self.store
            .resolve_approval_cas(approval_id, option_id, resolved_by)
            .map_err(|e| e.to_string())
    }

    pub fn cancel_for_session(&self, session_id: &str) -> Result<Vec<ApprovalRecord>, String> {
        self.store
            .cancel_session_approvals(session_id)
            .map_err(|e| e.to_string())
    }

    pub fn list_pending(&self, session_id: Option<&str>) -> Result<Vec<ApprovalRecord>, String> {
        self.store
            .list_pending_approvals(session_id)
            .map_err(|e| e.to_string())
    }
}
