#!/bin/bash
# lib/update-watchdog.sh — Gemini 更新重启看护器
# 场景：Gemini 在代理模式下被启动后，其内置更新器安装更新并自行重启。
#       重启若由应用自己发起（LaunchServices / 私有更新器），新实例不会继承我们的
#       代理环境。看护器监测原进程退出后的短窗口，一旦出现"未带代理环境"的继承者，
#       立即纠正：结束继承者并经本工具以代理模式重新启动（新版本应用）。
# 参数: $1=AGP_ROOT  $2=target(gemini)  $3=原进程pid  $4=继承者观察秒数(默认120)
# 说明: 若退出是用户经本工具 stop 主动所为（stop 标记文件），看护器直接退出不纠偏。
set -u
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

AGP_ROOT="$1"
target="$2"
orig_pid="$3"
grace="${4:-120}"

# 新版 Antigravity 已原生支持免 TUN 代理，不再干预 desktop 目标
[ "$target" = "desktop" ] && exit 0

name="Gemini"

start_ts="$(date +%s)"
AGP_USER_DIR="${AGP_USER_DIR:-$HOME/Library/Application Support/AntigravityProxy}"
state_dir="$AGP_USER_DIR/state"
log_dir="$AGP_USER_DIR/logs"
mkdir -p "$state_dir" "$log_dir" 2>/dev/null || true
stamp="$state_dir/stop-$target.stamp"

# 等待原进程退出（每 2 秒轮询；原进程可能长时间存活）
while kill -0 "$orig_pid" 2>/dev/null; do
  sleep 2
done

# 原进程退出后再检查 stop 标记：只要是在本会话启动后主动 stop（或最近 60 秒内 stop），不纠偏
if [ -f "$stamp" ]; then
  mark="$(stat -f %m "$stamp" 2>/dev/null || echo 0)"
  now="$(date +%s)"
  if [ "$mark" -ge "$start_ts" ] || [ $((now - mark)) -lt 60 ]; then
    exit 0
  fi
fi

# 判断某个 pid 是否处于“代理模式”：检查是否携带代理环境变量
successor_ok() {
  local pid="$1"
  ps -E -p "$pid" 2>/dev/null | grep -qE 'HTTPS_PROXY=' || return 1
  return 0
}

# 观察继承者窗口
deadline=$(( $(date +%s) + grace ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  newpid="$(ps -Ao pid=,comm= 2>/dev/null | awk -v n="/Contents/MacOS/$name" '
    {
      pid = $1
      sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
      if (length($0) >= length(n) && substr($0, length($0) - length(n) + 1) == n) {
        print pid; exit
      }
    }
  ')"
  if [ -n "$newpid" ] && [ "$newpid" != "$orig_pid" ]; then
    if ! successor_ok "$newpid"; then
      # 继承者未带代理环境：纠正为代理模式
      kill "$newpid" 2>/dev/null || true
      sleep 2
      for p in $(ps -Ao pid=,comm= 2>/dev/null | awk -v n="/Contents/MacOS/$name" '
        {
          pid = $1
          sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
          if (length($0) >= length(n) && substr($0, length($0) - length(n) + 1) == n) {
            print pid
          }
        }
      '); do
        kill "$p" 2>/dev/null || true
      done
      sleep 1
      # 再次检查 stop 标记，避免杀进程窗口内用户主动 stop 后被误拉起
      if [ -f "$stamp" ]; then
        mark="$(stat -f %m "$stamp" 2>/dev/null || echo 0)"
        now="$(date +%s)"
        if [ "$mark" -ge "$start_ts" ] || [ $((now - mark)) -lt 60 ]; then
          exit 0
        fi
      fi
      AGP_NO_INSTANCE_WARN=1 AGP_ROOT="$AGP_ROOT" \
        "$AGP_ROOT/bin/antigravity-proxy" launch "$target" >/dev/null 2>&1
      echo "$(date '+%F %T') watchdog: $name 更新重启已纠正为代理模式 (successor=$newpid)" \
        >> "$log_dir/watchdog.log" 2>/dev/null || true
    fi
    exit 0
  fi
  sleep 2
done
