import AppKit

// ---------------------------------------------------------------------------
// 弹出面板：固定尺寸 400 x 622，手工坐标布局（可预测、无 AutoLayout 告警）
// 所有容器都用 FlippedView，坐标原点在左上，"从上往下"排版。
// ---------------------------------------------------------------------------

class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private func makeLabel(_ text: String,
                       size: CGFloat,
                       weight: NSFont.Weight = .regular,
                       color: NSColor = Theme.text) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = NSFont.systemFont(ofSize: size, weight: weight)
    label.textColor = color
    label.isBordered = false
    label.drawsBackground = false
    label.lineBreakMode = .byTruncatingTail
    return label
}

private func makeCard(_ frame: NSRect) -> FlippedView {
    let card = FlippedView(frame: frame)
    card.wantsLayer = true
    card.layer?.backgroundColor = Theme.panel.cgColor
    card.layer?.cornerRadius = 9
    card.layer?.borderWidth = 1
    card.layer?.borderColor = NSColor.white.withAlphaComponent(0.05).cgColor
    return card
}

final class PillView: FlippedView {
    private let dot = NSView()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.frame = NSRect(x: 9, y: 7, width: 6, height: 6)
        addSubview(dot)

        label.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        label.isBordered = false
        label.drawsBackground = false
        label.frame = NSRect(x: 21, y: 3, width: 110, height: 14)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    func update(text: String, color: NSColor) {
        label.stringValue = text
        label.textColor = color
        dot.layer?.backgroundColor = color.cgColor
        layer?.backgroundColor = color.withAlphaComponent(0.12).cgColor
        layer?.borderColor = color.withAlphaComponent(0.35).cgColor
        let font = label.font ?? NSFont.systemFont(ofSize: 10.5)
        let width = (text as NSString).size(withAttributes: [.font: font]).width + 32
        frame.size = NSSize(width: width, height: 20)
    }
}

/// 自绘的时间范围选择器（不用 NSSegmentedControl，避免系统蓝主题冲突）
final class WindowSelector: FlippedView {
    var onChange: ((Int) -> Void)?
    private(set) var selected = 1
    private let titles = ["7 天", "30 天", "90 天", "全部"]
    private var chips: [NSView] = []
    private var labels: [NSTextField] = []

    init(width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 22))
        wantsLayer = true
        layer?.backgroundColor = Theme.bg.cgColor
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        layer?.borderColor = Theme.line.cgColor

        let padding: CGFloat = 3
        let itemWidth = (width - padding * 2) / CGFloat(titles.count)
        for (index, title) in titles.enumerated() {
            let chip = FlippedView(frame: NSRect(x: padding + CGFloat(index) * itemWidth,
                                                y: padding, width: itemWidth, height: 16))
            chip.wantsLayer = true
            chip.layer?.cornerRadius = 5

            let label = makeLabel(title, size: 10, weight: .medium, color: Theme.dim)
            label.alignment = .center
            label.frame = NSRect(x: 0, y: 1, width: itemWidth, height: 14)
            chip.addSubview(label)

            let button = NSButton(title: "", target: self, action: #selector(clicked(_:)))
            button.tag = index
            button.isBordered = false
            button.isTransparent = true
            button.frame = NSRect(x: 0, y: 0, width: itemWidth, height: 16)
            chip.addSubview(button)

            addSubview(chip)
            chips.append(chip)
            labels.append(label)
        }
        applySelection()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    @objc private func clicked(_ sender: NSButton) {
        select(sender.tag)
        onChange?(sender.tag)
    }

    func select(_ index: Int) {
        selected = index
        applySelection()
    }

    private func applySelection() {
        for (index, chip) in chips.enumerated() {
            let active = index == selected
            chip.layer?.backgroundColor = active ? Theme.accent.withAlphaComponent(0.16).cgColor : NSColor.clear.cgColor
            labels[index].textColor = active ? Theme.accent : Theme.dim
        }
    }
}

final class BalanceViewController: NSViewController {
    private let store: BalanceStore
    private let width: CGFloat = 400
    private let height: CGFloat = 622

    private let roomLabel = makeLabel("宿舍水电余额", size: 13, weight: .semibold)
    private let subtitleLabel = makeLabel("每天 07:30 / 12:00 / 20:00 采样 · 漏采自动补", size: 10, color: Theme.dim)
    private let currencyLabel = makeLabel("¥", size: 17, weight: .medium, color: Theme.dim)
    private let balanceLabel = makeLabel("—", size: 34, weight: .semibold)
    private let pill = PillView()
    private let sampleTimeLabel = makeLabel("", size: 10, color: Theme.dim)
    private let failLabel = makeLabel("", size: 10, color: Theme.bad)

    private var statValues: [NSTextField] = []
    private var statTitles: [NSTextField] = []

    private let chart = ChartView(frame: .zero)
    private let chartTitle = makeLabel("余额曲线", size: 11.5, weight: .semibold)
    private let selector = WindowSelector(width: 196)

    private let changesTitle = makeLabel("最近变动", size: 9.5, color: Theme.dim)
    private let changesEmpty = makeLabel("暂无变动记录（需至少两次采样且数值发生变化）", size: 10, color: Theme.dim)
    private var changeDates: [NSTextField] = []
    private var changeDeltas: [NSTextField] = []
    private var changeValues: [NSTextField] = []

    private let sampleButton = NSButton(title: "立即采样", target: nil, action: nil)
    private let dashboardButton = NSButton(title: "完整页面", target: nil, action: nil)
    private let footerLabel = makeLabel("", size: 9.5, color: Theme.dim)
    private let quitButton = NSButton(title: "退出", target: nil, action: nil)
    private var thresholdButton: NSButton?

    private var toastTimer: Timer?

    init(store: BalanceStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    override func loadView() {
        let root = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.wantsLayer = true
        root.layer?.backgroundColor = Theme.bg.cgColor
        view = root
        buildUI(in: root)
    }

    private func buildUI(in root: NSView) {
        let margin: CGFloat = 16
        let contentWidth = width - margin * 2

        // ---- 顶部 ----
        roomLabel.frame = NSRect(x: margin, y: 14, width: 280, height: 17)
        subtitleLabel.frame = NSRect(x: margin, y: 33, width: 330, height: 13)
        root.addSubview(roomLabel)
        root.addSubview(subtitleLabel)

        let settingsButton = NSButton(title: "", target: self, action: #selector(openSettingsMenu))
        settingsButton.frame = NSRect(x: width - margin - 92, y: 13, width: 92, height: 22)
        thresholdButton = settingsButton
        settingsButton.attributedTitle = NSAttributedString(
            string: "阈值 ¥" + String(format: "%.0f", store.threshold),
            attributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
                         .foregroundColor: Theme.dim])
        settingsButton.bezelStyle = .inline
        settingsButton.controlSize = .small
        settingsButton.isBordered = false
        settingsButton.contentTintColor = Theme.dim
        root.addSubview(settingsButton)

        // ---- 余额 ----
        currencyLabel.frame = NSRect(x: margin, y: 74, width: 16, height: 20)
        balanceLabel.frame = NSRect(x: margin + 15, y: 56, width: 270, height: 44)
        root.addSubview(currencyLabel)
        root.addSubview(balanceLabel)

        pill.frame = NSRect(x: margin, y: 104, width: 100, height: 20)
        root.addSubview(pill)
        sampleTimeLabel.frame = NSRect(x: margin + 108, y: 109, width: 230, height: 14)
        root.addSubview(sampleTimeLabel)

        failLabel.frame = NSRect(x: margin, y: 124, width: 320, height: 13)
        root.addSubview(failLabel)

        // ---- 三宫格 ----
        let gap: CGFloat = 8
        let cardWidth = (contentWidth - gap * 2) / 3
        let titles = ["日均消耗", "最近一次结算", "预计可用"]
        for index in 0..<3 {
            let frame = NSRect(x: margin + (cardWidth + gap) * CGFloat(index), y: 142,
                               width: cardWidth, height: 54)
            let card = makeCard(frame)
            let title = makeLabel(titles[index], size: 9, color: Theme.dim)
            title.frame = NSRect(x: 10, y: 9, width: cardWidth - 20, height: 12)
            let value = makeLabel("—", size: 14, weight: .semibold)
            value.frame = NSRect(x: 10, y: 25, width: cardWidth - 20, height: 20)
            card.addSubview(title)
            card.addSubview(value)
            statValues.append(value)
            statTitles.append(title)
            root.addSubview(card)
        }

        // ---- 曲线卡片 ----
        let chartCard = makeCard(NSRect(x: margin, y: 206, width: contentWidth, height: 250))
        chartTitle.frame = NSRect(x: 12, y: 11, width: 100, height: 15)
        chartCard.addSubview(chartTitle)

        selector.frame = NSRect(x: chartCard.bounds.width - 12 - 196, y: 8, width: 196, height: 22)
        selector.onChange = { [weak self] _ in
            guard let self else { return }
            self.applyChartData()
        }
        chartCard.addSubview(selector)

        chart.frame = NSRect(x: 8, y: 38, width: chartCard.bounds.width - 16, height: 204)
        chart.wantsLayer = true
        chart.layer?.cornerRadius = 6
        chartCard.addSubview(chart)
        root.addSubview(chartCard)

        // ---- 变动列表 ----
        changesTitle.frame = NSRect(x: margin, y: 468, width: 120, height: 13)
        root.addSubview(changesTitle)

        changesEmpty.frame = NSRect(x: margin, y: 486, width: contentWidth, height: 14)
        root.addSubview(changesEmpty)

        for index in 0..<4 {
            let y = 486 + CGFloat(index) * 19
            let date = makeLabel("", size: 10, color: Theme.dim)
            date.frame = NSRect(x: margin, y: y, width: 130, height: 14)
            let delta = makeLabel("", size: 10, weight: .medium)
            delta.alignment = .right
            delta.frame = NSRect(x: width - margin - 150, y: y, width: 70, height: 14)
            let value = makeLabel("", size: 10, color: Theme.text.withAlphaComponent(0.85))
            value.alignment = .right
            value.frame = NSRect(x: width - margin - 72, y: y, width: 72, height: 14)
            root.addSubview(date)
            root.addSubview(delta)
            root.addSubview(value)
            changeDates.append(date)
            changeDeltas.append(delta)
            changeValues.append(value)
        }

        // ---- 按钮 ----
        let buttonWidth = (contentWidth - 8) / 2
        sampleButton.frame = NSRect(x: margin, y: 568, width: buttonWidth, height: 30)
        sampleButton.bezelStyle = .rounded
        sampleButton.target = self
        sampleButton.action = #selector(doSample)
        sampleButton.contentTintColor = Theme.accent
        root.addSubview(sampleButton)

        dashboardButton.frame = NSRect(x: margin + buttonWidth + 8, y: 568, width: buttonWidth, height: 30)
        dashboardButton.bezelStyle = .rounded
        dashboardButton.target = self
        dashboardButton.action = #selector(openDashboard)
        dashboardButton.contentTintColor = Theme.text.withAlphaComponent(0.8)
        root.addSubview(dashboardButton)

        footerLabel.frame = NSRect(x: margin, y: 606, width: 300, height: 13)
        root.addSubview(footerLabel)

        quitButton.frame = NSRect(x: width - margin - 40, y: 603, width: 40, height: 18)
        quitButton.bezelStyle = .inline
        quitButton.controlSize = .small
        quitButton.isBordered = false
        quitButton.target = self
        quitButton.action = #selector(quit)
        quitButton.contentTintColor = Theme.dim
        root.addSubview(quitButton)

        refresh()
    }

    // ---------------- 刷新 ----------------
    func refresh() {
        guard statValues.count == 3 else { return }   // 视图尚未构建时不刷新
        roomLabel.stringValue = store.label
        balanceLabel.stringValue = store.balance.map { String(format: "%.2f", $0) } ?? "—"

        let color: NSColor
        switch store.health {
        case .ok: color = Theme.accent
        case .warn: color = Theme.warn
        case .bad: color = Theme.bad
        case .none: color = Theme.dim
        }
        pill.update(text: store.healthText, color: color)
        // 每日模式下要说清两件事：这个余额属于哪一天、实际是什么时候采的。
        // 06:00/07:30 采到的是"前一天结算后"的值，只写"采样于"会让人误以为是当天的余额。
        if store.dailyMode, let point = store.dailyPoints.last {
            let day = Self.dayStamp(store.balanceDay(of: point.date))
            let clock = Self.clockStamp(point.date)
            sampleTimeLabel.stringValue = "结算日 " + day + " · 采样 " + clock
        } else {
            sampleTimeLabel.stringValue = store.latestDate.map { "采样于 " + Self.stamp($0) } ?? ""
        }
        failLabel.stringValue = store.consecutiveFails > 0 ? "连续 \(store.consecutiveFails) 次采样失败" : ""

        let insufficient = store.samples.count < 8
        statValues[0].stringValue = store.avgDaily > 0 ? "¥" + String(format: "%.2f", store.avgDaily)
            : (insufficient ? "积累中" : "—")
        statValues[0].textColor = store.avgDaily > 0 ? Theme.text : Theme.dim
        // 这张卡的口径：今天已经开始扣钱 → 显示"今天到目前为止"，昨天的结算退到标题之外；
        // 今天还没扣钱 → 显示最近一个走完的余额日。绝不把两天的下降加在一起。
        var settled = store.dailyMode ? store.lastSettlement : store.used24h
        var title = "最近一次结算"
        if store.dailyMode {
            if store.todayUsed > 0 {
                settled = store.todayUsed
                title = (store.todayLabel.isEmpty ? "今日" : store.todayLabel) + " 已扣"
            } else if let day = store.lastSettledDay {
                title = day + " 结算"
            }
        }
        statValues[1].stringValue = settled > 0 ? "¥" + String(format: "%.2f", settled)
            : (insufficient ? "积累中" : "—")
        statValues[1].textColor = settled > 0 ? Theme.text : Theme.dim
        statTitles[1].stringValue = title
        statValues[2].stringValue = store.daysLeft.map { String(format: "%.1f 天", $0) }
            ?? (insufficient ? "积累中" : "—")
        statValues[2].textColor = store.daysLeft != nil ? Theme.text : Theme.dim

        chart.threshold = store.threshold
        chart.intervalMinutes = store.intervalMinutes
        applyChartData()

        changesEmpty.isHidden = !store.changes.isEmpty
        for (index, date) in changeDates.enumerated() {
            if index < store.changes.count {
                let change = store.changes[index]
                date.stringValue = Self.stamp(change.date)
                changeDeltas[index].stringValue = (change.delta > 0 ? "+" : "") + String(format: "%.2f", change.delta)
                changeDeltas[index].textColor = change.delta > 0 ? Theme.accent : Theme.bad
                changeValues[index].stringValue = "¥" + String(format: "%.2f", change.balance)
                date.isHidden = false
                changeDeltas[index].isHidden = false
                changeValues[index].isHidden = false
            } else {
                date.isHidden = true
                changeDeltas[index].isHidden = true
                changeValues[index].isHidden = true
            }
        }

        footerLabel.stringValue = "更新于 " + Self.stamp(store.lastUpdate)
            + " · 阈值 ¥" + String(format: "%.0f", store.threshold)
            + " · \(store.dailyMode ? store.dailyPoints.count : store.samples.count) 个数据点"
    }

    /// 按当前范围把数据喂给曲线：每日模式喂 dailyPoints，其余模式喂原始样本
    private func applyChartData() {
        chart.dailyMode = store.dailyMode
        chart.dayBoundary = store.dayBoundary
        if store.dailyMode {
            chart.dailyPoints = visibleDailyPoints()
            chart.samples = []
        } else {
            chart.samples = visibleSamples()
            chart.dailyPoints = []
        }
    }

    private func secondsForSelection() -> TimeInterval? {
        switch selector.selected {
        case 0: return 7 * 86400
        case 1: return 30 * 86400
        case 2: return 90 * 86400
        default: return nil          // 全部
        }
    }

    private func visibleDailyPoints() -> [DailyPoint] {
        guard let last = store.dailyPoints.last?.date else { return [] }
        guard let seconds = secondsForSelection() else { return store.dailyPoints }
        return store.dailyPoints.filter { $0.date >= last.addingTimeInterval(-seconds) }
    }

    private func visibleSamples() -> [BalanceSample] {
        guard let last = store.samples.last?.date else { return [] }
        guard let seconds = secondsForSelection() else { return store.samples }
        return store.samples.filter { $0.date >= last.addingTimeInterval(-seconds) }
    }

    // ---------------- 动作 ----------------
    @objc private func doSample() {
        sampleButton.isEnabled = false
        sampleButton.title = "采集中…"
        store.sampleNow { [weak self] note in
            guard let self else { return }
            self.sampleButton.isEnabled = true
            self.sampleButton.title = "立即采样"
            self.refresh()
            self.showToast(note)
        }
    }

    private func showToast(_ text: String) {
        footerLabel.stringValue = text
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            self?.refresh()
        }
    }

    @objc private func openDashboard() {
        NSWorkspace.shared.open(URL(fileURLWithPath: Paths.dashboard))
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // 顶部的阈值小按钮现在弹出菜单：阈值、数据目录、定时任务都在这里
    @objc private func openSettingsMenu() {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        add("修改阈值…", #selector(editThreshold))
        add("选择数据目录…", #selector(chooseDirectory))
        add("安装每日采样任务…", #selector(installLaunchd))
        add("打开数据目录", #selector(revealProjectDir))
        let point = NSPoint(x: thresholdButton?.frame.minX ?? 300,
                            y: (thresholdButton?.frame.maxY ?? 30) + 4)
        menu.popUp(positioning: nil, at: point, in: view)
    }

    @objc private func chooseDirectory() {
        SetupFlow.changeDirectory(store: store)
        refresh()
    }

    @objc private func installLaunchd() {
        SetupFlow.installLaunchd()
    }

    @objc private func revealProjectDir() {
        guard Paths.configured else {
            SetupFlow.alert("还未配置", "先通过「选择数据目录…」指定一个目录。")
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: Paths.projectDir))
    }

    @objc private func editThreshold() {
        let alert = NSAlert()
        alert.messageText = "设置低余额提醒阈值"
        alert.informativeText = "余额跌破该值时发送系统通知。当前：¥" + String(format: "%.2f", store.threshold)
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.stringValue = String(format: "%.2f", store.threshold)
        field.font = NSFont.systemFont(ofSize: 12)
        alert.accessoryView = field

        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .alertFirstButtonReturn,
                  let value = Double(field.stringValue), value >= 0 else { return }
            self.store.saveThreshold(value) { note in
                self.thresholdButtonTitle(value)
                self.refresh()
                self.showToast(note)
            }
        }

        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    private func thresholdButtonTitle(_ value: Double) {
        guard let button = thresholdButton else { return }
        button.attributedTitle = NSAttributedString(
            string: "阈值 ¥" + String(format: "%.0f", value),
            attributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
                         .foregroundColor: Theme.dim])
    }

    static func dayStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd"
        return formatter.string(from: date)
    }

    static func clockStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        let sameYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
        formatter.dateFormat = sameYear ? "MM-dd HH:mm" : "yy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
