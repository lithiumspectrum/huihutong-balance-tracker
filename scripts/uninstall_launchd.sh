#!/bin/bash
# ---------------------------------------------------------------------------
# 卸载采样任务（停止调度，但保留数据与配置）
#
# launchctl bootout = 从 launchd 卸载指定任务（不删除任何数据）
# rm                = remove（删除该用户级 plist 文件）
# ---------------------------------------------------------------------------
set -euo pipefail

LABEL="io.github.lithiumspectrum.balance-tracker"
GUARD_LABEL="io.github.lithiumspectrum.balance-tracker.guard"
AGENTS_DIR="$HOME/Library/LaunchAgents"
UID_NUM="$(id -u)"

for L in "$LABEL" "$GUARD_LABEL"; do
  launchctl bootout "gui/$UID_NUM/$L" 2>/dev/null || true
  rm -f "$AGENTS_DIR/$L.plist"
  echo "已卸载：$L"
done

echo "数据与日志保留在项目目录（data/、logs/），未被删除。"
