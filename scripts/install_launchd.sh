#!/bin/bash
# ---------------------------------------------------------------------------
# 安装采样任务（用户级 LaunchAgent），一共两个：
#   1) io.github.lithiumspectrum.balance-tracker        每天按 config 里的时刻采（默认 07:30 / 12:00 / 20:00）
#   2) io.github.lithiumspectrum.balance-tracker.guard  每 15 分钟检查一次有没有漏采，缺了就补
#
# 术语：
#   launchd      = launch daemon（macOS 的任务调度守护进程）
#   launchctl    = launch control（控制 launchd 的命令行工具）
#   plist        = property list（Apple 的属性列表格式，XML 键值对）
#   LaunchAgent  = 以登录用户身份运行的任务（~/Library/LaunchAgents），区别于需要 root 的 LaunchDaemon
#   bootstrap    = 把 plist 注册进 launchd 的 gui 域（替代已废弃的 launchctl load）
#   bootout      = 反向操作，让 launchd 停止并移除该任务
#   kickstart -k = 立刻强杀并重启该任务，用于安装后马上验证一次
#
# 用法：
#   ./scripts/install_launchd.sh                                     # 安装或重装
#   ./scripts/install_launchd.sh --python /opt/homebrew/bin/python3   # 指定解释器
# ---------------------------------------------------------------------------
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LABEL="io.github.lithiumspectrum.balance-tracker"
GUARD_LABEL="io.github.lithiumspectrum.balance-tracker.guard"
AGENTS_DIR="$HOME/Library/LaunchAgents"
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

# 渲染 plist：先用 python 按 config.json 的 sampling.daily_at 展开出多个触发时刻，
# 再替换模板里的 __APP_DIR__ / __PYTHON__ / __CALENDAR__ 占位符。
render() {   # $1 = 模板路径, $2 = 输出路径
  "$PYTHON" - "$APP_DIR" "$PYTHON" "$1" "$2" <<'PY'
import json, sys
app, py, tpl, out = sys.argv[1:5]
try:
    slots = json.load(open(app + "/config.json", encoding="utf-8"))["sampling"]["daily_at"]
except Exception:
    slots = ["07:30"]
if isinstance(slots, str):
    slots = [slots]
entries = []
for s in slots:
    parts = str(s).replace("：", ":").split(":")
    entries.append(
        "        <dict>\n"
        "            <key>Hour</key>\n"
        "            <integer>%d</integer>\n"
        "            <key>Minute</key>\n"
        "            <integer>%d</integer>\n"
        "        </dict>" % (int(parts[0]), int(parts[1]) if len(parts) > 1 else 0))
calendar = "\n".join(entries)
text = open(tpl, encoding="utf-8").read()
text = text.replace("__APP_DIR__", app).replace("__PYTHON__", py)
text = text.replace("__CALENDAR__", calendar)
open(out, "w", encoding="utf-8").write(text)
print("  渲染 %s  触发时刻 %s" % (out, ", ".join(str(s) for s in slots)))
PY
}

render "$APP_DIR/launchd/$LABEL.plist.template" "$AGENTS_DIR/$LABEL.plist"
render "$APP_DIR/launchd/$GUARD_LABEL.plist.template" "$AGENTS_DIR/$GUARD_LABEL.plist"

for L in "$LABEL" "$GUARD_LABEL"; do
  launchctl bootout "gui/$UID_NUM/$L" 2>/dev/null || true
  launchctl bootstrap "gui/$UID_NUM" "$AGENTS_DIR/$L.plist"
  launchctl enable "gui/$UID_NUM/$L"
done

# 立即验证一次：守卫先判断"有没有缺口"，没有就不联网，安全
launchctl kickstart -k "gui/$UID_NUM/$GUARD_LABEL"

echo "已安装：$AGENTS_DIR/$LABEL.plist"
echo "        $AGENTS_DIR/$GUARD_LABEL.plist"
echo "解释器：$PYTHON"
echo "触发规则：每天按 config.json 的 sampling.daily_at 采样（默认 07:30 / 12:00 / 20:00）；"
echo "          07:30 早于 08:00 计费，采到的是前一天结算后的余额（余额日的收尾快照）；"
echo "          12:00 / 20:00 是备份点；漏采时守卫每 15 分钟补一次，直到成功。"
echo
echo "查看状态： launchctl print gui/$UID_NUM/$LABEL | head -30"
echo "手动触发： launchctl kickstart -k gui/$UID_NUM/$GUARD_LABEL"
echo "查看日志： tail -f $APP_DIR/logs/tracker.log"
echo "卸载任务： $APP_DIR/scripts/uninstall_launchd.sh"
