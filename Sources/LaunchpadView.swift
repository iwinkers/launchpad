import AppKit
import Foundation

// MARK: - 菜单项（带闭包）

final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func fire() { handler() }
}

// MARK: - 启动台主视图


// MARK: - 轻量计时（LP_PERF=1 时才输出）

enum Perf {
    static let on = ProcessInfo.processInfo.environment["LP_PERF"] == "1"
    static var buckets: [String: (count: Int, total: Double, max: Double)] = [:]

    static func add(_ tag: String, _ ms: Double) {
        guard on else { return }
        var b = buckets[tag] ?? (0, 0, 0)
        b.count += 1
        b.total += ms
        b.max = Swift.max(b.max, ms)
        buckets[tag] = b
    }

    static func dump(_ reason: String) {
        guard on, !buckets.isEmpty else { return }
        var lines: [String] = []
        for (tag, b) in buckets.sorted(by: { $0.key < $1.key }) {
            lines.append(String(format: "%@ n=%d avg=%.2fms max=%.2fms", tag, b.count, b.total / Double(b.count), b.max))
        }
        let text = "[LPP] ==\(reason)==\n[LPP] " + lines.joined(separator: "\n[LPP] ") + "\n"
        FileHandle.standardError.write(text.data(using: .utf8)!)
        buckets.removeAll()
    }
}

final class LaunchpadView: NSView, NSDraggingSource {
    /// 翻页动画时长（秒）：整页横向滑动
    static let pageTurnDuration: TimeInterval = 0.78
    /// 拖拽中贴着边缘翻页的时长：比正常翻页利落一点，跟手的滑动只该有半秒
    static let dragPageTurnDuration: TimeInterval = 0.52
    /// 拖拽贴边判定带宽度（距容器左右边缘多少点算"要翻页"）
    static let dragEdgeBand: CGFloat = 62
    /// 贴边停留多久才翻页：太短会误翻，太长会觉得"拖不动"
    static let dragEdgeDwell: TimeInterval = 0.30

    private let model: AppModel

    var onRequestClose: (() -> Void)?

    private var backdrop: NSView!
    /// 主面板真模糊：把桌面那一块拍下来高斯模糊后铺在玻璃上
    private let desktopView = NSImageView()
    private var desktopShot: CGImage?
    private var desktopShotFrame: NSRect = .zero
    private var desktopTargetFrame: NSRect = .zero
    private var desktopCacheKey = ""
    private var desktopCacheImage: CGImage?
    /// 玻璃底色：上薄下厚的渐变，不再是整块压白
    private let glassVeil = GlassVeilView()
    private let settingsButton = TurnFeedbackButton()
    private let restartButton = TurnFeedbackButton()
    private let undoButton = TurnFeedbackButton()
    private let quitButton = TurnFeedbackButton()
    /// 齿轮 / 重启按钮底下那层系统玻璃（macOS 26+）
    private var settingsGlass: NSView?
    private var restartGlass: NSView?
    private var undoGlass: NSView?
    private var quitGlass: NSView?
    private var settingsPanel: SettingsPanelView?
    /// 更新提示卡片（发现新版本时出现，窗内自绘）
    private var updatePanel: UpdatePanel?
    /// 监听系统外观变化，切浅色/深色时立刻重排图标位图
    private var appearanceObservation: NSKeyValueObservation?
    /// ⌘F 之后如果再敲字，直接用新词替换旧查询（等价于「全选后重打」）
    private var searchReplaceOnType = false
    /// 自动检查更新是否已经跑过（每次启动只跑一次）
    private var didRunAutoUpdateCheck = false
    /// 查到新版本后记住的提示文案（设置面板重建时要还原）
    private var updateNote: String?
    /// 自己画的「输入名字」卡片（NSAlert 在全屏窗口上会被压到后面，用不了）
    private var promptBox: PromptBox?
    private var uninstallBox: UninstallBox?
    /// 正在等访达的系统授权框：窗口已藏起，失焦时绝不能再抢回焦点
    var awaitingFinderAuth = false
    private var glassTransparency: Double = 100
    /// 文件夹内页单独一条通透度，和主面板互不影响
    private var folderGlassTransparency: Double = 70
    /// 毛玻璃模糊强度 0–100：靠叠第二、第三层玻璃材质加重模糊
    private var blurStrength: Double = 40
    /// 只叠加模糊、不加色的两层玻璃

    /// 0 跟随系统 / 1 浅色 / 2 深色
    private var themeMode: Int = (UserDefaults.standard.object(forKey: "LaunchpadThemeMode") as? Int) ?? 1
    private var showsAppLabels: Bool = (UserDefaults.standard.object(forKey: "LaunchpadShowLabels") as? Bool) ?? true
    /// 主面板灰遮罩强度 0–100，50 约等于之前的观感
    private var scrimStrength: Double = 50
    /// 文件夹收回动画的结束时刻，用来临时屏蔽主网格的点击
    private var folderDismissEnd: TimeInterval = 0
    /// 刚关过文件夹的这段时间里，点空白不允许关掉启动台（关文件夹那一下只能关文件夹）
    var folderClickGuardUntil: TimeInterval = 0
    private let dimView = ScrimView()
    /// 卸载卡片专用遮罩：只在这层淡入淡出，常规 dimView 全程不动，避免关卡片时主面板闪
    private let uninstallDim = ScrimView()
    /// 玻璃边缘：上亮下暗 + 内侧细高光 + 轻微色散
    private let rimView = GlassEdgeView()
    private let searchBar = SearchBarView()
    private let pagesContainer = NSView()
    private let dots = PageDotsView()

    private var grid: IconGridView?
    var folderOverlay: FolderPanelView?
    /// 正在重启，防止连点
    private var isRestarting = false

    private var query = ""
    private var page = 0
    private var pageCount = 1
    private var selection = 0
    private var animating = false
    private var selectionVisible = false

    // MARK: 跨页拖拽状态
    /// 正在被拖的条目（跨页时用它继续跟手）
    private var draggedSlot: Slot?
    /// 贴边翻页的待触发任务
    private var dragEdgeWork: DispatchWorkItem?
    private var dragEdgeDirection = 0
    /// 交接之后的跟手幽灵（独立小窗口，页面换了它也还在）
    private var dragGhost: NSWindow?
    /// 从文件夹里拎出来的那一颗：松手时按指针位置插进主面板
    private var liftOut: (folderID: UUID, path: String)?
    /// 接管 mouseDragged / mouseUp 的本地监视器
    private var dragMonitor: Any?
    /// 拖到程序坞上方时的提示条
    private var dockHintView: NSView?
    /// 拖拽全程监视：指针跑出窗口（去程序坞）也还能收到松手
    private var dockMonitor: Any?
    /// 已经交给系统拖拽的那个 app 路径（交接后由 Dock 自己接收）
    private var systemDragPath: String?
    /// 这次跟系统交接有没有真的起来
    private var systemDragSessionBegan = false
    /// 本次拖拽只交接一次
    private var systemHandoffAttempted = false
    /// 系统拖拽收尾看门狗（endedAt 偶尔不来，用鼠标状态兜底）
    private var systemDragWatchdog: DispatchWorkItem?
    /// 系统拖拽的最后落点（看门狗兜底时用，别拿收尾那一刻的鼠标位置）
    private var systemDragLastPoint: NSPoint = .zero
    /// 拖拽期间临时压到程序坞下面，收尾时还原
    private var savedWindowLevel: NSWindow.Level?

    var searchTextField: NSTextField { searchBar.textField }

    init(frame frameRect: NSRect, model: AppModel) {
        self.model = model
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 窗口 contentView 必须使用 AppKit 默认坐标系：重写 isFlipped 会让整块内容镜像翻转
    override var isFlipped: Bool { false }

    // MARK: 指针跟踪（液态玻璃的镜面反光跟着鼠标走）

    private var pointerTracker: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = pointerTracker { removeTrackingArea(old) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        pointerTracker = area
    }

    override func mouseMoved(with event: NSEvent) {
        rimView.pointer = convert(event.locationInWindow, from: nil)
        rimView.needsDisplay = true
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        rimView.pointer = nil
        rimView.needsDisplay = true
        super.mouseExited(with: event)
    }

    // MARK: 构建

    /// 玻璃底座：macOS 26 起直接用系统的液态玻璃（真折射 + 真高光），老系统退回毛玻璃
    var usesSystemGlass = false
    private func makeBackdrop() -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = LaunchpadView.cardCornerRadius
            glass.style = .regular
            glass.wantsLayer = true
            glass.layer?.cornerRadius = LaunchpadView.cardCornerRadius
            if #available(macOS 27.0, *) {
                glass.effectIsInteractive = true
            }
            usesSystemGlass = true
            return glass
        }
        let effect = NSVisualEffectView()
        effect.material = .underWindowBackground
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = LaunchpadView.cardCornerRadius
        effect.layer?.masksToBounds = true
        return effect
    }

    private func setup() {
        wantsLayer = true
        // 窗口模式：整块是一个圆角卡片
        layer?.cornerRadius = LaunchpadView.cardCornerRadius
        // 不能给卡片层开 masksToBounds：父层一旦裁剪，系统玻璃就被降级成普通模糊，折射就没了
        layer?.masksToBounds = false
        layer?.borderWidth = 0

        backdrop = makeBackdrop()
        backdrop.autoresizingMask = [.width, .height]
        addSubview(backdrop)

        // 系统外观切换：窗口收起来的时候 viewDidChangeEffectiveAppearance 不一定来，
        // 所以同时盯 KVO 和系统的主题切换通知，把图标位图、面板配色整套换掉，别等到下次重启
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshThemeIfNeeded() }
        }
        DistributedNotificationCenter.default.addObserver(
            self,
            selector: #selector(systemAppearanceChanged),
            name: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil
        )

        desktopView.wantsLayer = true
        desktopView.imageScaling = .scaleAxesIndependently
        desktopView.autoresizingMask = [.width, .height]
        desktopView.isHidden = true
        // 必须垫在玻璃下面：系统玻璃只对"自己身后"的内容做处理
        addSubview(desktopView, positioned: .below, relativeTo: backdrop)

        applyBlur()

        rimView.autoresizingMask = [.width, .height]
        rimView.showsHairline = false
        rimView.liquid = !usesSystemGlass
        rimView.cornerRadius = LaunchpadView.cardCornerRadius
        if !usesSystemGlass {
            // 自绘描边盖在系统玻璃上会把玻璃效果整个压掉（玻璃被降级成普通图层），
            // 系统玻璃自带边缘高光，这一层只在老系统上用。
            addSubview(rimView, positioned: .above, relativeTo: nil)
        }

        glassVeil.wantsLayer = true
        glassVeil.cornerRadius = LaunchpadView.cardCornerRadius
        // 这层的底色是矩形填充：不裁一下，四角会盖在圆角玻璃外面，整块看着就成了方的
        glassVeil.layer?.cornerRadius = LaunchpadView.cardCornerRadius
        glassVeil.layer?.cornerCurve = .continuous
        glassVeil.layer?.masksToBounds = true
        glassVeil.autoresizingMask = [.width, .height]
        glassVeil.intensity = 0
        addSubview(glassVeil)

        // 最透的那档：压暗层留空，背景全靠玻璃本身
        dimView.wantsLayer = true
        dimView.layer?.cornerRadius = LaunchpadView.cardCornerRadius
        dimView.layer?.cornerCurve = .continuous
        dimView.layer?.masksToBounds = true
        dimView.layer?.backgroundColor = NSColor.clear.cgColor
        dimView.autoresizingMask = [.width, .height]
        addSubview(dimView)
        uninstallDim.wantsLayer = true
        uninstallDim.layer?.cornerRadius = LaunchpadView.cardCornerRadius
        uninstallDim.layer?.cornerCurve = .continuous
        uninstallDim.layer?.masksToBounds = true
        uninstallDim.layer?.backgroundColor = NSColor.clear.cgColor
        uninstallDim.autoresizingMask = [.width, .height]
        uninstallDim.alphaValue = 0
        uninstallDim.isHidden = true
        addSubview(uninstallDim)

        pagesContainer.wantsLayer = true
        pagesContainer.layer?.masksToBounds = true
        addSubview(pagesContainer)

        searchBar.onTextChange = { [weak self] text in
            self?.applyQuery(text)
        }
        searchBar.onReturn = { [weak self] in self?.activateSelection() }
        // 点搜索条任意位置都能直接输入（窗口刚弹出、不是 key 时也不会白点一下）
        searchBar.onFocus = { [weak self] in
            self?.focusSearch()
            self?.searchBar.beginCaret()
        }
        addSubview(searchBar)

        dots.onSelect = { [weak self] index in
            guard let self, index != self.page else { return }
            let direction = index > self.page ? 1 : -1
            self.page = index
            self.selection = index * launchpadMetrics(for: gridAreaSize).perPage
            self.render(animated: true, direction: direction)
        }
        dots.isHidden = true
        addSubview(dots)

        settingsButton.isBordered = false
        settingsButton.bezelStyle = .regularSquare
        settingsButton.image = NSImage(
            systemSymbolName: "gearshape",
            accessibilityDescription: "设置"
        )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .medium))
        settingsButton.contentTintColor = NSColor.black.withAlphaComponent(0.62)
        settingsButton.imagePosition = .imageOnly
        settingsButton.target = self
        settingsButton.action = #selector(toggleSettings)
        settingsButton.toolTip = "外观设置"
        settingsButton.installSymbol("gearshape", pointSize: 17, weight: .medium,
                                     tint: NSColor.black.withAlphaComponent(0.62))
        settingsButton.wantsLayer = true
        settingsButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        settingsButton.layer?.borderWidth = 0.7
        settingsButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.55).cgColor
        settingsButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.42).cgColor
        settingsButton.layer?.cornerRadius = 20
        settingsButton.layer?.borderWidth = 0.9
        settingsButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
        addSubview(settingsButton)

        quitButton.isBordered = false
        quitButton.bezelStyle = .regularSquare
        quitButton.imagePosition = .imageOnly
        quitButton.target = self
        quitButton.action = #selector(quitTapped)
        quitButton.toolTip = "退出启动台（不再常驻）"
        quitButton.installSymbol("power", pointSize: 16, weight: .semibold,
                                 tint: NSColor.black.withAlphaComponent(0.62))
        // 电源图标不转：按下做一次缩放回弹就够了
        quitButton.turns = 0
        quitButton.wantsLayer = true
        quitButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.42).cgColor
        quitButton.layer?.cornerRadius = 20
        quitButton.layer?.borderWidth = 0.9
        quitButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
        addSubview(quitButton)

        undoButton.isBordered = false
        undoButton.bezelStyle = .regularSquare
        undoButton.imagePosition = .imageOnly
        undoButton.target = self
        undoButton.action = #selector(undoLastOperation)
        undoButton.toolTip = "回退上一步操作"
        undoButton.installSymbol("arrow.uturn.backward", pointSize: 16, weight: .medium,
                                 tint: NSColor.black.withAlphaComponent(0.62))
        // 和重启/设置同一条按下旋转动画，方向反过来，读作「往回倒」
        undoButton.turns = -1
        undoButton.wantsLayer = true
        undoButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.42).cgColor
        undoButton.layer?.cornerRadius = 20
        undoButton.layer?.borderWidth = 0.9
        undoButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
        addSubview(undoButton)

        restartButton.isBordered = false
        restartButton.bezelStyle = .regularSquare
        restartButton.image = NSImage(
            systemSymbolName: "arrow.clockwise",
            accessibilityDescription: "重启"
        )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .medium))
        restartButton.contentTintColor = NSColor.black.withAlphaComponent(0.62)
        restartButton.imagePosition = .imageOnly
        restartButton.target = self
        restartButton.action = #selector(restartApp)
        restartButton.toolTip = "重启启动台"
        restartButton.installSymbol("arrow.clockwise", pointSize: 17, weight: .medium,
                                    tint: NSColor.black.withAlphaComponent(0.62))
        restartButton.wantsLayer = true
        restartButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.42).cgColor
        restartButton.layer?.cornerRadius = 20
        restartButton.layer?.borderWidth = 0.9
        restartButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
        addSubview(restartButton)

        // 两个圆形按钮的底也换成系统液态玻璃，图标直接画在玻璃上
        if LiquidGlass.isAvailable {
            let sg = LiquidGlass.make(frame: settingsButton.frame, radius: 20)
            addSubview(sg, positioned: .below, relativeTo: settingsButton)
            settingsGlass = sg
            GlassTuning.register(sg, .cornerButtons)
            let rg = LiquidGlass.make(frame: restartButton.frame, radius: 20)
            addSubview(rg, positioned: .below, relativeTo: restartButton)
            restartGlass = rg
            GlassTuning.register(rg, .cornerButtons)
            let ug = LiquidGlass.make(frame: undoButton.frame, radius: 20)
            addSubview(ug, positioned: .below, relativeTo: undoButton)
            undoGlass = ug
            GlassTuning.register(ug, .cornerButtons)
            let qg = LiquidGlass.make(frame: quitButton.frame, radius: 20)
            addSubview(qg, positioned: .below, relativeTo: quitButton)
            quitGlass = qg
            GlassTuning.register(qg, .cornerButtons)
            quitButton.layer?.backgroundColor = NSColor.clear.cgColor
            quitButton.layer?.borderWidth = 0
            undoButton.layer?.backgroundColor = NSColor.clear.cgColor
            undoButton.layer?.borderWidth = 0
            settingsButton.layer?.backgroundColor = NSColor.clear.cgColor
            settingsButton.layer?.borderWidth = 0
            restartButton.layer?.backgroundColor = NSColor.clear.cgColor
            restartButton.layer?.borderWidth = 0
        }

        glassTransparency = UserDefaults.standard.object(forKey: "LaunchpadGlassTransparency") as? Double ?? 70
        folderGlassTransparency = UserDefaults.standard.object(forKey: "LaunchpadFolderGlassTransparency") as? Double ?? 70
        scrimStrength = UserDefaults.standard.object(forKey: "LaunchpadScrimStrength") as? Double ?? 50

        applyGlassTransparency()

        render(animated: false, direction: 0)
        preloadIcons()

        if Perf.on {
            perfTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
                Perf.dump("periodic")
            }
            RunLoop.main.add(perfTimer!, forMode: .common)
        }

        // 后台栅格化好的图标陆续到位：只换图，不重建格子
        iconObserver = NotificationCenter.default.addObserver(
            forName: IconStore.didUpdate, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.grid?.refreshIcons()
            self.folderOverlay?.refreshIcons()
            for neighbor in self.neighborGrids.values { neighbor.refreshIcons() }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_GHOST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.debugGhostProbe()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.toggleSettings()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_QUIT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                self?.quitTapped()
            }
        }
    }

    // MARK: 设置面板

    @objc private func toggleSettings() {
        if settingsPanel != nil {
            closeSettings()
            return
        }
        let panel = SettingsPanelView()
        panel.setThemeMode(themeMode)
        panel.setShowsLabels(showsAppLabels)
        panel.setTransparency(glassTransparency)
        panel.setFolderTransparency(folderGlassTransparency)
        panel.setScrim(scrimStrength)
        panel.applyTheme(dark: isDark)
        panel.onThemeChange = { [weak self] mode in
            self?.setTheme(mode)
        }
        panel.onTransparencyChange = { [weak self] value in
            self?.setGlassTransparency(value)
        }
        panel.onFolderTransparencyChange = { [weak self] value in
            self?.setFolderGlassTransparency(value)
        }
        panel.onScrimChange = { [weak self] value in
            self?.setScrimStrength(value)
        }
        panel.onLabelsChange = { [weak self] value in
            self?.setShowsAppLabels(value)
        }
        panel.onTuningChange = { [weak self] in
            self?.model.pushSettingsToCloud()
        }
        panel.cloudStatusProvider = { [weak self] in
            self?.model.cloudStatus() ?? (text: "—", ok: false)
        }
        panel.setCloudEnabled(model.cloudSyncEnabled)
        panel.onCloudToggle = { [weak self] enabled in
            self?.model.setCloudSyncEnabled(enabled)
        }
        panel.onCheckUpdate = { [weak self] in
            self?.beginUpdateCheck(manual: true)
        }
        panel.onLoginToggle = { [weak self] enabled in
            _ = LoginItem.setEnabled(enabled)
            // 状态以系统为准，让面板自己刷新一遍（万一被系统拒绝，开关会弹回去）
            self?.settingsPanel?.refreshLoginStatus()
            lpLog("开机自启 → \(LoginItem.isEnabled ? "开" : "关")")
        }
        // 之前查到过新版：面板重建后仍然要把「有新版」显示出来
        if let note = updateNote { panel.setVersionNote(note) }
        grid?.blocksHover = true
        grid?.cancelAllInteractions()
        addSubview(panel, positioned: .above, relativeTo: nil)
        settingsPanel = panel
        layoutSettingsPanel(panel)
        // 从 94% 放大 + 淡入，接住齿轮按下那一下
        panel.playAppear()
    }

    /// 仅用于验证：点齿轮前后各看一次命中/状态
    /// 仅用于验证：点搜索框后能不能真的拿到编辑焦点（有光标）
    func debugFocusProbe() {
        func log(_ t: String) {
            FileHandle.standardError.write("[LPFOCUS] \(t)\n".data(using: .utf8)!)
            lpLog("focusProbe \(t)")
        }
        guard let window else { log("no window"); return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        let field = searchBar.textField
        log("search bounds=\(searchBar.bounds) fieldHost=\(searchBar.fieldHostFrameForDebug) field=\(field.frame) editable=\(field.isEditable) placeholder=\(field.placeholderString ?? "-")")
        searchBar.beginCaret()
        log("caret hidden=\(searchBar.caretHiddenForDebug) frame=\(searchBar.caretFrameForDebug)")
        typeToSearch("书")
        log("afterType caret=\(searchBar.caretFrameForDebug) text=\(field.stringValue) slots=\(currentSlots().count) grid=\(grid?.subviews.count ?? -1)")
        applyQuery("")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, let window = self.window else { return }
            self.searchBar.beginCaret()
            self.searchBar.layoutSubtreeIfNeeded()
            if let view = window.contentView?.superview ?? window.contentView,
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: "/tmp/lp_search_258.png"))
                }
            }
            log("snapshot /tmp/lp_search_258.png caret=\(self.searchBar.caretFrameForDebug) hidden=\(self.searchBar.caretHiddenForDebug)")
        }
    }

    /// 仅用于验证：齿轮图标的转圈动画有没有真的挂在图层上
    func debugTurnProbe() {
        func log(_ t: String) {
            FileHandle.standardError.write("[LPTURN] \(t)\n".data(using: .utf8)!)
            lpLog("turnProbe \(t)")
        }
        settingsButton.playTurn()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            let sub = self.settingsButton.layer?.sublayers ?? []
            let icon = sub.first
            log("sublayers=\(sub.count) contents=\(icon?.contents != nil) anims=\(icon?.animationKeys() ?? []) frame=\(icon?.frame ?? .zero) button=\(self.settingsButton.frame)")
        }
    }

    func debugSettingsProbe() {
        let win = convert(NSPoint(x: settingsButton.frame.midX, y: settingsButton.frame.midY), to: nil)
        var lines: [String] = []
        let hit = hitTest(win)
        lines.append("gearWin=\(win) hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil") bg=\(isBackgroundPoint(win)) panel=\(settingsPanel != nil) visible=\(window?.isVisible ?? false)")
        toggleSettings()
        lines.append("afterOpen panel=\(settingsPanel != nil) panelFrame=\(settingsPanel.map { $0.frame } ?? .zero)")
        func flush() {
            // 面板开着时点空白：只应收掉面板，窗口必须还在
            let blank = convert(NSPoint(x: 30, y: bounds.height - 30), to: nil)
            let handled = consumeClick(at: blank)
            lines.append("blankClick handled=\(handled) panel=\(self.settingsPanel != nil) visible=\(self.window?.isVisible ?? false)")
            lines.append("final panel=\(self.settingsPanel != nil) visible=\(self.window?.isVisible ?? false)")
            try? lines.joined(separator: "\n").write(toFile: "/tmp/lp_settings_probe.log", atomically: true, encoding: .utf8)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { flush() }
    }

    func closeSettings() {
        guard let panel = settingsPanel else { return }
        settingsPanel = nil
        grid?.blocksHover = false
        panel.playDisappear { [weak panel] in
            panel?.removeFromSuperview()
        }
    }

    /// 拍一张图标区快照：回退时让它盖在上面淡出，形成「倒回去」的过渡
    private func captureGridSnapshot() -> NSImageView? {
        let rect = pagesContainer.bounds
        guard rect.width > 1, rect.height > 1,
              let rep = pagesContainer.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        pagesContainer.cacheDisplay(in: rect, to: rep)
        let image = NSImage(size: rect.size)
        image.addRepresentation(rep)
        let view = NSImageView(frame: rect)
        view.image = image
        view.imageScaling = .scaleAxesIndependently
        view.wantsLayer = true
        return view
    }

    /// 回退过渡：不做横向位移（滑来滑去会晕），旧布局原地轻轻退后淡出，新布局从 97.5% 收拢淡入
    private func playUndoRewind(snapshot: NSImageView?) {
        guard let grid else { return }
        grid.wantsLayer = true
        if let snapshot {
            snapshot.wantsLayer = true
            pagesContainer.addSubview(snapshot, positioned: .above, relativeTo: nil)
        }
        grid.alphaValue = 0
        // 自测可放慢：LP_UNDO_ANIM_DURATION=3 用来抓中途帧
        let dur = Double(ProcessInfo.processInfo.environment["LP_UNDO_ANIM_DURATION"] ?? "") ?? 0.52
        let curve = CAMediaTimingFunction(controlPoints: 0.36, 0.0, 0.16, 1.0)

        if let layer = grid.layer {
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 0.975
            grow.toValue = 1.0
            grow.duration = dur
            grow.timingFunction = curve
            layer.add(grow, forKey: "undoGrow")
        }
        if let layer = snapshot?.layer {
            let recede = CABasicAnimation(keyPath: "transform.scale")
            recede.fromValue = 1.0
            recede.toValue = 1.018
            recede.duration = dur
            recede.timingFunction = curve
            layer.add(recede, forKey: "undoRecede")
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = dur
            ctx.timingFunction = curve
            grid.animator().alphaValue = 1
            snapshot?.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            snapshot?.removeFromSuperview()
            grid.alphaValue = 1
            self?.pagesContainer.needsLayout = true
        })
    }

    /// 没有可回退的历史时把按钮压暗
    private func updateUndoButton() {
        let enabled = model.canUndo
        if undoButton.isEnabled != enabled { undoButton.isEnabled = enabled }
        let base = isDark
            ? NSColor.white.withAlphaComponent(0.96)
            : NSColor.black.withAlphaComponent(0.82)
        // 不可用时也要看得见：只压到 45% 透明度的图标 + 0.86 整体，深色下不至于消失
        undoButton.setIconTint(enabled ? base : base.withAlphaComponent(0.45))
        undoButton.alphaValue = enabled ? 1.0 : 0.86
    }

    @objc private func undoLastOperation() {
        guard !isRestarting else { return }
        if ProcessInfo.processInfo.environment["LP_UNDO_LOG"] == "1" {
            FileHandle.standardError.write("[LPUNDO] 进回退 设置面板=\(settingsPanel != nil) 文件夹=\(folderOverlay != nil) 页=\(page) 条目=\(model.slots.count)\n".data(using: .utf8)!)
        }
        undoButton.playTurn()
        closeSettings()
        // 文件夹开着先收面板：回退可能让这个文件夹本身消失
        if folderOverlay != nil { closeFolder() }
        // 动手前先拍一张当前图标区，回退后让它淡出，读起来像「倒回去」
        let snapshot = captureGridSnapshot()
        guard model.undo() else {
            NSSound.beep()
            updateUndoButton()
            return
        }
        render(animated: false, direction: 0)
        playUndoRewind(snapshot: snapshot)
        preloadIcons()
        updateUndoButton()
        if ProcessInfo.processInfo.environment["LP_UNDO_LOG"] == "1" {
            FileHandle.standardError.write("[LPUNDO] 已回退，剩 \(model.undoDepth) 步\n".data(using: .utf8)!)
        }
    }

    /// 仅用于自测：走真实按钮路径演一遍倒带动画（配合 screencapture 抓中途帧）
    func debugUndoAnimatedProbe() {
        guard model.slots.count > 2 else { return }
        let token = model.slots[0].id
        model.drop(token: token, at: model.slots.count - 1, centerHit: false)
        render(animated: false, direction: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.undoLastOperation()
        }
    }

    /// 仅用于自测：一次拖动后回退，看布局是否原样回来
    func debugUndoProbe() {
        guard model.slots.count > 2 else { return }
        let before = model.slots.map(\.id)
        let token = model.slots[0].id
        model.drop(token: token, at: model.slots.count - 1, centerHit: false)
        let moved = model.slots.map(\.id) != before
        let ok = model.undo()
        let restored = model.slots.map(\.id) == before
        FileHandle.standardError.write("[LPUNDO] 拖动生效=\(moved) 回退成功=\(ok) 布局还原=\(restored) 条目 \(before.count) 保持=\(model.slots.count == before.count)\n".data(using: .utf8)!)
    }

    @objc private func restartApp() {
        guard !isRestarting else { return }
        isRestarting = true
        closeSettings()

        // 等旧实例退出后再拉起，避免两份进程抢热键；新实例打开时会走展开动画
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1.2; /usr/bin/open \"\(path)\""]
        try? task.run()

        // 主面板重启：图标先一颗颗往里收（12ms 交错），整块面板再压一下、淡出，
        // 收完才真正退出，进程重启后新实例会从展开动画重新长出来
        let curve = CAMediaTimingFunction(controlPoints: 0.42, 0.0, 0.22, 1.0)
        if let grid {
            for (index, item) in grid.allItemViews.enumerated() {
                item.playStaggerOut(delay: Double(min(index, 28)) * 0.012,
                                    duration: 0.26,
                                    scale: 0.84)
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let zoom = CABasicAnimation(keyPath: "transform")
        zoom.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        zoom.toValue = NSValue(caTransform3D: CATransform3DMakeScale(0.955, 0.955, 1))
        zoom.duration = 0.42
        zoom.timingFunction = curve
        layer?.add(zoom, forKey: "restartZoomOut")

        // 箭头图标自己转一圈就够了（转的反馈在按钮按下时已经演过，这里不再叠）
        CATransaction.commit()

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.42
            context.timingFunction = curve
            animator().alphaValue = 0
        }, completionHandler: {
            NSApp.terminate(nil)
        })
    }

    /// 主面板搜索框左边的退出按钮：按钮自己转一圈，转完再整窗淡出退出
    @objc private func quitTapped() {
        guard !isRestarting else { return }
        isRestarting = true
        quitButton.playTurn()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            self?.quitApp()
        }
    }

    /// 「退出启动台」：图标一颗颗往里收，面板整体缩一点再淡出，收完退出进程
    func quitApp() {
        closeSettings()
        guard let window else { NSApp.terminate(nil); return }
        let curve = CAMediaTimingFunction(controlPoints: 0.40, 0.0, 0.20, 1.0)

        if let grid {
            for (index, item) in grid.allItemViews.enumerated() {
                item.playStaggerOut(delay: Double(min(index, 28)) * 0.008,
                                    duration: 0.22,
                                    scale: 0.82)
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let zoom = CABasicAnimation(keyPath: "transform")
        zoom.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        zoom.toValue = NSValue(caTransform3D: CATransform3DMakeScale(0.94, 0.94, 1))
        zoom.duration = 0.40
        zoom.timingFunction = curve
        layer?.add(zoom, forKey: "quitZoomOut")
        CATransaction.commit()

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.40
            ctx.timingFunction = curve
            window.animator().alphaValue = 0
        }, completionHandler: {
            NSApp.terminate(nil)
        })
        // 兜底：万一窗口动画没回调，也别赖着不走
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { NSApp.terminate(nil) }
    }

    private func layoutSettingsPanel(_ panel: SettingsPanelView) {
        let size = panel.intrinsicContentSize
        var x = settingsButton.frame.maxX - size.width
        x = max(16, min(x, bounds.width - 16 - size.width))
        // 齿轮按钮上沿往下让 24pt：面板贴着按钮下方，不压搜索框
        let y = settingsButton.frame.minY - 24 - size.height
        panel.frame = NSRect(x: x, y: max(16, y), width: size.width, height: size.height)
    }

    /// 设置面板开着时，点面板外面只收面板，不收启动台
    func consumeClick(at pointInWindow: NSPoint) -> Bool {
        // 更新卡片开着：卡片内照常点，卡片外等于「稍后」
        if let panel = updatePanel {
            let local = convert(pointInWindow, from: nil)
            if !panel.frame.contains(local), panel.allowsEscape { dismissUpdatePanel() }
            return true
        }
        // 卸载卡片开着：点卡片外等于取消（正在卸载时不理，免得结果看不见）
        if let box = uninstallBox {
            let local = convert(pointInWindow, from: nil)
            if !box.frame.contains(local), box.allowsDismiss { dismissUninstall() }
            return true
        }
        // 改名/新建的输入卡片开着：卡片里照常输入，点到卡片外面等于取消，别顺手把启动台也关了
        if let box = promptBox {
            let local = convert(pointInWindow, from: nil)
            if !box.frame.contains(local) { dismissPrompt() }
            return true
        }
        // 文件夹开着：卡片内的点击归文件夹自己，卡片外（主面板外那片）等于关文件夹
        if let overlay = folderOverlay {
            if !overlay.containsWindowPoint(pointInWindow) { closeFolder() }
            return true
        }
        // 面板正在收回的 0.2s 里：只有点在图标/控件上才吞掉（防止误开 app），
        // 点空白照常走「关启动台」——以前这里一律 return true，用户刚关完文件夹再点空白就没反应
        if CACurrentMediaTime() < folderDismissEnd {
            return !isBackgroundPoint(pointInWindow)
        }
        guard let panel = settingsPanel else { return false }
        let local = convert(pointInWindow, from: nil)
        if panel.frame.contains(local) || settingsButton.frame.contains(local) || restartButton.frame.contains(local) || undoButton.frame.contains(local) || quitButton.frame.contains(local) { return false }
        // 设置面板开着时点空白：只收设置面板，启动台留着
        closeSettings()
        return true
    }

    /// 设置面板开着时，主面板任何操作都不该生效：
    /// 面板外的点击只用来收起面板，并且要把这一下吞掉（不然还会落到图标上）。
    func settingsBlocksClick(at pointInWindow: NSPoint) -> Bool {
        guard let panel = settingsPanel else { return false }
        if panel.frame.contains(convert(pointInWindow, from: nil)) { return false }
        closeSettings()
        return true
    }

    func setGlassTransparency(_ value: Double) {
        glassTransparency = max(0, min(100, value))
        UserDefaults.standard.set(glassTransparency, forKey: "LaunchpadGlassTransparency")
        applyGlassTransparency()
        model.pushSettingsToCloud()
    }

    func setFolderGlassTransparency(_ value: Double) {
        folderGlassTransparency = max(0, min(100, value))
        UserDefaults.standard.set(folderGlassTransparency, forKey: "LaunchpadFolderGlassTransparency")
        folderOverlay?.applyTheme(dark: isDark, transparency: folderGlassTransparency, blur: blurStrength)
        model.pushSettingsToCloud()
    }

    /// 灰遮罩强度：0 = 完全透明，50 = 原观感（深 0.26 / 浅 0.14），100 = 明显压暗
    private func applyScrim() {
        let factor = max(0, min(1.4, scrimStrength / 50))
        let color = isDark
            ? NSColor(calibratedWhite: 0.0, alpha: 0.26 * factor)
            : NSColor(calibratedWhite: 0.42, alpha: 0.14 * factor)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimView.layer?.backgroundColor = color.cgColor
        CATransaction.commit()
    }

    func setScrimStrength(_ value: Double) {
        scrimStrength = max(0, min(100, value))
        UserDefaults.standard.set(scrimStrength, forKey: "LaunchpadScrimStrength")
        applyScrim()
        model.pushSettingsToCloud()
    }

    private func applyBlur() {
        desktopCacheKey = ""
        desktopCacheImage = nil
        needsLayout = true
        updateDesktopBackdrop()
    }

    // MARK: 主面板真模糊：拍桌面 → 裁出面板那块 → CIGaussianBlur

    /// 在面板出现之前拍一张屏幕，避免把自己拍进去
    func captureDesktopBehind(_ frame: NSRect) {
        guard !usesSystemGlass else { return }
        desktopShot = nil
        desktopCacheKey = ""
        desktopCacheImage = nil
        desktopTargetFrame = frame
        let center = NSPoint(x: frame.midX, y: frame.midY)
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(center, $0.frame, false) }) ?? NSScreen.main,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let shot = CGDisplayCreateImage(CGDirectDisplayID(number.uint32Value)) else {
            return
        }
        // 没有录屏权限时拿到的是一张全黑图，这时退回系统材质的玻璃
        let luma = LaunchpadView.averageLuma(shot)
        if ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" {
            FileHandle.standardError.write("[LP] captureAt param=\(frame) win=\(String(describing: window?.frame)) visible=\(String(describing: window?.isVisible))\n".data(using: .utf8)!)
        }
        if ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" {
            FileHandle.standardError.write("[LP] capture \(shot.width)x\(shot.height) luma=\(luma)\n".data(using: .utf8)!)
        }
        if luma < 0.02 { return }
        desktopShot = shot
        desktopShotFrame = screen.frame
        updateDesktopBackdrop()
    }

    /// 没有真素材时的兜底：按档换材质
    private func applyFallbackMaterial() {
        guard let effect = backdrop as? NSVisualEffectView else { return }
        let v = max(0, min(100, blurStrength))
        effect.material = v < 34 ? .underWindowBackground : (v < 67 ? .popover : .sidebar)
    }

    private static func averageLuma(_ cg: CGImage) -> Double {
        let w = 16, h = 16
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 1 }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0
        for i in stride(from: 0, to: buf.count, by: 4) {
            sum += (0.299 * Double(buf[i]) + 0.587 * Double(buf[i + 1]) + 0.114 * Double(buf[i + 2])) / 255
        }
        return sum / Double(w * h)
    }

    private func updateDesktopBackdrop() {
        desktopView.frame = bounds
        if usesSystemGlass {
            // 系统玻璃自己采样桌面，这里完全不碰屏幕，也就不需要录屏权限
            desktopView.image = nil
            desktopView.isHidden = true
            return
        }
        if usesSystemGlass, blurStrength <= 2 {
            // 纯系统玻璃模式：把活桌面交给 NSGlassEffectView，自己不再叠一层预先糊好的图
            desktopView.image = nil
            desktopView.isHidden = true
            return
        }
        guard let shot = desktopShot, let window, bounds.width > 8, bounds.height > 8 else {
            // 拍不到屏幕（没给录屏权限）时，退回系统材质，至少让滑杆还有档位变化
            desktopView.isHidden = true
            applyFallbackMaterial()
            return
        }
        let winFrame = window.isVisible ? window.frame : desktopTargetFrame
        let scale = CGFloat(shot.width) / max(1, desktopShotFrame.width)
        var region = CGRect(
            x: (winFrame.minX - desktopShotFrame.minX) * scale,
            y: (desktopShotFrame.maxY - winFrame.maxY) * scale,
            width: winFrame.width * scale,
            height: winFrame.height * scale
        )
        region = region.intersection(CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)))
        guard region.width > 8, region.height > 8 else {
            desktopView.isHidden = true
            return
        }
        let raw = CGFloat(max(0, min(100, blurStrength)))
        let radius = usesSystemGlass ? (1.2 + raw * 0.46) : (2 + raw * 0.78)
        let key = "\(Int(region.minX))_\(Int(region.minY))_\(Int(region.width))_\(Int(region.height))_\(Int(radius))"
        if key == desktopCacheKey, let cached = desktopCacheImage {
            desktopView.image = NSImage(cgImage: cached, size: bounds.size)
            desktopView.isHidden = false
            return
        }
        guard let blurred = LaunchpadView.blurredRegion(shot, region: region, radius: radius) else {
            desktopView.isHidden = true
            return
        }
        desktopCacheKey = key
        desktopCacheImage = blurred
        desktopView.image = NSImage(cgImage: blurred, size: bounds.size)
        desktopView.isHidden = false
        if ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" {
            FileHandle.standardError.write("[LP] blur region=\(region) radius=\(radius)\n".data(using: .utf8)!)
        }
    }

    private static func blurredRegion(_ cg: CGImage, region: CGRect, radius: CGFloat) -> CGImage? {
        let ci = CIImage(cgImage: cg)
        let crop = CGRect(
            x: region.minX,
            y: CGFloat(cg.height) - region.maxY,
            width: region.width,
            height: region.height
        ).integral.intersection(ci.extent)
        guard crop.width > 2, crop.height > 2 else { return nil }
        var cropped = ci.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        // 液态玻璃：颜色比普通毛玻璃更活，再轻微放大一点，像透过厚玻璃看
        cropped = cropped.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.24,
            kCIInputContrastKey: 1.05,
            kCIInputBrightnessKey: 0.01
        ])
        let rect0 = CGRect(x: 0, y: 0, width: crop.width, height: crop.height)
        let zoom: CGFloat = 1.035
        let cx = rect0.width / 2, cy = rect0.height / 2
        cropped = cropped.transformed(by: CGAffineTransform(translationX: cx, y: cy)
            .scaledBy(x: zoom, y: zoom)
            .translatedBy(x: -cx, y: -cy))
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        filter.setValue(cropped.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(radius, forKey: kCIInputRadiusKey)
        let rect = CGRect(x: 0, y: 0, width: crop.width, height: crop.height)
        guard let output = filter.outputImage?.cropped(to: rect) else { return nil }
        return CIContext(options: nil).createCGImage(output, from: rect)
    }

    /// 给文件夹内页用：把当前面板内容拍成图，内页拿去做真实高斯模糊
    /// 内页背景用的主面板快照。整窗 cacheDisplay 是全软件重绘，一次要上百毫秒，
    /// 所以缓存起来、并且只按一半分辨率出图（反正马上要被高斯模糊掉）。
    private func snapshotBehindPanel() -> NSImage? {
        if let cached = panelBackdropCache { return cached }
        let t0 = CACurrentMediaTime()
        defer { Perf.add("snapshotBehindPanel", (CACurrentMediaTime() - t0) * 1000) }
        // 直接按半分辨率采样：points 全尺寸、像素半尺寸，cacheDisplay 一步到位，
        // 不再全分辨率拍完再缩（实测整窗全分辨率一次 ~158ms，半分辨率约 1/4）
        let hw = max(1, Int(bounds.width * 0.5))
        let hh = max(1, Int(bounds.height * 0.5))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: hw, pixelsHigh: hh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32) else { return nil }
        rep.size = bounds.size
        cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        panelBackdropCache = image
        return image
    }

    /// 100 = 磨砂最淡，越低越实
    private func applyGlassTransparency() {
        let t = max(0, min(100, glassTransparency)) / 100
        let dark = isDark
        if usesSystemGlass {
            // 控制中心那种玻璃是一整层不透明材质：把 alpha 压低会把系统的高光和折射一起稀释掉，
            // 看起来就只是一块灰蒙蒙的遮罩。这里保持材质满强度，通透度交给系统材质本身。
            backdrop.alphaValue = 1
            // 系统材质自带磨砂漫射，霜层只保留很轻的一档，避免把折射和高光压灰
            let frost = CGFloat(max(0, min(100, blurStrength)) / 100)
            glassVeil.baseColor = dark ? NSColor.black : NSColor.white
            glassVeil.intensity = frost * (dark ? 0.10 : 0.12)
            if #available(macOS 26.0, *), let glass = backdrop as? NSGlassEffectView {
                // 通透度滑杆改为调系统玻璃的色调浓度：越往下越实，越往上越清透
                glass.tintColor = t >= 0.999 ? nil : NSColor.black.withAlphaComponent(CGFloat(1 - t) * 0.22)
            }
            return
        }
        // 老系统：退回自绘模糊 + 压暗
        backdrop.alphaValue = CGFloat(0.45 + 0.55 * (1 - t))
        let veil = dark ? (0.09 + (1 - t) * 0.36) : (0.10 + (1 - t) * 0.28)
        glassVeil.baseColor = dark ? NSColor.black : NSColor.white
        glassVeil.intensity = CGFloat(veil)
    }

    // MARK: 主题

    /// 系统真实外观：图标位图由 NSWorkspace 按系统外观烘焙（绘制/App 级外观包法都改不了），
    /// 所以图标必须跟系统外观走、缓存按系统外观分桶，才能保证「桶=烘焙外观」永远一致；
    /// themeMode 只控制面板玻璃/文字配色，不决定图标深浅。
    var systemIsDark: Bool {
        // 用偏好读真实系统外观：NSApp.effectiveAppearance 会被窗口/主题外观覆盖污染，
        // 后台栅格化也拿不到；IconStore.systemIsDark 直接读 AppleInterfaceStyle，主/后台一致。
        IconStore.systemIsDark
    }

    var isDark: Bool {
        switch themeMode {
        case 1: return false
        case 2: return true
        default:
            // 以系统当前外观为准：窗口收起时它的 effectiveAppearance 可能还没更新，
            // 用 NSApp 的才能第一时间拿到切换后的结果
            let best = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
            if let best { return best == .darkAqua }
            let fallback = (window?.effectiveAppearance ?? NSApp.effectiveAppearance)
                .bestMatch(from: [.aqua, .darkAqua])
            return fallback == .darkAqua
        }
    }

    /// 仅用于自测：验证「文件夹不能拖进另一个文件夹」以及「应用仍能拖进文件夹」
    func debugFolderDropGuard() {
        var folderIdx: [Int] = []
        var appIdx: [Int] = []
        for (i, slot) in model.slots.enumerated() {
            if case .folder = slot { folderIdx.append(i) } else { appIdx.append(i) }
        }
        guard folderIdx.count >= 2 else {
            FileHandle.standardError.write("[LPDROP] 文件夹不足 2 个，跳过（\(folderIdx.count)）\n".data(using: .utf8)!)
            return
        }
        let a = folderIdx[0], b = folderIdx[1]
        let idA = model.slots[a].id
        let idB = model.slots[b].id
        let countBefore = model.slots.count
        model.drop(token: idA, at: b, centerHit: true)
        let merged = !model.slots.contains { $0.id == idA }
        let countAfter = model.slots.count
        FileHandle.standardError.write("[LPDROP] 文件夹→文件夹: 合并=\(merged) 条目 \(countBefore)→\(countAfter) B仍在=\(model.slots.contains { $0.id == idB })\n".data(using: .utf8)!)

        guard let appI = appIdx.first, let folderI = folderIdx.last else { return }
        let appID = model.slots[appI].id
        let folderID = model.slots[folderI].id
        let appsBefore = model.folder(id: UUID(uuidString: "00000000-0000-0000-0000-000000000000") ?? UUID()) == nil ? -1 : -1
        _ = appsBefore
        let targetCountBefore = { () -> Int in
            if case .folder(let f) = model.slots.first(where: { $0.id == folderID }) ?? .app("") { return f.apps.count }
            return -1
        }()
        model.drop(token: appID, at: folderI, centerHit: true)
        let targetCountAfter = { () -> Int in
            if case .folder(let f) = model.slots.first(where: { $0.id == folderID }) ?? .app("") { return f.apps.count }
            return -1
        }()
        FileHandle.standardError.write("[LPDROP] 应用→文件夹: 成员 \(targetCountBefore)→\(targetCountAfter) 应用图标已移出=\(!model.slots.contains { $0.id == appID })\n".data(using: .utf8)!)
    }

    /// 系统浅色/深色切换（含"自动"定时切换）
    @objc private func systemAppearanceChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.refreshThemeIfNeeded()
        }
    }

    /// 外观和图标不是一回事：图标位图按外观分桶缓存，必须整套重排
    func refreshThemeIfNeeded() {
        let dark = isDark
        // 图标桶跟系统外观：系统深浅变化时才整套重排（themeMode 变化走 setTheme）
        guard systemIsDark != IconStore.shared.isDark else { return }
        applyTheme()
        render(animated: false, direction: 0)
        if let overlay = folderOverlay {
            overlay.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            overlay.applyTheme(dark: dark, transparency: folderGlassTransparency, blur: blurStrength)
            overlay.refresh()
            overlay.layoutSubtreeIfNeeded()
        }
        settingsPanel?.applyTheme(dark: dark)
        settingsPanel?.needsDisplay = true
        preloadIcons()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    private func setTheme(_ mode: Int) {
        themeMode = max(0, min(2, mode))
        UserDefaults.standard.set(themeMode, forKey: "LaunchpadThemeMode")
        applyTheme()
        render(animated: false, direction: 0)
        model.pushSettingsToCloud()
    }

    private func setShowsAppLabels(_ value: Bool) {
        showsAppLabels = value
        UserDefaults.standard.set(value, forKey: "LaunchpadShowLabels")
        render(animated: false, direction: 0)
        model.pushSettingsToCloud()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
        render(animated: false, direction: 0)
        // 文件夹内页的玻璃、图标也要跟着系统外观换一套，不能停在打开时的那一版
        if let overlay = folderOverlay {
            // 显式给一套外观，系统玻璃才会换材质；置 nil 在某些情况下不会重绘
            overlay.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            overlay.applyTheme(dark: isDark, transparency: folderGlassTransparency, blur: blurStrength)
            overlay.refresh()
            overlay.layoutSubtreeIfNeeded()
        }
    }

    private func applyTheme() {
        panelBackdropCache = nil
        if let window {
            switch themeMode {
            case 1: window.appearance = NSAppearance(named: .aqua)
            case 2: window.appearance = NSAppearance(named: .darkAqua)
            default: window.appearance = nil
            }
        }

        let dark = isDark
        let sysDark = systemIsDark
        let wasDark = IconStore.shared.isDark
        // 图标桶跟系统外观（位图按系统烘焙），不跟 themeMode，避免桶与烘焙外观错位
        IconStore.shared.setAppearance(dark: sysDark)
        // 换外观会把图标桶清空：立刻重新排后台栅格化，别等翻页时才现取
        if wasDark != sysDark { preloadIcons() }
        layer?.borderWidth = 0
        rimView.isDark = dark
        rimView.needsDisplay = true

        applyScrim()

        searchBar.applyTheme(dark: dark)

        let buttonTint = dark
            ? NSColor.white.withAlphaComponent(0.96)
            : NSColor.black.withAlphaComponent(0.82)
        settingsButton.setIconTint(buttonTint)
        restartButton.setIconTint(buttonTint)
        quitButton.setIconTint(buttonTint)
        if settingsGlass == nil {
            settingsButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.22 : 0.34).cgColor
        }
        settingsButton.layer?.borderColor = (dark
            ? NSColor.white.withAlphaComponent(0.46)
            : NSColor.white.withAlphaComponent(0.80)).cgColor

        restartButton.contentTintColor = dark
            ? NSColor.white.withAlphaComponent(0.96)
            : NSColor.black.withAlphaComponent(0.82)
        if restartGlass == nil {
            restartButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.22 : 0.34).cgColor
        }
        restartButton.layer?.borderColor = (dark
            ? NSColor.white.withAlphaComponent(0.46)
            : NSColor.white.withAlphaComponent(0.80)).cgColor

        if undoGlass == nil {
            undoButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.22 : 0.34).cgColor
        }
        undoButton.layer?.borderColor = (dark
            ? NSColor.white.withAlphaComponent(0.46)
            : NSColor.white.withAlphaComponent(0.80)).cgColor
        if quitGlass == nil {
            quitButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.22 : 0.34).cgColor
        }
        quitButton.layer?.borderColor = (dark
            ? NSColor.white.withAlphaComponent(0.46)
            : NSColor.white.withAlphaComponent(0.80)).cgColor
        updateUndoButton()

        settingsPanel?.applyTheme(dark: dark)
        folderOverlay?.applyTheme(dark: dark, transparency: folderGlassTransparency, blur: blurStrength)
        applyGlassTransparency()
        applyBlur()
        settingsPanel?.needsDisplay = true
    }

    private func preloadIcons(_ slots: [Slot]? = nil) {
        let list = slots ?? model.slots
        var paths: [String] = []
        for slot in list {
            switch slot {
            case .app(let path): paths.append(path)
            case .folder(let folder): paths.append(contentsOf: folder.apps)
            }
        }
        IconStore.shared.preload(paths: paths)
    }

    // MARK: 布局

    /// 启动台刚弹出来时 app 可能还没成为前台：第一下点击也要能落到视图上，
    /// 否则这一下只用来激活 app，图标收不到，表现为「点了没反应」
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        let layoutWidthBefore = bounds.size
        super.layout()
        if layoutWidthBefore != bounds.size { panelBackdropCache = nil }
        backdrop.frame = bounds
        desktopView.frame = bounds
        updateDesktopBackdrop()
        glassVeil.frame = bounds
        rimView.frame = bounds
        rimView.cornerRadius = LaunchpadView.cardCornerRadius
        rimView.needsDisplay = true
        // 系统玻璃的圆角在窗口尺寸变化时会被重置，这里每次布局都钉回去
        if #available(macOS 26.0, *), let glass = backdrop as? NSGlassEffectView {
            if glass.cornerRadius != LaunchpadView.cardCornerRadius {
                glass.cornerRadius = LaunchpadView.cardCornerRadius
                glass.needsLayout = true
            }
            glass.layer?.cornerRadius = LaunchpadView.cardCornerRadius
            glass.layer?.cornerCurve = .continuous
        }
        dimView.frame = bounds

        let top: CGFloat = 30
        let searchWidth: CGFloat = 340
        let searchHeight: CGFloat = 40
        // 退出 + 搜索框 + 回退 + 重启 + 设置 作为一个整体居中
        let clusterWidth: CGFloat = 40 + 16 + searchWidth + 10 + 40 + 8 + 40 + 8 + 40
        searchBar.frame = NSRect(
            x: (bounds.width - clusterWidth) / 2,
            y: bounds.height - top - searchHeight,
            width: searchWidth,
            height: searchHeight
        )

        let buttonSize: CGFloat = 40
        quitButton.frame = NSRect(
            x: searchBar.frame.minX - 16 - buttonSize,
            y: searchBar.frame.minY,
            width: buttonSize,
            height: buttonSize
        )
        undoButton.frame = NSRect(
            x: searchBar.frame.maxX + 10,
            y: searchBar.frame.minY,
            width: buttonSize,
            height: buttonSize
        )
        restartButton.frame = NSRect(
            x: undoButton.frame.maxX + 8,
            y: searchBar.frame.minY,
            width: buttonSize,
            height: buttonSize
        )
        settingsButton.frame = NSRect(
            x: restartButton.frame.maxX + 8,
            y: searchBar.frame.minY,
            width: buttonSize,
            height: buttonSize
        )
        restartGlass?.frame = restartButton.frame
        settingsGlass?.frame = settingsButton.frame
        undoGlass?.frame = undoButton.frame
        quitGlass?.frame = quitButton.frame
        if let panel = settingsPanel {
            layoutSettingsPanel(panel)
        }
        if let box = promptBox {
            let size = PromptBox.boxSize
            box.frame = NSRect(x: (bounds.width - size.width) / 2,
                               y: (bounds.height - size.height) / 2,
                               width: size.width,
                               height: size.height)
        }
        if let box = uninstallBox {
            let size = box.frame.size
            box.frame = NSRect(x: (bounds.width - size.width) / 2,
                               y: (bounds.height - size.height) / 2,
                               width: size.width,
                               height: size.height)
        }
        if let panel = updatePanel {
            layoutUpdatePanel(panel)
        }

        // 顶栏与第一行图标之间留出足够的呼吸位，避免图标贴到搜索框上
        let areaTop = top + searchHeight + 16
        let bottomMargin: CGFloat = 28
        let dotsHeight: CGFloat = 20
        let areaBottom = bounds.height - bottomMargin
        let areaHeight = max(140, areaBottom - areaTop)
        pagesContainer.frame = NSRect(
            x: 0,
            y: bounds.height - areaTop - areaHeight,
            width: bounds.width,
            height: areaHeight
        )

        let dotsWidth = max(40, dots.intrinsicContentSize.width)
        dots.frame = NSRect(
            x: (bounds.width - dotsWidth) / 2,
            y: bottomMargin,
            width: dotsWidth,
            height: dotsHeight
        )

        if let grid {
            grid.frame = gridFrame(metrics: launchpadMetrics(for: gridAreaSize))
        }

        if ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" {
            let m = launchpadMetrics(for: gridAreaSize)
            let msg = "[LP] win=\(String(describing: window?.frame)) bounds=\(bounds) container=\(pagesContainer.frame) grid=\(String(describing: grid?.frame)) cols=\(m.cols) rows=\(m.rows) cell=\(m.cellWidth)x\(m.cellHeight) gridH=\(m.gridHeight)\n"
            FileHandle.standardError.write(msg.data(using: .utf8)!)
        }
    }

    /// 网格真正可用的区域（不含顶栏和底部留白）。行列度量必须按这块区域算，
    /// 否则按整张卡片算出来的 5 行会高过容器，顶部一行被裁掉半截。
    private var gridAreaSize: CGSize {
        let topAndBottom: CGFloat = 30 + 40 + 16 + 28
        return CGSize(width: bounds.width, height: max(240, bounds.height - topAndBottom))
    }

    private func gridFrame(metrics: GridMetrics) -> NSRect {
        let areaHeight = pagesContainer.bounds.height
        let y = max(0, (areaHeight - metrics.gridHeight) / 2)
        return NSRect(x: (bounds.width - metrics.gridWidth) / 2, y: y, width: metrics.gridWidth, height: metrics.gridHeight)
    }

    // MARK: 数据

    /// 搜索词变化：debounce 后过滤主面板并回到第一页。
    /// 每键都全量打分+重排会顿；停手 ~90ms 再算一次，打字过程不掉帧。
    private var queryWork: DispatchWorkItem?
    private func applyQuery(_ text: String) {
        queryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.commitQuery(text)
        }
        queryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: work)
    }

    private func commitQuery(_ text: String) {
        // 查询没变就不重渲染、不拍快照（debounce 后仍可能收到重复提交）
        if text == query, grid != nil { return }
        // 交叉淡入：先把旧网格拍成一张穿透快照盖在上面，新网格淡入、快照淡出，消除硬跳
        var oldSnap: PassthroughImageView?
        if let oldGrid = grid, oldGrid.bounds.width > 1,
           let rep = oldGrid.bitmapImageRepForCachingDisplay(in: oldGrid.bounds) {
            oldGrid.cacheDisplay(in: oldGrid.bounds, to: rep)
            if let cg = rep.cgImage {
                let iv = PassthroughImageView(frame: oldGrid.frame)
                iv.image = NSImage(cgImage: cg, size: oldGrid.bounds.size)
                iv.imageScaling = .scaleAxesIndependently
                oldSnap = iv
            }
        }
        query = text
        page = 0
        selection = 0
        render(animated: false, direction: 0)
        guard let newGrid = grid, let oldSnap else { return }
        oldSnap.frame = newGrid.frame
        pagesContainer.addSubview(oldSnap, positioned: .above, relativeTo: newGrid)
        newGrid.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            newGrid.animator().alphaValue = 1
            oldSnap.animator().alphaValue = 0
        } completionHandler: {
            oldSnap.removeFromSuperview()
        }
    }

    /// 把焦点交给搜索框（点搜索条、直接敲键盘、⌘F 都走这里）
    func focusSearch() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(searchBar.textField)
        // 激活是异步的：下一轮再补一次，窗口真正变 key 之后焦点才落得住
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeKey()
            if self.window?.firstResponder !== self.searchBar.textField.currentEditor() {
                self.window?.makeFirstResponder(self.searchBar.textField)
            }
            if let editor = self.searchBar.textField.currentEditor() as? NSTextView {
                editor.selectAll(nil)
            }
        }
    }

    /// ⌘F：把键盘焦点交到搜索条上（光标闪起来，有内容就等下一次输入整词替换）
    func focusSearchBar() {
        if folderOverlay != nil { closeFolder() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        focusSearch()
        searchBar.beginCaret()
        searchReplaceOnType = !query.isEmpty
    }

    /// 主面板任意位置直接敲字就开始搜索。
    /// 这里不依赖输入框是否真的拿到键盘焦点（窗口刚弹出时常常拿不到），
    /// 直接把字符并进查询词 —— 这样「敲字就能搜」是稳的。
    func typeToSearch(_ text: String) {
        // ⌘F 之后敲的第一个字直接把旧关键词换掉（等价于输入框全选）
        let next = searchReplaceOnType ? text : query + text
        searchReplaceOnType = false
        searchBar.setText(next)
        searchBar.beginCaret()
        searchBar.positionCaret()
        applyQuery(next)
    }

    /// 没在输入框里时按删除键：从查询词末尾删一个字
    func backspaceSearch() {
        guard !query.isEmpty else { return }
        searchReplaceOnType = false
        var next = query
        next.removeLast()
        searchBar.setText(next)
        searchBar.positionCaret()
        applyQuery(next)
    }

    var isEditingSearch: Bool { searchBar.textField.currentEditor() != nil }

    /// 仅用于验证：按给定关键字过滤一次并记录结果数量
    func debugSearchProbe(_ term: String) {
        var lines: [String] = []
        lines.append("before: query=\(query) slots=\(currentSlots().count) key=\(window?.isKeyWindow ?? false)")
        typeToSearch(term)
        lines.append("after: term=\(term) query=\(query) slots=\(currentSlots().count) gridItems=\(grid?.subviews.count ?? -1) fr=\(String(describing: window?.firstResponder.map { type(of: $0) }))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            lines.append("settled: slots=\(self?.currentSlots().count ?? -1) gridItems=\(self?.grid?.subviews.count ?? -1)")
            try? lines.joined(separator: "\n").write(toFile: "/tmp/lp_search_test.log", atomically: true, encoding: .utf8)
        }
    }

    private func currentSlots() -> [Slot] {
        model.displaySlots(query: query)
    }

    func reloadData() {
        render(animated: false, direction: 0)
    }

    /// iCloud 把另一台 Mac 的偏好同步下来后，重载本机内存里的偏好并重刷界面。
    /// 主题、标签、主/文件夹通透度、遮罩强度、六处玻璃 alpha 都随布局跨机一致。
    func reloadSyncedSettings() {
        let def = UserDefaults.standard
        themeMode = (def.object(forKey: "LaunchpadThemeMode") as? Int) ?? 1
        showsAppLabels = (def.object(forKey: "LaunchpadShowLabels") as? Bool) ?? true
        glassTransparency = (def.object(forKey: "LaunchpadGlassTransparency") as? Double) ?? 70
        folderGlassTransparency = (def.object(forKey: "LaunchpadFolderGlassTransparency") as? Double) ?? 70
        scrimStrength = (def.object(forKey: "LaunchpadScrimStrength") as? Double) ?? 50

        GlassTuning.applyAll()
        applyTheme()
        applyGlassTransparency()
        applyScrim()
        folderOverlay?.applyTheme(dark: isDark, transparency: folderGlassTransparency, blur: blurStrength)
        render(animated: false, direction: 0)

        if let panel = settingsPanel {
            panel.setThemeMode(themeMode)
            panel.setShowsLabels(showsAppLabels)
            panel.setTransparency(glassTransparency)
            panel.setFolderTransparency(folderGlassTransparency)
            panel.setScrim(scrimStrength)
            panel.refreshTuningSliders()
        }
    }

    /// 应用目录里新装/删除了 App：重排当前页。
    /// 手上正在拖、或者文件夹开着的时候先别动布局，等这一下结束再来（最多等 6 轮）
    func handleAppsDirectoryChange(retry: Int = 0) {
        guard retry < 6 else { return }
        if draggedSlot != nil || folderOverlay != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.handleAppsDirectoryChange(retry: retry + 1)
            }
            return
        }
        reloadData()
    }

    private func makeGrid(metrics: GridMetrics) -> IconGridView {
        let view = IconGridView(model: model, metrics: metrics, iconSize: metrics.cellWidth * (showsAppLabels ? 0.46 : 0.62), supportsDrag: true)
        let dark = isDark
        view.labelColor = dark
            ? NSColor.white.withAlphaComponent(0.95)
            : NSColor.black.withAlphaComponent(0.88)
        view.haloColor = dark
            ? NSColor.black.withAlphaComponent(0.65)
            : NSColor.white.withAlphaComponent(0.92)
        view.showsLabels = showsAppLabels
        view.onOpen = { [weak self] slot in self?.open(slot: slot) }
        view.onDropSlot = { [weak self, weak view] token, index, center in
            guard let self else { return }
            self.hideDockHint()
            self.removeDockMonitor()
            guard index >= 0, !token.isEmpty else { return }
            let dropPoint = view?.lastDropWindowPoint
            let draggedPath: String?? = {
                if case .app(let path) = self.model.slots.first(where: { $0.id == token }) { return path }
                return nil
            }()
            self.model.drop(token: token, at: index, centerHit: center)
            self.render(animated: false, direction: 0)
            // 落进文件夹（含拖两个应用合成的新文件夹）才播"吸收"
            if center, let path = draggedPath ?? nil,
               let point = dropPoint,
               self.folderSlotID(containing: path) != nil {
                self.playAbsorbIntoFolder(path: path, fromWindowPoint: point)
            }
        }
        view.onMenu = { [weak self] slot in self?.contextMenu(for: slot) }
        view.blankMenuProvider = { [weak self] in self?.blankMenu() }
        view.onDragMove = { [weak self] slot, point in
            self?.handleDragMove(slot: slot, pointInWindow: point)
        }
        view.onDropOutside = { [weak self] slot, point in
            self?.handleDockDrop(slot: slot, pointInWindow: point) ?? false
        }
        return view
    }

    func render(animated: Bool, direction: Int, duration: TimeInterval? = nil) {
        updateUndoButton()
        let t0 = CACurrentMediaTime()
        defer {
            let ms = (CACurrentMediaTime() - t0) * 1000
            Perf.add("render", ms)
            if ms > 4 { Perf.add("render>4ms", ms) }
        }
        // 卸载卡片开着时，文件夹内页不能提到卡片/压暗层上面，否则结果卡片会被盖到面板后面
        if let overlay = folderOverlay {
            if uninstallBox != nil {
                addSubview(overlay, positioned: .below, relativeTo: dimView)
            } else {
                addSubview(overlay, positioned: .above, relativeTo: nil)
            }
        }
        let metrics = launchpadMetrics(for: gridAreaSize)
        let slots = currentSlots()
        // 快照脏标记：内容/页/查询/外观/尺寸真变了才作废，开合文件夹复用缓存不重拍整窗
        let sig = "\(page)|\(query)|\(isDark)|\(showsAppLabels)|\(bounds.size)|" + slots.map { $0.id }.joined(separator: ",")
        if backdropSig != sig { panelBackdropCache = nil; backdropSig = sig }
        pageCount = max(1, Int(ceil(Double(max(slots.count, 1)) / Double(metrics.perPage))))
        page = min(max(page, 0), pageCount - 1)
        selection = min(max(selection, 0), max(slots.count - 1, 0))

        let start = page * metrics.perPage
        let chunk = Array(slots.dropFirst(start).prefix(metrics.perPage))

        // 非翻页渲染（搜索/选区/补位/换图）原地复用当前页视图走增量 diff，不再整页销毁重建；
        // 只有横向翻页需要新旧两页同时在场，才新建视图
        let reuseCurrent = grid != nil && (!animated || direction == 0)
            && gridMetrics == metrics && gridLabels == showsAppLabels && gridDark == isDark
        // 同内容重复 render（开面板/焦点/外观回调会连发几次）直接早退，省掉整轮配置+重排
        let chunkSig = "\(start)|\(selection)|" + chunk.map { $0.id }.joined(separator: ",")
        if reuseCurrent, !animating, slideRun == nil, !interactiveActive, chunkSig == lastRenderSig {
            return
        }
        lastRenderSig = chunkSig
        let newGrid: IconGridView
        let tBuild = CACurrentMediaTime()
        if reuseCurrent, let g = grid {
            newGrid = g
        } else {
            newGrid = makeGrid(metrics: metrics)
            gridMetrics = metrics; gridLabels = showsAppLabels; gridDark = isDark
        }
        newGrid.configure(slots: chunk, startIndex: start)
        Perf.add(reuseCurrent ? "render.reuse" : "render.new", 0)
        Perf.add("render.build", (CACurrentMediaTime() - tBuild) * 1000)
        let showIndex = selectionVisible && selection >= start && selection < start + chunk.count
        newGrid.setSelectedIndex(showIndex ? selection - start : nil)
        newGrid.frame = gridFrame(metrics: metrics)

        dots.update(count: pageCount, current: page)
        let tLayout = CACurrentMediaTime()
        // 只强制重排页容器子树；整窗 layout 会连带玻璃材质/顶栏一起重排（实测 avg 37ms），
        // 其余 chrome 标记脏交给下一轮显示周期即可
        needsLayout = true
        pagesContainer.needsLayout = true
        pagesContainer.layoutSubtreeIfNeeded()
        Perf.add("render.layout", (CACurrentMediaTime() - tLayout) * 1000)
        schedulePrewarmBackdrop()

        // 上一次滑动还没走完就来了新的翻页：先把它就地结算，再开始新的过渡
        // 注意顺序：必须先结算再取 old，否则 old 可能已经被结算移出层级，动画就落到一个孤儿身上
        if animating || slideRun != nil || interactiveActive || !neighborGrids.isEmpty {
            settleTransition()
        }

        guard let old = grid else {
            pagesContainer.addSubview(newGrid)
            grid = newGrid
            sanitizePageViews()
            return
        }

        guard animated, direction != 0 else {
            if old !== newGrid {
                old.removeFromSuperview()
                pagesContainer.addSubview(newGrid)
                grid = newGrid
            }
            sanitizePageViews()
            return
        }

        // 整页横向滑动：新页从侧边进入、旧页同向退出，同一进度驱动、绝不各自漂移
        let width = pagesContainer.bounds.width > 1 ? pagesContainer.bounds.width : pageStepWidth
        let shift = CGFloat(direction) * width
        let duration = duration ?? LaunchpadView.pageTurnDuration

        pagesContainer.addSubview(newGrid, positioned: .above, relativeTo: old)
        grid = newGrid
        let base = pageBaseX
        placePage(newGrid, offset: 0, base: base)
        placePage(old, offset: -shift, base: base)

        startSlide(duration: duration,
                   moves: [(old, 0, -shift), (newGrid, shift, 0)]) { [weak self] in
            old.removeFromSuperview()
            self?.animating = false
            self?.sanitizePageViews()
        }
    }

    /// 页面一律按 frame.origin.x 摆放。layer.transform 在图层重建/重排时会悄悄丢掉，
    /// 丢掉之后那一页就停在原位、和当前页叠在一起，也就是「闪图标」。
    private var pageBaseX: CGFloat {
        gridFrame(metrics: launchpadMetrics(for: gridAreaSize)).origin.x
    }

    private func placePage(_ view: NSView?, offset: CGFloat, base: CGFloat? = nil) {
        guard let view else { return }
        let x = (base ?? pageBaseX) + offset
        var f = view.frame
        if abs(f.origin.x - x) > 0.01 {
            f.origin.x = x
            view.frame = f
        }
    }

    private func pageOffset(_ view: NSView) -> CGFloat {
        view.frame.origin.x - pageBaseX
    }

    /// 页容器的不变量：只有 `grid` 和登记在案的邻居页可以存在；
    /// 邻居必须真的偏移一整页，孤儿一律立刻摘掉。
    /// 不这么做的话，残留的一页会停在原位和当前页叠着，看起来就是图标在闪。
    private func sanitizePageViews() {
        let width = pagesContainer.bounds.width
        let neighbors = Set(neighborGrids.values.map { ObjectIdentifier($0) })
        for view in pagesContainer.subviews {
            if view === grid { continue }
            if neighbors.contains(ObjectIdentifier(view)) {
                let offset = pageOffset(view)
                if width > 1, abs(offset) < width * 0.5 {
                    // 邻居被意外归位了：按它登记的方向重新推出去
                    let step = neighborGrids.first(where: { $0.value === view })?.key ?? 1
                    placePage(view, offset: CGFloat(step) * width)
                }
                continue
            }
            view.layer?.removeAllAnimations()
            view.removeFromSuperview()
        }
    }

    /// 把正在进行的翻页/回弹过渡就地结算：动画停在终点、回收多余页视图、清干净状态
    private func settleTransition() {
        if slideRun != nil { finishSlideImmediately() }
        guard animating || interactiveActive || !neighborGrids.isEmpty else { return }
        transitionToken += 1
        let keep = grid
        for view in pagesContainer.subviews where view !== keep {
            view.removeFromSuperview()
        }
        placePage(keep, offset: 0)
        neighborGrids.removeAll()
        slideOffset = 0
        interactiveActive = false
        animating = false
        sanitizePageViews()
    }

    /// 显式平移动画（视图-backed 图层上隐式动画会退化成瞬切）
    /// 翻页统一曲线：起手柔和、收尾缓慢，避免一下子冲到位
    static let slideCurve = CAMediaTimingFunction(controlPoints: 0.28, 0.52, 0.16, 1.0)

    /// 曲线求值：slideCurve 的 (0.28, 0.52, 0.16, 1.0) 三次贝塞尔，按 x 解 u 再取 y
    static func curveValue(_ t: CGFloat) -> CGFloat {
        let x1: CGFloat = 0.28, y1: CGFloat = 0.52, x2: CGFloat = 0.16, y2: CGFloat = 1.0
        func beziers(_ u: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
            let v = 1 - u
            return 3 * v * v * u * a + 3 * v * u * u * b + u * u * u
        }
        var lo: CGFloat = 0, hi: CGFloat = 1, u: CGFloat = t
        for _ in 0..<24 {
            let x = beziers(u, x1, x2)
            if abs(x - t) < 0.0005 { break }
            if x < t { lo = u } else { hi = u }
            u = (lo + hi) / 2
        }
        return beziers(u, y1, y2)
    }

    /// 两页一起走的翻页动画：一个 120Hz 的帧驱动同时写两页的平移量。
    /// 之前两页各挂一条 CA 动画，某一页会先贴到终点，另一页再慢慢扫过去，
    /// 中途两页图标就在同一片格子里叠在一起闪一下。共用一个进度就不会错位。
    private struct SlideRun {
        let token: Int
        let start: CFTimeInterval
        let duration: TimeInterval
        /// 每一页：视图 + 起点 + 终点（全部用同一个进度求值）
        let moves: [(view: NSView, from: CGFloat, to: CGFloat)]
        let completion: () -> Void
    }

    private var slideRun: SlideRun?
    private var slideTimer: Timer?

    private func startSlide(duration: TimeInterval,
                            moves: [(view: NSView, from: CGFloat, to: CGFloat)],
                            completion: @escaping () -> Void) {
        finishSlideImmediately()
        animating = true
        transitionToken += 1
        let run = SlideRun(token: transitionToken,
                           start: CACurrentMediaTime(),
                           duration: max(0.05, duration),
                           moves: moves,
                           completion: completion)
        slideRun = run
        lastTickTime = 0
        applySlide(run, progress: 0)
        let fps = min(120, max(60, window?.screen?.maximumFramesPerSecond ?? 60))
        let timer = Timer(timeInterval: 1.0 / Double(fps), repeats: true) { [weak self] _ in
            self?.tickSlide()
        }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        slideTimer = timer
    }

    private func applySlide(_ run: SlideRun, progress: CGFloat) {
        let e = LaunchpadView.curveValue(progress)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let base = pageBaseX
        for move in run.moves {
            let x = move.from + (move.to - move.from) * e
            placePage(move.view, offset: x, base: base)
        }
        CATransaction.commit()
    }

    private var lastTickTime: CFTimeInterval = 0
    private func tickSlide() {
        let now = CACurrentMediaTime()
        if lastTickTime > 0 {
            let gap = (now - lastTickTime) * 1000
            Perf.add("tickGap", gap)
            if gap > 12 { Perf.add("tickGap>12ms", gap) }
        }
        lastTickTime = now
        defer { Perf.dump("slide end") }
        guard let run = slideRun, run.token == transitionToken else {
            slideTimer?.invalidate()
            slideTimer = nil
            return
        }
        let progress = CGFloat((CACurrentMediaTime() - run.start) / run.duration)
        if progress >= 1 {
            applySlide(run, progress: 1)
            slideTimer?.invalidate()
            slideTimer = nil
            slideRun = nil
            run.completion()
            return
        }
        applySlide(run, progress: progress)
    }

    /// 一步跳到终点（被新手势打断时用），避免两页停在半路
    private func finishSlideImmediately() {
        guard let run = slideRun else { return }
        slideTimer?.invalidate()
        slideTimer = nil
        slideRun = nil
        applySlide(run, progress: 1)
        transitionToken += 1
        run.completion()
    }

    // MARK: 跟手滑动翻页

    private var slideOffset: CGFloat = 0
    private var neighborGrids: [Int: IconGridView] = [:]
    private var scrollIdleTimer: Timer?
    private var interactiveActive = false
    /// 本次手势累计横向位移：抬手时用「位移够了」或「滑动够远」任一条件就翻页
    private var gestureDelta: CGFloat = 0
    private var transitionToken = 0
    /// 最近一次有效的页宽：布局还没跑完时 bounds 可能是 0，不能拿来算位移
    private var cachedPageWidth: CGFloat = 0
    private var pageStepWidth: CGFloat {
        let w = pagesContainer.bounds.width
        if w > 1 { cachedPageWidth = w }
        return cachedPageWidth
    }
    private var lastInvariantIssue = ""
    /// 打开 app 的动画窗口期：这期间不再响应新的打开，避免连点连开
    private var openingUntil: CFTimeInterval = 0
    private var iconObserver: NSObjectProtocol?
    private var perfTimer: Timer?
    /// 主面板快照缓存：只有内容/主题/尺寸变了才失效
    private var panelBackdropCache: NSImage?
    /// 上一次关掉的面板：同内容再打开直接复用，省掉整块重建（约 30ms）
    private var reusableFolderPanel: FolderPanelView?
    private var reusableFolderPanelKey = ""
    /// 当前页/邻页视图复用判据：尺寸档位或外观/标签开关变了才重建，否则原地 diff 重配置
    private var gridMetrics: GridMetrics?
    private var gridLabels: Bool?
    private var gridDark: Bool?
    private var neighborMetrics: GridMetrics?
    private var neighborLabels: Bool?
    private var neighborDark: Bool?
    /// 主面板快照的内容签名：签名不变就不作废缓存，开合文件夹不再重拍整窗
    private var backdropSig: String?
    /// 上一次 render 的页内容签名：同内容重复 render 早退
    private var lastRenderSig: String?
    private var backdropPrewarmWork: DispatchWorkItem?

    /// 触控板滚动：页面跟手位移，松手吸附到相邻页或回弹
    func interactiveScroll(delta: CGFloat, ended: Bool) {
        // 重开后的屏蔽期：收起前残留的触控板惯性事件会在重开后才送达，
        // 不挡掉就会把刚归位的第一页又推走（表现为"重开停在旧页"）
        guard CACurrentMediaTime() >= scrollGraceUntil else { return }
        guard folderOverlay == nil, query.isEmpty else { return }
        let width = pagesContainer.bounds.width
        guard width > 0, grid != nil else { return }

        // 上一页的提交动画还在跑：立刻结算，让这次手势马上接管（可打断）
        if animating || slideRun != nil { settleTransition() }

        if !interactiveActive || neighborGrids.isEmpty {
            prepareNeighbors()
            interactiveActive = true
            gestureDelta = 0
        }
        gestureDelta += delta

        // 有相邻页的方向可整页位移；到头的方向给一点阻尼回弹，别一声不响
        let lowerBound: CGFloat = neighborGrids[1] != nil ? -width : 0
        let upperBound: CGFloat = neighborGrids[-1] != nil ? width : 0
        let proposed = slideOffset + delta
        if proposed < lowerBound {
            slideOffset = max(lowerBound - 28, lowerBound + (proposed - lowerBound) * 0.20)
        } else if proposed > upperBound {
            slideOffset = min(upperBound + 28, upperBound + (proposed - upperBound) * 0.20)
        } else {
            slideOffset = proposed
        }
        applySlideOffset()

        scrollIdleTimer?.invalidate()
        if ended {
            finishInteractiveScroll()
        } else {
            scrollIdleTimer = Timer.scheduledTimer(withTimeInterval: 0.20, repeats: false) { [weak self] _ in
                self?.finishInteractiveScroll()
            }
        }
    }

    private func prepareNeighbors() {
        let t0 = CACurrentMediaTime()
        defer { Perf.add("prepareNeighbors", (CACurrentMediaTime() - t0) * 1000) }
        sanitizePageViews()
        let metrics = launchpadMetrics(for: gridAreaSize)
        let slots = currentSlots()
        let width = pagesContainer.bounds.width > 1 ? pagesContainer.bounds.width : pageStepWidth
        // 尺寸档位/外观/标签开关没变就保留邻页视图原地 diff 重配置，翻页不再整页重建
        let reuseOK = neighborMetrics == metrics && neighborLabels == showsAppLabels && neighborDark == isDark
        if !reuseOK {
            for view in neighborGrids.values { view.removeFromSuperview() }
            neighborGrids.removeAll()
        }
        neighborMetrics = metrics; neighborLabels = showsAppLabels; neighborDark = isDark
        guard let current = grid else { return }
        let base = pageBaseX
        placePage(current, offset: 0, base: base)

        for step in [-1, 1] {
            let target = page + step
            guard target >= 0, target < pageCount else {
                neighborGrids[step]?.removeFromSuperview(); neighborGrids[step] = nil; continue
            }
            let start = target * metrics.perPage
            let chunk = Array(slots.dropFirst(start).prefix(metrics.perPage))
            guard !chunk.isEmpty else {
                neighborGrids[step]?.removeFromSuperview(); neighborGrids[step] = nil; continue
            }
            let view = neighborGrids[step] ?? makeGrid(metrics: metrics)
            view.configure(slots: chunk, startIndex: start)
            view.frame = gridFrame(metrics: metrics)
            if view.superview !== pagesContainer {
                pagesContainer.addSubview(view, positioned: .below, relativeTo: current)
            }
            placePage(view, offset: CGFloat(step) * width, base: base)
            neighborGrids[step] = view
        }
    }

    private func applySlideOffset() {
        let t0 = CACurrentMediaTime()
        defer { Perf.add("applySlideOffset", (CACurrentMediaTime() - t0) * 1000) }
        sanitizePageViews()
        let width = pagesContainer.bounds.width
        let base = pageBaseX
        placePage(grid, offset: slideOffset, base: base)
        placePage(neighborGrids[-1], offset: -width + slideOffset, base: base)
        placePage(neighborGrids[1], offset: width + slideOffset, base: base)
    }

    private func finishInteractiveScroll() {
        scrollIdleTimer?.invalidate()
        scrollIdleTimer = nil
        guard interactiveActive, let current = grid else { return }

        let width = pagesContainer.bounds.width
        // 两条判定任一满足就翻页：面板已滑过 12%，或这一下手势本身累计滑得够远
        let offsetThreshold = width * 0.12
        let gestureThreshold = width * 0.10
        let intent = abs(gestureDelta) >= gestureThreshold ? gestureDelta : slideOffset
        let threshold = min(offsetThreshold, gestureThreshold)
        var step = 0
        if intent <= -threshold, neighborGrids[1] != nil {
            step = 1
        } else if intent >= threshold, neighborGrids[-1] != nil {
            step = -1
        }
        gestureDelta = 0

        guard step != 0, let targetGrid = neighborGrids[step] else {
            snapBack(current: current, width: width)
            return
        }

        let metrics = launchpadMetrics(for: gridAreaSize)
        let progress = min(1, abs(slideOffset) / max(1, width))
        let duration = 0.74 + 0.20 * progress
        let rest = CGFloat(step) * width

        let fromOffset = slideOffset
        let base = pageBaseX
        placePage(targetGrid, offset: 0, base: base)
        placePage(current, offset: -rest, base: base)

        let others = neighborGrids.filter { $0.key != step }.map { $0.value }
        neighborGrids.removeAll()

        transitionToken += 1
        let token = transitionToken
        page += step
        pageCount = max(1, Int(ceil(Double(max(currentSlots().count, 1)) / Double(metrics.perPage))))
        selection = min(page * metrics.perPage, max(0, currentSlots().count - 1))
        grid = targetGrid
        // 跟手翻页不走 render，必须作废渲染签名：否则重开时 render 误判"同内容"
        // 早退，继续显示旧页网格（表现为"重开停在旧页且翻不回去"）
        lastRenderSig = nil
        dots.update(count: pageCount, current: page)
        slideOffset = 0
        interactiveActive = false
        _ = token

        startSlide(duration: duration,
                   moves: [(current, fromOffset, -rest), (targetGrid, rest + fromOffset, 0)]) { [weak self] in
            current.removeFromSuperview()
            for view in others { view.removeFromSuperview() }
            self?.animating = false
            self?.sanitizePageViews()
        }
    }

    /// 手势抬起（最后一帧增量为 0 时也要能收尾）
    func endInteractiveScroll() {
        guard interactiveActive else { return }
        finishInteractiveScroll()
    }

    /// 仅用于验证：打印页容器里每个子视图的平移量（抓"两页叠在一起"的闪烁）
    func debugPageViews() -> String {
        var parts: [String] = []
        for v in pagesContainer.subviews {
            let tx = pageOffset(v)
            let isGrid = (v === grid)
            let isNeighbor = neighborGrids.values.contains(where: { $0 === v })
            parts.append(String(format: "%@ tx=%.0f alpha=%.2f", isGrid ? "当前" : (isNeighbor ? "邻居" : "孤儿"), tx, v.alphaValue))
        }
        return "subviews=\(pagesContainer.subviews.count) [\(parts.joined(separator: " | "))]"
    }

    /// 仅用于验证：点开确认动画是否真的挂上、只触发一次
    func debugOpenAnimation() {
        let slots = currentSlots()
        guard let slot = slots.first(where: { if case .app = $0 { return true }; return false }),
              let item = grid?.itemView(forSlotID: slot.id) else {
            FileHandle.standardError.write("[LPO] no app slot\n".data(using: .utf8)!)
            return
        }
        func log(_ s: String) {
            FileHandle.standardError.write("[LPO] \(s)\n".data(using: .utf8)!)
        }
        var fires = 0
        let start = CACurrentMediaTime()
        item.playOpenConfirmation {
            fires += 1
            log(String(format: "完成 +%.0fms fires=%d", (CACurrentMediaTime() - start) * 1000, fires))
        }
        // 连点：第二次必须被吃掉
        item.playOpenConfirmation { fires += 1; log("第二次完成（不该出现）") }
        let keys = item.iconViewDebugAnimationKeys()
        log("动画键=\(keys) 连点第二次是否新增=\(keys.count > 2 ? "是" : "否")")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            log("收尾 fires=\(fires)")
        }
    }

    /// 仅用于验证：120Hz 检查页容器不变量，抓「两页叠在一起」的那一帧
    /// 必须读 presentation()（屏幕上真正渲染的位置），模型值在动画中恒等于终点，会误报。
    func debugWatchInvariants(seconds: Double = 12) {
        var tick = 0
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            tick += 1
            if Double(tick) / 120.0 > seconds { t.invalidate(); return }
            let width = self.pagesContainer.bounds.width
            guard width > 1 else { return }
            func presentationTx(_ v: NSView) -> CGFloat {
                // 现在用 frame 摆放，屏幕上就是 frame 的位置，不再有图层动画导致的偏差
                self.pageOffset(v)
            }
            var issues: [String] = []
            if self.pagesContainer.subviews.count > 2 {
                issues.append("页数=\(self.pagesContainer.subviews.count)")
            }
            // 核心不变量：任意两页在屏幕上必须至少隔开一整页，否则就是叠着
            let views = self.pagesContainer.subviews
            let xs = views.map { presentationTx($0) }
            for i in 0..<views.count {
                for j in (i + 1)..<views.count where abs(xs[i] - xs[j]) < width * 0.9 {
                    issues.append("两页只隔\(Int(abs(xs[i] - xs[j])))/w=\(Int(width))")
                }
            }
            if let g = self.grid {
                let tx = presentationTx(g)
                if abs(tx - self.slideOffset) > 2, !self.animating {
                    issues.append("当前渲染偏移\(Int(tx))≠模型\(Int(self.slideOffset))")
                }
            }
            if !issues.isEmpty {
                let key = issues.joined(separator: ",")
                if key != self.lastInvariantIssue {
                    self.lastInvariantIssue = key
                    let detail = self.debugPageViews()
                    FileHandle.standardError.write("[LPV] \(key) | page=\(self.page) slide=\(Int(self.slideOffset)) anim=\(self.animating) | \(detail)\n".data(using: .utf8)!)
                }
            } else {
                self.lastInvariantIssue = ""
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// 仅用于验证：连续乱滑（手势互相打断），最后检查有没有残留页
    func debugScrollStress() {
        guard ProcessInfo.processInfo.environment["LP_TEST_STRESS"] == "1" else { return }
        func log(_ s: String) {
            FileHandle.standardError.write("[LPT] \(s)\n".data(using: .utf8)!)
        }
        var round = 0
        func burst() {
            round += 1
            if round > 6 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                    guard let self else { return }
                    log("final page=\(self.page)/\(self.pageCount) \(self.debugPageViews())")
                }
                return
            }
            let dir: CGFloat = round % 2 == 0 ? 60 : -70
            for _ in 0..<3 { interactiveScroll(delta: dir, ended: false) }
            log("r\(round) 中 page=\(page) \(debugPageViews())")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self] in
                guard let self else { return }
                // 手势未走完就再补一下，模拟快速连滑
                self.interactiveScroll(delta: dir * 0.8, ended: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self] in
                    guard let self else { return }
                    self.endInteractiveScroll()
                    log("r\(round) 收 page=\(self.page) \(self.debugPageViews())")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { burst() }
                }
            }
        }
        burst()
    }

    /// 仅用于验证：程序化滑动，抓中间态
    func debugScrollSweep() {
        guard ProcessInfo.processInfo.environment["LP_TEST_SCROLL"] == "1" else { return }
        func log(_ s: String) {
            FileHandle.standardError.write("[LPS] \(s)\n".data(using: .utf8)!)
        }
        log("start page=\(page)/\(pageCount) \(debugPageViews())")
        var step = 0
        func tick() {
            step += 1
            if step > 8 { 
                log("before end \(debugPageViews())")
                endInteractiveScroll()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    log("after end \(self.debugPageViews())")
                }
                return
            }
            interactiveScroll(delta: -18, ended: false)
            log("step\(step) offset=\(Int(slideOffset)) \(debugPageViews())")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { tick() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { tick() }
    }

    /// 调试用状态快照
    func debugState() -> String {
        "page=\(page)/\(pageCount) anim=\(animating) interact=\(interactiveActive) offset=\(Int(slideOffset)) neighbor=\(neighborGrids.keys.sorted()) 页视图=\(pagesContainer.subviews.count)"
    }

    private func snapBack(current: NSView, width: CGFloat) {
        let progress = min(1, abs(slideOffset) / max(1, width))
        let duration = 0.36 + 0.26 * progress
        let fromOffset = slideOffset
        var moves: [(view: NSView, from: CGFloat, to: CGFloat)] = [(current, fromOffset, 0)]
        var leftovers: [NSView] = []
        for (step, view) in neighborGrids {
            let rest = CGFloat(step) * width
            moves.append((view, rest + fromOffset, rest))
            leftovers.append(view)
        }
        let base = pageBaseX
        placePage(current, offset: 0, base: base)
        for (step, view) in neighborGrids {
            placePage(view, offset: CGFloat(step) * width, base: base)
        }
        slideOffset = 0
        interactiveActive = false

        startSlide(duration: duration, moves: moves) { [weak self] in
            guard let self else { return }
            for view in leftovers { view.removeFromSuperview() }
            self.neighborGrids.removeAll()
            self.animating = false
            self.sanitizePageViews()
        }
    }

    /// 以视图中心为基准的缩放矩阵（视图图层的锚点在左下角，必须自己补偿）
    static func centeredScale(_ scale: CGFloat, size: CGSize) -> CATransform3D {
        let cx = size.width / 2
        let cy = size.height / 2
        var transform = CATransform3DIdentity
        transform = CATransform3DTranslate(transform, cx, cy, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        transform = CATransform3DTranslate(transform, -cx, -cy, 0)
        return transform
    }

    // MARK: 打开

    private func open(slot: Slot) {
        lpLog("open slot=\(slot.kindLabel)")
        switch slot {
        case .folder(let folder):
            showFolder(id: folder.id)
        case .app(let path):
            // 文件夹开着、或刚在收面板的余韵里，主面板图标都不响应
            guard folderOverlay == nil, CACurrentMediaTime() >= folderDismissEnd else { return }
            // 点了就直接拉起 app 并收起启动台：不做任何图标弹跳/确认动画
            guard openingUntil <= CACurrentMediaTime() else { return }
            openingUntil = CACurrentMediaTime() + 0.35
            model.launch(path: path)
            onRequestClose?()
        }
    }

    // MARK: 键盘

    func moveSelection(by offset: Int) {
        guard folderOverlay == nil else { return }
        let slots = currentSlots()
        guard !slots.isEmpty else { return }
        let metrics = launchpadMetrics(for: gridAreaSize)
        let next = min(max(selection + offset, 0), slots.count - 1)
        guard next != selection else { return }
        selection = next
        selectionVisible = true

        let targetPage = next / metrics.perPage
        if targetPage != page {
            let direction = targetPage > page ? 1 : -1
            page = targetPage
            render(animated: true, direction: direction)
        } else {
            grid?.setSelectedIndex(next - page * metrics.perPage)
        }
    }

    func activateSelection() {
        if let overlay = folderOverlay {
            _ = overlay
            return
        }
        let slots = currentSlots()
        guard !slots.isEmpty else { return }
        let index = min(max(selection, 0), slots.count - 1)
        open(slot: slots[index])
    }

    /// 这个点是不是落在某个图标的格子里（图案、名字、格内空隙都算）
    /// hitTest 收的是「父视图坐标」，不是自己的坐标。
    /// 卡片现在是 hostView（整屏）的子视图，原点不再在 (0,0)，
    /// 直接 hitTest(自己的坐标) 会整体偏掉一张卡片的位移 ——
    /// 于是「点在图标上」被判成空白（拖图标变成拖整块面板）、
    /// 「点在文件夹上」被判成空白（抬手把启动台关掉）。
    private func hitTestAtWindowPoint(_ pointInWindow: NSPoint) -> NSView? {
        let local = convert(pointInWindow, from: nil)
        guard let parent = superview else { return hitTest(local) }
        return parent.hitTest(convert(local, to: parent))
    }

    func isGridItemPoint(_ pointInWindow: NSPoint) -> Bool {
        guard let hit = hitTestAtWindowPoint(pointInWindow) else { return false }
        var node: NSView? = hit
        while let view = node {
            if view is IconItemView { return true }
            node = view.superview
        }
        return false
    }

    /// 判断这个点是不是「空白」：图标本体、搜索框、文件夹面板都算非空白
    var hasOpenSettings: Bool { settingsPanel != nil }
    var hasOpenPrompt: Bool { promptBox != nil }
    var hasOpenUninstall: Bool { uninstallBox != nil }

    /// 卸载卡片开着时的滚轮路由：落在卡片里放行（残留清单要能滚动），
    /// 落在卡片外吞掉，主面板不翻页。
    func uninstallAllowsScroll(at pointInWindow: NSPoint) -> Bool {
        guard let box = uninstallBox else { return false }
        return box.frame.contains(convert(pointInWindow, from: nil))
    }

    /// 点到主面板外面（桌面空白、另一块屏、别的 app）：和面板内点空白走同一套优先级
    /// 提示框 > 文件夹 > 设置面板 > 关闭启动台。返回 true 表示这一下已经被处理掉。
    func handleOutsideClick() -> Bool {
        if updatePanel != nil { dismissUpdatePanel(); return true }
        if let box = uninstallBox { if box.allowsDismiss { dismissUninstall() }; return true }
        if promptBox != nil { dismissPrompt(); return true }
        if folderOverlay != nil { closeFolder(); return true }
        if settingsPanel != nil { closeSettings(); return true }
        return false
    }

    /// 仅用于自测：把第一个格子的图标做成拖拽幽灵，压在第二个图标上，
    /// 方便截图检查玻璃底板在「和别的图标重叠」时的样子
    func debugGhostProbe() {
        guard let grid, let window else { return }
        let items = grid.subviews.compactMap { $0 as? IconItemView }
        guard items.count >= 2 else { return }
        // 优先拿文件夹当幽灵：玻璃底板只有压在瓦片上才看得出来
        var ghostIcon = items[0].icon
        var ghostGlass = false
        for slot in model.slots {
            if case .folder(let folder) = slot {
                ghostGlass = true
                ghostIcon = IconStore.shared.folderIcon(apps: folder.apps, folderID: folder.id, plateAlpha: 0.0, strokeAlpha: 0.0)
                break
            }
        }
        let src = items[0]
        let dst = items.count > 2 ? items[2] : items[1]
        let center = dst.convert(NSPoint(x: dst.bounds.midX, y: dst.bounds.midY), to: nil)
        let screen = window.convertPoint(toScreen: center)
        let side = src.glyphSide
        let ghost = DragGhost.makeWindow(icon: ghostIcon, side: side, glass: ghostGlass)
        ghost.setFrameOrigin(NSPoint(x: screen.x - side / 2, y: screen.y - side / 2))
        ghost.orderFront(nil)
        dragGhost = ghost
        let line = "ghost side=\(side) at=\(screen)\n"
        try? line.write(toFile: "/tmp/lp_ghost_probe.log", atomically: true, encoding: .utf8)
    }

    func debugOpenSettings() {
        if settingsPanel == nil { toggleSettings() }
    }

    func debugOutsideClickProbe() {
        toggleSettings()
        let opened = hasOpenSettings
        let handled = handleOutsideClick()
        lpLog("outsideProbe opened=\(opened) handled=\(handled) settings=\(hasOpenSettings) visible=\(window?.isVisible ?? false)")
    }

    func isBackgroundPoint(_ pointInWindow: NSPoint) -> Bool {
        // 文件夹面板自己处理「点外面关面板」，这里不抢
        guard folderOverlay == nil else { return false }
        if let box = promptBox, box.frame.contains(convert(pointInWindow, from: nil)) { return false }
        if uninstallBox != nil { return false }
        if let panel = updatePanel, panel.frame.contains(convert(pointInWindow, from: nil)) { return false }
        let local = convert(pointInWindow, from: nil)
        // 齿轮和重启按钮往下压 12pt 也算「点在控件上」：
        // 抖一下点到按钮边上，以前会被判成点空白，直接连启动台一起关掉
        if settingsButton.frame.insetBy(dx: -12, dy: -12).contains(local) { return false }
        if restartButton.frame.insetBy(dx: -12, dy: -12).contains(local) { return false }
        if undoButton.frame.insetBy(dx: -12, dy: -12).contains(local) { return false }
        if quitButton.frame.insetBy(dx: -12, dy: -12).contains(local) { return false }
        guard let hit = hitTestAtWindowPoint(pointInWindow) else { return true }
        // 格子里的一切都算图标：图标图、名字、以及两者之间的空隙。
        // 以前这里把「直接命中 IconItemView（也就是格子内空隙）」当成空白，
        // 于是点文件夹时只要偏出图案一点，抬手就被判成「点空白」把启动台关掉——
        // 这就是「有时候我点文件夹，启动台却关闭了」的来源。
        if isGridItemPoint(pointInWindow) { return false }
        var node: NSView? = hit
        while let view = node {
            if view is SearchBarView || view is IconItemView || view is NSSlider
                || view is NSButton || view is SettingsPanelView { return false }
            node = view.superview
        }
        return true
    }

    /// 返回 true 表示已处理（不需要关闭窗口）
    func handleEscape() -> Bool {
        if updatePanel != nil {
            // 正在下载/安装时不让 Esc 逃掉，避免半截安装
            if updatePanel?.allowsEscape != false { dismissUpdatePanel() }
            return true
        }
        if let box = uninstallBox {
            if box.allowsDismiss { dismissUninstall() }
            return true
        }
        if promptBox != nil {
            dismissPrompt()
            return true
        }
        if settingsPanel != nil {
            closeSettings()
            return true
        }
        if folderOverlay != nil {
            closeFolder()
            return true
        }
        if !query.isEmpty {
            searchBar.setText("")
            query = ""
            page = 0
            selection = 0
            render(animated: false, direction: 0)
            window?.makeFirstResponder(searchBar.textField)
            return true
        }
        return false
    }

    /// 供自检探针读当前页
    var currentPage: Int { page }
    /// 仅诊断：当前网格实际承载的起始槽位（与 page*perPage 对比可抓"页码与内容错位"）
    var debugGridStart: Int { grid?.debugStartIndex ?? -1 }

    /// 滚轮/线式滚动翻页入口：开屏屏蔽期内一律忽略，挡掉收起前残留的滚动尾巴；
    /// 圆点、键盘翻页不走这里，不受屏蔽期影响
    func wheelTurnPage(_ direction: Int) {
        guard CACurrentMediaTime() >= scrollGraceUntil else { return }
        turnPage(direction)
    }

    func turnPage(_ direction: Int) {
        guard folderOverlay == nil, query.isEmpty else { return }
        let slots = currentSlots()
        let metrics = launchpadMetrics(for: gridAreaSize)
        let total = max(1, Int(ceil(Double(max(slots.count, 1)) / Double(metrics.perPage))))
        let target = min(max(page + direction, 0), total - 1)
        guard target != page else { return }
        page = target
        selection = min(target * metrics.perPage, max(0, slots.count - 1))
        render(animated: true, direction: direction)
    }

    // MARK: 跨页拖拽

    private func handleDragMove(slot: Slot, pointInWindow: NSPoint) {
        draggedSlot = slot
        installDockMonitorIfNeeded()
        refreshDockHint(pointInWindow: pointInWindow)
        scheduleEdgePageTurn(pointInWindow: pointInWindow)
    }

    /// 图标视图只在窗口里收得到事件，指针拖到窗口外的程序坞上就没人管了；
    /// 这里挂一个本地监视器专门盯这一段，松手时按程序坞处理
    private func installDockMonitorIfNeeded() {
        guard dockMonitor == nil else { return }
        dockMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseUp {
                self.removeDockMonitor()
                let point = event.locationInWindow
                guard let slot = self.draggedSlot, let win = self.window else { return event }
                if DockPin.isPointInDock(win.convertPoint(toScreen: point)) {
                    self.handleDockDrop(slot: slot, pointInWindow: point)
                    self.cancelCrossPageDrag()
                    return nil
                }
                return event
            }
            // 指针一压到程序坞上，就把这次拖拽交给系统：
            // 之后由系统把 .app 递给 Dock，Dock 自己插入并播放它那套重排动画
            if self.attemptSystemHandoff(event: event) { return nil }
            if let win = self.window, DockPin.isPointInDock(win.convertPoint(toScreen: event.locationInWindow)) {
                lpLog("监视器：指针在坞区 slot=\(String(describing: self.draggedSlot))")
            }
            self.refreshDockHint(pointInWindow: event.locationInWindow)
            return event
        }
    }

    private func removeDockMonitor() {
        guard let monitor = dockMonitor else { return }
        NSEvent.removeMonitor(monitor)
        dockMonitor = nil
    }

    // MARK: 拖到程序坞 = 固定

    /// 指针压到程序坞上方就提示「松手固定」，离开就收起
    private func refreshDockHint(pointInWindow point: NSPoint) {
        guard let screenPoint = window?.convertPoint(toScreen: point) else { hideDockHint(); return }
        if DockPin.isPointInDock(screenPoint) {
            showDockHint()
        } else {
            hideDockHint()
        }
    }

    private func showDockHint() {
        guard dockHintView == nil else { return }
        let hint = DockHintView(text: "松手固定到程序坞")
        addSubview(hint, positioned: .above, relativeTo: nil)
        dockHintView = hint
        hint.setFrameOrigin(NSPoint(x: (bounds.width - hint.frame.width) / 2, y: 34))
        hint.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            hint.animator().alphaValue = 1
        }
    }

    private func hideDockHint() {
        guard let hint = dockHintView else { return }
        dockHintView = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            hint.animator().alphaValue = 0
        }, completionHandler: {
            hint.removeFromSuperview()
        })
    }

    // MARK: 交给系统拖拽（程序坞原生接收）

    /// 指针压到程序坞上时，把这次自定义拖拽换成一次真实的系统文件拖拽：
    /// 由系统把 .app 交给 Dock，插入、让位、动画全是 Dock 自己的，和从访达拖进去一样
    private func attemptSystemHandoff(event: NSEvent) -> Bool {
        guard !systemHandoffAttempted, let win = window else { return false }
        guard let slot = draggedSlot, case .app(let path) = slot else { return false }
        let screenPoint = win.convertPoint(toScreen: event.locationInWindow)
        guard DockPin.isPointInDock(screenPoint) else { return false }

        systemHandoffAttempted = true
        systemDragPath = path
        systemDragLastPoint = screenPoint
        hideDockHint()
        cancelEdgePageTurn()
        removeDockMonitor()
        if let monitor = dragMonitor {
            NSEvent.removeMonitor(monitor)
            dragMonitor = nil
        }
        // 把拖拽从图标视图搬到窗口这边，保证屏幕上只剩我们一个幽灵
        if dragGhost == nil, let grid, let taken = grid.takeOverActiveDrag() {
            draggedSlot = taken.slot
            showDragGhost(icon: taken.icon, size: taken.size, glass: false)
        }

        let side = max(24, dragGhost?.frame.width ?? 64)
        let local = convert(event.locationInWindow, from: nil)
        let item = NSDraggingItem(pasteboardWriter: URL(fileURLWithPath: path) as NSURL)
        item.setDraggingFrame(NSRect(x: local.x - side / 2, y: local.y - side / 2,
                                    width: side, height: side),
                              contents: IconStore.shared.icon(for: path))
        lpLog("handoff begin path=\(path) side=\(side) at=\(screenPoint)")
        beginDraggingSession(with: [item], event: event, source: self)
        lpLog("handoff begin 返回 began=\(systemDragSessionBegan)")

        // beginDraggingSession 是立刻返回的，willBeginAt 随后才到；
        // 给一点宽限期再看：真没起来才退回老办法写配置（保证一定能固定上）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, !self.systemDragSessionBegan, let pending = self.systemDragPath else { return }
            lpLog("系统拖拽没起来，兜底写配置")
            self.finishSystemHandoff(path: pending, screenPoint: screenPoint, fallbackPin: true)
        }
        startSystemDragWatchdog(path: path)
        return true
    }

    /// 交接收尾：幽灵、缝、监视器全都清掉；需要时按老办法兜底固定
    private func finishSystemHandoff(path: String, screenPoint: NSPoint, fallbackPin: Bool) {
        restoreWindowLevel()
        dragGhost?.orderOut(nil)
        dragGhost = nil
        draggedSlot = nil
        systemDragPath = nil
        systemDragSessionBegan = false
        systemHandoffAttempted = false
        grid?.cancelDragState()
        hideDockHint()
        guard fallbackPin, DockPin.isPointInDock(screenPoint) else { return }
        let screen = window?.screen ?? NSScreen.main
        let landing = screen.flatMap { DockPin.landing(forDropX: screenPoint.x, on: $0) }
        lpLog("兜底写配置 index=\(String(describing: landing?.index))")
        applyDockPin(path: path, insertAt: landing?.index)
    }

    /// 松手落在程序坞里：固定这个应用，本次拖拽到此结束
    private func handleDockDrop(slot: Slot, pointInWindow point: NSPoint) -> Bool {
        defer {
            hideDockHint()
            removeDockMonitor()
        }
        guard case .app(let path) = slot, let win = window else { return false }
        let screenPoint = win.convertPoint(toScreen: point)
        guard DockPin.isPointInDock(screenPoint) else { return false }
        cancelEdgePageTurn()
        grid?.cancelDragState()
        pinToDockWithSuck(path: path, screenPoint: screenPoint)
        return true
    }

    /// 拖到坞上松手：按 LaunchOS 的做法直接写 Dock 配置并重启 Dock，
    /// 图标就出现在你放下的那一格（系统重启 Dock 时自带它自己那套重排效果）
    private func pinToDockWithSuck(path: String, screenPoint: NSPoint) {
        let screen = window?.screen ?? NSScreen.main
        let landing = screen.flatMap { DockPin.landing(forDropX: screenPoint.x, on: $0) }
        applyDockPin(path: path, insertAt: landing?.index)
    }

    private func applyDockPin(path: String, insertAt index: Int? = nil) {
        switch DockPin.pin(appAtPath: path, insertAt: index) {
        case .pinned: flashDockHint("已固定到程序坞")
        case .already: flashDockHint("程序坞里已经有它了")
        case .failed(let message): flashDockHint("固定失败：\(message)")
        }
    }

    /// 固定结果闪一下就走
    private func flashDockHint(_ text: String) {
        hideDockHint()
        let hint = DockHintView(text: text)
        addSubview(hint, positioned: .above, relativeTo: nil)
        hint.setFrameOrigin(NSPoint(x: (bounds.width - hint.frame.width) / 2, y: 34))
        hint.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            hint.animator().alphaValue = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                hint.animator().alphaValue = 0
            }, completionHandler: {
                hint.removeFromSuperview()
            })
        }
    }


    /// 指针进到左右边缘带里并停住一小会儿 → 翻到相邻页；离开就取消
    private func scheduleEdgePageTurn(pointInWindow point: NSPoint) {
        guard folderOverlay == nil, query.isEmpty else { cancelEdgePageTurn(); return }
        let local = convert(point, from: nil)
        let area = pagesContainer.frame
        guard local.y >= area.minY - 20, local.y <= area.maxY + 20 else { cancelEdgePageTurn(); return }

        let band = LaunchpadView.dragEdgeBand
        var direction = 0
        if local.x > bounds.width - band { direction = 1 }
        else if local.x < band { direction = -1 }
        guard direction != 0 else { cancelEdgePageTurn(); return }

        let canTurn: Bool = {
            let slots = currentSlots()
            let metrics = launchpadMetrics(for: gridAreaSize)
            let total = max(1, Int(ceil(Double(max(slots.count, 1)) / Double(metrics.perPage))))
            let target = page + direction
            return target >= 0 && target < total
        }()
        guard canTurn else { cancelEdgePageTurn(); return }
        if dragEdgeDirection == direction, dragEdgeWork != nil { return }

        cancelEdgePageTurn()
        dragEdgeDirection = direction
        let work = DispatchWorkItem { [weak self] in
            self?.dragEdgeWork = nil
            self?.pageTurnWhileDragging(direction: direction)
        }
        dragEdgeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + LaunchpadView.dragEdgeDwell, execute: work)
    }

    private func cancelEdgePageTurn() {
        dragEdgeWork?.cancel()
        dragEdgeWork = nil
        dragEdgeDirection = 0
    }

    /// 真翻：第一次翻页把拖拽从图标视图交接给窗口级监视器，之后每次只换页
    private func pageTurnWhileDragging(direction: Int) {
        guard folderOverlay == nil else { return }
        let slots = currentSlots()
        let metrics = launchpadMetrics(for: gridAreaSize)
        let total = max(1, Int(ceil(Double(max(slots.count, 1)) / Double(metrics.perPage))))
        let target = page + direction
        guard target >= 0, target < total else { return }

        if dragGhost == nil {
            guard let grid, let taken = grid.takeOverActiveDrag() else { return }
            draggedSlot = taken.slot
            var ghostIcon = taken.icon
            var ghostGlass = false
            if case .folder(let folder) = taken.slot {
                ghostGlass = true
                ghostIcon = IconStore.shared.folderIcon(apps: folder.apps, folderID: folder.id, plateAlpha: 0.0, strokeAlpha: 0.0)
            }
            showDragGhost(icon: ghostIcon, size: taken.size, glass: ghostGlass)
            installDragMonitor()
            logDrag("handover slot=\(taken.slot.id) size=\(taken.size)")
        }

        page = target
        selection = min(page * metrics.perPage, max(0, slots.count - 1))
        render(animated: true, direction: direction, duration: LaunchpadView.dragPageTurnDuration)
        logDrag("page -> \(page)/\(total) dir=\(direction)")
    }

    private func showDragGhost(icon: NSImage, size: CGFloat, glass: Bool = false) {
        let side = max(24, size)
        let panel = DragGhost.makeWindow(icon: icon, side: side, glass: glass)

        let screen = NSEvent.mouseLocation
        panel.setFrameOrigin(NSPoint(x: screen.x - side / 2, y: screen.y - side / 2))
        panel.orderFront(nil)
        dragGhost = panel
    }

    private func updateDragGhost() {
        guard let panel = dragGhost else { return }
        let screen = NSEvent.mouseLocation
        let side = panel.frame.width
        panel.setFrameOrigin(NSPoint(x: screen.x - side / 2, y: screen.y - side / 2))
    }

    /// 翻页之后原图标视图已经不在窗口里，用本地监视器把这次拖拽接着跟手
    private func installDragMonitor() {
        guard dragMonitor == nil else { return }
        dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self, self.dragGhost != nil else { return event }
            if event.type == .leftMouseUp {
                self.finishCrossPageDrag(pointInWindow: event.locationInWindow)
            } else {
                if self.attemptSystemHandoff(event: event) { return nil }
                self.updateDragGhost()
                let slotID = self.draggedSlot?.id ?? ""
                self.grid?.dragHighlight(at: event.locationInWindow, sourceID: slotID)
                self.scheduleEdgePageTurn(pointInWindow: event.locationInWindow)
            }
            return nil
        }
    }

    private func finishCrossPageDrag(pointInWindow point: NSPoint) {
        cancelEdgePageTurn()
        if let slot = draggedSlot, let win = window,
           DockPin.isPointInDock(win.convertPoint(toScreen: point)) {
            draggedSlot = nil
            if let monitor = dragMonitor {
                NSEvent.removeMonitor(monitor)
                dragMonitor = nil
            }
            dragGhost?.orderOut(nil)
            dragGhost = nil
            grid?.cancelDragState()
            hideDockHint()
            if case .app(let path) = slot {
                pinToDockWithSuck(path: path, screenPoint: win.convertPoint(toScreen: point))
            }
            return
        }
        if let lift = liftOut {
            liftOut = nil
            if let monitor = dragMonitor {
                NSEvent.removeMonitor(monitor)
                dragMonitor = nil
            }
            dragGhost?.orderOut(nil)
            dragGhost = nil
            draggedSlot = nil
            finishLiftOut(lift, at: point)
            return
        }
        if let monitor = dragMonitor {
            NSEvent.removeMonitor(monitor)
            dragMonitor = nil
        }
        dragGhost?.orderOut(nil)
        dragGhost = nil

        let slotID = draggedSlot?.id ?? ""
        draggedSlot = nil
        guard let grid else { return }
        guard !slotID.isEmpty else { grid.cancelDragState(); return }

        let slots = currentSlots()
        let metrics = launchpadMetrics(for: gridAreaSize)
        let start = page * metrics.perPage
        let countOnPage = min(metrics.perPage, max(0, slots.count - start))
        // 落点在空白处 = 放到本页末尾；model.drop 只认已有下标，这里夹一下
        let appendIndex = min(start + countOnPage, max(0, slots.count - 1))
        logDrag("commit slot=\(slotID) page=\(page) append=\(appendIndex)")
        grid.dragCommitCrossPage(at: point, sourceID: slotID, appendIndex: appendIndex)
    }

    /// 仅用于验证：不靠真实鼠标，走一遍「贴边 → 翻页 → 交接 → 收尾」
    func debugCrossPageTest() {
        guard ProcessInfo.processInfo.environment["LP_TEST_XPAGE"] == "1" else { return }
        let metrics = launchpadMetrics(for: gridAreaSize)
        let slots = currentSlots()
        let total = max(1, Int(ceil(Double(max(slots.count, 1)) / Double(metrics.perPage))))
        logDrag("test start page=\(page)/\(total) slots=\(slots.count)")
        guard total > 1 else { logDrag("test abort 只有一页"); return }
        guard let grid, let first = grid.debugBeginDrag(index: 0) else { logDrag("test abort 起拖失败"); return }
        let edge = convert(NSPoint(x: bounds.width - 12, y: pagesContainer.frame.midY), to: nil)
        handleDragMove(slot: first, pointInWindow: edge)
        logDrag("test edge=\(edge)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            let ok = self.dragGhost != nil && self.page == 1
            self.logDrag("test after dwell page=\(self.page) ghost=\(self.dragGhost != nil) monitor=\(self.dragMonitor != nil) ok=\(ok)")
            self.cancelCrossPageDrag()
            self.page = 0
            self.render(animated: false, direction: 0)
            self.logDrag("test end page=\(self.page) ghost=\(self.dragGhost != nil)")
        }
    }

    /// 仅用于验证：打开文件夹后跑一遍内页换位
    func debugSortTest() {
        guard let overlay = folderOverlay else {
            FileHandle.standardError.write("[LPF2] no folder open\n".data(using: .utf8)!)
            return
        }
        overlay.debugSortTest()
    }

    /// 仅用于验证：报告主网格的图标命中区覆盖率
    func debugHitReport() -> String {
        guard let grid else { return "hit no-grid" }
        return grid.debugHitReport()
    }

    private func logDrag(_ message: String) {
        guard ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" else { return }
        FileHandle.standardError.write("[LPD] \(message)\n".data(using: .utf8)!)
    }

    /// 窗口收起 / 重开时兜底：不能留着手上的幽灵和监视器
    func cancelCrossPageDrag() {
        cancelEdgePageTurn()
        hideDockHint()
        removeDockMonitor()
        if let monitor = dragMonitor {
            NSEvent.removeMonitor(monitor)
            dragMonitor = nil
        }
        dragGhost?.orderOut(nil)
        dragGhost = nil
        draggedSlot = nil
        grid?.cancelDragState()
    }

    /// 重开后的滚动屏蔽截止时刻：挡掉收起前残留的惯性滚动事件
    private var scrollGraceUntil: CFTimeInterval = 0

    /// 收起/重开时清掉交互滚动的残留状态：否则邻页缓存还是旧页的，
    /// 重开停在记忆页后往回翻会被"到头阻尼"挡住（翻不回去）
    private func resetInteractiveScroll() {
        scrollIdleTimer?.invalidate()
        scrollIdleTimer = nil
        interactiveActive = false
        gestureDelta = 0
        slideOffset = 0
        for view in neighborGrids.values { view.removeFromSuperview() }
        neighborGrids.removeAll()
        lastRenderSig = nil
        sanitizePageViews()
    }

    func resetState() {
        cancelCrossPageDrag()
        closeFolder()
        resetInteractiveScroll()
        scrollGraceUntil = CACurrentMediaTime() + 0.35
        searchBar.setText("")
        query = ""
        page = 0
        selection = 0
        selectionVisible = false
        render(animated: false, direction: 0)
        window?.makeFirstResponder(searchBar.textField)
    }

    // MARK: 登场 / 收起动效（对齐系统 Launchpad：整层淡入淡出，全程不缩放）

    /// 卡片圆角
    static let cardCornerRadius: CGFloat = 30

    /// 登场时长：系统实测约 0.17s（60fps 下 10 帧从 0 走到 1）
    /// LP_OPEN_SLOW=倍数 可整体放慢，用于逐帧检查
    static var openAnimationDuration: TimeInterval {
        let mult = Double(ProcessInfo.processInfo.environment["LP_OPEN_SLOW"] ?? "") ?? 1
        return 0.17 * max(1, mult)
    }
    /// 收起时长：系统实测约 0.20s，比登场略长、更从容
    static let closeAnimationDuration: TimeInterval = 0.20

    /// 登场曲线：三次 easeOut，和逐帧量到的系统曲线（0.26/0.42/0.64/0.72/0.84/0.89/0.92/0.95/0.97/1.00）最贴
    private static func openEase(_ t: Double) -> Double {
        let p = max(0, min(1, t))
        return 1 - pow(1 - p, 3)
    }

    /// 系统启动台的开合就是「整层一起淡」：玻璃、图标、搜索框、页码点一起做透明度过渡，
    /// 中途透出的桌面是锐的，既不缩放也不会出现「内容先没了只剩玻璃」的暗段。
    private var foregroundViews: [NSView] {
        var views: [NSView] = [pagesContainer, searchBar, dots]
        views.append(settingsButton)
        views.append(restartButton)
        if let updatePanel { views.append(updatePanel) }
        return views
    }

    /// 登场曲线：三次 easeOut，贴合逐帧量到的系统曲线（0.26/0.42/0.64/0.72/0.84/0.89/0.92/0.95/0.97/1.00）
    private static let openTiming = CAMediaTimingFunction(controlPoints: 0.215, 0.61, 0.355, 1.0)
    private static let closeTiming = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.7, 1.0)

    /// 显示窗口前调用：整窗压到全透明（内容层保持不透明，整体一起淡，不各自为战）
    func prepareOpenAppearance() {
        dismissPrompt()
        guard let layer else { return }
        layer.removeAnimation(forKey: "appear")
        layer.removeAnimation(forKey: "disappear")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.opacity = 1
        for view in foregroundViews {
            view.wantsLayer = true
            view.layer?.removeAnimation(forKey: "appearFade")
            view.layer?.removeAnimation(forKey: "chromeRise")
            view.layer?.removeAnimation(forKey: "chromeFade")
            view.layer?.opacity = 1
        }
        CATransaction.commit()
        grid?.wantsLayer = true
        grid?.layer?.removeAnimation(forKey: "gridOut")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        grid?.layer?.transform = CATransform3DIdentity
        CATransaction.commit()
        // 图标和搜索框这一层各自先从「还没出现」的位置待着，等窗口淡进来再一起落位
        for item in grid?.allItemViews ?? [] {
            item.prepareStaggerAppearance()
        }
        for view in chromeViews {
            view.wantsLayer = true
            view.layer?.removeAnimation(forKey: "chromeRise")
            view.layer?.removeAnimation(forKey: "chromeFade")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view.layer?.opacity = 0
            view.layer?.transform = CATransform3DMakeTranslation(0, 10, 0)
            CATransaction.commit()
        }
        window?.alphaValue = 0
    }

    /// 登场：整窗 0 → 1 淡入，0.17s easeOut，不缩放
    func playOpenAppearance() {
        guard let window else { return }
        let duration = LaunchpadView.openAnimationDuration
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = LaunchpadView.openTiming
            ctx.allowsImplicitAnimation = true
            window.animator().alphaValue = 1
        }, completionHandler: nil)
        // 兜底：万一动画被系统吞掉，到点把 alpha 钉到 1
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02) { [weak self, weak window] in
            window?.alphaValue = 1
            // 登场走完、内容已 settles：趁空闲把整窗背景快照拍好，开文件夹就不再卡首拍
            self?.prewarmBackdrop()
        }
        playContentStaggerIn()
    }

    /// 面板还藏着时先把当前页格子建好：冷开那 ~50ms 建格开销移到隐藏期，展开即现成
    func prewarmIfNeeded() {
        guard let window, !window.isVisible else { return }
        guard grid == nil, model.scanCount > 0 else { return }
        render(animated: false, direction: 0)
    }

    /// 空闲期预拍整窗背景快照（开文件夹要用）；动画中/文件夹或卸载卡开着时不拍，避免拍进_transient_层
    private func prewarmBackdrop() {
        guard panelBackdropCache == nil, !animating, slideRun == nil,
              folderOverlay == nil, uninstallBox == nil,
              let window, window.isVisible else { return }
        _ = snapshotBehindPanel()
    }

    private func schedulePrewarmBackdrop() {
        backdropPrewarmWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.prewarmBackdrop() }
        backdropPrewarmWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// 兜底：动画被系统吞掉时也要把图标和顶部控件钉回可见，绝不能留在「没出现」的状态
    private func settleContentAfterStagger() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            guard let self, self.window?.isVisible == true else { return }
            for item in self.grid?.allItemViews ?? [] { item.forceStaggerSettled() }
            for view in self.chromeViews {
                view.layer?.removeAnimation(forKey: "chromeFade")
                view.layer?.removeAnimation(forKey: "chromeRise")
                view.layer?.removeAnimation(forKey: "chromeOut")
                view.layer?.opacity = 1
                view.layer?.transform = CATransform3DIdentity
            }
        }
    }

    /// 顶部那一排（搜索框 / 页码点 / 齿轮）也参与登场，别只有整窗在淡
    private var chromeViews: [NSView] { [searchBar, dots, settingsButton, restartButton] }

    /// 图标 + 顶部控件交错登场：从左上到右下扫过一遍，越靠后越晚落位
    private func playContentStaggerIn() {
        let cols = max(1, launchpadMetrics(for: gridAreaSize).cols)
        let step = Double(ProcessInfo.processInfo.environment["LP_STAGGER_SLOW"] ?? "") ?? 1
        for item in grid?.allItemViews ?? [] {
            let col = item.gridIndex % cols
            let row = item.gridIndex / cols
            let delay = min(0.10, (Double(row) * 0.016 + Double(col) * 0.004) * step)
            item.playStaggerIn(delay: delay, duration: 0.30 * max(1, step))
        }
        for (index, view) in chromeViews.enumerated() {
            guard let layer = view.layer else { continue }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 1
            layer.transform = CATransform3DIdentity
            CATransaction.commit()

            let rise = CABasicAnimation(keyPath: "transform")
            rise.fromValue = NSValue(caTransform3D: CATransform3DMakeTranslation(0, 12, 0))
            rise.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            rise.duration = 0.26
            rise.beginTime = CACurrentMediaTime() + Double(index) * 0.008 * step
            rise.fillMode = .backwards
            rise.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 0.84, 0.28, 1.0)
            layer.add(rise, forKey: "chromeRise")

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.2
            fade.beginTime = rise.beginTime
            fade.fillMode = .backwards
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(fade, forKey: "chromeFade")
        }
        settleContentAfterStagger()
    }

    /// 收起：整窗 1 → 0 淡出，同时图标从右下往左上交错退出
    func playCloseAppearance(duration: TimeInterval, completion: @escaping () -> Void) {
        guard let window else { completion(); return }
        playContentStaggerOut()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = LaunchpadView.closeTiming
            ctx.allowsImplicitAnimation = true
            window.animator().alphaValue = 0
        }, completionHandler: {
            window.alphaValue = 0
            completion()
        })
    }

    /// 收场：整个网格当成一层做一次内缩（35 个图标只用 1 个图层动画），
    /// 曲线、时长跟窗口淡出对齐，看上去是「一整块面板往后退走」而不是图标各自消失
    private func playContentStaggerOut() {
        guard let layer = grid?.layer else { return }
        for view in chromeViews { view.layer?.removeAnimation(forKey: "chromeOut") }

        let anchor = layer.anchorPoint
        let ax = anchor.x * layer.bounds.width
        let ay = anchor.y * layer.bounds.height
        var target = CATransform3DIdentity
        target = CATransform3DTranslate(target, ax, ay, 0)
        target = CATransform3DScale(target, 0.96, 0.96, 1)
        target = CATransform3DTranslate(target, -ax, -ay, 0)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()

        let shrink = CABasicAnimation(keyPath: "transform")
        shrink.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        shrink.toValue = NSValue(caTransform3D: target)
        shrink.duration = 0.18
        shrink.timingFunction = LaunchpadView.closeTiming
        layer.add(shrink, forKey: "gridOut")
    }

    /// 仅用于自测：按固定间隔采样第一个图标的呈现缩放/位移，验证过冲曲线真的在跑
    func debugStaggerProbe(label: String = "in", count: Int = 24, interval: Double = 0.03) {
        guard let item = grid?.allItemViews.first else {
            FileHandle.standardError.write("[LPSTG] 没有图标\n".data(using: .utf8)!)
            return
        }
        let base = CACurrentMediaTime()
        for i in 0...count {
            let d = Double(i) * interval
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak item, weak self] in
                let self_ref = self
                guard let item, let pres = item.layer?.presentation() else { return }
                let t = pres.transform
                let scale = sqrt(t.m11 * t.m11 + t.m12 * t.m12)
                let gridKeys = (self_ref?.grid?.layer?.animationKeys() ?? []).joined(separator: ",")
                let gridT = self_ref?.grid?.layer?.presentation()?.transform
                let gridScale = gridT.map { sqrt($0.m11 * $0.m11 + $0.m12 * $0.m12) } ?? -1
                let line = String(format: "[LPSTG] %@ t=%.2f scale=%.3f m42=%.2f keys=%@ gridKeys=%@ gridScale=%.3f\n",
                                  label, CACurrentMediaTime() - base, scale, t.m42,
                                  (item.layer?.animationKeys() ?? []).joined(separator: ","),
                                  gridKeys, gridScale)
                FileHandle.standardError.write(line.data(using: .utf8)!)
            }
        }
    }

    /// 仅用于自测：打开设置面板并渲染成 PNG，检查排版
    func debugDumpSettingsPanel(_ path: String = "/tmp/lp_settings.png") {
        toggleSettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let panel = self.settingsPanel,
                  let rep = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) else {
                FileHandle.standardError.write("[LPST] 没有面板\n".data(using: .utf8)!)
                return
            }
            panel.cacheDisplay(in: panel.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]) else { return }
            try? data.write(to: URL(fileURLWithPath: path))
            let msg = "[LPST] dump \(rep.pixelsWide)x\(rep.pixelsHigh) bounds=\(panel.bounds)\n"
            FileHandle.standardError.write(msg.data(using: .utf8)!)
        }
    }

    /// 仅用于自测：像真鼠标那样「点一下某个槽位」——事件走 NSApp 队列，
    /// 所以本地事件监视器、窗口分发、图标自己的 mouseDown/Up 全都会走一遍
    /// 自测：在窗口坐标的任意位置合成一次点击（走完整事件链，含本地监视器）
    func debugClickPoint(_ point: NSPoint) {
        let win = window?.windowNumber ?? 0
        let now = ProcessInfo.processInfo.systemUptime
        func make(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                               timestamp: now, windowNumber: win, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)
        }
        if let d = make(.leftMouseDown) { NSApp.postEvent(d, atStart: false) }
        // 抬起要和按下隔开一点：一口气灌进去 AppKit 会当成一次没有按下配对的抬起
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            if let u = make(.leftMouseUp) { NSApp.postEvent(u, atStart: false) }
        }
        lpLog("clickPoint at=\(point) bg=\(isBackgroundPoint(point)) key=\(window?.isKeyWindow ?? false) active=\(NSApp.isActive)")
    }

    /// 自测：直接走「打开这一格」的逻辑（不依赖窗口激活，能验逻辑层）
    func debugOpenSlotDirect(index: Int) {
        guard model.slots.indices.contains(index) else { lpLog("directOpen 越界"); return }
        open(slot: model.slots[index])
    }

    /// 自测：直接触发内页第一颗图标的点击回调
    func debugTriggerFolderItemClick() {
        guard let overlay = folderOverlay, overlay.debugApps.isEmpty == false else {
            lpLog("directFolderClick 没有内页图标")
            return
        }
        overlay.debugTriggerFirstItemClick()
    }

    /// 自测：点文件夹内页第一颗图标的图案中心
    func debugClickFolderFirstIcon() {
        guard let overlay = folderOverlay, let p = overlay.debugFirstIconWindowPoint else {
            lpLog("folderClick 没有内页图标")
            return
        }
        lpLog("folderClick at=\(p) apps=\(overlay.debugApps.count)")
        debugClickPoint(p)
    }

    /// 第一个文件夹在主面板上的槽位号（自测用）
    var debugFirstFolderIndex: Int? {
        model.slots.firstIndex { if case .folder = $0 { return true } else { return false } }
    }

    func debugClickSlot(index: Int, completion: (() -> Void)? = nil) {
        guard model.slots.indices.contains(index) else { return }
        let slot = model.slots[index]
        guard let item = grid?.itemView(forSlotID: slot.id) else {
            FileHandle.standardError.write("[LPCK] 找不到第 \(index) 格的视图\n".data(using: .utf8)!)
            return
        }
        // 点在图案正中间（格子正中其实是图案与名字之间的空隙，测出来不代表真点中图标）
        let inGrid = item.debugIconCenter
        let inWindow = grid?.convert(inGrid, to: nil) ?? item.convert(NSPoint(x: item.bounds.midX, y: item.bounds.midY), to: nil)
        // 合成事件这里给的 location 会被 AppKit 当成窗口坐标原样收下（实测），所以直接传窗口坐标
        let center = inWindow
        let win = window?.windowNumber ?? 0
        let now = ProcessInfo.processInfo.systemUptime
        func make(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: center, modifierFlags: [],
                               timestamp: now, windowNumber: win, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)
        }
        guard let down = make(.leftMouseDown), let up = make(.leftMouseUp) else { return }
        lpLog("click slot=\(index) kind=\(slot.kindLabel) at=\(center)")
        NSApp.postEvent(down, atStart: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            NSApp.postEvent(up, atStart: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            lpLog("after: visible=\(self?.window?.isVisible ?? false) folder=\(self?.folderOverlay != nil)")
            completion?()
        }
    }

    /// 仅用于自测：走一遍「点标题改名」——进编辑、输入、回车，并核对落库的名字
    func debugRenameFlow() {
        guard let overlay = folderOverlay else {
            FileHandle.standardError.write("[LPRN] 没有打开的文件夹\n".data(using: .utf8)!)
            return
        }
        let before = overlay.debugFolderName
        overlay.beginTitleRename()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            guard let editor = self.window?.firstResponder as? NSTextView else {
                FileHandle.standardError.write("[LPRN] 没进去编辑态 firstResponder=\(String(describing: self.window?.firstResponder))\n".data(using: .utf8)!)
                return
            }
            editor.selectAll(nil)
            editor.insertText("改名测试", replacementRange: editor.selectedRange())
            if let rep = overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds) {
                overlay.cacheDisplay(in: overlay.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: "/tmp/lp_rename.png"))
                }
            }
            // 模拟回车
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                let after = self?.folderOverlay?.debugFolderName ?? "?"
                let msg = "[LPRN] before=\(before) after=\(after)\n"
                FileHandle.standardError.write(msg.data(using: .utf8)!)
                _ = self
            }
        }
    }

    /// 仅用于自测：弹出输入卡片渲染成 PNG，核对排版
    func debugDumpPrompt(_ path: String = "/tmp/lp_prompt.png") {
        presentPrompt(title: "重命名文件夹",
                      message: "改完按回车确定，Esc 取消。",
                      initial: "示例文件夹",
                      confirmTitle: "重命名") { text in
            FileHandle.standardError.write("[LPPR] commit=\(text)\n".data(using: .utf8)!)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let box = self?.promptBox,
                  let rep = box.bitmapImageRepForCachingDisplay(in: box.bounds) else { return }
            box.cacheDisplay(in: box.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
            let msg = "[LPPR] dump \(rep.pixelsWide)x\(rep.pixelsHigh) responder=\(String(describing: self?.window?.firstResponder))\n"
            FileHandle.standardError.write(msg.data(using: .utf8)!)
        }
    }

    /// 仅用于自测：把搜索条渲染成 PNG，检查放大镜 / 占位文字有没有错位
    func debugDumpSearchBar(_ path: String = "/tmp/lp_search.png") {
        if let text = ProcessInfo.processInfo.environment["LP_SEARCH_TEXT"] {
            searchBar.setText(text)
            searchBar.layoutSubtreeIfNeeded()
            window?.makeFirstResponder(searchBar.textField)
        }
        let target = searchBar
        guard target.bounds.width > 1,
              let rep = target.bitmapImageRepForCachingDisplay(in: target.bounds) else { return }
        target.cacheDisplay(in: target.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        let msg = "[LPSB] dump \(rep.pixelsWide)x\(rep.pixelsHigh) bounds=\(target.bounds) field=\(target.textField.frame)\n"
        FileHandle.standardError.write(msg.data(using: .utf8)!)
    }

    /// 仅用于自测：把整块卡片画成 PNG，检查四角是不是圆的
    func debugDumpCard(_ path: String = "/tmp/lp_card.png") {
        layoutSubtreeIfNeeded()
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return }
        cacheDisplay(in: bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        let layerRadius = layer?.cornerRadius ?? -1
        let veilRadius = glassVeil.cornerRadius
        let veilMask = glassVeil.layer?.masksToBounds ?? false
        let rimRadius = rimView.cornerRadius
        var glassInfo = "none"
        if #available(macOS 26.0, *), let g = backdrop as? NSGlassEffectView {
            glassInfo = "glass radius=\(g.cornerRadius) frame=\(g.frame)"
        }
        let msg = "[LPCARD] dump \(rep.pixelsWide)x\(rep.pixelsHigh) bounds=\(bounds) layerR=\(layerRadius) veilR=\(veilRadius) veilMask=\(veilMask) rimR=\(rimRadius) \(glassInfo) dark=\(isDark)\n"
        FileHandle.standardError.write(msg.data(using: .utf8)!)
    }

    /// 仅用于自测：文件夹开着时，逐点打印「这一下会落到谁身上」，
/// 用来确认卡片之外整片区域都能关文件夹（落到 FolderPanelView 就是会关）
    func debugHitTestMap() {
        guard let overlay = folderOverlay else {
            FileHandle.standardError.write("[LPHIT] 没有文件夹面板\n".data(using: .utf8)!)
            return
        }
        let card = overlay.convert(overlay.panelContainer.frame, to: self)
        var lines: [String] = ["cardInSelf=\(card) bounds=\(bounds)"]
        let r = LaunchpadView.cardCornerRadius
        let pts: [NSPoint] = [
            NSPoint(x: 60, y: 60), NSPoint(x: bounds.midX, y: 30),
            NSPoint(x: bounds.width - 60, y: 60), NSPoint(x: 60, y: bounds.height - 60),
            NSPoint(x: bounds.width - 60, y: bounds.height - 60),
            NSPoint(x: card.minX - 10, y: card.midY),
            NSPoint(x: card.maxX + 10, y: card.midY),
            NSPoint(x: card.midX, y: card.minY - 10),
            NSPoint(x: card.midX, y: card.maxY + 10),
            // 卡片圆角外侧：外接矩形内、视觉上是空的
            NSPoint(x: card.minX + r * 0.15, y: card.minY + r * 0.15),
            NSPoint(x: card.maxX - r * 0.15, y: card.maxY - r * 0.15),
            NSPoint(x: card.midX, y: card.midY)
        ]
        for p in pts {
            let hit = hitTest(convert(p, to: superview))
            let name = hit.map { String(describing: type(of: $0)) } ?? "nil"
            lines.append(String(format: "p=(%.0f,%.0f) -> %@", p.x, p.y, name))
        }
        FileHandle.standardError.write(("[LPHIT] " + lines.joined(separator: " | ") + "\n").data(using: .utf8)!)
    }

    /// 仅用于自测：把当前打开的文件夹面板渲染成 PNG，检查图标是不是左对齐
    func debugDumpFolderPanel(_ path: String = "/tmp/lp_folder.png") {
        guard let overlay = folderOverlay, overlay.bounds.width > 1,
              let rep = overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds) else {
            FileHandle.standardError.write("[LPFD] 没有文件夹面板\n".data(using: .utf8)!)
            return
        }
        overlay.cacheDisplay(in: overlay.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        FileHandle.standardError.write("[LPFD] dump \(rep.pixelsWide)x\(rep.pixelsHigh) bounds=\(overlay.bounds)\n".data(using: .utf8)!)
    }

    /// 仅用于自测：根图层「此刻真正画出来的」透明度（动画中模型值恒为终点，必须读 presentation）
    func debugRootOpacity() -> CGFloat {
        CGFloat(layer?.presentation()?.opacity ?? 1)
    }

    /// 仅用于自测：把第 0 格拖进第 7 格的文件夹（走真实的落槽 + 吸收动画）
    func debugAbsorbTest() {
        guard let grid else { return }
        // 找一个普通应用 + 一个文件夹，把应用拖进文件夹正中（走真实落槽 + 吸收动画）
        guard let appIndex = model.slots.firstIndex(where: { if case .app = $0 { return true }; return false }),
              let folderIndex = model.slots.firstIndex(where: { if case .folder = $0 { return true }; return false }) else {
            FileHandle.standardError.write("[LPAB] 没找到 app/folder\n".data(using: .utf8)!)
            return
        }
        let folderCountBefore = model.slots.filter { if case .folder = $0 { return true }; return false }.count
        grid.debugSetDropPoint(NSPoint(x: bounds.midX, y: bounds.midY))
        grid.debugSimulateDrop(from: appIndex, to: folderIndex, centerHit: true)
        let folderCountAfter = model.slots.filter { if case .folder = $0 { return true }; return false }.count
        let msg = "[LPAB] appIndex=\(appIndex) folderIndex=\(folderIndex) folders \(folderCountBefore)->\(folderCountAfter) slots=\(model.slots.count)\n"
        FileHandle.standardError.write(msg.data(using: .utf8)!)
    }

    /// 仅用于自测：内容层「此刻真正画出来的」透明度
    /// （动画进行中 alphaValue 读到的是终点值，必须读 presentation 层）
    func debugForegroundAlpha() -> [CGFloat] {
        foregroundViews.map { view in
            if let presented = view.layer?.presentation()?.opacity {
                return CGFloat(presented)
            }
            return view.alphaValue
        }
    }

    // MARK: 拖入 / 拖出文件夹的过渡动画

    /// 这个路径现在落在哪个文件夹里（返回 slot id："folder:<uuid>"）
    private func folderSlotID(containing path: String) -> String? {
        for slot in model.slots {
            if case .folder(let folder) = slot, folder.apps.contains(path) {
                return "folder:" + folder.id.uuidString
            }
        }
        return nil
    }

    /// 一颗图标从 A 飞到 B：吸收（缩小淡出）和吐出（放大淡入）共用同一套
    private func flyIcon(path: String,
                         from: NSPoint, to: NSPoint,
                         fromScale: CGFloat, toScale: CGFloat,
                         fadeFrom: CGFloat, fadeTo: CGFloat,
                         duration: TimeInterval,
                         curve: CAMediaTimingFunction,
                         completion: (() -> Void)? = nil) {
        guard bounds.width > 1 else { return }
        let metrics = launchpadMetrics(for: gridAreaSize)
        let side = metrics.cellWidth * (showsAppLabels ? 0.46 : 0.62)
        let fly = NSImageView(frame: NSRect(x: from.x - side / 2, y: from.y - side / 2,
                                            width: side, height: side))
        fly.image = IconStore.shared.icon(for: path)
        fly.imageScaling = .scaleProportionallyUpOrDown
        fly.wantsLayer = true
        addSubview(fly, positioned: .above, relativeTo: nil)
        guard let layer = fly.layer else { fly.removeFromSuperview(); return }

        let startTransform = CATransform3DMakeScale(fromScale, fromScale, 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = startTransform
        layer.opacity = Float(fadeFrom)
        CATransaction.commit()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.position = CGPoint(x: to.x, y: to.y)
        layer.transform = CATransform3DMakeScale(toScale, toScale, 1)
        layer.opacity = Float(fadeTo)
        CATransaction.commit()

        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = NSValue(point: NSPoint(x: from.x, y: from.y))
        move.toValue = NSValue(point: NSPoint(x: to.x, y: to.y))

        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: startTransform)
        scale.toValue = NSValue(caTransform3D: CATransform3DMakeScale(toScale, toScale, 1))

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = fadeFrom
        fade.toValue = fadeTo

        for anim in [move, scale, fade] {
            anim.duration = duration
            anim.timingFunction = curve
            anim.fillMode = .forwards
            anim.isRemovedOnCompletion = false
            anim.isAdditive = false
        }
        layer.add(move, forKey: "flyMove")
        layer.add(scale, forKey: "flyScale")
        layer.add(fade, forKey: "flyFade")

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            fly.removeFromSuperview()
            completion?()
        }
    }

    /// 放进文件夹：图标从松手的位置被吸进文件夹，文件夹跟着弹一下
    private func playAbsorbIntoFolder(path: String, fromWindowPoint: NSPoint) {
        guard let grid, let slotID = folderSlotID(containing: path),
              let item = grid.itemView(forSlotID: slotID) else { return }
        let center = convert(NSPoint(x: item.frame.midX, y: item.frame.midY), from: grid)
        let start = convert(fromWindowPoint, from: nil)
        flyIcon(path: path, from: start, to: center,
                fromScale: 1.0, toScale: 0.30,
                fadeFrom: 0.95, fadeTo: 0,
                duration: 0.30,
                curve: CAMediaTimingFunction(name: .easeIn))
        // 图标快飞到时文件夹才弹，像被"接住"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
            guard let self, let grid = self.grid,
                  let item = grid.itemView(forSlotID: slotID) else { return }
            item.playBounce()
        }
    }

    /// 拖出文件夹：图标从卡片里长出来，落到松手的位置并弹一下
    private func playEjectFromFolder(path: String, toWindowPoint: NSPoint?) {
        let start: NSPoint
        if let overlay = folderOverlay {
            start = convert(overlay.panelCenterInSelf, from: overlay)
        } else {
            start = NSPoint(x: bounds.midX, y: bounds.midY)
        }
        let target = toWindowPoint.map { convert($0, from: nil) } ?? start
        flyIcon(path: path, from: start, to: target,
                fromScale: 0.35, toScale: 1.0,
                fadeFrom: 0, fadeTo: 1,
                duration: 0.32,
                curve: CAMediaTimingFunction(name: .easeOut))
        let appSlotID = "app:" + path
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
            self?.grid?.itemView(forSlotID: appSlotID)?.playBounce(peak: 1.10)
        }
    }

    // MARK: 右键菜单

    /// 空白处菜单：新建文件夹 / 重新扫描 / 恢复排序
    private func blankMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ActionMenuItem(title: "新建文件夹…") { [weak self] in
            self?.newFolder()
        })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(title: "重新扫描应用") { [weak self] in
            self?.model.reload()
            self?.render(animated: false, direction: 0)
        })
        menu.addItem(ActionMenuItem(title: "恢复默认排序") { [weak self] in
            self?.model.resetLayout()
            self?.render(animated: false, direction: 0)
        })
        return menu
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // 搜索框、齿轮、设置面板自身处理右键（文本菜单等），不要抢
        for v in [searchBar, settingsButton] as [NSView] where v.frame.contains(point) { _ = v; return }
        if let panel = settingsPanel, panel.frame.contains(point) { return }
        if let overlay = folderOverlay, overlay.frame.contains(point) { return }
        NSMenu.popUpContextMenu(blankMenu(), with: event, for: self)
    }

    /// 新建一个空文件夹，并直接打开它
    func newFolder() {
        NSApp.activate(ignoringOtherApps: true)
        presentPrompt(title: "新建文件夹",
                      message: "创建后把应用拖到文件夹图标中央，即可放进这个文件夹。",
                      initial: AppModel.defaultFolderName,
                      confirmTitle: "创建") { [weak self] name in
            guard let self else { return }
            if !self.query.isEmpty {
                self.searchBar.setText("")
                self.query = ""
            }
            var insertAt = self.model.slots.count
            if self.query.isEmpty {
                insertAt = min(self.model.slots.count, max(self.selection + 1, 0))
            }
            let id = self.model.createFolder(name: name, at: insertAt)

            let metrics = launchpadMetrics(for: self.gridAreaSize)
            self.page = insertAt / max(metrics.perPage, 1)
            self.selection = insertAt
            self.selectionVisible = true
            self.render(animated: false, direction: 0)
            self.showFolder(id: id)
        }
    }

    // MARK: 右键菜单

    private func contextMenu(for slot: Slot) -> NSMenu {
        let menu = NSMenu()
        // 自动启用会按 target 能否响应 action 覆盖 isEnabled，这里要自己说了算（系统应用那项要灰掉）
        menu.autoenablesItems = false

        switch slot {
        case .app(let path):
            menu.addItem(ActionMenuItem(title: "打开") { [weak self] in
                self?.model.launch(path: path)
                self?.onRequestClose?()
            })
            menu.addItem(ActionMenuItem(title: "在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            })
            menu.addItem(ActionMenuItem(title: "从启动台移除") { [weak self] in
                self?.model.remove(slotID: slot.id)
                self?.render(animated: false, direction: 0)
            })
            menu.addItem(.separator())
            let uninstall = ActionMenuItem(title: "卸载应用…") { [weak self] in
                self?.beginUninstall(path: path)
            }
            // 系统自带（SIP 保护）和启动台自己不给卸载，直接灰掉并写明原因
            if path.hasPrefix("/System/") || path.hasPrefix("/usr/") {
                uninstall.title = "卸载应用…（系统应用不可卸载）"
                uninstall.isEnabled = false
            } else if URL(fileURLWithPath: path).standardizedFileURL.path
                        == Bundle.main.bundleURL.standardizedFileURL.path {
                uninstall.title = "卸载应用…（不能卸载启动台自己）"
                uninstall.isEnabled = false
            }
            menu.addItem(uninstall)
        case .folder(let folder):
            menu.addItem(ActionMenuItem(title: "打开") { [weak self] in
                self?.showFolder(id: folder.id)
            })
            menu.addItem(ActionMenuItem(title: "重命名文件夹…") { [weak self] in
                self?.promptRename(folder: folder)
            })
            menu.addItem(ActionMenuItem(title: "解散文件夹") { [weak self] in
                self?.model.dissolveFolder(folder.id)
                self?.render(animated: false, direction: 0)
            })
        }

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(title: "重新扫描应用") { [weak self] in
            self?.model.reload()
            self?.render(animated: false, direction: 0)
        })
        menu.addItem(ActionMenuItem(title: "恢复默认排序") { [weak self] in
            self?.model.resetLayout()
            self?.render(animated: false, direction: 0)
        })
        return menu
    }

    private func promptRename(folder: FolderRef) {
        // 先按「就地改名」走：文件夹已经开着，直接把大标题拉进编辑态，改完回车即可。
        // 没开着才退回到输入卡片——那条路也给新文件夹用。
        if let overlay = folderOverlay, overlay.isShowing(folderID: folder.id) {
            overlay.beginTitleRename()
            return
        }
        presentPrompt(title: "重命名文件夹",
                      message: "改完按回车确定，Esc 取消。",
                      initial: folder.name,
                      confirmTitle: "重命名") { [weak self] name in
            guard let self else { return }
            self.model.renameFolder(id: folder.id, to: name)
            self.render(animated: false, direction: 0)
            self.folderOverlay?.refresh()
        }
    }

    // MARK: 输入卡片（改名 / 新建文件夹都在这里出，不再用 NSAlert）

    private func presentPrompt(title: String,
                               message: String,
                               initial: String,
                               confirmTitle: String,
                               onCommit: @escaping (String) -> Void) {
        dismissPrompt()
        let box = PromptBox(title: title, message: message, initial: initial, confirmTitle: confirmTitle)
        box.onCommit = { [weak self] text in
            self?.dismissPrompt()
            onCommit(text)
        }
        box.onCancel = { [weak self] in self?.dismissPrompt() }
        box.alphaValue = 0
        addSubview(box, positioned: .above, relativeTo: nil)
        promptBox = box
        let size = PromptBox.boxSize
        box.frame = NSRect(x: (bounds.width - size.width) / 2,
                           y: (bounds.height - size.height) / 2,
                           width: size.width,
                           height: size.height)
        box.focusField()
        // 缩放+淡入弹出，和卸载确认卡同一手感
        let full = box.frame
        let small = full.insetBy(dx: full.width * 0.05, dy: full.height * 0.05)
        box.frame = small
        box.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 0.70, 0.10, 1.0)
            box.animator().alphaValue = 1
            box.animator().frame = full
        }
    }

    func dismissPrompt() {
        guard let box = promptBox else { return }
        promptBox = nil
        let f = box.frame
        let shrunk = f.insetBy(dx: f.width * 0.04, dy: f.height * 0.04)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            box.animator().alphaValue = 0
            box.animator().frame = shrunk
        } completionHandler: {
            box.removeFromSuperview()
        }
    }

    // MARK: 卸载应用（本体 + 配套文件一起进废纸篓）

    /// 扫描残留要遍历目录算体积，放后台做，主线程不卡；算完再弹确认卡片
    private func beginUninstall(path: String) {
        let cacheURLs = IconStore.shared.cacheURLs(for: path)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let plan = AppUninstaller.plan(for: path)
            DispatchQueue.main.async {
                guard let self else { return }
                guard plan.canUninstall else { return }
                self.presentUninstall(plan: plan, cacheURLs: cacheURLs)
            }
        }
    }

    /// 仅用于自测：直接把某个 App 的卸载确认卡片摆出来
    func debugUninstallProbe(path: String) {
        beginUninstall(path: path)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let box = self?.uninstallBox,
                  let rep = box.bitmapImageRepForCachingDisplay(in: box.bounds) else { return }
            box.cacheDisplay(in: box.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: "/tmp/lp_uninstall_box.png"))
            }
        }
        // 仅自测：自动点确认，配合临时假 App 走完整移除动画+补位+结果卡
        if ProcessInfo.processInfo.environment["LP_TEST_UNINSTALL_CONFIRM"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                FileHandle.standardError.write("[LPANIM] confirm fire\n".data(using: .utf8)!)
                self?.uninstallBox?.onConfirm?(false)
                FileHandle.standardError.write("[LPANIM] confirm returned\n".data(using: .utf8)!)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self else { return }
                if let box = self.uninstallBox,
                   let rep = box.bitmapImageRepForCachingDisplay(in: box.bounds) {
                    box.cacheDisplay(in: box.bounds, to: rep)
                    if let data = rep.representation(using: .png, properties: [:]) {
                        try? data.write(to: URL(fileURLWithPath: "/tmp/lp_uninstall_outcome.png"))
                    }
                }
                let rep2 = self.bitmapImageRepForCachingDisplay(in: self.bounds)
                if let rep2 {
                    self.cacheDisplay(in: self.bounds, to: rep2)
                    if let data = rep2.representation(using: .png, properties: [:]) {
                        try? data.write(to: URL(fileURLWithPath: "/tmp/lp_uninstall_grid.png"))
                    }
                }
                FileHandle.standardError.write("[LPANIM] done dump\n".data(using: .utf8)!)
            }
        }
    }

    private func presentUninstall(plan: AppUninstaller.Plan, cacheURLs: [URL]) {
        dismissPrompt()
        dismissUninstall()
        if ProcessInfo.processInfo.environment["LP_TEST_UNINSTALL"] == "1" {
            var lines = ["plan name=\(plan.name) bid=\(plan.bundleID ?? "nil") leftovers=\(plan.leftovers.count)"]
            for l in plan.leftovers {
                lines.append("  [\(l.kind)] \(AppUninstaller.displayPath(l.url)) \(AppUninstaller.humanSize(l.bytes))")
            }
            try? lines.joined(separator: "\n").write(toFile: "/tmp/lp_uninstall_test.log", atomically: true, encoding: .utf8)
        }
        let box = UninstallBox(plan: plan)
        box.onCancel = { [weak self] in self?.dismissUninstall() }
        box.onDone = { [weak self] in self?.dismissUninstall() }
        box.onConfirm = { [weak self] includeLeftovers in
            guard let self else { return }
            AppUninstaller.execute(plan, includeLeftovers: includeLeftovers, willUseFinder: {
                // 等访达授权期间：只压住失焦自动隐藏，窗口保持可见，不藏窗也不抢激活访达。
                // 系统授权框（SecurityAgent）层级最高会自己盖到最前；授权完 App 自动回到活跃，
                // 玻璃正常渲染、结果卡片直接显示。藏窗+激活访达会让窗口长期失活、玻璃发黑看不到卡片。
                self.awaitingFinderAuth = true
            }) { outcome in
                if ProcessInfo.processInfo.environment["LP_TEST_UNINSTALL_CONFIRM"] == "1" {
                    FileHandle.standardError.write("[LPANIM] execute completion trashed=\(outcome.trashed.count)\n".data(using: .utf8)!)
                }
                self.awaitingFinderAuth = false
                // 窗口全程未藏起，这里只需确保焦点回到启动台、玻璃正常渲染
                if let w = self.window {
                    w.alphaValue = 1
                    w.makeKeyAndOrderFront(nil)
                    w.orderFrontRegardless()
                }
                NSApp.activate(ignoringOtherApps: true)
                NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
                let movedApp = outcome.trashed.contains {
                    $0.standardizedFileURL.path == plan.appURL.standardizedFileURL.path
                }
                let finish: () -> Void = {
                    box.showOutcome(outcome, includeLeftovers: includeLeftovers)
                    // render 重画可能把别的层提到卡片上面，这里把卡片遮罩和结果卡片钉回最上层，确保看得到
                    self.addSubview(self.uninstallDim, positioned: .above, relativeTo: nil)
                    self.addSubview(box, positioned: .above, relativeTo: nil)
                }
                if movedApp {
                    // 先让被卸载的图标缩小淡出，再重建网格、其余图标滑移补位
                    let slotID = "app:" + plan.appURL.path
                    let innerGrid = self.folderOverlay?.animationGrid
                    let mainOld = self.grid?.snapshotFrames() ?? [:]
                    let innerOld = innerGrid?.snapshotFrames() ?? [:]
                    let rebuild = {
                        self.model.purgeApp(path: plan.appURL.path)
                        IconStore.shared.forget(path: plan.appURL.path)
                        for u in cacheURLs { try? FileManager.default.removeItem(at: u) }
                        // 文件夹里少了人，内页跟着重画；文件夹被解散掉就直接收起内页
                        if let overlay = self.folderOverlay {
                            if self.model.folder(id: overlay.folderID) == nil {
                                self.closeFolder()
                            } else {
                                overlay.refresh()
                            }
                        }
                        self.render(animated: false, direction: 0)
                        self.grid?.animateReflow(from: mainOld)
                        self.folderOverlay?.animationGrid?.animateReflow(from: innerOld)
                        finish()
                    }
                    let remover = innerGrid?.itemView(forSlotID: slotID) != nil ? innerGrid : self.grid
                    if let remover {
                        remover.animateRemoval(ofSlotID: slotID, completion: rebuild)
                    } else {
                        rebuild()
                    }
                } else {
                    finish()
                }
            }
        }
        // 卸载是不可逆操作，先用卡片专用遮罩把后面压暗，让清单读得清；常规 dimView 不动
        uninstallDim.removeFromSuperview()
        addSubview(uninstallDim, positioned: .above, relativeTo: nil)
        uninstallDim.frame = bounds
        uninstallDim.layer?.backgroundColor = NSColor(calibratedWhite: 0, alpha: isDark ? 0.38 : 0.26).cgColor
        uninstallDim.layer?.removeAllAnimations()
        uninstallDim.isHidden = false
        uninstallDim.alphaValue = 0
        addSubview(box, positioned: .above, relativeTo: nil)
        uninstallBox = box
        let size = UninstallBox.boxSize(for: plan)
        let full = NSRect(x: (bounds.width - size.width) / 2,
                          y: (bounds.height - size.height) / 2,
                          width: size.width, height: size.height)
        // 缩放+淡入弹出：从略小的中心尺寸长到全尺寸，和系统确认框一个手感
        let small = full.insetBy(dx: size.width * 0.05, dy: size.height * 0.05)
        box.frame = small
        box.alphaValue = 0
        box.focus()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.3
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 0.70, 0.10, 1.0)
            box.animator().alphaValue = 1
            box.animator().frame = full
            uninstallDim.animator().alphaValue = 1
        }
    }

    func dismissUninstall() {
        guard let box = uninstallBox else { return }
        uninstallBox = nil
        let f = box.frame
        let shrunk = f.insetBy(dx: f.width * 0.04, dy: f.height * 0.04)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            box.animator().alphaValue = 0
            box.animator().frame = shrunk
            // 只淡出卡片专用遮罩；常规 dimView 全程不动，主面板不会闪
            uninstallDim.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            box.removeFromSuperview()
            // 若紧接着又开了新卡片，遮罩归新卡片管，这里不要收
            guard let self, self.uninstallBox == nil else { return }
            self.uninstallDim.isHidden = true
            self.uninstallDim.alphaValue = 0
            self.uninstallDim.removeFromSuperview()
        }
    }

    // MARK: 更新（清单比对 → 窗内提示卡片 → 一键下载覆盖）

    /// 启动时自动查一次（6 小时节流），手动点版本号则强制查
    func runAutoUpdateCheckIfNeeded() {
        guard !didRunAutoUpdateCheck else { return }
        didRunAutoUpdateCheck = true
        guard ProcessInfo.processInfo.environment["LP_NO_UPDATE_CHECK"] != "1" else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            self?.beginUpdateCheck(manual: false)
        }
    }

    func beginUpdateCheck(manual: Bool) {
        settingsPanel?.setVersionNote(manual ? "检查中…" : nil)
        UpdateChecker.shared.check(force: manual) { [weak self] result in
            guard let self else { return }
            switch result {
            case .available(let manifest):
                self.updateNote = "有新版 \(manifest.version)"
                self.settingsPanel?.setVersionNote(self.updateNote)
                self.presentUpdatePanel(manifest)
            case .upToDate(let current):
                if manual { self.settingsPanel?.flashVersionNote("已是最新 · \(current)") }
            case .failed(let message):
                if manual { self.settingsPanel?.flashVersionNote("检查失败") }
                lpLog("update: 检查失败 \(message)")
            }
        }
    }

    func presentUpdatePanel(_ manifest: UpdateManifest) {
        dismissUpdatePanel()
        // 设置面板开着就挡住卡片，先收起来，卡片单独浮在图标上
        closeSettings()
        let panel = UpdatePanel(manifest: manifest)
        panel.onLater = { [weak self] in self?.dismissUpdatePanel() }
        panel.onInstall = { [weak panel] in
            guard let panel else { return }
            UpdateChecker.shared.install(manifest,
                                         status: { text in panel.showStatus(text) },
                                         failure: { message in panel.showFailure(message) })
        }
        if ProcessInfo.processInfo.environment["LP_TEST_UPDATE_INSTALL"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { panel.triggerInstallForTest() }
        }
        panel.alphaValue = 0
        addSubview(panel, positioned: .above, relativeTo: nil)
        updatePanel = panel
        layoutUpdatePanel(panel)
        panel.frame.origin.y -= 8
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 0.70, 0.10, 1.0)
            panel.animator().alphaValue = 1
            panel.animator().frame.origin.y += 8
        }
    }

    private func layoutUpdatePanel(_ panel: UpdatePanel) {
        let size = UpdatePanel.panelSize
        panel.frame = NSRect(x: (bounds.width - size.width) / 2,
                             y: (bounds.height - size.height) / 2,
                             width: size.width,
                             height: size.height)
    }

    func dismissUpdatePanel() {
        guard let panel = updatePanel else { return }
        updatePanel = nil
        panel.removeFromSuperview()
    }

    var hasOpenUpdatePanel: Bool { updatePanel != nil }

    /// 仅用于验证：直接用假清单把卡片弹出来（不联网、不覆盖安装）
    /// 仅用于验证：显示「松手固定到程序坞」提示条，配合 LP_DUMP_CARD 截图
    func debugShowDockHint() {
        showDockHint()
    }

    /// 仅用于验证：走一遍真实的「拖到坞上松手」链路（会真的写配置、重启 Dock）
    func debugDropToDock(path: String, dropX: CGFloat? = nil) {
        guard let screen = window?.screen ?? NSScreen.main,
              let zone = DockPin.dockZone(on: screen) else { return }
        let x = dropX ?? zone.midX
        if let landing = DockPin.landing(forDropX: x, on: screen) {
            let line = "[LPSLOT] dropX=\(x) index=\(landing.index) center=\(landing.center)\n"
            FileHandle.standardError.write(line.data(using: .utf8)!)
        }
        pinToDockWithSuck(path: path, screenPoint: NSPoint(x: x, y: zone.midY))
    }

    func debugShowUpdatePanel() {
        presentUpdatePanel(UpdateManifest(version: "9.9.9",
                                          build: 999,
                                          url: "https://example.com/none.zip",
                                          notes: "搜索支持拼音首字母与模糊匹配；回车直接打开第一条；新增启动时自动检查更新。"))
    }

    /// 仅用于验证：把更新卡片画到 /tmp/lp_update.png
    func debugDumpUpdatePanel() {
        guard let panel = updatePanel else {
            FileHandle.standardError.write("[LPU] no panel\n".data(using: .utf8)!)
            return
        }
        guard let rep = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) else { return }
        panel.cacheDisplay(in: panel.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: "/tmp/lp_update.png"))
        }
        FileHandle.standardError.write("[LPU] panel=\(panel.frame)\n".data(using: .utf8)!)
    }

    /// 仅用于验证：把几组查询的排序结果写成日志，确认拼音首字母/模糊/排序都按预期
    func debugSearchRankProbe() {
        func label(_ slot: Slot) -> String {
            switch slot {
            case .app(let path): return model.info(for: path)?.name ?? (path as NSString).lastPathComponent
            case .folder(let folder): return "📁\(folder.name)"
            }
        }
        let samples = ["wx", "wxd", "weixin", "tengxun", "qq", "网", "wangyiyun", "wyy", "zfb", "zhifubao", "yinyue"]
        var lines = ["apps=\(model.scanCount)  slots=\(model.slots.count)"]
        for query in samples {
            let names = model.displaySlots(query: query).prefix(4).map { label($0) }
            lines.append("\(query) → (\(names.count)) \(names.joined(separator: " | "))")
        }
        // 回车首选就是过滤后的第 0 个
        let first = model.displaySlots(query: "wx").first.map { label($0) } ?? "-"
        lines.append("回车首选(wx) = \(first)  selection=\(selection)")
        try? lines.joined(separator: "\n").write(toFile: "/tmp/lp_rank.log", atomically: true, encoding: .utf8)
        FileHandle.standardError.write("[LPRANK] written\n".data(using: .utf8)!)
    }

    /// 某个条目在当前页上的中心位置（本视图坐标）
    private func anchorPoint(forSlotID slotID: String) -> NSPoint? {
        let slots = currentSlots()
        guard let index = slots.firstIndex(where: { $0.id == slotID }) else { return nil }
        let metrics = launchpadMetrics(for: gridAreaSize)
        let local = index % max(metrics.perPage, 1)
        let cell = metrics.cellRect(at: local)
        guard let grid else { return nil }
        let inGrid = NSPoint(x: cell.midX, y: cell.minY + cell.height * 0.42)
        return convert(inGrid, from: grid)
    }

    /// 把窗口坐标换算成主网格里的槽位下标；落在网格之外返回 nil（那就放在文件夹后面）
    private func slotIndex(atWindowPoint point: NSPoint) -> Int? {
        guard let grid, query.isEmpty else { return nil }
        let local = grid.convert(point, from: nil)
        let metrics = launchpadMetrics(for: gridAreaSize)
        let slack: CGFloat = 8
        guard local.x >= -slack, local.y >= -slack,
              local.x <= metrics.gridWidth + slack,
              local.y <= metrics.gridHeight + slack else { return nil }
        let column = max(0, min(metrics.cols - 1, Int(local.x / (metrics.cellWidth + metrics.hSpacing))))
        let row = max(0, min(metrics.rows - 1, Int(local.y / (metrics.cellHeight + metrics.vSpacing))))
        return page * metrics.perPage + row * metrics.cols + column
    }

    /// 指针刚离开文件夹卡片：卡片立刻收起，图标换成主面板尺寸的幽灵继续跟手
    private func beginFolderLiftOut(folderID: UUID, path: String, at point: NSPoint) {
        guard liftOut == nil, let overlay = folderOverlay else { return }
        guard let taken = overlay.takeOverLiftOut() else { return }
        liftOut = (folderID, path)
        closeFolder()
        draggedSlot = .app(path)
        // 幽灵直接用主面板的图标尺寸，落位时不会突然变大变小
        let side = launchpadMetrics(for: gridAreaSize).cellWidth * (showsAppLabels ? 0.46 : 0.62)
        showDragGhost(icon: taken.icon, size: side)
        installDragMonitor()
        updateDragGhost()
        grid?.dragHighlight(at: point, sourceID: "app:" + path)
        scheduleEdgePageTurn(pointInWindow: point)
        lpLog("liftOut start \(path)")
    }

    /// 松手：按指针所在的缝隙插进主面板那一页；指针在网格外就追加到该页末尾
    private func finishLiftOut(_ lift: (folderID: UUID, path: String), at point: NSPoint) {
        let metrics = launchpadMetrics(for: gridAreaSize)
        let perPage = max(1, metrics.perPage)
        var target: Int?
        if let grid, let local = grid.insertIndex(atWindowPoint: point) {
            target = page * perPage + local
        }
        grid?.cancelDragState()
        let before = model.slots.count
        model.pullOutOfFolder(lift.folderID, path: lift.path, to: target)
        render(animated: false, direction: 0)
        if let id = (model.slots.firstIndex { $0.id == "app:" + lift.path }).map({ model.slots[$0].id }),
           let item = grid?.itemView(forSlotID: id) {
            item.playSettleIn()
        }
        lpLog("liftOut drop \(lift.path) target=\(target.map(String.init) ?? "append") slots \(before)->\(model.slots.count)")
    }

    /// 仅用于验证：把打开着的文件夹里第 0 颗拎出来，落到主面板第 5 格
    func debugLiftOutTest() {
        func log(_ t: String) {
            FileHandle.standardError.write("[LPLIFT] \(t)\n".data(using: .utf8)!)
            lpLog("liftTest \(t)")
        }
        guard let overlay = folderOverlay else { log("no folder open"); return }
        let folderID = overlay.folderID
        guard let slot = overlay.debugBeginDrag(index: 0), case .app(let path) = slot else {
            log("begin drag failed")
            return
        }
        let metrics = launchpadMetrics(for: gridAreaSize)
        let cell = metrics.cellRect(at: 5)
        // 必须从主网格自己的坐标换到窗口坐标（网格是翻转坐标系）
        let point = grid?.convert(NSPoint(x: cell.midX - cell.width * 0.4, y: cell.midY), to: nil)
            ?? convert(NSPoint(x: cell.midX, y: cell.midY), to: nil)
        beginFolderLiftOut(folderID: folderID, path: path, at: point)
        log("lifted path=\(path) ghost=\(dragGhost != nil) monitor=\(dragMonitor != nil) pending=\(liftOut != nil) folderOpen=\(folderOverlay != nil)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.finishLiftOut((folderID, path), at: point)
            let idx = self.model.slots.firstIndex { $0.id == "app:" + path }
            let stillInFolder = self.model.slots.contains {
                if case .folder(let f) = $0 { return f.apps.contains(path) }
                return false
            }
            log("drop index=\(idx.map(String.init) ?? "nil") inFolder=\(stillInFolder) total=\(self.model.slots.count)")
        }
    }

    /// 文件夹里拖出去松手：由窗口级 mouseUp 监视器调用（内页图标可能收不到那一下抬起）
    func completeFolderPullOut(at windowPoint: NSPoint) -> Bool {
        guard let overlay = folderOverlay else { return false }
        guard let path = overlay.finishPullOut(at: windowPoint) else { return false }
        let target = slotIndex(atWindowPoint: windowPoint)
        model.pullOutOfFolder(overlay.folderID, path: path, to: target)
        closeFolder()
        render(animated: false, direction: 0)
        lpLog("pullOut path=\(path) target=\(target.map(String.init) ?? "append")")
        return true
    }

    /// 自测：合成「从文件夹里拖出一颗 app 再松手」的完整事件链，看看到底卡在哪
    func debugPullOutTest(folderSlot: Int? = nil) {
        func log(_ t: String) {
            FileHandle.standardError.write("[LPPU] \(t)\n".data(using: .utf8)!)
            lpLog("pullOutTest \(t)")
        }
        var folderID: UUID?
        if let idx = folderSlot, model.slots.indices.contains(idx), case .folder(let f) = model.slots[idx] {
            folderID = f.id
        } else if let f = model.slots.compactMap({ if case .folder(let x) = $0 { return x } else { return nil } })
            .min(by: { $0.apps.count < $1.apps.count }) {
            folderID = f.id
        }
        guard let id = folderID else { log("没有文件夹"); return }
        NSApp.activate(ignoringOtherApps: true)
        showFolder(id: id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, let overlay = self.folderOverlay else { log("文件夹没打开"); return }
            guard let start = overlay.debugFirstIconWindowPoint else { log("没有内页图标"); return }
            let card = overlay.debugCardFrameInWindow
            // LP_PULLOUT_TARGET=pad：松在卡片内边距里（本轮要验证的关键情形）
            let pad = ProcessInfo.processInfo.environment["LP_PULLOUT_TARGET"] == "pad"
            let target = pad
                ? NSPoint(x: card.minX + 12, y: card.minY + 12)
                : NSPoint(x: max(20, card.minX - 90), y: max(20, card.minY - 90))
            log("card=\(card) start=\(start) target=\(target) apps=\(overlay.debugApps.count)")
            let win = self.window?.windowNumber ?? 0
            let now = ProcessInfo.processInfo.systemUptime
            func make(_ type: NSEvent.EventType, _ pt: NSPoint) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: pt, modifierFlags: [],
                                   timestamp: now, windowNumber: win, context: nil,
                                   eventNumber: 0, clickCount: 1, pressure: 1)
            }
            if let d = make(.leftMouseDown, start) { NSApp.postEvent(d, atStart: false) }
            // 事件要拉开时间：一口气灌进去时 AppKit 还没走完按下逻辑，拖不起来
            for step in 1...6 {
                let f = CGFloat(step) / 6
                let p = NSPoint(x: start.x + (target.x - start.x) * f, y: start.y + (target.y - start.y) * f)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06 * Double(step)) {
                    if let e = make(.leftMouseDragged, p) { NSApp.postEvent(e, atStart: false) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                if let u = make(.leftMouseUp, target) { NSApp.postEvent(u, atStart: false) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                // 真实断言：小红书现在是不是主面板上的顶级格子
                let topLevelApps = self.model.slots.compactMap { slot -> String? in
                    if case .app(let p) = slot { return (p as NSString).lastPathComponent }
                    return nil
                }
                let inMain = topLevelApps.contains { $0.contains("小红书") }
                let inFolder = self.model.slots.contains { slot in
                    if case .folder(let f) = slot { return f.apps.contains { ($0 as NSString).lastPathComponent.contains("小红书") } }
                    return false
                }
                log("after folderOpen=\(self.folderOverlay != nil) 主面板有小红书=\(inMain) 仍在某文件夹=\(inFolder) slots=\(self.model.slots.count)")
            }
        }
    }

    // MARK: 文件夹面板

    private func showFolder(id: UUID) {
        let tOpen0 = CACurrentMediaTime()
        defer { Perf.add("showFolder", (CACurrentMediaTime() - tOpen0) * 1000) }
        guard folderOverlay == nil, let folder = model.folder(id: id) else { return }
        // 窗口不是 key 时，点内页图标的第一下会被 AppKit 吞掉，看起来就是「点不开」
        window?.makeKey()
        // 顶栏在文件夹展开时只是摆着看：把搜索框的焦点和光标收掉，别让它还能输入
        searchBar.endCaret()
        if window?.firstResponder is NSTextView { window?.makeFirstResponder(nil) }
        let mainMetrics = launchpadMetrics(for: gridAreaSize)
        let iconSide = mainMetrics.cellWidth * (showsAppLabels ? 0.46 : 0.62)
        let key = FolderPanelView.signature(
            folder: folder, dark: isDark, transparency: folderGlassTransparency,
            blur: blurStrength, showsLabels: showsAppLabels, mainIconSize: iconSide,
            mainCellWidth: mainMetrics.cellWidth, mainCellHeight: mainMetrics.cellHeight
        )
        let overlay: FolderPanelView
        if let cached = reusableFolderPanel, reusableFolderPanelKey == key {
            // 内容和参数都没变：直接把上次那块面板搬回来
            reusableFolderPanel = nil
            reusableFolderPanelKey = ""
            overlay = cached
            Perf.add("panel.reuse", 0.0)
        } else {
            let tInit = CACurrentMediaTime()
            overlay = FolderPanelView(
                model: model,
                folder: folder,
                dark: isDark,
                transparency: folderGlassTransparency,
                showsLabels: showsAppLabels,
                mainIconSize: iconSide,
                // 内页排布照抄主面板：格子同宽同高、间距同值
                mainCellWidth: mainMetrics.cellWidth,
                mainCellHeight: mainMetrics.cellHeight
            )
            Perf.add("panel.init", (CACurrentMediaTime() - tInit) * 1000)
        }
        overlay.reuseKey = key
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        overlay.onClose = { [weak self] in self?.closeFolder() }
        overlay.onLaunch = { [weak self] path in
            lpLog("folderLaunch \(path) selfTest=\(self?.selfTestMode ?? false)")
            if self?.selfTestMode == true {
                self?.closeFolder()
                return
            }
            self?.model.launch(path: path)
            self?.onRequestClose?()
        }
        overlay.onUninstall = { [weak self] path in
            self?.beginUninstall(path: path)
        }
        overlay.onLiftOut = { [weak self] path, windowPoint in
            self?.beginFolderLiftOut(folderID: id, path: path, at: windowPoint)
        }
        overlay.onPullOut = { [weak self] path, windowPoint in
            guard let self else { return }
            let target = self.slotIndex(atWindowPoint: windowPoint)
            self.model.pullOutOfFolder(id, path: path, to: target)
            self.render(animated: false, direction: 0)
            // 文件夹还在就刷新面板，散了就自动关闭
            self.folderOverlay?.refresh()
            // 从卡片里"吐"出来，落到松手的位置
            self.playEjectFromFolder(path: path, toWindowPoint: windowPoint)
        }
        let tTheme = CACurrentMediaTime()
        overlay.applyTheme(dark: isDark, transparency: folderGlassTransparency, blur: blurStrength)
        Perf.add("panel.applyTheme", (CACurrentMediaTime() - tTheme) * 1000)
        // 系统玻璃模式下这层背景截图根本不会被画出来，别白白截一张整窗图
        overlay.backdropImage = FolderPanelView.systemGlassAvailable ? nil : snapshotBehindPanel()
        let tAdd = CACurrentMediaTime()
        addSubview(overlay, positioned: .above, relativeTo: nil)
        overlay.layoutSubtreeIfNeeded()
        Perf.add("panel.add+layout", (CACurrentMediaTime() - tAdd) * 1000)
        // 缩放的支点跟着文件夹图标走（在哪边就从哪边张开），落位仍固定在主面板正中
        if let anchor = anchorPoint(forSlotID: "folder:" + id.uuidString) {
            overlay.anchorPoint = overlay.convert(anchor, from: self)
            // 起点就是文件夹图标那一块：面板从它的位置长大、最后落在正中
            let iconSide = launchpadMetrics(for: gridAreaSize).cellWidth * 0.62
            let rectInSelf = NSRect(
                x: anchor.x - iconSide / 2,
                y: anchor.y - iconSide / 2,
                width: iconSide,
                height: iconSide
            )
            overlay.anchorRect = overlay.convert(rectInSelf, from: self)
        }
        grid?.blocksHover = true
        folderOverlay = overlay
        onFolderVisibilityChange?(true)
        setChromeBehindFolder(hidden: true)
        let tAppear = CACurrentMediaTime()
        overlay.appear()
        Perf.add("panel.appear", (CACurrentMediaTime() - tAppear) * 1000)
    }

    /// 仅用于验证：模拟从 from 拖到 to
    func debugSimulateDrop(from: Int, to: Int, centerHit: Bool) {
        grid?.debugSimulateDrop(from: from, to: to, centerHit: centerHit)
    }

    /// 仅用于离屏预览：标出"松手合成文件夹"的提示环
    func debugMarkCombine(index: Int) {
        grid?.debugMarkCombine(index: index)
    }

    /// 仅用于离屏预览：打开指定 id 的文件夹
    func debugShowFolder(id: UUID) {
        showFolder(id: id)
    }

    /// 仅用于验证：打印当前文件夹面板的命中链
    func debugFolderHitReport() {
        guard let overlay = folderOverlay else {
            FileHandle.standardError.write("[LPHIT] 文件夹没打开\n".data(using: .utf8)!); return
        }
        let text = overlay.debugHitReport().joined(separator: "\n")
        FileHandle.standardError.write(("[LPHIT]\n" + text + "\n").data(using: .utf8)!)
        try? (text + "\n").write(toFile: "/tmp/lp_hit.log", atomically: true, encoding: .utf8)
    }

    func debugShowFirstFolder() {
        for slot in model.slots {
            if case .folder(let folder) = slot {
                showFolder(id: folder.id)
                return
            }
        }
    }

    /// 文件夹展开时只把主网格（含页码点）淡出；
    /// 顶栏那几个（搜索框、刷新、齿轮、电源、回退）保持原样显示——
    /// 它们本来就被文件夹面板整块盖住、点不到，跟着淡出只会剩下空玻璃圈，看着像坏了
    private func setChromeBehindFolder(hidden: Bool) {
        let views: [NSView] = [pagesContainer]
        let target: CGFloat = hidden ? 0 : 1
        // 展开时主网格不能立刻消失：让它先在面板底下待一会儿，等面板长大了再淡出，
        // 这样才有「面板从图标里长出来、盖住主面板」的连续感（对齐系统启动台）
        let delay: TimeInterval = hidden ? 0.08 : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard hidden == self.hasOpenFolder else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = hidden ? 0.18 : 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: hidden ? .easeIn : .easeOut)
                for v in views { v.animator().alphaValue = target }
            }
        }
    }

    /// 文件夹开合状态变化：用来在卡片之外铺一层点击接收层
    var onFolderVisibilityChange: ((Bool) -> Void)?

    /// 文件夹面板是否正开着（关闭启动台时要先收它）
    var hasOpenFolder: Bool { folderOverlay != nil }
    /// 自测模式：把「点开 app」截住只记日志，别真启动一堆程序
    var selfTestMode = false

    /// 窗口收起或状态重置时，把主网格可能残留的拖拽/按下状态一并清掉
    /// 收起时把搜索词清掉：下次打开是干净的主面板（和系统启动台一致）
    func resetSearch() {
        if !query.isEmpty {
            searchBar.setText("")
            query = ""
        }
        searchBar.endCaret()
        window?.makeFirstResponder(nil)
    }

    func cancelPendingInteractions() {
        cancelCrossPageDrag()
        grid?.cancelAllInteractions()
    }

    func closeFolder(completion: (() -> Void)? = nil) {
        guard let overlay = folderOverlay else { completion?(); return }
        folderOverlay = nil
        // 收回动画期间主网格先别接活：用户这一下手感上是「关面板」，
        // 不该顺带把下面的 App 点开（历史上会误触，尤其是抬起事件晚于面板移除）
        folderDismissEnd = CACurrentMediaTime() + 0.34
        folderClickGuardUntil = CACurrentMediaTime() + 0.45
        onFolderVisibilityChange?(false)
        setChromeBehindFolder(hidden: false)
        let key = overlay.reuseKey
        overlay.disappear { [weak self, weak overlay] in
            overlay?.removeFromSuperview()
            // 收好的面板留着复用：再点开同一个文件夹几乎是零成本
            if let overlay, self?.folderOverlay == nil {
                self?.reusableFolderPanel = overlay
                self?.reusableFolderPanelKey = key
            }
            self?.grid?.blocksHover = false
            completion?()
        }
    }
}

/// 纯装饰遮罩：不参与点击，避免挡掉空白处的拖动和点按
final class ScrimView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - 系统拖拽回执

extension LaunchpadView {

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .every
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        systemDragSessionBegan = true
        systemDragLastPoint = screenPoint
        lpLog("系统拖拽已开始 at=\(screenPoint)")
        // 我们的面板是满屏窗口，层级又比程序坞高，会把拖拽全吃掉；
        // 拖拽期间临时压到程序坞下面一层，落点才真的给到 Dock（别的窗口都还在下面，看不出来）
        if let win = window {
            savedWindowLevel = win.level
            win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
        }
        // 系统有自己的拖拽影像了，我们那个幽灵得让开
        dragGhost?.orderOut(nil)
        dragGhost = nil
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        systemDragLastPoint = screenPoint
    }

    func draggingSession(_ session: NSDraggingSession,
                         endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        lpLog("endedAt 回调 at=\(screenPoint) op=\(operation.rawValue) path=\(systemDragPath ?? "nil")")
        guard let path = systemDragPath else { return }
        settleSystemDrag(path: path, screenPoint: screenPoint)
    }
}

extension LaunchpadView {

    /// 系统的拖拽只负责把 .app 交给 Dock；收尾在这里统一做，只做一次
    private func settleSystemDrag(path: String, screenPoint: NSPoint) {
        guard systemDragPath == path else { return }
        let inDock = DockPin.isPointInDock(screenPoint)
        lpLog("拖拽收尾 at=\(screenPoint) inDock=\(inDock)")
        restoreWindowLevel()
        systemDragSessionBegan = false
        systemDragPath = nil
        systemHandoffAttempted = false
        dragGhost?.orderOut(nil)
        dragGhost = nil
        draggedSlot = nil
        grid?.cancelDragState()
        // Dock 收到文件后自己会把它插进坞里（插完才轮到它写配置，所以这里不能拿
        // persistent-apps 判断成败，否则会把刚插好的图标再重启一遍 Dock 冲掉）
        guard inDock else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            lpLog("回执：落点在坞里，交给 Dock（contains=\(DockPin.contains(appAtPath: path))）")
            self.flashDockHint("已添加到程序坞")
        }
    }

    /// 把面板的层级还原回原来那一层
    private func restoreWindowLevel() {
        guard let level = savedWindowLevel, let win = window else { return }
        savedWindowLevel = nil
        win.level = level
    }

    /// endedAt 不来的情况真出现过：每 0.15s 看一次鼠标是不是已经松开了
    private func startSystemDragWatchdog(path: String) {
        systemDragWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.systemDragPath == path else { return }
            if NSEvent.pressedMouseButtons == 0 {
                let point = self.systemDragLastPoint
                lpLog("看门狗：鼠标已松开，收尾 at=\(point)")
                self.settleSystemDrag(path: path, screenPoint: point)
            } else {
                self.startSystemDragWatchdog(path: path)
            }
        }
        systemDragWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }
}
