use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::process::Command;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HarnessSpec {
    pub id: String,
    pub name: String,
    pub command: String,
    pub args: Vec<String>,
    pub available: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
}

#[derive(Debug, Clone)]
pub struct HarnessRegistry {
    specs: HashMap<String, HarnessSpec>,
    order: Vec<String>,
}

impl HarnessRegistry {
    pub fn discover_default() -> Self {
        let mut specs = HashMap::new();
        let mut order = Vec::new();

        let (agy_ok, agy_ver) = probe_command("agy", &["--version"]);
        let agy = HarnessSpec {
            id: "agy".to_string(),
            name: "Antigravity CLI".to_string(),
            command: "agy".to_string(),
            args: vec!["acp".to_string(), "--process-per-session".to_string()],
            available: agy_ok,
            version: agy_ver,
        };
        order.push(agy.id.clone());
        specs.insert(agy.id.clone(), agy);

        // Future optional ACP adapters (only surfaced when installed on host PATH)
        for (id, name, cmd, args) in [
            (
                "codex",
                "Codex CLI",
                "codex-acp",
                Vec::<&str>::new(),
            ),
            (
                "claude",
                "Claude Code",
                "claude-agent-acp",
                Vec::<&str>::new(),
            ),
        ] {
            let (ok, ver) = probe_command(cmd, &["--version"]);
            if ok {
                let spec = HarnessSpec {
                    id: id.to_string(),
                    name: name.to_string(),
                    command: cmd.to_string(),
                    args: args.into_iter().map(String::from).collect(),
                    available: true,
                    version: ver,
                };
                order.push(spec.id.clone());
                specs.insert(spec.id.clone(), spec);
            }
        }

        Self { specs, order }
    }

    pub fn with_custom(specs_list: Vec<HarnessSpec>) -> Self {
        let mut specs = HashMap::new();
        let mut order = Vec::new();
        for spec in specs_list {
            order.push(spec.id.clone());
            specs.insert(spec.id.clone(), spec);
        }
        Self { specs, order }
    }

    pub fn get(&self, id: &str) -> Option<&HarnessSpec> {
        self.specs.get(id)
    }

    pub fn list(&self) -> Vec<HarnessSpec> {
        self.order
            .iter()
            .filter_map(|id| self.specs.get(id).cloned())
            .collect()
    }

    pub fn agy_command(&self) -> String {
        self.specs
            .get("agy")
            .map(|s| s.command.clone())
            .unwrap_or_else(|| "agy".to_string())
    }
}

fn probe_command(cmd: &str, args: &[&str]) -> (bool, Option<String>) {
    let Ok(output) = Command::new(cmd).args(args).output() else {
        return (false, None);
    };
    if !output.status.success() {
        return (false, None);
    }
    let text = String::from_utf8_lossy(&output.stdout).trim().to_string();
    let first_line = text.lines().next().map(|l| l.trim().to_string());
    (true, first_line.filter(|s| !s.is_empty()))
}
