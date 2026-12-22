use super::{invalid, str_field, Result};
use serde_json::{json, Value};

#[derive(Clone)]
pub(super) struct Request {
    pub thread: String,
    pub id: Value,
    pub method: String,
    pub params: Value,
}

pub(super) fn request_options(method: &str, params: &Value) -> Vec<Value> {
    let label = match method {
        "item/tool/requestUserInput" | "mcpServer/elicitation/request" => "Submit",
        "item/permissions/requestApproval" => "Allow for turn",
        _ => "Allow once",
    };
    let mut choices = vec![];
    let available = params["availableDecisions"].as_array();
    for (id, name, kind) in [
        ("accept", label, "allow_once"),
        ("acceptForSession", "Allow for session", "allow_always"),
        ("decline", "Decline", "reject_once"),
        ("cancel", "Cancel", "reject_once"),
    ] {
        let offered = match available {
            Some(values) => values.iter().any(|choice| choice == id),
            None => matches!(id, "accept" | "decline"),
        };
        if offered {
            choices.push(json!({"optionId":id,"name":name,"kind":kind}));
        }
    }
    choices
}

pub(super) fn request_result(
    method: &str,
    params: &Value,
    choice: &str,
    answers: &Value,
) -> Result<Value> {
    let offered = request_options(method, params);
    if choice != "cancel" && !offered.iter().any(|v| v["optionId"] == choice) {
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

#[test]
fn permission_and_form_responses_are_limited_to_the_request() {
    let p = json!({"permissions":{"network":{"enabled":true},"fileSystem":null}});
    let answer = request_result(
        "item/permissions/requestApproval",
        &p,
        "accept",
        &json!({"scope":"session"}),
    )
    .unwrap();
    assert_eq!(
        answer,
        json!({"permissions":{"network":{"enabled":true}},"scope":"turn"})
    );
    let p = json!({"mode":"form","requestedSchema":{"properties":{"enabled":{"type":"boolean"},"count":{"type":"integer"}},"required":["count"]}});
    assert!(request_result("mcpServer/elicitation/request", &p, "accept", &json!({})).is_err());
    let answer = request_result(
        "mcpServer/elicitation/request",
        &p,
        "accept",
        &json!({"count":"2","enabled":"true","extra":"unknown"}),
    )
    .unwrap();
    assert_eq!(answer["content"], json!({"count":2,"enabled":true}));
}

#[test]
fn command_choices_follow_the_server_and_require_explicit_session_scope() {
    let method = "item/commandExecution/requestApproval";
    let params = json!({"availableDecisions":["acceptForSession","cancel"]});
    let choices = request_options(method, &params);
    assert!(choices.iter().any(|v| v["optionId"] == "acceptForSession"));
    assert!(choices.iter().any(|v| v["optionId"] == "cancel"));
    assert!(!choices.iter().any(|v| v["optionId"] == "accept"));
    assert!(request_result(method, &params, "accept", &Value::Null).is_err());
    assert_eq!(
        request_result(method, &params, "acceptForSession", &Value::Null).unwrap()["decision"],
        "acceptForSession"
    );
    assert!(request_result(method, &json!({}), "acceptForSession", &Value::Null).is_err());
}
