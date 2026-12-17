//! Material Design 3 浅蓝 / 樱花粉 / 薄荷绿和谐主题与共用控件（与 Babry / ClickClick 官网同源）。
use gpui::{
    div, prelude::*, px, rgb, App, ClickEvent, Div, FontWeight, SharedString, Stateful, Window,
    WindowAppearance,
};

#[derive(Clone, Copy)]
pub struct Theme {
    pub dark: bool,
    pub rail: u32,
    pub paper: u32,
    pub surface: u32,
    pub ink: u32,
    pub muted: u32,
    pub line: u32,
    pub control: u32,
    pub hover: u32,
    pub accent: u32,
    pub accent_hover: u32,
    pub tint: u32,
    pub on_tint: u32,
    pub on_accent: u32,
    pub pink: u32,
    pub pink_tint: u32,
    pub on_pink_tint: u32,
    pub green: u32,
    pub green_tint: u32,
    pub on_green_tint: u32,
    pub warn: u32,
    pub warn_tint: u32,
    pub log_bg: u32,
    pub log_ink: u32,
}

impl Theme {
    pub const LIGHT: Self = Self {
        dark: false,
        rail: 0xedf4fc,
        paper: 0xf7faff,
        surface: 0xffffff,
        ink: 0x1b2432,
        muted: 0x5a687c,
        line: 0xd8e4f0,
        control: 0xe8f0f9,
        hover: 0xdfeaf7,
        accent: 0x2b82d9,
        accent_hover: 0x1f6fc0,
        tint: 0xcfe7ff,
        on_tint: 0x0d345c,
        on_accent: 0xffffff,
        pink: 0xd45b8c,
        pink_tint: 0xfce0ec,
        on_pink_tint: 0x6b1d3f,
        green: 0x279164,
        green_tint: 0xd4f5e4,
        on_green_tint: 0x124730,
        warn: 0xb5486e,
        warn_tint: 0xfde4ed,
        log_bg: 0xf1f6fc,
        log_ink: 0x223044,
    };

    pub const DARK: Self = Self {
        dark: true,
        rail: 0x181f2a,
        paper: 0x11161f,
        surface: 0x1c2432,
        ink: 0xe6eef9,
        muted: 0x9ba9bf,
        line: 0x2d394c,
        control: 0x253042,
        hover: 0x2d3b50,
        accent: 0x8cc8ff,
        accent_hover: 0xa8d6ff,
        tint: 0x1e3c5c,
        on_tint: 0xd2ebff,
        on_accent: 0x0c243d,
        pink: 0xf7a8c8,
        pink_tint: 0x4a2438,
        on_pink_tint: 0xffd6e7,
        green: 0x8ce6b8,
        green_tint: 0x193f31,
        on_green_tint: 0xc2f7dc,
        warn: 0xf59bb8,
        warn_tint: 0x4b2234,
        log_bg: 0x0d121a,
        log_ink: 0xd4e2f4,
    };

    pub fn system(a: WindowAppearance) -> Self {
        if matches!(a, WindowAppearance::Dark | WindowAppearance::VibrantDark) {
            Self::DARK
        } else {
            Self::LIGHT
        }
    }

    pub fn hue(self, light: u32, dark: u32) -> u32 {
        if self.dark {
            dark
        } else {
            light
        }
    }
}

pub fn ui_font() -> &'static str {
    #[cfg(target_os = "macos")]
    {
        "PingFang SC"
    }
    #[cfg(target_os = "windows")]
    {
        "Microsoft YaHei UI"
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        "Noto Sans CJK SC"
    }
}

pub fn mono_font() -> &'static str {
    #[cfg(target_os = "macos")]
    {
        "Menlo"
    }
    #[cfg(target_os = "windows")]
    {
        "Consolas"
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        "DejaVu Sans Mono"
    }
}

pub fn row() -> Div {
    div().flex().flex_row().items_center()
}

pub fn col() -> Div {
    div().flex().flex_col()
}

pub fn text(s: impl Into<SharedString>, n: f32, color: u32) -> Div {
    div()
        .text_size(px(n))
        .line_height(px((n * 1.42).round()))
        .text_color(rgb(color))
        .child(s.into())
}

pub fn strong(s: impl Into<SharedString>, n: f32, color: u32) -> Div {
    text(s, n, color).font_weight(FontWeight::SEMIBOLD)
}

pub fn mono(s: impl Into<SharedString>, n: f32, color: u32) -> Div {
    text(s, n, color).font_family(mono_font())
}

pub fn caption(s: impl Into<SharedString>, t: Theme) -> Div {
    strong(s, 12.5, t.muted)
}

pub fn group(t: Theme) -> Div {
    col()
        .flex_none()
        .w_full()
        .rounded(px(16.))
        .border_1()
        .border_color(rgb(t.line))
        .bg(rgb(t.surface))
        .overflow_hidden()
}

pub fn card_pad(t: Theme) -> Div {
    group(t).p(px(16.)).gap(px(10.))
}

pub fn divider(t: Theme) -> Div {
    div().flex_none().mx(px(14.)).h(px(1.)).bg(rgb(t.line))
}

pub fn list_row() -> Div {
    row()
        .flex_none()
        .min_h(px(44.))
        .gap(px(10.))
        .px(px(14.))
        .py(px(8.))
}

pub fn badge(label: impl Into<SharedString>, bg: u32, fg: u32) -> Div {
    row()
        .flex_none()
        .px(px(9.))
        .py(px(2.))
        .rounded_full()
        .bg(rgb(bg))
        .child(strong(label, 11.5, fg).whitespace_nowrap())
}

pub fn dot(color: u32) -> Div {
    div().flex_none().size(px(8.)).rounded_full().bg(rgb(color))
}

pub fn hot(id: impl Into<SharedString>, t: Theme) -> Stateful<Div> {
    div()
        .id(id.into())
        .cursor_pointer()
        .border_1()
        .border_color(gpui::transparent_black())
        .focus(move |s| s.border_color(rgb(t.accent)))
        .active(|s| s.opacity(0.84))
}

pub fn button(
    id: impl Into<SharedString>,
    title: impl Into<SharedString>,
    primary: bool,
    t: Theme,
    f: impl Fn(&ClickEvent, &mut Window, &mut App) + 'static,
) -> Stateful<Div> {
    hot(id, t)
        .flex()
        .items_center()
        .justify_center()
        .flex_none()
        .rounded_full()
        .h(px(32.))
        .px(px(14.))
        .bg(rgb(if primary { t.accent } else { t.control }))
        .hover(move |s| s.bg(rgb(if primary { t.accent_hover } else { t.hover })))
        .child(strong(title, 12.5, if primary { t.on_accent } else { t.ink }).whitespace_nowrap())
        .on_click(f)
}

pub fn danger_button(
    id: impl Into<SharedString>,
    title: impl Into<SharedString>,
    t: Theme,
    f: impl Fn(&ClickEvent, &mut Window, &mut App) + 'static,
) -> Stateful<Div> {
    hot(id, t)
        .flex()
        .items_center()
        .justify_center()
        .flex_none()
        .rounded_full()
        .h(px(32.))
        .px(px(14.))
        .bg(rgb(t.pink_tint))
        .hover(move |s| s.opacity(0.9))
        .child(strong(title, 12.5, t.on_pink_tint).whitespace_nowrap())
        .on_click(f)
}

pub fn mini_pill(
    id: impl Into<SharedString>,
    title: impl Into<SharedString>,
    active: bool,
    t: Theme,
    f: impl Fn(&ClickEvent, &mut Window, &mut App) + 'static,
) -> Stateful<Div> {
    hot(id, t)
        .flex()
        .items_center()
        .justify_center()
        .flex_none()
        .rounded_full()
        .h(px(24.))
        .px(px(10.))
        .bg(rgb(if active { t.tint } else { t.control }))
        .hover(move |s| s.bg(rgb(if active { t.tint } else { t.hover })))
        .child(strong(title, 11.5, if active { t.on_tint } else { t.muted }).whitespace_nowrap())
        .on_click(f)
}

pub fn cluster(t: Theme) -> Div {
    row()
        .flex_none()
        .bg(rgb(t.control))
        .p(px(3.))
        .rounded_full()
        .gap(px(2.))
}

pub fn segment(
    id: impl Into<SharedString>,
    name: impl Into<SharedString>,
    on: bool,
    t: Theme,
    f: impl Fn(&ClickEvent, &mut Window, &mut App) + 'static,
) -> Stateful<Div> {
    hot(id, t)
        .flex()
        .items_center()
        .justify_center()
        .h(px(24.))
        .px(px(10.))
        .rounded_full()
        .when(on, |s| s.bg(rgb(t.surface)).shadow_sm())
        .when(!on, |s| s.hover(move |s| s.bg(rgb(t.hover))))
        .child(strong(name, 12., if on { t.ink } else { t.muted }).whitespace_nowrap())
        .on_click(f)
}

pub fn toggle(
    id: impl Into<SharedString>,
    on: bool,
    t: Theme,
    f: impl Fn(&ClickEvent, &mut Window, &mut App) + 'static,
) -> Stateful<Div> {
    hot(id, t)
        .flex()
        .flex_none()
        .items_center()
        .justify_center()
        .w(px(42.))
        .h(px(28.))
        .rounded_full()
        .child(
            row()
                .w(px(38.))
                .h(px(22.))
                .px(px(2.))
                .rounded_full()
                .bg(rgb(if on {
                    t.accent
                } else {
                    t.hue(0x9aa8ba, 0x526176)
                }))
                .when(on, |s| s.justify_end())
                .child(div().size(px(16.)).rounded_full().bg(rgb(if on {
                    t.on_accent
                } else {
                    0xffffff
                }))),
        )
        .on_click(f)
}
