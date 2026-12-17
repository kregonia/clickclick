const std = @import("std");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Ip4Address = Io.net.Ip4Address;
const Ip6Address = Io.net.Ip6Address;

pub const magic = [2]u8{ 'C', 'K' };
pub const protocol_version: u8 = 2;
pub const header_len: usize = 4;
pub const sender_tag_len: usize = 8;
/// magic(2) + version(1) + type(1) + sender_tag(8) + counter(8)
pub const encrypted_header_len: usize = 20;
pub const aead_tag_len: usize = 16;
/// header(4) + room_hash(32) + src_peer_id(16) + dst_peer_id(16)
pub const relay_header_len: usize = header_len + 32 + 16 + 16; // 68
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
    relay_forward = 10,
};

pub fn peerSenderTag(peer_id: [16]u8) [sender_tag_len]u8 {
    return peer_id[0..sender_tag_len].*;
}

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
    /// header(4) + room_hash(32) + peer_id(16) + pubkey(32) + virtual_ip(4) + has_local(1) + local_ep(19)
    pub const wire_size: usize = header_len + 32 + 16 + 32 + 4 + 1 + Endpoint.wire_size; // 108

    room_hash: [32]u8,
    peer_id: [16]u8,
    pubkey: [32]u8,
    virtual_ip: [4]u8,
    local_ep: ?Endpoint,

    pub fn encode(self: RegisterMsg, out: *[wire_size]u8) void {
        writeCommonHeader(out[0..4], .register);
        @memcpy(out[4..36], &self.room_hash);
        @memcpy(out[36..52], &self.peer_id);
        @memcpy(out[52..84], &self.pubkey);
        @memcpy(out[84..88], &self.virtual_ip);
        if (self.local_ep) |ep| {
            out[88] = 1;
            ep.encode(out[89..108]);
        } else {
            out[88] = 0;
            @memset(out[89..108], 0);
        }
    }

    pub fn decode(buf: []const u8) error{ InvalidPacket, InvalidEndpoint }!RegisterMsg {
        if (buf.len < wire_size) return error.InvalidPacket;
        const msg_type = try parseCommonHeader(buf);
        if (msg_type != .register) return error.InvalidPacket;
        const has_local = buf[88] != 0;
        const local_ep: ?Endpoint = if (has_local) try Endpoint.decode(buf[89..108]) else null;
        return .{
            .room_hash = buf[4..36].*,
            .peer_id = buf[36..52].*,
            .pubkey = buf[52..84].*,
            .virtual_ip = buf[84..88].*,
            .local_ep = local_ep,
        };
    }
};

pub const RegisterAckMsg = struct {
    /// header(4) + observed_ep(19) + peers_in_room(1) + relay_available(1)
    pub const wire_size: usize = header_len + Endpoint.wire_size + 2; // 25

    observed_ep: Endpoint,
    peers_in_room: u8,
    relay_available: bool,

    pub fn encode(self: RegisterAckMsg, out: *[wire_size]u8) void {
        writeCommonHeader(out[0..4], .register_ack);
        self.observed_ep.encode(out[4..23]);
        out[23] = self.peers_in_room;
        out[24] = if (self.relay_available) 1 else 0;
    }

    pub fn decode(buf: []const u8) error{ InvalidPacket, InvalidEndpoint }!RegisterAckMsg {
        if (buf.len < wire_size) return error.InvalidPacket;
        const msg_type = try parseCommonHeader(buf);
        if (msg_type != .register_ack) return error.InvalidPacket;
        return .{
            .observed_ep = try Endpoint.decode(buf[4..23]),
            .peers_in_room = buf[23],
            .relay_available = buf[24] != 0,
        };
    }
};

pub const PeerInfoMsg = struct {
    /// header(4) + peer_id(16) + pubkey(32) + virtual_ip(4) + public_ep(19) + has_local(1) + local_ep(19)
    pub const wire_size: usize = header_len + 16 + 32 + 4 + Endpoint.wire_size + 1 + Endpoint.wire_size; // 95

    peer_id: [16]u8,
    pubkey: [32]u8,
    virtual_ip: [4]u8,
    public_ep: Endpoint,
    local_ep: ?Endpoint,

    pub fn encode(self: PeerInfoMsg, out: *[wire_size]u8) void {
        writeCommonHeader(out[0..4], .peer_info);
        @memcpy(out[4..20], &self.peer_id);
        @memcpy(out[20..52], &self.pubkey);
        @memcpy(out[52..56], &self.virtual_ip);
        self.public_ep.encode(out[56..75]);
        if (self.local_ep) |ep| {
            out[75] = 1;
            ep.encode(out[76..95]);
        } else {
            out[75] = 0;
            @memset(out[76..95], 0);
        }
    }

    pub fn decode(buf: []const u8) error{ InvalidPacket, InvalidEndpoint }!PeerInfoMsg {
        if (buf.len < wire_size) return error.InvalidPacket;
        const msg_type = try parseCommonHeader(buf);
        if (msg_type != .peer_info) return error.InvalidPacket;
        const has_local = buf[75] != 0;
        const local_ep: ?Endpoint = if (has_local) try Endpoint.decode(buf[76..95]) else null;
        return .{
            .peer_id = buf[4..20].*,
            .pubkey = buf[20..52].*,
            .virtual_ip = buf[52..56].*,
            .public_ep = try Endpoint.decode(buf[56..75]),
            .local_ep = local_ep,
        };
    }
};

pub const PunchMsg = struct {
    /// header(4) + peer_id(16) + pubkey(32) + virtual_ip(4) + nonce(16) + mac(32)
    pub const wire_size: usize = header_len + 16 + 32 + 4 + 16 + 32; // 104

    msg_type: MsgType, // .punch_init or .punch_ack
    peer_id: [16]u8,
    pubkey: [32]u8,
    virtual_ip: [4]u8,
    nonce: [16]u8,
    mac: [32]u8,

    pub fn encode(self: PunchMsg, out: *[wire_size]u8) void {
        writeCommonHeader(out[0..4], self.msg_type);
        @memcpy(out[4..20], &self.peer_id);
        @memcpy(out[20..52], &self.pubkey);
        @memcpy(out[52..56], &self.virtual_ip);
        @memcpy(out[56..72], &self.nonce);
        @memcpy(out[72..104], &self.mac);
    }

    pub fn decode(buf: []const u8) error{InvalidPacket}!PunchMsg {
        if (buf.len < wire_size) return error.InvalidPacket;
        const msg_type = try parseCommonHeader(buf);
        if (msg_type != .punch_init and msg_type != .punch_ack) return error.InvalidPacket;
        return .{
            .msg_type = msg_type,
            .peer_id = buf[4..20].*,
            .pubkey = buf[20..52].*,
            .virtual_ip = buf[52..56].*,
            .nonce = buf[56..72].*,
            .mac = buf[72..104].*,
        };
    }
};

/// Zero-knowledge encrypted relay envelope.
/// The relay server only inspects room_hash + src_peer_id + dst_peer_id and
/// forwards the opaque end-to-end encrypted payload without ever seeing keys or plaintext.
pub const RelayForwardMsg = struct {
    room_hash: [32]u8,
    src_peer_id: [16]u8,
    dst_peer_id: [16]u8,
    payload: []const u8,

    pub fn encode(self: RelayForwardMsg, out: []u8) error{BufferTooSmall}![]u8 {
        const total = relay_header_len + self.payload.len;
        if (out.len < total) return error.BufferTooSmall;
        writeCommonHeader(out[0..4], .relay_forward);
        @memcpy(out[4..36], &self.room_hash);
        @memcpy(out[36..52], &self.src_peer_id);
        @memcpy(out[52..68], &self.dst_peer_id);
        @memcpy(out[68..total], self.payload);
        return out[0..total];
    }

    pub fn decode(buf: []const u8) error{InvalidPacket}!RelayForwardMsg {
        if (buf.len <= relay_header_len) return error.InvalidPacket;
        const msg_type = try parseCommonHeader(buf);
        if (msg_type != .relay_forward) return error.InvalidPacket;
        return .{
            .room_hash = buf[4..36].*,
            .src_peer_id = buf[36..52].*,
            .dst_peer_id = buf[52..68].*,
            .payload = buf[68..],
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

pub fn writeEncryptedHeader(
    out: *[encrypted_header_len]u8,
    msg_type: MsgType,
    sender_tag: [sender_tag_len]u8,
    counter: u64,
) void {
    writeCommonHeader(out[0..4], msg_type);
    @memcpy(out[4..12], &sender_tag);
    std.mem.writeInt(u64, out[12..20], counter, .big);
}

pub const EncryptedHeader = struct {
    msg_type: MsgType,
    sender_tag: [sender_tag_len]u8,
    counter: u64,
};

pub fn parseEncryptedHeader(buf: []const u8) error{InvalidPacket}!EncryptedHeader {
    if (buf.len < encrypted_header_len + aead_tag_len) return error.InvalidPacket;
    const msg_type = try parseCommonHeader(buf);
    return .{
        .msg_type = msg_type,
        .sender_tag = buf[4..12].*,
        .counter = std.mem.readInt(u64, buf[12..20], .big),
    };
}

/// Extracts the destination IPv4 address from a raw L3 IPv4 packet.
pub fn extractIpv4Dst(packet: []const u8) ?[4]u8 {
    if (packet.len < 20) return null;
    if ((packet[0] >> 4) != 4) return null;
    return packet[16..20].*;
}

/// Returns true if dst_ip is global broadcast (255.255.255.255),
/// subnet directed broadcast (e.g. 10.10.0.255), or IPv4 multicast (224.0.0.0/4, e.g. MC LAN 224.0.2.60).
pub fn isBroadcastOrMulticast(dst_ip: [4]u8, cidr: Cidr4) bool {
    if (std.mem.eql(u8, &dst_ip, &[4]u8{ 255, 255, 255, 255 })) return true;
    if ((dst_ip[0] & 0xF0) == 0xE0) return true; // 224.0.0.0/4 multicast
    if (cidr.prefix < 31) {
        const mask = cidr.netmask();
        const net = cidr.network();
        const bcast = [4]u8{
            net[0] | ~mask[0],
            net[1] | ~mask[1],
            net[2] | ~mask[2],
            net[3] | ~mask[3],
        };
        if (std.mem.eql(u8, &dst_ip, &bcast)) return true;
    }
    return false;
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

test "register, peer_info, and relay_forward roundtrip" {
    const reg = RegisterMsg{
        .room_hash = @splat(0xAA),
        .peer_id = @splat(0x11),
        .pubkey = @splat(0x22),
        .virtual_ip = .{ 10, 10, 0, 1 },
        .local_ep = Endpoint.fromIpAddress(.{ .ip4 = .{ .bytes = .{ 192, 168, 1, 10 }, .port = 54321 } }),
    };
    var reg_buf: [RegisterMsg.wire_size]u8 = undefined;
    reg.encode(&reg_buf);
    const reg_dec = try RegisterMsg.decode(&reg_buf);
    try std.testing.expectEqualSlices(u8, &reg.room_hash, &reg_dec.room_hash);
    try std.testing.expectEqualSlices(u8, &reg.peer_id, &reg_dec.peer_id);
    try std.testing.expectEqualSlices(u8, &reg.pubkey, &reg_dec.pubkey);
    try std.testing.expectEqual([4]u8{ 10, 10, 0, 1 }, reg_dec.virtual_ip);
    try std.testing.expect(reg.local_ep.?.eql(reg_dec.local_ep.?));

    const info = PeerInfoMsg{
        .peer_id = @splat(0x33),
        .pubkey = @splat(0x44),
        .virtual_ip = .{ 10, 10, 0, 2 },
        .public_ep = Endpoint.fromIpAddress(.{ .ip4 = .{ .bytes = .{ 203, 0, 113, 9 }, .port = 12345 } }),
        .local_ep = null,
    };
    var info_buf: [PeerInfoMsg.wire_size]u8 = undefined;
    info.encode(&info_buf);
    const info_dec = try PeerInfoMsg.decode(&info_buf);
    try std.testing.expectEqual([4]u8{ 10, 10, 0, 2 }, info_dec.virtual_ip);
    try std.testing.expect(info.public_ep.eql(info_dec.public_ep));
    try std.testing.expect(info_dec.local_ep == null);

    var relay_buf: [256]u8 = undefined;
    const relay_msg = RelayForwardMsg{
        .room_hash = @splat(0xBB),
        .src_peer_id = @splat(0x01),
        .dst_peer_id = @splat(0x02),
        .payload = "opaque-ciphertext",
    };
    const encoded = try relay_msg.encode(&relay_buf);
    const decoded = try RelayForwardMsg.decode(encoded);
    try std.testing.expectEqualSlices(u8, &relay_msg.room_hash, &decoded.room_hash);
    try std.testing.expectEqualSlices(u8, &relay_msg.src_peer_id, &decoded.src_peer_id);
    try std.testing.expectEqualSlices(u8, &relay_msg.dst_peer_id, &decoded.dst_peer_id);
    try std.testing.expectEqualStrings("opaque-ciphertext", decoded.payload);
}

test "ipv4 routing helpers and cidr4 parse" {
    const cidr = try Cidr4.parse("10.10.0.2/24");
    try std.testing.expectEqual([4]u8{ 10, 10, 0, 2 }, cidr.ip);
    try std.testing.expectEqual(@as(u8, 24), cidr.prefix);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 0 }, cidr.netmask());
    try std.testing.expectEqual([4]u8{ 10, 10, 0, 0 }, cidr.network());

    try std.testing.expect(isBroadcastOrMulticast(.{ 10, 10, 0, 255 }, cidr));
    try std.testing.expect(isBroadcastOrMulticast(.{ 255, 255, 255, 255 }, cidr));
    try std.testing.expect(isBroadcastOrMulticast(.{ 224, 0, 2, 60 }, cidr)); // Minecraft LAN multicast
    try std.testing.expect(!isBroadcastOrMulticast(.{ 10, 10, 0, 3 }, cidr));

    var ip4_pkt: [20]u8 = @splat(0);
    ip4_pkt[0] = 0x45;
    ip4_pkt[16..20].* = .{ 10, 10, 0, 3 };
    try std.testing.expectEqual([4]u8{ 10, 10, 0, 3 }, extractIpv4Dst(&ip4_pkt).?);
}
