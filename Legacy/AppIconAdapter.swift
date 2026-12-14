import AppKit

/// 系统级图标适配：系统切到深色就用深色图标，切回浅色就用浅色图标。
///
/// 三条路径：
/// 1. `NSApp.applicationIconImage` —— 应用自己的图标句柄立即换（仅主进程有 NSApp）。
/// 2. `NSWorkspace.setIcon(_:forFile:)` —— 把当前外观对应的图标写进 .app 自身，
///    Finder / 系统「启动台」/ Spotlight / Dock 这些读 bundle 图标的地方跟着变。
/// 3. 常驻守护 `--icon-watch`（由 LaunchAgent 拉起）—— 主程序没开也能跟着系统换，
///    否则「启动台」不开时图标会停在最后一次写入的那一版。
final class AppIconAdapter {
    static let shared = AppIconAdapter()

    private var themeObserver: NSObjectProtocol?
    private var appearanceObservation: NSKeyValueObservation?
    private var pending: DispatchWorkItem?
    private var applied: String?
    private var polling: Timer?

    private init() {}

    /// 主程序启动时调用
    func start() {
        apply(force: true)
        observe()
        // 兜底：应用自己切了强制外观（设置里的「主题」）也重算一次
        appearanceObservation = NSApp?.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            self?.schedule()
        }
    }

    /// 守护进程模式：没有 NSApp、没有窗口，只负责让 bundle 图标跟着系统走
    func startWatcher() {
        apply(force: true)
        observe()
        // 通知偶尔会漏，补一个低频轮询兜底（只在值真的变了时才写盘）
        let timer = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            self?.apply(force: false)
        }
        RunLoop.main.add(timer, forMode: .common)
        polling = timer
    }

    private func observe() {
        themeObserver = DistributedNotificationCenter.default.addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.schedule()
        }
    }

    /// 系统外观切换时系统会连着抛好几次信号，合并成一次
    private func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.apply(force: false) }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// 只看系统外观，不看应用自己的强制外观：
    /// 设置里选了「浅色 / 深色」时 NSApp.effectiveAppearance 会被钉住，
    /// 用它判断会导致系统切换后图标不动。
    private var systemIsDark: Bool {
        if let style = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") {
            return style.lowercased() == "dark"
        }
        if let best = NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) {
            return best == .darkAqua
        }
        return false
    }

    func apply(force: Bool) {
        let dark = systemIsDark
        let name = dark ? "AppIcon-Dark" : "AppIcon"
        guard let url = Bundle.main.url(forResource: name, withExtension: "icns"),
              let image = NSImage(contentsOf: url) else {
            dbg("icon: 缺资源 \(name).icns")
            return
        }

        // 应用自身的图标句柄，立即生效（守护进程里没有 NSApp，跳过）
        NSApp?.applicationIconImage = image

        // bundle 图标：只在换了外观（或强制）时才写盘，避免每次都动 app 包
        let stamp = dark ? "dark" : "light"
        guard force || applied != stamp else { return }

        let path = Bundle.main.bundlePath
        guard FileManager.default.isWritableFile(atPath: path) else {
            dbg("icon: bundle 不可写，跳过写盘")
            return
        }
        if NSWorkspace.shared.setIcon(image, forFile: path, options: []) {
            applied = stamp
            // 让 Finder / Spotlight 的图标缓存尽快过期，不然窗口里还是旧图标
            NSWorkspace.shared.noteFileSystemChanged(path)
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()],
                ofItemAtPath: path
            )
            dbg("icon: 已切到 \(stamp)")
            // Dock 的图标是进程内缓存的，自定义图标改了它不会自己刷新，得让它重读一次
            DockRefresher.refreshIfNeeded()
        } else {
            dbg("icon: 写 bundle 图标失败")
        }
    }
}

// MARK: - Dock 图标刷新

/// Dock 把每个 tile 的图标缓存在自己的进程里，自定义图标（`Icon\r`）换了它不会自动重读，
/// 只能让 Dock 重开一次——`kickstart -k` 比 `killall` 干净，重启后 Dock 从磁盘重新取图标。
enum DockRefresher {
    private static let bundleID = "com.iwinkers.launchpad"
    private static var lastRefresh = Date.distantPast

    static func refreshIfNeeded() {
        // 同一秒内连着来好几次信号（系统切换会连抛），只做一次
        guard Date().timeIntervalSince(lastRefresh) > 1.5 else { return }
        guard isInDock() else { return }
        lastRefresh = Date()

        let uid = String(getuid())
        if shell("/bin/launchctl", ["kickstart", "-k", "gui/\(uid)/com.apple.dock"]) != 0 {
            _ = shell("/usr/bin/killall", ["Dock"])
        }
        dbg("icon: 已让 Dock 重读图标")
    }

    /// 只有「启动台」真的被放进 Dock 才值得重启 Dock
    private static func isInDock() -> Bool {
        let apps = UserDefaults(suiteName: "com.apple.dock")?
            .array(forKey: "persistent-apps") as? [[String: Any]] ?? []
        return apps.contains { item in
            let tile = item["tile-data"] as? [String: Any]
            return (tile?["bundle-identifier"] as? String) == bundleID
        }
    }

    @discardableResult
    private static func shell(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            return -1
        }
    }
}

// MARK: - 常驻图标守护

/// 用 LaunchAgent 拉起 `启动台 --icon-watch`，让图标跟随不依赖主程序是否在跑。
enum IconWatchDaemon {
    static let label = "com.iwinkers.launchpad.iconwatch"

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static func ensureInstalled() {
        let binary = Bundle.main.bundlePath + "/Contents/MacOS/Launchpad"
        let desired: [String: Any] = [
            "Label": label,
            "ProgramArguments": [binary, "--icon-watch"],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 10,
            "ProcessType": "Background",
            "LowPriorityIO": true
        ]

        let current = (try? Data(contentsOf: plistURL))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil) }
            as? [String: Any]

        if let current, NSDictionary(dictionary: current).isEqual(to: desired), isLoaded() {
            return
        }

        try? FileManager.default.createDirectory(
            at: plistURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: desired, format: .xml, options: 0
        ) else { return }
        try? data.write(to: plistURL)

        let uid = String(getuid())
        _ = shell("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
        if shell("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistURL.path]) != 0 {
            _ = shell("/bin/launchctl", ["load", "-w", plistURL.path])
        }
        dbg("icon: 守护已安装 \(binary)")
    }

    private static func isLoaded() -> Bool {
        let uid = String(getuid())
        return shell("/bin/launchctl", ["print", "gui/\(uid)/\(label)"]) == 0
    }

    @discardableResult
    private static func shell(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            return -1
        }
    }
}