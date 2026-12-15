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

    /// 这个 App 是否已经躺在 Dock 里了（动画前先问一句，省得白演一遍）
    static func contains(appAtPath path: String) -> Bool {
        let plist = readDockPlist() ?? [:]
        let apps = plist["persistent-apps"] as? [[String: Any]] ?? []
        let target = canonical(path)
        return apps.contains { canonical(tilePath($0) ?? "") == target }
    }

    /// 坞里一枚图标的边长：坞条带里图标比条带略小（实测 100pt 条带 → 91pt 高、75pt 宽），
    /// 用条带尺寸推比用 Dock 的 tilesize 准（放大/缩放都在里面了）
    static func tileSide(inZone zone: NSRect) -> CGFloat {
        let span = zone.width > zone.height ? zone.height : zone.width   // 底部坞看高度，侧边坞看宽度
        guard span > 12 else { return 48 }
        return max(20, min((span - 9) * 0.82, 170))
    }

    /// 用户把图标丢在坞里某个 x 上：按坞内一行图标等距排布的规律，
    /// 算出它会插到第几枚、那一枚的中心落在哪里（动画就朝那儿收）
    static func landing(forDropX x: CGFloat, on screen: NSScreen) -> (index: Int, center: NSPoint)? {
        guard let zone = dockZone(on: screen),
              zone.width > zone.height else { return nil }        // 侧边坞先按末尾插
        let plist = readDockPlist() ?? [:]
        let apps = plist["persistent-apps"] as? [[String: Any]] ?? []
        let others = plist["persistent-others"] as? [[String: Any]] ?? []
        let pitch = tileSide(inZone: zone)
        guard pitch > 12 else { return nil }

        // 整行居中：应用 + 其他 + 分隔条(约 33) + 废纸篓(约一个图标)
        let rowWidth = CGFloat(apps.count + others.count) * pitch + 108
        let startX = screen.frame.midX - rowWidth / 2
        let raw = Int(((x - startX) / pitch).rounded())
        let index = min(max(raw, 0), apps.count)
        let center = NSPoint(x: startX + (CGFloat(index) + 0.5) * pitch, y: zone.midY)
        return (index, center)
    }

    /// 固定一个 .app：已经在 Dock 里就直接返回 .already
    static func pin(appAtPath path: String, insertAt index: Int? = nil) -> Result {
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
        apps.insert(tile, at: min(max(index ?? apps.count, 0), apps.count))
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

/// 拖进程序坞松手时的「收进坞里」动画。
/// 观感和 Finder 把 App 拖到 Dock 上松手一致：图标一路缩小、落到坞里的落点，
/// 末尾轻轻回弹一下再淡出，接上系统新加的那枚真实图标。
enum DockSuck {

    /// 演动画的那扇小窗得有人持有，不然一出门就被回收了
    private static var stage: NSWindow?

    static func play(icon: NSImage, from point: NSPoint, side: CGFloat,
                     landing: NSPoint? = nil,
                     duration: TimeInterval = 0.30,
                     completion: @escaping () -> Void) {
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
        guard let screen, let zone = DockPin.dockZone(on: screen) else { completion(); return }

        // Dock 贴在左右两侧时，图标横着收进去；贴在底部时竖着收
        let sideways = zone.height > zone.width
        let span = sideways ? zone.width : zone.height
        guard span > 14 else { completion(); return }     // 自动隐藏的坞，没有能落的位置

        let tile = DockPin.tileSide(inZone: zone)
        let target = landing ?? (sideways ? NSPoint(x: zone.midX, y: point.y)
                                          : NSPoint(x: point.x, y: zone.midY))

        if ProcessInfo.processInfo.environment["LP_TEST_DOCKSUCK"] != nil {
            let line = "[LPSUCK] zone=\(zone) tile=\(tile) side=\(side) from=\(point) to=\(target) dur=\(duration)\n"
            FileHandle.standardError.write(line.data(using: .utf8)!)
        }

        let startRect = NSRect(x: point.x - side / 2, y: point.y - side / 2,
                               width: side, height: side)
        let endRect = NSRect(x: target.x - tile / 2, y: target.y - tile / 2,
                             width: tile, height: tile)
        let union = startRect.union(endRect).insetBy(dx: -30, dy: -30)

        let window = NSWindow(contentRect: union,
                              styleMask: [.borderless],
                              backing: .buffered,
                              defer: false,
                              screen: screen)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.animations = [:]
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let host = NSView(frame: NSRect(origin: .zero, size: union.size))
        host.wantsLayer = true
        window.contentView = host
        window.orderFrontRegardless()
        stage = window

        var proposed = NSRect(x: 0, y: 0, width: side, height: side)
        guard let cgImage = icon.cgImage(forProposedRect: &proposed, context: nil, hints: nil),
              let hostLayer = host.layer else {
            close()
            completion()
            return
        }

        let startCenter = CGPoint(x: point.x - union.minX, y: point.y - union.minY)
        let endCenter = CGPoint(x: target.x - union.minX, y: target.y - union.minY)

        let sprite = CALayer()
        sprite.contents = cgImage
        sprite.contentsGravity = .resizeAspect
        sprite.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        sprite.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        sprite.position = startCenter
        sprite.actions = ["position": NSNull(), "bounds": NSNull(), "opacity": NSNull()]
        hostLayer.addSublayer(sprite)

        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = NSValue(point: startCenter)
        move.toValue = NSValue(point: endCenter)

        // 缩到图标大小，末尾回弹一点点 —— 和 Dock 新增图标那一下的手感对上
        let resize = CAKeyframeAnimation(keyPath: "bounds.size")
        resize.values = [NSValue(size: CGSize(width: side, height: side)),
                         NSValue(size: CGSize(width: tile * 1.06, height: tile * 1.06)),
                         NSValue(size: CGSize(width: tile, height: tile))]
        resize.keyTimes = [0, 0.82, 1]

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1.0, 1.0, 0.0]
        fade.keyTimes = [0, 0.72, 1]

        let curve = CAMediaTimingFunction(controlPoints: 0.24, 0.86, 0.28, 1.0)
        for animation in [move as CAAnimation, resize, fade] {
            animation.duration = duration
            animation.timingFunction = curve
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = false
        }
        sprite.add(move, forKey: "suckMove")
        sprite.add(resize, forKey: "suckResize")
        sprite.add(fade, forKey: "suckFade")

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            close()
            completion()
        }
    }

    private static func close() {
        stage?.orderOut(nil)
        stage = nil
    }
}
