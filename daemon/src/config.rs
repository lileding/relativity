use clap::{Args, Parser, Subcommand};
use percent_encoding::{utf8_percent_encode, NON_ALPHANUMERIC};
use qrcode::render::unicode;
use qrcode::QrCode;
use serde::Deserialize;
use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::net::{IpAddr, Ipv4Addr, UdpSocket};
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
    /// Listen host (defaults to 0.0.0.0)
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

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct AttachmentArchive {
    pub(crate) session_id: String,
    pub(crate) message_id: String,
    pub(crate) files: HashMap<String, PathBuf>,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct DaemonFileConfig {
    pub host_name: Option<String>,
    pub host: Option<String>,
    pub port: Option<u16>,
    #[serde(default)]
    pub workspace_roots: Vec<PathBuf>,
    pub max_events_per_session: Option<usize>,
    #[serde(default)]
    pub attachment_roots: HashMap<PathBuf, Vec<PathBuf>>,
    #[serde(default)]
    pub(crate) attachment_archives: Vec<AttachmentArchive>,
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
    /// Additional read-only attachment directories keyed by exact session cwd.
    pub attachment_roots: HashMap<PathBuf, Vec<PathBuf>>,
    pub(crate) attachment_archives: Vec<AttachmentArchive>,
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
            attachment_roots: file_cfg.attachment_roots,
            attachment_archives: file_cfg.attachment_archives,
            max_events_per_session,
        })
    }

    pub fn preferred_ws_url(&self) -> String {
        let host = self.host.trim();
        let ip = if !host.is_empty()
            && host != "0.0.0.0"
            && host != "::"
            && host != "127.0.0.1"
            && host != "localhost"
        {
            host.to_string()
        } else {
            detect_preferred_ipv4().unwrap_or_else(|| "127.0.0.1".to_string())
        };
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

#[derive(Debug, Clone, PartialEq, Eq)]
struct IfaceAddr {
    ip: Ipv4Addr,
    mask: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct DefaultRouteInfo {
    gateway: Option<Ipv4Addr>,
    interface: Option<String>,
    src: Option<Ipv4Addr>,
}

/// Detect the host's private LAN IPv4 on the default-route interface/subnet, never choosing Tailscale CGNAT.
pub fn detect_preferred_ipv4() -> Option<String> {
    let mut detected_gateway: Option<Ipv4Addr> = None;

    if let Ok(output) = std::process::Command::new("ip")
        .args(["-4", "route", "show", "default"])
        .output()
    {
        if output.status.success() {
            let text = String::from_utf8_lossy(&output.stdout);
            for route in parse_ip_route_default(&text) {
                if detected_gateway.is_none() {
                    detected_gateway = route.gateway;
                }
                let iface_addrs = match route.interface.as_deref() {
                    Some(iface) => {
                        let mut addrs = Vec::new();
                        if let Ok(out) = std::process::Command::new("ip")
                            .args(["-4", "-o", "addr", "show", "dev", iface])
                            .output()
                        {
                            if out.status.success() {
                                addrs = parse_ip_addr_show(&String::from_utf8_lossy(&out.stdout));
                            }
                        }
                        if addrs.is_empty() {
                            if let Ok(out) = std::process::Command::new("ifconfig").arg(iface).output() {
                                if out.status.success() {
                                    addrs = parse_ifconfig_addrs(&String::from_utf8_lossy(&out.stdout));
                                }
                            }
                        }
                        addrs
                    }
                    None => Vec::new(),
                };
                if let Some(ip) = select_default_route_private_ipv4(&route, &iface_addrs) {
                    return Some(ip.to_string());
                }
            }
        }
    }

    if let Ok(output) = std::process::Command::new("route")
        .args(["-n", "get", "default"])
        .output()
    {
        if output.status.success() {
            let text = String::from_utf8_lossy(&output.stdout);
            if let Some(route) = parse_bsd_route_get_default(&text) {
                if detected_gateway.is_none() {
                    detected_gateway = route.gateway;
                }
                let iface_addrs = match route.interface.as_deref() {
                    Some(iface) => std::process::Command::new("ifconfig")
                        .arg(iface)
                        .output()
                        .ok()
                        .filter(|o| o.status.success())
                        .map(|o| parse_ifconfig_addrs(&String::from_utf8_lossy(&o.stdout)))
                        .unwrap_or_default(),
                    None => Vec::new(),
                };
                if let Some(ip) = select_default_route_private_ipv4(&route, &iface_addrs) {
                    return Some(ip.to_string());
                }
            }
        }
    }

    if let Ok(sock) = UdpSocket::bind("0.0.0.0:0") {
        if sock.connect("1.1.1.1:80").is_ok() {
            if let Ok(addr) = sock.local_addr() {
                if let IpAddr::V4(ip) = addr.ip() {
                    if is_private_lan_ipv4(ip) {
                        return Some(ip.to_string());
                    }
                }
            }
        }
    }

    let mut all_addrs = std::process::Command::new("ifconfig")
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| parse_ifconfig_addrs(&String::from_utf8_lossy(&o.stdout)))
        .unwrap_or_default();
    if all_addrs.is_empty() {
        all_addrs = std::process::Command::new("ip")
            .args(["-4", "-o", "addr", "show"])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| parse_ip_addr_show(&String::from_utf8_lossy(&o.stdout)))
            .unwrap_or_default();
    }

    select_fallback_ipv4(&all_addrs, detected_gateway).map(|ip| ip.to_string())
}

fn parse_ipv4(s: &str) -> Option<Ipv4Addr> {
    s.trim().parse::<Ipv4Addr>().ok()
}

fn is_usable_non_loopback(ip: Ipv4Addr) -> bool {
    !ip.is_loopback() && !ip.is_link_local() && !ip.is_unspecified()
}

fn is_tailscale_ipv4(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    o[0] == 100 && (64..=127).contains(&o[1])
}

fn is_private_lan_ipv4(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    (o[0] == 192 && o[1] == 168)
        || o[0] == 10
        || (o[0] == 172 && (16..=31).contains(&o[1]))
}

fn same_subnet(a: Ipv4Addr, b: Ipv4Addr, mask: u32) -> bool {
    mask != 0 && (u32::from(a) & mask) == (u32::from(b) & mask)
}

fn prefix_to_mask(prefix: u8) -> Option<u32> {
    match prefix {
        0 => Some(0),
        1..=32 => Some(!0u32 << (32 - prefix)),
        _ => None,
    }
}

fn parse_netmask(token: &str) -> Option<u32> {
    let trimmed = token.trim();
    if let Some(hex) = trimmed
        .strip_prefix("0x")
        .or_else(|| trimmed.strip_prefix("0X"))
    {
        return u32::from_str_radix(hex, 16).ok();
    }
    if let Some(ip) = parse_ipv4(trimmed) {
        return Some(u32::from(ip));
    }
    if let Ok(prefix) = trimmed.parse::<u8>() {
        return prefix_to_mask(prefix);
    }
    None
}

fn parse_ip_route_default(output: &str) -> Vec<DefaultRouteInfo> {
    let mut routes = Vec::new();
    for line in output.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let tokens: Vec<&str> = trimmed.split_whitespace().collect();
        let mut gateway = None;
        let mut interface = None;
        let mut src = None;
        let mut i = 0;
        while i + 1 < tokens.len() {
            match tokens[i] {
                "via" => {
                    gateway = parse_ipv4(tokens[i + 1]);
                    i += 2;
                }
                "dev" => {
                    interface = Some(tokens[i + 1].to_string());
                    i += 2;
                }
                "src" => {
                    src = parse_ipv4(tokens[i + 1]);
                    i += 2;
                }
                _ => i += 1,
            }
        }
        if gateway.is_some() || interface.is_some() || src.is_some() {
            routes.push(DefaultRouteInfo {
                gateway,
                interface,
                src,
            });
        }
    }
    routes
}

fn parse_bsd_route_get_default(output: &str) -> Option<DefaultRouteInfo> {
    let mut gateway = None;
    let mut interface = None;
    for line in output.lines() {
        let trimmed = line.trim();
        if let Some(val) = trimmed.strip_prefix("gateway:") {
            gateway = parse_ipv4(val);
        } else if let Some(val) = trimmed.strip_prefix("interface:") {
            let iface = val.trim();
            if !iface.is_empty() {
                interface = Some(iface.to_string());
            }
        }
    }
    if gateway.is_some() || interface.is_some() {
        Some(DefaultRouteInfo {
            gateway,
            interface,
            src: None,
        })
    } else {
        None
    }
}

fn parse_ifconfig_addrs(output: &str) -> Vec<IfaceAddr> {
    let mut addrs = Vec::new();
    for line in output.lines() {
        let trimmed = line.trim();
        let Some(rest) = trimmed.strip_prefix("inet ") else {
            continue;
        };
        let tokens: Vec<&str> = rest.split_whitespace().collect();
        if tokens.is_empty() {
            continue;
        }
        let (ip_opt, mut mask) = if let Some(raw_ip) = tokens[0].strip_prefix("addr:") {
            (parse_ipv4(raw_ip), None)
        } else if let Some((raw_ip, prefix)) = tokens[0].split_once('/') {
            let m = prefix.parse::<u8>().ok().and_then(prefix_to_mask);
            (parse_ipv4(raw_ip), m)
        } else {
            (parse_ipv4(tokens[0]), None)
        };

        let Some(ip) = ip_opt else {
            continue;
        };
        if !is_usable_non_loopback(ip) {
            continue;
        }

        if mask.is_none() {
            let mut i = 1;
            while i < tokens.len() {
                if tokens[i] == "netmask" && i + 1 < tokens.len() {
                    mask = parse_netmask(tokens[i + 1]);
                    break;
                }
                if let Some(raw_mask) = tokens[i].strip_prefix("Mask:") {
                    mask = parse_netmask(raw_mask);
                    break;
                }
                i += 1;
            }
        }

        addrs.push(IfaceAddr { ip, mask });
    }
    addrs
}

fn parse_ip_addr_show(output: &str) -> Vec<IfaceAddr> {
    let mut addrs = Vec::new();
    for line in output.lines() {
        let Some(idx) = line.find("inet ") else {
            continue;
        };
        let rest = &line[idx + 5..];
        let Some(cidr) = rest.split_whitespace().next() else {
            continue;
        };
        let (ip_str, prefix_opt) = match cidr.split_once('/') {
            Some((ip, p)) => (ip, Some(p)),
            None => (cidr, None),
        };
        let Some(ip) = parse_ipv4(ip_str) else {
            continue;
        };
        if !is_usable_non_loopback(ip) {
            continue;
        }
        let mask = prefix_opt
            .and_then(|p| p.parse::<u8>().ok())
            .and_then(prefix_to_mask);
        addrs.push(IfaceAddr { ip, mask });
    }
    addrs
}

fn select_default_route_private_ipv4(
    route: &DefaultRouteInfo,
    iface_addrs: &[IfaceAddr],
) -> Option<Ipv4Addr> {
    if let Some(gw) = route.gateway.filter(|ip| is_private_lan_ipv4(*ip)) {
        if let Some(matched) = iface_addrs
            .iter()
            .find(|a| is_private_lan_ipv4(a.ip) && a.mask.is_some_and(|m| same_subnet(a.ip, gw, m)))
        {
            return Some(matched.ip);
        }
    }
    if let Some(src) = route.src.filter(|ip| is_private_lan_ipv4(*ip)) {
        return Some(src);
    }
    iface_addrs
        .iter()
        .find(|a| is_private_lan_ipv4(a.ip))
        .map(|a| a.ip)
}

fn select_fallback_ipv4(addrs: &[IfaceAddr], gateway: Option<Ipv4Addr>) -> Option<Ipv4Addr> {
    let usable: Vec<&IfaceAddr> = addrs
        .iter()
        .filter(|a| is_usable_non_loopback(a.ip) && !is_tailscale_ipv4(a.ip))
        .collect();

    if let Some(gw) = gateway.filter(|ip| is_private_lan_ipv4(*ip)) {
        if let Some(matched) = usable
            .iter()
            .find(|a| is_private_lan_ipv4(a.ip) && a.mask.is_some_and(|m| same_subnet(a.ip, gw, m)))
        {
            return Some(matched.ip);
        }
    }

    if let Some(lan) = usable.iter().find(|a| is_private_lan_ipv4(a.ip)) {
        return Some(lan.ip);
    }

    usable.first().map(|a| a.ip)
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

    #[test]
    fn bsd_default_route_selects_same_subnet_private_ip() {
        let route_out = "\
   route to: default
destination: default
       mask: default
    gateway: 192.168.1.1
  interface: en0
";
        let ifconfig_out = "\
en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
\tinet 10.10.10.2 netmask 0xffffff00 broadcast 10.10.10.255
\tinet 192.168.1.75 netmask 0xffffff00 broadcast 192.168.1.255
";
        let route = parse_bsd_route_get_default(route_out).unwrap();
        let addrs = parse_ifconfig_addrs(ifconfig_out);
        assert_eq!(
            select_default_route_private_ipv4(&route, &addrs),
            Some(Ipv4Addr::new(192, 168, 1, 75))
        );
    }

    #[test]
    fn linux_default_route_selects_same_subnet_private_ip_and_ignores_tailscale() {
        let route_out = "default via 192.168.50.1 dev eth0 proto dhcp src 192.168.50.22 metric 100\n";
        let addr_out = "\
2: eth0    inet 100.64.0.10/32 scope global eth0
2: eth0    inet 172.17.0.1/16 scope global eth0
2: eth0    inet 192.168.50.22/24 brd 192.168.50.255 scope global dynamic eth0
";
        let routes = parse_ip_route_default(route_out);
        assert_eq!(routes.len(), 1);
        let addrs = parse_ip_addr_show(addr_out);
        assert_eq!(
            select_default_route_private_ipv4(&routes[0], &addrs),
            Some(Ipv4Addr::new(192, 168, 50, 22))
        );
    }

    #[test]
    fn fallback_ignores_tailscale_cgnat() {
        let addrs = vec![
            IfaceAddr {
                ip: Ipv4Addr::new(100, 99, 12, 34),
                mask: prefix_to_mask(32),
            },
            IfaceAddr {
                ip: Ipv4Addr::new(192, 168, 88, 10),
                mask: prefix_to_mask(24),
            },
        ];
        assert_eq!(
            select_fallback_ipv4(&addrs, Some(Ipv4Addr::new(192, 168, 88, 1))),
            Some(Ipv4Addr::new(192, 168, 88, 10))
        );

        let only_ts = vec![IfaceAddr {
            ip: Ipv4Addr::new(100, 100, 10, 5),
            mask: prefix_to_mask(32),
        }];
        assert_eq!(select_fallback_ipv4(&only_ts, None), None);
    }
}
