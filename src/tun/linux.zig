const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const tun = @import("../tun.zig");
const protocol = @import("../protocol.zig");

const TUNSETIFF: u32 = 0x400454ca;
const IFF_TUN: u16 = 0x0001;
const IFF_NO_PI: u16 = 0x1000;

const IfReq = extern struct {
    name: [16]u8,
    flags: u16,
    _pad: [22]u8,
};

fd: linux.fd_t,
name_buf: [16]u8,
name_len: usize,

const Self = @This();

pub fn open(gpa: std.mem.Allocator, io: Io, cfg: tun.TunConfig) !Self {
    const open_res = linux.open("/dev/net/tun", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(open_res) != .SUCCESS) {
        return error.TunOpenFailed;
    }
    const fd: linux.fd_t = @intCast(open_res);
    errdefer _ = linux.close(fd);

    var ifr: IfReq = .{
        .name = @splat(0),
        .flags = IFF_TUN | IFF_NO_PI,
        ._pad = @splat(0),
    };
    const desired = cfg.name orelse "ckck0";
    if (desired.len >= ifr.name.len) return error.InterfaceNameTooLong;
    @memcpy(ifr.name[0..desired.len], desired);

    const ioctl_res = linux.ioctl(fd, TUNSETIFF, @intFromPtr(&ifr));
    if (linux.errno(ioctl_res) != .SUCCESS) {
        return error.TunIoctlFailed;
    }

    const actual_name = std.mem.sliceTo(&ifr.name, 0);
    var self = Self{
        .fd = fd,
        .name_buf = ifr.name,
        .name_len = actual_name.len,
    };

    try configureInterface(gpa, io, self.ifName(), cfg);
    return self;
}

fn configureInterface(gpa: std.mem.Allocator, io: Io, if_name: []const u8, cfg: tun.TunConfig) !void {
    var cidr_buf: [32]u8 = undefined;
    var mtu_buf: [16]u8 = undefined;
    const cidr_str = std.fmt.bufPrint(
        &cidr_buf,
        "{d}.{d}.{d}.{d}/{d}",
        .{ cfg.cidr.ip[0], cfg.cidr.ip[1], cfg.cidr.ip[2], cfg.cidr.ip[3], cfg.cidr.prefix },
    ) catch unreachable;
    const mtu_str = std.fmt.bufPrint(&mtu_buf, "{d}", .{cfg.mtu}) catch unreachable;

    try tun.runCmd(gpa, io, &.{ "ip", "addr", "replace", cidr_str, "dev", if_name });
    try tun.runCmd(gpa, io, &.{ "ip", "link", "set", "dev", if_name, "mtu", mtu_str, "up" });
}

pub fn ifName(self: *const Self) []const u8 {
    return self.name_buf[0..self.name_len];
}

pub fn readPacket(self: *Self, buf: []u8) !?usize {
    var fds = [_]linux.pollfd{.{
        .fd = self.fd,
        .events = linux.POLL.IN,
        .revents = 0,
    }};
    const poll_res = linux.poll(&fds, fds.len, 200);
    const err = linux.errno(poll_res);
    if (err == .INTR) return null;
    if (err != .SUCCESS) return error.TunPollFailed;
    if (poll_res == 0) return null;

    const read_res = linux.read(self.fd, buf.ptr, buf.len);
    const rerr = linux.errno(read_res);
    if (rerr == .INTR or rerr == .AGAIN) return null;
    if (rerr != .SUCCESS) return error.TunReadFailed;
    if (read_res == 0) return null;
    return read_res;
}

pub fn writePacket(self: *Self, packet: []const u8) !void {
    if (packet.len == 0) return;
    const res = linux.write(self.fd, packet.ptr, packet.len);
    if (linux.errno(res) != .SUCCESS) return error.TunWriteFailed;
}

pub fn close(self: *Self) void {
    _ = linux.close(self.fd);
    self.fd = -1;
}
