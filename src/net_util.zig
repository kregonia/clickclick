const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Ip4Address = Io.net.Ip4Address;

fn isIgnoredIfName(name: []const u8) bool {
    const ignored_prefixes = [_][]const u8{
        "lo",
        "utun",
        "tun",
        "tap",
        "ckck",
        "zlan",
        "docker",
        "br-",
        "veth",
        "virbr",
        "awdl",
        "llw",
        "bridge",
        "gif",
        "stf",
        "anpi",
        "ap",
        "tailscale",
        "wg",
        "zt",
    };
    for (ignored_prefixes) |pfx| {
        if (std.mem.startsWith(u8, name, pfx)) return true;
    }
    return false;
}

fn scoreLanIpv4(bytes: [4]u8, if_name: []const u8, exclude_ip: [4]u8) u8 {
    // Reject invalid, loopback, link-local, benchmark/fake-ip (Clash 198.18.0.0/15), and our own TUN IP.
    if (bytes[0] == 0 or bytes[0] == 127) return 0;
    if (bytes[0] == 169 and bytes[1] == 254) return 0;
    if (bytes[0] == 198 and (bytes[1] == 18 or bytes[1] == 19)) return 0;
    if (std.mem.eql(u8, &bytes, &exclude_ip)) return 0;
    if (isIgnoredIfName(if_name)) return 0;

    var score: u8 = 10;
    // Strongly prefer RFC1918 private LAN addresses.
    if (bytes[0] == 192 and bytes[1] == 168) {
        score += 50;
    } else if (bytes[0] == 10) {
        score += 45;
    } else if (bytes[0] == 172 and bytes[1] >= 16 and bytes[1] <= 31) {
        score += 40;
    }

    // Prefer typical physical ethernet/Wi-Fi interfaces.
    if (std.mem.startsWith(u8, if_name, "en") or
        std.mem.startsWith(u8, if_name, "eth") or
        std.mem.startsWith(u8, if_name, "wl"))
    {
        score += 20;
    }
    return score;
}

/// Best-effort detection of the host's primary physical LAN IPv4 address.
/// Avoids virtual/proxy TUN interfaces (like macOS Clash `utun0` 198.18.0.1) and Docker bridges.
pub fn detectLocalLanIp(io: Io, exclude_ip: [4]u8, port: u16) ?IpAddress {
    const maybe_bytes: ?[4]u8 = switch (builtin.os.tag) {
        .macos => detectMacos(exclude_ip),
        .linux => detectLinux(exclude_ip),
        .windows => detectWindows(io, exclude_ip),
        else => null,
    };
    if (maybe_bytes) |b| {
        return .{ .ip4 = .{ .bytes = b, .port = port } };
    }
    return null;
}

const MacosIfAddrs = extern struct {
    ifa_next: ?*MacosIfAddrs,
    ifa_name: ?[*:0]const u8,
    ifa_flags: c_uint,
    ifa_addr: ?*const std.posix.sockaddr,
    ifa_netmask: ?*const std.posix.sockaddr,
    ifa_dstaddr: ?*const std.posix.sockaddr,
    ifa_data: ?*anyopaque,
};

fn detectMacos(exclude_ip: [4]u8) ?[4]u8 {
    const c = struct {
        extern "c" fn getifaddrs(ifap: *?*MacosIfAddrs) c_int;
        extern "c" fn freeifaddrs(ifa: *MacosIfAddrs) void;
    };
    const IFF_UP: c_uint = 0x1;
    const IFF_LOOPBACK: c_uint = 0x8;
    const AF_INET: u8 = 2;

    var head: ?*MacosIfAddrs = null;
    if (c.getifaddrs(&head) != 0) return null;
    const first = head orelse return null;
    defer c.freeifaddrs(first);

    var best_score: u8 = 0;
    var best_ip: ?[4]u8 = null;

    var cur: ?*MacosIfAddrs = first;
    while (cur) |ifa| : (cur = ifa.ifa_next) {
        if ((ifa.ifa_flags & IFF_UP) == 0 or (ifa.ifa_flags & IFF_LOOPBACK) != 0) continue;
        const sa = ifa.ifa_addr orelse continue;
        if (sa.family != AF_INET) continue;
        const name_z = ifa.ifa_name orelse continue;
        const name = std.mem.sliceTo(name_z, 0);

        const sin: *const std.posix.sockaddr.in = @ptrCast(@alignCast(sa));
        const ip_bytes: [4]u8 = @bitCast(sin.addr);
        const s = scoreLanIpv4(ip_bytes, name, exclude_ip);
        if (s > best_score) {
            best_score = s;
            best_ip = ip_bytes;
        }
    }
    return best_ip;
}

fn detectLinux(exclude_ip: [4]u8) ?[4]u8 {
    const linux = std.os.linux;
    const SIOCGIFCONF: u32 = 0x8912;
    const AF_INET: u16 = 2;

    // Standard Linux struct ifreq on 64-bit is 40 bytes: ifr_name[16] + ifr_ifru[24].
    const IfReqAddr = extern struct {
        name: [16]u8,
        sa_family: u16,
        sin_port: u16,
        sin_addr: [4]u8,
        _pad: [16]u8,
    };
    const IfConf = extern struct {
        ifc_len: c_int,
        ifc_buf: [*]u8,
    };

    const sock_res = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(sock_res) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(sock_res);
    defer _ = linux.close(fd);

    var reqs: [64]IfReqAddr = undefined;
    var ifc: IfConf = .{
        .ifc_len = @intCast(@sizeOf(@TypeOf(reqs))),
        .ifc_buf = @ptrCast(&reqs),
    };

    const res = linux.ioctl(fd, SIOCGIFCONF, @intFromPtr(&ifc));
    if (linux.errno(res) != .SUCCESS or ifc.ifc_len <= 0) return null;

    const count: usize = @intCast(@divTrunc(ifc.ifc_len, @as(c_int, @intCast(@sizeOf(IfReqAddr)))));
    var best_score: u8 = 0;
    var best_ip: ?[4]u8 = null;

    for (reqs[0..@min(count, reqs.len)]) |req| {
        if (req.sa_family != AF_INET) continue;
        const name = std.mem.sliceTo(&req.name, 0);
        const s = scoreLanIpv4(req.sin_addr, name, exclude_ip);
        if (s > best_score) {
            best_score = s;
            best_ip = req.sin_addr;
        }
    }
    return best_ip;
}

fn detectWindows(io: Io, exclude_ip: [4]u8) ?[4]u8 {
    // Probe routing table using unconnected UDP connect to common RFC1918 gateways (no packets sent).
    const probes = [_][4]u8{
        .{ 192, 168, 1, 1 },
        .{ 192, 168, 0, 1 },
        .{ 10, 0, 0, 1 },
        .{ 172, 16, 0, 1 },
    };
    for (probes) |target| {
        const dest = IpAddress{ .ip4 = .{ .bytes = target, .port = 80 } };
        const stream = dest.connect(io, .{ .mode = .dgram, .protocol = .udp }) catch continue;
        defer stream.close(io);
        switch (stream.socket.address) {
            .ip4 => |ip4| {
                if (scoreLanIpv4(ip4.bytes, "eth0", exclude_ip) > 0) {
                    return ip4.bytes;
                }
            },
            .ip6 => {},
        }
    }
    return null;
}

test "scoreLanIpv4 filters fake-ip, docker, and loopback" {
    const tun_ip = [4]u8{ 10, 10, 0, 1 };
    try std.testing.expectEqual(@as(u8, 0), scoreLanIpv4(.{ 127, 0, 0, 1 }, "lo0", tun_ip));
    try std.testing.expectEqual(@as(u8, 0), scoreLanIpv4(.{ 198, 18, 0, 1 }, "utun0", tun_ip));
    try std.testing.expectEqual(@as(u8, 0), scoreLanIpv4(.{ 172, 17, 0, 1 }, "docker0", tun_ip));
    try std.testing.expectEqual(@as(u8, 0), scoreLanIpv4(.{ 10, 10, 0, 1 }, "en0", tun_ip));
    try std.testing.expect(scoreLanIpv4(.{ 192, 168, 1, 211 }, "en0", tun_ip) > 50);
    try std.testing.expect(scoreLanIpv4(.{ 192, 168, 1, 9 }, "wlp1s0", tun_ip) > 50);
}
