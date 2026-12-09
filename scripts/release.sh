#!/usr/bin/env bash
# scripts/release.sh — 生成 macOS 分发产物（zip / dmg / 可选 pkg + 校验和）
# 产物目录：dist/release/（已被 .gitignore 忽略，不入库）
# 用法：
#   ./scripts/release.sh            # .zip + .dmg + SHA256SUMS.txt
#   ./scripts/release.sh --pkg      # 额外生成系统安装包（.pkg，需管理员安装）
#   ./scripts/release.sh --publish  # 构建后上传 GitHub Release，并删除本地产物
#   ./scripts/release.sh --skip-build   # 复用已有构建
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$AGP_ROOT/lib/common.sh"

BUILD_PKG="0"
SKIP_BUILD="0"
PUBLISH="0"
KEEP_ARTIFACTS="1"
for arg in "$@"; do
  case "$arg" in
    --pkg) BUILD_PKG="1" ;;
    --skip-build) SKIP_BUILD="1" ;;
    --publish) PUBLISH="1"; KEEP_ARTIFACTS="0" ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "未知参数: $arg" >&2; exit 2 ;;
  esac
done

VER="$AGP_VERSION"
APP_NAME="Antigravity Proxy"
SRC_APP="$(agp_build_dir)/$APP_NAME.app"
RELEASE_DIR="$AGP_ROOT/dist/release"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/agp-release.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
NAME="Antigravity-Proxy-$VER"

echo "=== 生成分发产物 $NAME （arm64 / ad-hoc 签名）==="

# ---------- 1. 构建 ----------
if [ "$SKIP_BUILD" != "1" ]; then
  info "构建 GUI..."
  "$AGP_ROOT/gui/build.sh" >/dev/null
fi
[ -d "$SRC_APP" ] || die "未找到构建产物: $SRC_APP"

# ---------- 2. 组装自包含 app（引擎放进包内） ----------
rm -rf "$STAGE"
mkdir -p "$STAGE"
ditto "$SRC_APP" "$STAGE/$APP_NAME.app"
BUNDLE="$STAGE/$APP_NAME.app"
ENGINE="$BUNDLE/Contents/Resources/engine"
rm -rf "$ENGINE"
mkdir -p "$ENGINE/gui"
cp -R "$AGP_ROOT/bin" "$AGP_ROOT/lib" "$AGP_ROOT/sni" "$ENGINE/"
cp "$AGP_ROOT/config.example.json" "$ENGINE/"
cp "$AGP_ROOT/gui/AppIcon.icns" "$ENGINE/gui/" 2>/dev/null || true
chmod +x "$ENGINE/bin/antigravity-proxy" "$BUNDLE/Contents/MacOS/AntigravityProxy"
rm -f "$BUNDLE/Contents/MacOS/antigravity-proxy-cli"

# ---------- 3. ad-hoc 签名（arm64 必需；正式分发请换 Developer ID + notarize） ----------
xattr -cr "$BUNDLE" 2>/dev/null || true
codesign --force --deep --sign - --timestamp=none "$BUNDLE" >/dev/null 2>&1 \
  || warn "ad-hoc 签名失败（可能仍可运行）"
codesign --verify --deep --strict "$BUNDLE" >/dev/null 2>&1 && ok "签名校验通过（ad-hoc）" || warn "签名校验未通过"

# ---------- 4. zip ----------
mkdir -p "$RELEASE_DIR"
rm -f "$RELEASE_DIR/$NAME.zip"
ditto -c -k --sequesterRsrc --keepParent "$BUNDLE" "$RELEASE_DIR/$NAME.zip"
ok "已生成: dist/release/$NAME.zip"

# ---------- 5. dmg（含 Applications 快捷方式与安装说明） ----------
DMG_ROOT="$STAGE/dmgroot"
rm -rf "$DMG_ROOT"
mkdir -p "$DMG_ROOT"
ditto "$BUNDLE" "$DMG_ROOT/$APP_NAME.app"
ln -s /Applications "$DMG_ROOT/Applications"
cat > "$DMG_ROOT/安装说明.txt" <<'TXT'
Antigravity Proxy（macOS，arm64）

安装
  1. 把 “Antigravity Proxy.app” 拖到右侧 Applications 文件夹
  2. 首次打开若提示“无法验证开发者”：在应用上右键 → 打开；或执行
       xattr -dr com.apple.quarantine "/Applications/Antigravity Proxy.app"

使用
  - 打开 App，点「代理启动」即用代理模式启动 Gemini 桌面版
  - 如需登录/刷新，可按需开启「Gemini OAuth 443 通道」
  - 远端 SSH 隧道：在「远端 SSH 隧道」卡片里填服务器、添加行、点启动

数据位置（卸载时一并删除即可）
  ~/Library/Application Support/AntigravityProxy/   # 配置 / 日志 / 状态

命令行（可选）
  sudo ln -sf "/Applications/Antigravity Proxy.app/Contents/Resources/engine/bin/antigravity-proxy" /usr/local/bin/antigravity-proxy

卸载
  rm -rf "/Applications/Antigravity Proxy.app" ~/Library/Application\ Support/AntigravityProxy
TXT
rm -f "$RELEASE_DIR/$NAME.dmg"
hdiutil create -quiet -volname "$APP_NAME" -srcfolder "$DMG_ROOT" -ov -format UDZO \
  "$RELEASE_DIR/$NAME.dmg" >/dev/null
hdiutil verify "$RELEASE_DIR/$NAME.dmg" >/dev/null 2>&1 && ok "DMG 校验通过" || warn "DMG 校验未通过"
ok "已生成: dist/release/$NAME.dmg"

# ---------- 6. 可选 pkg（系统安装包，装到 /Applications 并建立 CLI 链接） ----------
if [ "$BUILD_PKG" = "1" ]; then
  PKG_ROOT="$STAGE/pkgroot"
  rm -rf "$PKG_ROOT"
  mkdir -p "$PKG_ROOT/Applications"
  ditto "$BUNDLE" "$PKG_ROOT/Applications/$APP_NAME.app"

  PKG_SCRIPTS="$STAGE/pkgscripts"
  rm -rf "$PKG_SCRIPTS"
  mkdir -p "$PKG_SCRIPTS"
  cat > "$PKG_SCRIPTS/postinstall" <<'POST'
#!/usr/bin/env bash
set -e
TARGET="/Applications/Antigravity Proxy.app/Contents/Resources/engine/bin/antigravity-proxy"
if [ -x "$TARGET" ]; then
  mkdir -p /usr/local/bin
  ln -sfn "$TARGET" /usr/local/bin/antigravity-proxy
fi
chmod -R go-w "/Applications/Antigravity Proxy.app" 2>/dev/null || true
exit 0
POST
  chmod +x "$PKG_SCRIPTS/postinstall"

  rm -f "$RELEASE_DIR/$NAME.pkg"
  pkgbuild --root "$PKG_ROOT" \
    --identifier "io.github.antigravity-proxy" \
    --version "$VER" \
    --install-location "/" \
    --scripts "$PKG_SCRIPTS" \
    "$RELEASE_DIR/$NAME.pkg" >/dev/null
  ok "已生成: dist/release/$NAME.pkg"
fi

# ---------- 7. 校验和 ----------
( cd "$RELEASE_DIR" && shasum -a 256 $NAME.* | tee SHA256SUMS.txt >/dev/null )
ok "已生成: dist/release/SHA256SUMS.txt"

# ---------- 8. 可选：上传 GitHub Release（本地构建，云端只托管产物） ----------
if [ "$PUBLISH" = "1" ]; then
  GH="$(command -v gh || true)"
  [ -n "$GH" ] || GH="/opt/homebrew/bin/gh"
  [ -x "$GH" ] || die "未找到 gh CLI，无法发布"
  TAG="v$VER"
  info "发布 Release $TAG ..."
  "$GH" release create "$TAG" "$RELEASE_DIR"/* \
    --repo XycYuchenXu/Antigravity-Proxy \
    --title "$TAG" --generate-notes >/dev/null 2>&1 \
    || die "发布失败（检查 gh 登录或 tag 是否已存在）"
  ok "已发布: https://github.com/XycYuchenXu/Antigravity-Proxy/releases/tag/$TAG"
  if [ "$KEEP_ARTIFACTS" = "0" ]; then
    rm -rf "$RELEASE_DIR"
    ok "已删除本地构建产物（dist/release）"
  fi
fi

echo
if [ -d "$RELEASE_DIR" ]; then
  echo "产物目录: $RELEASE_DIR"
  ls -lh "$RELEASE_DIR" | sed -n '2,20p'
  echo
fi
info "提示：当前为 ad-hoc 签名、未公证；外发时首次打开需右键→打开，或 xattr -dr com.apple.quarantine"
info "正式分发请使用 Developer ID 证书并 notarize（脚本中 codesign 行可替换）。"
