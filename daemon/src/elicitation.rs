use crate::acp::codec::RpcError;
use serde_json::{json, Value};

fn invalid(reason: &str) -> RpcError {
    RpcError::new(-32602, reason)
}

fn check_choice(field: &Value, value: &Value) -> Result<(), RpcError> {
    if field["enum"]
        .as_array()
        .is_some_and(|list| !list.contains(value))
        || ["oneOf", "anyOf"].iter().any(|key| {
            field[key]
                .as_array()
                .is_some_and(|list| !list.iter().any(|item| item["const"] == *value))
        })
    {
        return Err(invalid("Invalid MCP selection"));
    }
    Ok(())
}

pub(crate) fn content(params: &Value, answers: &Value) -> Result<Value, RpcError> {
    if params["mode"] != "form" {
        return Err(invalid("Complete this request on the host"));
    }
    let schema = &params["requestedSchema"];
    let fields = schema["properties"]
        .as_object()
        .ok_or_else(|| invalid("Invalid MCP schema"))?;
    let mut content = json!({});
    for (name, field) in fields {
        let answer = &answers[name];
        if answer.is_null() || answer == "" || answer.as_array().is_some_and(Vec::is_empty) {
            if schema["required"]
                .as_array()
                .is_some_and(|keys| keys.contains(&json!(name)))
            {
                return Err(invalid("Required MCP field missing"));
            }
            continue;
        }
        let parsed = if field["type"] == "array" {
            let choices = answer
                .as_array()
                .ok_or_else(|| invalid("Expected multiple selections"))?;
            for choice in choices {
                if !choice.is_string() {
                    return Err(invalid("Expected a text selection"));
                }
                check_choice(&field["items"], choice)?;
            }
            answer.clone()
        } else {
            let value = answer
                .as_str()
                .ok_or_else(|| invalid("Expected a text answer"))?;
            match field["type"].as_str() {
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
            }
        };
        check_choice(field, &parsed)?;
        content[name] = parsed;
    }
    Ok(content)
}
