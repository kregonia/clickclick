const std = @import("std");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Socket = Io.net.Socket;
const protocol = @import("protocol.zig");

pub const SignalConfig = struct {
    listen_addr: IpAddress,
    peer_ttl_sec: u32 = 60,
};

const PeerSlot = struct {
    peer_id: [16]u8,
    pubkey: [32]u8,
    public_ep: protocol.Endpoint,
    local_ep: ?protocol.Endpoint,
    last_seen: Io.Timestamp,
};

const Room = struct {
    slots: [2]?PeerSlot = .{ null, null },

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
        // Both slots occupied by other peer_ids: replace the oldest slot.
        const s0 = self.slots[0].?;
        const s1 = self.slots[1].?;
        if (s0.last_seen.nanoseconds <= s1.last_seen.nanoseconds) {
            self.slots[0] = new_slot;
        } else {
            self.slots[1] = new_slot;
        }
    }
};

pub const SignalServer = struct {
    gpa: std.mem.Allocator,
    io: Io,
    socket: Socket,
    rooms: std.AutoHashMap([32]u8, Room),
    peer_ttl_ms: i64,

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
        };
    }

    pub fn deinit(self: *SignalServer) void {
        self.socket.close(self.io);
        self.rooms.deinit();
    }

    pub fn localAddress(self: *const SignalServer) IpAddress {
        return self.socket.address;
    }

    /// Processes a single incoming UDP datagram (exported so unit tests can drive it too).
    pub fn handlePacket(self: *SignalServer, from: IpAddress, data: []const u8) !void {
        const reg = protocol.RegisterMsg.decode(data) catch return;
        const now = Io.Timestamp.now(self.io, .awake);

        const gop = try self.rooms.getOrPut(reg.room_hash);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
        }

        const room = gop.value_ptr;
        room.pruneExpired(now, self.peer_ttl_ms);

        const observed_ep = protocol.Endpoint.fromIpAddress(from);
        room.upsert(.{
            .peer_id = reg.peer_id,
            .pubkey = reg.pubkey,
            .public_ep = observed_ep,
            .local_ep = reg.local_ep,
            .last_seen = now,
        });

        const peer_count = room.count();
        var ack_buf: [protocol.RegisterAckMsg.wire_size]u8 = undefined;
        (protocol.RegisterAckMsg{
            .observed_ep = observed_ep,
            .peers_in_room = peer_count,
        }).encode(&ack_buf);
        self.socket.send(self.io, &from, &ack_buf) catch {};

        var addr_buf: [64]u8 = undefined;
        std.debug.print("[signal] REGISTER from {s} (room={x:0>2}{x:0>2}.., peers={d})\n", .{
            protocol.formatIpAddr(from, &addr_buf),
            reg.room_hash[0],
            reg.room_hash[1],
            peer_count,
        });

        // Once 2 peers are present in the room, exchange their endpoints & pubkeys!
        if (room.slots[0]) |p0| {
            if (room.slots[1]) |p1| {
                var info_for_0: [protocol.PeerInfoMsg.wire_size]u8 = undefined;
                (protocol.PeerInfoMsg{
                    .peer_id = p1.peer_id,
                    .pubkey = p1.pubkey,
                    .public_ep = p1.public_ep,
                    .local_ep = p1.local_ep,
                }).encode(&info_for_0);
                self.socket.send(self.io, &p0.public_ep.addr, &info_for_0) catch {};

                var info_for_1: [protocol.PeerInfoMsg.wire_size]u8 = undefined;
                (protocol.PeerInfoMsg{
                    .peer_id = p0.peer_id,
                    .pubkey = p0.pubkey,
                    .public_ep = p0.public_ep,
                    .local_ep = p0.local_ep,
                }).encode(&info_for_1);
                self.socket.send(self.io, &p1.public_ep.addr, &info_for_1) catch {};

                var b0: [64]u8 = undefined;
                var b1: [64]u8 = undefined;
                std.debug.print("[signal] PAIRED {s} <-> {s} (room={x:0>2}{x:0>2}..)\n", .{
                    protocol.formatIpAddr(p0.public_ep.addr, &b0),
                    protocol.formatIpAddr(p1.public_ep.addr, &b1),
                    reg.room_hash[0],
                    reg.room_hash[1],
                });
            }
        }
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
            "[signal] listening on udp://{s} (peer TTL={d}s)\n",
            .{ protocol.formatIpAddr(self.socket.address, &addr_buf), @divTrunc(self.peer_ttl_ms, 1000) },
        );

        var recv_buf: [protocol.max_udp_packet_size]u8 = undefined;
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
        std.debug.print("[signal] shutting down.\n", .{});
    }
};
