#!/bin/bash
# ---------------------------------------------------------------------------
# 让菜单栏 App 登录时自动启动（用户级 LaunchAgent）
#
# 注意：这里用 `open -a` 拉起的是 GUI 会话，必须放在 LaunchAgents（登录后运行），
# 不能放 LaunchDaemons（无 GUI 上下文，App 起不来）。
# ---------------------------------------------------------------------------
set -euo pipefail

APP_PATH="${1:-/Applications/BalanceBar.app}"
LABEL="io.github.lithiumspectrum.balancebar.login"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UID_NUM="$(id -u)"

if [ ! -d "$APP_PATH" ]; then
  echo "找不到 App：$APP_PATH" >&2
  exit 1
fi

mkdir -p "$HOME/Library/LaunchAgents"

cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/open</string>
        <string>-a</string>
        <string>$APP_PATH</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict>
</plist>
PLIST_EOF

launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST"

echo "已设置登录自启：$PLIST"
echo "取消：launchctl bootout gui/$UID_NUM/$LABEL && rm -f \"$PLIST\""
