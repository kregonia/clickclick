//! 轻量级原生 GPUI 单行文本输入框（支持点击聚焦、光标移动、全选、剪贴板粘贴/复制、掩码模式）。
use crate::config::ThemePref;
use crate::design::{mono_font, row, Theme};
use gpui::{
    div, prelude::*, px, rgb, ClipboardItem, Context, FocusHandle, Focusable, KeyDownEvent,
    MouseButton, SharedString, Window,
};
use std::sync::{Arc, Mutex};

pub struct TextInput {
    id: SharedString,
    value: String,
    placeholder: SharedString,
    focus: FocusHandle,
    cursor: usize, // char index
    select_all: bool,
    masked: bool,
    monospace: bool,
    theme_pref: Arc<Mutex<ThemePref>>,
}

impl TextInput {
    pub fn new(
        id: impl Into<SharedString>,
        initial: impl Into<String>,
        placeholder: impl Into<SharedString>,
        monospace: bool,
        masked: bool,
        theme_pref: Arc<Mutex<ThemePref>>,
        cx: &mut Context<Self>,
    ) -> Self {
        let value = initial.into();
        let cursor = value.chars().count();
        Self {
            id: id.into(),
            value,
            placeholder: placeholder.into(),
            focus: cx.focus_handle(),
            cursor,
            select_all: false,
            masked,
            monospace,
            theme_pref,
        }
    }

    pub fn value(&self) -> String {
        self.value.clone()
    }

    pub fn set_value(&mut self, next: impl Into<String>, cx: &mut Context<Self>) {
        self.value = next.into();
        self.cursor = self.value.chars().count();
        self.select_all = false;
        cx.notify();
    }

    pub fn set_masked(&mut self, masked: bool, cx: &mut Context<Self>) {
        self.masked = masked;
        cx.notify();
    }

    pub fn is_masked(&self) -> bool {
        self.masked
    }

    fn char_to_byte(&self, char_idx: usize) -> usize {
        self.value
            .char_indices()
            .nth(char_idx)
            .map(|(b, _)| b)
            .unwrap_or(self.value.len())
    }

    fn clear_if_selected(&mut self) {
        if self.select_all {
            self.value.clear();
            self.cursor = 0;
            self.select_all = false;
        }
    }

    fn insert_text(&mut self, text: &str) {
        let clean: String = text
            .chars()
            .filter(|c| !c.is_control() && *c != '\n' && *c != '\r')
            .collect();
        if clean.is_empty() {
            return;
        }
        self.clear_if_selected();
        let byte_pos = self.char_to_byte(self.cursor);
        self.value.insert_str(byte_pos, &clean);
        self.cursor += clean.chars().count();
    }

    fn handle_key_down(
        &mut self,
        event: &KeyDownEvent,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let ks = &event.keystroke;
        let cmd = ks.modifiers.platform || ks.modifiers.control;

        if cmd {
            match ks.key.as_str() {
                "a" => {
                    self.select_all = !self.value.is_empty();
                    self.cursor = self.value.chars().count();
                    cx.notify();
                    return;
                }
                "c" => {
                    if !self.value.is_empty() {
                        cx.write_to_clipboard(ClipboardItem::new_string(self.value.clone()));
                    }
                    return;
                }
                "x" => {
                    if !self.value.is_empty() {
                        cx.write_to_clipboard(ClipboardItem::new_string(self.value.clone()));
                        self.value.clear();
                        self.cursor = 0;
                        self.select_all = false;
                        cx.notify();
                    }
                    return;
                }
                "v" => {
                    if let Some(item) = cx.read_from_clipboard() {
                        if let Some(text) = item.text() {
                            self.insert_text(&text);
                            cx.notify();
                        }
                    }
                    return;
                }
                _ => return,
            }
        }

        let len = self.value.chars().count();
        match ks.key.as_str() {
            "backspace" => {
                if self.select_all {
                    self.clear_if_selected();
                } else if self.cursor > 0 {
                    let start = self.char_to_byte(self.cursor - 1);
                    let end = self.char_to_byte(self.cursor);
                    self.value.replace_range(start..end, "");
                    self.cursor -= 1;
                }
                cx.notify();
            }
            "delete" => {
                if self.select_all {
                    self.clear_if_selected();
                } else if self.cursor < len {
                    let start = self.char_to_byte(self.cursor);
                    let end = self.char_to_byte(self.cursor + 1);
                    self.value.replace_range(start..end, "");
                }
                cx.notify();
            }
            "left" => {
                self.select_all = false;
                self.cursor = self.cursor.saturating_sub(1);
                cx.notify();
            }
            "right" => {
                self.select_all = false;
                self.cursor = (self.cursor + 1).min(len);
                cx.notify();
            }
            "home" => {
                self.select_all = false;
                self.cursor = 0;
                cx.notify();
            }
            "end" => {
                self.select_all = false;
                self.cursor = len;
                cx.notify();
            }
            "escape" => {
                self.select_all = false;
                cx.notify();
            }
            _ => {
                if let Some(ref ch) = ks.key_char {
                    self.insert_text(ch);
                    cx.notify();
                } else if ks.key == "space" {
                    self.insert_text(" ");
                    cx.notify();
                }
            }
        }
    }

    pub fn render_themed(
        &mut self,
        t: Theme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let focused = self.focus.is_focused(window);
        let display_str: String = if self.masked && !self.value.is_empty() {
            "•".repeat(self.value.chars().count().min(48))
        } else {
            self.value.clone()
        };

        let is_empty = self.value.is_empty();
        let display_chars: Vec<char> = display_str.chars().collect();
        let cursor_pos = self.cursor.min(display_chars.len());
        let before: String = display_chars[..cursor_pos].iter().collect();
        let after: String = display_chars[cursor_pos..].iter().collect();

        let mut container = div()
            .id(self.id.clone())
            .track_focus(&self.focus)
            .flex()
            .items_center()
            .w_full()
            .h(px(36.))
            .px(px(11.))
            .rounded(px(10.))
            .border_1()
            .border_color(rgb(if focused { t.accent } else { t.line }))
            .bg(rgb(if focused { t.surface } else { t.paper }))
            .cursor_text()
            .overflow_hidden()
            .text_size(px(13.))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _, window, cx| {
                    window.focus(&this.focus);
                    this.select_all = false;
                    this.cursor = this.value.chars().count();
                    cx.notify();
                }),
            )
            .on_key_down(cx.listener(Self::handle_key_down));

        if self.monospace {
            container = container.font_family(mono_font());
        }

        if is_empty {
            let mut inner = row().items_center().min_w_0();
            if focused {
                inner = inner.child(
                    div()
                        .w(px(1.5))
                        .h(px(16.))
                        .mr(px(2.))
                        .bg(rgb(t.accent)),
                );
            }
            inner = inner.child(
                div()
                    .text_color(rgb(t.muted))
                    .opacity(0.75)
                    .whitespace_nowrap()
                    .child(self.placeholder.clone()),
            );
            container.child(inner)
        } else if self.select_all && focused {
            container.child(
                div()
                    .px(px(3.))
                    .rounded(px(4.))
                    .bg(rgb(t.tint))
                    .text_color(rgb(t.on_tint))
                    .whitespace_nowrap()
                    .child(display_str),
            )
        } else {
            let mut inner = row().items_center().min_w_0().text_color(rgb(t.ink));
            if !before.is_empty() {
                inner = inner.child(div().whitespace_nowrap().child(before));
            }
            if focused {
                inner = inner.child(div().w(px(1.5)).h(px(16.)).bg(rgb(t.accent)));
            }
            if !after.is_empty() {
                inner = inner.child(div().whitespace_nowrap().child(after));
            }
            container.child(inner)
        }
    }
}

impl Focusable for TextInput {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for TextInput {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let pref = self
            .theme_pref
            .lock()
            .map(|p| *p)
            .unwrap_or(ThemePref::System);
        let t = match pref {
            ThemePref::Light => Theme::LIGHT,
            ThemePref::Dark => Theme::DARK,
            ThemePref::System => Theme::system(window.appearance()),
        };
        self.render_themed(t, window, cx)
    }
}
