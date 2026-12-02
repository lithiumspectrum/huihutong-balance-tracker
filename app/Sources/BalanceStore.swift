import AppKit
import Foundation
import SQLite3

// ---------------------------------------------------------------------------
// 数据层（AppKit，无 SwiftUI 依赖）：只读取 tracker.py 产出的 config.json 与 SQLite。
// 采集/告警仍归 launchd + tracker.py，本 App 负责"看得见 + 手动触发"。
// ---------------------------------------------------------------------------

struct BalanceSample {
    let date: Date
    let value: Double
}

/// 每日曲线上的一个点：平时一天一个（结算后的余额），充值当天多一个（充值后的余额）。
struct DailyPoint {
    let date: Date
    let value: Double
    let isRecharge: Bool
    /// 充值点专用：充值前的余额（用来画那一跳的起点）
    var from: Double? = nil
}

struct ChangeItem {
    let date: Date
    let delta: Double
    let balance: Double
}

enum Paths {
    /// 数据目录解析顺序：环境变量 → 用户在 App 里选的 → 构建时注入（仅本地开发用）→ 空（未配置）
    static var projectDir: String {
        if let v = ProcessInfo.processInfo.environment["BALANCE_TRACKER_HOME"], !v.isEmpty { return v }
        if let v = UserDefaults.standard.string(forKey: "projectDir"), !v.isEmpty { return v }
        if let v = Bundle.main.object(forInfoDictionaryKey: "ProjectDir") as? String, !v.isEmpty { return v }
        return ""
    }

    /// 目录里既有配置又有 tracker.py 才算可用
    static var configured: Bool {
        guard !projectDir.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: projectDir + "/config.json")
            && FileManager.default.fileExists(atPath: projectDir + "/tracker.py")
    }
    static var db: String { projectDir + "/data/balance.sqlite3" }
    static var dashboard: String { projectDir + "/dashboard.html" }
    static var tracker: String { projectDir + "/tracker.py" }
    static let python = "/usr/bin/python3"
}

private struct ConfigFile: Decodable {
    struct Room: Decodable { let label: String }
    struct Alert: Decodable { let threshold_yuan: Double }
    struct Sampling: Decodable {
        let interval_minutes: Int?
        let mode: String?
        let daily_at: SlotValue?
        let day_boundary: String?
    }
    /// daily_at 既可能是 "07:30" 也可能是 ["07:30","12:00","20:00"]，
    /// 用这个包装统一成数组，否则换了配置格式解码会整个失败、界面回落到默认值
    struct SlotValue: Decodable {
        let list: [String]
        init(from decoder: Decoder) throws {
            let container = try? decoder.singleValueContainer()
            if let text = try? container?.decode(String.self) {
                list = [text]
            } else if let many = try? container?.decode([String].self) {
                list = many
            } else {
                list = ["07:30"]
            }
        }
    }

    let room: Room
    let alert: Alert
    let sampling: Sampling?
}

enum Health { case ok, warn, bad, none }

final class BalanceStore {
    var onUpdate: (() -> Void)?

    private(set) var label = "宿舍水电余额"
    private(set) var threshold: Double = 20
    private(set) var intervalMinutes = 60
    private(set) var dailyMode = true
    private(set) var dailyAt = "07:30"
    private(set) var dailySlots: [String] = ["07:30"]
    /// 计费窗口起点：早于这个时刻采到的余额算前一天
    private(set) var dayBoundary = "08:00"
    private(set) var samples: [BalanceSample] = []
    private(set) var dailyPoints: [DailyPoint] = []
    private(set) var changes: [ChangeItem] = []
    private(set) var failures: [Date] = []
    private(set) var avgDaily = 0.0
    private(set) var avgDays = 0          // 参与日均计算的完整余额日数
    private(set) var used24h = 0.0
    private(set) var lastSettlement = 0.0 // 最近一个已结算完的余额日花了多少
    private(set) var lastSettledDay: String? = nil
    private(set) var todayUsed = 0.0      // 今天这个余额日到目前为止
    private(set) var todayLabel = ""      // 今天这个余额日的日期（MM-dd）
    private(set) var daysLeft: Double? = nil
    private(set) var consecutiveFails = 0
    private(set) var lastUpdate = Date()

    var balance: Double? { samples.last?.value }
    var latestDate: Date? { samples.last?.date }

    var health: Health {
        guard let balance else { return .none }
        if balance < threshold { return .bad }
        if balance < threshold * 1.5 { return .warn }
        return .ok
    }

    var healthText: String {
        switch health {
        case .ok: return "余额充足"
        case .warn: return "偏低，留意"
        case .bad: return "告急，建议充值"
        case .none: return "暂无数据"
        }
    }

    var menuBarTitle: String {
        guard let balance else { return "余额 —" }
        return "¥" + String(format: "%.2f", balance)
    }

    func reload() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let config = self.readConfig()
            let dbData = self.readDatabase()
            DispatchQueue.main.async {
                self.apply(config: config, dbData: dbData)
                self.onUpdate?()
            }
        }
    }

    private func readConfig() -> ConfigFile? {
        guard let data = FileManager.default.contents(atPath: Paths.projectDir + "/config.json") else { return nil }
        return try? JSONDecoder().decode(ConfigFile.self, from: data)
    }

    private func readDatabase() -> (samples: [BalanceSample], failures: [Date], consecutiveFails: Int) {
        var samples: [BalanceSample] = []
        var failures: [Date] = []
        var fails = 0
        var db: OpaquePointer?
        // 用 READWRITE 而不是 READONLY：库是 WAL 模式，当 tracker.py 正常退出后
        // -wal/-shm 会被删除，此时纯只读连接需要自己创建 -shm，会因"只读"而被拒（CANTOPEN），
        // 界面就会错误地显示"暂无数据"。READWRITE 允许创建 -shm，App 这边仍然只做查询。
        guard sqlite3_open_v2(Paths.db, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            return (samples, failures, fails)
        }
        defer { sqlite3_close(db) }

        func run(_ sql: String, _ each: (Int64, Double) -> Void) {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                each(sqlite3_column_int64(stmt, 0), sqlite3_column_double(stmt, 1))
            }
        }

        run("SELECT ts, balance FROM samples WHERE ok=1 ORDER BY ts") { ts, value in
            samples.append(BalanceSample(date: Date(timeIntervalSince1970: Double(ts)), value: value))
        }
        // 同网页口径：只算"最后一次成功之后"的失败，补采救回来的失败不上报
        run("SELECT ts, 0 FROM samples WHERE ok=0 "
            + "AND ts > (SELECT COALESCE(MAX(ts), 0) FROM samples WHERE ok=1) ORDER BY ts") { ts, _ in
            failures.append(Date(timeIntervalSince1970: Double(ts)))
        }

        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT ok FROM samples ORDER BY ts DESC LIMIT 60", -1, &stmt, nil) == SQLITE_OK,
           let stmt {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if sqlite3_column_int(stmt, 0) == 0 { fails += 1 } else { break }
            }
            sqlite3_finalize(stmt)
        }
        return (samples, failures, fails)
    }

    private func apply(config: ConfigFile?, dbData: (samples: [BalanceSample], failures: [Date], consecutiveFails: Int)) {
        if let config {
            self.label = config.room.label
            self.threshold = config.alert.threshold_yuan
            self.intervalMinutes = config.sampling?.interval_minutes ?? 60
            self.dailyMode = (config.sampling?.mode ?? "daily") == "daily"
            let slots = config.sampling?.daily_at?.list ?? ["07:30"]
            self.dailySlots = slots
            self.dailyAt = slots.joined(separator: " / ")
            self.dayBoundary = config.sampling?.day_boundary ?? "08:00"
        }
        self.samples = dbData.samples
        self.failures = dbData.failures
        self.consecutiveFails = dbData.consecutiveFails
        self.lastUpdate = Date()
        self.recompute()
    }

    /// 同步读取（离屏渲染、单元自查时用）
    func reloadSynchronously() {
        apply(config: readConfig(), dbData: readDatabase())
    }

    /// 某个余额日"结束"的时刻 = 次日 dayBoundary
    func dayEnd(_ day: Date) -> Date {
        let next = Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day
        return next.addingTimeInterval(Self.boundaryOffset(dayBoundary))
    }

    private func recompute() {
        guard let last = samples.last else {
            avgDaily = 0; avgDays = 0; used24h = 0; lastSettlement = 0
            lastSettledDay = nil; todayUsed = 0; todayLabel = ""; daysLeft = nil; changes = []
            return
        }
        let now = Date()
        var usedDay = 0.0
        var rows: [ChangeItem] = []
        // 按"余额日"归集扣费：00:20 那笔扣的其实是前一天的用量，不能算进今天
        var spentByDay: [Date: Double] = [:]

        for index in 1..<samples.count {
            let previous = samples[index - 1], current = samples[index]
            let delta = current.value - previous.value
            if abs(delta) >= 0.005 {
                rows.append(ChangeItem(date: current.date,
                                       delta: (delta * 100).rounded() / 100,
                                       balance: current.value))
            }
            guard delta < 0 else { continue }
            if current.date >= now.addingTimeInterval(-86400) { usedDay += -delta }
            spentByDay[balanceDay(of: current.date), default: 0] += -delta
        }

        // 只拿"已经结束"的余额日算日均：今天还没扣完，混进分母会把日均压低。
        // 而且逐日枚举（而不是只挑有扣费的日子）：某天一分钱没花也要占一格，
        // 否则等于把 6 天的钱摊到 5 天，日均被高估。
        var completed: [Date] = []
        if let first = samples.first {
            var cursor = balanceDay(of: first.date)
            while dayEnd(cursor) <= now {
                completed.append(cursor)
                cursor = Calendar.current.date(byAdding: .day, value: 1, to: cursor) ?? cursor.addingTimeInterval(86400)
            }
        }
        let recent = Array(completed.suffix(7))
        avgDays = recent.count
        let total = recent.reduce(0.0) { $0 + (spentByDay[$1] ?? 0) }
        avgDaily = recent.isEmpty ? 0 : total / Double(recent.count)

        if let lastDay = completed.last {
            lastSettlement = spentByDay[lastDay] ?? 0
            lastSettledDay = Self.monthDay.string(from: lastDay)
        } else {
            lastSettlement = 0
            lastSettledDay = nil
        }
        let today = balanceDay(of: now)
        todayUsed = spentByDay[today] ?? 0
        todayLabel = Self.monthDay.string(from: today)

        used24h = usedDay
        daysLeft = avgDaily > 0 ? last.value / avgDaily : nil
        changes = Array(rows.suffix(6).reversed())
        dailyPoints = Self.buildDailyPoints(samples: samples, dayBoundary: dayBoundary)
    }

    static let monthDay: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd"
        return f
    }()

    /// 计费边界的时刻偏移（把 "08:00" 变成当天 0 点起的秒数）
    static func boundaryOffset(_ boundary: String) -> TimeInterval {
        let parts = boundary.replacingOccurrences(of: "：", with: ":")
            .split(separator: ":").compactMap { Int($0) }
        let hour = parts.count > 0 ? parts[0] : 8
        let minute = parts.count > 1 ? parts[1] : 0
        return TimeInterval(hour * 3600 + minute * 60)
    }

    /// 余额所属日：把边界之前的时刻算作前一天（与 tracker.py: balance_day 同口径）
    func balanceDay(of date: Date) -> Date {
        let offset = Self.boundaryOffset(dayBoundary)
        return Calendar.current.startOfDay(for: date.addingTimeInterval(-offset))
    }

    /// 与 tracker.py 的 daily_points 保持同一口径：
    /// 以 dayBoundary 为界把样本归到"余额所属日"，每天取该组最晚的一条；
    /// 余额上升的那条样本额外记为"充值点"。
    static func buildDailyPoints(samples: [BalanceSample], dayBoundary: String) -> [DailyPoint] {
        guard !samples.isEmpty else { return [] }
        let offset = boundaryOffset(dayBoundary)
        let calendar = Calendar.current

        func balanceDay(of date: Date) -> Date {
            calendar.startOfDay(for: date.addingTimeInterval(-offset))
        }

        // 先找充值：余额比上一条高就是充值了；记下"充值后"和"充值前"
        // 一天可能充多次，所以按天存成数组（只留最后一笔会把前一次跳升抹掉）
        var recharges: [Date: [(date: Date, after: Double, before: Double)]] = [:]
        if samples.count > 1 {
            for index in 1..<samples.count where samples[index].value - samples[index - 1].value > 0.005 {
                recharges[balanceDay(of: samples[index].date), default: []]
                    .append((samples[index].date, samples[index].value, samples[index - 1].value))
            }
        }

        var buckets: [Date: [(Date, Double)]] = [:]
        for sample in samples {
            buckets[balanceDay(of: sample.date), default: []].append((sample.date, sample.value))
        }

        var points: [DailyPoint] = []
        for (day, items) in buckets {
            if let dayRecharges = recharges[day], let first = dayRecharges.first {
                // 充值当天特殊：这一天的余额被打断成两段，给两个点，
                // 充值前那一段的最后一笔 + 充值后，否则跳升会被抹平
                let before = items.filter { $0.0 < first.date }
                let rep = before.max { $0.0 < $1.0 } ?? items.min { $0.0 < $1.0 }!
                points.append(DailyPoint(date: rep.0, value: rep.1, isRecharge: false))
                for recharge in dayRecharges {
                    points.append(DailyPoint(date: recharge.date, value: recharge.after,
                                             isRecharge: true, from: recharge.before))
                }
            } else {
                let rep = items.max { $0.0 < $1.0 }!
                points.append(DailyPoint(date: rep.0, value: rep.1, isRecharge: false))
            }
        }

        points.sort { $0.date < $1.date }
        var merged: [DailyPoint] = []
        for point in points {
            if let last = merged.last, last.date == point.date {
                if point.isRecharge { merged[merged.count - 1] = point }
                continue
            }
            merged.append(point)
        }
        return merged
    }

    // ---------------- 动作 ----------------
    func sampleNow(completion: @escaping (String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Paths.python)
            process.arguments = [Paths.tracker, "fetch", "--quiet"]
            process.currentDirectoryURL = URL(fileURLWithPath: Paths.projectDir)
            let errPipe = Pipe()
            process.standardError = errPipe
            var note = "采样完成"
            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    let text = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    note = text.isEmpty ? "采样失败，详见 logs/tracker.log" : text
                }
            } catch {
                note = "无法启动 tracker.py：\(error.localizedDescription)"
            }
            DispatchQueue.main.async {
                self.reload()
                completion(note)
            }
        }
    }

    func saveThreshold(_ value: Double, completion: @escaping (String) -> Void) {
        threshold = value
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Paths.python)
            process.arguments = [Paths.tracker, "threshold", String(format: "%.2f", value)]
            process.currentDirectoryURL = URL(fileURLWithPath: Paths.projectDir)
            let note = (try? process.run()) != nil ? "阈值已保存为 ¥" + String(format: "%.2f", value) : "保存失败"
            process.waitUntilExit()
            DispatchQueue.main.async {
                self.reload()
                completion(note)
            }
        }
    }
}
