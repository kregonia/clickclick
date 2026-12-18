//! 紧凑的房间邀请码（`ckck://v1/<base64url>`），支持从聊天消息中自动提取并自动顺延好友虚拟 IP，避免冲突。
use crate::config::{suggest_next_ip, GuiConfig};

const INVITE_PREFIX: &str = "ckck://v1/";

#[derive(Debug, Clone)]
pub struct DecodedInvite {
    pub room: String,
    pub secret: String,
    pub signal: String,
    pub relay: String,
    pub direct: String,
    pub suggested_ip: String,
    pub mtu: u16,
}

/// 生成面向好友的邀请码（自动把虚拟 IP 顺延一位，如房主 `.1` -> 好友默认 `.2`）。
pub fn encode_invite(cfg: &GuiConfig) -> Result<String, String> {
    if cfg.room.trim().is_empty() {
        return Err("请先填写房间名".to_string());
    }
    if cfg.secret.trim().is_empty() {
        return Err("请先填写或生成共享密钥（Secret）".to_string());
    }
    if cfg.signal.trim().is_empty() && cfg.direct.trim().is_empty() {
        return Err("请至少填写公网信令地址（Signal）或直连地址（Direct）".to_string());
    }

    let next_ip = suggest_next_ip(&cfg.ip);
    let mut lines = Vec::new();
    lines.push(format!("r={}", sanitize_line(&cfg.room)));
    lines.push(format!("k={}", sanitize_line(&cfg.secret)));
    if !cfg.signal.trim().is_empty() {
        lines.push(format!("s={}", sanitize_line(&cfg.signal)));
    }
    if !cfg.relay.trim().is_empty() {
        lines.push(format!("y={}", sanitize_line(&cfg.relay)));
    }
    if !cfg.direct.trim().is_empty() {
        lines.push(format!("d={}", sanitize_line(&cfg.direct)));
    }
    lines.push(format!("i={}", sanitize_line(&next_ip)));
    lines.push(format!("m={}", cfg.mtu));

    let payload = lines.join("\n");
    Ok(format!("{INVITE_PREFIX}{}", b64url_encode(payload.as_bytes())))
}

/// 从纯邀请码或整段微信/QQ 聊天消息中提取并解析 `ckck://v1/...`。
pub fn decode_invite(raw: &str) -> Result<DecodedInvite, String> {
    let start = raw
        .find(INVITE_PREFIX)
        .ok_or_else(|| "剪贴板中未找到有效的 ckck://v1/ 邀请码".to_string())?;
    let rest = &raw[start + INVITE_PREFIX.len()..];
    let token: String = rest
        .chars()
        .take_while(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .collect();
    if token.is_empty() {
        return Err("邀请码内容为空".to_string());
    }

    let bytes = b64url_decode(&token).map_err(|_| "邀请码格式损坏或被截断".to_string())?;
    let text = String::from_utf8(bytes).map_err(|_| "邀请码编码无效".to_string())?;

    let mut out = DecodedInvite {
        room: String::new(),
        secret: String::new(),
        signal: String::new(),
        relay: String::new(),
        direct: String::new(),
        suggested_ip: "10.10.0.2/24".to_string(),
        mtu: 1380,
    };

    for line in text.lines() {
        let Some((k, v)) = line.split_once('=') else {
            continue;
        };
        match k {
            "r" => out.room = v.to_string(),
            "k" => out.secret = v.to_string(),
            "s" => out.signal = v.to_string(),
            "y" => out.relay = v.to_string(),
            "d" => out.direct = v.to_string(),
            "i" => out.suggested_ip = v.to_string(),
            "m" => {
                if let Ok(m) = v.parse::<u16>() {
                    out.mtu = m;
                }
            }
            _ => {}
        }
    }

    if out.room.is_empty() || out.secret.is_empty() {
        return Err("邀请码缺少房间名或密钥".to_string());
    }
    Ok(out)
}

impl DecodedInvite {
    pub fn apply_to(&self, base: &GuiConfig) -> GuiConfig {
        let mut cfg = base.clone();
        cfg.mode = "up".to_string();
        cfg.room = self.room.clone();
        cfg.secret = self.secret.clone();
        cfg.signal = self.signal.clone();
        cfg.relay = self.relay.clone();
        cfg.direct = self.direct.clone();
        cfg.ip = self.suggested_ip.clone();
        cfg.mtu = self.mtu;
        cfg
    }
}

fn sanitize_line(s: &str) -> String {
    s.trim().replace(['\r', '\n'], "")
}

const B64_TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

fn b64url_encode(input: &[u8]) -> String {
    let mut out = String::with_capacity((input.len() * 4).div_ceil(3));
    let mut i = 0;
    while i + 3 <= input.len() {
        let n = ((input[i] as u32) << 16) | ((input[i + 1] as u32) << 8) | (input[i + 2] as u32);
        out.push(B64_TABLE[((n >> 18) & 63) as usize] as char);
        out.push(B64_TABLE[((n >> 12) & 63) as usize] as char);
        out.push(B64_TABLE[((n >> 6) & 63) as usize] as char);
        out.push(B64_TABLE[(n & 63) as usize] as char);
        i += 3;
    }
    match input.len() - i {
        1 => {
            let n = (input[i] as u32) << 16;
            out.push(B64_TABLE[((n >> 18) & 63) as usize] as char);
            out.push(B64_TABLE[((n >> 12) & 63) as usize] as char);
        }
        2 => {
            let n = ((input[i] as u32) << 16) | ((input[i + 1] as u32) << 8);
            out.push(B64_TABLE[((n >> 18) & 63) as usize] as char);
            out.push(B64_TABLE[((n >> 12) & 63) as usize] as char);
            out.push(B64_TABLE[((n >> 6) & 63) as usize] as char);
        }
        _ => {}
    }
    out
}

fn b64url_val(b: u8) -> Result<u32, ()> {
    match b {
        b'A'..=b'Z' => Ok((b - b'A') as u32),
        b'a'..=b'z' => Ok((b - b'a' + 26) as u32),
        b'0'..=b'9' => Ok((b - b'0' + 52) as u32),
        b'-' => Ok(62),
        b'_' => Ok(63),
        _ => Err(()),
    }
}

fn b64url_decode(s: &str) -> Result<Vec<u8>, ()> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len() * 3 / 4);
    let mut i = 0;
    while i + 4 <= bytes.len() {
        let n = (b64url_val(bytes[i])? << 18)
            | (b64url_val(bytes[i + 1])? << 12)
            | (b64url_val(bytes[i + 2])? << 6)
            | b64url_val(bytes[i + 3])?;
        out.push(((n >> 16) & 0xff) as u8);
        out.push(((n >> 8) & 0xff) as u8);
        out.push((n & 0xff) as u8);
        i += 4;
    }
    match bytes.len() - i {
        0 => Ok(out),
        2 => {
            let n = (b64url_val(bytes[i])? << 18) | (b64url_val(bytes[i + 1])? << 12);
            out.push(((n >> 16) & 0xff) as u8);
            Ok(out)
        }
        3 => {
            let n = (b64url_val(bytes[i])? << 18)
                | (b64url_val(bytes[i + 1])? << 12)
                | (b64url_val(bytes[i + 2])? << 6);
            out.push(((n >> 16) & 0xff) as u8);
            out.push(((n >> 8) & 0xff) as u8);
            Ok(out)
        }
        _ => Err(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invite_encode_decode_and_extract_from_chat() {
        let mut cfg = GuiConfig::default();
        cfg.room = "mc-friends".into();
        cfg.secret = "0123456789abcdef0123456789abcdef".into();
        cfg.signal = "signal.kregonia.shop:9876".into();
        cfg.ip = "10.10.0.1/24".into();
        cfg.mtu = 1360;

        let link = encode_invite(&cfg).unwrap();
        assert!(link.starts_with("ckck://v1/"));

        let chat = format!("今晚开黑 MC！打开 ClickClick 粘贴加入：{link} （别忘了点启动）");
        let parsed = decode_invite(&chat).unwrap();
        assert_eq!(parsed.room, "mc-friends");
        assert_eq!(parsed.secret, "0123456789abcdef0123456789abcdef");
        assert_eq!(parsed.signal, "signal.kregonia.shop:9876");
        assert_eq!(parsed.suggested_ip, "10.10.0.2/24");
        assert_eq!(parsed.mtu, 1360);
    }
}
