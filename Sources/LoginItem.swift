import Foundation
import ServiceManagement

/// 开机自启。
///
/// 优先用系统正路 `SMAppService.mainApp`（登录项面板里能看到、可被用户关掉）；
/// 本地自签的包偶尔会被系统拒（register 抛错），这时退回写一个 LaunchAgent plist，
/// 效果一样是登录后自动打开，只是不显示在「登录项」列表里。
enum LoginItem {
    static let agentLabel = "com.iwinkers.launchpad.autostart"

    static var agentURL: URL {
        let dir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        return dir.appendingPathComponent("\(agentLabel).plist")
    }

    static var appPath: String {
        Bundle.main.bundlePath
    }

    /// 只要两条路里有一条生效就算「已开启」
    static var isEnabled: Bool {
        if #available(macOS 13.0, *), SMAppService.mainApp.status == .enabled { return true }
        return FileManager.default.fileExists(atPath: agentURL.path)
    }

    /// 打开/关闭；返回操作后的真实状态
    @discardableResult
    static func setEnabled(_ on: Bool) -> Bool {
        if #available(macOS 13.0, *) {
            do {
                if on {
                    if SMAppService.mainApp.status != .enabled {
                        try SMAppService.mainApp.register()
                    }
                    // 系统那条生效了，就把兜底的 agent 撤掉，避免开两次
                    removeAgent()
                } else {
                    if SMAppService.mainApp.status == .enabled {
                        try SMAppService.mainApp.unregister()
                    }
                    removeAgent()
                }
                return isEnabled
            } catch {
                lpLog("登录项注册失败（\(error.localizedDescription)），改用 LaunchAgent")
            }
        }
        if on { _ = writeAgent() } else { _ = removeAgent() }
        return isEnabled
    }

    // MARK: LaunchAgent 兜底

    private static func writeAgent() -> Bool {
        let plist: [String: Any] = [
            "Label": agentLabel,
            "ProgramArguments": ["/usr/bin/open", "-g", "-a", appPath],
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Aqua"
        ]
        do {
            let dir = agentURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: agentURL)
            return true
        } catch {
            lpLog("写 LaunchAgent 失败：\(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    private static func removeAgent() -> Bool {
        guard FileManager.default.fileExists(atPath: agentURL.path) else { return true }
        do {
            try FileManager.default.removeItem(at: agentURL)
            return true
        } catch {
            lpLog("删 LaunchAgent 失败：\(error.localizedDescription)")
            return false
        }
    }
}