#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
宿舍水电余额监控（慧湖通小程序）

职责：
  1. 通过 api.215123.cn 每小时读取一次房间余额；
  2. 长期落盘（SQLite 为主库 + 按月 CSV 镜像），可追溯到第一天；
  3. 余额低于阈值时推送提醒，并支持恢复提醒；
  4. 生成自包含的 dashboard.html 曲线页（无需联网、无需服务器）。

设计要点（详见 docs/API.md）：
  - 鉴权失败不会报 HTTP 错误，而是把 result 变成字符串 "--" → 只能靠 result 类型判断；
  - token 会被下一次登录顶掉 → 登录成功必须立刻落盘；
  - openId/unionId 长期稳定 → 可无人值守自动续期。

仅依赖 Python 标准库，兼容 macOS 自带 Python 3.9。
"""

from __future__ import annotations

import argparse
import atexit
import csv
import http.client
import json
import os
import shutil
import socket
import sqlite3
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

# --------------------------------------------------------------------------- #
# 基础路径与常量
# --------------------------------------------------------------------------- #
APP_DIR = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.path.join(APP_DIR, "config.json")
CONFIG_EXAMPLE = os.path.join(APP_DIR, "config.example.json")
SECRETS_PATH = os.path.join(APP_DIR, "secrets.json")
SECRETS_EXAMPLE = os.path.join(APP_DIR, "secrets.example.json")
LOG_DIR = os.path.join(APP_DIR, "logs")
LOG_PATH = os.path.join(LOG_DIR, "tracker.log")
TEMPLATE_PATH = os.path.join(APP_DIR, "assets", "dashboard.template.html")

TZ_LOCAL = timezone(timedelta(hours=8))   # Asia/Shanghai，无夏令时

DEFAULT_CONFIG = {
    "room": {"label": "未命名房间", "apartment_id": 16, "room_id": ""},
    "api": {"base": "https://api.215123.cn", "timeout_seconds": 20},
    "sampling": {
        # mode = "daily"：每天只在 daily_at 采一次（约 24 小时一个点，够看趋势）
        # mode = "window"：在 window 时段密集采样（保留给需要研究扣费细节时手动跑 watch）
        "mode": "daily",
        # daily_at 要早于 day_boundary（计费窗口起点），这样每天采到的值一定是
        # "前一天已经结算完"的余额，日与日之间首尾相接、不重不漏。
        "daily_at": "06:00",
        "day_boundary": "08:00",
        "interval_minutes": 60,
        "window": {"start": "08:00", "end": "09:00", "interval_seconds": 30},
    },
    "alert": {
        "threshold_yuan": 20,
        "channels": ["macos_notify"],
        "cooldown_hours": 6,
        "notify_on_recovery": True,
        "fail_alert_after": 3,
        "sound": "Glass",
        "feishu_webhook": "",
    },
    "storage": {"db_path": "data/balance.sqlite3", "csv_mirror": True},
    "dashboard": {"path": "dashboard.html", "default_window": "30d"},
}


# --------------------------------------------------------------------------- #
# 通用小工具
# --------------------------------------------------------------------------- #
def now_local() -> datetime:
    return datetime.now(TZ_LOCAL)


def iso(dt: datetime) -> str:
    return dt.isoformat(timespec="seconds")


def ensure_dirs() -> None:
    os.makedirs(LOG_DIR, exist_ok=True)
    os.makedirs(os.path.join(APP_DIR, "data", "csv"), exist_ok=True)


def _rotate_log_if_needed(max_bytes: int = 2 * 1024 * 1024) -> None:
    try:
        if os.path.exists(LOG_PATH) and os.path.getsize(LOG_PATH) > max_bytes:
            shutil.move(LOG_PATH, LOG_PATH + ".1")
    except OSError:
        pass


def log(message: str) -> None:
    """写日志到 logs/tracker.log（超过 2MB 轮转一次），同时可被 launchd 捕获。"""
    ensure_dirs()
    _rotate_log_if_needed()
    line = "[%s] %s" % (now_local().strftime("%Y-%m-%d %H:%M:%S"), message)
    with open(LOG_PATH, "a", encoding="utf-8") as fh:
        fh.write(line + "\n")


def read_json(path: str, default=None):
    if not os.path.exists(path):
        return default
    with open(path, "r", encoding="utf-8") as fh:
        return json.load(fh)


def write_json(path: str, data) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
    os.replace(tmp, path)


def deep_merge(base: dict, override: dict) -> dict:
    out = dict(base)
    for key, value in (override or {}).items():
        if isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = deep_merge(out[key], value)
        else:
            out[key] = value
    return out


def load_config() -> dict:
    if not os.path.exists(CONFIG_PATH):
        if os.path.exists(CONFIG_EXAMPLE):
            shutil.copyfile(CONFIG_EXAMPLE, CONFIG_PATH)
            log("config.json 不存在，已从 config.example.json 复制")
        else:
            write_json(CONFIG_PATH, DEFAULT_CONFIG)
    return deep_merge(DEFAULT_CONFIG, read_json(CONFIG_PATH, {}))


def save_config(cfg: dict) -> None:
    payload = {k: v for k, v in cfg.items() if not k.startswith("_")}
    write_json(CONFIG_PATH, payload)


def load_secrets() -> dict:
    sec = read_json(SECRETS_PATH, {}) or {}
    for key in ("openid", "unionid", "token"):
        sec.setdefault(key, "")
    return sec


def save_secrets(sec: dict) -> None:
    write_json(SECRETS_PATH, sec)
    try:
        os.chmod(SECRETS_PATH, 0o600)   # 仅本人可读写
    except OSError:
        pass


def mask(secret: str, keep: int = 6) -> str:
    if not secret:
        return "<空>"
    if len(secret) <= keep * 2:
        return secret[:2] + "***"
    return secret[:keep] + "..." + secret[-4:]


# --------------------------------------------------------------------------- #
# HTTP / 鉴权
# --------------------------------------------------------------------------- #
# 直连 + 长连接复用。
#
# 为什么要自己管连接，而不是用 urllib：
#   urllib 每发一次请求都会新建 TCP 连接、重做一遍 TLS 握手，并在请求结束后
#   发送 Connection: close 关闭连接。全天每小时 1 次时这无所谓，但结算窗口内
#   每 30 秒一次（120 次/小时）就意味着 120 次完整握手——握手包在 30 秒节拍上
#   高度规律，正是风控最敏感的特征之一；同时也白扔了本可以复用的会话。
#
# 现在的做法：按 (scheme, host) 缓存 http.client 连接，HTTP/1.1 默认 keep-alive，
# 一次握手服务整批请求。对端若主动关闭空闲连接，下次请求会抛 ConnectionReset/
# RemoteDisconnected，捕获后丢弃该连接、新建一条重试，对上层完全透明。
_CONN_CACHE = {}
_CONN_STATS = {"new": 0, "reuse": 0}
_SSL_CONTEXT = ssl.create_default_context()      # 建一次，重连时复用（含根证书解析结果）


def _http_conn(url: str, timeout: int) -> tuple:
    """返回 (connection, key, is_new)。连接按 (scheme, netloc) 复用。"""
    parts = urllib.parse.urlsplit(url)
    key = (parts.scheme, parts.netloc)
    conn = _CONN_CACHE.get(key)
    if conn is not None:
        return conn, key, False
    if parts.scheme == "https":
        conn = http.client.HTTPSConnection(parts.netloc, timeout=timeout,
                                           context=_SSL_CONTEXT)
    else:
        conn = http.client.HTTPConnection(parts.netloc, timeout=timeout)
    _CONN_CACHE[key] = conn
    return conn, key, True


def _drop_conn(key) -> None:
    """丢弃一条连接（对端关闭、TLS 被 reset、超时后都走这里）。"""
    conn = _CONN_CACHE.pop(key, None)
    if conn is not None:
        try:
            conn.close()
        except Exception:                                  # noqa: BLE001
            pass


@atexit.register
def _close_conns() -> None:
    for key in list(_CONN_CACHE.keys()):
        _drop_conn(key)


def conn_stats() -> dict:
    """本次进程内的连接复用统计（watch 结束时打印，便于确认真的复用了）。"""
    total = _CONN_STATS["new"] + _CONN_STATS["reuse"]
    rate = (_CONN_STATS["reuse"] / total * 100) if total else 0.0
    return {"new": _CONN_STATS["new"], "reuse": _CONN_STATS["reuse"],
            "total": total, "reuse_pct": round(rate, 1)}

# 传输层重试节奏（秒）：立即试一次，再等 4 秒、12 秒各试一次，合计约 16 秒。
# 只有 DNS 失败 / TLS 握手被中断 / 连接超时这类"管道问题"才重试，
# HTTP 4xx/5xx 属于业务响应，原样返回，不重试。
HTTP_RETRY_DELAYS = (0, 4, 12)


def http_get(url: str, headers: dict, timeout: int = 20, retries=HTTP_RETRY_DELAYS) -> tuple:
    """返回 (http_status, body_text)。HTTP 4xx/5xx 也当作正常返回值，不抛异常。

    连接复用：同一 host 的请求共用一条 keep-alive 连接；只有传输层出错时
    才丢弃并重建。命中复用与新建的次数记在 _CONN_STATS。
    """
    parts = urllib.parse.urlsplit(url)
    path = parts.path + (("?" + parts.query) if parts.query else "")
    attempts = len(retries)
    last_exc = None
    for i in range(attempts):
        conn, key, is_new = _http_conn(url, timeout)
        try:
            conn.request("GET", path, headers=dict(headers))
            resp = conn.getresponse()
            body = resp.read().decode("utf-8", "replace")
            _CONN_STATS["new" if is_new else "reuse"] += 1
            # 对端声明 Connection: close 时，这条连接不能再用
            if resp.will_close:
                _drop_conn(key)
            return resp.status, body
        except (http.client.HTTPException, OSError) as exc:
            _drop_conn(key)          # 半死连接不能复用，重建后重试
            last_exc = exc
            if i + 1 >= attempts:
                break
            if not is_new:
                # 复用的连接被对端关掉（idle timeout / RST）：属于已知良性情况，
                # 立刻重建重试，不必吃 4 秒退避——窗口内每 30 秒一个点，等不起。
                log("复用连接已失效，立即重建重试：%s" % exc)
                continue
            log("网络异常，%d 秒后重试（第 %d/%d 次）：%s"
                % (retries[i + 1], i + 1, attempts, exc))
            time.sleep(retries[i + 1])
    raise RuntimeError("网络请求失败（已重试 %d 次）：%s" % (attempts, last_exc))


def transport_diag(base_url: str) -> str:
    """报告"到上游这段路怎么走的"：解析到的 IP、实际出网网卡、Python 看到的代理。

    失败时把这段写进日志，交接时不用猜是 DNS、代理还是网卡的问题。
    """
    parts = []
    try:
        host = urllib.parse.urlsplit(base_url).hostname
        infos = socket.getaddrinfo(host, 443, proto=socket.IPPROTO_TCP)
        ips = sorted({info[4][0] for info in infos})
        parts.append("解析=%s" % ",".join(ips[:3]))
    except OSError as exc:
        parts.append("解析失败(%s)" % exc)
    try:
        proxies = urllib.request.getproxies()
        parts.append("系统代理=%s" % (",".join(k for k in proxies if k) or "无"))
    except Exception:                                      # noqa: BLE001
        parts.append("系统代理=未知")
    try:
        iface = ""
        for ip in ips[:1]:
            out = subprocess.run(["route", "-n", "get", ip], capture_output=True,
                                 text=True, timeout=5).stdout
            for line in out.splitlines():
                if "interface:" in line:
                    iface = line.split(":")[1].strip()
        if iface:
            parts.append("出口网卡=%s" % iface)
    except Exception:                                      # noqa: BLE001
        pass
    return "；".join(parts)


def client_headers(token: str = "") -> dict:
    """尽量贴近小程序真实请求特征，降低被风控的概率。"""
    headers = {
        "Content-Type": "application/json",
        "Accept": "*/*",
        "Accept-Language": "zh-CN,zh;q=0.9",
        "Referer": "https://servicewechat.com/wx2660b404a3b7575a/169/page-frame.html",
        "User-Agent": (
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
            "(KHTML, like Gecko) Chrome/144.0.0.0 Safari/537.36 "
            "MicroMessenger/7.0.20.1781(0x6700143B) NetType/WIFI "
            "MiniProgramEnv/Windows WindowsWechat/WMPF"
        ),
    }
    if token:
        headers["satoken"] = token
    return headers


def parse_money(value) -> float:
    """result 可能是数字，也可能是字符串 "--"（表示未登录/无权限）。"""
    if isinstance(value, bool) or value is None:
        raise ValueError("result 不是数值：%r" % (value,))
    if isinstance(value, (int, float)):
        return float(value)
    text = str(value).strip()
    if not text:
        raise ValueError("result 为空")
    return float(text)   # "--" 会在这里抛 ValueError


def api_login(cfg: dict, sec: dict) -> str:
    """用 openId + unionId 换取新 token。注意：会顶掉旧 token。"""
    if not sec.get("openid") or not sec.get("unionid"):
        raise RuntimeError("secrets.json 缺少 openid / unionid，无法自动登录（见 docs/API.md 第 7.2 节）")
    query = urllib.parse.urlencode({"openId": sec["openid"], "unionId": sec["unionid"]})
    url = "%s/web-app/auth/certificateLogin?%s" % (cfg["api"]["base"], query)
    status, body = http_get(url, client_headers(), cfg["api"]["timeout_seconds"])
    if status != 200:
        raise RuntimeError("登录接口 HTTP %s：%s" % (status, body[:200]))
    payload = json.loads(body)
    token = ((payload.get("data") or {}).get("token")) or ""
    if not token:
        raise RuntimeError("登录接口未返回 token：%s" % body[:200])
    sec["token"] = token
    save_secrets(sec)
    log("已重新登录并写入新 token（%s）" % mask(token))
    return token


def api_balance(cfg: dict, token: str) -> float:
    room = cfg["room"]
    url = "%s/proxy/qy/sdcz/getRoomBalance?apartmentId=%s&roomId=%s" % (
        cfg["api"]["base"], room["apartment_id"], room["room_id"],
    )
    status, body = http_get(url, client_headers(token), cfg["api"]["timeout_seconds"])
    if status != 200:
        raise RuntimeError("余额接口 HTTP %s：%s" % (status, body[:200]))
    payload = json.loads(body)
    return parse_money(payload.get("result"))


def api_rooms(cfg: dict, token: str, area_id) -> list:
    """查该片区下已绑定的房间。返回 [{"id": <roomId>, "gongyu": …, "loudong": …, …}]"""
    url = "%s/proxy/qy/sdcz/getDefault?areaId=%s" % (cfg["api"]["base"], area_id)
    status, body = http_get(url, client_headers(token), cfg["api"]["timeout_seconds"])
    if status != 200:
        raise RuntimeError("房间接口 HTTP %s：%s" % (status, body[:200]))
    payload = json.loads(body)
    result = payload.get("result")
    rooms = []
    if isinstance(result, dict):
        for _, items in result.items():
            for item in (items or []):
                if isinstance(item, dict) and item.get("id"):
                    rooms.append(item)
    elif isinstance(result, list):
        rooms = [x for x in result if isinstance(x, dict) and x.get("id")]
    return rooms


def fetch_balance(cfg: dict, sec: dict, allow_login: bool = True) -> dict:
    """
    采一次余额。返回 {"ok": bool, "balance": float|None, "raw": str, "relogin": bool, "error": str}
    策略：先用手上的 token；被判定为鉴权失效（result 非数字）就重新登录并重试一次。
    allow_login=False 时只采样不重登（密集采样期间用来限制"顶号"次数）。
    """
    relogin = False
    last_error = ""

    token = sec.get("token") or ""
    for attempt in (1, 2):
        if not token or (attempt == 2 and not relogin):
            try:
                token = api_login(cfg, sec)
                relogin = True
            except Exception as exc:                      # noqa: BLE001
                return {"ok": False, "balance": None, "raw": "login_failed",
                        "relogin": relogin, "error": "登录失败：%s" % exc}
        try:
            balance = api_balance(cfg, token)
            return {"ok": True, "balance": balance, "raw": json.dumps(balance),
                    "relogin": relogin, "error": ""}
        except ValueError as exc:
            # result="--"：token 失效（可能被小程序顶号）
            last_error = "鉴权失效（%s）" % exc
            if not allow_login:
                return {"ok": False, "balance": None, "raw": "auth_failed",
                        "relogin": relogin, "error": "鉴权失效（密集采样期间不重登）"}
            log("token 疑似失效，尝试重新登录")
            relogin = True
            try:
                token = api_login(cfg, sec)
            except Exception as login_exc:                # noqa: BLE001
                return {"ok": False, "balance": None, "raw": "login_failed",
                        "relogin": True, "error": "登录失败：%s" % login_exc}
        except Exception as exc:                          # noqa: BLE001
            err = str(exc)
            if "网络请求失败" in err:                       # 传输层问题，附上路径信息
                err = "%s（%s）" % (err, transport_diag(cfg["api"]["base"]))
            return {"ok": False, "balance": None, "raw": "network",
                    "relogin": relogin, "error": err}

    return {"ok": False, "balance": None, "raw": "auth_failed",
            "relogin": relogin, "error": "重试后仍失败：%s" % last_error}


# --------------------------------------------------------------------------- #
# 存储层
# --------------------------------------------------------------------------- #
SCHEMA = """
CREATE TABLE IF NOT EXISTS samples (
    id      INTEGER PRIMARY KEY AUTOINCREMENT,
    ts      INTEGER NOT NULL,      -- Unix 秒
    ts_iso  TEXT    NOT NULL,      -- 本地时间 ISO8601
    balance REAL,                  -- 失败时为 NULL
    raw     TEXT    NOT NULL,      -- 原始 result 或错误标记
    ok      INTEGER NOT NULL,      -- 1 成功 / 0 失败
    source  TEXT    NOT NULL       -- api / manual
);
CREATE INDEX IF NOT EXISTS idx_samples_ts ON samples(ts);

CREATE TABLE IF NOT EXISTS alerts (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    ts        INTEGER NOT NULL,
    ts_iso    TEXT    NOT NULL,
    kind      TEXT    NOT NULL,    -- low_balance / recovered / fetch_failed
    balance   REAL,
    threshold REAL,
    channels  TEXT,
    detail    TEXT
);

CREATE TABLE IF NOT EXISTS meta (
    key   TEXT PRIMARY KEY,
    value TEXT
);
"""


def db_path(cfg: dict) -> str:
    path = cfg["storage"]["db_path"]
    if not os.path.isabs(path):
        path = os.path.join(APP_DIR, path)
    return path


def _ensure_unique_ts(conn: sqlite3.Connection) -> None:
    """同一秒只允许一条采样。

    INSERT OR IGNORE 本来就想靠主键去重，但表上并没有唯一约束，于是 App 里连点两次
    "立即采样"会落下两条同秒记录（历史里已有一条）。这里先清掉历史重复（同 ts 只留
    最后一条），再补上唯一索引，之后的重复插入才会真的被忽略。
    """
    dup = conn.execute(
        "SELECT COUNT(*) FROM (SELECT ts FROM samples GROUP BY ts HAVING COUNT(*) > 1)"
    ).fetchone()[0]
    if dup:
        removed = conn.execute(
            "DELETE FROM samples WHERE id NOT IN (SELECT MAX(id) FROM samples GROUP BY ts)"
        ).rowcount
        conn.commit()
        log("清理同秒重复样本 %d 条" % removed)
    conn.execute("CREATE UNIQUE INDEX IF NOT EXISTS idx_samples_ts_unique ON samples(ts)")
    conn.commit()


def db_connect(cfg: dict) -> sqlite3.Connection:
    ensure_dirs()
    os.makedirs(os.path.dirname(db_path(cfg)), exist_ok=True)
    conn = sqlite3.connect(db_path(cfg), timeout=20)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA synchronous=NORMAL")
    conn.executescript(SCHEMA)
    conn.commit()
    _ensure_unique_ts(conn)
    return conn


def insert_sample(conn: sqlite3.Connection, ts: int, balance, raw: str, ok: bool, source: str = "api") -> bool:
    iso_text = iso(datetime.fromtimestamp(ts, TZ_LOCAL))
    cur = conn.execute(
        "INSERT OR IGNORE INTO samples (ts, ts_iso, balance, raw, ok, source) VALUES (?,?,?,?,?,?)",
        (ts, iso_text, balance, raw, 1 if ok else 0, source),
    )
    conn.commit()
    return cur.rowcount > 0


def csv_mirror(ts: int, balance, raw: str, ok: bool) -> None:
    """按月追加 CSV，便于 Excel/Numbers 直接打开与异地备份。"""
    ensure_dirs()
    dt = datetime.fromtimestamp(ts, TZ_LOCAL)
    path = os.path.join(APP_DIR, "data", "csv", "balance-%s.csv" % dt.strftime("%Y-%m"))
    new_file = not os.path.exists(path)
    with open(path, "a", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh)
        if new_file:
            writer.writerow(["ts_iso", "ts_unix", "balance_yuan", "ok", "raw"])
        writer.writerow([iso(dt), ts, "" if balance is None else "%.2f" % balance, int(ok), raw])


def last_alert_ts(conn, kind: str):
    row = conn.execute(
        "SELECT ts FROM alerts WHERE kind=? ORDER BY ts DESC LIMIT 1", (kind,)
    ).fetchone()
    return row[0] if row else None


def record_alert(conn, kind: str, balance, threshold, channels, detail: str) -> None:
    ts = int(time.time())
    conn.execute(
        "INSERT INTO alerts (ts, ts_iso, kind, balance, threshold, channels, detail) VALUES (?,?,?,?,?,?,?)",
        (ts, iso(datetime.fromtimestamp(ts, TZ_LOCAL)), kind, balance, threshold, channels, detail),
    )
    conn.commit()


def prev_ok_balance(conn, before_ts: int):
    row = conn.execute(
        "SELECT balance FROM samples WHERE ok=1 AND ts<? ORDER BY ts DESC LIMIT 1", (before_ts,)
    ).fetchone()
    return row[0] if row else None


def consecutive_failures(conn) -> int:
    rows = conn.execute("SELECT ok FROM samples ORDER BY ts DESC LIMIT 50").fetchall()
    count = 0
    for row in rows:
        if row[0] == 0:
            count += 1
        else:
            break
    return count


# --------------------------------------------------------------------------- #
# 统计
# --------------------------------------------------------------------------- #
def sampling_mode(cfg: dict) -> str:
    return str((cfg.get("sampling") or {}).get("mode") or "daily")


def daily_slots(cfg: dict) -> list:
    """每天要采样的时刻列表（HH:MM），从 sampling.daily_at 读，允许写成单个字符串。

    一天排多个时刻的理由：手机端网络时好时坏，07:30 那次没网就整天没有样本；
    12:00 / 20:00 是备份点，任何一个成功都能让当天有数据。
    """
    raw = (cfg.get("sampling") or {}).get("daily_at") or ["07:30"]
    if isinstance(raw, str):
        raw = [raw]
    out = []
    for item in raw:
        try:
            out.append(_parse_hhmm(str(item)))
        except Exception:
            continue
    return sorted(set(out)) or [(7, 30)]


def day_boundary(cfg: dict) -> tuple:
    """计费窗口起点，默认 08:00。用来判断一条样本的余额"属于哪一天"。"""
    raw = str((cfg.get("sampling") or {}).get("day_boundary") or "08:00")
    return _parse_hhmm(raw)


def balance_day(ts: int, boundary: tuple):
    """余额所属日：把边界之前的时刻算作前一天。

    边界 08:00 时，11-30 06:00 的样本往回推 8 小时是 11-29 22:00，
    属于 11-29 —— 因为 11-30 的扣费还没发生，这条余额仍是 11-29 结算后的值。
    反过来说，12:00 的样本往回推是当天 04:00，仍算当天（当天已开始扣费）。
    """
    shifted = datetime.fromtimestamp(ts, TZ_LOCAL) - timedelta(
        hours=boundary[0], minutes=boundary[1])
    return shifted.date()


def day_end_ts(day, boundary: tuple) -> int:
    """某个"余额日"的结束时刻：也就是下一天计费开始的时刻（默认次日 08:00）。

    用来判断这一天是否已经结算完 —— 还没走完的日子（比如现在 20 点，今天
    的 08:00 才刚开始，要到明天 08:00 才算结束）不能拿去算日均或当日扣费。
    """
    start = datetime.combine(day, datetime.min.time()).replace(tzinfo=TZ_LOCAL)
    return int((start + timedelta(days=1, hours=boundary[0], minutes=boundary[1])).timestamp())


def settlements_by_day(samples: list, boundary: tuple) -> dict:
    """按"余额所属日"汇总扣费，只累加下降（充值时余额上升，不计入消耗）。

    为什么必须按余额日而不是自然日：一次扣费可能落在 00:20，而它扣的是前一天的
    用量；按自然日归档会把两天的钱混进同一个日子。这就是"最近一次结算"算出
    ¥16.11（9.71 + 6.40，其实分属 11-29 与 11-30）的原因。
    """
    per_day = {}
    for i in range(1, len(samples)):
        ts, balance = samples[i]
        delta = balance - samples[i - 1][1]
        if delta >= -0.005:
            continue
        day = balance_day(ts, boundary)
        per_day[day] = per_day.get(day, 0.0) + (-delta)
    return per_day


def daily_points(conn, cfg: dict) -> list:
    """把采样序列压成"每天一个点 + 充值当天的两个点"，供每日曲线使用。

    规则：
      - "一天"以计费窗口起点 day_boundary（默认 08:00）为界：边界之前的样本算前一天；
      - 没有充值的日子取该天内**最晚**的一条样本（越晚越接近结算完成）；
      - **充值当天特殊**：这一天的余额被充值打断成两段，所以给两个点——
        充值前的余额（当天最后一笔充值之前的样本）+ 充值后的余额。
        只给最后那条样本的话，充值前后的 50 元跳升就被抹平了。
    这样点与点之间首尾相接：相邻两点的差额正好就是中间那一段的全部扣费。
    """
    boundary = day_boundary(cfg)
    rows = conn.execute("SELECT ts, balance FROM samples WHERE ok=1 ORDER BY ts").fetchall()
    rows = [(int(r[0]), float(r[1])) for r in rows]
    if not rows:
        return []

    # 先找出充值：余额比上一条高，就是充值了（通常来自 App 里的"立即采样"）。
    # 一天里可能充多次，所以按天存成列表，而不是只留最后一笔
    recharges = {}
    for i in range(1, len(rows)):
        if rows[i][1] - rows[i - 1][1] > 0.005:
            recharges.setdefault(balance_day(rows[i][0], boundary), []).append(
                (rows[i][0], rows[i][1], rows[i - 1][1]))   # 时刻、充值后、充值前

    by_day = {}
    for ts, balance in rows:
        by_day.setdefault(balance_day(ts, boundary), []).append((ts, balance))

    points = []
    for day, items in sorted(by_day.items()):
        day_recharges = recharges.get(day)
        if not day_recharges:
            rep = max(items, key=lambda it: it[0])
            points.append([rep[0], rep[1], "day"])
            continue
        # 充值当天：第一次充值之前那一段的最后一笔 + 每一笔充值后的值
        # （一天充两次时就形成两级台阶，而不是只显示最后一次）
        before = [it for it in items if it[0] < day_recharges[0][0]]
        rep = max(before, key=lambda it: it[0]) if before else min(items, key=lambda it: it[0])
        points.append([rep[0], rep[1], "day"])
        for recharge in day_recharges:
            points.append([recharge[0], recharge[1], "recharge", recharge[2]])

    points.sort(key=lambda p: p[0])
    merged = []
    for point in points:
        if merged and point[0] == merged[-1][0]:
            if point[2] == "recharge":
                merged[-1] = point
            continue
        merged.append(point)
    return merged


def expected_seconds_for(cfg: dict) -> float:
    """按当前采样模式推算"正常情况下两条样本之间应隔多久"，用于覆盖率分母。"""
    if sampling_mode(cfg) == "daily":
        return 86400.0
    win = (cfg.get("sampling") or {}).get("window") or {}
    if win.get("interval_seconds"):
        return float(win["interval_seconds"])
    return float((cfg.get("sampling") or {}).get("interval_minutes") or 60) * 60.0


def compute_stats(conn, cfg: dict) -> dict:
    """汇总给曲线页 / App / 提醒共用的一组统计。

    口径统一以"余额日"（计费边界 08:00 划分）为单位：
      - 日均：最近若干个**已经结束**的余额日的扣费均值；
      - 最近一次结算：最近一个已结束余额日的扣费合计（当天还在进行中，不参与）；
      - 当日已扣：今天这个余额日到目前为止的扣费，单独给出，便于对照。
    """
    threshold = float(cfg["alert"]["threshold_yuan"])
    boundary = day_boundary(cfg)
    mode = sampling_mode(cfg)
    expected_seconds = expected_seconds_for(cfg)

    ok_rows = conn.execute(
        "SELECT ts, balance FROM samples WHERE ok=1 ORDER BY ts"
    ).fetchall()
    samples = [[int(row[0]), float(row[1])] for row in ok_rows]

    changes = []
    prev = None
    for ts, balance in samples:
        if prev is not None and abs(balance - prev) >= 0.005:
            changes.append({"ts": ts, "iso": iso(datetime.fromtimestamp(ts, TZ_LOCAL)),
                            "delta": round(balance - prev, 2), "balance": balance})
        prev = balance

    latest = samples[-1] if samples else None
    now_ts = int(time.time())

    # ---- 按余额日汇总 ----
    per_day = settlements_by_day(samples, boundary)
    today = balance_day(now_ts, boundary)
    # 已经结束的余额日：从第一条样本那天到昨天，逐日列出。
    # 注意这里是"逐日枚举"而不是只看有扣费的日子——某天一分钱没花（人不在宿舍）
    # 也要算进分母，否则等于把 6 天的钱摊到 5 天，日均被高估。
    completed = []
    if samples:
        cursor_day = balance_day(samples[0][0], boundary)
        while day_end_ts(cursor_day, boundary) <= now_ts:
            completed.append(cursor_day)
            cursor_day = cursor_day + timedelta(days=1)

    if completed:
        recent = completed[-7:]
        avg_daily = sum(per_day.get(d, 0.0) for d in recent) / len(recent)
    else:
        recent = []
        avg_daily = 0.0

    last_settlement = per_day.get(completed[-1], 0.0) if completed else 0.0
    last_settled_day = completed[-1] if completed else None
    today_used = per_day.get(today, 0.0)

    # ---- 近 24 小时（旧的密集采样模式仍然用这个口径） ----
    used_24h = 0.0
    for i in range(1, len(samples)):
        ts, balance = samples[i]
        delta = balance - samples[i - 1][1]
        if ts >= now_ts - 86400 and delta < 0:
            used_24h += -delta

    min_30d = max_30d = None
    for ts, balance in samples:
        if ts >= now_ts - 30 * 86400:
            min_30d = balance if min_30d is None else min(min_30d, balance)
            max_30d = balance if max_30d is None else max(max_30d, balance)

    days_left = latest[1] / avg_daily if (latest and avg_daily > 0) else None

    # ---- 覆盖率 ----
    coverage = None
    if samples:
        if mode == "daily":
            # 每天只该有一个点：按"有多少个余额日拿到过数据 / 一共跨了多少个余额日"算
            days_with_data = len({balance_day(ts, boundary) for ts, _ in samples})
            span_days = (today - balance_day(samples[0][0], boundary)).days + 1
            coverage = min(100.0, 100.0 * days_with_data / span_days) if span_days > 0 else None
        elif len(samples) >= 2:
            span_seconds = samples[-1][0] - samples[0][0]
            expected = span_seconds / max(1.0, expected_seconds) + 1
            coverage = min(100.0, 100.0 * len(samples) / expected) if expected else None

    return {
        "samples": samples,
        "changes": changes[-25:][::-1],
        "latest": ({"ts": latest[0], "balance": latest[1],
                    "iso": iso(datetime.fromtimestamp(latest[0], TZ_LOCAL))} if latest else None),
        "stats": {
            "count": len(samples),
            "first_iso": iso(datetime.fromtimestamp(samples[0][0], TZ_LOCAL)) if samples else None,
            "used_24h": round(used_24h, 2),
            "avg_daily_7d": round(avg_daily, 2),
            "avg_days": len(recent) if completed else 0,
            "last_settlement": round(last_settlement, 2),
            "last_settled_day": (last_settled_day.strftime("%m-%d") if last_settled_day else None),
            "today_used": round(today_used, 2),
            "today_label": today.strftime("%m-%d"),
            "days_left": (round(days_left, 1) if days_left is not None else None),
            "min_30d": (round(min_30d, 2) if min_30d is not None else None),
            "max_30d": (round(max_30d, 2) if max_30d is not None else None),
            "coverage_pct": (round(coverage, 1) if coverage is not None else None),
        },
        "failures": [
            {"ts": int(row[0]), "iso": row[1]} for row in conn.execute(
                # 只报"最后一次成功之后仍然存在的失败"：失败被随后的补采救回来，
                # 就不该在页面上挂着"采样失败"，否则每次补采都在制造噪音。
                "SELECT ts, ts_iso FROM samples WHERE ok=0 "
                "AND ts > (SELECT COALESCE(MAX(ts), 0) FROM samples WHERE ok=1) "
                "ORDER BY ts DESC LIMIT 50"
            ).fetchall()
        ],
        "threshold": threshold,
    }


# --------------------------------------------------------------------------- #
# 提醒
# --------------------------------------------------------------------------- #
def notify_channels(cfg: dict) -> list:
    channels = list((cfg["alert"].get("channels") or []))
    if cfg["alert"].get("feishu_webhook") and "feishu_webhook" not in channels:
        channels.append("feishu_webhook")
    return channels


def notify(cfg: dict, title: str, subtitle: str, message: str) -> list:
    """按配置推送；返回各渠道结果，同时写 alerts.log 兜底。"""
    results = []
    ensure_dirs()
    with open(os.path.join(LOG_DIR, "alerts.log"), "a", encoding="utf-8") as fh:
        fh.write("[%s] %s | %s | %s\n" % (now_local().strftime("%Y-%m-%d %H:%M:%S"), title, subtitle, message))

    for channel in notify_channels(cfg):
        try:
            if channel == "macos_notify":
                _notify_macos(title, subtitle, message, cfg["alert"].get("sound") or "Glass")
                results.append(["macos_notify", "ok"])
            elif channel == "feishu_webhook":
                _notify_feishu(cfg["alert"].get("feishu_webhook", ""), "%s｜%s\n%s" % (title, subtitle, message))
                results.append(["feishu_webhook", "ok"])
            elif channel == "stdout":
                print("%s | %s | %s" % (title, subtitle, message))
                results.append(["stdout", "ok"])
            else:
                results.append([channel, "unknown_channel"])
        except Exception as exc:                          # noqa: BLE001
            log("推送渠道 %s 失败：%s" % (channel, exc))
            results.append([channel, "fail: %s" % exc])
    return results


def _notify_macos(title: str, subtitle: str, message: str, sound: str) -> None:
    def esc(text: str) -> str:
        return text.replace("\\", "\\\\").replace('"', '\\"')

    script = 'display notification "%s" with title "%s" subtitle "%s" sound name "%s"' % (
        esc(message), esc(title), esc(subtitle), esc(sound))
    subprocess.run(["osascript", "-e", script], check=True, capture_output=True, timeout=30)


def _notify_feishu(webhook: str, text: str) -> None:
    """飞书的坑：关键词不匹配、签名校验失败时也返回 HTTP 200，业务错误在 body 的 code 字段。

    常见 code：0 成功；19024 关键词不匹配；19021 签名校验失败；19022 IP 不在白名单；11232 限流。
    """
    if not webhook:
        raise RuntimeError("feishu_webhook 未配置")
    body = json.dumps({"msg_type": "text", "content": {"text": text}}, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(webhook, data=body, headers={"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=15) as resp:
        if resp.status != 200:
            raise RuntimeError("飞书 webhook HTTP %s" % resp.status)
        raw = resp.read().decode("utf-8", "replace")
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except ValueError:
        payload = {}
    code = payload.get("code", payload.get("StatusCode"))
    if code not in (0, None):
        raise RuntimeError("飞书拒收 code=%s msg=%s"
                           % (code, payload.get("msg") or payload.get("StatusMessage") or "?"))


def check_alerts(conn, cfg: dict, balance, ok: bool, error: str) -> list:
    """返回本次实际触发的告警描述（用于日志）。"""
    alert_cfg = cfg["alert"]
    threshold = float(alert_cfg["threshold_yuan"])
    cooldown = int(alert_cfg["cooldown_hours"]) * 3600
    now_ts = int(time.time())
    fired = []

    if ok:
        latest_ts = conn.execute(
            "SELECT ts FROM samples WHERE ok=1 ORDER BY ts DESC LIMIT 1").fetchone()[0]
        prev_balance = prev_ok_balance(conn, latest_ts)
        stats = compute_stats(conn, cfg)
        avg_daily = stats["stats"]["avg_daily_7d"]
        days_left = stats["stats"]["days_left"]

        if balance < threshold:
            last = last_alert_ts(conn, "low_balance")
            crossed = prev_balance is not None and prev_balance >= threshold
            if last is None or (now_ts - last) >= cooldown or crossed:
                detail = "余额 ¥%.2f 低于阈值 ¥%.2f" % (balance, threshold)
                if avg_daily:
                    tail = "；近 7 日均耗 ¥%.2f/天，约剩 %.1f 天" % (avg_daily, days_left or 0)
                else:
                    tail = ""
                message = ("当前余额 ¥%.2f，已低于阈值 ¥%.2f%s。建议尽快充值"
                           "（0:00–2:00 为结算时段，充值不到账，请避开）。" % (balance, threshold, tail))
                channels = notify(cfg, "宿舍水电余额偏低", "¥%.2f < ¥%.2f" % (balance, threshold), message)
                record_alert(conn, "low_balance", balance, threshold,
                             ",".join(c[0] for c in channels), detail)
                fired.append("low_balance %.2f" % balance)
                log("触发低余额提醒：" + message)
        elif alert_cfg.get("notify_on_recovery"):
            last_low = last_alert_ts(conn, "low_balance")
            last_rec = last_alert_ts(conn, "recovered")
            if last_low and (not last_rec or last_rec < last_low) and balance >= threshold:
                message = "当前余额 ¥%.2f，已回到阈值 ¥%.2f 以上。" % (balance, threshold)
                channels = notify(cfg, "余额已恢复", "¥%.2f ≥ ¥%.2f" % (balance, threshold), message)
                record_alert(conn, "recovered", balance, threshold,
                             ",".join(c[0] for c in channels), "回到阈值以上")
                fired.append("recovered %.2f" % balance)
                log(message)
    else:
        fails = consecutive_failures(conn)
        if fails >= int(alert_cfg.get("fail_alert_after", 3)):
            last = last_alert_ts(conn, "fetch_failed")
            if last is None or (now_ts - last) >= 12 * 3600:
                err = error or "未知"
                if "网络请求失败" in err:
                    hint = ("看起来是本机到上游的连接被中断（DNS 或 TLS 层），接口和凭据本身未必有问题；"
                            "程序已自动重试，恢复后会自动补采。若反复出现，请检查 Tailscale 出口节点、"
                            "代理 TUN 或 Wi-Fi 是否在熄屏时掉线。")
                elif "登录失败" in err:
                    hint = ("自动重新登录没成功。若同时手机能正常打开小程序，通常是上游对短时间反复登录"
                            "做了限流，稍后会自动恢复，也可手动执行 `./tracker.py login`。")
                else:
                    hint = "请运行 `./tracker.py doctor` 逐项自检。"
                message = "连续 %d 次采样失败，最近错误：%s。%s" % (fails, err, hint)
                channels = notify(cfg, "余额采样失败", "连续 %d 次" % fails, message)
                record_alert(conn, "fetch_failed", None, threshold,
                             ",".join(c[0] for c in channels), error)
                fired.append("fetch_failed %d" % fails)
                log(message)
    return fired


# --------------------------------------------------------------------------- #
# 仪表盘渲染
# --------------------------------------------------------------------------- #
def render_dashboard(conn, cfg: dict) -> str:
    threshold = float(cfg["alert"]["threshold_yuan"])
    data = compute_stats(conn, cfg)
    payload = {
        "room": cfg["room"]["label"],
        "generated_at": now_local().strftime("%Y-%m-%d %H:%M"),
        "threshold": threshold,
        "mode": sampling_mode(cfg),
        "daily_at": " / ".join("%02d:%02d" % hm for hm in daily_slots(cfg)),
        "daily_at_single": "%02d:%02d" % daily_slots(cfg)[0],
        "day_boundary": str((cfg.get("sampling") or {}).get("day_boundary") or "08:00"),
        "daily_points": daily_points(conn, cfg),
        "interval_minutes": int(cfg["sampling"]["interval_minutes"]),
        "default_window": cfg["dashboard"].get("default_window", "30d"),
        "latest": data["latest"],
        "stats": data["stats"],
        "samples": data["samples"],
        "failures": data["failures"],
        "changes": data["changes"],
    }
    if os.path.exists(TEMPLATE_PATH):
        with open(TEMPLATE_PATH, "r", encoding="utf-8") as fh:
            template = fh.read()
    else:
        template = "<html><body><pre>__STATE_JSON__</pre></body></html>"
    slots_text = " / ".join("%02d:%02d" % hm for hm in daily_slots(cfg))
    html = (template
            .replace("__ROOM_LABEL__", cfg["room"]["label"])
            .replace("__SLOTS__", slots_text)
            .replace("__STATE_JSON__", json.dumps(payload, ensure_ascii=False)))

    out = cfg["dashboard"]["path"]
    if not os.path.isabs(out):
        out = os.path.join(APP_DIR, out)
    with open(out, "w", encoding="utf-8") as fh:
        fh.write(html)
    return out


# --------------------------------------------------------------------------- #
# 命令
# --------------------------------------------------------------------------- #
def do_sample(cfg: dict, sec: dict, quiet: bool = False,
              render: bool = True, allow_login: bool = True,
              source: str = "api") -> dict:
    conn = db_connect(cfg)
    result = fetch_balance(cfg, sec, allow_login=allow_login)
    ts = int(time.time())
    stored = insert_sample(conn, ts, result["balance"], result["raw"], result["ok"], source)
    # 同一秒的重复采样不再写 CSV，否则镜像里会出现两行一样的记录
    if stored and cfg["storage"].get("csv_mirror", True):
        csv_mirror(ts, result["balance"], result["raw"], result["ok"])

    if result["ok"]:
        log("采样成功：¥%.2f%s%s" % (result["balance"],
                                    "（已自动重新登录）" if result["relogin"] else "",
                                    "" if stored else "（同一秒重复，已忽略）"))
        if not quiet:
            print("余额 ¥%.2f  @ %s" % (result["balance"], iso(datetime.fromtimestamp(ts, TZ_LOCAL))))
    else:
        log("采样失败：%s" % result["error"])
        if not quiet:
            print("采样失败：%s" % result["error"], file=sys.stderr)

    fired = check_alerts(conn, cfg, result["balance"], result["ok"], result["error"])
    out = render_dashboard(conn, cfg) if render else None
    conn.close()
    if not quiet:
        if fired:
            print("已触发提醒：%s" % ", ".join(fired))
        if out:
            print("曲线已更新：%s" % out)
    return result


def cmd_fetch(args) -> int:
    cfg, sec = load_config(), load_secrets()

    stale_min = getattr(args, "if_stale", 0) or 0
    if stale_min:
        # 补采模式：只有"距上次成功采样超过 stale_min 分钟"才真的去采。
        # 正常运行时上一小时的 :05 已经采过（约 60 分钟），所以 :35 那次会跳过；
        # 一旦 :05 失败，:35 就会补上这一格，避免曲线出现整整一小时的缺口。
        conn = db_connect(cfg)
        row = conn.execute("SELECT MAX(ts) FROM samples WHERE ok=1").fetchone()
        conn.close()
        last = row[0] if row and row[0] else None
        age = (time.time() - last) / 60 if last else None
        if age is not None and age < stale_min:
            log("补采跳过：最近成功采样 %.0f 分钟前（阈值 %d 分钟）" % (age, stale_min))
            return 0
        log("补采触发：最近成功采样 %s" % ("无记录" if age is None else "%.0f 分钟前" % age))

    result = do_sample(cfg, sec, quiet=args.quiet)
    return 0 if result["ok"] else 2


def cmd_guard(args) -> int:
    """补采守卫：检查最近 36 小时里有没有"该采却没采成"的时刻，有就立刻补一次。

    launchd 每 15 分钟跑一次这个命令，它只查本地数据库（不发网络请求），
    确认某个时刻的窗口内没有任何成功样本，才真的去请求一次余额。
    这样网络断多久，就每 15 分钟重试一次，直到成功为止；已经采过的时刻不会重复请求。
    """
    cfg, sec = load_config(), load_secrets()
    slots = daily_slots(cfg)
    now = int(time.time())
    grace = 15 * 60                     # 窗口：到点后 15 分钟内都算"这一格还没结束"
    conn = db_connect(cfg)
    missing = []
    for back in range(2, -1, -1):
        day = (datetime.fromtimestamp(now, TZ_LOCAL) - timedelta(days=back)).date()
        for hour, minute in slots:
            slot_ts = int(datetime.combine(day, datetime.min.time())
                          .replace(tzinfo=TZ_LOCAL, hour=hour, minute=minute).timestamp())
            if now < slot_ts + grace:   # 还没到点，或窗口还没关，交给定时任务
                continue
            # 只要"这个时刻（含提前 5 分钟）之后"有过任何一次成功采样，就算这一格已经有着落。
            # 用"之后任意时刻"而不是"窗口内"，是为了让补采成功一次之后不再反复重试：
            # 12:00 失败、12:20 补上，12:20 那条同样满足 12:00 这一格。
            row = conn.execute(
                "SELECT 1 FROM samples WHERE ok=1 AND ts>=? LIMIT 1",
                (slot_ts - 300,)).fetchone()
            if not row:
                missing.append(slot_ts)
    conn.close()

    if not missing:
        log("补采检查：没有缺口")
        return 0

    stamps = ", ".join(datetime.fromtimestamp(t, TZ_LOCAL).strftime("%m-%d %H:%M")
                       for t in missing)
    log("补采检查：缺 %d 个时刻（%s），现在补采" % (len(missing), stamps))
    result = do_sample(cfg, sec, quiet=args.quiet, source="catchup")
    return 0 if result["ok"] else 2


def cmd_run(args) -> int:
    """前台常驻循环（不想用 launchd 时使用），整点后 5 分钟采样。"""
    cfg, sec = load_config(), load_secrets()
    interval = max(1, int(cfg["sampling"]["interval_minutes"]))
    step = interval * 60
    print("常驻模式启动：每 %d 分钟采样一次，Ctrl-C 退出" % interval)
    while True:
        try:
            do_sample(cfg, sec)
        except Exception as exc:                          # noqa: BLE001
            log("采样异常：%s" % exc)
        now = time.time()
        next_slot = (int(now) // step + 1) * step + 300      # 对齐到整点后 5 分钟
        time.sleep(max(60, next_slot - now))


def _parse_hhmm(value: str) -> tuple:
    """把 "08:00" 解析成 (8, 0)，同时容忍中文冒号。"""
    parts = value.replace("：", ":").strip().split(":")
    return int(parts[0]), int(parts[1]) if len(parts) > 1 else 0


def cmd_watch(args) -> int:
    """结算窗口密集采样：默认每天 08:00–09:00 每 30 秒一次。

    只在这一个小时内请求，是因为实测扣费集中发生在 8–9 点结算阶段；
    全天每小时轮询既没有信息量，又平白增加被上游限流的机会。
    """
    cfg, sec = load_config(), load_secrets()
    win = (cfg.get("sampling") or {}).get("window") or {}
    start_hm = _parse_hhmm(args.start or win.get("start") or "08:00")
    end_hm = _parse_hhmm(args.end or win.get("end") or "09:00")
    every = max(10, int(args.every or win.get("interval_seconds") or 30))

    now = now_local()
    start = now.replace(hour=start_hm[0], minute=start_hm[1], second=0, microsecond=0)
    end = now.replace(hour=end_hm[0], minute=end_hm[1], second=0, microsecond=0)
    if end <= start:
        end += timedelta(days=1)

    if args.once:                        # 手动测试：采一次就走
        result = do_sample(cfg, sec, quiet=args.quiet)
        return 0 if result["ok"] else 2

    # launchd 定在 07:58 触发，留出容错；提前到得太早（>10 分钟）就当作跑错时间
    if now < start and (start - now) <= timedelta(minutes=10):
        wait = (start - now).total_seconds()
        print("距窗口开始还有 %.0f 秒，等待中…（Ctrl-C 退出）" % wait)
        try:
            time.sleep(max(0, wait))
        except KeyboardInterrupt:
            print("\n已取消")
            return 0
        now = now_local()

    if not (start <= now < end):         # 不在窗口
        conn = db_connect(cfg)
        have = conn.execute("SELECT COUNT(*) FROM samples WHERE ok=1 AND ts>=? AND ts<?",
                            (int(start.timestamp()), int(end.timestamp()))).fetchone()[0]
        conn.close()
        # 睡过了窗口：当天一条都没采到，且离结束不到 6 小时，就补一笔代表当天
        if now >= end and have == 0 and now < end + timedelta(hours=6):
            print("窗口已结束（%s–%s），补采一次" % (start.strftime("%H:%M"), end.strftime("%H:%M")))
            do_sample(cfg, sec, quiet=args.quiet)
            return 0
        print("不在采样窗口（%s–%s），跳过" % (start.strftime("%H:%M"), end.strftime("%H:%M")))
        return 0

    total = relogins = fails = 0
    print("窗口采样：%s – %s，每 %d 秒一次（Ctrl-C 停止）"
          % (start.strftime("%m-%d %H:%M"), end.strftime("%H:%M"), every))
    try:
        while True:
            if now_local() >= end:
                break
            # 重登会顶掉手机上的小程序登录态，一小时最多重登 3 次
            result = do_sample(cfg, sec, quiet=True, render=False,
                               allow_login=(relogins < 3))
            total += 1
            if result.get("relogin"):
                relogins += 1
            if result["ok"]:
                fails = 0
                if not args.quiet:
                    print("  %s  ¥%.2f" % (now_local().strftime("%H:%M:%S"), result["balance"]))
            else:
                fails += 1
                if not args.quiet:
                    print("  %s  失败：%s" % (now_local().strftime("%H:%M:%S"),
                                            str(result["error"])[:70]))
            if relogins >= 3 and fails >= 5:
                print("重登次数已用完且持续失败，提前结束本次窗口")
                break
            nxt = (int(time.time()) // every + 1) * every
            wait = nxt - time.time()
            if wait > 0:
                time.sleep(wait)
    except KeyboardInterrupt:
        print("\n已手动停止")
    finally:
        conn = db_connect(cfg)
        render_dashboard(conn, cfg)
        conn.close()
        st = conn_stats()
        log("窗口采样结束：%d 次采样，重登 %d 次，连接新建 %d / 复用 %d（%.0f%%）"
            % (total, relogins, st["new"], st["reuse"], st["reuse_pct"]))
        print("本次共采 %d 次（连接新建 %d 条、复用 %d 次，复用率 %.0f%%），曲线已刷新"
              % (total, st["new"], st["reuse"], st["reuse_pct"]))
    return 0


def cmd_analyze(args) -> int:
    """按余额日拆出每一次扣费，便于倒推计费规则（哪天、几点、扣几次、每次多少）。"""
    cfg = load_config()
    boundary = day_boundary(cfg)
    days = max(1, int(args.days or 7))
    cutoff = int(time.time()) - days * 86400
    conn = db_connect(cfg)
    # 把窗口之前最后一条也取出来当基准，否则窗口内第一笔下降会被吞掉
    baseline = conn.execute(
        "SELECT ts, balance FROM samples WHERE ok=1 AND ts<? ORDER BY ts DESC LIMIT 1",
        (cutoff,)).fetchone()
    rows = conn.execute("SELECT ts, balance FROM samples WHERE ok=1 AND ts>=? ORDER BY ts",
                        (cutoff,)).fetchall()
    fails = conn.execute("SELECT COUNT(*) FROM samples WHERE ok=0 AND ts>=?",
                         (cutoff,)).fetchone()[0]
    conn.close()

    seq = ([tuple(baseline)] if baseline else []) + [tuple(r) for r in rows]
    changes = []
    prev = None
    for ts, balance in seq:
        if prev is not None:
            delta = round(balance - prev, 2)
            if abs(delta) >= 0.005:
                changes.append({"ts": int(ts), "delta": delta})
        prev = balance

    # 按"余额日"归组，而不是自然日：00:20 那笔扣的是前一天的用量
    by_day = {}
    for item in changes:
        by_day.setdefault(balance_day(item["ts"], boundary), []).append(item)

    print("统计范围：最近 %d 天（有效样本 %d 条，失败 %d 次；按余额日 %02d:%02d 划分）"
          % (days, len(rows), fails, boundary[0], boundary[1]))
    spends, gaps = [], []
    now_ts = int(time.time())
    for day in sorted(by_day):
        items = by_day[day]
        used = sum(-c["delta"] for c in items if c["delta"] < 0)
        added = sum(c["delta"] for c in items if c["delta"] > 0)
        done = day_end_ts(day, boundary) <= now_ts
        print("\n%s   扣费 %d 次   合计 ¥%.2f%s%s"
              % (day.isoformat(), len([c for c in items if c["delta"] < 0]), used,
                 ("   充值 +¥%.2f" % added) if added > 0 else "",
                 "" if done else "   （进行中，尚未结算完）"))
        prev_ts = None
        for c in items:
            stamp = datetime.fromtimestamp(c["ts"], TZ_LOCAL).strftime("%H:%M:%S")
            if c["delta"] < 0:
                spends.append(-c["delta"])
            if prev_ts is not None and c["delta"] < 0:
                gaps.append((c["ts"] - prev_ts) / 60.0)
            prev_ts = c["ts"]
            print("    %s    %+.2f" % (stamp, c["delta"]))
    if not changes:
        print("\n这段时间没有余额变动（或样本不足）。")
        return 0

    if spends:
        ordered = sorted(spends)
        n = len(ordered)
        mid = ordered[n // 2] if n % 2 else (ordered[n // 2 - 1] + ordered[n // 2]) / 2
        print("\n单次扣费 %d 笔：最小 ¥%.2f / 中位 ¥%.2f / 最大 ¥%.2f / 平均 ¥%.2f"
              % (n, min(spends), mid, max(spends), sum(spends) / n))
    if gaps:
        ordered = sorted(gaps)
        n = len(ordered)
        mid = ordered[n // 2] if n % 2 else (ordered[n // 2 - 1] + ordered[n // 2]) / 2
        print("相邻扣费间隔 %d 个：最短 %.0f 分 / 中位 %.0f 分 / 最长 %.0f 分"
              % (n, min(gaps), mid, max(gaps)))
    return 0


def cmd_status(args) -> int:
    cfg, sec = load_config(), load_secrets()
    conn = db_connect(cfg)
    threshold = float(cfg["alert"]["threshold_yuan"])
    data = compute_stats(conn, cfg)
    latest = data["latest"]
    print("房间    : %s" % cfg["room"]["label"])
    print("阈值    : ¥%.2f" % threshold)
    win = (cfg.get("sampling") or {}).get("window") or {}
    if sampling_mode(cfg) == "daily":
        print("采样策略: 每天 %s（共 %d 次；失败时每 15 分钟自动补采，直到成功）"
              % (" / ".join("%02d:%02d" % hm for hm in daily_slots(cfg)),
                 len(daily_slots(cfg))))
        print("            %s 之前的样本算前一天（余额日边界）"
              % str((cfg.get("sampling") or {}).get("day_boundary") or "08:00"))
    elif win.get("start") and win.get("end"):
        print("采样策略: 每天 %s–%s 每 %d 秒密集采样，其余时间手动补采"
              % (win["start"], win["end"], int(win.get("interval_seconds") or 30)))
    else:
        print("采样间隔: %d 分钟" % int(cfg["sampling"]["interval_minutes"]))
    print("数据库  : %s" % db_path(cfg))
    print("凭据    : openid=%s unionid=%s token=%s" % (
        mask(sec["openid"]), mask(sec["unionid"]), mask(sec["token"])))
    if latest:
        print("当前余额: ¥%.2f  (%s)" % (latest["balance"], latest["iso"]))
        print("日均消耗: ¥%.2f/天（%d 个完整日）   预计可用: %s 天" % (
            data["stats"]["avg_daily_7d"], data["stats"]["avg_days"],
            data["stats"]["days_left"] if data["stats"]["days_left"] is not None else "数据不足"))
        print("最近结算: %s 全天 ¥%.2f   当日已扣: ¥%.2f" % (
            data["stats"]["last_settled_day"] or "—",
            data["stats"]["last_settlement"], data["stats"]["today_used"]))
    else:
        print("当前余额: 无有效采样")
    print("有效采样: %d 条，起始于 %s" % (data["stats"]["count"], data["stats"]["first_iso"] or "—"))
    print("连续失败: %d 次" % consecutive_failures(conn))
    print("最近告警: " + ("无" if last_alert_ts(conn, "low_balance") is None else
                         iso(datetime.fromtimestamp(last_alert_ts(conn, "low_balance"), TZ_LOCAL))))
    conn.close()

    try:
        out = subprocess.run(["launchctl", "list"], capture_output=True, text=True, timeout=10).stdout
        line = [row for row in out.splitlines() if "io.github.lithiumspectrum.balance-tracker" in row]
        print("launchd : " + (line[0].strip() if line else "未安装（用 scripts/install_launchd.sh 安装）"))
    except Exception:                                     # noqa: BLE001
        print("launchd : 无法查询")
    return 0


def cmd_doctor(args) -> int:
    """逐项自检，给交接/排障用。"""
    ok_all = True
    print("== 1. 配置文件 ==")
    if os.path.exists(CONFIG_PATH):
        cfg = load_config()
        print("   OK  config.json（房间 %s）" % cfg["room"]["label"])
    else:
        print("   !!  缺少 config.json")
        return 1

    print("== 2. 凭据 ==")
    sec = load_secrets()
    for key in ("openid", "unionid"):
        if sec.get(key):
            print("   OK  %s = %s" % (key, mask(sec[key])))
        else:
            print("   !!  缺少 %s" % key)
            ok_all = False
    print("   ..  token = %s（失效会自动重登）" % mask(sec.get("token", "")))

    print("== 3. 网络与接口 ==")
    try:
        status, _ = http_get(cfg["api"]["base"] + "/web-app/home/getShowBtn",
                             client_headers(), cfg["api"]["timeout_seconds"])
        print("   OK  网关可达（HTTP %s）" % status)
    except Exception as exc:                              # noqa: BLE001
        print("   !!  网关不可达：%s" % exc)
        ok_all = False

    print("== 3b. 传输路径 ==")
    print("   ..  " + transport_diag(cfg["api"]["base"]))

    print("== 4. 登录 + 查余额 ==")
    try:
        token = api_login(cfg, sec)
        balance = api_balance(cfg, token)
        print("   OK  登录成功，余额 ¥%.2f" % balance)
    except Exception as exc:                              # noqa: BLE001
        print("   !!  失败：%s" % exc)
        ok_all = False

    print("== 5. 数据库 ==")
    try:
        conn = db_connect(cfg)
        count = conn.execute("SELECT COUNT(*) FROM samples").fetchone()[0]
        conn.close()
        print("   OK  %s（%d 条记录）" % (db_path(cfg), count))
    except Exception as exc:                              # noqa: BLE001
        print("   !!  数据库异常：%s" % exc)
        ok_all = False

    print("== 6. 定时任务 ==")
    try:
        out = subprocess.run(["launchctl", "list"], capture_output=True, text=True, timeout=10).stdout
        if "io.github.lithiumspectrum.balance-tracker" in out:
            print("   OK  launchd 已加载")
        else:
            print("   ..  未安装（scripts/install_launchd.sh）")
    except Exception:                                     # noqa: BLE001
        print("   ..  无法查询 launchctl")

    print("== 7. 提醒渠道 ==")
    for channel in notify_channels(cfg):
        print("   ..  %s" % channel)
    print("   ..  首次使用 macOS 通知需在 系统设置 > 通知 中允许 Script Editor/osascript")

    print("\n结论：" + ("全部通过" if ok_all else "存在失败项，见上方 !! 行"))
    return 0 if ok_all else 1


def cmd_setup(args) -> int:
    """首次配置：写入 openid/unionId，自动查房间号并验证余额。

    所有个人身份都在 secrets.json / config.json 里，代码不含硬编码，
    因此这个命令既可以给本机用，也可以给任何 fork 的人用。
    """
    cfg, sec = load_config(), load_secrets()

    openid = (args.openid or sec.get("openid") or "").strip()
    unionid = (args.unionid or sec.get("unionid") or "").strip()
    if not openid and sys.stdin.isatty():
        openid = input("openId（微信小程序登录换取，28 位左右）: ").strip()
    if not unionid and sys.stdin.isatty():
        unionid = input("unionId: ").strip()
    if not openid or not unionid:
        print("缺少 openId / unionId。", file=sys.stderr)
        print("获取方式见 docs/API.md 第 7.2 节：小程序抓一次 certificateLogin 响应即可，二者长期不变。", file=sys.stderr)
        return 2

    area = args.area or cfg["room"].get("apartment_id") or 16
    try:
        area = int(area)
    except (TypeError, ValueError):
        print("公寓片区 ID 必须是整数：%r" % (area,), file=sys.stderr)
        return 2

    sec["openid"], sec["unionid"] = openid, unionid
    save_secrets(sec)
    print("已写入 secrets.json（权限 600）：openid=%s unionid=%s"
          % (mask(openid), mask(unionid)))

    token = api_login(cfg, sec)
    print("登录成功，token=%s" % mask(token))

    rooms = api_rooms(cfg, token, area)
    if not rooms:
        print("片区 %s 下没有查到绑定房间，请确认 areaId 是否正确。" % area, file=sys.stderr)
        return 1

    if args.room_id:
        matched = [r for r in rooms if str(r.get("id")) == str(args.room_id)]
        if not matched:
            print("指定的 roomId 不在返回列表里：%s" % args.room_id, file=sys.stderr)
            return 1
        room = matched[0]
    elif len(rooms) == 1:
        room = rooms[0]
    else:
        print("查到 %d 个房间：" % len(rooms))
        for i, r in enumerate(rooms, 1):
            print("  %d) %s %s-%s %s（id=%s）"
                  % (i, r.get("gongyu", ""), r.get("loudong", ""), r.get("louceng", ""),
                     r.get("room", ""), r.get("id")))
        if not sys.stdin.isatty():
            print("非交互模式下默认取第 1 个；如需指定请加 --room-id", file=sys.stderr)
            room = rooms[0]
        else:
            pick = input("选第几个（回车取 1）: ").strip() or "1"
            try:
                room = rooms[int(pick) - 1]
            except (ValueError, IndexError):
                print("序号无效：%s" % pick, file=sys.stderr)
                return 2

    label = (args.label or "%s %s-%s %s"
             % (room.get("gongyu", ""), room.get("loudong", ""),
                room.get("louceng", ""), room.get("room", ""))).strip()
    cfg["room"] = {"label": label, "apartment_id": area, "room_id": str(room["id"])}
    if args.webhook:
        cfg["alert"]["feishu_webhook"] = args.webhook
    if args.threshold is not None:
        cfg["alert"]["threshold_yuan"] = float(args.threshold)
    save_config(cfg)

    balance = api_balance(cfg, token)
    print("房间：%s" % label)
    print("room_id（余额接口用）：%s" % cfg["room"]["room_id"])
    print("当前余额：¥%.2f" % balance)
    print("下一步：./scripts/install_launchd.sh 安装采样任务（每天 %s）"
          % " / ".join("%02d:%02d" % hm for hm in daily_slots(cfg)))
    return 0


def cmd_login(args) -> int:
    cfg, sec = load_config(), load_secrets()
    token = api_login(cfg, sec)
    balance = api_balance(cfg, token)
    print("登录成功，token=%s，余额 ¥%.2f" % (mask(token), balance))
    return 0


def cmd_threshold(args) -> int:
    cfg = load_config()
    if args.value is None:
        print("当前阈值：¥%.2f" % float(cfg["alert"]["threshold_yuan"]))
        return 0
    value = float(args.value)
    if value < 0:
        print("阈值不能为负", file=sys.stderr)
        return 2
    cfg["alert"]["threshold_yuan"] = value
    save_config(cfg)
    print("阈值已设为 ¥%.2f（立即生效，无需重启定时任务）" % value)
    return 0


def cmd_channels(args) -> int:
    cfg = load_config()
    if not args.values:
        print("当前渠道：%s" % (cfg["alert"].get("channels") or []))
        print("可选：macos_notify / feishu_webhook / stdout")
        return 0
    cfg["alert"]["channels"] = args.values
    save_config(cfg)
    print("提醒渠道已设为：%s" % cfg["alert"]["channels"])
    return 0


def cmd_webhook(args) -> int:
    cfg = load_config()
    cfg["alert"]["feishu_webhook"] = args.url or ""
    save_config(cfg)
    print("飞书 webhook 已%s" % ("设置" if args.url else "清空"))
    return 0


def cmd_export(args) -> int:
    cfg = load_config()
    conn = db_connect(cfg)
    out = args.output or os.path.join(APP_DIR, "data", "balance-export.csv")
    rows = conn.execute(
        "SELECT ts_iso, ts, balance, ok, raw, source FROM samples ORDER BY ts").fetchall()
    with open(out, "w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh)
        writer.writerow(["ts_iso", "ts_unix", "balance_yuan", "ok", "raw", "source"])
        for row in rows:
            writer.writerow([row[0], row[1], "" if row[2] is None else "%.2f" % row[2], row[3], row[4], row[5]])
    print("已导出 %d 条到 %s" % (len(rows), out))
    conn.close()
    return 0


def cmd_render(args) -> int:
    cfg = load_config()
    conn = db_connect(cfg)
    out = render_dashboard(conn, cfg)
    conn.close()
    print("已生成 %s" % out)
    return 0


def cmd_notify_test(args) -> int:
    cfg = load_config()
    results = notify(cfg, "余额监控测试", "这是一条测试提醒", "如果你看到这条通知，说明提醒链路是通的。")
    print("推送结果：%s" % results)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="tracker.py",
        description="宿舍水电余额监控：每小时采样、长期记录、低余额提醒。",
    )
    sub = parser.add_subparsers(dest="command")

    p_fetch = sub.add_parser("fetch", help="采一次余额并落盘、告警、刷新曲线（launchd 调用的就是这个）")
    p_fetch.add_argument("-q", "--quiet", action="store_true", help="静默模式，仅写日志")
    p_fetch.add_argument("--if-stale", type=int, default=0, metavar="MIN",
                         help="仅在最近成功采样早于 MIN 分钟时才采（launchd 的补采用）")
    p_fetch.set_defaults(func=cmd_fetch)

    p_guard = sub.add_parser("guard", help="补采守卫：该采的时刻缺样本就立刻补一次（launchd 每 15 分钟调用）")
    p_guard.add_argument("--quiet", action="store_true")
    p_guard.set_defaults(func=cmd_guard)

    p_run = sub.add_parser("run", help="前台常驻循环（不用 launchd 的替代方案）")
    p_run.set_defaults(func=cmd_run)

    p_watch = sub.add_parser("watch", help="结算窗口密集采样（默认 08:00–09:00 每 30 秒一次）")
    p_watch.add_argument("-q", "--quiet", action="store_true", help="静默模式，仅写日志")
    p_watch.add_argument("--start", help="窗口开始，HH:MM（默认取 config.json）")
    p_watch.add_argument("--end", help="窗口结束，HH:MM")
    p_watch.add_argument("--every", type=int, help="采样间隔（秒）")
    p_watch.add_argument("--once", action="store_true", help="只采一次就退出（手动测试用）")
    p_watch.set_defaults(func=cmd_watch)

    p_analyze = sub.add_parser("analyze", help="按天拆分扣费明细，倒推计费规则")
    p_analyze.add_argument("--days", type=int, default=7, help="统计最近多少天（默认 7）")
    p_analyze.set_defaults(func=cmd_analyze)

    p_status = sub.add_parser("status", help="查看当前余额、统计、定时任务状态")
    p_status.set_defaults(func=cmd_status)

    p_doctor = sub.add_parser("doctor", help="逐项自检：配置/凭据/网络/登录/数据库/定时")
    p_doctor.set_defaults(func=cmd_doctor)

    p_setup = sub.add_parser("setup", help="首次配置：写入 openid/unionId，自动查房间并验证余额")
    p_setup.add_argument("--openid", help="小程序登录返回的 openId（长期不变）")
    p_setup.add_argument("--unionid", help="小程序登录返回的 unionId（长期不变）")
    p_setup.add_argument("--area", type=int, help="公寓片区 ID（默认沿用 config，通常 16）")
    p_setup.add_argument("--room-id", dest="room_id", help="多房间时指定 getDefault 返回的 id")
    p_setup.add_argument("--label", help="自定义房间显示名")
    p_setup.add_argument("--webhook", help="顺便设置飞书机器人 webhook")
    p_setup.add_argument("--threshold", type=float, help="顺便设置低余额阈值（元）")
    p_setup.set_defaults(func=cmd_setup)

    p_login = sub.add_parser("login", help="强制重新登录（换取新 token 并验证余额）")
    p_login.set_defaults(func=cmd_login)

    p_th = sub.add_parser("threshold", help="查看或修改低余额阈值（元）")
    p_th.add_argument("value", nargs="?", help="例如 20 或 35.5；不填则显示当前值")
    p_th.set_defaults(func=cmd_threshold)

    p_ch = sub.add_parser("channels", help="查看或设置提醒渠道")
    p_ch.add_argument("values", nargs="*", help="macos_notify / feishu_webhook / stdout")
    p_ch.set_defaults(func=cmd_channels)

    p_wh = sub.add_parser("webhook", help="设置飞书群机器人 webhook")
    p_wh.add_argument("url", nargs="?", help="飞书自定义机器人地址；不填则清空")
    p_wh.set_defaults(func=cmd_webhook)

    p_render = sub.add_parser("render", help="只重新生成 dashboard.html")
    p_render.set_defaults(func=cmd_render)

    p_export = sub.add_parser("export", help="导出全量 CSV")
    p_export.add_argument("-o", "--output", help="输出路径")
    p_export.set_defaults(func=cmd_export)

    p_nt = sub.add_parser("notify-test", help="测试提醒渠道是否可用")
    p_nt.set_defaults(func=cmd_notify_test)

    return parser


def main(argv=None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if not getattr(args, "func", None):
        parser.print_help()
        return 0
    try:
        return args.func(args)
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
