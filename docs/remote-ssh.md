# 远端 SSH 隧道（Remote Antigravity，多服务器）

## 为什么需要它

Antigravity / Gemini 用 **Remote-SSH** 连服务器时，会在远端拉起一个 hub 版 language_server
（如 ~/.antigravity-hub-server/bin/<ver>/language_server）。AI 请求由**远端**这个进程发出，
它默认直连 Google：

    远端 language_server ──直连──> 142.250.x.x:443   （出口 = 服务器所在网络，如校园网/CN）

于是会出现两类失败：

| 现象 | 原因 |
| --- | --- |
| Post "https://oauth2.googleapis.com/token": EOF | 远端直连 Google 被阻断/超时 |
| 400 ... User location is not supported for the API use | 远端出口地区不被服务接受 |

本功能用**反向 SSH 转发**把 Mac 上的本地代理暴露到远端回环，再给远端会话注入代理环境变量：

    远端 language_server ──http://127.0.0.1:7897──> SSH 反向隧道 ──> 本机 Clash ──> Google

只监听远端回环（-R 127.0.0.1:...），不会把代理暴露到服务器所在网络。

## 多服务器：同时接管

每条隧道是一个**独立的 ssh 连接**（独立 ControlPath、独立 id），互不影响，可以同时在线：

- 远端的反向端口都绑各自服务器的 127.0.0.1（默认 7897），不同服务器之间不冲突；
- 本机侧没有额外监听端口（反向转发不需要本地端口），所以加多少服务器都不会占本地端口；
- 每个远端的 ~/.profile 各自注入各自的代理块，互不干扰；

CLI 默认操作**全部隧道**，也可以按 id 精确操作：

    antigravity-proxy tunnel list                 # 列出全部（含在线状态）
    antigravity-proxy tunnel start                # 启动全部
    antigravity-proxy tunnel start lab-a          # 只启动 lab-a
    antigravity-proxy tunnel stop --all           # 停止全部
    antigravity-proxy tunnel check lab-b          # 只自检 lab-b

> 隧道与 RStudio 转发无关：它只负责“远端 AI 出网”。需要 RStudio 时请单独 ssh -L。

## 快速开始（单条）

    # 1) 一次性：生成密钥（无则生成 ed25519）并安装到远端
    antigravity-proxy tunnel keygen            # 输出 KEY=<私钥路径>
    ssh-copy-id -i ~/.ssh/id_ed25519.pub -p 6258 yuchenxu@remote.example.com
    ssh -p 6258 yuchenxu@remote.example.com true    # 应无密码直接成功

    # 2) 启动全部隧道
    antigravity-proxy tunnel start

    # 3) 给远端注入代理环境（写 ~/.profile 标记块）
    antigravity-proxy tunnel remote install

    # 4) 在 Antigravity 里断开并重连远端，让新的登录 shell 生效
    #    然后远端确认：
    #    tr '\0' '\n' < /proc/$(pgrep -f bin/language_server | head -1)/environ | grep -i proxy

    # 5) 自检（逐条）
    antigravity-proxy tunnel check

## 配置密钥（GUI 与 CLI）

- GUI：点行内「配置密钥」→ 先自动执行 tunnel keygen（本机无密钥时生成 ~/.ssh/id_ed25519），
  再打开 Terminal 执行 ssh-copy-id -i <公钥> -p <端口> <用户>@<服务器>；密码只在终端输入。
- CLI：tunnel keygen [id] 后手动 ssh-copy-id；tunnel ssh-check [id] 可验证免密是否可用。
- 注意：ssh-copy-id 不带 -i 时会扫描 ~/.ssh 下的身份文件，若本机没有任何密钥会报
  “No identities found”；按上面的流程先 keygen 即可。
- osascript 打开 Terminal 成功时也会打印 “tab 1 of window id …”，GUI 以退出码判断成败，不再误报。

## 添加一台新服务器

GUI：点「添加 SSH 隧道」→ 填服务器 / 端口 / 用户 → 勾选启用与自动重连 → 保存 → 启动 → 注入远端环境。

或直接编辑 etc/config.json 的 tunnels 数组：

    "tunnels": [
      {"id":"default","name":"实验室 VM","enabled":true,"host":"remote.example.com","port":6258,
       "user":"yuchenxu","identity_file":"","remote_forward_port":7897,"local_proxy_port":7897,
       "keepalive_seconds":30,"control_persist":"12h","auto_reconnect":true},
      {"id":"t2","name":"GPU 机","enabled":true,"host":"10.0.0.12","port":22,
       "user":"alice","identity_file":"~/.ssh/id_gpu","remote_forward_port":7897,
       "local_proxy_port":7897,"keepalive_seconds":30,"control_persist":"12h","auto_reconnect":true}
    ]

## 字段

| 字段 | 默认 | 说明 |
| --- | --- | --- |
| id | 自动 | 隧道标识，CLI 用它精确选择 |
| name | 空 | 显示名（可选） |
| enabled | true | **已废弃**：默认集合=全部隧道，仅为兼容保留 |
| host / port / user | — | 服务器地址、SSH 端口、用户名 |
| identity_file | 空 | 私钥路径；空＝用默认密钥 |
| remote_forward_port | 7897 | 远端回环监听端口（代理入口） |
| local_proxy_port | 7897 | 本机代理端口（Clash） |
| keepalive_seconds | 30 | ServerAliveInterval |
| control_persist | 12h | SSH ControlMaster 复用时长 |
| auto_reconnect | true | 仅对本次会话手动启动过的隧道生效：离线时自动重连（打开应用不会自动连接；已挂起的除外） |

## 命令

    tunnel list [--json]                      列出隧道
    tunnel start|stop|restart|check [id ...]  操作（默认全部隧道）
    tunnel ensure [id ...]                    幂等：离线才拉起
    tunnel status [--json] [id]               JSON（无 id = 聚合数组）
    tunnel ssh-check [id]                     检测免密登录
    tunnel remote install|uninstall|status [id ...]   远端 ~/.profile 代理块

## 停止 = 挂起（不会再被自动拉起）

tunnel stop <id> 之后该隧道被记为“已暂停”（状态文件 var/state/tunnel-paused），
tunnel ensure（GUI 每 30 秒）会跳过它；再执行 tunnel start <id> 即清除标记。
因此“停止”是可信的，而“自动重连”只负责非人为掉线（休眠 / 换网 / 服务器重启 / sshd 会话被清理），
并且仅在本次会话手动启动过之后生效——**打开应用时默认是断开的**。

tunnel list 的状态列因此有三种：在线 / 已暂停 / 未运行。

## 安全边界

- 反向转发只绑定远端 127.0.0.1，不设 GatewayPorts；
- 注入远端的只是 ~/.profile 里带首尾标记的一段，tunnel remote uninstall 精确删除；
- 不写系统代理、不改 /etc、不需要管理员权限；
- 凭据/密码永远不经过 GUI 或日志，认证一律用 SSH 密钥。

## 排障

| 现象 | 处理 |
| --- | --- |
| Permission denied (publickey,password) | 先 ssh-copy-id；GUI 提供「配置 SSH 密钥」入口 |
| ExitOnForwardFailure | 远端该端口被占用：改 remote_forward_port |
| 自检第 3 步失败 | 本机代理没开，或 local_proxy_port 不对 |
| 远端 AI 仍报地区限制 | 检查 Clash 节点地区；机房 IP 常被拒，优先住宅节点 |
| 隧道总掉线 | 检查 Mac 是否休眠/换网；GUI 开着时每 30 秒自动重建，日志见 var/log/agp-YYYYMMDD.log |
| 某台服务器不通 | tunnel check <id> 单独排查，互不影响其他隧道 |
