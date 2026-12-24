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

    /// 文件夹瓦片：把里面所有 App 的未读数加起来。
    /// 有非数字角标（比如「•」）但加不出数字时，至少亮一个点。
    func totalBadge(for paths: [String]) -> String? {
        guard DockBadgeCenter.isEnabled else { return nil }
        var sum = 0
        var hasDot = false
        for path in paths {
            guard let text = badges[path.lowercased()] else { continue }
            if let n = Int(text.trimmingCharacters(in: .whitespaces)) {
                sum += n
            } else {
                hasDot = true
            }
        }
        if sum > 0 { return "\(sum)" }
        return hasDot ? "•" : nil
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

/// 图标右上角的未读角标。尺寸、颜色、字号、压角位置全部按系统 Dock 上的实测值来：
/// 直径 = 图标边长 × 0.50；圆心在图标右上角往内 0.14 / 往下 0.10（各按边长比例）；
/// 底色是 Dock 那种偏砖红的实心红（不是纯亮红），无描边、无外发光；数字为白色粗体。
final class IconBadgeView: NSView {
    var text: String = "" { didSet { if text != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 直径相对图标边长的比例（实测 Dock：42px 角标 / 87px 图标）
    static let diameterRatio: CGFloat = 0.483
    /// 圆心相对图标右上角往图标内缩的量（实测：右 0.109、上 0.121）
    static let insetRightRatio: CGFloat = 0.109
    static let insetTopRatio: CGFloat = 0.121
    /// 数字字号相对直径的比例（实测 Dock 字形高 ≈ 0.36×直径，SF 大写高约 0.72em）
    static let fontRatio: CGFloat = 0.50

    static func size(for text: String, iconSide: CGFloat) -> NSSize {
        let d = max(11, iconSide * diameterRatio)
        let font = NSFont.systemFont(ofSize: d * fontRatio, weight: .semibold)
        let tw = (text as NSString).size(withAttributes: [.font: font]).width
        // 单个数字是正圆；多位数向右长成胶囊
        let w = max(d, ceil(tw) + d * 0.42)
        return NSSize(width: w, height: d)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty else { return }
        let rect = bounds
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        // 系统语义红 systemRed，按 Dock 实测再压暗一点点（实测 Dock 角标 ≈ systemRed × 0.94），
        // 上下保留极轻微的明暗差；跟着系统外观走，不写死十六进制
        let base = NSColor.systemRed
        let top = base.blended(withFraction: 0.06, of: .black) ?? base
        let bottom = (base.blended(withFraction: 0.04, of: .black) ?? base)
            .blended(withFraction: 0.05, of: .white) ?? base
        if let gradient = NSGradient(starting: bottom, ending: top) {
            gradient.draw(in: path, angle: 90)
        } else {
            top.setFill()
            path.fill()
        }

        let font = NSFont.systemFont(ofSize: bounds.height * IconBadgeView.fontRatio, weight: .semibold)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: para
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        // 让字形（大写高度）在圆里垂直居中：draw(at:) 给的是行盒左下角，
        // 行盒含下伸部，直接按行盒居中会把数字压偏下
        let baseline = (bounds.height - font.capHeight) / 2
        let origin = NSPoint(x: (bounds.width - size.width) / 2,
                             y: baseline + font.descender)
        (text as NSString).draw(at: origin, withAttributes: attrs)
    }
}