import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = BalanceStore()
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var controller: BalanceViewController!
    private var refreshTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = store.menuBarTitle
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.target = self
            button.action = #selector(togglePopover)
            button.toolTip = "宿舍水电余额"
        }

        controller = BalanceViewController(store: store)
        controller.loadViewIfNeeded()          // 先建好视图，避免回调早于视图加载导致空数组取下标
        popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = false
        popover.contentSize = NSSize(width: 400, height: 622)

        store.onUpdate = { [weak self] in
            guard let self else { return }
            self.statusItem.button?.title = self.store.menuBarTitle
            self.controller.refresh()
        }

        store.reload()

        // 数据每小时才更新一次，60 秒读一次本地库足够了（成本是一次小查询）
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.store.reload()
        }
        RunLoop.main.add(refreshTimer!, forMode: .common)

        // 自查用：环境变量 BALANCEBAR_AUTO_OPEN=1 时启动就展开面板，便于截取真实窗口
        if ProcessInfo.processInfo.environment["BALANCEBAR_AUTO_OPEN"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.togglePopover()
            }
        }
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        store.reload()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.appearance = NSAppearance(named: .darkAqua)
        popover.contentViewController?.view.window?.makeKey()
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
    }
}
