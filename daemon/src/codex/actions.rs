use super::{invalid, str_field, Result};
use serde_json::{json, Value};

// The host chooses both the RPC and the scope. No client-supplied RPC parameters are forwarded.
pub(super) fn operation(
    action: &str,
    id: &str,
    cwd: &str,
    p: &Value,
) -> Result<(&'static str, Value)> {
    let thread = json!({"threadId":id});
    let text = || {
        str_field(p, "text").and_then(|s| {
            if s.trim().is_empty() || s.len() > 65536 {
                Err(invalid("Missing or oversized text"))
            } else {
                Ok(s)
            }
        })
    };
    let key = || str_field(p, "key");
    let input = || text().map(|s| json!([{"type":"text","text":s,"text_elements":[]}]));
    let cursor = p["cursor"].as_str();
    let page = json!({"threadId":id,"cursor":cursor,"limit":50});
    let host_page = json!({"cursor":cursor,"limit":50});
    Ok(match action {
        "search" => (
            "thread/search",
            json!({"searchTerm":text()?,"limit":30,"cursor":cursor}),
        ),
        "archived" => (
            "thread/list",
            json!({"archived":true,"limit":30,"cursor":cursor}),
        ),
        "archive" => ("thread/archive", thread),
        "restore" => ("thread/unarchive", json!({"threadId":key()?})),
        "compact" => ("thread/compact/start", thread),
        "revert" => (
            "thread/revert",
            json!({"threadId":id,"beforeTurnId":key()?}),
        ),
        "sections" => ("threadSection/list", host_page),
        "attachments" => ("thread/attachment/list", page),
        "memory" => ("thread/memory/read", thread),
        "files" => {
            let root = std::path::Path::new(cwd);
            if !root.is_absolute() || root.parent().is_none() {
                return Err(invalid("Invalid project directory"));
            }
            ("fs/readDirectory", json!({"path":cwd}))
        }
        "reorder" => {
            let ids = p["ids"]
                .as_array()
                .filter(|list| !list.is_empty())
                .ok_or_else(|| invalid("Missing queue order"))?;
            let mut unique = std::collections::HashSet::new();
            for id in ids {
                if !id
                    .as_str()
                    .is_some_and(|s| !s.is_empty() && unique.insert(s))
                {
                    return Err(invalid("Invalid queue order"));
                }
            }
            (
                "thread/queue/reorder",
                json!({"threadId":id,"queuedSubmissionIds":ids}),
            )
        }
        "projects" => ("project/list", host_page),
        "queue" => ("thread/queue/list", page),
        "enqueue" => (
            "thread/queue/add",
            json!({"threadId":id,"clientUserMessageId":uuid::Uuid::new_v4().to_string(),"input":input()?}),
        ),
        "editQueued" => (
            "thread/queue/update",
            json!({"threadId":id,"queuedSubmissionId":key()?,"input":input()?}),
        ),
        "startQueued" => (
            "thread/queue/start",
            json!({"threadId":id,"queuedSubmissionId":key()?}),
        ),
        "removeQueued" => (
            "thread/queue/delete",
            json!({"threadId":id,"queuedSubmissionId":key()?}),
        ),
        "goal" => ("thread/goal/get", thread),
        "setGoal" => (
            "thread/goal/set",
            json!({"threadId":id,"objective":text()?,"origin":"user"}),
        ),
        "clearGoal" => ("thread/goal/clear", json!({"threadId":id,"origin":"user"})),
        "setModel" => (
            "thread/settings/update",
            json!({"threadId":id,"model":key()?}),
        ),
        "models" => ("model/list", host_page),
        "providers" => ("modelProvider/list", json!({})),
        "permissions" => (
            "permissionProfile/list",
            json!({"cwd":cwd,"cursor":cursor,"limit":50}),
        ),
        "skills" => ("skills/list", json!({"cwds":[cwd]})),
        "hooks" => ("hooks/list", json!({"cwds":[cwd],"threadId":id})),
        "plugins" => ("plugin/installed", json!({"cwds":[cwd]})),
        "apps" => ("app/list", page),
        "mcp" => ("mcpServerStatus/list", page),
        "features" => ("experimentalFeature/list", host_page),
        "terminals" => ("thread/backgroundTerminals/list", page),
        "stopTerminal" => (
            "thread/backgroundTerminals/terminate",
            json!({"threadId":id,"processId":key()?}),
        ),
        "voices" => ("thread/realtime/listVoices", json!({})),
        "account" => ("account/read", json!({"refreshToken":false})),
        "usage" => ("account/usage/read", thread),
        "limits" => ("account/rateLimits/read", Value::Null),
        "remote" => ("remoteControl/status/read", Value::Null),
        _ => return Err(invalid("Unsupported Codex action")),
    })
}

fn fields(value: &Value, names: &[&str]) -> String {
    names
        .iter()
        .filter_map(|key| {
            let field = &value[*key];
            match field {
                Value::String(s) if !s.is_empty() => Some(s.clone()),
                Value::Bool(_) | Value::Number(_) => Some(format!("{key}: {field}")),
                _ => None,
            }
        })
        .collect::<Vec<_>>()
        .join(" · ")
}

pub(super) fn display(action: &str, result: &Value) -> Value {
    let mut rows = Vec::new();
    let mut add = |title: &str, detail: String, key: &Value| {
        if !title.is_empty() {
            rows.push(json!({"title":title,"detail":detail,"key":key.as_str()}));
        }
    };
    let data = |name: &str| result[name].as_array().into_iter().flatten();
    match action {
        "memory" => {
            if let Some(text) = result["summary"].as_str() {
                add("Memory", text.to_owned(), &Value::Null);
            }
        }
        "files" => {
            for entry in data("entries") {
                if let Some(name) = entry["fileName"].as_str().filter(|s| !s.starts_with('.')) {
                    let kind = if entry["isDirectory"] == true {
                        "Directory"
                    } else if entry["isFile"] == true {
                        "File"
                    } else {
                        continue;
                    };
                    add(name, kind.into(), &Value::Null);
                }
            }
        }
        "attachments" => {
            for item in data("data") {
                if let Some(kind) = item["attachmentType"].as_str() {
                    add(kind, fields(item, &["createdAt"]), &item["id"]);
                }
            }
        }
        "account" if result["account"].is_null() => {
            add("Account", "Not signed in".to_owned(), &Value::Null)
        }
        "account" => add(
            "Account",
            fields(&result["account"], &["type", "planType", "workspaceName"]),
            &Value::Null,
        ),
        "usage" => add(
            "Tokens",
            fields(
                &result["summary"],
                &[
                    "lifetimeTokens",
                    "peakDailyTokens",
                    "longestRunningTurnSec",
                    "currentStreakDays",
                ],
            ),
            &Value::Null,
        ),
        "remote" => add(
            "Remote control",
            fields(result, &["serverName", "status"]),
            &Value::Null,
        ),
        "goal" => {
            if let Some(objective) = result["goal"]["objective"].as_str() {
                add(
                    objective,
                    fields(&result["goal"], &["status", "tokensUsed", "tokenBudget"]),
                    &Value::Null,
                );
            }
        }
        "limits" => {
            for key in ["primary", "secondary"] {
                let window = &result["rateLimits"][key];
                if let Some(percent) = window["usedPercent"].as_f64() {
                    add(
                        key,
                        format!("{percent}% used · {} min", window["windowDurationMins"]),
                        &Value::Null,
                    );
                }
            }
        }
        "voices" => {
            for v in ["v1", "v2", "v3"] {
                for voice in result["voices"][v]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                {
                    add(voice, v.into(), &Value::Null);
                }
            }
        }
        "skills" | "plugins" | "hooks" => {
            let groups = if action == "plugins" {
                "marketplaces"
            } else {
                "data"
            };
            for group in data(groups) {
                for item in group[action].as_array().into_iter().flatten() {
                    let title = item["name"]
                        .as_str()
                        .or_else(|| item["eventName"].as_str())
                        .unwrap_or_default();
                    add(
                        title,
                        fields(
                            item,
                            &["shortDescription", "version", "enabled", "trustStatus"],
                        ),
                        &item["id"],
                    );
                }
            }
        }
        _ => {
            for row in data("data") {
                match action {
                    "search" | "archived" => {
                        let item = if action == "search" {
                            &row["thread"]
                        } else {
                            row
                        };
                        add(
                            item["name"]
                                .as_str()
                                .or_else(|| item["preview"].as_str())
                                .unwrap_or("Conversation"),
                            fields(row, &["snippet"]),
                            &item["id"],
                        );
                    }
                    "queue" => {
                        let text = row["input"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter_map(|b| b["text"].as_str())
                            .collect::<Vec<_>>()
                            .join("\n");
                        add(
                            if text.is_empty() { "Attachment" } else { &text },
                            String::new(),
                            &row["id"],
                        );
                    }
                    "terminals" => add(
                        row["command"].as_str().unwrap_or("Process"),
                        fields(row, &["cwd", "osPid", "cpuPercent"]),
                        &row["processId"],
                    ),
                    _ => {
                        let title = row["displayName"]
                            .as_str()
                            .or_else(|| row["name"].as_str())
                            .or_else(|| row["id"].as_str())
                            .unwrap_or_default();
                        add(
                            title,
                            fields(
                                row,
                                &[
                                    "description",
                                    "enabled",
                                    "isEnabled",
                                    "allowed",
                                    "authStatus",
                                    "stage",
                                ],
                            ),
                            &row["id"],
                        );
                    }
                }
            }
        }
    }
    json!({"rows":rows,"nextCursor":result["nextCursor"].as_str()})
}
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_scope_and_host_only_actions_cannot_be_overridden() {
        let user = json!({"threadId":"other","config":{"foo":"bar"},"cwd":"/","text":"hello"});
        let (method, args) = operation("enqueue", "shared", "/project", &user).unwrap();
        assert_eq!(method, "thread/queue/add");
        assert_eq!(args["threadId"], "shared");
        assert_eq!(args["input"][0]["text"], "hello");
        assert!(args.get("config").is_none());
        assert!(args.get("cwd").is_none());
        for key in [
            "command/exec",
            "config/read",
            "account/login/start",
            "account/logout",
            "fs/writeFile",
        ] {
            assert!(operation(key, "shared", "/project", &user).is_err());
        }
    }

    #[test]
    fn provider_and_usage_panels_project_only_display_fields() {
        let providers = display(
            "providers",
            &json!({"data":[{"name":"Cloud","id":"cloud","settings":{"redacted":"do-not-copy"}}]}),
        );
        assert!(providers.to_string().contains("Cloud"));
        assert!(!providers.to_string().contains("do-not-copy"));
        let usage = display(
            "limits",
            &json!({"accountId":"do-not-copy","rateLimits":{"primary":{"usedPercent":42,"windowDurationMins":300}}}),
        );
        assert!(usage.to_string().contains("42"));
        assert!(!usage.to_string().contains("do-not-copy"));
    }
}

#[test]
fn restore_targets_the_selected_archived_thread() {
    let input = json!({"key":"archived-thread","threadId":"forged"});
    let (_, args) = operation("restore", "current", "/project", &input).unwrap();
    assert_eq!(args, json!({"threadId":"archived-thread"}));
    assert!(operation("restore", "current", "/project", &json!({})).is_err());
}

#[test]
fn workspace_browsing_and_queue_edits_are_scoped() {
    let args = json!({"cwd":"/","path":"/","ids":["a","b"]});
    let (_, dir) = operation("files", "shared", "/project", &args).unwrap();
    assert_eq!(dir, json!({"path":"/project"}));
    let listing = display(
        "files",
        &json!({"entries":[{"fileName":"src","isDirectory":true},{"fileName":".env","isFile":true}]}),
    );
    assert!(listing.to_string().contains("src"));
    assert!(!listing.to_string().contains(".env"));
    let (_, queue) = operation("reorder", "shared", "/project", &args).unwrap();
    assert_eq!(
        queue,
        json!({"threadId":"shared","queuedSubmissionIds":["a","b"]})
    );
    assert!(operation("reorder", "shared", "/project", &json!({"ids":["a","a"]})).is_err());
}

#[test]
fn settings_only_forward_the_model_selection() {
    let p = json!({"key":"example","sandboxPolicy":"dangerFullAccess","cwd":"/"});
    let (method, args) = operation("setModel", "shared", "/project", &p).unwrap();
    assert_eq!(method, "thread/settings/update");
    assert_eq!(args, json!({"threadId":"shared","model":"example"}));
}
