use clap::{Args, Parser, Subcommand};
use percent_encoding::{utf8_percent_encode, NON_ALPHANUMERIC};
use qrcode::render::unicode;
use qrcode::QrCode;
use serde::Deserialize;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::net::UdpSocket;
use std::path::{Path, PathBuf};
use uuid::Uuid;

pub const DEFAULT_PORT: u16 = 9420;
pub const DEFAULT_MAX_EVENTS_PER_SESSION: usize = 5000;

#[derive(Debug, Clone, Parser)]
#[command(
    name = "relativityd",
    version,
    about = "Peer-to-peer ACP daemon for Relativity"
)]
pub struct Cli {
    #[command(flatten)]
    pub common: CommonArgs,

    #[command(subcommand)]
    pub command: Option<Command>,
}

#[derive(Debug, Clone, Args)]
pub struct CommonArgs {
    /// Listen host (use 0.0.0.0 for Tailscale IPv4 or 127.0.0.1 with tailscale serve)
    #[arg(long, global = true, env = "RELATIVITY_HOST")]
    pub host: Option<String>,

    /// Listen port
    #[arg(long, global = true, env = "RELATIVITY_PORT")]
    pub port: Option<u16>,

    /// Override config directory (defaults to ~/.config/relativity)
    #[arg(long, global = true, env = "RELATIVITY_CONFIG_DIR")]
    pub config_dir: Option<PathBuf>,

    /// Override data directory (defaults to ~/.local/share/relativity)
    #[arg(long, global = true, env = "RELATIVITY_DATA_DIR")]
    pub data_dir: Option<PathBuf>,

    /// Explicit API bearer token (overrides persisted token for this run)
    #[arg(long, global = true, env = "RELATIVITY_TOKEN")]
    pub token: Option<String>,

    /// Rotate API bearer token on startup
    #[arg(long, global = true, default_value_t = false)]
    pub rotate_token: bool,
}

#[derive(Debug, Clone, Subcommand)]
pub enum Command {
    /// Run the daemon server (default)
    Run,
    /// Print pairing URI and QR code then exit
    Pair,
    /// Manage OS background service (launchd on macOS, systemd --user on Linux)
    Service {
        #[command(subcommand)]
        action: ServiceAction,
    },
}

#[derive(Debug, Clone, Subcommand)]
pub enum ServiceAction {
    /// Install and enable background user service
    Install,
    /// Uninstall and disable background user service
    Uninstall,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct DaemonFileConfig {
    pub host_name: Option<String>,
    pub host: Option<String>,
    pub port: Option<u16>,
    #[serde(default)]
    pub workspace_roots: Vec<PathBuf>,
    pub max_events_per_session: Option<usize>,
}

#[derive(Debug, Clone)]
pub struct TailscaleInfo {
    pub dns_name: Option<String>,
    pub ipv4: Option<String>,
}

#[derive(Debug, Clone)]
pub struct DaemonConfig {
    pub host: String,
    pub port: u16,
    pub host_id: String,
    pub host_name: String,
    pub config_dir: PathBuf,
    pub data_dir: PathBuf,
    pub db_path: PathBuf,
    pub scratch_dir: PathBuf,
    pub worktrees_dir: PathBuf,
    pub api_token: String,
    pub workspace_roots: Vec<PathBuf>,
    pub max_events_per_session: usize,
    pub tailscale: TailscaleInfo,
}

impl DaemonConfig {
    pub fn from_args(args: CommonArgs) -> Result<Self, std::io::Error> {
        let home = home_dir();
        let config_dir = args
            .config_dir
            .unwrap_or_else(|| home.join(".config").join("relativity"));
        let data_dir = args
            .data_dir
            .unwrap_or_else(|| home.join(".local").join("share").join("relativity"));

        fs::create_dir_all(&config_dir)?;
        fs::create_dir_all(&data_dir)?;
        let scratch_dir = data_dir.join("scratch");
        let worktrees_dir = data_dir.join("worktrees");
        fs::create_dir_all(&scratch_dir)?;
        fs::create_dir_all(&worktrees_dir)?;

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&config_dir, fs::Permissions::from_mode(0o700));
        }

        let file_cfg = load_toml_config(&config_dir.join("daemon.toml"));

        let host_id_path = config_dir.join("host_id");
        let host_id = if host_id_path.exists() {
            read_or_generate(&host_id_path, || Uuid::new_v4().to_string())?
        } else {
            let id = Uuid::new_v4().to_string();
            write_secret_file(&host_id_path, &id)?;
            id
        };

        let token_path = config_dir.join("token");
        let api_token = if let Some(explicit) = args.token {
            explicit.trim().to_string()
        } else if args.rotate_token || !token_path.exists() {
            let generated = generate_secret_hex();
            write_secret_file(&token_path, &generated)?;
            generated
        } else {
            read_or_generate(&token_path, generate_secret_hex)?
        };

        let host = args
            .host
            .or(file_cfg.host)
            .unwrap_or_else(|| "0.0.0.0".to_string());
        let port = args.port.or(file_cfg.port).unwrap_or(DEFAULT_PORT);
        let host_name = file_cfg
            .host_name
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(detect_host_name);

        let workspace_roots = if file_cfg.workspace_roots.is_empty() {
            default_workspace_roots(&home)
        } else {
            file_cfg
                .workspace_roots
                .into_iter()
                .map(|p| expand_tilde(&p, &home))
                .collect()
        };

        let max_events_per_session = file_cfg
            .max_events_per_session
            .unwrap_or(DEFAULT_MAX_EVENTS_PER_SESSION)
            .max(100);

        let tailscale = detect_tailscale_info();

        Ok(Self {
            host,
            port,
            host_id,
            host_name,
            config_dir,
            db_path: data_dir.join("state.db"),
            data_dir,
            scratch_dir,
            worktrees_dir,
            api_token,
            workspace_roots,
            max_events_per_session,
            tailscale,
        })
    }

    pub fn preferred_ws_url(&self) -> String {
        if let Some(dns) = &self.tailscale.dns_name {
            return format!("wss://{dns}/ws/v2");
        }
        if let Some(ts_ip) = &self.tailscale.ipv4 {
            return format!("ws://{ts_ip}:{}/ws/v2", self.port);
        }
        let ip = detect_preferred_ipv4().unwrap_or_else(|| "127.0.0.1".to_string());
        format!("ws://{ip}:{}/ws/v2", self.port)
    }

    pub fn pairing_uri(&self) -> String {
        let encoded_name = utf8_percent_encode(&self.host_name, NON_ALPHANUMERIC).to_string();
        let ws_url = self.preferred_ws_url();
        let encoded_url = utf8_percent_encode(&ws_url, NON_ALPHANUMERIC).to_string();
        format!(
            "relativity://pair?v=2&id={}&name={}&url={}&token={}",
            self.host_id, encoded_name, encoded_url, self.api_token
        )
    }

    pub fn print_pairing_banner(&self) {
        let ws_url = self.preferred_ws_url();
        let pairing_uri = self.pairing_uri();

        println!();
        println!("================================================================");
        println!("  Relativity Daemon (relativityd) v{} ready on {}:{}", env!("CARGO_PKG_VERSION"), self.host, self.port);
        println!("  Host ID    : {}", self.host_id);
        println!("  Host Name  : {}", self.host_name);
        println!("  Data Dir   : {}", self.data_dir.display());
        println!("  Config Dir : {}", self.config_dir.display());
        println!("  WS URL     : {}", ws_url);
        if let Some(dns) = &self.tailscale.dns_name {
            println!("  Tailscale  : https://{} (tip: tailscale serve --bg http://127.0.0.1:{})", dns, self.port);
        } else if let Some(ip) = &self.tailscale.ipv4 {
            println!("  Tailscale  : {} (IPv4)", ip);
        }
        println!("  API Token  : {}", self.api_token);
        println!("  Pair URI   : {}", pairing_uri);
        println!("----------------------------------------------------------------");
        if let Ok(code) = QrCode::new(pairing_uri.as_bytes()) {
            let rendered = code
                .render::<unicode::Dense1x2>()
                .dark_color(unicode::Dense1x2::Light)
                .light_color(unicode::Dense1x2::Dark)
                .quiet_zone(true)
                .build();
            println!("{rendered}");
        }
        println!("================================================================");
        println!();
    }
}

pub fn install_service(config: &DaemonConfig) -> Result<(), std::io::Error> {
    let exe = std::env::current_exe()?;
    let home = home_dir();

    if cfg!(target_os = "macos") {
        let agents_dir = home.join("Library").join("LaunchAgents");
        fs::create_dir_all(&agents_dir)?;
        let plist_path = agents_dir.join("com.relativity.daemon.plist");
        let log_out = config.data_dir.join("relativityd.stdout.log");
        let log_err = config.data_dir.join("relativityd.stderr.log");
        let plist = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.relativity.daemon</string>
    <key>ProgramArguments</key>
    <array>
        <string>{}</string>
        <string>run</string>
        <string>--host</string>
        <string>{}</string>
        <string>--port</string>
        <string>{}</string>
        <string>--config-dir</string>
        <string>{}</string>
        <string>--data-dir</string>
        <string>{}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>{}</string>
    <key>StandardErrorPath</key>
    <string>{}</string>
</dict>
</plist>
"#,
            exe.display(),
            config.host,
            config.port,
            config.config_dir.display(),
            config.data_dir.display(),
            log_out.display(),
            log_err.display()
        );
        fs::write(&plist_path, plist)?;
        let _ = std::process::Command::new("launchctl")
            .args(["unload", "-w"])
            .arg(&plist_path)
            .output();
        let status = std::process::Command::new("launchctl")
            .args(["load", "-w"])
            .arg(&plist_path)
            .status()?;
        println!(
            "Installed macOS LaunchAgent at {} (launchctl exit: {})",
            plist_path.display(),
            status
        );
        Ok(())
    } else if cfg!(target_os = "linux") {
        let unit_dir = home.join(".config").join("systemd").join("user");
        fs::create_dir_all(&unit_dir)?;
        let unit_path = unit_dir.join("relativityd.service");
        let unit = format!(
            r#"[Unit]
Description=Relativity Peer ACP Daemon
After=network-online.target

[Service]
ExecStart={} run --host {} --port {} --config-dir {} --data-dir {}
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
"#,
            exe.display(),
            config.host,
            config.port,
            config.config_dir.display(),
            config.data_dir.display()
        );
        fs::write(&unit_path, unit)?;
        let _ = std::process::Command::new("systemctl")
            .args(["--user", "daemon-reload"])
            .status();
        let _ = std::process::Command::new("systemctl")
            .args(["--user", "enable", "--now", "relativityd.service"])
            .status();
        println!("Installed systemd user unit at {}", unit_path.display());
        println!("Tip for SSH servers: run `loginctl enable-linger $USER` so it stays alive after logout.");
        Ok(())
    } else {
        Err(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            "service install is only supported on macOS and Linux",
        ))
    }
}

pub fn uninstall_service() -> Result<(), std::io::Error> {
    let home = home_dir();
    if cfg!(target_os = "macos") {
        let plist_path = home
            .join("Library")
            .join("LaunchAgents")
            .join("com.relativity.daemon.plist");
        if plist_path.exists() {
            let _ = std::process::Command::new("launchctl")
                .args(["unload", "-w"])
                .arg(&plist_path)
                .status();
            fs::remove_file(&plist_path)?;
            println!("Removed {}", plist_path.display());
        } else {
            println!("Service not installed ({})", plist_path.display());
        }
        Ok(())
    } else if cfg!(target_os = "linux") {
        let unit_path = home
            .join(".config")
            .join("systemd")
            .join("user")
            .join("relativityd.service");
        if unit_path.exists() {
            let _ = std::process::Command::new("systemctl")
                .args(["--user", "disable", "--now", "relativityd.service"])
                .status();
            fs::remove_file(&unit_path)?;
            let _ = std::process::Command::new("systemctl")
                .args(["--user", "daemon-reload"])
                .status();
            println!("Removed {}", unit_path.display());
        } else {
            println!("Service not installed ({})", unit_path.display());
        }
        Ok(())
    } else {
        Err(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            "service uninstall is only supported on macOS and Linux",
        ))
    }
}

fn load_toml_config(path: &Path) -> DaemonFileConfig {
    let Ok(raw) = fs::read_to_string(path) else {
        return DaemonFileConfig::default();
    };
    toml::from_str::<DaemonFileConfig>(&raw).unwrap_or_default()
}

fn default_workspace_roots(home: &Path) -> Vec<PathBuf> {
    let candidates = [home.join("projects"), home.join("work"), home.to_path_buf()];
    let existing: Vec<PathBuf> = candidates.into_iter().filter(|p| p.is_dir()).collect();
    if existing.is_empty() {
        vec![home.to_path_buf()]
    } else {
        existing
    }
}

fn expand_tilde(path: &Path, home: &Path) -> PathBuf {
    if let Ok(rest) = path.strip_prefix("~") {
        home.join(rest)
    } else {
        path.to_path_buf()
    }
}

pub fn generate_secret_hex() -> String {
    format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple())
}

pub fn home_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."))
}

fn read_or_generate<F>(path: &Path, gen: F) -> Result<String, std::io::Error>
where
    F: FnOnce() -> String,
{
    let raw = fs::read_to_string(path)?;
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        let generated = gen();
        write_secret_file(path, &generated)?;
        Ok(generated)
    } else {
        Ok(trimmed.to_string())
    }
}

fn write_secret_file(path: &Path, value: &str) -> Result<(), std::io::Error> {
    let mut file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(path)?;
    writeln!(file, "{value}")?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
    }
    Ok(())
}

fn detect_host_name() -> String {
    if let Ok(name) = std::env::var("HOSTNAME") {
        if !name.trim().is_empty() {
            return name;
        }
    }
    if let Ok(output) = std::process::Command::new("hostname").output() {
        if output.status.success() {
            let s = String::from_utf8_lossy(&output.stdout).trim().to_string();
            if !s.is_empty() {
                return s;
            }
        }
    }
    "Relativity-Host".to_string()
}

pub fn detect_tailscale_info() -> TailscaleInfo {
    let mut dns_name = None;
    let mut ipv4 = None;

    if let Ok(output) = std::process::Command::new("tailscale")
        .args(["status", "--json"])
        .output()
    {
        if output.status.success() {
            if let Ok(json) = serde_json::from_slice::<serde_json::Value>(&output.stdout) {
                if let Some(self_obj) = json.get("Self") {
                    if let Some(dns) = self_obj.get("DNSName").and_then(|v| v.as_str()) {
                        let cleaned = dns.trim().trim_end_matches('.');
                        if !cleaned.is_empty() {
                            dns_name = Some(cleaned.to_string());
                        }
                    }
                    if let Some(ips) = self_obj.get("TailscaleIPs").and_then(|v| v.as_array()) {
                        for ip in ips.iter().filter_map(|v| v.as_str()) {
                            if ip.contains('.') {
                                ipv4 = Some(ip.to_string());
                                break;
                            }
                        }
                    }
                }
            }
        }
    }

    if ipv4.is_none() {
        ipv4 = collect_ipv4_candidates()
            .into_iter()
            .find(|ip| is_tailscale_ip(ip));
    }

    TailscaleInfo { dns_name, ipv4 }
}

/// Prefer Tailscale CGNAT (100.64.0.0/10) if available, otherwise local LAN IPv4.
pub fn detect_preferred_ipv4() -> Option<String> {
    let mut candidates = collect_ipv4_candidates();
    if let Some(ts) = candidates.iter().find(|ip| is_tailscale_ip(ip)) {
        return Some(ts.clone());
    }
    if let Some(lan) = candidates.iter().find(|ip| is_private_lan_ip(ip)) {
        return Some(lan.clone());
    }
    if !candidates.is_empty() {
        return Some(candidates.remove(0));
    }
    let sock = UdpSocket::bind("0.0.0.0:0").ok()?;
    sock.connect("8.8.8.8:80").ok()?;
    let addr = sock.local_addr().ok()?;
    Some(addr.ip().to_string())
}

fn collect_ipv4_candidates() -> Vec<String> {
    let mut ips = Vec::new();
    if let Ok(output) = std::process::Command::new("ifconfig").output() {
        if output.status.success() {
            let text = String::from_utf8_lossy(&output.stdout);
            for line in text.lines() {
                let trimmed = line.trim();
                if let Some(rest) = trimmed.strip_prefix("inet ") {
                    if let Some(ip) = rest.split_whitespace().next() {
                        if ip != "127.0.0.1" && !ip.starts_with("169.254.") {
                            ips.push(ip.to_string());
                        }
                    }
                }
            }
        }
    }
    if ips.is_empty() {
        if let Ok(output) = std::process::Command::new("ip")
            .args(["-4", "-o", "addr", "show"])
            .output()
        {
            if output.status.success() {
                let text = String::from_utf8_lossy(&output.stdout);
                for line in text.lines() {
                    if let Some(idx) = line.find("inet ") {
                        let rest = &line[idx + 5..];
                        if let Some(cidr) = rest.split_whitespace().next() {
                            if let Some(ip) = cidr.split('/').next() {
                                if ip != "127.0.0.1" && !ip.starts_with("169.254.") {
                                    ips.push(ip.to_string());
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    ips
}

fn is_tailscale_ip(ip: &str) -> bool {
    let parts: Vec<u8> = ip.split('.').filter_map(|p| p.parse::<u8>().ok()).collect();
    parts.len() == 4 && parts[0] == 100 && (64..=127).contains(&parts[1])
}

fn is_private_lan_ip(ip: &str) -> bool {
    let parts: Vec<u8> = ip.split('.').filter_map(|p| p.parse::<u8>().ok()).collect();
    if parts.len() != 4 {
        return false;
    }
    parts[0] == 192 && parts[1] == 168
        || parts[0] == 10
        || (parts[0] == 172 && (16..=31).contains(&parts[1]))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn config_persists_host_id_and_token_idempotently() {
        let dir = tempdir().unwrap();
        let cfg_dir = dir.path().join("cfg");
        let data_dir = dir.path().join("data");

        let args1 = CommonArgs {
            host: Some("127.0.0.1".into()),
            port: Some(9421),
            config_dir: Some(cfg_dir.clone()),
            data_dir: Some(data_dir.clone()),
            token: None,
            rotate_token: false,
        };
        let c1 = DaemonConfig::from_args(args1).unwrap();
        assert!(c1.scratch_dir.is_dir());
        assert!(c1.worktrees_dir.is_dir());
        assert_eq!(c1.api_token.len(), 64);

        let args2 = CommonArgs {
            host: Some("127.0.0.1".into()),
            port: Some(9421),
            config_dir: Some(cfg_dir.clone()),
            data_dir: Some(data_dir),
            token: None,
            rotate_token: false,
        };
        let c2 = DaemonConfig::from_args(args2).unwrap();
        assert_eq!(c1.host_id, c2.host_id);
        assert_eq!(c1.api_token, c2.api_token);

        let uri = c2.pairing_uri();
        assert!(uri.starts_with("relativity://pair?v=2&id="));
        assert!(uri.contains(&c2.host_id));
        assert!(uri.contains(&c2.api_token));
    }
}
