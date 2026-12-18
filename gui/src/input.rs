//! 增强版原生 GPUI 单行文本输入框（支持点击聚焦、双击全选、Tab 焦点切换、词级退格、超长文本尾随显示与剪贴板）。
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
            focus: cx.focus_handle().tab_stop(true),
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

    fn delete_word_backward(&mut self) {
        if self.select_all {
            self.clear_if_selected();
            return;
        }
        if self.cursor == 0 {
            return;
        }
        let chars: Vec<char> = self.value.chars().collect();
        let mut idx = self.cursor.min(chars.len());
        while idx > 0 && chars[idx - 1].is_whitespace() {
            idx -= 1;
        }
        while idx > 0 && !chars[idx - 1].is_whitespace() && !matches!(chars[idx - 1], '/' | '.' | ':' | '-') {
            idx -= 1;
        }
        if idx == self.cursor && idx > 0 {
            idx -= 1;
        }
        let start = self.char_to_byte(idx);
        let end = self.char_to_byte(self.cursor);
        self.value.replace_range(start..end, "");
        self.cursor = idx;
    }

    fn handle_key_down(
        &mut self,
        event: &KeyDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let ks = &event.keystroke;
        let cmd = ks.modifiers.platform || ks.modifiers.control;

        if ks.key == "tab" {
            self.select_all = false;
            if ks.modifiers.shift {
                window.focus_prev();
            } else {
                window.focus_next();
            }
            cx.notify();
            return;
        }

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
                "backspace" => {
                    self.delete_word_backward();
                    cx.notify();
                    return;
                }
                _ => return,
            }
        }

        let len = self.value.chars().count();
        match ks.key.as_str() {
            "backspace" => {
                if ks.modifiers.alt {
                    self.delete_word_backward();
                } else if self.select_all {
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
        let total = display_chars.len();
        let cursor_pos = self.cursor.min(total);

        // Keep cursor visible when text is long (e.g. 64-char hex secret)
        const MAX_VISIBLE: usize = 54;
        let (win_start, win_end) = if total > MAX_VISIBLE && focused {
            let end = cursor_pos.max(MAX_VISIBLE).min(total);
            let start = end.saturating_sub(MAX_VISIBLE);
            (start, end)
        } else {
            (0, total)
        };
        let visible_cursor = cursor_pos.saturating_sub(win_start);
        let before: String = display_chars[win_start..win_start + visible_cursor]
            .iter()
            .collect();
        let after: String = display_chars[win_start + visible_cursor..win_end]
            .iter()
            .collect();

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
                cx.listener(|this, ev: &gpui::MouseDownEvent, window, cx| {
                    window.focus(&this.focus);
                    if ev.click_count >= 2 && !this.value.is_empty() {
                        this.select_all = true;
                        this.cursor = this.value.chars().count();
                    } else {
                        this.select_all = false;
                        this.cursor = this.value.chars().count();
                    }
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
                inner = inner.child(div().w(px(1.5)).h(px(16.)).mr(px(2.)).bg(rgb(t.accent)));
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
            if win_start > 0 {
                inner = inner.child(
                    div()
                        .text_color(rgb(t.muted))
                        .mr(px(2.))
                        .child("…"),
                );
            }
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
