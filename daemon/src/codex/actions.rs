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
    let key = || {
        str_field(p, "key").and_then(|key| {
            if key.trim().is_empty() || key.len() > 1024 {
                Err(invalid("Invalid action target"))
            } else {
                Ok(key)
            }
        })
    };
    let input = || text().map(|s| json!([{"type":"text","text":s,"text_elements":[]}]));
    let cursor = p["cursor"].as_str();
    let page = json!({"threadId":id,"cursor":cursor,"limit":50});
    let host_page = json!({"cursor":cursor,"limit":50});
    Ok(match action {
        "find" => (
            "thread/searchOccurrences",
            json!({"threadId":id,"searchTerm":text()?,"limit":50,"cursor":cursor}),
        ),
        "timeline" => ("thread/timeline/list", page),
        "configuration" => ("config/read", json!({"cwd":cwd,"includeLayers":false})),
        "requirements" => ("configRequirements/read", Value::Null),
        "gateway" => ("account/gatewayOAuth/read", json!({})),
        "voiceSettings" => ("account/voiceSettings/read", json!({})),
        "selectVoice" => ("account/voiceSettings/write", json!({"voice":key()?})),
        "appDetails" => (
            "app/read",
            json!({"threadId":id,"appIds":[key()?],"includeTools":true}),
        ),
        "enableSkill" | "disableSkill" => {
            let path = key()?;
            if !std::path::Path::new(path).is_absolute() {
                return Err(invalid("Expected an installed skill path"));
            }
            (
                "skills/config/write",
                json!({"path":path,"enabled":action=="enableSkill"}),
            )
        }
        "defaultProvider" => ("modelProvider/default/set", json!({"providerId":key()?})),
        "remoteClients" => ("remoteControl/client/list", host_page),
        "pluginDetails" | "installedPluginDetails" => ("plugin/read", json!({})),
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
        "createSection" => ("threadSection/create", json!({"name":text()?})),
        "renameSection" => (
            "threadSection/update",
            json!({"sectionId":key()?,"name":text()?}),
        ),
        "deleteSection" => ("threadSection/delete", json!({"sectionId":key()?})),
        "moveToSection" => (
            "thread/section/move",
            json!({"threadId":id,"sectionId":key()?}),
        ),
        "leaveSection" => (
            "thread/section/move",
            json!({"threadId":id,"sectionId":null}),
        ),
        "renameProject" => ("project/update", json!({"projectId":key()?,"name":text()?})),
        "projectDetails" => ("project/read", json!({"projectId":key()?})),
        "sections" => ("threadSection/list", host_page),
        "attachments" => ("thread/attachment/list", page),
        "memory" => ("thread/memory/read", thread),
        "files" | "createProject" | "fileSearch" | "pluginSearch" => {
            let root = std::path::Path::new(cwd);
            if !root.is_absolute() || root.parent().is_none() {
                return Err(invalid("Invalid project directory"));
            }
            if action == "fileSearch" {
                (
                    "fuzzyFileSearch",
                    json!({"roots":[cwd],"query":text()?,"cancellationToken":null}),
                )
            } else if action == "pluginSearch" {
                (
                    "plugin/search",
                    json!({"cwds":[cwd],"searchTerm":text()?,"limit":30,"cursor":cursor}),
                )
            } else if action == "createProject" {
                (
                    "project/create",
                    json!({"name":text()?,"roots":[{"path":cwd}],"idempotencyKey":uuid::Uuid::new_v4().to_string()}),
                )
            } else {
                ("fs/readDirectory", json!({"path":cwd}))
            }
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
        "review" => (
            "review/start",
            json!({"threadId":id,"target":{"type":"uncommittedChanges"},"delivery":"inline"}),
        ),
        "pauseGoal" | "resumeGoal" => (
            "thread/goal/set",
            json!({"threadId":id,"status":if action=="pauseGoal" {"paused"} else {"active"},"origin":"user"}),
        ),
        "enableMemory" | "disableMemory" => (
            "thread/memoryMode/set",
            json!({"threadId":id,"mode":if action=="enableMemory" {"enabled"} else {"disabled"}}),
        ),
        "memoryStatus" => ("memory/status", json!({})),
        "cleanTerminals" => ("thread/backgroundTerminals/clean", thread),
        "providerCapabilities" => ("modelProvider/capabilities/read", json!({})),
        "modes" => ("collaborationMode/list", json!({})),
        "catalog" => ("plugin/list", json!({"cwds":[cwd]})),
        "installedApps" => ("app/installed", thread),
        "realtimeHistory" => ("thread/realtime/list", page),
        "reloadMcp" => ("config/mcpServer/reload", Value::Null),
        "setTurnModel" => (
            "turn/settings/update",
            json!({"threadId":id,"model":key()?}),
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
        "diagnostics" => ("server/diagnostics", json!({})),
        "securityNotice" => ("account/securitySetup/read", Value::Null),
        "verificationStatus" => ("userVerification/status", json!({})),
        "workspaceMessages" => ("account/workspaceMessages/read", Value::Null),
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
        "configuration" | "requirements" => {
            let (source, keys): (&Value, &[&str]) = if action == "configuration" {
                (
                    &result["config"],
                    &[
                        "model",
                        "model_provider",
                        "review_model",
                        "model_context_window",
                        "model_reasoning_effort",
                        "approval_policy",
                        "sandbox_mode",
                        "web_search",
                        "service_tier",
                    ],
                )
            } else {
                (
                    &result["requirements"],
                    &[
                        "modelProvider",
                        "allowedModelProviders",
                        "allowedApprovalPolicies",
                        "allowedSandboxModes",
                        "defaultPermissions",
                        "allowedWebSearchModes",
                        "allowRemoteControl",
                        "allowManagedHooksOnly",
                    ],
                )
            };
            for key in keys {
                let detail = match &source[*key] {
                    Value::String(s) => s.clone(),
                    value @ (Value::Bool(_) | Value::Number(_)) => value.to_string(),
                    Value::Array(values) => values
                        .iter()
                        .filter_map(Value::as_str)
                        .collect::<Vec<_>>()
                        .join(", "),
                    _ => continue,
                };
                add(key, detail, &Value::Null);
            }
        }
        "gateway" => add(
            result["providerName"].as_str().unwrap_or("Gateway"),
            fields(result, &["status", "required", "supportsDeviceAuth"]),
            &Value::Null,
        ),
        "voiceSettings" => {
            for option in data("voices") {
                let current = option["voice"] == result["selected"];
                let description = fields(option, &["description", "accent"]);
                add(
                    option["name"].as_str().unwrap_or("Voice"),
                    if current {
                        format!("Selected · {description}")
                    } else {
                        description
                    },
                    if current {
                        &Value::Null
                    } else {
                        &option["voice"]
                    },
                );
            }
        }
        "remoteClients" => {
            for device in data("data") {
                add(
                    device["displayName"].as_str().unwrap_or("Client"),
                    fields(
                        device,
                        &["deviceType", "platform", "osVersion", "appVersion"],
                    ),
                    &Value::Null,
                );
            }
        }
        "providers" => {
            for provider in data("data") {
                let current = provider["id"] == result["defaultProviderId"];
                let can_select = !current && result["canChangeDefault"] == true;
                add(
                    provider["name"].as_str().unwrap_or("Provider"),
                    if current {
                        "Default".into()
                    } else {
                        String::new()
                    },
                    if can_select {
                        &provider["id"]
                    } else {
                        &Value::Null
                    },
                );
            }
        }
        "appDetails" => {
            for app in data("apps") {
                add(
                    app["name"].as_str().unwrap_or("App"),
                    fields(app, &["description"]),
                    &Value::Null,
                );
                for tool in app["toolSummaries"].as_array().into_iter().flatten() {
                    add(
                        tool["title"]
                            .as_str()
                            .or_else(|| tool["name"].as_str())
                            .unwrap_or("Tool"),
                        fields(
                            tool,
                            &["description", "isEnabled", "isReadOnly", "disabledReason"],
                        ),
                        &Value::Null,
                    );
                }
            }
            for id in data("missingAppIds").filter_map(Value::as_str) {
                add(id, "App unavailable".into(), &Value::Null);
            }
        }
        "pluginDetails" | "installedPluginDetails" => {
            let plugin = &result["plugin"];
            add(
                plugin["summary"]["name"].as_str().unwrap_or("Plugin"),
                fields(plugin, &["marketplaceName", "description"]),
                &Value::Null,
            );
            for group in ["skills", "hooks", "apps", "mcpServers"] {
                for entry in plugin[group].as_array().into_iter().flatten() {
                    let name = entry
                        .as_str()
                        .or_else(|| entry["name"].as_str())
                        .or_else(|| entry["eventName"].as_str())
                        .unwrap_or(group);
                    add(name, group.into(), &Value::Null);
                }
            }
        }
        "find" => {
            for hit in data("data") {
                if let Some(snippet) = hit["snippet"].as_str() {
                    add("Match", snippet.to_owned(), &Value::Null);
                }
            }
        }
        "timeline" => {
            for entry in data("data") {
                let item = &entry["item"];
                let kind = item["type"]
                    .as_str()
                    .or_else(|| entry["type"].as_str())
                    .unwrap_or("Event");
                let detail = if item.is_null() {
                    fields(entry, &["status", "durationMs"])
                } else if kind == "userMessage" {
                    item["content"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|c| c["text"].as_str())
                        .collect::<Vec<_>>()
                        .join("\n")
                } else {
                    fields(item, &["text", "status", "tool", "command", "role"])
                };
                add(kind, detail.chars().take(2048).collect(), &Value::Null);
            }
        }
        "projects" | "projectDetails" => {
            for project in data("data").chain(result.get("project")) {
                let paths = project["roots"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|r| r["path"].as_str())
                    .collect::<Vec<_>>()
                    .join("\n");
                add(
                    project["name"].as_str().unwrap_or("Project"),
                    paths,
                    &project["id"],
                );
            }
        }
        "providerCapabilities" => {
            for (field, title) in [
                ("imageGeneration", "Image generation"),
                ("webSearch", "Web search"),
            ] {
                if let Some(value) = result[field].as_bool() {
                    add(
                        title,
                        if value { "Supported" } else { "Unavailable" }.into(),
                        &Value::Null,
                    );
                }
            }
        }
        "memoryStatus" => add(
            "Memory",
            fields(result, &["v2Ready", "v2ConsolidatedThreads"]),
            &Value::Null,
        ),
        "installedApps" => {
            for app in data("apps") {
                add(
                    app["runtimeName"]
                        .as_str()
                        .or_else(|| app["id"].as_str())
                        .unwrap_or("App"),
                    fields(app, &["enabled", "callable"]),
                    &app["id"],
                );
            }
        }
        "realtimeHistory" => {
            for entry in data("data") {
                let item = &entry["item"];
                if let Some(kind) = item["type"].as_str().filter(|kind| *kind != "frame") {
                    add(
                        kind,
                        fields(item, &["role", "text", "input", "outcome"]),
                        &Value::Null,
                    );
                }
            }
        }
        "memory" => {
            if let Some(text) = result["summary"].as_str() {
                add("Memory", text.to_owned(), &Value::Null);
            }
        }
        "fileSearch" => {
            for file in data("files") {
                if let Some(path) = file["path"].as_str().filter(|path| {
                    !path
                        .split('/')
                        .any(|part| part.is_empty() || part.starts_with('.'))
                }) {
                    add(path, fields(file, &["match_type"]), &Value::Null);
                }
            }
        }
        "pluginSearch" => {
            for result in data("data") {
                let plugin = &result["plugin"];
                if let Some(name) = plugin["name"].as_str() {
                    let detail = [
                        result["marketplaceName"].as_str(),
                        plugin["version"].as_str(),
                    ]
                    .into_iter()
                    .flatten()
                    .collect::<Vec<_>>()
                    .join(" · ");
                    add(name, detail, &Value::Null);
                }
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
        "diagnostics" => {
            for (field, label) in [
                ("residentMemoryBytes", "Resident memory"),
                ("physicalFootprintBytes", "Physical footprint"),
            ] {
                if let Some(bytes) = result["process"][field].as_u64() {
                    add(
                        label,
                        format!("{:.1} MiB", bytes as f64 / 1_048_576.0),
                        &Value::Null,
                    );
                }
            }
            for gauge in data("gauges") {
                if gauge["name"] == "app.requests.in_flight" && gauge["value"].is_number() {
                    add(
                        "In-flight requests",
                        gauge["value"].to_string(),
                        &Value::Null,
                    );
                }
            }
        }
        "securityNotice" => {
            let notice = &result["notice"];
            if let Some(title) = notice["title"].as_str() {
                add(title, fields(notice, &["description"]), &Value::Null);
            } else if notice.is_null() {
                add("Security setup", "No current notice".into(), &Value::Null);
            }
        }
        "verificationStatus" => {
            let state = match result["unavailableReason"].as_str() {
                Some("credentialMissing") => "Not enrolled",
                Some("biometricsUnavailable") => "Biometrics unavailable",
                Some("providerUnavailable") => "Provider unavailable",
                None if result["credentialId"]
                    .as_str()
                    .is_some_and(|id| !id.is_empty()) =>
                {
                    "Enrolled"
                }
                _ => "Unavailable",
            };
            add("User verification", state.into(), &Value::Null);
        }
        "workspaceMessages" if result["featureEnabled"] != true => {
            add("Workspace messages", "Unavailable".into(), &Value::Null);
        }
        "workspaceMessages" => {
            for message in data("messages").filter(|m| m["archivedAt"].is_null()) {
                if let Some(body) = message["messageBody"].as_str() {
                    let title = match message["messageType"].as_str() {
                        Some("headline") => "Headline",
                        Some("announcement") => "Announcement",
                        _ => "Message",
                    };
                    add(title, body.to_owned(), &Value::Null);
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
                    &result["goal"]["status"],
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
        "skills" | "plugins" | "hooks" | "catalog" => {
            let action = if action == "catalog" {
                "plugins"
            } else {
                action
            };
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
                        if action == "skills" {
                            &item["path"]
                        } else {
                            &item["id"]
                        },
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
                                    "mode",
                                    "model",
                                    "reasoning_effort",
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

#[test]
fn organization_uses_session_identity_and_only_the_host_workspace() {
    let forged = json!({"key":"destination","threadId":"other","text":"Project","cwd":"/","roots":[{"path":"/"}],"metadata":{"x":1}});
    let op = |action| operation(action, "shared", "/project", &forged).unwrap();
    let (method, project) = op("createProject");
    assert_eq!(method, "project/create");
    assert_eq!(project["roots"], json!([{"path":"/project"}]));
    assert!(project["idempotencyKey"].as_str().is_some());
    assert!(project.get("metadata").is_none());
    assert!(operation("createProject", "shared", "/", &forged).is_err());
    assert_eq!(
        op("renameProject").1,
        json!({"projectId":"destination","name":"Project"})
    );
    assert_eq!(op("createSection").1, json!({"name":"Project"}));
    assert_eq!(
        op("renameSection").1,
        json!({"sectionId":"destination","name":"Project"})
    );
    assert_eq!(
        op("moveToSection").1,
        json!({"threadId":"shared","sectionId":"destination"})
    );
    assert_eq!(
        op("leaveSection").1,
        json!({"threadId":"shared","sectionId":null})
    );
    assert!(operation(
        "renameSection",
        "shared",
        "/project",
        &json!({"key":"","text":"name"})
    )
    .is_err());
}

#[test]
fn conversation_operations_limit_which_settings_can_change() {
    let args = json!({"threadId":"outside","turnId":"other","mode":"unexpected","config":{},"key":"model"});
    let op = |action| operation(action, "shared", "/project", &args).unwrap();
    assert_eq!(
        op("review").1,
        json!({"threadId":"shared","target":{"type":"uncommittedChanges"},"delivery":"inline"})
    );
    assert_eq!(
        op("pauseGoal").1,
        json!({"threadId":"shared","status":"paused","origin":"user"})
    );
    assert_eq!(
        op("resumeGoal").1,
        json!({"threadId":"shared","status":"active","origin":"user"})
    );
    assert_eq!(
        op("disableMemory").1,
        json!({"threadId":"shared","mode":"disabled"})
    );
    assert_eq!(
        op("enableMemory").1,
        json!({"threadId":"shared","mode":"enabled"})
    );
    assert_eq!(
        op("setTurnModel").1,
        json!({"threadId":"shared","model":"model"})
    );
    assert_eq!(op("cleanTerminals").1, json!({"threadId":"shared"}));
    assert_eq!(op("reloadMcp").1, Value::Null);
}

#[test]
fn information_cards_show_supported_fields_only() {
    let project = json!({"name":"Library","id":"abc","metadata":{"private":"secret"},"roots":[{"path":"/repo"}]});
    let rows = display("projects", &json!({"data":[project]}));
    assert_eq!(rows["rows"][0]["detail"], "/repo");
    assert!(!rows.to_string().contains("secret"));
    let apps = display(
        "installedApps",
        &json!({"apps":[{"id":"id","runtimeName":"Calendar","enabled":true,"callable":false}]}),
    );
    assert_eq!(apps["rows"][0]["title"], "Calendar");
    let caps = display(
        "providerCapabilities",
        &json!({"imageGeneration":true,"webSearch":false,"key":"secret"}),
    );
    assert_eq!(caps["rows"].as_array().unwrap().len(), 2);
    assert!(!caps.to_string().contains("secret"));
    let row = display(
        "goal",
        &json!({"goal":{"objective":"Goal","status":"paused"}}),
    );
    assert_eq!(row["rows"][0]["key"], "paused");
}

#[test]
fn inspect_settings_without_forwarding_extra_configuration_or_account_secrets() {
    let input =
        json!({"cwd":"/","threadId":"foreign","includeLayers":true,"text":"hook","key":"calendar"});
    let op = |action| operation(action, "shared", "/project", &input).unwrap();
    assert_eq!(
        op("configuration"),
        (
            "config/read",
            json!({"cwd":"/project","includeLayers":false})
        )
    );
    assert_eq!(op("requirements"), ("configRequirements/read", Value::Null));
    assert_eq!(
        op("appDetails").1,
        json!({"threadId":"shared","appIds":["calendar"],"includeTools":true})
    );
    let settings = display(
        "configuration",
        &json!({"config":{"model":"current","approval_policy":"on-request","developer_instructions":"SECRET","other":"SECRET"},"layers":["SECRET"]}),
    );
    assert!(settings.to_string().contains("current"));
    assert!(!settings.to_string().contains("SECRET"));
    let requirements = display(
        "requirements",
        &json!({"requirements":{"allowedSandboxModes":["read-only"],"additionalDeveloperInstructions":"SECRET"}}),
    );
    assert!(requirements.to_string().contains("read-only"));
    assert!(!requirements.to_string().contains("SECRET"));
    let gateway = display(
        "gateway",
        &json!({"providerName":"Local","status":"notReady","error":"SECRET"}),
    );
    assert!(gateway.to_string().contains("notReady"));
    assert!(!gateway.to_string().contains("SECRET"));
    let apps = display(
        "appDetails",
        &json!({"apps":[{"name":"Calendar","toolSummaries":[{"name":"find","isReadOnly":true,"isEnabled":true}],"installUrl":"SECRET"}]}),
    );
    assert!(apps.to_string().contains("find"));
    assert!(!apps.to_string().contains("SECRET"));
}

#[test]
fn search_and_activity_are_scoped_to_one_thread() {
    let input = json!({"threadId":"other","text":"中文","cursor":"next"});
    let (method, args) = operation("find", "shared", "/project", &input).unwrap();
    assert_eq!(method, "thread/searchOccurrences");
    assert_eq!(
        args,
        json!({"threadId":"shared","searchTerm":"中文","cursor":"next","limit":50})
    );
    let hits = display(
        "find",
        &json!({"data":[{"turnId":"turn","itemId":"item","snippet":"中文测试"}],"nextCursor":"two"}),
    );
    assert_eq!(hits["rows"][0]["detail"], "中文测试");
    assert_eq!(hits["nextCursor"], "two");
    let timeline = display(
        "timeline",
        &json!({"data":[{"type":"item","item":{"type":"agentMessage","text":"done","rawInput":"SECRET"}},{"type":"turnCompleted","status":"completed","durationMs":124}]}),
    );
    assert_eq!(timeline["rows"].as_array().unwrap().len(), 2);
    assert!(timeline.to_string().contains("done"));
    assert!(!timeline.to_string().contains("SECRET"));
}

#[test]
fn voice_and_skill_actions_only_use_server_listed_choices() {
    let voice = json!({"selected":"one","voices":[{"name":"First","voice":"one"},{"name":"Second","voice":"two","previewUrl":"SECRET"}]});
    let page = display("voiceSettings", &voice);
    assert_eq!(page["rows"][1]["key"], "two");
    assert!(!page.to_string().contains("SECRET"));
    let skills = display(
        "skills",
        &json!({"data":[{"skills":[{"name":"test","path":"/repo/SKILL.md","enabled":false}]}]}),
    );
    assert_eq!(skills["rows"][0]["key"], "/repo/SKILL.md");
    let args = json!({"key":"two","path":"/untrusted","name":"other","enabled":false});
    assert_eq!(
        operation("selectVoice", "shared", "/repo", &args)
            .unwrap()
            .1,
        json!({"voice":"two"})
    );
    assert!(operation("enableSkill", "shared", "/repo", &args).is_err());
}

#[test]
fn searches_scope_to_current_directory_and_only_show_public_results() {
    let params = json!({"text":"Preview","roots":["/"],"cwds":["/"],"cursor":"next"});
    let (rpc, args) = operation("fileSearch", "s", "/repo", &params).unwrap();
    assert_eq!(rpc, "fuzzyFileSearch");
    assert_eq!(
        args,
        json!({"roots":["/repo"],"query":"Preview","cancellationToken":null})
    );
    assert!(operation("fileSearch", "s", "/", &params).is_err());
    let files = display(
        "fileSearch",
        &json!({"files":[
        {"path":"src/Preview.txt","file_name":"Preview.txt","root":"/repo"},
        {"path":"src/.private/hidden.txt"},{"path":"../outside"},{"path":"/root/file"}]}),
    );
    assert_eq!(files["rows"].as_array().unwrap().len(), 1);
    assert_eq!(files["rows"][0]["title"], "src/Preview.txt");
    let (rpc, args) = operation("pluginSearch", "s", "/repo", &params).unwrap();
    assert_eq!(rpc, "plugin/search");
    assert_eq!(args["cwds"], json!(["/repo"]));
    assert_eq!(args["searchTerm"], "Preview");
    assert_eq!(args["cursor"], "next");
    let plugins = display(
        "pluginSearch",
        &json!({"data":[{"marketplaceName":"Store","marketplacePath":"PRIVATE","plugin":{"name":"Preview","version":"1.1","source":"PRIVATE"}}],"nextCursor":"more"}),
    );
    assert_eq!(plugins["rows"][0]["title"], "Preview");
    assert_eq!(plugins["nextCursor"], "more");
    assert!(plugins.to_string().contains("Store"));
    assert!(!plugins.to_string().contains("PRIVATE"));
}

#[test]
fn host_status_queries_are_read_only_and_do_not_accept_client_parameters() {
    let supplied =
        json!({"credentialId":"PRIVATE","root":"/","threadId":"another","action":"delete"});
    for (action, method, params) in [
        ("diagnostics", "server/diagnostics", json!({})),
        ("securityNotice", "account/securitySetup/read", Value::Null),
        ("verificationStatus", "userVerification/status", json!({})),
        (
            "workspaceMessages",
            "account/workspaceMessages/read",
            Value::Null,
        ),
    ] {
        assert_eq!(
            operation(action, "s", "/repo", &supplied).unwrap(),
            (method, params)
        );
    }
}

#[test]
fn host_status_shows_only_display_fields_and_active_messages() {
    let verification = display(
        "verificationStatus",
        &json!({"credentialId":"PRIVATE","unavailableReason":null}),
    );
    assert!(verification.to_string().contains("Enrolled"));
    assert!(!verification.to_string().contains("PRIVATE"));
    let missing = display(
        "verificationStatus",
        &json!({"unavailableReason":"credentialMissing","unavailableMessage":"PRIVATE"}),
    );
    assert!(missing.to_string().contains("Not enrolled"));
    assert!(!missing.to_string().contains("PRIVATE"));
    let notice = display(
        "securityNotice",
        &json!({"notice":{"title":"Action","description":"Review setup","accountId":"PRIVATE","action":{"url":"PRIVATE"}}}),
    );
    assert!(notice.to_string().contains("Review setup"));
    assert!(!notice.to_string().contains("PRIVATE"));
    let messages = display(
        "workspaceMessages",
        &json!({"featureEnabled":true,"messages":[
        {"messageType":"headline","messageBody":"Read me","messageId":"PRIVATE","archivedAt":null},
        {"messageType":"announcement","messageBody":"PRIVATE","archivedAt":23}]}),
    );
    assert_eq!(messages["rows"].as_array().unwrap().len(), 1);
    assert!(messages.to_string().contains("Read me"));
    assert!(!messages.to_string().contains("PRIVATE"));
    let stats = display(
        "diagnostics",
        &json!({"process":{"id":432,"residentMemoryBytes":1048576},"gauges":[{"name":"app.requests.in_flight","value":2},{"name":"PRIVATE","value":92}]}),
    );
    assert!(stats.to_string().contains("1.0 MiB"));
    assert!(stats.to_string().contains("In-flight requests"));
    assert!(!stats.to_string().contains("PRIVATE"));
}
