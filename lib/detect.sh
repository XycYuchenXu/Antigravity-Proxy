#!/usr/bin/env bash
# lib/detect.sh — 安装探测：本机构建版，仅覆盖两个已安装应用
#   Antigravity 桌面版 (/Applications/Antigravity.app) 与 Gemini 桌面版 (/Applications/Gemini.app)
# 仅做只读探测，不修改任何文件。兼容 macOS 自带 bash 3.2。

# agp_plist_value <plist> <key> — 读取 Info.plist 值
agp_plist_value() {
  local plist="$1" key="$2"
  [ -f "$plist" ] && [ -x /usr/libexec/PlistBuddy ] || return 1
  /usr/libexec/PlistBuddy -c "Print :$key" "$plist" 2>/dev/null
}

# agp_app_kind <app路径> — 按 Bundle ID 判定应用类型（比目录名可靠）
# 输出: desktop | gemini
agp_app_kind() {
  local bid
  bid="$(agp_plist_value "$1/Contents/Info.plist" CFBundleIdentifier)" || bid=""
  case "$bid" in
    com.google.antigravity)  printf 'desktop\n' ;;
    com.google.GeminiMacOS)  printf 'gemini\n' ;;
    *)
      case "$(basename "$1")" in
        "Antigravity.app") printf 'desktop\n' ;;
        "Gemini.app")      printf 'gemini\n' ;;
        *)                 printf 'unknown\n' ;;
      esac ;;
  esac
}

# agp_detect_apps — 输出候选应用，每行: <类型>\t<路径>
agp_detect_apps() {
  local seen="" app type key
  for app in "/Applications/Antigravity.app" "/Applications/Gemini.app" \
             "$HOME/Applications/Antigravity.app" "$HOME/Applications/Gemini.app"; do
    [ -d "$app" ] || continue
    [ -f "$app/Contents/Info.plist" ] || continue
    type="$(agp_app_kind "$app")"
    [ "$type" = "unknown" ] && continue
    key="$type|$app"
    case "$seen" in
      *"$key"*) continue ;;
    esac
    seen="$seen$key\n"
    printf '%s\t%s\n' "$type" "$app"
  done
}

# agp_app_executable <app路径> — 读 Info.plist 的 CFBundleExecutable，失败则取 MacOS/ 下首个可执行文件
agp_app_executable() {
  local app="$1" plist="$1/Contents/Info.plist" exe="" f
  exe="$(agp_plist_value "$plist" CFBundleExecutable)" || exe=""
  if [ -z "$exe" ] || [ ! -x "$app/Contents/MacOS/$exe" ]; then
    for f in "$app/Contents/MacOS/"*; do
      if [ -f "$f" ] && [ -x "$f" ]; then exe="$(basename "$f")"; break; fi
    done
  fi
  [ -n "$exe" ] && [ -x "$app/Contents/MacOS/$exe" ] || return 1
  printf '%s\n' "$app/Contents/MacOS/$exe"
}

# agp_running_pids <主进程名> — 匹配主二进制路径，避免 pgrep 15 字符截断与祖先进程漏检
agp_running_pids() {
  local name="$1"
  ps -Ao pid=,comm= 2>/dev/null | awk -v n="/Contents/MacOS/$name" '
    {
      pid = $1
      sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
      if (length($0) >= length(n) && substr($0, length($0) - length(n) + 1) == n) {
        print pid
      }
    }
  ' || true
}

# agp_count_running <主进程名> — 统计运行中的主进程数
agp_count_running() {
  local pids
  pids="$(agp_running_pids "$1")"
  if [ -z "$pids" ]; then printf '0'; return 0; fi
  printf '%s\n' "$pids" | wc -l | tr -d ' '
}

# agp_pid_has_proxy <pid> — 检查指定进程是否携带代理环境或启动参数
agp_pid_has_proxy() {
  local pid="$1"
  ps -E -p "$pid" 2>/dev/null | grep -qE 'HTTPS_PROXY=|--proxy-server='
}

# agp_target_proxy_state <target> — 输出 stopped | proxied | direct
agp_target_proxy_state() {
  local target="$1" pattern pids pid total=0 proxied=0
  pattern="$(agp_running_pattern "$target")"
  pids="$(agp_running_pids "$pattern")"
  if [ -z "$pids" ]; then
    printf 'stopped\n'
    return 0
  fi
  for pid in $pids; do
    total=$((total + 1))
    if agp_pid_has_proxy "$pid"; then
      proxied=$((proxied + 1))
    fi
  done
  if [ "$total" -gt 0 ] && [ "$proxied" -eq "$total" ]; then
    printf 'proxied\n'
  else
    printf 'direct\n'
  fi
}

# agp_app_display_name <target> — 显示名与 quit 名称（Tab 分隔）
agp_app_display_name() {
  case "$1" in
    desktop) printf 'Antigravity\tAntigravity\n' ;;
    gemini)  printf 'Gemini\tGemini\n' ;;
  esac
}

# agp_running_pattern <target> — 该目标的进程匹配串
agp_running_pattern() {
  case "$1" in
    desktop) printf 'Antigravity' ;;
    gemini)  printf 'Gemini' ;;
  esac
}
