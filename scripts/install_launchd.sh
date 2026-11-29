#!/bin/bash
# ---------------------------------------------------------------------------
# 安装每日采样任务（用户级 LaunchAgent）：每天 07:30 采一次（早于 08:00 计费）
#
# 术语：
#   launchd      = launch daemon（macOS 的系统级/用户级任务调度守护进程）
#   launchctl    = launch control（控制 launchd 的命令行工具）
#   plist        = property list（Apple 的属性列表格式，类似 XML 的键值配置）
#   LaunchAgent  = 以登录用户身份运行的任务（~/Library/LaunchAgents），区别于需要 root 的 LaunchDaemon
#
# 用法：
#   ./scripts/install_launchd.sh            # 安装或重装
#   ./scripts/install_launchd.sh --python /opt/homebrew/bin/python3   # 指定解释器
# ---------------------------------------------------------------------------
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LABEL="io.github.lithiumspectrum.balance-tracker"
AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$AGENTS_DIR/$LABEL.plist"
PYTHON="/usr/bin/python3"
UID_NUM="$(id -u)"

while [ $# -gt 0 ]; do
  case "$1" in
    --python) PYTHON="$2"; shift 2 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

if [ ! -x "$PYTHON" ]; then
  echo "找不到可执行的 Python：$PYTHON" >&2
  exit 1
fi
if [ ! -f "$APP_DIR/tracker.py" ]; then
  echo "tracker.py 不存在，请确认目录结构" >&2
  exit 1
fi
if [ ! -f "$APP_DIR/config.json" ] || [ ! -f "$APP_DIR/secrets.json" ]; then
  echo "缺少 config.json 或 secrets.json：" >&2
  echo "  cp config.example.json config.json" >&2
  echo "  cp secrets.example.json secrets.json   # 然后填入 openid / unionid" >&2
  exit 1
fi

mkdir -p "$AGENTS_DIR" "$APP_DIR/logs"

# 渲染 plist（用 | 作分隔符，避免路径里的 / 冲突）
sed -e "s|__APP_DIR__|$APP_DIR|g" -e "s|__PYTHON__|$PYTHON|g" \
  "$APP_DIR/launchd/$LABEL.plist.template" > "$PLIST_PATH"

# 幂等：已加载则先卸载（bootout = 让 launchd 停止并移除该任务）
launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true

# bootstrap = 把 plist 注册进 launchd 的 gui 域（新式写法，替代已废弃的 launchctl load）
launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"
launchctl enable "gui/$UID_NUM/$LABEL"

# kickstart -k = 立即强杀并重启该任务，用于安装后立刻验证一次
launchctl kickstart -k "gui/$UID_NUM/$LABEL"

echo "已安装：$PLIST_PATH"
echo "解释器：$PYTHON"
echo "触发规则：每天 07:30 触发一次（StartCalendarInterval Hour=7 Minute=30），跑 fetch --quiet；"
echo "          07:30 早于 08:00 计费，所以采到的是前一天结算后的余额，曲线按天取点；"
echo "          充值后手动点 App 的\"立即采样\"，会在当天多一个充值点。"
echo
echo "查看状态： launchctl print gui/$UID_NUM/$LABEL | head -30"
echo "手动触发： launchctl kickstart -k gui/$UID_NUM/$LABEL"
echo "查看日志： tail -f $APP_DIR/logs/tracker.log"
echo "卸载任务： $APP_DIR/scripts/uninstall_launchd.sh"
