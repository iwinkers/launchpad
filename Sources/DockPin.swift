import AppKit

/// 把应用固定到系统程序坞（Dock）。
/// 做法和 Finder 拖进 Dock 一样：往 com.apple.dock 的 persistent-apps 里补一条 file-tile，
/// 然后重启 Dock 让它读新配置。
enum DockPin {

    enum Result {
        case pinned
        case already
        case failed(String)
    }

    /// 程序坞所在的屏幕条带（按 Dock 在左/右/下的实际位置算）
    static func dockZone(on screen: NSScreen) -> NSRect? {
        let frame = screen.frame
        let visible = screen.visibleFrame
        // 可见区域和整屏的差就是 Dock 占的地方；菜单栏在顶部也会占一块，这里只认 Dock
        if visible.minY - frame.minY > 2 {
            // Dock 在底部
            return NSRect(x: frame.minX,
                          y: frame.minY,
                          width: frame.width,
                          height: visible.minY - frame.minY)
        }
        if visible.minX - frame.minX > 2 {
            return NSRect(x: frame.minX,
                          y: frame.minY,
                          width: visible.minX - frame.minX,
                          height: frame.height)
        }
        if frame.maxX - visible.maxX > 2 {
            return NSRect(x: visible.maxX,
                          y: frame.minY,
                          width: frame.maxX - visible.maxX,
                          height: frame.height)
        }
        return nil
    }

    /// 屏幕坐标是否落在程序坞条带里（条带外再放 6pt 容差，好拖一点）
    static func isPointInDock(_ screenPoint: NSPoint) -> Bool {
        for screen in NSScreen.screens {
            guard let zone = dockZone(on: screen) else { continue }
            if zone.insetBy(dx: 0, dy: -6).contains(screenPoint) { return true }
            if zone.insetBy(dx: -6, dy: 0).contains(screenPoint) { return true }
        }
        return false
    }

    /// 固定一个 .app：已经在 Dock 里就直接返回 .already
    static func pin(appAtPath path: String) -> Result {
        let url = URL(fileURLWithPath: path)
        let name = FileManager.default
            .displayName(atPath: path)
            .replacingOccurrences(of: ".app", with: "")

        var plist = readDockPlist() ?? [:]
        var apps = plist["persistent-apps"] as? [[String: Any]] ?? []

        let target = canonical(path)
        if apps.contains(where: { canonical(tilePath($0) ?? "") == target }) {
            return .already
        }

        // 和 Dock 自己存的格式保持一致：file:///…/Xxx.app/ + 类型 15
        let fileURLString = url.absoluteString.hasSuffix("/") ? url.absoluteString : url.absoluteString + "/"
        var tileData: [String: Any] = [
            "file-label": name,
            "file-data": [
                "_CFURLString": fileURLString,
                "_CFURLStringType": 15
            ],
            "dock-extra": false
        ]
        if let bundleID = Bundle(url: url)?.bundleIdentifier {
            tileData["bundle-identifier"] = bundleID
        }
        let tile: [String: Any] = [
            "GUID": Int.random(in: 1_000_000...999_999_999),
            "tile-type": "file-tile",
            "tile-data": tileData
        ]
        apps.append(tile)
        plist["persistent-apps"] = apps

        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist,
                                                             format: .xml,
                                                             options: 0) else {
            return .failed("生成配置失败")
        }
        guard importDockPlist(data) else { return .failed("写不进 Dock 配置") }
        restartDock()
        return .pinned
    }

    // MARK: - 读写 com.apple.dock

    /// 把 Dock 里存的（URL 形式或路径形式）统一成标准化路径，好比较
    private static func canonical(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let path: String
        if raw.hasPrefix("file://"), let url = URL(string: raw) {
            path = url.path
        } else {
            path = raw
        }
        var out = URL(fileURLWithPath: path).standardizedFileURL.path
        while out.count > 1 && out.hasSuffix("/") { out.removeLast() }
        return out
    }

    private static func tilePath(_ tile: [String: Any]) -> String? {
        guard let data = tile["tile-data"] as? [String: Any],
              let fileData = data["file-data"] as? [String: Any],
              let value = fileData["_CFURLString"] as? String else { return nil }
        return value
    }

    private static func readDockPlist() -> [String: Any]? {
        let out = run("/usr/bin/defaults", ["export", "com.apple.dock", "-"], stdin: nil)
        guard let out,
              let plist = try? PropertyListSerialization.propertyList(from: out,
                                                                     options: [],
                                                                     format: nil)
        else { return nil }
        return plist as? [String: Any]
    }

    private static func importDockPlist(_ data: Data) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        task.arguments = ["import", "com.apple.dock", "-"]
        let input = Pipe()
        task.standardInput = input
        task.standardOutput = Pipe()
        task.standardError = Pipe()
        do {
            try task.run()
            input.fileHandleForWriting.write(data)
            try? input.fileHandleForWriting.close()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func restartDock() {
        _ = run("/usr/bin/killall", ["Dock"], stdin: nil)
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String], stdin: Data?) -> Data? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = args
        let output = Pipe()
        task.standardOutput = output
        task.standardError = Pipe()
        if let stdin {
            let input = Pipe()
            task.standardInput = input
            do {
                try task.run()
                input.fileHandleForWriting.write(stdin)
                try? input.fileHandleForWriting.close()
            } catch { return nil }
        } else {
            do { try task.run() } catch { return nil }
        }
        task.waitUntilExit()
        return output.fileHandleForReading.readDataToEndOfFile()
    }
}
/// 拖拽时的一句浮层提示（「松手固定到程序坞」/「已固定到程序坞」）
final class DockHintView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var isDark: Bool {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.cornerCurve = .continuous

        label.stringValue = text
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.alignment = .center
        label.sizeToFit()
        addSubview(label)

        let width = label.frame.width + 34
        let height: CGFloat = 32
        frame = NSRect(x: 0, y: 0, width: width, height: height)
        label.frame = NSRect(x: 17,
                             y: (height - label.frame.height) / 2,
                             width: label.frame.width,
                             height: label.frame.height)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        needsDisplay = true
    }

    private func updateColors() {
        label.textColor = isDark ? NSColor.white.withAlphaComponent(0.96) : NSColor.black.withAlphaComponent(0.86)
        needsDisplay = true
    }

    /// 自己是画一块实心胶囊：模糊层太薄，压不住底下的图标
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                xRadius: 15,
                                yRadius: 15)
        (isDark ? NSColor(calibratedWhite: 0.12, alpha: 0.94)
                : NSColor(calibratedWhite: 0.99, alpha: 0.96)).setFill()
        path.fill()
        (isDark ? NSColor.white.withAlphaComponent(0.14)
                : NSColor.black.withAlphaComponent(0.08)).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}
