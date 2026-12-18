//! ClickClick 主界面（纯原生 GPUI，Material Design 3 浅蓝 × 樱花粉 × 薄荷绿）。
//! 支持：一键房间邀请码（ckck://）、多房间方案切换、环境自检诊断、实时运行时长与全局快捷键。
use crate::autostart;
use crate::config::{
    delete_profile, list_profiles, load_profile, save_persisted_config, save_prefs, save_profile,
    GuiConfig, GuiPrefs, ThemePref,
};
use crate::design::*;
use crate::engine::{format_uptime, DiagItem, DiagLevel, Engine, RuntimeSnapshot};
use crate::input::TextInput;
use crate::invite::{decode_invite, encode_invite};
use gpui::{
    actions, div, prelude::*, px, rgb, App, ClipboardItem, Context, Div, Entity, FocusHandle,
    FontWeight, KeyBinding, SharedString, Window,
};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};

actions!(
    clickclick_app,
    [
        HideToTray,
        SaveConfig,
        CopyLocalIp,
        NavOverview,
        NavConfig,
        NavGames,
        NavLogs
    ]
);

pub fn bindings(cx: &mut App) {
    let mod_key = if cfg!(target_os = "macos") {
        "cmd"
    } else {
        "ctrl"
    };
    cx.bind_keys([
        KeyBinding::new(&format!("{mod_key}-w"), HideToTray, None),
        KeyBinding::new(&format!("{mod_key}-s"), SaveConfig, None),
        KeyBinding::new(&format!("{mod_key}-shift-c"), CopyLocalIp, None),
        KeyBinding::new(&format!("{mod_key}-1"), NavOverview, None),
        KeyBinding::new(&format!("{mod_key}-2"), NavConfig, None),
        KeyBinding::new(&format!("{mod_key}-3"), NavGames, None),
        KeyBinding::new(&format!("{mod_key}-4"), NavLogs, None),
    ]);
}

#[derive(Clone)]
pub struct SharedAppState {
    pub engine: Engine,
    pub config: Arc<Mutex<GuiConfig>>,
    pub prefs: Arc<Mutex<GuiPrefs>>,
    pub theme_pref: Arc<Mutex<ThemePref>>,
    pub autostart_enabled: Arc<AtomicBool>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Page {
    Overview,
    Config,
    Games,
    Logs,
}

impl Page {
    fn title(self) -> &'static str {
        match self {
            Self::Overview => "联机总览",
            Self::Config => "房间与配置",
            Self::Games => "游戏联机助手",
            Self::Logs => "实时日志",
        }
    }

    fn tag(self) -> &'static str {
        match self {
            Self::Overview => "LAN",
            Self::Config => "CFG",
            Self::Games => "GAME",
            Self::Logs => "LOG",
        }
    }

    fn id(self) -> &'static str {
        match self {
            Self::Overview => "nav-overview",
            Self::Config => "nav-config",
            Self::Games => "nav-games",
            Self::Logs => "nav-logs",
        }
    }
}

pub struct ClickClickApp {
    shared: SharedAppState,
    root_focus: FocusHandle,
    page: Page,
    snap: RuntimeSnapshot,
    last_rev: u64,
    toast: Option<(String, bool)>,
    profiles: Vec<String>,
    diagnostics: Option<Vec<DiagItem>>,
    // Form inputs
    in_room: Entity<TextInput>,
    in_secret: Entity<TextInput>,
    in_ip: Entity<TextInput>,
    in_signal: Entity<TextInput>,
    in_relay: Entity<TextInput>,
    in_direct: Entity<TextInput>,
    in_mtu: Entity<TextInput>,
    in_keepalive: Entity<TextInput>,
    in_relay_fallback: Entity<TextInput>,
    in_direct_probe: Entity<TextInput>,
    in_signal_listen: Entity<TextInput>,
    in_signal_ttl: Entity<TextInput>,
}

impl ClickClickApp {
    pub fn new(shared: SharedAppState, cx: &mut Context<Self>) -> Self {
        let cfg = shared.config.lock().unwrap().clone();
        let tp = shared.theme_pref.clone();
        let snap = shared.engine.snapshot();
        let last_rev = shared.engine.revision();
        let profiles = list_profiles();

        let in_room = cx.new(|cx| {
            TextInput::new(
                "in-room",
                cfg.room.clone(),
                "例如：mc-weekend",
                false,
                false,
                tp.clone(),
                cx,
            )
        });
        let in_secret = cx.new(|cx| {
            TextInput::new(
                "in-secret",
                cfg.secret.clone(),
                "点击右侧生成 64 位共享密钥，或粘贴好友邀请码",
                true,
                true,
                tp.clone(),
                cx,
            )
        });
        let in_ip = cx.new(|cx| {
            TextInput::new(
                "in-ip",
                cfg.ip.clone(),
                "例如：10.10.0.1/24",
                true,
                false,
                tp.clone(),
                cx,
            )
        });
        let in_signal = cx.new(|cx| {
            TextInput::new(
                "in-signal",
                cfg.signal.clone(),
                "例如：signal.example.com:9876",
                true,
                false,
                tp.clone(),
                cx,
            )
        });
        let in_relay = cx.new(|cx| {
            TextInput::new(
                "in-relay",
                cfg.relay.clone(),
                "可选：独立中继地址（留空默认复用信令）",
                true,
                false,
                tp.clone(),
                cx,
            )
        });
        let in_direct = cx.new(|cx| {
            TextInput::new(
                "in-direct",
                cfg.direct.clone(),
                "可选：无信令直连对端公网 ip:port",
                true,
                false,
                tp.clone(),
                cx,
            )
        });
        let in_mtu = cx.new(|cx| {
            TextInput::new(
                "in-mtu",
                cfg.mtu.to_string(),
                "1380",
                true,
                false,
                tp.clone(),
                cx,
            )
        });
        let in_keepalive = cx.new(|cx| {
            TextInput::new(
                "in-keepalive",
                cfg.keepalive.to_string(),
                "10",
                true,
                false,
                tp.clone(),
                cx,
            )
        });
        let in_relay_fallback = cx.new(|cx| {
            TextInput::new(
                "in-relay-fallback",
                cfg.relay_fallback_ms.to_string(),
                "3000",
                true,
                false,
                tp.clone(),
                cx,
            )
        });
        let in_direct_probe = cx.new(|cx| {
            TextInput::new(
                "in-direct-probe",
                cfg.direct_probe_sec.to_string(),
                "5",
                true,
                false,
                tp.clone(),
                cx,
            )
        });
        let in_signal_listen = cx.new(|cx| {
            TextInput::new(
                "in-signal-listen",
                cfg.signal_listen.clone(),
                "0.0.0.0:9876",
                true,
                false,
                tp.clone(),
                cx,
            )
        });
        let in_signal_ttl = cx.new(|cx| {
            TextInput::new(
                "in-signal-ttl",
                cfg.signal_ttl.to_string(),
                "60",
                true,
                false,
                tp,
                cx,
            )
        });

        Self {
            shared,
            root_focus: cx.focus_handle(),
            page: Page::Overview,
            snap,
            last_rev,
            toast: None,
            profiles,
            diagnostics: None,
            in_room,
            in_secret,
            in_ip,
            in_signal,
            in_relay,
            in_direct,
            in_mtu,
            in_keepalive,
            in_relay_fallback,
            in_direct_probe,
            in_signal_listen,
            in_signal_ttl,
        }
    }

    pub fn sync_from_engine(&mut self, cx: &mut Context<Self>) {
        let rev = self.shared.engine.revision();
        if rev != self.last_rev {
            self.last_rev = rev;
            self.snap = self.shared.engine.snapshot();
            cx.notify();
        }
    }

    pub fn tick_uptime(&mut self, cx: &mut Context<Self>) {
        if self.snap.running {
            self.snap = self.shared.engine.snapshot();
            cx.notify();
        }
    }

    fn theme(&self, window: &Window) -> Theme {
        let pref = *self.shared.theme_pref.lock().unwrap();
        match pref {
            ThemePref::Light => Theme::LIGHT,
            ThemePref::Dark => Theme::DARK,
            ThemePref::System => Theme::system(window.appearance()),
        }
    }

    fn set_toast(&mut self, msg: impl Into<String>, is_error: bool, cx: &mut Context<Self>) {
        self.toast = Some((msg.into(), is_error));
        cx.notify();
    }

    fn collect_config(&self, cx: &Context<Self>) -> GuiConfig {
        let mut cfg = self.shared.config.lock().unwrap().clone();
        cfg.room = self.in_room.read(cx).value().trim().to_string();
        cfg.secret = self.in_secret.read(cx).value().trim().to_string();
        cfg.ip = self.in_ip.read(cx).value().trim().to_string();
        cfg.signal = self.in_signal.read(cx).value().trim().to_string();
        cfg.relay = self.in_relay.read(cx).value().trim().to_string();
        cfg.direct = self.in_direct.read(cx).value().trim().to_string();
        if let Ok(v) = self.in_mtu.read(cx).value().trim().parse() {
            cfg.mtu = v;
        }
        if let Ok(v) = self.in_keepalive.read(cx).value().trim().parse() {
            cfg.keepalive = v;
        }
        if let Ok(v) = self.in_relay_fallback.read(cx).value().trim().parse() {
            cfg.relay_fallback_ms = v;
        }
        if let Ok(v) = self.in_direct_probe.read(cx).value().trim().parse() {
            cfg.direct_probe_sec = v;
        }
        cfg.signal_listen = self.in_signal_listen.read(cx).value().trim().to_string();
        if let Ok(v) = self.in_signal_ttl.read(cx).value().trim().parse() {
            cfg.signal_ttl = v;
        }
        *self.shared.config.lock().unwrap() = cfg.clone();
        cfg
    }

    fn apply_config_to_inputs(&mut self, cfg: &GuiConfig, cx: &mut Context<Self>) {
        *self.shared.config.lock().unwrap() = cfg.clone();
        self.in_room.update(cx, |i, cx| i.set_value(&cfg.room, cx));
        self.in_secret
            .update(cx, |i, cx| i.set_value(&cfg.secret, cx));
        self.in_ip.update(cx, |i, cx| i.set_value(&cfg.ip, cx));
        self.in_signal
            .update(cx, |i, cx| i.set_value(&cfg.signal, cx));
        self.in_relay
            .update(cx, |i, cx| i.set_value(&cfg.relay, cx));
        self.in_direct
            .update(cx, |i, cx| i.set_value(&cfg.direct, cx));
        self.in_mtu
            .update(cx, |i, cx| i.set_value(cfg.mtu.to_string(), cx));
        self.in_keepalive
            .update(cx, |i, cx| i.set_value(cfg.keepalive.to_string(), cx));
        self.in_relay_fallback.update(cx, |i, cx| {
            i.set_value(cfg.relay_fallback_ms.to_string(), cx)
        });
        self.in_direct_probe.update(cx, |i, cx| {
            i.set_value(cfg.direct_probe_sec.to_string(), cx)
        });
        self.in_signal_listen
            .update(cx, |i, cx| i.set_value(&cfg.signal_listen, cx));
        self.in_signal_ttl
            .update(cx, |i, cx| i.set_value(cfg.signal_ttl.to_string(), cx));
        cx.notify();
    }

    fn copy_text(&mut self, text: String, label: &str, cx: &mut Context<Self>) {
        cx.write_to_clipboard(ClipboardItem::new_string(text));
        self.set_toast(format!("已复制：{label}"), false, cx);
    }

    fn save_current_config(&mut self, cx: &mut Context<Self>) {
        let cfg = self.collect_config(cx);
        match save_persisted_config(&cfg) {
            Ok(path) => {
                self.set_toast(format!("配置已保存至 {}", path.display()), false, cx);
            }
            Err(e) => self.set_toast(e, true, cx),
        }
    }

    fn copy_invite_link(&mut self, cx: &mut Context<Self>) {
        let cfg = self.collect_config(cx);
        match encode_invite(&cfg) {
            Ok(link) => {
                cx.write_to_clipboard(ClipboardItem::new_string(link));
                self.set_toast(
                    "已复制好友邀请码（ckck://），直接发到微信/QQ，好友点击「粘贴邀请码加入」即可避开 IP 冲突一键入房",
                    false,
                    cx,
                );
            }
            Err(e) => self.set_toast(format!("无法生成邀请码：{e}"), true, cx),
        }
    }

    fn import_from_clipboard(&mut self, cx: &mut Context<Self>) {
        let Some(item) = cx.read_from_clipboard() else {
            self.set_toast("剪贴板为空，请先复制好友发来的 ckck:// 邀请码或 ckck.toml", true, cx);
            return;
        };
        let Some(text) = item.text() else {
            self.set_toast("剪贴板中没有文本内容", true, cx);
            return;
        };

        if text.contains("ckck://v1/") {
            match decode_invite(&text) {
                Ok(inv) => {
                    let base = self.collect_config(cx);
                    let next_cfg = inv.apply_to(&base);
                    let _ = save_persisted_config(&next_cfg);
                    if let Ok(saved_name) = save_profile(&next_cfg.room, &next_cfg) {
                        self.profiles = list_profiles();
                        let mut p = self.shared.prefs.lock().unwrap();
                        p.active_profile = saved_name;
                        let _ = save_prefs(&p);
                    }
                    self.apply_config_to_inputs(&next_cfg, cx);
                    self.set_toast(
                        format!(
                            "已载入房间「{}」，并自动为你分配不冲突 IP：{}！现在直接点「一键启动组网」即可",
                            next_cfg.room, next_cfg.ip
                        ),
                        false,
                        cx,
                    );
                }
                Err(e) => self.set_toast(format!("解析邀请码失败：{e}"), true, cx),
            }
            return;
        }

        match GuiConfig::from_toml(&text) {
            Ok(parsed) => {
                let _ = save_persisted_config(&parsed);
                self.apply_config_to_inputs(&parsed, cx);
                self.set_toast(
                    "已导入 ckck.toml 配置（如与房主共用，记得把本机虚拟 IP 改为 .2 / .3 等不冲突地址）",
                    false,
                    cx,
                );
            }
            Err(e) => self.set_toast(
                format!("剪贴板既非 ckck:// 邀请码也非有效 TOML：{e}"),
                true,
                cx,
            ),
        }
    }

    fn save_as_profile(&mut self, cx: &mut Context<Self>) {
        let cfg = self.collect_config(cx);
        let name = if cfg.room.trim().is_empty() {
            "默认房间".to_string()
        } else {
            cfg.room.clone()
        };
        match save_profile(&name, &cfg) {
            Ok(saved) => {
                let _ = save_persisted_config(&cfg);
                self.profiles = list_profiles();
                {
                    let mut p = self.shared.prefs.lock().unwrap();
                    p.active_profile = saved.clone();
                    let _ = save_prefs(&p);
                }
                self.set_toast(format!("已将当前房间保存为方案「{saved}」"), false, cx);
            }
            Err(e) => self.set_toast(e, true, cx),
        }
    }

    fn switch_profile(&mut self, name: String, cx: &mut Context<Self>) {
        match load_profile(&name) {
            Ok(cfg) => {
                let _ = save_persisted_config(&cfg);
                {
                    let mut p = self.shared.prefs.lock().unwrap();
                    p.active_profile = name.clone();
                    let _ = save_prefs(&p);
                }
                self.apply_config_to_inputs(&cfg, cx);
                self.set_toast(
                    format!("已切换至方案「{name}」（虚拟 IP：{}）", cfg.ip),
                    false,
                    cx,
                );
            }
            Err(e) => self.set_toast(e, true, cx),
        }
    }

    fn remove_active_profile(&mut self, cx: &mut Context<Self>) {
        let active = self.shared.prefs.lock().unwrap().active_profile.clone();
        if let Err(e) = delete_profile(&active) {
            self.set_toast(e, true, cx);
            return;
        }
        self.profiles = list_profiles();
        self.set_toast(format!("已删除方案「{active}」"), false, cx);
    }

    fn run_diag(&mut self, cx: &mut Context<Self>) {
        let cfg = self.collect_config(cx);
        let report = self.shared.engine.run_diagnostics(&cfg);
        let all_ok = report.iter().all(|i| i.level == DiagLevel::Ok);
        self.diagnostics = Some(report);
        self.set_toast(
            if all_ok {
                "环境与网络自检全部通过，随时可以发车！"
            } else {
                "自检发现待完善项，请查看下方检测结果提示"
            },
            !all_ok,
            cx,
        );
    }

    fn toggle_connection(&mut self, cx: &mut Context<Self>) {
        if self.snap.running {
            self.shared.engine.stop();
            self.snap = self.shared.engine.snapshot();
            self.set_toast("已断开虚拟局域网连接", false, cx);
        } else {
            let cfg = self.collect_config(cx);
            match self.shared.engine.start(&cfg) {
                Ok(()) => {
                    self.snap = self.shared.engine.snapshot();
                    self.set_toast("虚拟局域网已启动（关闭窗口可自动驻留系统托盘）", false, cx);
                }
                Err(e) => {
                    self.snap = self.shared.engine.snapshot();
                    self.set_toast(e, true, cx);
                }
            }
        }
    }

    fn toggle_autostart(&mut self, cx: &mut Context<Self>) {
        let next = !self.shared.autostart_enabled.load(Ordering::Acquire);
        match autostart::set_enabled(next) {
            Ok(()) => {
                self.shared.autostart_enabled.store(next, Ordering::Release);
                self.set_toast(
                    if next {
                        "已开启开机自启（开机静默驻留系统托盘）"
                    } else {
                        "已关闭开机自启"
                    },
                    false,
                    cx,
                );
            }
            Err(e) => self.set_toast(e, true, cx),
        }
    }

    fn set_theme_pref(&mut self, pref: ThemePref, cx: &mut Context<Self>) {
        *self.shared.theme_pref.lock().unwrap() = pref;
        {
            let mut p = self.shared.prefs.lock().unwrap();
            p.theme = pref;
            let _ = save_prefs(&p);
        }
        cx.notify();
    }

    fn render_sidebar(&self, t: Theme, cx: &mut Context<Self>) -> Div {
        let (status_label, status_dot, status_bg, status_fg) =
            match (self.snap.running, self.snap.phase.as_str()) {
                (false, _) => ("未连接", t.muted, t.control, t.muted),
                (true, "direct") => ("P2P 直连中", t.green, t.green_tint, t.on_green_tint),
                (true, "relay") => ("加密中继中", t.pink, t.pink_tint, t.on_pink_tint),
                (true, "signal") => ("信令运行中", t.accent, t.tint, t.on_tint),
                (true, "error") => ("连接异常", t.warn, t.warn_tint, t.warn),
                (true, _) => ("正在打洞...", t.accent, t.tint, t.on_tint),
            };

        let cur_theme = *self.shared.theme_pref.lock().unwrap();
        let autostart_on = self.shared.autostart_enabled.load(Ordering::Acquire);
        let active_profile = self.shared.prefs.lock().unwrap().active_profile.clone();

        let mut nav = col().gap(px(4.));
        for page in [Page::Overview, Page::Config, Page::Games, Page::Logs] {
            let active = self.page == page;
            nav = nav.child(
                hot(page.id(), t)
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(10.))
                    .h(px(38.))
                    .px(px(12.))
                    .rounded(px(12.))
                    .bg(rgb(if active { t.tint } else { t.rail }))
                    .when(!active, |s| s.hover(move |s| s.bg(rgb(t.hover))))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .w(px(38.))
                            .h(px(20.))
                            .rounded_full()
                            .bg(rgb(if active { t.accent } else { t.control }))
                            .child(
                                strong(
                                    page.tag(),
                                    10.,
                                    if active { t.on_accent } else { t.muted },
                                )
                                .font_family(mono_font()),
                            ),
                    )
                    .child(strong(
                        page.title(),
                        13.,
                        if active { t.on_tint } else { t.ink },
                    ))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.page = page;
                        cx.notify();
                    })),
            );
        }

        let shortcut_hint = if cfg!(target_os = "macos") {
            "⌘W 收起托盘 · ⌘S 保存"
        } else {
            "Ctrl+W 托盘 · Ctrl+S 保存"
        };

        col()
            .flex_none()
            .w(px(218.))
            .h_full()
            .bg(rgb(t.rail))
            .border_r_1()
            .border_color(rgb(t.line))
            .p(px(16.))
            .justify_between()
            .child(
                col()
                    .gap(px(14.))
                    .child(
                        col()
                            .gap(px(8.))
                            .child(
                                row()
                                    .gap(px(10.))
                                    .child(
                                        div()
                                            .flex()
                                            .items_center()
                                            .justify_center()
                                            .size(px(36.))
                                            .rounded(px(12.))
                                            .bg(rgb(t.accent))
                                            .child(
                                                strong("CK", 13.5, t.on_accent)
                                                    .font_family(mono_font()),
                                            ),
                                    )
                                    .child(
                                        col()
                                            .child(strong("ClickClick", 15.5, t.ink))
                                            .child(text(
                                                format!("方案 · {active_profile}"),
                                                11.,
                                                t.muted,
                                            )),
                                    ),
                            )
                            .child(
                                row()
                                    .justify_between()
                                    .px(px(10.))
                                    .py(px(5.))
                                    .rounded_full()
                                    .bg(rgb(status_bg))
                                    .child(
                                        row()
                                            .gap(px(7.))
                                            .child(dot(status_dot))
                                            .child(strong(status_label, 12., status_fg)),
                                    )
                                    .when(self.snap.running, |s| {
                                        s.child(mono(
                                            format_uptime(self.snap.uptime_secs),
                                            11.,
                                            status_fg,
                                        ))
                                    }),
                            ),
                    )
                    .child(nav),
            )
            .child(
                col()
                    .gap(px(9.))
                    .child(
                        cluster(t)
                            .w_full()
                            .justify_between()
                            .child(segment(
                                "theme-sys",
                                "跟随",
                                cur_theme == ThemePref::System,
                                t,
                                cx.listener(|this, _, _, cx| {
                                    this.set_theme_pref(ThemePref::System, cx)
                                }),
                            ))
                            .child(segment(
                                "theme-light",
                                "浅色",
                                cur_theme == ThemePref::Light,
                                t,
                                cx.listener(|this, _, _, cx| {
                                    this.set_theme_pref(ThemePref::Light, cx)
                                }),
                            ))
                            .child(segment(
                                "theme-dark",
                                "深色",
                                cur_theme == ThemePref::Dark,
                                t,
                                cx.listener(|this, _, _, cx| {
                                    this.set_theme_pref(ThemePref::Dark, cx)
                                }),
                            )),
                    )
                    .child(
                        button(
                            "btn-hide-tray",
                            "收起到系统托盘",
                            false,
                            t,
                            cx.listener(|_, _, window, _| {
                                window.remove_window();
                            }),
                        )
                        .w_full(),
                    )
                    .child(
                        col()
                            .gap(px(2.))
                            .px(px(4.))
                            .child(text(
                                if autostart_on {
                                    "开机自启：已开启"
                                } else {
                                    "开机自启：未开启"
                                },
                                11.,
                                if autostart_on { t.green } else { t.muted },
                            ))
                            .child(mono(
                                format!("核心: {}", self.snap.ckck_version),
                                10.5,
                                t.muted,
                            ))
                            .child(text(shortcut_hint, 10.5, t.muted)),
                    ),
            )
    }

    fn render_overview(&self, t: Theme, cx: &mut Context<Self>) -> Div {
        let cfg = self.shared.config.lock().unwrap().clone();
        let vip = cfg.virtual_ip_only();
        let running = self.snap.running;

        let status_summary = match (running, self.snap.phase.as_str()) {
            (false, _) => "点击右侧一键启动，或直接粘贴好友发来的 ckck:// 邀请码秒进同一虚拟局域网。",
            (true, "direct") => "已建立点对点 ChaCha20-Poly1305 加密直连隧道，关闭窗口将保持后台运行。",
            (true, "relay") => "已通过零知识加密中继连通，后台每 5 秒持续探测并自动升级回直连。",
            (true, "signal") => "自建信令与中继节点正在运行，好友填入公网地址即可加入房间。",
            (true, "error") => "核心进程报告错误，请点击下方查看日志或运行一键自检。",
            (true, _) => "正在联系信令服务器交换公网端点并执行 NAT UDP 打洞...",
        };

        let mut hero = card_pad(t)
            .child(
                row()
                    .justify_between()
                    .gap(px(14.))
                    .child(
                        col()
                            .flex_1()
                            .min_w_0()
                            .gap(px(4.))
                            .child(
                                row()
                                    .gap(px(8.))
                                    .child(strong(
                                        if cfg.mode == "signal" {
                                            "信令服务器模式"
                                        } else {
                                            "Mesh 虚拟局域网"
                                        },
                                        17.,
                                        t.ink,
                                    ))
                                    .child(badge(
                                        format!("房间 {}", cfg.room),
                                        t.tint,
                                        t.on_tint,
                                    ))
                                    .when(running, |s| {
                                        s.child(badge(
                                            format!("已运行 {}", format_uptime(self.snap.uptime_secs)),
                                            t.green_tint,
                                            t.on_green_tint,
                                        ))
                                    }),
                            )
                            .child(text(status_summary, 12.5, t.muted)),
                    )
                    .child(if running {
                        danger_button(
                            "hero-stop",
                            "断开连接",
                            t,
                            cx.listener(|this, _, _, cx| this.toggle_connection(cx)),
                        )
                        .h(px(40.))
                        .px(px(20.))
                    } else {
                        button(
                            "hero-start",
                            "一键启动组网",
                            true,
                            t,
                            cx.listener(|this, _, _, cx| this.toggle_connection(cx)),
                        )
                        .h(px(40.))
                        .px(px(20.))
                    }),
            )
            .child(
                row()
                    .justify_between()
                    .gap(px(8.))
                    .px(px(12.))
                    .py(px(9.))
                    .rounded(px(12.))
                    .bg(rgb(t.paper))
                    .border_1()
                    .border_color(rgb(t.line))
                    .child(
                        row()
                            .gap(px(8.))
                            .child(badge("好友秒进", t.pink_tint, t.on_pink_tint))
                            .child(text(
                                "邀请码自动帮好友顺延虚拟 IP（如 .1 → .2），免手填免冲突",
                                12.,
                                t.muted,
                            )),
                    )
                    .child(
                        row()
                            .gap(px(6.))
                            .child(mini_pill(
                                "ov-copy-invite",
                                "复制好友邀请码",
                                true,
                                t,
                                cx.listener(|this, _, _, cx| this.copy_invite_link(cx)),
                            ))
                            .child(mini_pill(
                                "ov-paste-invite",
                                "粘贴邀请码加入",
                                false,
                                t,
                                cx.listener(|this, _, _, cx| this.import_from_clipboard(cx)),
                            ))
                            .child(mini_pill(
                                "ov-run-diag",
                                "环境自检",
                                false,
                                t,
                                cx.listener(|this, _, _, cx| this.run_diag(cx)),
                            )),
                    ),
            )
            .child(
                row()
                    .gap(px(12.))
                    .child(self.metric_box(
                        "本机虚拟 IP",
                        vip.clone(),
                        Some(("复制 IP", vip.clone())),
                        t.tint,
                        t.on_tint,
                        t,
                        cx,
                    ))
                    .child(self.metric_box(
                        "公网 NAT 地址",
                        if self.snap.observed_addr.is_empty() {
                            "连接后自动探测".to_string()
                        } else {
                            self.snap.observed_addr.clone()
                        },
                        None,
                        t.pink_tint,
                        t.on_pink_tint,
                        t,
                        cx,
                    ))
                    .child(self.metric_box(
                        "在线 Mesh 节点",
                        format!("{} 台", self.snap.peers.len()),
                        None,
                        t.green_tint,
                        t.on_green_tint,
                        t,
                        cx,
                    )),
            );

        if let Some(ref err) = self.snap.last_error {
            hero = hero.child(
                row()
                    .justify_between()
                    .px(px(12.))
                    .py(px(8.))
                    .rounded(px(10.))
                    .bg(rgb(t.warn_tint))
                    .child(mono(err.clone(), 11.5, t.warn))
                    .child(mini_pill(
                        "err-go-logs",
                        "查看日志 →",
                        false,
                        t,
                        cx.listener(|this, _, _, cx| {
                            this.page = Page::Logs;
                            cx.notify();
                        }),
                    )),
            );
        }

        // Optional diagnostics card
        let diag_card = self.diagnostics.as_ref().map(|items| {
            let mut list = col().gap(px(6.));
            for item in items {
                let (tag, bg, fg) = match item.level {
                    DiagLevel::Ok => ("正常", t.green_tint, t.on_green_tint),
                    DiagLevel::Warn => ("提示", t.pink_tint, t.on_pink_tint),
                    DiagLevel::Fail => ("异常", t.warn_tint, t.warn),
                };
                list = list.child(
                    row()
                        .gap(px(10.))
                        .px(px(12.))
                        .py(px(7.))
                        .rounded(px(10.))
                        .bg(rgb(t.paper))
                        .child(badge(tag, bg, fg))
                        .child(strong(item.label, 12.5, t.ink).w(px(110.)))
                        .child(text(item.detail.clone(), 12., t.muted).flex_1()),
                );
            }
            card_pad(t)
                .child(
                    row()
                        .justify_between()
                        .child(strong("环境与网络自检报告", 14., t.ink))
                        .child(
                            row()
                                .gap(px(6.))
                                .child(mini_pill(
                                    "diag-rerun",
                                    "重新检测",
                                    true,
                                    t,
                                    cx.listener(|this, _, _, cx| this.run_diag(cx)),
                                ))
                                .child(mini_pill(
                                    "diag-close",
                                    "收起",
                                    false,
                                    t,
                                    cx.listener(|this, _, _, cx| {
                                        this.diagnostics = None;
                                        cx.notify();
                                    }),
                                )),
                        ),
                )
                .child(list)
        });

        // Peer list card
        let mut peers_body = col().gap(px(6.));
        if self.snap.peers.is_empty() {
            peers_body = peers_body.child(
                div()
                    .p(px(14.))
                    .rounded(px(12.))
                    .bg(rgb(t.paper))
                    .child(text(
                        if running {
                            "暂无其他好友上线。点击上方「复制好友邀请码」发给朋友，好友一键粘贴启动即可自动组成全互联 Mesh 网络。"
                        } else {
                            "启动组网后，这里将实时显示每位好友的虚拟 IP、直连/中继状态与 RTT 延迟。"
                        },
                        12.5,
                        t.muted,
                    )),
            );
        } else {
            for (idx, peer) in self.snap.peers.iter().enumerate() {
                let (mode_text, bg, fg) = match peer.mode.as_str() {
                    "direct" => ("P2P 直连", t.green_tint, t.on_green_tint),
                    "relay" => ("加密中继", t.pink_tint, t.on_pink_tint),
                    _ => ("打洞中", t.tint, t.on_tint),
                };
                let peer_vip = peer.vip.clone();
                peers_body = peers_body.child(
                    row()
                        .justify_between()
                        .px(px(12.))
                        .py(px(10.))
                        .rounded(px(12.))
                        .bg(rgb(t.paper))
                        .border_1()
                        .border_color(rgb(t.line))
                        .child(
                            row()
                                .gap(px(10.))
                                .child(badge(mode_text, bg, fg))
                                .child(
                                    mono(peer.vip.clone(), 13.5, t.ink)
                                        .font_weight(FontWeight::SEMIBOLD),
                                )
                                .child(mono(peer.endpoint.clone(), 12., t.muted)),
                        )
                        .child(
                            row()
                                .gap(px(8.))
                                .child(mono(
                                    peer.rtt_ms.clone().unwrap_or_else(|| "测速中".to_string()),
                                    12.,
                                    t.green,
                                ))
                                .child(mini_pill(
                                    SharedString::from(format!("copy-peer-{idx}")),
                                    "复制",
                                    false,
                                    t,
                                    cx.listener(move |this, _, _, cx| {
                                        this.copy_text(peer_vip.clone(), "好友虚拟 IP", cx);
                                    }),
                                )),
                        ),
                );
            }
        }

        let peers_card = card_pad(t)
            .child(
                row()
                    .justify_between()
                    .child(strong("Mesh 虚拟局域网节点", 14.5, t.ink))
                    .child(badge(
                        if self.snap.relay_available {
                            "双对称 NAT 中继兜底就绪"
                        } else {
                            "支持 3+ 人多节点 Mesh"
                        },
                        t.control,
                        t.muted,
                    )),
            )
            .child(peers_body);

        let mc_addr = format!("{vip}:25565");
        let dst_cmd = format!("c_connect(\"{vip}\", 10999)");

        let games_strip = row()
            .gap(px(12.))
            .child(self.quick_game_card(
                "Minecraft 联机",
                "房主开放局域网后，好友输入：",
                mc_addr,
                "quick-mc",
                t.green_tint,
                t.on_green_tint,
                t,
                cx,
            ))
            .child(self.quick_game_card(
                "饥荒联机版 DST",
                "好友按 ~ 打开控制台粘贴：",
                dst_cmd,
                "quick-dst",
                t.pink_tint,
                t.on_pink_tint,
                t,
                cx,
            ))
            .child(self.quick_game_card(
                "胡闹厨房 Overcooked!",
                "已支持局域网组播广播发现：",
                vip,
                "quick-oc",
                t.tint,
                t.on_tint,
                t,
                cx,
            ));

        let mut page = col().gap(px(14.)).child(hero);
        if let Some(dc) = diag_card {
            page = page.child(dc);
        }
        page.child(peers_card).child(games_strip)
    }

    #[allow(clippy::too_many_arguments)]
    fn metric_box(
        &self,
        title: &'static str,
        value: String,
        copy: Option<(&'static str, String)>,
        bg: u32,
        fg: u32,
        t: Theme,
        cx: &mut Context<Self>,
    ) -> Div {
        let mut box_div = col()
            .flex_1()
            .min_w_0()
            .gap(px(4.))
            .p(px(12.))
            .rounded(px(12.))
            .bg(rgb(bg));

        let mut header = row().justify_between().child(strong(title, 11.5, fg));

        if let Some((btn_label, copy_val)) = copy {
            header = header.child(mini_pill(
                "copy-local-vip",
                btn_label,
                false,
                t,
                cx.listener(move |this, _, _, cx| {
                    this.copy_text(copy_val.clone(), "本机虚拟 IP", cx);
                }),
            ));
        }

        box_div = box_div
            .child(header)
            .child(mono(value, 14., fg).font_weight(FontWeight::SEMIBOLD));
        box_div
    }

    #[allow(clippy::too_many_arguments)]
    fn quick_game_card(
        &self,
        title: &'static str,
        subtitle: &'static str,
        snippet: String,
        id: &'static str,
        tint_bg: u32,
        tint_fg: u32,
        t: Theme,
        cx: &mut Context<Self>,
    ) -> Div {
        let copy_val = snippet.clone();
        card_pad(t)
            .flex_1()
            .min_w_0()
            .child(
                row()
                    .justify_between()
                    .child(badge(title, tint_bg, tint_fg))
                    .child(mini_pill(
                        id,
                        "复制",
                        false,
                        t,
                        cx.listener(move |this, _, _, cx| {
                            this.copy_text(copy_val.clone(), title, cx);
                        }),
                    )),
            )
            .child(text(subtitle, 11.5, t.muted))
            .child(
                div()
                    .px(px(10.))
                    .py(px(7.))
                    .rounded(px(9.))
                    .bg(rgb(t.paper))
                    .border_1()
                    .border_color(rgb(t.line))
                    .overflow_hidden()
                    .child(mono(snippet, 11.5, t.ink)),
            )
    }

    fn render_config(&self, t: Theme, cx: &mut Context<Self>) -> Div {
        let cfg = self.shared.config.lock().unwrap().clone();
        let prefs = self.shared.prefs.lock().unwrap().clone();
        let autostart_on = self.shared.autostart_enabled.load(Ordering::Acquire);
        let secret_masked = self.in_secret.read(cx).is_masked();

        // Multi-room Profiles Strip
        let mut profile_pills = row().gap(px(6.)).flex_wrap();
        if self.profiles.is_empty() {
            profile_pills = profile_pills.child(text(
                "尚未保存多房间方案（填好房间参数后点右侧「保存为方案」即可一键切换 MC / 饥荒 / 胡闹厨房）",
                12.,
                t.muted,
            ));
        } else {
            for (idx, name) in self.profiles.iter().enumerate() {
                let is_active = prefs.active_profile == *name;
                let pname = name.clone();
                profile_pills = profile_pills.child(mini_pill(
                    SharedString::from(format!("prof-{idx}")),
                    name.clone(),
                    is_active,
                    t,
                    cx.listener(move |this, _, _, cx| {
                        this.switch_profile(pname.clone(), cx);
                    }),
                ));
            }
        }

        let profiles_card = card_pad(t)
            .child(
                row()
                    .justify_between()
                    .child(
                        row()
                            .gap(px(8.))
                            .child(strong("多房间方案", 14.5, t.ink))
                            .child(badge(
                                format!("当前：{}", prefs.active_profile),
                                t.tint,
                                t.on_tint,
                            )),
                    )
                    .child(
                        row()
                            .gap(px(6.))
                            .child(mini_pill(
                                "prof-save",
                                "保存当前为方案",
                                true,
                                t,
                                cx.listener(|this, _, _, cx| this.save_as_profile(cx)),
                            ))
                            .when(!self.profiles.is_empty(), |s| {
                                s.child(mini_pill(
                                    "prof-del",
                                    "删除当前方案",
                                    false,
                                    t,
                                    cx.listener(|this, _, _, cx| this.remove_active_profile(cx)),
                                ))
                            }),
                    ),
            )
            .child(profile_pills);

        let mode_bar = card_pad(t).child(
            row()
                .justify_between()
                .child(
                    col()
                        .child(strong("运行模式", 14., t.ink))
                        .child(text(
                            "普通玩家选「加入/创建房间」，在公网云主机部署中转选「信令服务器」。",
                            12.,
                            t.muted,
                        )),
                )
                .child(
                    cluster(t)
                        .child(segment(
                            "mode-up",
                            "加入 / 创建房间 (up)",
                            cfg.mode == "up",
                            t,
                            cx.listener(|this, _, _, cx| {
                                this.shared.config.lock().unwrap().mode = "up".to_string();
                                cx.notify();
                            }),
                        ))
                        .child(segment(
                            "mode-signal",
                            "自建信令服务器 (signal)",
                            cfg.mode == "signal",
                            t,
                            cx.listener(|this, _, _, cx| {
                                this.shared.config.lock().unwrap().mode = "signal".to_string();
                                cx.notify();
                            }),
                        )),
                ),
        );

        let main_form = if cfg.mode == "up" {
            card_pad(t)
                .child(strong("房间与组网参数（支持 Tab 切换、双击全选）", 14.5, t.ink))
                .child(
                    row()
                        .gap(px(12.))
                        .child(
                            col()
                                .flex_1()
                                .gap(px(5.))
                                .child(caption("房间名 (room)", t))
                                .child(self.in_room.clone()),
                        )
                        .child(
                            col()
                                .flex_1()
                                .gap(px(5.))
                                .child(
                                    row()
                                        .justify_between()
                                        .child(caption("本机虚拟 IP (CIDR)", t))
                                        .child(
                                            row()
                                                .gap(px(4.))
                                                .child(self.ip_preset_pill(".1 房主", "10.10.0.1/24", t, cx))
                                                .child(self.ip_preset_pill(".2 好友", "10.10.0.2/24", t, cx))
                                                .child(self.ip_preset_pill(".3 好友", "10.10.0.3/24", t, cx))
                                                .child(self.ip_preset_pill(".4 好友", "10.10.0.4/24", t, cx)),
                                        ),
                                )
                                .child(self.in_ip.clone()),
                        ),
                )
                .child(
                    col()
                        .gap(px(5.))
                        .child(
                            row()
                                .justify_between()
                                .child(caption("端到端共享密钥 (secret，所有好友保持一致)", t))
                                .child(
                                    row()
                                        .gap(px(6.))
                                        .child(mini_pill(
                                            "secret-toggle",
                                            if secret_masked { "显示密钥" } else { "隐藏密钥" },
                                            false,
                                            t,
                                            cx.listener(|this, _, _, cx| {
                                                let cur = this.in_secret.read(cx).is_masked();
                                                this.in_secret.update(cx, |i, cx| {
                                                    i.set_masked(!cur, cx)
                                                });
                                                cx.notify();
                                            }),
                                        ))
                                        .child(mini_pill(
                                            "secret-copy",
                                            "复制密钥",
                                            false,
                                            t,
                                            cx.listener(|this, _, _, cx| {
                                                let s = this.in_secret.read(cx).value();
                                                if s.is_empty() {
                                                    this.set_toast("密钥为空，请先点击随机生成", true, cx);
                                                } else {
                                                    this.copy_text(s, "共享密钥", cx);
                                                }
                                            }),
                                        ))
                                        .child(mini_pill(
                                            "secret-gen",
                                            "随机生成",
                                            true,
                                            t,
                                            cx.listener(|this, _, _, cx| {
                                                let key = this.shared.engine.generate_secret();
                                                this.in_secret.update(cx, |i, cx| {
                                                    i.set_value(key.clone(), cx);
                                                    i.set_masked(false, cx);
                                                });
                                                this.shared.config.lock().unwrap().secret = key;
                                                this.set_toast("已生成新的 64 位共享密钥", false, cx);
                                            }),
                                        )),
                                ),
                        )
                        .child(self.in_secret.clone()),
                )
                .child(
                    row()
                        .gap(px(12.))
                        .child(
                            col()
                                .flex_1()
                                .gap(px(5.))
                                .child(caption("公网信令服务器 (signal)", t))
                                .child(self.in_signal.clone()),
                        )
                        .child(
                            col()
                                .flex_1()
                                .gap(px(5.))
                                .child(caption("独立中继地址 (relay，可选)", t))
                                .child(self.in_relay.clone()),
                        ),
                )
                .child(
                    col()
                        .gap(px(5.))
                        .child(caption("无信令直连地址 (direct，可选)", t))
                        .child(self.in_direct.clone()),
                )
                .child(
                    row()
                        .gap(px(10.))
                        .child(
                            col()
                                .flex_1()
                                .gap(px(4.))
                                .child(caption("MTU", t))
                                .child(self.in_mtu.clone()),
                        )
                        .child(
                            col()
                                .flex_1()
                                .gap(px(4.))
                                .child(caption("保活 (秒)", t))
                                .child(self.in_keepalive.clone()),
                        )
                        .child(
                            col()
                                .flex_1()
                                .gap(px(4.))
                                .child(caption("中继回退 (ms)", t))
                                .child(self.in_relay_fallback.clone()),
                        )
                        .child(
                            col()
                                .flex_1()
                                .gap(px(4.))
                                .child(caption("直连升级探测 (秒)", t))
                                .child(self.in_direct_probe.clone()),
                        ),
                )
        } else {
            card_pad(t)
                .child(strong("自建信令与中继服务器参数", 14.5, t.ink))
                .child(
                    row()
                        .gap(px(12.))
                        .child(
                            col()
                                .flex_1()
                                .gap(px(5.))
                                .child(caption("监听地址 (listen)", t))
                                .child(self.in_signal_listen.clone()),
                        )
                        .child(
                            col()
                                .flex_1()
                                .gap(px(5.))
                                .child(caption("房间节点 TTL (秒)", t))
                                .child(self.in_signal_ttl.clone()),
                        ),
                )
                .child(self.switch_row(
                    "sig-no-relay",
                    "禁用内置中继转发 (signal.no_relay)",
                    "开启后仅负责打洞协调，不转发双对称 NAT 加密流量。",
                    cfg.signal_no_relay,
                    t,
                    cx.listener(|this, _, _, cx| {
                        let mut c = this.shared.config.lock().unwrap();
                        c.signal_no_relay = !c.signal_no_relay;
                        cx.notify();
                    }),
                ))
        };

        let toggles_card = group(t)
            .child(self.switch_row(
                "sw-autostart",
                "开机自启（静默启动到系统托盘）",
                if cfg!(target_os = "macos") {
                    "通过 ~/Library/LaunchAgents 在登录 macOS 时自动后台启动 ClickClick。"
                } else {
                    "通过 HKCU\\...\\Run 在登录 Windows 时自动静默启动到系统托盘。"
                },
                autostart_on,
                t,
                cx.listener(|this, _, _, cx| this.toggle_autostart(cx)),
            ))
            .child(divider(t))
            .child(self.switch_row(
                "sw-autoconnect",
                "客户端启动后自动连接虚拟局域网",
                "搭配开机自启使用，开机自动连上上次保存的房间。",
                prefs.auto_connect,
                t,
                cx.listener(|this, _, _, cx| {
                    let mut p = this.shared.prefs.lock().unwrap();
                    p.auto_connect = !p.auto_connect;
                    let _ = save_prefs(&p);
                    let on = p.auto_connect;
                    drop(p);
                    this.set_toast(
                        if on {
                            "已开启启动后自动连接"
                        } else {
                            "已关闭启动后自动连接"
                        },
                        false,
                        cx,
                    );
                }),
            ))
            .child(divider(t))
            .child(self.switch_row(
                "sw-no-relay",
                "禁用加密中继兜底 (no_relay)",
                "仅允许纯 P2P 直连，双对称 NAT 环境下不回退至中继。",
                cfg.no_relay,
                t,
                cx.listener(|this, _, _, cx| {
                    let mut c = this.shared.config.lock().unwrap();
                    c.no_relay = !c.no_relay;
                    cx.notify();
                }),
            ))
            .child(divider(t))
            .child(self.switch_row(
                "sw-force-relay",
                "强制走加密中继 (force_relay)",
                "跳过打洞直接通过加密中继通信（适合调试或极端受限校园网）。",
                cfg.force_relay,
                t,
                cx.listener(|this, _, _, cx| {
                    let mut c = this.shared.config.lock().unwrap();
                    c.force_relay = !c.force_relay;
                    cx.notify();
                }),
            ))
            .child(divider(t))
            .child(self.switch_row(
                "sw-no-tun",
                "调试模式：跳过虚拟网卡 (no_tun)",
                "仅测试打洞、中继与 RTT 延迟，不创建 utun / Wintun 虚拟网卡。",
                cfg.no_tun,
                t,
                cx.listener(|this, _, _, cx| {
                    let mut c = this.shared.config.lock().unwrap();
                    c.no_tun = !c.no_tun;
                    cx.notify();
                }),
            ));

        let actions_bar = col()
            .gap(px(8.))
            .child(
                row()
                    .gap(px(8.))
                    .flex_wrap()
                    .child(button(
                        "btn-save-cfg",
                        "保存配置 (ckck.toml)",
                        true,
                        t,
                        cx.listener(|this, _, _, cx| this.save_current_config(cx)),
                    ))
                    .child(button(
                        "btn-copy-invite",
                        "复制好友邀请码 (ckck://)",
                        false,
                        t,
                        cx.listener(|this, _, _, cx| this.copy_invite_link(cx)),
                    ))
                    .child(button(
                        "btn-copy-toml",
                        "复制 TOML",
                        false,
                        t,
                        cx.listener(|this, _, _, cx| {
                            let cfg = this.collect_config(cx);
                            this.copy_text(cfg.to_toml(), "ckck.toml 配置", cx);
                        }),
                    ))
                    .child(button(
                        "btn-import-clip",
                        "粘贴导入邀请码 / TOML",
                        false,
                        t,
                        cx.listener(|this, _, _, cx| this.import_from_clipboard(cx)),
                    )),
            )
            .child(mono(
                format!("配置文件路径：{}", self.snap.config_path),
                11.,
                t.muted,
            ));

        col()
            .gap(px(14.))
            .child(profiles_card)
            .child(mode_bar)
            .child(main_form)
            .child(toggles_card)
            .child(actions_bar)
    }

    fn ip_preset_pill(
        &self,
        label: &'static str,
        cidr: &'static str,
        t: Theme,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<Div> {
        let cur = self.in_ip.read(cx).value();
        mini_pill(
            SharedString::from(format!("ip-preset-{cidr}")),
            label,
            cur.trim() == cidr,
            t,
            cx.listener(move |this, _, _, cx| {
                this.in_ip.update(cx, |i, cx| i.set_value(cidr, cx));
                this.shared.config.lock().unwrap().ip = cidr.to_string();
                cx.notify();
            }),
        )
    }

    fn switch_row(
        &self,
        id: &'static str,
        title: &'static str,
        help: &'static str,
        on: bool,
        t: Theme,
        f: impl Fn(&gpui::ClickEvent, &mut Window, &mut gpui::App) + 'static,
    ) -> Div {
        list_row()
            .justify_between()
            .child(
                col()
                    .flex_1()
                    .min_w_0()
                    .child(strong(title, 13., t.ink))
                    .child(text(help, 11.5, t.muted)),
            )
            .child(toggle(id, on, t, f))
    }

    fn render_games(&self, t: Theme, cx: &mut Context<Self>) -> Div {
        let vip = self.shared.config.lock().unwrap().virtual_ip_only();
        let mc_addr = format!("{vip}:25565");
        let dst_cmd = format!("c_connect(\"{vip}\", 10999)");

        col()
            .gap(px(14.))
            .child(self.game_guide_card(
                "Minecraft（Java 版 / 基岩版）",
                "支持 2~32 人开黑 · 局域网组播 224.0.2.60 自动广播",
                &[
                    "1. 房主点「复制好友邀请码」发给朋友们，朋友点「粘贴邀请码加入」会自动分配不冲突 IP（.2 / .3 / .4）。",
                    "2. 房主进入单人存档 → 暂停菜单 →「对局域网开放」记下端口号（如 25565 或随机端口）。",
                    "3. 好友进入「多人游戏」→ 局域网列表会自动刷出世界，或点「直接连接」输入房主虚拟 IP:端口。",
                ],
                mc_addr,
                "guide-mc",
                t.green_tint,
                t.on_green_tint,
                t,
                cx,
            ))
            .child(self.game_guide_card(
                "饥荒联机版（Don't Starve Together）",
                "低延迟零卡顿 · 无视官方大厅掉线",
                &[
                    "1. 所有人加入同一 ClickClick 房间并确认节点显示「P2P 直连」或「加密中继」。",
                    "2. 房主创建本地局域网世界（隐私设为「仅限局域网」或「公开」均可）。",
                    "3. 好友在游戏主界面按 ~ 打开控制台，粘贴下方直连命令并回车即可秒进房间：",
                ],
                dst_cmd,
                "guide-dst",
                t.pink_tint,
                t.on_pink_tint,
                t,
                cx,
            ))
            .child(self.game_guide_card(
                "胡闹厨房（Overcooked! 2 / 全都好吃）",
                "双人 / 四人异地合作 · L3 广播转发直连",
                &[
                    "1. 房主与好友使用同一邀请码组网，并分配同网段虚拟 IP（10.10.0.1 ~ .4）。",
                    "2. 若双方都是运营商双对称 NAT，ClickClick 会自动启用加密中继兜底并持续探测升级直连。",
                    "3. 在游戏中选择「局域网联机 / 邀请」，即可通过虚拟局域网稳定低延迟一起做菜。",
                ],
                vip,
                "guide-oc",
                t.tint,
                t.on_tint,
                t,
                cx,
            ))
    }

    #[allow(clippy::too_many_arguments)]
    fn game_guide_card(
        &self,
        title: &'static str,
        subtitle: &'static str,
        steps: &[&'static str],
        copy_snippet: String,
        id: &'static str,
        tint_bg: u32,
        tint_fg: u32,
        t: Theme,
        cx: &mut Context<Self>,
    ) -> Div {
        let copy_val = copy_snippet.clone();
        let mut step_list = col().gap(px(4.));
        for s in steps {
            step_list = step_list.child(text(*s, 12.5, t.ink));
        }

        card_pad(t)
            .child(
                row()
                    .justify_between()
                    .child(
                        row()
                            .gap(px(8.))
                            .child(strong(title, 15., t.ink))
                            .child(badge(subtitle, tint_bg, tint_fg)),
                    )
                    .child(button(
                        id,
                        "复制联机指令 / 地址",
                        false,
                        t,
                        cx.listener(move |this, _, _, cx| {
                            this.copy_text(copy_val.clone(), title, cx);
                        }),
                    )),
            )
            .child(step_list)
            .child(
                div()
                    .px(px(12.))
                    .py(px(8.))
                    .rounded(px(10.))
                    .bg(rgb(t.paper))
                    .border_1()
                    .border_color(rgb(t.line))
                    .child(mono(copy_snippet, 12.5, t.accent)),
            )
    }

    fn render_logs(&self, t: Theme, cx: &mut Context<Self>) -> Div {
        let mut lines_col = col().gap(px(3.));
        for line in self.snap.logs.iter().rev().take(200).rev() {
            let color = if line.contains("DIRECT") || line.contains("UPGRADED") {
                t.green
            } else if line.contains("RELAY") {
                t.pink
            } else if line.contains("error:") || line.contains("失败") {
                t.warn
            } else if line.starts_with("[gui]") {
                t.accent
            } else {
                t.log_ink
            };
            lines_col = lines_col.child(mono(line.clone(), 11.5, color));
        }

        let all_logs = self.snap.logs.join("\n");

        card_pad(t)
            .child(
                row()
                    .justify_between()
                    .child(
                        col()
                            .child(strong("实时运行日志", 15., t.ink))
                            .child(text(
                                format!("共 {} 条记录（展示最新 200 条）", self.snap.logs.len()),
                                11.5,
                                t.muted,
                            )),
                    )
                    .child(
                        row()
                            .gap(px(8.))
                            .child(button(
                                "logs-copy",
                                "复制全部日志",
                                false,
                                t,
                                cx.listener(move |this, _, _, cx| {
                                    this.copy_text(all_logs.clone(), "运行日志", cx);
                                }),
                            ))
                            .child(danger_button(
                                "logs-clear",
                                "清空日志",
                                t,
                                cx.listener(|this, _, _, cx| {
                                    this.shared.engine.clear_logs();
                                    this.snap = this.shared.engine.snapshot();
                                    this.set_toast("日志已清空", false, cx);
                                }),
                            )),
                    ),
            )
            .child(
                div()
                    .id("logs-scroll")
                    .w_full()
                    .h(px(450.))
                    .overflow_y_scroll()
                    .p(px(12.))
                    .rounded(px(12.))
                    .bg(rgb(t.log_bg))
                    .border_1()
                    .border_color(rgb(t.line))
                    .child(lines_col),
            )
    }
}

impl Render for ClickClickApp {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.sync_from_engine(cx);
        let t = self.theme(window);

        let page_content = match self.page {
            Page::Overview => self.render_overview(t, cx),
            Page::Config => self.render_config(t, cx),
            Page::Games => self.render_games(t, cx),
            Page::Logs => self.render_logs(t, cx),
        };

        let mut right_pane = col().gap(px(14.)).p(px(22.));

        if let Some((ref msg, is_err)) = self.toast {
            let (bg, fg) = if is_err {
                (t.warn_tint, t.warn)
            } else {
                (t.green_tint, t.on_green_tint)
            };
            right_pane = right_pane.child(
                row()
                    .justify_between()
                    .gap(px(10.))
                    .px(px(14.))
                    .py(px(9.))
                    .rounded(px(12.))
                    .bg(rgb(bg))
                    .child(strong(msg.clone(), 12.5, fg).flex_1())
                    .child(mini_pill(
                        "toast-close",
                        "知道了",
                        false,
                        t,
                        cx.listener(|this, _, _, cx| {
                            this.toast = None;
                            cx.notify();
                        }),
                    )),
            );
        }

        right_pane = right_pane.child(page_content);

        div()
            .track_focus(&self.root_focus)
            .on_action(cx.listener(|_, _: &HideToTray, window, _| {
                window.remove_window();
            }))
            .on_action(cx.listener(|this, _: &SaveConfig, _, cx| {
                this.save_current_config(cx);
            }))
            .on_action(cx.listener(|this, _: &CopyLocalIp, _, cx| {
                let vip = this.shared.config.lock().unwrap().virtual_ip_only();
                this.copy_text(vip, "本机虚拟 IP", cx);
            }))
            .on_action(cx.listener(|this, _: &NavOverview, _, cx| {
                this.page = Page::Overview;
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &NavConfig, _, cx| {
                this.page = Page::Config;
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &NavGames, _, cx| {
                this.page = Page::Games;
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &NavLogs, _, cx| {
                this.page = Page::Logs;
                cx.notify();
            }))
            .flex()
            .flex_row()
            .size_full()
            .bg(rgb(t.paper))
            .text_color(rgb(t.ink))
            .font_family(ui_font())
            .child(self.render_sidebar(t, cx))
            .child(
                div()
                    .id("main-scroll")
                    .flex_1()
                    .min_w_0()
                    .h_full()
                    .overflow_y_scroll()
                    .child(right_pane),
            )
    }
}
