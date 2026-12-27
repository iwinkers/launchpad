import AppKit
import Foundation

/// 卸载确认卡片：和改名卡片同一套窗内玻璃卡片（NSAlert 会被 level 25 的主窗口盖住）。
/// 卸载前把「本体 + 每一项配套文件」摊开给用户看清楚，勾选后才动手，全部只进废纸篓。
final class UninstallBox: NSView {
    var onCancel: (() -> Void)?
    var onConfirm: ((_ includeLeftovers: Bool) -> Void)?
    var onDone: (() -> Void)?

    private var backdrop: NSView = NSView()
    private let plate = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let checkBox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let scroll = NSScrollView()
    private let textView = NSTextView()
    private let hintLabel = NSTextField(labelWithString: "")
    private let confirmButton = NSButton()
    private let cancelButton = NSButton()

    private let plan: AppUninstaller.Plan
    private var isOutcome = false
    private var isBusy = false

    /// 正在移废纸篓时不许被「点外面 / Esc」顺手关掉，免得看不到结果
    var allowsDismiss: Bool { !isBusy }

    static let boxSize = NSSize(width: 520, height: 404)

    /// 清单短就把卡片收矮一点，别留一大片空白
    static func boxSize(for plan: AppUninstaller.Plan) -> NSSize {
        let rows = plan.leftovers.count + 1
        let listH = min(224, max(84, CGFloat(rows) * 24 + 22))
        return NSSize(width: 520, height: 112 + listH + 84)
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(plan: AppUninstaller.Plan) {
        self.plan = plan
        super.init(frame: NSRect(origin: .zero, size: UninstallBox.boxSize(for: plan)))
        setup()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setup() {
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.cornerCurve = .continuous
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.26
        layer?.shadowRadius = 26
        layer?.shadowOffset = CGSize(width: 0, height: -10)

        backdrop = LiquidGlass.make(frame: bounds, radius: 18, material: .popover, blending: .withinWindow)
        addSubview(backdrop)
        GlassTuning.register(backdrop, .promptBox)
        // 清单是密排小字，纯玻璃会把后面的图标透上来糊成一片，
        // 叠一层系统窗口底色压住，观感才对得上系统卸载确认框。
        plate.wantsLayer = true
        plate.layer?.cornerRadius = 18
        plate.layer?.cornerCurve = .continuous
        plate.layer?.backgroundColor = resolved(NSColor.windowBackgroundColor, 0.92)
        addSubview(plate)

        iconView.image = NSWorkspace.shared.icon(forFile: plan.appURL.path)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        titleLabel.stringValue = "卸载「\(plan.name)」？"
        addSubview(titleLabel)

        detailLabel.font = NSFont.systemFont(ofSize: 13)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 2
        let n = plan.leftovers.count
        detailLabel.stringValue = n == 0
            ? "应用本体 \(AppUninstaller.humanSize(plan.appBytes))，没有找到配套文件。"
            : "应用本体 \(AppUninstaller.humanSize(plan.appBytes))，另有 \(n) 项配套文件，合计 \(AppUninstaller.humanSize(plan.leftoverBytes))。"
        addSubview(detailLabel)

        checkBox.title = "同时清理配套文件"
        checkBox.font = NSFont.systemFont(ofSize: 13)
        checkBox.state = n == 0 ? .off : .on
        checkBox.isEnabled = n > 0
        checkBox.target = self
        checkBox.action = #selector(toggleLeftovers)
        addSubview(checkBox)

        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 10
        scroll.layer?.cornerCurve = .continuous
        scroll.layer?.backgroundColor = resolved(NSColor.textBackgroundColor, 0.35)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        scroll.documentView = textView
        addSubview(scroll)
        renderList()

        hintLabel.font = NSFont.systemFont(ofSize: 12)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.stringValue = "配套文件位于 ~/Library 与 /Library；全部移到废纸篓，随时可以放回来。"
        addSubview(hintLabel)

        confirmButton.title = "移到废纸篓"
        confirmButton.bezelStyle = .rounded
        confirmButton.controlSize = .regular
        confirmButton.font = NSFont.systemFont(ofSize: 14)
        confirmButton.bezelColor = .systemRed
        confirmButton.keyEquivalent = "\r"
        confirmButton.target = self
        confirmButton.action = #selector(confirmTapped)
        addSubview(confirmButton)

        cancelButton.title = "取消"
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .regular
        cancelButton.font = NSFont.systemFont(ofSize: 14)
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        addSubview(cancelButton)
    }

    private func renderList() {
        let text = NSMutableAttributedString()
        let body = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let dim: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: NSColor.secondaryLabelColor]
        let main: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: NSColor.labelColor]
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        para.paragraphSpacing = 2

        func line(_ kind: String, _ path: String, _ size: String) {
            text.append(NSAttributedString(string: kind + "  ", attributes: dim))
            text.append(NSAttributedString(string: path, attributes: main))
            text.append(NSAttributedString(string: "   " + size + "\n", attributes: dim))
        }
        line("应用本体", AppUninstaller.displayPath(plan.appURL), AppUninstaller.humanSize(plan.appBytes))
        for item in plan.leftovers {
            line(item.kind + (item.needsAdmin ? "（需授权）" : ""),
                 shortPath(item.url),
                 AppUninstaller.humanSize(item.bytes))
        }
        // 段落样式统一套一遍
        text.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: text.length))
        textView.textStorage?.setAttributedString(text)
    }

    /// 配套文件全在资源库里，前缀省略掉，一行才放得下完整路径
    private func shortPath(_ url: URL) -> String {
        let full = AppUninstaller.displayPath(url)
        if full.hasPrefix("~/Library/") { return String(full.dropFirst(10)) }
        if full.hasPrefix("/Library/") { return String(full.dropFirst(9)) }
        return full
    }

    /// 动态语义色转 CGColor 会在那一刻定格；必须按当前 effectiveAppearance 重新解析，
    /// 否则深色系统下卡片底还是浅色、配上深色模式的白字就糊成一片。
    private func resolved(_ color: NSColor, _ alpha: CGFloat) -> CGColor {
        var out = color.withAlphaComponent(alpha).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            out = color.withAlphaComponent(alpha).cgColor
        }
        return out
    }

    private func applyAppearanceColors() {
        plate.layer?.backgroundColor = resolved(NSColor.windowBackgroundColor, 0.92)
        scroll.layer?.backgroundColor = resolved(NSColor.textBackgroundColor, 0.35)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    override func layout() {
        super.layout()
        applyAppearanceColors()
        backdrop.frame = bounds
        plate.frame = bounds
        let inset: CGFloat = 20
        let width = bounds.width - inset * 2
        iconView.frame = NSRect(x: inset, y: 16, width: 40, height: 40)
        titleLabel.frame = NSRect(x: inset + 52, y: 16, width: width - 52, height: 22)
        detailLabel.frame = NSRect(x: inset + 52, y: 40, width: width - 52, height: 34)
        checkBox.frame = NSRect(x: inset, y: 84, width: width, height: 22)
        let listH = bounds.height - 112 - 84
        scroll.frame = NSRect(x: inset, y: 112, width: width, height: listH)
        hintLabel.frame = NSRect(x: inset, y: 112 + listH + 12, width: width, height: 16)
        let buttonY = 112 + listH + 38
        cancelButton.frame = NSRect(x: bounds.width - inset - 78, y: buttonY, width: 78, height: 30)
        confirmButton.frame = NSRect(x: bounds.width - inset - 78 - 8 - 116, y: buttonY, width: 116, height: 30)
    }

    func focus() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeKey()
            self.window?.makeFirstResponder(self)
        }
    }

    @objc private func toggleLeftovers() {
        textView.alphaValue = checkBox.state == .on ? 1 : 0.45
    }

    @objc private func confirmTapped() {
        if isOutcome { onDone?(); return }
        isBusy = true
        confirmButton.isEnabled = false
        cancelButton.isEnabled = false
        confirmButton.title = "正在卸载…"
        onConfirm?(checkBox.state == .on)
    }

    @objc private func cancelTapped() {
        if isOutcome { onDone?() } else { onCancel?() }
    }

    override func cancelOperation(_ sender: Any?) {
        if isOutcome { onDone?() } else { onCancel?() }
    }

    /// 卸载完成后原地翻成结果页，失败项逐条列出来，不静默吞掉
    func showOutcome(_ outcome: AppUninstaller.Outcome, includeLeftovers: Bool) {
        isOutcome = true
        isBusy = false
        let movedApp = outcome.trashed.contains { $0.path == plan.appURL.path }
        titleLabel.stringValue = movedApp ? "已移到废纸篓" : "未能卸载「\(plan.name)」"
        let count = outcome.trashed.count
        detailLabel.stringValue = outcome.failed.isEmpty
            ? "共 \(count) 项、\(AppUninstaller.humanSize(outcome.trashedBytes)) 已进废纸篓，清空后彻底释放。"
            : "成功 \(count) 项，失败 \(outcome.failed.count) 项，详情见下面清单。"
        checkBox.isHidden = true
        hintLabel.stringValue = movedApp ? "启动台已移除该图标。" : "应用仍在原处，可稍后重试。"
        // 权限类失败（多为 ~/Library 受保护容器）：引导授一次完全磁盘访问，并直接打开设置页
        let permFail = outcome.failed.contains {
            let d = $0.1.lowercased()
            return d.contains("permission") || d.contains("permitted") || $0.1.contains("权限")
        }
        if permFail {
            hintLabel.stringValue = "部分文件因权限未清理：已打开完全磁盘访问设置，授权「启动台」后重试。"
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                NSWorkspace.shared.open(u)
            }
        }
        confirmButton.title = "好"
        confirmButton.bezelColor = nil
        confirmButton.isEnabled = true
        cancelButton.isHidden = true
        confirmButton.keyEquivalent = "\r"

        let text = NSMutableAttributedString()
        let body = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let ok: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: NSColor.labelColor]
        let bad: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: NSColor.systemRed]
        let dim: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: NSColor.secondaryLabelColor]
        for u in outcome.trashed {
            text.append(NSAttributedString(string: "已移入废纸篓  ", attributes: dim))
            text.append(NSAttributedString(string: AppUninstaller.displayPath(u) + "\n", attributes: ok))
        }
        for (u, why) in outcome.failed {
            text.append(NSAttributedString(string: "失败  ", attributes: bad))
            text.append(NSAttributedString(string: AppUninstaller.displayPath(u) + "  " + why + "\n", attributes: ok))
        }
        if text.length == 0 {
            text.append(NSAttributedString(string: "没有任何文件被移动。", attributes: dim))
        }
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        text.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: text.length))
        textView.textStorage?.setAttributedString(text)
        textView.alphaValue = 1
        needsLayout = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? super.hitTest(point) : nil
    }
}