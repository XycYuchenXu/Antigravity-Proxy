#!/usr/bin/env bash
# lib/ssh-tunnel.sh — 远端 SSH 隧道核心（多服务器版本）
#
# 配置：etc/config.json 的 tunnels 数组（每条含 id）；兼容旧版单条 remote_ssh。
# 每条隧道 = 一个独立 ssh 连接（独立 ControlPath），互不影响，可同时在线。
# 只做一件事：把本机代理反向转发到远端回环，供远端 Antigravity 的 language_server 出网。
# 与 RStudio / 终端转发无关（需要 RStudio 时请单独用 ssh -L）。
# 兼容 macOS 自带 bash 3.2。

agp_tunnel_py() {
   python3 - "$_AGP_CONFIG_FILE" "$@" <<'PYEOF' 2>/dev/null
import json, sys, shlex

cfg_file, mode = sys.argv[1], sys.argv[2]
defaults = dict(enabled=True, name="", host="", port=22, user="", identity_file="",
                remote_forward_port=7897, local_proxy_port=7897,
                keepalive_seconds=30, control_persist="12h", auto_reconnect=True)

def load_tunnels():
    try:
        cfg = json.load(open(cfg_file, encoding="utf-8"))
    except Exception:
        cfg = {}
    proxy_port = cfg.get("proxy", {}).get("port", 7897)
    try:
        proxy_port = int(proxy_port)
    except Exception:
        proxy_port = 7897
    default_local_port = proxy_port if 1 <= proxy_port <= 65535 else 7897
    row_defaults = dict(defaults, local_proxy_port=default_local_port)

    tunnels = cfg.get("tunnels")
    if not isinstance(tunnels, list) or not tunnels:
        legacy = cfg.get("remote_ssh")
        if isinstance(legacy, dict) and legacy.get("host"):
            t = dict(row_defaults)
            t.update({k: v for k, v in legacy.items() if k in row_defaults})
            t["id"] = "default"
            t["name"] = t.get("name") or "默认"
            tunnels = [t]
        else:
            tunnels = []
    out = []
    for i, t in enumerate(tunnels):
        if not isinstance(t, dict):
            continue
        item = dict(row_defaults)
        item.update({k: v for k, v in t.items() if k in row_defaults})
        if item.get("local_proxy_port") in (None, "", 0, "0"):
            item["local_proxy_port"] = default_local_port
        item["id"] = str(t.get("id") or ("t%d" % (i + 1)))
        out.append(item)
    return out

def fmt(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    return shlex.quote(str(v))

tunnels = load_tunnels()
if mode == "ids":
    for t in tunnels:
        print(t["id"])
elif mode == "load":
    tid = sys.argv[3]
    sel = next((t for t in tunnels if t["id"] == tid), None)
    if sel is None:
        print("AGP_T_MISSING=1")
    else:
        print("AGP_T_MISSING=0")
        for k, v in sel.items():
            if k == "id":
                print("AGP_T_ID=%s" % fmt(v))
            else:
                print("AGP_T_%s=%s" % (k.upper(), fmt(v)))
PYEOF
}

agp_tunnel_ids() { agp_tunnel_py ids; }

agp_tunnel_load() {
   AGP_T_MISSING=1
   AGP_T_ID=""; AGP_T_NAME=""; AGP_T_HOST=""; AGP_T_PORT=22; AGP_T_USER=""
   AGP_T_IDENTITY_FILE=""; AGP_T_REMOTE_FORWARD_PORT=7897; AGP_T_LOCAL_PROXY_PORT=7897
   AGP_T_KEEPALIVE_SECONDS=30; AGP_T_CONTROL_PERSIST="12h"
   AGP_T_AUTO_RECONNECT=true; AGP_T_ENABLED=true
   eval "$(agp_tunnel_py load "$1")"
}

agp_tunnel_target() { printf '%s@%s\n' "$AGP_T_USER" "$AGP_T_HOST"; }

agp_tunnel_md5() {
   if command -v md5 >/dev/null 2>&1; then md5 -q; else md5sum | awk '{print $1}'; fi
}

agp_tunnel_cm_path() {
   local key hash
   key="$AGP_T_ID|$AGP_T_HOST:$AGP_T_PORT"
   hash="$(printf '%s' "$key" | agp_tunnel_md5)"
   printf '%s/.ssh/agp-cm-%s.sock\n' "$HOME" "$hash"
}

agp_tunnel_state_file() {
   printf '%s/state/tunnel-paused\n' "$(dirname "$(agp_log_file)")"
}

# 该隧道是否被“手动停止”（挂起）：ensure / 守护不会自动拉起
agp_tunnel_is_paused() {
   local f
   f="$(agp_tunnel_state_file)"
   [ -f "$f" ] && grep -qxF "$1" "$f"
}

agp_tunnel_set_paused() {
   local id="$1" on="$2" f tmp
   f="$(agp_tunnel_state_file)"
   mkdir -p "$(dirname "$f")" 2>/dev/null || true
   tmp="$f.tmp.$$"
   if [ -f "$f" ]; then grep -vxF "$id" "$f" > "$tmp" 2>/dev/null || true; else : > "$tmp"; fi
   if [ "$on" = "1" ]; then printf '%s\n' "$id" >> "$tmp"; fi
   mv "$tmp" "$f"
}

# 清理已不存在隧道的挂起记录
agp_tunnel_prune_state() {
   local f tmp id
   f="$(agp_tunnel_state_file)"
   [ -f "$f" ] || return 0
   tmp="$f.tmp.$$"
   : > "$tmp"
   for id in $(agp_tunnel_ids); do
      grep -qxF "$id" "$f" && printf '%s\n' "$id" >> "$tmp"
   done
   mv "$tmp" "$f"
}

agp_tunnel_validate() {
   [ "$AGP_T_MISSING" = "0" ] || die "隧道不存在（可用 tunnel list 查看 id）"
   [ -n "$AGP_T_HOST" ] || die "隧道 $AGP_T_ID 未配置 host"
   [ -n "$AGP_T_USER" ] || die "隧道 $AGP_T_ID 未配置 user"
   case "$AGP_T_HOST$AGP_T_USER$AGP_T_PORT" in
      *[!A-Za-z0-9._@:-]*) die "隧道 $AGP_T_ID 配置含非法字符（host/user/port）" ;;
   esac
   case "$AGP_T_PORT" in ''|*[!0-9]*) die "隧道 $AGP_T_ID 的 port 不是数字" ;; esac
   case "$AGP_T_REMOTE_FORWARD_PORT" in ''|*[!0-9]*) die "隧道 $AGP_T_ID 的 remote_forward_port 不是数字" ;; esac
   case "$AGP_T_LOCAL_PROXY_PORT" in ''|*[!0-9]*) die "隧道 $AGP_T_ID 的 local_proxy_port 不是数字" ;; esac
}

agp_tunnel_build_args() {
   AGP_SSH_ARGS=()
   AGP_SSH_ARGS+=(-p "$AGP_T_PORT")
   AGP_SSH_ARGS+=(-o "ControlMaster=auto")
   AGP_SSH_ARGS+=(-o "ControlPath=$(agp_tunnel_cm_path)")
   AGP_SSH_ARGS+=(-o "ControlPersist=$AGP_T_CONTROL_PERSIST")
   AGP_SSH_ARGS+=(-o "ExitOnForwardFailure=yes")
   AGP_SSH_ARGS+=(-o "ServerAliveInterval=$AGP_T_KEEPALIVE_SECONDS")
   AGP_SSH_ARGS+=(-o "ServerAliveCountMax=3")
   AGP_SSH_ARGS+=(-o BatchMode=yes)
   AGP_SSH_ARGS+=(-o ConnectTimeout=8)
   AGP_SSH_ARGS+=(-o TCPKeepAlive=yes)
   [ -n "$AGP_T_IDENTITY_FILE" ] && AGP_SSH_ARGS+=(-i "$AGP_T_IDENTITY_FILE")
   AGP_SSH_ARGS+=(-R "127.0.0.1:$AGP_T_REMOTE_FORWARD_PORT:127.0.0.1:$AGP_T_LOCAL_PROXY_PORT")
}

agp_tunnel_launchd_label() {
   printf 'io.github.antigravity-proxy.tunnel.%s\n' "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"
}

agp_tunnel_master_info() {
   local cm
   cm="$(agp_tunnel_cm_path)"
   [ -S "$cm" ] || return 1
   ssh -O check -o "ControlPath=$cm" -o BatchMode=yes -o ConnectTimeout=5 \
      -p "$AGP_T_PORT" "$(agp_tunnel_target)" 2>&1
}

agp_tunnel_is_up() { agp_tunnel_master_info >/dev/null 2>&1; }

agp_tunnel_master_pid() {
   local out
   out="$(agp_tunnel_master_info 2>/dev/null)" || return 1
   printf '%s' "$out" | sed -n 's/.*pid=\([0-9][0-9]*\).*/\1/p'
}

agp_tunnel_select() {
   local want_all="0" ids="" a id
   for a in "$@"; do
      case "$a" in --all) want_all="1" ;; *) ids="$ids $a" ;; esac
   done
   if [ -n "$(printf '%s' "$ids" | tr -d ' ')" ]; then
      printf '%s\n' $ids
      return 0
   fi
   local idlist; idlist="$(agp_tunnel_ids)"
   [ -n "$idlist" ] || return 1
   # 默认集合 = 全部已配置隧道（旧的 enabled 字段不再参与选择）
   for id in $idlist; do
      printf '%s\n' "$id"
   done
}

agp_tunnel_one_start() {
   local id="$1"
   agp_tunnel_load "$id"
   agp_tunnel_validate
   agp_tunnel_set_paused "$id" 0
   if agp_tunnel_is_up; then
      info "[$AGP_T_ID] 隧道已在线（${AGP_T_HOST}，pid=$(agp_tunnel_master_pid)）"
      return 0
   fi
   mkdir -p "$HOME/.ssh" 2>/dev/null || true
   # 前置校验：本机代理可达 + 远端反向端口空闲（危险时直接报错，不启动）
   agp_require_local_proxy 127.0.0.1 "$AGP_T_LOCAL_PROXY_PORT"
   local pre_args pre_out
   pre_args=(-p "$AGP_T_PORT" -o BatchMode=yes -o ConnectTimeout=6)
   [ -n "$AGP_T_IDENTITY_FILE" ] && pre_args+=(-i "$AGP_T_IDENTITY_FILE")
   pre_out="$(ssh ${pre_args[@]+"${pre_args[@]}"} "$(agp_tunnel_target)" \
      "timeout 3 bash -c '</dev/tcp/127.0.0.1/$AGP_T_REMOTE_FORWARD_PORT' >/dev/null 2>&1 && echo inuse || echo free" 2>/dev/null)" || pre_out=""
   if [ "$pre_out" = "inuse" ]; then
      die "[$AGP_T_ID] 远端 127.0.0.1:${AGP_T_REMOTE_FORWARD_PORT} 已被占用：请先释放（可能是残留 ssh 进程或其它服务），未启动隧道。"
   fi
   agp_tunnel_build_args
   agp_log "tunnel start id=$AGP_T_ID target=$(agp_tunnel_target) remote_fwd=$AGP_T_REMOTE_FORWARD_PORT"
   local label; label="$(agp_tunnel_launchd_label "$AGP_T_ID")"
   launchctl remove "$label" 2>/dev/null || true
   if launchctl submit -l "$label" -- /usr/bin/ssh -N ${AGP_SSH_ARGS[@]+"${AGP_SSH_ARGS[@]}"} "$(agp_tunnel_target)" >/dev/null 2>&1; then
      local i=0
      while [ "$i" -lt 30 ]; do
         agp_tunnel_is_up && break
         sleep 0.3
         i=$((i + 1))
      done
      if ! agp_tunnel_is_up; then
         launchctl remove "$label" 2>/dev/null || true
         die "[$AGP_T_ID] 隧道建立失败：确认已配置 SSH 密钥（ssh-copy-id）、主机与端口可达"
      fi
   else
      ssh -f -N ${AGP_SSH_ARGS[@]+"${AGP_SSH_ARGS[@]}"} "$(agp_tunnel_target)" \
         || die "[$AGP_T_ID] 隧道建立失败：确认已配置 SSH 密钥（ssh-copy-id）、主机与端口可达"
      local i=0
      while [ "$i" -lt 12 ]; do
         agp_tunnel_is_up && break
         sleep 0.3
         i=$((i + 1))
      done
      agp_tunnel_is_up || die "[$AGP_T_ID] 控制通道不可用（$(agp_tunnel_cm_path)）"
   fi
   ok "[$AGP_T_ID] 已建立：$(agp_tunnel_target) 远端 127.0.0.1:${AGP_T_REMOTE_FORWARD_PORT} → 本机代理 127.0.0.1:${AGP_T_LOCAL_PROXY_PORT}"
}

cmd_tunnel_start() {
   agp_load_config
   local ids; ids="$(agp_tunnel_select "$@")" || die "没有启用中的隧道（先 tunnel list / 在 GUI 勾选启用）"
   local id rc=0
   for id in $ids; do
      ( agp_tunnel_one_start "$id" ) || rc=1
   done
   return "$rc"
}

agp_tunnel_one_stop() {
   local id="$1" cm pid
   agp_tunnel_load "$id"
   cm="$(agp_tunnel_cm_path)"
   if agp_tunnel_is_up; then
      pid="$(agp_tunnel_master_pid)"
      ssh -O exit -o "ControlPath=$cm" -o BatchMode=yes -o ConnectTimeout=5 \
         -p "$AGP_T_PORT" "$(agp_tunnel_target)" >/dev/null 2>&1 || true
      sleep 0.3
      agp_log "tunnel stop id=$id pid=$pid"
   fi
   rm -f "$cm" 2>/dev/null || true
   if agp_tunnel_is_up; then
      local p
      for p in $(pgrep -f "$cm" 2>/dev/null); do kill "$p" 2>/dev/null || true; done
   fi
   launchctl remove "$(agp_tunnel_launchd_label "$id")" 2>/dev/null || true
   agp_tunnel_set_paused "$id" 1
   ok "[$id] 隧道已停止（已挂起：自动重连不会再拉起它，点启动恢复）"
}

cmd_tunnel_stop() {
   agp_load_config
   local ids id
   ids="$(agp_tunnel_select "$@")" || ids="$(agp_tunnel_ids)"
   [ -n "$ids" ] || { info "没有可停止的隧道"; return 0; }
   for id in $ids; do agp_tunnel_one_stop "$id"; done
}

cmd_tunnel_ensure() {
   agp_load_config
   local ids id
   ids="$(agp_tunnel_select "$@")" || return 0
   for id in $ids; do
      agp_tunnel_load "$id"
      [ "$AGP_T_AUTO_RECONNECT" = "true" ] || continue
      if agp_tunnel_is_paused "$id"; then continue; fi
      if agp_tunnel_is_up; then continue; fi
      ( agp_tunnel_one_start "$id" >/dev/null 2>&1 ) || true
   done
   return 0
}

agp_tunnel_json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

agp_tunnel_one_json() {
   local id="$1" state="stopped" pid="" paused="false"
   agp_tunnel_load "$id"
   agp_tunnel_is_up && { state="online"; pid="$(agp_tunnel_master_pid)"; }
   agp_tunnel_is_paused "$id" && paused="true"
   printf '{"id":"%s","name":"%s","state":"%s","host":"%s","port":"%s","user":"%s","pid":"%s","enabled":%s,"paused":%s,"remote_forward_port":"%s","local_proxy_port":"%s"}' \
      "$(agp_tunnel_json_escape "$id")" \
      "$(agp_tunnel_json_escape "$AGP_T_NAME")" \
      "$state" \
      "$(agp_tunnel_json_escape "$AGP_T_HOST")" \
      "$(agp_tunnel_json_escape "$AGP_T_PORT")" \
      "$(agp_tunnel_json_escape "$AGP_T_USER")" \
      "$(agp_tunnel_json_escape "$pid")" \
      "$AGP_T_ENABLED" \
      "$paused" \
      "$(agp_tunnel_json_escape "$AGP_T_REMOTE_FORWARD_PORT")" \
      "$(agp_tunnel_json_escape "$AGP_T_LOCAL_PROXY_PORT")"
}

cmd_tunnel_list() {
   agp_load_config
   local a1=""; if [ $# -gt 0 ]; then a1="$1"; fi
   local json="0"; [ "$a1" = "--json" ] && json="1"
   local ids; ids="$(agp_tunnel_ids)"
   if [ "$json" = "1" ]; then
      printf '{"tunnels":['
      local first="1" id
      for id in $ids; do
         [ "$first" = "1" ] || printf ','
         first="0"
         agp_tunnel_one_json "$id"
      done
      printf ']}\n'
      return 0
   fi
   if [ -z "$ids" ]; then
      info "尚未配置任何隧道（GUI 里点「添加 SSH 隧道」或编辑 tunnels 数组）"
      return 0
   fi
   local id state
   agp_tunnel_prune_state
   for id in $ids; do
      agp_tunnel_load "$id"
      if agp_tunnel_is_up; then state="在线"; elif agp_tunnel_is_paused "$id"; then state="已暂停"; else state="未运行"; fi
      printf '%-10s %-8s %-16s %-6s %s\n' "$id" "$state" "$AGP_T_HOST" "$AGP_T_PORT" "$AGP_T_USER"
   done
}

cmd_tunnel_status() {
   local json="0" a1=""
   if [ $# -gt 0 ]; then
      if [ "$1" = "--json" ]; then json="1"; shift; fi
      if [ $# -gt 0 ]; then a1="$1"; fi
   fi
   agp_load_config
   if [ "$json" = "1" ] && [ -n "$a1" ]; then
      agp_tunnel_one_json "$a1"
      printf '\n'
      return 0
   fi
   if [ "$json" = "1" ]; then cmd_tunnel_list --json; return 0; fi
   cmd_tunnel_list
}

agp_tunnel_state_label() {
   local ids; ids="$(agp_tunnel_ids)" 2>/dev/null || true
   if [ -z "$ids" ]; then printf '未配置'; return 0; fi
   local total=0 online=0 id
   for id in $ids; do
      agp_tunnel_load "$id"
      total=$((total + 1))
      agp_tunnel_is_up && online=$((online + 1))
   done
   printf '%d/%d 在线' "$online" "$total"
}

# 确保存在可用的 SSH 私钥（不存在则生成 ed25519，无口令）；输出末行 KEY=<私钥路径>
cmd_tunnel_keygen() {
   agp_load_config
   local id="" ident key
   if [ $# -gt 0 ]; then id="$1"; fi
   if [ -n "$id" ]; then
      agp_tunnel_load "$id"
      ident="$AGP_T_IDENTITY_FILE"
   fi
   key="${ident:-$HOME/.ssh/id_ed25519}"
   case "$key" in "~"*) key="$HOME${key#~}" ;; esac
   if [ -f "$key" ]; then
      ok "私钥已存在：$key"
      printf 'KEY=%s\n' "$key"
      return 0
   fi
   mkdir -p "$HOME/.ssh" 2>/dev/null || true
   chmod 700 "$HOME/.ssh" 2>/dev/null || true
   ssh-keygen -t ed25519 -N "" -C "antigravity-proxy" -f "$key" >/dev/null 2>&1 \
      || die "生成 SSH 密钥失败（${key}）"
   chmod 600 "$key" 2>/dev/null || true
   chmod 644 "$key.pub" 2>/dev/null || true
   ok "已生成 SSH 密钥：$key"
   info "下一步：ssh-copy-id -i $key.pub -p <port> <user>@<host>"
   printf 'KEY=%s\n' "$key"
}

cmd_tunnel_ssh_check() {
   agp_load_config
   local id=""
   if [ $# -gt 0 ]; then id="$1"; fi
   [ -n "$id" ] || id="$(agp_tunnel_ids | head -n 1)"
   [ -n "$id" ] || die "尚未配置隧道"
   agp_tunnel_load "$id"
   agp_tunnel_validate
   AGP_SSH_ARGS=(-p "$AGP_T_PORT" -o BatchMode=yes -o ConnectTimeout=6)
   [ -n "$AGP_T_IDENTITY_FILE" ] && AGP_SSH_ARGS+=(-i "$AGP_T_IDENTITY_FILE")
   if ssh ${AGP_SSH_ARGS[@]+"${AGP_SSH_ARGS[@]}"} "$(agp_tunnel_target)" true 2>/dev/null; then
      ok "[$id] 免密登录可用：$(agp_tunnel_target)"
      return 0
   fi
   warn "[$id] 无法免密登录：$(agp_tunnel_target)"
   info "先在终端执行：ssh-copy-id -p $AGP_T_PORT $(agp_tunnel_target)"
   return 1
}
