const std = @import("std");
const Io = std.Io;
const windows = std.os.windows;
const tun = @import("../tun.zig");
const protocol = @import("../protocol.zig");

const HMODULE = *opaque {};
const WINTUN_ADAPTER_HANDLE = *opaque {};
const WINTUN_SESSION_HANDLE = *opaque {};

const ERROR_NO_MORE_ITEMS: u32 = 259;
const WAIT_OBJECT_0: u32 = 0;
const RING_CAPACITY: u32 = 0x400000; // 4 MiB

extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?HMODULE;
extern "kernel32" fn GetProcAddress(hModule: HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FreeLibrary(hLibModule: HMODULE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WaitForSingleObject(hHandle: windows.HANDLE, dwMilliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

const CreateAdapterFn = *const fn ([*:0]const u16, [*:0]const u16, ?*const windows.GUID) callconv(.winapi) ?WINTUN_ADAPTER_HANDLE;
const CloseAdapterFn = *const fn (WINTUN_ADAPTER_HANDLE) callconv(.winapi) void;
const StartSessionFn = *const fn (WINTUN_ADAPTER_HANDLE, u32) callconv(.winapi) ?WINTUN_SESSION_HANDLE;
const EndSessionFn = *const fn (WINTUN_SESSION_HANDLE) callconv(.winapi) void;
const GetReadWaitEventFn = *const fn (WINTUN_SESSION_HANDLE) callconv(.winapi) windows.HANDLE;
const ReceivePacketFn = *const fn (WINTUN_SESSION_HANDLE, *u32) callconv(.winapi) ?[*]const u8;
const ReleaseReceivePacketFn = *const fn (WINTUN_SESSION_HANDLE, [*]const u8) callconv(.winapi) void;
const AllocateSendPacketFn = *const fn (WINTUN_SESSION_HANDLE, u32) callconv(.winapi) ?[*]u8;
const SendPacketFn = *const fn (WINTUN_SESSION_HANDLE, [*]const u8) callconv(.winapi) void;

dll: HMODULE,
adapter: WINTUN_ADAPTER_HANDLE,
session: WINTUN_SESSION_HANDLE,
read_event: windows.HANDLE,
fn_close_adapter: CloseAdapterFn,
fn_end_session: EndSessionFn,
fn_receive: ReceivePacketFn,
fn_release: ReleaseReceivePacketFn,
fn_alloc_send: AllocateSendPacketFn,
fn_send: SendPacketFn,
name_buf: [64]u8,
name_len: usize,

const Self = @This();

fn loadProc(comptime T: type, dll: HMODULE, name: [*:0]const u8) !T {
    const ptr = GetProcAddress(dll, name) orelse return error.WintunSymbolNotFound;
    return @ptrCast(@alignCast(ptr));
}

pub fn open(gpa: std.mem.Allocator, io: Io, cfg: tun.TunConfig) !Self {
    const dll_name = std.unicode.utf8ToUtf16LeStringLiteral("wintun.dll");
    const dll = LoadLibraryW(dll_name) orelse {
        std.debug.print("[tun] failed to load wintun.dll (place wintun.dll next to ckck.exe or in System32)\n", .{});
        return error.WintunDllNotFound;
    };
    errdefer _ = FreeLibrary(dll);

    const fn_create = try loadProc(CreateAdapterFn, dll, "WintunCreateAdapter");
    const fn_close_adapter = try loadProc(CloseAdapterFn, dll, "WintunCloseAdapter");
    const fn_start_session = try loadProc(StartSessionFn, dll, "WintunStartSession");
    const fn_end_session = try loadProc(EndSessionFn, dll, "WintunEndSession");
    const fn_get_event = try loadProc(GetReadWaitEventFn, dll, "WintunGetReadWaitEvent");
    const fn_receive = try loadProc(ReceivePacketFn, dll, "WintunReceivePacket");
    const fn_release = try loadProc(ReleaseReceivePacketFn, dll, "WintunReleaseReceivePacket");
    const fn_alloc_send = try loadProc(AllocateSendPacketFn, dll, "WintunAllocateSendPacket");
    const fn_send = try loadProc(SendPacketFn, dll, "WintunSendPacket");

    const desired = cfg.name orelse "ckck0";
    if (desired.len >= 64) return error.InterfaceNameTooLong;

    var name_w_buf: [65]u16 = @splat(0);
    const w_len = try std.unicode.utf8ToUtf16Le(&name_w_buf, desired);
    name_w_buf[w_len] = 0;

    const tunnel_type_w = std.unicode.utf8ToUtf16LeStringLiteral("clickclick");
    const adapter = fn_create(@ptrCast(&name_w_buf), tunnel_type_w, null) orelse {
        return error.WintunCreateAdapterFailed;
    };
    errdefer fn_close_adapter(adapter);

    const session = fn_start_session(adapter, RING_CAPACITY) orelse {
        return error.WintunStartSessionFailed;
    };
    errdefer fn_end_session(session);

    const read_event = fn_get_event(session);

    var name_buf: [64]u8 = @splat(0);
    @memcpy(name_buf[0..desired.len], desired);

    const self = Self{
        .dll = dll,
        .adapter = adapter,
        .session = session,
        .read_event = read_event,
        .fn_close_adapter = fn_close_adapter,
        .fn_end_session = fn_end_session,
        .fn_receive = fn_receive,
        .fn_release = fn_release,
        .fn_alloc_send = fn_alloc_send,
        .fn_send = fn_send,
        .name_buf = name_buf,
        .name_len = desired.len,
    };

    try configureInterface(gpa, io, self.ifName(), cfg);
    return self;
}

fn configureInterface(gpa: std.mem.Allocator, io: Io, if_name: []const u8, cfg: tun.TunConfig) !void {
    var name_arg_buf: [96]u8 = undefined;
    var ip_buf: [32]u8 = undefined;
    var mask_buf: [32]u8 = undefined;
    var mtu_arg_buf: [32]u8 = undefined;

    const name_arg = std.fmt.bufPrint(&name_arg_buf, "name={s}", .{if_name}) catch unreachable;
    const ip_str = protocol.Cidr4.formatIp(cfg.cidr.ip, &ip_buf);
    const mask_str = protocol.Cidr4.formatIp(cfg.cidr.netmask(), &mask_buf);
    const mtu_arg = std.fmt.bufPrint(&mtu_arg_buf, "mtu={d}", .{cfg.mtu}) catch unreachable;

    try tun.runCmd(gpa, io, &.{
        "netsh", "interface", "ip", "set", "address", name_arg, "static", ip_str, mask_str,
    });
    try tun.runCmd(gpa, io, &.{
        "netsh", "interface", "ipv4", "set", "subinterface", if_name, mtu_arg, "store=active",
    });
}

pub fn ifName(self: *const Self) []const u8 {
    return self.name_buf[0..self.name_len];
}

pub fn readPacket(self: *Self, buf: []u8) !?usize {
    var pkt_size: u32 = 0;
    if (self.fn_receive(self.session, &pkt_size)) |pkt_ptr| {
        defer self.fn_release(self.session, pkt_ptr);
        const copy_len = @min(buf.len, @as(usize, pkt_size));
        @memcpy(buf[0..copy_len], pkt_ptr[0..copy_len]);
        return copy_len;
    }

    const err = GetLastError();
    if (err != ERROR_NO_MORE_ITEMS) return error.WintunReceiveFailed;

    const wait_res = WaitForSingleObject(self.read_event, 200);
    if (wait_res != WAIT_OBJECT_0) return null;

    if (self.fn_receive(self.session, &pkt_size)) |pkt_ptr| {
        defer self.fn_release(self.session, pkt_ptr);
        const copy_len = @min(buf.len, @as(usize, pkt_size));
        @memcpy(buf[0..copy_len], pkt_ptr[0..copy_len]);
        return copy_len;
    }
    return null;
}

pub fn writePacket(self: *Self, packet: []const u8) !void {
    if (packet.len == 0 or packet.len > protocol.max_udp_packet_size) return;
    const dst = self.fn_alloc_send(self.session, @intCast(packet.len)) orelse {
        return; // ring full, drop packet like UDP
    };
    @memcpy(dst[0..packet.len], packet);
    self.fn_send(self.session, dst);
}

pub fn close(self: *Self) void {
    self.fn_end_session(self.session);
    self.fn_close_adapter(self.adapter);
    _ = FreeLibrary(self.dll);
}
