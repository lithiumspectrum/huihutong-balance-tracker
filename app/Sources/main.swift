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

let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
