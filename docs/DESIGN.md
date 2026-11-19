# 设计说明（DESIGN）

> 面向接手维护的人。接口本身的事实见 [`API.md`](API.md)，这里只讲**程序为什么这么设计**。

## 1. 约束条件决定形态

在写第一行代码前，有 4 个硬约束是推导出来的，不是猜的：

| # | 事实（来自实测） | 对设计的影响 |
|---|---|---|
| 1 | 鉴权失败时 HTTP 仍是 200、`success:true`，只有 `result` 从数字变 `"--"` | 不能用状态码判断；必须把"取数成功"定义为"`result` 可解析为 float" |
| 2 | 每次登录会顶掉旧 token（单会话） | token 必须"用完即写盘"；只能被动自愈，不能预测过期 |
| 3 | 上游只提供当前余额，没有历史明细接口 | 历史只能自建，**必须长期稳定落盘**，这是本项目存在的理由 |
| 4 | 余额每 2 小时才同步一次 | 采样间隔取 1 小时已足够，再密集没有信息增量；曲线按"阶梯"解读 |

由此推出的选型：**单文件 Python 脚本 + SQLite + launchd**，而不是 Web 服务、容器、数据库集群。
理由：这是一个"每小时执行 1 秒"的任务，任何常驻进程、任何联网组件、任何依赖安装都是纯负担和故障面。

## 2. 分层

```
调度层  launchd（StartCalendarInterval Minute=5）  ──  或 ./tracker.py run 前台循环
   │
采集层  fetch_balance()  →  api_login() / api_balance()
   │                        失败即重登（唯一一次重试），再失败就记为失败样本
   │
存储层  insert_sample()  →  SQLite(samples) + CSV(按月)
   │
告警层  check_alerts()   →  notify() → macos_notify / feishu_webhook / stdout
   │
展示层  render_dashboard() → dashboard.html（模板 + 内嵌 JSON）
```

各层之间只通过普通函数参数传递，没有全局状态、没有线程、没有异步。单次执行全链路 < 2 秒。

## 3. 数据模型

```sql
samples(id, ts, ts_iso, balance, raw, ok, source)
alerts (id, ts, ts_iso, kind, balance, threshold, channels, detail)
meta   (key, value)          -- 预留
```

设计要点：

- **失败也入库**（`ok=0`、`balance=NULL`）。失败本身就是需要长期观测的信号，不能只写日志；
  否则"曲线上一段空白"无法区分"程序没跑"和"跑了但取不到"。
- `ts`（Unix 秒）是主时间轴，`ts_iso` 是给人看的本地时间（`+08:00`）；
  两者并存是为了**跨时区/跨设备**仍能正确排序，同时打开 CSV 也能直接读懂。
- `raw` 保留原始 `result` 字面值（`"149.43"` 或 `"--"`），用于事后区分"鉴权失效"与"接口改版"。
- `UNIQUE` 未加，但插入用 `INSERT OR IGNORE` + 同秒去重（`rowcount` 判断），防止 launchd 补跑造成重复点。
- `alerts` 表把"发过什么提醒"也持久化，冷却判断（`cooldown_hours`）与恢复判断都基于它，重启不丢状态。

## 4. 采集与自愈状态机

```
       ┌──────────── token 有效 ────────────┐
       │                                    ▼
  [取余额] ──result 是数字──► [写库] ──► [判告警] ──► [重绘]
       │
       └─result == "--" ──► [重新登录] ──► 再取一次
                                │
                                └─失败 ──► [记为失败样本] ──► 连续 3 次告警
```

- **只重试一次**：单会话顶号是确定性行为，重试两次以上只会在真故障时放大请求量。
- **失败样本不阻断告警判定**，但会单独累计"连续失败"计数；该计数只统计**队尾**连续失败，一旦成功即清零。
- 登录失败不会抛出到顶层，而是转成 `ok=0` 的样本，保证 launchd 任务永不"崩溃"退出（退出码非 0 会让 launchd 反复重试，反而制造噪音）。

## 5. 告警判定

| 场景 | 条件 | 抑制策略 |
|---|---|---|
| 低余额 | `balance < threshold` | 冷却 `cooldown_hours`（默认 6h）；但**"从阈值上方首次跌破"**视为跨线事件，立刻发 |
| 恢复 | 余额回到阈值上方，且上一次告警是低余额 | 每条低余额告警最多配一条恢复提醒 |
| 采样失败 | 队尾连续失败 ≥ `fail_alert_after`（默认 3） | 12 小时内最多一条 |

指标口径（`compute_stats`）：

- **日均消耗**：把最近 7 天内相邻有效样本的**负向差值**累加（充值造成的上升不计入），除以**已经观测了多少天**（首条样本到现在，上限 7 天，下限 1 天）。
- **分母为什么不能取"首次下降"**：计费集中在每天上午，某些整天没有花钱就没有下降事件。若分母从"第一次出现下降"算起，这类整天会被整段丢掉，等于把两天的钱摊到一天上。2026-11-19 实测：累计下降 ¥26.55、实际观测 1.90 天，正确值 ¥13.98/天，而按旧口径（从 11-18 07:05 首次下降起算 1.15 天）得 ¥22.80/天，高估约 63%，连带"预计可用"从 12.4 天缩到 7.6 天。网页版与菜单栏 App 必须用同一个分母（`tracker.py: compute_stats` 与 `BalanceStore.recompute()` 两处），改一处就要改另一处。
- **预计可用天数** = 当前余额 / 日均消耗；样本不足 1 天时按 1 天兜底，避免出现离谱数字。
- **采样完整度** = 有效样本数 / (时间跨度小时数 + 1)。用来暴露 Mac 睡眠漏采的比例。

## 6. 展示层

`dashboard.html` 是**渲染时把数据内嵌进模板**生成的静态页：

- 不启动 HTTP 服务 → 没有端口、没有跨设备访问风险、关掉终端也不影响；
- 不引用 CDN → 断网、飞行模式下照样能看；
- 曲线用 Canvas 手绘 → 无第三方图表库，单文件 ~30KB，永远不会因为依赖升级而坏；
- **不做整页自动重载**：`file://` 下 `location.reload()` 会有一瞬间白屏，观感像"曲线闪白"，因此改为右上角手动「刷新数据」按钮；
- 抗闪白三件套：`<head>` 最前面一段内联 `<style>` 先把 `html,body` 铺成 `#0e1116`（首帧就是深色，不会先白一下）；`draw()` 开头用 `fillRect` 铺满画布底色（原来的 `clearRect` 会留透明像素）；容器宽度还没算出来（`cssW < 120`）时用 `requestAnimationFrame` 重试，避免画出空白帧。

分段绘制：相邻样本间隔超过 `max(95 分钟, 2.5×采样间隔)` 就断开折线，把"漏采"和"数据平稳"在视觉上区分开。

### 6.1 原生菜单栏 App（`app/`）

网页版要开浏览器、文件躺在目录里，日常看余额这件事太绕，于是补了一个零依赖的菜单栏 App：

| 决策 | 理由 |
|---|---|
| 纯 AppKit + Core Graphics，不用 SwiftUI | 本机只有 Command Line Tools，缺 `SwiftUIMacros` 宏插件，`@State`/`@StateObject` 无法编译；AppKit 零宏零依赖，`swiftc` 一条命令出包 |
| `LSUIElement=1` + `NSStatusItem` | 只在菜单栏出现，不进 Dock、不抢焦点；标题直接显示 `¥149.43`，扫一眼就知道 |
| App **只读** SQLite | 采样、告警、自愈仍然全部在 `tracker.py`（launchd 驱动）里；App 不写库就不会和定时任务争 WAL 写锁，职责边界清晰 |
| 曲线自己画（`NSBezierPath`） | 不引入 Charts 等依赖，纵轴用 nice-step（1/2/5×10ⁿ）取整齐刻度，横轴末尾留 6% 边距，数据只到 14:05 时不会硬拉满一小时 |
| "立即采样"走 `Process` 调 `tracker.py fetch` | 复用同一套采集/告警/落库逻辑，不在 App 里再写一份网络请求 |
| 阈值改动用 `NSAlert` + `accessoryView` | 改完直接写回 `config.json`，CLI 与 App 看到的是同一个阈值 |
| 登录自启用 LaunchAgent | `RunAtLoad` + `LimitLoadToSessionType=Aqua`，只在图形会话里拉起，重启后自动回到菜单栏 |

排障经验（真实踩到的）：

1. `refresh()` 若在 `loadView` 之前被数据回调触发，`statValues` 还是空数组，取下标直接 SIGTRAP —— 解决：`controller.loadViewIfNeeded()` 前置 + `refresh()` 开头 `guard statValues.count == 3`。
2. 脚本里 `$TARGET）` 这种"变量名后面紧跟全角括号"会被 bash 吞进变量名，`set -u` 下立刻 `unbound variable` —— 统一写成 `${TARGET}`。
3. `-parse-as-library` 会让顶层 `main.swift` 表达式报错，纯 AppKit 手写 `NSApplication.run` 时不要加这个 flag。
4. 截图自查时 popover 圆角处出现的白色是**透明像素**（`alpha=0`），不是 UI 白底，不要为此改配色。

网页曲线还有一类坑，记在这里（症状：曲线变成一大块青色，网格和坐标全看不见）：

5. **canvas 高度自反馈放大**。`draw()` 里用 `canvas.getAttribute("height")` 取逻辑高度，紧接着又 `canvas.height = cssH * dpr` 把 DPR 倍率写回同一个属性；CSS 只给了 `width:100%`，元素高度跟着属性走。于是每画一次高度翻一倍：360→720→1440→…→顶到引擎上限，实测 CSS 高度 8,388,608px、页面总高 838 万像素。修法：逻辑高度用 JS 常量 `CHART_H`，并显式写 `canvas.style.height`，**永远不要从自己写回的属性里回读尺寸**。
6. 纵轴刻度小数位原来按数值大小决定（`abs(v)>=10` 保留 0 位，否则 1 位），结果同一个轴里出现 `¥0.0` 与 `¥100`。改成按刻度步长推导，并把 `-0.0` 归正为 0。

自查办法（比肉眼可靠）：在页面里读一次几何，正常应满足 `canvasAttr.h == 360 * dpr`、`cssRect.h == 360`、`bodyH` 在千级。若 `bodyH` 上百万，就是回到了第 5 条的坑。

## 7. 为什么不用 / 不用什么

| 方案 | 否决理由 |
|---|---|
| 常驻 Python 进程（`tracker.py run`） | 有内存泄漏/僵死风险，崩溃后无人拉起；launchd 是系统级守护，天然更可靠。保留 `run` 只是给不想装 launchd 的人用 |
| 云主机（豆包沙箱） | 实测为按会话拉起/回收的容器（`uptime` 仅数分钟），**不保证 7×24 常驻**，且不能 SSH 登录；数据也不在你本机 |
| 把数据写进飞书表格/云文档 | 需要额外登录态与网络，一旦失效整个记录链断掉；本地 SQLite 是零依赖的最短路径 |
| 抓包常驻 / 中间人代理 | 过度且脆弱，完全没有必要——接口本身就是普通 HTTPS GET |
| 依赖 `requests` 等第三方库 | 目标是 `git clone` 到任何一台 Mac 就能跑；标准库够用 |

## 8. 扩展点（若将来需要）

- **换房间 / 多房间**：`config.json` 的 `room` 换成目标房间；多房间则把 `room` 改为列表，并在 `samples` 增加 `room_id` 列（迁移见下）。
- **加渠道**（邮件、Bark、Telegram）：只需在 `notify()` 的 `if channel == ...` 分支加一个函数，并在 `cmd_channels` 里放行名称。
- **迁移数据库**：`tracker.py export` 出全量 CSV → 新机器 `import` 时按 `ts_unix` 去重回填。
- **补历史**（若未来发现上游有明细接口）：以 `source='backfill'` 写入，`source` 字段已为此预留。

## 9. 维护清单

| 周期 | 动作 |
|---|---|
| 每周 | `./tracker.py status` 看一眼连续失败与采样完整度 |
| 每月 | 打开 `dashboard.html` 浏览一次；确认 `data/` 有备份 |
| token 全失效时 | `./tracker.py doctor` → 按 `docs/API.md` 7.2 重抓包更新 `openid`/`unionid` |
| 换电脑时 | 拷整个项目目录（含 `secrets.json`、`data/`）→ 跑一次 `install_launchd.sh` |
