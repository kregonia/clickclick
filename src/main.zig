const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const HostName = Io.net.HostName;
const clickclick = @import("clickclick");

const version_str = "0.1.0";

var g_stop: std.atomic.Value(bool) = .init(false);

fn handlePosixSignal(_: std.posix.SIG) callconv(.c) void {
    g_stop.store(true, .release);
}

fn installSignalHandlers() void {
    if (builtin.os.tag == .windows) return;
    const act = std.posix.Sigaction{
        .handler = .{ .handler = handlePosixSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
}

pub fn main(init: std.process.Init) !void {
    runMain(init) catch |err| {
        std.debug.print("ckck: error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn runMain(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_fw.interface;

    if (args.len < 2 or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help")) {
        try printUsage(stdout);
        try stdout.flush();
        return;
    }

    if (std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "-V")) {
        try stdout.print("ckck {s}\n", .{version_str});
        try stdout.flush();
        return;
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "keygen")) {
        var raw: [32]u8 = undefined;
        io.random(&raw);
        for (raw) |b| {
            try stdout.print("{x:0>2}", .{b});
        }
        try stdout.writeByte('\n');
        try stdout.flush();
        return;
    }

    installSignalHandlers();

    if (std.mem.eql(u8, cmd, "signal")) {
        try cmdSignal(gpa, io, args[2..], stdout);
        return;
    }

    if (std.mem.eql(u8, cmd, "up")) {
        try cmdUp(gpa, io, args[2..], stdout);
        return;
    }

    std.debug.print("Unknown subcommand: {s}\n\n", .{cmd});
    try printUsage(stdout);
    try stdout.flush();
    std.process.exit(1);
}

fn cmdSignal(gpa: std.mem.Allocator, io: Io, args: []const []const u8, stdout: *Io.Writer) !void {
    var listen_str: []const u8 = "0.0.0.0:9876";
    var ttl_sec: u32 = 60;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try stdout.writeAll(
                \\Usage: ckck signal [options]
                \\
                \\Lightweight public UDP signaling server (only used for initial NAT hole punching).
                \\
                \\Options:
                \\  -l, --listen <ip:port>   UDP listen address (default: 0.0.0.0:9876)
                \\      --ttl <seconds>      Room peer expiry TTL in seconds (default: 60)
                \\  -h, --help               Show this help
                \\
            );
            try stdout.flush();
            return;
        } else if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "--listen")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            listen_str = args[i];
        } else if (std.mem.eql(u8, arg, "--ttl")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            ttl_sec = try std.fmt.parseInt(u32, args[i], 10);
        } else {
            return error.UnknownOption;
        }
    }

    const listen_addr = try resolveHostPort(io, listen_str, 9876);
    var server = try clickclick.signal.SignalServer.init(gpa, io, .{
        .listen_addr = listen_addr,
        .peer_ttl_sec = ttl_sec,
    });
    defer server.deinit();

    try server.run(&g_stop);
}

fn cmdUp(gpa: std.mem.Allocator, io: Io, args: []const []const u8, stdout: *Io.Writer) !void {
    var room: []const u8 = "default";
    var secret: ?[]const u8 = null;
    var signal_str: ?[]const u8 = null;
    var direct_str: ?[]const u8 = null;
    var local_ip_str: ?[]const u8 = null;
    var cidr_str: []const u8 = "10.10.0.1/24";
    var tun_name: ?[]const u8 = null;
    var listen_port: u16 = 0;
    var mtu: u16 = clickclick.protocol.default_mtu;
    var keepalive_sec: u32 = 10;
    var no_reconnect: bool = false;
    var no_tun: bool = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try stdout.writeAll(
                \\Usage: ckck up [options]
                \\
                \\Join a P2P virtual LAN. After NAT hole punching succeeds, all traffic
                \\flows directly peer-to-peer with X25519 + ChaCha20-Poly1305 encryption.
                \\
                \\Options:
                \\  -s, --signal <host:port>   Public signaling server UDP address (for bootstrap)
                \\      --direct <host:port>   Direct peer UDP address (skip signaling server)
                \\  -r, --room <name>          Room name shared by both peers (default: default)
                \\  -k, --secret <key>         Pre-shared secret / PSK (required; same on both peers)
                \\      --ip <cidr>            Local virtual LAN IP/prefix (e.g. 10.10.0.1/24)
                \\      --port <port>          Local UDP bind port (default: 0 = ephemeral)
                \\      --local-ip <ip>        Override auto-detected local LAN IP
                \\      --tun-name <name>      TUN interface name (Linux/Windows: ckck0, macOS: utunN)
                \\      --mtu <bytes>          Virtual NIC MTU (default: 1380)
                \\      --keepalive <seconds>  NAT keepalive interval in seconds (default: 10)
                \\      --no-reconnect         Never re-contact signal server even if peer goes silent
                \\      --no-tun               Test P2P hole punching + encryption without creating TUN
                \\  -h, --help                 Show this help
                \\
            );
            try stdout.flush();
            return;
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--signal")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            signal_str = args[i];
        } else if (std.mem.eql(u8, arg, "--direct")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            direct_str = args[i];
        } else if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--room")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            room = args[i];
        } else if (std.mem.eql(u8, arg, "-k") or std.mem.eql(u8, arg, "--secret")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            secret = args[i];
        } else if (std.mem.eql(u8, arg, "--ip")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            cidr_str = args[i];
        } else if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            listen_port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--local-ip")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            local_ip_str = args[i];
        } else if (std.mem.eql(u8, arg, "--tun-name")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            tun_name = args[i];
        } else if (std.mem.eql(u8, arg, "--mtu")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            mtu = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--keepalive")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            keepalive_sec = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--no-reconnect")) {
            no_reconnect = true;
        } else if (std.mem.eql(u8, arg, "--no-tun")) {
            no_tun = true;
        } else {
            return error.UnknownOption;
        }
    }

    const secret_val = secret orelse {
        std.debug.print("Error: --secret <key> is required (use `ckck keygen` to generate one).\n", .{});
        return error.MissingSecret;
    };
    if (signal_str == null and direct_str == null) {
        std.debug.print("Error: specify either --signal <host:port> or --direct <host:port>.\n", .{});
        return error.MissingSignalOrDirectAddr;
    }

    const signal_addr: ?IpAddress = if (signal_str) |s| try resolveHostPort(io, s, 9876) else null;
    const direct_addr: ?IpAddress = if (direct_str) |s| try resolveHostPort(io, s, 51820) else null;
    const local_ep_hint: ?IpAddress = if (local_ip_str) |s| try IpAddress.parse(s, listen_port) else null;
    const cidr = try clickclick.protocol.Cidr4.parse(cidr_str);

    var node = try clickclick.peer.PeerNode.init(gpa, io, .{
        .room = room,
        .secret = secret_val,
        .signal_addr = signal_addr,
        .direct_addr = direct_addr,
        .local_ep_hint = local_ep_hint,
        .listen_port = listen_port,
        .cidr = cidr,
        .mtu = mtu,
        .tun_name = tun_name,
        .keepalive_sec = keepalive_sec,
        .no_reconnect = no_reconnect,
        .no_tun = no_tun,
    });
    defer node.deinit();

    try node.run(&g_stop);
}

fn resolveHostPort(io: Io, input: []const u8, default_port: u16) !IpAddress {
    if (IpAddress.parseLiteral(input)) |ip| {
        var resolved = ip;
        if (resolved.getPort() == 0) resolved.setPort(default_port);
        return resolved;
    } else |_| {}

    var host_part = input;
    var port: u16 = default_port;
    if (std.mem.lastIndexOfScalar(u8, input, ':')) |colon| {
        host_part = input[0..colon];
        port = try std.fmt.parseInt(u16, input[colon + 1 ..], 10);
    }

    const host = try HostName.init(host_part);
    var result_buf: [16]HostName.LookupResult = undefined;
    var queue: Io.Queue(HostName.LookupResult) = .init(&result_buf);
    try host.lookup(io, &queue, .{ .port = port, .family = .ip4 });

    while (queue.getOne(io)) |item| {
        switch (item) {
            .address => |addr| return addr,
            .canonical_name => {},
        }
    } else |_| {}

    return error.HostResolutionFailed;
}

fn printUsage(w: *Io.Writer) !void {
    try w.writeAll(
        \\ckck (clickclick) — Zero-dependency P2P Virtual LAN in Zig
        \\
        \\Usage:
        \\  ckck signal [options]     Run public UDP signaling server (bootstrap only)
        \\  ckck up     [options]     Join P2P virtual LAN over L3 TUN + ChaCha20-Poly1305
        \\  ckck keygen               Generate a random 256-bit hex secret
        \\
        \\Run `ckck <command> --help` for command-specific options.
        \\
    );
}
