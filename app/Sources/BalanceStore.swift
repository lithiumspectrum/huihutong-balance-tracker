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
        let daily_at: String?
        let day_boundary: String?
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
    /// 计费窗口起点：早于这个时刻采到的余额算前一天
    private(set) var dayBoundary = "08:00"
    private(set) var samples: [BalanceSample] = []
    private(set) var dailyPoints: [DailyPoint] = []
    private(set) var changes: [ChangeItem] = []
    private(set) var failures: [Date] = []
    private(set) var avgDaily = 0.0
    private(set) var used24h = 0.0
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
        run("SELECT ts, 0 FROM samples WHERE ok=0 ORDER BY ts") { ts, _ in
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
            self.dailyAt = config.sampling?.daily_at ?? "07:30"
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

    private func recompute() {
        guard let last = samples.last else {
            avgDaily = 0; used24h = 0; daysLeft = nil; changes = []
            return
        }
        let now = Date()
        var used7 = 0.0, usedDay = 0.0
        var rows: [ChangeItem] = []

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
            if current.date >= now.addingTimeInterval(-7 * 86400) { used7 += -delta }
        }
        // 分母用"已观测天数"（首条样本到现在），而不是"首次出现下降"那天：
        // 计费集中在上午，某天没花钱就没有下降事件，按"首次下降"起算会把那天整段漏掉，
        // 等于把两天的钱摊到一天上，日均被高估近一倍（实测 ¥22.8 vs 实际 ¥14）。
        let coverageDays = samples.count > 1
            ? now.timeIntervalSince(samples[0].date) / 86400.0
            : 0
        let spanDays = max(1.0, min(7.0, coverageDays))
        avgDaily = used7 > 0 ? used7 / spanDays : 0
        used24h = usedDay
        daysLeft = avgDaily > 0 ? last.value / avgDaily : nil
        changes = Array(rows.suffix(6).reversed())
        dailyPoints = Self.buildDailyPoints(samples: samples, dayBoundary: dayBoundary)
    }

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
        var recharges: [Date: (date: Date, after: Double, before: Double)] = [:]
        if samples.count > 1 {
            for index in 1..<samples.count where samples[index].value - samples[index - 1].value > 0.005 {
                recharges[balanceDay(of: samples[index].date)] =
                    (samples[index].date, samples[index].value, samples[index - 1].value)
            }
        }

        var buckets: [Date: [(Date, Double)]] = [:]
        for sample in samples {
            buckets[balanceDay(of: sample.date), default: []].append((sample.date, sample.value))
        }

        var points: [DailyPoint] = []
        for (day, items) in buckets {
            if let recharge = recharges[day] {
                // 充值当天特殊：这一天的余额被打断成两段，给两个点，
                // 充值前那一段的最后一笔 + 充值后，否则跳升会被抹平
                let before = items.filter { $0.0 < recharge.date }
                let rep = before.max { $0.0 < $1.0 } ?? items.min { $0.0 < $1.0 }!
                points.append(DailyPoint(date: rep.0, value: rep.1, isRecharge: false))
                points.append(DailyPoint(date: recharge.date, value: recharge.after,
                                         isRecharge: true, from: recharge.before))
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
