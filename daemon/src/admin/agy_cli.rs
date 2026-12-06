use crate::config::home_dir;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpServerEntry {
    pub name: String,
    pub enabled: bool,
    pub transport: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginEntry {
    pub name: String,
    pub enabled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default)]
    pub skills: Vec<String>,
    #[serde(default)]
    pub mcp_servers: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SkillEntry {
    pub name: String,
    pub source: String,
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AdminInventory {
    pub mcp_servers: Vec<McpServerEntry>,
    pub plugins: Vec<PluginEntry>,
    pub skills: Vec<SkillEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ToggleResult {
    pub kind: String,
    pub name: String,
    pub enabled: bool,
    pub output: String,
}

pub fn get_inventory(agy_cmd: &str) -> AdminInventory {
    let home = home_dir();
    let mcp_servers = read_mcp_servers(&home, agy_cmd);
    let plugins = read_plugins(agy_cmd);
    let skills = scan_skills(&home);
    AdminInventory {
        mcp_servers,
        plugins,
        skills,
    }
}

pub fn toggle_item(
    agy_cmd: &str,
    kind: &str,
    name: &str,
    enabled: bool,
) -> Result<ToggleResult, String> {
    let action = if enabled { "enable" } else { "disable" };
    let args: Vec<&str> = match kind {
        "mcp" => vec!["mcp", action, name],
        "plugin" => vec!["plugin", action, name],
        other => return Err(format!("unsupported admin toggle kind: {other}")),
    };

    let output = Command::new(agy_cmd)
        .args(&args)
        .output()
        .map_err(|e| format!("failed to run {agy_cmd}: {e}"))?;

    let combined = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
    .trim()
    .to_string();

    if !output.status.success() {
        return Err(if combined.is_empty() {
            format!("{agy_cmd} {} exited with {}", args.join(" "), output.status)
        } else {
            combined
        });
    }

    Ok(ToggleResult {
        kind: kind.to_string(),
        name: name.to_string(),
        enabled,
        output: combined,
    })
}

fn read_mcp_servers(home: &Path, agy_cmd: &str) -> Vec<McpServerEntry> {
    let mut entries = Vec::new();
    let cfg_path = home
        .join(".gemini")
        .join("antigravity")
        .join("mcp_config.json");
    if let Ok(raw) = fs::read_to_string(&cfg_path) {
        if !raw.trim().is_empty() {
            if let Ok(Value::Object(root)) = serde_json::from_str::<Value>(&raw) {
                if let Some(Value::Object(servers)) = root.get("mcpServers") {
                    for (name, val) in servers {
                        let disabled = val
                            .get("disabled")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false);
                        let transport = if val.get("url").is_some() || val.get("serverUrl").is_some() {
                            "http"
                        } else {
                            "stdio"
                        };
                        let target = val
                            .get("command")
                            .or_else(|| val.get("url"))
                            .or_else(|| val.get("serverUrl"))
                            .and_then(|v| v.as_str())
                            .map(String::from);
                        entries.push(McpServerEntry {
                            name: name.clone(),
                            enabled: !disabled,
                            transport: transport.to_string(),
                            target,
                        });
                    }
                    entries.sort_by(|a, b| a.name.cmp(&b.name));
                    return entries;
                }
            }
        }
    }

    // Fallback to `agy mcp list` text output if config file wasn't structured
    if let Ok(output) = Command::new(agy_cmd).args(["mcp", "list"]).output() {
        if output.status.success() {
            let text = String::from_utf8_lossy(&output.stdout);
            for line in text.lines() {
                let t = line.trim();
                if t.is_empty() || t.starts_with("No MCP") {
                    continue;
                }
                if let Some((name, rest)) = t.split_once(':') {
                    let enabled = !rest.to_lowercase().contains("disabled");
                    entries.push(McpServerEntry {
                        name: name.trim().to_string(),
                        enabled,
                        transport: "configured".to_string(),
                        target: Some(rest.trim().to_string()),
                    });
                }
            }
        }
    }
    entries
}

fn read_plugins(agy_cmd: &str) -> Vec<PluginEntry> {
    let Ok(output) = Command::new(agy_cmd).args(["plugin", "list", "--json"]).output() else {
        return Vec::new();
    };
    if !output.status.success() {
        return Vec::new();
    }
    let Ok(Value::Array(arr)) = serde_json::from_slice::<Value>(&output.stdout) else {
        return Vec::new();
    };
    arr.into_iter()
        .filter_map(|item| {
            let name = item.get("name")?.as_str()?.to_string();
            let enabled = item.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true);
            let version = item.get("version").and_then(|v| v.as_str()).map(String::from);
            let path = item.get("path").and_then(|v| v.as_str()).map(String::from);
            let skills = item
                .get("skills")
                .and_then(|v| v.as_array())
                .map(|a| {
                    a.iter()
                        .filter_map(|s| s.as_str().map(String::from))
                        .collect()
                })
                .unwrap_or_default();
            let mcp_servers = item
                .get("mcpServers")
                .and_then(|v| v.as_array())
                .map(|a| {
                    a.iter()
                        .filter_map(|s| s.as_str().map(String::from))
                        .collect()
                })
                .unwrap_or_default();
            Some(PluginEntry {
                name,
                enabled,
                version,
                path,
                skills,
                mcp_servers,
            })
        })
        .collect()
}

fn scan_skills(home: &Path) -> Vec<SkillEntry> {
    let mut out = Vec::new();
    let roots: [(&str, PathBuf); 2] = [
        ("agents", home.join(".agents").join("skills")),
        ("gemini", home.join(".gemini").join("config").join("skills")),
    ];
    for (source, dir) in roots {
        let Ok(rd) = fs::read_dir(&dir) else { continue };
        for entry in rd.flatten() {
            let path = entry.path();
            if !path.is_dir() {
                continue;
            }
            let skill_md = path.join("SKILL.md");
            if !skill_md.is_file() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            let description = fs::read_to_string(&skill_md)
                .ok()
                .and_then(|text| extract_frontmatter_description(&text));
            out.push(SkillEntry {
                name,
                source: source.to_string(),
                path: path.display().to_string(),
                description,
            });
        }
    }
    out.sort_by(|a, b| a.name.cmp(&b.name));
    out
}

fn extract_frontmatter_description(md: &str) -> Option<String> {
    let mut lines = md.lines();
    if lines.next()?.trim() != "---" {
        return None;
    }
    for line in lines {
        let trimmed = line.trim();
        if trimmed == "---" {
            break;
        }
        if let Some(rest) = trimmed.strip_prefix("description:") {
            let desc = rest.trim().trim_matches('"').trim_matches('\'');
            if !desc.is_empty() {
                return Some(desc.to_string());
            }
        }
    }
    None
}
