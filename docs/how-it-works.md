# 工作原理

本文解释这个工具如何在不注入代码、不修改系统、不需要管理员权限的前提下，
让 Antigravity 桌面版与 Gemini 桌面版的流量走本地代理——以及为什么它由"两条通道"
组成，而不是一套通吃的钩子。

## 1. 要解决的问题

Windows 上的同类工具（yuaotian/antigravity-proxy）通过向目标进程注入 DLL 并挂钩
Winsock 的 `connect / getaddrinfo` 等函数，把 Antigravity 的新建连接改道到本地
SOCKS5/HTTP 代理，实现"只代理这个应用、免 TUN、免管理员"。把同一目标搬到 macOS，
会遇到三道系统层面的墙：

1. **代码签名与 Hardened Runtime**：两个应用实测均为 hardened runtime
   （`codesign -dv` 显示 `flags=0x10000(runtime)`，签名方 Google）。macOS 对这类进程
   静默剥掉 `DYLD_INSERT_LIBRARIES`，dyld interpose 方案必须先复制应用并 ad-hoc 重签名
   才能注入——这会破坏"零修改应用包、可完全还原"的前提。
2. **没有 DLL 侧载路径**：macOS 不按"应用目录优先"解析系统库，Windows 的 `version.dll`
   补丁机制在 macOS 没有对应物。
3. **每应用流量隔离没有系统级开关**：macOS 的系统代理是全局的；PF 防火墙规则不能按应用生效。

## 2. 可用的杠杆：两个应用各自官方支持的代理入口

放弃注入后，剩下的杠杆是应用自身暴露的代理配置面。这两个应用架构不同，入口也不同：

**Antigravity 是 Electron 应用**。Chromium 网络栈（WebView、插件市场、更新、Electron net 模块）
由启动参数 `--proxy-server=socks5://127.0.0.1:7897` 控制，支持 `--proxy-bypass-list` 指定绕过；
而 Electron 的 Node 侧（主进程 JS、扩展宿主、以及它拉起的原生子进程）不读这个参数，
改由 `HTTP_PROXY / HTTPS_PROXY / ALL_PROXY / NO_PROXY / grpc_proxy` 环境变量覆盖。
两个入口的覆盖面互不重叠，所以 Electron 目标**两个都要设**。

**Gemini 是原生 Swift 应用**（非 Chromium，`--proxy-server` 无效），且本工具严格遵守**不复制、不重签名、不修改原应用包**的原则，始终直接启动 `/Applications/Gemini.app`。其内部包含两套网络栈：
1. **模型列表与对话接口（`GRPC2ClientProviderImpl` -> `SwiftNIO / NIOTransportServices`）**：基于 Apple `Network.framework`，在开启 rule-based system proxy 时会自动走系统代理；
2. **OAuth 登录换票与 Token 刷新（`ArgoLib / curl_api.cc`）**：内置 `libcurl` 在 macOS 上因 `proxy_resolver_` 为空，每次请求都会显式设置 `CURLOPT_NOPROXY = "*"`，导致忽略环境变量与系统代理并直连 Google IP 超时（因为原应用包开启 Hardened Runtime，macOS 会剥离 `DYLD_INSERT_LIBRARIES`，故仅靠应用层环境变量无法拦截该模块）。

为此，项目提供了一个**可选、随时可开关且不修改原应用包**的「Gemini OAuth 443 通道」（`gemini-sni`）：
- 仅在用户首次点击 GUI「授权并开启」时经系统弹窗将两个极简原生 Swift 二进制（`agp-sni-helper`、`agp-sni-proxy`）以 `root:wheel` 冻结安装到 `/usr/local/lib/agp/`，并通过 `visudo -cf` 校验写入仅限 `enable / disable / status / uninstall` 四个无参命令的 `/etc/sudoers.d/agp-gemini-sni`；
- 以后 GUI 开关切换与撤销全部通过 `sudo -n` **免密完成**：开启时在 `lo0` 挂载独立回环别名 `127.88.43.1`（不占 `127.0.0.1:443`）、启动 `agp-sni-proxy` 绑定 `127.88.43.1:443` 与 `[::1]:443` 后立即降权到 `nobody`，并将 `www.googleapis.com` 与 `oauth2.googleapis.com`（IPv4 + IPv6）原子写入 `/etc/hosts` 标记块；透传器只读取 TLS ClientHello 明文 SNI（不解密 TLS、不安装任何证书），经 HTTP `CONNECT` / SOCKS5 转发到本地代理端口；
- 关闭或退出 GUI 时自动先撤 `/etc/hosts` 再停透传器与卸载别名；启动时若发现断电/崩溃导致的孤儿 hosts 块也会自动或一键还原；点「撤销授权」或 `scripts/uninstall.sh` 会彻底删除 sudoers 与 `/usr/local/lib/agp/`。

**子进程继承**把两条路缝合成完整的进程树覆盖：从本工具启动的应用，其拉起的一切子进程
自动继承环境变量。以 Antigravity 为例，它的 agent 后端 `language_server` 是 Go 程序
（Go 的 net/http 与 gRPC 原生读取 `HTTPS_PROXY`），被 Electron 主进程拉起时自动带上代理配置
——这正是 Windows 版用 `CreateProcess` 钩子做"子进程注入"所达到的效果，在 macOS 上
由进程环境继承零成本完成。

> 注：新版 Antigravity 桌面版已原生支持免 TUN 代理，v2.0.0 起本工具不再接管 Antigravity 桌面端启动，仅保留 **Gemini 桌面版代理 + OAuth 443 通道 + Remote-SSH 远端隧道**。

## 3. 启动时的完整决策链

```bin/antigravity-proxy launch <target>
 ├─ 读取 etc/config.json（host/port/type，port=0 表示全部直连）
 ├─ 探测代理端口：TCP 可达 → SOCKS5 握手 → HTTP 语义 → 判定 socks5/http/mixed
 │    └─ 不可达 → 报错退出（或按 direct_fallback 直连兜底）
 ├─ Chromium 目标（Antigravity）：
 │    --proxy-server=<scheme>://host:port
 │    --proxy-bypass-list=<本机/内网绕过列表>
 │    --disable-quic          ← HTTP3/QUIC 走 UDP 会绕过代理，禁用后回落 TCP
 │    --use-mock-keychain --password-store=basic   ← 避免钥匙串弹窗（参考项目实践）
 │    可选环境变量（disable_updater=true 时）：ELECTRON_NO_UPDATER=1 SUDisableAutomaticChecks=YES
 ├─ Gemini / 所有目标：
 │    HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY（含小写）+ grpc_proxy
 ├─ 环境净化：剥离 ELECTRON_RUN_AS_NODE / NODE_OPTIONS
 │    （终端自动化环境常泄漏 ELECTRON_RUN_AS_NODE=1，会让 Electron 以 Node 模式启动：
 │      表现为报 "bad option: --proxy-server=..." 或无参秒退——已在本机实测确认）
 ├─ 单实例检查：已有实例在跑则提醒退出（Electron 单实例会唤起旧窗口）
 └─ exec env <变量> <应用可执行文件> <参数>
```

协议选择的细节：`type: auto` 时，Chromium 参数侧优先 `socks5://`——Chromium 对 SOCKS5
默认在代理端做 DNS 解析，域名不落本地，等效 Windows 版 FakeIP 机制的防泄漏目标；
环境变量侧在混合端口下用 `http://`——Go/gRPC/Node 生态对 HTTP 代理的兼容性最好。

## 4. 本机实测记录（验证方法与结果）

- **环境变量注入**：`ps -E -p <gemini_pid>` 确认 `HTTPS_PROXY/ALL_PROXY/NO_PROXY/grpc_proxy`
  已注入且 `ELECTRON_RUN_AS_NODE` 已剥离；
- **流量走向**：`lsof` 显示 Antigravity 的 `language_server` 存在
  `127.0.0.1:xxxxx -> 127.0.0.1:7897` 的 ESTABLISHED 连接，主进程树无直连外网的
  ESTABLISHED 连接（无泄漏）；
- **故障判别**：代理节点宕机时端口握手仍成功但数据不通，doctor 据此区分
  "TCP 不可达"（节点没开/端口错）与"代理会话异常"（节点故障/规则拦截）两种状态，
  并用经代理访问 `generativelanguage.googleapis.com` 的响应体识别"区域受限"。

## 5. 终端脱离与 GUI 架构

**终端脱离与进程组隔离**：`launch` 默认通过 `/usr/bin/open -n -a ... --env ... --stdout ... --stderr ... --args ...`
经 LaunchServices 拉起目标应用，并为 `update-watchdog.sh` 与长驻 SSH 隧道使用 `launchctl submit`
交由 `launchd` 独立托管。这样目标应用、看护器与隧道各自拥有独立的 macOS Process Coalition，
GUI 退出或应用内更新重启后不会因仍有存活子进程而把旧版留在 Dock（`exited-with-subordinates`）。
应用输出重定向到 `~/Library/Application Support/AntigravityProxy/logs/app-<时间戳>-<目标>.log`，
脚本立即返回 pid 并退出；需要观察应用实时输出时用 `AGP_FOREGROUND=1` 前台运行。

**GUI 架构**：GUI（SwiftUI 编译产物；本地构建到 $TMPDIR/agp-build，安装后位于 /Applications）不重新实现任何业务逻辑，
全部操作通过调用 bin/antigravity-proxy 的子命令完成——launch / stop / doctor / status /
config。这保证 GUI 与命令行行为永远一致（单一逻辑源），也让"GUI 为主、CLI 兼容"天然成立。
GUI 运行时按「环境变量 `AGP_ROOT` > 本机安装树
(`~/Library/Application Support/AntigravityProxy/app`) > 构建时烘焙的项目目录」解析引擎位置；
安装脚本会把运行期文件复制到安装树，因此安装后项目目录可移动或删除。

## 6. 与参考项目的关系

Windows 原版（yuaotian/antigravity-proxy）是"DLL 侧载 + MinHook 钩子 + FakeIP + SOCKS5 隧道"；
macOS 上的参考项目（OpsinTech/AntigravityProxyLauncher）把同一套钩子思路搬到了 macOS
（dyld interpose `connect/getaddrinfo` + shm 共享 FakeIP + 内联 SOCKS5），为此它需要复制
应用包并 ad-hoc 重签名，并维护"更新后修复"流程。本项目在"零修改"约束下用应用官方支持的
代理入口 + 环境变量继承达成同等业务效果，用更少的机制覆盖同样的流量面，且天然免疫应用更新。

## 7. 应用更新的代理保持策略

问题：应用经本工具以代理模式启动后，用户在应用内"检查更新"并安装，更新器会重启应用。
重启若由应用自己发起（LaunchServices / 私有更新器），新实例不会继承代理环境——代理丢失。

两个候选方案的分析：

方案一（看护纠偏，已实现）：launch 时随应用派生一个看护进程（update-watchdog.sh），
等待应用退出后，在 120 秒窗口内监测"继承者"：新实例若未携带代理环境变量（ps -E 验证），
立即结束它并经本工具重新以代理模式启动（此时安装的新版本即生效）。看护器按应用会话
存活，用户经 stop 主动退出则不纠偏（stop 写入标记文件）。实测覆盖：electron-updater、
Sparkle、应用私有更新器、任何 LaunchServices 重启路径——因为纠偏发生在新实例启动之后，
不依赖对更新器内部机制的理解。

关于"检查应用更新"的集成：早期版本在 GUI 里集成过 update check/apply（解析各应用更新源）。
实测 Antigravity 的 electron-updater generic 源对外返回 404（真实地址大概率在运行时注入），
Gemini 是 Google 私有更新机制、无可公开查询的源；逆向私有 API 脆弱且易随版本失效。既然看护器
已能在任何重启路径后自动恢复代理，**该集成已整体移除**（CLI 的 `update` 命令与 GUI 的更新卡片
一并删除，避免维护一条不可靠的更新解析链路）。应用内更新保持默认可用（`disable_updater` 默认 false）。

## 8. 共同边界（诚实声明）

- **WKWebView 内容**：Gemini 内含 WKWebView 视图（CodeMode/Canvas 等，二进制中有 59 处
  WKWebView 符号）。WKWebView 的网络发生在系统派生的 WebContent 进程里，按 macOS **系统
  代理设置**走——环境变量够不到它，代码注入同样够不到（环境会被净化、二进制受平台签名保护）。
  这部分流量的唯一无注入杠杆是系统代理或 TUN，属于两类方案的共同边界。核心 AI 请求
  （原生 gRPC/HTTP2）不受影响。
- **Chromium 侧 SOCKS5 认证**：`--proxy-server` 不支持账号密码，本地代理请用无认证端口；
  环境变量链路支持认证。
- **UDP**：禁用 QUIC 后，应用不会尝试 HTTP3；若未来出现必须走 QUIC 的功能，会退化为
  不可用而非泄漏（fail-closed）。
- **Antigravity 后端插件隧道与 MCP 生态**：Antigravity 插件生态包含三类不同的网络路径，仅靠环境变量与系统代理无法 100% 覆盖：

  | 插件后端类型 | 典型代表 | 读 macOS 系统代理 | 读 `HTTP(S)_PROXY` 环境变量 | 现状说明 |
  |---|---|---|---|---|
  | 托管鉴权 CLI 隧道 | `gdrive` / `gdocs` / `gslides` 等 | 否 | 否（底层直连 `dial tcp`） | 凭据隔离设计下请求经内置本地隧道转发，后端本地解析域名后直接 `net.Dial` 目标 IP:443（常见报错 `Backend error: dial tcp <IP>:443: i/o timeout`）；仅关闭 IPv6 仍会在 IPv4 直连超时 |
  | 本地 `stdio` MCP / 脚本 | Node / Python / Go / Rust 子进程 | 基本否 | 视运行时而定 | Python `requests` 会读取；Node `undici`/`fetch` 默认不读（需 `NODE_USE_ENV_PROXY=1` 或显式 `ProxyAgent`） |
  | 远程 HTTPS MCP / OAuth 刷新 | 宿主直连远端 MCP | Electron 栈读，原生后端常不读 | 视宿主实现而定 | 同样可能出现主界面通、部分插件超时 |

  此外，Antigravity 官方文档中的 `sandboxProxy` 仅控制 CLI 终端沙箱，不作用于桌面端插件 OAuth 隧道；macOS 的 SIP + Hardened Runtime 也阻止了不改包前提下的 `DYLD_INSERT_LIBRARIES` `connect()` 拦截。用户侧如需覆盖此类流量，可在本地代理软件开启 **TUN 模式 + 规则分流（Rule）**（与本工具共存无冲突，同时解决本地 DNS 污染与 IPv6 超时），或使用 **Proxifier / Surge 增强模式（`PROCESS-NAME`）** 对 Antigravity 进程树做按进程透明代理。
