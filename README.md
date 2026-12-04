# Antigravity Proxy for macOS

> 让 **Antigravity 桌面版** 与 **Gemini 桌面版** 在 macOS 上稳定走本地代理：只代理这两个应用，不接管系统流量，不修改应用包，不需要常驻 VPN/TUN。

![platform](https://img.shields.io/badge/platform-macOS%20arm64-black) ![lang](https://img.shields.io/badge/Swift%20%2B%20Shell-no%20deps-blue) ![license](https://img.shields.io/badge/license-BSD--2--Clause-green) ![version](https://img.shields.io/badge/version-1.6.15-blue) ![release](https://img.shields.io/github/v/release/XycYuchenXu/Antigravity-Proxy?label=release)

---

## 目录

- [亮点](#亮点)
- [工作原理](#工作原理)
- [快速开始](#快速开始)
- [安装与分发](#安装与分发)
- [应用内更新](#应用内更新)
- [菜单栏](#菜单栏)
- [命令](#命令)
- [配置](#配置)
- [免责声明](#免责声明重要)
- [已知边界](#已知边界)
- [致谢与引用](#致谢与引用)
- [许可证](#许可证)

## 亮点

| 能力 | 说明 |
|---|---|
| 零注入 | 只使用应用**官方支持**的代理入口：Electron 的 `--proxy-server` 与两类应用都接受的环境变量；不注入、不重签名、不改包 |
| 只代理目标应用 | 不开启 TUN、不写系统代理，其它流量不受影响 |
| 原生 GUI | SwiftUI 单窗口 + 菜单栏常驻；启动/停止/切回代理、体检、出口 IP、443 通道、多服务器 SSH 隧道 |
| 多服务器隧道 | 每台服务器一条独立 SSH 连接，可同时在线；远端 Antigravity 的 AI 请求经本机代理出网 |
| 应用内更新 | 菜单栏检查 GitHub Release，下载 zip 原位替换应用，重启即生效 |
| 可完整回滚 | 安装/卸载清单驱动；配置与日志都在用户目录，项目目录可随意移动或删除 |

## 工作原理

```mermaid
flowchart LR
  A[Antigravity / Gemini] -->|--proxy-server 或环境变量| P[本机代理 127.0.0.1:7897]
  P --> I[Internet / Google]
  R[远端服务器 language_server] -->|HTTPS_PROXY| T[SSH 反向隧道]
  T --> P
  G[GUI / CLI] -->|agp 子命令| C[(配置 / 日志 / 状态<br/>~/Library/Application Support/AntigravityProxy)]
```

| 应用 | 代理通道 | 覆盖范围 |
|---|---|---|
| Antigravity（Electron） | `--proxy-server` + 环境变量 | Chromium 网络栈、Node、`language_server`（Go） |
| Gemini（原生 Swift） | 环境变量（绝不复制/重签名应用包） | `GRPC2` 走系统规则代理；可选 443 OAuth 透传通道 |

此外：`--disable-quic` 防 UDP 绕过；`--use-mock-keychain --password-store=basic` 避免钥匙串弹窗；更新重启看护器在应用内更新重启后自动恢复代理。

> [!NOTE]
> **关于 Antigravity 后端插件与 MCP 流量**：本工具通过 `--proxy-server` 与环境变量覆盖主程序及遵循环境变量的子进程（如 `language_server`），但 Antigravity 的托管鉴权插件隧道（如 `gdrive` / `gdocs` / `gslides`）及部分 MCP 运行时会绕过环境变量与系统代理直接发起底层 TCP 连接。详见下方 [已知边界](#已知边界)。

## 快速开始

    # 安装到 /Applications（本地构建，产物在临时目录）
    ./scripts/install.sh --system --yes

    # 只构建（产物在 $TMPDIR/agp-build，项目内不保留 .app）
    ./gui/build.sh

    # 本地生成发布包（可选；发布到 GitHub Release 用 --publish：构建→上传→删除本地产物）
    ./scripts/release.sh --pkg
    ./scripts/release.sh --publish

GUI 里点 **Antigravity / Gemini** 卡片的「启动」即可；「体检」运行 doctor，「代理设置」改端口与开关。

要点：

1. **必须从本工具启动**：直接双击应用图标打开的实例不带代理，且两个应用都是单实例——已有无代理实例时先「停止」再「启动」。
2. **需要一个已在运行的本地代理**（Clash / sing-box 等）；首次运行自动生成配置并探测 7897 → 7890 → 1080 → 8888。
3. 首次打开会弹出**免责声明**，需明确同意；菜单栏可随时回看。

## 安装与分发

| 方式 | 命令 | 结果 |
|---|---|---|
| 系统位置（推荐） | `./scripts/install.sh --system` | `/Applications/Antigravity Proxy.app`，引擎在包内 |
| 用户位置 | `./scripts/install.sh --user` | `~/Applications/Antigravity Proxy.app` |
| 发布（本地构建+上传） | `./scripts/release.sh --publish` | 构建 zip/dmg/pkg → 上传 GitHub Release → 删除本地产物 |
| 分发包（本地） | `./scripts/release.sh [--pkg]` | `dist/release/*.zip`、*.dmg、*.pkg、SHA256SUMS（仅开发用） |

- 构建产物默认输出到 `$TMPDIR/agp-build`，项目目录内不保存 .app（避免 LaunchServices 收录多余副本）；
  发布用 `./scripts/release.sh --publish`：本机构建并上传 GitHub Release，随后删除 dist/release；
- 引擎放在 app 包内 `Contents/Resources/engine`（标准化自包含，随 app 移动），用户数据放 `~/Library/Application Support/AntigravityProxy/`；
- DMG 内含 Applications 快捷方式与安装说明；未公证的 ad-hoc 签名首次打开需右键 → 打开，或 `xattr -dr com.apple.quarantine`；
- 卸载：`./scripts/uninstall.sh --yes`（按清单还原）。

## 应用内更新

菜单栏 → **检查更新**：读取 GitHub Release 最新 tag 与当前版本比较，若更新则下载 Release 中名为 `Antigravity-Proxy-<ver>.zip` 的附件，原位替换应用并提示「立即重启」，**重启即生效**，不需要重新下载 pkg 或重走安装流程。

- 前提：仓库发布了 Release 且带 zip 附件（`./scripts/release.sh --publish` 会构建并上传）；
- 仓库地址可用环境变量 `AGP_UPDATE_REPO=owner/repo` 覆盖；
- 若 Release 只有 dmg 没有 zip，会提示打开发布页手动下载。

## 菜单栏

| 菜单项 | 作用 |
|---|---|
| 打开主窗口 | 显示/聚焦主界面 |
| 状态摘要 | 代理可达性、出口 IP、隧道在线数 |
| 应用卡片操作 | 代理启动 / 切回代理 / 退出应用 |
| 体检 (doctor) / 检查出口 IP | 只读诊断 |
| 应用信息 | 版本、致谢、仓库链接 |
| 协议信息 | 打开附带 LICENSE（BSD-2-Clause） |
| 免责声明 | 随时回看，含 443 管理员密码说明 |
| 检查更新 | 应用内更新（下载 → 替换 → 重启生效） |
| 退出 GUI | 关闭进程（不停止正在运行的目标应用） |

## 命令

| 命令 | 说明 |
|---|---|
| `launch [desktop\|gemini] [-- 透传参数]` | 代理模式启动；先探测代理端口与协议，不可达则拒绝启动 |
| `stop [desktop\|gemini\|auto] [--force]` | 优雅退出；`--force` 结束当前用户残留进程 |
| `doctor` | 六步只读体检：端口 / 协议 / 会话 / 出口 IP / 应用状态 / 443 通道 |
| `status` | 单行状态：代理可达性、协议、出口 IP、进程与隧道 |
| `ip` / `port` | 出口 IP 与区域限制识别 / 端口协议探测 |
| `gemini-sni [status\|install\|enable\|disable\|uninstall]` | 可选 443 OAuth 透传（启用前会检查 443 是否被占用） |
| `tunnel [list\|start\|stop\|restart\|ensure\|status\|check] [id ...]` | 多服务器 SSH 隧道：反向代理 + 远端代理注入 |
| `tunnel remote [install\|uninstall\|status] [id ...]` | 远端 `~/.profile` 标记块（幂等、可回滚） |
| `tunnel keygen [id]` | 生成/复用 ed25519 密钥 |
| `config [path\|show\|edit]` / `paths` | 配置与路径 |

环境变量：`AGP_CONFIG`、`AGP_DRY_RUN=1`、`AGP_NO_INSTANCE_WARN=1`、`AGP_FORCE_STOP=1`、`AGP_UPDATE_REPO`。

## 配置

配置文件在用户目录（不在仓库里）：`~/Library/Application Support/AntigravityProxy/config.json`。

```json
{
  "proxy": { "host": "127.0.0.1", "port": 7897, "type": "auto" },
  "targets": { "desktop": true, "gemini": true },
  "routing": { "disable_quic": true, "bypass_hosts": ["localhost", "127.0.0.1", "*.local"] },
  "tunnels": [
    { "id": "default", "name": "Lab VM", "host": "remote.example.com", "port": 22,
      "user": "you", "remote_forward_port": 7897, "local_proxy_port": 7897, "auto_reconnect": true }
  ],
  "ui": { "disclaimer_accepted": true }
}
```

- `type: auto` 自动探测协议；混合端口时 Chromium 侧用 SOCKS5（远端 DNS），环境变量侧用 HTTP；
- `port: 0` 表示全部直连；
- 完整字段见 [docs/configuration.md](<docs/configuration.md>)。

## 免责声明（重要）

> 本工具仅用于在你自己的设备上为 AI 桌面应用配置本地代理与远端 SSH 隧道：不提供代理线路，不修改应用本体。使用造成的后果（账号、合规、网络与数据风险）由你自行承担。
>
> **443 端口与管理员授权**：Gemini 的 OAuth 443 透传通道需要写 `/etc/hosts` 回环映射、在 `/usr/local/lib/agp` 安装助手、写入 `/etc/sudoers.d` 白名单；启用时系统会要求你**输入管理员密码**。是否执行及由此产生的一切后果由你自行决定并承担；如不接受，请不要启用该通道。
>
> 请遵守所在地区法律法规与 Antigravity / Gemini / Google 的服务条款。本软件按 BSD-2-Clause「按原样」提供，不附带任何担保。

## 已知边界

- **WKWebView 内容**：Gemini 内的 WKWebView 流量按 macOS 系统代理走，环境变量与注入都到不了 WebContent 进程；核心 AI 请求（原生 gRPC/HTTP2）不受影响。
- **Antigravity 后端插件隧道与 MCP 流量（重要）**：
  - Antigravity 的托管鉴权插件 CLI（如 `gdrive`、`gdocs`、`gslides` 等）通过内置本地鉴权隧道转发请求，该后端在本地解析域名后直接发起底层 `dial tcp <IP>:443` 连接，**既不读取 `HTTP_PROXY`/`HTTPS_PROXY` 环境变量，也不读取 macOS 系统代理**；部分本地 `stdio` MCP 运行时（如 Node `fetch`/`undici` 未设置 `NODE_USE_ENV_PROXY=1` 时）同样默认忽略环境变量代理。
  - 由于 macOS 启用了 SIP + Hardened Runtime，本工具坚持**零注入、不重签名应用包**原则，无法在进程内拦截此类底层直连。
  - **用户侧应对方式**：在本地代理软件（如 Clash Verge / sing-box / Mihomo）开启 **TUN 模式 + 规则分流（Rule）**（国内与局域网流量仍直连，仅命中 Google/海外规则的流量经虚拟网卡走代理，与 `Antigravity Proxy` 共存无冲突）；或使用 Proxifier / Surge 增强模式按进程名仅转发 Antigravity 进程树至本地代理端口。详见 [docs/how-it-works.md](<docs/how-it-works.md>) 与 [docs/troubleshooting.md](<docs/troubleshooting.md>)。
- **Chromium 侧 SOCKS5 认证**：`--proxy-server` 不支持带账号密码的 SOCKS5；环境变量链路支持认证。
- **远端 SSH 隧道**：只绑定远端回环，不暴露到服务器所在网络；远端的代理环境写在 `~/.profile` 标记块中，可精确移除。详见 [docs/remote-ssh.md](<docs/remote-ssh.md>)。
- **日志**：`~/Library/Application Support/AntigravityProxy/logs/`，只记录决策与探测，不含凭据。

## 致谢与引用

本项目是从零实现的 macOS 版本，业务目标与若干设计取舍参考了以下开源项目：

| 项目 | 关系 |
|---|---|
| [yuaotian/antigravity-proxy](https://github.com/yuaotian/antigravity-proxy) | Windows 原版（DLL 侧载 + MinHook + FakeIP），本项目的功能对标与灵感来源 |
| [OpsinTech/AntigravityProxyLauncher](https://github.com/OpsinTech/AntigravityProxyLauncher) | 目标集与稳定性实践参考（应用启动策略、代理保持思路） |

也感谢 Apple 的 SwiftUI / AppKit（GUI 与菜单栏）与 OpenSSH（隧道）。

## 许可证

BSD-2-Clause。见 [LICENSE](<LICENSE>)。第三方项目版权归其作者所有。

## 更多文档

| 文档 | 内容 |
|---|---|
| [docs/how-it-works.md](<docs/how-it-works.md>) | 原理、代理通道、更新看护与边界 |
| [docs/install.md](<docs/install.md>) | 安装、卸载与打包发布 |
| [docs/configuration.md](<docs/configuration.md>) | 全部配置字段 |
| [docs/remote-ssh.md](<docs/remote-ssh.md>) | 远端 SSH 隧道与多服务器 |
| [docs/troubleshooting.md](<docs/troubleshooting.md>) | 排障速查 |

