#!/usr/bin/env bash
# scripts/install.sh — 安装脚本
# 默认模式（隔离）：全部产物只写入本项目 dist/ 目录，不触碰系统任何位置。
# --user 模式：安装到 ~/Applications（无需管理员）。
# --system 模式：安装到 /Applications（推荐；/Applications 可写时无需 sudo）。
#   引擎放进 app 包内 Contents/Resources/engine（自包含，随 app 移动）；
#   CLI 链接到 ~/.local/bin（可写时再加 /usr/local/bin）；
#   配置/日志/状态写到 ~/Library/Application Support/AntigravityProxy/。
#   所有写入路径逐条记录进清单，scripts/uninstall.sh 可精确还原。
# 两种模式都不会：写入 /Library、launchd、内核、修改 Antigravity/Gemini 应用包、
#   修改 shell 配置文件（PATH 提示只打印，不改文件）。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MODE="repo"
CONSENT="0"

for arg in "$@"; do
  case "$arg" in
    --user) MODE="user" ;;
    --system) MODE="system" ;;
    -y|--yes) CONSENT="1" ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "未知参数: $arg （支持 --user | --system）" >&2; exit 2 ;;
  esac
done

source "$AGP_ROOT/lib/common.sh"

# ---------- 免责声明（必须明确同意后才继续） ----------
agp_disclaimer_text() {
  cat <<'TXT'
------------------------------------------------------------------
使用前须知与免责声明
1) 本工具只在你的设备上为 Antigravity / Gemini 配置本地代理与远端 SSH 隧道，
   不提供任何代理线路，也不修改应用本体。
2) 443 端口（Gemini OAuth 透传）启用时需要：写入 /etc/hosts 回环映射、
   在 /usr/local/lib/agp 安装助手、写入 /etc/sudoers.d 白名单，系统会要求你
   输入管理员密码。是否执行及由此产生的一切后果由你自行决定并承担。
3) 代理与隧道会改变应用的网络出口，请自行评估账号安全、合规与所在地区法律，
   并遵守 Antigravity / Gemini / Google 的服务条款。
4) 本软件按 BSD-2-Clause 许可“按原样”提供，不附带任何担保。
------------------------------------------------------------------
TXT
}

if [ "$CONSENT" != "1" ]; then
  agp_disclaimer_text
  if [ -t 0 ]; then
    printf '输入 yes 表示已阅读并同意上述声明，其它任意输入退出: '
    read -r _ans
    case "$_ans" in yes|YES|y|Y) CONSENT="1" ;; *) echo "已取消安装"; exit 0 ;; esac
  else
    die "非交互安装需显式加 --yes（表示已阅读并同意免责声明）"
  fi
fi

mkdir -p "$AGP_ROOT/dist"

# ---------- 0. 构建引擎产物（若缺失或源码更新） ----------
GUI_BIN="$AGP_ROOT/dist/Antigravity Proxy.app/Contents/MacOS/AntigravityProxy"
SNI_PROXY_BIN="$AGP_ROOT/dist/Antigravity Proxy.app/Contents/Helpers/agp-sni-proxy"
SNI_HELPER_BIN="$AGP_ROOT/dist/Antigravity Proxy.app/Contents/Helpers/agp-sni-helper"
NEEDS_BUILD="0"
if [ ! -x "$GUI_BIN" ] || [ ! -x "$SNI_PROXY_BIN" ] || [ ! -x "$SNI_HELPER_BIN" ]; then
  NEEDS_BUILD="1"
elif [ "$AGP_ROOT/gui/Sources/main.swift" -nt "$GUI_BIN" ] || \
     [ "$AGP_ROOT/gui/build.sh" -nt "$GUI_BIN" ] || \
     [ "$AGP_ROOT/gui/AppIcon.icns" -nt "$GUI_BIN" ] || \
     [ "$AGP_ROOT/lib/common.sh" -nt "$GUI_BIN" ] || \
     [ "$AGP_ROOT/sni/agp-sni-proxy.swift" -nt "$SNI_PROXY_BIN" ] || \
     [ "$AGP_ROOT/sni/agp-sni-helper.swift" -nt "$SNI_HELPER_BIN" ]; then
  NEEDS_BUILD="1"
fi
if [ "$NEEDS_BUILD" = "1" ]; then
  if command -v swiftc >/dev/null 2>&1; then
    info "构建 GUI 应用..."
    "$AGP_ROOT/gui/build.sh" >/dev/null
  else
    warn "未安装 swiftc，跳过 GUI 构建（不影响命令行使用）"
  fi
fi

# ---------- 1. 配置 ----------
CFG="$AGP_CONFIG_DIR_USER/config.json"
mkdir -p "$AGP_CONFIG_DIR_USER"
if [ ! -f "$CFG" ]; then
  cp "$AGP_ROOT/config.example.json" "$CFG"
  ok "已写入配置: $CFG"
else
  info "保留已有配置: $CFG （不覆盖）"
fi

# 端口自动探测：常见本地代理端口，探到哪个开就用哪个（只读探测）
PORT="$(python3 - "$CFG" <<'PYEOF'
import json, socket, sys
cfg = json.load(open(sys.argv[1]))
port = int(cfg.get("proxy", {}).get("port", 0))
def openp(p):
    try:
        s = socket.create_connection(("127.0.0.1", p), timeout=0.6); s.close(); return True
    except Exception:
        return False
if port and openp(port):
    print(port); sys.exit(0)
for p in (7897, 7890, 1080, 8888):
    if openp(p):
        print(p); sys.exit(0)
print(0)
PYEOF
)"
if [ "$PORT" != "0" ]; then
  CUR_PORT="$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['proxy']['port'])" "$CFG")"
  if [ "$CUR_PORT" != "$PORT" ]; then
    python3 - "$CFG" "$PORT" <<'PYEOF'
import json, sys
cfgf, port = sys.argv[1], int(sys.argv[2])
cfg = json.load(open(cfgf))
cfg["proxy"]["port"] = port
json.dump(cfg, open(cfgf, "w"), ensure_ascii=False, indent=2)
PYEOF
    ok "已按本机探测把 proxy.port 设为 $PORT"
  else
    info "proxy.port=$PORT 与本机探测一致"
  fi
else
  warn "未探测到本机开放代理端口，保持默认 7890 （可用 config edit 修改）"
fi

# ---------- 2. 清单（GUI 单应用；不再生成单目标启动器） ----------
MANIFEST="$AGP_ROOT/dist/.agp-manifest.txt"
: > "$MANIFEST"
echo "$MANIFEST" >> "$MANIFEST"
rm -rf "$AGP_ROOT/dist/Antigravity (Proxy).app" "$AGP_ROOT/dist/Gemini (Proxy).app"
rm -rf "$HOME/Applications/Antigravity (Proxy).app" "$HOME/Applications/Gemini (Proxy).app" 2>/dev/null || true
if [ -d "$AGP_ROOT/dist/Antigravity Proxy.app" ]; then
  echo "$AGP_ROOT/dist/Antigravity Proxy.app" >> "$MANIFEST"
fi

# ---------- 3. 安装到本机（--user = ~/Applications，--system = /Applications）----------
if [ "$MODE" != "repo" ]; then
  TARGET_DIR="$HOME/Applications"
  [ "$MODE" = "system" ] && TARGET_DIR="/Applications"
  [ -d "$TARGET_DIR" ] || mkdir -p "$TARGET_DIR" 2>/dev/null || true
  if [ ! -w "$TARGET_DIR" ]; then
    die "$TARGET_DIR 不可写。用 sudo 运行：sudo ./scripts/install.sh --system"
  fi

  DEST="$TARGET_DIR/Antigravity Proxy.app"
  UCFG_DIR="$AGP_CONFIG_DIR_USER"
  mkdir -p "$UCFG_DIR/logs" "$UCFG_DIR/state" "$HOME/.local/bin"
  UMANIFEST="$UCFG_DIR/.agp-manifest.txt"
  : > "$UMANIFEST"

  # 3.1 迁移：清理旧版布局（用户域 app / 用户域引擎树 / 旧链接）
  rm -rf "$HOME/Applications/Antigravity Proxy.app" "$UCFG_DIR/app" 2>/dev/null || true
  rm -f "$HOME/.local/bin/antigravity-proxy" 2>/dev/null || true

  # 3.2 安装 app：引擎放进包内 Contents/Resources/engine（标准自包含，随 app 移动）
  rm -rf "$DEST"
  cp -R "$AGP_ROOT/dist/Antigravity Proxy.app" "$DEST"
  ENGINE="$DEST/Contents/Resources/engine"
  rm -rf "$ENGINE"
  mkdir -p "$ENGINE/gui"
  cp -R "$AGP_ROOT/bin" "$AGP_ROOT/lib" "$AGP_ROOT/sni" "$ENGINE/"
  cp "$AGP_ROOT/config.example.json" "$ENGINE/"
  cp "$AGP_ROOT/gui/AppIcon.icns" "$ENGINE/gui/" 2>/dev/null || true
  rm -f "$DEST/Contents/MacOS/antigravity-proxy-cli"
  chmod +x "$ENGINE/bin/antigravity-proxy" "$DEST/Contents/MacOS/AntigravityProxy"
  # 装上引擎后重新做 ad-hoc 签名（否则包内资源与签名不一致）
  xattr -cr "$DEST" 2>/dev/null || true
  codesign --force --deep --sign - --timestamp=none "$DEST" >/dev/null 2>&1 \
    || warn "ad-hoc 签名失败（应用可能仍可运行）"
  touch "$DEST/Contents/Info.plist" "$DEST" 2>/dev/null || true
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST" >/dev/null 2>&1 || true
  echo "$DEST" >> "$UMANIFEST"
  ok "已安装: $DEST"

  # 3.3 CLI：~/.local/bin（用户域）；若系统可写再补 /usr/local/bin
  CLI_TARGET="$ENGINE/bin/antigravity-proxy"
  ln -sfn "$CLI_TARGET" "$HOME/.local/bin/antigravity-proxy"
  echo "$HOME/.local/bin/antigravity-proxy" >> "$UMANIFEST"
  ok "已创建命令: $HOME/.local/bin/antigravity-proxy"
  if [ "$MODE" = "system" ] && [ -w /usr/local/bin ]; then
    ln -sfn "$CLI_TARGET" /usr/local/bin/antigravity-proxy
    echo "/usr/local/bin/antigravity-proxy" >> "$UMANIFEST"
    ok "已创建系统命令: /usr/local/bin/antigravity-proxy"
  else
    info "如需 /usr/local/bin 命令: sudo ln -sf \"$CLI_TARGET\" /usr/local/bin/antigravity-proxy"
  fi
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) warn "$HOME/.local/bin 不在 PATH 中；可在 ~/.zshrc 添加 export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
  esac

  # 3.4 用户配置（含服务器信息，只放用户目录，不入仓库）
  UCFG="$UCFG_DIR/config.json"
  [ -f "$UCFG" ] || cp "$AGP_ROOT/config.example.json" "$UCFG"
  info "配置文件: $UCFG"
  echo "$UCFG_DIR" >> "$UMANIFEST"

  echo
  if [ "$MODE" = "system" ]; then
    ok "本机安装完成（/Applications）。"
  else
    ok "本机安装完成（用户域 ~/Applications）。"
  fi
  info "推荐入口: 启动台/Finder 打开 \"Antigravity Proxy\"（GUI）"
  info "引擎位置: $ENGINE （在 app 包内，随 app 一起移动）"
  info "配置/日志/状态: $UCFG_DIR"
  info "卸载: scripts/uninstall.sh （按清单还原）"
else
  echo
  ok "隔离安装完成（仅项目目录内）。"
  info "安装到本机: ./scripts/install.sh --system   （/Applications，推荐）"
  info "             ./scripts/install.sh --user     （~/Applications）"
  info "启动方式: 双击 dist/Antigravity Proxy.app（GUI），或命令行 bin/antigravity-proxy launch [desktop|gemini]"
  info "体检: bin/antigravity-proxy doctor"
fi
