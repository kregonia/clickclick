const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const HostName = Io.net.HostName;
const clickclick = @import("clickclick");

const version_str = "0.2.0";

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

fn generateHexSecret(io: Io, out: *[64]u8) void {
    var raw: [32]u8 = undefined;
    io.random(&raw);
    const hex = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0F];
    }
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
        var secret_hex: [64]u8 = undefined;
        generateHexSecret(io, &secret_hex);
        try stdout.writeAll(&secret_hex);
        try stdout.writeByte('\n');
        try stdout.flush();
        return;
    }

    if (std.mem.eql(u8, cmd, "init-config")) {
        try cmdInitConfig(arena, io, args[2..], stdout);
        return;
    }

    installSignalHandlers();

    // Allow `ckck -c ckck.toml` (or `--config ckck.toml`) to dispatch using `mode` in config.
    if (std.mem.eql(u8, cmd, "-c") or std.mem.eql(u8, cmd, "--config")) {
        if (args.len < 3) return error.MissingArgumentValue;
        const loaded = try clickclick.config.loadFile(arena, io, args[2]);
        const mode = loaded.parsed.mode orelse .up;
        switch (mode) {
            .signal => try cmdSignal(gpa, arena, io, args[1..], stdout),
            .up => try cmdUp(gpa, arena, io, args[1..], stdout),
        }
        return;
    }

    if (std.mem.eql(u8, cmd, "signal")) {
        try cmdSignal(gpa, arena, io, args[2..], stdout);
        return;
    }

    if (std.mem.eql(u8, cmd, "up")) {
        try cmdUp(gpa, arena, io, args[2..], stdout);
        return;
    }

    std.debug.print("Unknown subcommand: {s}\n\n", .{cmd});
    try printUsage(stdout);
    try stdout.flush();
    std.process.exit(1);
}

fn cmdInitConfig(arena: std.mem.Allocator, io: Io, args: []const []const u8, stdout: *Io.Writer) !void {
    var out_path: []const u8 = "ckck.toml";
    if (args.len > 0) {
        if (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help")) {
            try stdout.writeAll(
                \\Usage: ckck init-config [path]
                \\
                \\Generate a sample ckck.toml configuration file with a random 256-bit secret.
                \\Defaults to ./ckck.toml.
                \\
            );
            try stdout.flush();
            return;
        }
        out_path = args[0];
    }

    var secret_hex: [64]u8 = undefined;
    generateHexSecret(io, &secret_hex);
    const content = try clickclick.config.renderSampleConfig(arena, &secret_hex);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = content });
    try stdout.print("Wrote sample configuration to {s}\n", .{out_path});
    try stdout.flush();
}

fn findConfigPathArg(args: []const []const u8) !?[]const u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-c") or std.mem.eql(u8, args[i], "--config")) {
            if (i + 1 >= args.len) return error.MissingArgumentValue;
            return args[i + 1];
        }
    }
    return null;
}

fn cmdSignal(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    args: []const []const u8,
    stdout: *Io.Writer,
) !void {
    var listen_str: []const u8 = "0.0.0.0:9876";
    var ttl_sec: u32 = 60;
    var enable_relay: bool = true;

    // First load config file if -c / --config is provided (CLI flags override config values).
    if (try findConfigPathArg(args)) |cfg_path| {
        const loaded = try clickclick.config.loadFile(arena, io, cfg_path);
        if (loaded.parsed.signal_listen) |v| listen_str = v;
        if (loaded.parsed.signal_ttl) |v| ttl_sec = v;
        if (loaded.parsed.signal_no_relay) |v| enable_relay = !v;
    }

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try stdout.writeAll(
                \\Usage: ckck signal [options]
                \\
                \\Lightweight public UDP mesh signaling + optional zero-knowledge encrypted relay.
                \\
                \\Options:
                \\  -c, --config <path>      Load options from TOML config file (CLI flags override)
                \\  -l, --listen <ip:port>   UDP listen address (default: 0.0.0.0:9876)
                \\      --ttl <seconds>      Room peer expiry TTL in seconds (default: 60)
                \\      --no-relay           Disable encrypted relay fallback (signaling only)
                \\  -h, --help               Show this help
                \\
            );
            try stdout.flush();
            return;
        } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
            i += 1;
        } else if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "--listen")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            listen_str = args[i];
        } else if (std.mem.eql(u8, arg, "--ttl")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            ttl_sec = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--no-relay")) {
            enable_relay = false;
        } else {
            return error.UnknownOption;
        }
    }

    const listen_addr = try resolveHostPort(io, listen_str, 9876);
    var server = try clickclick.signal.SignalServer.init(gpa, io, .{
        .listen_addr = listen_addr,
        .peer_ttl_sec = ttl_sec,
        .enable_relay = enable_relay,
    });
    defer server.deinit();

    try server.run(&g_stop);
}

fn cmdUp(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    args: []const []const u8,
    stdout: *Io.Writer,
) !void {
    var room: []const u8 = "default";
    var secret: ?[]const u8 = null;
    var signal_str: ?[]const u8 = null;
    var relay_str: ?[]const u8 = null;
    var direct_str: ?[]const u8 = null;
    var local_ip_str: ?[]const u8 = null;
    var cidr_str: []const u8 = "10.10.0.1/24";
    var tun_name: ?[]const u8 = null;
    var listen_port: u16 = 0;
    var mtu: u16 = clickclick.protocol.default_mtu;
    var keepalive_sec: u32 = 10;
    var reconnect_after_sec: u32 = 20;
    var relay_fallback_ms: u32 = 3000;
    var direct_probe_sec: u32 = 5;
    var enable_relay: bool = true;
    var force_relay: bool = false;
    var no_reconnect: bool = false;
    var no_tun: bool = false;

    // Load config file defaults first (CLI flags take precedence).
    if (try findConfigPathArg(args)) |cfg_path| {
        const loaded = try clickclick.config.loadFile(arena, io, cfg_path);
        const c = loaded.parsed;
        if (c.room) |v| room = v;
        if (c.secret) |v| secret = v;
        if (c.signal) |v| signal_str = v;
        if (c.relay) |v| relay_str = v;
        if (c.direct) |v| direct_str = v;
        if (c.local_ip) |v| local_ip_str = v;
        if (c.ip) |v| cidr_str = v;
        if (c.tun_name) |v| tun_name = v;
        if (c.port) |v| listen_port = v;
        if (c.mtu) |v| mtu = v;
        if (c.keepalive) |v| keepalive_sec = v;
        if (c.reconnect_after) |v| reconnect_after_sec = v;
        if (c.relay_fallback_ms) |v| relay_fallback_ms = v;
        if (c.direct_probe_sec) |v| direct_probe_sec = v;
        if (c.no_relay) |v| enable_relay = !v;
        if (c.force_relay) |v| force_relay = v;
        if (c.no_reconnect) |v| no_reconnect = v;
        if (c.no_tun) |v| no_tun = v;
    }

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try stdout.writeAll(
                \\Usage: ckck up [options]
                \\
                \\Join a multi-peer P2P Mesh virtual LAN over L3 TUN + ChaCha20-Poly1305.
                \\Supports 3+ full-mesh peers, encrypted relay fallback for double-symmetric NAT,
                \\continuous background direct-upgrade probing, and TOML config files.
                \\
                \\Options:
                \\  -c, --config <path>         Load options from TOML config file (CLI flags override)
                \\  -s, --signal <host:port>    Public signaling/relay server UDP address
                \\      --relay <host:port>     Explicit encrypted relay UDP address (defaults to --signal)
                \\      --no-relay              Disable encrypted relay fallback (direct P2P only)
                \\      --relay-fallback-ms <n> Wait ms before falling back to relay (default: 3000)
                \\      --direct-probe-sec <n>  Background direct-upgrade probe interval (default: 5)
                \\      --force-relay           Force relay path (skip direct hole punching)
                \\      --direct <host:port>    Direct peer UDP address (skip signaling server)
                \\  -r, --room <name>           Room name shared by mesh peers (default: default)
                \\  -k, --secret <key>          Pre-shared secret / PSK (required; same on all peers)
                \\      --ip <cidr>             Local virtual LAN IP/prefix (e.g. 10.10.0.1/24)
                \\      --port <port>           Local UDP bind port (default: 0 = ephemeral)
                \\      --local-ip <ip>         Override auto-detected local LAN IP
                \\      --tun-name <name>       TUN interface name (Linux/Windows: ckck0, macOS: utunN)
                \\      --mtu <bytes>           Virtual NIC MTU (default: 1380)
                \\      --keepalive <seconds>   NAT keepalive interval in seconds (default: 10)
                \\      --no-reconnect          Never re-contact signal server after direct link is up
                \\      --no-tun                Test mesh hole punching + encryption without creating TUN
                \\  -h, --help                  Show this help
                \\
            );
            try stdout.flush();
            return;
        } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
            i += 1;
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--signal")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            signal_str = args[i];
        } else if (std.mem.eql(u8, arg, "--relay")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            relay_str = args[i];
        } else if (std.mem.eql(u8, arg, "--no-relay")) {
            enable_relay = false;
        } else if (std.mem.eql(u8, arg, "--force-relay")) {
            force_relay = true;
        } else if (std.mem.eql(u8, arg, "--relay-fallback-ms")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            relay_fallback_ms = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--direct-probe-sec")) {
            i += 1;
            if (i >= args.len) return error.MissingArgumentValue;
            direct_probe_sec = try std.fmt.parseInt(u32, args[i], 10);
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
        std.debug.print("Error: --secret <key> is required (use `ckck keygen` or `ckck init-config`).\n", .{});
        return error.MissingSecret;
    };
    if (signal_str == null and direct_str == null) {
        std.debug.print("Error: specify either --signal <host:port> or --direct <host:port> (or pass -c ckck.toml).\n", .{});
        return error.MissingSignalOrDirectAddr;
    }

    const signal_addr: ?IpAddress = if (signal_str) |s| try resolveHostPort(io, s, 9876) else null;
    const relay_addr: ?IpAddress = if (relay_str) |s| try resolveHostPort(io, s, 9876) else null;
    const direct_addr: ?IpAddress = if (direct_str) |s| try resolveHostPort(io, s, 51820) else null;
    const local_ep_hint: ?IpAddress = if (local_ip_str) |s| try IpAddress.parse(s, listen_port) else null;
    const cidr = try clickclick.protocol.Cidr4.parse(cidr_str);

    var node = try clickclick.peer.PeerNode.init(gpa, io, .{
        .room = room,
        .secret = secret_val,
        .signal_addr = signal_addr,
        .relay_addr = relay_addr,
        .direct_addr = direct_addr,
        .local_ep_hint = local_ep_hint,
        .listen_port = listen_port,
        .cidr = cidr,
        .mtu = mtu,
        .tun_name = tun_name,
        .keepalive_sec = keepalive_sec,
        .reconnect_after_sec = reconnect_after_sec,
        .relay_fallback_ms = relay_fallback_ms,
        .direct_probe_sec = direct_probe_sec,
        .enable_relay = enable_relay,
        .force_relay = force_relay,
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
        \\ckck (clickclick) — Zero-dependency P2P Mesh Virtual LAN in Zig
        \\
        \\Usage:
        \\  ckck signal [options]       Run public UDP mesh signaling + encrypted relay
        \\  ckck up     [options]       Join P2P Mesh virtual LAN (3+ peers, auto relay fallback)
        \\  ckck -c <config.toml>       Run using mode/options from a TOML config file
        \\  ckck init-config [path]     Generate a sample ckck.toml with a random secret
        \\  ckck keygen                 Generate a random 256-bit hex secret
        \\
        \\Run `ckck <command> --help` for command-specific options.
        \\
    );
}
