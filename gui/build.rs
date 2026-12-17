fn main() {
    #[cfg(target_os = "windows")]
    {
        // Note: cfg!(target_os) in build.rs is HOST os; use CARGO_CFG_TARGET_OS instead!
    }
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        embed_windows_resources();
    }
}

#[cfg(target_os = "windows")]
fn embed_windows_resources() {
    let mut res = winresource::WindowsResource::new();
    res.set_icon("icons/icon.ico");
    res.set_manifest(WINDOWS_MANIFEST);
    if let Err(e) = res.compile() {
        panic!("Failed to compile Windows resources: {e}");
    }
}

#[cfg(not(target_os = "windows"))]
fn embed_windows_resources() {
    // When cross-compiling from macOS to x86_64-pc-windows-msvc, compile the .rc
    // directly with llvm-rc so ClickClick.exe gets its icon + requireAdministrator manifest.
    let out_dir = std::env::var("OUT_DIR").expect("OUT_DIR not set");
    let manifest_path = format!("{out_dir}/ClickClick.exe.manifest");
    let rc_path = format!("{out_dir}/ClickClick.rc");
    let res_path = format!("{out_dir}/ClickClick.res");

    std::fs::write(&manifest_path, WINDOWS_MANIFEST).expect("write manifest");
    let icon_abs = std::fs::canonicalize("icons/icon.ico").expect("canonicalize icon.ico");
    let rc_content = format!(
        "1 ICON \"{}\"\n1 24 \"{}\"\n",
        icon_abs.display().to_string().replace('\\', "\\\\"),
        manifest_path.replace('\\', "\\\\"),
    );
    std::fs::write(&rc_path, rc_content).expect("write rc");

    let llvm_rc = if std::path::Path::new("/opt/homebrew/opt/llvm/bin/llvm-rc").exists() {
        "/opt/homebrew/opt/llvm/bin/llvm-rc"
    } else {
        "llvm-rc"
    };

    let status = std::process::Command::new(llvm_rc)
        .current_dir(&out_dir)
        .args(["/FO", "ClickClick.res", "ClickClick.rc"])
        .status()
        .expect("run llvm-rc");
    assert!(status.success(), "llvm-rc failed");
    println!("cargo:rustc-link-arg-bins={res_path}");
    println!("cargo:rerun-if-changed=icons/icon.ico");
}

const WINDOWS_MANIFEST: &str = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <assemblyIdentity version="0.3.0.0" processorArchitecture="*" name="shop.kregonia.clickclick" type="win32"/>
  <description>ClickClick P2P Virtual LAN</description>
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
    <security>
      <requestedPrivileges>
        <requestedExecutionLevel level="requireAdministrator" uiAccess="false"/>
      </requestedPrivileges>
    </security>
  </trustInfo>
  <application xmlns="urn:schemas-microsoft-com:asm.v3">
    <windowsSettings>
      <dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true/pm</dpiAware>
      <dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">PerMonitorV2, PerMonitor</dpiAwareness>
    </windowsSettings>
  </application>
</assembly>
"#;
