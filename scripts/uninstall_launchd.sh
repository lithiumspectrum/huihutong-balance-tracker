#!/bin/bash
# ---------------------------------------------------------------------------
# 卸载每小时定时任务（停止调度，但保留数据与配置）
#
# launchctl bootout = 从 launchd 中卸载指定任务（不对应任何删除数据的动作）
# rm                = remove（删除该用户级 plist 文件）
# ---------------------------------------------------------------------------
set -euo pipefail

LABEL="io.github.lithiumspectrum.balance-tracker"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
UID_NUM="$(id -u)"

launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true
rm -f "$PLIST_PATH"

echo "已卸载定时任务：$LABEL"
echo "数据与日志保留在项目目录（data/、logs/），未被删除。"
