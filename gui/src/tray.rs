//! 跨平台系统托盘（macOS 菜单栏 / Windows 通知区域）。
use tray_icon::menu::{CheckMenuItem, Menu, MenuEvent, MenuId, MenuItem, PredefinedMenuItem};
use tray_icon::{Icon, MouseButton, MouseButtonState, TrayIcon, TrayIconBuilder, TrayIconEvent};

const TRAY_PNG: &[u8] = include_bytes!("../icons/tray.png");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrayAction {
    ShowWindow,
    ToggleNetwork,
    CopyIp,
    ToggleAutostart,
    Quit,
}

pub struct AppTray {
    _tray: TrayIcon,
    id_show: MenuId,
    id_toggle_net: MenuId,
    id_copy_ip: MenuId,
    id_autostart: MenuId,
    id_quit: MenuId,
    item_status: MenuItem,
    item_toggle_net: MenuItem,
    item_autostart: CheckMenuItem,
}

impl AppTray {
    pub fn new(autostart_on: bool) -> Result<Self, String> {
        let icon = decode_tray_icon()?;
        let menu = Menu::new();

        let item_status = MenuItem::new("状态：未连接", false, None);
        let item_show = MenuItem::new("显示主窗口", true, None);
        let item_toggle_net = MenuItem::new("启动虚拟局域网", true, None);
        let item_copy_ip = MenuItem::new("复制虚拟 IP", true, None);
        let item_autostart = CheckMenuItem::new("开机自启", true, autostart_on, None);
        let item_quit = MenuItem::new("退出 ClickClick", true, None);

        let id_show = item_show.id().clone();
        let id_toggle_net = item_toggle_net.id().clone();
        let id_copy_ip = item_copy_ip.id().clone();
        let id_autostart = item_autostart.id().clone();
        let id_quit = item_quit.id().clone();

        menu.append(&item_status).map_err(|e| e.to_string())?;
        menu.append(&PredefinedMenuItem::separator())
            .map_err(|e| e.to_string())?;
        menu.append(&item_show).map_err(|e| e.to_string())?;
        menu.append(&item_toggle_net).map_err(|e| e.to_string())?;
        menu.append(&item_copy_ip).map_err(|e| e.to_string())?;
        menu.append(&PredefinedMenuItem::separator())
            .map_err(|e| e.to_string())?;
        menu.append(&item_autostart).map_err(|e| e.to_string())?;
        menu.append(&PredefinedMenuItem::separator())
            .map_err(|e| e.to_string())?;
        menu.append(&item_quit).map_err(|e| e.to_string())?;

        let tray = TrayIconBuilder::new()
            .with_menu(Box::new(menu))
            .with_tooltip("ClickClick · P2P 虚拟局域网")
            .with_icon(icon)
            .build()
            .map_err(|e| format!("初始化系统托盘失败: {e}"))?;

        Ok(Self {
            _tray: tray,
            id_show,
            id_toggle_net,
            id_copy_ip,
            id_autostart,
            id_quit,
            item_status,
            item_toggle_net,
            item_autostart,
        })
    }

    pub fn sync(&self, running: bool, phase: &str, vip: &str, peer_count: usize, autostart_on: bool) {
        let status_label = match (running, phase) {
            (false, _) => "状态：未连接".to_string(),
            (true, "direct") => format!("状态：P2P 直连 ({vip} · {peer_count} 节点)"),
            (true, "relay") => format!("状态：加密中继 ({vip} · {peer_count} 节点)"),
            (true, "signal") => "状态：信令服务器运行中".to_string(),
            (true, "error") => "状态：连接异常".to_string(),
            (true, _) => format!("状态：正在打洞连接 ({vip})..."),
        };
        self.item_status.set_text(status_label);
        self.item_toggle_net.set_text(if running {
            "断开虚拟局域网"
        } else {
            "启动虚拟局域网"
        });
        self.item_autostart.set_checked(autostart_on);
    }

    pub fn poll_actions(&self) -> Vec<TrayAction> {
        let mut actions = Vec::new();

        while let Ok(ev) = MenuEvent::receiver().try_recv() {
            if ev.id == self.id_show {
                actions.push(TrayAction::ShowWindow);
            } else if ev.id == self.id_toggle_net {
                actions.push(TrayAction::ToggleNetwork);
            } else if ev.id == self.id_copy_ip {
                actions.push(TrayAction::CopyIp);
            } else if ev.id == self.id_autostart {
                actions.push(TrayAction::ToggleAutostart);
            } else if ev.id == self.id_quit {
                actions.push(TrayAction::Quit);
            }
        }

        while let Ok(ev) = TrayIconEvent::receiver().try_recv() {
            match ev {
                TrayIconEvent::Click {
                    button: MouseButton::Left,
                    button_state: MouseButtonState::Up,
                    ..
                } if cfg!(target_os = "windows") => {
                    actions.push(TrayAction::ShowWindow);
                }
                TrayIconEvent::DoubleClick {
                    button: MouseButton::Left,
                    ..
                } => {
                    actions.push(TrayAction::ShowWindow);
                }
                _ => {}
            }
        }

        actions
    }
}

fn decode_tray_icon() -> Result<Icon, String> {
    let mut decoder = png::Decoder::new(std::io::Cursor::new(TRAY_PNG));
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut reader = decoder
        .read_info()
        .map_err(|e| format!("解析托盘图标失败: {e}"))?;
    let mut buf = vec![0; reader.output_buffer_size()];
    let info = reader
        .next_frame(&mut buf)
        .map_err(|e| format!("读取托盘图标帧失败: {e}"))?;
    let bytes = &buf[..info.buffer_size()];
    let rgba = match info.color_type {
        png::ColorType::Rgba => bytes.to_vec(),
        png::ColorType::Rgb => {
            let mut out = Vec::with_capacity((info.width * info.height * 4) as usize);
            for chunk in bytes.chunks_exact(3) {
                out.extend_from_slice(&[chunk[0], chunk[1], chunk[2], 255]);
            }
            out
        }
        png::ColorType::GrayscaleAlpha => {
            let mut out = Vec::with_capacity((info.width * info.height * 4) as usize);
            for chunk in bytes.chunks_exact(2) {
                out.extend_from_slice(&[chunk[0], chunk[0], chunk[0], chunk[1]]);
            }
            out
        }
        png::ColorType::Grayscale => {
            let mut out = Vec::with_capacity((info.width * info.height * 4) as usize);
            for &g in bytes {
                out.extend_from_slice(&[g, g, g, 255]);
            }
            out
        }
        other => return Err(format!("不支持的 PNG 颜色类型: {other:?}")),
    };
    Icon::from_rgba(rgba, info.width, info.height).map_err(|e| format!("创建托盘图标失败: {e}"))
}
