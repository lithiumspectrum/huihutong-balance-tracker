# 宿舍水电余额接口文档（交接用）

> 项目：`balance-tracker` — 每小时查询一次宿舍水电余额、长期记录并绘制曲线、低余额提醒。
> 本文档只描述**上游接口**，与程序实现解耦。任何人拿着本文档 + 一次有效登录，都应能独立复现请求。
>
> 取证方式：微信小程序抓包 HAR（366 条记录，其中 `api.215123.cn` 相关 12 条）+ 本机实测验证（2026-11-17）。
> 实测条目与 HAR 条目索引的对应关系见「附录 A 证据表」。

---

## 1. 一句话概括

余额来自一个**第三方水电充值系统**，通过 `api.215123.cn` 的统一网关（`/proxy/qy/sdcz/*`）以 **Sa-Token 鉴权**访问；
鉴权令牌（`satoken`）不是长期固定值，而是用**微信 openId + unionId 换取的会话 Token**。
余额本身是**数值型字段 `result`**，但**鉴权失败时不会报 HTTP 错误，而是把 `result` 变成字符串 `"--"`** —— 这是全流程里最容易踩的坑。

---

## 2. 系统拓扑

```
微信小程序（AppID: wx2660b404a3b7575a，版本 169）
   │  ① wx.login() 拿到一次性 code
   ▼
https://api.215123.cn                    ← 统一网关（Spring Boot + Sa-Token）
   ├─ /web-app/auth/getOpenId            ← 用 code 换 openId / unionId（服务端代理微信 jscode2session）
   ├─ /web-app/auth/certificateLogin      ← 用 openId + unionId 换会话 Token（本项目的"登录"）
   ├─ /web-app/home/*                     ← 首页装修/公告/按钮开关（与余额无关，可忽略）
   └─ /proxy/qy/sdcz/*                    ← 反向代理到「水电充值(sdcz)」子系统
          ├─ getDefault?areaId=16         ← 查该片区下用户绑定的房间列表
          ├─ getRoomBalance               ← ★ 查余额（本项目唯一数据源）
          └─ remind                       ← 温馨提示（含数据同步与结算时间的业务规则）
```

> `qy` / `sdcz` 的具体含义属于推测（"企业" / "水电充值"拼音缩写），不影响调用；本文档只依赖 URL 字面量。

请求来源特征（小程序内嵌 XWeb 内核）：

| 项 | 值 |
|---|---|
| Referer | `https://servicewechat.com/wx2660b404a3b7575a/169/page-frame.html` |
| X-Requested-With 等价头 | `xweb_xhr: 1` |
| User-Agent | 含 `MicroMessenger/7.0.20.1781`、`MiniProgramEnv/Windows`、`XWEB/26134` |

---

## 3. 完整请求流程（时序）

| 步 | 动作 | 请求 | 产出 |
|---|---|---|---|
| ① | 小程序启动，`wx.login()` 拿一次性 `code` | — | `code`（一次性、约 5 分钟有效） |
| ② | code 换身份 | `GET /web-app/auth/getOpenId?code=<code>` | `openId`、`unionId`（**稳定不变**） |
| ③ | 换会话令牌 | `GET /web-app/auth/certificateLogin?openId=<>&unionId=<>` | `data.token`（JWT 字符串）、`tokenName="satoken"` |
| ④ | 拉绑定房间 | `GET /proxy/qy/sdcz/getDefault?areaId=16` | 房间列表（含 `roomId`） |
| ⑤ | **查余额** | `GET /proxy/qy/sdcz/getRoomBalance?apartmentId=16&roomId=<roomId>` | `result`：余额数值 |

之后所有业务请求只需带一个请求头：

```
satoken: <第③步拿到的 token>
```

**关键结论：① 的 `code` 只能换一次身份、且几分钟就失效；但 ② 得到的 `openId`/`unionId` 是长期稳定的。**
因此程序首次登录后把 `openId`/`unionId` 存下来，**以后每次 token 失效都能自己重新"登录"，无需人工抓包**。这是本项目能无人值守的前提。

---

## 4. 接口规格

### 4.1 `GET /web-app/auth/getOpenId`

| 项 | 内容 |
|---|---|
| 用途 | 微信 `code` → `openId` / `unionId` |
| 参数 | `code`（query，必填，一次性） |
| 鉴权 | 无 |
| 备注 | `code` 时效极短，**手工复用必然失败**；程序不依赖此接口 |

### 4.2 `GET /web-app/auth/certificateLogin` ★核心

```http
GET /web-app/auth/certificateLogin?openId=<openId>&unionId=<unionId> HTTP/1.1
Host: api.215123.cn
Content-Type: application/json
```

响应（实测，已脱敏）：

```json
{
  "success": true,
  "message": "操作成功！",
  "code": 200,
  "data": {
    "nickName": null,
    "userId": "<userId>",
    "account": "<account>",
    "name": "<姓名>",
    "tokenName": "satoken",
    "token": "eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.eyJsb2dpblR5cGUi...",
    "openid": "<openId>",
    "unionId": "<unionId>"
  },
  "timestamp": 1794891195586,
  "requestId": null
}
```

要点：

- **不需要微信 code，也不需要密码**；`openId + unionId` 即可换 token（等于一个长期免密凭据）。
- `data.token` 就是后续 `satoken` 头的值；`data.tokenName` 告诉你头名是 `satoken`（不是 `Authorization`）。
- **单会话约束（实测确认）**：每次调用都会签发新 token 并**顶掉旧 token**。表现为：A token 正常 → 调用一次本接口 → A token 立即失效。程序必须"谁登录谁用"，登录成功后立刻落盘替换。
- 副作用：如果你在手机上打开小程序，会顶掉脚本的 token；脚本下次采样发现 `result="--"` 会自动重新登录，因此**互相顶掉但可自愈**，不丢数据。

### 4.3 `GET /proxy/qy/sdcz/getDefault`

```http
GET /proxy/qy/sdcz/getDefault?areaId=16
satoken: <token>
```

```json
{"success":true,"code":200,"result":{
  "wenhuiXinkaipu":[{"id":"<roomId>","gongyu":"<公寓名>","gongyuId":"<gongyuId>",
                     "loudong":"<楼栋>","loudongId":"<loudongId>","louceng":"<楼层>","loucengId":"<loucengId>",
                     "room":"<房间号>","roomId":"<房间编号>","isDelete":0}],
  "other":[],"wenyuan":[],"wenhui":[]}}
```

字段说明：`id` = 供给 `getRoomBalance` 的 `roomId`（注意**与 `roomId` 字段不是同一个东西**，`roomId:"<房间编号>"` 是房间编号，别混用）；`areaId=16` 与余额接口的 `apartmentId=16` 是同一片区标识。

### 4.4 `GET /proxy/qy/sdcz/getRoomBalance` ★唯一数据源

```http
GET /proxy/qy/sdcz/getRoomBalance?apartmentId=16&roomId=<roomId> HTTP/1.1
Host: api.215123.cn
satoken: <token>
Content-Type: application/json
```

成功响应（实测）：

```json
{"success":true,"message":"操作成功！","code":200,"result":149.43,"data":null,"timestamp":1794891410065}
```

| 字段 | 类型 | 含义 |
|---|---|---|
| `success` | bool | **不可作为鉴权判据**（鉴权失败时照样是 `true`） |
| `code` | int | 业务码，成功恒为 200 |
| `result` | number \| string | ★余额（元，两位小数）。**鉴权失败时为字符串 `"--"`** |
| `data` | null | 未使用 |
| `timestamp` | int | 服务端毫秒时间戳 |

参数：`apartmentId`、`roomId` 必须成对且必须与 `getDefault` 返回的绑定房间一致，否则查不到（本项目实测值已固化在 `config.json`）。

**实测请求头最小集**：只要 `satoken` 一个头即可返回 200（UA/Referer 非必需，但保留更接近真实客户端，降低被风控的概率）。

### 4.5 `GET /proxy/qy/sdcz/remind`

返回 HTML 富文本，含三条业务规则（原文）：

1. 当前显示余额**每两小时同步**，非实时数据，仅供参考；
2. 请核实房间信息后再充值；
3. 充值后**默认两小时内到账**；**凌晨 0:00–2:00 为系统结算时间，此期间充值费用无法及时到账**。

→ 对本项目的直接影响：小时级采样会出现"平台段"（同一数值持续 2 小时），曲线是阶梯状而非平滑曲线；这**不是程序故障**。

### 4.6 不存在的接口（已实测 404）

`getRechargeList` / `getUseDetail` / `getRoomUseList` / `getBalanceList` / `getRecord` 均返回 Spring Boot 默认 404 JSON：

```json
{"timestamp":"2026-11-17 13:27:55","status":404,"error":"Not Found","message":"No static resource ..."}
```

→ **上游没有开放的充值/用电明细接口，余额只能靠自己定时采样累积**。这决定了本项目的核心价值就是"长期采样 + 自建历史库"，而不是转发现有明细。

---

## 5. 鉴权机制细节

`satoken` 是 JWT：`<HEADER>.<PAYLOAD>.<SIGNATURE>`，算法 HS256。

```json
// HEADER
{"typ":"JWT","alg":"HS256"}
// PAYLOAD（实测解码后的全部内容）
{"loginType":"login","loginId":"NONE:<userId>","rnStr":"<rnStr>"}
```

要点：

- payload **没有 `exp`/`iat`**，有效期不由 JWT 自描述，而由服务端 Sa-Token 的会话（Redis 侧）控制 → **无法从 token 本身推算过期时间**。
- 因此程序**不能靠"预测过期时间"来续期**，只能靠"请求失败（`result="--"`）后重新登录"这种**被动自愈**。
- `loginId` 形如 `NONE:<userId>`，与 `certificateLogin` 返回的 `userId` 一致，可用于校验 token 是否属于本账户。
- 签名密钥仅服务端持有，**不可伪造**，也不要去伪造（本项目只读取自己的合法数据）。

---

## 6. 踩坑清单（交接重点）

| # | 坑 | 现象 | 正确做法 |
|---|---|---|---|
| 1 | **错误靠 `result` 类型表达，不靠 HTTP 状态码** | 未登录/失效时 HTTP 200、`success:true`、`code:200`，只有 `result` 从 `149.43` 变成 `"--"` | 判定成功 = `result` 可解析为数字；否则触发重新登录 |
| 2 | **重新登录会顶掉旧 token** | 旧 token 突然变 `"--"` | 登录成功后立即写盘；不要在别处缓存旧 token |
| 3 | **余额每 2 小时才同步** | 曲线出现 2 小时平台段 | 采样 1 小时一次没问题，但要按"阶梯"解读；判断消耗用相邻差分而非逐点斜率 |
| 4 | **0:00–2:00 结算期** | 该时段充值不到账、余额可能跳变 | 提示用户避免此时段充值；程序只需照常采样 |
| 5 | **`roomId` 有歧义** | `getDefault` 里 `id` 才是余额接口要的 `roomId`；`roomId:"<房间编号>"` 是房间编号 | 只用 `id` 字段 |
| 6 | **接口没有 `exp`，token 静默过期** | 程序某天开始全部返回 `"--"` | 已实现自动重登；重登也失败才告警 |
| 7 | **小程序和脚本互相顶号** | 打开小程序后脚本下一次采样失败 | 属正常，自动重登自愈；不要人工干预 |
| 8 | **高频轮询风险** | 可能触发风控/限流 | 只在结算窗口（08:00–09:00）密集采样，其余时间不请求；窗口内复用同一条 keep-alive 连接，避免 120 次重复 TLS 握手（见第 11 条） |
| 9 | **传输层失败和鉴权失败看起来都像"采样失败"** | 日志里 `EOF occurred in violation of protocol (_ssl.c:1129)`、`nodename nor servname provided` | 这是 DNS/TLS 层的问题，**不是**接口或凭据问题。区分方法：`result` 变成 `"--"` 才是鉴权；连 TCP/TLS 都没建起来就是传输层。程序现在按 0/4/12 秒重试 3 次，仍失败才记一条 `raw=network` |
| 10 | **本机可能被 Tailscale / 代理 TUN 接管出网** | 上游偶发 TLS 重置，尤其熄屏/唤醒前后 | `route -n get <解析出的IP>` 看出网网卡：是 `utunX` 说明走了隧道。2026-11-18 晚 21:05–00:05 连续 4 次失败即属此类（同期 Clash 空闲、接口压测 6/6 正常），`doctor` 的「传输路径」小节会打印解析 IP、系统代理与出口网卡 |
| 11 | **`urllib` 每个请求都新建连接并发 `Connection: close`** | 高频采样时 120 次/小时 = 120 次完整 TCP+TLS 握手，握手包在 30 秒节拍上高度规律，风控敏感且慢（每次 120–380 ms） | 改用 `http.client` 长连接 + 全局 `SSLContext`，按 `(scheme, host)` 缓存；实测新建 124 ms、复用 50 ms。对端关掉空闲连接时抛 `RemoteDisconnected`，捕获后立即重建重试，不吃 4 秒退避；`watch` 结束会打印复用率 |

---

## 7. 复现与验证

### 7.1 手工 curl

```bash
# 1) 登录，拿 token（把 openId/unionId 换成自己的）
curl -s 'https://api.215123.cn/web-app/auth/certificateLogin?openId=<openId>&unionId=<unionId>' \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["data"]["token"])'

# 2) 查余额
curl -s 'https://api.215123.cn/proxy/qy/sdcz/getRoomBalance?apartmentId=16&roomId=<roomId>' \
  -H "satoken: <上一步的 token>"
```

### 7.2 重新抓包（token 彻底失效、或接口改版时）

1. 电脑微信打开「慧湖通」小程序 → 进入水电缴费页；
2. Fiddler / Charles 抓 `api.215123.cn`，筛 `certificateLogin` 与 `getRoomBalance` 两条；
3. 从 `certificateLogin` 响应里取 `openid`、`unionId`，写入 `secrets.json`；
4. 运行 `./tracker.py login` 自检。

> 只要 `openId`/`unionId` 还在，就**不需要**重新抓包。它们只在"换微信账号 / 换绑定房间"时才需要更新。

### 7.3 健康自检

```bash
./tracker.py status      # 最近一次采样、连续失败次数、阈值、下次计划
./tracker.py doctor      # 逐项检查：配置/凭据/网络/登录/余额/数据库/launchd
```

---

## 8. 合规与边界

- 本项目**只读**：仅调用 2 个接口（登录、查余额），不涉及充值、支付、房间变更。
- 账号是使用者本人账户；`openId`/`unionId`/`token` 属**个人敏感凭据**，因此：
  - 真实凭据只存在本机 `secrets.json`（文件权限 600），**永不进 git**（已写入 `.gitignore`）；
  - 仓储里只保留 `secrets.example.json` 占位模板；
  - 日志中不得打印完整 token（打印时打码）。
- 采样间隔默认 60 分钟，避免对上游造成压力（上游本身就是 2 小时同步一次的静态数据）。

---

## 附录 A 证据表

| 事实 | 证据来源 |
|---|---|
| 余额 `result:149.43` | HAR entry #357（`getRoomBalance`，HTTP 200） |
| `certificateLogin` 只要 openId+unionId 即可换 token | HAR entry #344；本机实测复现成功 |
| 鉴权失败 → HTTP 200 且 `result:"--"` | 本机实测：空 token / 非法 token / 旧 token 三种情况均返回该形态 |
| 单会话顶号 | 本机实测：登录一次后，HAR 中原 token 立即从 `149.43` 变 `"--"` |
| 余额 2 小时同步、0–2 点结算 | HAR entry #352（`remind` 返回的富文本） |
| 房间 `id` 与 `roomId` 区别 | HAR entry #353（`getDefault`） |
| 明细类接口不存在 | 本机实测 5 个候选路径全部 404 |
| 请求头最小集 | 本机实测：仅带 `satoken` 即可 200 |

---

## 附录 B 配置项与接口的映射

| `config.json` 字段 | 对应接口参数 | 本项目取值 |
|---|---|---|
| `api.base` | 域名 | `https://api.215123.cn` |
| `room.apartment_id` | `getRoomBalance.apartmentId` / `getDefault.areaId` | `16` |
| `room.room_id` | `getRoomBalance.roomId`（来自 `getDefault.result[*].id`） | `<roomId>` |
| `room.label` | 仅用于显示 | `<公寓名> <楼栋>-<楼层> <房间号>` |
| `secrets.json.openid` / `unionid` | `certificateLogin.openId` / `unionId` | 本机私有，不入库 |

## 附录 C 计费规律观察（实测，持续更新）

> 这一节记录"上游到底怎么扣钱"，用于倒推计费规则。数据来源是本工具自己的采样库（上游没有历史明细接口）。

### C.1 已观测到的扣费分布

| 日期 | 扣费次数 | 时刻与金额 | 当天合计 |
|---|---|---|---|
| 2026-11-17 | 0（仅充值） | 23:14 +50.00 | — |
| 2026-11-18 | 3 | 08:05 -1.53 / 09:05 -8.88 / 10:05 -1.90 | ¥12.31 |
| 2026-11-19 | 2 | 08:35 -5.23 / 09:35 -9.01 | ¥14.24 |
| 2026-11-20 | 23（30 秒采样） | 08:00–10:59，单笔 ¥0.04–2.38 | ¥8.03 |
| 2026-11-21 | 10（30 秒采样） | 08:00–08:51 密集；15:56 的 -3.05 为手动补采测到的累积差额 | ¥9.39 |
| 2026-11-22 | 8（30 秒采样） | 08:06–09:44，收尾 -3.81 | ¥8.84 |

单笔金额：最小 ¥1.53 / 中位 ¥5.23 / 最大 ¥9.01 / 平均 ¥5.31（5 笔）。

### C.2 目前能下的结论

1. **扣费只发生在 8 点之后**，其余时段余额完全不动——这与"结算"的说法一致。
2. **一小时里会扣不止一次**，说明结算不是"一次性出账"，而是多条计费项分别落账（推测：水费/电费分账，或分时段用量分账）。
3. **上表的时刻精度只有 1 小时**，因为历史采样是整点小时级；`08:05`、`09:05` 这类时刻实际是"上一次采样之后到这一次采样之间发生的变动"。11-18 那笔 10:05 的 -1.90 更可能是 9–10 点之间结算的尾巴，而不是 10 点才计费。
4. 因此**无法从小时级数据区分"三笔独立扣费"和"一次扣费分三段落账"**，必须上 30 秒粒度才能看清。

### C.3 30 秒采样的实际结论（2026-11-22）

跑了三天 30 秒粒度，答案比想象中朴素：

1. **扣费本身在 12:00 前完成**。11-21 那条 15:56 的 -3.05，是当天 09:xx 之后没有采样、用户 15 点手动补采时才一次性测到的**累积差额**——发生时刻早于 15:56，只是被检测到得晚。因此不能用"下午的样本有变化"推断"下午在扣费"。
2. **单笔金额碎到 ¥0.04**。11-20 一小时里扣了 23 次，最小 0.04、最大 2.38，分布连续，没有阶梯档位。
3. **没有可倒推的固定节拍**。扣费时刻散落在 08:00–08:51 之间（0、3.5、4、8.5、9、13.5 分钟…），既不是整分钟轮询，也不是固定间隔，更像按请求顺序批量出账。
4. 结论：**30 秒粒度只是把一笔钱拆成更多碎块**，换不来计费规则。继续高频采样只会增加请求量与风控暴露，因此改为**每天一次**；采样时刻放在 **08:00 计费开始之前（07:30）**，这样每个点都确定是"前一天结算完"的值（归属日按 `day_boundary` 平移计算），需要时再手动 `watch` 复采。

保留下来的价值：历史密集数据仍在库里，`analyze --days 7` 随时能回看"某天几点扣了几笔"，作为对账依据。

### C.4 早期设想要回答的问题（已被 C.3 替代）

- 每次扣费之间间隔多久？是固定节拍（如每分钟一笔）还是集中在某几分钟？
- 同一时刻是否同时出现多笔（水+电）？金额是否有整数规律（如按 0.01 元/度阶梯）？
- 每天第一笔的时刻是否稳定？如果稳定，说明触发条件是定时任务而非用量阈值。
- 金额与前一天用量是否相关？需要连续多天窗口数据做回归。

采集方式：`./tracker.py watch`（默认 08:00–09:00 每 30 秒一次）；分析方式：`./tracker.py analyze --days 7`。
