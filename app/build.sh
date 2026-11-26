#!/bin/bash
# ---------------------------------------------------------------------------
# 编译菜单栏 App（无需 Xcode 工程，直接用 Command Line Tools 的 swiftc）
#
# 用法：
#   ./app/build.sh                 # 本地开发构建（自动注入当前项目目录，装好即用）
#   ./app/build.sh --install       # 构建 + 安装到 /Applications + 登录自启
#   ./app/build.sh --release       # 发布构建：通用二进制、不注入任何本机路径、内置运行文件
#
# 术语：
#   swiftc   = Swift compiler（Swift 编译器）
#   lipo     = lipo（lipo 是 liposuction 的缩写，用来把多架构二进制合成一个通用包）
#   codesign = code sign（代码签名；--sign - 表示 ad-hoc 签名）
# ---------------------------------------------------------------------------
set -euo pipefail

APP_SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$APP_SRC_DIR/.." && pwd)"
BUILD_DIR="$APP_SRC_DIR/build"
APP_BUNDLE="$BUILD_DIR/BalanceBar.app"
NAME="BalanceBar"

INSTALL=0
RELEASE=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --release) RELEASE=1 ;;
    *) echo "未知参数：$arg" >&2; exit 2 ;;
  esac
done

echo "==> 清理旧构建"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources/project"

# ---------------------------------------------------------------------------
# 编译：发布版做 arm64 + x86_64 双架构（lipo 合并），开发版只编本机架构
# ---------------------------------------------------------------------------
compile() {
  local arch="$1" out="$2"
  swiftc -O -target "${arch}-apple-macosx14.0" "$APP_SRC_DIR/Sources/"*.swift -o "$out"
}

echo "==> 编译 Swift 源码"
if [ "$RELEASE" = "1" ]; then
  compile arm64 "$BUILD_DIR/$NAME-arm64"
  if compile x86_64 "$BUILD_DIR/$NAME-x86_64" 2>/dev/null; then
    lipo -create "$BUILD_DIR/$NAME-arm64" "$BUILD_DIR/$NAME-x86_64" \
      -output "$APP_BUNDLE/Contents/MacOS/$NAME"
    echo "    通用二进制（arm64 + x86_64）"
  else
    echo "    ! x86_64 交叉编译不可用，退回 arm64 单架构"
    cp "$BUILD_DIR/$NAME-arm64" "$APP_BUNDLE/Contents/MacOS/$NAME"
  fi
  rm -f "$BUILD_DIR/$NAME-arm64" "$BUILD_DIR/$NAME-x86_64"
  chmod +x "$APP_BUNDLE/Contents/MacOS/$NAME"
else
  ARCH="$(uname -m)"
  compile "$ARCH" "$APP_BUNDLE/Contents/MacOS/$NAME"
fi

# ---------------------------------------------------------------------------
# Info.plist：发布版把 ProjectDir 留空（由用户首次运行选目录），开发版注入项目路径
# ---------------------------------------------------------------------------
INJECT_DIR=""
if [ "$RELEASE" = "0" ]; then
  INJECT_DIR="${BALANCE_TRACKER_HOME:-$PROJECT_DIR}"
fi
echo "==> 写入 Info.plist（ProjectDir=${INJECT_DIR:-<空，首次运行由用户选择>}）"
sed "s|__PROJECT_DIR__|$INJECT_DIR|g" "$APP_SRC_DIR/Info.plist" > "$APP_BUNDLE/Contents/Info.plist"

# ---------------------------------------------------------------------------
# 内置运行文件：App 首次初始化目录时从这里铺骨架，所以装完 App 就能跑
# ---------------------------------------------------------------------------
echo "==> 打包内置运行文件"
for item in tracker.py config.example.json secrets.example.json assets launchd scripts docs README.md; do
  [ -e "$PROJECT_DIR/$item" ] && cp -R "$PROJECT_DIR/$item" "$APP_BUNDLE/Contents/Resources/project/"
done
chmod +x "$APP_BUNDLE/Contents/Resources/project/scripts/"*.sh 2>/dev/null || true

echo "==> 本地签名（ad-hoc）"
codesign --force --deep --sign - --timestamp=none "$APP_BUNDLE" >/dev/null 2>&1 || \
  echo "    （签名失败，仍可运行）"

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
  echo "打发布包：./scripts/make_release.sh"
fi
