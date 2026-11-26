import AppKit

// 菜单栏常驻 App 入口（LSUIElement=true → 无 Dock 图标，仅状态栏）
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

// 离屏渲染模式：--render <输出.png>，把弹出面板画成图片用于自查视觉（不截屏、不弹窗）
if let flag = CommandLine.arguments.firstIndex(of: "--render"),
   CommandLine.arguments.count > flag + 1 {
    let output = CommandLine.arguments[flag + 1]
    let store = BalanceStore()
    store.reloadSynchronously()
    let controller = BalanceViewController(store: store)
    controller.loadView()
    guard let view = controller.view as NSView? else { exit(1) }
    view.frame = NSRect(x: 0, y: 0, width: 400, height: 622)
    view.layoutSubtreeIfNeeded()
    if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        view.cacheDisplay(in: view.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: output))
            print("已渲染：\(output)")
        }
    }
    exit(0)
}

// 悬停自检：--hover-test，构造视图后对每个点模拟一次光标靠近，验证命中的序号
if CommandLine.arguments.contains("--hover-test") {
    let store = BalanceStore()
    store.reloadSynchronously()
    let controller = BalanceViewController(store: store)
    controller.loadView()
    guard let view = controller.view as NSView? else { exit(1) }
    view.frame = NSRect(x: 0, y: 0, width: 400, height: 622)
    view.layoutSubtreeIfNeeded()

    var charts: [ChartView] = []
    func walk(_ v: NSView) {
        if let chart = v as? ChartView { charts.append(chart) }
        v.subviews.forEach(walk)
    }
    walk(view)
    guard let chart = charts.first else {
        print("找不到 CurveView")
        exit(1)
    }

    // 必须先画一次：坐标映射（layout）是在 draw() 里生成的
    if let rep = chart.bitmapImageRepForCachingDisplay(in: chart.bounds) {
        chart.cacheDisplay(in: chart.bounds, to: rep)
    }

    let bounds = chart.bounds
    var failures = 0
    for target in 0..<6 {
        // 沿横向均分取点，模拟光标扫过曲线
        let x = bounds.minX + 60 + (bounds.width - 80) * CGFloat(target) / 6
        chart.hover(at: NSPoint(x: x, y: bounds.midY))
        let hit = chart.debugHoveredIndex()
        print("x=\(Int(x)) → 命中点 \(hit.map(String.init) ?? "无")")
        if hit == nil { failures += 1 }
    }
    chart.hover(at: NSPoint(x: bounds.maxX + 500, y: bounds.midY))   // 移出绘图区应清空
    print("移出绘图区 → \(chart.debugHoveredIndex().map(String.init) ?? "无")")
    exit(failures == 0 ? 0 : 2)
}

// 目录初始化自检：--scaffold-test <目录>，验证 App 内置资源能铺成可运行目录
if let flag = CommandLine.arguments.firstIndex(of: "--scaffold-test"),
   CommandLine.arguments.count > flag + 1 {
    let dir = CommandLine.arguments[flag + 1]
    let ok = SetupFlow.scaffold(at: dir)
    print("SCAFFOLD \(ok ? "OK" : "FAIL") \(dir)")
    exit(ok ? 0 : 1)
}

let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
