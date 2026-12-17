#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

//! ClickClick (ckck) 原生 GPUI 桌面客户端
//! - 纯 GPU 渲染（零 Electron / 零 WebView）
//! - 系统托盘常驻与后台运行（关闭窗口仅最小化至托盘，保持 P2P 虚拟局域网不断开）
//! - 跨平台开机自启（macOS LaunchAgent / Windows HKCU Run）

mod app;
mod autostart;
mod config;
mod design;
mod engine;
mod input;
mod tray;

use app::{ClickClickApp, SharedAppState};
use config::{load_persisted_config, load_prefs};
use engine::Engine;
use gpui::{
    px, size, App, Application, ClipboardItem, TitlebarOptions, WindowBounds, WindowHandle,
    WindowOptions, prelude::*,
};
use smol::Timer;
use std::cell::RefCell;
use std::rc::Rc;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use std::time::Duration;
use tray::{AppTray, TrayAction};

fn open_or_focus_window(
    cx: &mut App,
    slot: &Rc<RefCell<Option<WindowHandle<ClickClickApp>>>>,
    shared: &SharedAppState,
) {
    if let Some(handle) = *slot.borrow() {
        let ok = handle
            .update(cx, |app, window, cx| {
                app.sync_from_engine(cx);
                window.activate_window();
            })
            .is_ok();
        if ok {
            cx.activate(true);
            return;
        }
    }

    let shared_clone = shared.clone();
    let bounds = WindowBounds::centered(size(px(960.), px(660.)), cx);
    let opened = cx.open_window(
        WindowOptions {
            app_id: Some("shop.kregonia.clickclick".into()),
            titlebar: Some(TitlebarOptions {
                title: Some("ClickClick · P2P 虚拟局域网".into()),
                ..Default::default()
            }),
            window_bounds: Some(bounds),
            window_min_size: Some(size(px(780.), px(520.))),
            ..Default::default()
        },
        move |_, cx| cx.new(|cx| ClickClickApp::new(shared_clone, cx)),
    );

    if let Ok(handle) = opened {
        *slot.borrow_mut() = Some(handle);
        cx.activate(true);
    }
}

fn main() {
    let start_minimized = std::env::args().any(|a| a == "--minimized" || a == "--background");

    let initial_cfg = load_persisted_config();
    let initial_prefs = load_prefs();
    let autostart_on = autostart::is_enabled();

    let engine = Engine::new();
    if initial_prefs.auto_connect {
        if let Err(err) = engine.start(&initial_cfg) {
            engine.push_gui_log(format!("[gui] 启动自动连接跳过: {err}"));
        }
    }

    let shared = SharedAppState {
        engine: engine.clone(),
        config: Arc::new(Mutex::new(initial_cfg)),
        prefs: Arc::new(Mutex::new(initial_prefs.clone())),
        theme_pref: Arc::new(Mutex::new(initial_prefs.theme)),
        autostart_enabled: Arc::new(AtomicBool::new(autostart_on)),
    };

    let window_slot: Rc<RefCell<Option<WindowHandle<ClickClickApp>>>> =
        Rc::new(RefCell::new(None));

    let app = Application::new();
    // macOS 点击 Dock 图标时重新显示主窗口。
    {
        let slot = window_slot.clone();
        let sh = shared.clone();
        app.on_reopen(move |cx| {
            open_or_focus_window(cx, &slot, &sh);
        });
    }

    app.run(move |cx: &mut App| {
        // 后台常驻：关闭窗口时仅清理句柄，绝不退出进程或中断 ckck 隧道。
        {
            let slot = window_slot.clone();
            cx.on_window_closed(move |cx| {
                if cx.windows().is_empty() {
                    *slot.borrow_mut() = None;
                }
            })
            .detach();
        }

        // 在主线程事件循环启动后初始化原生系统托盘。
        let tray = match AppTray::new(autostart_on) {
            Ok(t) => Some(Rc::new(t)),
            Err(e) => {
                shared.engine.push_gui_log(format!("[gui] 托盘初始化提示: {e}"));
                None
            }
        };

        if !start_minimized || tray.is_none() {
            open_or_focus_window(cx, &window_slot, &shared);
        }

        // 轻量后台轮询：同步托盘菜单事件、ckck 实时日志刷新与主窗口状态。
        let slot_for_loop = window_slot.clone();
        let sh_for_loop = shared.clone();
        cx.spawn(async move |cx| {
            let mut last_rev: u64 = 0;
            let mut last_autostart = sh_for_loop.autostart_enabled.load(Ordering::Acquire);

            loop {
                Timer::after(Duration::from_millis(85)).await;

                let actions = tray
                    .as_ref()
                    .map(|t| t.poll_actions())
                    .unwrap_or_default();

                let cur_rev = sh_for_loop.engine.revision();
                let cur_autostart = sh_for_loop.autostart_enabled.load(Ordering::Acquire);
                let dirty = cur_rev != last_rev || cur_autostart != last_autostart;

                if dirty {
                    last_rev = cur_rev;
                    last_autostart = cur_autostart;
                    let snap = sh_for_loop.engine.snapshot();
                    let vip = sh_for_loop.config.lock().unwrap().virtual_ip_only();
                    if let Some(ref t) = tray {
                        t.sync(
                            snap.running,
                            &snap.phase,
                            &vip,
                            snap.peers.len(),
                            cur_autostart,
                        );
                    }
                    let _ = cx.update(|cx| {
                        if let Some(handle) = *slot_for_loop.borrow() {
                            let _ = handle.update(cx, |app, _, cx| {
                                app.sync_from_engine(cx);
                            });
                        }
                    });
                }

                for action in actions {
                    match action {
                        TrayAction::ShowWindow => {
                            let _ = cx.update(|cx| {
                                open_or_focus_window(cx, &slot_for_loop, &sh_for_loop);
                            });
                        }
                        TrayAction::ToggleNetwork => {
                            if sh_for_loop.engine.is_running() {
                                sh_for_loop.engine.stop();
                            } else {
                                let cfg = sh_for_loop.config.lock().unwrap().clone();
                                if let Err(err) = sh_for_loop.engine.start(&cfg) {
                                    sh_for_loop
                                        .engine
                                        .push_gui_log(format!("[gui] 启动失败: {err}"));
                                    let _ = cx.update(|cx| {
                                        open_or_focus_window(cx, &slot_for_loop, &sh_for_loop);
                                    });
                                }
                            }
                        }
                        TrayAction::CopyIp => {
                            let vip = sh_for_loop.config.lock().unwrap().virtual_ip_only();
                            let _ = cx.update(|cx| {
                                cx.write_to_clipboard(ClipboardItem::new_string(vip));
                            });
                        }
                        TrayAction::ToggleAutostart => {
                            let next = !sh_for_loop.autostart_enabled.load(Ordering::Acquire);
                            if autostart::set_enabled(next).is_ok() {
                                sh_for_loop
                                    .autostart_enabled
                                    .store(next, Ordering::Release);
                                sh_for_loop.engine.push_gui_log(if next {
                                    "[gui] 已通过托盘开启开机自启"
                                } else {
                                    "[gui] 已通过托盘关闭开机自启"
                                });
                            }
                        }
                        TrayAction::Quit => {
                            sh_for_loop.engine.stop();
                            let _ = cx.update(|cx| cx.quit());
                            return;
                        }
                    }
                }
            }
        })
        .detach();
    });
}
