# clickclick (`ckck`)

[![Zig](https://img.shields.io/badge/Zig-0.17.1+-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platforms](https://img.shields.io/badge/Platforms-macOS%20%7C%20Linux%20%7C%20Windows-success)](https://github.com/kregonia/clickclick/releases)

[English](README.md) | **简体中文**

**clickclick**（命令行二进制名称：**`ckck`**）是一个使用纯 **Zig** 编写的、零外部依赖的跨平台 **P2P 异地虚拟局域网**工具。

两台位于不同 NAT 后的设备仅在初次连接时借助一台极轻量的公网 UDP 信令节点交换地址并完成 UDP 打洞；**打洞建连后所有流量完全点对点加密直连，公网信令服务器可以直接关闭**，仅靠定时心跳包即可长期维持异地局域网连通。

---

## 核心特性

- **一次公网引导，后续彻底直连**：公网信令节点仅用于配对与交换公网映射地址，绝不转发业务流量，也不接触共享密钥；建连后关闭公网信令服务器依然正常通信。
- **跨平台原生三层 TUN 虚拟网卡**：
  - **macOS**：原生调用内核 `utun`（`PF_SYSTEM` / `SYSPROTO_CONTROL`），自动通过 `ifconfig` + `route` 配置虚拟 IP 与网段路由。
  - **Linux**：原生调用 `/dev/net/tun`（`IFF_TUN | IFF_NO_PI`），自动通过 `ip` 配置网卡与 MTU（musl 静态编译零 libc 依赖）。
  - **Windows**：动态加载 `wintun.dll` 环形队列收发包，自动通过 `netsh` 配置静态 IP 与 MTU。
- **端到端强加密与防重放**：
  - 每次会话临时生成 **X25519** 密钥对完成 ECDH 协商，并与预共享密钥（PSK）通过 **HKDF-SHA256** 混合派生双向独立会话密钥。
  - 所有数据帧、心跳包与探针包均采用 **ChaCha20-Poly1305 AEAD** 加密认证。
  - 打洞握手阶段采用 **HMAC-SHA256(PSK, ...)** 双向认证，免疫公网扫描器干扰或劫持。
  - 内置 **64 包滑动窗口防重放**机制。
- **自动局域网发现 + 最低延迟路径优选**：
  - 自动探测本机物理网卡局域网 IP（自动跳过回环、Docker 网桥、Clash/代理 `198.18.0.0/15` 等虚拟网卡）。
  - 建连后对局域网与公网 NAT 候选路径并发测速，自动无缝切换至最低 RTT 路径（同局域网自动绕开代理与公网 NAT 发夹弯）。
  - 支持 **NAT 端口漂移无感漫游**与对端重启自动快速恢复。
- **单文件极简部署**：macOS arm64 产物仅 ~600 KB，无任何第三方运行时依赖。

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

### 直接下载预编译 Release

前往 [GitHub Releases](https://github.com/kregonia/clickclick/releases) 下载对应平台的单文件压缩包：

| 系统 | 架构 | Release 文件 |
| :--- | :--- | :--- |
| macOS | Apple Silicon (`arm64`) | `ckck-v0.1.0-macos-arm64.tar.gz` |
| Linux | x86_64 (`amd64`，musl 静态编译) | `ckck-v0.1.0-linux-amd64.tar.gz` |
| Windows | x86_64 (`amd64`) | `ckck-v0.1.0-windows-amd64.zip` |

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

### 1. 生成共享密钥（两端一致）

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
| `-l, --listen <ip:port>` | `0.0.0.0:9876` | 信令服务监听地址 |
| `--ttl <seconds>` | `60` | 房间节点超时清理时间 |

### `ckck up`

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `-s, --signal <host:port>` | — | 公网信令服务器 UDP 地址（支持域名） |
| `--direct <host:port>` | — | 对端直连 UDP 地址（跳过信令） |
| `-r, --room <name>` | `default` | 房间名（哈希后发送，不暴露明文） |
| `-k, --secret <key>` | *（必填）* | 预共享密钥，用于双方认证与密钥派生 |
| `--ip <cidr>` | `10.10.0.1/24` | 本机虚拟局域网 IPv4 地址与掩码 |
| `--port <port>` | `0`（随机） | 本机 UDP 绑定端口 |
| `--local-ip <ip>` | *（自动探测）* | 手动覆盖自动探测的本机局域网 IP |
| `--tun-name <name>` | `ckck0` / 自动 `utunN` | 虚拟网卡名称 |
| `--mtu <bytes>` | `1380` | 虚拟网卡 MTU |
| `--keepalive <seconds>` | `10` | NAT 保活心跳间隔（秒） |
| `--no-reconnect` | `false` | 即使对端失联也不再联系信令服务器 |
| `--no-tun` | `false` | 不建虚拟网卡，仅测试打洞、加密与直连 RTT |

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
- **数据帧格式**：`CK` 魔数（2B）+ 版本（1B）+ 类型（1B）+ 64 位大端单调递增计数器（8B，同时作为 AEAD 关联数据与 96 位 Nonce）+ 密文 + 16 字节 Poly1305 认证标签。

---

## 已知边界与后续规划

- **双端对称型 NAT**：若通信双方*同时*位于严格对称型 NAT（如部分运营商 4G/5G 或企业防火墙）下，纯 UDP 打洞可能失败。
- **后续计划**：
  - [ ] 多节点 Mesh 组网（支持 3+ 设备全互联与虚拟 IP 路由表）
  - [ ] 双对称 NAT 加密中继兜底（Relay），并在后台持续探测升级回直连
  - [ ] 配置文件支持与后台守护模式
  - [ ] 基于 [GPUI Kit](https://gpui-kit.com/zh-CN/) 的跨平台原生桌面 GUI

---

## 许可证

[MIT](LICENSE)
