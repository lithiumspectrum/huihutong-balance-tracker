import AppKit

// ---------------------------------------------------------------------------
// 曲线视图：纯 Core Graphics 绘制，不依赖 SwiftUI / Charts。
// isFlipped = true，坐标原点在左上，排版按"从上往下"思考更直观。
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
    var threshold: Double = 20 {
        didSet { needsDisplay = true }
    }
    var intervalMinutes: Int = 60

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        Theme.panel.setFill()
        bounds.fill()

        guard samples.count >= 2 else {
            let text = samples.isEmpty ? "暂无采样数据" : "数据点不足，等待累计"
            drawCentered(text, in: bounds)
            return
        }

        let insetLeft: CGFloat = 46, insetRight: CGFloat = 12, insetTop: CGFloat = 12, insetBottom: CGFloat = 24
        let plot = NSRect(x: insetLeft,
                          y: insetTop,
                          width: max(1, bounds.width - insetLeft - insetRight),
                          height: max(1, bounds.height - insetTop - insetBottom))

        let t0 = samples.first!.date.timeIntervalSince1970
        let tLast = samples.last!.date.timeIntervalSince1970
        let t1 = tLast + max(600, (tLast - t0) * 0.06)
        let values = samples.map(\.value) + [threshold]
        let lo = values.min() ?? 0
        let hi = values.max() ?? 1
        let pad = max(0.5, (hi - lo) * 0.12)
        let yMin = lo - pad, yMax = hi + pad

        func x(_ t: TimeInterval) -> CGFloat {
            plot.minX + CGFloat((t - t0) / (t1 - t0)) * plot.width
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

        // ---- 横轴时间 ----
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "zh_CN")
        dateFormatter.dateFormat = "MM-dd HH:mm"
        for index in 0...3 {
            let t = t0 + (t1 - t0) * Double(index) / 3.0
            let label = dateFormatter.string(from: Date(timeIntervalSince1970: t))
            let size = (label as NSString).size(withAttributes: tickAttrs)
            var xPos = x(t) - size.width / 2
            xPos = min(max(plot.minX, xPos), plot.maxX - size.width)
            (label as NSString).draw(at: NSPoint(x: xPos, y: plot.maxY + 6), withAttributes: tickAttrs)
        }

        // ---- 面积填充 ----
        let gapLimit = TimeInterval(max(95 * 60, intervalMinutes * 60 * 5 / 2))
        var segments: [[BalanceSample]] = []
        var current: [BalanceSample] = [samples[0]]
        for index in 1..<samples.count {
            let gap = samples[index].date.timeIntervalSince1970 - samples[index - 1].date.timeIntervalSince1970
            if gap > gapLimit {
                segments.append(current)
                current = [samples[index]]
            } else {
                current.append(samples[index])
            }
        }
        segments.append(current)

        for segment in segments where segment.count > 1 {
            let area = NSBezierPath()
            area.move(to: NSPoint(x: x(segment[0].date.timeIntervalSince1970), y: y(segment[0].value)))
            for point in segment.dropFirst() {
                area.line(to: NSPoint(x: x(point.date.timeIntervalSince1970), y: y(point.value)))
            }
            area.line(to: NSPoint(x: x(segment.last!.date.timeIntervalSince1970), y: plot.maxY))
            area.line(to: NSPoint(x: x(segment[0].date.timeIntervalSince1970), y: plot.maxY))
            area.close()
            Theme.accent.withAlphaComponent(0.10).setFill()
            area.fill()

            let stroke = NSBezierPath()
            stroke.move(to: NSPoint(x: x(segment[0].date.timeIntervalSince1970), y: y(segment[0].value)))
            for point in segment.dropFirst() {
                stroke.line(to: NSPoint(x: x(point.date.timeIntervalSince1970), y: y(point.value)))
            }
            Theme.accent.setStroke()
            stroke.lineWidth = 1.6
            stroke.stroke()
        }

        // ---- 空档接力：采样失败/关机造成的空档不画断点，用虚线把前后余额直接连起来 ----
        let bridge = NSBezierPath()
        var hasBridge = false
        for index in 1..<segments.count {
            guard let from = segments[index - 1].last, let to = segments[index].first else { continue }
            // 空档区间铺一层极淡冷色底，让"这一段没有数据"一眼可见
            let x0 = x(from.date.timeIntervalSince1970), x1 = x(to.date.timeIntervalSince1970)
            if x1 > x0 {
                NSColor(srgbRed: 0.46, green: 0.60, blue: 0.76, alpha: 0.06).setFill()
                NSRect(x: x0, y: plot.minY, width: x1 - x0, height: plot.height).fill()
            }
            bridge.move(to: NSPoint(x: x0, y: y(from.value)))
            bridge.line(to: NSPoint(x: x1, y: y(to.value)))
            hasBridge = true
        }
        if hasBridge {
            let pattern: [CGFloat] = [5, 4]
            bridge.setLineDash(pattern, count: pattern.count, phase: 0)
            NSColor(srgbRed: 0.46, green: 0.60, blue: 0.76, alpha: 0.85).setStroke()
            bridge.lineWidth = 1.2
            bridge.stroke()
        }

        // ---- 阈值线 ----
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

        // ---- 最新点 ----
        if let last = samples.last {
            let center = NSPoint(x: x(last.date.timeIntervalSince1970), y: y(last.value))
            let dot = NSBezierPath(ovalIn: NSRect(x: center.x - 3.4, y: center.y - 3.4, width: 6.8, height: 6.8))
            (last.value < threshold ? Theme.bad : Theme.accent).setFill()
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
