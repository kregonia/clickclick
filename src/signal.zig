const std = @import("std");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Socket = Io.net.Socket;
const protocol = @import("protocol.zig");

pub const max_peers_per_room: usize = 32;

pub const SignalConfig = struct {
    listen_addr: IpAddress,
    peer_ttl_sec: u32 = 60,
    enable_relay: bool = true,
};

const PeerSlot = struct {
    peer_id: [16]u8,
    pubkey: [32]u8,
    virtual_ip: [4]u8,
    public_ep: protocol.Endpoint,
    local_ep: ?protocol.Endpoint,
    last_seen: Io.Timestamp,
};

const Room = struct {
    slots: [max_peers_per_room]?PeerSlot = @splat(null),

    fn pruneExpired(self: *Room, now: Io.Timestamp, ttl_ms: i64) void {
        for (&self.slots) |*slot_opt| {
            if (slot_opt.*) |slot| {
                if (slot.last_seen.durationTo(now).toMilliseconds() > ttl_ms) {
                    slot_opt.* = null;
                }
            }
        }
    }

    fn count(self: *const Room) u8 {
        var n: u8 = 0;
        for (self.slots) |slot_opt| {
            if (slot_opt != null) n += 1;
        }
        return n;
    }

    fn findByPeerId(self: *Room, peer_id: [16]u8) ?*PeerSlot {
        for (&self.slots) |*slot_opt| {
            if (slot_opt.*) |*slot| {
                if (std.mem.eql(u8, &slot.peer_id, &peer_id)) return slot;
            }
        }
        return null;
    }

    fn upsert(self: *Room, new_slot: PeerSlot) void {
        // Update existing peer_id if already present.
        for (&self.slots) |*slot_opt| {
            if (slot_opt.*) |slot| {
                if (std.mem.eql(u8, &slot.peer_id, &new_slot.peer_id)) {
                    slot_opt.* = new_slot;
                    return;
                }
            }
        }
        // Insert into first empty slot.
        for (&self.slots) |*slot_opt| {
            if (slot_opt.* == null) {
                slot_opt.* = new_slot;
                return;
            }
        }
        // Full room: replace the oldest slot.
        var oldest_idx: usize = 0;
        var oldest_ns: i96 = self.slots[0].?.last_seen.nanoseconds;
        for (self.slots[1..], 1..) |slot_opt, idx| {
            const ns = slot_opt.?.last_seen.nanoseconds;
            if (ns < oldest_ns) {
                oldest_ns = ns;
                oldest_idx = idx;
            }
        }
        self.slots[oldest_idx] = new_slot;
    }
};

pub const SignalServer = struct {
    gpa: std.mem.Allocator,
    io: Io,
    socket: Socket,
    rooms: std.AutoHashMap([32]u8, Room),
    peer_ttl_ms: i64,
    enable_relay: bool,
    relayed_packets: std.atomic.Value(u64) = .init(0),

    pub fn init(gpa: std.mem.Allocator, io: Io, cfg: SignalConfig) !SignalServer {
        const sock = try cfg.listen_addr.bind(io, .{
            .mode = .dgram,
            .protocol = .udp,
        });
        return .{
            .gpa = gpa,
            .io = io,
            .socket = sock,
            .rooms = std.AutoHashMap([32]u8, Room).init(gpa),
            .peer_ttl_ms = @as(i64, cfg.peer_ttl_sec) * 1000,
            .enable_relay = cfg.enable_relay,
        };
    }

    pub fn deinit(self: *SignalServer) void {
        self.socket.close(self.io);
        self.rooms.deinit();
    }

    pub fn localAddress(self: *const SignalServer) IpAddress {
        return self.socket.address;
    }

    /// Processes a single incoming UDP datagram (register or zero-knowledge relay_forward).
    pub fn handlePacket(self: *SignalServer, from: IpAddress, data: []const u8) !void {
        const msg_type = protocol.parseCommonHeader(data) catch return;
        const now = Io.Timestamp.now(self.io, .awake);

        switch (msg_type) {
            .register => try self.handleRegister(from, data, now),
            .relay_forward => self.handleRelayForward(from, data, now),
            else => {},
        }
    }

    fn handleRegister(self: *SignalServer, from: IpAddress, data: []const u8, now: Io.Timestamp) !void {
        const reg = protocol.RegisterMsg.decode(data) catch return;

        const gop = try self.rooms.getOrPut(reg.room_hash);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
        }

        const room = gop.value_ptr;
        room.pruneExpired(now, self.peer_ttl_ms);

        const observed_ep = protocol.Endpoint.fromIpAddress(from);
        const self_slot = PeerSlot{
            .peer_id = reg.peer_id,
            .pubkey = reg.pubkey,
            .virtual_ip = reg.virtual_ip,
            .public_ep = observed_ep,
            .local_ep = reg.local_ep,
            .last_seen = now,
        };
        room.upsert(self_slot);

        const peer_count = room.count();
        var ack_buf: [protocol.RegisterAckMsg.wire_size]u8 = undefined;
        (protocol.RegisterAckMsg{
            .observed_ep = observed_ep,
            .peers_in_room = peer_count,
            .relay_available = self.enable_relay,
        }).encode(&ack_buf);
        self.socket.send(self.io, &from, &ack_buf) catch {};

        var addr_buf: [64]u8 = undefined;
        var vip_buf: [32]u8 = undefined;
        std.debug.print("[signal] REGISTER {s} vip={s} (room={x:0>2}{x:0>2}.., peers={d})\n", .{
            protocol.formatIpAddr(from, &addr_buf),
            protocol.Cidr4.formatIp(reg.virtual_ip, &vip_buf),
            reg.room_hash[0],
            reg.room_hash[1],
            peer_count,
        });

        // Full-mesh peer exchange: introduce the registering peer to EVERY other peer in the room.
        var info_for_self: [protocol.PeerInfoMsg.wire_size]u8 = undefined;
        var info_for_other: [protocol.PeerInfoMsg.wire_size]u8 = undefined;
        (protocol.PeerInfoMsg{
            .peer_id = self_slot.peer_id,
            .pubkey = self_slot.pubkey,
            .virtual_ip = self_slot.virtual_ip,
            .public_ep = self_slot.public_ep,
            .local_ep = self_slot.local_ep,
        }).encode(&info_for_other);

        for (room.slots) |slot_opt| {
            const other = slot_opt orelse continue;
            if (std.mem.eql(u8, &other.peer_id, &self_slot.peer_id)) continue;

            (protocol.PeerInfoMsg{
                .peer_id = other.peer_id,
                .pubkey = other.pubkey,
                .virtual_ip = other.virtual_ip,
                .public_ep = other.public_ep,
                .local_ep = other.local_ep,
            }).encode(&info_for_self);

            self.socket.send(self.io, &self_slot.public_ep.addr, &info_for_self) catch {};
            self.socket.send(self.io, &other.public_ep.addr, &info_for_other) catch {};
        }
    }

    fn handleRelayForward(self: *SignalServer, from: IpAddress, data: []const u8, now: Io.Timestamp) void {
        if (!self.enable_relay) return;
        const fwd = protocol.RelayForwardMsg.decode(data) catch return;

        const room = self.rooms.getPtr(fwd.room_hash) orelse return;
        const src_slot = room.findByPeerId(fwd.src_peer_id) orelse return;
        // Refresh sender liveness & NAT endpoint in case of symmetric NAT port drift.
        src_slot.last_seen = now;
        src_slot.public_ep = protocol.Endpoint.fromIpAddress(from);

        const dst_slot = room.findByPeerId(fwd.dst_peer_id) orelse return;
        if (std.mem.eql(u8, &src_slot.peer_id, &dst_slot.peer_id)) return;

        self.socket.send(self.io, &dst_slot.public_ep.addr, data) catch return;
        _ = self.relayed_packets.fetchAdd(1, .monotonic);
    }

    pub fn pruneAll(self: *SignalServer) void {
        const now = Io.Timestamp.now(self.io, .awake);
        var to_remove: [64][32]u8 = undefined;
        var remove_len: usize = 0;

        var it = self.rooms.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.pruneExpired(now, self.peer_ttl_ms);
            if (entry.value_ptr.count() == 0 and remove_len < to_remove.len) {
                to_remove[remove_len] = entry.key_ptr.*;
                remove_len += 1;
            }
        }
        for (to_remove[0..remove_len]) |key| {
            _ = self.rooms.remove(key);
        }
    }

    pub fn run(self: *SignalServer, stop_flag: *const std.atomic.Value(bool)) !void {
        var addr_buf: [64]u8 = undefined;
        std.debug.print(
            "[signal] listening on udp://{s} (mesh max={d}/room, ttl={d}s, relay={s})\n",
            .{
                protocol.formatIpAddr(self.socket.address, &addr_buf),
                max_peers_per_room,
                @divTrunc(self.peer_ttl_ms, 1000),
                if (self.enable_relay) "enabled (zero-knowledge)" else "disabled",
            },
        );

        var recv_buf: [protocol.max_udp_packet_size + protocol.relay_header_len + 64]u8 = undefined;
        var last_prune = Io.Timestamp.now(self.io, .awake);

        while (!stop_flag.load(.acquire)) {
            const msg = self.socket.receiveTimeout(
                self.io,
                &recv_buf,
                .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(500), .clock = .awake } },
            ) catch |err| switch (err) {
                error.Timeout => {
                    const now = Io.Timestamp.now(self.io, .awake);
                    if (last_prune.durationTo(now).toSeconds() >= 15) {
                        self.pruneAll();
                        last_prune = now;
                    }
                    continue;
                },
                error.Canceled => break,
                else => {
                    std.debug.print("[signal] receive error: {s}\n", .{@errorName(err)});
                    continue;
                },
            };

            self.handlePacket(msg.from, msg.data) catch |err| {
                std.debug.print("[signal] handle error: {s}\n", .{@errorName(err)});
            };
        }
        std.debug.print("[signal] shutting down (relayed={d} pkts).\n", .{
            self.relayed_packets.load(.monotonic),
        });
    }
};
