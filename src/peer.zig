const std = @import("std");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Socket = Io.net.Socket;
const protocol = @import("protocol.zig");
const zcrypto = @import("crypto.zig");
const net_util = @import("net_util.zig");
const tun_mod = @import("tun.zig");

pub const PeerConfig = struct {
    room: []const u8,
    secret: []const u8,
    signal_addr: ?IpAddress = null,
    direct_addr: ?IpAddress = null,
    local_ep_hint: ?IpAddress = null,
    listen_port: u16 = 0,
    cidr: protocol.Cidr4,
    mtu: u16 = protocol.default_mtu,
    tun_name: ?[]const u8 = null,
    keepalive_sec: u32 = 10,
    reconnect_after_sec: u32 = 20,
    no_reconnect: bool = false,
    no_tun: bool = false,
};

const SharedTunnel = struct {
    mutex: Io.Mutex = .init,
    established: bool = false,
    cipher: ?zcrypto.SessionCipher = null,
    peer_addr: ?IpAddress = null,
    tx_packets: std.atomic.Value(u64) = .init(0),
    rx_packets: std.atomic.Value(u64) = .init(0),
};

const TunThreadCtx = struct {
    io: Io,
    sock: *const Socket,
    tun: *tun_mod.TunDevice,
    shared: *SharedTunnel,
    stop_flag: *const std.atomic.Value(bool),
};

fn tunReaderThread(ctx: *TunThreadCtx) void {
    var ip_buf: [protocol.max_udp_packet_size]u8 = undefined;
    var wire_buf: [protocol.max_udp_packet_size + protocol.encrypted_header_len + protocol.aead_tag_len]u8 = undefined;

    while (!ctx.stop_flag.load(.acquire)) {
        const pkt_len = (ctx.tun.readPacket(&ip_buf) catch |err| {
            if (!ctx.stop_flag.load(.acquire)) {
                std.debug.print("[tun] read error: {s}\n", .{@errorName(err)});
            }
            continue;
        }) orelse continue;

        if (pkt_len == 0) continue;

        ctx.shared.mutex.lockUncancelable(ctx.io);
        const maybe_dest = ctx.shared.peer_addr;
        const maybe_pkt: ?[]u8 = if (ctx.shared.established and ctx.shared.cipher != null and maybe_dest != null) blk: {
            break :blk ctx.shared.cipher.?.sealPacket(.data, ip_buf[0..pkt_len], &wire_buf) catch null;
        } else null;
        ctx.shared.mutex.unlock(ctx.io);

        if (maybe_pkt) |wire_pkt| {
            ctx.sock.send(ctx.io, &maybe_dest.?, wire_pkt) catch |err| {
                std.debug.print("[p2p] udp send error: {s}\n", .{@errorName(err)});
                continue;
            };
            _ = ctx.shared.tx_packets.fetchAdd(1, .monotonic);
        }
    }
}

pub const PeerNode = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cfg: PeerConfig,
    socket: Socket,
    room_hash: [32]u8,
    psk: [32]u8,
    peer_id: [16]u8,
    local_nonce: [16]u8,
    kp: zcrypto.X25519.KeyPair,

    candidates: [4]?IpAddress = .{ null, null, null, null },
    candidate_count: usize = 0,
    detected_local_ep: ?IpAddress = null,
    remote_peer_id: ?[16]u8 = null,
    remote_pubkey: ?[32]u8 = null,

    shared: SharedTunnel = .{},
    tun_dev: ?tun_mod.TunDevice = null,
    tun_thread: ?std.Thread = null,
    tun_ctx: TunThreadCtx = undefined,

    last_register_sent: Io.Timestamp = .zero,
    last_punch_sent: Io.Timestamp = .zero,
    last_keepalive_sent: Io.Timestamp = .zero,
    last_probe_sent: Io.Timestamp = .zero,
    last_path_probe_sent: Io.Timestamp = .zero,
    last_peer_rx: Io.Timestamp = .zero,
    last_active_rx: Io.Timestamp = .zero,
    active_rtt_us: ?i64 = null,
    logged_observed: bool = false,
    probe_seq: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, io: Io, cfg: PeerConfig) !PeerNode {
        if (cfg.signal_addr == null and cfg.direct_addr == null) {
            return error.MissingSignalOrDirectAddr;
        }

        const bind_addr = IpAddress{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = cfg.listen_port } };
        const sock = try bind_addr.bind(io, .{
            .mode = .dgram,
            .protocol = .udp,
        });
        errdefer sock.close(io);

        var peer_id: [16]u8 = undefined;
        var local_nonce: [16]u8 = undefined;
        io.random(&peer_id);
        io.random(&local_nonce);

        var node = PeerNode{
            .gpa = gpa,
            .io = io,
            .cfg = cfg,
            .socket = sock,
            .room_hash = zcrypto.deriveRoomHash(cfg.room),
            .psk = zcrypto.derivePsk(cfg.secret),
            .peer_id = peer_id,
            .local_nonce = local_nonce,
            .kp = zcrypto.X25519.KeyPair.generate(io),
            .detected_local_ep = if (cfg.local_ep_hint) |hint| blk: {
                var ep = hint;
                if (ep.getPort() == 0) ep.setPort(sock.address.getPort());
                break :blk ep;
            } else net_util.detectLocalLanIp(io, cfg.cidr.ip, sock.address.getPort()),
        };

        if (cfg.direct_addr) |direct| {
            node.addCandidate(direct);
        }

        if (!cfg.no_tun) {
            node.tun_dev = try tun_mod.TunDevice.open(gpa, io, .{
                .cidr = cfg.cidr,
                .mtu = cfg.mtu,
                .name = cfg.tun_name,
            });
        }

        return node;
    }

    pub fn deinit(self: *PeerNode) void {
        if (self.tun_thread) |t| {
            t.join();
            self.tun_thread = null;
        }
        if (self.tun_dev) |*dev| {
            dev.close();
            self.tun_dev = null;
        }
        self.socket.close(self.io);
    }

    pub fn localAddress(self: *const PeerNode) IpAddress {
        return self.socket.address;
    }

    pub fn isEstablished(self: *PeerNode) bool {
        self.shared.mutex.lockUncancelable(self.io);
        defer self.shared.mutex.unlock(self.io);
        return self.shared.established;
    }

    fn addCandidate(self: *PeerNode, addr: IpAddress) void {
        for (self.candidates[0..self.candidate_count]) |opt| {
            if (opt) |existing| {
                if (existing.eql(&addr)) return;
            }
        }
        if (self.candidate_count < self.candidates.len) {
            self.candidates[self.candidate_count] = addr;
            self.candidate_count += 1;
        } else {
            self.candidates[self.candidates.len - 1] = addr;
        }
    }

    fn sendRegister(self: *PeerNode) void {
        const sig_addr = self.cfg.signal_addr orelse return;
        const local_ep: ?protocol.Endpoint = if (self.detected_local_ep) |ep|
            protocol.Endpoint.fromIpAddress(ep)
        else
            null;

        var buf: [protocol.RegisterMsg.wire_size]u8 = undefined;
        (protocol.RegisterMsg{
            .room_hash = self.room_hash,
            .peer_id = self.peer_id,
            .pubkey = self.kp.public_key,
            .local_ep = local_ep,
        }).encode(&buf);
        self.socket.send(self.io, &sig_addr, &buf) catch {};
    }

    fn sendPunchInit(self: *PeerNode, target: IpAddress) void {
        var buf: [protocol.PunchMsg.wire_size]u8 = undefined;
        (protocol.PunchMsg{
            .msg_type = .punch_init,
            .peer_id = self.peer_id,
            .pubkey = self.kp.public_key,
            .nonce = self.local_nonce,
            .mac = zcrypto.computePunchMac(self.psk, .punch_init, self.room_hash, self.peer_id, self.kp.public_key, self.local_nonce),
        }).encode(&buf);
        self.socket.send(self.io, &target, &buf) catch {};
    }

    fn sendPunchAck(self: *PeerNode, target: IpAddress, echo_nonce: [16]u8) void {
        var buf: [protocol.PunchMsg.wire_size]u8 = undefined;
        (protocol.PunchMsg{
            .msg_type = .punch_ack,
            .peer_id = self.peer_id,
            .pubkey = self.kp.public_key,
            .nonce = echo_nonce,
            .mac = zcrypto.computePunchMac(self.psk, .punch_ack, self.room_hash, self.peer_id, self.kp.public_key, echo_nonce),
        }).encode(&buf);
        self.socket.send(self.io, &target, &buf) catch {};
    }

    fn sendEncryptedTo(self: *PeerNode, target: IpAddress, msg_type: protocol.MsgType, payload: []const u8) void {
        var wire_buf: [128]u8 = undefined;
        self.shared.mutex.lockUncancelable(self.io);
        const maybe_pkt: ?[]u8 = if (self.shared.established and self.shared.cipher != null) blk: {
            break :blk self.shared.cipher.?.sealPacket(msg_type, payload, &wire_buf) catch null;
        } else null;
        self.shared.mutex.unlock(self.io);

        if (maybe_pkt) |pkt| {
            self.socket.send(self.io, &target, pkt) catch {};
        }
    }

    fn sendEncryptedControl(self: *PeerNode, msg_type: protocol.MsgType, payload: []const u8) void {
        self.shared.mutex.lockUncancelable(self.io);
        const maybe_dest = self.shared.peer_addr;
        self.shared.mutex.unlock(self.io);
        if (maybe_dest) |dest| {
            self.sendEncryptedTo(dest, msg_type, payload);
        }
    }

    fn probeAllCandidates(self: *PeerNode, now: Io.Timestamp) void {
        const now_ns: i64 = @intCast(now.nanoseconds);
        for (self.candidates[0..self.candidate_count]) |opt| {
            if (opt) |ep| {
                self.probe_seq += 1;
                var payload: [16]u8 = undefined;
                std.mem.writeInt(u64, payload[0..8], self.probe_seq, .big);
                std.mem.writeInt(i64, payload[8..16], now_ns, .big);
                self.sendEncryptedTo(ep, .probe_ping, &payload);
            }
        }
        self.last_path_probe_sent = now;
    }

    fn isKnownCandidate(self: *const PeerNode, addr: IpAddress) bool {
        for (self.candidates[0..self.candidate_count]) |opt| {
            if (opt) |ep| {
                if (ep.eql(&addr)) return true;
            }
        }
        return false;
    }

    fn establishSession(self: *PeerNode, remote_pubkey: [32]u8, remote_peer_id: [16]u8, peer_addr: IpAddress) void {
        const now = Io.Timestamp.now(self.io, .awake);

        self.shared.mutex.lockUncancelable(self.io);
        const already_same = self.shared.established and
            self.shared.cipher != null and
            std.mem.eql(u8, &self.shared.cipher.?.remote_pubkey, &remote_pubkey);

        if (already_same) {
            self.shared.mutex.unlock(self.io);
            self.last_peer_rx = now;
            return;
        }

        const new_cipher = zcrypto.SessionCipher.init(self.kp, remote_pubkey, self.psk, self.room_hash) catch |err| {
            self.shared.mutex.unlock(self.io);
            std.debug.print("[p2p] key agreement failed: {s}\n", .{@errorName(err)});
            return;
        };

        self.shared.cipher = new_cipher;
        self.shared.peer_addr = peer_addr;
        self.shared.established = true;
        self.shared.mutex.unlock(self.io);

        self.remote_peer_id = remote_peer_id;
        self.remote_pubkey = remote_pubkey;
        self.last_peer_rx = now;
        self.last_active_rx = now;
        self.last_keepalive_sent = now;
        self.active_rtt_us = null;

        var addr_buf: [64]u8 = undefined;
        std.debug.print(
            "\n[p2p] === DIRECT TUNNEL ESTABLISHED <-> {s} (X25519 + ChaCha20-Poly1305) ===\n",
            .{protocol.formatIpAddr(peer_addr, &addr_buf)},
        );
        std.debug.print(
            "[p2p] Signaling server is NO LONGER REQUIRED. Keepalive every {d}s keeps NAT open.\n\n",
            .{self.cfg.keepalive_sec},
        );

        // Immediately send an authenticated keepalive and probe all candidates to lock onto the fastest path.
        self.sendEncryptedControl(.keepalive, &.{});
        if (self.candidate_count > 1) {
            self.probeAllCandidates(now);
        }
    }

    fn handleIncoming(self: *PeerNode, from: IpAddress, data: []const u8) void {
        const msg_type = protocol.parseCommonHeader(data) catch return;
        const now = Io.Timestamp.now(self.io, .awake);

        switch (msg_type) {
            .register_ack => {
                const ack = protocol.RegisterAckMsg.decode(data) catch return;
                if (!self.logged_observed) {
                    var b: [64]u8 = undefined;
                    std.debug.print("[p2p] signal observed our public NAT addr: {s} (peers in room: {d})\n", .{
                        protocol.formatIpAddr(ack.observed_ep.addr, &b),
                        ack.peers_in_room,
                    });
                    self.logged_observed = true;
                }
            },
            .peer_info => {
                const info = protocol.PeerInfoMsg.decode(data) catch return;
                if (std.mem.eql(u8, &info.peer_id, &self.peer_id)) return;

                var b_pub: [64]u8 = undefined;
                std.debug.print("[p2p] discovered peer via signal: public={s}", .{
                    protocol.formatIpAddr(info.public_ep.addr, &b_pub),
                });
                // Add local LAN endpoint FIRST so same-LAN direct punch wins immediately!
                if (info.local_ep) |lep| {
                    var b_loc: [64]u8 = undefined;
                    std.debug.print(" local={s}", .{protocol.formatIpAddr(lep.addr, &b_loc)});
                    self.addCandidate(lep.addr);
                }
                self.addCandidate(info.public_ep.addr);
                std.debug.print(" -> starting UDP hole punching...\n", .{});

                self.remote_peer_id = info.peer_id;
                self.remote_pubkey = info.pubkey;

                // Fire immediate punch packets right away for minimal latency!
                for (self.candidates[0..self.candidate_count]) |opt| {
                    if (opt) |ep| self.sendPunchInit(ep);
                }
                self.last_punch_sent = now;
            },
            .punch_init => {
                const punch = protocol.PunchMsg.decode(data) catch return;
                if (std.mem.eql(u8, &punch.peer_id, &self.peer_id)) return;
                if (!zcrypto.verifyPunchMac(self.psk, self.room_hash, punch)) return;

                self.addCandidate(from);
                self.sendPunchAck(from, punch.nonce);

                // If not yet established (or peer restarted with a new pubkey), punch back immediately!
                const need_punch_back = blk: {
                    self.shared.mutex.lockUncancelable(self.io);
                    defer self.shared.mutex.unlock(self.io);
                    if (!self.shared.established) break :blk true;
                    if (self.shared.cipher) |c| {
                        break :blk !std.mem.eql(u8, &c.remote_pubkey, &punch.pubkey);
                    }
                    break :blk true;
                };
                if (need_punch_back) {
                    self.sendPunchInit(from);
                    self.last_punch_sent = now;
                }
            },
            .punch_ack => {
                const punch = protocol.PunchMsg.decode(data) catch return;
                if (std.mem.eql(u8, &punch.peer_id, &self.peer_id)) return;
                if (!zcrypto.verifyPunchMac(self.psk, self.room_hash, punch)) return;
                if (!std.mem.eql(u8, &punch.nonce, &self.local_nonce)) return;

                self.establishSession(punch.pubkey, punch.peer_id, from);
            },
            .data, .keepalive, .probe_ping, .probe_pong => {
                var plain_buf: [protocol.max_udp_packet_size]u8 = undefined;

                self.shared.mutex.lockUncancelable(self.io);
                if (!self.shared.established or self.shared.cipher == null) {
                    self.shared.mutex.unlock(self.io);
                    return;
                }
                const opened = self.shared.cipher.?.openPacket(data, &plain_buf) catch {
                    self.shared.mutex.unlock(self.io);
                    return;
                };
                const cur_peer_addr = self.shared.peer_addr;
                const is_active_src = (cur_peer_addr != null and cur_peer_addr.?.eql(&from));

                // Roam on data/keepalive if source is a new NAT mapping (or active path went stale >5s).
                if ((opened.msg_type == .data or opened.msg_type == .keepalive) and !is_active_src) {
                    const active_stale = self.last_active_rx.durationTo(now).toSeconds() >= 5;
                    if (!self.isKnownCandidate(from) or active_stale) {
                        var b: [64]u8 = undefined;
                        std.debug.print("[p2p] peer endpoint roamed to {s}\n", .{protocol.formatIpAddr(from, &b)});
                        self.shared.peer_addr = from;
                        self.active_rtt_us = null;
                    }
                }
                self.shared.mutex.unlock(self.io);

                self.last_peer_rx = now;
                if (is_active_src) self.last_active_rx = now;

                switch (opened.msg_type) {
                    .data => {
                        _ = self.shared.rx_packets.fetchAdd(1, .monotonic);
                        if (self.tun_dev) |*dev| {
                            dev.writePacket(opened.plaintext) catch |err| {
                                std.debug.print("[tun] write error: {s}\n", .{@errorName(err)});
                            };
                        }
                    },
                    .keepalive => {},
                    .probe_ping => {
                        // Echo pong straight back to `from` so the sender can measure exact per-path RTT.
                        self.sendEncryptedTo(from, .probe_pong, opened.plaintext);
                    },
                    .probe_pong => {
                        if (opened.plaintext.len == 16) {
                            const seq = std.mem.readInt(u64, opened.plaintext[0..8], .big);
                            const sent_ns = std.mem.readInt(i64, opened.plaintext[8..16], .big);
                            const now_ns: i64 = @intCast(now.nanoseconds);
                            const rtt_us = @max(@as(i64, 0), @divTrunc(now_ns - sent_ns, 1000));

                            if (is_active_src) {
                                self.active_rtt_us = rtt_us;
                            } else {
                                // Switch if this candidate path is meaningfully faster (>= 1.5ms better).
                                const should_upgrade = if (self.active_rtt_us) |cur_rtt|
                                    (rtt_us + 1500 < cur_rtt)
                                else
                                    true;
                                if (should_upgrade) {
                                    self.shared.mutex.lockUncancelable(self.io);
                                    self.shared.peer_addr = from;
                                    self.shared.mutex.unlock(self.io);
                                    const old_rtt = self.active_rtt_us;
                                    self.active_rtt_us = rtt_us;
                                    self.last_active_rx = now;

                                    var b: [64]u8 = undefined;
                                    if (old_rtt) |prev| {
                                        std.debug.print("[p2p] upgraded to faster path {s} (rtt={d}.{d:0>3}ms vs {d}.{d:0>3}ms)\n", .{
                                            protocol.formatIpAddr(from, &b),
                                            @divTrunc(rtt_us, 1000),
                                            @abs(@rem(rtt_us, 1000)),
                                            @divTrunc(prev, 1000),
                                            @abs(@rem(prev, 1000)),
                                        });
                                    } else {
                                        std.debug.print("[p2p] selected fastest path {s} (rtt={d}.{d:0>3}ms)\n", .{
                                            protocol.formatIpAddr(from, &b),
                                            @divTrunc(rtt_us, 1000),
                                            @abs(@rem(rtt_us, 1000)),
                                        });
                                    }
                                    // Notify peer on the new faster path immediately.
                                    self.sendEncryptedTo(from, .keepalive, &.{});
                                }
                            }

                            if (self.cfg.no_tun) {
                                var b: [64]u8 = undefined;
                                std.debug.print("[p2p] direct encrypted pong #{d} from {s} rtt={d}.{d:0>3}ms\n", .{
                                    seq,
                                    protocol.formatIpAddr(from, &b),
                                    @divTrunc(rtt_us, 1000),
                                    @abs(@rem(rtt_us, 1000)),
                                });
                            }
                        }
                    },
                    else => {},
                }
            },
            else => {},
        }
    }

    pub fn tick(self: *PeerNode) void {
        const now = Io.Timestamp.now(self.io, .awake);
        const established = self.isEstablished();

        if (!established) {
            // Still bootstrapping: register with signal server every 1s if configured.
            if (self.cfg.signal_addr != null) {
                if (self.last_register_sent.nanoseconds == 0 or
                    self.last_register_sent.durationTo(now).toMilliseconds() >= 1000)
                {
                    self.sendRegister();
                    self.last_register_sent = now;
                }
            }

            // If we have peer candidates, aggressively punch UDP hole every 250ms!
            if (self.candidate_count > 0) {
                if (self.last_punch_sent.nanoseconds == 0 or
                    self.last_punch_sent.durationTo(now).toMilliseconds() >= 250)
                {
                    for (self.candidates[0..self.candidate_count]) |opt| {
                        if (opt) |ep| self.sendPunchInit(ep);
                    }
                    self.last_punch_sent = now;
                }
            }
            return;
        }

        // Tunnel is ESTABLISHED: never contact signal server during healthy P2P operation!
        if (self.last_keepalive_sent.durationTo(now).toSeconds() >= self.cfg.keepalive_sec) {
            self.sendEncryptedControl(.keepalive, &.{});
            self.last_keepalive_sent = now;
        }

        // Periodically probe all candidate paths (e.g. LAN vs public NAT) every 10s to keep lowest RTT.
        if (self.candidate_count > 1 and
            (self.last_path_probe_sent.nanoseconds == 0 or
                self.last_path_probe_sent.durationTo(now).toSeconds() >= 10))
        {
            self.probeAllCandidates(now);
        }

        // In --no-tun test mode, send an encrypted direct ping every 2s so user can watch P2P live.
        if (self.cfg.no_tun) {
            if (self.last_probe_sent.nanoseconds == 0 or
                self.last_probe_sent.durationTo(now).toMilliseconds() >= 2000)
            {
                self.probe_seq += 1;
                var payload: [16]u8 = undefined;
                std.mem.writeInt(u64, payload[0..8], self.probe_seq, .big);
                const now_ns: i64 = @intCast(now.nanoseconds);
                std.mem.writeInt(i64, payload[8..16], now_ns, .big);
                self.sendEncryptedControl(.probe_ping, &payload);
                self.last_probe_sent = now;
            }
        }

        // Optional recovery if peer went completely silent (e.g. peer changed Wi-Fi / NAT reset)
        if (!self.cfg.no_reconnect and self.cfg.signal_addr != null) {
            const silent_sec = self.last_peer_rx.durationTo(now).toSeconds();
            if (silent_sec >= self.cfg.reconnect_after_sec and
                self.last_register_sent.durationTo(now).toSeconds() >= 3)
            {
                std.debug.print("[p2p] peer silent for {d}s; probing signal server for updated endpoint...\n", .{silent_sec});
                self.sendRegister();
                self.last_register_sent = now;
            }
        }
    }

    pub fn run(self: *PeerNode, stop_flag: *const std.atomic.Value(bool)) !void {
        var local_buf: [64]u8 = undefined;
        var vip_buf: [32]u8 = undefined;
        std.debug.print("[p2p] local UDP socket bound to {s}\n", .{
            protocol.formatIpAddr(self.socket.address, &local_buf),
        });
        if (self.detected_local_ep) |lep| {
            var lep_buf: [64]u8 = undefined;
            std.debug.print("[p2p] auto-detected LAN endpoint: {s}\n", .{
                protocol.formatIpAddr(lep, &lep_buf),
            });
        }
        if (self.tun_dev) |*dev| {
            std.debug.print("[tun] interface {s} UP at {s}/{d} (mtu={d})\n", .{
                dev.ifName(),
                protocol.Cidr4.formatIp(self.cfg.cidr.ip, &vip_buf),
                self.cfg.cidr.prefix,
                self.cfg.mtu,
            });
            self.tun_ctx = .{
                .io = self.io,
                .sock = &self.socket,
                .tun = dev,
                .shared = &self.shared,
                .stop_flag = stop_flag,
            };
            self.tun_thread = try std.Thread.spawn(.{}, tunReaderThread, .{&self.tun_ctx});
        } else {
            std.debug.print("[p2p] running in --no-tun test mode (will send encrypted P2P probes)\n", .{});
        }

        if (self.cfg.signal_addr) |sig| {
            var sig_buf: [64]u8 = undefined;
            std.debug.print("[p2p] bootstrapping via signal server udp://{s} (room=\"{s}\")...\n", .{
                protocol.formatIpAddr(sig, &sig_buf),
                self.cfg.room,
            });
        } else if (self.cfg.direct_addr) |dir| {
            var dir_buf: [64]u8 = undefined;
            std.debug.print("[p2p] direct mode targeting udp://{s} (no signaling server)...\n", .{
                protocol.formatIpAddr(dir, &dir_buf),
            });
        }

        // Kick off initial register/punch immediately.
        self.tick();

        var recv_buf: [protocol.max_udp_packet_size + 64]u8 = undefined;
        while (!stop_flag.load(.acquire)) {
            const maybe_msg: ?Io.net.IncomingMessage = self.socket.receiveTimeout(
                self.io,
                &recv_buf,
                .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(200), .clock = .awake } },
            ) catch |err| switch (err) {
                error.Timeout => null,
                error.Canceled => break,
                else => blk: {
                    std.debug.print("[p2p] udp receive error: {s}\n", .{@errorName(err)});
                    break :blk null;
                },
            };

            if (maybe_msg) |msg| {
                self.handleIncoming(msg.from, msg.data);
            }
            self.tick();
        }

        std.debug.print("[p2p] shutting down (tx={d} pkts, rx={d} pkts).\n", .{
            self.shared.tx_packets.load(.monotonic),
            self.shared.rx_packets.load(.monotonic),
        });
    }
};

test "end-to-end signal bootstrap -> hole punch -> signal shutdown -> direct P2P survives" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Start signaling server on an ephemeral loopback UDP port.
    var sig = try @import("signal.zig").SignalServer.init(gpa, io, .{
        .listen_addr = .{ .ip4 = Io.net.Ip4Address.loopback(0) },
    });
    const sig_addr = sig.localAddress();

    var sig_stop = std.atomic.Value(bool).init(false);
    var sig_thread = try std.Thread.spawn(.{}, struct {
        fn entry(s: *@import("signal.zig").SignalServer, stop: *const std.atomic.Value(bool)) void {
            s.run(stop) catch {};
        }
    }.entry, .{ &sig, &sig_stop });

    // 2. Start Peer A and Peer B in --no-tun mode, pointing at the signal server.
    const cidr_a = try protocol.Cidr4.parse("10.10.0.1/24");
    const cidr_b = try protocol.Cidr4.parse("10.10.0.2/24");

    var peer_a = try PeerNode.init(gpa, io, .{
        .room = "e2e-test-room",
        .secret = "top-secret-key",
        .signal_addr = sig_addr,
        .cidr = cidr_a,
        .no_tun = true,
    });
    defer peer_a.deinit();

    var peer_b = try PeerNode.init(gpa, io, .{
        .room = "e2e-test-room",
        .secret = "top-secret-key",
        .signal_addr = sig_addr,
        .cidr = cidr_b,
        .no_tun = true,
    });
    defer peer_b.deinit();

    var peers_stop = std.atomic.Value(bool).init(false);
    var thread_a = try std.Thread.spawn(.{}, struct {
        fn entry(p: *PeerNode, stop: *const std.atomic.Value(bool)) void {
            p.run(stop) catch {};
        }
    }.entry, .{ &peer_a, &peers_stop });
    var thread_b = try std.Thread.spawn(.{}, struct {
        fn entry(p: *PeerNode, stop: *const std.atomic.Value(bool)) void {
            p.run(stop) catch {};
        }
    }.entry, .{ &peer_b, &peers_stop });

    // 3. Wait up to 3 seconds for P2P establishment via signal server.
    var waited_ms: usize = 0;
    while (waited_ms < 3000) : (waited_ms += 50) {
        if (peer_a.isEstablished() and peer_b.isEstablished()) break;
        try io.sleep(Io.Duration.fromMilliseconds(50), .awake);
    }
    try std.testing.expect(peer_a.isEstablished());
    try std.testing.expect(peer_b.isEstablished());

    // 4. COMPLETELY SHUT DOWN the signaling server!
    sig_stop.store(true, .release);
    sig_thread.join();
    sig.deinit();

    // 5. Verify Peer A -> Peer B encrypted direct P2P data packet STILL WORKS with NO signaling server!
    var wire_buf: [256]u8 = undefined;
    peer_a.shared.mutex.lockUncancelable(io);
    const dest_b = peer_a.shared.peer_addr.?;
    const wire_pkt = try peer_a.shared.cipher.?.sealPacket(.data, "direct-without-signal!", &wire_buf);
    peer_a.shared.mutex.unlock(io);

    try peer_a.socket.send(io, &dest_b, wire_pkt);

    var rx_wait: usize = 0;
    while (rx_wait < 1000) : (rx_wait += 25) {
        if (peer_b.shared.rx_packets.load(.monotonic) >= 1) break;
        try io.sleep(Io.Duration.fromMilliseconds(25), .awake);
    }
    try std.testing.expect(peer_b.shared.rx_packets.load(.monotonic) >= 1);

    peers_stop.store(true, .release);
    thread_a.join();
    thread_b.join();
}
