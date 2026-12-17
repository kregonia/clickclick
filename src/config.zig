const std = @import("std");
const Io = std.Io;

pub const Mode = enum {
    up,
    signal,
};

pub const ParsedConfig = struct {
    mode: ?Mode = null,

    // [network] / top-level peer options
    room: ?[]const u8 = null,
    secret: ?[]const u8 = null,
    ip: ?[]const u8 = null,
    signal: ?[]const u8 = null,
    relay: ?[]const u8 = null,
    direct: ?[]const u8 = null,
    local_ip: ?[]const u8 = null,
    tun_name: ?[]const u8 = null,
    port: ?u16 = null,
    mtu: ?u16 = null,
    keepalive: ?u32 = null,
    reconnect_after: ?u32 = null,
    relay_fallback_ms: ?u32 = null,
    direct_probe_sec: ?u32 = null,
    no_relay: ?bool = null,
    force_relay: ?bool = null,
    no_reconnect: ?bool = null,
    no_tun: ?bool = null,

    // [signal] options
    signal_listen: ?[]const u8 = null,
    signal_ttl: ?u32 = null,
    signal_no_relay: ?bool = null,
};

pub const ParseError = error{
    InvalidSyntax,
    InvalidSection,
    UnknownKey,
    InvalidValue,
};

const Section = enum {
    root,
    network,
    signal,
};

fn stripInlineComment(raw: []const u8) []const u8 {
    var in_single = false;
    var in_double = false;
    var escaped = false;
    for (raw, 0..) |ch, idx| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (ch == '\\' and in_double) {
            escaped = true;
            continue;
        }
        if (ch == '\'' and !in_double) {
            in_single = !in_single;
            continue;
        }
        if (ch == '"' and !in_single) {
            in_double = !in_double;
            continue;
        }
        if (ch == '#' and !in_single and !in_double) {
            return raw[0..idx];
        }
    }
    return raw;
}

fn unquote(raw: []const u8) ParseError![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r");
    if (trimmed.len >= 2) {
        if ((trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') or
            (trimmed[0] == '\'' and trimmed[trimmed.len - 1] == '\''))
        {
            return trimmed[1 .. trimmed.len - 1];
        }
    }
    if (trimmed.len > 0 and (trimmed[0] == '"' or trimmed[0] == '\'')) {
        return error.InvalidSyntax;
    }
    return trimmed;
}

fn parseBool(raw: []const u8) ParseError!bool {
    const s = try unquote(raw);
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "1") or std.mem.eql(u8, s, "yes")) return true;
    if (std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "no")) return false;
    return error.InvalidValue;
}

fn parseInt(comptime T: type, raw: []const u8) ParseError!T {
    const s = try unquote(raw);
    return std.fmt.parseInt(T, s, 10) catch return error.InvalidValue;
}

/// Parses a TOML-like configuration string into `ParsedConfig`.
/// Returned string slices borrow directly from `content`.
pub fn parse(content: []const u8) ParseError!ParsedConfig {
    var cfg = ParsedConfig{};
    var section: Section = .root;

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const clean = std.mem.trim(u8, stripInlineComment(raw_line), " \t\r");
        if (clean.len == 0) continue;

        if (clean[0] == '[') {
            if (clean[clean.len - 1] != ']') return error.InvalidSyntax;
            const sec_name = std.mem.trim(u8, clean[1 .. clean.len - 1], " \t");
            if (std.mem.eql(u8, sec_name, "network") or std.mem.eql(u8, sec_name, "up") or std.mem.eql(u8, sec_name, "peer")) {
                section = .network;
            } else if (std.mem.eql(u8, sec_name, "signal") or std.mem.eql(u8, sec_name, "server")) {
                section = .signal;
            } else {
                return error.InvalidSection;
            }
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, clean, '=') orelse return error.InvalidSyntax;
        const key = std.mem.trim(u8, clean[0..eq], " \t");
        const val_raw = std.mem.trim(u8, clean[eq + 1 ..], " \t");
        if (key.len == 0) return error.InvalidSyntax;

        if (section == .signal) {
            if (std.mem.eql(u8, key, "listen")) {
                cfg.signal_listen = try unquote(val_raw);
            } else if (std.mem.eql(u8, key, "ttl")) {
                cfg.signal_ttl = try parseInt(u32, val_raw);
            } else if (std.mem.eql(u8, key, "no_relay")) {
                cfg.signal_no_relay = try parseBool(val_raw);
            } else if (std.mem.eql(u8, key, "relay")) {
                cfg.signal_no_relay = !(try parseBool(val_raw));
            } else {
                return error.UnknownKey;
            }
            continue;
        }

        // Root or [network] section
        if (std.mem.eql(u8, key, "mode")) {
            const m = try unquote(val_raw);
            if (std.mem.eql(u8, m, "up")) {
                cfg.mode = .up;
            } else if (std.mem.eql(u8, m, "signal")) {
                cfg.mode = .signal;
            } else {
                return error.InvalidValue;
            }
        } else if (std.mem.eql(u8, key, "room")) {
            cfg.room = try unquote(val_raw);
        } else if (std.mem.eql(u8, key, "secret")) {
            cfg.secret = try unquote(val_raw);
        } else if (std.mem.eql(u8, key, "ip")) {
            cfg.ip = try unquote(val_raw);
        } else if (std.mem.eql(u8, key, "signal")) {
            const s = try unquote(val_raw);
            cfg.signal = if (s.len > 0) s else null;
        } else if (std.mem.eql(u8, key, "relay")) {
            const s = try unquote(val_raw);
            cfg.relay = if (s.len > 0) s else null;
        } else if (std.mem.eql(u8, key, "direct")) {
            const s = try unquote(val_raw);
            cfg.direct = if (s.len > 0) s else null;
        } else if (std.mem.eql(u8, key, "local_ip")) {
            const s = try unquote(val_raw);
            cfg.local_ip = if (s.len > 0) s else null;
        } else if (std.mem.eql(u8, key, "tun_name")) {
            const s = try unquote(val_raw);
            cfg.tun_name = if (s.len > 0) s else null;
        } else if (std.mem.eql(u8, key, "port")) {
            cfg.port = try parseInt(u16, val_raw);
        } else if (std.mem.eql(u8, key, "mtu")) {
            cfg.mtu = try parseInt(u16, val_raw);
        } else if (std.mem.eql(u8, key, "keepalive")) {
            cfg.keepalive = try parseInt(u32, val_raw);
        } else if (std.mem.eql(u8, key, "reconnect_after")) {
            cfg.reconnect_after = try parseInt(u32, val_raw);
        } else if (std.mem.eql(u8, key, "relay_fallback_ms")) {
            cfg.relay_fallback_ms = try parseInt(u32, val_raw);
        } else if (std.mem.eql(u8, key, "direct_probe_sec")) {
            cfg.direct_probe_sec = try parseInt(u32, val_raw);
        } else if (std.mem.eql(u8, key, "no_relay")) {
            cfg.no_relay = try parseBool(val_raw);
        } else if (std.mem.eql(u8, key, "force_relay")) {
            cfg.force_relay = try parseBool(val_raw);
        } else if (std.mem.eql(u8, key, "no_reconnect")) {
            cfg.no_reconnect = try parseBool(val_raw);
        } else if (std.mem.eql(u8, key, "no_tun")) {
            cfg.no_tun = try parseBool(val_raw);
        } else if (section == .root and std.mem.eql(u8, key, "listen")) {
            cfg.signal_listen = try unquote(val_raw);
        } else if (section == .root and std.mem.eql(u8, key, "ttl")) {
            cfg.signal_ttl = try parseInt(u32, val_raw);
        } else {
            return error.UnknownKey;
        }
    }

    return cfg;
}

pub fn loadFile(allocator: std.mem.Allocator, io: Io, path: []const u8) !struct { raw: []u8, parsed: ParsedConfig } {
    const raw = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024));
    errdefer allocator.free(raw);
    const parsed = try parse(raw);
    return .{ .raw = raw, .parsed = parsed };
}

pub fn renderSampleConfig(allocator: std.mem.Allocator, secret_hex: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\# clickclick (ckck) v0.2.0 配置文件
        \\# 用法:
        \\#   sudo ckck up -c ckck.toml       # 加入多节点 P2P 虚拟局域网
        \\#   ckck signal -c ckck.toml        # 在公网服务器启动信令 + 零知识中继
        \\#   sudo ckck -c ckck.toml          # 按下方 mode 自动运行
        \\
        \\mode = "up"
        \\
        \\[network]
        \\room = "mc-weekend"
        \\secret = "{s}"
        \\# 组网内每台设备设置唯一虚拟 IP（如 10.10.0.1/24、10.10.0.2/24、10.10.0.3/24）
        \\ip = "10.10.0.1/24"
        \\# 公网信令与中继节点（UDP 9876）；若双端直连成功，可随时关闭公网节点
        \\signal = "127.0.0.1:9876"
        \\# 可选：单独指定加密中继地址（默认复用 signal）；如不需要中继可设 no_relay = true
        \\# relay = "127.0.0.1:9876"
        \\# 可选：已知对端地址时跳过信令
        \\# direct = "192.168.1.20:51820"
        \\port = 0
        \\mtu = 1380
        \\keepalive = 10
        \\reconnect_after = 20
        \\# 双对称 NAT 下 UDP 打洞超时后自动降级加密中继的等待时间（毫秒）
        \\relay_fallback_ms = 3000
        \\# 中继模式下后台持续探测直连升级的周期（秒）
        \\direct_probe_sec = 5
        \\no_relay = false
        \\no_reconnect = false
        \\no_tun = false
        \\
        \\[signal]
        \\listen = "0.0.0.0:9876"
        \\ttl = 60
        \\no_relay = false
        \\
    , .{secret_hex});
}

test "parse full toml-like config with comments and sections" {
    const sample =
        \\# comment line
        \\mode = "up"
        \\
        \\[network]
        \\room = "overcooked-party" # inline comment
        \\secret = "abc123#notacomment"
        \\ip = "10.10.0.3/24"
        \\signal = "203.0.113.10:9876"
        \\port = 51820
        \\mtu = 1360
        \\keepalive = 8
        \\relay_fallback_ms = 2500
        \\direct_probe_sec = 4
        \\no_relay = false
        \\no_tun = true
        \\
        \\[signal]
        \\listen = "0.0.0.0:9999"
        \\ttl = 90
        \\no_relay = true
    ;

    const cfg = try parse(sample);
    try std.testing.expectEqual(Mode.up, cfg.mode.?);
    try std.testing.expectEqualStrings("overcooked-party", cfg.room.?);
    try std.testing.expectEqualStrings("abc123#notacomment", cfg.secret.?);
    try std.testing.expectEqualStrings("10.10.0.3/24", cfg.ip.?);
    try std.testing.expectEqualStrings("203.0.113.10:9876", cfg.signal.?);
    try std.testing.expectEqual(@as(u16, 51820), cfg.port.?);
    try std.testing.expectEqual(@as(u16, 1360), cfg.mtu.?);
    try std.testing.expectEqual(@as(u32, 8), cfg.keepalive.?);
    try std.testing.expectEqual(@as(u32, 2500), cfg.relay_fallback_ms.?);
    try std.testing.expectEqual(@as(u32, 4), cfg.direct_probe_sec.?);
    try std.testing.expectEqual(false, cfg.no_relay.?);
    try std.testing.expectEqual(true, cfg.no_tun.?);
    try std.testing.expectEqualStrings("0.0.0.0:9999", cfg.signal_listen.?);
    try std.testing.expectEqual(@as(u32, 90), cfg.signal_ttl.?);
    try std.testing.expectEqual(true, cfg.signal_no_relay.?);
}

test "renderSampleConfig produces valid parseable config" {
    const alloc = std.testing.allocator;
    const text = try renderSampleConfig(alloc, "0123456789abcdef0123456789abcdef");
    defer alloc.free(text);
    const parsed = try parse(text);
    try std.testing.expectEqual(Mode.up, parsed.mode.?);
    try std.testing.expectEqualStrings("mc-weekend", parsed.room.?);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", parsed.secret.?);
    try std.testing.expectEqual(@as(u32, 3000), parsed.relay_fallback_ms.?);
}
