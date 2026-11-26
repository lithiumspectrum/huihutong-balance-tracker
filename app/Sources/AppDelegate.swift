import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let store = BalanceStore()
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var controller: BalanceViewController!
    private var refreshTimer: Timer?
    private var lastPopoverCloseAt = Date.distantPast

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
        popover.delegate = self
        popover.animates = false
        popover.contentSize = NSSize(width: 400, height: 622)

        store.onUpdate = { [weak self] in
            guard let self else { return }
            self.statusItem.button?.title = self.store.menuBarTitle
            self.controller.refresh()
        }

        store.reload()

        // 首次启动（或数据目录被清掉）：先让用户选目录、填账号，否则面板是空的
        if !Paths.configured {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self else { return }
                if SetupFlow.ensureConfigured(store: self.store) {
                    self.statusItem.button?.title = self.store.menuBarTitle
                    self.controller.refresh()
                }
            }
        }

        // 数据每小时才更新一次，60 秒读一次本地库足够了（成本是一次小查询）
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.store.reload()
        }
        RunLoop.main.add(refreshTimer!, forMode: .common)

        if ProcessInfo.processInfo.environment["BALANCEBAR_TOGGLE_TEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                self.togglePopover()                       // 第 1 次：应展开
                let shownAfterFirst = self.popover.isShown
                self.popover.performClose(nil)             // 模拟系统抢先把 popover 收起
                self.togglePopover()                       // 第 2 次：同一瞬间的 action，应被挡住
                print("TOGGLE_TEST first_shown=\(shownAfterFirst) second_shown=\(self.popover.isShown)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    self.popover.performClose(nil)
                    print("TOGGLE_TEST done")
                    NSApp.terminate(nil)
                }
            }
        }

        // 自查用：环境变量 BALANCEBAR_AUTO_OPEN=1 时启动就展开面板，便于截取真实窗口
        if ProcessInfo.processInfo.environment["BALANCEBAR_AUTO_OPEN"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.togglePopover()
            }
        }
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }

        // .transient 行为下，鼠标点状态栏图标时系统会先判定"点到外面"自动收起 popover，
        // 之后按钮的 action 才执行；此时 isShown 已变 false，若无条件 show 就变成"永远关不掉"。
        // 用刚关闭的时间戳挡掉这一下，让偶数次点击真正生效（奇数显示、偶数隐藏）。
        if Date().timeIntervalSince(lastPopoverCloseAt) < 0.35 {
            return
        }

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

    func popoverDidClose(_ notification: Notification) {
        lastPopoverCloseAt = Date()
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
    }
}
