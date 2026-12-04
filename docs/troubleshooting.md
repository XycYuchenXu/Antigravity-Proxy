# 排障手册（对应原版 troubleshooting.md / doctor.md）

先跑 `bin/antigravity-proxy doctor`，它做的是只读体检并给出结论。

## 症状速查

### 1. "代理 x.x 不可达" / doctor 第 5 步失败

- 代理软件没开，或端口填错：确认 Clash/V2Ray/sing-box 等正在运行；
- `bin/antigravity-proxy port` 会自动探测端口协议；配置的 `proxy.type` 与实际协议不符会明确提示；
- 常见端口：Clash 系 7890/7897（mixed），V2Ray 10808/1080，Surge 6152/6153。

### 2. 启动了但还是没走代理

- **最常见**：之前已开着 Antigravity（无代理实例）。Electron 单实例：新启动只会唤起旧窗口。
  请 **Cmd+Q 完全退出** 后用本工具重新启动；doctor/status 会检测并提醒；
- 确认是从本工具启动的（launch / 双击 dist 里的 App），而不是点原图标；
- 验证方法：启动后运行 `bin/antigravity-proxy ip`，把看到的出口 IP 与 Antigravity 里的网络请求对照。

### 3. "Agent execution terminated due to error" / "User location is not supported"

出口 IP 不被 Gemini 服务端接受（机房/托管 IP 常见）。`bin/antigravity-proxy ip` 的
Gemini API 一栏若显示"区域受限"，请更换为家宽类型的节点（与原版 agent-ip-diagnosis 结论一致）。

### 4. 双击 "Antigravity Proxy.app" 没反应

- 终端手动执行看输出：`"/Applications/Antigravity Proxy.app/Contents/MacOS/AntigravityProxy"`；
- 若提示已损坏/无法验证：`xattr -dr com.apple.quarantine "/Applications/Antigravity Proxy.app"`
  （仅当项目文件来自压缩包下载时需要；本机生成的文件无隔离属性）；
- 配置错误或参数异常时，也可用命令行 `bin/antigravity-proxy doctor` 看错误信息。

### 5. Gemini 桌面版一直转圈 / 网页授权完无响应

- **原因**：原版 `/Applications/Gemini.app` 内置的 `ArgoLib/curl_api.cc` 硬编码 `CURLOPT_NOPROXY="*"` 忽略环境变量与系统代理，且 Hardened Runtime 阻止对原应用包做 `DYLD_INSERT_LIBRARIES` 注入；
- **当前边界**：本工具始终只启动原版 `/Applications/Gemini.app`（绝不复制或重签名应用包）。在不开 TUN、也不改原版应用包的前提下，`ArgoLib` 的 OAuth 换票/刷新直连无法在进程内部拦截，必须在更底层（如网关/路由/hosts+SNI 转发层或定向分流 TUN）接管对应流量。

### 6. Antigravity 插件（如 `gdrive` / `gdocs` / `gslides`）卡住或报 `502 i/o timeout`

- **现象**：主界面对话、`curl` 与普通终端命令均正常走代理，但使用 `gdrive` 等托管鉴权插件时一直卡住，最终报 `Backend error: dial tcp <IP>:443: i/o timeout (tunnel www.googleapis.com:443)`（IPv6 或 IPv4 均可能超时），或部分本地 MCP 插件超时。
- **原因**：托管鉴权插件的后端隧道直接调用底层 `net.Dial` 直连解析后的目标 IP:443，既不读取 `HTTP(S)_PROXY` 环境变量，也不读取 macOS 系统代理（把 IPv6 改为“仅本地链接”只会回退为 IPv4 直连超时）；部分本地 `stdio` MCP 运行时（如 Node 默认 `fetch`/`undici`）也默认忽略环境变量代理。
- **处理**：
  1. **推荐（TUN + 规则模式）**：在本地代理软件（如 Clash Verge / Mihomo / sing-box）开启 **TUN 模式** 并保持 **Rule（规则分流）**，国内与局域网流量仍直连，仅命中 Google/海外规则的直连流量经虚拟网卡走代理，与 `Antigravity Proxy` 共存无冲突；
  2. **不想开启全局 TUN**：使用 **Proxifier** 或 **Surge**（增强模式 + `PROCESS-NAME` 规则）仅将 Antigravity 进程树透明转发至本地代理端口（如 `127.0.0.1:7897`）；
  3. **部分 Node `stdio` MCP 补充**：若仅因 Node `fetch`/`undici` 未读环境变量导致超时，可在配置 `launch.extra_env` 中增加 `"NODE_USE_ENV_PROXY": "1"` 尝试缓解（但无法修复上述 Go 底层 `dial tcp` 隧道）。

### 7. 日志

`var/log/agp-YYYYMMDD.log`。
日志只记录启动决策与端口探测，不包含账号密码。

## 与原版错误码对照

| 原版（Windows） | 本项目对应 |
|---|---|
| 代理 7890 不可达（状态栏） | doctor [5/6] / status "不可达" |
| 代理补丁缺失 | 不存在（不改应用包） |
| 代理 · 待重启 | "检测到 N 个 Antigravity 进程正在运行" 提醒 |
| 198.18.x.x（FakeIP）报错 | 不会出现（无 FakeIP；DNS 由代理端解析） |
| doctor 探测端口协议 | `bin/antigravity-proxy port`（含协议不符提示） |
