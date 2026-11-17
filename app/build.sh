#!/bin/bash
# ---------------------------------------------------------------------------
# 编译菜单栏 App（无需 Xcode 工程，直接用 Command Line Tools 的 swiftc）
#
# 用法：
#   ./app/build.sh              # 生成 app/build/BalanceBar.app
#   ./app/build.sh --install    # 编译后安装（/Applications 或 ~/Applications）并设置登录自启
# ---------------------------------------------------------------------------
set -euo pipefail

APP_SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$APP_SRC_DIR/.." && pwd)"
BUILD_DIR="$APP_SRC_DIR/build"
APP_BUNDLE="$BUILD_DIR/BalanceBar.app"
NAME="BalanceBar"

INSTALL=0
[ "${1:-}" = "--install" ] && INSTALL=1

ARCH="$(uname -m)"
case "$ARCH" in
  arm64)  TARGET="arm64-apple-macosx14.0" ;;
  x86_64) TARGET="x86_64-apple-macosx14.0" ;;
  *) echo "未知架构：$ARCH" >&2; exit 1 ;;
esac

echo "==> 清理旧构建"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

echo "==> 编译 Swift 源码（target ${TARGET}）"
swiftc -O \
  -target "$TARGET" \
  "$APP_SRC_DIR/Sources/"*.swift \
  -o "$APP_BUNDLE/Contents/MacOS/$NAME"

echo "==> 写入 Info.plist（注入项目目录：${PROJECT_DIR}）"
sed "s|__PROJECT_DIR__|$PROJECT_DIR|g" "$APP_SRC_DIR/Info.plist" > "$APP_BUNDLE/Contents/Info.plist"

echo "==> 本地签名（ad-hoc，仅本机运行）"
codesign --force --sign - --timestamp=none "$APP_BUNDLE" >/dev/null 2>&1 || \
  echo "    （签名失败，仍可运行：本机构建不带 quarantine 属性）"

echo "==> 完成：$APP_BUNDLE"

if [ "$INSTALL" = "1" ]; then
  DEST="/Applications"
  if [ ! -w "$DEST" ]; then
    DEST="$HOME/Applications"
    mkdir -p "$DEST"
  fi
  echo "==> 安装到 $DEST"
  rm -rf "$DEST/BalanceBar.app"
  cp -R "$APP_BUNDLE" "$DEST/"
  "$APP_SRC_DIR/install_login_item.sh" "$DEST/BalanceBar.app"
  echo "==> 已安装，可以从菜单栏看到余额了。"
else
  echo
  echo "试运行：open \"$APP_BUNDLE\""
  echo "装到系统并开机自启：./app/build.sh --install"
fi
