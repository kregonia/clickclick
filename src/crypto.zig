const std = @import("std");
const crypto = std.crypto;
const protocol = @import("protocol.zig");

const Sha256 = crypto.hash.sha2.Sha256;
const HmacSha256 = crypto.auth.hmac.sha2.HmacSha256;
const HkdfSha256 = crypto.kdf.hkdf.HkdfSha256;
pub const X25519 = crypto.dh.X25519;
pub const ChaCha20Poly1305 = crypto.aead.chacha_poly.ChaCha20Poly1305;

pub fn deriveRoomHash(room: []const u8) [32]u8 {
    var h = Sha256.init(.{});
    h.update("ckck-room-v1:");
    h.update(room);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

pub fn derivePsk(secret: []const u8) [32]u8 {
    var h = Sha256.init(.{});
    h.update("ckck-psk-v1:");
    h.update(secret);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

pub fn computePunchMac(
    psk: [32]u8,
    msg_type: protocol.MsgType,
    room_hash: [32]u8,
    peer_id: [16]u8,
    pubkey: [32]u8,
    virtual_ip: [4]u8,
    nonce: [16]u8,
) [32]u8 {
    var mac = HmacSha256.init(&psk);
    const label = switch (msg_type) {
        .punch_init => "ckck-punch-init-v2:",
        .punch_ack => "ckck-punch-ack-v2:",
        else => unreachable,
    };
    mac.update(label);
    mac.update(&room_hash);
    mac.update(&peer_id);
    mac.update(&pubkey);
    mac.update(&virtual_ip);
    mac.update(&nonce);
    var out: [32]u8 = undefined;
    mac.final(&out);
    return out;
}

pub fn verifyPunchMac(
    psk: [32]u8,
    room_hash: [32]u8,
    msg: protocol.PunchMsg,
) bool {
    const expected = computePunchMac(
        psk,
        msg.msg_type,
        room_hash,
        msg.peer_id,
        msg.pubkey,
        msg.virtual_ip,
        msg.nonce,
    );
    return crypto.timing_safe.eql([32]u8, expected, msg.mac);
}

/// Sliding-window anti-replay filter (64-packet window).
pub const ReplayWindow = struct {
    max_counter: u64 = 0,
    bitmap: u64 = 0,

    pub fn checkAndUpdate(self: *ReplayWindow, counter: u64) bool {
        if (counter == 0) return false;
        if (counter > self.max_counter) {
            const diff = counter - self.max_counter;
            if (diff >= 64) {
                self.bitmap = 1;
            } else {
                self.bitmap = (self.bitmap << @intCast(diff)) | 1;
            }
            self.max_counter = counter;
            return true;
        }
        const diff = self.max_counter - counter;
        if (diff >= 64) return false;
        const bit: u64 = @as(u64, 1) << @intCast(diff);
        if ((self.bitmap & bit) != 0) return false;
        self.bitmap |= bit;
        return true;
    }
};

pub const SessionCipher = struct {
    tx_key: [32]u8,
    rx_key: [32]u8,
    tx_counter: std.atomic.Value(u64),
    rx_replay: ReplayWindow,
    local_sender_tag: [protocol.sender_tag_len]u8,
    remote_sender_tag: [protocol.sender_tag_len]u8,
    remote_pubkey: [32]u8,

    pub const InitError = error{
        IdentityElement,
        SamePublicKey,
    };

    /// Derives symmetric directional ChaCha20-Poly1305 session keys from
    /// ephemeral X25519 DH shared secret mixed with the pre-shared key (PSK).
    pub fn init(
        local_kp: X25519.KeyPair,
        remote_pubkey: [32]u8,
        psk: [32]u8,
        room_hash: [32]u8,
        local_sender_tag: [protocol.sender_tag_len]u8,
        remote_sender_tag: [protocol.sender_tag_len]u8,
    ) InitError!SessionCipher {
        const order = std.mem.order(u8, &local_kp.public_key, &remote_pubkey);
        if (order == .eq) return error.SamePublicKey;

        const dh_shared = X25519.scalarmult(local_kp.secret_key, remote_pubkey) catch return error.IdentityElement;

        const is_low = (order == .lt);
        const low_pk = if (is_low) local_kp.public_key else remote_pubkey;
        const high_pk = if (is_low) remote_pubkey else local_kp.public_key;

        var salt_h = Sha256.init(.{});
        salt_h.update("ckck-session-salt-v1:");
        salt_h.update(&room_hash);
        salt_h.update(&low_pk);
        salt_h.update(&high_pk);
        var salt: [32]u8 = undefined;
        salt_h.final(&salt);

        var ikm: [64]u8 = undefined;
        @memcpy(ikm[0..32], &dh_shared);
        @memcpy(ikm[32..64], &psk);
        defer crypto.secureZero(u8, &ikm);

        const prk = HkdfSha256.extract(&salt, &ikm);

        var key_low_to_high: [32]u8 = undefined;
        var key_high_to_low: [32]u8 = undefined;
        HkdfSha256.expand(&key_low_to_high, "ckck-low-to-high-v1", prk);
        HkdfSha256.expand(&key_high_to_low, "ckck-high-to-low-v1", prk);

        return .{
            .tx_key = if (is_low) key_low_to_high else key_high_to_low,
            .rx_key = if (is_low) key_high_to_low else key_low_to_high,
            .tx_counter = .init(1),
            .rx_replay = .{},
            .local_sender_tag = local_sender_tag,
            .remote_sender_tag = remote_sender_tag,
            .remote_pubkey = remote_pubkey,
        };
    }

    fn makeNonce(counter: u64) [ChaCha20Poly1305.nonce_length]u8 {
        var nonce: [12]u8 = @splat(0);
        std.mem.writeInt(u64, nonce[4..12], counter, .little);
        return nonce;
    }

    /// Encrypts `plaintext` into `out_buf` with full wire header (including sender_tag) + AEAD tag.
    /// Thread-safe for concurrent senders via atomic counter fetch-add.
    pub fn sealPacket(
        self: *SessionCipher,
        msg_type: protocol.MsgType,
        plaintext: []const u8,
        out_buf: []u8,
    ) error{BufferTooSmall}![]u8 {
        const total_len = protocol.encrypted_header_len + plaintext.len + protocol.aead_tag_len;
        if (out_buf.len < total_len) return error.BufferTooSmall;

        const counter = self.tx_counter.fetchAdd(1, .monotonic);
        protocol.writeEncryptedHeader(
            out_buf[0..protocol.encrypted_header_len],
            msg_type,
            self.local_sender_tag,
            counter,
        );

        const nonce = makeNonce(counter);
        const ad = out_buf[0..protocol.encrypted_header_len];
        const ciphertext = out_buf[protocol.encrypted_header_len .. protocol.encrypted_header_len + plaintext.len];
        const tag_ptr: *[16]u8 = out_buf[protocol.encrypted_header_len + plaintext.len ..][0..16];

        ChaCha20Poly1305.encrypt(ciphertext, tag_ptr, plaintext, ad, nonce, self.tx_key);
        return out_buf[0..total_len];
    }

    pub const OpenResult = struct {
        msg_type: protocol.MsgType,
        sender_tag: [protocol.sender_tag_len]u8,
        counter: u64,
        plaintext: []u8,
    };

    /// Decrypts and authenticates a wire packet, enforcing sender_tag match and anti-replay protection.
    pub fn openPacket(
        self: *SessionCipher,
        packet: []const u8,
        out_plain: []u8,
    ) error{ InvalidPacket, AuthenticationFailed, ReplayDetected, BufferTooSmall }!OpenResult {
        const hdr = protocol.parseEncryptedHeader(packet) catch return error.InvalidPacket;
        if (!std.mem.eql(u8, &hdr.sender_tag, &self.remote_sender_tag)) {
            return error.AuthenticationFailed;
        }
        const payload_len = packet.len - protocol.encrypted_header_len - protocol.aead_tag_len;
        if (out_plain.len < payload_len) return error.BufferTooSmall;

        const ad = packet[0..protocol.encrypted_header_len];
        const ciphertext = packet[protocol.encrypted_header_len .. protocol.encrypted_header_len + payload_len];
        const tag: [16]u8 = packet[protocol.encrypted_header_len + payload_len ..][0..16].*;
        const nonce = makeNonce(hdr.counter);

        // Verify MAC before touching replay state so forged packets can't shift the window.
        ChaCha20Poly1305.decrypt(out_plain[0..payload_len], ciphertext, tag, ad, nonce, self.rx_key) catch {
            return error.AuthenticationFailed;
        };

        if (!self.rx_replay.checkAndUpdate(hdr.counter)) {
            return error.ReplayDetected;
        }

        return .{
            .msg_type = hdr.msg_type,
            .sender_tag = hdr.sender_tag,
            .counter = hdr.counter,
            .plaintext = out_plain[0..payload_len],
        };
    }
};

test "session cipher bidirectional encrypt decrypt and anti-replay" {
    const seed_a: [32]u8 = @splat(0x11);
    const seed_b: [32]u8 = @splat(0x22);
    const kp_a = X25519.KeyPair.generateDeterministic(seed_a);
    const kp_b = X25519.KeyPair.generateDeterministic(seed_b);
    const psk = derivePsk("super-secret-passphrase");
    const room = deriveRoomHash("home-lan");
    const tag_a: [8]u8 = @splat(0xA1);
    const tag_b: [8]u8 = @splat(0xB2);

    var sess_a = try SessionCipher.init(kp_a, kp_b.public_key, psk, room, tag_a, tag_b);
    var sess_b = try SessionCipher.init(kp_b, kp_a.public_key, psk, room, tag_b, tag_a);

    // A -> B
    var wire_buf: [256]u8 = undefined;
    var plain_buf: [256]u8 = undefined;
    const pkt1 = try sess_a.sealPacket(.data, "hello mesh lan!", &wire_buf);
    const open1 = try sess_b.openPacket(pkt1, &plain_buf);
    try std.testing.expectEqual(protocol.MsgType.data, open1.msg_type);
    try std.testing.expectEqualSlices(u8, &tag_a, &open1.sender_tag);
    try std.testing.expectEqualStrings("hello mesh lan!", open1.plaintext);

    // Replaying pkt1 must fail!
    try std.testing.expectError(error.ReplayDetected, sess_b.openPacket(pkt1, &plain_buf));

    // Tampering with ciphertext must fail authentication!
    pkt1[pkt1.len - 1] ^= 0x01;
    try std.testing.expectError(error.AuthenticationFailed, sess_b.openPacket(pkt1, &plain_buf));

    // B -> A keepalive (empty payload)
    const ka = try sess_b.sealPacket(.keepalive, &.{}, &wire_buf);
    const open_ka = try sess_a.openPacket(ka, &plain_buf);
    try std.testing.expectEqual(protocol.MsgType.keepalive, open_ka.msg_type);
    try std.testing.expectEqual(@as(usize, 0), open_ka.plaintext.len);
}

test "punch mac verification with virtual_ip" {
    const psk = derivePsk("secret");
    const room = deriveRoomHash("room1");
    const kp = X25519.KeyPair.generateDeterministic(@splat(0x42));
    const peer_id: [16]u8 = @splat(0x07);
    const virtual_ip = [4]u8{ 10, 10, 0, 3 };
    const nonce: [16]u8 = @splat(0x99);

    const msg = protocol.PunchMsg{
        .msg_type = .punch_init,
        .peer_id = peer_id,
        .pubkey = kp.public_key,
        .virtual_ip = virtual_ip,
        .nonce = nonce,
        .mac = computePunchMac(psk, .punch_init, room, peer_id, kp.public_key, virtual_ip, nonce),
    };
    try std.testing.expect(verifyPunchMac(psk, room, msg));

    var tampered = msg;
    tampered.virtual_ip[3] = 4;
    try std.testing.expect(!verifyPunchMac(psk, room, tampered));
}
