# 安装到本机与完全还原

本文说明把本工具从"项目目录内使用"升级为"安装到本机"的两种方式、每一步会写入哪里、
以及卸载时如何逐项还原。**安装是可选的**：不安装时一切功能照常（直接运行 `bin/antigravity-proxy`
或双击 `dist/` 下的启动器）。

## 设计原则（为什么卸载必然可还原）

1. **引擎与入口分离**：所有逻辑（脚本、GUI 二进制、配置、日志）的"引擎"只存在于项目目录内；
   "安装到本机"仅仅是复制**入口**（App 副本、命令符号链接）与**用户配置**。卸载 = 删除这些入口与配置。
2. **只写用户域，零系统修改**：安装目标只有 `~/Applications`、`~/.local/bin`、
   `~/Library/Application Support/AntigravityProxy/` 三个用户级位置。绝不写入
   `/Library`、`/Applications`（需管理员且非必要）、launchd/LaunchAgents、内核扩展；
   绝不修改 Antigravity/Gemini 应用包；绝不修改 shell 配置文件（`~/.zshrc` 等）——
   PATH 提示只打印文字，由用户自行决定是否添加，因此卸载后无任何 shell 残留。
3. **清单驱动还原**：`--user` 安装把每一条写入路径记录到
   `~/Library/Application Support/AntigravityProxy/.agp-manifest.txt`；
   `scripts/uninstall.sh` 先按清单逐条删除（删除前校验路径必须在白名单根内），
   再做标准位置兜底清理，最后校验无残留。

## 两种安装模式

安装前会打印**免责声明**，需输入 `yes` 明确同意；脚本化安装请加 `--yes`。
首次打开 GUI 时也会弹出同一份声明，同意后写入 `ui.disclaimer_accepted`。

### 模式一：隔离安装（默认，推荐先体验）

```bash
./scripts/install.sh
```

构建产物（位于临时目录，项目内不保存 .app）：

| 路径 | 内容 |
|---|---|
| `$TMPDIR/agp-build/Antigravity Proxy.app` | **GUI 构建产物**（临时目录；安装请用 install.sh） |

配置与日志默认存放在用户目录：`~/Library/Application Support/AntigravityProxy/`
（`config.json` / `logs/`）。项目目录内不保留本机数据，可安全移动或删除。
**卸载**：运行 `./scripts/uninstall.sh`，或直接删除整个项目目录。

### 模式二：安装到本机（`--system` 推荐 / `--user`）

```bash
sudo ./scripts/install.sh --system   # 安装到 /Applications（该目录可写时无需 sudo）
./scripts/install.sh --user          # 安装到 ~/Applications（无需管理员）
```

| 写入位置 | 内容 | 卸载动作 |
|---|---|---|
| `/Applications/Antigravity Proxy.app`（或 `~/Applications/…`） | GUI 应用 | 删除目录 |
| `…/Contents/Resources/engine/` | 运行期引擎（`bin`/`lib`/`sni`/`config.example.json`），随 app 一起移动 | 随 app 删除 |
| `~/.local/bin/antigravity-proxy` | CLI 符号链接（指向 app 内引擎） | 删除链接 |
| `/usr/local/bin/antigravity-proxy` | 可选系统命令（`/usr/local/bin` 可写时自动创建） | 删除链接 |
| `~/Library/Application Support/AntigravityProxy/` | 配置 / 日志 / 状态 / 还原清单（用户数据） | 删除目录 |

**布局说明**：运行期引擎放在 **app 包内**（标准自包含做法，与多数 Mac 应用一致），
用户数据放 `~/Library/Application Support/`。因此 app 可以整体拖到别处，**项目目录也可以移动或删除**。
GUI 解析顺序：环境变量 `AGP_ROOT` > app 包内引擎 > 旧版用户域安装树 > 构建目录。

## 打包发布（Release）

生成可分发的标准 macOS 产物（不提交二进制；输出目录 `dist/release/`）：

```bash
./scripts/release.sh              # .zip / .dmg / SHA256SUMS.txt
./scripts/release.sh --pkg        # 额外生成 .pkg（系统安装包 + /usr/local/bin 命令）
./scripts/release.sh --skip-build # 复用已有 dist 构建
```

| 产物 | 说明 |
|---|---|
| `Antigravity-Proxy-<ver>.zip` | 直接用 `ditto` 打包的 .app（保留资源分叉与签名） |
| `Antigravity-Proxy-<ver>.dmg` | 拖拽安装盘：app + Applications 快捷方式 + 安装说明 |
| `Antigravity-Proxy-<ver>.pkg` | 系统安装包（`--pkg`），安装后自动建立 `/usr/local/bin/antigravity-proxy` |
| `SHA256SUMS.txt` | 校验和（`shasum -a 256 -c`） |

签名：脚本对组装后的 app 做 **ad-hoc 深度签名**（arm64 必需）。对外分发时建议替换为
Developer ID 证书 + `notarytool` 公证；否则首次打开需右键 → 打开，或
`xattr -dr com.apple.quarantine "/Applications/Antigravity Proxy.app"`。
## 卸载与还原

```bash
./scripts/uninstall.sh        # 有确认提示；脚本化使用加 --yes
```

还原顺序：清理 app（系统/用户位置）与 CLI 链接 → 读取清单 → 逐条校验白名单（`dist`、`etc`、`~/Applications`、`~/.local/bin`、
应用支持目录）→ 删除 → 标准位置兜底清理 → 校验并报告"本机已还原"。

**被还原的内容 = 本工具创建的内容**。以下内容本工具从不触碰，因此也无需还原：
Antigravity/Gemini 应用包及其签名、macOS 系统代理设置、网络配置、launchd 服务、
内核扩展、shell 配置文件、钥匙串。

## 常见问题

- **安装后能移动项目目录吗？** 引擎路径烘焙在入口内；移动后重跑 `install.sh --user` 刷新即可。
- **`~/.local/bin` 不在 PATH？** 安装脚本只打印提示，不代改 `~/.zshrc`。想加自行加一行
  `export PATH="$HOME/.local/bin:$PATH"`；不加则始终用完整路径或 GUI。
- **想装到 /Applications？** 运行 `./scripts/install.sh --system`（或 `--user` 装到 ~/Applications）
  （可能需要管理员密码，属于用户自己的选择）；工具本身不代做，以保持零权限安装承诺。
