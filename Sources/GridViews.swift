import AppKit
import Foundation

// MARK: - 网格度量

struct GridMetrics {
    let cols: Int
    let rows: Int
    let cellWidth: CGFloat
    let cellHeight: CGFloat
    let hSpacing: CGFloat
    let vSpacing: CGFloat

    var perPage: Int { max(1, cols * rows) }

    var gridHeight: CGFloat {
        CGFloat(rows) * cellHeight + CGFloat(max(0, rows - 1)) * vSpacing
    }

    var gridWidth: CGFloat {
        CGFloat(cols) * cellWidth + CGFloat(max(0, cols - 1)) * hSpacing
    }

    func cellRect(at index: Int) -> NSRect {
        let column = index % cols
        let row = index / cols
        return NSRect(
            x: CGFloat(column) * (cellWidth + hSpacing),
            y: CGFloat(row) * (cellHeight + vSpacing),
            width: cellWidth,
            height: cellHeight
        )
    }
}

func launchpadMetrics(for size: CGSize) -> GridMetrics {
    let hSpacing: CGFloat = 14
    let vSpacing: CGFloat = 12
    // 固定 7 列 × 5 行（每页 35 格）：两台机器格子数一致，布局才能逐格对应，
    // 小屏机器只把格子缩小，不再改成 6 列。
    let cols = 7
    let rows = 5
    let usableWidth = max(320, size.width - 96)
    let cellWidth = min(250, max(86, (usableWidth - CGFloat(cols - 1) * hSpacing) / CGFloat(cols)))
    // 上下只留一点点余量：格子吃满可用高度，第一行才不会离搜索框太远
    let usableHeight = max(240, size.height - 24)
    let cellHeight = max(88, min(180, (usableHeight - CGFloat(rows - 1) * vSpacing) / CGFloat(rows)))
    return GridMetrics(
        cols: cols,
        rows: rows,
        cellWidth: cellWidth,
        cellHeight: cellHeight,
        hSpacing: hSpacing,
        vSpacing: vSpacing
    )
}

// MARK: - 文本样式

func lpAttributes(
    fontSize: CGFloat,
    weight: NSFont.Weight = .regular,
    color: NSColor = .white,
    shadowed: Bool = true
) -> [NSAttributedString.Key: Any] {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    paragraph.lineBreakMode = .byWordWrapping

    var attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: fontSize, weight: weight),
        .foregroundColor: color,
        .paragraphStyle: paragraph
    ]
    if shadowed {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.6)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: 1)
        attributes[.shadow] = shadow
    }
    return attributes
}

// MARK: - 翻转坐标系容器

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - 单个图标

final class IconItemView: NSView {
    let slot: Slot
    let gridIndex: Int
    let title: String
    private(set) var icon: NSImage
    let iconSize: CGFloat
    let dragEnabled: Bool
    let showsLabels: Bool

    var isSelected = false { didSet { updateHighlight() } }
    var isDropTarget = false { didSet { updateHighlight() } }

    var onClick: (() -> Void)?
    var onDragUpdate: ((NSPoint) -> Void)?
    var onDrop: ((NSPoint) -> Void)?
    var onDragCancel: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?

    private var isHovering = false { didSet { updateHighlight() } }
    /// 网格被冻结（文件夹开着或正在收）时，图标既不响应按下也不响应拖动
    private var isBlocked: Bool { (superview as? IconGridView)?.blocksHover ?? false }
    private var trackingAreaRef: NSTrackingArea?
    private var dragStarted = false
    /// 这次抬起是否有配对的按下；没有就说明按下被别处吃掉了（比如正在收的文件夹面板）
    private var mouseDownSeen = false
    /// 本次拖拽的最大位移：手抖超过 7pt 会起拖（出幽灵），
    /// 但如果到松手都没走出 10pt，就该按「点一下」处理，不然点图标常常打不开
    private var dragTravel: CGFloat = 0
    /// 已经点开（正在播确认动画），避免连点重复启动
    private var isOpening = false
    private var mouseDownPoint = NSPoint.zero
    private var ghostWindow: NSWindow?

    private let highlightView = PassthroughView()
    private let iconView = PassthroughImageView()
    /// 文件夹瓦片底下垫的系统玻璃（App 图标是不透明方块，不需要）
    private var folderGlass: NSView?
    private let labelField: NSTextField = PassthroughLabel(labelWithString: "")
    /// 未读角标（Dock 上有红点数字时才出现）
    private var badgeView: IconBadgeView?

    /// 使用 AppKit 默认（非翻转）坐标系，图标与文字交给原生子视图绘制
    override var isFlipped: Bool { false }

    init(slot: Slot, index: Int, title: String, icon: NSImage, iconSize: CGFloat,
         dragEnabled: Bool, labelColor: NSColor, haloColor: NSColor, showsLabels: Bool) {
        self.slot = slot
        self.gridIndex = index
        self.title = title
        self.icon = icon
        self.iconSize = iconSize
        self.dragEnabled = dragEnabled
        self.showsLabels = showsLabels
        super.init(frame: .zero)

        wantsLayer = true

        highlightView.wantsLayer = true
        highlightView.layer?.cornerCurve = .continuous
        highlightView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(highlightView)

        iconView.image = icon
        iconView.wantsLayer = true
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.animates = false
        addSubview(iconView)

        if case .folder = slot, LiquidGlass.isAvailable {
            let g = LiquidGlass.make(frame: iconView.frame, radius: 20)
            addSubview(g, positioned: .below, relativeTo: iconView)
            folderGlass = g
            GlassTuning.register(g, .folderTile)
        }

        if showsLabels {
            labelField.stringValue = title
            labelField.alignment = .center
            labelField.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            labelField.textColor = labelColor
            labelField.maximumNumberOfLines = 2
            labelField.lineBreakMode = .byTruncatingTail
            labelField.cell?.wraps = true
            labelField.cell?.isScrollable = false
            labelField.isEditable = false
            labelField.isBordered = false
            labelField.drawsBackground = false
            labelField.refusesFirstResponder = true
            let halo = NSShadow()
            halo.shadowColor = haloColor
            halo.shadowBlurRadius = 4
            halo.shadowOffset = NSSize(width: 0, height: 0)
            labelField.shadow = halo
            addSubview(labelField)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 后台图标到位后换上真图（别重建整格，只换一张图）
    func setIcon(_ image: NSImage) {
        guard image !== icon else { return }
        icon = image
        iconView.image = image
    }

    // MARK: 未读角标

    /// 普通 App 取自己的角标；文件夹把内部未读数汇总显示，
    /// 不然带角标的 App 全收进文件夹后主面板一个红点都看不到。
    private var badgeText: String? {
        switch slot {
        case .app(let path): return DockBadgeCenter.shared.badge(for: path)
        case .folder(let folder): return DockBadgeCenter.shared.totalBadge(for: folder.apps)
        }
    }

    /// 按当前角标数据刷新（开关关掉或数值清空时移除）
    func refreshBadge() {
        guard let text = badgeText else {
            badgeView?.removeFromSuperview()
            badgeView = nil
            return
        }
        let view = badgeView ?? {
            let v = IconBadgeView()
            addSubview(v)
            badgeView = v
            return v
        }()
        view.text = text
        layoutBadge(iconSide: iconView.frame.width)
    }

    var debugBadgeDescription: String {
        guard let v = badgeView else { return "none" }
        return "\(v.text) frame=\(v.frame) icon=\(iconView.frame)"
    }

    var debugBadgeView: IconBadgeView? { badgeView }

    private func layoutBadge(iconSide: CGFloat) {
        guard let view = badgeView, !view.text.isEmpty else { return }
        let size = IconBadgeView.size(for: view.text, iconSide: iconSide)
        // 圆心压在图标右上角往内一点，和 Dock 上的角标同一个位置口径
        let centerX = iconView.frame.maxX - iconSide * IconBadgeView.insetRightRatio
        let centerY = iconView.frame.maxY - iconSide * IconBadgeView.insetTopRatio
        view.frame = NSRect(x: centerX - size.width / 2,
                            y: centerY - size.height / 2,
                            width: size.width,
                            height: size.height)
        view.needsDisplay = true
    }

    /// 点开 app 的「确认」动画：图标先弹一下再定格，随后启动台才收起。
    /// 没有这一下，点完就立刻关窗，会让人怀疑到底点没点中。
    /// 被「吸」进文件夹、或者从文件夹里「吐」出来落地时的回弹
    func playBounce(peak: CGFloat = 1.16) {
        guard let layer = iconView.layer else { return }
        let spring = CASpringAnimation(keyPath: "transform.scale")
        spring.fromValue = peak
        spring.toValue = 1.0
        spring.mass = 0.7
        spring.stiffness = 260
        spring.damping = 14
        spring.initialVelocity = 0
        spring.duration = min(spring.settlingDuration, 0.55)
        spring.fillMode = .forwards
        spring.isRemovedOnCompletion = true
        layer.add(spring, forKey: "bounce")
    }

    /// 以自身中心为基点缩放（AppKit 的 backing layer anchorPoint 未必是中心，按真实值算）
    private static func centeredScale(_ scale: CGFloat, in bounds: CGRect, anchor: CGPoint) -> CATransform3D {
        let ax = anchor.x * bounds.width
        let ay = anchor.y * bounds.height
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, ax, ay, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -ax, -ay, 0)
        return t
    }

    private static func staggerStart(rise: CGFloat, scale: CGFloat, layer: CALayer) -> CATransform3D {
        staggerFrame(offsetY: -rise, scale: scale, layer: layer)
    }

    /// 位移（正值向上）+ 以自身中心缩放，给关键帧动画拼每一帧用
    private static func staggerFrame(offsetY: CGFloat, scale: CGFloat, layer: CALayer) -> CATransform3D {
        CATransform3DConcat(
            CATransform3DMakeTranslation(0, offsetY, 0),
            centeredScale(scale, in: layer.bounds, anchor: layer.anchorPoint)
        )
    }

    /// 把整格（图标 + 名字）压到「还没出现」的样子：略小、略低、全透明
    func prepareStaggerAppearance(rise: CGFloat = 16, scale: CGFloat = 0.82) {
        guard let layer = self.layer else { return }
        layer.removeAnimation(forKey: "staggerIn")
        layer.removeAnimation(forKey: "staggerInFade")
        layer.removeAnimation(forKey: "staggerOut")
        layer.removeAnimation(forKey: "staggerOutFade")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = IconItemView.staggerStart(rise: rise, scale: scale, layer: layer)
        layer.opacity = 0
        CATransaction.commit()
    }

    /// 兜底：不管动画有没有跑完，把整格钉回「正常可见」
    func forceStaggerSettled() {
        guard let layer = self.layer else { return }
        layer.removeAnimation(forKey: "staggerIn")
        layer.removeAnimation(forKey: "staggerInFade")
        layer.removeAnimation(forKey: "staggerOut")
        layer.removeAnimation(forKey: "staggerOutFade")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.opacity = 1
        CATransaction.commit()
    }

    /// 登场：从 prepareStaggerAppearance 的样子平滑放大回原位，一路单调收，不回弹
    func playStaggerIn(delay: TimeInterval, duration: TimeInterval = 0.30, rise: CGFloat = 16, scale: CGFloat = 0.82) {
        guard let layer = self.layer else { return }
        let from = IconItemView.staggerFrame(offsetY: -rise, scale: scale, layer: layer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.opacity = 1
        CATransaction.commit()

        let begin = CACurrentMediaTime() + delay
        let move = CABasicAnimation(keyPath: "transform")
        move.fromValue = NSValue(caTransform3D: from)
        move.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        move.duration = duration
        move.beginTime = begin
        move.fillMode = .backwards
        // 减速到位：前段快、后段稳，曲线单调不回头
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 0.84, 0.28, 1.0)
        layer.add(move, forKey: "staggerIn")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = min(duration, 0.18)
        fade.beginTime = begin
        fade.fillMode = .backwards
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: "staggerInFade")
    }

    /// 收场：整层跟窗口同一节奏地轻微内缩——不额外淡、不位移、不交错，
    /// 透明度交给窗口统一做，免得「图标先没、面板还在」看起来一顿一顿
    func playStaggerOut(delay: TimeInterval = 0, duration: TimeInterval = 0.17, scale: CGFloat = 0.94) {
        guard let layer = self.layer else { return }
        layer.removeAnimation(forKey: "staggerIn")
        layer.removeAnimation(forKey: "staggerInFade")
        let to = IconItemView.centeredScale(scale, in: layer.bounds, anchor: layer.anchorPoint)
        let begin = CACurrentMediaTime() + delay
        let move = CABasicAnimation(keyPath: "transform")
        move.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        move.toValue = NSValue(caTransform3D: to)
        move.duration = duration
        move.beginTime = begin
        move.fillMode = .forwards
        move.isRemovedOnCompletion = false
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0, 0.45, 1.0)
        layer.add(move, forKey: "staggerOut")
    }

    /// 从文件夹里拎出来后落进格子的收尾：小小一段放大，不要回弹
    func playSettleIn() {
        guard let layer = iconView.layer else { return }
        let from = IconItemView.centeredScale(0.92, in: layer.bounds, anchor: layer.anchorPoint)
        let to = IconItemView.centeredScale(1.0, in: layer.bounds, anchor: layer.anchorPoint)
        layer.transform = to
        let move = CABasicAnimation(keyPath: "transform")
        move.fromValue = NSValue(caTransform3D: from)
        move.toValue = NSValue(caTransform3D: to)
        move.duration = 0.18
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.5, 0.3, 1.0)
        layer.add(move, forKey: "settleIn")
    }

    func playOpenConfirmation(completion: @escaping () -> Void) {
        guard !isOpening else { return }
        isOpening = true
        guard let layer = iconView.layer else {
            completion()
            return
        }
        let pop = CAKeyframeAnimation(keyPath: "transform.scale")
        pop.values = [1.0, 1.18, 1.10]
        pop.keyTimes = [0, 0.55, 1]
        pop.duration = 0.18
        pop.timingFunctions = [
            CAMediaTimingFunction(controlPoints: 0.16, 0.9, 0.24, 1.0),
            CAMediaTimingFunction(controlPoints: 0.35, 0, 0.75, 1.0)
        ]
        pop.fillMode = .forwards
        pop.isRemovedOnCompletion = false
        layer.add(pop, forKey: "openPop")

        // 图标签一起抬一点亮度，像系统那样「被按下并确认」
        let lift = CAKeyframeAnimation(keyPath: "opacity")
        lift.values = [1.0, 0.86, 1.0]
        lift.keyTimes = [0, 0.5, 1]
        lift.duration = 0.18
        lift.fillMode = .forwards
        lift.isRemovedOnCompletion = false
        layer.add(lift, forKey: "openLift")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) {
            completion()
        }
    }

    /// 仅用于验证：看看图标图层上挂了哪些动画
    func iconViewDebugAnimationKeys() -> [String] {
        iconView.layer?.animationKeys() ?? []
    }

    func resetOpeningState() {
        isOpening = false
        iconView.layer?.removeAnimation(forKey: "openPop")
        iconView.layer?.removeAnimation(forKey: "openLift")
    }

    // MARK: 布局

    /// 仅自测用：图标图案中心（换算到父视图坐标），用来模拟「点在图案上」
    var iconFrameForDebug: NSRect { iconView.frame }
    var debugIconCenter: NSPoint {
        iconView.convert(NSPoint(x: iconView.bounds.midX, y: iconView.bounds.midY), to: superview)
    }

    override func layout() {
        let t0 = CACurrentMediaTime()
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let labelHeight: CGFloat = showsLabels ? 26 : 0
        let gap: CGFloat = 2
        let boxSide = max(40, min(iconSize * 1.18, h - labelHeight - gap))
        let side = min(iconSize, boxSide * 0.92)

        highlightView.frame = NSRect(x: (w - boxSide) / 2, y: h - boxSide, width: boxSide, height: boxSide)
        highlightView.layer?.cornerRadius = side * 0.2237

        iconView.frame = NSRect(
            x: (w - side) / 2,
            y: h - boxSide + (boxSide - side) / 2,
            width: side,
            height: side
        )

        if let folderGlass {
            folderGlass.frame = iconView.frame
            if #available(macOS 26.0, *), let g = folderGlass as? NSGlassEffectView {
                g.cornerRadius = side * 0.2237
            }
        }

        if showsLabels {
            labelField.frame = NSRect(x: 2, y: 0, width: w - 4, height: labelHeight)
        }

        layoutBadge(iconSide: side)

        Perf.add("iconItemLayout", (CACurrentMediaTime() - t0) * 1000)
        if ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" {
            let tag = (superview as? IconGridView) != nil ? "grid" : "icon"
            FileHandle.standardError.write("[LPI] \(tag) cell=\(w)x\(h) iconSize=\(iconSize) box=\(boxSide) side=\(side) labels=\(showsLabels)\n".data(using: .utf8)!)
        }
    }

    /// 拖动悬停在该图标正中：松手就会合成（或并入）文件夹，给一个明确的白色环提示
    var combineTarget: Bool = false {
        didSet { if combineTarget != oldValue { updateHighlight() } }
    }

    private func updateHighlight() {
        // 拖拽压在别的图标上时不再画白色方块/白框（用户明确不要），
        // 目标图标自己轻轻放大一点就够表达了
        highlightView.layer?.borderWidth = 0
        highlightView.layer?.borderColor = NSColor.clear.cgColor
        let alpha: CGFloat = isSelected ? 0.14 : 0.0
        highlightView.layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
        if combineTarget != isLiftedForCombine {
            isLiftedForCombine = combineTarget
            setIconScale(combineTarget ? 1.06 : 1.0, animated: true)
        }
    }

    private var isLiftedForCombine = false

    private func setIconScale(_ scale: CGFloat, animated: Bool) {
        iconView.wantsLayer = true
        guard let layer = iconView.layer else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.14 : 0)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        layer.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()
    }

    /// 悬停时让图标轻轻晃一下，代替原来的黑框反馈
    private func playHoverWiggle() {
        guard !dragStarted, !isBlocked else { return }
        iconView.wantsLayer = true
        guard let layer = iconView.layer else { return }
        layer.removeAnimation(forKey: "hoverWiggle")

        func tf(_ degrees: CGFloat, _ scale: CGFloat) -> CATransform3D {
            let rotate = CATransform3DMakeRotation(degrees * .pi / 180, 0, 0, 1)
            return CATransform3DConcat(rotate, CATransform3DMakeScale(scale, scale, 1))
        }

        let anim = CAKeyframeAnimation(keyPath: "transform")
        anim.values = [
            tf(0, 1.0),
            tf(-1.6, 1.025),
            tf(1.5, 1.03),
            tf(-1.0, 1.02),
            tf(0.5, 1.01),
            tf(0, 1.0)
        ]
        anim.keyTimes = [0, 0.20, 0.46, 0.68, 0.86, 1]
        anim.duration = 0.72
        anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.45, 0.25, 1.0)
        anim.isRemovedOnCompletion = true
        layer.add(anim, forKey: "hoverWiggle")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        if let grid = superview as? IconGridView, grid.blocksHover { isHovering = false; return }
        isHovering = true
        playHoverWiggle()
    }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    // MARK: 鼠标

    /// 首次点击（窗口还没激活时）也要认，否则「点图标没反应」
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard !isBlocked else { mouseDownSeen = false; return }
        let local = convert(event.locationInWindow, from: nil)
        // 点击只认图标本体（留 4pt 容差）：格子比图标大得多，
        // 以前点到名字或格子的空隙也会把 App 打开，手感像"范围太大"
        // 转成图标自己的坐标再判断，避开翻转坐标系的坑；
        // 图标视图比可见图形多出约 6pt 透明留白，再往里收一点才是"图标本体"
        let inIcon = iconView.convert(local, from: self)
        if ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" {
            lpLog("iconHitTest \(title) inIcon=\(inIcon) bounds=\(iconView.bounds)")
        }
        guard iconView.bounds.insetBy(dx: 6, dy: 6).contains(inIcon) else {
            mouseDownSeen = false
            return
        }
        mouseDownPoint = local
        dragStarted = false
        dragTravel = 0
        mouseDownSeen = true
        lpLog("iconDown \(title)")
    }

    override func mouseDragged(with event: NSEvent) {
        // 没有配对按下、或网格被冻结时绝不生成拖拽幽灵，否则会留下一个漂浮的图标窗口
        guard dragEnabled, mouseDownSeen, !isBlocked else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        dragTravel = max(dragTravel, hypot(localPoint.x - mouseDownPoint.x, localPoint.y - mouseDownPoint.y))
        if !dragStarted {
            let distance = hypot(localPoint.x - mouseDownPoint.x, localPoint.y - mouseDownPoint.y)
            // 起拖门槛 7pt：手指/鼠标轻微抖动不该把图标拽起来（原来 4pt 太灵）
            guard distance > 12 else { return }
            dragStarted = true
            showGhost()
        }
        let screen = NSEvent.mouseLocation
        let half = max(12, ghostSide) / 2
        ghostWindow?.setFrameOrigin(NSPoint(x: screen.x - half, y: screen.y - half))
        onDragUpdate?(event.locationInWindow)
    }

    override func mouseUp(with event: NSEvent) {
        let hadPress = mouseDownSeen
        lpLog("iconUp \(title) hadPress=\(hadPress) drag=\(dragStarted) blocked=\(isBlocked)")
        mouseDownSeen = false
        if isBlocked {
            if dragStarted { hideGhost() }
            dragStarted = false
            return
        }
        if dragStarted {
            hideGhost()
            dragStarted = false
            // 起拖了但其实几乎没动（手抖）：当作普通点击，别让「点图标」变成「拖了一下什么都没发生」
            let localPoint = convert(event.locationInWindow, from: nil)
            let travel = max(dragTravel, hypot(localPoint.x - mouseDownPoint.x, localPoint.y - mouseDownPoint.y))
            dragTravel = 0
            if travel < 18, hadPress {
                lpLog("iconTapAfterTinyDrag \(title) travel=\(travel)")
                onClick?()
                return
            }
            onDrop?(event.locationInWindow)
            return
        }
        // 没有配对按下 = 这只是一次落在图标上的「抬起」，不当作点击
        guard hadPress else { return }
        onClick?()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !isBlocked, let menu = menuProvider?() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    /// 一下子把这颗图标的状态清干净：幽灵窗口、按下标记、悬停高亮与晃动动画
    func cancelInteraction() {
        hideGhost()
        dragStarted = false
        mouseDownSeen = false
        isHovering = false
        combineTarget = false
        iconView.layer?.removeAnimation(forKey: "hoverWiggle")
    }

    /// 正在拖（幽灵已升起）
    var isDraggingActive: Bool { dragStarted }

    /// 自测：不靠鼠标，直接触发点击回调
    func debugFireClick() { onClick?() }

    /// 仅用于验证：不靠真实鼠标，直接把拖拽状态拉起来
    func debugStartDrag() {
        dragStarted = true
        mouseDownSeen = true
        showGhost()
    }

    /// 翻页交接：把自己的幽灵收掉、清掉拖拽状态，
    /// 后续的 mouseDragged / mouseUp 由窗口级监视器接管（这颗图标不再吃事件）
    func endDragForHandover() {
        hideGhost()
        dragStarted = false
        mouseDownSeen = false
        isHovering = false
        combineTarget = false
        iconView.layer?.removeAnimation(forKey: "hoverWiggle")
    }

    /// 视图被重建或移出窗口时，别把幽灵窗口留在桌面上
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hideGhost()
            dragStarted = false
            mouseDownSeen = false
        }
    }

    // MARK: 拖拽幽灵

    /// 文件夹瓦片的图：有系统玻璃时把自绘白底降到 0，材质由玻璃负责
    static func folderImage(apps: [String], folderID: UUID) -> NSImage {
        let glassy = LiquidGlass.isAvailable
        return IconStore.shared.folderIcon(apps: apps, folderID: folderID,
                                          plateAlpha: glassy ? 0.0 : 0.20,
                                          strokeAlpha: glassy ? 0.0 : 0.18)
    }

    /// 屏幕上真正看得见的图标边长（iconSize 是格子尺寸，比它大不少）
    var glyphSide: CGFloat { iconView.frame.width }

    /// 幽灵窗口的边长，和可见图标一样大，跟手时才不会突然变大
    private var ghostSide: CGFloat = 0

    private func showGhost() {
        // 只有文件夹瓦片是半透明的，垫玻璃才看得见；原生 App 图标是不透明方块，垫了反而露边
        var ghostImage = icon
        var folderGlass = false
        if case .folder(let folder) = slot {
            folderGlass = true
            // 白底几乎去掉，材质交给系统玻璃（NSGlassEffectView），只把缩略图标放上去
            ghostImage = IconStore.shared.folderIcon(apps: folder.apps, folderID: folder.id, plateAlpha: 0.0, strokeAlpha: 0.0)
        }
        let side = max(24, glyphSide)
        ghostSide = side
        let panel = DragGhost.makeWindow(icon: ghostImage, side: side, glass: folderGlass)

        let screen = NSEvent.mouseLocation
        panel.setFrameOrigin(NSPoint(x: screen.x - side / 2, y: screen.y - side / 2))
        panel.orderFront(nil)
        ghostWindow = panel
    }

    private func hideGhost() {
        ghostWindow?.orderOut(nil)
        ghostWindow = nil
    }
}

// MARK: - 图标网格

final class IconGridView: NSView {
    /// 文件夹内页打开时，主面板的格子连悬停高亮都不给
    var blocksHover = false {
        didSet {
            guard blocksHover != oldValue else { return }
            if blocksHover { cancelAllInteractions() }
        }
    }
    /// 空白处（没有落在图标上）的右键菜单
    var blankMenuProvider: (() -> NSMenu?)?

    private let model: AppModel
    private var metrics: GridMetrics
    private var iconSize: CGFloat
    private let supportsDrag: Bool

    var labelColor: NSColor = NSColor.black.withAlphaComponent(0.88)
    var haloColor: NSColor = NSColor.white.withAlphaComponent(0.92)
    var showsLabels: Bool = true
    /// 内页（文件夹里）没有"合成文件夹"这回事，命中图标也只当普通插入位
    var allowsCombine: Bool = true

    private var slots: [Slot] = []
    private var startIndexValue: Int = 0
    private var itemViews: [IconItemView] = []
    private var highlightedSlotID: String?
    /// 拖动中的插入缝隙：右侧的图标整体让开一格（iOS 那种让位动画）
    private var previewGap: Int?
    /// 缝隙变更的去抖任务：指针滑过好几格时只认最后停住的那一格
    private var pendingGapWork: DispatchWorkItem?
    private var pendingGapValue: Int?

    var onOpen: ((Slot) -> Void)?
    var onDropSlot: ((String, Int, Bool) -> Void)?
    var onMenu: ((Slot) -> NSMenu?)?
    /// 拖拽落点外部处理：传入被拖条目与窗口坐标（文件夹面板用来判断是否拖到面板之外）
    var onDropOutside: ((Slot, NSPoint) -> Bool)?
    /// 拖拽过程中的位置推送：主面板用它判断"贴着边缘停留"要不要翻页
    var onDragMove: ((Slot, NSPoint) -> Void)?

    init(model: AppModel, metrics: GridMetrics, iconSize: CGFloat, supportsDrag: Bool) {
        self.model = model
        self.metrics = metrics
        self.iconSize = iconSize
        self.supportsDrag = supportsDrag
        super.init(frame: NSRect(x: 0, y: 0, width: metrics.gridWidth, height: metrics.gridHeight))
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func configure(slots: [Slot], startIndex: Int) {
        self.slots = slots
        self.startIndexValue = startIndex
        rebuild()
    }

    /// 后台图标陆续到位：只换图，不重建格子
    func refreshIcons() {
        for item in itemViews {
            switch item.slot {
            case .app(let path):
                if let image = IconStore.shared.cachedIcon(for: path) {
                    item.setIcon(image)
                }
            case .folder(let folder):
                item.setIcon(IconItemView.folderImage(apps: folder.apps, folderID: folder.id))
            }
        }
    }

    /// 当前正在拖的那颗图标对应的 app 路径（不依赖拖拽回调是否到达，兜底用）
    var activeDragPath: String? {
        for (i, v) in itemViews.enumerated() where v.isDraggingActive {
            if slots.indices.contains(i), case .app(let p) = slots[i] { return p }
        }
        return nil
    }

    /// 全部图标视图（登场/收场的交错动画要用，按格子顺序）
    var allItemViews: [IconItemView] { itemViews }

    /// 角标数据变了：只更新红点，不重建网格
    func refreshBadges() {
        for item in itemViews { item.refreshBadge() }
    }

    /// 按 slot 找到对应的图标视图（点开的确认动画要用）
    func itemView(forSlotID id: String) -> IconItemView? {
        guard let index = slots.firstIndex(where: { $0.id == id }) else { return nil }
        return itemViews.indices.contains(index) ? itemViews[index] : nil
    }

    func cancelAllInteractions() {
        for view in itemViews { view.cancelInteraction() }
    }

    func setSelectedIndex(_ index: Int?) {
        for view in itemViews { view.isSelected = false }
        if let index, slots.indices.contains(index) {
            itemViews[index].isSelected = true
        }
    }

    private func rebuild() {
        itemViews.forEach { $0.removeFromSuperview() }
        itemViews.removeAll()

        frame = NSRect(x: frame.origin.x, y: frame.origin.y, width: metrics.gridWidth, height: metrics.gridHeight)

        for (index, slot) in slots.enumerated() {
            let title: String
            let image: NSImage
            switch slot {
            case .app(let path):
                title = model.info(for: path)?.name ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                image = IconStore.shared.icon(for: path)
            case .folder(let folder):
                title = folder.name
                image = IconItemView.folderImage(apps: folder.apps, folderID: folder.id)
            }

            let item = IconItemView(
                slot: slot,
                index: index,
                title: title,
                icon: image,
                iconSize: iconSize,
                dragEnabled: supportsDrag,
                labelColor: labelColor,
                haloColor: haloColor,
                showsLabels: showsLabels
            )
            item.frame = metrics.cellRect(at: index)
            item.refreshBadge()

            item.onClick = { [weak self] in self?.onOpen?(slot) }
            item.onDragUpdate = { [weak self] point in
                self?.onDragMove?(slot, point)
                self?.handleDragUpdate(point, sourceID: slot.id, sourceIndex: index)
            }
            item.onDrop = { [weak self] point in
                self?.handleDrop(point, sourceID: slot.id, sourceIndex: index)
            }
            item.onDragCancel = { [weak self] in self?.clearHighlight() }
            item.menuProvider = { [weak self] in self?.onMenu?(slot) }

            addSubview(item)
            itemViews.append(item)
        }
    }

    /// 仅用于离屏预览：把第 index 个图标画成"松手合成文件夹"的提示状态
    func debugMarkCombine(index: Int) {
        guard itemViews.indices.contains(index) else { return }
        itemViews[index].isDropTarget = true
        itemViews[index].combineTarget = true
    }

    // MARK: 拖拽落点

    /// 指针落在哪一格的第几道缝：单元格前半段插在它之前，后半段插在它之后
    private func gapIndex(for windowPoint: NSPoint) -> Int {
        let local = convert(windowPoint, from: nil)
        let cols = max(1, metrics.cols)
        let rows = max(1, metrics.rows)
        let col = min(cols, max(0, Int(local.x / max(1, metrics.cellWidth + metrics.hSpacing))))
        let row = min(rows - 1, max(0, Int(local.y / max(1, metrics.cellHeight + metrics.vSpacing))))
        let cell = metrics.cellRect(at: row * cols + min(cols - 1, col))
        // 回滞：越过格心还不够，得再往里走 22% 才算「换缝」。
        // 否则指针在格心附近轻微抖动，整排图标就会反复让位（就是「灵敏度太高」的来源）
        let band = metrics.cellWidth * 0.22
        let after = local.x > cell.midX + band
        return min(slots.count, row * cols + col + (after ? 1 : 0))
    }

    /// 把每个图标移到「插入后」应该在的格子上
    private func applyGapPreview(animated: Bool) {
        for (index, view) in itemViews.enumerated() {
            let target: Int
            if let gap = previewGap, index >= gap { target = index + 1 } else { target = index }
            let rect = metrics.cellRect(at: target)
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    // 慢一点、起步柔和一点：整排图标是「滑过去」，不是「弹过去」
                    ctx.duration = 0.38
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.33, 0.02, 0.22, 1.0)
                    view.animator().frame = rect
                }
            } else {
                view.frame = rect
            }
        }
    }

    /// 被拖的是文件夹、落点也是文件夹：两者不能互相吞并，一律按"排序"对待
    private func combineAllowed(sourceID: String, targetLocal: Int) -> Bool {
        guard slots.indices.contains(targetLocal) else { return false }
        if case .folder = slots[targetLocal] {
            if let source = slots.first(where: { $0.id == sourceID }) {
                if case .folder = source { return false }
            }
        }
        return true
    }

    private func handleDragUpdate(_ windowPoint: NSPoint, sourceID: String, sourceIndex: Int) {
        guard let target = targetInfo(for: windowPoint), target.localIndex != sourceIndex else {
            clearHighlight()
            return
        }
        // 压着图标正中 = 要合成/并入文件夹：这时候绝不能让位，
        // 否则文件夹图标会从指针下滑走一格，用户就永远追不上它
        let centerHit = target.centerHit && combineAllowed(sourceID: sourceID, targetLocal: target.localIndex)
        if centerHit {
            pendingGapWork?.cancel()
            pendingGapWork = nil
            pendingGapValue = nil
            if previewGap != nil {
                previewGap = nil
                applyGapPreview(animated: true)
            }
        } else {
            // 实时让位：拖到两格之间时，右侧的图标先空出一格
            // 去抖 70ms：指针扫过几格不会一路乱让，停稳了才让位
            scheduleGapUpdate(gapIndex(for: windowPoint))
        }
        if highlightedSlotID != slots[target.localIndex].id {
            clearHighlight()
            let local = target.localIndex
            if itemViews.indices.contains(local) {
                itemViews[local].isDropTarget = true
            }
            highlightedSlotID = slots[local].id
        }
        // 落在图标正中 = 松手合成文件夹，实时把提示切到"环"
        let local = target.localIndex
        if itemViews.indices.contains(local) {
            itemViews[local].combineTarget = centerHit
        }
    }

    /// 最近一次松手的落点（窗口坐标），外部拿它当飞行动画的起点
    private(set) var lastDropWindowPoint: NSPoint?

    private func handleDrop(_ windowPoint: NSPoint, sourceID: String, sourceIndex: Int) {
        lastDropWindowPoint = windowPoint
        // 交给外部（文件夹面板）判断"拖到面板外 = 移出文件夹"
        if let handler = onDropOutside, let dragged = slots.first(where: { $0.id == sourceID }), handler(dragged, windowPoint) {
            clearHighlight()
            return
        }
        let target = targetInfo(for: windowPoint)
        clearHighlight()
        // 落点是自己：什么都不做
        if let target, target.localIndex == sourceIndex { return }
        var centerHit = target?.centerHit ?? false
        if let target, !combineAllowed(sourceID: sourceID, targetLocal: target.localIndex) {
            // 文件夹拖到文件夹上：不合并，当普通排序落格
            centerHit = false
        }
        commitDrop(sourceID: sourceID, targetLocal: target?.localIndex, centerHit: centerHit)
    }

    /// 统一的落库出口：token 必须是被拖动的那个 slot（之前误传成目标 slot，导致合并/排序全被"起点==终点"拦掉）
    private func commitDrop(sourceID: String, targetLocal: Int?, centerHit: Bool) {
        guard let targetLocal, slots.indices.contains(targetLocal) else {
            onDropSlot?("", -1, false)
            return
        }
        onDropSlot?(sourceID, startIndexValue + targetLocal, centerHit)
    }

    /// 仅用于自测：补一个落点，让吸收动画有起飞坐标
    func debugSetDropPoint(_ point: NSPoint) { lastDropWindowPoint = point }

    /// 仅用于验证：模拟把第 from 个图标拖到第 to 个图标（centerHit = 落在正中）
    func debugSimulateDrop(from: Int, to: Int, centerHit: Bool) {
        guard itemViews.indices.contains(from) else { return }
        commitDrop(sourceID: slots[from].id, targetLocal: to, centerHit: centerHit)
    }

    // MARK: 跨页拖拽（翻页后由 LaunchpadView 的监视器驱动）

    /// 仅用于验证：走一遍真实的松手路径（落点按第 to 格的图标中心算）
    func debugDrop(from: Int, to: Int) {
        guard itemViews.indices.contains(from), slots.indices.contains(to) else { return }
        let cell = metrics.cellRect(at: to)
        let point = convert(NSPoint(x: cell.midX, y: cell.minY + cell.height / 2), to: nil)
        handleDrop(point, sourceID: slots[from].id, sourceIndex: from)
    }

    /// 仅用于验证：落点是否算"面板内"（决定是换位还是拖出）
    func debugPointInside(_ index: Int) -> NSPoint? {
        guard slots.indices.contains(index) else { return nil }
        let cell = metrics.cellRect(at: index)
        return convert(NSPoint(x: cell.midX, y: cell.minY + cell.height / 2), to: nil)
    }

    /// 仅用于验证：拉起第 index 颗图标的拖拽状态
    func debugBeginDrag(index: Int) -> Slot? {
        guard itemViews.indices.contains(index) else { return nil }
        itemViews[index].debugStartDrag()
        return slots[index]
    }

    /// 把正在拖的那颗交出去：返回它的条目、图标与尺寸，同时收掉自己的幽灵与高亮
    func takeOverActiveDrag() -> (slot: Slot, icon: NSImage, size: CGFloat)? {
        guard let item = itemViews.first(where: { $0.isDraggingActive }) else { return nil }
        let info = (item.slot, item.icon, max(24, item.glyphSide))
        item.endDragForHandover()
        clearHighlight()
        return info
    }

    /// 翻页之后继续按「窗口坐标」高亮缝隙（此时没有真实的 mouseDragged）
    func dragHighlight(at windowPoint: NSPoint, sourceID: String) {
        handleDragUpdate(windowPoint, sourceID: sourceID, sourceIndex: -1)
    }

    /// 翻页之后松手：落在图标上就插到那一格，落在空白处就追加到本页末尾
    func dragCommitCrossPage(at windowPoint: NSPoint, sourceID: String, appendIndex: Int) {
        lastDropWindowPoint = windowPoint
        let target = targetInfo(for: windowPoint)
        clearHighlight()
        if let target {
            let centerHit = target.centerHit && combineAllowed(sourceID: sourceID, targetLocal: target.localIndex)
            onDropSlot?(sourceID, startIndexValue + target.localIndex, centerHit)
        } else {
            onDropSlot?(sourceID, appendIndex, false)
        }
    }

    /// 仅用于验证：报告每个格子里"图标命中区"的覆盖率（图标正中 / 图标左上角 / 名称区）
    func debugHitReport() -> String {
        var centerHits = 0, cornerHits = 0, labelHits = 0, total = 0
        for index in slots.indices {
            let cell = metrics.cellRect(at: index)
            let labelHeight: CGFloat = showsLabels ? 26 : 0
            let boxSide = max(40, min(iconSize * 1.18, cell.height - labelHeight - 2))
            let mid = convert(NSPoint(x: cell.midX, y: cell.minY + boxSide / 2), to: nil)
            let corner = convert(NSPoint(x: cell.midX - boxSide / 2 + 8, y: cell.minY + 8), to: nil)
            let label = convert(NSPoint(x: cell.midX, y: cell.maxY - 8), to: nil)
            total += 1
            if targetInfo(for: mid)?.centerHit == true { centerHits += 1 }
            if targetInfo(for: corner)?.centerHit == true { cornerHits += 1 }
            if targetInfo(for: label)?.centerHit == true { labelHits += 1 }
        }
        let box = max(40, min(iconSize * 1.18, metrics.cellHeight - (showsLabels ? 26 : 0) - 2))
        return "hit total=\(total) center=\(centerHits) corner=\(cornerHits) label=\(labelHits) box=\(Int(box)) cell=\(Int(metrics.cellWidth))x\(Int(metrics.cellHeight))"
    }

    /// 外部拖拽（从文件夹里拎出来的幽灵）落在主网格的哪道缝里；
    /// 指针不在网格附近就返回 nil（那样按"追加到末尾"处理）
    func insertIndex(atWindowPoint point: NSPoint) -> Int? {
        let local = convert(point, from: nil)
        guard bounds.insetBy(dx: -30, dy: -30).contains(local) else { return nil }
        return gapIndex(for: point)
    }

    /// 拖拽被中途取消（窗口收起等）：把高亮与缝隙清干净
    func cancelDragState() {
        clearHighlight()
    }

    private func scheduleGapUpdate(_ gap: Int) {
        if gap == previewGap { pendingGapWork?.cancel(); pendingGapWork = nil; pendingGapValue = nil; return }
        if pendingGapWork != nil, pendingGapValue == gap { return }
        pendingGapWork?.cancel()
        pendingGapValue = gap
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.previewGap != gap else { return }
            self.previewGap = gap
            self.pendingGapWork = nil
            self.pendingGapValue = nil
            self.applyGapPreview(animated: true)
        }
        pendingGapWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07, execute: work)
    }

    private func clearHighlight() {
        pendingGapWork?.cancel()
        pendingGapWork = nil
        pendingGapValue = nil
        for view in itemViews {
            view.isDropTarget = false
            view.combineTarget = false
        }
        highlightedSlotID = nil
        if previewGap != nil {
            previewGap = nil
            applyGapPreview(animated: true)
        }
    }

    private func targetInfo(for windowPoint: NSPoint) -> (localIndex: Int, centerHit: Bool)? {
        let local = convert(windowPoint, from: nil)
        guard bounds.contains(local) else { return nil }

        let column = Int(local.x / (metrics.cellWidth + metrics.hSpacing))
        let row = Int(local.y / (metrics.cellHeight + metrics.vSpacing))
        guard column >= 0, column < metrics.cols, row >= 0, row < metrics.rows else { return nil }

        let index = row * metrics.cols + column
        guard slots.indices.contains(index) else { return nil }

        let cell = metrics.cellRect(at: index)
        // 命中区就是图标本体：整个图标都算"正中"（可合成/并入文件夹），名称区不算。
        // 以前只认中间一条 0.34 格宽的窄缝，图标缩小后更难对准，几乎拖不进文件夹
        let labelHeight: CGFloat = showsLabels ? 26 : 0
        let boxSide = max(40, min(iconSize * 1.18, cell.height - labelHeight - 2))
        let inset: CGFloat = boxSide * 0.05
        let iconZone = NSRect(
            x: cell.midX - boxSide / 2 + inset,
            y: cell.minY + inset,
            width: boxSide - inset * 2,
            height: boxSide - inset * 2
        )
        return (index, allowsCombine && iconZone.contains(local))
    }
}

// MARK: - 搜索框

/// 显式声明「不翻转」的容器：NSView 默认就是 false，但写死一份更直观
final class UnflippedView: NSView {
    override var isFlipped: Bool { false }
}

/// 无边框 + 自定义高度时，NSSearchFieldCell 不会给放大镜让出文字缩进
/// （图标直接压在「搜索应用」上）。这里只把放大镜、文字、清除按钮三块矩形钉死，
/// 绘制和交互全部仍走系统实现。
final class AlignedSearchFieldCell: NSSearchFieldCell {
    override func searchButtonRect(forBounds rect: NSRect) -> NSRect {
        let side = SearchBarView.iconSide
        // 文字在 field 里画得比中心线高约 2.75pt（实测），放大镜跟着上移才对得齐
        let y = (rect.height - side) / 2 + SearchBarView.iconNudgeY
        return NSRect(x: SearchBarView.iconInsetX, y: y, width: side, height: side)
    }

    override func cancelButtonRect(forBounds rect: NSRect) -> NSRect {
        let side = min(15, max(11, rect.height - 8))
        return NSRect(x: rect.maxX - 12 - side, y: (rect.height - side) / 2,
                      width: side, height: side)
    }

    override func searchTextRect(forBounds rect: NSRect) -> NSRect {
        let x = SearchBarView.textInsetX
        return NSRect(x: x, y: 0, width: max(20, rect.width - x - 28), height: rect.height)
    }

    /// 占位文字走的是 drawingRect（不是 searchTextRect）：不钉这个，文字会紧贴放大镜
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        let x = SearchBarView.textInsetX
        return NSRect(x: x, y: rect.minY, width: max(20, rect.width - x - 20), height: rect.height)
    }
}

final class SearchBarView: NSView, NSSearchFieldDelegate {
    /// 系统搜索框：放大镜、清除按钮、聚焦行为都交给 AppKit，
    /// 我们只负责外面那层玻璃底，以及把放大镜/文字的矩形钉死。
    let textField = NSSearchField()
    private let glass = GlassEdgeView()
    /// macOS 26+ 的胶囊底：直接用系统液态玻璃
    private var systemGlass: NSView?
    /// 承载 NSSearchField 的「非翻转」容器。
    /// SearchBarView 用的是翻转坐标系（isFlipped = true），直接把系统搜索框塞进来，
    /// 它内部的放大镜按钮会按未翻转的坐标摆放，结果跑到占位文字下面、把文字挤到右边。
    private let fieldHost = UnflippedView()
    /// 搜索框本体高度（AppKit 内部件按这个高度排）
    static var fieldHeight: CGFloat {
        CGFloat(Double(ProcessInfo.processInfo.environment["LP_SEARCH_FIELD_H"] ?? "") ?? 24)
    }
    /// 放大镜左边距 / 图标边长 / 图标与文字的间距：三者写死，图标和文字一定在同一条基线上
    static let iconInsetX: CGFloat = 14
    static let iconSide: CGFloat = 15
    static let iconTextGap: CGFloat = 3
    /// 系统 cell 在这个高度下会把文字画得偏高，往下补一点点才是视觉居中
    static let fieldNudgeY: CGFloat = 2.5
    /// 放大镜要跟着文字一起上移，否则图标比文字低半个字（实测差 2.75pt）
    static let iconNudgeY: CGFloat = -3.25
    static var textInsetX: CGFloat { iconInsetX + iconSide + iconTextGap }

    var onTextChange: ((String) -> Void)?
    var onReturn: (() -> Void)?
    /// 自绘的输入光标（点击搜索框后闪烁），因为搜索框本身不可编辑
    private let caret = NSView()
    private var caretTimer: Timer?
    /// 用户点到搜索条（含玻璃底、放大镜周围）：请求把键盘焦点拿过来
    var onFocus: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) {
        onFocus?()
        super.mouseDown(with: event)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setup() {
        wantsLayer = true
        if LiquidGlass.isAvailable {
            let g = LiquidGlass.make(frame: bounds, radius: 20)
            addSubview(g)
            systemGlass = g
            GlassTuning.register(g, .searchBar)
        } else {
            glass.autoresizingMask = [.width, .height]
            glass.cornerRadius = 20
            glass.scale = 0.55
            glass.fill = NSColor.white.withAlphaComponent(0.26)
            addSubview(glass)
        }

        // 换成自己的 cell：只重写三块矩形的算法，绘制/交互仍然是系统的 NSSearchFieldCell
        let aligned = AlignedSearchFieldCell(textCell: "")
        aligned.placeholderString = "搜索应用"
        textField.cell = aligned

        // 搜索框保持"只读"：只负责显示文字，输入由主面板的键盘监视统一接管，
        // 光标是我们自己画的一根竖线（打开编辑态会把 cell 的排版整体打乱）
        textField.isEditable = false
        textField.isSelectable = false
        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = NSFont.systemFont(ofSize: 15)
        // 边打边搜，不等回车
        textField.sendsSearchStringImmediately = true
        textField.sendsWholeSearchString = false
        textField.controlSize = .regular
        textField.delegate = self
        textField.target = self
        textField.action = #selector(submit)
        addSubview(fieldHost)
        fieldHost.addSubview(textField)

        caret.wantsLayer = true
        caret.layer?.cornerRadius = 1
        caret.isHidden = true
        addSubview(caret)
    }

    func applyTheme(dark: Bool) {
        if let systemGlass {
            // 系统玻璃自带明暗适配，这里只压一点点透明度
            systemGlass.alphaValue = dark ? 0.90 : 0.94
        } else {
            glass.fill = NSColor.white.withAlphaComponent(dark ? 0.20 : 0.26)
            glass.needsDisplay = true
        }
        textField.textColor = dark
            ? NSColor.white.withAlphaComponent(0.96)
            : NSColor.black.withAlphaComponent(0.92)
        textField.placeholderAttributedString = NSAttributedString(
            string: "搜索应用",
            attributes: [
                .foregroundColor: dark
                    ? NSColor.white.withAlphaComponent(0.62)
                    : NSColor.black.withAlphaComponent(0.55),
                .font: NSFont.systemFont(ofSize: 15)
            ]
        )
    }

    var caretFrameForDebug: NSRect { caret.frame }
    var caretHiddenForDebug: Bool { caret.isHidden }
    var fieldHostFrameForDebug: NSRect { fieldHost.frame }

    /// 进入搜索态：显示闪烁光标
    func beginCaret() {
        caret.layer?.backgroundColor = (textField.textColor ?? NSColor.white).cgColor
        caret.alphaValue = 1
        caret.isHidden = false
        positionCaret()
        caretTimer?.invalidate()
        caretTimer = Timer.scheduledTimer(withTimeInterval: 0.53, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.caret.alphaValue = self.caret.alphaValue > 0.5 ? 0 : 1
        }
    }

    /// 退出搜索态：收掉光标
    func endCaret() {
        caretTimer?.invalidate()
        caretTimer = nil
        caret.isHidden = true
    }

    /// 光标跟到文字末尾
    func positionCaret() {
        guard !caret.isHidden else { return }
        let font = textField.font ?? NSFont.systemFont(ofSize: 15)
        let width = (textField.stringValue as NSString).size(withAttributes: [.font: font]).width
        let x = min(bounds.width - 28, SearchBarView.textInsetX + width + 1)
        let h: CGFloat = 17
        caret.frame = NSRect(x: x, y: (bounds.height - h) / 2, width: 2, height: h)
        caret.layer?.backgroundColor = (textField.textColor ?? NSColor.white).cgColor
    }

    override func layout() {
        super.layout()
        if let systemGlass {
            systemGlass.frame = bounds
            if #available(macOS 26.0, *), let g = systemGlass as? NSGlassEffectView {
                g.cornerRadius = bounds.height / 2
            }
        } else {
            glass.frame = bounds
            glass.cornerRadius = bounds.height / 2
            glass.needsDisplay = true
        }
        // 系统搜索框是按 22~24pt 的标准高度画内部件的，撑到胶囊高度上会错位，
        // 所以让它保持标准高度、在胶囊里垂直居中；内部件位置由 AlignedSearchFieldCell 钉死。
        let h = min(bounds.height, SearchBarView.fieldHeight)
        fieldHost.frame = NSRect(x: 0, y: (bounds.height - h) / 2 + SearchBarView.fieldNudgeY,
                                 width: bounds.width, height: h)
        textField.frame = fieldHost.bounds
        positionCaret()
    }

    func controlTextDidChange(_ obj: Notification) {
        onTextChange?(textField.stringValue)
    }

    @objc private func submit() {
        onReturn?()
    }

    func setText(_ text: String) {
        textField.stringValue = text
    }
}

// MARK: - 页码点

/// macOS 没有 UIPageControl 那种现成控件（NSPageControl 是 iOS 的），
/// 所以这里只能自绘；但颜色全部取系统动态色，浅色/深色外观自动跟随。
final class PageDotsView: NSView {
    private(set) var count: Int = 1
    private(set) var current: Int = 0
    private let dotSize: CGFloat = 7
    private let spacing: CGFloat = 11
    var onSelect: ((Int) -> Void)?

    override var isFlipped: Bool { true }

    func update(count: Int, current: Int) {
        self.count = max(1, count)
        self.current = current
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: CGFloat(count) * (dotSize + spacing), height: 18)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let totalWidth = CGFloat(count) * dotSize + CGFloat(count - 1) * spacing
        var x = (bounds.width - totalWidth) / 2
        for index in 0..<count {
            let color: NSColor = index == current
                ? NSColor.labelColor.withAlphaComponent(0.85)
                : NSColor.labelColor.withAlphaComponent(0.28)
            color.setFill()
            NSBezierPath(
                ovalIn: NSRect(x: x, y: (bounds.height - dotSize) / 2, width: dotSize, height: dotSize)
            ).fill()
            x += dotSize + spacing
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let totalWidth = CGFloat(count) * dotSize + CGFloat(count - 1) * spacing
        let startX = (bounds.width - totalWidth) / 2
        for index in 0..<count {
            let rect = NSRect(
                x: startX + CGFloat(index) * (dotSize + spacing) - spacing / 2,
                y: 0,
                width: dotSize + spacing,
                height: bounds.height
            )
            if rect.contains(point) {
                onSelect?(index)
                return
            }
        }
    }
}

// MARK: - 设置面板（搜索框右侧齿轮）

final class SettingsPanelView: NSView {
    var onThemeChange: ((Int) -> Void)?
    var onLabelsChange: ((Bool) -> Void)?
    var onTransparencyChange: ((Double) -> Void)?
    var onFolderTransparencyChange: ((Double) -> Void)?
    var onScrimChange: ((Double) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "外观")
    /// 点「检查」按钮 = 立即检查更新（清单见 UpdateChecker）
    var onCheckUpdate: (() -> Void)?
    /// 需要临时显示的版本提示（检查中 / 已是最新 / 有新版）
    private var versionNote: String?
    private var versionNoteTimer: Timer?
    private let themeCaption = NSTextField(labelWithString: "主题")
    private let themeControl = NSSegmentedControl(labels: ["跟随系统", "浅色", "深色"],
                                                  trackingMode: .selectOne,
                                                  target: nil,
                                                  action: nil)
    private let labelsCaption = NSTextField(labelWithString: "显示应用名称")
    private let labelsSwitch = NSSwitch()
    private let glassCaption = NSTextField(labelWithString: "主面板液态玻璃通透度")
    private let glassSlider = NSSlider(value: 70, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let folderGlassCaption = NSTextField(labelWithString: "文件夹液态玻璃通透度")
    private let folderGlassSlider = NSSlider(value: 70, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let scrimCaption = NSTextField(labelWithString: "主面板遮罩强度")
    private let scrimSlider = NSSlider(value: 50, minValue: 0, maxValue: 100, target: nil, action: nil)
    /// 每一处玻璃一根滑杆
    private var tuningCaptions: [NSTextField] = []
    private var tuningSliders: [NSSlider] = []
    private let hintLabel = NSTextField(labelWithString: "选择后立即生效 · 自动记住")
    /// iCloud 布局同步：一行状态，外部注入取值，面板里每 1.5s 刷一次
    var cloudStatusProvider: (() -> (text: String, ok: Bool))? {
        didSet { refreshCloudStatus() }
    }
    var onCloudToggle: ((Bool) -> Void)?
    /// 设置面板里的「检查更新」一行：左边标题 + 中间状态 + 右边小按钮
    private let updateCaption = NSTextField(labelWithString: "检查更新")
    private let updateStatus = NSTextField(labelWithString: "")
    private let updateButton = NSButton(title: "检查", target: nil, action: nil)
    /// 开机自启：一行标题 + 右开关 + 状态字
    var onLoginToggle: ((Bool) -> Void)?
    private let loginCaption = NSTextField(labelWithString: "开机自动启动")
    private let loginSwitch = NSSwitch()
    private let loginStatus = NSTextField(labelWithString: "—")
    /// 未读角标：一行标题 + 右开关 + 状态字
    var onBadgeToggle: ((Bool) -> Void)?
    private let badgeCaption = NSTextField(labelWithString: "未读角标")
    private let badgeSwitch = NSSwitch()
    private let badgeStatus = NSTextField(labelWithString: "—")
    private let cloudCaption = NSTextField(labelWithString: "iCloud 同步")
    private let cloudSwitch = NSSwitch()
    private let cloudStatus = NSTextField(labelWithString: "—")
    private var cloudTimer: Timer?
    private var cloudIsOK = false
    private var cloudDark = true
    /// 面板底材：macOS 26+ 是系统液态玻璃
    private var systemGlass: NSView?
    /// 玻璃上面那层薄霜：只为了让文字可读，太透会透出一堆图标
    private let glassVeil = NSView()

    override var isFlipped: Bool { true }

    // MARK: 开合动画

    /// 以自身中心为支点做缩放（AppKit 的 backing layer 支点未必在中心，按真实值算）
    private func centeredScale(_ scale: CGFloat, in layer: CALayer) -> CATransform3D {
        let ax = layer.anchorPoint.x * layer.bounds.width
        let ay = layer.anchorPoint.y * layer.bounds.height
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, ax, ay, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -ax, -ay, 0)
        return t
    }

    /// 打开：从 94% 放大到原尺寸 + 淡入，接着齿轮按下去的那一下往上「弹开」
    func playAppear() {
        wantsLayer = true
        guard let layer else { return }
        layer.removeAnimation(forKey: "panelIn")
        layer.removeAnimation(forKey: "panelInFade")
        layer.removeAnimation(forKey: "panelOut")
        layer.removeAnimation(forKey: "panelOutFade")

        let from = centeredScale(0.94, in: layer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 1
        layer.transform = CATransform3DIdentity
        CATransaction.commit()

        let move = CABasicAnimation(keyPath: "transform")
        move.fromValue = NSValue(caTransform3D: from)
        move.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        move.duration = 0.20
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 0.84, 0.20, 1.0)
        layer.add(move, forKey: "panelIn")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.13
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: "panelInFade")
    }

    /// 关闭：缩小 + 淡出，播完再摘视图（以前是直接 remove，硬切）
    func playDisappear(completion: @escaping () -> Void) {
        guard let layer else { completion(); return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let to = centeredScale(0.94, in: layer)
        layer.transform = to
        layer.opacity = 0
        CATransaction.commit()

        let move = CABasicAnimation(keyPath: "transform")
        move.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        move.toValue = NSValue(caTransform3D: to)
        move.duration = 0.14
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.42, 0.0, 0.58, 1.0)
        layer.add(move, forKey: "panelOut")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.12
        layer.add(fade, forKey: "panelOutFade")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { completion() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 面板高度按内容算：基础段 294 + 每根调参滑杆 46，再留给登录项、更新、iCloud 状态和提示行
    private var contentHeight: CGFloat { 294 + CGFloat(tuningSliders.count) * 46 + 34 + 34 + 34 + 34 + 22 }
    override var intrinsicContentSize: NSSize { NSSize(width: 360, height: max(320, contentHeight)) }

    private func setup() {
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.borderWidth = 0.8
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 22
        layer?.shadowOffset = CGSize(width: 0, height: -8)

        systemGlass = LiquidGlass.install(in: self, frame: bounds, radius: 18,
                                          material: .popover, blending: .withinWindow)
        if let g = systemGlass { GlassTuning.register(g, .settingsPanel) }

        glassVeil.wantsLayer = true
        glassVeil.layer?.cornerRadius = 18
        glassVeil.layer?.cornerCurve = .continuous
        glassVeil.layer?.masksToBounds = true
        if systemGlass != nil { addSubview(glassVeil) }

        titleLabel.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        addSubview(titleLabel)

        themeCaption.font = NSFont.systemFont(ofSize: 14.5)
        addSubview(themeCaption)

        themeControl.segmentStyle = .rounded
        themeControl.controlSize = .regular
        themeControl.font = NSFont.systemFont(ofSize: 13.5)
        themeControl.target = self
        themeControl.action = #selector(themeChanged)
        themeControl.selectedSegment = 0
        addSubview(themeControl)

        labelsCaption.font = NSFont.systemFont(ofSize: 14.5)
        addSubview(labelsCaption)

        labelsSwitch.target = self
        labelsSwitch.action = #selector(labelsChanged)
        labelsSwitch.state = .on
        labelsSwitch.controlSize = .regular
        addSubview(labelsSwitch)

        glassCaption.font = NSFont.systemFont(ofSize: 14.5)
        addSubview(glassCaption)

        glassSlider.isContinuous = true
        glassSlider.controlSize = .regular
        glassSlider.target = self
        glassSlider.action = #selector(glassChanged)
        addSubview(glassSlider)

        folderGlassCaption.font = NSFont.systemFont(ofSize: 14.5)
        addSubview(folderGlassCaption)

        folderGlassSlider.isContinuous = true
        folderGlassSlider.controlSize = .regular
        folderGlassSlider.target = self
        folderGlassSlider.action = #selector(folderGlassChanged)
        addSubview(folderGlassSlider)

        scrimCaption.font = NSFont.systemFont(ofSize: 14.5)
        addSubview(scrimCaption)

        scrimSlider.isContinuous = true
        scrimSlider.controlSize = .regular
        scrimSlider.target = self
        scrimSlider.action = #selector(scrimChanged)
        addSubview(scrimSlider)

        // 每处玻璃一根滑杆：folderTile / dragGhost / searchBar / cornerButtons / settingsPanel / promptBox
        for (i, surface) in GlassSurface.allCases.enumerated() {
            let caption = NSTextField(labelWithString: surface.title)
            caption.font = NSFont.systemFont(ofSize: 14.5)
            addSubview(caption)
            let slider = NSSlider(value: GlassTuning.value(surface), minValue: 0, maxValue: 100,
                                  target: self, action: #selector(tuningChanged(_:)))
            slider.isContinuous = true
            slider.controlSize = .regular
            slider.tag = i
            addSubview(slider)
            tuningCaptions.append(caption)
            tuningSliders.append(slider)
        }

        updateCaption.font = NSFont.systemFont(ofSize: 13)
        addSubview(updateCaption)

        loginCaption.font = NSFont.systemFont(ofSize: 13)
        addSubview(loginCaption)

        loginSwitch.target = self
        loginSwitch.action = #selector(loginSwitchChanged)
        loginSwitch.toolTip = "登录后自动打开启动台，热键才能随时用"
        addSubview(loginSwitch)

        loginStatus.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        loginStatus.lineBreakMode = .byTruncatingTail
        addSubview(loginStatus)
        refreshLoginStatus()

        badgeCaption.font = NSFont.systemFont(ofSize: 13)
        addSubview(badgeCaption)

        badgeSwitch.target = self
        badgeSwitch.action = #selector(badgeSwitchChanged)
        badgeSwitch.toolTip = "把 Dock 上的未读数字画到图标右上角，需要「辅助功能」权限"
        addSubview(badgeSwitch)

        badgeStatus.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        badgeStatus.lineBreakMode = .byTruncatingTail
        addSubview(badgeStatus)
        refreshBadgeStatus()

        updateStatus.font = NSFont.systemFont(ofSize: 13)
        updateStatus.lineBreakMode = .byTruncatingTail
        addSubview(updateStatus)

        updateButton.bezelStyle = .rounded
        updateButton.controlSize = .small
        updateButton.font = NSFont.systemFont(ofSize: 12)
        updateButton.target = self
        updateButton.action = #selector(updateTapped)
        updateButton.toolTip = "立即检查有没有新版本"
        addSubview(updateButton)

        hintLabel.font = NSFont.systemFont(ofSize: 13)
        addSubview(hintLabel)

        cloudCaption.font = NSFont.systemFont(ofSize: 13)
        addSubview(cloudCaption)
        // 先把「检查更新」行的状态文字填上当前版本
        setVersionNote(versionNote)

        cloudSwitch.target = self
        cloudSwitch.action = #selector(cloudSwitchChanged)
        cloudSwitch.toolTip = "关掉后只使用本机布局，不读也不写 iCloud"
        addSubview(cloudSwitch)
        cloudStatus.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        cloudStatus.lineBreakMode = .byTruncatingTail
        addSubview(cloudStatus)
        refreshCloudStatus()
        cloudTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refreshCloudStatus()
        }

    }

    override func layout() {
        super.layout()
        systemGlass?.frame = bounds
        glassVeil.frame = bounds
        let inset: CGFloat = 18
        let width = bounds.width - inset * 2
        titleLabel.frame = NSRect(x: inset, y: 14, width: 200, height: 20)

        themeCaption.frame = NSRect(x: inset, y: 46, width: 200, height: 18)
        themeControl.frame = NSRect(x: inset, y: 68, width: width, height: 26)

        labelsCaption.frame = NSRect(x: inset, y: 108, width: width - 60, height: 18)
        labelsSwitch.frame = NSRect(x: bounds.width - inset - 40, y: 105, width: 40, height: 22)

        glassCaption.frame = NSRect(x: inset, y: 138, width: width, height: 18)
        glassSlider.frame = NSRect(x: inset, y: 160, width: width, height: 22)

        folderGlassCaption.frame = NSRect(x: inset, y: 190, width: width, height: 18)
        folderGlassSlider.frame = NSRect(x: inset, y: 212, width: width, height: 22)

        scrimCaption.frame = NSRect(x: inset, y: 242, width: width, height: 18)
        scrimSlider.frame = NSRect(x: inset, y: 264, width: width, height: 22)

        var y: CGFloat = 294
        for i in tuningCaptions.indices {
            tuningCaptions[i].frame = NSRect(x: inset, y: y, width: width, height: 18)
            tuningSliders[i].frame = NSRect(x: inset, y: y + 20, width: width, height: 22)
            y += 46
        }

        // 底部五行：开机自动启动 → 未读角标 → 检查更新 → iCloud 同步状态 → 提示
        loginCaption.frame = NSRect(x: inset, y: y, width: 84, height: 17)
        loginStatus.frame = NSRect(x: inset + 90, y: y, width: width - 90 - 48, height: 17)
        loginSwitch.frame = NSRect(x: bounds.width - inset - 40, y: y - 4, width: 40, height: 22)

        let badgeY = y + 34
        badgeCaption.frame = NSRect(x: inset, y: badgeY, width: 84, height: 17)
        badgeStatus.frame = NSRect(x: inset + 90, y: badgeY, width: width - 90 - 48, height: 17)
        badgeSwitch.frame = NSRect(x: bounds.width - inset - 40, y: badgeY - 4, width: 40, height: 22)

        let updateY = y + 68
        updateCaption.frame = NSRect(x: inset, y: updateY, width: 84, height: 17)
        updateStatus.frame = NSRect(x: inset + 90, y: updateY, width: width - 90 - 64, height: 17)
        updateButton.frame = NSRect(x: bounds.width - inset - 56, y: updateY - 4, width: 56, height: 22)

        let cloudY = y + 102
        cloudCaption.frame = NSRect(x: inset, y: cloudY, width: 84, height: 17)
        cloudSwitch.frame = NSRect(x: bounds.width - inset - 40, y: cloudY - 4, width: 40, height: 22)
        cloudStatus.frame = NSRect(x: inset + 90, y: cloudY, width: width - 90 - 48, height: 17)
        hintLabel.frame = NSRect(x: inset, y: cloudY + 22, width: width, height: 16)
    }

    @objc private func cloudSwitchChanged() {
        onCloudToggle?(cloudSwitch.state == .on)
        refreshCloudStatus()
    }

    // MARK: 开机自动启动

    @objc private func loginSwitchChanged() {
        let want = loginSwitch.state == .on
        onLoginToggle?(want)
        // 以系统真实状态为准：注册被拒时开关要自己弹回去
        loginSwitch.state = LoginItem.isEnabled ? .on : .off
        refreshLoginStatus()
    }

    func refreshLoginStatus() {
        let on = LoginItem.isEnabled
        loginSwitch.state = on ? .on : .off
        loginStatus.stringValue = on ? "已开启" : "未开启"
        loginStatus.textColor = on
            ? NSColor.systemGreen
            : NSColor.secondaryLabelColor
    }

    // MARK: 未读角标

    @objc private func badgeSwitchChanged() {
        onBadgeToggle?(badgeSwitch.state == .on)
        refreshBadgeStatus()
    }

    func refreshBadgeStatus() {
        let on = DockBadgeCenter.isEnabled
        let granted = DockBadgeCenter.hasPermission
        badgeSwitch.state = (on && granted) ? .on : .off
        if !on {
            badgeStatus.stringValue = "未开启"
            badgeStatus.textColor = NSColor.secondaryLabelColor
        } else if !granted {
            badgeStatus.stringValue = "需辅助功能权限"
            badgeStatus.textColor = NSColor.systemOrange
        } else {
            let n = DockBadgeCenter.shared.badges.count
            badgeStatus.stringValue = n > 0 ? "已开启 · \(n) 个" : "已开启"
            badgeStatus.textColor = NSColor.systemGreen
        }
    }

    func setCloudEnabled(_ enabled: Bool) {
        cloudSwitch.state = enabled ? .on : .off
        refreshCloudStatus()
    }

    func setThemeMode(_ mode: Int) {
        themeControl.selectedSegment = max(0, min(2, mode))
    }

    func setShowsLabels(_ value: Bool) {
        labelsSwitch.state = value ? .on : .off
    }

    func setTransparency(_ value: Double) {
        glassSlider.doubleValue = max(0, min(100, value))
    }

    func setFolderTransparency(_ value: Double) {
        folderGlassSlider.doubleValue = max(0, min(100, value))
    }

    func setScrim(_ value: Double) {
        scrimSlider.doubleValue = max(0, min(100, value))
    }

    /// nil 表示恢复成「版本 x.y.z」
    func setVersionNote(_ note: String?) {
        versionNoteTimer?.invalidate()
        versionNoteTimer = nil
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let idleText = short.isEmpty ? "—" : "当前版本 \(short)"
        if let note {
            versionNote = note
            updateStatus.stringValue = note
            updateButton.isEnabled = false
        } else {
            versionNote = nil
            updateStatus.stringValue = idleText
            updateButton.isEnabled = true
        }
    }

    /// 结果提示显示 2.2s 后自动退回版本号本身
    func flashVersionNote(_ note: String) {
        setVersionNote(note)
        versionNoteTimer = Timer.scheduledTimer(withTimeInterval: 2.2, repeats: false) { [weak self] _ in
            self?.setVersionNote(nil)
        }
    }

    @objc private func updateTapped() {
        onCheckUpdate?()
    }

    /// 检查更新的状态文字：平时显示当前版本，检查中/结果由 setVersionNote 带过来
    func setUpdateStatus(_ text: String) {
        updateStatus.stringValue = text
    }

    @objc private func scrimChanged() {
        onScrimChange?(scrimSlider.doubleValue)
    }

    @objc private func glassChanged() {
        onTransparencyChange?(glassSlider.doubleValue)
    }

    @objc private func folderGlassChanged() {
        onFolderTransparencyChange?(folderGlassSlider.doubleValue)
    }

    @objc private func tuningChanged(_ sender: NSSlider) {
        guard GlassSurface.allCases.indices.contains(sender.tag) else { return }
        GlassTuning.set(sender.doubleValue, for: GlassSurface.allCases[sender.tag])
    }

    /// 面板里的标题是 NSTextField（label），它接到点击会沿响应链把事件漏到主面板的图标上，
    /// 于是「面板开着点面板文字」会莫名打开一个 App。这里让文字永远不接点击，点击落在面板自己身上。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit is NSTextField { return self }
        return hit
    }

    func applyTheme(dark: Bool) {
        appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        layer?.backgroundColor = systemGlass != nil
            ? NSColor.clear.cgColor
            : (dark
                ? NSColor(calibratedWhite: 0.15, alpha: 0.93).cgColor
                : NSColor.white.withAlphaComponent(0.95).cgColor)
        if systemGlass != nil {
            // 玻璃本身够透，压一层薄霜把背后的图标糊掉，字才看得清
            glassVeil.layer?.backgroundColor = (dark
                ? NSColor(calibratedWhite: 0.10, alpha: 0.40).cgColor
                : NSColor.white.withAlphaComponent(0.40).cgColor)
        }
        layer?.borderColor = (dark
            ? NSColor.white.withAlphaComponent(0.20)
            : NSColor.white.withAlphaComponent(0.90)).cgColor

        let primary = dark ? NSColor.white.withAlphaComponent(0.98) : NSColor.black.withAlphaComponent(0.92)
        let secondary = dark ? NSColor.white.withAlphaComponent(0.82) : NSColor.black.withAlphaComponent(0.74)
        let faint = dark ? NSColor.white.withAlphaComponent(0.58) : NSColor.black.withAlphaComponent(0.52)
        titleLabel.textColor = primary
        themeCaption.textColor = secondary
        labelsCaption.textColor = secondary
        glassCaption.textColor = secondary
        folderGlassCaption.textColor = secondary
        scrimCaption.textColor = secondary
        updateCaption.textColor = faint
        updateStatus.textColor = faint
        hintLabel.textColor = faint
        cloudDark = dark
        cloudCaption.textColor = faint
        refreshCloudStatus()
    }

    private func refreshCloudStatus() {
        let info: (text: String, ok: Bool) = cloudStatusProvider?() ?? (text: "—", ok: false)
        cloudIsOK = info.ok
        cloudStatus.stringValue = info.text
        // 已同步用绿色，同步中/未启用用橙色，深浅色下都够亮
        cloudStatus.textColor = (info.ok ? NSColor.systemGreen : NSColor.systemOrange)
            .blended(withFraction: cloudDark ? 0.25 : 0.0, of: .white) ?? NSColor.systemGreen
    }

    deinit { cloudTimer?.invalidate() }

    @objc private func themeChanged() {
        onThemeChange?(themeControl.selectedSegment)
    }

    @objc private func labelsChanged() {
        onLabelsChange?(labelsSwitch.state == .on)
    }

}


/// 图标图案、名字只负责画，不接受点击。
/// 它们都是 NSControl 子类：命中的是它们自己，mouseDown 被控件吃掉，
/// 外面的整格视图收不到按下 —— 表现就是「点图标中间/点名字没反应，只有点格子空白才打开」。
final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class PassthroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class PassthroughLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}


/// 齿轮、重启这类图标按钮：按下缩一下，松开弹回，给一个「确实点到了」的反馈。
/// NSButton 的 mouseDown 内部会一直跟踪到抬起，所以按下/松开两段动画正好夹住它。
/// 齿轮/重启这种小按钮：图标用系统 SF Symbol 原生绘制（按屏幕倍率出像素，不糊），
/// 放在独立 CALayer 子层里转圈 —— 走 NSButton.image 的话 AppKit 每次 layout
/// 都会把图层变换重置掉，动画看着像没播。
final class TurnFeedbackButton: NSButton {
    private let iconLayer = CALayer()
    private var symbolName: String?
    private var symbolPointSize: CGFloat = 17
    private var symbolWeight: NSFont.Weight = .medium
    private var iconTint: NSColor = .black
    var turns: CGFloat = 1

    func installSymbol(_ name: String, pointSize: CGFloat = 17, weight: NSFont.Weight = .medium, tint: NSColor) {
        symbolName = name
        symbolPointSize = pointSize
        symbolWeight = weight
        iconTint = tint
        wantsLayer = true
        self.image = nil
        self.title = ""
        guard let layer else { return }
        iconLayer.contentsGravity = .center
        iconLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        if iconLayer.superlayer == nil { layer.addSublayer(iconLayer) }
        layoutIcon()
        refreshSymbol()
    }

    func setIconTint(_ color: NSColor) {
        iconTint = color
        refreshSymbol()
    }

    /// 按屏幕倍率把系统图标画进位图：等价于 AppKit 自己画 SF Symbol 的清晰度
    private func refreshSymbol() {
        guard let name = symbolName else { iconLayer.contents = nil; return }
        let config = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: symbolWeight)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return }
        let scale = window?.backingScaleFactor ?? 2
        let side = max(16, iconLayer.bounds.width)
        let px = Int((side * scale).rounded())
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: px, pixelsHigh: px,
                                         bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = NSSize(width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
        }
        let natural = symbol.size
        let rect = NSRect(x: (side - natural.width) / 2,
                          y: (side - natural.height) / 2,
                          width: natural.width, height: natural.height)
        symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        iconTint.set()
        NSRect(origin: .zero, size: NSSize(width: side, height: side)).fill(using: .sourceAtop)
        NSGraphicsContext.restoreGraphicsState()
        iconLayer.contents = rep.cgImage
        iconLayer.contentsScale = scale
    }

    private func layoutIcon() {
        guard let layer else { return }
        let side = max(10, min(layer.bounds.width, layer.bounds.height) - 8)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconLayer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        iconLayer.position = CGPoint(x: layer.bounds.midX, y: layer.bounds.midY)
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        layoutIcon()
        refreshSymbol()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshSymbol()
    }

    func playTurn() {
        // turns == 0：不转，改做一下「按下去」的缩放回弹（电源这类不该转的图标用这个）
        if turns == 0 {
            let dip = CAKeyframeAnimation(keyPath: "transform.scale")
            dip.values = [1.0, 0.80, 1.0]
            dip.keyTimes = [0, 0.34, 1]
            dip.duration = 0.26
            dip.timingFunction = CAMediaTimingFunction(controlPoints: 0.24, 0.0, 0.2, 1.0)
            iconLayer.removeAnimation(forKey: "turn")
            iconLayer.add(dip, forKey: "turn")
            return
        }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = turns * 2 * CGFloat.pi
        spin.duration = 0.42
        spin.timingFunction = CAMediaTimingFunction(controlPoints: 0.28, 0.0, 0.2, 1.0)
        iconLayer.removeAnimation(forKey: "turn")
        iconLayer.add(spin, forKey: "turn")
    }

    override func mouseDown(with event: NSEvent) {
        playTurn()
        super.mouseDown(with: event)
    }
}

final class PressFeedbackButton: NSButton {
    private func scaleTransform(_ scale: CGFloat, layer: CALayer) -> CATransform3D {
        let ax = layer.anchorPoint.x * layer.bounds.width
        let ay = layer.anchorPoint.y * layer.bounds.height
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, ax, ay, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -ax, -ay, 0)
        return t
    }

    private func animate(to scale: CGFloat, duration: TimeInterval, key: String) {
        wantsLayer = true
        guard let layer else { return }
        let target = scaleTransform(scale, layer: layer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()
        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        anim.toValue = NSValue(caTransform3D: target)
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 0.82, 0.24, 1.0)
        layer.removeAnimation(forKey: key)
        layer.add(anim, forKey: key)
    }

    override func mouseDown(with event: NSEvent) {
        animate(to: 0.88, duration: 0.07, key: "pressIn")
        super.mouseDown(with: event)
        animate(to: 1.0, duration: 0.18, key: "pressOut")
    }
}
