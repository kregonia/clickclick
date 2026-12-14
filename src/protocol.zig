const std = @import("std");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Ip4Address = Io.net.Ip4Address;
const Ip6Address = Io.net.Ip6Address;

pub const magic = [2]u8{ 'C', 'K' };
pub const protocol_version: u8 = 1;
pub const header_len: usize = 4;
pub const encrypted_header_len: usize = 12; // magic(2) + version(1) + type(1) + counter(8)
pub const aead_tag_len: usize = 16;
pub const max_udp_packet_size: usize = 2048;
pub const default_mtu: u16 = 1380;

pub const MsgType = enum(u8) {
    register = 1,
    register_ack = 2,
    peer_info = 3,
    punch_init = 4,
    punch_ack = 5,
    data = 6,
    keepalive = 7,
    probe_ping = 8,
    probe_pong = 9,
};

pub const Endpoint = struct {
    pub const wire_size: usize = 19; // family(1) + port(2) + addr(16)

    addr: IpAddress,

    pub fn fromIpAddress(ip: IpAddress) Endpoint {
        return .{ .addr = ip };
    }

    pub fn toIpAddress(self: Endpoint) IpAddress {
        return self.addr;
    }

    pub fn encode(self: Endpoint, out: *[wire_size]u8) void {
        @memset(out, 0);
        switch (self.addr) {
            .ip4 => |ip4| {
                out[0] = 4;
                std.mem.writeInt(u16, out[1..3], ip4.port, .big);
                @memcpy(out[3..7], &ip4.bytes);
            },
            .ip6 => |ip6| {
                out[0] = 6;
                std.mem.writeInt(u16, out[1..3], ip6.port, .big);
                @memcpy(out[3..19], &ip6.bytes);
            },
        }
    }

    pub fn decode(in: *const [wire_size]u8) error{InvalidEndpoint}!Endpoint {
        const family = in[0];
        const port = std.mem.readInt(u16, in[1..3], .big);
        return switch (family) {
            4 => .{ .addr = .{ .ip4 = .{
                .bytes = in[3..7].*,
                .port = port,
            } } },
            6 => .{ .addr = .{ .ip6 = .{
                .bytes = in[3..19].*,
                .port = port,
            } } },
            else => error.InvalidEndpoint,
        };
    }

    pub fn eql(a: Endpoint, b: Endpoint) bool {
        return a.addr.eql(&b.addr);
    }
};

pub const RegisterMsg = struct {
    pub const wire_size: usize = header_len + 32 + 16 + 32 + 1 + Endpoint.wire_size; // 104

    room_hash: [32]u8,
    peer_id: [16]u8,
    pubkey: [32]u8,
    local_ep: ?Endpoint,

    pub fn encode(self: RegisterMsg, out: *[wire_size]u8) void {
        writeCommonHeader(out[0..4], .register);
        @memcpy(out[4..36], &self.room_hash);
        @memcpy(out[36..52], &self.peer_id);
        @memcpy(out[52..84], &self.pubkey);
        if (self.local_ep) |ep| {
            out[84] = 1;
            ep.encode(out[85..104]);
        } else {
            out[84] = 0;
            @memset(out[85..104], 0);
        }
    }

    pub fn decode(buf: []const u8) error{ InvalidPacket, InvalidEndpoint }!RegisterMsg {
        if (buf.len < wire_size) return error.InvalidPacket;
        const msg_type = try parseCommonHeader(buf);
        if (msg_type != .register) return error.InvalidPacket;
        const has_local = buf[84] != 0;
        const local_ep: ?Endpoint = if (has_local) try Endpoint.decode(buf[85..104]) else null;
        return .{
            .room_hash = buf[4..36].*,
            .peer_id = buf[36..52].*,
            .pubkey = buf[52..84].*,
            .local_ep = local_ep,
        };
    }
};

pub const RegisterAckMsg = struct {
    pub const wire_size: usize = header_len + Endpoint.wire_size + 1; // 24

    observed_ep: Endpoint,
    peers_in_room: u8,

    pub fn encode(self: RegisterAckMsg, out: *[wire_size]u8) void {
        writeCommonHeader(out[0..4], .register_ack);
        self.observed_ep.encode(out[4..23]);
        out[23] = self.peers_in_room;
    }

    pub fn decode(buf: []const u8) error{ InvalidPacket, InvalidEndpoint }!RegisterAckMsg {
        if (buf.len < wire_size) return error.InvalidPacket;
        const msg_type = try parseCommonHeader(buf);
        if (msg_type != .register_ack) return error.InvalidPacket;
        return .{
            .observed_ep = try Endpoint.decode(buf[4..23]),
            .peers_in_room = buf[23],
        };
    }
};

pub const PeerInfoMsg = struct {
    pub const wire_size: usize = header_len + 16 + 32 + Endpoint.wire_size + 1 + Endpoint.wire_size; // 91

    peer_id: [16]u8,
    pubkey: [32]u8,
    public_ep: Endpoint,
    local_ep: ?Endpoint,

    pub fn encode(self: PeerInfoMsg, out: *[wire_size]u8) void {
        writeCommonHeader(out[0..4], .peer_info);
        @memcpy(out[4..20], &self.peer_id);
        @memcpy(out[20..52], &self.pubkey);
        self.public_ep.encode(out[52..71]);
        if (self.local_ep) |ep| {
            out[71] = 1;
            ep.encode(out[72..91]);
        } else {
            out[71] = 0;
            @memset(out[72..91], 0);
        }
    }

    pub fn decode(buf: []const u8) error{ InvalidPacket, InvalidEndpoint }!PeerInfoMsg {
        if (buf.len < wire_size) return error.InvalidPacket;
        const msg_type = try parseCommonHeader(buf);
        if (msg_type != .peer_info) return error.InvalidPacket;
        const has_local = buf[71] != 0;
        const local_ep: ?Endpoint = if (has_local) try Endpoint.decode(buf[72..91]) else null;
        return .{
            .peer_id = buf[4..20].*,
            .pubkey = buf[20..52].*,
            .public_ep = try Endpoint.decode(buf[52..71]),
            .local_ep = local_ep,
        };
    }
};

pub const PunchMsg = struct {
    pub const wire_size: usize = header_len + 16 + 32 + 16 + 32; // 100

    msg_type: MsgType, // .punch_init or .punch_ack
    peer_id: [16]u8,
    pubkey: [32]u8,
    nonce: [16]u8,
    mac: [32]u8,

    pub fn encode(self: PunchMsg, out: *[wire_size]u8) void {
        writeCommonHeader(out[0..4], self.msg_type);
        @memcpy(out[4..20], &self.peer_id);
        @memcpy(out[20..52], &self.pubkey);
        @memcpy(out[52..68], &self.nonce);
        @memcpy(out[68..100], &self.mac);
    }

    pub fn decode(buf: []const u8) error{InvalidPacket}!PunchMsg {
        if (buf.len < wire_size) return error.InvalidPacket;
        const msg_type = try parseCommonHeader(buf);
        if (msg_type != .punch_init and msg_type != .punch_ack) return error.InvalidPacket;
        return .{
            .msg_type = msg_type,
            .peer_id = buf[4..20].*,
            .pubkey = buf[20..52].*,
            .nonce = buf[52..68].*,
            .mac = buf[68..100].*,
        };
    }
};

pub fn writeCommonHeader(out: *[header_len]u8, msg_type: MsgType) void {
    out[0] = magic[0];
    out[1] = magic[1];
    out[2] = protocol_version;
    out[3] = @intFromEnum(msg_type);
}

pub fn parseCommonHeader(buf: []const u8) error{InvalidPacket}!MsgType {
    if (buf.len < header_len) return error.InvalidPacket;
    if (buf[0] != magic[0] or buf[1] != magic[1]) return error.InvalidPacket;
    if (buf[2] != protocol_version) return error.InvalidPacket;
    return std.enums.fromInt(MsgType, buf[3]) orelse return error.InvalidPacket;
}

pub fn writeEncryptedHeader(out: *[encrypted_header_len]u8, msg_type: MsgType, counter: u64) void {
    writeCommonHeader(out[0..4], msg_type);
    std.mem.writeInt(u64, out[4..12], counter, .big);
}

pub fn parseEncryptedHeader(buf: []const u8) error{InvalidPacket}!struct { msg_type: MsgType, counter: u64 } {
    if (buf.len < encrypted_header_len + aead_tag_len) return error.InvalidPacket;
    const msg_type = try parseCommonHeader(buf);
    return .{
        .msg_type = msg_type,
        .counter = std.mem.readInt(u64, buf[4..12], .big),
    };
}

/// Formats an IpAddress into a stack buffer for logging.
pub fn formatIpAddr(addr: IpAddress, buf: []u8) []const u8 {
    var w: Io.Writer = .fixed(buf);
    w.print("{f}", .{addr}) catch return "<addr>";
    return w.buffered();
}

/// Parses an IPv4 CIDR string like "10.10.0.1/24".
pub const Cidr4 = struct {
    ip: [4]u8,
    prefix: u8,

    pub fn parse(text: []const u8) error{InvalidCidr}!Cidr4 {
        const slash = std.mem.findScalar(u8, text, '/') orelse return error.InvalidCidr;
        const ip_part = text[0..slash];
        const prefix_part = text[slash + 1 ..];
        const ip4 = Ip4Address.parse(ip_part, 0) catch return error.InvalidCidr;
        const prefix = std.fmt.parseInt(u8, prefix_part, 10) catch return error.InvalidCidr;
        if (prefix == 0 or prefix > 32) return error.InvalidCidr;
        return .{ .ip = ip4.bytes, .prefix = prefix };
    }

    pub fn netmask(self: Cidr4) [4]u8 {
        const mask_u32: u32 = if (self.prefix == 32) 0xFFFFFFFF else (~@as(u32, 0)) << @intCast(32 - self.prefix);
        var out: [4]u8 = undefined;
        std.mem.writeInt(u32, &out, mask_u32, .big);
        return out;
    }

    pub fn network(self: Cidr4) [4]u8 {
        const mask = self.netmask();
        return .{
            self.ip[0] & mask[0],
            self.ip[1] & mask[1],
            self.ip[2] & mask[2],
            self.ip[3] & mask[3],
        };
    }

    pub fn formatIp(ip: [4]u8, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch "0.0.0.0";
    }
};

test "endpoint roundtrip ipv4 and ipv6" {
    const ep4 = Endpoint.fromIpAddress(.{ .ip4 = .{ .bytes = .{ 198, 51, 100, 42 }, .port = 51820 } });
    var raw4: [Endpoint.wire_size]u8 = undefined;
    ep4.encode(&raw4);
    const dec4 = try Endpoint.decode(&raw4);
    try std.testing.expect(ep4.eql(dec4));

    const ep6 = Endpoint.fromIpAddress(try IpAddress.parseIp6("2001:db8::1", 40000));
    var raw6: [Endpoint.wire_size]u8 = undefined;
    ep6.encode(&raw6);
    const dec6 = try Endpoint.decode(&raw6);
    try std.testing.expect(ep6.eql(dec6));
}

test "register and peer_info roundtrip" {
    const reg = RegisterMsg{
        .room_hash = @splat(0xAA),
        .peer_id = @splat(0x11),
        .pubkey = @splat(0x22),
        .local_ep = Endpoint.fromIpAddress(.{ .ip4 = .{ .bytes = .{ 192, 168, 1, 10 }, .port = 54321 } }),
    };
    var reg_buf: [RegisterMsg.wire_size]u8 = undefined;
    reg.encode(&reg_buf);
    const reg_dec = try RegisterMsg.decode(&reg_buf);
    try std.testing.expectEqualSlices(u8, &reg.room_hash, &reg_dec.room_hash);
    try std.testing.expectEqualSlices(u8, &reg.peer_id, &reg_dec.peer_id);
    try std.testing.expectEqualSlices(u8, &reg.pubkey, &reg_dec.pubkey);
    try std.testing.expect(reg.local_ep.?.eql(reg_dec.local_ep.?));

    const info = PeerInfoMsg{
        .peer_id = @splat(0x33),
        .pubkey = @splat(0x44),
        .public_ep = Endpoint.fromIpAddress(.{ .ip4 = .{ .bytes = .{ 203, 0, 113, 9 }, .port = 12345 } }),
        .local_ep = null,
    };
    var info_buf: [PeerInfoMsg.wire_size]u8 = undefined;
    info.encode(&info_buf);
    const info_dec = try PeerInfoMsg.decode(&info_buf);
    try std.testing.expectEqualSlices(u8, &info.peer_id, &info_dec.peer_id);
    try std.testing.expectEqualSlices(u8, &info.pubkey, &info_dec.pubkey);
    try std.testing.expect(info.public_ep.eql(info_dec.public_ep));
    try std.testing.expect(info_dec.local_ep == null);
}

test "cidr4 parse and netmask" {
    const cidr = try Cidr4.parse("10.10.0.2/24");
    try std.testing.expectEqual([4]u8{ 10, 10, 0, 2 }, cidr.ip);
    try std.testing.expectEqual(@as(u8, 24), cidr.prefix);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 0 }, cidr.netmask());
    try std.testing.expectEqual([4]u8{ 10, 10, 0, 0 }, cidr.network());
}
