# network-privacy-kit

多端（macOS / iOS）网络防泄漏配置套件，**主要适用于 Claude**（Claude Web / Desktop / Claude Code / API 等 Anthropic 服务）的防泄漏与防直连场景，同时也适用于其他对网络出口纯净度敏感的海外服务（如 OpenAI / ChatGPT、Gemini 等）。

套件提供系统级 DNS / WebRTC / IPv6 防泄漏及 24/7 内核态 Claude/Anthropic 防直连兜底（避免代理断开、休眠唤醒或切网时意外直连暴露真实 IP），支持 **Shadowrocket** 与 **Clash Verge Rev**，并**可选**无缝兼容 **Tailscale + 原生 IPv6** 双栈共存（无需安装 Tailscale 即可完整使用，脚本运行时自动感知）。包含系统守护脚本、Shadowrocket 模块、Clash Verge Rev 全局扩展脚本、一键验收脚本与完整操作文档。

## 快速开始（AI 助手引导配置）

支持直接使用 **Codex**、**Claude Code** 或 **Antigravity** 交互式完成环境体检、配置、模块渲染与验收。打开任意一款工具，直接粘贴以下提示词即可（无需提前手动 `git clone`）：

```text
请帮我按 https://github.com/lunaelf/network-privacy-kit 完成本机网络防泄漏配置（如当前不在该仓库目录，请先 clone 到本地并进入目录；如本地已有该仓库，先检查 `git status` 并拉取最新 `origin/main`，保留已有 `.env` 不覆盖）。

请按以下节奏执行：
1. 先阅读 README.md，对本机做只读环境体检并汇报结果：
   - macOS、当前网卡与 IPv6 状态、是否安装 Tailscale、是否为官网 Standalone 版（UID 0）以及是否已关闭 Tailscale DNS（`Use Tailscale DNS` / `CorpDNS: false`）；
   - 是否已安装旧版本本项目（对比 `/usr/local/libexec/` 已装脚本与仓库最新版本、`pf` 锚点及已有 `.env`）；
   - Shadowrocket 与 Clash Verge Rev 当前运行状态及已有配置（如 Clash Verge 现有的 `profiles/Script.js` 是默认模板、旧版套件脚本还是用户自定义脚本，`config.yaml`、`verge.yaml`、`profiles.yaml` / `Merge.yaml` 是否有自定义覆写）。
2. 改动系统前，先向我确认需求（macOS 使用 Shadowrocket 还是 Clash Verge Rev、是否需要配置 iPhone/iOS、有无需要绕过 TUN 的服务器 IP、是否使用 Tailscale）；若本地已有 `.env`，先保留已有项并按需合并；若检测到已有自定义客户端配置（如 Clash Verge 自定义 `Script.js` / 订阅分组或 Shadowrocket 已有分流配置），先说明覆盖影响并确认是直接替换（自动备份）还是保留/合并自定义规则。不使用 Tailscale 时走纯防泄漏路径，无需配置 `.env` 里的 Tailscale 项或 `/etc/resolver/ts.net`；如使用 Tailscale，必须关闭 Tailscale 全局 DNS（运行 `tailscale set --accept-dns=false` 或在菜单栏取消勾选 `Use Tailscale DNS`）并配置 `/etc/resolver/ts.net`，同时可自动从 `tailscale status` 提取设备列表帮我填写 `.env` 并运行 `./scripts/render-modules.sh`。
3. 执行任何 `sudo` 命令（如首次安装或旧版升级时运行 `install.sh`、可选的 `/etc/resolver/ts.net`）前，先说明改动范围并等我确认（若已装守护脚本与仓库一致则可跳过 `install.sh`）；仅在我确认要使用 Tailscale 且检测到 App Store 沙盒版时，才提醒更换官网版。
4. 配置代理客户端（按我的选择二选一，避免同时开启两个 TUN）：
   - Shadowrocket：运行 `./scripts/import-shadowrocket.sh` 依次拉起导入订阅分流规则（默认 `lazy_group.conf`；若我已有自用分流配置则加 `--modules-only`，并提醒确认策略组含 `PROXY` 且无 `100.64.0.0/10` 写入 `tun-excluded-routes` 等冲突）与独立 `.sgmodule` 模块；若为旧版模块升级，提醒我删除重复旧模块并将新模块开关关闭再重新打开以刷新 `rule.db`；若需配置 iPhone 则运行 `./scripts/import-shadowrocket.sh --ios`（无 Tailscale 时会自动剥离内置 TAILSCALE 规则）生成终端二维码，等我在 Shadowrocket 中确认启用并重连。
   - Clash Verge Rev：确认我已导入节点订阅并完成首次 TUN 服务授权后，先运行 `./scripts/install-clash-verge.sh --dry-run` 展示 diff 与已有配置冲突提示，经我确认（所有被改文件均会自动生成 `.bak` 备份；若我要求保留旧 `Script.js` 中的自定义规则/分组则先合并后再安装）后再执行 `./scripts/install-clash-verge.sh` 自动同步并重启生效。
5. 我确认重连/重启后，自动运行 `sudo ./scripts/verify.sh` 汇总全部验收结果，并给出浏览器防泄漏检测链接；全程遵循 README 中的避坑说明，不要提交 `.env`、渲染生成的 `.sgmodule` 或 `clash-verge/global-script.local.js`。
```

---

## 核心设计目标

1. **严格防 DNS 泄漏（纯 DoH 多 IP 冗余）**：默认/海外域名经代理走双节点 Cloudflare DoH（`1.1.1.1#proxy` / `1.0.0.1#proxy`，备用 Google `8.8.8.8#proxy` / `8.8.4.4#proxy`），直连规则与节点解析走国内 4-IP 双厂商加密 DoH（`223.5.5.5` / `1.12.12.12` / `223.6.6.6` / `120.53.53.53`），全量劫持明文 UDP/TCP 53，杜绝系统明文 DNS 回退与海外域名国内解析泄漏：
   - Shadowrocket：`hijack-dns = *:53`、`dns-direct-system = false`、`dns-direct-fallback-proxy = false`。
   - Clash Verge Rev：`tun.dns-mode: native`、`tun.dns-hijack: [any:53, tcp://any:53]`、`respect-rules: true`、`direct-nameserver-follow-policy: false`，并配合 `nameserver-policy` 按规则集分流加密 DoH。
2. **严格防 WebRTC 与 IPv6 泄漏（自动适配有无 Tailscale）**：
   - Shadowrocket 与 Clash Verge Rev 均保持 `ipv6 = false`，WebRTC STUN/TURN（UDP `3478`/`19302`/`5349`、TCP `5349`、`stun`/`turn` 域名）全部走 `PROXY`；Shadowrocket 下不支持 UDP 的节点直接 `REJECT`，不静默回退 `DIRECT`。
   - macOS 开启代理 TUN 时（兼容 Shadowrocket 全量 TUN 与 Clash Verge Rev IPv4 Split-TUN），`ensure-ipv6-route.sh` 会自动启用 `pf` 锚点 `com.local.ipv6-guard`，并按本机是否运行 `UID 0` Tailscale 自动切换：
     - **纯防泄漏模式（默认，未运行 Tailscale）**：不注入额外 `2000::/3` 路由，`pf` 直接阻断物理网卡 `en*` 上**全部进程**（含 root）的公网 IPv6（`2000::/3`）TCP/UDP 出站，从系统层彻底杜绝 IPv6 字面量探测与 IPv6 WebRTC 泄漏。
     - **Tailscale 共存模式（检测到官网 Standalone 版 / `tailscaled` UID 0 运行时自动切换）**：`pf` 仅放行 `root`（UID 0，即 Tailscale 系统扩展）访问 `2000::/3`，阻断所有普通用户进程；且在 Shadowrocket 降级物理口 IPv6 默认路由为 scoped（`UGcIg`）时自动维护 `2000::/3 -> fe80::...%en*`，让 Tailscale 保留原生公网 IPv6 P2P 打洞能力。
   - 关闭代理 VPN/TUN 时自动撤回 `2000::/3`（如有）并清空 `com.local.ipv6-guard`，恢复正常双栈 IPv6。
3. **24/7 系统层 Claude/Anthropic 防直连兜底（`com.local.claude-guard`）与 `/etc/pf.conf` 自愈**：
   - 通过独立常驻 `pf` 锚点 `com.local.claude-guard`（在 `/etc/pf.conf` 中位于 `com.local.ipv6-guard` 之前），仅放行 `lo0` 与 `utun*`（包含 `utun0..utun31`、Clash Verge 默认 `utun1024` 以及任意活跃高编号 `utun*`，覆盖 Shadowrocket / Clash Verge / Tailscale 隧道）访问 `<claude_blocked>`，**永久阻断**所有物理网卡（`en*` 等）对 Anthropic/Claude IPv4 + IPv6 的直连出站（即时返回 TCP RST / ICMP Unreachable）。
   - 覆盖 Anthropic 官方 `AS399358` 全量静态网段（`160.79.104.0/21`、`153.61.208.0/20`、`38.46.212.0/24`、`38.84.152.0/24`、`209.249.57.0/24`、`2607:6bc0::/32`）以及通过加密 DoH 定期同步的非 AS399358 端点（如 `downloads.claude.ai`、`anthropic.auth0.com`），并过滤私网/FakeIP/Tailscale 地址。
   - **零窗口期、零副作用、系统升级自动自愈**：即使在开机阶段、休眠唤醒、切 Wi-Fi、代理客户端（Shadowrocket / Clash Verge）崩溃重启或手动断开 VPN 期间，规则也始终在内核态生效；若 macOS 系统更新重置了 `/etc/pf.conf`，两个守护进程会通过原子锁自动检测并重新挂载双锚点，避免静默失效。
4. **（可选）Tailscale 原生双栈 P2P + MagicDNS 无冲突**：
   - 不装或不开 Tailscale 完全不影响上述所有防泄漏功能，也不会产生任何报错或副作用；客户端规则中保留的 `100.64.0.0/10`、`fd7a:115c:a1e0::/48` 等私网/保留段直连规则对非 Tailscale 用户零影响。
   - 如需使用 Tailscale，关闭其全局 DNS 接管（`--accept-dns=false`）并通过 macOS 原生 `/etc/resolver/ts.net` 将 `*.ts.net` 定向到 `100.100.100.100`，守护进程将在检测到 UID 0 Tailscale 后自动切入双栈共存模式，零重装、零全局 DNS 干扰。
5. **Shadowrocket `MacPacketTunnel` 僵死自动自愈（`com.local.shadowrocket-watchdog`，仅 Shadowrocket 生效）**：
   - 用户态 `LaunchAgent` 仅在 Shadowrocket 处于 `Connected` 且物理网卡 `en*` 本身联网正常时工作（使用 Clash Verge Rev 且未连接 Shadowrocket 时自动静默跳过，无副作用）：
     - **底层接口 / IP 变更主动重建**：当 Wi-Fi 切换、私有无线局域网地址轮换或 DHCP 换 IP 而 `MacPacketTunnel` 仍是旧 PID 时，自动通过 `scutil --nc stop` 触发 OnDemand 在 1~2 秒内无缝重建，根治旧进程 `direct-dns-server` socket 僵死导致的国内站点超时/绕海外 CDN 问题。
     - **同 IP 僵死被动兜底**：休眠唤醒、光猫 PPPoE 重拨或 `libdispatch` 异常导致本地 DNS（`198.18.0.2`）、国内直连双 URL 或海外代理双 URL 连续 2 次（间隔 15s）同时失败时，自动重连并带指数退避（3m → 10m → 30m → 60m），避免远端节点真故障时误杀或循环断网。

---

## 前置条件与 Claude 使用注意事项

### 环境要求
- **macOS**：Apple Silicon 与 Intel 均支持 **Clash Verge Rev**；Apple Silicon 额外支持 **Shadowrocket**（macOS 兼容运行 iOS App）。安装守护进程需要 `sudo` 权限，一键导入/同步脚本需要 `python3`（安装 Xcode Command Line Tools 或 Python 3 即可）。
- **iOS**：iPhone / iPad 安装 **Shadowrocket**（通过 Mac 端生成的局域网二维码扫码导入）。

### 能力边界与 Claude 防风控建议
1. **防泄漏 ≠ 洗白脏节点**：本套件防的是 DNS / WebRTC / IPv6 泄漏以及断网、休眠唤醒、切网或代理重启时的意外直连暴露，无法改变代理节点本身的 IP 纯净度。仍需使用支持 Claude 地区的干净节点，并建议节点支持 UDP（Shadowrocket 下不支持 UDP 的节点对 STUN/TURN 会直接 `REJECT`）。
2. **手动固定单个支持地区节点，避免自动测速频繁跨区**：多节点订阅下 Clash Verge Rev 会生成 `⚡ 自动选择`（`url-test`），Shadowrocket 的 `lazy_group.conf` 也带有自动测速组。使用 Claude 时强烈建议将 `PROXY`（或 AI 分组）**手动固定到单个稳定、干净、支持 Claude 的地区节点**（如美 / 日 / 新），不要长期挂在跨国自动测速组上，防止出口 IP 频繁跨国跳变或切到不支持地区（如香港）。
3. **断开 VPN 后打不开 `claude.ai` / `api.anthropic.com` 是预期保护**：`com.local.claude-guard` 24/7 在内核态阻断所有物理网卡（`en*`）直连 Anthropic；断开 VPN 时连接会被立刻拒绝以防暴露真实 IP。如身处海外直连网络需临时放行，可运行 `sudo claude-guard off`，用完务必执行 `sudo claude-guard on` 恢复。
4. **macOS 系统、浏览器与终端（Claude Code）配合设置**：
   - **关闭 macOS iCloud 专用代理（Private Relay）**（系统设置 → Apple 账户 → iCloud → 专用代理），避免 Safari 流量与代理 DNS 劫持和出口冲突。
   - **浏览器（Chrome / Arc / Edge / Brave / Firefox）**：关闭浏览器内置「安全 DNS（自定义 DoH）」，让 DNS 统一交由代理客户端的 Split-DoH 处理；如需进一步隐藏局域网/Host 候选地址，可将 WebRTC 隐私策略设为 `disable_non_proxied_udp`。
   - **终端 / Claude Code**：在 TUN 模式下无需再手动设置 `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` 环境变量；如果 `~/.zshrc` 等 shell 配置中残留旧代理变量或 `NO_PROXY`（尤其误含 `anthropic.com` / `claude.ai`），建议清理以免绕过或冲突。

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
├── scripts/                                            # 模块渲染、客户端导入与一键验收工具
│   ├── render-modules.sh                               # 根据 .env 渲染个人 .sgmodule 与 Clash Verge 全局脚本
│   ├── import-shadowrocket.sh                          # Shadowrocket macOS / iOS 一键导入分流配置与模块
│   ├── install-clash-verge.sh                          # Clash Verge Rev 全局脚本一键安装工具
│   └── verify.sh                                       # 一键环境与防泄漏验收脚本（自动适配客户端与有无 Tailscale）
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
| `macos/libexec/ensure-ipv6-route.sh` | IPv6 `pf` 隔离守护脚本（自动检测有无 UID 0 Tailscale：无 Tailscale 时纯防泄漏全员阻断 `2000::/3`，有 Tailscale 时自动放行 root 并按需维护 `2000::/3` 路由；支持 `--dry-run` 与 `/etc/pf.conf` 自愈） |
| `macos/libexec/shadowrocket-watchdog.sh` | Shadowrocket `MacPacketTunnel` 僵死自动自愈脚本（底层 IP 变更重建 + 双 URL 2-strike 健康巡检 + 指数退避，支持 `status`/`check`/`reconnect`/`on`/`off`/`--dry-run`） |
| `macos/launchd/com.local.claude-guard.plist` | `claude-pf-guard.sh` 的 macOS `LaunchDaemon`（开机即启用 `pf`、每 6 小时 DoH 增量刷新） |
| `macos/launchd/com.local.ensure-ipv6-route.plist` | `ensure-ipv6-route.sh` 的 macOS `LaunchDaemon`（`StartInterval=60s` + `WatchPaths` 事件即时触发） |
| `macos/launchd/com.local.shadowrocket-watchdog.plist` | 用户态 `LaunchAgent` 模板（安装到 `~/Library/LaunchAgents/`，`StartInterval=60s` + `WatchPaths`） |
| `scripts/render-modules.sh` | 根据 `.env` 渲染生成本地 Shadowrocket `.sgmodule` 与 `clash-verge/global-script.local.js` 的脚本 |
| `scripts/import-shadowrocket.sh` | Shadowrocket 一键分层导入脚本（依次拉起导入上游订阅分流配置 `lazy_group.conf` 与独立 `.sgmodule` 模块，并自动切换「配置」路由；`--ios` 支持局域网终端二维码扫码导入且自动感知是否保留内置 Tailscale 规则，支持 `--modules-only` / `--routing-url` / `--remote` / `--with-tailscale` / `--no-tailscale`） |
| `scripts/install-clash-verge.sh` | Clash Verge Rev 全自动一键配置脚本（自动注入 `.env` 的 `TUN_BYPASS_IPS`、优雅退出 Clash Verge、备份并写入 `profiles/Script.js`、`config.yaml` 与 `verge.yaml`，再自动重启生效，全程无需手动点 GUI；支持 `--script-only` / `--jsdelivr` / `--no-restart` / `--dry-run`） |
| `scripts/verify.sh` | macOS 一键验收脚本（自动识别 Shadowrocket / Clash Verge Rev、网络 IPv6 状态及是否开启 Tailscale，汇总 DNS 劫持、IPv6 阻断、双 `pf` 锚点、Claude 防直连与可选 Tailscale 共存状态） |
| `clash-verge/global-script.js` | Clash Verge Rev 全局扩展脚本（与 Shadowrocket 同等的防 DNS/WebRTC/IPv6 泄漏 + Tailscale 共存 + Anthropic 防直连策略，分流规则使用 `MetaCubeX/meta-rules-dat` 二进制 `.mrs` 规则集，单节点仅留 1 个 `PROXY` 组、多节点自动增加 `⚡ 自动选择`，保留 `sniffer` / `store-fake-ip` / `tcp-concurrent`） |
| `shadowrocket/DNS-WebRTC-Protection-macOS.sgmodule` | macOS 版 Shadowrocket 防泄漏模块（无敏感信息，可直接导入） |
| `shadowrocket/TUN-Bypass-Servers-macOS.sgmodule.template` | macOS 版 Shadowrocket 服务器直连模块模板（通过 `./scripts/render-modules.sh` 生成 `TUN-Bypass-Servers-macOS.sgmodule`） |
| `shadowrocket/DNS-WebRTC-Protection-iOS.sgmodule.template` | iOS 版 Shadowrocket 防泄漏模块模板（含内置 `TAILSCALE` 出口，通过 `./scripts/render-modules.sh` 注入个人 `[Host]` 映射生成 `DNS-WebRTC-Protection-iOS.sgmodule`） |

---

## 一、macOS 快速配置（无需 Tailscale，通用 3 步）

`ensure-ipv6-route.sh` 会自动按 `scutil --nwi` 系统网卡优先级选择当前活跃的物理网卡（Mac mini / MacBook Pro / 外接网卡通用），并自动识别本机是否运行 Tailscale，无需针对机型或是否使用 Tailscale 改代码。

> **不使用 Tailscale、也没有需要绕过 TUN 的服务器 IP？** 无需创建 `.env`，直接按下面 3 步执行即可。

### 1. 安装系统防泄漏守护进程（IPv6 隔离 + 24/7 Claude 防直连 + 自愈）

```bash
sudo bash install.sh
```

### 2. 配置 macOS 代理客户端（Shadowrocket / Clash Verge Rev 二选一）

> 注意：不要同时开启 Shadowrocket VPN 与 Clash Verge Rev TUN 模式；切换客户端前请先关闭另一侧的 TUN/VPN。
> **（可选）** 如需让特定服务器 IP 绕过 TUN 直连（SSH/Ansible 等），或为 iPhone 配置静态 Tailnet 映射，请先配置 `.env`（Shadowrocket 与 Clash Verge 均会自动读取）：
> ```bash
> cp .env.example .env
> # 编辑 .env 填入你的 TUN_BYPASS_IPS（不用 Tailscale 时将 IOS_TAILSCALE_HOSTS 留空即可）
> ```

#### 2A. 方案 A：使用 Shadowrocket（一键导入分流规则与 Module）

保持 **「上游订阅分流配置（自动更新） + 独立防泄漏 Module」** 的分层结构：
- 默认分流订阅：`https://johnshall.github.io/Shadowrocket-ADBlock-Rules-Forever/lazy_group.conf`（基于 `SynlenceRule`，含 AI、流媒体、社媒、游戏、苹果/谷歌/微软、国内直连、`GEOIP,CN,DIRECT`、`FINAL,PROXY` 与港/台/日/新/韩/美自动测速组，Shadowrocket 可持续自动更新）。
- 独立模块：`DNS-WebRTC-Protection-macOS.sgmodule`（以及 `.env` 配置了 `TUN_BYPASS_IPS` 时的 `TUN-Bypass-Servers-macOS.sgmodule`）。

1. 运行一键导入脚本（若存在 `.env` 会自动先执行 `./scripts/render-modules.sh`）：
   ```bash
   # 默认：依次导入订阅分流配置 lazy_group.conf + 独立 .sgmodule 模块
   ./scripts/import-shadowrocket.sh

   # 如果你已经订阅了分流配置，只想导入/更新独立 .sgmodule 模块：
   ./scripts/import-shadowrocket.sh --modules-only

   # 可选：自定义其他分流订阅 URL，或让 DNS-WebRTC-Protection-macOS.sgmodule 从 GitHub Raw 订阅自动更新
   ./scripts/import-shadowrocket.sh --routing-url "https://example.com/custom.conf" --remote
   ```
2. 按终端提示在弹出的 Shadowrocket 窗口依次点击确认：
   - 分流配置下载后，在 **配置** 页点击 `lazy_group.conf` → **「使用配置」**；
   - 确认安装每个 `.sgmodule` 并保证模块开关处于开启状态；
   - 回到终端按回车，脚本会自动将全局路由切为 **「配置」** 并重连 Shadowrocket VPN 使其生效。
   > - **搭配自用分流配置（`--modules-only`）前提**：确保自用配置中存在名为 `PROXY` 的策略组（防泄漏模块内的 STUN/TURN 规则直接指向 `PROXY`），且不要将 `100.64.0.0/10` 写入 `tun-excluded-routes`。
   > - 若手动修改或更新本地 `.sgmodule` 文件，必须在 Shadowrocket 界面中将模块**关闭再重新打开**才会重新编译 `rule.db`。

#### 2B. 方案 B：使用 Clash Verge Rev（Mihomo 内核，全自动配置）

如果 macOS 上使用 **Clash Verge Rev**（Mihomo 内核）替代 Shadowrocket，可通过全局扩展脚本 `clash-verge/global-script.js` 与一键脚本 `scripts/install-clash-verge.sh` 获得与 Shadowrocket 同等的防泄漏与 Tailscale 共存能力，分流规则基于 **[MetaCubeX/meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat)**（`meta` 分支二进制 `.mrs` 规则集，默认经 `PROXY` 每日自动更新）：

- **防 DNS 泄漏（分流加密 DoH）**：海外/默认域名经 `#PROXY` 走双节点 Cloudflare + Google IP DoH（`1.1.1.1` / `1.0.0.1` / `8.8.8.8` / `8.8.4.4`）；直连、节点解析、Apple CN 与国内域名经 `#DIRECT` 走 4-IP 双厂商加密 DoH（`223.5.5.5` / `1.12.12.12` / `223.6.6.6` / `120.53.53.53`）；关闭 `use-hosts` / `use-system-hosts` 与 `direct-nameserver-follow-policy`，`tun.dns-hijack` 全量劫持 `any:53` 与 `tcp://any:53`。
- **防 WebRTC 与 IPv6 泄漏**：`ipv6: false`、`dns.ipv6: false`，STUN/TURN（UDP `3478`/`19302`/`5349`、TCP `5349`、`stun`/`turn` 域名）全部走 `PROXY` 且不加入 `fake-ip-filter`。
- **Tailscale 与 `pf` 守护共存**：`+.ts.net` 加入 `fake-ip-filter` 与 `sniffer.skip-domain` 并走 `DIRECT`，交由 `/etc/resolver/ts.net` 解析；`install-clash-verge.sh` 会自动从 `tun.route-exclude-address` 中剔除 `100.64.0.0/10`（仅在规则中保留 `DIRECT,no-resolve`）；`claude-pf-guard.sh` 已默认放行 Clash Verge 的 `utun1024`；`ensure-ipv6-route.sh` 已适配 Clash Verge 这种不降级物理口 IPv6 默认路由的 IPv4 Split-TUN，仍会自动启用 `com.local.ipv6-guard` 阻断非 `root` 公网 IPv6 泄漏。
- **Anthropic / Claude 与海外 Apple 强化保护**：`geosite-anthropic`、`geosite-openai`、`geosite-ai`、`geosite-apple-intelligence`、`geosite-apple-tvplus` 以及 Anthropic `AS399358` 静态 IPv4/IPv6 网段全部走 `PROXY`；常规 Apple / iCloud / Microsoft CN / Steam CN 保持国内加密 DoH 直连；支持海外直连 IP 规则（Telegram / Google / Netflix）与 `geoip-cn` + `MATCH,PROXY`。
- **清爽分组 + 关键内核增强**：自动过滤订阅中的剩余流量/到期提示节点；单节点订阅只保留 1 个 `PROXY` 组（多节点或 `proxy-providers` 订阅自动补充 `⚡ 自动选择` 测速组）；开启 `sniffer`（TLS/HTTP/QUIC 域名嗅探）、`profile.store-selected`、`profile.store-fake-ip`（重启不丢 Fake-IP 映射）与 `tcp-concurrent`，其余参数沿用 Clash Verge 默认配置。

**配置步骤**：

1. **首次安装准备（全新 Mac）**：打开 Clash Verge Rev，导入你的节点订阅，并在「设置」中授权并开启一次**服务模式（`clash-verge-service`）**以允许接管 TUN；后续所有配置均由脚本自动完成，无需手动修改 GUI。
2. **运行全自动一键配置脚本**：
   ```bash
   # 默认：自动渲染 .env 的 TUN_BYPASS_IPS，优雅退出 Clash Verge ->
   #       备份并写入 profiles/Script.js、config.yaml 与 verge.yaml -> 自动重启生效
   ./scripts/install-clash-verge.sh

   # 可选：先预览将改动的文件与 diff（不改文件、不重启）
   ./scripts/install-clash-verge.sh --dry-run

   # 可选：改用 jsDelivr CDN 镜像拉取 MetaCubeX 规则集
   ./scripts/install-clash-verge.sh --jsdelivr

   # 可选：仅更新 profiles/Script.js（不改 config.yaml / verge.yaml，不重启；需在界面重选一次配置生效）
   ./scripts/install-clash-verge.sh --script-only

   # 其他可用参数：--no-restart（手动停止时使用）、--env FILE、--data-dir DIR
   ```
3. **脚本自动同步的关键配置项**（写入前会自动生成 `.bak.<时间戳>` 备份，无改动则幂等跳过）：
   - `profiles/Script.js`：安装全局扩展脚本（若存在 `.env`，自动通过 `render-modules.sh` 渲染注入 `TUN_BYPASS_IPS` 生成 `clash-verge/global-script.local.js` 后再安装）。
   - `config.yaml`：强制 `ipv6: false`、`tun.dns-mode: native`、`tun.dns-hijack: [any:53, tcp://any:53]`，并将 `.env` 的 `TUN_BYPASS_IPS` 合并写入 `tun.route-exclude-address`（同时剔除 `100.64.0.0/10`）。
   - `verge.yaml`：强制 `enable_tun_mode: true`、`enable_dns_settings: false`，并关闭 `profile_dns_settings` 下各订阅独立的 DNS 覆写开关，避免 GUI DNS 设置覆盖脚本的 Split-DoH 配置。

说明：
- **为什么必须 `tun.dns-mode: native`**：默认的 `Auto` 在 macOS 上通过 `set_dns.sh` 写入 `114/223/1.1.1.1`，`mDNSResponder` 绑定 `en*` 会绕过 TUN 泄漏明文 DNS 并返回真实 IPv6 导致 `broken pipe`；`Native` 会将 `198.18.0.2` 注册为 `order: 1` 全局解析器，彻底杜绝 DNS/IPv6 泄漏。
- **规则集拉取镜像**：默认从 `raw.githubusercontent.com` 经 `PROXY` 拉取；若你的节点拉取 GitHub Raw 较慢，可加 `--jsdelivr` 切换至 `cdn.jsdelivr.net`。
- **老版本升级提醒**：若此前已安装过旧版 `claude-guard` / `ensure-ipv6-route`，请重新运行一次 `sudo bash install.sh`，让 `pf` 同时放行 `utun1024` 并在 Clash Verge IPv4 Split-TUN 活跃时自动保持 `com.local.ipv6-guard` 开启。

### 3. 一键终端验收与浏览器检测

连接 Shadowrocket 或启动 Clash Verge Rev TUN 后，运行一键验收脚本（自动识别客户端、IPv6 状态以及是否启用了 Tailscale，没开 Tailscale 会自动跳过 Tailscale 项）：

```bash
# 完整验收（包含内核 pfctl 规则检查；若开启 Tailscale 还会验证 root IPv6 能力）
sudo ./scripts/verify.sh

# 或仅做用户态快速检查（无需 sudo）
./scripts/verify.sh
```

> 常用快捷管理命令：
> - Claude 兜底自检 / 暂停 / 恢复：`claude-guard test`、`sudo claude-guard status`、`sudo claude-guard off` / `on`（日志：`/var/log/claude-pf-guard.log`）
> - Shadowrocket 自愈查看 / 暂停 / 恢复 / 手动重连：`shadowrocket-watchdog status` / `off` / `on` / `reconnect`（日志：`~/Library/Logs/shadowrocket-watchdog.log`）

在浏览器访问以下页面确认无泄漏：
- `https://browserleaks.com/dns`：仅显示代理出口侧 Cloudflare DNS，无国内 ISP / 阿里 / 腾讯 DNS。
- `https://browserleaks.com/webrtc`：`Public IP` 仅显示代理出口 IP，无电信 IPv4 与 IPv6（`240e:...`）。
- `https://ipleak.net`：主 IP 为代理出口，IPv6 未泄漏，DNS 与 WebRTC 均无国内地址。

> 浏览器与终端配套建议（关闭 iCloud 专用代理、浏览器自定义 DoH、清理冗余代理环境变量等）详见上方「前置条件与 Claude 使用注意事项」。

### 4. 更新与升级（macOS）

拉取仓库新版本后按以下两步无痛升级（自动保留本地 `.env` 并为修改的客户端配置生成 `.bak` 备份）：

```bash
git pull origin main

# 1. 更新系统守护脚本与 pf 锚点（若 ./scripts/verify.sh 显示已装脚本与仓库一致，可跳过）
sudo bash install.sh

# 2. 按所用客户端二选一更新配置：
# Shadowrocket（若为旧版模块升级，在界面删除重复旧模块并开关一次以刷新 rule.db）
./scripts/import-shadowrocket.sh --modules-only

# Clash Verge Rev（自动备份并同步 Script.js / config.yaml / verge.yaml）
./scripts/install-clash-verge.sh
```

### 5. 卸载与恢复（macOS）

```bash
sudo bash uninstall.sh
# 如曾配置过可选的 Tailscale MagicDNS 分流：
sudo rm -f /etc/resolver/ts.net
```

---

## 二、（可选）Tailscale 双栈共存配置

**仅当你同时使用 Tailscale 时需要阅读本节。** 无需重装守护进程，完成下面两步后 `ensure-ipv6-route.sh` 会自动检测到 UID 0 Tailscale 并无缝切入双栈共存模式：

### 1. 确认安装的是 Tailscale 官网版（Standalone）

```bash
ps -eo uid,user,comm | grep -i tailscale | grep -v grep
```

- 必须看到 **`root`（UID 0）** 运行 `io.tailscale.ipn.macsys.network-extension`（或 Homebrew `tailscaled`）。
- 如果是 Mac App Store 沙盒版（以普通用户 UID 501 运行 `IPNExtension`），`pf` 的 `user = 0` 放行规则不会匹配它，需先更换为官网 Standalone 版。

### 2. 关闭 Tailscale 的 DNS 接管（必做），仅分流 `*.ts.net`

**只要在 macOS 上同时开启 Tailscale 与 Shadowrocket / Clash Verge Rev，就必须关闭本机 Tailscale 的 DNS 接管**；否则 Tailscale 会向系统注入 `100.100.100.100` 或控制台配置的全局 DNS，覆盖/冲突代理客户端的 `198.18.0.2` DNS 劫持与 Split-DoH 策略，直接导致 **DNS 泄漏或域名解析失败**。

以下两种方式任选其一关闭本机 Tailscale DNS：
- **方式一（菜单栏 GUI）**：点击 macOS 顶部菜单栏 Tailscale 图标 → 取消勾选 **`Use Tailscale DNS`**（中文界面为「使用 Tailscale DNS」）。
- **方式二（终端 CLI）**：
  ```bash
  # 关闭 Tailscale 接管全局 DNS（避免与 Shadowrocket / Clash Verge 冲突）
  # 若 Standalone 版的 tailscale 不在 PATH 中，可改用：
  # /Applications/Tailscale.app/Contents/MacOS/Tailscale set --accept-dns=false
  tailscale set --accept-dns=false
  ```

关闭全局 DNS 后，如仍需通过 MagicDNS 域名（`*.ts.net`）访问 Tailnet 设备，通过 macOS 原生 `/etc/resolver/ts.net` 仅将 `*.ts.net` 定向给 `100.100.100.100`（零全局 DNS 泄漏；如果只用 `100.x.y.z` IP 连接设备可跳过）：

```bash
sudo mkdir -p /etc/resolver
printf 'nameserver 100.100.100.100\n' | sudo tee /etc/resolver/ts.net
```

> 提示：无需在 Tailscale 网页管理后台（Admin Console → DNS）中关闭 MagicDNS——保留后台 MagicDNS 开启、仅在本机关闭 `Use Tailscale DNS`（`--accept-dns=false`），即可既避免全局 DNS 接管，又让 `/etc/resolver/ts.net` 正常解析 `*.ts.net`。

完成后运行 `sudo ./scripts/verify.sh` 即可自动验证 `100.64/10` 路由、`/etc/resolver/ts.net`、`--accept-dns=false`、4 条 `com.local.ipv6-guard` 规则与 `sudo tailscale netcheck` 原生 IPv6 能力，再用 `ping -c 1 your-mac.tailxxxxxx.ts.net` 验证 MagicDNS。

### 3. 家庭路由器 IPv6 拓扑参考（提升外网 P2P 打洞率）

典型家庭拓扑：**光猫（`192.168.1.1`）→ 路由器（如华硕 `192.168.50.1`）→ 内网设备**。
- **光猫路由模式下**：华硕路由器 **IPv6 连接类型需设为 `Passthrough`（穿透模式）**，由光猫直接向局域网设备下发最新 `/64` 前缀（避免二级路由 DHCPv6-PD 前缀过期僵死或回程路由不通）。
- **进阶优化（推荐长期方案）**：将**光猫改为桥接（Bridge）**，由华硕路由器直接 **PPPoE 拨号**（IPv6 选 `Native` + `DHCP-PD` + `Stateless`），可同时消除双层 NAT 与 IPv6 二级转发问题，外网连回家里的 Tailscale IPv4/IPv6 P2P 成功率更高。

---

## 三、iPhone（iOS）配置步骤

iOS 不需要 macOS 端的 IPv6 路由 / `pf` 隔离脚本，在 Mac 端运行以下命令即可通过局域网终端二维码扫码导入：

```bash
# 默认自动感知：
# - 未配置 IOS_TAILSCALE_HOSTS 且本机无 Tailscale -> 自动剥离内置 TAILSCALE 规则（开箱即用）
# - 已配置 IOS_TAILSCALE_HOSTS 或本机有 Tailscale -> 自动保留内置 TAILSCALE 规则
./scripts/import-shadowrocket.sh --ios

# 若 iPhone 已有分流配置，只想扫入防泄漏 .sgmodule 模块：
./scripts/import-shadowrocket.sh --ios --modules-only

# 也可显式强制指定（忽略自动检测）：
./scripts/import-shadowrocket.sh --ios --no-tailscale
./scripts/import-shadowrocket.sh --ios --with-tailscale
```

确保 iPhone 与 Mac 在同一 Wi-Fi 下，打开 iPhone **Shadowrocket → 首页左上角扫一扫**，按终端提示依次扫码导入：
1. 第 1 个码下载分流订阅 `lazy_group.conf` 并点 **「使用配置」**，确保「全局路由」为 **「配置」**；
2. 第 2 个码通过局域网临时 HTTP 导入 `DNS-WebRTC-Protection-iOS.sgmodule`，确认模块开关打开后重连一次。

### （可选）在 iPhone 上同时访问 Tailscale

iOS 同一时间只能运行一个个人 VPN（无法同时开启官方 Tailscale App 与 Shadowrocket），按需二选一：
- **模式一（推荐，日常常驻 Shadowrocket 同时连家里 Mac）**：在 Tailscale 控制台 `Settings → Keys` 生成 Auth Key（可勾选 Reusable）→ 在 iPhone 打开 **Shadowrocket → 设置 → Tailscale** 填入并开启 → 可选在 Mac 端 `.env` 中配置 `IOS_TAILSCALE_HOSTS` 后运行 `./scripts/import-shadowrocket.sh --ios --with-tailscale` 扫码导入。
- **模式二（极少连家里 Mac）**：使用 `./scripts/import-shadowrocket.sh --ios --no-tailscale` 导入；偶尔需要连家里 Mac 时临时切到官方 Tailscale App，用完再切回 Shadowrocket。

### iOS 额外注意事项
- 建议关闭 **设置 → Apple 账户 → iCloud → 专用代理（Private Relay）**，避免与 Shadowrocket DNS 和出口冲突。
- 若使用 `--ios --modules-only` 搭配自用分流配置，请确保配置中存在名为 `PROXY` 的策略组（防泄漏模块的 STUN/TURN 规则指向 `PROXY`）。
- 在 Safari 打开 `browserleaks.com/dns`、`browserleaks.com/webrtc`、`ipleak.net` 验证。

---

## 四、关键避坑记录与故障排查

1. **为什么 macOS 上不能把 `100.64.0.0/10` 放进 Shadowrocket 的 `tun-excluded-routes` 或 Clash Verge 的 `tun.route-exclude-address`？**
   - macOS 会将 TUN 排除列表中的网段**强制路由至物理网关（`en*`）**，反而把 Tailscale `utun*` 的 `100.64/10` 降级为 scoped（`UCSI`），导致无法访问 Tailnet。只应保留在分流规则中走 `DIRECT,no-resolve`（Shadowrocket 同时放在 `skip-proxy` 中；`install-clash-verge.sh` 会自动从 `tun.route-exclude-address` 剔除 `100.64.0.0/10`）。
2. **为什么必须关闭 Tailscale 的 DNS（`--accept-dns=false`），并把 `*.ts.net` 交给 `/etc/resolver/ts.net` 解析？**
   - 若开启 `Use Tailscale DNS`（默认开启），Tailscale 会抢占 macOS 系统全局 DNS 设置，与 Shadowrocket / Clash Verge 的 `198.18.0.2` DNS 劫持及 Split-DoH 冲突，导致 DNS 泄漏或解析超时。
   - 关闭 Tailscale 全局 DNS 后，Shadowrocket PacketTunnel 内部发 DNS 请求绑定物理网卡 `en*`，无法触达 `utun*` 上的 `100.100.100.100`（实测超时）；Clash Verge 同样通过将 `+.ts.net` 加入 `fake-ip-filter` 与 `sniffer.skip-domain` 并由 macOS 原生 `/etc/resolver/ts.net` 定向到 `100.100.100.100`，实现零冲突解析。
3. **为什么普通用户跑 `tailscale netcheck` 会看到 `IPv6: no` 和代理节点 IPv4？**
   - `tailscale netcheck` CLI 在普通用户态（UID 501）执行，与浏览器一样：IPv6 会被 `pf` 拦截，IPv4 会命中代理默认路由（Shadowrocket 或 Clash Verge TUN）；而真正负责 P2P 的后台系统扩展以 `root`（UID 0）运行并绑定 `en*`，可用 `sudo tailscale netcheck` 验证 IPv6、用 `tailscale status --json | grep -A 8 '"Addrs"'` 查看后台真实双栈 Endpoint。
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
8. **使用 Clash Verge Rev 时的常见问题与回滚**：
   - **为什么 `netstat -rn -f inet6 | grep '^2000::/3'` 为空？**：Clash Verge 开启 `ipv6: false` 时使用 IPv4 Split-TUN（`1/8` / `128.0/1`），不会降级物理口 IPv6 默认路由，因此不需要额外 `2000::/3` 路由（未开 Tailscale 时无论哪个客户端都不会注入 `2000::/3`）；只需确认 `sudo pfctl -a com.local.ipv6-guard -s rules` 规则生效（无 Tailscale 为 2 条、有 Tailscale 为 4 条）且 `curl -6` 秒拒即可。
   - **为什么必须关闭 Clash Verge 的「覆写 DNS 设置」？**：若 `verge.yaml` 中开启了 `enable_dns_settings` 或订阅级 `profile_dns_settings.*.enabled`，GUI 会覆盖 `Script.js` 里的 Split-DoH 配置导致国内/海外 DNS 泄漏；`./scripts/install-clash-verge.sh` 会自动将其全部关闭。
   - **如何回滚 Clash Verge 配置？**：`install-clash-verge.sh` 每次修改都会在 `~/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/`（及 `profiles/` 下）生成带时间戳的 `.bak.<YYYYMMDDHHMMSS>` 备份文件；退出 Clash Verge 后将对应备份文件还原并重启即可。
