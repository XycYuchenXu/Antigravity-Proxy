#!/usr/bin/env bash
# lib/portcheck.sh — 端口占用前置校验（启动/转发前必须先确认端口空闲）

# agp_port_listening <host> <port>：该地址端口是否已有监听
agp_port_listening() {
  local host="$1" port="$2"
  case "$host" in
    *:*) nc -6 -z -G 1 "$host" "$port" >/dev/null 2>&1 && return 0 ;;
    *)   nc -z -G 1 "$host" "$port" >/dev/null 2>&1 && return 0 ;;
  esac
  return 1
}

# agp_port_owner <host> <port>：尽量给出占用进程（可能因权限拿不到）
agp_port_owner() {
  local port="$2" out
  out="$(lsof -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null \
        | awk 'NR>1{printf "%s(pid %s) ", $1, $2}' | head -c 160)"
  [ -n "$out" ] && printf '%s' "$out" || printf '未知进程'
}

# 443 助手（Gemini OAuth 透传）启用前：127.88.43.1:443 / [::1]:443 必须空闲，或已由本工具占用
agp_sni_require_443_free() {
  agp_load_config 2>/dev/null || true
  local status
  status="$(agp_sni_status_json 2>/dev/null || true)"
  case "$status" in
    *'"proxy_listening": true'*) return 0 ;;
  esac
  local busy="" owner
  if agp_port_listening 127.88.43.1 443; then
    owner="$(agp_port_owner 127.88.43.1 443)"
    busy="127.88.43.1:443 ← ${owner}"
  elif agp_port_listening ::1 443; then
    owner="$(agp_port_owner ::1 443)"
    busy="[::1]:443 ← ${owner}"
  fi
  if [ -n "$busy" ]; then
    die "443 端口已被占用（${busy}）。443 助手需要独占该端口；请先释放端口（或关闭占用程序）后再开启 443 通道。"
  fi
  return 0
}

# 本机代理端口必须可达（反向转发与启动都依赖）
agp_require_local_proxy() {
  local host="$1" port="$2"
  if [ "$port" = "0" ] || [ -z "$port" ]; then return 0; fi
  agp_port_listening "$host" "$port" && return 0
  die "本机代理 ${host}:${port} 不可达。请先启动代理软件，或在配置里改成正确端口。"
}
