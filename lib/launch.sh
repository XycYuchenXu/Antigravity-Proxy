#!/usr/bin/env bash
# lib/launch.sh — 启动器：Gemini 桌面版代理启动（本机构建版）
# 机制（见 docs/how-it-works.md）：
#  - 新版 Antigravity 已原生支持免 TUN 代理，本工具不再接管 Antigravity 桌面端；
#  - Gemini 桌面版是原生应用：其二进制读取 HTTPS_PROXY/https_proxy/ALL_PROXY/NO_PROXY/grpc_proxy
#    （已对其二进制 strings 验证），环境变量即可覆盖，无需 DYLD 注入；
#  - 子进程统一由环境变量继承覆盖。
# 兼容 macOS 自带 bash 3.2。

# agp_env_scheme <type> <探测结果> — 环境变量使用的 scheme
# 显式指定 socks5/http 时严格尊重配置；auto/mixed 混合端口下用 http://（Go/gRPC 生态兼容性最好）
agp_env_scheme() {
  local type="$1" detected="$2"
  case "$type" in
    socks5) printf 'socks5' ;;
    http)   printf 'http' ;;
    *)
      case "$detected" in
        mixed|http) printf 'http' ;;
        *)          printf 'socks5' ;;
      esac ;;
  esac
}

# agp_url_encode <字符串> — 凭据 URL 编码（避免特殊字符破坏代理 URL）
agp_url_encode() {
  python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

# agp_join_bypass <分隔符> — 合并配置的 bypass 列表为一行
agp_join_bypass() {
  local sep="$1" out="" item
  while IFS= read -r item; do
    [ -z "$item" ] && continue
    if [ -z "$out" ]; then out="$item"; else out="$out$sep$item"; fi
  done <<EOF
$(agp_cfg_list routing.bypass_hosts)
EOF
  printf '%s\n' "$out"
}

# agp_collect_launch <target> — 计算启动要素
# 设置全局: AGP_EXE、AGP_ENV_ARR、AGP_PROXY_DESC、AGP_APP_PATH、AGP_EFFECTIVE_PORT
agp_collect_launch() {
  local target="$1"
  local host port ptype user pass detected env_scheme
  host="$(agp_cfg_get proxy.host 127.0.0.1)"
  port="$(agp_cfg_get proxy.port 0)"
  ptype="$(agp_cfg_get proxy.type auto)"
  user="$(agp_cfg_get proxy.username '')"
  pass="$(agp_cfg_get proxy.password '')"
  AGP_ENV_ARR=()
  AGP_PROXY_DESC="直连"
  AGP_APP_PATH=""
  AGP_EFFECTIVE_PORT="0"

  if [ "$port" != "0" ]; then
    detected="$(agp_detect_protocol)"
    if [ "$detected" = "none" ] || [ "$detected" = "disabled" ]; then
      # 代理不可达：按 AGP_ALLOW_DIRECT 或 direct_fallback 决定直连兜底或报错
      if [ "${AGP_ALLOW_DIRECT:-}" = "1" ] || [ "$(agp_cfg_get launch.direct_fallback false)" = "true" ]; then
        warn "代理 $host:$port 不可达，改为直连启动"
        port="0"
      else
        die "代理 $host:$port 不可达。请确认代理软件已启动、端口/协议配置正确，或运行 doctor 体检。
  （如需临时直连启动：AGP_ALLOW_DIRECT=1 $(basename "$0") launch）"
      fi
    fi
  fi

  AGP_EFFECTIVE_PORT="$port"

  if [ "$port" != "0" ]; then
    [ "$detected" = "unknown" ] && detected="socks5"
    env_scheme="$(agp_env_scheme "$ptype" "$detected")"
    local proxy_env="$env_scheme://$host:$port"
    if [ -n "$user" ]; then
      local enc_u enc_p
      enc_u="$(agp_url_encode "$user")"
      enc_p="$(agp_url_encode "$pass")"
      proxy_env="$env_scheme://$enc_u:$enc_p@$host:$port"
    fi
    local bypass; bypass="$(agp_join_bypass ',')"
    local kv
    # 环境变量侧：覆盖 Gemini 原生网络栈及子进程
    AGP_ENV_ARR=(
      "HTTP_PROXY=$proxy_env"
      "HTTPS_PROXY=$proxy_env"
      "ALL_PROXY=$proxy_env"
      "NO_PROXY=$bypass"
      "http_proxy=$proxy_env"
      "https_proxy=$proxy_env"
      "all_proxy=$proxy_env"
      "no_proxy=$bypass"
      "grpc_proxy=$proxy_env"
    )
    while IFS= read -r kv; do
      [ -z "$kv" ] && continue
      AGP_ENV_ARR+=("$kv")
    done <<EOF
$(agp_cfg_list launch.extra_env)
EOF
    AGP_PROXY_DESC="$env_scheme://$host:$port [检测: $detected]"
  else
    # 直连模式仍支持 launch.extra_env
    local kv
    while IFS= read -r kv; do
      [ -z "$kv" ] && continue
      AGP_ENV_ARR+=("$kv")
    done <<EOF
$(agp_cfg_list launch.extra_env)
EOF
  fi

  # 定位可执行文件
  local app="" t path
  while IFS="$(printf '\t')" read -r t path; do
    if [ "$t" = "$target" ]; then app="$path"; break; fi
  done <<EOF
$(agp_detect_apps)
EOF
  if [ -z "$app" ]; then
    die "未找到 Gemini.app（请安装到 /Applications）"
  fi
  AGP_EXE="$(agp_app_executable "$app")" || die "无法定位 $app 的可执行文件"
  AGP_APP_PATH="$app"
}

# agp_warn_if_running <target> — 单实例提醒（对应"待重启"状态）
# 结果写入全局 AGP_INSTANCE_RUNNING（1/0），不依赖返回值以兼容 set -e
agp_warn_if_running() {
  local target="$1" count
  count="$(agp_count_running "$(agp_running_pattern "$target")")" || count=0
  AGP_INSTANCE_RUNNING=0
  if [ "$count" -gt 0 ]; then
    AGP_INSTANCE_RUNNING=1
    warn "检测到 $count 个 Gemini 进程正在运行。"
    warn "Gemini 为单实例：新启动只会唤起旧的无代理实例。请先完全退出应用（Cmd+Q 或 stop），再启动。"
  fi
}

# agp_cleanup_watchdogs <mode> — 清理遗留或已退出的看护器 launchd 任务
# mode: "stale"（清理全部 desktop 遗留 + 已退出的 gemini）| "all"（清理全部 desktop 遗留 + 全部 gemini）
agp_cleanup_watchdogs() {
  local mode="${1:-stale}" label
  for label in $(launchctl list 2>/dev/null | awk '
    index($3, "io.github.antigravity-proxy.watchdog.desktop.") == 1 { print $3 }
  '); do
    launchctl remove "$label" 2>/dev/null || true
  done
  if [ "$mode" = "all" ]; then
    for label in $(launchctl list 2>/dev/null | awk '
      index($3, "io.github.antigravity-proxy.watchdog.gemini.") == 1 { print $3 }
    '); do
      launchctl remove "$label" 2>/dev/null || true
    done
  else
    for label in $(launchctl list 2>/dev/null | awk '
      $1 == "-" && index($3, "io.github.antigravity-proxy.watchdog.gemini.") == 1 { print $3 }
    '); do
      launchctl remove "$label" 2>/dev/null || true
    done
  fi
}

# cmd_launch [gemini] [--] [透传参数...]
cmd_launch() {
  local target="gemini"
  if [ $# -gt 0 ]; then
    case "$1" in
      desktop)
        die "新版 Antigravity 已原生支持免 TUN 代理，本工具已移除 Antigravity 桌面端代理启动；请直接打开 Antigravity。当前仅支持 gemini（例如: antigravity-proxy launch gemini）。" ;;
      gemini|auto)
        target="gemini"; shift ;;
      --) ;;
      -*) die "未知参数: $1 （透传参数请放在 -- 之后）" ;;
      *)  die "未知启动目标: $1 （当前仅支持 gemini）" ;;
    esac
  fi
  if [ "${1:-}" = "--" ]; then shift; fi
  local dry_run="0"
  [ "${AGP_DRY_RUN:-}" = "1" ] && dry_run="1"
  agp_load_config
  agp_require_python3

  [ "$(agp_cfg_get targets.gemini true)" = "true" ] || die "配置中 targets.gemini 已禁用"

  agp_collect_launch "$target"

  if [ "$dry_run" = "1" ]; then
    echo "# 目标:   $target"
    echo "# 代理:   $AGP_PROXY_DESC"
    echo "# 可执行: $AGP_EXE"
    local p_str="" f
    for f in "$@"; do
      p_str="${p_str:+$p_str }$f"
    done
    echo "# 参数:   $p_str"
    echo "# 环境变量:"
    local kv
    for kv in ${AGP_ENV_ARR[@]+"${AGP_ENV_ARR[@]}"}; do
      printf '  %s\n' "$(printf '%s' "$kv" | sed -E 's|(://)[^:@/]+:[^@/]*@|\1***:***@|')"
    done
    return 0
  fi

  AGP_INSTANCE_RUNNING=0
  agp_warn_if_running "$target"
  if [ "$AGP_INSTANCE_RUNNING" = "1" ] && [ "${AGP_NO_INSTANCE_WARN:-}" != "1" ]; then
    die "已取消。退出应用后重试；或设置 AGP_NO_INSTANCE_WARN=1 忽略提醒。"
  fi

  agp_log "launch target=$target proxy=$AGP_PROXY_DESC exe=$AGP_EXE"
  info "启动 $target [$AGP_PROXY_DESC]"

  local app_log
  app_log="$(agp_log_file)/app-$(date '+%Y%m%d-%H%M%S')-$target.log"

  if [ "${AGP_FOREGROUND:-}" = "1" ]; then
    # 调试模式：前台运行，应用输出直接到终端，Ctrl-C 会同时结束应用
    exec env -u ELECTRON_RUN_AS_NODE -u NODE_OPTIONS ${AGP_ENV_ARR[@]+"${AGP_ENV_ARR[@]}"} \
      "$AGP_EXE" "$@"
  fi

  # 默认通过 LaunchServices (/usr/bin/open) 拉起，分配独立 macOS Process Coalition，
  # 避免 GUI 更新重启或退出时因目标应用仍在运行而残留旧版 Dock 图标 (exited-with-subordinates)
  mkdir -p "$(dirname "$app_log")" 2>/dev/null || true
  : >> "$app_log"
  local pattern before_pids app_pid="" i p
  pattern="$(agp_running_pattern "$target")"
  before_pids="$(agp_running_pids "$pattern" | tr '\n' ' ')"
  local open_args=("-n" "-a" "$AGP_APP_PATH" "--stdout" "$app_log" "--stderr" "$app_log")
  local kv
  for kv in ${AGP_ENV_ARR[@]+"${AGP_ENV_ARR[@]}"}; do
    open_args+=("--env" "$kv")
  done
  if [ "$#" -gt 0 ]; then
    open_args+=("--args" "$@")
  fi
  env -u ELECTRON_RUN_AS_NODE -u NODE_OPTIONS /usr/bin/open "${open_args[@]}" \
    || die "启动 $target 失败（open 返回非零）"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
    for p in $(agp_running_pids "$pattern"); do
      case " $before_pids " in
        *" $p "*) ;;
        *) app_pid="$p"; break ;;
      esac
    done
    [ -n "$app_pid" ] && break
    sleep 0.2
  done
  agp_log "launched target=$target pid=${app_pid:-unknown} log=$app_log"
  ok "已启动 $target [pid=${app_pid:-unknown}]"

  # 清除旧 stop 标记：本会话的退出不再被上一会话的 stop 视为用户主动退出
  local agp_state; agp_state="$(agp_state_dir)"
  rm -f "$agp_state/stop-$target.stamp"

  # 清理历史 desktop 看护器与已退出的 gemini 看护器
  agp_cleanup_watchdogs stale

  # 更新重启看护：仅在非直连模式下派生，交由 launchd 独立托管（脱离 GUI coalition）
  if [ -n "$app_pid" ] && [ "$AGP_EFFECTIVE_PORT" != "0" ] && [ "${AGP_UPDATE_WATCHDOG:-}" != "0" ] && [ "$(agp_cfg_get launch.update_watchdog true)" = "true" ]; then
    local grace; grace="$(agp_cfg_get launch.update_watchdog_grace 120)"
    local wd_label="io.github.antigravity-proxy.watchdog.${target}.${app_pid}"
    launchctl remove "$wd_label" 2>/dev/null || true
    if ! launchctl submit -l "$wd_label" -- /bin/bash "$AGP_ROOT/lib/update-watchdog.sh" "$AGP_ROOT" "$target" "$app_pid" "$grace" >/dev/null 2>&1; then
      nohup bash "$AGP_ROOT/lib/update-watchdog.sh" "$AGP_ROOT" "$target" "$app_pid" "$grace" >/dev/null 2>&1 </dev/null &
      disown 2>/dev/null || true
    fi
  fi
  info "应用日志: $app_log （已脱离终端，可直接关闭终端窗口）"
}

# cmd_stop [gemini] [--force] — 优雅退出 Gemini 桌面版
cmd_stop() {
  local target="gemini" force="0" arg
  for arg in "$@"; do
    case "$arg" in
      --force) force="1" ;;
      desktop)
        die "新版 Antigravity 已原生支持免 TUN 代理，本工具不再接管 Antigravity 桌面端退出；请直接退出 Antigravity。当前仅支持 gemini。" ;;
      gemini|auto) target="gemini" ;;
      *) die "用法: stop [gemini|auto] [--force]" ;;
    esac
  done
  agp_load_config
  local quit_name pattern
  quit_name="$(agp_app_display_name "$target" | cut -f2)"
  pattern="$(agp_running_pattern "$target")"
  if [ "$(agp_count_running "$pattern")" = "0" ]; then
    agp_cleanup_watchdogs all
    info "$quit_name 未在运行"; return 0
  fi
  local agp_state; agp_state="$(agp_state_dir)"
  date +%s > "$agp_state/stop-$target.stamp"
  agp_cleanup_watchdogs all
  info "正在退出 $quit_name ..."
  osascript -e "tell application \"$quit_name\" to quit" >/dev/null 2>&1 || true
  local left waited=0
  left="$(agp_count_running "$pattern")" || left=0
  while [ "$waited" -lt 8 ]; do
    [ "$left" = "0" ] && break
    sleep 1
    left="$(agp_count_running "$pattern")" || left=0
    waited=$((waited+1))
  done
  if [ "$left" -gt 0 ]; then
    if [ "${AGP_FORCE_STOP:-}" = "1" ] || [ "$force" = "1" ]; then
      warn "仍有 $left 个进程，强制结束（仅当前用户进程）..."
      local pid
      for pid in $(agp_running_pids "$pattern"); do
        kill "$pid" 2>/dev/null || true
      done
      sleep 1
      left="$(agp_count_running "$pattern")" || left=0
    fi
  fi
  if [ "$left" = "0" ]; then
    ok "$quit_name 已退出"
    return 0
  fi
  warn "$quit_name 仍有 $left 个进程残留（可能需要手动 Cmd+Q 或 AGP_FORCE_STOP=1 stop $target --force）"
  return 1
}
