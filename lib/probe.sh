#!/usr/bin/env bash
# lib/probe.sh — 代理端口/协议探测与出口 IP 检查（对应 Windows 版 doctor 的端口体检能力）
# 兼容 macOS 自带 bash 3.2。

agp_require_python3

# agp_probe_tcp <host> <port> [超时秒] — TCP 可达性
agp_probe_tcp() {
  python3 - "$1" "$2" "${3:-3}" <<'PYEOF'
import socket, sys
host, port, tmo = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
try:
    s = socket.create_connection((host, port), timeout=tmo)
    s.close(); sys.exit(0)
except Exception:
    sys.exit(1)
PYEOF
}

# agp_probe_socks5 <host> <port> [超时秒] — SOCKS5 握手（无认证/用户名密码均可探测方法位）
agp_probe_socks5() {
  python3 - "$1" "$2" "${3:-3}" <<'PYEOF'
import socket, sys
host, port, tmo = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
try:
    s = socket.create_connection((host, port), timeout=tmo)
    s.settimeout(tmo)
    s.sendall(b"\x05\x02\x00\x02")
    d = s.recv(2); s.close()
    sys.exit(0 if d[:1] == b"\x05" and d[1:2] in (b"\x00", b"\x02") else 1)
except Exception:
    sys.exit(1)
PYEOF
}

# agp_probe_http <host> <port> [超时秒] — HTTP 代理语义探测
agp_probe_http() {
  python3 - "$1" "$2" "${3:-3}" <<'PYEOF'
import socket, sys
host, port, tmo = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
try:
    s = socket.create_connection((host, port), timeout=tmo)
    s.settimeout(tmo)
    s.sendall(b"HEAD http://www.gstatic.com/generate_204 HTTP/1.1\r\nHost: www.gstatic.com\r\nConnection: close\r\n\r\n")
    d = s.recv(64); s.close()
    sys.exit(0 if d.startswith(b"HTTP/") else 1)
except Exception:
    sys.exit(1)
PYEOF
}

# agp_detect_protocol — 依据配置 host/port 探测，stdout: socks5|http|mixed|none
agp_detect_protocol() {
  local host port
  host="$(agp_cfg_get proxy.host 127.0.0.1)"
  port="$(agp_cfg_get proxy.port 0)"
  [ "$port" = "0" ] && { printf 'disabled\n'; return 0; }
  agp_probe_tcp "$host" "$port" || { printf 'none\n'; return 0; }
  local s5="0" http="0"
  agp_probe_socks5 "$host" "$port" && s5="1"
  agp_probe_http "$host" "$port" && http="1"
  if [ "$s5" = "1" ] && [ "$http" = "1" ]; then printf 'mixed\n'
  elif [ "$s5" = "1" ]; then printf 'socks5\n'
  elif [ "$http" = "1" ]; then printf 'http\n'
  else printf 'unknown\n'; fi
}

# agp_curl_proxy_out <body变量名> <code变量名> <URL> [超时秒]
# 在当前 shell 中执行（非子 shell），通过 eval 把响应体与状态码写回调用方变量。
# 状态码 000 表示请求完全失败（代理不可达/超时）。
agp_curl_proxy_out() {
  local __body_var="$1" __code_var="$2" url="$3" tmo="${4:-10}"
  # 注意：内部临时变量一律加 __agp_ 前缀，避免遮蔽调用方同名变量
  local type host port user pass
  local __agp_raw="" __agp_body="" __agp_code="000"
  type="$(agp_cfg_get proxy.type auto)"
  host="$(agp_cfg_get proxy.host 127.0.0.1)"
  port="$(agp_cfg_get proxy.port 0)"
  user="$(agp_cfg_get proxy.username '')"
  pass="$(agp_cfg_get proxy.password '')"
  if [ "$port" != "0" ]; then
    if [ "$type" = "auto" ] || [ "$type" = "mixed" ]; then
      type="$(agp_detect_protocol)"
      case "$type" in
        none|disabled)
          eval "$__body_var=''; $__code_var='000'"
          return 0 ;;
        mixed|unknown)
          type="socks5" ;;
      esac
    fi
    local -a cmd=(curl -s -w $'\n%{http_code}' -m "$tmo")
    if [ "$type" = "http" ]; then
      cmd+=(-x "http://$host:$port")
    else
      cmd+=(--socks5-hostname "$host:$port")
    fi
    [ -n "$user" ] && cmd+=(--proxy-user "$user:$pass")
    __agp_raw="$("${cmd[@]}" "$url" 2>/dev/null)" || __agp_raw=""
    if [ -n "$__agp_raw" ]; then
      __agp_code="${__agp_raw##*$'\n'}"
      __agp_body="${__agp_raw%$'\n'*}"
    fi
  fi
  eval "$__body_var=\$__agp_body; $__code_var=\$__agp_code"
}

# agp_curl_proxy <URL> [超时秒] — 便捷形式：仅输出响应体
agp_curl_proxy() {
  local __b __c
  agp_curl_proxy_out __b __c "$@"
  printf '%s' "$__b"
}

# agp_exit_ip — 经代理获取出口 IP；失败输出空
agp_exit_ip() {
  local ip
  ip="$(agp_curl_proxy 'https://api.ipify.org' 8 | tr -d '[:space:]')"
  if [ -z "$ip" ]; then
    ip="$(agp_curl_proxy 'https://ipinfo.io/ip' 8 | tr -d '[:space:]')"
  fi
  printf '%s' "$ip"
}

# agp_check_gemini — 经代理探测 Gemini API 可达性与区域支持
# 输出: <状态码> [区域受限|需密钥|可达]（状态码 000 表示网络不可达）
# 语义参考原版插件的三层判定：网络 / Gemini 区域 / 会话可用
agp_check_gemini() {
  local body code
  agp_curl_proxy_out body code 'https://generativelanguage.googleapis.com/v1beta/models' 12
  printf '%s' "$code"
  case "$code" in
    000) return 0 ;;
  esac
  if printf '%s' "$body" | grep -qi 'location is not supported'; then
    printf ' 区域受限'
  elif [ "$code" = "401" ] || [ "$code" = "403" ]; then
    printf ' 需密钥'
  elif [ "$code" = "200" ]; then
    printf ' 可达'
  fi
}
