import AppKit
import Foundation

// MARK: - 文件夹面板

/// 文件夹内页：外观与主面板保持一致（同一套毛玻璃 + 玻璃边缘 + 主题 + 透明度）
final class FolderPanelView: NSView, NSTextFieldDelegate {
    private let model: AppModel
    private var folder: FolderRef

    private let dimLayer = CALayer()
    private let shadowHost = FlippedView()
    let panelContainer = FlippedView()
    private let effect = NSVisualEffectView()
    /// 叠在材质上的第二层玻璃，只用来加重模糊
    private let effect2 = NSVisualEffectView()
    private var glassHost: NSView?
    private var usesSystemGlass: Bool { glassHost != nil }

    /// 内页是否走系统液态玻璃。走系统玻璃时那层「把主面板糊掉」的截图完全用不上，
    /// 而整窗截图要一百多毫秒——所以外面据此跳过截图。
    static var systemGlassAvailable: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// 内容指纹：一模一样的面板才能复用（否则宁可重建）
    static func signature(folder: FolderRef, dark: Bool, transparency: Double, blur: Double,
                          showsLabels: Bool, mainIconSize: CGFloat,
                          mainCellWidth: CGFloat, mainCellHeight: CGFloat) -> String {
        let apps = folder.apps.joined(separator: "|")
        return "\(folder.id)|\(folder.name)|\(apps)|\(dark)|\(transparency)|\(blur)|\(showsLabels)|\(Int(mainIconSize))|\(Int(mainCellWidth))x\(Int(mainCellHeight))"
    }
    /// 卡面自己的「窗内背景模糊」：把压在下面的主面板图标糊掉，保证内页可读
    private let innerBlur = NSVisualEffectView()
    private let veil = GlassVeilView()
    private let rim: GlassEdgeView = {
        let v = GlassEdgeView()
        v.showsHairline = false
        v.cornerRadius = LaunchpadView.cardCornerRadius
        return v
    }()
    private let titleField = EditableTitleField()
    private var titleEditCancelled = false
    private let emptyHint = NSTextField(labelWithString: "把应用拖到文件夹图标中央，即可加入这里")
    private var miniGrid: IconGridView?
    /// 只用来做展开/收起动画的包装层：AppKit 会重算 shadowHost 的 frame，
    /// 直接给它加 transform 容易被上层布局覆盖，所以单独套一层
    private let zoomHost = NSView()

    /// 文件夹图标在面板坐标系里的位置：面板据此就近弹出，而不是永远居中
    var anchorPoint: NSPoint?
    /// 文件夹图标所在的矩形（overlay 坐标）：面板从这块矩形长到正中
    var anchorRect: NSRect?
    /// 主面板打开文件夹前的截图，内页拿它做真实模糊
    var backdropImage: NSImage? {
        didSet { blurCacheKey = ""; needsLayout = true }
    }
    private let blurView = NSImageView()
    private var blurCacheKey = ""
    private var blurCacheImage: NSImage?

    /// 面板被复用时，上一轮的收回动画回调不能把我们重新加到窗口上又被摘掉
    private var appearGeneration = 0
    /// 建这块面板时用的内容指纹，收回时按它决定能不能留给下次复用
    var reuseKey = ""
    /// 卡片中心在自身坐标系里的位置：拖出应用时从这里起跳
    var panelCenterInSelf: NSPoint {
        let size = panelSize
        return NSPoint(x: bounds.midX, y: bounds.midY)
    }

    private var dark = false
    private var transparency: Double = 100
    private var blur: Double = 50
    private var showsLabels = true
    /// 主面板图标的实际边长，用来让内页图标做到和它一样大
    private var mainIconSize: CGFloat = 0
    /// 主面板的格子尺寸与间距：内页整个排布节奏都照抄主面板，做到一眼看过去同一个密度
    private var mainCellWidth: CGFloat = 0
    private var mainCellHeight: CGFloat = 0
    /// 与主面板完全相同的格间距
    static let cellHSpacing: CGFloat = 14
    static let cellVSpacing: CGFloat = 12
    /// 内页网格的左侧留白：满 7 列时卡片内左右各 36，少图标时也从这里开始排（左对齐）
    static let gridLeftInset: CGFloat = 36
    /// 上次建格子用的尺寸签名：面板尺寸变了（比如第一次拿到卡片的真实宽高）就重建
    private var gridSignature = ""
    /// 内页正在拖的那颗 app（拖出文件夹靠它：松手可能落在外面的视图上，
    /// 内页的图标收不到 mouseUp，得由窗口级监视器来收尾）
    private var draggingAppPath: String?
    private var pullOutHint: NSTextField?

    var onClose: (() -> Void)?
    var onLaunch: ((String) -> Void)?
    /// 内页右键「卸载应用…」：交给主面板走同一套卸载流程
    var onUninstall: ((String) -> Void)?
    /// 应用被拖到面板外面：参数是应用路径和松手时的窗口坐标
    var onPullOut: ((String, NSPoint) -> Void)?
    /// 指针第一次离开卡片时立刻触发：卡片马上收起，图标交回主面板继续跟手
    var onLiftOut: ((String, NSPoint) -> Void)?
    private var liftedOut = false

    private var columnCount: Int { min(7, max(1, folder.apps.count)) }
    /// 面板宽度跟着卡片走：7 列铺开，格子宽度按可用宽度分配
    private var panelAvailableWidth: CGFloat {
        max(360, (superview?.bounds.width ?? bounds.width) - 72)
    }
    /// 面板内部可用宽度（面板宽度减左右各 36 的留白）。
    /// 以前这里直接拿「面板最大宽度」当内宽算格子，结果 7 列总宽比内宽多出 48pt，
    /// 整块图标向右溢出一截：看起来永远不居中，标题也就对不上图标。
    private var panelInnerWidth: CGFloat {
        max(160, panelAvailableWidth - FolderPanelView.gridLeftInset * 2)
    }
    /// 格子宽度：以主面板为基准（同宽、同间距），只在塞不下时才等比收一点
    private var miniCellWidth: CGFloat {
        let spacing = FolderPanelView.cellHSpacing
        let byPanel = (panelInnerWidth - CGFloat(columnCount - 1) * spacing) / CGFloat(max(1, columnCount))
        let base = mainCellWidth > 0 ? mainCellWidth : byPanel
        return max(96, min(base, byPanel))
    }
    private var panelAvailableHeight: CGFloat {
        max(200, (superview?.bounds.height ?? bounds.height) - 84)
    }
    /// 格子高度：同样以主面板为基准；行多到超出面板时再收，保证整块不出卡
    private var miniCellHeight: CGFloat {
        let spacing = FolderPanelView.cellVSpacing
        let byPanel = (panelAvailableHeight - 84 - 24 - CGFloat(rows - 1) * spacing) / CGFloat(max(1, rows))
        let base = mainCellHeight > 0 ? mainCellHeight : byPanel
        return max(96, min(base, byPanel))
    }
    /// 内页图标尺寸：直接等于主面板图标的实际边长，两边看起来完全一样大
    private var miniIconSize: CGFloat {
        if mainIconSize > 0 { return mainIconSize }
        return max(66, miniCellWidth * 0.62)
    }

    init(model: AppModel, folder: FolderRef, dark: Bool, transparency: Double,
         showsLabels: Bool, mainIconSize: CGFloat = 0,
         mainCellWidth: CGFloat = 0, mainCellHeight: CGFloat = 0) {
        self.model = model
        self.folder = folder
        self.dark = dark
        self.transparency = transparency
        self.showsLabels = showsLabels
        self.mainIconSize = mainIconSize
        self.mainCellWidth = mainCellWidth
        self.mainCellHeight = mainCellHeight
        super.init(frame: .zero)
        setup()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// 面板从「文件夹图标那一块矩形」长到正中：围绕图标中心缩放 + 位移，不碰背景亮度
    /// 注意：AppKit 的 backing layer 的 anchorPoint 不是 (0.5,0.5)，直接给 transform 会围绕左上角缩放，
    /// 所以这里按 layer 的真实 anchorPoint 求出平移，让缩放中心正好落在文件夹图标上。
    private func anchorStartTransform() -> CATransform3D {
        let target = NSRect(origin: .zero, size: shadowHost.frame.size)
        guard target.width > 1, target.height > 1, let layer = zoomHost.layer else {
            return CATransform3DIdentity
        }
        let hostOrigin = zoomHost.frame.origin
        var startRect = NSRect(x: target.midX - 18, y: target.midY - 18, width: 36, height: 36)
        if let rect = anchorRect, rect.width > 1, rect.height > 1 {
            startRect = rect
        } else if let anchor = anchorPoint {
            startRect = NSRect(x: anchor.x - 24, y: anchor.y - 24, width: 48, height: 48)
        }
        let w = target.width
        let h = target.height
        let scale = max(0.05, min(1.0, min(startRect.width / w, startRect.height / h)))

        // 图标中心换算到 layer 内部坐标
        var destX = startRect.midX - hostOrigin.x
        var destY = startRect.midY - hostOrigin.y
        if !layer.isGeometryFlipped { destY = h - destY }

        // 变换 p' = A + s(p - A) + t，其中 A 是 anchorPoint；让面板中心落到 dest
        let anchor = layer.anchorPoint
        let ax = anchor.x * w
        let ay = anchor.y * h
        let tx = destX - ax - scale * (w / 2 - ax)
        let ty = destY - ay - scale * (h / 2 - ay)
        if ProcessInfo.processInfo.environment["LP_ANCHOR_LOG"] == "1" {
            let line = "target=\(target) anchorRect=\(String(describing: anchorRect)) anchorPoint=\(String(describing: anchorPoint)) layerAP=\(layer.anchorPoint) flipped=\(layer.isGeometryFlipped) scale=\(scale) t=(\(tx),\(ty)) dest=(\(destX),\(destY))\n"
            if let d = line.data(using: .utf8) {
                let f = "/tmp/lp_anchor.log"
                if let h = FileHandle(forWritingAtPath: f) { h.seekToEndOfFile(); h.write(d); h.closeFile() }
                else { try? d.write(to: URL(fileURLWithPath: f)) }
            }
        }
        return CATransform3DConcat(
            CATransform3DMakeTranslation(tx, ty, 0),
            CATransform3DMakeScale(scale, scale, 1)
        )
    }

    func appear() {
        appearGeneration += 1
        // 复用时先把上一轮收回动画留下的状态清干净
        layer?.removeAllAnimations()
        zoomHost.layer?.removeAllAnimations()
        dimLayer.removeAllAnimations()
        layoutSubtreeIfNeeded()
        alphaValue = 0

        let start = anchorStartTransform()

        // 节奏对齐系统启动台：面板「唰」地一下从文件夹图标长大，而不是慢慢推过去
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 关键：先真的把起始 transform 写进图层，再补一段回到 identity 的动画。
        // 这样即使动画被系统丢弃，面板也一定是从文件夹那一小块长大的，不会直接整块出现在左上角。
        zoomHost.layer?.transform = start
        let zoom = CABasicAnimation(keyPath: "transform")
        zoom.fromValue = NSValue(caTransform3D: start)
        zoom.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        zoom.duration = 0.30
        // 前段就吃掉大部分行程，收尾极慢 —— 系统那种「弹出来立刻定住」的手感
        zoom.timingFunction = CAMediaTimingFunction(controlPoints: 0.14, 0.86, 0.12, 1.0)
        zoom.isRemovedOnCompletion = false
        zoom.fillMode = .forwards
        zoomHost.layer?.add(zoom, forKey: "folderZoom")
        CATransaction.commit()

        // 面板本体几乎是立刻可见：小面板先出现，再长大，眼睛能追到「它从图标里出来」
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.10
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
        }

        // 背景同时压一层很轻的暗：和系统一样，面板浮起来要有承托
        let target = dimTargetOpacity()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.opacity = 0
        let dim = CABasicAnimation(keyPath: "opacity")
        dim.fromValue = 0
        dim.toValue = target
        dim.duration = 0.30
        dim.timingFunction = CAMediaTimingFunction(controlPoints: 0.14, 0.86, 0.12, 1.0)
        dim.isRemovedOnCompletion = false
        dim.fillMode = .forwards
        dimLayer.add(dim, forKey: "folderDimIn")
        dimLayer.opacity = target
        CATransaction.commit()
    }

    /// 展开时背景暗一档：深色下更明显，浅色只做很轻的衬托
    private func dimTargetOpacity() -> Float {
        Float(dark ? 0.30 : 0.16)
    }

    /// 收起：轻微回缩 + 淡出，和展开对称
    func disappear(completion: @escaping () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let zoom = CABasicAnimation(keyPath: "transform")
        zoom.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        zoom.toValue = NSValue(caTransform3D: anchorStartTransform())
        zoom.duration = 0.22
        zoom.timingFunction = CAMediaTimingFunction(controlPoints: 0.35, 0.0, 0.72, 1.0)
        zoom.isRemovedOnCompletion = false
        zoom.fillMode = .forwards
        zoomHost.layer?.add(zoom, forKey: "folderZoomOut")
        CATransaction.commit()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let dim = CABasicAnimation(keyPath: "opacity")
        dim.fromValue = dimLayer.opacity
        dim.toValue = 0
        dim.duration = 0.18
        dim.isRemovedOnCompletion = false
        dim.fillMode = .forwards
        dimLayer.add(dim, forKey: "folderDimOut")
        dimLayer.opacity = 0
        CATransaction.commit()

        let gen = appearGeneration
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // 期间面板被重新打开过：这次回调作废，别把新出现的面板摘掉
            guard let self else { completion(); return }
            if self.appearGeneration == gen { completion() }
        })
    }

    private func setup() {
        wantsLayer = true

        // 不再压暗背景：内页就是「多开一层玻璃」，背景亮度保持和主面板一致
        dimLayer.backgroundColor = NSColor.black.cgColor
        dimLayer.opacity = 0
        // 暗层必须真的挂进图层树，并且压在所有内容之下（之前只在代码里设了颜色，从没上树）
        layer?.addSublayer(dimLayer)
        dimLayer.zPosition = -1

        shadowHost.wantsLayer = true
        shadowHost.layer?.shadowColor = NSColor.black.cgColor
        shadowHost.layer?.shadowOpacity = 0
        shadowHost.layer?.shadowRadius = 32
        shadowHost.layer?.shadowOffset = CGSize(width: 0, height: -10)
        shadowHost.layer?.masksToBounds = false
        zoomHost.wantsLayer = true
        addSubview(zoomHost)
        zoomHost.addSubview(shadowHost)

        panelContainer.wantsLayer = true
        panelContainer.layer?.cornerRadius = LaunchpadView.cardCornerRadius
        panelContainer.layer?.cornerCurve = .continuous
        panelContainer.layer?.masksToBounds = true
        panelContainer.layer?.borderWidth = 0
        shadowHost.addSubview(panelContainer)

        // 与主面板同一套材质：在窗口内部做模糊，透出后面的应用图标
        effect.material = .hudWindow
        effect.blendingMode = .withinWindow
        effect.state = .active
        blurView.imageScaling = .scaleAxesIndependently
        blurView.animates = false
        if #available(macOS 26.0, *) {
            // 系统液态玻璃：内页和主面板用同一块玻璃，风格才统一
            let g = NSGlassEffectView()
            g.cornerRadius = LaunchpadView.cardCornerRadius
            g.style = .regular
            g.wantsLayer = true
            g.layer?.cornerRadius = LaunchpadView.cardCornerRadius
            if #available(macOS 27.0, *) { g.effectIsInteractive = true }
            // 挂在 shadowHost 上、不进被裁剪的 panelContainer：玻璃一旦被父层裁切就会被降级成普通图层，
            // 看起来就是一块死板的半透明色块。主面板的玻璃也是直接挂在窗口内容层上的。
            shadowHost.addSubview(g, positioned: .below, relativeTo: panelContainer)
            glassHost = g
        } else {
            // 老系统才需要自己糊：系统玻璃模式下这几层会压掉玻璃效果，干脆不放进层级里
            panelContainer.addSubview(blurView)
            panelContainer.addSubview(effect)
            effect2.material = .hudWindow
            effect2.blendingMode = .withinWindow
            effect2.state = .active
            effect2.alphaValue = 0
            panelContainer.addSubview(effect2)
        }

        // 先铺一层窗内模糊：主面板图标被压在卡片下面时不会和文件夹里的图标打架
        innerBlur.material = .popover
        innerBlur.blendingMode = .withinWindow
        innerBlur.state = .active
        innerBlur.wantsLayer = true
        innerBlur.layer?.cornerRadius = LaunchpadView.cardCornerRadius
        innerBlur.layer?.cornerCurve = .continuous
        innerBlur.layer?.masksToBounds = true
        panelContainer.addSubview(innerBlur)

        veil.wantsLayer = true
        veil.cornerRadius = LaunchpadView.cardCornerRadius
        panelContainer.addSubview(veil)

        rim.autoresizingMask = [.width, .height]
        // 自绘描边会压掉系统玻璃的效果，系统玻璃自带边缘高光，这一层只在老系统上用
        if glassHost == nil {
            panelContainer.addSubview(rim)
        }

        // 标题就是改名入口：单击进编辑、回车确认、Esc 还原
        titleField.alignment = .center
        titleField.font = NSFont.systemFont(ofSize: 18, weight: .semibold)
        titleField.stringValue = folder.name
        titleField.delegate = self
        panelContainer.addSubview(titleField)

        emptyHint.alignment = .center
        emptyHint.font = NSFont.systemFont(ofSize: 12.5)
        emptyHint.isHidden = true
        panelContainer.addSubview(emptyHint)
        // 这里先不建格子：此刻 frame 还是零，格子只能按兜底尺寸排，
        // 等第一次 layout 拿到真实尺寸再建一次就够了（少建一遍 20 多个图标视图）
        applyTheme(dark: dark, transparency: transparency)
    }

    // MARK: 主题 / 透明度（与主面板同一口径）

    func applyTheme(dark: Bool, transparency: Double, blur: Double = 50) {
        self.dark = dark
        self.transparency = transparency
        self.blur = blur
        let t = max(0, min(100, transparency)) / 100
        if usesSystemGlass {
            // 和主面板完全同一口径：白/黑霜只由「模糊强度」决定，不再跟通透度叠
            let frost = CGFloat(max(0, min(100, blur)) / 100)
            veil.baseColor = dark ? NSColor.black : NSColor.white
            veil.intensity = frost * (dark ? 0.30 : 0.40)
            // 内页里那层 .popover 窗内模糊会把液态玻璃糊成一块磨砂塑料，系统玻璃模式下直接关掉
            innerBlur.alphaValue = 0
            effect.alphaValue = 0
            effect2.alphaValue = 0
            if #available(macOS 26.0, *), let g = glassHost as? NSGlassEffectView {
                // 和主面板同一口径：不加 tint、玻璃本体 alpha 与主面板一致
                g.tintColor = nil
                g.alphaValue = CGFloat(0.45 + 0.55 * (1 - t))
            }
        } else {
            let veilAlpha = dark ? (0.09 + (1 - t) * 0.36) : (0.10 + (1 - t) * 0.28)
            veil.baseColor = dark ? NSColor.black : NSColor.white
            veil.intensity = CGFloat(veilAlpha)
            effect.alphaValue = CGFloat(0.42 + 0.28 * (1 - t))
            effect2.alphaValue = CGFloat(max(0, min(100, blur)) / 100)
        }

        rim.isDark = dark
        rim.liquid = !usesSystemGlass
        rim.needsDisplay = true
        panelContainer.layer?.borderWidth = 0
        titleField.textColor = dark
            ? NSColor.white.withAlphaComponent(0.95)
            : NSColor.black.withAlphaComponent(0.88)
        emptyHint.textColor = dark
            ? NSColor.white.withAlphaComponent(0.70)
            : NSColor.black.withAlphaComponent(0.62)

        miniGrid?.labelColor = dark
            ? NSColor.white.withAlphaComponent(0.95)
            : NSColor.black.withAlphaComponent(0.88)
        miniGrid?.haloColor = dark
            ? NSColor.black.withAlphaComponent(0.60)
            : NSColor.white.withAlphaComponent(0.90)
        needsDisplay = true
    }

    // MARK: 尺寸

    private var rows: Int {
        max(1, Int(ceil(Double(max(folder.apps.count, 1)) / Double(columnCount))))
    }

    private var panelSize: NSSize {
        if folder.apps.isEmpty {
            return NSSize(width: 420, height: 148)
        }
        let metrics = miniMetrics
        // 接近满卡的大面板：宽度至少吃掉卡片的大部分，行少也不缩成小方块
        let wide = min(panelAvailableWidth, max(760, metrics.gridWidth + 72))
        return NSSize(
            width: wide,
            height: min(panelAvailableHeight, 84 + metrics.gridHeight + 24)
        )
    }

    private var miniMetrics: GridMetrics {
        GridMetrics(
            cols: columnCount,
            rows: rows,
            cellWidth: miniCellWidth,
            cellHeight: miniCellHeight,
            hSpacing: FolderPanelView.cellHSpacing,
            vSpacing: FolderPanelView.cellVSpacing
        )
    }

    private func rebuildGrid() {
        let tR = CACurrentMediaTime()
        defer { Perf.add("panel.rebuildGrid", (CACurrentMediaTime() - tR) * 1000) }
        miniGrid?.removeFromSuperview()

        let metrics = miniMetrics
        emptyHint.isHidden = !folder.apps.isEmpty
        let grid = IconGridView(model: model, metrics: metrics, iconSize: miniIconSize, supportsDrag: true)
        grid.labelColor = dark
            ? NSColor.white.withAlphaComponent(0.95)
            : NSColor.black.withAlphaComponent(0.88)
        grid.haloColor = dark
            ? NSColor.black.withAlphaComponent(0.60)
            : NSColor.white.withAlphaComponent(0.90)
        grid.showsLabels = showsLabels
        grid.configure(slots: folder.apps.map { Slot.app($0) }, startIndex: 0)
        grid.onOpen = { [weak self] slot in
            guard let self, case .app(let path) = slot else { return }
            // 面板里的图标同样直接拉起，不做弹跳
            onLaunch?(path)
        }
        grid.onMenu = { [weak self] slot in
            guard let self, case .app(let path) = slot else { return nil }
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.addItem(ActionMenuItem(title: "打开") { [weak self] in
                self?.onLaunch?(path)
            })
            menu.addItem(ActionMenuItem(title: "移到主面板") { [weak self] in
                guard let self else { return }
                self.model.removeFromFolder(self.folder.id, path: path)
                self.refresh()
            })
            menu.addItem(.separator())
            // 和主面板同款卸载：系统应用与启动台自己灰掉并写明原因
            let uninstall = ActionMenuItem(title: "卸载应用…") { [weak self] in
                self?.onUninstall?(path)
            }
            if path.hasPrefix("/System/") || path.hasPrefix("/usr/") {
                uninstall.title = "卸载应用…（系统应用不可卸载）"
                uninstall.isEnabled = false
            } else if URL(fileURLWithPath: path).standardizedFileURL.path
                        == Bundle.main.bundleURL.standardizedFileURL.path {
                uninstall.title = "卸载应用…（不能卸载启动台自己）"
                uninstall.isEnabled = false
            }
            menu.addItem(uninstall)
            return menu
        }
        // 内页没有"合成文件夹"，压在图标上也只是插入位，好在格子里挪位置
        grid.allowsCombine = false
        // 面板里松手 = 内页换位；只有真的拖到面板之外才算"拖出文件夹"
        grid.onDropSlot = { [weak self] token, index, _ in
            guard let self else { return }
            guard let from = self.folder.apps.firstIndex(where: { "app:" + $0 == token }) else { return }
            // 落点还是原位置（手抖拖了一下又放回去）：什么都不做，别重建整块格子
            if index == from || index == from + 1 {
                lpLog("folderDropNoop \(from)->\(index)")
                return
            }
            self.model.moveApp(inFolder: self.folder.id, from: from, to: index)
            self.refresh()
        }
        grid.onDragMove = { [weak self] slot, windowPoint in
            guard let self, case .app(let path) = slot else { return }
            self.draggingAppPath = path
            let outside = self.isOutsideGrid(windowPoint)
            self.setPullOutHint(outside)
            if !outside {
                self.liftedOut = false
                return
            }
            // 一出卡片就"拎起来"：和系统启动台一样，面板立刻收起，
            // 图标变成主面板尺寸继续跟着指针走，不用等松手
            guard !self.liftedOut else { return }
            self.liftedOut = true
            self.setPullOutHint(false)
            self.onLiftOut?(path, windowPoint)
        }
        grid.onDropOutside = { [weak self] slot, windowPoint in
            guard let self, case .app(let path) = slot else { return false }
            if !self.isOutsideGrid(windowPoint) { return false }
            self.onPullOut?(path, windowPoint)
            return true
        }
        grid.isHidden = folder.apps.isEmpty
        panelContainer.addSubview(grid)
        miniGrid = grid
    }

    /// 仅用于验证：文件夹内换位（换过去再换回来，验证后恢复原顺序）
    func debugSortTest() {
        func log(_ text: String) {
            FileHandle.standardError.write("[LPF2] \(text)\n".data(using: .utf8)!)
        }
        guard folder.apps.count >= 4, let grid = miniGrid else { log("skip apps=\(folder.apps.count)"); return }
        log("before \(folder.apps.map { ($0 as NSString).lastPathComponent })")
        if let p = grid.debugPointInside(3) {
            let inPanel = panelContainer.convert(p, from: nil)
            log("point3 insidePanel=\(panelContainer.bounds.contains(inPanel))")
        }
        grid.debugDrop(from: 0, to: 3)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            log("after move1 \(self.folder.apps.map { ($0 as NSString).lastPathComponent })")
            guard let g = self.miniGrid else { return }
            g.debugDrop(from: 2, to: 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self else { return }
                log("after restore \(self.folder.apps.map { ($0 as NSString).lastPathComponent })")
            }
        }
    }

    /// 后台图标到位：面板里的图标也只换图
    func refreshIcons() {
        miniGrid?.refreshIcons()
    }

    var debugItemViews: [IconItemView] { miniGrid?.allItemViews ?? [] }

    /// 卸载移除/补位动画要拿到内页网格
    var animationGrid: IconGridView? { miniGrid }

    func refresh() {
        guard let updated = model.folder(id: folder.id) else {
            onClose?()
            return
        }
        folder = updated
        titleField.stringValue = updated.name
        rebuildGrid()
        gridSignature = "\(columnCount)-\(rows)-\(Int(miniCellWidth))-\(Int(miniCellHeight))-\(Int(miniIconSize))-\(folder.apps.count)"
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.frame = bounds
        CATransaction.commit()
        // 首次 layout 时 superview 才有真实尺寸，之前建好的格子是按兜底尺寸算的，
        // 这里检测到尺寸变了就整块重建，否则内页图标会一直停在「小格 + 大间距」
        let signature = "\(columnCount)-\(rows)-\(Int(miniCellWidth))-\(Int(miniCellHeight))-\(Int(miniIconSize))-\(folder.apps.count)"
        let tSig = CACurrentMediaTime()
        if signature != gridSignature {
            gridSignature = signature
            if !folder.apps.isEmpty { rebuildGrid() }
        }
        Perf.add("panel.layout.rebuild", (CACurrentMediaTime() - tSig) * 1000)

        let size = panelSize
        var panelFrame = NSRect(
            x: (bounds.width - size.width) / 2,
            y: (bounds.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
        // 固定落在主面板正中，不再跟随文件夹图标的位置
        zoomHost.frame = panelFrame
        shadowHost.frame = NSRect(origin: .zero, size: panelFrame.size)
        panelContainer.frame = NSRect(origin: .zero, size: panelFrame.size)
        blurView.frame = panelContainer.bounds
        let tBd = CACurrentMediaTime()
        updateBlurBackdrop(region: panelFrame)
        Perf.add("panel.updateBackdrop", (CACurrentMediaTime() - tBd) * 1000)
        glassHost?.frame = panelContainer.frame
        effect.frame = panelContainer.bounds
        effect2.frame = panelContainer.bounds
        innerBlur.frame = panelContainer.bounds
        veil.frame = panelContainer.bounds
        rim.frame = panelContainer.bounds

        emptyHint.frame = NSRect(x: 20, y: 96, width: panelFrame.width - 40, height: 20)

        // 标题 + 图标整块在面板里上下居中：行数少的文件夹不再贴着顶边、底下空一大片
        let metrics = miniMetrics
        let titleHeight: CGFloat = 30
        let titleGap: CGFloat = 24
        // 图标在格子里是垂直居中的，最后一行格子下方还留着一截空白。
        // 只按格子高度居中会让肉眼看到的内容整体偏上，这里把那一截空白扣掉再居中。
        // 格子里除了图标还留了标签那一条高度，格子底部那段是不画东西的。
        // 整块按格子高度居中，肉眼看到的内容就会压在偏上、底下空一截；这里把这段空档扣掉再居中。
        let iconSlack = folder.apps.isEmpty ? 0 : max(0, miniCellHeight - miniIconSize)
        let blockHeight = titleHeight + titleGap + (folder.apps.isEmpty ? 0 : metrics.gridHeight) - iconSlack
        let blockTop = max(16, (panelFrame.height - blockHeight) / 2)

        if let grid = miniGrid, !folder.apps.isEmpty {
            // 整块图标在面板内水平居中：列数少（2~3 个图标）时格子宽度远小于面板，
            // 左对齐会把整块推到左边，标题跟着也就偏到面板左侧，看起来不居中。
            let gridX = max(FolderPanelView.gridLeftInset, (panelFrame.width - metrics.gridWidth) / 2)
            grid.frame = NSRect(
                x: gridX,
                y: blockTop + titleHeight + titleGap,
                width: metrics.gridWidth,
                height: metrics.gridHeight
            )
        }

        // 标题始终在面板内水平居中（与图标块同一中线）
        let gridCenterX = miniGrid?.frame.midX ?? panelFrame.width / 2
        let titleWidth = min(panelFrame.width - 48, max(miniGrid?.frame.width ?? 0, 320))
        titleField.frame = NSRect(x: max(12, min(panelFrame.width - 12 - titleWidth, gridCenterX - titleWidth / 2)),
                                  y: folder.apps.isEmpty ? 30 : blockTop,
                                  width: titleWidth,
                                  height: titleHeight)

        if ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" {
            let m = miniMetrics
            let msg = "[LPF] panel=\(panelFrame.size) cols=\(m.cols) cell=\(m.cellWidth)x\(m.cellHeight) grid=\(String(describing: miniGrid?.frame)) title=\(titleField.frame) centerGrid=\(gridCenterX) centerTitle=\(titleField.frame.midX)\n"
            if let h = FileHandle(forWritingAtPath: "/tmp/lp_layout.log") { h.seekToEndOfFile(); h.write(msg.data(using: .utf8)!); h.closeFile() }
            else { try? msg.write(toFile: "/tmp/lp_layout.log", atomically: true, encoding: .utf8) }
        }
    }

    /// 把截图里面板所在的那块裁出来，做高斯模糊；半径跟着「模糊强度」走
    private func updateBlurBackdrop(region: NSRect) {
        guard let source = backdropImage else { blurView.image = nil; return }
        let radius = 3 + max(0, min(100, blur)) * 0.25
        let key = "\(region.origin.x),\(region.origin.y),\(region.width),\(region.height),\(Int(radius)),\(source.size.width)"
        if key == blurCacheKey, blurView.image != nil { return }
        blurCacheKey = key
        blurView.image = Self.blurred(source: source, region: region, radius: radius)
    }

    private static func blurred(source: NSImage, region: NSRect, radius: CGFloat) -> NSImage? {
        guard let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale = CGFloat(cg.width) / max(1, source.size.width)
        let ci = CIImage(cgImage: cg)
        let crop = CGRect(
            x: region.minX * scale,
            y: (source.size.height - region.maxY) * scale,
            width: region.width * scale,
            height: region.height * scale
        ).integral.intersection(ci.extent)
        guard crop.width > 1, crop.height > 1 else { return nil }
        let cropped = ci.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        filter.setValue(cropped.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(radius * scale, forKey: kCIInputRadiusKey)
        let rect = CGRect(x: 0, y: 0, width: crop.width, height: crop.height)
        guard let output = filter.outputImage?.cropped(to: rect),
              let out = CIContext(options: nil).createCGImage(output, from: rect) else { return nil }
        return NSImage(cgImage: out, size: region.size)
    }

    /// 卡片之外的任何一点都算「关掉文件夹」：整块遮罩区域都能点，不再只有零散几处生效。
    /// 以前靠 mouseDown 判定「点不在 shadowHost 里」，可只要有子视图盖在上面（空白提示、模糊层等）
    /// 这一下就轮不到 overlay 自己，于是出现了「有的地方能关、有的地方点不动」。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview, frame.contains(point) else { return nil }
        let local = convert(point, from: superview)
        if !isInsideCard(local) { return self }
        return super.hitTest(point) ?? self
    }

    /// 自测：把每颗图标图案中心的整条命中链打出来，确认点得到图标而不是被遮罩吃掉
    func debugHitReport() -> [String] {
        guard let grid = miniGrid, let win = window, let root = win.contentView else { return ["no grid/window"] }
        var out: [String] = ["apps=\(folder.apps.count) grid=\(miniGrid == nil ? "nil" : "ok") cardInWindow=\(panelContainer.convert(panelContainer.bounds, to: nil)) self.bounds=\(bounds)"]
        for (i, item) in grid.allItemViews.enumerated() {
            let p = grid.convert(item.debugIconCenter, to: nil)
            let inGrid = grid.convert(p, from: nil)
            out.append("  raw gridFrame=\(grid.frame) gridBounds=\(grid.bounds) inGrid=\(inGrid) contains=\(item.frame.contains(inGrid)) iconCenter=\(item.debugIconCenter) iconF=\(item.iconFrameForDebug) hidden=\(item.isHidden)")
            let local = convert(p, from: nil)
            let hit = hitTest(p)
            let rootHit = root.hitTest(p)
            out.append("  hitLocal=\(local) gridHit=\(grid.hitTest(inGrid).map { String(describing: type(of: $0)) } ?? "nil") itemHit=\(item.hitTest(item.convert(p, from: nil)).map { String(describing: type(of: $0)) } ?? "nil") sv=\(item.superview.map { String(describing: type(of: $0)) } ?? "nil") items=\(grid.subviews.count)")
            out.append("item\(i) cell=\(item.frame) p=\(p) inCard=\(isInsideCard(local)) hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil") root=\(rootHit.map { String(describing: type(of: $0)) } ?? "nil")")
        }
        return out
    }

    /// 卡片本体（圆角矩形）判定：四个圆角外侧虽然落在卡片外接矩形里，但视觉上是空的，
    /// 那里以前点不动，正是「文件夹周围不是每个地方都能关」的来源
    /// 点是不是落在文件夹卡片里（给主面板判断"点卡片外"用）
    func containsWindowPoint(_ pointInWindow: NSPoint) -> Bool {
        isInsideCard(convert(pointInWindow, from: nil))
    }

    private func isInsideCard(_ local: NSPoint) -> Bool {
        // 以前这里直接用 panelContainer.frame —— 那是它在 shadowHost 里的坐标（原点 0,0），
        // 而传进来的 local 是 overlay 坐标。卡片是居中的，于是「卡片右上角」被判成卡片外：
        // 点那里等于点空白，文件夹直接关掉，看起来就是「里面的 app 点不开」；
        // 反过来卡片左下角外面那片反而算卡片内，点了没反应。
        let rect = convert(panelContainer.bounds, from: panelContainer)
        guard rect.contains(local) else { return false }
        let radius = LaunchpadView.cardCornerRadius
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        return path.contains(local)
    }

    /// 窗口不是 key 时，第一次点击也要直接生效（系统启动台也是这样，一下就能关）
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !isInsideCard(point) { onClose?() }
    }

    var folderID: UUID { folder.id }

    /// 自测：卡片在窗口里的位置、第一颗图标图案中心的窗口坐标
    var debugCardFrameInWindow: NSRect { panelContainer.convert(panelContainer.bounds, to: nil) }
    var debugFirstIconWindowPoint: NSPoint? {
        guard let grid = miniGrid, let first = grid.allItemViews.first else { return nil }
        return grid.convert(first.debugIconCenter, to: nil)
    }
    var debugApps: [String] { folder.apps }

    /// 自测：直接触发内页第一颗图标的点击
    func debugTriggerFirstItemClick() {
        guard let grid = miniGrid, let first = grid.allItemViews.first else { return }
        first.debugFireClick()
    }

    /// 松手时如果指针在卡片之外，就算「拖出文件夹」：返回被拖出去的路径。
    /// 内页的图标在拖拽中会产生幽灵窗口，鼠标一离开卡片，mouseUp 很可能落到别的视图上，
    /// 以前就卡在这一步——看起来怎么拖都出不来。现在由窗口级监视器调这个方法来收尾。
    /// 交接给主面板：返回被拖的条目、图标与尺寸，并收掉内页的幽灵与高亮
    func takeOverLiftOut() -> (slot: Slot, icon: NSImage, size: CGFloat)? {
        draggingAppPath = nil
        setPullOutHint(false)
        return miniGrid?.takeOverActiveDrag()
    }

    /// 仅用于验证：在内页第 index 颗上起拖
    func debugBeginDrag(index: Int) -> Slot? {
        draggingAppPath = nil
        liftedOut = false
        return miniGrid?.debugBeginDrag(index: index)
    }

    func finishPullOut(at windowPoint: NSPoint) -> String? {
        // 拖拽回调没送到也能兜住：直接问内页哪颗图标正被拖
        if liftedOut { return nil }
        guard let path = draggingAppPath ?? miniGrid?.activeDragPath else { return nil }
        draggingAppPath = nil
        guard isOutsideGrid(windowPoint) else {
            setPullOutHint(false)
            return nil
        }
        setPullOutHint(false)
        _ = miniGrid?.takeOverActiveDrag()
        return path
    }

    /// 指针是不是已经离开「图标网格」——卡片本身有几十 pt 内边距，
    /// 以前按卡片轮廓判定，指针得拖出很远才算数，用起来就像"怎么都拉不出来"。
    func isOutsideGrid(_ windowPoint: NSPoint) -> Bool {
        guard let grid = miniGrid else { return true }
        let inGrid = grid.convert(windowPoint, from: nil)
        // 四周留 18pt 缓冲，贴着网格边松手也当拖出
        return !grid.bounds.insetBy(dx: -18, dy: -18).contains(inGrid)
    }

    /// 拖到网格外面时给一句明确提示，让人知道松手会发生什么
    private func setPullOutHint(_ on: Bool) {
        if pullOutHint == nil {
            let label = NSTextField(labelWithString: "松手移到主面板")
            label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
            label.textColor = NSColor.white.withAlphaComponent(0.95)
            label.alignment = .center
            label.wantsLayer = true
            label.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
            label.layer?.cornerRadius = 9
            label.layer?.masksToBounds = true
            label.alphaValue = 0
            addSubview(label)
            pullOutHint = label
        }
        guard let label = pullOutHint else { return }
        if on, let grid = miniGrid {
            let r = convert(grid.frame, from: grid.superview)
            label.sizeToFit()
            let size = NSSize(width: label.frame.width + 20, height: 26)
            label.frame = NSRect(x: r.midX - size.width / 2,
                                 y: max(12, r.minY - 40),
                                 width: size.width, height: size.height)
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            label.animator().alphaValue = on ? 1 : 0
        })
    }

    /// 这个面板里装的是不是这个文件夹
    func isShowing(folderID: UUID) -> Bool { folder.id == folderID }

    var debugFolderName: String { folder.name }

    /// 外部（右键菜单「重命名文件夹」）也能直接把标题拉进编辑态
    func beginTitleRename() {
        window?.makeKey()
        window?.makeFirstResponder(titleField)
        if let editor = titleField.currentEditor() as? NSTextView {
            editor.alignment = .center
            editor.selectAll(nil)
        }
        titleField.needsDisplay = true
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        titleField.needsDisplay = true
    }

    /// 边打字底板边跟着变宽，不用等结束编辑才发现框没跟上
    func controlTextDidChange(_ obj: Notification) {
        titleField.needsDisplay = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitTitleIfNeeded()
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            // Esc：还原原名，别把改了一半的名字存进去
            titleEditCancelled = true
            titleField.stringValue = folder.name
            window?.makeFirstResponder(nil)
            titleField.needsDisplay = true
            return true
        }
        return false
    }

    private func commitTitleIfNeeded() {
        guard !titleEditCancelled else { titleEditCancelled = false; return }
        let name = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // 留空就当没改：以前会把文件夹名字改成空串，标题直接消失
        guard !name.isEmpty else {
            titleField.stringValue = folder.name
            return
        }
        model.renameFolder(id: folder.id, to: name)
        if let updated = model.folder(id: folder.id) {
            folder = updated
            titleField.stringValue = updated.name
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // 回车那条路已经提交过了（field 失焦会再走一次），这里只兜「点别处结束编辑」
        if titleEditCancelled { titleEditCancelled = false; return }
        if titleField.stringValue == folder.name { return }
        commitTitleIfNeeded()
        titleField.needsDisplay = true
    }
}