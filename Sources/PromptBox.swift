import AppKit
import Foundation

// MARK: - 应用内输入卡片

/// 自己要一个「输入名字」的小卡片，不用 NSAlert。
/// 原因很实在：启动台的主窗口在 level 25（比 mainMenu 还高一层，才能盖住菜单栏），
/// 而 NSAlert 的模态窗是 level 8，一弹就落在这块全屏窗口**后面**，
/// 用户看到的是「点了重命名，什么都没发生」——文件夹改名一直很难，根子在这。
/// 所以这里做成窗口内自绘的卡片：永远在最上层，回车确定、Esc 取消、点外面也算取消。
final class PromptBox: NSView, NSTextFieldDelegate {
    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?

    private var backdrop: NSView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let field = NSTextField()
    private let confirmButton = NSButton()
    private let cancelButton = NSButton()

    static let boxSize = NSSize(width: 384, height: 180)

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(title: String, message: String, initial: String, confirmTitle: String) {
        super.init(frame: NSRect(origin: .zero, size: PromptBox.boxSize))
        setup(title: title, message: message, initial: initial, confirmTitle: confirmTitle)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setup(title: String, message: String, initial: String, confirmTitle: String) {
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.cornerCurve = .continuous
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.26
        layer?.shadowRadius = 26
        layer?.shadowOffset = CGSize(width: 0, height: -10)

        // 和设置面板同一套观感：窗内材质 + 圆角裁切
        // 弹框底材也是系统液态玻璃
        backdrop = LiquidGlass.make(frame: bounds, radius: 18, material: .popover, blending: .withinWindow)
        addSubview(backdrop)
        GlassTuning.register(backdrop, .promptBox)

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        addSubview(titleLabel)

        messageLabel.stringValue = message
        messageLabel.font = NSFont.systemFont(ofSize: 12)
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.maximumNumberOfLines = 2
        addSubview(messageLabel)

        field.stringValue = initial
        field.placeholderString = "文件夹名称"
        field.font = NSFont.systemFont(ofSize: 13.5)
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .default
        field.delegate = self
        addSubview(field)

        confirmButton.title = confirmTitle
        confirmButton.bezelStyle = .rounded
        confirmButton.controlSize = .regular
        confirmButton.font = NSFont.systemFont(ofSize: 13)
        confirmButton.keyEquivalent = "\r"
        confirmButton.target = self
        confirmButton.action = #selector(commitTapped)
        addSubview(confirmButton)

        cancelButton.title = "取消"
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .regular
        cancelButton.font = NSFont.systemFont(ofSize: 13)
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        addSubview(cancelButton)
    }

    override func layout() {
        super.layout()
        backdrop.frame = bounds
        let inset: CGFloat = 20
        let width = bounds.width - inset * 2
        titleLabel.frame = NSRect(x: inset, y: 16, width: width, height: 20)
        messageLabel.frame = NSRect(x: inset, y: 40, width: width, height: messageLabel.stringValue.isEmpty ? 0 : 34)
        let fieldY: CGFloat = messageLabel.stringValue.isEmpty ? 52 : 78
        field.frame = NSRect(x: inset, y: fieldY, width: width, height: 26)
        let buttonY: CGFloat = fieldY + 46
        cancelButton.frame = NSRect(x: bounds.width - inset - 78, y: buttonY, width: 78, height: 30)
        confirmButton.frame = NSRect(x: bounds.width - inset - 78 - 8 - 92, y: buttonY, width: 92, height: 30)
    }

    /// 卡片出来后把焦点丢进输入框，并全选原名——直接敲字就能覆盖
    func focusField() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeKey()
            self.window?.makeFirstResponder(self.field)
            if let editor = self.field.currentEditor() as? NSTextView {
                editor.selectAll(nil)
            }
        }
    }

    @objc private func commitTapped() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        onCommit?(text.isEmpty ? field.placeholderString ?? "" : text)
    }

    @objc private func cancelTapped() {
        onCancel?()
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitTapped()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel?()
            return true
        }
        return false
    }

    /// 卡片里吃到点击就别再往外传（否则会被当成「点空白」，连启动台一起关掉）
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? super.hitTest(point) : nil
    }
}

// MARK: - 文件夹内页的标题（点一下就改名）

/// 文件夹大标题：单击进入编辑，回车确认，Esc 还原。
/// 以前标题就是个普通文本，谁也不知道能改；现在挂着 I 型光标 + 悬停底色，一眼看得出可编辑。
final class EditableTitleField: NSTextField {
    private var hovering = false {
        didSet { if hovering != oldValue { needsDisplay = true; window?.invalidateCursorRects(for: self) } }
    }
    private var hoveringArea: NSTrackingArea?
    var isRenaming: Bool { currentEditor() != nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isEditable = true
        isSelectable = true
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        refusesFirstResponder = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = hoveringArea { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        hoveringArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        if let editor = currentEditor() as? NSTextView {
            editor.alignment = .center
            editor.selectAll(nil)
            return
        }
        super.mouseDown(with: event)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: NSCursor.iBeam)
    }

    /// 正在编辑时的文字（field editor 里的内容才是最新的，stringValue 要等结束编辑才同步）
    private var liveText: String {
        if let editor = currentEditor() as? NSTextView { return editor.string }
        return stringValue
    }

    /// 编辑/悬停底板：跟着名字长度走，并且始终在标题这条中线居中
    private func plateRect() -> NSRect {
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? NSFont.systemFont(ofSize: 18, weight: .semibold)]
        var textWidth = (liveText as NSString).size(withAttributes: attrs).width
        if liveText.isEmpty { textWidth = 60 }
        let horizontalPad: CGFloat = 14
        let width = min(bounds.width, max(48, ceil(textWidth) + horizontalPad * 2))
        // 高度按单元格真正画字的矩形来定，并跟着它的中线走——
        // NSTextField 的文字不是严格居中在 bounds 里，之前底板按 bounds 居中，字就显偏上
        let textRect = (cell as? NSTextFieldCell)?.titleRect(forBounds: bounds) ?? bounds
        let height = min(textRect.height + 8, bounds.height + 4)
        // 以父视图（面板）中线为准，标题 field 自己左右留白不均也不会带偏
        let midX = superview.map { $0.convert(NSPoint(x: $0.bounds.midX, y: 0), to: self).x } ?? bounds.midX
        return NSRect(x: midX - width / 2,
                      y: textRect.midY - height / 2,
                      width: width,
                      height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let editing = isRenaming
        if editing || hovering {
            let alpha: CGFloat = editing ? 0.18 : 0.09
            let tint = NSColor.white.withAlphaComponent(alpha)
            let path = NSBezierPath(roundedRect: plateRect(), xRadius: 9, yRadius: 9)
            tint.setFill()
            path.fill()
            if editing {
                NSColor.white.withAlphaComponent(0.22).setStroke()
                path.lineWidth = 1
                path.stroke()
            }
        }
        super.draw(dirtyRect)
    }
}