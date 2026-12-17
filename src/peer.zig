const std = @import("std");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Socket = Io.net.Socket;
const protocol = @import("protocol.zig");
const zcrypto = @import("crypto.zig");
const net_util = @import("net_util.zig");
const tun_mod = @import("tun.zig");

pub const max_peers: usize = 32;
pub const max_candidates_per_peer: usize = 6;

pub const PathMode = enum {
    none,
    direct,
    relay,
};

pub const PeerConfig = struct {
    room: []const u8,
    secret: []const u8,
    signal_addr: ?IpAddress = null,
    relay_addr: ?IpAddress = null,
    direct_addr: ?IpAddress = null,
    local_ep_hint: ?IpAddress = null,
    listen_port: u16 = 0,
    cidr: protocol.Cidr4,
    mtu: u16 = protocol.default_mtu,
    tun_name: ?[]const u8 = null,
    keepalive_sec: u32 = 10,
    reconnect_after_sec: u32 = 20,
    relay_fallback_ms: u32 = 3000,
    direct_probe_sec: u32 = 5,
    enable_relay: bool = true,
    force_relay: bool = false,
    no_reconnect: bool = false,
    no_tun: bool = false,
};

pub const PeerEntry = struct {
    active: bool = false,
    peer_id: [16]u8 = @splat(0),
    sender_tag: [protocol.sender_tag_len]u8 = @splat(0),
    pubkey: [32]u8 = @splat(0),
    virtual_ip: [4]u8 = .{ 0, 0, 0, 0 },
    has_virtual_ip: bool = false,

    candidates: [max_candidates_per_peer]?IpAddress = @splat(null),
    candidate_count: usize = 0,

    established: bool = false,
    path_mode: PathMode = .none,
    direct_addr: ?IpAddress = null,
    cipher: ?zcrypto.SessionCipher = null,

    first_seen: Io.Timestamp = .zero,
    last_punch_sent: Io.Timestamp = .zero,
    last_relay_punch_sent: Io.Timestamp = .zero,
    last_keepalive_sent: Io.Timestamp = .zero,
    last_rx: Io.Timestamp = .zero,
    last_direct_rx: Io.Timestamp = .zero,
    last_path_probe_sent: Io.Timestamp = .zero,
    last_direct_upgrade_sent: Io.Timestamp = .zero,
    direct_rtt_us: ?i64 = null,
    relay_rtt_us: ?i64 = null,
    rx_data_packets: u64 = 0,

    fn addCandidate(self: *PeerEntry, addr: IpAddress) void {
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

    fn isKnownCandidate(self: *const PeerEntry, addr: IpAddress) bool {
        for (self.candidates[0..self.candidate_count]) |opt| {
            if (opt) |ep| {
                if (ep.eql(&addr)) return true;
            }
        }
        return false;
    }
};

const SharedMesh = struct {
    mutex: Io.Mutex = .init,
    peers: [max_peers]PeerEntry = @splat(.{}),
    tx_packets: std.atomic.Value(u64) = .init(0),
    rx_packets: std.atomic.Value(u64) = .init(0),

    fn findByPeerId(self: *SharedMesh, peer_id: [16]u8) ?*PeerEntry {
        for (&self.peers) |*p| {
            if (p.active and std.mem.eql(u8, &p.peer_id, &peer_id)) return p;
        }
        return null;
    }

    fn findBySenderTag(self: *SharedMesh, tag: [protocol.sender_tag_len]u8) ?*PeerEntry {
        for (&self.peers) |*p| {
            if (p.active and std.mem.eql(u8, &p.sender_tag, &tag)) return p;
        }
        return null;
    }

    fn findByVirtualIp(self: *SharedMesh, vip: [4]u8) ?*PeerEntry {
        for (&self.peers) |*p| {
            if (p.active and p.established and p.has_virtual_ip and std.mem.eql(u8, &p.virtual_ip, &vip)) {
                return p;
            }
        }
        return null;
    }

    fn upsertPeer(self: *SharedMesh, peer_id: [16]u8, now: Io.Timestamp) ?*PeerEntry {
        if (self.findByPeerId(peer_id)) |existing| return existing;
        for (&self.peers) |*p| {
            if (!p.active) {
                p.* = .{
                    .active = true,
                    .peer_id = peer_id,
                    .sender_tag = protocol.peerSenderTag(peer_id),
                    .first_seen = now,
                };
                return p;
            }
        }
        return null;
    }

    fn establishedCount(self: *const SharedMesh) usize {
        var n: usize = 0;
        for (self.peers) |p| {
            if (p.active and p.established) n += 1;
        }
        return n;
    }
};

const OutboundDatagram = struct {
    dest: IpAddress,
    len: usize,
    buf: [protocol.max_udp_packet_size + protocol.encrypted_header_len + protocol.aead_tag_len + protocol.relay_header_len]u8,
};

const TunThreadCtx = struct {
    node: *PeerNode,
    tun: *tun_mod.TunDevice,
    stop_flag: *const std.atomic.Value(bool),
};

fn tunReaderThread(ctx: *TunThreadCtx) void {
    var ip_buf: [protocol.max_udp_packet_size]u8 = undefined;

    while (!ctx.stop_flag.load(.acquire)) {
        const pkt_len = (ctx.tun.readPacket(&ip_buf) catch |err| {
            if (!ctx.stop_flag.load(.acquire)) {
                std.debug.print("[tun] read error: {s}\n", .{@errorName(err)});
            }
            continue;
        }) orelse continue;

        if (pkt_len == 0) continue;
        _ = ctx.node.routeAndSendVirtualIpv4(ip_buf[0..pkt_len]);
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
    local_sender_tag: [protocol.sender_tag_len]u8,
    local_nonce: [16]u8,
    kp: zcrypto.X25519.KeyPair,

    detected_local_ep: ?IpAddress = null,
    relay_available_from_signal: bool = false,
    logged_observed: bool = false,

    shared: SharedMesh = .{},
    tun_dev: ?tun_mod.TunDevice = null,
    tun_thread: ?std.Thread = null,
    tun_ctx: TunThreadCtx = undefined,

    /// Optional test hook to simulate strict double-symmetric NAT blocking direct peer UDP.
    drop_direct_traffic: std.atomic.Value(bool) = .init(false),

    last_register_sent: Io.Timestamp = .zero,
    last_direct_bootstrap_punch: Io.Timestamp = .zero,
    last_probe_sent: Io.Timestamp = .zero,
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
            .local_sender_tag = protocol.peerSenderTag(peer_id),
            .local_nonce = local_nonce,
            .kp = zcrypto.X25519.KeyPair.generate(io),
            .detected_local_ep = if (cfg.local_ep_hint) |hint| blk: {
                var ep = hint;
                if (ep.getPort() == 0) ep.setPort(sock.address.getPort());
                break :blk ep;
            } else net_util.detectLocalLanIp(io, cfg.cidr.ip, sock.address.getPort()),
            .relay_available_from_signal = cfg.relay_addr != null,
        };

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

    pub fn effectiveRelayAddr(self: *const PeerNode) ?IpAddress {
        if (!self.cfg.enable_relay) return null;
        if (self.cfg.relay_addr) |r| return r;
        if (self.relay_available_from_signal) return self.cfg.signal_addr;
        return null;
    }

    pub fn isEstablished(self: *PeerNode) bool {
        return self.establishedPeerCount() > 0;
    }

    pub fn establishedPeerCount(self: *PeerNode) usize {
        self.shared.mutex.lockUncancelable(self.io);
        defer self.shared.mutex.unlock(self.io);
        return self.shared.establishedCount();
    }

    pub fn peerPathModeByVip(self: *PeerNode, vip: [4]u8) PathMode {
        self.shared.mutex.lockUncancelable(self.io);
        defer self.shared.mutex.unlock(self.io);
        const p = self.shared.findByVirtualIp(vip) orelse return .none;
        return p.path_mode;
    }

    pub fn peerRxPacketsByVip(self: *PeerNode, vip: [4]u8) u64 {
        self.shared.mutex.lockUncancelable(self.io);
        defer self.shared.mutex.unlock(self.io);
        const p = self.shared.findByVirtualIp(vip) orelse return 0;
        return p.rx_data_packets;
    }

    fn isSignalOrRelayAddr(self: *const PeerNode, addr: IpAddress) bool {
        if (self.cfg.signal_addr) |sig| {
            if (sig.eql(&addr)) return true;
        }
        if (self.cfg.relay_addr) |rel| {
            if (rel.eql(&addr)) return true;
        }
        return false;
    }

    fn sendUdpRaw(self: *PeerNode, target: IpAddress, payload: []const u8) void {
        if (self.drop_direct_traffic.load(.acquire) and !self.isSignalOrRelayAddr(target)) {
            return;
        }
        self.socket.send(self.io, &target, payload) catch {};
    }

    fn sendViaRelay(self: *PeerNode, dst_peer_id: [16]u8, inner_payload: []const u8) void {
        const relay_addr = self.effectiveRelayAddr() orelse return;
        var relay_buf: [protocol.max_udp_packet_size + protocol.encrypted_header_len + protocol.aead_tag_len + protocol.relay_header_len]u8 = undefined;
        const encoded = (protocol.RelayForwardMsg{
            .room_hash = self.room_hash,
            .src_peer_id = self.peer_id,
            .dst_peer_id = dst_peer_id,
            .payload = inner_payload,
        }).encode(&relay_buf) catch return;
        self.socket.send(self.io, &relay_addr, encoded) catch {};
    }

    /// Routes a raw L3 IPv4 packet through the mesh virtual IP routing table:
    /// - Unicast dst_ip -> encrypt & send to the matching peer (direct or relay)
    /// - Subnet broadcast / global broadcast / IPv4 multicast (e.g. Minecraft LAN 224.0.2.60) -> fan-out to all established peers
    /// Returns the number of encrypted UDP packets transmitted.
    pub fn routeAndSendVirtualIpv4(self: *PeerNode, ip_pkt: []const u8) usize {
        const dst_ip = protocol.extractIpv4Dst(ip_pkt) orelse return 0;
        const is_bcast = protocol.isBroadcastOrMulticast(dst_ip, self.cfg.cidr);
        const relay_addr_opt = self.effectiveRelayAddr();

        // Snapshot outbound frames under the mutex so UDP syscalls never block the lock.
        var jobs: [max_peers]OutboundDatagram = undefined;
        var job_count: usize = 0;

        self.shared.mutex.lockUncancelable(self.io);
        for (&self.shared.peers) |*p| {
            if (!p.active or !p.established or p.cipher == null) continue;
            if (!is_bcast) {
                if (!p.has_virtual_ip or !std.mem.eql(u8, &p.virtual_ip, &dst_ip)) continue;
            }

            var inner_buf: [protocol.max_udp_packet_size + protocol.encrypted_header_len + protocol.aead_tag_len]u8 = undefined;
            const sealed = p.cipher.?.sealPacket(.data, ip_pkt, &inner_buf) catch continue;

            if (p.path_mode == .direct and p.direct_addr != null) {
                var job = &jobs[job_count];
                job.dest = p.direct_addr.?;
                job.len = sealed.len;
                @memcpy(job.buf[0..sealed.len], sealed);
                job_count += 1;
            } else if (p.path_mode == .relay and relay_addr_opt != null) {
                var job = &jobs[job_count];
                const wrapped = (protocol.RelayForwardMsg{
                    .room_hash = self.room_hash,
                    .src_peer_id = self.peer_id,
                    .dst_peer_id = p.peer_id,
                    .payload = sealed,
                }).encode(&job.buf) catch continue;
                job.dest = relay_addr_opt.?;
                job.len = wrapped.len;
                job_count += 1;
            }

            if (!is_bcast) break;
        }
        self.shared.mutex.unlock(self.io);

        var sent: usize = 0;
        for (jobs[0..job_count]) |*job| {
            self.sendUdpRaw(job.dest, job.buf[0..job.len]);
            sent += 1;
        }
        if (sent > 0) {
            _ = self.shared.tx_packets.fetchAdd(sent, .monotonic);
        }
        return sent;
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
            .virtual_ip = self.cfg.cidr.ip,
            .local_ep = local_ep,
        }).encode(&buf);
        self.socket.send(self.io, &sig_addr, &buf) catch {};
    }

    fn buildPunchInit(self: *const PeerNode, buf: *[protocol.PunchMsg.wire_size]u8) void {
        (protocol.PunchMsg{
            .msg_type = .punch_init,
            .peer_id = self.peer_id,
            .pubkey = self.kp.public_key,
            .virtual_ip = self.cfg.cidr.ip,
            .nonce = self.local_nonce,
            .mac = zcrypto.computePunchMac(
                self.psk,
                .punch_init,
                self.room_hash,
                self.peer_id,
                self.kp.public_key,
                self.cfg.cidr.ip,
                self.local_nonce,
            ),
        }).encode(buf);
    }

    fn buildPunchAck(self: *const PeerNode, echo_nonce: [16]u8, buf: *[protocol.PunchMsg.wire_size]u8) void {
        (protocol.PunchMsg{
            .msg_type = .punch_ack,
            .peer_id = self.peer_id,
            .pubkey = self.kp.public_key,
            .virtual_ip = self.cfg.cidr.ip,
            .nonce = echo_nonce,
            .mac = zcrypto.computePunchMac(
                self.psk,
                .punch_ack,
                self.room_hash,
                self.peer_id,
                self.kp.public_key,
                self.cfg.cidr.ip,
                echo_nonce,
            ),
        }).encode(buf);
    }

    fn sendPunchInitDirect(self: *PeerNode, target: IpAddress) void {
        var buf: [protocol.PunchMsg.wire_size]u8 = undefined;
        self.buildPunchInit(&buf);
        self.sendUdpRaw(target, &buf);
    }

    fn sendPunchAckDirect(self: *PeerNode, target: IpAddress, echo_nonce: [16]u8) void {
        var buf: [protocol.PunchMsg.wire_size]u8 = undefined;
        self.buildPunchAck(echo_nonce, &buf);
        self.sendUdpRaw(target, &buf);
    }

    fn sendPunchInitViaRelay(self: *PeerNode, dst_peer_id: [16]u8) void {
        var buf: [protocol.PunchMsg.wire_size]u8 = undefined;
        self.buildPunchInit(&buf);
        self.sendViaRelay(dst_peer_id, &buf);
    }

    fn sendPunchAckViaRelay(self: *PeerNode, dst_peer_id: [16]u8, echo_nonce: [16]u8) void {
        var buf: [protocol.PunchMsg.wire_size]u8 = undefined;
        self.buildPunchAck(echo_nonce, &buf);
        self.sendViaRelay(dst_peer_id, &buf);
    }

    fn sendEncryptedToPeerDirect(
        self: *PeerNode,
        peer_id: [16]u8,
        target: IpAddress,
        msg_type: protocol.MsgType,
        payload: []const u8,
    ) void {
        var wire_buf: [192]u8 = undefined;
        self.shared.mutex.lockUncancelable(self.io);
        const maybe_pkt: ?[]u8 = blk: {
            const p = self.shared.findByPeerId(peer_id) orelse break :blk null;
            if (!p.established or p.cipher == null) break :blk null;
            break :blk p.cipher.?.sealPacket(msg_type, payload, &wire_buf) catch null;
        };
        self.shared.mutex.unlock(self.io);

        if (maybe_pkt) |pkt| {
            self.sendUdpRaw(target, pkt);
        }
    }

    fn sendEncryptedToPeerActive(
        self: *PeerNode,
        peer_id: [16]u8,
        msg_type: protocol.MsgType,
        payload: []const u8,
    ) void {
        var wire_buf: [192]u8 = undefined;
        var mode: PathMode = .none;
        var direct_dest: ?IpAddress = null;

        self.shared.mutex.lockUncancelable(self.io);
        const maybe_pkt: ?[]u8 = blk: {
            const p = self.shared.findByPeerId(peer_id) orelse break :blk null;
            if (!p.established or p.cipher == null) break :blk null;
            mode = p.path_mode;
            direct_dest = p.direct_addr;
            break :blk p.cipher.?.sealPacket(msg_type, payload, &wire_buf) catch null;
        };
        self.shared.mutex.unlock(self.io);

        const pkt = maybe_pkt orelse return;
        switch (mode) {
            .direct => if (direct_dest) |d| self.sendUdpRaw(d, pkt),
            .relay => self.sendViaRelay(peer_id, pkt),
            .none => {},
        }
    }

    fn probePeerCandidates(self: *PeerNode, peer_id: [16]u8, now: Io.Timestamp) void {
        var cands: [max_candidates_per_peer]?IpAddress = @splat(null);
        var count: usize = 0;

        self.shared.mutex.lockUncancelable(self.io);
        if (self.shared.findByPeerId(peer_id)) |p| {
            count = p.candidate_count;
            cands = p.candidates;
            p.last_path_probe_sent = now;
        }
        self.shared.mutex.unlock(self.io);

        const now_ns: i64 = @intCast(now.nanoseconds);
        for (cands[0..count]) |opt| {
            if (opt) |ep| {
                self.probe_seq += 1;
                var payload: [16]u8 = undefined;
                std.mem.writeInt(u64, payload[0..8], self.probe_seq, .big);
                std.mem.writeInt(i64, payload[8..16], now_ns, .big);
                self.sendEncryptedToPeerDirect(peer_id, ep, .probe_ping, &payload);
            }
        }
    }

    fn establishPeerSession(
        self: *PeerNode,
        remote_peer_id: [16]u8,
        remote_pubkey: [32]u8,
        remote_vip: [4]u8,
        direct_addr: ?IpAddress,
        via_relay: bool,
    ) void {
        const now = Io.Timestamp.now(self.io, .awake);
        var upgraded_from_relay = false;
        var newly_established = false;
        var should_probe_cands = false;
        var total_peers: usize = 0;

        self.shared.mutex.lockUncancelable(self.io);
        const p = self.shared.upsertPeer(remote_peer_id, now) orelse {
            self.shared.mutex.unlock(self.io);
            return;
        };

        p.pubkey = remote_pubkey;
        p.virtual_ip = remote_vip;
        p.has_virtual_ip = true;
        if (direct_addr) |da| p.addCandidate(da);

        const same_key = p.established and
            p.cipher != null and
            std.mem.eql(u8, &p.cipher.?.remote_pubkey, &remote_pubkey);

        if (same_key) {
            if (!via_relay and direct_addr != null and p.path_mode == .relay) {
                p.path_mode = .direct;
                p.direct_addr = direct_addr;
                p.last_direct_rx = now;
                p.direct_rtt_us = null;
                upgraded_from_relay = true;
            }
            p.last_rx = now;
            if (!via_relay) p.last_direct_rx = now;
            total_peers = self.shared.establishedCount();
            self.shared.mutex.unlock(self.io);
        } else {
            const new_cipher = zcrypto.SessionCipher.init(
                self.kp,
                remote_pubkey,
                self.psk,
                self.room_hash,
                self.local_sender_tag,
                p.sender_tag,
            ) catch |err| {
                self.shared.mutex.unlock(self.io);
                std.debug.print("[p2p] key agreement failed: {s}\n", .{@errorName(err)});
                return;
            };

            p.cipher = new_cipher;
            p.established = true;
            p.path_mode = if (via_relay) .relay else .direct;
            p.direct_addr = if (via_relay) null else direct_addr;
            p.last_rx = now;
            p.last_keepalive_sent = now;
            if (!via_relay) p.last_direct_rx = now;
            p.direct_rtt_us = null;
            p.relay_rtt_us = null;
            newly_established = true;
            should_probe_cands = !via_relay and p.candidate_count > 1;
            total_peers = self.shared.establishedCount();
            self.shared.mutex.unlock(self.io);
        }

        var vip_buf: [32]u8 = undefined;
        var addr_buf: [64]u8 = undefined;
        if (newly_established) {
            if (via_relay) {
                std.debug.print(
                    "\n[p2p] === RELAY TUNNEL ESTABLISHED <-> vip={s} (E2E ChaCha20-Poly1305, mesh={d} peers; probing direct upgrade...) ===\n\n",
                    .{ protocol.Cidr4.formatIp(remote_vip, &vip_buf), total_peers },
                );
            } else {
                std.debug.print(
                    "\n[p2p] === DIRECT TUNNEL ESTABLISHED <-> vip={s} ({s}) (X25519 + ChaCha20-Poly1305, mesh={d} peers) ===\n",
                    .{
                        protocol.Cidr4.formatIp(remote_vip, &vip_buf),
                        protocol.formatIpAddr(direct_addr.?, &addr_buf),
                        total_peers,
                    },
                );
                std.debug.print(
                    "[p2p] Signaling server is NO LONGER REQUIRED for direct peers. Keepalive every {d}s keeps NAT open.\n\n",
                    .{self.cfg.keepalive_sec},
                );
            }
            self.sendEncryptedToPeerActive(remote_peer_id, .keepalive, &.{});
            if (should_probe_cands) {
                self.probePeerCandidates(remote_peer_id, now);
            }
        } else if (upgraded_from_relay) {
            std.debug.print(
                "\n[p2p] === UPGRADED vip={s} from RELAY -> DIRECT ({s})! ===\n\n",
                .{
                    protocol.Cidr4.formatIp(remote_vip, &vip_buf),
                    protocol.formatIpAddr(direct_addr.?, &addr_buf),
                },
            );
            self.sendEncryptedToPeerDirect(remote_peer_id, direct_addr.?, .keepalive, &.{});
        }
    }

    fn handleIncoming(self: *PeerNode, from: IpAddress, data: []const u8) void {
        if (self.drop_direct_traffic.load(.acquire) and !self.isSignalOrRelayAddr(from)) {
            return;
        }

        const msg_type = protocol.parseCommonHeader(data) catch return;
        const now = Io.Timestamp.now(self.io, .awake);

        if (msg_type == .relay_forward) {
            const fwd = protocol.RelayForwardMsg.decode(data) catch return;
            if (!std.mem.eql(u8, &fwd.room_hash, &self.room_hash)) return;
            if (!std.mem.eql(u8, &fwd.dst_peer_id, &self.peer_id)) return;
            if (std.mem.eql(u8, &fwd.src_peer_id, &self.peer_id)) return;
            self.handlePeerPayload(from, fwd.payload, true, now);
            return;
        }

        switch (msg_type) {
            .register_ack => {
                const ack = protocol.RegisterAckMsg.decode(data) catch return;
                if (ack.relay_available) {
                    self.relay_available_from_signal = true;
                }
                if (!self.logged_observed) {
                    var b: [64]u8 = undefined;
                    std.debug.print(
                        "[p2p] signal observed our public NAT addr: {s} (peers in room: {d}, relay={s})\n",
                        .{
                            protocol.formatIpAddr(ack.observed_ep.addr, &b),
                            ack.peers_in_room,
                            if (ack.relay_available) "available" else "off",
                        },
                    );
                    self.logged_observed = true;
                }
            },
            .peer_info => {
                const info = protocol.PeerInfoMsg.decode(data) catch return;
                if (std.mem.eql(u8, &info.peer_id, &self.peer_id)) return;

                var cands: [max_candidates_per_peer]?IpAddress = @splat(null);
                var cand_count: usize = 0;
                var is_new_peer = false;

                self.shared.mutex.lockUncancelable(self.io);
                const existed = self.shared.findByPeerId(info.peer_id) != null;
                const p = self.shared.upsertPeer(info.peer_id, now);
                if (p) |peer| {
                    is_new_peer = !existed;
                    peer.pubkey = info.pubkey;
                    peer.virtual_ip = info.virtual_ip;
                    peer.has_virtual_ip = true;
                    // Add local LAN endpoint FIRST so same-LAN direct punch wins immediately!
                    if (info.local_ep) |lep| peer.addCandidate(lep.addr);
                    peer.addCandidate(info.public_ep.addr);
                    cands = peer.candidates;
                    cand_count = peer.candidate_count;
                    if (!peer.established) {
                        peer.last_punch_sent = now;
                    }
                }
                self.shared.mutex.unlock(self.io);

                if (is_new_peer) {
                    var b_pub: [64]u8 = undefined;
                    var vip_buf: [32]u8 = undefined;
                    std.debug.print("[p2p] discovered mesh peer vip={s} public={s}", .{
                        protocol.Cidr4.formatIp(info.virtual_ip, &vip_buf),
                        protocol.formatIpAddr(info.public_ep.addr, &b_pub),
                    });
                    if (info.local_ep) |lep| {
                        var b_loc: [64]u8 = undefined;
                        std.debug.print(" local={s}", .{protocol.formatIpAddr(lep.addr, &b_loc)});
                    }
                    std.debug.print(" -> starting UDP hole punching...\n", .{});
                }

                // Fire immediate direct punch packets unless force_relay is set.
                if (!self.cfg.force_relay) {
                    for (cands[0..cand_count]) |opt| {
                        if (opt) |ep| self.sendPunchInitDirect(ep);
                    }
                } else if (self.effectiveRelayAddr() != null) {
                    self.sendPunchInitViaRelay(info.peer_id);
                }
            },
            else => self.handlePeerPayload(from, data, false, now),
        }
    }

    fn handlePeerPayload(
        self: *PeerNode,
        from: IpAddress,
        data: []const u8,
        via_relay: bool,
        now: Io.Timestamp,
    ) void {
        const msg_type = protocol.parseCommonHeader(data) catch return;

        switch (msg_type) {
            .punch_init => {
                const punch = protocol.PunchMsg.decode(data) catch return;
                if (std.mem.eql(u8, &punch.peer_id, &self.peer_id)) return;
                if (!zcrypto.verifyPunchMac(self.psk, self.room_hash, punch)) return;

                var need_punch_back = false;
                self.shared.mutex.lockUncancelable(self.io);
                if (self.shared.upsertPeer(punch.peer_id, now)) |p| {
                    p.virtual_ip = punch.virtual_ip;
                    p.has_virtual_ip = true;
                    if (!via_relay) p.addCandidate(from);
                    const same_key = p.established and
                        p.cipher != null and
                        std.mem.eql(u8, &p.cipher.?.remote_pubkey, &punch.pubkey);
                    // Punch back if not yet established, peer rotated key, or we are on relay and got a direct punch!
                    need_punch_back = !same_key or (!via_relay and p.path_mode == .relay);
                }
                self.shared.mutex.unlock(self.io);

                if (via_relay) {
                    self.sendPunchAckViaRelay(punch.peer_id, punch.nonce);
                    if (need_punch_back) self.sendPunchInitViaRelay(punch.peer_id);
                } else {
                    self.sendPunchAckDirect(from, punch.nonce);
                    if (need_punch_back) self.sendPunchInitDirect(from);
                }
            },
            .punch_ack => {
                const punch = protocol.PunchMsg.decode(data) catch return;
                if (std.mem.eql(u8, &punch.peer_id, &self.peer_id)) return;
                if (!zcrypto.verifyPunchMac(self.psk, self.room_hash, punch)) return;
                if (!std.mem.eql(u8, &punch.nonce, &self.local_nonce)) return;

                self.establishPeerSession(
                    punch.peer_id,
                    punch.pubkey,
                    punch.virtual_ip,
                    if (via_relay) null else from,
                    via_relay,
                );
            },
            .data, .keepalive, .probe_ping, .probe_pong => {
                const hdr = protocol.parseEncryptedHeader(data) catch return;
                var plain_buf: [protocol.max_udp_packet_size]u8 = undefined;

                var peer_id: [16]u8 = @splat(0);
                var peer_vip: [4]u8 = .{ 0, 0, 0, 0 };
                var upgraded_from_relay = false;
                var is_active_direct_src = false;
                var opened: zcrypto.SessionCipher.OpenResult = undefined;

                self.shared.mutex.lockUncancelable(self.io);
                const p = self.shared.findBySenderTag(hdr.sender_tag) orelse {
                    self.shared.mutex.unlock(self.io);
                    return;
                };
                if (!p.established or p.cipher == null) {
                    self.shared.mutex.unlock(self.io);
                    return;
                }
                opened = p.cipher.?.openPacket(data, &plain_buf) catch {
                    self.shared.mutex.unlock(self.io);
                    return;
                };

                peer_id = p.peer_id;
                peer_vip = p.virtual_ip;
                p.last_rx = now;

                if (!via_relay) {
                    p.last_direct_rx = now;
                    is_active_direct_src = (p.path_mode == .direct and p.direct_addr != null and p.direct_addr.?.eql(&from));

                    // Automatic RELAY -> DIRECT upgrade on ANY authenticated direct packet!
                    if (p.path_mode == .relay) {
                        p.path_mode = .direct;
                        p.direct_addr = from;
                        p.addCandidate(from);
                        p.direct_rtt_us = null;
                        upgraded_from_relay = true;
                        is_active_direct_src = true;
                    } else if ((opened.msg_type == .data or opened.msg_type == .keepalive) and !is_active_direct_src) {
                        const direct_stale = p.last_direct_rx.durationTo(now).toSeconds() >= 5;
                        if (!p.isKnownCandidate(from) or direct_stale) {
                            var b: [64]u8 = undefined;
                            var vb: [32]u8 = undefined;
                            std.debug.print("[p2p] peer vip={s} endpoint roamed to {s}\n", .{
                                protocol.Cidr4.formatIp(p.virtual_ip, &vb),
                                protocol.formatIpAddr(from, &b),
                            });
                            p.direct_addr = from;
                            p.addCandidate(from);
                            p.direct_rtt_us = null;
                        }
                    }
                }

                if (opened.msg_type == .data) {
                    p.rx_data_packets += 1;
                }
                self.shared.mutex.unlock(self.io);

                if (upgraded_from_relay) {
                    var vb: [32]u8 = undefined;
                    var ab: [64]u8 = undefined;
                    std.debug.print("\n[p2p] === UPGRADED vip={s} from RELAY -> DIRECT ({s})! ===\n\n", .{
                        protocol.Cidr4.formatIp(peer_vip, &vb),
                        protocol.formatIpAddr(from, &ab),
                    });
                    self.sendEncryptedToPeerDirect(peer_id, from, .keepalive, &.{});
                }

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
                        if (via_relay) {
                            self.sendEncryptedToPeerActive(peer_id, .probe_pong, opened.plaintext);
                        } else {
                            self.sendEncryptedToPeerDirect(peer_id, from, .probe_pong, opened.plaintext);
                        }
                    },
                    .probe_pong => {
                        if (opened.plaintext.len == 16) {
                            const seq = std.mem.readInt(u64, opened.plaintext[0..8], .big);
                            const sent_ns = std.mem.readInt(i64, opened.plaintext[8..16], .big);
                            const now_ns: i64 = @intCast(now.nanoseconds);
                            const rtt_us = @max(@as(i64, 0), @divTrunc(now_ns - sent_ns, 1000));

                            var switched_path = false;
                            var old_rtt: ?i64 = null;

                            self.shared.mutex.lockUncancelable(self.io);
                            if (self.shared.findByPeerId(peer_id)) |peer| {
                                if (via_relay) {
                                    peer.relay_rtt_us = rtt_us;
                                } else if (is_active_direct_src) {
                                    peer.direct_rtt_us = rtt_us;
                                } else {
                                    const should_upgrade = if (peer.direct_rtt_us) |cur_rtt|
                                        (rtt_us + 1500 < cur_rtt)
                                    else
                                        true;
                                    if (should_upgrade) {
                                        old_rtt = peer.direct_rtt_us;
                                        peer.path_mode = .direct;
                                        peer.direct_addr = from;
                                        peer.direct_rtt_us = rtt_us;
                                        peer.last_direct_rx = now;
                                        switched_path = true;
                                    }
                                }
                            }
                            self.shared.mutex.unlock(self.io);

                            if (switched_path) {
                                var b: [64]u8 = undefined;
                                var vb: [32]u8 = undefined;
                                if (old_rtt) |prev| {
                                    std.debug.print("[p2p] vip={s} upgraded to faster path {s} (rtt={d}.{d:0>3}ms vs {d}.{d:0>3}ms)\n", .{
                                        protocol.Cidr4.formatIp(peer_vip, &vb),
                                        protocol.formatIpAddr(from, &b),
                                        @divTrunc(rtt_us, 1000),
                                        @abs(@rem(rtt_us, 1000)),
                                        @divTrunc(prev, 1000),
                                        @abs(@rem(prev, 1000)),
                                    });
                                } else {
                                    std.debug.print("[p2p] vip={s} selected fastest path {s} (rtt={d}.{d:0>3}ms)\n", .{
                                        protocol.Cidr4.formatIp(peer_vip, &vb),
                                        protocol.formatIpAddr(from, &b),
                                        @divTrunc(rtt_us, 1000),
                                        @abs(@rem(rtt_us, 1000)),
                                    });
                                }
                                self.sendEncryptedToPeerDirect(peer_id, from, .keepalive, &.{});
                            }

                            if (self.cfg.no_tun) {
                                var b: [64]u8 = undefined;
                                var vb: [32]u8 = undefined;
                                std.debug.print("[p2p] {s} encrypted pong #{d} from vip={s} ({s}) rtt={d}.{d:0>3}ms\n", .{
                                    if (via_relay) "relay" else "direct",
                                    seq,
                                    protocol.Cidr4.formatIp(peer_vip, &vb),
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
        const relay_addr = self.effectiveRelayAddr();

        // Direct bootstrap (--direct mode without signal server)
        if (self.cfg.direct_addr) |direct_ep| {
            if (self.establishedPeerCount() == 0) {
                if (self.last_direct_bootstrap_punch.nanoseconds == 0 or
                    self.last_direct_bootstrap_punch.durationTo(now).toMilliseconds() >= 250)
                {
                    self.sendPunchInitDirect(direct_ep);
                    self.last_direct_bootstrap_punch = now;
                }
            }
        }

        // Snapshot peer work under mutex
        const WorkItem = struct {
            peer_id: [16]u8,
            established: bool,
            path_mode: PathMode,
            cands: [max_candidates_per_peer]?IpAddress,
            cand_count: usize,
            need_direct_punch: bool,
            need_relay_punch: bool,
            need_keepalive: bool,
            need_path_probe: bool,
            need_direct_upgrade_probe: bool,
            need_silent_recovery: bool,
        };

        var items: [max_peers]WorkItem = undefined;
        var item_count: usize = 0;
        var any_relay_peer = false;
        var any_unestablished_peer = false;
        var any_silent_peer = false;
        var established_total: usize = 0;

        self.shared.mutex.lockUncancelable(self.io);
        for (&self.shared.peers) |*p| {
            if (!p.active) continue;
            var w = WorkItem{
                .peer_id = p.peer_id,
                .established = p.established,
                .path_mode = p.path_mode,
                .cands = p.candidates,
                .cand_count = p.candidate_count,
                .need_direct_punch = false,
                .need_relay_punch = false,
                .need_keepalive = false,
                .need_path_probe = false,
                .need_direct_upgrade_probe = false,
                .need_silent_recovery = false,
            };

            if (!p.established) {
                any_unestablished_peer = true;
                if (!self.cfg.force_relay and p.candidate_count > 0) {
                    if (p.last_punch_sent.nanoseconds == 0 or
                        p.last_punch_sent.durationTo(now).toMilliseconds() >= 250)
                    {
                        w.need_direct_punch = true;
                        p.last_punch_sent = now;
                    }
                }
                if (relay_addr != null) {
                    const wait_ms = p.first_seen.durationTo(now).toMilliseconds();
                    if (self.cfg.force_relay or wait_ms >= self.cfg.relay_fallback_ms) {
                        if (p.last_relay_punch_sent.nanoseconds == 0 or
                            p.last_relay_punch_sent.durationTo(now).toMilliseconds() >= 400)
                        {
                            w.need_relay_punch = true;
                            p.last_relay_punch_sent = now;
                        }
                    }
                }
            } else {
                established_total += 1;
                if (p.path_mode == .relay) any_relay_peer = true;

                if (p.last_keepalive_sent.durationTo(now).toSeconds() >= self.cfg.keepalive_sec) {
                    w.need_keepalive = true;
                    p.last_keepalive_sent = now;
                }

                if (p.path_mode == .direct and p.candidate_count > 1) {
                    if (p.last_path_probe_sent.nanoseconds == 0 or
                        p.last_path_probe_sent.durationTo(now).toSeconds() >= 10)
                    {
                        w.need_path_probe = true;
                        p.last_path_probe_sent = now;
                    }
                }

                // While on RELAY: continuously probe direct candidates in the background to upgrade back to DIRECT!
                if (p.path_mode == .relay and !self.cfg.force_relay and p.candidate_count > 0) {
                    const probe_ms = @as(i64, @max(1, self.cfg.direct_probe_sec)) * 1000;
                    if (p.last_direct_upgrade_sent.nanoseconds == 0 or
                        p.last_direct_upgrade_sent.durationTo(now).toMilliseconds() >= probe_ms)
                    {
                        w.need_direct_upgrade_probe = true;
                        p.last_direct_upgrade_sent = now;
                    }
                }

                if (!self.cfg.no_reconnect and p.last_rx.durationTo(now).toSeconds() >= self.cfg.reconnect_after_sec) {
                    w.need_silent_recovery = true;
                    any_silent_peer = true;
                }
            }

            items[item_count] = w;
            item_count += 1;
        }
        self.shared.mutex.unlock(self.io);

        // Signal server registration cadence:
        // - Fast (1s) while no peers established or waiting on unestablished peers
        // - Medium (15s) while relaying or mesh discovery active (unless --no-reconnect)
        // - Recovery (3s) when a peer went silent
        if (self.cfg.signal_addr != null) {
            const since_reg_ms = if (self.last_register_sent.nanoseconds == 0)
                @as(i64, std.math.maxInt(i64))
            else
                self.last_register_sent.durationTo(now).toMilliseconds();

            const should_reg =
                (established_total == 0 and since_reg_ms >= 1000) or
                (any_unestablished_peer and since_reg_ms >= 1500) or
                (any_silent_peer and since_reg_ms >= 3000) or
                (any_relay_peer and since_reg_ms >= 15000) or
                (!self.cfg.no_reconnect and established_total > 0 and since_reg_ms >= 25000);

            if (should_reg) {
                self.sendRegister();
                self.last_register_sent = now;
            }
        }

        // Execute per-peer network actions outside mutex.
        const now_ns: i64 = @intCast(now.nanoseconds);
        for (items[0..item_count]) |w| {
            if (w.need_direct_punch) {
                for (w.cands[0..w.cand_count]) |opt| {
                    if (opt) |ep| self.sendPunchInitDirect(ep);
                }
            }
            if (w.need_relay_punch) {
                self.sendPunchInitViaRelay(w.peer_id);
            }
            if (w.need_keepalive) {
                self.sendEncryptedToPeerActive(w.peer_id, .keepalive, &.{});
            }
            if (w.need_path_probe) {
                self.probePeerCandidates(w.peer_id, now);
            }
            if (w.need_direct_upgrade_probe) {
                for (w.cands[0..w.cand_count]) |opt| {
                    if (opt) |ep| {
                        // Send both direct punch_init and encrypted direct probe_ping to punch NAT and upgrade!
                        self.sendPunchInitDirect(ep);
                        self.probe_seq += 1;
                        var payload: [16]u8 = undefined;
                        std.mem.writeInt(u64, payload[0..8], self.probe_seq, .big);
                        std.mem.writeInt(i64, payload[8..16], now_ns, .big);
                        self.sendEncryptedToPeerDirect(w.peer_id, ep, .probe_ping, &payload);
                    }
                }
            }
            if (w.need_silent_recovery and relay_addr != null and w.path_mode == .direct) {
                // Attempt relayed keepalive probe if direct path died completely
                self.sendPunchInitViaRelay(w.peer_id);
            }
        }

        // In --no-tun test mode, send an encrypted ping to every established peer every 2s.
        if (self.cfg.no_tun and established_total > 0) {
            if (self.last_probe_sent.nanoseconds == 0 or
                self.last_probe_sent.durationTo(now).toMilliseconds() >= 2000)
            {
                for (items[0..item_count]) |w| {
                    if (!w.established) continue;
                    self.probe_seq += 1;
                    var payload: [16]u8 = undefined;
                    std.mem.writeInt(u64, payload[0..8], self.probe_seq, .big);
                    std.mem.writeInt(i64, payload[8..16], now_ns, .big);
                    self.sendEncryptedToPeerActive(w.peer_id, .probe_ping, &payload);
                }
                self.last_probe_sent = now;
            }
        }
    }

    pub fn run(self: *PeerNode, stop_flag: *const std.atomic.Value(bool)) !void {
        var local_buf: [64]u8 = undefined;
        var vip_buf: [32]u8 = undefined;
        std.debug.print("[p2p] local UDP socket bound to {s} (vip={s}/{d})\n", .{
            protocol.formatIpAddr(self.socket.address, &local_buf),
            protocol.Cidr4.formatIp(self.cfg.cidr.ip, &vip_buf),
            self.cfg.cidr.prefix,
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
                .node = self,
                .tun = dev,
                .stop_flag = stop_flag,
            };
            self.tun_thread = try std.Thread.spawn(.{}, tunReaderThread, .{&self.tun_ctx});
        } else {
            std.debug.print("[p2p] running in --no-tun test mode (will send encrypted P2P probes)\n", .{});
        }

        if (self.cfg.signal_addr) |sig| {
            var sig_buf: [64]u8 = undefined;
            std.debug.print("[p2p] bootstrapping mesh via signal udp://{s} (room=\"{s}\", relay={s})...\n", .{
                protocol.formatIpAddr(sig, &sig_buf),
                self.cfg.room,
                if (self.cfg.enable_relay) "auto-fallback" else "disabled",
            });
        } else if (self.cfg.direct_addr) |dir| {
            var dir_buf: [64]u8 = undefined;
            std.debug.print("[p2p] direct mode targeting udp://{s} (no signaling server)...\n", .{
                protocol.formatIpAddr(dir, &dir_buf),
            });
        }

        self.tick();

        var recv_buf: [protocol.max_udp_packet_size + protocol.relay_header_len + 64]u8 = undefined;
        while (!stop_flag.load(.acquire)) {
            const maybe_msg: ?Io.net.IncomingMessage = self.socket.receiveTimeout(
                self.io,
                &recv_buf,
                .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(100), .clock = .awake } },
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

fn makeDummyIpv4Packet(src: [4]u8, dst: [4]u8, payload: []const u8, out: []u8) []u8 {
    const total = 20 + payload.len;
    @memset(out[0..20], 0);
    out[0] = 0x45; // IPv4, IHL=5
    std.mem.writeInt(u16, out[2..4], @intCast(total), .big);
    out[8] = 64; // TTL
    out[9] = 17; // UDP
    out[12..16].* = src;
    out[16..20].* = dst;
    @memcpy(out[20..total], payload);
    return out[0..total];
}

test "end-to-end 3-peer full mesh -> signal shutdown -> virtual IP unicast & broadcast routing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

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

    var peer_a = try PeerNode.init(gpa, io, .{
        .room = "mesh-3-room",
        .secret = "mesh-secret",
        .signal_addr = sig_addr,
        .cidr = try protocol.Cidr4.parse("10.10.0.1/24"),
        .no_tun = true,
    });
    defer peer_a.deinit();

    var peer_b = try PeerNode.init(gpa, io, .{
        .room = "mesh-3-room",
        .secret = "mesh-secret",
        .signal_addr = sig_addr,
        .cidr = try protocol.Cidr4.parse("10.10.0.2/24"),
        .no_tun = true,
    });
    defer peer_b.deinit();

    var peer_c = try PeerNode.init(gpa, io, .{
        .room = "mesh-3-room",
        .secret = "mesh-secret",
        .signal_addr = sig_addr,
        .cidr = try protocol.Cidr4.parse("10.10.0.3/24"),
        .no_tun = true,
    });
    defer peer_c.deinit();

    var peers_stop = std.atomic.Value(bool).init(false);
    const runner = struct {
        fn entry(p: *PeerNode, stop: *const std.atomic.Value(bool)) void {
            p.run(stop) catch {};
        }
    };
    var ta = try std.Thread.spawn(.{}, runner.entry, .{ &peer_a, &peers_stop });
    var tb = try std.Thread.spawn(.{}, runner.entry, .{ &peer_b, &peers_stop });
    var tc = try std.Thread.spawn(.{}, runner.entry, .{ &peer_c, &peers_stop });

    // Wait up to 4s for full 3-peer mesh (each peer connected to 2 peers).
    var waited: usize = 0;
    while (waited < 4000) : (waited += 50) {
        if (peer_a.establishedPeerCount() == 2 and
            peer_b.establishedPeerCount() == 2 and
            peer_c.establishedPeerCount() == 2) break;
        try io.sleep(Io.Duration.fromMilliseconds(50), .awake);
    }
    try std.testing.expectEqual(@as(usize, 2), peer_a.establishedPeerCount());
    try std.testing.expectEqual(@as(usize, 2), peer_b.establishedPeerCount());
    try std.testing.expectEqual(@as(usize, 2), peer_c.establishedPeerCount());

    // Shut down signaling server completely: direct mesh MUST survive!
    sig_stop.store(true, .release);
    sig_thread.join();
    sig.deinit();

    // 1. Unicast from A (10.10.0.1) -> B (10.10.0.2): ONLY B should receive!
    var pkt_buf: [128]u8 = undefined;
    const to_b = makeDummyIpv4Packet(.{ 10, 10, 0, 1 }, .{ 10, 10, 0, 2 }, "hello-b", &pkt_buf);
    try std.testing.expectEqual(@as(usize, 1), peer_a.routeAndSendVirtualIpv4(to_b));

    // 2. Unicast from A (10.10.0.1) -> C (10.10.0.3): ONLY C should receive!
    const to_c = makeDummyIpv4Packet(.{ 10, 10, 0, 1 }, .{ 10, 10, 0, 3 }, "hello-c", &pkt_buf);
    try std.testing.expectEqual(@as(usize, 1), peer_a.routeAndSendVirtualIpv4(to_c));

    // 3. Broadcast to 10.10.0.255 (like MC/DST LAN discovery): BOTH B and C receive!
    const bcast = makeDummyIpv4Packet(.{ 10, 10, 0, 1 }, .{ 10, 10, 0, 255 }, "mc-lan", &pkt_buf);
    try std.testing.expectEqual(@as(usize, 2), peer_a.routeAndSendVirtualIpv4(bcast));

    var rx_wait: usize = 0;
    while (rx_wait < 1500) : (rx_wait += 25) {
        if (peer_b.peerRxPacketsByVip(.{ 10, 10, 0, 1 }) >= 2 and
            peer_c.peerRxPacketsByVip(.{ 10, 10, 0, 1 }) >= 2) break;
        try io.sleep(Io.Duration.fromMilliseconds(25), .awake);
    }
    try std.testing.expectEqual(@as(u64, 2), peer_b.peerRxPacketsByVip(.{ 10, 10, 0, 1 }));
    try std.testing.expectEqual(@as(u64, 2), peer_c.peerRxPacketsByVip(.{ 10, 10, 0, 1 }));

    peers_stop.store(true, .release);
    ta.join();
    tb.join();
    tc.join();
}

test "double symmetric NAT -> encrypted relay fallback -> background probe auto-upgrades to direct" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var sig = try @import("signal.zig").SignalServer.init(gpa, io, .{
        .listen_addr = .{ .ip4 = Io.net.Ip4Address.loopback(0) },
        .enable_relay = true,
    });
    const sig_addr = sig.localAddress();

    var sig_stop = std.atomic.Value(bool).init(false);
    var sig_thread = try std.Thread.spawn(.{}, struct {
        fn entry(s: *@import("signal.zig").SignalServer, stop: *const std.atomic.Value(bool)) void {
            s.run(stop) catch {};
        }
    }.entry, .{ &sig, &sig_stop });

    var peer_a = try PeerNode.init(gpa, io, .{
        .room = "relay-upgrade-room",
        .secret = "relay-secret",
        .signal_addr = sig_addr,
        .cidr = try protocol.Cidr4.parse("10.10.0.1/24"),
        .relay_fallback_ms = 350,
        .direct_probe_sec = 1,
        .no_tun = true,
    });
    defer peer_a.deinit();

    var peer_b = try PeerNode.init(gpa, io, .{
        .room = "relay-upgrade-room",
        .secret = "relay-secret",
        .signal_addr = sig_addr,
        .cidr = try protocol.Cidr4.parse("10.10.0.2/24"),
        .relay_fallback_ms = 350,
        .direct_probe_sec = 1,
        .no_tun = true,
    });
    defer peer_b.deinit();

    // Simulate strict double-symmetric NAT: block all direct peer-to-peer UDP!
    peer_a.drop_direct_traffic.store(true, .release);
    peer_b.drop_direct_traffic.store(true, .release);

    var peers_stop = std.atomic.Value(bool).init(false);
    const runner = struct {
        fn entry(p: *PeerNode, stop: *const std.atomic.Value(bool)) void {
            p.run(stop) catch {};
        }
    };
    var ta = try std.Thread.spawn(.{}, runner.entry, .{ &peer_a, &peers_stop });
    var tb = try std.Thread.spawn(.{}, runner.entry, .{ &peer_b, &peers_stop });

    // 1. Both peers must automatically fall back to encrypted RELAY!
    var wait_relay: usize = 0;
    while (wait_relay < 3000) : (wait_relay += 50) {
        if (peer_a.peerPathModeByVip(.{ 10, 10, 0, 2 }) == .relay and
            peer_b.peerPathModeByVip(.{ 10, 10, 0, 1 }) == .relay) break;
        try io.sleep(Io.Duration.fromMilliseconds(50), .awake);
    }
    try std.testing.expectEqual(PathMode.relay, peer_a.peerPathModeByVip(.{ 10, 10, 0, 2 }));
    try std.testing.expectEqual(PathMode.relay, peer_b.peerPathModeByVip(.{ 10, 10, 0, 1 }));

    // Send encrypted IPv4 data over the zero-knowledge relay!
    var pkt_buf: [128]u8 = undefined;
    const relayed_pkt = makeDummyIpv4Packet(.{ 10, 10, 0, 1 }, .{ 10, 10, 0, 2 }, "via-relay!", &pkt_buf);
    try std.testing.expectEqual(@as(usize, 1), peer_a.routeAndSendVirtualIpv4(relayed_pkt));

    var rx_relay_wait: usize = 0;
    while (rx_relay_wait < 1500) : (rx_relay_wait += 25) {
        if (peer_b.peerRxPacketsByVip(.{ 10, 10, 0, 1 }) >= 1) break;
        try io.sleep(Io.Duration.fromMilliseconds(25), .awake);
    }
    try std.testing.expect(peer_b.peerRxPacketsByVip(.{ 10, 10, 0, 1 }) >= 1);
    try std.testing.expect(sig.relayed_packets.load(.monotonic) >= 1);

    // 2. Now unblock direct UDP: background direct-upgrade probing MUST upgrade both peers from RELAY -> DIRECT!
    peer_a.drop_direct_traffic.store(false, .release);
    peer_b.drop_direct_traffic.store(false, .release);

    var wait_upgrade: usize = 0;
    while (wait_upgrade < 3500) : (wait_upgrade += 50) {
        if (peer_a.peerPathModeByVip(.{ 10, 10, 0, 2 }) == .direct and
            peer_b.peerPathModeByVip(.{ 10, 10, 0, 1 }) == .direct) break;
        try io.sleep(Io.Duration.fromMilliseconds(50), .awake);
    }
    try std.testing.expectEqual(PathMode.direct, peer_a.peerPathModeByVip(.{ 10, 10, 0, 2 }));
    try std.testing.expectEqual(PathMode.direct, peer_b.peerPathModeByVip(.{ 10, 10, 0, 1 }));

    // 3. Shut down signal/relay server completely and verify upgraded DIRECT tunnel stays alive!
    sig_stop.store(true, .release);
    sig_thread.join();
    sig.deinit();

    const direct_pkt = makeDummyIpv4Packet(.{ 10, 10, 0, 1 }, .{ 10, 10, 0, 2 }, "upgraded-direct!", &pkt_buf);
    try std.testing.expectEqual(@as(usize, 1), peer_a.routeAndSendVirtualIpv4(direct_pkt));

    var rx_dir_wait: usize = 0;
    while (rx_dir_wait < 1500) : (rx_dir_wait += 25) {
        if (peer_b.peerRxPacketsByVip(.{ 10, 10, 0, 1 }) >= 2) break;
        try io.sleep(Io.Duration.fromMilliseconds(25), .awake);
    }
    try std.testing.expect(peer_b.peerRxPacketsByVip(.{ 10, 10, 0, 1 }) >= 2);

    peers_stop.store(true, .release);
    ta.join();
    tb.join();
}
