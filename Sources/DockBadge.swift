import AppKit
import ApplicationServices

/// 未读角标：Dock 上各 App 的红点数字由系统通过辅助功能属性 AXStatusLabel 暴露，
/// 这里定期读一遍，映射到启动台图标右上角。读不到（没授权 / App 没角标）就不画。
final class DockBadgeCenter {
    static let shared = DockBadgeCenter()

    static let enabledKey = "LaunchpadShowBadges"
    /// 默认关：要用户主动打开并授予「辅助功能」权限，不擅自弹权限框
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }
    static func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: enabledKey)
    }

    /// 弹系统授权引导（用户点开关时才调）
    @discardableResult
    static func requestPermission() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static var hasPermission: Bool { AXIsProcessTrusted() }

    /// 路径（小写）→ 角标文字
    private(set) var badges: [String: String] = [:]
    /// 数值有变化时回调（主线程）
    var onChange: (() -> Void)?

    private var timer: Timer?
    private var reading = false
    /// 面板收起来就停表，别在后台一直问 Dock
    private(set) var isRunning = false

    func badge(for path: String) -> String? {
        guard DockBadgeCenter.isEnabled else { return nil }
        return badges[path.lowercased()]
    }

    func start() {
        guard DockBadgeCenter.isEnabled, DockBadgeCenter.hasPermission else { return }
        if isRunning { refresh(); return }
        isRunning = true
        refresh()
        let t = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        isRunning = false
        timer?.invalidate()
        timer = nil
    }

    /// 关掉开关时把已画的角标清掉
    func clear() {
        guard !badges.isEmpty else { return }
        badges.removeAll()
        onChange?()
    }

    func refresh() {
        guard !reading, DockBadgeCenter.isEnabled, DockBadgeCenter.hasPermission else { return }
        reading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = DockBadgeCenter.readDockBadges()
            DispatchQueue.main.async {
                guard let self else { return }
                self.reading = false
                guard found != self.badges else { return }
                self.badges = found
                self.onChange?()
            }
        }
    }

    /// 遍历 Dock 的每一条 App 项，取 AXStatusLabel（角标）和 AXURL（App 路径）
    private static func readDockBadges() -> [String: String] {
        guard let dock = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dock").first else { return [:] }
        let ax = AXUIElementCreateApplication(dock.processIdentifier)
        // Dock 卡住时不要把我们拖死
        AXUIElementSetMessagingTimeout(ax, 1.0)
        var listsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXChildrenAttribute as CFString, &listsRef) == .success,
              let lists = listsRef as? [AXUIElement] else { return [:] }

        var result: [String: String] = [:]
        for list in lists {
            AXUIElementSetMessagingTimeout(list, 1.0)
            var itemsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(list, kAXChildrenAttribute as CFString, &itemsRef) == .success,
                  let items = itemsRef as? [AXUIElement] else { continue }
            for item in items {
                var labelRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(item, "AXStatusLabel" as CFString, &labelRef) == .success,
                      let label = labelRef as? String,
                      !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                var urlRef: CFTypeRef?
                AXUIElementCopyAttributeValue(item, "AXURL" as CFString, &urlRef)
                guard let url = urlRef as? URL, url.isFileURL else { continue }
                result[url.path.lowercased()] = label
            }
        }
        return result
    }
}

/// 图标右上角的红色角标：圆角胶囊 + 白色粗体数字，尺寸跟着图标大小走
final class IconBadgeView: NSView {
    var text: String = "" { didSet { if text != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 按文字长度算出合适宽高（单个数字是圆的，多位数是胶囊）
    static func size(for text: String, iconSide: CGFloat) -> NSSize {
        let h = max(15, min(26, iconSide * 0.30))
        let font = NSFont.systemFont(ofSize: h * 0.66, weight: .bold)
        let tw = (text as NSString).size(withAttributes: [.font: font]).width
        let w = max(h, ceil(tw) + h * 0.55)
        return NSSize(width: w, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty else { return }
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSColor(calibratedRed: 0.98, green: 0.23, blue: 0.24, alpha: 1).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.35).setStroke()
        path.lineWidth = 1
        path.stroke()

        let font = NSFont.systemFont(ofSize: bounds.height * 0.66, weight: .bold)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: para
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let textRect = NSRect(x: 0,
                              y: (bounds.height - size.height) / 2,
                              width: bounds.width,
                              height: size.height)
        (text as NSString).draw(in: textRect, withAttributes: attrs)
    }
}