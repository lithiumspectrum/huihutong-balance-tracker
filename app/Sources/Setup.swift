import AppKit

// ---------------------------------------------------------------------------
// 首次配置与目录管理
//
// 设计目标：App 里不写任何个人身份或本机路径。
//   · 数据目录（tracker.py / config.json / data/ 所在处）由用户选择，记在 UserDefaults
//   · openId / unionId 由用户在设置面板里填，写进 secrets.json（600 权限，已 gitignore）
//   · 选中空目录时，从 App 内置资源铺一份最小可运行骨架，因此装完 App 即可用
// ------------------------------------------------------------------------------------------------------------------------------------------
enum SetupFlow {

    // MARK: - 入口

    /// 首次启动：没配置就引导，缺账号就补账号。返回是否已就绪。
    @discardableResult
    static func ensureConfigured(store: BalanceStore?) -> Bool {
        if !Paths.configured {
            guard let dir = pickDirectory(
                title: "选择数据目录",
                message: "BalanceBar 需要一个目录存放配置与采样数据（tracker.py 也放在这里）。\n选一个空目录即可，App 会自动铺好所需文件。") else {
                return false
            }
            UserDefaults.standard.set(dir, forKey: "projectDir")
        }

        if !FileManager.default.fileExists(atPath: Paths.tracker) {
            guard scaffold(at: Paths.projectDir) else { return false }
        }

        if secret("openid").isEmpty || secret("unionid").isEmpty {
            guard promptAccount() else { return false }
        }

        store?.reload()
        return true
    }

    /// 已配置后换目录（设置菜单用）。
    static func changeDirectory(store: BalanceStore) {
        guard let dir = pickDirectory(title: "更换数据目录",
                                      message: "选择一个已经配置好的目录，或选空目录重新初始化。") else { return }
        UserDefaults.standard.set(dir, forKey: "projectDir")

        if !FileManager.default.fileExists(atPath: Paths.tracker) {
            guard scaffold(at: dir) else { return }
        }
        if secret("openid").isEmpty || secret("unionid").isEmpty {
            _ = promptAccount()
        }
        store.reload()
        notify("数据目录已切换到\n\(dir)")
    }

    // MARK: - 目录选择

    static func pickDirectory(title: String, message: String) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = "使用此目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())

        NSApp.activate(ignoringOtherApps: true)   // 菜单栏 App 无 Dock 图标，不激活的话面板可能藏在别的窗口后面
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }

    // MARK: - 铺骨架

    /// 把 App 内置的 tracker.py / 模板 / 脚本复制到目标目录，并生成 config 与 secrets。
    static func scaffold(at dir: String) -> Bool {
        let fm = FileManager.default
        guard let resources = Bundle.main.resourceURL?.appendingPathComponent("project"),
              fm.fileExists(atPath: resources.path) else {
            alert("无法初始化", "这个 App 包里没有内置运行文件（可能是 build 产物被精简过）。\n请改用完整安装包，或在项目目录里直接运行 tracker.py。")
            return false
        }

        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: dir + "/data/csv", withIntermediateDirectories: true)
            try fm.createDirectory(atPath: dir + "/logs", withIntermediateDirectories: true)

            let items = ["tracker.py", "assets", "launchd", "scripts", "docs", "README.md",
                         "config.example.json", "secrets.example.json"]
            for item in items {
                let src = resources.appendingPathComponent(item)
                let dst = URL(fileURLWithPath: dir).appendingPathComponent(item)
                guard fm.fileExists(atPath: src.path) else { continue }
                if !fm.fileExists(atPath: dst.path) {
                    try fm.copyItem(at: src, to: dst)
                }
            }

            let config = dir + "/config.json"
            if !fm.fileExists(atPath: config) {
                try fm.copyItem(at: resources.appendingPathComponent("config.example.json"),
                                to: URL(fileURLWithPath: config))
            }
            let secrets = dir + "/secrets.json"
            if !fm.fileExists(atPath: secrets) {
                try fm.copyItem(at: resources.appendingPathComponent("secrets.example.json"),
                                to: URL(fileURLWithPath: secrets))
            }
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secrets)
            for script in ["scripts/install_launchd.sh", "scripts/uninstall_launchd.sh", "app/build.sh"] {
                try? fm.setAttributes([.posixPermissions: 0o755],
                                      ofItemAtPath: dir + "/" + script)
            }
            return true
        } catch {
            alert("初始化失败", error.localizedDescription)
            return false
        }
    }

    // MARK: - 账号配置

    /// 输入 openId / unionId / 片区 ID，调 tracker.py setup 自动换 token、查房间、验余额。
    static func promptAccount() -> Bool {
        let panel = NSAlert()
        panel.messageText = "配置账号"
        panel.informativeText = "填小程序登录返回的 openId / unionId（抓一次包即可，长期不变）。\n保存后会自动换取 token、查出房间号并验证余额。"
        panel.addButton(withTitle: "保存并验证")
        panel.addButton(withTitle: "稍后")

        let box = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 96))
        func field(_ y: CGFloat, _ placeholder: String, _ value: String) -> NSTextField {
            let f = NSTextField(frame: NSRect(x: 0, y: y, width: 360, height: 24))
            f.placeholderString = placeholder
            f.stringValue = value
            f.font = NSFont.systemFont(ofSize: 12)
            return f
        }
        let openidField = field(68, "openId", secret("openid"))
        let unionidField = field(38, "unionId", secret("unionid"))
        let areaField = field(6, "公寓片区 ID（默认 16）", secretNumber("area_id") ?? "16")
        box.addSubview(openidField)
        box.addSubview(unionidField)
        box.addSubview(areaField)
        panel.accessoryView = box

        guard panel.runModal() == .alertFirstButtonReturn else { return false }

        let openid = openidField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let unionid = unionidField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let area = areaField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !openid.isEmpty, !unionid.isEmpty else {
            alert("缺少参数", "openId 与 unionId 都必须填写。")
            return false
        }

        let result = runTracker(["setup", "--openid", openid, "--unionid", unionid,
                                 "--area", area.isEmpty ? "16" : area])
        if result.code != 0 {
            alert("配置未完成", result.output.isEmpty ? "tracker.py setup 失败（退出码 \(result.code)）" : result.output)
            return false
        }
        notify("配置成功\n" + result.output.split(separator: "\n").suffix(3).joined(separator: "\n"))
        return true
    }

    // MARK: - 定时任务

    static func installLaunchd() {
        let script = Paths.projectDir + "/scripts/install_launchd.sh"
        guard FileManager.default.isExecutableFile(atPath: script) else {
            alert("找不到安装脚本", "先配置数据目录（当前：\(Paths.projectDir.isEmpty ? "未设置" : Paths.projectDir)）。")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script]
        process.currentDirectoryURL = URL(fileURLWithPath: Paths.projectDir)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8) ?? ""
            notify(process.terminationStatus == 0 ? "采样任务已安装（每天 07:30 / 12:00 / 20:00 + 漏采补采）" : "安装失败\n" + text)
        } catch {
            alert("安装失败", error.localizedDescription)
        }
    }

    // MARK: - 小工具

    struct RunResult { let code: Int32; let output: String }

    static func runTracker(_ args: [String]) -> RunResult {
        guard FileManager.default.fileExists(atPath: Paths.tracker) else {
            return RunResult(code: -1, output: "找不到 tracker.py，请先设置数据目录。")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Paths.python)
        process.arguments = [Paths.tracker] + args
        process.currentDirectoryURL = URL(fileURLWithPath: Paths.projectDir)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return RunResult(code: process.terminationStatus,
                             output: String(data: data, encoding: .utf8) ?? "")
        } catch {
            return RunResult(code: -1, output: error.localizedDescription)
        }
    }

    static func secret(_ key: String) -> String {
        guard let data = FileManager.default.contents(atPath: Paths.projectDir + "/secrets.json"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = json[key] as? String else { return "" }
        return value
    }

    static func secretNumber(_ key: String) -> String? {
        guard let data = FileManager.default.contents(atPath: Paths.projectDir + "/config.json"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let room = json["room"] as? [String: Any],
              let value = room[key] as? Int else { return nil }
        return String(value)
    }

    static func alert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    static func notify(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "完成"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
