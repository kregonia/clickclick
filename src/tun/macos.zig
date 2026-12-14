const std = @import("std");
const Io = std.Io;
const tun = @import("../tun.zig");
const protocol = @import("../protocol.zig");

const PF_SYSTEM: c_int = 32;
const AF_SYSTEM: u8 = 32;
const SOCK_DGRAM: c_int = 2;
const SYSPROTO_CONTROL: c_int = 2;
const AF_SYS_CONTROL: u16 = 2;
const UTUN_OPT_IFNAME: u32 = 2;
const UTUN_CONTROL_NAME = "com.apple.net.utun_control";
// _IOWR('N', 3, struct ctl_info) where sizeof(struct ctl_info) == 100
const CTLIOCGINFO: c_ulong = 0xc0644e03;

const AF_INET_BE = [4]u8{ 0, 0, 0, 2 };
const AF_INET6_BE = [4]u8{ 0, 0, 0, 30 };

const CtlInfo = extern struct {
    ctl_id: u32,
    ctl_name: [96]u8,
};

const SockaddrCtl = extern struct {
    sc_len: u8,
    sc_family: u8,
    ss_sysaddr: u16,
    sc_id: u32,
    sc_unit: u32,
    sc_reserved: [5]u32,
};

const c = struct {
    extern "c" fn socket(domain: c_int, sock_type: c_int, protocol_num: c_int) c_int;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
    extern "c" fn close(fd: c_int) c_int;
};

fd: std.posix.fd_t,
name_buf: [32]u8,
name_len: usize,

const Self = @This();

pub fn open(gpa: std.mem.Allocator, io: Io, cfg: tun.TunConfig) !Self {
    const fd = c.socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
    if (fd < 0) return error.UtunSocketFailed;
    errdefer _ = c.close(fd);

    var info: CtlInfo = .{
        .ctl_id = 0,
        .ctl_name = @splat(0),
    };
    @memcpy(info.ctl_name[0..UTUN_CONTROL_NAME.len], UTUN_CONTROL_NAME);

    if (c.ioctl(fd, CTLIOCGINFO, &info) < 0) {
        return error.UtunControlInfoFailed;
    }

    var unit: u32 = 0; // 0 = auto-assign next available utunN
    if (cfg.name) |n| {
        if (std.mem.startsWith(u8, n, "utun")) {
            const parsed = std.fmt.parseInt(u32, n[4..], 10) catch return error.InvalidUtunName;
            unit = parsed + 1;
        } else {
            return error.InvalidUtunName;
        }
    }

    var sc: SockaddrCtl = .{
        .sc_len = @sizeOf(SockaddrCtl),
        .sc_family = AF_SYSTEM,
        .ss_sysaddr = AF_SYS_CONTROL,
        .sc_id = info.ctl_id,
        .sc_unit = unit,
        .sc_reserved = .{ 0, 0, 0, 0, 0 },
    };

    if (std.c.connect(fd, @ptrCast(&sc), @sizeOf(SockaddrCtl)) < 0) {
        return error.UtunConnectFailed;
    }

    var name_buf: [32]u8 = @splat(0);
    var optlen: std.posix.socklen_t = name_buf.len;
    if (std.c.getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, &name_buf, &optlen) < 0) {
        return error.UtunGetNameFailed;
    }
    const name_slice = std.mem.sliceTo(&name_buf, 0);

    var self = Self{
        .fd = fd,
        .name_buf = name_buf,
        .name_len = name_slice.len,
    };

    try configureInterface(gpa, io, self.ifName(), cfg);
    return self;
}

fn configureInterface(gpa: std.mem.Allocator, io: Io, if_name: []const u8, cfg: tun.TunConfig) !void {
    var ip_buf: [32]u8 = undefined;
    var mask_buf: [32]u8 = undefined;
    var mtu_buf: [16]u8 = undefined;
    var net_buf: [40]u8 = undefined;

    const ip_str = protocol.Cidr4.formatIp(cfg.cidr.ip, &ip_buf);
    const mask_str = protocol.Cidr4.formatIp(cfg.cidr.netmask(), &mask_buf);
    const mtu_str = std.fmt.bufPrint(&mtu_buf, "{d}", .{cfg.mtu}) catch unreachable;

    const net_ip = cfg.cidr.network();
    const net_cidr_str = std.fmt.bufPrint(
        &net_buf,
        "{d}.{d}.{d}.{d}/{d}",
        .{ net_ip[0], net_ip[1], net_ip[2], net_ip[3], cfg.cidr.prefix },
    ) catch unreachable;

    try tun.runCmd(gpa, io, &.{
        "/sbin/ifconfig", if_name, "inet", ip_str, ip_str, "netmask", mask_str, "mtu", mtu_str, "up",
    });

    // Add subnet route so traffic to any peer in the virtual LAN routes through utun.
    // Ignore error only if route already exists; otherwise fail.
    tun.runCmd(gpa, io, &.{
        "/sbin/route", "-n", "add", "-net", net_cidr_str, "-interface", if_name,
    }) catch {
        // Fallback: try replacing existing route
        try tun.runCmd(gpa, io, &.{
            "/sbin/route", "-n", "change", "-net", net_cidr_str, "-interface", if_name,
        });
    };
}

pub fn ifName(self: *const Self) []const u8 {
    return self.name_buf[0..self.name_len];
}

pub fn readPacket(self: *Self, buf: []u8) !?usize {
    var fds = [_]std.posix.pollfd{.{
        .fd = self.fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const ready = std.posix.poll(&fds, 200) catch |err| switch (err) {
        error.Unexpected => return null,
        else => return err,
    };
    if (ready == 0) return null;

    var raw: [protocol.max_udp_packet_size + 4]u8 = undefined;
    const max_read = @min(raw.len, buf.len + 4);
    const n = std.c.read(self.fd, &raw, max_read);
    if (n <= 4) {
        if (n < 0) return error.TunReadFailed;
        return null;
    }
    const payload_len: usize = @intCast(n - 4);
    @memcpy(buf[0..payload_len], raw[4 .. 4 + payload_len]);
    return payload_len;
}

pub fn writePacket(self: *Self, packet: []const u8) !void {
    if (packet.len == 0 or packet.len > protocol.max_udp_packet_size) return;

    const ip_ver = packet[0] >> 4;
    const hdr = switch (ip_ver) {
        4 => AF_INET_BE,
        6 => AF_INET6_BE,
        else => return, // drop non-IP packets
    };

    var raw: [protocol.max_udp_packet_size + 4]u8 = undefined;
    @memcpy(raw[0..4], &hdr);
    @memcpy(raw[4 .. 4 + packet.len], packet);

    const written = std.c.write(self.fd, &raw, packet.len + 4);
    if (written < 0) return error.TunWriteFailed;
}

pub fn close(self: *Self) void {
    _ = c.close(self.fd);
    self.fd = -1;
}
