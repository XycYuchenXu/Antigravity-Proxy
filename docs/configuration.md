# 配置说明

配置文件位置（按优先级）：
1. 环境变量 `AGP_CONFIG` 指定的路径；
2. 项目内 `etc/config.json`（默认，首次运行自动从 `config.example.json` 生成）；

修改后重新 `launch` 生效；`bin/antigravity-proxy config edit` 会调用 $EDITOR 打开。

## 字段

### proxy（必需）

| 字段 | 默认 | 说明 |
|---|---|---|
| `host` | `127.0.0.1` | 本地代理地址 |
| `port` | `7890` | 本地代理端口；**`0` 表示全部直连**（对应原版语义） |
| `type` | `auto` | `auto\|socks5\|http\|mixed`；`auto` 会自动探测端口实际协议并提示不一致 |
| `username` / `password` | 空 | 代理认证；仅对环境变量链路（Node/gRPC/Gemini 原生栈）生效，Chromium 的 `--proxy-server` 不支持 SOCKS5 认证（见 README 已知限制） |

### routing

| 字段 | 默认 | 说明 |
|---|---|---|
| `bypass_hosts` | 常见本机/内网段 | 同时用于 Chromium `--proxy-bypass-list` 与 `NO_PROXY`；支持通配（`*.local`）与 CIDR（`10.0.0.0/8`） |
| `disable_quic` | `true` | 注入 `--disable-quic`，让 HTTP3/QUIC 回落 TCP 以免绕过代理（对应原版 udp 策略） |

### targets

| 字段 | 默认 | 说明 |
|---|---|---|
| `desktop` | `true` | 允许代理启动 Antigravity 桌面版 |
| `gemini` | `true` | 允许代理启动 Gemini 桌面版 |

### launch

| 字段 | 默认 | 说明 |
|---|---|---|
| `prefer` | `auto` | `launch` 不带参数时的选择：`auto\|desktop\|gemini` |
| `extra_flags` | `[]` | 附加 Chromium 启动参数（字符串数组） |
| `extra_env` | `{}` | 附加环境变量（键值对象） |
| `direct_fallback` | `false` | 代理不可达时是否降级为直连启动（默认报错退出） |
| `keychain_flags` | `true` | 为 Antigravity 注入 `--use-mock-keychain --password-store=basic` 避免钥匙串弹窗 |
| `disable_updater` | `false` | 是否禁用 Antigravity 内置更新器（默认关闭，配合看护器实现更新后自动保持代理） |
| `update_watchdog` | `true` | 是否在 `launch` 后派生更新重启看护器，避免应用自重启后丢失代理 |
| `update_watchdog_grace` | `120` | 原进程退出后观察继承者重启的窗口秒数 |

### logging / ui

- `logging.level`：`info`；日志写在 `var/log/agp-YYYYMMDD.log`。
- `ui.language`：预留字段（当前输出为中文）。

### tunnels（可选，远端 SSH 隧道，可多条）

用于 Remote-SSH 场景：把本机代理反向转发给远端服务器（远端 Antigravity 的 language_server 走本机代理出网）。
数组中每条是**独立**的 SSH 连接，可同时在线。与 RStudio 转发无关。
完整说明见 [remote-ssh.md](<remote-ssh.md>)。

| 字段 | 默认 | 说明 |
| --- | --- | --- |
| `id` | 自动 | 隧道标识，CLI 用它精确选择（如 `tunnel start lab-a`） |
| `name` | 空 | 显示名（可选） |
| `enabled` | true | **已废弃**：默认操作集合现在包含全部隧道；字段仅为向后兼容保留 |
| `host` / `port` / `user` | — | 服务器地址、SSH 端口、用户名 |
| `identity_file` | 空 | 私钥路径，空＝默认密钥 |
| `remote_forward_port` | 7897 | 远端回环监听端口（代理入口） |
| `local_proxy_port` | 7897 | 本机代理端口 |
| `keepalive_seconds` | 30 | `ServerAliveInterval` |
| `control_persist` | 12h | SSH 复用时长 |
| `auto_reconnect` | true | GUI 发现离线时自动 `tunnel ensure`（已挂起的除外） |

旧版的单条 `remote_ssh` 对象仍会被自动识别为一条 id=`default` 的隧道。

## 示例：只代理 Gemini，Antigravity 直连

```json
{
  "targets": { "desktop": false, "gemini": true }
}
```

## 示例： Clash Verge 混合端口（推荐）

```json
{
  "proxy": { "host": "127.0.0.1", "port": 7897, "type": "auto" }
}
```

`type: auto` + 混合端口时，Chromium 侧自动用 socks5（远端 DNS），环境变量侧自动用 http —— 两侧各取最优。
