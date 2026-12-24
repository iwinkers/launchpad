import AppKit
import Foundation

/// 卸载应用：本体 + 散落在家目录/系统库里的配套文件，一起交给废纸篓。
///
/// 三条底线：
/// 1. 只走 `NSWorkspace.recycle`（等同访达「移到废纸篓」），不做 `rm`——删错了还能捞回来；
///    权限不够时交给访达兜底（弹系统授权框），依旧只进废纸篓；
/// 2. 残留只认「精确等于 bundle id」「以 bundle id. 开头」「TeamID.bundle id 结尾」
///    以及「目录名精确等于应用名」，绝不用模糊包含，免得把同厂商的别家数据一锅端；
/// 3. 系统自带（SIP 保护）和启动台自己，一律不给卸载。
enum AppUninstaller {

    struct Leftover {
        let url: URL
        let bytes: Int64
        /// 给用户看的分类，例如「偏好设置」「缓存」「沙盒容器」
        let kind: String
        /// 需要管理员授权才能动的系统级位置
        let needsAdmin: Bool
    }

    struct Plan {
        let appURL: URL
        let name: String
        let bundleID: String?
        let isProtected: Bool
        let isSelf: Bool
        let appBytes: Int64
        let leftovers: [Leftover]

        var leftoverBytes: Int64 { leftovers.reduce(0) { $0 + $1.bytes } }
        var canUninstall: Bool { !isProtected && !isSelf }
    }

    struct Outcome {
        let trashed: [URL]
        let failed: [(URL, String)]
        var trashedBytes: Int64 = 0
    }

    // MARK: - 扫描

    /// 家目录里各家 App 常落脚的地方；顺序即清单展示顺序
    private static let userLocations: [(String, String)] = [
        ("Application Support", "应用数据"),
        ("Containers", "沙盒容器"),
        ("Group Containers", "共享容器"),
        ("Application Scripts", "沙盒脚本"),
        ("Caches", "缓存"),
        ("HTTPStorages", "网络存储"),
        ("WebKit", "网页缓存"),
        ("Saved Application State", "窗口状态"),
        ("Preferences", "偏好设置"),
        ("Preferences/ByHost", "本机偏好"),
        ("Cookies", "Cookie"),
        ("Logs", "日志"),
        ("LaunchAgents", "登录启动项"),
        ("PreferencePanes", "偏好面板"),
        ("Services", "服务项")
    ]

    private static let systemLocations: [(String, String)] = [
        ("/Library/Application Support", "全局应用数据"),
        ("/Library/Caches", "全局缓存"),
        ("/Library/Preferences", "全局偏好"),
        ("/Library/Logs", "全局日志"),
        ("/Library/LaunchAgents", "全局登录项"),
        ("/Library/LaunchDaemons", "后台守护进程"),
        ("/Library/PrivilegedHelperTools", "特权助手"),
        ("/Library/PreferencePanes", "全局偏好面板")
    ]

    static func plan(for path: String) -> Plan {
        let url = URL(fileURLWithPath: path)
        let bundle = Bundle(path: path)
        let bundleID = bundle?.bundleIdentifier
        let display = AppScanner.displayName(for: path) ?? url.deletingPathExtension().lastPathComponent
        let folderName = url.deletingPathExtension().lastPathComponent
        let isSelf = url.standardizedFileURL.path == Bundle.main.bundleURL.standardizedFileURL.path
        let isProtected = path.hasPrefix("/System/") || path.hasPrefix("/usr/") || path.hasPrefix("/bin/")

        var leftovers: [Leftover] = []
        let home = NSHomeDirectory()
        if let bid = bundleID, !bid.isEmpty {
            for (sub, kind) in userLocations {
                let dir = URL(fileURLWithPath: home + "/Library/" + sub)
                leftovers += scan(dir: dir, bundleID: bid, names: [display, folderName],
                                  kind: kind, needsAdmin: false)
            }
            for (dirPath, kind) in systemLocations {
                leftovers += scan(dir: URL(fileURLWithPath: dirPath), bundleID: bid,
                                  names: [display, folderName], kind: kind, needsAdmin: true)
            }
        }
        // 崩溃报告：文件名是「bundle id_机器码.ips」这种前缀口径
        if let bid = bundleID, !bid.isEmpty {
            let crash = URL(fileURLWithPath: home + "/Library/Application Support/CrashReporter")
            if let entries = try? FileManager.default.contentsOfDirectory(
                at: crash, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for e in entries {
                    let n = e.lastPathComponent.lowercased()
                    if n.hasPrefix(bid.lowercased() + "_") || n.hasPrefix(display.lowercased() + "_") {
                        leftovers.append(Leftover(url: e, bytes: size(of: e), kind: "崩溃报告", needsAdmin: false))
                    }
                }
            }
        }
        // 同名目录去重（大小写不敏感的路径口径）
        var seen = Set<String>()
        leftovers = leftovers.filter { seen.insert($0.url.standardizedFileURL.path.lowercased()).inserted }
        leftovers.sort { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }

        return Plan(appURL: url, name: display, bundleID: bundleID,
                    isProtected: isProtected, isSelf: isSelf,
                    appBytes: size(of: url), leftovers: leftovers)
    }

    private static func scan(dir: URL, bundleID: String, names: [String],
                             kind: String, needsAdmin: Bool) -> [Leftover] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        var hits: [Leftover] = []
        for entry in entries {
            let name = entry.lastPathComponent
            guard matches(name, bundleID: bundleID, names: names, allowPlainName: kind != "共享容器") else { continue }
            hits.append(Leftover(url: entry, bytes: size(of: entry), kind: kind, needsAdmin: needsAdmin))
        }
        return hits
    }

    /// 只认这四种严格口径，宁可漏一点，也不能误删别家数据
    private static func matches(_ entry: String, bundleID: String, names: [String], allowPlainName: Bool) -> Bool {
        let lower = entry.lowercased()
        let bid = bundleID.lowercased()
        if lower == bid { return true }                                  // com.foo.bar
        if lower.hasPrefix(bid + ".") { return true }                    // com.foo.bar.plist / .savedState
        if lower.hasSuffix("." + bid) { return true }                    // TEAMID.com.foo.bar
        if allowPlainName {
            for n in names where !n.isEmpty && lower == n.lowercased() { return true }
        }
        return false
    }

    static func size(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let v = try? url.resourceValues(forKeys: [.fileSizeKey])
            return Int64(v?.fileSize ?? 0)
        }
        var total: Int64 = 0
        if let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                  options: [], errorHandler: { _, _ in true }) {
            for case let f as URL in en {
                let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                if v?.isRegularFile == true { total += Int64(v?.fileSize ?? 0) }
            }
        }
        return total
    }

    static func humanSize(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 KB" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB]
        return f.string(fromByteCount: bytes)
    }

    /// 清单里给用户看的一行：分类 + 相对家目录的路径
    static func displayPath(_ url: URL) -> String {
        let home = NSHomeDirectory()
        let p = url.path
        if p.hasPrefix(home + "/Library/") { return "~/Library/" + String(p.dropFirst(home.count + 9)) }
        if p.hasPrefix(home) { return "~" + p.dropFirst(home.count) }
        return p
    }

    // MARK: - 执行

    /// 全部交给废纸篓。先退应用、再停掉它注册的登录项/守护进程，最后一次性回收。
    static func execute(_ plan: Plan, includeLeftovers: Bool,
                        willUseFinder: (() -> Void)? = nil,
                        completion: @escaping (Outcome) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            quitRunning(bundleID: plan.bundleID, appURL: plan.appURL)

            var targets = [plan.appURL]
            if includeLeftovers { targets += plan.leftovers.map { $0.url } }
            // 先停服务再动 plist，否则 launchd 会把它当「异常退出」重新拉起
            for item in plan.leftovers where includeLeftovers && isLaunchJob(item.url) {
                unloadJob(at: item.url, needsAdmin: item.needsAdmin)
            }

            var trashed: [URL] = []
            var failed: [(URL, String)] = []
            let group = DispatchGroup()
            // 分批回收：一次给太多，访达那边容易超时
            for chunk in stride(from: 0, to: targets.count, by: 24).map({ Array(targets[$0..<min($0+24, targets.count)]) }) {
                group.enter()
                NSWorkspace.shared.recycle(chunk) { done, error in
                    // done 是「原位置 → 废纸篓里的新位置」，这里只关心原位置
                    let moved = Array(done.keys)
                    trashed += moved
                    if let error {
                        let got = Set(moved.map { $0.path })
                        for u in chunk where !got.contains(u.path) {
                            failed.append((u, error.localizedDescription))
                        }
                    }
                    group.leave()
                }
                group.wait()
            }
            // 权限不够的（App Store 装的 root 本体、受 TCC 保护的沙盒容器等）
            // 交给访达兜底：它会弹系统授权框，同样只进废纸篓、不直接删除
            if !failed.isEmpty {
                var still: [(URL, String)] = []
                var needFinder: [URL] = []
                for (u, _) in failed {
                    if !FileManager.default.fileExists(atPath: u.path) { trashed.append(u); continue }
                    let p = u.path
                    if p.contains("/Library/Containers/") || p.contains("/Library/Group Containers/") {
                        // 沙盒容器受系统隐私保护，访达也绕不过：需要「完全磁盘访问权限」，
                        // 走访达只会白白弹一次自动化授权，这里直接给出可操作的指引
                        still.append((u, "沙盒容器受系统保护：请在系统设置→隐私与安全性→完全磁盘访问权限中开启「启动台」后重试"))
                    } else {
                        needFinder.append(u)
                    }
                }
                if !needFinder.isEmpty {
                    // 访达要弹系统授权框：先藏起启动台窗口、让访达上前，
                    // 否则全屏窗口把授权框压在下面，用户点不到就「卡死」了
                    DispatchQueue.main.sync { willUseFinder?() }
                    for u in needFinder {
                        if let why = finderTrash(u) { still.append((u, why)) } else { trashed.append(u) }
                    }
                }
                failed = still
            }
            var outcome = Outcome(trashed: trashed, failed: failed)
            // 体积要在移走之前记下来：文件进了废纸篓，原路径已经量不到了
            var sizes: [String: Int64] = [plan.appURL.path: plan.appBytes]
            for item in plan.leftovers { sizes[item.url.path] = item.bytes }
            outcome.trashedBytes = trashed.reduce(0) { $0 + (sizes[$1.path] ?? 0) }
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    /// 访达兜底：recycle 动不了的 root 本体/受保护容器，访达能弹系统授权框处理。
    /// 用 osascript 子进程跑，主线程完全不被占住；返回 nil 表示已进废纸篓。
    private static func finderTrash(_ url: URL) -> String? {
        let escaped = url.path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Finder"
            with timeout of 280 seconds
                delete (POSIX file "\(escaped)" as alias)
            end timeout
        end tell
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = Pipe()
        do { try proc.run() } catch { return "无法调用访达" }
        // 看门狗：授权框等用户点按也算在内，超时就收场，绝不无限等
        let deadline = Date().addingTimeInterval(300)
        while proc.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        if proc.isRunning {
            proc.terminate()
            return FileManager.default.fileExists(atPath: url.path) ? "访达授权超时" : nil
        }
        if !FileManager.default.fileExists(atPath: url.path) { return nil }
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if errText.contains("-128") { return "已取消系统授权" }
        if errText.contains("-1743") { return "未授权控制访达（系统设置→隐私与安全性→自动化）" }
        let trimmed = errText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "访达未能移到废纸篓" : trimmed
    }

    private static func isLaunchJob(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "plist"
            && (url.path.contains("/LaunchAgents/") || url.path.contains("/LaunchDaemons/"))
    }

    private static func unloadJob(at url: URL, needsAdmin: Bool) {
        guard let dict = NSDictionary(contentsOf: url), let label = dict["Label"] as? String else { return }
        let domain = needsAdmin ? "system" : "gui/\(getuid())"
        _ = run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
    }

    private static func quitRunning(bundleID: String?, appURL: URL) {
        let target = appURL.standardizedFileURL.path
        let apps: [NSRunningApplication]
        if let bid = bundleID, !bid.isEmpty {
            apps = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
        } else {
            apps = NSWorkspace.shared.runningApplications.filter {
                $0.bundleURL?.standardizedFileURL.path == target
            }
        }
        guard !apps.isEmpty else { return }
        for app in apps { app.terminate() }
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && apps.contains(where: { !$0.isTerminated }) {
            Thread.sleep(forTimeInterval: 0.1)
        }
        for app in apps where !app.isTerminated { app.forceTerminate() }
        Thread.sleep(forTimeInterval: 0.3)
    }

    @discardableResult
    private static func run(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
    }
}