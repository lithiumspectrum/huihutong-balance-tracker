# 慧湖通宿舍水电余额监控（huihutong-balance-tracker）

每天按 **07:30 / 12:00 / 20:00** 三个时刻抓宿舍水电余额（07:30 在 08:00 开始计费之前，拿到的必然是**前一天已经结算完**的值；后两个是备份点，漏采会自动补）；**长期存档**并按天画成曲线，余额低于阈值时给你推送提醒。

- 上游接口与踩坑细节见 [`docs/API.md`](docs/API.md)（交接必读）
- 程序结构与设计取舍见 [`docs/DESIGN.md`](docs/DESIGN.md)

当前监控的房间：见本机 `config.json` 的 `room.label`（仓库里的示例文件已脱敏）

**代码里没有任何个人身份或本机路径**：openId / unionId 只存在本机 `secrets.json`（600 权限、已 gitignore），数据目录由用户自己选。因此换一个人用，装完 App 在界面里填自己的 openId 即可。

---

## 0. 安装（两种方式）

**A. 直接装发布包（推荐）**

1. 从 Releases 下载 `BalanceBar-x.y.z.dmg`，打开后把 `BalanceBar.app` 拖进 Applications
2. 首次打开若提示"无法验证开发者"：右键图标 → 打开（App 未做 Apple 公证，属正常提示）
3. 启动后按向导选一个数据目录（空目录即可，App 会自动铺好 `tracker.py`、模板与配置骨架）
4. 在"配置账号"里填小程序抓包得到的 openId / unionId，保存时会自动换 token、查房间号、验证余额
5. 点"阈值 ¥xx"按钮 →"安装每日采样任务…"，即装好每天三个时刻的定时采样 + 漏采补采

**B. 从源码跑（开发者）**

```bash
git clone git@github.com:lithiumspectrum/huihutong-balance-tracker.git
cd huihutong-balance-tracker
./tracker.py setup            # 交互式：填 openid / unionid，自动查房间
./scripts/install_launchd.sh  # 装定时任务（07:30 / 12:00 / 20:00）与漏采守卫
./app/build.sh --install      # 编译并安装菜单栏 App
```

打发布包：`./scripts/make_release.sh`（产出 `dist/BalanceBar-x.y.z.{dmg,zip,sha256}`）

---

## 1. 它做了什么

| 能力 | 实现 |
|---|---|
| 每天三次采样 | 两个 LaunchAgent：`…balance-tracker` 每天 07:30 / 12:00 / 20:00 跑 `fetch`（07:30 早于 08:00 计费起点，那一笔属于**前一天**且已结算完毕）；`…balance-tracker.guard` 每 15 分钟跑一次 `guard`，只读本地库判断有没有漏采，缺了才请求网络，一直重试到成功。充值后手动点 App 的「立即采样」加一个充值点 |
| 传输层重试 | 一次请求内部按 0/4/12 秒重试 3 次，DNS 失败或 TLS 被重置时自动消化；仍失败才记一条 |
| 长期保存 | SQLite 主库 `data/balance.sqlite3` + 按月 CSV 镜像 `data/csv/balance-YYYY-MM.csv` |
| 曲线 | `dashboard.html`，自包含 HTML + Canvas 手绘，双击即看，不联网不启动服务 |
| 低余额提醒 | macOS 系统通知（默认）；可切换飞书群机器人 webhook |
| 免人工维护 | token 失效时用 openid/unionId 自动重新登录，无需重新抓包 |
| 每日曲线 | 一天一个点直接连线（无面积填充），充值点用琥珀色标出；缺采样的日子用虚线接力 |
| 连接复用 | 窗口内复用同一条 HTTPS 长连接（keep-alive）与同一个 token，120 次采样只握手一次，实测复用 ~50 ms / 新建 ~124 ms |
| 故障可见 | 连续 3 次采样失败会提醒；`doctor` 一键自检 |

## 2. 目录结构

```
huihutong-balance-tracker/
├── tracker.py                 # 主程序（仅标准库，兼容 Python 3.9）
├── config.example.json        # 配置模板（复制为 config.json）
├── config.json                # ★本机私有，已被 git 忽略
├── secrets.example.json       # 凭据模板（复制为 secrets.json）
├── secrets.json               # ★本机私有（openid/unionid/token），权限 600，已被 git 忽略
├── dashboard.html             # ★生成的曲线页（已被 git 忽略）
├── assets/dashboard.template.html
├── data/
│   ├── balance.sqlite3        # 主库（WAL 模式）
│   └── csv/balance-2026-11.csv
├── logs/
│   ├── tracker.log            # 采样日志（2MB 轮转）
│   ├── alerts.log             # 所有告警文本流水
│   ├── launchd.out / .err     # launchd 捕获的标准输出/错误
├── launchd/*.plist.template    # 定时任务模板
├── scripts/
│   ├── install_launchd.sh
│   └── uninstall_launchd.sh
├── .githooks/pre-commit       # 提交前拦截 token/openId 泄漏
├── app/                       # 原生菜单栏 App（可选，日常查看用）
│   ├── Sources/*.swift        # AppKit + Core Graphics，无第三方依赖
│   ├── Sources/Setup.swift    # 首次配置：选数据目录、填 openId、铺骨架
│   ├── build.sh               # 编译；--install 装进 /Applications；--release 出通用二进制
│   ├── install_login_item.sh  # 登录自启（写 LaunchAgent plist）
│   ├── Resources/project/     # ★构建时注入的运行文件，首次初始化目录时铺出去
│   ├── Info.plist             # LSUIElement=1（只在菜单栏，不进 Dock）
│   └── build/                 # ★编译产物（已被 git 忽略）
└── docs/{API.md,DESIGN.md}
```

## 3. 菜单栏 App（日常就用这个）

`app/` 目录是一个原生 macOS 菜单栏应用 **BalanceBar**：常驻菜单栏，状态栏标题直接显示余额，点开是余额卡片 + 曲线，不必再开浏览器或终端。

```bash
cd app
./build.sh              # 只编译，产物在 app/build/BalanceBar.app
./build.sh --install    # 编译 + 装进 /Applications + 设置登录自启
open /Applications/BalanceBar.app
```

- **职责边界**：App 只读 `data/balance.sqlite3`（`import SQLite3`，只读打开），不写库、不负责采样；每天 07:30 的那次采样仍由 launchd 的 `io.github.lithiumspectrum.balance-tracker` 完成，两者共享同一份数据。
- **界面**：`¥149.43` 大字余额、状态胶囊（余额充足 / 余额偏低 / 鉴权失败 / 无数据）、日均消耗 · 最近一次结算 · 预计可用三宫格、`NSBezierPath` 手绘曲线（7 天 / 30 天 / 90 天 / 全部，每天一个点、充值点为琥珀色，含阈值虚线）、最近变动列表。
- **交互**：曲线支持鼠标悬停，显示该点的金额与日期（充值点标注「充值后」），与网页版一致；`立即采样` 内部调 `tracker.py fetch`；`阈值 ¥20` 弹对话框改阈值（写回 `config.json`）；`完整页面` 打开 `dashboard.html`；`退出` 关闭 App（采样任务照常运行）。
- **自启**：`~/Library/LaunchAgents/io.github.lithiumspectrum.balancebar.login.plist`，`RunAtLoad` + `LimitLoadToSessionType=Aqua`，仅在有图形登录会话时拉起。
- **卸载**：
  ```bash
  launchctl bootout gui/501/io.github.lithiumspectrum.balancebar.login
  rm -f ~/Library/LaunchAgents/io.github.lithiumspectrum.balancebar.login.plist
  rm -rf /Applications/BalanceBar.app
  ```
- **为什么是纯 AppKit 而不是 SwiftUI**：本机只装了 Command Line Tools、没有完整 Xcode，SwiftUI 的 `@State` / `@StateObject` 宏插件缺失（编译器报 `external macro implementation type 'SwiftUIMacros.StateMacro' could not be found`），编译必失败。AppKit + Core Graphics（`NSBezierPath`）零宏、零第三方依赖，`swiftc` 一条命令即可出包。
- **自查入口**：`app/build/BalanceBar.app/Contents/MacOS/BalanceBar --render /tmp/bar.png` 离屏渲染面板为 PNG，不截屏就能看排版；`BALANCEBAR_AUTO_OPEN=1` 启动即展开面板，便于截取真实窗口。


## 4. 第一次使用（换机器 / 交接时照此执行）

```bash
cd balance-tracker
cp config.example.json config.json        # cp = copy（复制），改 room_id 与房间名
cp secrets.example.json secrets.json      # 填入 openid / unionid（见 docs/API.md 7.2）
chmod 600 secrets.json                    # chmod = change mode，600 = 仅本人可读写
git config core.hooksPath .githooks       # 启用凭据拦截钩子（clone 后必须执行一次）

./tracker.py doctor                       # 自检：配置/凭据/网络/登录/数据库
./scripts/install_launchd.sh              # 安装 07:30 / 12:00 / 20:00 采样 + 漏采守卫
```

## 5. 常用命令

`tracker.py` 的子命令一览（均为 `python3 tracker.py <子命令>` 的简写形式）：

| 命令 | 作用 |
|---|---|
| `./tracker.py fetch` | 立即采一次并落盘、判告警、刷新曲线（定时任务调用的就是它） |
| `./tracker.py status` | 当前余额、日均消耗（按已结束余额日）、最近一次结算、当日已扣、预计可用天数、连续失败、launchd 状态 |
| `./tracker.py doctor` | 逐项自检，排障首选 |
| `./tracker.py threshold 30` | **把低余额阈值改为 30 元**（不填数字则显示当前值；改完立即生效） |
| `./tracker.py channels macos_notify feishu_webhook` | 设置提醒渠道 |
| `./tracker.py webhook https://open.feishu.cn/...` | 设置飞书群机器人地址 |
| `./tracker.py notify-test` | 发一条测试提醒，确认链路通 |
| `./tracker.py render` | 只重新生成 dashboard.html |
| `./tracker.py export -o ~/Desktop/balance.csv` | 导出全量 CSV（备份/迁移用） |
| `./tracker.py login` | 强制重新登录并验证余额 |
| `./tracker.py watch` | **手动窗口密集采样**（研究扣费细节时用，已不再定时触发）：默认 08:00–09:00 每 30 秒一次；`--start/--end/--every` 可临时改，`--once` 只采一次 |
| `./tracker.py analyze --days 7` | 按天列出**每一笔**扣费（时间 + 金额）、每天合计、单次金额分布、相邻间隔，用来倒推计费规则 |
| `./tracker.py run` | 前台常驻循环（旧的整点模式，仅调试用，`Ctrl-C` 退出） |

定时任务相关（术语：`launchctl` = **launch control**，macOS 的任务调度控制命令）：

```bash
launchctl print gui/501/io.github.lithiumspectrum.balance-tracker | head -30   # print：查看任务状态
launchctl kickstart -k gui/501/io.github.lithiumspectrum.balance-tracker       # kickstart -k：立刻重跑一次
tail -f logs/tracker.log                                        # tail -f：持续跟踪日志尾部
~/…/huihutong-balance-tracker/scripts/uninstall_launchd.sh                # 卸载定时任务（保留数据）
```

## 6. 阈值与提醒：按需配置

**阈值随时可改，不必动文件：**

```bash
./tracker.py threshold 20     # 跌破 20 元提醒
./tracker.py threshold 35.5   # 支持小数
./tracker.py threshold        # 只看当前阈值
```

**三种提醒渠道的实现差异：**

| 渠道 | 怎么实现 | 前提 | 电脑关机/睡眠时 |
|---|---|---|---|
| `macos_notify`（默认） | 脚本调用 `osascript -e 'display notification …'`，由系统通知中心弹出，带提示音 | 首次需在「系统设置 → 通知」里允许 Script Editor / osascript 发通知 | 收不到（唤醒后不补弹历史通知，但数据不丢） |
| `feishu_webhook` | POST JSON 到你自己的飞书群「自定义机器人」地址，**纯 HTTP、无需登录态**，手机能收到 | 群里添加自定义机器人，复制 webhook；再 `./tracker.py webhook <url>` | 照常收到（与电脑状态无关） |
| `stdout` | 打印到终端/launchd 日志，供自己 grep | 无 | 无意义 |

想让手机也能收到提醒，用飞书渠道最省事：飞书群 → 设置 → 群机器人 → 添加「自定义机器人」→ 复制 Webhook 地址 → `./tracker.py webhook <地址>` → `./tracker.py notify-test` 验证。

飞书自定义机器人的 **安全设置** 与程序实现的对应关系（选错会被静默拒收）：

| 安全设置 | 程序能否兼容 | 说明 |
|---|---|---|
| 自定义关键词 | ✅ 推荐 | 关键词需出现在消息正文。本项目所有文案标题都含「余额」（`余额监控测试` / `宿舍水电余额偏低` / `余额已恢复` / `余额采样失败`），改文案时注意别把这个词删了 |
| IP 白名单 | ❌ 不建议 | 家庭/校园网出口 IP 会变，维护不了 |
| 签名校验（Secret） | ❌ 未实现 | 需要 `timestamp` + `sign`（HMAC-SHA256），当前只发纯文本 JSON；要这两种模式需另写签名逻辑 |

另有一个容易踩的坑：飞书在**关键词不匹配、签名错误、限流**时同样返回 **HTTP 200**，业务错误只在响应体的 `code` 字段里（`19024` 关键词未命中 / `19021` 签名失败 / `19022` IP 不在白名单 / `11232` 限流）。程序已解析该字段，非 0 会抛出异常而不是误报成功。

webhook 地址本身就是凭据（谁拿到谁能在群里发消息），它存在 `config.json`（已 gitignore）；`.githooks/pre-commit` 也会拦截形如 `open-apis/bot/v2/hook/<uuid>` 的地址被误提交。

提醒有 **冷却时间**（默认 6 小时），余额长期偏低时不会反复轰炸你；余额从下方回到阈值以上会发一条"已恢复"。

## 7. 数据可靠性

- **长期保存**：SQLite 单文件，WAL 模式；一条记录约 60 字节，按每天 120 条算，一年约 2.6 MB。
- **双份冗余**：同一份数据同时追加到按月 CSV，SQLite 损坏也能从 CSV 重建。
- **备份**：直接拷 `data/` 目录即可；或 `./tracker.py export` 出全量 CSV 存到别处。
- **精度**：余额保留 2 位小数。曲线按**天**取点，每天一个点；充值当天多一个点。
- **"一天"怎么划**：以计费起点 `sampling.day_boundary`（默认 08:00）为界——边界之前采到的样本算**前一天**。07:30 采到的还没开始当天扣费，它代表的就是前一天结算后的余额，所以那一点标在前一天；12:00 采到的已经进了当天计费窗口，标当天。这样相邻两点的差额正好等于中间那一天的全部扣费，日与日首尾相接、不重不漏。同一天里采了几次不影响结果——每天取该余额日**最晚**的一条代表这一天。
- **采样时刻不敏感**：12:00 到次日 08:00 之间采到都算同一天的结算值，早一点晚一点不影响口径，因此曲线上不做"采晚"标记；悬停里只如实写明"采样 HH:mm"。
- **充值当天是两个点**：这一天的余额被充值打断成两段，所以先画"充值前"的值，再在同一格里横移半格、竖直跳到"充值后"，跳升多少一眼可见；只有一条样本时跳升会被抹平。
- **横轴一天一格、等宽**：13 天就是 13 个等宽格子，点在格子中央（充值点在同一格里右移一点），不按真实时间比例画——凌晨采到的点不会被挤到前一天的格线上。
- **漏采**：Mac 睡眠时 launchd 会在唤醒后补跑。`status` 里的"采样完整度"按当前采样节拍（每天 1 次）计算，能看出漏了多少天。

## 8. 安全

- `openid` / `unionid` / `token` 是**个人凭据**，只存在本机 `secrets.json`（权限 600），**永不进 git**。
- 仓库自带 `.githooks/pre-commit`：提交中出现完整 JWT / openId / unionId / satoken 值会被直接拒绝（确需绕过用 `git commit --no-verify`，不建议）。
- 首次 `clone` 后执行 `git config core.hooksPath .githooks`，否则钩子不生效。
- 程序只读两个接口（登录、查余额），不涉及充值、支付。

## 9. 推送到 GitHub 前的检查

```bash
git remote add origin git@github.com:<你的账号>/balance-tracker.git   # remote add = 添加远端
git push -u origin main                                            # push -u = 推送并记忆上游分支
```

推之前请务必确认：

```bash
git status --ignored --short | grep -E 'secrets|config.json|data/|logs/'   # 看到 !! 前缀即为已忽略
git ls-files | grep -E 'secrets.json|config.json'                          # 必须无输出
```

- **仓库可见性**：房间号、房间名属于居住信息，默认建议私有；代码里未包含凭据，若公开请确认 `data/`、`secrets.json`、`config.json` 均已在 `.gitignore` 中。
- `.githooks/pre-commit` 会拦下完整 JWT / openId / unionId；`clone` 之后记得执行一次
  `git config core.hooksPath .githooks`，否则钩子不生效（Git 出于安全不自动执行他人仓库的钩子）。
- 数据与凭据不进仓库，所以**换机器时靠拷目录**（`data/` + `secrets.json`），不是靠 `git clone`。

## 10. 已知限制

1. 上游没有历史明细接口（充值/用电记录全部 404），历史只能靠自己采样累积，所以**从今天开始才有曲线**。
2. token 是单会话的：手机打开小程序会顶掉脚本的 token，脚本下次采样自动重登，**自愈但有约 1 小时的盲区**。
3. 微信换绑 / 小程序改版会导致自动登录失效，届时按 `docs/API.md` 7.2 重新抓一次包，更新 `openid`/`unionid` 即可。
4. 只在登录状态下运行；未登录时 launchd 任务仍在，但通知发不出（日志照写）。

## 11. 许可证

MIT License，见 [LICENSE](LICENSE)。代码可自由使用、修改、再发布，需保留版权声明；软件按"现状"提供，不附带任何担保。
