import AppKit

/// 2.5.0 起图标改成「原生外观渲染」：浅色/深色两套图编进 `Assets.car`，
/// 由 Finder / Dock / 启动台 / Spotlight 自己按当前外观挑，不需要任何进程参与。
///
/// 但旧版本留下的两样东西会盖住原生渲染，必须在启动时清掉：
/// 1. `Icon\r` 自定义图标（一旦存在，系统就只用它，不再看 bundle 的图标名称）；
/// 2. 常驻守护 LaunchAgent（`com.iwinkers.launchpad.iconwatch`），以及它每次改写图标的行为。
enum IconLegacyCleanup {
    private static let label = "com.iwinkers.launchpad.iconwatch"
    private static let doneKey = "LaunchpadLegacyIconCleaned2"

    static func runIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: doneKey) == false else { return }
        defaults.set(true, forKey: doneKey)

        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
        if FileManager.default.fileExists(atPath: plist.path) {
            bootout()
            try? FileManager.default.removeItem(at: plist)
            dbg("icon: 已移除旧守护进程")
        }

        let bundlePath = Bundle.main.bundlePath
        let customIcon = bundlePath + "/Icon\r"
        if FileManager.default.fileExists(atPath: customIcon) {
            try? FileManager.default.removeItem(atPath: customIcon)
            // 归零 Finder 的「自定义图标」标记，让系统回到读 bundle 图标
            NSWorkspace.shared.setIcon(nil, forFile: bundlePath, options: [])
            NSWorkspace.shared.noteFileSystemChanged(bundlePath)
            dbg("icon: 已清掉 Icon\\r 自定义图标")
            // 只发文件系统变更通知 + 顶一下包的时间戳，让 Dock/Finder 自己重读；
            // 不去 kickstart Dock —— 那会让 Dock 整块闪一下，用户明确不要。
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()], ofItemAtPath: bundlePath)
            NSWorkspace.shared.noteFileSystemChanged(bundlePath)
        }
    }

    private static func bootout() {
        let uid = String(getuid())
        _ = shell("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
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
