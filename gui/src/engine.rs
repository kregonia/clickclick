//! ClickClick (ckck) 后台进程、状态解析与一键环境自检引擎（零 WebView 依赖）。
use crate::config::{app_config_dir, save_persisted_config, GuiConfig};
use std::collections::BTreeMap;
#[cfg(target_os = "macos")]
use std::fs;
use std::io::{BufRead, BufReader};
#[cfg(target_os = "macos")]
use std::io::{Read, Seek, SeekFrom};
use std::net::ToSocketAddrs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{
    atomic::{AtomicBool, AtomicU64, Ordering},
    Arc, Mutex,
};
use std::thread;
use std::time::{Duration, Instant};

#[cfg(target_os = "windows")]
use std::os::windows::process::CommandExt;

#[cfg(target_os = "windows")]
const CREATE_NO_WINDOW: u32 = 0x08000000;

#[derive(Debug, Clone)]
pub struct PeerStatus {
    pub vip: String,
    pub mode: String, // "direct" | "relay" | "punching"
    pub endpoint: String,
    pub rtt_ms: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiagLevel {
    Ok,
    Warn,
    Fail,
}

#[derive(Debug, Clone)]
pub struct DiagItem {
    pub label: &'static str,
    pub level: DiagLevel,
    pub detail: String,
}

#[allow(dead_code)]
#[derive(Debug, Clone)]
pub struct RuntimeSnapshot {
    pub running: bool,
    pub phase: String, // "idle" | "connecting" | "relay" | "direct" | "signal" | "error"
    pub mode: String,
    pub uptime_secs: u64,
    pub observed_addr: String,
    pub relay_available: bool,
    pub peers: Vec<PeerStatus>,
    pub logs: Vec<String>,
    pub last_error: Option<String>,
    pub ckck_path: Option<String>,
    pub ckck_version: String,
    pub wintun_ready: bool,
    pub config_path: String,
    pub platform: &'static str,
}

struct SharedRuntime {
    running: bool,
    phase: String,
    mode: String,
    started_at: Option<Instant>,
    observed_addr: String,
    relay_available: bool,
    peers: BTreeMap<String, PeerStatus>,
    logs: Vec<String>,
    last_error: Option<String>,
    child: Option<Child>,
    privileged_pid_file: Option<PathBuf>,
    stop_signal: Option<Arc<AtomicBool>>,
    ckck_cached: Option<PathBuf>,
    ckck_version: String,
    wintun_ready: bool,
}

impl SharedRuntime {
    fn new() -> Self {
        let ckck = find_ckck_binary();
        let version = ckck
            .as_deref()
            .map(query_ckck_version)
            .unwrap_or_else(|| "未检测到 ckck".to_string());
        let wintun_ready = check_wintun_ready(&ckck);
        Self {
            running: false,
            phase: "idle".to_string(),
            mode: "up".to_string(),
            started_at: None,
            observed_addr: String::new(),
            relay_available: false,
            peers: BTreeMap::new(),
            logs: vec!["[gui] ClickClick 桌面客户端已就绪（关闭窗口将最小化至系统托盘继续后台运行）".to_string()],
            last_error: None,
            child: None,
            privileged_pid_file: None,
            stop_signal: None,
            ckck_cached: ckck,
            ckck_version: version,
            wintun_ready,
        }
    }
}

#[derive(Clone)]
pub struct Engine {
    runtime: Arc<Mutex<SharedRuntime>>,
    revision: Arc<AtomicU64>,
}

impl Engine {
    pub fn new() -> Self {
        Self {
            runtime: Arc::new(Mutex::new(SharedRuntime::new())),
            revision: Arc::new(AtomicU64::new(1)),
        }
    }

    pub fn revision(&self) -> u64 {
        self.revision.load(Ordering::Acquire)
    }

    fn bump(&self) {
        self.revision.fetch_add(1, Ordering::Release);
    }

    pub fn is_running(&self) -> bool {
        self.runtime.lock().map(|r| r.running).unwrap_or(false)
    }

    pub fn snapshot(&self) -> RuntimeSnapshot {
        let rt = self.runtime.lock().unwrap();
        let uptime_secs = if rt.running {
            rt.started_at.map(|t| t.elapsed().as_secs()).unwrap_or(0)
        } else {
            0
        };
        RuntimeSnapshot {
            running: rt.running,
            phase: rt.phase.clone(),
            mode: rt.mode.clone(),
            uptime_secs,
            observed_addr: rt.observed_addr.clone(),
            relay_available: rt.relay_available,
            peers: rt.peers.values().cloned().collect(),
            logs: rt.logs.clone(),
            last_error: rt.last_error.clone(),
            ckck_path: rt
                .ckck_cached
                .as_ref()
                .map(|p| p.to_string_lossy().to_string()),
            ckck_version: rt.ckck_version.clone(),
            wintun_ready: rt.wintun_ready,
            config_path: app_config_dir()
                .join("ckck.toml")
                .to_string_lossy()
                .to_string(),
            platform: std::env::consts::OS,
        }
    }

    pub fn run_diagnostics(&self, cfg: &GuiConfig) -> Vec<DiagItem> {
        let mut items = Vec::new();

        // 1. ckck core binary
        let ckck = find_ckck_binary();
        match &ckck {
            Some(p) => {
                let ver = query_ckck_version(p);
                items.push(DiagItem {
                    label: "ckck 核心",
                    level: DiagLevel::Ok,
                    detail: format!("{ver} ({})", p.display()),
                });
            }
            None => {
                items.push(DiagItem {
                    label: "ckck 核心",
                    level: DiagLevel::Fail,
                    detail: "未找到 ckck 二进制，请重新通过安装器安装 ClickClick".to_string(),
                });
            }
        }

        // 2. Virtual NIC driver
        if cfg!(target_os = "windows") {
            let ok = check_wintun_ready(&ckck);
            items.push(DiagItem {
                label: "Wintun 网卡驱动",
                level: if ok { DiagLevel::Ok } else { DiagLevel::Fail },
                detail: if ok {
                    "wintun.dll 已就绪".to_string()
                } else {
                    "缺少 wintun.dll，请使用 Windows 安装器重新安装".to_string()
                },
            });
        } else if cfg!(target_os = "macos") {
            items.push(DiagItem {
                label: "macOS utun 内核",
                level: DiagLevel::Ok,
                detail: "原生内核 utun 支持（启动组网时将请求管理员授权）".to_string(),
            });
        } else {
            let has_tun = Path::new("/dev/net/tun").exists();
            items.push(DiagItem {
                label: "Linux TUN 设备",
                level: if has_tun {
                    DiagLevel::Ok
                } else {
                    DiagLevel::Warn
                },
                detail: if has_tun {
                    "/dev/net/tun 已就绪".to_string()
                } else {
                    "未检测到 /dev/net/tun".to_string()
                },
            });
        }

        // 3. Virtual IP & Secret check
        let valid_ip = is_valid_ipv4_cidr(&cfg.ip);
        items.push(DiagItem {
            label: "虚拟 IP / 密钥",
            level: if !valid_ip || cfg.secret.trim().is_empty() {
                DiagLevel::Fail
            } else if cfg.secret.trim().len() < 16 {
                DiagLevel::Warn
            } else {
                DiagLevel::Ok
            },
            detail: if !valid_ip {
                format!("虚拟 IP 格式无效：{}（应如 10.10.0.1/24）", cfg.ip)
            } else if cfg.secret.trim().is_empty() {
                "尚未设置共享密钥（Secret），请前往配置页点击「随机生成」".to_string()
            } else if cfg.secret.trim().len() < 16 {
                format!("虚拟 IP {} 有效，但密钥偏短，建议生成 64 位随机密钥", cfg.ip)
            } else {
                format!("虚拟 IP {} · 密钥长度 {} 字符", cfg.ip, cfg.secret.trim().len())
            },
        });

        // 4. Signal / Direct endpoint DNS resolution
        if cfg.mode == "up" {
            let target = if !cfg.signal.trim().is_empty() {
                ("信令地址解析", cfg.signal.trim())
            } else if !cfg.direct.trim().is_empty() {
                ("直连地址解析", cfg.direct.trim())
            } else {
                ("信令地址解析", "")
            };
            if target.1.is_empty() {
                items.push(DiagItem {
                    label: target.0,
                    level: DiagLevel::Fail,
                    detail: "未填写 Signal 信令地址或 Direct 直连地址".to_string(),
                });
            } else {
                let t0 = Instant::now();
                match target.1.to_socket_addrs() {
                    Ok(mut addrs) => {
                        if let Some(first) = addrs.next() {
                            items.push(DiagItem {
                                label: target.0,
                                level: DiagLevel::Ok,
                                detail: format!(
                                    "{} -> {} ({}ms)",
                                    target.1,
                                    first,
                                    t0.elapsed().as_millis()
                                ),
                            });
                        } else {
                            items.push(DiagItem {
                                label: target.0,
                                level: DiagLevel::Fail,
                                detail: format!("无法解析 {}", target.1),
                            });
                        }
                    }
                    Err(e) => {
                        items.push(DiagItem {
                            label: target.0,
                            level: DiagLevel::Fail,
                            detail: format!("解析 {} 失败: {e}", target.1),
                        });
                    }
                }
            }
        }

        items
    }

    pub fn clear_logs(&self) {
        if let Ok(mut rt) = self.runtime.lock() {
            rt.logs.clear();
        }
        self.bump();
    }

    pub fn push_gui_log(&self, msg: impl Into<String>) {
        if let Ok(mut rt) = self.runtime.lock() {
            push_log_and_parse(&mut rt, msg.into());
        }
        self.bump();
    }

    pub fn stop(&self) {
        let was_running = self.is_running();
        stop_running_internal(&self.runtime);
        if was_running {
            if let Ok(mut rt) = self.runtime.lock() {
                rt.logs.push("[gui] 已断开虚拟局域网连接".to_string());
            }
            self.bump();
        }
    }

    pub fn generate_secret(&self) -> String {
        if let Some(ckck) = find_ckck_binary() {
            let mut cmd = Command::new(ckck);
            cmd.arg("keygen");
            #[cfg(target_os = "windows")]
            cmd.creation_flags(CREATE_NO_WINDOW);
            if let Ok(out) = cmd.output() {
                if out.status.success() {
                    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
                    if s.len() >= 32 {
                        return s;
                    }
                }
            }
        }
        use std::collections::hash_map::RandomState;
        use std::hash::{BuildHasher, Hasher};
        let mut hex = String::with_capacity(64);
        for i in 0..4u64 {
            let s = RandomState::new();
            let mut h = s.build_hasher();
            h.write_u64(i);
            h.write_u32(std::process::id());
            hex.push_str(&format!("{:016x}", h.finish()));
        }
        hex
    }

    pub fn start(&self, cfg: &GuiConfig) -> Result<(), String> {
        let ckck = find_ckck_binary()
            .ok_or_else(|| "未找到 ckck 核心程序，请确认已完整安装 ClickClick".to_string())?;

        if cfg.mode == "up" {
            if cfg.secret.trim().is_empty() {
                return Err("请先填写或生成共享密钥（Secret）".to_string());
            }
            if !is_valid_ipv4_cidr(&cfg.ip) {
                return Err(format!("本机虚拟 IP 格式无效：{}（示例 10.10.0.1/24）", cfg.ip));
            }
            if cfg.signal.trim().is_empty() && cfg.direct.trim().is_empty() {
                return Err("请至少填写公网信令地址（Signal）或对端直连地址（Direct）".to_string());
            }
        }

        let cfg_path = save_persisted_config(cfg)?;
        stop_running_internal(&self.runtime);

        let stop_sig = Arc::new(AtomicBool::new(false));
        {
            let mut rt = self.runtime.lock().unwrap();
            rt.running = true;
            rt.mode = cfg.mode.clone();
            rt.started_at = Some(Instant::now());
            rt.phase = if cfg.mode == "signal" {
                "signal".to_string()
            } else {
                "connecting".to_string()
            };
            rt.observed_addr.clear();
            rt.relay_available = false;
            rt.peers.clear();
            rt.last_error = None;
            rt.stop_signal = Some(stop_sig.clone());
            rt.ckck_cached = Some(ckck.clone());
            rt.logs.push(format!(
                "[gui] 启动 ckck {} -c {}",
                cfg.mode,
                cfg_path.display()
            ));
        }
        self.bump();

        let needs_macos_sudo = cfg!(target_os = "macos") && cfg.mode == "up" && !cfg.no_tun;

        #[cfg(target_os = "macos")]
        if needs_macos_sudo {
            let log_path =
                std::env::temp_dir().join(format!("ckck-gui-{}.log", std::process::id()));
            let pid_path =
                std::env::temp_dir().join(format!("ckck-gui-{}.pid", std::process::id()));
            let _ = fs::write(&log_path, "");
            let _ = fs::remove_file(&pid_path);

            let shell_cmd = format!(
                "\"{}\" up -c \"{}\" > \"{}\" 2>&1 & echo $! > \"{}\"",
                ckck.display(),
                cfg_path.display(),
                log_path.display(),
                pid_path.display()
            );
            let escaped_osa = shell_cmd.replace('\\', "\\\\").replace('"', "\\\"");
            let osa = format!(
                "do shell script \"{}\" with administrator privileges",
                escaped_osa
            );

            let status = Command::new("osascript")
                .args(["-e", &osa])
                .output()
                .map_err(|e| format!("无法调用 macOS 管理员授权弹窗: {}", e))?;

            if !status.status.success() {
                let err_msg = String::from_utf8_lossy(&status.stderr).trim().to_string();
                let final_err = if err_msg.is_empty() {
                    "已取消管理员授权".to_string()
                } else {
                    err_msg
                };
                if let Ok(mut rt) = self.runtime.lock() {
                    rt.running = false;
                    rt.started_at = None;
                    rt.phase = "error".to_string();
                    rt.last_error = Some(final_err.clone());
                    rt.logs.push(format!("[gui] 授权失败: {final_err}"));
                }
                self.bump();
                return Err(final_err);
            }

            {
                let mut rt = self.runtime.lock().unwrap();
                rt.privileged_pid_file = Some(pid_path);
            }

            let runtime_arc = self.runtime.clone();
            let rev_arc = self.revision.clone();
            thread::spawn(move || {
                let mut offset: u64 = 0;
                while !stop_sig.load(Ordering::Acquire) {
                    if let Ok(mut f) = fs::File::open(&log_path) {
                        if f.seek(SeekFrom::Start(offset)).is_ok() {
                            let mut buf = String::new();
                            if let Ok(n) = f.read_to_string(&mut buf) {
                                if n > 0 {
                                    offset += n as u64;
                                    if let Ok(mut rt) = runtime_arc.lock() {
                                        for line in buf.lines() {
                                            push_log_and_parse(&mut rt, line.to_string());
                                        }
                                    }
                                    rev_arc.fetch_add(1, Ordering::Release);
                                }
                            }
                        }
                    }
                    thread::sleep(Duration::from_millis(160));
                }
                let _ = fs::remove_file(&log_path);
            });

            self.bump();
            return Ok(());
        }

        let _ = needs_macos_sudo;

        let mut cmd = Command::new(&ckck);
        cmd.arg(&cfg.mode)
            .arg("-c")
            .arg(&cfg_path)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        if let Some(dir) = ckck.parent() {
            cmd.current_dir(dir);
        }

        #[cfg(target_os = "windows")]
        cmd.creation_flags(CREATE_NO_WINDOW);

        let mut child = match cmd.spawn() {
            Ok(ch) => ch,
            Err(e) => {
                let msg = format!("启动 ckck 进程失败: {e}");
                if let Ok(mut rt) = self.runtime.lock() {
                    rt.running = false;
                    rt.started_at = None;
                    rt.phase = "error".to_string();
                    rt.last_error = Some(msg.clone());
                }
                self.bump();
                return Err(msg);
            }
        };

        let stdout = child.stdout.take();
        let stderr = child.stderr.take();

        {
            let mut rt = self.runtime.lock().unwrap();
            rt.child = Some(child);
        }

        for pipe in [stdout.map(PipeReader::Out), stderr.map(PipeReader::Err)]
            .into_iter()
            .flatten()
        {
            let runtime_arc = self.runtime.clone();
            let rev_arc = self.revision.clone();
            let stop_clone = stop_sig.clone();
            thread::spawn(move || {
                let reader: Box<dyn BufRead> = match pipe {
                    PipeReader::Out(p) => Box::new(BufReader::new(p)),
                    PipeReader::Err(p) => Box::new(BufReader::new(p)),
                };
                for line in reader.lines().map_while(Result::ok) {
                    if stop_clone.load(Ordering::Acquire) {
                        break;
                    }
                    if let Ok(mut rt) = runtime_arc.lock() {
                        push_log_and_parse(&mut rt, line);
                    }
                    rev_arc.fetch_add(1, Ordering::Release);
                }
            });
        }

        let runtime_arc = self.runtime.clone();
        let rev_arc = self.revision.clone();
        let stop_clone = stop_sig;
        thread::spawn(move || {
            while !stop_clone.load(Ordering::Acquire) {
                let exited = {
                    let mut rt = runtime_arc.lock().unwrap();
                    if let Some(ref mut ch) = rt.child {
                        matches!(ch.try_wait(), Ok(Some(_)))
                    } else {
                        true
                    }
                };
                if exited {
                    if let Ok(mut rt) = runtime_arc.lock() {
                        if rt.running {
                            rt.running = false;
                            rt.started_at = None;
                            if rt.phase != "error" {
                                rt.phase = "idle".to_string();
                            }
                            rt.child = None;
                            rt.logs.push("[gui] ckck 进程已退出".to_string());
                        }
                    }
                    rev_arc.fetch_add(1, Ordering::Release);
                    break;
                }
                thread::sleep(Duration::from_millis(280));
            }
        });

        self.bump();
        Ok(())
    }
}

pub fn format_uptime(secs: u64) -> String {
    let h = secs / 3600;
    let m = (secs % 3600) / 60;
    let s = secs % 60;
    format!("{h:02}:{m:02}:{s:02}")
}

pub fn is_valid_ipv4_cidr(cidr: &str) -> bool {
    let trimmed = cidr.trim();
    let (ip_str, mask_str) = match trimmed.split_once('/') {
        Some((a, b)) => (a, b),
        None => (trimmed, "24"),
    };
    let Ok(mask) = mask_str.parse::<u8>() else {
        return false;
    };
    if mask == 0 || mask > 32 {
        return false;
    }
    ip_str.parse::<std::net::Ipv4Addr>().is_ok()
}

enum PipeReader {
    Out(std::process::ChildStdout),
    Err(std::process::ChildStderr),
}

fn ckck_bin_name() -> &'static str {
    if cfg!(target_os = "windows") {
        "ckck.exe"
    } else {
        "ckck"
    }
}

pub fn find_ckck_binary() -> Option<PathBuf> {
    let bin = ckck_bin_name();
    let mut candidates: Vec<PathBuf> = Vec::new();

    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            candidates.push(dir.join(bin));
            if let Some(parent) = dir.parent() {
                candidates.push(parent.join("Resources").join(bin));
                candidates.push(parent.join("bin").join(bin));
            }
        }
    }

    if let Ok(cwd) = std::env::current_dir() {
        let plat = if cfg!(target_os = "windows") {
            "windows-amd64"
        } else {
            "macos-arm64"
        };
        candidates.push(cwd.join("zig-out").join("bin").join(bin));
        candidates.push(cwd.join("..").join("zig-out").join("bin").join(bin));
        for ver in ["v0.4.0", "v0.3.0"] {
            candidates.push(
                cwd.join("..")
                    .join("dist")
                    .join(ver)
                    .join(plat)
                    .join("bin")
                    .join(bin),
            );
            candidates.push(cwd.join("dist").join(ver).join(plat).join("bin").join(bin));
        }
    }

    candidates.push(PathBuf::from("/usr/local/bin/ckck"));
    candidates.push(PathBuf::from("/opt/homebrew/bin/ckck"));

    for c in candidates {
        if c.is_file() {
            return Some(c);
        }
    }

    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            let candidate = dir.join(bin);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

fn query_ckck_version(path: &Path) -> String {
    let mut cmd = Command::new(path);
    cmd.arg("--version");
    #[cfg(target_os = "windows")]
    cmd.creation_flags(CREATE_NO_WINDOW);

    match cmd.output() {
        Ok(out) if out.status.success() => {
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        }
        _ => "未检测到 ckck".to_string(),
    }
}

fn check_wintun_ready(ckck_path: &Option<PathBuf>) -> bool {
    if !cfg!(target_os = "windows") {
        return true;
    }
    if let Some(p) = ckck_path {
        if let Some(dir) = p.parent() {
            if dir.join("wintun.dll").is_file() {
                return true;
            }
        }
    }
    Path::new(r"C:\Windows\System32\wintun.dll").is_file()
}

fn stop_running_internal(runtime: &Arc<Mutex<SharedRuntime>>) {
    let (child_opt, pid_file_opt, stop_sig_opt) = {
        let mut rt = runtime.lock().unwrap();
        rt.running = false;
        rt.started_at = None;
        rt.phase = "idle".to_string();
        (
            rt.child.take(),
            rt.privileged_pid_file.take(),
            rt.stop_signal.take(),
        )
    };

    if let Some(sig) = stop_sig_opt {
        sig.store(true, Ordering::Release);
    }

    if let Some(mut child) = child_opt {
        let _ = child.kill();
        let _ = child.wait();
    }

    #[cfg(target_os = "macos")]
    if let Some(pid_path) = pid_file_opt {
        if let Ok(pid_str) = fs::read_to_string(&pid_path) {
            let pid = pid_str.trim();
            if !pid.is_empty() && pid.chars().all(|c| c.is_ascii_digit()) {
                // Only prompt osascript if the privileged ckck process is still alive
                let still_alive = Command::new("ps")
                    .args(["-p", pid])
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status()
                    .is_ok_and(|s| s.success());
                if still_alive {
                    let script = format!(
                        "do shell script \"kill -TERM {} 2>/dev/null || true\" with administrator privileges",
                        pid
                    );
                    let _ = Command::new("osascript").args(["-e", &script]).output();
                }
            }
        }
        let _ = fs::remove_file(&pid_path);
    }

    #[cfg(not(target_os = "macos"))]
    let _ = pid_file_opt;
}

fn push_log_and_parse(rt: &mut SharedRuntime, line: String) {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return;
    }
    rt.logs.push(trimmed.to_string());
    if rt.logs.len() > 300 {
        let drop_n = rt.logs.len() - 300;
        rt.logs.drain(0..drop_n);
    }

    if let Some(pos) = trimmed.find("signal observed our public NAT addr: ") {
        let rest = &trimmed[pos + "signal observed our public NAT addr: ".len()..];
        let addr = rest.split_whitespace().next().unwrap_or("").to_string();
        if !addr.is_empty() {
            rt.observed_addr = addr;
        }
        if rest.contains("relay=available") {
            rt.relay_available = true;
        }
    }

    if let Some(vip) = extract_token_after(trimmed, "discovered mesh peer vip=") {
        let ep = extract_token_after(trimmed, "public=").unwrap_or_default();
        rt.peers.entry(vip.clone()).or_insert_with(|| PeerStatus {
            vip,
            mode: "punching".to_string(),
            endpoint: ep,
            rtt_ms: None,
        });
    }

    if trimmed.contains("DIRECT TUNNEL ESTABLISHED") {
        if let Some(vip) = extract_token_after(trimmed, "vip=") {
            let ep = extract_parenthesized_after(trimmed, &format!("vip={}", vip))
                .unwrap_or_default();
            let entry = rt.peers.entry(vip.clone()).or_insert_with(|| PeerStatus {
                vip,
                mode: "direct".to_string(),
                endpoint: ep.clone(),
                rtt_ms: None,
            });
            entry.mode = "direct".to_string();
            if !ep.is_empty() {
                entry.endpoint = ep;
            }
        }
        rt.phase = "direct".to_string();
    }

    if trimmed.contains("RELAY TUNNEL ESTABLISHED") {
        if let Some(vip) = extract_token_after(trimmed, "vip=") {
            let entry = rt.peers.entry(vip.clone()).or_insert_with(|| PeerStatus {
                vip,
                mode: "relay".to_string(),
                endpoint: "加密中继兜底".to_string(),
                rtt_ms: None,
            });
            entry.mode = "relay".to_string();
            entry.endpoint = "加密中继兜底".to_string();
        }
        if rt.phase != "direct" {
            rt.phase = "relay".to_string();
        }
    }

    if trimmed.contains("UPGRADED vip=") && trimmed.contains("RELAY -> DIRECT") {
        if let Some(vip) = extract_token_after(trimmed, "UPGRADED vip=") {
            let ep =
                extract_parenthesized_after(trimmed, "RELAY -> DIRECT").unwrap_or_default();
            let entry = rt.peers.entry(vip.clone()).or_insert_with(|| PeerStatus {
                vip,
                mode: "direct".to_string(),
                endpoint: ep.clone(),
                rtt_ms: None,
            });
            entry.mode = "direct".to_string();
            if !ep.is_empty() {
                entry.endpoint = ep;
            }
        }
        rt.phase = "direct".to_string();
    }

    if trimmed.contains("encrypted pong #") {
        if let Some(vip) = extract_token_after(trimmed, "vip=") {
            if let Some(rtt) = extract_token_after(trimmed, "rtt=") {
                if let Some(peer) = rt.peers.get_mut(&vip) {
                    peer.rtt_ms = Some(rtt);
                }
            }
        }
    }

    if trimmed.contains("[signal] listening on") {
        rt.phase = "signal".to_string();
    }

    if trimmed.starts_with("ckck: error:") {
        rt.last_error = Some(trimmed.to_string());
        rt.phase = "error".to_string();
    }
}

fn extract_token_after(text: &str, needle: &str) -> Option<String> {
    let idx = text.find(needle)?;
    let rest = &text[idx + needle.len()..];
    let tok = rest
        .split(|c: char| c.is_whitespace() || c == ',' || c == ')' || c == '!')
        .next()?;
    if tok.is_empty() {
        None
    } else {
        Some(tok.to_string())
    }
}

fn extract_parenthesized_after(text: &str, anchor: &str) -> Option<String> {
    let idx = text.find(anchor)?;
    let rest = &text[idx + anchor.len()..];
    let open = rest.find('(')?;
    let after_open = &rest[open + 1..];
    let close = after_open.find(')')?;
    Some(after_open[..close].to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_mesh_direct_relay_and_upgrade_logs() {
        let mut rt = SharedRuntime::new();
        push_log_and_parse(
            &mut rt,
            "[p2p] signal observed our public NAT addr: 203.0.113.10:51234 (peers in room: 2, relay=available)".into(),
        );
        assert_eq!(rt.observed_addr, "203.0.113.10:51234");
        assert!(rt.relay_available);

        push_log_and_parse(
            &mut rt,
            "[p2p] === RELAY TUNNEL ESTABLISHED <-> vip=10.10.0.2 (E2E ChaCha20-Poly1305, mesh=1 peers) ===".into(),
        );
        assert_eq!(rt.phase, "relay");
        assert_eq!(rt.peers.get("10.10.0.2").unwrap().mode, "relay");

        push_log_and_parse(
            &mut rt,
            "[p2p] === UPGRADED vip=10.10.0.2 from RELAY -> DIRECT (198.51.100.42:60000)! ===".into(),
        );
        assert_eq!(rt.phase, "direct");
        assert_eq!(rt.peers.get("10.10.0.2").unwrap().mode, "direct");
        assert_eq!(
            rt.peers.get("10.10.0.2").unwrap().endpoint,
            "198.51.100.42:60000"
        );

        push_log_and_parse(
            &mut rt,
            "[p2p] direct encrypted pong #4 from vip=10.10.0.2 (198.51.100.42:60000) rtt=18.240ms".into(),
        );
        assert_eq!(
            rt.peers.get("10.10.0.2").unwrap().rtt_ms.as_deref(),
            Some("18.240ms")
        );
    }

    #[test]
    fn validates_ipv4_cidr_and_uptime() {
        assert!(is_valid_ipv4_cidr("10.10.0.1/24"));
        assert!(is_valid_ipv4_cidr("10.10.0.2"));
        assert!(!is_valid_ipv4_cidr("999.10.0.1/24"));
        assert!(!is_valid_ipv4_cidr("10.10.0.1/33"));
        assert_eq!(format_uptime(3661), "01:01:01");
    }
}
