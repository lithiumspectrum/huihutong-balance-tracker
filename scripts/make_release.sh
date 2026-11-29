#!/bin/bash
# ---------------------------------------------------------------------------
# 打发布包：通用二进制 .app → .dmg（拖进 Applications 即可） + .zip + SHA256
#
# 用法：./scripts/make_release.sh
#
# 术语：
#   dmg       = disk image（磁盘映像，macOS 常见的分发格式）
#   UDZO      = zlib-compressed, read-only（只读 + zlib 压缩，体积小）
#   ditto     = ditto（Apple 的拷贝工具，-c -k 表示打包成 zip 并保留元数据）
#   shasum    = SHA sum（校验和，-a 256 表示 SHA-256）
# ---------------------------------------------------------------------------
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP_DIR/app/Info.plist")"
DIST="$APP_DIR/dist"
STAGE="$DIST/stage"
NAME="BalanceBar-$VERSION"

echo "==> 版本：$VERSION"
echo "==> 发布构建"
"$APP_DIR/app/build.sh" --release

rm -rf "$STAGE"
mkdir -p "$STAGE"

echo "==> 准备安装盘内容"
cp -R "$APP_DIR/app/build/BalanceBar.app" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/安装说明.txt" <<'EOF'
宿舍水电余额 BalanceBar

安装：
  1. 把 BalanceBar.app 拖到左边的 Applications 文件夹
  2. 首次打开若提示"无法验证开发者"，在图标上右键 → 打开 → 再点"打开"
     （本 App 未做 Apple 公证，属于正常的 Gatekeeper 提示，不是病毒）
  3. 启动后点菜单栏图标，按提示选一个数据目录；App 会自动铺好 tracker.py 与配置
  4. 在弹出的"配置账号"里填小程序抓包得到的 openId / unionId，保存时会自动验证余额
  5. 菜单栏右上角"阈值 ¥xx"按钮 → "安装每日采样任务…"，即可每天 07:30（08:00 计费前）自动采一次

说明：
  · 数据全部保存在你选的目录里（SQLite + 月度 CSV），不上传任何服务器
  · openId / unionId 只写在本机 secrets.json（权限 600），已被 .gitignore 排除
  · 卸载：退出 App，删掉 /Applications/BalanceBar.app 与数据目录即可；
    如装过定时任务，先运行 data 目录里的 scripts/uninstall_launchd.sh
EOF

echo "==> 生成 dmg"
rm -f "$DIST/$NAME.dmg"
hdiutil create -volname "BalanceBar $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DIST/$NAME.dmg" >/dev/null
hdiutil verify "$DIST/$NAME.dmg" >/dev/null && echo "    dmg 校验通过"

echo "==> 生成 zip（直接解压即用）"
rm -f "$DIST/$NAME.zip"
ditto -c -k --keepParent "$APP_DIR/app/build/BalanceBar.app" "$DIST/$NAME.zip"

echo "==> 校验和"
( cd "$DIST" && shasum -a 256 "$NAME.dmg" "$NAME.zip" | tee "$NAME.sha256" )

rm -rf "$STAGE"
echo
echo "产物："
ls -lh "$DIST/$NAME.dmg" "$DIST/$NAME.zip"
