# clickclick (`ckck`)

[![官网](https://img.shields.io/badge/官网-clickclick.kregonia.shop-357cc2)](https://clickclick.kregonia.shop)
[![Zig](https://img.shields.io/badge/Zig-0.17.1+-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platforms](https://img.shields.io/badge/Platforms-macOS%20%7C%20Linux%20%7C%20Windows-success)](https://github.com/kregonia/clickclick/releases)

[官方网站](https://clickclick.kregonia.shop) | [English](README.md) | **简体中文**

**clickclick**（命令行二进制名称：**`ckck`**）是一个使用纯 **Zig** 编写的、零外部依赖的跨平台 **P2P 多节点 Mesh 异地虚拟局域网**工具。

只需借助一台轻量公网 UDP 信令节点完成配对打洞，即可让 **3 台以上异地设备** 自动组成全互联虚拟局域网（原生三层 IPv4 路由表 + 局域网广播/组播泛洪，适合和异地好友低延迟联机玩 Minecraft、饥荒、胡闹厨房等）。直连建通后公网信令可直接关闭；若遇双端严格对称型 NAT 导致直连受阻，自动降级为**零知识端到端加密中继（Relay）**兜底，并在后台持续探测升级回 P2P 直连。

---

## 核心特性

- **多节点 Mesh 全互联（3+ 设备虚拟 IP 路由表）**：同一房间最多支持 32 台设备全互联组网；`tun` 读取的 IPv4 单播包按目标虚拟 IP（如 `10.10.0.1` / `10.10.0.2` / `10.10.0.3`）精确路由到对应节点独立加密隧道，子网广播（`10.10.0.255`）与 IPv4 组播（如 Minecraft 局域网发现 `224.0.2.60`）自动泛洪至全部在线好友。
- **双对称 NAT 加密中继兜底 + 后台自动升级直连**：默认优先并发 UDP 打洞直连（直连建通后可关闭公网节点）；若遇双端严格对称型 NAT 超时未通，自动降级为**零知识加密 Relay**（中继节点仅转发 `ChaCha20-Poly1305` 密文，绝不接触密钥），同时后台每 `5s` 持续向候选直连端点发探针，一旦直连打通立即无感升级回 `DIRECT`。
- **零依赖 TOML 配置文件支持**：支持 `ckck init-config` 一键生成带随机 256-bit 密钥的 `ckck.toml`，通过 `ckck up -c ckck.toml` / `ckck signal -c ckck.toml` / `ckck -c ckck.toml` 启动，且命令行参数可覆盖配置文件中的任意字段。
- **跨平台原生三层 TUN 虚拟网卡**：
  - **macOS**：原生调用内核 `utun`（`PF_SYSTEM` / `SYSPROTO_CONTROL`），自动通过 `ifconfig` + `route` 配置虚拟 IP 与网段路由。
  - **Linux**：原生调用 `/dev/net/tun`（`IFF_TUN | IFF_NO_PI`），自动通过 `ip` 配置网卡与 MTU（musl 静态编译零 libc 依赖）。
  - **Windows**：动态加载 `wintun.dll` 环形队列收发包，自动通过 `netsh` 配置静态 IP 与 MTU。
- **端到端强加密与防重放**：
  - 每次会话为每对节点独立生成 **X25519** 密钥对完成 ECDH 协商，并与预共享密钥（PSK）通过 **HKDF-SHA256** 混合派生双向独立会话密钥。
  - 所有数据帧、心跳包与探针包均采用 **ChaCha20-Poly1305 AEAD** 加密认证（20B 协议头携带 8 字节 `sender_tag` + 64 位计数器作为 AAD，支持多节点 O(1) 解复用与 NAT 漫游）。
  - 打洞握手阶段采用 **HMAC-SHA256(PSK, ...)** 双向认证（绑定 `room_hash`、`peer_id`、`pubkey`、`virtual_ip`、`nonce`），免疫公网扫描器干扰或劫持。
  - 内置 **64 包滑动窗口防重放**机制。
- **自动局域网发现 + 最低延迟路径优选**：
  - 自动探测本机物理网卡局域网 IP（自动跳过回环、Docker 网桥、Clash/代理 `198.18.0.0/15` 等虚拟网卡）。
  - 建连后对局域网与公网 NAT 候选路径并发测速，自动无缝切换至最低 RTT 路径，支持 **NAT 端口漂移无感漫游**与对端重启自动快速恢复。

---

## 工作原理

```text
设备 A (10.10.0.1)               公网信令节点 (仅首次引导)               设备 B (10.10.0.2)
       |                                    |                                    |
       |---- 1. REGISTER (room_hash, pk) -->|                                    |
       |                                    |<---- 1. REGISTER (room_hash, pk) --|
       |<--- 2. PEER_INFO (B 公网 + 内网) ---|---- 2. PEER_INFO (A 公网 + 内网) -->|
       |                                    |                                    |
       |========== 3. 双向 UDP 打洞 (PUNCH_INIT / PUNCH_ACK + PSK MAC) ==========|
       |========== 4. X25519 + PSK -> HKDF-SHA256 -> ChaCha20-Poly1305 ==========|
       |                                                                         |
       |                (此时公网信令服务器不再需要，可直接停止运行)                |
       |                                                                         |
       |<========= 5. L3 TUN 加密直连 + 每 10s Keepalive 维持 NAT 映射 ==========>|
```

---

## 安装

### 桌面图形客户端与原生安装器（GPUI，推荐）

内置纯 Rust **GPUI** 原生 GPU 渲染客户端（零 Electron / 零 WebView），支持**动态状态角标系统托盘、关闭窗口后台常驻、开机自启、单实例保护、一键好友邀请码（`ckck://` 自动避开 IP 冲突）、多房间方案切换、环境自检**与 `ckck.toml` 导入导出：

| 系统 | 安装方式 | Release 文件 | 说明 |
| :--- | :--- | :--- | :--- |
| **macOS** (`arm64`) | 拖拽安装 / 安装向导 | `ClickClick-v0.4.0-macos-arm64.dmg` / `.pkg` | 内置 `ClickClick.app` + `ckck` 核心，`.pkg` 自动配置 `/usr/local/bin/ckck` |
| **Windows** (`x64`) | NSIS 图形安装向导 | `ClickClick-Setup-v0.4.0-windows-x64.exe` | **支持自定义安装路径**，内置 `ClickClick.exe` + `ckck.exe` + `wintun.dll` + 桌面快捷方式 + PATH |

### 命令行单文件版本（CLI）

前往 [GitHub Releases](https://github.com/kregonia/clickclick/releases) 下载对应平台的单文件压缩包：

| 系统 | 架构 | Release 文件 |
| :--- | :--- | :--- |
| macOS | Apple Silicon (`arm64`) | `ckck-v0.4.0-macos-arm64.tar.gz` |
| Linux | x86_64 (`amd64`，musl 静态编译) | `ckck-v0.4.0-linux-amd64.tar.gz` |
| Windows | x86_64 (`amd64`) | `ckck-v0.4.0-windows-amd64.zip` |

解压后检查版本：

```bash
ckck --version
```

### 从源码编译

需要 **Zig `0.17.1+`**：

```bash
git clone https://github.com/kregonia/clickclick.git
cd clickclick

# 运行单元测试及端到端测试（信令引导 -> 打洞 -> 关停信令 -> 加密直连存活）
zig build test

# 本机编译
zig build -Doptimize=ReleaseSafe

# 一键交叉编译三端产物
zig build -Dtarget=aarch64-macos       -Doptimize=ReleaseSafe
zig build -Dtarget=x86_64-linux-musl   -Doptimize=ReleaseSafe
zig build -Dtarget=x86_64-windows-gnu  -Doptimize=ReleaseSafe
```

产物位于 `zig-out/bin/ckck`（Windows 为 `ckck.exe`）。

---

## 快速上手

### 0. 使用配置文件（推荐）

一键生成带有随机 256-bit 共享密钥的 `ckck.toml`：

```bash
ckck init-config ckck.toml
```

发给各位好友后，每人只需把 `[network]` 里的 `ip` 分别改成 `10.10.0.1/24`、`10.10.0.2/24`、`10.10.0.3/24`…… 即可直接启动：

```bash
sudo ckck up -c ckck.toml
# 也可省略子命令，按配置文件里的 mode = "up" / "signal" 自动运行：
sudo ckck -c ckck.toml
```

### 1. 生成共享密钥（所有节点一致）

```bash
ckck keygen
```

### 2. 在公网服务器启动信令引导（仅建连阶段使用）

> 请在公网服务器防火墙/安全组放行 **UDP 9876** 端口。

```bash
ckck signal --listen 0.0.0.0:9876
```

### 3. 在两台异地内网设备启动组网

创建 TUN 虚拟网卡需要管理员权限（macOS/Linux 使用 `sudo`，Windows 请用管理员权限终端）。

**设备 A（虚拟 IP `10.10.0.1/24`）：**

```bash
sudo ckck up \
  --signal <公网IP>:9876 \
  --room my-lan \
  --secret <你的密钥> \
  --ip 10.10.0.1/24
```

**设备 B（虚拟 IP `10.10.0.2/24`）：**

```bash
sudo ckck up \
  --signal <公网IP>:9876 \
  --room my-lan \
  --secret <你的密钥> \
  --ip 10.10.0.2/24
```

看到终端输出以下信息即表示直连加密隧道已建立：

```text
[p2p] === DIRECT TUNNEL ESTABLISHED <-> x.x.x.x:xxxxx (X25519 + ChaCha20-Poly1305) ===
[p2p] Signaling server is NO LONGER REQUIRED. Keepalive every 10s keeps NAT open.
```

此时你可以：
1. **直接关停公网服务器上的 `ckck signal`**，验证脱离公网引导后的直连存活；
2. 在设备 A 上直接 `ping 10.10.0.2`、`ssh user@10.10.0.2` 或访问对端任意服务。

### 免 `sudo` 快速测试打洞（`--no-tun`）

只想先测两台机器的 NAT 打洞、加密协商与直连 RTT，无需创建虚拟网卡：

```bash
ckck up --signal <公网IP>:9876 --room test --secret my-secret --no-tun
```

### 已知对端地址时完全跳过信令（`--direct`）

```bash
# 设备 A
sudo ckck up --port 51820 --direct <设备B地址>:51820 --secret <密钥> --ip 10.10.0.1/24

# 设备 B
sudo ckck up --port 51820 --direct <设备A地址>:51820 --secret <密钥> --ip 10.10.0.2/24
```

---

## 命令行参数

### `ckck signal`

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `-c, --config <path>` | — | 从 TOML 配置文件加载参数（命令行参数优先覆盖） |
| `-l, --listen <ip:port>` | `0.0.0.0:9876` | 信令与中继服务监听地址 |
| `--ttl <seconds>` | `60` | 房间节点超时清理时间 |
| `--no-relay` | `false` | 关闭加密中继，仅保留信令打洞引导 |

### `ckck up`

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `-c, --config <path>` | — | 从 TOML 配置文件加载参数（命令行参数优先覆盖） |
| `-s, --signal <host:port>` | — | 公网信令/中继服务器 UDP 地址（支持域名） |
| `--relay <host:port>` | *（复用 signal）* | 显式指定加密中继地址 |
| `--no-relay` | `false` | 禁用双对称 NAT 加密中继兜底 |
| `--relay-fallback-ms <ms>` | `3000` | 直连打洞未通时自动切换加密中继的等待时间（毫秒） |
| `--direct-probe-sec <sec>` | `5` | 中继模式下后台持续探测直连升级的周期（秒） |
| `--force-relay` | `false` | 强制走加密中继路径（用于测试或排障） |
| `--direct <host:port>` | — | 对端直连 UDP 地址（跳过信令） |
| `-r, --room <name>` | `default` | 房间名（哈希后发送，不暴露明文） |
| `-k, --secret <key>` | *（必填）* | 预共享密钥，用于全网节点认证与密钥派生 |
| `--ip <cidr>` | `10.10.0.1/24` | 本机虚拟局域网 IPv4 地址与掩码（每台设备唯一） |
| `--port <port>` | `0`（随机） | 本机 UDP 绑定端口 |
| `--local-ip <ip>` | *（自动探测）* | 手动覆盖自动探测的本机局域网 IP |
| `--tun-name <name>` | `ckck0` / 自动 `utunN` | 虚拟网卡名称 |
| `--mtu <bytes>` | `1380` | 虚拟网卡 MTU |
| `--keepalive <seconds>` | `10` | NAT 保活心跳间隔（秒） |
| `--no-reconnect` | `false` | 直连建立后不再联系信令服务器 |
| `--no-tun` | `false` | 不建虚拟网卡，仅测试 Mesh 打洞、加密与 RTT |

---

## 各平台注意事项

- **macOS**：自动申请空闲 `utunN` 并通过 `/sbin/ifconfig` 与 `/sbin/route` 配置 IP、MTU 和子网路由。
- **Linux**：基于 `/dev/net/tun` 与 `ip` 命令自动配置。若 Linux 端使用 Wi-Fi（尤其是 Intel `iwlwifi`）出现每隔 100ms 的延迟毛刺，建议关闭无线省电（NetworkManager 设置 `wifi.powersave = 2` 及 `options iwlmvm power_scheme=1`）。
- **Windows**：请从 [wintun.net](https://www.wintun.net/) 下载对应架构的 `wintun.dll`（如 `amd64/wintun.dll`），放置在 `ckck.exe` 同目录或 `C:\Windows\System32\` 下，并以**管理员身份**运行终端。

---

## 安全与协议设计

- **零知识信令**：信令服务器仅处理 `SHA256("ckck-room-v1:" || room_name)`、临时公钥与网络端点，无法获知你的共享密钥，更无法解密任何通信内容。
- **会话密钥派生**：
  - `psk = SHA256("ckck-psk-v1:" || secret)`
  - `dh_shared = X25519(local_ephemeral_sk, remote_ephemeral_pk)`
  - `salt = SHA256("ckck-session-salt-v1:" || room_hash || min(pkA, pkB) || max(pkA, pkB))`
  - `prk = HKDF-SHA256-Extract(salt, dh_shared || psk)`
  - 通过 `HKDF-SHA256-Expand` 派生出收发方向完全独立的 256-bit ChaCha20-Poly1305 密钥。
- **数据帧格式（v2）**：`CK` 魔数（2B）+ 版本（1B）+ 类型（1B）+ 发送方标识 `sender_tag`（8B，用于 Mesh 多节点 O(1) 解复用）+ 64 位大端单调递增计数器（8B，与头部共同作为 20B AEAD 关联数据）+ 密文 + 16 字节 Poly1305 认证标签。
- **零知识中继信封**：双对称 NAT 兜底时仅在外层附加 `room_hash` + `src_peer_id` + `dst_peer_id`，内层仍为完整的端到端加密数据帧，中继节点无法解密或篡改任何内容。

---

## 演进路线

- [x] 多节点 Mesh 组网（支持 3+ 设备全互联、虚拟 IP 路由表与局域网广播/组播泛洪）
- [x] 双对称 NAT 加密中继兜底（零知识 Relay），并在后台持续探测升级回直连
- [x] 配置文件支持（`ckck.toml` 与 `ckck init-config`）
- [ ] 后台守护模式（systemd / launchd）
- [ ] 基于 [GPUI Kit](https://gpui-kit.com/zh-CN/) 的跨平台原生桌面 GUI

---

## 许可证

[官方网站](https://clickclick.kregonia.shop) · [MIT](LICENSE)
