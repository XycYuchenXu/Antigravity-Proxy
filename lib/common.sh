#!/usr/bin/env bash
# lib/common.sh — 共享工具：日志、配置解析（macOS 原生 antigravity-proxy 项目）
# 本文件被 bin/antigravity-proxy 与各包装器 source，不单独执行。

AGP_CONFIG_DIR_USER="$HOME/Library/Application Support/AntigravityProxy"
AGP_VERSION="1.6.13"

# ---------- 颜色 ----------
if [ -t 1 ]; then
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'; C_DIM=$'\033[2m'; C_RESET=$'\033[0m'
else
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_DIM=""; C_RESET=""
fi

info()  { printf '%s[agp]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()    { printf '%s ✔%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '%s !%s %s\n'  "$C_YELLOW" "$C_RESET" "$*"; }
err()   { printf '%s ✘%s %s\n'  "$C_RED" "$C_RESET" "$*" >&2; }
die()   { err "$*"; exit 1; }

# 本地构建输出目录（默认在临时目录，避免项目里残留 .app 被 LaunchServices 收录）
agp_build_dir() {
  local d="${AGP_BUILD_DIR:-${TMPDIR:-/tmp}/agp-build}"
  mkdir -p "$d" 2>/dev/null || true
  printf '%s\n' "$d"
}

agp_log_file() {
  if [ -n "${AGP_LOG_DIR:-}" ]; then printf '%s\n' "$AGP_LOG_DIR"; return; fi
  mkdir -p "$AGP_CONFIG_DIR_USER/logs" 2>/dev/null || true
  printf '%s\n' "$AGP_CONFIG_DIR_USER/logs"
}

# 运行期状态目录（stop 标记等），放用户目录，仓库内不保留本机数据
agp_state_dir() {
  local dir="$AGP_CONFIG_DIR_USER/state"
  mkdir -p "$dir" 2>/dev/null || true
  printf '%s\n' "$dir"
}

agp_log() {
  local dir; dir="$(agp_log_file)"
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" \
    >> "$dir/agp-$(date '+%Y%m%d').log" 2>/dev/null || true
}

# ---------- 配置解析 ----------
# 解析顺序：$AGP_CONFIG > 项目 etc/config.json > 用户目录 config.json
# 首次运行且都不存在时，从 config.example.json 种子到项目 etc/config.json（不碰系统）。
agp_config_path() {
  if [ -n "${AGP_CONFIG:-}" ]; then
    [ -f "$AGP_CONFIG" ] || die "AGP_CONFIG 指向的文件不存在: $AGP_CONFIG"
    printf '%s\n' "$AGP_CONFIG"; return
  fi
  mkdir -p "$AGP_CONFIG_DIR_USER" 2>/dev/null || true
  local user_cfg="$AGP_CONFIG_DIR_USER/config.json"
  local legacy_cfg="${AGP_ROOT:-}/etc/config.json"
  if [ -f "$user_cfg" ]; then printf '%s\n' "$user_cfg"; return; fi
  # 兼容旧版本：仓库内 etc/config.json 一次性迁移到用户目录，随后仓库不再保留
  if [ -n "${AGP_ROOT:-}" ] && [ -f "$legacy_cfg" ]; then
    cp "$legacy_cfg" "$user_cfg" 2>/dev/null || true
    if [ -f "$user_cfg" ]; then
      rm -f "$legacy_cfg" 2>/dev/null || true
      rmdir "${AGP_ROOT}/etc" 2>/dev/null || true
      info "已把配置迁移到用户目录: $user_cfg" >&2
      printf '%s\n' "$user_cfg"; return
    fi
  fi
  cp "${AGP_ROOT:-/nonexistent}/config.example.json" "$user_cfg" 2>/dev/null \
    || die "无法创建配置文件: $user_cfg"
  info "已生成默认配置: $user_cfg （可直接编辑）" >&2
  printf '%s\n' "$user_cfg"
}

# agp_cfg_get <点分路径> [默认值]
agp_cfg_get() {
  python3 - "$_AGP_CONFIG_FILE" "$1" "${2:-}" <<'PYEOF' 2>/dev/null
import json, sys
cfg_file, path, default = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(cfg_file, "r", encoding="utf-8") as f:
        node = json.load(f)
except Exception:
    print(default); sys.exit(0)
for key in path.split("."):
    if isinstance(node, dict) and key in node:
        node = node[key]
    else:
        print(default); sys.exit(0)
if isinstance(node, bool):
    print("true" if node else "false")
elif node is None:
    print(default)
else:
    print(node)
PYEOF
}

# agp_cfg_list <点分路径> — 数组/字典逐行输出（key=value 或纯字符串）
agp_cfg_list() {
  python3 - "$_AGP_CONFIG_FILE" "$1" <<'PYEOF' 2>/dev/null
import json, sys
cfg_file, path = sys.argv[1], sys.argv[2]
try:
    with open(cfg_file, "r", encoding="utf-8") as f:
        node = json.load(f)
except Exception:
    sys.exit(0)
for key in path.split("."):
    if isinstance(node, dict) and key in node:
        node = node[key]
    else:
        node = None; break
if isinstance(node, list):
    for item in node:
        if isinstance(item, str):
            print(item)
elif isinstance(node, dict):
    for k, v in node.items():
        print(f"{k}={v}")
PYEOF
}

agp_load_config() {
  _AGP_CONFIG_FILE="$(agp_config_path)"
  [ -f "$_AGP_CONFIG_FILE" ] || die "配置文件缺失"
  python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$_AGP_CONFIG_FILE" 2>/dev/null \
    || die "配置文件不是合法 JSON: $_AGP_CONFIG_FILE （参考 docs/configuration.md 修复）"
}

agp_require_python3() {
  command -v python3 >/dev/null 2>&1 \
    || die "未找到 python3（macOS 自带；如缺失请安装 Xcode Command Line Tools）"
}
