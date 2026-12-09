#!/bin/zsh
# MiBuds 构建脚本
#
#   ./build.sh              仅构建到 build/MiBuds.app
#   ./build.sh --install    构建并安装到 /Applications 后启动
#
# 签名说明：
#   如果钥匙串里存在 "MiBuds Local Signer" 证书，就用它签名。
#   固定证书 = 蓝牙授权记录能持久保存，不会每次启动都弹窗。
#   没有证书则退回 ad-hoc 临时签名（能用，但每次启动都会问蓝牙权限）。
#   生成证书：双击 tools/self-sign.command，或见 README。
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="MiBuds"
BUILD_DIR="build"
APP="$BUILD_DIR/$APP_NAME.app"
SIGN_ID="${SIGN_ID:-MiBuds Local Signer}"

echo "==> 清理旧构建"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "==> 写入 Info.plist 与图标"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

echo "==> 编译"
swiftc -O Sources/*.swift \
  -o "$APP/Contents/MacOS/$APP_NAME" \
  -framework Cocoa -framework IOBluetooth -framework Carbon

echo "==> 签名"
if security find-identity -p codesigning 2>/dev/null | grep -q "$SIGN_ID"; then
  codesign -s "$SIGN_ID" --force "$APP"
  codesign -d -r- "$APP" 2>&1 | grep designated || true
else
  echo "    ! 未找到证书 \"$SIGN_ID\"，使用 ad-hoc 临时签名"
  echo "    ! 这会导致每次启动都重新询问蓝牙权限，详见 README"
  codesign -s - --force "$APP"
fi

if [[ "${1:-}" == "--install" ]]; then
  echo "==> 安装到 /Applications"
  pkill -f "/Applications/$APP_NAME.app/Contents/MacOS/$APP_NAME" 2>/dev/null || true
  sleep 1
  rm -rf "/Applications/$APP_NAME.app"
  ditto "$APP" "/Applications/$APP_NAME.app"
  open "/Applications/$APP_NAME.app"
  echo "==> 完成，已启动"
else
  echo "==> 完成：$APP"
  echo "    安装：./build.sh --install"
fi
