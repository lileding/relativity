use super::{invalid, str_field, Result};
use serde_json::{json, Value};

#[derive(Clone)]
pub(super) struct Request {
    pub thread: String,
    pub id: Value,
    pub method: String,
    pub params: Value,
}

pub(super) fn request_result(
    method: &str,
    params: &Value,
    choice: &str,
    answers: &Value,
) -> Result<Value> {
    if !matches!(choice, "accept" | "decline" | "cancel") {
        return Err(invalid("Invalid Codex decision"));
    }
    let accept = choice == "accept";
    match method {
        "item/commandExecution/requestApproval" | "item/fileChange/requestApproval" => {
            if params["availableDecisions"]
                .as_array()
                .is_some_and(|choices| !choices.iter().any(|v| v == choice))
            {
                return Err(invalid("Decision not offered by Codex"));
            }
            Ok(json!({"decision":choice}))
        }
        "execCommandApproval" | "applyPatchApproval" => {
            Ok(json!({"decision":if accept {"approved"} else {"abort"}}))
        }
        "item/permissions/requestApproval" => {
            let mut permissions = json!({});
            if accept {
                for key in ["network", "fileSystem"] {
                    if params["permissions"][key].is_object() {
                        permissions[key] = params["permissions"][key].clone();
                    }
                }
            }
            Ok(json!({"permissions":permissions,"scope":"turn"}))
        }
        "item/tool/requestUserInput" => {
            let mut result = json!({});
            if accept {
                for question in params["questions"]
                    .as_array()
                    .ok_or_else(|| invalid("Missing questions"))?
                {
                    let id = str_field(question, "id")?;
                    let values = answers[id]
                        .as_array()
                        .filter(|values| {
                            !values.is_empty()
                                && values
                                    .iter()
                                    .all(|v| v.as_str().is_some_and(|s| !s.trim().is_empty()))
                        })
                        .ok_or_else(|| invalid("Missing Codex answer"))?;
                    result[id] = json!({"answers":values});
                }
            }
            Ok(json!({"answers":result}))
        }
        "mcpServer/elicitation/request" => {
            let mut content = Value::Null;
            if accept {
                if params["mode"] != "form" {
                    return Err(invalid("Complete this request on the host"));
                }
                let schema = &params["requestedSchema"];
                let fields = schema["properties"]
                    .as_object()
                    .ok_or_else(|| invalid("Invalid MCP schema"))?;
                content = json!({});
                for (name, field) in fields {
                    let Some(value) = answers[name].as_str().filter(|v| !v.is_empty()) else {
                        if schema["required"]
                            .as_array()
                            .is_some_and(|keys| keys.contains(&json!(name)))
                        {
                            return Err(invalid("Required MCP field missing"));
                        }
                        continue;
                    };
                    let parsed = match field["type"].as_str() {
                        Some("string") => json!(value),
                        Some("integer") => json!(value
                            .parse::<i64>()
                            .map_err(|_| invalid("Expected integer"))?),
                        Some("number") => json!(value
                            .parse::<f64>()
                            .ok()
                            .filter(|n| n.is_finite())
                            .ok_or_else(|| invalid("Expected number"))?),
                        Some("boolean") => json!(value
                            .parse::<bool>()
                            .map_err(|_| invalid("Expected true or false"))?),
                        _ => return Err(invalid("Unsupported MCP field")),
                    };
                    if field["enum"]
                        .as_array()
                        .is_some_and(|options| !options.contains(&parsed))
                    {
                        return Err(invalid("Invalid MCP selection"));
                    }
                    content[name] = parsed;
                }
            }
            Ok(json!({"action":choice,"content":content,"_meta":null}))
        }
        _ => Err(invalid("Unsupported Codex request")),
    }
}
