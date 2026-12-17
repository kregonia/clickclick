//! 跨平台开机自启管理（macOS LaunchAgent / Windows HKCU Run / Linux autostart）。
#[cfg(not(target_os = "windows"))]
use std::path::PathBuf;

#[cfg(target_os = "macos")]
const MACOS_LABEL: &str = "shop.kregonia.clickclick";

#[cfg(target_os = "macos")]
fn plist_path() -> Option<PathBuf> {
    let home = std::env::var("HOME").ok()?;
    Some(
        PathBuf::from(home)
            .join("Library")
            .join("LaunchAgents")
            .join(format!("{MACOS_LABEL}.plist")),
    )
}

#[cfg(target_os = "macos")]
fn preferred_exe_path() -> Result<PathBuf, String> {
    let installed = PathBuf::from("/Applications/ClickClick.app/Contents/MacOS/ClickClick");
    if installed.is_file() {
        return Ok(installed);
    }
    std::env::current_exe().map_err(|e| format!("无法获取当前程序路径: {e}"))
}

#[cfg(target_os = "macos")]
pub fn is_enabled() -> bool {
    plist_path().is_some_and(|p| p.is_file())
}

#[cfg(target_os = "macos")]
pub fn set_enabled(enable: bool) -> Result<(), String> {
    let path = plist_path().ok_or_else(|| "无法定位 ~/Library/LaunchAgents".to_string())?;
    if !enable {
        if path.exists() {
            std::fs::remove_file(&path).map_err(|e| format!("移除开机自启配置失败: {e}"))?;
        }
        return Ok(());
    }

    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("创建 LaunchAgents 目录失败: {e}"))?;
    }
    let exe = preferred_exe_path()?;
    let exe_str = exe
        .to_string_lossy()
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;");

    let plist = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>{MACOS_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>{exe_str}</string>
    <string>--minimized</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
</dict>
</plist>
"#
    );
    std::fs::write(&path, plist).map_err(|e| format!("写入开机自启配置失败: {e}"))
}

#[cfg(target_os = "windows")]
const WIN_RUN_KEY: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Run";
#[cfg(target_os = "windows")]
const WIN_VALUE_NAME: &str = "ClickClick";
#[cfg(target_os = "windows")]
const CREATE_NO_WINDOW: u32 = 0x08000000;

#[cfg(target_os = "windows")]
pub fn is_enabled() -> bool {
    use std::os::windows::process::CommandExt;
    use std::process::Command;

    Command::new("reg.exe")
        .args(["query", WIN_RUN_KEY, "/v", WIN_VALUE_NAME])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .is_ok_and(|o| o.status.success())
}

#[cfg(target_os = "windows")]
pub fn set_enabled(enable: bool) -> Result<(), String> {
    use std::os::windows::process::CommandExt;
    use std::process::Command;

    if !enable {
        let out = Command::new("reg.exe")
            .args(["delete", WIN_RUN_KEY, "/v", WIN_VALUE_NAME, "/f"])
            .creation_flags(CREATE_NO_WINDOW)
            .output()
            .map_err(|e| format!("调用 reg.exe 失败: {e}"))?;
        if out.status.success() || !is_enabled() {
            return Ok(());
        }
        return Err(String::from_utf8_lossy(&out.stderr).trim().to_string());
    }

    let exe = std::env::current_exe().map_err(|e| format!("无法获取程序路径: {e}"))?;
    let cmd_val = format!("\"{}\" --minimized", exe.display());
    let out = Command::new("reg.exe")
        .args([
            "add",
            WIN_RUN_KEY,
            "/v",
            WIN_VALUE_NAME,
            "/t",
            "REG_SZ",
            "/d",
            &cmd_val,
            "/f",
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map_err(|e| format!("写入注册表失败: {e}"))?;

    if out.status.success() {
        Ok(())
    } else {
        Err(format!(
            "写入开机自启注册表失败: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ))
    }
}

#[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
fn desktop_path() -> Option<PathBuf> {
    let home = std::env::var("HOME").ok()?;
    Some(
        PathBuf::from(home)
            .join(".config")
            .join("autostart")
            .join("clickclick.desktop"),
    )
}

#[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
pub fn is_enabled() -> bool {
    desktop_path().is_some_and(|p| p.is_file())
}

#[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
pub fn set_enabled(enable: bool) -> Result<(), String> {
    let path = desktop_path().ok_or_else(|| "无法定位 ~/.config/autostart".to_string())?;
    if !enable {
        if path.exists() {
            std::fs::remove_file(&path).map_err(|e| format!("删除 autostart 失败: {e}"))?;
        }
        return Ok(());
    }
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("创建 autostart 目录失败: {e}"))?;
    }
    let exe = std::env::current_exe().map_err(|e| format!("无法获取程序路径: {e}"))?;
    let body = format!(
        "[Desktop Entry]\nType=Application\nName=ClickClick\nExec=\"{}\" --minimized\nX-GNOME-Autostart-enabled=true\n",
        exe.display()
    );
    std::fs::write(&path, body).map_err(|e| format!("写入 autostart 失败: {e}"))
}
