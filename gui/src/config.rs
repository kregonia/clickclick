use std::fs;
use std::path::PathBuf;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GuiConfig {
    pub mode: String, // "up" | "signal"
    pub room: String,
    pub secret: String,
    pub ip: String,
    pub signal: String,
    pub relay: String,
    pub direct: String,
    pub port: u16,
    pub mtu: u16,
    pub keepalive: u32,
    pub relay_fallback_ms: u32,
    pub direct_probe_sec: u32,
    pub no_relay: bool,
    pub force_relay: bool,
    pub no_reconnect: bool,
    pub no_tun: bool,
    pub signal_listen: String,
    pub signal_ttl: u32,
    pub signal_no_relay: bool,
}

impl Default for GuiConfig {
    fn default() -> Self {
        Self {
            mode: "up".to_string(),
            room: "mc-weekend".to_string(),
            secret: String::new(),
            ip: "10.10.0.1/24".to_string(),
            signal: String::new(),
            relay: String::new(),
            direct: String::new(),
            port: 0,
            mtu: 1380,
            keepalive: 10,
            relay_fallback_ms: 3000,
            direct_probe_sec: 5,
            no_relay: false,
            force_relay: false,
            no_reconnect: false,
            no_tun: false,
            signal_listen: "0.0.0.0:9876".to_string(),
            signal_ttl: 60,
            signal_no_relay: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ThemePref {
    System,
    Light,
    Dark,
}

impl ThemePref {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::System => "system",
            Self::Light => "light",
            Self::Dark => "dark",
        }
    }

    pub fn from_str(s: &str) -> Self {
        match s.trim() {
            "light" => Self::Light,
            "dark" => Self::Dark,
            _ => Self::System,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GuiPrefs {
    pub auto_connect: bool,
    pub theme: ThemePref,
    pub active_profile: String,
}

impl Default for GuiPrefs {
    fn default() -> Self {
        Self {
            auto_connect: false,
            theme: ThemePref::System,
            active_profile: "默认房间".to_string(),
        }
    }
}

/// 将虚拟 IP 的最后一段顺延一位，方便邀请好友时自动避开 IP 冲突（例如 `10.10.0.1/24` -> `10.10.0.2/24`）。
pub fn suggest_next_ip(cidr: &str) -> String {
    let trimmed = cidr.trim();
    let (ip_part, mask_part) = trimmed.split_once('/').unwrap_or((trimmed, "24"));
    let octets: Vec<&str> = ip_part.split('.').collect();
    if octets.len() == 4 {
        if let (Ok(a), Ok(b), Ok(c), Ok(d)) = (
            octets[0].parse::<u8>(),
            octets[1].parse::<u8>(),
            octets[2].parse::<u8>(),
            octets[3].parse::<u8>(),
        ) {
            let next_d = if d >= 253 { 2 } else { d.saturating_add(1) };
            return format!("{a}.{b}.{c}.{next_d}/{mask_part}");
        }
    }
    "10.10.0.2/24".to_string()
}

impl GuiConfig {
    pub fn virtual_ip_only(&self) -> String {
        self.ip
            .split('/')
            .next()
            .unwrap_or("10.10.0.1")
            .trim()
            .to_string()
    }

    pub fn to_toml(&self) -> String {
        let mut out = String::new();
        out.push_str("# clickclick (ckck) 配置文件（由 ClickClick GPUI 客户端生成）\n");
        out.push_str(&format!("mode = \"{}\"\n\n", escape_toml(&self.mode)));
        out.push_str("[network]\n");
        out.push_str(&format!("room = \"{}\"\n", escape_toml(&self.room)));
        out.push_str(&format!("secret = \"{}\"\n", escape_toml(&self.secret)));
        out.push_str(&format!("ip = \"{}\"\n", escape_toml(&self.ip)));
        if !self.signal.trim().is_empty() {
            out.push_str(&format!("signal = \"{}\"\n", escape_toml(self.signal.trim())));
        }
        if !self.relay.trim().is_empty() {
            out.push_str(&format!("relay = \"{}\"\n", escape_toml(self.relay.trim())));
        }
        if !self.direct.trim().is_empty() {
            out.push_str(&format!("direct = \"{}\"\n", escape_toml(self.direct.trim())));
        }
        out.push_str(&format!("port = {}\n", self.port));
        out.push_str(&format!("mtu = {}\n", self.mtu));
        out.push_str(&format!("keepalive = {}\n", self.keepalive));
        out.push_str(&format!("relay_fallback_ms = {}\n", self.relay_fallback_ms));
        out.push_str(&format!("direct_probe_sec = {}\n", self.direct_probe_sec));
        out.push_str(&format!("no_relay = {}\n", self.no_relay));
        out.push_str(&format!("force_relay = {}\n", self.force_relay));
        out.push_str(&format!("no_reconnect = {}\n", self.no_reconnect));
        out.push_str(&format!("no_tun = {}\n\n", self.no_tun));

        out.push_str("[signal]\n");
        out.push_str(&format!(
            "listen = \"{}\"\n",
            escape_toml(self.signal_listen.trim())
        ));
        out.push_str(&format!("ttl = {}\n", self.signal_ttl));
        out.push_str(&format!("no_relay = {}\n", self.signal_no_relay));
        out
    }

    pub fn from_toml(content: &str) -> Result<Self, String> {
        let mut cfg = GuiConfig::default();
        let mut section = "root";

        for raw_line in content.lines() {
            let line = strip_comment(raw_line).trim();
            if line.is_empty() {
                continue;
            }
            if line.starts_with('[') && line.ends_with(']') {
                let sec = line[1..line.len() - 1].trim();
                section = match sec {
                    "network" | "up" | "peer" => "network",
                    "signal" | "server" => "signal",
                    _ => return Err(format!("未知配置段: [{}]", sec)),
                };
                continue;
            }
            let Some((k, v)) = line.split_once('=') else {
                return Err(format!("配置行格式无效: {}", line));
            };
            let key = k.trim();
            let val = unquote(v.trim());

            if section == "signal" {
                match key {
                    "listen" => cfg.signal_listen = val.to_string(),
                    "ttl" => cfg.signal_ttl = val.parse().map_err(|_| "ttl 必须为整数")?,
                    "no_relay" => cfg.signal_no_relay = parse_bool(val)?,
                    "relay" => cfg.signal_no_relay = !parse_bool(val)?,
                    _ => {}
                }
                continue;
            }

            match key {
                "mode" => cfg.mode = val.to_string(),
                "room" => cfg.room = val.to_string(),
                "secret" => cfg.secret = val.to_string(),
                "ip" => cfg.ip = val.to_string(),
                "signal" => cfg.signal = val.to_string(),
                "relay" => cfg.relay = val.to_string(),
                "direct" => cfg.direct = val.to_string(),
                "port" => cfg.port = val.parse().map_err(|_| "port 必须为数字")?,
                "mtu" => cfg.mtu = val.parse().map_err(|_| "mtu 必须为数字")?,
                "keepalive" => cfg.keepalive = val.parse().map_err(|_| "keepalive 必须为数字")?,
                "relay_fallback_ms" => {
                    cfg.relay_fallback_ms = val
                        .parse()
                        .map_err(|_| "relay_fallback_ms 必须为数字")?
                }
                "direct_probe_sec" => {
                    cfg.direct_probe_sec =
                        val.parse().map_err(|_| "direct_probe_sec 必须为数字")?
                }
                "no_relay" => cfg.no_relay = parse_bool(val)?,
                "force_relay" => cfg.force_relay = parse_bool(val)?,
                "no_reconnect" => cfg.no_reconnect = parse_bool(val)?,
                "no_tun" => cfg.no_tun = parse_bool(val)?,
                "listen" if section == "root" => cfg.signal_listen = val.to_string(),
                "ttl" if section == "root" => {
                    cfg.signal_ttl = val.parse().map_err(|_| "ttl 必须为整数")?
                }
                _ => {}
            }
        }
        Ok(cfg)
    }
}

fn escape_toml(s: &str) -> String {
    s.replace('\\', "\\\\").replace('"', "\\\"")
}

fn strip_comment(line: &str) -> &str {
    let mut in_single = false;
    let mut in_double = false;
    for (idx, ch) in line.char_indices() {
        match ch {
            '\'' if !in_double => in_single = !in_single,
            '"' if !in_single => in_double = !in_double,
            '#' if !in_single && !in_double => return &line[..idx],
            _ => {}
        }
    }
    line
}

fn unquote(s: &str) -> &str {
    if s.len() >= 2
        && ((s.starts_with('"') && s.ends_with('"')) || (s.starts_with('\'') && s.ends_with('\'')))
    {
        &s[1..s.len() - 1]
    } else {
        s
    }
}

fn parse_bool(s: &str) -> Result<bool, String> {
    match s {
        "true" | "1" | "yes" => Ok(true),
        "false" | "0" | "no" => Ok(false),
        _ => Err(format!("布尔值无效: {}", s)),
    }
}

pub fn app_config_dir() -> PathBuf {
    #[cfg(target_os = "windows")]
    {
        if let Ok(appdata) = std::env::var("APPDATA") {
            return PathBuf::from(appdata).join("ClickClick");
        }
    }
    #[cfg(target_os = "macos")]
    {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home)
                .join("Library")
                .join("Application Support")
                .join("ClickClick");
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        return PathBuf::from(home).join(".config").join("clickclick");
    }
    std::env::temp_dir().join("clickclick")
}

pub fn load_persisted_config() -> GuiConfig {
    let path = app_config_dir().join("ckck.toml");
    if let Ok(content) = fs::read_to_string(&path) {
        if let Ok(cfg) = GuiConfig::from_toml(&content) {
            return cfg;
        }
    }
    GuiConfig::default()
}

pub fn save_persisted_config(cfg: &GuiConfig) -> Result<PathBuf, String> {
    let dir = app_config_dir();
    fs::create_dir_all(&dir).map_err(|e| format!("创建配置目录失败: {}", e))?;
    let path = dir.join("ckck.toml");
    fs::write(&path, cfg.to_toml()).map_err(|e| format!("写入配置失败: {}", e))?;
    Ok(path)
}

pub fn load_prefs() -> GuiPrefs {
    let path = app_config_dir().join("gui-prefs.toml");
    let mut prefs = GuiPrefs::default();
    if let Ok(content) = fs::read_to_string(&path) {
        for raw in content.lines() {
            let line = strip_comment(raw).trim();
            if let Some((k, v)) = line.split_once('=') {
                let val = unquote(v.trim());
                match k.trim() {
                    "auto_connect" => {
                        if let Ok(b) = parse_bool(val) {
                            prefs.auto_connect = b;
                        }
                    }
                    "theme" => prefs.theme = ThemePref::from_str(val),
                    "active_profile" if !val.trim().is_empty() => {
                        prefs.active_profile = val.trim().to_string();
                    }
                    _ => {}
                }
            }
        }
    }
    prefs
}

pub fn save_prefs(prefs: &GuiPrefs) -> Result<(), String> {
    let dir = app_config_dir();
    fs::create_dir_all(&dir).map_err(|e| format!("创建配置目录失败: {}", e))?;
    let path = dir.join("gui-prefs.toml");
    let body = format!(
        "# ClickClick GPUI 客户端偏好设置\nauto_connect = {}\ntheme = \"{}\"\nactive_profile = \"{}\"\n",
        prefs.auto_connect,
        prefs.theme.as_str(),
        escape_toml(&prefs.active_profile)
    );
    fs::write(&path, body).map_err(|e| format!("写入偏好失败: {}", e))
}

pub fn profiles_dir() -> PathBuf {
    app_config_dir().join("profiles")
}

pub fn sanitize_profile_name(raw: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| !matches!(c, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|'))
        .take(32)
        .collect();
    if cleaned.is_empty() {
        "未命名房间".to_string()
    } else {
        cleaned
    }
}

pub fn list_profiles() -> Vec<String> {
    let dir = profiles_dir();
    let mut names = Vec::new();
    if let Ok(entries) = fs::read_dir(&dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|s| s.to_str()) == Some("toml") {
                if let Some(stem) = path.file_stem().and_then(|s| s.to_str()) {
                    if !stem.is_empty() {
                        names.push(stem.to_string());
                    }
                }
            }
        }
    }
    names.sort();
    names
}

pub fn save_profile(name: &str, cfg: &GuiConfig) -> Result<String, String> {
    let safe = sanitize_profile_name(name);
    let dir = profiles_dir();
    fs::create_dir_all(&dir).map_err(|e| format!("创建方案目录失败: {e}"))?;
    let path = dir.join(format!("{safe}.toml"));
    fs::write(&path, cfg.to_toml()).map_err(|e| format!("保存方案失败: {e}"))?;
    Ok(safe)
}

pub fn load_profile(name: &str) -> Result<GuiConfig, String> {
    let safe = sanitize_profile_name(name);
    let path = profiles_dir().join(format!("{safe}.toml"));
    let content = fs::read_to_string(&path).map_err(|e| format!("读取方案失败: {e}"))?;
    GuiConfig::from_toml(&content)
}

pub fn delete_profile(name: &str) -> Result<(), String> {
    let safe = sanitize_profile_name(name);
    let path = profiles_dir().join(format!("{safe}.toml"));
    if path.exists() {
        fs::remove_file(&path).map_err(|e| format!("删除方案失败: {e}"))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn toml_roundtrip_works() {
        let mut cfg = GuiConfig::default();
        cfg.room = "overcooked-friends".into();
        cfg.secret = "deadbeef#1234".into();
        cfg.ip = "10.10.0.2/24".into();
        cfg.signal = "1.2.3.4:9876".into();
        cfg.relay_fallback_ms = 2500;
        cfg.no_tun = true;

        let text = cfg.to_toml();
        let parsed = GuiConfig::from_toml(&text).unwrap();
        assert_eq!(parsed.room, "overcooked-friends");
        assert_eq!(parsed.secret, "deadbeef#1234");
        assert_eq!(parsed.ip, "10.10.0.2/24");
        assert_eq!(parsed.signal, "1.2.3.4:9876");
        assert_eq!(parsed.relay_fallback_ms, 2500);
        assert!(parsed.no_tun);
    }
}
