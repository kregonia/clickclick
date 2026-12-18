# clickclick (`ckck`)

[![Website](https://img.shields.io/badge/Website-clickclick.kregonia.shop-357cc2)](https://clickclick.kregonia.shop)
[![Zig](https://img.shields.io/badge/Zig-0.17.1+-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platforms](https://img.shields.io/badge/Platforms-macOS%20%7C%20Linux%20%7C%20Windows-success)](https://github.com/kregonia/clickclick/releases)

[Official Website](https://clickclick.kregonia.shop) | **English** | [简体中文](README.zh-CN.md)

**clickclick** (CLI binary: **`ckck`**) is a zero-dependency, cross-platform **P2P Mesh Virtual LAN** written in pure **Zig**.

Connect **3+ remote machines** into a full-mesh encrypted L3 virtual LAN with one-time UDP hole punching (ideal for low-latency LAN gaming like Minecraft, Don't Starve Together, and Overcooked!). Direct tunnels keep running even after the public signaling server shuts down; if both peers sit behind strict Symmetric NAT, `ckck` automatically falls back to a **zero-knowledge end-to-end encrypted Relay** while continuously probing in the background to upgrade back to direct P2P.

---

## Highlights

- **Multi-Node Full Mesh (3+ Peers & L3 Virtual-IP Routing)**: Up to 32 peers per room with automatic virtual IPv4 routing (`10.10.0.1`, `10.10.0.2`, `10.10.0.3`, ...) plus subnet broadcast (`10.10.0.255`) and IPv4 multicast (`224.0.2.60` Minecraft LAN discovery) fan-out.
- **Double-Symmetric NAT Encrypted Relay Fallback + Background Direct Upgrade**: Tries direct UDP hole punching first; if blocked by strict double-Symmetric NAT, automatically falls back to zero-knowledge ChaCha20-Poly1305 encrypted relay while probing direct candidates in the background every 5s to upgrade seamlessly back to `DIRECT`.
- **Zero-Dependency TOML Config File**: Run `ckck init-config ckck.toml` to generate a ready-to-share config with a fresh 256-bit secret, then launch via `sudo ckck up -c ckck.toml` or `sudo ckck -c ckck.toml` (CLI flags override config values).
- **Native Layer-3 TUN Across Desktop OSes**:
  - **macOS**: Native `utun` (`PF_SYSTEM` / `SYSPROTO_CONTROL`) with automatic `ifconfig` + subnet routing.
  - **Linux**: Native `/dev/net/tun` (`IFF_TUN | IFF_NO_PI`) with automatic `ip addr` / `ip link` setup (zero libc dependency when built with musl).
  - **Windows**: Dynamic `wintun.dll` ring session with automatic `netsh` IP & MTU configuration.
- **Modern End-to-End Cryptography**:
  - Ephemeral **X25519 ECDH** per peer pair mixed with your Pre-Shared Key (PSK) via **HKDF-SHA256** into independent directional keys.
  - **ChaCha20-Poly1305 AEAD** with 8-byte `sender_tag` for O(1) multi-peer demuxing across NAT roaming and relay, plus **64-packet sliding-window anti-replay**.
  - Handshake authenticated with **HMAC-SHA256(PSK, ...)** binding `room_hash`, `peer_id`, `pubkey`, `virtual_ip`, and `nonce`.
- **Auto LAN Discovery & Lowest-RTT Path Selection**: Ignores Docker bridges & proxy TUNs (`198.18.0.0/15`), races LAN vs WAN paths, and seamlessly switches to the lowest-latency route.

---

## How It Works

```text
Peer A (10.10.0.1)               Public Signal Node (Bootstrap Only)          Peer B (10.10.0.2)
       |                                          |                                          |
       |---- 1. REGISTER (room_hash, pubkey) ---->|                                          |
       |                                          |<---- 1. REGISTER (room_hash, pubkey) ----|
       |<--- 2. PEER_INFO (B public + local EP) --|---- 2. PEER_INFO (A public + local EP) ->|
       |                                          |                                          |
       |========== 3. Bidirectional UDP Hole Punch (PUNCH_INIT / PUNCH_ACK + PSK MAC) =======|
       |========== 4. X25519 + PSK -> HKDF-SHA256 -> ChaCha20-Poly1305 Tunnel ===============|
       |                                                                                     |
       |              (Public signaling server is no longer needed and can stop)             |
       |                                                                                     |
       |<========= 5. Direct Encrypted L3 TUN Traffic + 10s NAT Keepalive ==================>|
```

---

## Installation

### Native Desktop GUI & Installers (GPUI, Recommended)

Lightweight native **GPUI** desktop client (no Electron, no WebView) with **dynamic status-badged system tray, background running, launch at login, single-instance protection, one-click `ckck://` room invite codes (auto next-IP assignment), multi-room profiles, network diagnostics**, and `ckck.toml` import/export:

| Platform | Installer | Asset | Notes |
| :--- | :--- | :--- | :--- |
| **macOS** (`arm64`) | Drag-and-drop DMG / PKG Wizard | `ClickClick-v0.4.0-macos-arm64.dmg` / `.pkg` | Bundles `ClickClick.app` + `ckck`; `.pkg` symlinks `/usr/local/bin/ckck` |
| **Windows** (`x64`) | NSIS Setup Wizard | `ClickClick-Setup-v0.4.0-windows-x64.exe` | **Customizable install directory**, bundles `ClickClick.exe` + `ckck.exe` + `wintun.dll` + optional PATH |

### Standalone CLI Archives

Download the archive for your platform from the [GitHub Releases](https://github.com/kregonia/clickclick/releases) page:

| Platform | Architecture | Asset |
| :--- | :--- | :--- |
| macOS | Apple Silicon (`arm64`) | `ckck-v0.4.0-macos-arm64.tar.gz` |
| Linux | x86_64 (`amd64`, static musl) | `ckck-v0.4.0-linux-amd64.tar.gz` |
| Windows | x86_64 (`amd64`) | `ckck-v0.4.0-windows-amd64.zip` |

Verify installation:

```bash
ckck --version
```

### Build from Source

Requires **Zig `0.17.1+`**:

```bash
git clone https://github.com/kregonia/clickclick.git
cd clickclick

# Run unit & end-to-end tests (signal -> punch -> kill signal -> direct P2P)
zig build test

# Build for current machine
zig build -Doptimize=ReleaseSafe

# Cross-compile for all 3 platforms from any OS
zig build -Dtarget=aarch64-macos       -Doptimize=ReleaseSafe
zig build -Dtarget=x86_64-linux-musl   -Doptimize=ReleaseSafe
zig build -Dtarget=x86_64-windows-gnu  -Doptimize=ReleaseSafe
```

Output binary is at `zig-out/bin/ckck` (`ckck.exe` on Windows).

---

## Quick Start

### 1. Generate a Shared Secret (PSK)

```bash
ckck keygen
```

### 2. Start the Public Signaling Server (Bootstrap Only)

Open **UDP 9876** on your public server firewall/security group and run:

```bash
ckck signal --listen 0.0.0.0:9876
```

### 3. Connect Two Peers Behind NAT

Creating a TUN virtual interface requires administrator/root privileges (`sudo` on macOS/Linux, Administrator terminal on Windows).

**Peer A (`10.10.0.1/24`):**

```bash
sudo ckck up \
  --signal <PUBLIC_IP>:9876 \
  --room my-lan \
  --secret <YOUR_SECRET> \
  --ip 10.10.0.1/24
```

**Peer B (`10.10.0.2/24`):**

```bash
sudo ckck up \
  --signal <PUBLIC_IP>:9876 \
  --room my-lan \
  --secret <YOUR_SECRET> \
  --ip 10.10.0.2/24
```

Once both terminals print:

```text
[p2p] === DIRECT TUNNEL ESTABLISHED <-> x.x.x.x:xxxxx (X25519 + ChaCha20-Poly1305) ===
[p2p] Signaling server is NO LONGER REQUIRED. Keepalive every 10s keeps NAT open.
```

You can now:
1. **Stop `ckck signal` on the public server** — the P2P tunnel continues working directly!
2. Run `ping 10.10.0.2`, `ssh user@10.10.0.2`, or access any TCP/UDP service on the virtual LAN.

### Test Hole Punching Without `sudo` (`--no-tun`)

Verify NAT traversal, encryption, and RTT without creating a TUN interface:

```bash
ckck up --signal <PUBLIC_IP>:9876 --room test --secret my-secret --no-tun
```

### Direct Mode Without Any Signaling Server (`--direct`)

If both peers already know each other's reachable `IP:Port`:

```bash
# Peer A
sudo ckck up --port 51820 --direct <PEER_B_IP>:51820 --secret <SECRET> --ip 10.10.0.1/24

# Peer B
sudo ckck up --port 51820 --direct <PEER_A_IP>:51820 --secret <SECRET> --ip 10.10.0.2/24
```

---

## CLI Reference

### `ckck signal`

| Flag | Default | Description |
| :--- | :--- | :--- |
| `-c, --config <path>` | — | Load options from TOML config file (CLI overrides config) |
| `-l, --listen <ip:port>` | `0.0.0.0:9876` | UDP listen address |
| `--ttl <seconds>` | `60` | Room registration expiry TTL |
| `--no-relay` | `false` | Disable zero-knowledge encrypted relay fallback |

### `ckck up`

| Flag | Default | Description |
| :--- | :--- | :--- |
| `-c, --config <path>` | — | Load options from TOML config file (CLI overrides config) |
| `-s, --signal <host:port>` | — | Public UDP signaling/relay server address (supports DNS) |
| `--relay <host:port>` | *(reuses signal)* | Explicit encrypted relay UDP address |
| `--no-relay` | `false` | Disable encrypted relay fallback (direct P2P only) |
| `--relay-fallback-ms <ms>` | `3000` | Wait ms before falling back to encrypted relay |
| `--direct-probe-sec <sec>` | `5` | Background direct-upgrade probe interval while relaying |
| `--force-relay` | `false` | Force encrypted relay path (for testing/troubleshooting) |
| `--direct <host:port>` | — | Direct peer UDP address (skips signaling) |
| `-r, --room <name>` | `default` | Room name shared by mesh peers (hashed before sending) |
| `-k, --secret <key>` | *(required)* | Pre-shared secret for mutual auth & key mixing |
| `--ip <cidr>` | `10.10.0.1/24` | Local virtual LAN IPv4 address and prefix (unique per peer) |
| `--port <port>` | `0` (ephemeral) | Local UDP bind port |
| `--local-ip <ip>` | *(auto-detected)* | Override auto-detected local LAN IP |
| `--tun-name <name>` | `ckck0` / auto `utunN` | Virtual interface name |
| `--mtu <bytes>` | `1380` | TUN interface MTU |
| `--keepalive <seconds>` | `10` | NAT keepalive interval |
| `--no-reconnect` | `false` | Never re-contact signal server after direct link is up |
| `--no-tun` | `false` | Dry-run mesh hole punching + encrypted RTT probe mode |

---

## Platform Notes

- **macOS**: Automatically allocates the next available `utunN` device and configures address, MTU, and subnet route via `/sbin/ifconfig` and `/sbin/route`.
- **Linux**: Uses `/dev/net/tun` and `ip` (iproute2). If running over Wi-Fi (e.g., Intel `iwlwifi`) and seeing periodic 50–150ms latency spikes, disable Wi-Fi power saving (`wifi.powersave = 2` in NetworkManager / `options iwlmvm power_scheme=1`).
- **Windows**: Download [`wintun.dll`](https://www.wintun.net/) matching your architecture (`amd64/wintun.dll`), place it next to `ckck.exe` (or in `C:\Windows\System32\`), and run in an **Administrator** terminal.

---

## Security & Protocol Design

- **Zero-Knowledge Signaling**: The signaling server only sees `SHA256("ckck-room-v1:" || room_name)`, peer public keys, and observed endpoints. It never sees your PSK or plaintext traffic.
- **Session Key Derivation**:
  - `psk = SHA256("ckck-psk-v1:" || secret)`
  - `dh_shared = X25519(local_ephemeral_sk, remote_ephemeral_pk)`
  - `salt = SHA256("ckck-session-salt-v1:" || room_hash || min(pkA, pkB) || max(pkA, pkB))`
  - `prk = HKDF-SHA256-Extract(salt, dh_shared || psk)`
  - Two distinct directional 256-bit keys (`low-to-high`, `high-to-low`) expanded via `HKDF-SHA256-Expand`.
- **Packet Framing (v2)**: `CK` magic (2B) + version (1B) + type (1B) + 8-byte `sender_tag` (for O(1) multi-peer Mesh demuxing) + 64-bit big-endian counter (8B, bound with header as 20B AEAD AAD) + ciphertext + 16-byte Poly1305 tag.
- **Zero-Knowledge Relay Envelope**: Wraps the already end-to-end encrypted packet with `room_hash` + `src_peer_id` + `dst_peer_id`; the relay server never sees keys or plaintext.

---

## Roadmap

- [x] Multi-node Mesh virtual LAN (3+ peers with automatic virtual-IP routing table & LAN broadcast/multicast fan-out)
- [x] Encrypted Relay fallback for double-Symmetric NAT with continuous background upgrade back to direct P2P
- [x] Config file support (`ckck.toml` + `ckck init-config`)
- [ ] Background daemon mode (systemd / launchd)
- [ ] Native desktop GUI powered by [GPUI Kit](https://gpui-kit.com/)

---

## License

[Official Website](https://clickclick.kregonia.shop) · [MIT](LICENSE)
