use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// JSON-RPC 2.0 id supporting both integer and string (Phase 0 observed downstream string ids like "jetski-acp-front:3").
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(untagged)]
pub enum RpcId {
    Int(i64),
    Str(String),
}

impl RpcId {
    pub fn as_json_string(&self) -> String {
        serde_json::to_string(self).unwrap_or_else(|_| "0".to_string())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
}

impl RpcError {
    pub fn new(code: i64, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            data: None,
        }
    }

    pub fn with_data(code: i64, message: impl Into<String>, data: Value) -> Self {
        Self {
            code,
            message: message.into(),
            data: Some(data),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JsonRpcRequest {
    pub jsonrpc: String,
    pub id: RpcId,
    pub method: String,
    #[serde(default)]
    pub params: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JsonRpcNotification {
    pub jsonrpc: String,
    pub method: String,
    #[serde(default)]
    pub params: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JsonRpcResponse {
    pub jsonrpc: String,
    pub id: RpcId,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<RpcError>,
}

impl JsonRpcResponse {
    pub fn ok(id: RpcId, result: Value) -> Self {
        Self {
            jsonrpc: "2.0".to_string(),
            id,
            result: Some(result),
            error: None,
        }
    }

    pub fn err(id: RpcId, error: RpcError) -> Self {
        Self {
            jsonrpc: "2.0".to_string(),
            id,
            result: None,
            error: Some(error),
        }
    }
}

#[derive(Debug, Clone)]
pub enum JsonRpcMessage {
    Request(JsonRpcRequest),
    Response(JsonRpcResponse),
    Notification(JsonRpcNotification),
}

pub fn parse_jsonrpc_line(line: &str) -> Result<JsonRpcMessage, serde_json::Error> {
    let val: Value = serde_json::from_str(line)?;
    let obj = val.as_object();
    let has_id = obj.map(|m| m.contains_key("id") && !m["id"].is_null()).unwrap_or(false);
    let has_method = obj.and_then(|m| m.get("method")).and_then(|v| v.as_str()).is_some();

    if has_id && has_method {
        Ok(JsonRpcMessage::Request(serde_json::from_value(val)?))
    } else if has_id {
        Ok(JsonRpcMessage::Response(serde_json::from_value(val)?))
    } else {
        Ok(JsonRpcMessage::Notification(serde_json::from_value(val)?))
    }
}

/// Phase 0 verified permission selection response shape:
/// `{"outcome": {"outcome": "selected", "optionId": option_id}}`
pub fn permission_selected_result(option_id: &str) -> Value {
    json!({
        "outcome": {
            "outcome": "selected",
            "optionId": option_id
        }
    })
}

pub fn permission_cancelled_result() -> Value {
    json!({
        "outcome": {
            "outcome": "cancelled"
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_string_and_int_rpc_ids() {
        let s = r#"{"jsonrpc":"2.0","id":"jetski-acp-front:3","method":"session/request_permission","params":{"sessionId":"s1"}}"#;
        match parse_jsonrpc_line(s).unwrap() {
            JsonRpcMessage::Request(req) => {
                assert_eq!(req.id, RpcId::Str("jetski-acp-front:3".to_string()));
                assert_eq!(req.method, "session/request_permission");
            }
            other => panic!("expected request, got {other:?}"),
        }

        let i = r#"{"jsonrpc":"2.0","id":42,"result":{"stopReason":"end_turn"}}"#;
        match parse_jsonrpc_line(i).unwrap() {
            JsonRpcMessage::Response(resp) => {
                assert_eq!(resp.id, RpcId::Int(42));
                assert!(resp.error.is_none());
            }
            other => panic!("expected response, got {other:?}"),
        }

        let n = r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk"}}}"#;
        match parse_jsonrpc_line(n).unwrap() {
            JsonRpcMessage::Notification(notif) => {
                assert_eq!(notif.method, "session/update");
            }
            other => panic!("expected notification, got {other:?}"),
        }
    }

    #[test]
    fn builds_nested_permission_outcome() {
        let res = permission_selected_result("allow");
        assert_eq!(res["outcome"]["outcome"], "selected");
        assert_eq!(res["outcome"]["optionId"], "allow");

        let cancelled = permission_cancelled_result();
        assert_eq!(cancelled["outcome"]["outcome"], "cancelled");
    }
}
