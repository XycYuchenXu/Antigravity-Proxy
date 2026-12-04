#!/usr/bin/env bash
# gui/build.sh — 编译 GUI 应用
# 产物输出到临时构建目录（默认 ${TMPDIR}/agp-build），不再在项目里保留 .app；
# 安装由 scripts/install.sh 负责，发布由 scripts/release.sh 负责。
set -euo pipefail

GUI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGP_ROOT="$(cd "$GUI_DIR/.." && pwd)"
BUILD_DIR="${AGP_BUILD_DIR:-${TMPDIR:-/tmp}/agp-build}"
APP="$BUILD_DIR/Antigravity Proxy.app"

command -v swiftc >/dev/null 2>&1 || { echo "未找到 swiftc（需要 Xcode 或 Command Line Tools）" >&2; exit 1; }

mkdir -p "$APP/Contents/MacOS"

AGP_VERSION="$(sed -n 's/^AGP_VERSION="\([^"]*\)"/\1/p' "$AGP_ROOT/lib/common.sh" | head -n 1)"
AGP_VERSION="${AGP_VERSION:-1.2.0}"

# 生成项目路径与版本常量（安装后位置不变，因此可烘焙绝对路径）
cat > "$GUI_DIR/Sources/Generated.swift" <<EOF
// 由 build.sh 生成
let AGP_ROOT = "$AGP_ROOT"
let AGP_VERSION = "$AGP_VERSION"
EOF

echo "编译 SwiftUI 应用..."
TMP_BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_BUILD_DIR"' EXIT
swiftc -O \
  -o "$TMP_BUILD_DIR/AntigravityProxy" \
  "$GUI_DIR/Sources/Generated.swift" \
  "$GUI_DIR/Sources/UpdateChecker.swift" \
  "$GUI_DIR/Sources/UpdateProgress.swift" \
  "$GUI_DIR/Sources/main.swift"
mv -f "$TMP_BUILD_DIR/AntigravityProxy" "$APP/Contents/MacOS/AntigravityProxy"

echo "编译 Gemini 443 SNI 原生助手..."
mkdir -p "$APP/Contents/Helpers"
swiftc -O \
  -o "$TMP_BUILD_DIR/agp-sni-proxy" \
  "$AGP_ROOT/sni/agp-sni-proxy.swift"
mv -f "$TMP_BUILD_DIR/agp-sni-proxy" "$APP/Contents/Helpers/agp-sni-proxy"

swiftc -O \
  -o "$TMP_BUILD_DIR/agp-sni-helper" \
  "$AGP_ROOT/sni/agp-sni-helper.swift"
mv -f "$TMP_BUILD_DIR/agp-sni-helper" "$APP/Contents/Helpers/agp-sni-helper"

# 图标：项目内置 icns（由 /tmp 生成脚本一次性产出并入库）
ICON_SRC="$AGP_ROOT/gui/AppIcon.icns"
if [ -f "$ICON_SRC" ]; then
  mkdir -p "$APP/Contents/Resources"
  cp "$ICON_SRC" "$APP/Contents/Resources/AppIcon.icns"
fi
if [ -f "$AGP_ROOT/LICENSE" ]; then
  cp "$AGP_ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Antigravity Proxy</string>
  <key>CFBundleDisplayName</key><string>Antigravity Proxy</string>
  <key>CFBundleIdentifier</key><string>io.github.antigravity-proxy.gui</string>
  <key>CFBundleVersion</key><string>$AGP_VERSION</string>
  <key>CFBundleShortVersionString</key><string>$AGP_VERSION</string>
  <key>CFBundleExecutable</key><string>AntigravityProxy</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSHumanReadableCopyright</key><string>BSD-2-Clause</string>
</dict>
</plist>
PLIST

# 附带 CLI 入口的符号链接，保持“GUI 为主、CLI 兼容”
ln -sf "$AGP_ROOT/bin/antigravity-proxy" "$APP/Contents/MacOS/antigravity-proxy-cli"

# 刷新 bundle 时间戳并向 LaunchServices 重新登记，避免 Dock/Finder 缓存旧空白图标
touch "$APP/Contents/Resources/AppIcon.icns" "$APP/Contents/Info.plist" "$APP" 2>/dev/null || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true

echo "已构建: $APP"
