#!/usr/bin/env bash
# lib/gemini-sni.sh — Gemini OAuth 443 SNI 透明转发助手管理
# 不修改原版 Gemini.app，不开启全局 TUN；仅在用户显式授权后，
# 通过 /usr/local/lib/agp/agp-sni-helper 提供免密启停/卸载接口。

AGP_SNI_BASE_DIR="/usr/local/lib/agp"
AGP_SNI_HELPER="$AGP_SNI_BASE_DIR/agp-sni-helper"
# 443 助手二进制所在目录：
# - 安装后引擎位于 <App>.app/Contents/Resources/engine，助手在同级 Contents/Helpers；
# - 开发态在临时构建目录 $(agp_build_dir)/Antigravity Proxy.app/Contents/Helpers（旧版可能在 dist/）。
agp_sni_helpers_dir() {
  local candidates d
  candidates="$(cd "$AGP_ROOT/../.." 2>/dev/null && pwd)/Helpers"
  candidates="$candidates
$(agp_build_dir 2>/dev/null)/Antigravity Proxy.app/Contents/Helpers
$AGP_ROOT/dist/Antigravity Proxy.app/Contents/Helpers"
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    if [ -x "$d/agp-sni-proxy" ] && [ -x "$d/agp-sni-helper" ]; then printf '%s\n' "$d"; return 0; fi
  done <<EOF
$candidates
EOF
  printf '%s\n' "$AGP_ROOT/dist/Antigravity Proxy.app/Contents/Helpers"
}

AGP_SNI_PROXY="$AGP_SNI_BASE_DIR/agp-sni-proxy"
AGP_SNI_SUDOERS="/etc/sudoers.d/agp-gemini-sni"

# agp_sni_status_json — 只读返回 JSON 状态（未安装也可调用，附带 needs_update 哈希对比）
agp_sni_status_json() {
  local helper_out=""
  if [ -x "$AGP_SNI_HELPER" ]; then
    helper_out="$("$AGP_SNI_HELPER" status 2>/dev/null || true)"
  fi

  agp_load_config >/dev/null 2>&1 || true
  local port="0"
  if [ -n "${_AGP_CONFIG_FILE:-}" ] && [ -f "$_AGP_CONFIG_FILE" ]; then
    port="$(agp_cfg_get proxy.port 0)"
  fi

  local dist_helpers; dist_helpers="$(agp_sni_helpers_dir)"
  python3 - "$AGP_SNI_HELPER" "$AGP_SNI_PROXY" "$AGP_SNI_SUDOERS" "$port" "$dist_helpers" "$helper_out" <<'PYEOF'
import hashlib, json, os, socket, sys

helper, proxy, sudoers, port_str, dist_helpers, helper_out = sys.argv[1:7]

def sha256(path):
    try:
        h = hashlib.sha256()
        with open(path, "rb") as f:
            for chunk in iter(lambda: f.read(65536), b""):
                h.update(chunk)
        return h.hexdigest()
    except Exception:
        return None

data = None
if helper_out:
    try:
        parsed = json.loads(helper_out)
        if isinstance(parsed, dict):
            data = parsed
    except Exception:
        data = None

if data is None:
    try:
        port = int(port_str)
    except Exception:
        port = 0

    installed = os.path.isfile(helper) and os.access(helper, os.X_OK) and os.path.isfile(proxy) and os.access(proxy, os.X_OK)
    authorized = installed and os.path.exists(sudoers)

    hosts_present = False
    try:
        with open("/etc/hosts", "r", encoding="utf-8") as f:
            for line in f:
                if line.strip() == "# >>> antigravity-proxy (gemini-oauth-443) >>>":
                    hosts_present = True
                    break
    except Exception:
        pass

    def probe(fam, addr):
        try:
            s = socket.socket(fam, socket.SOCK_STREAM)
            s.settimeout(0.25)
            err = s.connect_ex(addr)
            s.close()
            return err == 0
        except Exception:
            return False

    listening = probe(socket.AF_INET, ("127.88.43.1", 443)) and probe(socket.AF_INET6, ("::1", 443))
    data = {
        "installed": installed,
        "authorized": authorized,
        "enabled": bool(hosts_present and listening),
        "hosts_present": hosts_present,
        "proxy_listening": listening,
        "orphaned_hosts": bool(hosts_present and not listening),
        "proxy_port": port,
        "alias_ip": "127.88.43.1"
    }

needs_update = False
if data.get("installed"):
    src_h = os.path.join(dist_helpers, "agp-sni-helper")
    src_p = os.path.join(dist_helpers, "agp-sni-proxy")
    if os.path.isfile(src_h) and os.path.isfile(src_p):
        if sha256(helper) != sha256(src_h) or sha256(proxy) != sha256(src_p):
            needs_update = True

data["needs_update"] = needs_update
print(json.dumps(data, sort_keys=True))
PYEOF
}

# agp_sni_install [--gui] [--enable]
# 从 dist/Antigravity Proxy.app/Contents/Helpers 安装冻结副本到 /usr/local/lib/agp，
# 并用 visudo -cf 校验后写入精确白名单 /etc/sudoers.d/agp-gemini-sni。
agp_sni_install() {
  local use_gui="0" do_enable="0"
  for arg in "$@"; do
    case "$arg" in
      --gui) use_gui="1" ;;
      --enable) do_enable="1" ;;
      *) die "未知参数: $arg" ;;
    esac
  done

  agp_load_config
  local helpers_dir; helpers_dir="$(agp_sni_helpers_dir)"
  local src_helper="$helpers_dir/agp-sni-helper"
  local src_proxy="$helpers_dir/agp-sni-proxy"
  if [ ! -x "$src_helper" ] || [ ! -x "$src_proxy" ]; then
    die "缺少 443 助手二进制（请先运行 ./gui/build.sh 构建项目产物）"
  fi

  local cur_user
  cur_user="$(id -un)"
  case "$cur_user" in
    *[!A-Za-z0-9._-]*|"") die "当前用户名非法: $cur_user" ;;
  esac

  local tmpdir
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "$tmpdir"' RETURN

  local sudoers_tmp="$tmpdir/agp-gemini-sni"
  cat > "$sudoers_tmp" <<EOF
$cur_user ALL=(root) NOPASSWD: $AGP_SNI_HELPER enable, $AGP_SNI_HELPER disable, $AGP_SNI_HELPER status, $AGP_SNI_HELPER uninstall
EOF
  chmod 0440 "$sudoers_tmp"

  local cfg_tmp="$tmpdir/config_path.txt"
  printf '%s\n' "$_AGP_CONFIG_FILE" > "$cfg_tmp"

  local run_sh="$tmpdir/install-root.sh"
  cat > "$run_sh" <<'SH_EOF'
#!/usr/bin/env bash
set -euo pipefail
SRC_HELPER="$1"
SRC_PROXY="$2"
SRC_SUDOERS="$3"
SRC_CFGPATH="$4"
DO_ENABLE="$5"

/usr/sbin/visudo -cf "$SRC_SUDOERS" >/dev/null

# 若旧实例正在运行，先清理 hosts 与进程再覆盖二进制
if [ -x /usr/local/lib/agp/agp-sni-helper ]; then
  /usr/local/lib/agp/agp-sni-helper disable >/dev/null 2>&1 || true
fi

/usr/bin/install -d -o root -g wheel -m 0755 /usr/local/lib
/usr/bin/install -d -o root -g wheel -m 0755 /usr/local/lib/agp
/usr/bin/install -d -o root -g wheel -m 0700 /usr/local/lib/agp/run
/usr/bin/install -o root -g wheel -m 0755 "$SRC_HELPER" /usr/local/lib/agp/agp-sni-helper
/usr/bin/install -o root -g wheel -m 0755 "$SRC_PROXY" /usr/local/lib/agp/agp-sni-proxy
/usr/bin/install -o root -g wheel -m 0644 "$SRC_CFGPATH" /usr/local/lib/agp/config_path.txt
/usr/bin/install -o root -g wheel -m 0440 "$SRC_SUDOERS" /etc/sudoers.d/agp-gemini-sni

if [ "$DO_ENABLE" = "1" ]; then
  /usr/local/lib/agp/agp-sni-helper enable
fi
SH_EOF
  chmod 0755 "$run_sh"

  if [ "$(id -u)" = "0" ]; then
    "$run_sh" "$src_helper" "$src_proxy" "$sudoers_tmp" "$cfg_tmp" "$do_enable"
  elif [ "$use_gui" = "1" ]; then
    local q_cmd
    q_cmd="$(python3 -c 'import shlex,sys; print(" ".join(shlex.quote(a) for a in sys.argv[1:]))' \
      "$run_sh" "$src_helper" "$src_proxy" "$sudoers_tmp" "$cfg_tmp" "$do_enable")"
    local as_cmd
    as_cmd="$(python3 -c 'import json,sys; print("do shell script " + json.dumps(sys.argv[1]) + " with administrator privileges")' "$q_cmd")"
    local os_out os_rc=0
    os_out="$(/usr/bin/osascript -e "$as_cmd" 2>&1)" || os_rc=$?
    if [ "$os_rc" != "0" ]; then
      die "${os_out:-管理员授权已取消或失败}"
    fi
    [ -n "$os_out" ] && printf '%s\n' "$os_out"
  else
    info "需要一次管理员密码以安装根属 443 助手到 /usr/local/lib/agp 并写入 sudoers 白名单："
    sudo "$run_sh" "$src_helper" "$src_proxy" "$sudoers_tmp" "$cfg_tmp" "$do_enable"
  fi
  ok "Gemini 443 免密助手已就绪（以后开关与撤销均无需密码）"
}

agp_sni_require_authorized() {
  if [ ! -x "$AGP_SNI_HELPER" ] || [ ! -f "$AGP_SNI_SUDOERS" ]; then
    die "尚未授权安装 443 助手。请先在 GUI 点击「授权并开启」或运行: antigravity-proxy gemini-sni install"
  fi
}

agp_sni_enable() {
  agp_sni_require_authorized
  local out rc=0
  out="$(sudo -n "$AGP_SNI_HELPER" enable 2>&1)" || rc=$?
  if [ "$rc" = "0" ]; then
    [ -n "$out" ] && printf '%s\n' "$out"
    return 0
  fi
  die "${out:-免密调用 443 助手 enable 失败}"
}

agp_sni_disable() {
  agp_sni_require_authorized
  local out rc=0
  out="$(sudo -n "$AGP_SNI_HELPER" disable 2>&1)" || rc=$?
  if [ "$rc" = "0" ]; then
    [ -n "$out" ] && printf '%s\n' "$out"
    return 0
  fi
  die "${out:-免密调用 443 助手 disable 失败}"
}

agp_sni_uninstall() {
  if [ ! -x "$AGP_SNI_HELPER" ] && [ ! -f "$AGP_SNI_SUDOERS" ] && [ ! -d "$AGP_SNI_BASE_DIR" ]; then
    ok "443 助手未安装，无需撤销"
    return 0
  fi
  if [ -x "$AGP_SNI_HELPER" ]; then
    local out rc=0
    out="$(sudo -n "$AGP_SNI_HELPER" uninstall 2>&1)" || rc=$?
    if [ "$rc" = "0" ]; then
      [ -n "$out" ] && printf '%s\n' "$out"
      return 0
    fi
    die "${out:-未能免密卸载 /usr/local/lib/agp}"
  fi
  die "未能免密卸载 /usr/local/lib/agp（若 sudoers 已损坏，可用 sudo rm -rf /usr/local/lib/agp /etc/sudoers.d/agp-gemini-sni 清理）"
}

cmd_gemini_sni() {
  local sub="${1:-status}"
  [ $# -gt 0 ] && shift
  case "$sub" in
    status)
      agp_sni_status_json ;;
    install)
      agp_sni_require_443_free
      agp_sni_install "$@" ;;
    enable)
      agp_sni_require_443_free
      agp_sni_enable ;;
    disable)
      agp_sni_disable ;;
    uninstall)
      agp_sni_uninstall ;;
    *)
      die "用法: gemini-sni [status|install [--gui] [--enable]|enable|disable|uninstall]" ;;
  esac
}
