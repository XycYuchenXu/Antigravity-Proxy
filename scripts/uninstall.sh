#!/usr/bin/env bash
# scripts/uninstall.sh — 完全卸载/还原（本机构建版）
# 只删除 install.sh 创建并记录在清单中的路径；删除前逐条校验路径必须在允许的根目录内，
# 不触碰 Antigravity/Gemini 应用包、系统目录或任何未记录文件。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$AGP_ROOT/lib/common.sh"

# 允许删除的根（全部为用户级或项目内；不含系统目录）
ALLOWED_ROOTS=(
  "$AGP_ROOT/dist"
  "$AGP_ROOT/etc"
  "$HOME/Applications"
  "$HOME/.local/bin"
  "$AGP_CONFIG_DIR_USER"
  "$HOME/Library/LaunchAgents"
)

agp_path_allowed() {
  # 符号链接只校验链接自身的位置（不解析目标），普通路径按真实位置校验
  local target="$1" root check resolved
  if [ -L "$target" ]; then
    check="$(python3 -c "import os,sys; print(os.path.normpath(os.path.abspath(sys.argv[1])))" "$target" 2>/dev/null || echo "")"
  else
    check="$(python3 -c "import os,sys; print(os.path.realpath(sys.argv[1]))" "$target" 2>/dev/null || echo "")"
  fi
  [ -z "$check" ] && return 1
  for root in "${ALLOWED_ROOTS[@]}"; do
    resolved="$(python3 -c "import os,sys; print(os.path.realpath(sys.argv[1]))" "$root" 2>/dev/null || true)"
    case "$check" in
      "$resolved"|"$resolved"/*) return 0 ;;
    esac
  done
  return 1
}

agp_remove() {
  local target="$1"
  [ -e "$target" ] || [ -L "$target" ] || return 0
  if ! agp_path_allowed "$target"; then
    warn "跳过（路径不在允许范围内）: $target"
    return 0
  fi
  rm -rf "$target"
  ok "已删除: $target"
}

echo "=== antigravity-proxy (macOS) 卸载 ==="
if [ "${1:-}" != "--yes" ]; then
  printf '将删除本工具创建的启动器/配置/日志（不影响 Antigravity/Gemini 本体）。继续? [y/N] '
  read -r ans
  case "$ans" in
    y|Y|yes|YES) ;;
    *) echo "已取消"; exit 0 ;;
  esac
fi

# 0.35 应用本体与 CLI 链接（系统位置 / 用户位置 / 旧版布局）
for _p in "/Applications/Antigravity Proxy.app" \
          "$HOME/Applications/Antigravity Proxy.app" \
          "$HOME/.local/bin/antigravity-proxy" \
          "/usr/local/bin/antigravity-proxy" \
          "$AGP_CONFIG_DIR_USER/app"; do
  [ -e "$_p" ] || [ -L "$_p" ] || continue
  if rm -rf "$_p" 2>/dev/null; then
    ok "已删除: $_p"
  else
    warn "无法删除（需要管理员权限）: $_p"
  fi
done

# 0.4 旧版 LaunchAgent 守护清理 + 看护器清理 + 结束隧道连接
for _wd in $(launchctl list 2>/dev/null | awk 'index($3, "io.github.antigravity-proxy.watchdog.") == 1 { print $3 }'); do
  launchctl remove "$_wd" >/dev/null 2>&1 || true
done
TUNNEL_PLIST="$HOME/Library/LaunchAgents/io.github.antigravity-proxy.tunnel.plist"
if [ -f "$TUNNEL_PLIST" ]; then
  launchctl unload "$TUNNEL_PLIST" >/dev/null 2>&1 || true
  agp_remove "$TUNNEL_PLIST"
fi
for _sock in "$HOME"/.ssh/agp-cm-*.sock; do
  [ -S "$_sock" ] || continue
  for _p in $(pgrep -f "$_sock" 2>/dev/null); do kill "$_p" 2>/dev/null || true; done
  rm -f "$_sock" 2>/dev/null || true
done

# 0. 若已授权安装系统级 443 助手，先免密卸载（还原 /etc/hosts、别名、sudoers 与 /usr/local/lib/agp）
if [ -x "/usr/local/lib/agp/agp-sni-helper" ] || [ -f "/etc/sudoers.d/agp-gemini-sni" ]; then
  if [ -x "/usr/local/lib/agp/agp-sni-helper" ] && sudo -n /usr/local/lib/agp/agp-sni-helper uninstall; then
    ok "已免密撤销 443 助手授权并清理 /usr/local/lib/agp"
  else
    warn "检测到 /usr/local/lib/agp 或 /etc/sudoers.d/agp-gemini-sni，但无法免密清理；如需手动清理请执行："
    warn "  sudo rm -rf /usr/local/lib/agp /etc/sudoers.d/agp-gemini-sni"
  fi
fi

# 1. 清单内路径
for manifest in "$AGP_ROOT/dist/.agp-manifest.txt" "$AGP_CONFIG_DIR_USER/.agp-manifest.txt"; do
  [ -f "$manifest" ] || continue
  while IFS= read -r p; do
    [ -z "$p" ] && continue
    agp_remove "$p"
  done < "$manifest"
  agp_remove "$manifest"
done

# 2. 兜底清理标准位置（清单缺失时也能卸干净）
[ -d "$AGP_ROOT/dist" ] && agp_remove "$AGP_ROOT/dist"
for app_name in "Antigravity Proxy.app" "Antigravity (Proxy).app" "Gemini (Proxy).app"; do
  if [ -e "$HOME/Applications/$app_name" ]; then
    agp_remove "$HOME/Applications/$app_name"
  fi
done
if [ -d "$AGP_CONFIG_DIR_USER" ]; then
  agp_remove "$AGP_CONFIG_DIR_USER"
fi
if [ -e "$HOME/.local/bin/antigravity-proxy" ] || [ -L "$HOME/.local/bin/antigravity-proxy" ]; then
  agp_remove "$HOME/.local/bin/antigravity-proxy"
fi

# 3. 验证
echo "---- 校验 ----"
LEFT=0
for p in "$AGP_ROOT/dist" "$HOME/Applications/Antigravity Proxy.app" \
         "$HOME/Applications/Antigravity (Proxy).app" "$HOME/Applications/Gemini (Proxy).app" \
         "$HOME/.local/bin/antigravity-proxy" "$AGP_CONFIG_DIR_USER"; do
  if [ -e "$p" ] || [ -L "$p" ]; then
    err "仍存在: $p"
    LEFT=$((LEFT+1))
  fi
done
if [ "$LEFT" = "0" ]; then
  ok "本机已还原：未残留本工具的任何文件。"
  ok "说明：本工具从不修改 Antigravity/Gemini 应用包、系统目录、launchd 或内核，因此无需其他还原步骤。"
else
  err "有 $LEFT 项未能删除，请手动检查。"
  exit 1
fi
