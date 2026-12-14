# clickclick (`ckck`)

[![Zig](https://img.shields.io/badge/Zig-0.17.1+-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platforms](https://img.shields.io/badge/Platforms-macOS%20%7C%20Linux%20%7C%20Windows-success)](https://github.com/kregonia/clickclick/releases)

**English** | [简体中文](README.zh-CN.md)

**clickclick** (CLI binary: **`ckck`**) is a zero-dependency, cross-platform **P2P Virtual LAN** written in pure **Zig**.

It uses a lightweight public UDP signaling node **only once** to help two peers behind NAT discover each other and punch a UDP hole. Once the encrypted tunnel is established, **all traffic flows directly peer-to-peer** — you can even shut down the public signaling server and the virtual LAN stays alive indefinitely via NAT keepalives.

---

## Highlights

- **One-Time Bootstrap, Signal-Free Direct P2P**: Public server only exchanges observed `IP:Port` + ephemeral public keys during initial pairing and never relays your data.
- **Native Layer-3 TUN Across Desktop OSes**:
  - **macOS**: Native `utun` (`PF_SYSTEM` / `SYSPROTO_CONTROL`) with automatic `ifconfig` + subnet routing.
  - **Linux**: Native `/dev/net/tun` (`IFF_TUN | IFF_NO_PI`) with automatic `ip addr` / `ip link` setup (zero libc dependency when built with musl).
  - **Windows**: Dynamic `wintun.dll` ring session with automatic `netsh` IP & MTU configuration.
- **Modern End-to-End Cryptography**:
  - Ephemeral **X25519 ECDH** per session mixed with your Pre-Shared Key (PSK) via **HKDF-SHA256** into independent directional keys.
  - **ChaCha20-Poly1305 AEAD** packet encryption and authentication.
  - Handshake authenticated with **HMAC-SHA256(PSK, ...)** to reject random internet scanners.
  - **64-packet sliding-window anti-replay** filter.
- **Auto LAN Discovery & Lowest-RTT Path Selection**:
  - Automatically detects each peer's physical LAN IP (ignoring loopback, Docker bridges, and proxy TUNs such as `198.18.0.0/15`).
  - Probes both LAN and public NAT paths with encrypted RTT pings and seamlessly upgrades to the lowest-latency path.
  - Supports **NAT port roaming** and fast automatic recovery if a peer restarts.
- **Single Static Binary**: ~600 KB on macOS arm64, zero runtime dependencies.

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

### Download Prebuilt Binaries

Download the archive for your platform from the [GitHub Releases](https://github.com/kregonia/clickclick/releases) page:

| Platform | Architecture | Asset |
| :--- | :--- | :--- |
| macOS | Apple Silicon (`arm64`) | `ckck-v0.1.0-macos-arm64.tar.gz` |
| Linux | x86_64 (`amd64`, static musl) | `ckck-v0.1.0-linux-amd64.tar.gz` |
| Windows | x86_64 (`amd64`) | `ckck-v0.1.0-windows-amd64.zip` |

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
| `-l, --listen <ip:port>` | `0.0.0.0:9876` | UDP listen address |
| `--ttl <seconds>` | `60` | Room registration expiry TTL |

### `ckck up`

| Flag | Default | Description |
| :--- | :--- | :--- |
| `-s, --signal <host:port>` | — | Public UDP signaling server address (supports DNS) |
| `--direct <host:port>` | — | Direct peer UDP address (skips signaling) |
| `-r, --room <name>` | `default` | Room name shared by both peers (hashed before sending) |
| `-k, --secret <key>` | *(required)* | Pre-shared secret for mutual auth & key mixing |
| `--ip <cidr>` | `10.10.0.1/24` | Local virtual LAN IPv4 address and prefix |
| `--port <port>` | `0` (ephemeral) | Local UDP bind port |
| `--local-ip <ip>` | *(auto-detected)* | Override auto-detected local LAN IP |
| `--tun-name <name>` | `ckck0` / auto `utunN` | Virtual interface name |
| `--mtu <bytes>` | `1380` | TUN interface MTU |
| `--keepalive <seconds>` | `10` | NAT keepalive interval |
| `--no-reconnect` | `false` | Never re-contact signal server even if peer goes silent |
| `--no-tun` | `false` | Dry-run P2P hole punching + encrypted RTT probe mode |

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
- **Packet Framing**: `CK` magic (2B) + version (1B) + type (1B) + 64-bit big-endian counter (8B, also used as AEAD associated data and 96-bit ChaCha20 nonce) + ciphertext + 16-byte Poly1305 tag.

---

## Limitations & Roadmap

- **Symmetric NAT**: If *both* peers are behind strict Symmetric NATs (e.g., some carrier 4G/5G or enterprise firewalls), pure UDP hole punching may fail.
- **Planned next**:
  - [ ] Multi-node Mesh virtual LAN (3+ peers with automatic virtual-IP routing table)
  - [ ] Encrypted Relay fallback for double-Symmetric NAT with background upgrade to direct P2P
  - [ ] Config file support & daemon mode
  - [ ] Native desktop GUI powered by [GPUI Kit](https://gpui-kit.com/)

---

## License

[MIT](LICENSE)
