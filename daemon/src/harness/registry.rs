use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, RwLock};

fn default_true() -> bool {
    true
}

fn default_source() -> String {
    "discovered".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct HarnessConfig {
    pub id: String,
    pub name: String,
    pub command: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: HashMap<String, String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub version_args: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HarnessSpec {
    pub id: String,
    pub name: String,
    pub command: String,
    #[serde(default)]
    pub resolved_command: Option<String>,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: HashMap<String, String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
    pub available: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default)]
    pub version_args: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub probe_error: Option<String>,
    #[serde(default = "default_source")]
    pub source: String,
}

impl HarnessSpec {
    pub fn simple(
        id: impl Into<String>,
        name: impl Into<String>,
        command: impl Into<String>,
        args: Vec<String>,
        available: bool,
        version: Option<String>,
    ) -> Self {
        Self {
            id: id.into(),
            name: name.into(),
            command: command.into(),
            resolved_command: None,
            args,
            env: HashMap::new(),
            enabled: true,
            available,
            version,
            version_args: vec!["--version".to_string()],
            probe_error: None,
            source: "config".to_string(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HarnessProbeResult {
    pub available: bool,
    pub resolved_command: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub probe_error: Option<String>,
    pub version_args: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct HarnessesFile {
    #[serde(default)]
    harnesses: Vec<HarnessConfig>,
}

#[derive(Debug, Clone)]
struct RegistryState {
    specs: HashMap<String, HarnessSpec>,
    order: Vec<String>,
    configured: Vec<HarnessConfig>,
}

#[derive(Debug, Clone)]
pub struct HarnessRegistry {
    inner: Arc<RwLock<RegistryState>>,
    config_dir: Option<PathBuf>,
    config_path: Option<PathBuf>,
}

impl HarnessRegistry {
    pub fn presets() -> Vec<HarnessConfig> {
        vec![
            HarnessConfig {
                id: "agy".to_string(),
                name: "Antigravity CLI".to_string(),
                command: "agy".to_string(),
                args: vec!["acp".to_string(), "--process-per-session".to_string()],
                env: HashMap::new(),
                enabled: true,
                version_args: vec!["--version".to_string()],
            },
            HarnessConfig {
                id: "codex".to_string(),
                name: "Codex CLI".to_string(),
                command: "codex-acp".to_string(),
                args: Vec::new(),
                env: HashMap::new(),
                enabled: true,
                version_args: vec!["--version".to_string()],
            },
            HarnessConfig {
                id: "claude".to_string(),
                name: "Claude Code".to_string(),
                command: "claude-agent-acp".to_string(),
                args: Vec::new(),
                env: HashMap::new(),
                enabled: true,
                version_args: vec!["--version".to_string()],
            },
        ]
    }

    pub fn load_or_discover(config_dir: &Path) -> Self {
        let harnesses_path = config_dir.join("harnesses.toml");
        let daemon_toml_path = config_dir.join("daemon.toml");

        let configured = if harnesses_path.exists() {
            read_harnesses_file(&harnesses_path)
        } else if daemon_toml_path.exists() {
            read_harnesses_file(&daemon_toml_path)
        } else {
            Vec::new()
        };

        let state = build_registry_state(configured);
        Self {
            inner: Arc::new(RwLock::new(state)),
            config_dir: Some(config_dir.to_path_buf()),
            config_path: Some(harnesses_path),
        }
    }

    pub fn discover_default() -> Self {
        let state = build_registry_state(Vec::new());
        Self {
            inner: Arc::new(RwLock::new(state)),
            config_dir: None,
            config_path: None,
        }
    }

    pub fn with_custom(specs_list: Vec<HarnessSpec>) -> Self {
        let mut specs = HashMap::new();
        let mut order = Vec::new();
        let mut configured = Vec::new();
        for mut spec in specs_list {
            if spec.version_args.is_empty() {
                spec.version_args = vec!["--version".to_string()];
            }
            configured.push(HarnessConfig {
                id: spec.id.clone(),
                name: spec.name.clone(),
                command: spec.command.clone(),
                args: spec.args.clone(),
                env: spec.env.clone(),
                enabled: spec.enabled,
                version_args: spec.version_args.clone(),
            });
            order.push(spec.id.clone());
            specs.insert(spec.id.clone(), spec);
        }
        Self {
            inner: Arc::new(RwLock::new(RegistryState {
                specs,
                order,
                configured,
            })),
            config_dir: None,
            config_path: None,
        }
    }

    pub fn config_path(&self) -> Option<String> {
        self.config_path.as_ref().map(|p| p.display().to_string())
    }

    pub fn get(&self, id: &str) -> Option<HarnessSpec> {
        let guard = self.inner.read().expect("harness registry poisoned");
        guard.specs.get(id).cloned()
    }

    pub fn list(&self) -> Vec<HarnessSpec> {
        let guard = self.inner.read().expect("harness registry poisoned");
        guard
            .order
            .iter()
            .filter_map(|id| guard.specs.get(id).cloned())
            .collect()
    }

    pub fn agy_command(&self) -> String {
        let guard = self.inner.read().expect("harness registry poisoned");
        if let Some(agy) = guard.specs.get("agy") {
            if let Some(resolved) = &agy.resolved_command {
                return resolved.clone();
            }
            return expand_tilde(&agy.command);
        }
        resolve_command_path("agy", &HashMap::new())
            .map(|p| p.display().to_string())
            .unwrap_or_else(|| "agy".to_string())
    }

    pub fn probe_adhoc(
        &self,
        command: &str,
        version_args: &[String],
        env: &HashMap<String, String>,
    ) -> HarnessProbeResult {
        probe_command_detailed(command.trim(), version_args, env)
    }

    pub fn upsert_harness(&self, mut cfg: HarnessConfig) -> Result<HarnessSpec, String> {
        cfg.id = cfg.id.trim().to_ascii_lowercase();
        cfg.name = cfg.name.trim().to_string();
        cfg.command = cfg.command.trim().to_string();

        validate_harness_id(&cfg.id)?;
        if cfg.name.is_empty() {
            cfg.name = cfg.id.clone();
        }
        if cfg.command.is_empty() {
            return Err("command must not be empty".to_string());
        }
        if cfg.version_args.is_empty() {
            cfg.version_args = vec!["--version".to_string()];
        }

        let mut next_configured = {
            let guard = self.inner.read().expect("harness registry poisoned");
            guard.configured.clone()
        };

        if let Some(existing) = next_configured.iter_mut().find(|c| c.id == cfg.id) {
            *existing = cfg.clone();
        } else {
            next_configured.push(cfg.clone());
        }

        let next_state = build_registry_state(next_configured.clone());
        if let Some(path) = &self.config_path {
            write_harnesses_file(path, &next_configured)?;
        }

        let spec = next_state
            .specs
            .get(&cfg.id)
            .cloned()
            .ok_or_else(|| "failed to build harness spec".to_string())?;

        let mut guard = self.inner.write().expect("harness registry poisoned");
        *guard = next_state;
        Ok(spec)
    }

    pub fn delete_harness(&self, id: &str) -> Result<bool, String> {
        let target_id = id.trim().to_ascii_lowercase();
        if target_id.is_empty() {
            return Err("harness id must not be empty".to_string());
        }

        let mut next_configured = {
            let guard = self.inner.read().expect("harness registry poisoned");
            guard.configured.clone()
        };
        let before = next_configured.len();
        next_configured.retain(|c| c.id != target_id);
        let removed = next_configured.len() < before;

        if removed {
            if let Some(path) = &self.config_path {
                write_harnesses_file(path, &next_configured)?;
            }
            let next_state = build_registry_state(next_configured);
            let mut guard = self.inner.write().expect("harness registry poisoned");
            *guard = next_state;
        }
        Ok(removed)
    }

    pub fn reload(&self) -> Vec<HarnessSpec> {
        let configured = if let Some(path) = &self.config_path {
            if path.exists() {
                read_harnesses_file(path)
            } else if let Some(dir) = &self.config_dir {
                let daemon_toml = dir.join("daemon.toml");
                if daemon_toml.exists() {
                    read_harnesses_file(&daemon_toml)
                } else {
                    Vec::new()
                }
            } else {
                Vec::new()
            }
        } else {
            let guard = self.inner.read().expect("harness registry poisoned");
            guard.configured.clone()
        };

        let next_state = build_registry_state(configured);
        let mut guard = self.inner.write().expect("harness registry poisoned");
        *guard = next_state;
        guard
            .order
            .iter()
            .filter_map(|id| guard.specs.get(id).cloned())
            .collect()
    }
}

fn validate_harness_id(id: &str) -> Result<(), String> {
    if id.is_empty() || id.len() > 32 {
        return Err("harness id must be 1..32 characters".to_string());
    }
    let mut chars = id.chars();
    let Some(first) = chars.next() else {
        return Err("harness id must not be empty".to_string());
    };
    if !first.is_ascii_lowercase() && !first.is_ascii_digit() {
        return Err("harness id must start with a-z or 0-9".to_string());
    }
    if !id
        .chars()
        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_')
    {
        return Err("harness id must contain only a-z, 0-9, '-', or '_'".to_string());
    }
    Ok(())
}

fn read_harnesses_file(path: &Path) -> Vec<HarnessConfig> {
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    toml::from_str::<HarnessesFile>(&raw)
        .map(|f| f.harnesses)
        .unwrap_or_default()
}

fn write_harnesses_file(path: &Path, harnesses: &[HarnessConfig]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("failed to create config dir: {e}"))?;
    }
    let payload = HarnessesFile {
        harnesses: harnesses.to_vec(),
    };
    let serialized = toml::to_string_pretty(&payload)
        .map_err(|e| format!("failed to serialize harnesses config: {e}"))?;
    let tmp_path = path.with_extension("toml.tmp");
    fs::write(&tmp_path, serialized)
        .map_err(|e| format!("failed to write temporary harnesses config: {e}"))?;
    fs::rename(&tmp_path, path)
        .map_err(|e| format!("failed to save harnesses config: {e}"))?;
    Ok(())
}

fn build_registry_state(configured: Vec<HarnessConfig>) -> RegistryState {
    let mut specs = HashMap::new();
    let mut order = Vec::new();
    let mut configured_by_id = HashMap::new();

    for cfg in &configured {
        configured_by_id.insert(cfg.id.clone(), cfg.clone());
    }

    // Add configured harnesses first, preserving configured order (except keeping built-ins neat if merged)
    for cfg in &configured {
        let spec = evaluate_config(cfg, "config");
        order.push(spec.id.clone());
        specs.insert(spec.id.clone(), spec);
    }

    // Auto-discover default presets not overridden by harnesses.toml
    for preset in HarnessRegistry::presets() {
        if configured_by_id.contains_key(&preset.id) {
            continue;
        }
        let spec = evaluate_config(&preset, "discovered");
        if preset.id == "agy" || spec.available {
            order.push(spec.id.clone());
            specs.insert(spec.id.clone(), spec);
        }
    }

    RegistryState {
        specs,
        order,
        configured,
    }
}

fn evaluate_config(cfg: &HarnessConfig, source: &str) -> HarnessSpec {
    let effective_version_args = if cfg.version_args.is_empty() {
        vec!["--version".to_string()]
    } else {
        cfg.version_args.clone()
    };

    if !cfg.enabled {
        let resolved = resolve_command_path(&cfg.command, &cfg.env)
            .map(|p| p.display().to_string());
        return HarnessSpec {
            id: cfg.id.clone(),
            name: cfg.name.clone(),
            command: cfg.command.clone(),
            resolved_command: resolved,
            args: cfg.args.clone(),
            env: cfg.env.clone(),
            enabled: false,
            available: false,
            version: None,
            version_args: effective_version_args,
            probe_error: None,
            source: source.to_string(),
        };
    }

    let probe = probe_command_detailed(&cfg.command, &effective_version_args, &cfg.env);
    HarnessSpec {
        id: cfg.id.clone(),
        name: cfg.name.clone(),
        command: cfg.command.clone(),
        resolved_command: probe.resolved_command,
        args: cfg.args.clone(),
        env: cfg.env.clone(),
        enabled: true,
        available: probe.available,
        version: probe.version,
        version_args: probe.version_args,
        probe_error: probe.probe_error,
        source: source.to_string(),
    }
}

pub fn expand_tilde(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed == "~" {
        if let Ok(home) = std::env::var("HOME") {
            return home;
        }
    } else if let Some(rest) = trimmed.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            return format!("{home}/{rest}");
        }
    }
    trimmed.to_string()
}

pub fn resolve_command_path(raw: &str, env: &HashMap<String, String>) -> Option<PathBuf> {
    let expanded = expand_tilde(raw);
    if expanded.is_empty() {
        return None;
    }

    if expanded.contains('/') || expanded.contains(std::path::MAIN_SEPARATOR) {
        let path = PathBuf::from(&expanded);
        return if path.is_file() { Some(path) } else { None };
    }

    let mut search_dirs: Vec<PathBuf> = Vec::new();
    let mut seen = HashSet::new();

    if let Some(custom_path) = env.get("PATH") {
        for dir in std::env::split_paths(&expand_tilde(custom_path)) {
            if seen.insert(dir.clone()) {
                search_dirs.push(dir);
            }
        }
    }
    if let Some(sys_path) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&sys_path) {
            if seen.insert(dir.clone()) {
                search_dirs.push(dir);
            }
        }
    }

    let mut fallback_dirs: Vec<PathBuf> = vec![
        PathBuf::from("/opt/homebrew/bin"),
        PathBuf::from("/usr/local/bin"),
    ];
    if let Ok(home) = std::env::var("HOME") {
        let h = PathBuf::from(home);
        fallback_dirs.insert(0, h.join(".local").join("bin"));
        fallback_dirs.insert(0, h.join("local").join("bin"));
    }
    for dir in fallback_dirs {
        if seen.insert(dir.clone()) {
            search_dirs.push(dir);
        }
    }

    for dir in search_dirs {
        let candidate = dir.join(&expanded);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

pub fn probe_command_detailed(
    cmd: &str,
    version_args: &[String],
    env: &HashMap<String, String>,
) -> HarnessProbeResult {
    let effective_args = if version_args.is_empty() {
        vec!["--version".to_string()]
    } else {
        version_args.to_vec()
    };

    let Some(resolved) = resolve_command_path(cmd, env) else {
        return HarnessProbeResult {
            available: false,
            resolved_command: None,
            version: None,
            probe_error: Some(format!("binary not found: {cmd}")),
            version_args: effective_args,
        };
    };

    let resolved_str = resolved.display().to_string();
    let mut process = Command::new(&resolved);
    process.args(&effective_args);
    for (k, v) in env {
        process.env(k, expand_tilde(v));
    }

    match process.output() {
        Ok(output) => {
            if output.status.success() {
                let stdout_text = String::from_utf8_lossy(&output.stdout).trim().to_string();
                let stderr_text = String::from_utf8_lossy(&output.stderr).trim().to_string();
                let first_line = stdout_text
                    .lines()
                    .chain(stderr_text.lines())
                    .map(|l| l.trim().to_string())
                    .find(|l| !l.is_empty());
                HarnessProbeResult {
                    available: true,
                    resolved_command: Some(resolved_str),
                    version: first_line,
                    probe_error: None,
                    version_args: effective_args,
                }
            } else {
                let stderr_text = String::from_utf8_lossy(&output.stderr).trim().to_string();
                let stdout_text = String::from_utf8_lossy(&output.stdout).trim().to_string();
                let detail = if !stderr_text.is_empty() {
                    stderr_text
                } else if !stdout_text.is_empty() {
                    stdout_text
                } else {
                    format!("exited with status {}", output.status)
                };
                HarnessProbeResult {
                    available: false,
                    resolved_command: Some(resolved_str),
                    version: None,
                    probe_error: Some(detail),
                    version_args: effective_args,
                }
            }
        }
        Err(err) => HarnessProbeResult {
            available: false,
            resolved_command: Some(resolved_str),
            version: None,
            probe_error: Some(err.to_string()),
            version_args: effective_args,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    #[test]
    fn expand_tilde_and_resolve_user_local_bin() {
        let dir = TempDir::new().unwrap();
        let bin_dir = dir.path().join("local").join("bin");
        fs::create_dir_all(&bin_dir).unwrap();
        let exe_path = bin_dir.join("my-custom-acp");
        fs::write(&exe_path, "#!/bin/sh\necho 1.0.0\n").unwrap();

        let prev_home = std::env::var("HOME").ok();
        std::env::set_var("HOME", dir.path());

        let expanded = expand_tilde("~/local/bin/my-custom-acp");
        assert_eq!(expanded, exe_path.display().to_string());

        let resolved_tilde = resolve_command_path("~/local/bin/my-custom-acp", &HashMap::new());
        assert_eq!(resolved_tilde.as_ref(), Some(&exe_path));

        let resolved_bare = resolve_command_path("my-custom-acp", &HashMap::new());
        assert_eq!(resolved_bare.as_ref(), Some(&exe_path));

        if let Some(h) = prev_home {
            std::env::set_var("HOME", h);
        }
    }

    #[test]
    fn upsert_persist_and_delete_harness() {
        let dir = TempDir::new().unwrap();
        let script = dir.path().join("fake-acp.sh");
        fs::write(&script, "#!/bin/sh\necho fake-acp 9.9.9\n").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        }

        let reg = HarnessRegistry::load_or_discover(dir.path());
        let saved = reg
            .upsert_harness(HarnessConfig {
                id: "custom-agent".to_string(),
                name: "Custom Agent".to_string(),
                command: script.display().to_string(),
                args: vec!["--acp".to_string()],
                env: HashMap::from([("TEST_FLAG".to_string(), "1".to_string())]),
                enabled: true,
                version_args: vec![],
            })
            .unwrap();

        assert!(saved.available);
        assert_eq!(saved.version.as_deref(), Some("fake-acp 9.9.9"));
        assert_eq!(saved.version_args, vec!["--version".to_string()]);
        assert!(dir.path().join("harnesses.toml").exists());

        // Reload fresh from disk
        let reg2 = HarnessRegistry::load_or_discover(dir.path());
        let loaded = reg2.get("custom-agent").unwrap();
        assert!(loaded.available);
        assert_eq!(loaded.args, vec!["--acp".to_string()]);

        // Delete removes persisted entry
        assert!(reg2.delete_harness("custom-agent").unwrap());
        assert!(reg2.get("custom-agent").is_none());
    }
}
