const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const protocol = @import("protocol.zig");

pub const TunConfig = struct {
    cidr: protocol.Cidr4,
    mtu: u16 = protocol.default_mtu,
    name: ?[]const u8 = null,
};

const Impl = switch (builtin.os.tag) {
    .macos => @import("tun/macos.zig"),
    .linux => @import("tun/linux.zig"),
    .windows => @import("tun/windows.zig"),
    else => @compileError("Unsupported OS for TUN device"),
};

pub const TunDevice = struct {
    inner: Impl,

    pub fn open(gpa: std.mem.Allocator, io: Io, cfg: TunConfig) !TunDevice {
        return .{ .inner = try Impl.open(gpa, io, cfg) };
    }

    pub fn ifName(self: *const TunDevice) []const u8 {
        return self.inner.ifName();
    }

    /// Reads one raw Layer-3 IP packet into `buf`.
    /// Returns `null` if the poll/wait timed out without data (allowing clean shutdown checks).
    pub fn readPacket(self: *TunDevice, buf: []u8) !?usize {
        return self.inner.readPacket(buf);
    }

    /// Writes one raw Layer-3 IP packet to the TUN interface.
    pub fn writePacket(self: *TunDevice, packet: []const u8) !void {
        return self.inner.writePacket(packet);
    }

    pub fn close(self: *TunDevice) void {
        self.inner.close();
    }
};

/// Helper to run an OS network configuration command and fail cleanly on non-zero exit.
pub fn runCmd(gpa: std.mem.Allocator, io: Io, argv: []const []const u8) !void {
    const result = try std.process.run(gpa, io, .{
        .argv = argv,
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    switch (result.term) {
        .exited => |code| {
            if (code != 0) {
                std.debug.print("[tun] command failed (exit {d}): {s}\n", .{ code, result.stderr });
                return error.InterfaceConfigFailed;
            }
        },
        else => return error.InterfaceConfigFailed,
    }
}
