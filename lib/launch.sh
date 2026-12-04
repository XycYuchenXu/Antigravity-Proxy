#!/usr/bin/env bash
# lib/launch.sh — 启动器：两个已安装目标的代理启动（本机构建版）
# 机制（为何是两套而非一套，见 docs/how-it-works.md）：
#  - Antigravity 桌面版是 Electron 应用：Chromium 网络栈用 --proxy-server 启动参数；
#  - Gemini 桌面版是原生应用：其二进制读取 HTTPS_PROXY/https_proxy/ALL_PROXY/NO_PROXY/grpc_proxy
#    （已对其二进制 strings 验证），环境变量即可覆盖，无需 DYLD 注入；
#  - 两个应用的子进程（Antigravity 的 language_server 为 Go，读 HTTPS_PROXY；Gemini 内嵌组件）
#    统一由环境变量继承覆盖 —— 等效原版 CreateProcess 钩子的子进程注入。
# 兼容 macOS 自带 bash 3.2。

# agp_scheme_for_type <type> <探测结果> — Chromium flag 使用的协议 scheme
agp_scheme_for_type() {
  local type="$1" detected="$2"
  case "$type" in
    socks5) printf 'socks5' ;;
    http)   printf 'http' ;;
    *)
      case "$detected" in
        http) printf 'http' ;;
        *)    printf 'socks5' ;;
      esac ;;
  esac
}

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

# agp_app_launch_flags <target> — Electron 目标的默认启动参数（每行一个参数）
# 参考项目实践：--use-mock-keychain --password-store=basic 避免重复钥匙串授权弹窗
agp_app_launch_flags() {
  local target="$1"
  case "$target" in
    desktop)
      if [ "$(agp_cfg_get launch.keychain_flags true)" = "true" ]; then
        printf '%s\n' "--use-mock-keychain" "--password-store=basic"
      fi
      ;;
  esac
}

# agp_app_launch_env <target> — 目标的默认附加环境变量（VAR=value 每行一项）
# 默认关闭 disable_updater，避免干扰应用内检查更新（由看护器保证重启后仍走代理）
agp_app_launch_env() {
  local target="$1"
  case "$target" in
    desktop)
      if [ "$(agp_cfg_get launch.disable_updater false)" = "true" ]; then
        printf 'ELECTRON_NO_UPDATER=1\nSUDisableAutomaticChecks=YES\n'
      fi
      ;;
    gemini) ;;  # Gemini 原生版无此需求
  esac
}

# agp_collect_launch <target> — 计算启动要素
# 设置全局: AGP_EXE、AGP_FLAG_ARR、AGP_ENV_ARR、AGP_PROXY_DESC、AGP_IS_CHROMIUM、AGP_APP_PATH
agp_collect_launch() {
  local target="$1"
  local host port ptype user pass detected scheme env_scheme
  host="$(agp_cfg_get proxy.host 127.0.0.1)"
  port="$(agp_cfg_get proxy.port 0)"
  ptype="$(agp_cfg_get proxy.type auto)"
  user="$(agp_cfg_get proxy.username '')"
  pass="$(agp_cfg_get proxy.password '')"
  AGP_FLAG_ARR=()
  AGP_ENV_ARR=()
  AGP_PROXY_DESC="直连"
  AGP_APP_PATH=""
  AGP_IS_CHROMIUM="0"
  case "$target" in
    desktop) AGP_IS_CHROMIUM="1" ;;
  esac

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

  if [ "$port" != "0" ]; then
    [ "$detected" = "unknown" ] && detected="socks5"
    scheme="$(agp_scheme_for_type "$ptype" "$detected")"
    env_scheme="$(agp_env_scheme "$ptype" "$detected")"
    local proxy_flag="$scheme://$host:$port"
    local proxy_env="$env_scheme://$host:$port"
    if [ -n "$user" ]; then
      local enc_u enc_p
      enc_u="$(agp_url_encode "$user")"
      enc_p="$(agp_url_encode "$pass")"
      proxy_env="$env_scheme://$enc_u:$enc_p@$host:$port"
    fi
    local bypass; bypass="$(agp_join_bypass ',')"
    local flag kv
    # Chromium 侧参数（仅 Electron 应用需要；Gemini 原生版靠环境变量）
    if [ "$AGP_IS_CHROMIUM" = "1" ]; then
      AGP_FLAG_ARR+=("--proxy-server=$proxy_flag" "--proxy-bypass-list=$bypass")
      if [ "$(agp_cfg_get routing.disable_quic true)" = "true" ]; then
        # 禁用 QUIC/HTTP3，防止 UDP 流量绕过代理（对应原版 udp 策略）
        AGP_FLAG_ARR+=("--disable-quic")
      fi
      while IFS= read -r flag; do
        [ -z "$flag" ] && continue
        AGP_FLAG_ARR+=("$flag")
      done <<EOF
$(agp_app_launch_flags "$target")
EOF
      while IFS= read -r flag; do
        [ -z "$flag" ] && continue
        AGP_FLAG_ARR+=("$flag")
      done <<EOF
$(agp_cfg_list launch.extra_flags)
EOF
    fi
    # 环境变量侧：覆盖 Node 主进程 / 扩展宿主 / language_server(Go) / gRPC / Gemini 原生网络栈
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
$(agp_app_launch_env "$target")
EOF
    while IFS= read -r kv; do
      [ -z "$kv" ] && continue
      AGP_ENV_ARR+=("$kv")
    done <<EOF
$(agp_cfg_list launch.extra_env)
EOF
    AGP_PROXY_DESC="$scheme://$host:$port [检测: $detected]"
  else
    # 直连模式仍支持 launch.extra_flags 与 launch.extra_env
    local flag kv
    if [ "$AGP_IS_CHROMIUM" = "1" ]; then
      while IFS= read -r flag; do
        [ -z "$flag" ] && continue
        AGP_FLAG_ARR+=("$flag")
      done <<EOF
$(agp_app_launch_flags "$target")
EOF
      while IFS= read -r flag; do
        [ -z "$flag" ] && continue
        AGP_FLAG_ARR+=("$flag")
      done <<EOF
$(agp_cfg_list launch.extra_flags)
EOF
    fi
    while IFS= read -r kv; do
      [ -z "$kv" ] && continue
      AGP_ENV_ARR+=("$kv")
    done <<EOF
$(agp_app_launch_env "$target")
EOF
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
    case "$target" in
      desktop) die "未找到 Antigravity.app（请安装到 /Applications）" ;;
      gemini)  die "未找到 Gemini.app（请安装到 /Applications）" ;;
    esac
  fi
  AGP_EXE="$(agp_app_executable "$app")" || die "无法定位 $app 的可执行文件"
  AGP_APP_PATH="$app"
}

# agp_warn_if_running <target> — Electron 单实例提醒（对应原版"待重启"状态）
# 结果写入全局 AGP_INSTANCE_RUNNING（1/0），不依赖返回值以兼容 set -e
agp_warn_if_running() {
  local target="$1" count
  count="$(agp_count_running "$(agp_running_pattern "$target")")" || count=0
  AGP_INSTANCE_RUNNING=0
  if [ "$count" -gt 0 ]; then
    AGP_INSTANCE_RUNNING=1
    warn "检测到 $count 个相关进程正在运行。"
    warn "Electron 为单实例：新启动只会唤起旧的无代理实例。请先完全退出应用（Cmd+Q 或 run stop），再启动。"
  fi
}

# cmd_launch [target] [--] [透传参数...]
cmd_launch() {
  local target="auto"
  if [ $# -gt 0 ]; then
    case "$1" in
      desktop|gemini|auto) target="$1"; shift ;;
      --) ;;
      -*) die "未知参数: $1 （透传参数请放在 -- 之后）" ;;
      *)  target="$1"; shift ;;
    esac
  fi
  if [ "${1:-}" = "--" ]; then shift; fi
  local dry_run="0"
  [ "${AGP_DRY_RUN:-}" = "1" ] && dry_run="1"
  agp_load_config
  agp_require_python3

  if [ "$target" = "auto" ]; then
    local prefer; prefer="$(agp_cfg_get launch.prefer auto)"
    case "$prefer" in
      desktop|gemini) target="$prefer" ;;
      *)
        # 自动：优先桌面版（Antigravity），其次 Gemini
        local found="" t p
        while IFS="$(printf '\t')" read -r t p; do
          case "$t" in
            desktop) [ "$(agp_cfg_get targets.desktop true)" = "true" ] && { found="desktop"; break; } ;;
            gemini)  [ -z "$found" ] && [ "$(agp_cfg_get targets.gemini true)" = "true" ] && { found="gemini"; break; } ;;
          esac
        done <<EOF
$(agp_detect_apps)
EOF
        [ -n "$found" ] || die "未检测到 Antigravity / Gemini，无法启动"
        target="$found"
        ;;
    esac
  fi

  case "$target" in
    desktop) [ "$(agp_cfg_get targets.desktop true)" = "true" ] || die "配置中 targets.desktop 已禁用" ;;
    gemini)  [ "$(agp_cfg_get targets.gemini true)" = "true" ] || die "配置中 targets.gemini 已禁用" ;;
    *) die "未知启动目标: $target （可用 desktop|gemini）" ;;
  esac

  agp_collect_launch "$target"

  if [ "$dry_run" = "1" ]; then
    echo "# 目标:   $target"
    echo "# 代理:   $AGP_PROXY_DESC"
    echo "# 可执行: $AGP_EXE"
    local p_str="" f
    for f in ${AGP_FLAG_ARR[@]+"${AGP_FLAG_ARR[@]}"} "$@"; do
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
      "$AGP_EXE" ${AGP_FLAG_ARR[@]+"${AGP_FLAG_ARR[@]}"} "$@"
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
  if [ "${#AGP_FLAG_ARR[@]}" -gt 0 ] || [ "$#" -gt 0 ]; then
    open_args+=("--args" ${AGP_FLAG_ARR[@]+"${AGP_FLAG_ARR[@]}"} "$@")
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
  # 更新重启看护：交由 launchd 独立托管（脱离 GUI coalition），应用内置更新器重启后若丢失代理环境，自动纠正回代理模式
  if [ -n "$app_pid" ] && [ "${AGP_UPDATE_WATCHDOG:-}" != "0" ] && [ "$(agp_cfg_get launch.update_watchdog true)" = "true" ]; then
    local grace; grace="$(agp_cfg_get launch.update_watchdog_grace 120)"
    local old_label wd_label="io.github.antigravity-proxy.watchdog.${target}.${app_pid}"
    for old_label in $(launchctl list 2>/dev/null | awk -v p="io.github.antigravity-proxy.watchdog.${target}." '$1 == "-" && index($3, p) == 1 { print $3 }'); do
      launchctl remove "$old_label" 2>/dev/null || true
    done
    launchctl remove "$wd_label" 2>/dev/null || true
    if ! launchctl submit -l "$wd_label" -- /bin/bash "$AGP_ROOT/lib/update-watchdog.sh" "$AGP_ROOT" "$target" "$app_pid" "$grace" >/dev/null 2>&1; then
      nohup bash "$AGP_ROOT/lib/update-watchdog.sh" "$AGP_ROOT" "$target" "$app_pid" "$grace" >/dev/null 2>&1 </dev/null &
      disown 2>/dev/null || true
    fi
  fi
  info "应用日志: $app_log （已脱离终端，可直接关闭终端窗口）"
}

# cmd_stop [target] [--force] — 优雅退出目标应用
cmd_stop() {
  local target="auto" force="0" arg
  for arg in "$@"; do
    case "$arg" in
      --force) force="1" ;;
      desktop|gemini|auto) target="$arg" ;;
      *) die "用法: stop [desktop|gemini|auto] [--force]" ;;
    esac
  done
  agp_load_config
  local quit_name pattern
  if [ "$target" = "auto" ]; then
    local t found=0 rc=0
    for t in desktop gemini; do
      pattern="$(agp_running_pattern "$t")"
      if [ "$(agp_count_running "$pattern")" -gt 0 ]; then
        found=1
        if [ "$force" = "1" ]; then
          cmd_stop "$t" --force || rc=1
        else
          cmd_stop "$t" || rc=1
        fi
      fi
    done
    [ "$found" = "1" ] || info "没有正在运行的目标应用"
    return "$rc"
  fi
  quit_name="$(agp_app_display_name "$target" | cut -f2)"
  pattern="$(agp_running_pattern "$target")"
  if [ "$(agp_count_running "$pattern")" = "0" ]; then
    info "$quit_name 未在运行"; return 0
  fi
  local agp_state; agp_state="$(agp_state_dir)"
  date +%s > "$agp_state/stop-$target.stamp"
  info "正在退出 $quit_name ..."
  osascript -e "tell application \"$quit_name\" to quit" >/dev/null 2>&1 || true
  # Electron 退出可能慢于固定等待：轮询最多 8 秒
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
