# network-privacy-kit

多端（macOS / iOS）网络防泄漏与 **Shadowrocket + Tailscale + 原生 IPv6** 双栈共存配置套件，包含系统守护脚本、Shadowrocket 模块与完整操作文档。

## 快速开始（AI 助手引导配置）

支持直接使用 **Codex**、**Claude Code** 或 **Antigravity** 交互式完成环境体检、配置、模块渲染与验收。打开任意一款工具，直接粘贴以下提示词即可（无需提前手动 `git clone`）：

```text
请帮我按 https://github.com/lunaelf/network-privacy-kit 完成本机网络防泄漏配置（如当前不在该仓库目录，请先 clone 到本地并进入目录）。

请按以下节奏执行：
1. 先阅读 README.md，对本机做只读环境体检（macOS、Tailscale 是否为官网 Standalone 版 UID 0、Shadowrocket 状态、当前网卡与 IPv6），并汇报结果。
2. 改动系统前，先向我确认需求（是否用 Tailscale、是否需要生成 iOS 模块、有无需要绕过 TUN 的服务器 IP）；如使用 Tailscale，可自动从 `tailscale status` 提取设备列表帮我填写 `.env` 并运行 `./scripts/render-modules.sh`。
3. 执行任何 `sudo` 命令（如 `install.sh`、配置 `/etc/resolver/ts.net`）前，先说明改动范围并等我确认；若检测到 App Store 版 Tailscale，先暂停并提醒我更换官网版。
4. 配置 Shadowrocket 时，运行 `./scripts/import-shadowrocket.sh` 依次拉起导入订阅分流规则（默认 `lazy_group.conf`；若我已有自用分流配置则加 `--modules-only`）与独立 `.sgmodule` 模块；若需配置 iPhone 则运行 `./scripts/import-shadowrocket.sh --ios` 生成终端二维码，等我在 Shadowrocket 中确认启用并重连。
5. 我确认重连后，自动运行 README.md 中的全部终端验收命令并汇总结果，最后给出浏览器防泄漏检测链接；全程遵循 README 中的避坑说明，不要提交 `.env` 或渲染生成的 `.sgmodule`。
```

---

## 核心设计目标

1. **严格防 DNS 泄漏（纯 DoH 多 IP 冗余）**：默认/海外域名经代理走双节点 Cloudflare DoH（`1.1.1.1#proxy` / `1.0.0.1#proxy`，备用 Google `8.8.8.8#proxy` / `8.8.4.4#proxy`），直连规则与节点解析走国内 4-IP 双厂商加密 DoH（`223.5.5.5` / `1.12.12.12` / `223.6.6.6` / `120.53.53.53`），全量劫持明文 UDP 53（`hijack-dns = *:53`），关闭系统明文 DNS 回退与直连失败静默切代理（`dns-direct-system = false`、`dns-direct-fallback-proxy = false`）。
2. **严格防 WebRTC 与 IPv6 泄漏**：
   - Shadowrocket 保持 `ipv6 = false`，WebRTC STUN/TURN（UDP `3478`/`19302`/`5349`、TCP `5349`、`stun`/`turn` 域名）全部走 `PROXY`；不支持 UDP 的节点直接 `REJECT`，不静默回退 `DIRECT`。
   - macOS 开启 VPN 时，通过 `pf` 锚点 `com.local.ipv6-guard` **仅放行 `root`（UID 0，即 Tailscale 系统扩展）访问公网 IPv6（`2000::/3`）**，拦截所有普通用户进程（浏览器、桌面 App、`mDNSResponder` 等）直连公网 IPv6，从系统层杜绝 IPv6 字面量探测与 IPv6 WebRTC 泄漏。
3. **24/7 系统层 Claude/Anthropic 防直连兜底（`com.local.claude-guard`）与 `/etc/pf.conf` 自愈**：
   - 通过独立常驻 `pf` 锚点 `com.local.claude-guard`（在 `/etc/pf.conf` 中位于 `com.local.ipv6-guard` 之前），仅放行 `lo0` 与 `utun*`（Shadowrocket / Tailscale 隧道）访问 `<claude_blocked>`，**永久阻断**所有物理网卡（`en*` 等）对 Anthropic/Claude IPv4 + IPv6 的直连出站（即时返回 TCP RST / ICMP Unreachable）。
   - 覆盖 Anthropic 官方 `AS399358` 全量静态网段（`160.79.104.0/21`、`153.61.208.0/20`、`38.46.212.0/24`、`38.84.152.0/24`、`209.249.57.0/24`、`2607:6bc0::/32`）以及通过加密 DoH 定期同步的非 AS399358 端点（如 `downloads.claude.ai`、`anthropic.auth0.com`），并过滤私网/FakeIP/Tailscale 地址。
   - **零窗口期、零副作用、系统升级自动自愈**：即使在开机阶段、休眠唤醒、切 Wi-Fi、Shadowrocket `PacketTunnel` 崩溃重启或手动断开 VPN 期间，规则也始终在内核态生效；若 macOS 系统更新重置了 `/etc/pf.conf`，两个守护进程会通过原子锁自动检测并重新挂载双锚点，避免静默失效。
4. **Tailscale 原生双栈 P2P + MagicDNS 无冲突**：
   - macOS 上通过 `ensure-ipv6-route.sh` 在 VPN 降级物理口 IPv6 默认路由为 scoped（`UGcIg`）时动态维护 `2000::/3 -> fe80::...%en*`，使 Tailscale 系统扩展保留原生公网 IPv4 + IPv6 P2P 打洞能力；关闭 VPN 时自动撤回 `2000::/3` 并清空 `pf` 规则，恢复正常双栈。
   - 关闭 Tailscale 全局 DNS 接管（`--accept-dns=false`），仅通过 macOS 原生 `/etc/resolver/ts.net` 将 `*.ts.net` 定向到 `100.100.100.100`，零全局 DNS 干扰。
5. **Shadowrocket `MacPacketTunnel` 僵死自动自愈（`com.local.shadowrocket-watchdog`）**：
   - 用户态 `LaunchAgent` 仅在 Shadowrocket 处于 `Connected` 且物理网卡 `en*` 本身联网正常时工作：
     - **底层接口 / IP 变更主动重建**：当 Wi-Fi 切换、私有无线局域网地址轮换或 DHCP 换 IP 而 `MacPacketTunnel` 仍是旧 PID 时，自动通过 `scutil --nc stop` 触发 OnDemand 在 1~2 秒内无缝重建，根治旧进程 `direct-dns-server` socket 僵死导致的国内站点超时/绕海外 CDN 问题。
     - **同 IP 僵死被动兜底**：休眠唤醒、光猫 PPPoE 重拨或 `libdispatch` 异常导致本地 DNS（`198.18.0.2`）、国内直连双 URL 或海外代理双 URL 连续 2 次（间隔 15s）同时失败时，自动重连并带指数退避（3m → 10m → 30m → 60m），避免远端节点真故障时误杀或循环断网。

---

## 目录结构

```text
.
├── install.sh                                          # 一键安装 macOS 守护进程与 pf 锚点
├── uninstall.sh                                        # 一键卸载并清理路由/pf 锚点
├── .env.example                                        # 个人配置模板（复制为 .env）
├── macos/
│   ├── libexec/                                        # 安装到 /usr/local/libexec/ 的守护脚本
│   │   ├── claude-pf-guard.sh                          # 24/7 Claude/Anthropic 防直连 pf 守护
│   │   ├── ensure-ipv6-route.sh                        # 2000::/3 路由与 IPv6 pf 隔离守护
│   │   └── shadowrocket-watchdog.sh                    # Shadowrocket MacPacketTunnel 自愈守护
│   └── launchd/                                        # LaunchDaemon / LaunchAgent plist 配置
│       ├── com.local.claude-guard.plist
│       ├── com.local.ensure-ipv6-route.plist
│       └── com.local.shadowrocket-watchdog.plist
├── scripts/                                            # 模块渲染与客户端导入工具
│   ├── render-modules.sh                               # 根据 .env 渲染个人 .sgmodule 与 Clash Verge 全局脚本
│   ├── import-shadowrocket.sh                          # Shadowrocket macOS / iOS 一键导入分流配置与模块
│   └── install-clash-verge.sh                          # Clash Verge Rev 全局脚本一键安装工具
├── clash-verge/                                        # Clash Verge Rev 全局扩展脚本
│   └── global-script.js                                # 防泄漏 + MetaCubeX/meta-rules-dat 分流全局脚本（无敏感信息）
└── shadowrocket/                                       # Shadowrocket 防泄漏模块与模板
    ├── DNS-WebRTC-Protection-macOS.sgmodule            # macOS 防泄漏模块（无敏感信息）
    ├── TUN-Bypass-Servers-macOS.sgmodule.template      # macOS 服务器直连绕过 TUN 模块模板
    └── DNS-WebRTC-Protection-iOS.sgmodule.template     # iOS 防泄漏模块模板（含内置 TAILSCALE）
```

| 文件 | 说明 |
| :--- | :--- |
| `install.sh` | 一键安装脚本（配置 `/etc/pf.conf` 双锚点、去 quarantine 属性、注册并启动两个 `LaunchDaemon` 与用户态 `shadowrocket-watchdog` `LaunchAgent`、安装 `claude-guard` / `shadowrocket-watchdog` 命令） |
| `uninstall.sh` | 一键卸载脚本（停止所有守护进程、删除 `2000::/3` 路由并清理 `/etc/pf.conf` 锚点与 watchdog 状态） |
| `.env.example` | 个人配置模板（复制为 `.env` 并填写个人 Tailnet 主机映射与 TUN 绕过服务器 IP，`.env` 已被 `.gitignore` 忽略） |
| `macos/libexec/claude-pf-guard.sh` | 24/7 常驻 `pf` 锚点 `com.local.claude-guard` 管理脚本（阻断非隧道直连 Claude/Anthropic，支持 `status`/`test`/`on`/`off`/`sync`） |
| `macos/libexec/ensure-ipv6-route.sh` | 动态维护 `2000::/3` 路由与 `pf` 锚点 `com.local.ipv6-guard` 的核心脚本（支持 `--dry-run` 与 `/etc/pf.conf` 自愈） |
| `macos/libexec/shadowrocket-watchdog.sh` | Shadowrocket `MacPacketTunnel` 僵死自动自愈脚本（底层 IP 变更重建 + 双 URL 2-strike 健康巡检 + 指数退避，支持 `status`/`check`/`reconnect`/`on`/`off`/`--dry-run`） |
| `macos/launchd/com.local.claude-guard.plist` | `claude-pf-guard.sh` 的 macOS `LaunchDaemon`（开机即启用 `pf`、每 6 小时 DoH 增量刷新） |
| `macos/launchd/com.local.ensure-ipv6-route.plist` | `ensure-ipv6-route.sh` 的 macOS `LaunchDaemon`（`StartInterval=60s` + `WatchPaths` 事件即时触发） |
| `macos/launchd/com.local.shadowrocket-watchdog.plist` | 用户态 `LaunchAgent` 模板（安装到 `~/Library/LaunchAgents/`，`StartInterval=60s` + `WatchPaths`） |
| `scripts/render-modules.sh` | 根据 `.env` 渲染生成本地 Shadowrocket `.sgmodule` 与 `clash-verge/global-script.local.js` 的脚本 |
| `scripts/import-shadowrocket.sh` | Shadowrocket 一键分层导入脚本（依次拉起导入上游订阅分流配置 `lazy_group.conf` 与独立 `.sgmodule` 模块，并自动切换「配置」路由；`--ios` 支持局域网终端二维码扫码导入，支持 `--modules-only` / `--routing-url` / `--remote` / `--no-tailscale`） |
| `scripts/install-clash-verge.sh` | Clash Verge Rev 全自动一键配置脚本（自动注入 `.env` 的 `TUN_BYPASS_IPS`、优雅退出 Clash Verge、备份并写入 `profiles/Script.js`、`config.yaml` 与 `verge.yaml`，再自动重启生效，全程无需手动点 GUI；支持 `--script-only` / `--jsdelivr` / `--no-restart` / `--dry-run`） |
| `clash-verge/global-script.js` | Clash Verge Rev 全局扩展脚本（与 Shadowrocket 同等的防 DNS/WebRTC/IPv6 泄漏 + Tailscale 共存 + Anthropic 防直连策略，分流规则使用 `MetaCubeX/meta-rules-dat` 二进制 `.mrs` 规则集，单节点仅留 1 个 `PROXY` 组、多节点自动增加 `⚡ 自动选择`，保留 `sniffer` / `store-fake-ip` / `tcp-concurrent`） |
| `shadowrocket/DNS-WebRTC-Protection-macOS.sgmodule` | macOS 版 Shadowrocket 防泄漏模块（无敏感信息，可直接导入） |
| `shadowrocket/TUN-Bypass-Servers-macOS.sgmodule.template` | macOS 版 Shadowrocket 服务器直连模块模板（通过 `./scripts/render-modules.sh` 生成 `TUN-Bypass-Servers-macOS.sgmodule`） |
| `shadowrocket/DNS-WebRTC-Protection-iOS.sgmodule.template` | iOS 版 Shadowrocket 防泄漏模块模板（含内置 `TAILSCALE` 出口，通过 `./scripts/render-modules.sh` 注入个人 `[Host]` 映射生成 `DNS-WebRTC-Protection-iOS.sgmodule`） |

---

## 一、路由器与家庭网络拓扑

典型家庭拓扑示例：**光猫（`192.168.1.1`）→ 路由器（如华硕 `192.168.50.1`）→ 内网设备**。

- **光猫路由模式下**：华硕路由器 **IPv6 连接类型需设为 `Passthrough`（穿透模式）**，由光猫直接向局域网设备下发最新 `/64` 前缀（避免二级路由 DHCPv6-PD 前缀过期僵死或回程路由不通）。
- **进阶优化（推荐长期方案）**：将**光猫改为桥接（Bridge）**，由华硕路由器直接 **PPPoE 拨号**（IPv6 选 `Native` + `DHCP-PD` + `Stateless`）。可同时消除双层 NAT（电信公网 IPv4 直接落到华硕 WAN）与 IPv6 二级转发问题，外网连回家里的 Tailscale IPv4 P2P 成功率会更高。

---

## 二、macOS 配置步骤（Mac mini & MacBook Pro 通用）

`ensure-ipv6-route.sh` 会自动按 `scutil --nwi` 系统网卡优先级选择当前活跃的物理网卡（Mac mini 的 `en1` 或 MacBook Pro 的 `en0` / 外接网卡），无需针对机型改代码。

### 1. 前提检查：确认安装的是 Tailscale 官网版（Standalone）

```bash
ps -eo uid,user,comm | grep -i tailscale | grep -v grep
```

- 必须看到 **`root`（UID 0）** 运行 `io.tailscale.ipn.macsys.network-extension`。
- 如果是 Mac App Store 沙盒版（以普通用户 UID 501 运行 `IPNExtension`），`pf` 的 `user = 0` 规则会把 Tailscale 自身 IPv6 一并拦掉，需先更换为官网 Standalone 版。

### 2. 安装 IPv6 路由与 `pf` 隔离守护进程

```bash
sudo bash install.sh
```

### 3. 配置 Tailscale DNS 与 macOS 原生 `*.ts.net` 分流

```bash
# 关闭 Tailscale 接管全局 DNS，避免与 Shadowrocket 冲突
tailscale set --accept-dns=false

# 仅对 *.ts.net 走 Tailscale MagicDNS（零全局 DNS 泄漏）
sudo mkdir -p /etc/resolver
printf 'nameserver 100.100.100.100\n' | sudo tee /etc/resolver/ts.net
```

### 4. 一键导入 Shadowrocket 分流规则与 Module

保持 **「上游订阅分流配置（自动更新） + 独立防泄漏 Module」** 的分层结构：
- 默认分流订阅：`https://johnshall.github.io/Shadowrocket-ADBlock-Rules-Forever/lazy_group.conf`（基于 `SynlenceRule`，含 AI、流媒体、社媒、游戏、苹果/谷歌/微软、国内直连、`GEOIP,CN,DIRECT`、`FINAL,PROXY` 与港/台/日/新/韩/美自动测速组，Shadowrocket 可持续自动更新）。
- 独立模块：`DNS-WebRTC-Protection-macOS.sgmodule`（以及 `.env` 配置了 `TUN_BYPASS_IPS` 时的 `TUN-Bypass-Servers-macOS.sgmodule`）。

1. （可选）如需让特定服务器 IP 绕过 Shadowrocket TUN 直连（用于 SSH/Ansible 等），或为 iPhone 配置静态 Tailnet 映射，先创建 `.env`：
   ```bash
   cp .env.example .env
   # 编辑 .env 填入你的 TUN_BYPASS_IPS 和 IOS_TAILSCALE_HOSTS
   ```
2. 运行一键导入脚本（若存在 `.env` 会自动先执行 `./scripts/render-modules.sh`）：
   ```bash
   # 默认：依次导入订阅分流配置 lazy_group.conf + 独立 .sgmodule 模块
   ./scripts/import-shadowrocket.sh

   # 如果你已经订阅了分流配置，只想导入/更新独立 .sgmodule 模块：
   ./scripts/import-shadowrocket.sh --modules-only

   # 可选：自定义其他分流订阅 URL，或让 DNS-WebRTC-Protection-macOS.sgmodule 从 GitHub Raw 订阅自动更新
   ./scripts/import-shadowrocket.sh --routing-url "https://example.com/custom.conf" --remote
   ```
3. 按终端提示在弹出的 Shadowrocket 窗口依次点击确认：
   - 分流配置下载后，在 **配置** 页点击 `lazy_group.conf` → **「使用配置」**；
   - 确认安装每个 `.sgmodule` 并保证模块开关处于开启状态；
   - 回到终端按回车，脚本会自动将全局路由切为 **「配置」** 并重连 Shadowrocket VPN 使其生效。
   > 若手动修改磁盘上的 `.sgmodule` 文件，必须在 Shadowrocket 界面中将模块**关闭再重新打开**才会重新编译 `rule.db`。

### 4B. 使用 Clash Verge Rev（替代 Shadowrocket，全局扩展脚本）

如果 macOS 上使用 **Clash Verge Rev**（Mihomo 内核）替代 Shadowrocket，可通过全局扩展脚本 `clash-verge/global-script.js` 获得与 Shadowrocket 同等的防泄漏与 Tailscale 共存能力，分流规则基于 **[MetaCubeX/meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat)**（`meta` 分支二进制 `.mrs` 规则集）：

- **防 DNS 泄漏（分流加密 DoH）**：海外/默认域名经 `#PROXY` 走双节点 Cloudflare + Google IP DoH（`1.1.1.1` / `1.0.0.1` / `8.8.8.8` / `8.8.4.4`）；直连、节点解析、Apple CN 与国内域名经 `#DIRECT` 走 4-IP 双厂商加密 DoH（`223.5.5.5` / `1.12.12.12` / `223.6.6.6` / `120.53.53.53`）；`tun.dns-hijack` 全量劫持 `any:53` 与 `tcp://any:53`。
- **防 WebRTC 与 IPv6 泄漏**：`ipv6: false`、`dns.ipv6: false`，STUN/TURN（UDP `3478`/`19302`/`5349`、TCP `5349`、`stun`/`turn` 域名）全部走 `PROXY` 且不加入 `fake-ip-filter`。
- **Tailscale 与 `pf` 守护共存**：`+.ts.net` 加入 `fake-ip-filter` 交由 `/etc/resolver/ts.net` 解析；绝不将 `100.64.0.0/10` 写入 `tun.route-exclude-address`；`claude-pf-guard.sh` 已默认放行 Clash Verge 的 `utun1024`；`ensure-ipv6-route.sh` 已适配 Clash Verge 这种不降级物理口 IPv6 默认路由的 IPv4 Split-TUN，仍会自动启用 `com.local.ipv6-guard` 阻断非 `root` 公网 IPv6 泄漏。
- **Anthropic / Claude 与海外 Apple 强化保护**：`geosite-anthropic`、`geosite-openai`、`geosite-ai`、`geosite-apple-intelligence`、`geosite-apple-tvplus` 以及 Anthropic `AS399358` 静态 IPv4/IPv6 网段全部走 `PROXY`；常规 Apple / iCloud 保持国内加密 DoH 直连。
- **清爽分组 + 关键内核增强**：单节点订阅只保留 1 个 `PROXY` 组（多节点自动补充 `⚡ 自动选择`）；开启 `sniffer`（TLS/HTTP/QUIC 域名嗅探）、`profile.store-fake-ip`（重启不丢 Fake-IP 映射）与 `tcp-concurrent`，其余参数沿用 Clash Verge 默认配置。

一键全自动完成配置（自动渲染 `.env` 中的 `TUN_BYPASS_IPS`，优雅退出 Clash Verge → 备份并写入 `profiles/Script.js`、`config.yaml`（`ipv6: false`、`tun.dns-mode: native`、`tun.dns-hijack`、`tun.route-exclude-address`）和 `verge.yaml`（`enable_tun_mode: true`、`enable_dns_settings: false`）→ 自动重启 Clash Verge 生效，**无需手动改 GUI**）：

```bash
# 默认：全自动同步 Script.js + config.yaml + verge.yaml 并重启 Clash Verge
./scripts/install-clash-verge.sh

# 可选：改用 jsDelivr CDN 镜像拉取规则集，或先用 --dry-run 预览改动
./scripts/install-clash-verge.sh --jsdelivr
./scripts/install-clash-verge.sh --dry-run

# 可选：仅更新 profiles/Script.js（不改 config.yaml / verge.yaml，不重启）
./scripts/install-clash-verge.sh --script-only
```

说明：
- **为什么必须 `tun.dns-mode: native`**：默认的 `Auto` 在 macOS 上通过 `set_dns.sh` 写入 `114/223/1.1.1.1`，`mDNSResponder` 绑定 `en*` 会绕过 TUN 泄漏明文 DNS 并返回真实 IPv6 导致 `broken pipe`；`Native` 会将 `198.18.0.2` 注册为 `order: 1` 全局解析器，彻底杜绝 DNS/IPv6 泄漏。
- **全新 Mac 首次使用**：只需先导入你的节点订阅、并在首次开启 TUN 时授权一次 `clash-verge-service` 后台服务即可；其余配置全部由 `./scripts/install-clash-verge.sh` 自动完成。
- 若此前已安装 `claude-guard` / `ensure-ipv6-route`，运行一次 `sudo bash install.sh` 即可让 `pf` 同时放行 `utun1024` 并在 Clash Verge TUN 活跃时保持 `com.local.ipv6-guard` 开启。

### 5. 终端与浏览器验收

在终端运行：

```bash
# 1. Tailscale 100.64/10 路由应独占 utun*（Flags 为 UCS，不指向 en*）
netstat -rn -f inet | grep '^100\.'

# 2. MagicDNS 秒解析并直连对端 Mac（替换为你的 Tailnet 主机名）
ping -c 1 -W 1000 your-mac.tailxxxxxx.ts.net | head -n 2

# 3. 外部明文 UDP 53 均应被劫持返回 198.18.0.x
dig +time=2 +tries=1 @9.9.9.9 google.com A +short
dig +time=2 +tries=1 @223.5.5.5 google.com A +short

# 4. 非 root 公网 IPv6 应 1ms 内被 pf 拒绝（Connection refused）
curl -6 -g --max-time 2 'https://[2400:3200::1]/' 2>&1 || true

# 5. 检查 2000::/3 路由与 4 条 pf 规则
netstat -rn -f inet6 | grep '^2000::/3'
sudo pfctl -a com.local.ipv6-guard -s rules

# 6. 验证 root（Tailscale）仍具原生 IPv6 能力
sudo tailscale netcheck | head -n 15

# 7. 验证 Claude/Anthropic 防直连兜底（直连物理网卡秒拒，走 Shadowrocket 正常）
claude-guard test
sudo claude-guard status

# 8. 检查 Shadowrocket 自动自愈守护状态与实时探测
shadowrocket-watchdog status
```

> 常用快捷管理命令：
> - Claude 兜底暂停/恢复：`sudo claude-guard off` / `sudo claude-guard on`（日志：`/var/log/claude-pf-guard.log`）
> - Shadowrocket 自愈暂停/恢复/手动重连：`shadowrocket-watchdog off` / `on` / `reconnect`（日志：`~/Library/Logs/shadowrocket-watchdog.log`）

在浏览器访问以下页面确认无泄漏：
- `https://browserleaks.com/dns`：仅显示代理出口侧 Cloudflare DNS，无国内 ISP / 阿里 / 腾讯 DNS。
- `https://browserleaks.com/webrtc`：`Public IP` 仅显示代理出口 IP，无电信 IPv4 与 IPv6（`240e:...`）。
- `https://ipleak.net`：主 IP 为代理出口，IPv6 未泄漏，DNS 与 WebRTC 均无国内地址。

> 浏览器侧建议：关闭浏览器内置自定义国内 DoH；如需进一步隐藏局域网/Host 候选地址，可将 WebRTC 隐私策略设为 `disable_non_proxied_udp`。

### 6. 卸载与恢复（macOS）

```bash
sudo bash uninstall.sh
sudo rm -f /etc/resolver/ts.net
```

---

## 三、iPhone（iOS）配置步骤

iOS 同一时间只能运行一个个人 VPN（无法同时开启官方 Tailscale App 与 Shadowrocket），且不需要 macOS 端的 IPv6 路由 / `pf` 隔离脚本。按需二选一：

### 模式一：日常常驻 Shadowrocket，同时随时访问家里 Mac（推荐）
1. 在 Tailscale 控制台 `Settings → Keys` 生成 Auth Key（可勾选 Reusable，有效期 90 天）。
2. 在 iPhone 打开 **Shadowrocket → 设置 → Tailscale**，填入 Auth Key 并开启。
3. 确保 iPhone 与 Mac 在同一 Wi-Fi 下，在 Mac 端配置 `.env` 中的 `IOS_TAILSCALE_HOSTS`（可选）并运行：
   ```bash
   # 终端依次展示二维码：① 订阅分流规则 lazy_group.conf → ② 局域网导入 DNS-WebRTC-Protection-iOS.sgmodule
   ./scripts/import-shadowrocket.sh --ios

   # 若 iPhone 已有分流配置，只想扫入防泄漏 .sgmodule 模块：
   ./scripts/import-shadowrocket.sh --ios --modules-only
   ```
4. 打开 iPhone **Shadowrocket → 首页左上角扫一扫**，按终端提示依次扫码导入并启用：
   - 第 1 个码下载分流订阅 `lazy_group.conf` 并点 **「使用配置」**，确保「全局路由」为 **「配置」**；
   - 第 2 个码通过局域网临时 HTTP 导入 `DNS-WebRTC-Protection-iOS.sgmodule`（个人 Tailnet 主机映射不经过公网），确认模块开关打开后重连一次。
   - 该模块使用 Shadowrocket 内置 `TAILSCALE` 出口转发 `100.64.0.0/10`、`fd7a:115c:a1e0::/48` 与 `*.ts.net`，并通过 `[Host]` 静态映射你的 Tailnet 设备 IP（0ms 解析、零 DNS 泄漏）。

### 模式二：极少在手机上连家里 Mac
- 在 Mac 端运行以下命令（自动剥离 iOS 模块中 3 行内置 `TAILSCALE` 规则）并扫码导入：
  ```bash
  ./scripts/import-shadowrocket.sh --ios --no-tailscale
  ```
- 偶尔需要连家里 Mac 时，临时切换开启官方 Tailscale App（蜂窝 5G 下原生 IPv6 直连体验最佳），用完再切回 Shadowrocket。

### iOS 额外注意事项
- 建议关闭 **设置 → Apple 账户 → iCloud → 专用代理（Private Relay）**，避免与 Shadowrocket DNS 和出口冲突。
- 在 Safari 打开 `browserleaks.com/dns`、`browserleaks.com/webrtc`、`ipleak.net` 验证。

---

## 四、关键避坑记录与故障排查

1. **为什么 macOS 上不能把 `100.64.0.0/10` 放进 Shadowrocket 的 `tun-excluded-routes`？**
   - macOS `NEPacketTunnelProvider` 会将 `tun-excluded-routes` 里的网段**强制路由至物理网关（`en*`）**，反而把 Tailscale `utun*` 的 `100.64/10` 降级为 scoped（`UCSI`），导致无法访问 Tailnet。只应保留在 `skip-proxy` 和 `[Rule]`（`DIRECT,no-resolve`）中。
2. **为什么 macOS 上不能在 Shadowrocket `[Host]` 里写 `*.ts.net = server:100.100.100.100`？**
   - Shadowrocket PacketTunnel 内部发 DNS 请求绑定物理网卡 `en*`，无法触达 `utun*` 上的 `100.100.100.100`（实测超时）。正确做法是用 macOS 原生 `/etc/resolver/ts.net`。
3. **为什么普通用户跑 `tailscale netcheck` 会看到 `IPv6: no` 和代理节点 IPv4？**
   - `tailscale netcheck` CLI 在普通用户态（UID 501）执行，与浏览器一样：IPv6 会被 `pf` 拦截，IPv4 会命中 Shadowrocket 默认路由；而真正负责 P2P 的后台系统扩展以 `root`（UID 0）运行并绑定 `en*`，可用 `sudo tailscale netcheck` 验证 IPv6、用 `tailscale status --json | grep -A 8 '"Addrs"'` 查看后台真实双栈 Endpoint。
4. **`install.sh` 报错 `Bootstrap failed: 5: Input/output error` 怎么办？**
   - 通常是因为传输文件带有 `com.apple.quarantine` 扩展属性或旧服务 `bootout` 未完全释放。新版 `install.sh` 已内置 `xattr -cr`、`bootout` 后 `sleep 1` 与 `launchctl enable`，重新运行 `sudo bash install.sh` 即可。
5. **查看守护进程运行日志**：
   ```bash
   tail -n 50 /var/log/ensure-ipv6-route.log
   tail -n 50 /var/log/claude-pf-guard.log
   tail -n 50 ~/Library/Logs/shadowrocket-watchdog.log
   ```
6. **为什么有时候国内打不开或全网僵死、关开 Shadowrocket 就恢复？**
   - 当 Mac mini 私有 Wi-Fi 地址轮换换 IP、MacBook Pro 切 Wi-Fi / 休眠唤醒、或光猫凌晨重拨后，Shadowrocket 的 `MacPacketTunnel` 不会自动重启，内部 `direct-dns-server` socket 容易僵死并静默回退到海外 `fallback-dns-server`，导致国内站拿到海外 CDN IP 而超时；严重时代理连接一并僵死。
   - 本套件已通过 `com.local.shadowrocket-watchdog` 自动处理上述场景；同时建议将 Mac mini 家庭 Wi-Fi 的**「私有无线局域网地址」设为关闭或固定**（或直接插有线网口 `en0`），从源头减少局域网 IP 跳变。
7. **macOS 系统升级后 `pf` 规则失效怎么办？**
   - macOS 升级会重置 `/etc/pf.conf`。新版 `claude-pf-guard.sh` 与 `ensure-ipv6-route.sh` 已内置原子锁自检与自动修复机制，重启后会自动补回双锚点并重载 `/etc/pf.conf`，无需手动重装。
