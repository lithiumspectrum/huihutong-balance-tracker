import AppKit

// ---------------------------------------------------------------------------
// 曲线视图：纯 Core Graphics 绘制，不依赖 SwiftUI / Charts。
// isFlipped = true，坐标原点在左上，排版按"从上往下"思考更直观。
//
// 两种显示模式：
//   dailyMode = true   每天一个点（结算后的余额）+ 充值点，直接连成折线；
//   dailyMode = false  时间序列（密集采样时用），带面积、空档虚线与失败标记。
// 两条代码路径共用同一套坐标/网格/阈值线，只有"怎么连线"不同。
// ---------------------------------------------------------------------------

enum Theme {
    static let bg = NSColor(srgbRed: 0.055, green: 0.067, blue: 0.086, alpha: 1)      // #0e1116
    static let panel = NSColor(srgbRed: 0.086, green: 0.106, blue: 0.133, alpha: 1)   // #161b22
    static let card = NSColor(srgbRed: 0.106, green: 0.133, blue: 0.161, alpha: 1)
    static let line = NSColor(srgbRed: 0.141, green: 0.173, blue: 0.216, alpha: 1)
    static let text = NSColor(srgbRed: 0.902, green: 0.929, blue: 0.953, alpha: 1)
    static let dim = NSColor(srgbRed: 0.545, green: 0.580, blue: 0.620, alpha: 1)
    static let accent = NSColor(srgbRed: 0.176, green: 0.831, blue: 0.749, alpha: 1)   // #2dd4bf
    static let warn = NSColor(srgbRed: 0.961, green: 0.651, blue: 0.137, alpha: 1)    // #f5a623
    static let bad = NSColor(srgbRed: 0.937, green: 0.325, blue: 0.314, alpha: 1)     // #ef5350
}

final class ChartView: NSView {
    var samples: [BalanceSample] = [] {
        didSet { needsDisplay = true }
    }
    var dailyPoints: [DailyPoint] = [] {
        didSet { needsDisplay = true }
    }
    var dailyMode = false {
        didSet { needsDisplay = true }
    }
    var threshold: Double = 20 {
        didSet { needsDisplay = true }
    }
    var intervalMinutes: Int = 60
    /// 计费窗口起点（"08:00"）：早于它的样本算前一天
    var dayBoundary: String = "08:00" {
        didSet { needsDisplay = true }
    }

    /// 边界偏移秒数
    private var boundaryOffset: TimeInterval {
        let parts = dayBoundary.replacingOccurrences(of: "：", with: ":")
            .split(separator: ":").compactMap { Int($0) }
        let hour = parts.count > 0 ? parts[0] : 8
        let minute = parts.count > 1 ? parts[1] : 0
        return TimeInterval(hour * 3600 + minute * 60)
    }

    /// 余额所属日：把边界之前的时刻往前推一天
    private func balanceDay(of timestamp: TimeInterval) -> Date {
        let date = Date(timeIntervalSince1970: timestamp).addingTimeInterval(-boundaryOffset)
        return Calendar.current.startOfDay(for: date)
    }

    /// 横轴"一天一格"用的日序号：先按计费边界把时刻归到"余额所属日"，再换算成第几天
    private func dayIndex(_ timestamp: TimeInterval) -> Int {
        let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: timestamp - boundaryOffset))
        return Calendar.current.dateComponents([.day], from: Self.dayAnchor, to: day).day ?? 0
    }

    /// 日序号 → 日期（只用来生成 "11-29" 这种刻度文字）
    private static func date(forDayIndex index: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: index, to: dayAnchor) ?? dayAnchor
    }

    private static let dayAnchor = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 0))

    override var isFlipped: Bool { true }

    /// 统一后的绘制点：时间戳 + 余额 + 是否充值点
    private struct Pt {
        let t: TimeInterval
        let v: Double
        let recharge: Bool
        let day: Int
        /// 充值点专用：充值前的余额
        let from: Double?
    }

    /// 上一次绘制算出的坐标映射，供鼠标悬停命中最近点用
    private struct Layout {
        let plot: NSRect
        let t0: TimeInterval
        let t1: TimeInterval
        let yMin: Double
        let yMax: Double
        let pts: [Pt]
        /// 每个点算好的横坐标，悬停命中直接用它（每日模式是等宽格子，不能用时间换算）
        let pointXs: [CGFloat]
    }

    private var layout: Layout?
    private var hoveredIndex: Int?

    override func draw(_ dirtyRect: NSRect) {
        Theme.panel.setFill()
        bounds.fill()

        let pts: [Pt] = dailyMode
            ? dailyPoints.map {
                Pt(t: $0.date.timeIntervalSince1970, v: $0.value, recharge: $0.isRecharge,
                   day: dayIndex($0.date.timeIntervalSince1970), from: $0.from)
            }
            : samples.map {
                Pt(t: $0.date.timeIntervalSince1970, v: $0.value, recharge: false, day: 0, from: nil)
            }

        guard pts.count >= 2 else {
            let text = pts.isEmpty ? "暂无采样数据" : "数据点不足，等待累计"
            drawCentered(text, in: bounds)
            return
        }

        let insetLeft: CGFloat = 46, insetRight: CGFloat = 12, insetTop: CGFloat = 12, insetBottom: CGFloat = 24
        let plot = NSRect(x: insetLeft,
                          y: insetTop,
                          width: max(1, bounds.width - insetLeft - insetRight),
                          height: max(1, bounds.height - insetTop - insetBottom))

        let t0 = pts.first!.t
        let tLast = pts.last!.t
        let t1 = tLast + max(dailyMode ? 3600 : 600, (tLast - t0) * 0.06)
        let values = pts.map(\.v) + [threshold]
        let lo = values.min() ?? 0
        let hi = values.max() ?? 1
        let pad = max(0.5, (hi - lo) * 0.12)
        let yMin = lo - pad, yMax = hi + pad

        // 每日模式：一天一格、宽度相等；充值点在同一格里右移 0.22 格，避免和结算点重叠
        let days = dailyMode ? pts.map(\.day) : [0]
        let d0 = days.min() ?? 0, d1 = days.max() ?? 0
        let slotW = plot.width / CGFloat(max(1, d1 - d0 + 1))

        func x(_ p: Pt) -> CGFloat {
            if dailyMode {
                let frac = CGFloat(p.day - d0) + 0.5 + (p.recharge ? 0.22 : 0)
                return plot.minX + frac * slotW
            }
            return plot.minX + CGFloat((p.t - t0) / (t1 - t0)) * plot.width
        }
        func y(_ v: Double) -> CGFloat {
            plot.maxY - CGFloat((v - yMin) / (yMax - yMin)) * plot.height
        }

        // ---- 网格与刻度 ----
        // 取"好看"的步长（1/2/5×10^n），避免出现 ¥4、¥45 这类不整齐的刻度
        let rawStep = (yMax - yMin) / 6.0
        let magnitude = pow(10, floor(log10(max(rawStep, 0.01))))
        let ratio = rawStep / magnitude
        let niceFactor: Double = ratio <= 1 ? 1 : (ratio <= 2 ? 2 : (ratio <= 5 ? 5 : 10))
        let step = niceFactor * magnitude
        let decimals: Int = step < 1 ? 2 : (step < 10 ? 1 : 0)
        let tickAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9),
            .foregroundColor: Theme.dim
        ]
        var tickValue = ceil(yMin / step) * step
        while tickValue <= yMax {
            let value = tickValue
            let yPos = y(value)
            let grid = NSBezierPath()
            grid.move(to: NSPoint(x: plot.minX, y: yPos))
            grid.line(to: NSPoint(x: plot.maxX, y: yPos))
            NSColor.white.withAlphaComponent(0.05).setStroke()
            grid.lineWidth = 1
            grid.stroke()

            // 浮点计算可能得到 -0.0，格式化成 "¥-0" 很刺眼，这里把"半个步长以内"的零归正
            let shown = abs(value) < step * 0.5 ? 0.0 : value
            let label = "¥" + String(format: "%.\(decimals)f", shown)
            let size = (label as NSString).size(withAttributes: tickAttrs)
            (label as NSString).draw(at: NSPoint(x: plot.minX - size.width - 6, y: yPos - size.height / 2),
                                     withAttributes: tickAttrs)
            tickValue += step
        }

        // ---- 横轴 ----
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "zh_CN")
        dateFormatter.dateFormat = dailyMode ? "MM-dd" : "MM-dd HH:mm"
        if dailyMode {
            // 一格一天，刻度按格抽；首尾两天一定有标签，且标签落在格子中央
            let count = d1 - d0 + 1
            let want = min(count, max(2, min(4, count)))
            for index in 0..<want {
                let slot = d0 + Int((Double(index) * Double(count - 1) / Double(max(1, want - 1))).rounded())
                let label = dateFormatter.string(from: Self.date(forDayIndex: slot))
                let size = (label as NSString).size(withAttributes: tickAttrs)
                let center = plot.minX + (CGFloat(slot - d0) + 0.5) * slotW
                let xPos = min(max(plot.minX, center - size.width / 2), plot.maxX - size.width)
                (label as NSString).draw(at: NSPoint(x: xPos, y: plot.maxY + 6), withAttributes: tickAttrs)
            }
        } else {
            for index in 0...3 {
                let t = t0 + (t1 - t0) * Double(index) / 3.0
                let label = dateFormatter.string(from: Date(timeIntervalSince1970: t))
                let size = (label as NSString).size(withAttributes: tickAttrs)
                var xPos = plot.minX + CGFloat((t - t0) / (t1 - t0)) * plot.width - size.width / 2
                xPos = min(max(plot.minX, xPos), plot.maxX - size.width)
                (label as NSString).draw(at: NSPoint(x: xPos, y: plot.maxY + 6), withAttributes: tickAttrs)
            }
        }

        // ---- 阈值线（两种模式共用） ----
        let thresholdY = y(threshold)
        let dash = NSBezierPath()
        dash.move(to: NSPoint(x: plot.minX, y: thresholdY))
        dash.line(to: NSPoint(x: plot.maxX, y: thresholdY))
        Theme.warn.withAlphaComponent(0.7).setStroke()
        dash.lineWidth = 1
        dash.setLineDash([4, 3], count: 2, phase: 0)
        dash.stroke()

        let thresholdLabel = "阈值 ¥" + String(format: "%.0f", threshold)
        let thSize = (thresholdLabel as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 9),
            .foregroundColor: Theme.warn
        ])
        (thresholdLabel as NSString).draw(
            at: NSPoint(x: plot.maxX - thSize.width, y: thresholdY - thSize.height - 2),
            withAttributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: Theme.warn]
        )

        if dailyMode {
            drawDaily(pts, x: x, y: y, plot: plot)
        } else {
            drawDense(pts, x: x, y: y, plot: plot)
        }

        // 记住这次绘制的坐标映射，鼠标移动时按它找最近点
        layout = Layout(plot: plot, t0: t0, t1: t1, yMin: yMin, yMax: yMax, pts: pts,
                        pointXs: pts.map { x($0) })

        // 离屏自查用：BALANCEBAR_HOVER_INDEX=n 强制把第 n 个点当作悬停目标
        if hoveredIndex == nil, let forced = ProcessInfo.processInfo.environment["BALANCEBAR_HOVER_INDEX"],
           let index = Int(forced), pts.indices.contains(index) {
            hoveredIndex = index
        }
        if let index = hoveredIndex, !pts.indices.contains(index) { hoveredIndex = pts.count - 1 }
        drawHover()
    }

    // MARK: - 悬停提示（与网页版一致：竖向参考线 + 金额 + 时间）

    private func drawHover() {
        guard let layout, let index = hoveredIndex, layout.pts.indices.contains(index) else { return }
        let point = layout.pts[index]
        let plot = layout.plot
        let xPos = layout.pointXs[index]
        let yPos = plot.maxY - CGFloat((point.v - layout.yMin) / (layout.yMax - layout.yMin)) * plot.height

        // 竖向参考线
        let guide = NSBezierPath()
        guide.move(to: NSPoint(x: xPos, y: plot.minY))
        guide.line(to: NSPoint(x: xPos, y: plot.maxY))
        guide.setLineDash([3, 3], count: 2, phase: 0)
        NSColor.white.withAlphaComponent(0.32).setStroke()
        guide.lineWidth = 1
        guide.stroke()

        // 命中点放大
        let dot = NSBezierPath(ovalIn: NSRect(x: xPos - 3.6, y: yPos - 3.6, width: 7.2, height: 7.2))
        (point.v < threshold ? Theme.bad : Theme.accent).setFill()
        dot.fill()

        // 文案
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = dailyMode ? "MM-dd" : "MM-dd HH:mm"
        let money = "¥" + String(format: "%.2f", point.v)
        let stampDate = dailyMode ? balanceDay(of: point.t) : Date(timeIntervalSince1970: point.t)
        var stamp = formatter.string(from: stampDate)
        // 采样时刻单独一行：让"这是哪天的余额"和"什么时候采的"分得清
        let clockFormatter = DateFormatter()
        clockFormatter.locale = Locale(identifier: "zh_CN")
        clockFormatter.dateFormat = "HH:mm"
        let moneyAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: Theme.text
        ]
        let dimAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5),
            .foregroundColor: Theme.dim
        ]
        let rechargeAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5),
            .foregroundColor: Theme.warn
        ]
        let moneySize = (money as NSString).size(withAttributes: moneyAttrs)
        let stampSize = (stamp as NSString).size(withAttributes: dimAttrs)
        // 天级模式：充值的日子有两个点，标签改说"充值前 / 充值后 / 结算后"，不再另加 tag
        var dailyRole = ""
        if dailyMode {
            if point.recharge {
                dailyRole = "充值后"
            } else if layout.pts.contains(where: { $0.recharge && $0.day == point.day }) {
                dailyRole = "充值前"
            } else {
                dailyRole = "结算后"
            }
            stamp += " " + dailyRole
        }
        let tag = (point.recharge && !dailyMode) ? "充值后" : ""
        let tagSize = (tag as NSString).size(withAttributes: rechargeAttr)
        // 天级模式再补一行"采样 HH:mm"：这一天的值是什么时候读到的。
        // 早采晚采都不影响口径（08:00 前后采到的都是同一天的结算值），所以不做额外提示。
        var notes: [String] = []
        if dailyMode {
            notes.append("采样 " + clockFormatter.string(from: Date(timeIntervalSince1970: point.t)))
            if point.recharge, let from = point.from {
                notes.append("充前 ¥" + String(format: "%.2f", from)
                             + " → +" + String(format: "%.2f", point.v - from))
            }
        }
        let noteAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9),
            .foregroundColor: Theme.dim
        ]
        let noteWidths = notes.map { ($0 as NSString).size(withAttributes: noteAttrs).width }
        let boxW = max(moneySize.width,
                       max(stampSize.width + (tag.isEmpty ? 0 : tagSize.width + 8),
                           noteWidths.max() ?? 0)) + 20
        let boxH: CGFloat = 42 + CGFloat(notes.count) * 12
        var boxX = xPos + 12
        if boxX + boxW > bounds.maxX - 6 { boxX = xPos - boxW - 12 }
        boxX = max(bounds.minX + 6, boxX)
        var boxY = yPos - boxH - 8
        if boxY < bounds.minY + 4 { boxY = yPos + 12 }

        let box = NSBezierPath(roundedRect: NSRect(x: boxX, y: boxY, width: boxW, height: boxH),
                               xRadius: 8, yRadius: 8)
        Theme.bg.withAlphaComponent(0.96).setFill()
        box.fill()
        Theme.line.setStroke()
        box.lineWidth = 1
        box.stroke()

        (money as NSString).draw(at: NSPoint(x: boxX + 10, y: boxY + 8), withAttributes: moneyAttrs)
        (stamp as NSString).draw(at: NSPoint(x: boxX + 10, y: boxY + 25), withAttributes: dimAttrs)
        if !tag.isEmpty {
            (tag as NSString).draw(at: NSPoint(x: boxX + 10 + stampSize.width + 8, y: boxY + 25),
                                   withAttributes: rechargeAttr)
        }
        for (index, note) in notes.enumerated() {
            (note as NSString).draw(at: NSPoint(x: boxX + 10, y: boxY + 38 + CGFloat(index) * 12),
                                    withAttributes: noteAttrs)
        }
    }

    // MARK: - 鼠标悬停

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseMoved, .mouseEnteredAndExited,
                                                 .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        hover(at: convert(event.locationInWindow, from: nil))
    }

    /// 命中逻辑单独抽出来，便于离屏自检（`--hover-test`）不依赖真实鼠标
    func hover(at location: NSPoint) {
        guard let layout, !layout.pts.isEmpty else { return }
        let plot = layout.plot
        guard location.x >= plot.minX - 10, location.x <= plot.maxX + 10,
              location.y >= plot.minY - 10, location.y <= plot.maxY + 10 else {
            clearHover()
            return
        }
        var best = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, _) in layout.pts.enumerated() where layout.pointXs.indices.contains(index) {
            let distance = abs(layout.pointXs[index] - location.x)
            if distance < bestDistance { bestDistance = distance; best = index }
        }
        if hoveredIndex != best {
            hoveredIndex = best
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        clearHover()
    }

    /// 自查用：当前命中的点序号（没有命中时为 nil）
    func debugHoveredIndex() -> Int? { hoveredIndex }

    private func clearHover() {
        guard hoveredIndex != nil else { return }
        hoveredIndex = nil
        needsDisplay = true
    }

    // MARK: - 每日曲线：一天一个点，只连线，不铺面积

    /// 每日曲线：横轴一天一格、等宽；一天一个点，直接连成一条折线。
    /// 充值当天是两个点：先在同一高度横移到充值那一列，再竖直跳上去，
    /// 这样"充了多少"一眼可见；充值后的值再连到下一天。
    private func drawDaily(_ pts: [Pt], x: (Pt) -> CGFloat, y: (Double) -> CGFloat, plot: NSRect) {
        var path: [NSPoint] = []
        for (index, point) in pts.enumerated() {
            if index > 0, point.recharge, pts[index - 1].day == point.day {
                path.append(NSPoint(x: x(point), y: y(pts[index - 1].v)))
            }
            path.append(NSPoint(x: x(point), y: y(point.v)))
        }

        if path.count >= 2 {
            let stroke = NSBezierPath()
            stroke.move(to: path[0])
            for point in path.dropFirst() { stroke.line(to: point) }
            Theme.accent.setStroke()
            stroke.lineWidth = 1.6
            stroke.stroke()
        }

        let lastDay = pts.last { !$0.recharge }
        for point in pts {
            let center = NSPoint(x: x(point), y: y(point.v))
            if point.recharge {
                let dot = NSBezierPath(ovalIn: NSRect(x: center.x - 4.0, y: center.y - 4.0,
                                                      width: 8.0, height: 8.0))
                Theme.warn.setFill()
                dot.fill()
                Theme.bg.withAlphaComponent(0.85).setStroke()
                dot.lineWidth = 1.2
                dot.stroke()
            } else {
                let radius: CGFloat = (lastDay.map { $0.t == point.t } ?? false) ? 3.2 : 2.4
                let dot = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                                      width: radius * 2, height: radius * 2))
                (point.v < threshold ? Theme.bad : Theme.accent).withAlphaComponent(0.9).setFill()
                dot.fill()
            }
        }
    }

    // MARK: - 时间序列：面积 + 空档虚线（密集采样时用）

    private func drawDense(_ pts: [Pt], x: (Pt) -> CGFloat, y: (Double) -> CGFloat, plot: NSRect) {
        let gapLimit = TimeInterval(max(95 * 60, intervalMinutes * 60 * 5 / 2))
        var segments: [[Pt]] = []
        var current: [Pt] = [pts[0]]
        for index in 1..<pts.count {
            if pts[index].t - pts[index - 1].t > gapLimit {
                segments.append(current)
                current = [pts[index]]
            } else {
                current.append(pts[index])
            }
        }
        segments.append(current)

        for segment in segments where segment.count > 1 {
            let area = NSBezierPath()
            area.move(to: NSPoint(x: x(segment[0]), y: y(segment[0].v)))
            for point in segment.dropFirst() {
                area.line(to: NSPoint(x: x(point), y: y(point.v)))
            }
            area.line(to: NSPoint(x: x(segment.last!), y: plot.maxY))
            area.line(to: NSPoint(x: x(segment[0]), y: plot.maxY))
            area.close()
            Theme.accent.withAlphaComponent(0.10).setFill()
            area.fill()

            let stroke = NSBezierPath()
            stroke.move(to: NSPoint(x: x(segment[0]), y: y(segment[0].v)))
            for point in segment.dropFirst() {
                stroke.line(to: NSPoint(x: x(point), y: y(point.v)))
            }
            Theme.accent.setStroke()
            stroke.lineWidth = 1.6
            stroke.stroke()
        }

        // 空档接力：失败/关机造成的空档不画断点，用虚线把前后余额直接连起来
        let bridge = NSBezierPath()
        var hasBridge = false
        for index in 1..<segments.count {
            guard let from = segments[index - 1].last, let to = segments[index].first else { continue }
            let x0 = x(from), x1 = x(to)
            if x1 > x0 {
                NSColor(srgbRed: 0.46, green: 0.60, blue: 0.76, alpha: 0.06).setFill()
                NSRect(x: x0, y: plot.minY, width: x1 - x0, height: plot.height).fill()
            }
            bridge.move(to: NSPoint(x: x0, y: y(from.v)))
            bridge.line(to: NSPoint(x: x1, y: y(to.v)))
            hasBridge = true
        }
        if hasBridge {
            let pattern: [CGFloat] = [5, 4]
            bridge.setLineDash(pattern, count: pattern.count, phase: 0)
            NSColor(srgbRed: 0.46, green: 0.60, blue: 0.76, alpha: 0.85).setStroke()
            bridge.lineWidth = 1.2
            bridge.stroke()
        }

        // 最新点
        if let last = pts.last {
            let center = NSPoint(x: x(last), y: y(last.v))
            let dot = NSBezierPath(ovalIn: NSRect(x: center.x - 3.4, y: center.y - 3.4,
                                                  width: 6.8, height: 6.8))
            (last.v < threshold ? Theme.bad : Theme.accent).setFill()
            dot.fill()
        }
    }

    private func drawCentered(_ text: String, in rect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: Theme.dim
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                                withAttributes: attrs)
    }
}
