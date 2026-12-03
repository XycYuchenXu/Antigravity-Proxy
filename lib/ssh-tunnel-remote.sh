#!/usr/bin/env bash
# lib/ssh-tunnel-remote.sh — 远端代理环境注入 + 自检（多隧道版）
#
# 远端：在 ~/.profile 写入带标记的代理块（幂等、可精确回滚），使远端会话拉起的
#      Antigravity language_server（Go）读到 HTTPS_PROXY / ALL_PROXY / grpc_proxy。
# 兼容 macOS 自带 bash 3.2。

AGP_TUNNEL_MARK_BEGIN="# >>> antigravity-proxy remote-ssh-proxy >>>"
AGP_TUNNEL_MARK_END="# <<< antigravity-proxy remote-ssh-proxy <<<"
agp_tunnel_ssh_exec() {
   agp_tunnel_build_args
   ssh ${AGP_SSH_ARGS[@]+"${AGP_SSH_ARGS[@]}"} "$(agp_tunnel_target)" "$@"
}

agp_tunnel_remote_install_one() {
   local id="$1" port out
   agp_tunnel_load "$id"
   agp_tunnel_validate
   port="$AGP_T_REMOTE_FORWARD_PORT"
   if ! agp_tunnel_is_up; then
      err "[$id] 隧道未运行：先启动（tunnel start ${id}），再注入远端环境"
      return 1
   fi
   agp_tunnel_build_args
   local probe
   probe="$(agp_tunnel_ssh_exec "grep -q 'antigravity-proxy remote-ssh-proxy' \"\$HOME/.profile\" 2>/dev/null && echo present || echo absent" 2>/dev/null)" || probe=""
   if [ "$probe" = "present" ]; then
      info "[$id] 远端已注入（端口 ${port}），无需重复操作"
      return 0
   fi
   out="$(ssh ${AGP_SSH_ARGS[@]+"${AGP_SSH_ARGS[@]}"} "$(agp_tunnel_target)" "PORT=$port bash -s" <<'AGP_REMOTE_EOF'
set -e
P="${PORT:?missing PORT}"
f="$HOME/.profile"
touch "$f"
awk 'BEGIN{skip=0}
     /^# >>> antigravity-proxy remote-ssh-proxy >>>/{skip=1;next}
     /^# <<< antigravity-proxy remote-ssh-proxy <<</{skip=0;next}
     skip==0{print}' "$f" > "$f.agp-tmp"
cat >> "$f.agp-tmp" <<BLOCK
# >>> antigravity-proxy remote-ssh-proxy >>>
# 由 antigravity-proxy 写入；移除：antigravity-proxy tunnel remote uninstall
export HTTP_PROXY=http://127.0.0.1:$P
export HTTPS_PROXY=http://127.0.0.1:$P
export ALL_PROXY=http://127.0.0.1:$P
export http_proxy=http://127.0.0.1:$P
export https_proxy=http://127.0.0.1:$P
export all_proxy=http://127.0.0.1:$P
export grpc_proxy=http://127.0.0.1:$P
export NO_PROXY=localhost,127.0.0.1,::1
export no_proxy=localhost,127.0.0.1,::1
# <<< antigravity-proxy remote-ssh-proxy <<<
BLOCK
mv "$f.agp-tmp" "$f"
bash -lc 'printf "%s\n" "${HTTPS_PROXY:-}"' 2>/dev/null || true
AGP_REMOTE_EOF
)" || die "[$id] 远端写入失败：$(printf '%s' "$out" | tail -3)"
   if printf '%s' "$out" | grep -q '127.0.0.1:'; then
      ok "[$id] 远端代理环境已写入 ~/.profile（HTTPS_PROXY=${out}）"
   else
      warn "[$id] 远端写入完成，但回读未取到 HTTPS_PROXY（.profile 可能未被登录 shell 读取）"
   fi
}

agp_tunnel_remote_uninstall_one() {
   local id="$1" out
   agp_tunnel_load "$id"
   agp_tunnel_validate
   agp_tunnel_build_args
   out="$(ssh ${AGP_SSH_ARGS[@]+"${AGP_SSH_ARGS[@]}"} "$(agp_tunnel_target)" "bash -s" <<'AGP_REMOTE_EOF'
set -e
f="$HOME/.profile"
if [ ! -f "$f" ] || ! grep -q 'antigravity-proxy remote-ssh-proxy' "$f"; then
   echo "absent"; exit 0
fi
awk 'BEGIN{skip=0}
     /^# >>> antigravity-proxy remote-ssh-proxy >>>/{skip=1;next}
     /^# <<< antigravity-proxy remote-ssh-proxy <<</{skip=0;next}
     skip==0{print}' "$f" > "$f.agp-tmp"
mv "$f.agp-tmp" "$f"
echo "removed"
AGP_REMOTE_EOF
)" || die "[$id] 远端清理失败：$(printf '%s' "$out" | tail -3)"
   case "$out" in
      *removed*) ok "[$id] 远端代理环境已移除（仅删除标记块）" ;;
      *) info "[$id] 远端本来就没有代理块" ;;
   esac
}

agp_tunnel_remote_status_one() {
   local id="$1" out
   agp_tunnel_load "$id"
   agp_tunnel_validate
   agp_tunnel_build_args
   out="$(ssh ${AGP_SSH_ARGS[@]+"${AGP_SSH_ARGS[@]}"} "$(agp_tunnel_target)" \
      "if grep -q 'antigravity-proxy remote-ssh-proxy' \"\$HOME/.profile\" 2>/dev/null; then echo present; else echo absent; fi" 2>/dev/null)" || out="unreachable"
   case "$out" in
      present) ok "[$id] 远端 ~/.profile：已配置代理块" ;;
      absent) info "[$id] 远端 ~/.profile：未配置" ;;
      *) warn "[$id] 远端不可达（隧道是否在线？）" ;;
   esac
}

agp_tunnel_foreach() {
   local fn="$1"; shift
   local ids id rc=0
   ids="$(agp_tunnel_select "$@")" || ids="$(agp_tunnel_ids)"
   [ -n "$ids" ] || { info "尚未配置隧道"; return 0; }
   for id in $ids; do
      "$fn" "$id" || rc=1
   done
   return $rc
}

cmd_tunnel_remote_install()   { agp_load_config; agp_tunnel_foreach agp_tunnel_remote_install_one "$@"; }
cmd_tunnel_remote_uninstall() { agp_load_config; agp_tunnel_foreach agp_tunnel_remote_uninstall_one "$@"; }
cmd_tunnel_remote_status()    { agp_load_config; agp_tunnel_foreach agp_tunnel_remote_status_one "$@"; }

agp_tunnel_check_one() {
   local id="$1" port okc=0 fail=0 reach ip prof
   agp_tunnel_load "$id"
   agp_tunnel_validate
   port="$AGP_T_REMOTE_FORWARD_PORT"
   if ! agp_tunnel_is_up; then
      err "[$id] 隧道未运行：先点「启动」，再自检"
      return 1
   fi
   printf '== 自检隧道 [%s] %s ==\n' "$id" "$(agp_tunnel_target)"
   if agp_tunnel_is_up; then
      ok "1/4 控制通道在线（pid=$(agp_tunnel_master_pid)）"; okc=$((okc + 1))
   else
      err "1/4 控制通道不在线（先 tunnel start ${id}）"; fail=$((fail + 1))
   fi
   reach="$(agp_tunnel_ssh_exec "timeout 3 bash -c '</dev/tcp/127.0.0.1/$port' >/dev/null 2>&1 && echo OK || echo FAIL" 2>/dev/null)" || reach="FAIL"
   if [ "$reach" = "OK" ]; then
      ok "2/4 远端 127.0.0.1:$port 可连接（反向转发已生效）"; okc=$((okc + 1))
   else
      err "2/4 远端 127.0.0.1:$port 不可连接"; fail=$((fail + 1))
   fi
   ip="$(agp_tunnel_ssh_exec "curl -s -m 10 -x http://127.0.0.1:$port https://ipinfo.io/json" 2>/dev/null)" || ip=""
   if printf '%s' "$ip" | grep -q '"country"'; then
      ok "3/4 远端经代理可达外网：$(printf '%s' "$ip" | sed -n 's/.*"country": *"\([A-Z]*\)".*/\1/p') $(printf '%s' "$ip" | sed -n 's/.*"org": *"\([^"]*\)".*/\1/p')"
      okc=$((okc + 1))
   else
      err "3/4 远端经代理无法访问外网（本机代理是否在运行？）"; fail=$((fail + 1))
   fi
   prof="$(agp_tunnel_ssh_exec "grep -q 'antigravity-proxy remote-ssh-proxy' \"\$HOME/.profile\" 2>/dev/null && echo present || echo absent" 2>/dev/null)" || prof="absent"
   if [ "$prof" = "present" ]; then
      ok "4/4 远端 ~/.profile 已注入代理环境"; okc=$((okc + 1))
   else
      warn "4/4 远端 ~/.profile 未注入（tunnel remote install ${id}）"; fail=$((fail + 1))
   fi
   printf '== [%s] %d 项通过，%d 项待处理 ==\n' "$id" "$okc" "$fail"
   [ "$fail" -eq 0 ]
}

cmd_tunnel_check() {
   agp_load_config
   local ids id rc=0
   ids="$(agp_tunnel_select "$@")" || ids="$(agp_tunnel_ids)"
   [ -n "$ids" ] || { info "尚未配置隧道"; return 0; }
   for id in $ids; do
      agp_tunnel_check_one "$id" || rc=1
   done
   return $rc
}

cmd_tunnel() {
   local sub=""
   if [ $# -gt 0 ]; then sub="$1"; shift; fi
   case "$sub" in
      ""|list)       cmd_tunnel_list "$@" ;;
      status)        cmd_tunnel_status "$@" ;;
      start)         cmd_tunnel_start "$@" ;;
      stop)          cmd_tunnel_stop "$@" ;;
      restart)       cmd_tunnel_stop "$@"; cmd_tunnel_start "$@" ;;
      ensure)        cmd_tunnel_ensure "$@" ;;
      check)         cmd_tunnel_check "$@" ;;
      ssh-check)     cmd_tunnel_ssh_check "$@" ;;
      keygen)        cmd_tunnel_keygen "$@" ;;
      remote)        local r=""; if [ $# -gt 0 ]; then r="$1"; shift; fi
                     case "$r" in
                        install)   cmd_tunnel_remote_install "$@" ;;
                        uninstall) cmd_tunnel_remote_uninstall "$@" ;;
                        status|"") cmd_tunnel_remote_status "$@" ;;
                        *) die "用法: antigravity-proxy tunnel remote [install|uninstall|status]" ;;
                     esac ;;
      *) die "用法: antigravity-proxy tunnel [list|start|stop|restart|ensure|status|check|ssh-check|remote] [id ...]" ;;
   esac
}
