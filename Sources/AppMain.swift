import AppKit
import Carbon.HIToolbox

// MARK: - 可成为主窗口的无边框窗口

@inline(__always) func dbg(_ msg: String) {
    if ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" {
        FileHandle.standardError.write("[LP] \(msg)\n".data(using: .utf8)!)
    }
}

final class LaunchpadWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 探针日志：追加到 /tmp/lp_click.log，不依赖 stdout 是否被接走
func lpLog(_ text: String) {
    let line = "[\(String(format: "%.3f", Date().timeIntervalSince1970))] \(text)\n"
    if let h = FileHandle(forWritingAtPath: "/tmp/lp_click.log") {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile()
    } else {
        try? line.write(toFile: "/tmp/lp_click.log", atomically: true, encoding: .utf8)
    }
}

// MARK: - 全局快捷键

final class HotKeyManager {
    var onTrigger: (() -> Void)?
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    func register() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData -> OSStatus in
                guard let userData else { return noErr }
                let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async { manager.onTrigger?() }
                return noErr
            },
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &handlerRef
        )

        let hotKeyID = EventHotKeyID(signature: OSType(0x4C504144), id: 1)
        let status = RegisterEventHotKey(
            UInt32(kVK_ANSI_L),
            UInt32(cmdKey | shiftKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" {
            FileHandle.standardError.write("hotkey status=\(status) ref=\(String(describing: hotKeyRef))\n".data(using: .utf8)!)
        }
    }
}

// MARK: - 主控制器

final class LaunchpadController: NSObject {
    let model = AppModel()

    private var window: LaunchpadWindow!
    /// 铺满整屏的透明宿主：卡片是它的子视图。
    /// 这样"卡片外的空白"仍然落在我们自己的窗口里，点它不会让 app 失去焦点，
    /// 也就不会出现"点外面主面板闪一下"
    private var hostView: NSView!
    private var contentView: LaunchpadView!
    private let hotKey = HotKeyManager()

    private var keyMonitor: Any?
    private var scrollMonitor: Any?
    /// 关闭动画路径是否已预热（首次关闭实测要 400ms，热了之后 170ms）
    private var clickMonitor: Any?
    private var dragMonitor: Any?
    private var upMonitor: Any?
    /// 按下时的屏幕坐标（窗口拖动用）
    private var pressScreenPoint: NSPoint?
    /// 最近一次点在图标格子里的时刻：用于挡住「点图标却被判点空白」的误关
    private var lastGridClickAt: TimeInterval = 0
    private var windowOriginAtPress: NSPoint = .zero
    private var pressMoved = false
    /// 这一次按下发生时文件夹是开着的：整次点击只负责关文件夹，不再顺带关启动台
    private var pressStartedWithFolderOpen = false
    /// 文件夹开着时铺满屏幕的点击接收层：点卡片外的空白只关文件夹
    private var folderCatcher: NSWindow?
    private var scrollAccumulator: CGFloat = 0
    private var lastScrollTime: TimeInterval = 0
    private var lastPageTurnTime: TimeInterval = 0
    /// 重开后是否已见到一次真正的新手势（.began）。收起前残留的 .changed 序列
    /// 没有 .began，会被丢弃，避免重开后第一页被旧滑动推走（触控板特有）
    private var trackpadArmed = false
    private var isHiding = false
    private var visibleSince = Date.distantPast
    /// 全局点击监视：点到窗口外面（桌面、别的 app、另一块屏）也要能关掉
    private var globalClickMonitor: Any?
    /// 本次张开的时间，用来吃掉「刚弹出时那一下」的误触
    private var shownAt: CFTimeInterval = 0
    /// 刚因为窗外点击收掉了设置面板/文件夹/提示框的时间点：
    /// 紧接着系统会给一次 didResignActive，这时不能再把启动台一起收掉
    private var overlayDismissedAt: CFTimeInterval = 0
    private var becameKeySinceShow = false

    override init() {
        super.init()
        buildWindow()
        hotKey.onTrigger = { [weak self] in self?.toggle() }
        hotKey.register()
        installMonitors()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.iwinkers.launchpad.show"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.show()
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: window
        )
    }

    // MARK: 构建

    private func buildWindow() {
        let frame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1512, height: 982)
        let window = LaunchpadWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        // 卡片自己不需要投影：窗口的 shadow 会沿卡片轮廓糊出一圈黑框，用户明确不要
        window.hasShadow = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.isMovable = false
        window.acceptsMouseMovedEvents = true
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)

        let host = NSView(frame: NSRect(origin: .zero, size: frame.size))
        host.wantsLayer = true
        // 必须给一层"几乎看不见"的底色：全透明区域 macOS 会把点击穿透给桌面，
        // app 一失焦卡片就重绘闪一下。1% 黑肉眼看不出来，但点击就落在我们窗口里了
        host.layer?.backgroundColor = NSColor(calibratedWhite: 0, alpha: 0.012).cgColor
        let card = cardFrame(on: NSScreen.main ?? NSScreen.screens[0])
        let view = LaunchpadView(frame: NSRect(x: card.minX - frame.minX,
                                              y: card.minY - frame.minY,
                                              width: card.width, height: card.height),
                                 model: model)
        view.autoresizingMask = [.width, .height]
        view.onRequestClose = { [weak self] in self?.hide() }
        view.onFolderVisibilityChange = { [weak self] open in self?.setFolderCatcher(open) }
        model.onCloudApply = { [weak view] in
            // 另一台机器改了布局：直接重排当前页；偏好设置同步下来后一并重载界面
            view?.reloadData()
            view?.reloadSyncedSettings()
        }
        model.onAppsChanged = { [weak view] in
            // 装了/删了 App：不用 ⌘R，界面自己跟上来
            view?.handleAppsDirectoryChange()
        }
        model.startWatchingAppRoots()
        host.addSubview(view)
        window.contentView = host

        self.window = window
        self.hostView = host
        self.contentView = view
        updateCardShadow()
        // 登录项静默驻留时没人展开面板：趁隐藏空闲把格子建好，之后热键展开即现成
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak view] in
            view?.prewarmIfNeeded()
        }
        window.alphaValue = 1
        let scr = NSScreen.main?.frame ?? .zero
        lpLog("geometry window=\(window.frame) screen=\(scr) card=\(String(describing: contentView?.frame)) host=\(String(describing: hostView?.frame))")
    }

    /// 卡片投影：用户明确不要卡片外面那一圈“框”，所以这里不再画。
    /// 以前是给整屏宿主层加 shadowPath，阴影会从玻璃边缘往里渗，
    /// 卡片的玻璃又是半透明的，于是沿四周出现一圈比背景更深的带子 —— 看着就像多了一个框。
    private func updateCardShadow() {
        guard let hostLayer = hostView?.layer else { return }
        hostLayer.shadowOpacity = 0
        hostLayer.shadowPath = nil
    }

    // MARK: 显示 / 隐藏

    private static let windowOriginKey = "LaunchpadWindowOrigin"

    /// 窗口模式的卡片尺寸：占屏幕约八成，位置沿用上次拖动的位置
    private func cardFrame(on screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        // 小屏机器（1280pt 宽）也保证能放下 7 列，所以给宽高设下限
        let width = min(1240, max(floor(visible.width * 0.61), 1040))
        let height = min(820, max(floor(visible.height * 0.80), 620))
        let size = NSSize(width: width, height: height)
        if let saved = savedOrigin(), isUsable(origin: saved, size: size) {
            // 记住的位置也要收进屏幕，避免卡片被拖到屏幕外只剩一角
            let area = screen.frame
            let x = max(area.minX, min(saved.x, area.maxX - size.width))
            let y = max(area.minY, min(saved.y, area.maxY - size.height))
            return NSRect(x: x, y: y, width: size.width, height: size.height)
        }
        // 默认居中，并略高于正中，避免被 Dock 压住
        let x = visible.minX + (visible.width - width) / 2
        let y = visible.minY + (visible.height - height) / 2 + 12
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func savedOrigin() -> NSPoint? {
        guard let text = UserDefaults.standard.string(forKey: LaunchpadController.windowOriginKey) else { return nil }
        let parts = text.split(separator: ",")
        guard parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]) else { return nil }
        return NSPoint(x: x, y: y)
    }

    /// 上次的位置必须能整块放进某块屏幕才沿用。
    /// 只看中心点的话，换屏/改分辨率后会把卡片硬 clamp 到屏幕角上，看着像跑偏了。
    private func isUsable(origin: NSPoint, size: NSSize) -> Bool {
        let rect = NSRect(origin: origin, size: size)
        return NSScreen.screens.contains { $0.visibleFrame.insetBy(dx: -24, dy: -24).contains(rect) }
    }

    private func rememberWindowOrigin() {
        // 卡片在屏幕坐标系里的位置（窗口现在是整屏，位置信息挂在卡片上）
        let origin = NSPoint(x: window.frame.minX + contentView.frame.minX,
                             y: window.frame.minY + contentView.frame.minY)
        UserDefaults.standard.set("\(Int(origin.x)),\(Int(origin.y))", forKey: LaunchpadController.windowOriginKey)
    }

    private func targetScreen() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        let match = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
        return match ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// 自检探针：翻到第2页→收起→重开，打印停留页（应为1）
    func debugPageRestoreProbe() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.contentView.turnPage(1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                self.toggle()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.show()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        let p = self.contentView.currentPage
                        FileHandle.standardError.write("[LPPAGE] after reopen page=\(p) (expect 0)\n".data(using: .utf8)!)
                        self.contentView.interactiveScroll(delta: -600, ended: true)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            let q = self.contentView.currentPage
                            FileHandle.standardError.write("[LPPAGE] forward page=\(q) (expect 1)\n".data(using: .utf8)!)
                            self.contentView.interactiveScroll(delta: 600, ended: true)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                let r = self.contentView.currentPage
                                FileHandle.standardError.write("[LPPAGE] back page=\(r) (expect 0)\n".data(using: .utf8)!)
                                // 回归"跟手翻页后重开内容错位"：跟手到第2页→收起→重开，
                                // 页码与网格起始索引都应为 0
                                self.contentView.interactiveScroll(delta: -600, ended: true)
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                                    self.toggle()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                                        self.show()
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                            let s = self.contentView.currentPage
                                            let g = self.contentView.debugGridStart
                                            FileHandle.standardError.write("[LPPAGE] reopen-after-interactive page=\(s) gridStart=\(g) (expect 0/0)\n".data(using: .utf8)!)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func toggle() {
        if window.isVisible {
            hide("toggle")
        } else {
            show()
        }
    }

    func show() {
        logLife("show() called active=\(NSApp.isActive) visible=\(window.isVisible)")
        // 重开后只认新手势：丢弃收起前残留的触控板 .changed 序列
        trackpadArmed = false
        // 无论走哪条分支（含收起动画中被唤起、窗口仍可见），重开一律回第一页
        contentView.resetState()
        if ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" {
            FileHandle.standardError.write("[LP] show()\n".data(using: .utf8)!)
        }
        guard !window.isVisible else {
            // 收起动画还没播完就又被唤起：接管回来，重新张开
            if isHiding {
                isHiding = false
                shownAt = CACurrentMediaTime()
                contentView.resetState()
                contentView.prepareOpenAppearance()
                contentView.playOpenAppearance()
            }
            window.makeKeyAndOrderFront(nil)
            return
        }
        isHiding = false
        shownAt = CACurrentMediaTime()
        // 弹出前先对一次系统外观：通知漏掉也不会让图标停在上一套
        contentView.refreshThemeIfNeeded()
        let screen = targetScreen()
        let screenFrame = screen.frame
        let card = cardFrame(on: screen)
        window.setFrame(screenFrame, display: false)
        contentView.frame = NSRect(x: card.minX - screenFrame.minX,
                                   y: card.minY - screenFrame.minY,
                                   width: card.width, height: card.height)
        contentView.needsLayout = true
        contentView.layoutSubtreeIfNeeded()
        updateCardShadow()

        window.alphaValue = 1
        // 只 makeKeyAndOrderFront 时，app 可能还留在后台：第一下点击只会用来激活 app，
        // 图标收不到（acceptsFirstMouse 之前也没兜），看起来就是「点了没反应 / 点完自己关了」
        NSApp.activate(ignoringOtherApps: true)
        visibleSince = Date()
        becameKeySinceShow = false
        // 窗口还藏着时先把格子建好，展开动画就不背冷建开销
        contentView.prewarmIfNeeded()
        contentView.resetState()
        contentView.prepareOpenAppearance()
        // 老系统（毛玻璃兜底）才需要拍屏；系统液态玻璃由系统自己采样，不再申请录屏权限
        if !contentView.usesSystemGlass {
            contentView.captureDesktopBehind(card)
        }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        // 从 Finder 双击启动时，焦点常被 Finder 抢回去，这里多试几次把它抢回来
        grabFocus()
        for delay in [0.06, 0.18, 0.36] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.window.isVisible, !NSApp.isActive else { return }
                self.grabFocus()
            }
        }

        // 整页放大 + 淡入，和 LaunchOS 的登场一致
        contentView.playOpenAppearance()
        // 诊断：展开落定后记录页码与容器内页视图摆位，抓"重开显示旧页/孤儿页盖顶"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            self.logLife("post-open page=\(self.contentView.currentPage) \(self.contentView.debugPageViews())")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self, self.window.isVisible else { return }
            self.logLife("post-open-late page=\(self.contentView.currentPage) \(self.contentView.debugPageViews())")
        }


        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            guard let self else { return }
            self.window.makeKey()
            self.window.makeFirstResponder(self.contentView.searchTextField)
        }

        // 开合过程采样：逐帧读根图层 presentation 透明度，验证曲线与时长
        // 冷/热开合循环：用来验证「第二次（热的）打开」动画是否完整
        if ProcessInfo.processInfo.environment["LP_TEST_CYCLE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                FileHandle.standardError.write("[LPCYC] hide #1\n".data(using: .utf8)!)
                self.hide()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self else { return }
                    FileHandle.standardError.write("[LPCYC] show #2\n".data(using: .utf8)!)
                    self.show()
                }
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_QUIT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                FileHandle.standardError.write("[LPQ] quitApp()\n".data(using: .utf8)!)
                self?.contentView.quitApp()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_DOCKHINT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.contentView.debugShowDockHint()
            }
        }

        if let drop = ProcessInfo.processInfo.environment["LP_TEST_DOCKDROP"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                let x = ProcessInfo.processInfo.environment["LP_TEST_DOCKDROP_X"].flatMap { Double($0) }
                self?.contentView.debugDropToDock(path: drop.isEmpty
                    ? "/System/Applications/Calculator.app" : drop,
                    dropX: x.map { CGFloat($0) })
            }
        }

        if ProcessInfo.processInfo.environment["LP_DUMP_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.contentView.debugDumpSettingsPanel()
            }
        }

        // 仅用于验证：LP_TEST_LOGIN=1 开自启 / =0 关自启，结果写进日志
        if let raw = ProcessInfo.processInfo.environment["LP_TEST_LOGIN"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let want = raw != "0"
                let ok = LoginItem.setEnabled(want)
                lpLog("测试登录项 set=\(want) 生效=\(ok) agent文件=\(FileManager.default.fileExists(atPath: LoginItem.agentURL.path))")
            }
        }

        if ProcessInfo.processInfo.environment["LP_DUMP_SEARCH"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.contentView.debugDumpSearchBar()
            }
        }

        // 启动时比对远端版本号（6 小时节流；同一进程只查一次）
        contentView.runAutoUpdateCheckIfNeeded()

        if ProcessInfo.processInfo.environment["LP_TEST_UPDATE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.contentView.debugShowUpdatePanel()
            }
        }

        if ProcessInfo.processInfo.environment["LP_DUMP_UPDATE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                self?.contentView.debugDumpUpdatePanel()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_UPDATEPROBE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                UpdateChecker.shared.debugVersionProbe()
            }
        }

        if ProcessInfo.processInfo.environment["LP_DUMP_FOLDER"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                // LP_FOLDER_SLOT=<槽位号> 指定打开哪一个文件夹，缺省打开第一个
                if let raw = ProcessInfo.processInfo.environment["LP_FOLDER_SLOT"], let idx = Int(raw),
                   self.model.slots.indices.contains(idx), case .folder(let f) = self.model.slots[idx] {
                    self.contentView.debugShowFolder(id: f.id)
                    FileHandle.standardError.write("[LPFD] slot=\(idx) apps=\(f.apps.count)\n".data(using: .utf8)!)
                } else {
                    self.contentView.debugShowFirstFolder()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                    self?.contentView.debugDumpFolderPanel()
                    self?.contentView.debugHitTestMap()
                }
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_FOLDERCLICK"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                guard let self else { return }
                self.contentView.debugShowFirstFolder()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
                    self?.contentView.debugClickFolderFirstIcon()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                        lpLog("folderClick after: folderOpen=\(self?.contentView.hasOpenFolder ?? false) visible=\(self?.window.isVisible ?? false)")
                    }
                }
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_ORDERA"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in
                guard let self else { return }
                self.contentView.debugOpenSettings()
                let handled = self.contentView.handleOutsideClick()
                self.overlayDismissedAt = CACurrentMediaTime()
                self.appDidResignActive()
                lpLog("orderA handled=\(handled) settings=\(self.contentView.hasOpenSettings) visible=\(self.window.isVisible) hiding=\(self.isHiding)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self else { return }
                    lpLog("orderA settled visible=\(self.window.isVisible) hiding=\(self.isHiding)")
                }
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_OPENPANEL"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                self.contentView.debugOpenSettings()
                lpLog("openPanel opened=\(self.contentView.hasOpenSettings) visible=\(self.window.isVisible)")
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_OUTSIDE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                self?.contentView.debugOutsideClickProbe()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_SHOW"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.show()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_SETTINGS_PROBE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                self?.contentView.debugSettingsProbe()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_FOCUS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.contentView.debugFocusProbe()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_TURN"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.contentView.debugTurnProbe()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_LIFT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.contentView.debugShowFirstFolder()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.contentView.debugLiftOutTest()
            }
        }

        // 仅用于验证：LP_TEST_UNINSTALL=1 直接弹出卸载确认卡片（不点确认就不会真删）
        if ProcessInfo.processInfo.environment["LP_TEST_UNINSTALL"] == "1" {
            let path = ProcessInfo.processInfo.environment["LP_UNINSTALL_PATH"] ?? "/Applications/iDaily.app"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.contentView.debugUninstallProbe(path: path)
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_SEARCH"] == "1" {
            let term = ProcessInfo.processInfo.environment["LP_SEARCH_TERM"] ?? "书"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.contentView.debugSearchProbe(term)
            }
        }

        if ProcessInfo.processInfo.environment["LP_APPEAR_LOG"] == "1" {
            // 外观切换自测：直接看图标位图有没有跟着系统换
            Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let self else { return }
                let dark = self.contentView.isDark
                let store = IconStore.shared.isDark
                let msg = IconStore.shared.debugIconBrightness(for: "/System/Applications/Messages.app")
                if let im = IconStore.shared.cachedIcon(for: "/System/Applications/Messages.app"),
                   let rep = im.representations.first as? NSBitmapImageRep,
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: "/tmp/lp_msg.png"))
                }
                FileHandle.standardError.write("[LPAPPEAR] view dark=\(dark) store dark=\(store) msgMean=\(String(format: "%.1f", msg))\n".data(using: .utf8)!)
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_FOLDERDROP"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.contentView.debugFolderDropGuard()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_UNDO_ANIM"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                self?.contentView.debugUndoAnimatedProbe()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_UNDO"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                self?.contentView.debugUndoProbe()
            }
        }

        if ProcessInfo.processInfo.environment["LP_DUMP_CARD"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                self?.contentView.debugDumpCard()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_RANK"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                self?.contentView.debugSearchRankProbe()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_HIT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                guard let self else { return }
                self.contentView.debugShowFirstFolder()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                    self?.contentView.debugFolderHitReport()
                }
            }
        }

        if ProcessInfo.processInfo.environment["LP_SELFTEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runSelfTest()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_PULLOUT"] == "1" {
            let slot = Int(ProcessInfo.processInfo.environment["LP_FOLDER_SLOT"] ?? "")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                self?.contentView.debugPullOutTest(folderSlot: slot)
            }
        }

        if let raw = ProcessInfo.processInfo.environment["LP_TEST_CLICK_SLOT"], let idx = Int(raw) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.contentView.debugClickSlot(index: idx)
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_RENAME"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.contentView.debugRenameFlow()
            }
        }

        if ProcessInfo.processInfo.environment["LP_DUMP_PROMPT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                self?.contentView.debugDumpPrompt()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_STAGGER"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                FileHandle.standardError.write("[LPSTG] probe start\n".data(using: .utf8)!)
                self?.contentView.debugStaggerProbe(label: "in", count: 24, interval: 0.03)
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_CLOSE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                self.contentView.debugStaggerProbe(label: "out", count: 10, interval: 0.02)
                self.hide()
                for i in 0...12 {
                    let d = Double(i) * 0.02
                    DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                        guard let self else { return }
                        let line = "[LPC] t=+\(String(format: "%.2f", d))s opacity=\(String(format: "%.3f", self.contentView.debugRootOpacity())) visible=\(self.window.isVisible)\n"
                        FileHandle.standardError.write(line.data(using: .utf8)!)
                    }
                }
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_APPEAR"] == "1" {
            for i in 0...12 {
                let d = Double(i) * 0.02
                DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                    guard let self else { return }
                    let line = "[LPA] t=\(String(format: "%.2f", d))s opacity=\(String(format: "%.3f", self.contentView.debugRootOpacity())) visible=\(self.window.isVisible)\n"
                    FileHandle.standardError.write(line.data(using: .utf8)!)
                }
            }
        }

        if ProcessInfo.processInfo.environment["LP_OPEN_FOLDER"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                let want = Int(ProcessInfo.processInfo.environment["LP_OPEN_FOLDER"] ?? "0") ?? 0
                var folders: [Int] = []
                for (i, sl) in self.model.slots.enumerated() { if case .folder = sl { folders.append(i) } }
                let info = "slots=\(self.model.slots.count) want=\(want) folders=\(folders)\n"
                try? info.write(to: URL(fileURLWithPath: "/tmp/lp_hook.log"), atomically: true, encoding: .utf8)
                guard self.model.slots.indices.contains(want), case .folder(let folder) = self.model.slots[want] else { return }
                let times = max(1, Int(ProcessInfo.processInfo.environment["LP_OPEN_TIMES"] ?? "1") ?? 1)
                var left = times
                func cycle() {
                    guard left > 0 else { return }
                    left -= 1
                    self.contentView.debugShowFolder(id: folder.id)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                        self.contentView.closeFolder()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { cycle() }
                    }
                }
                cycle()
            }
        }

        if let clickSpec = ProcessInfo.processInfo.environment["LP_TEST_CLICK"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                guard let self else { return }
                let parts = clickSpec.split(separator: ",").compactMap { Double($0) }
                guard parts.count == 2 else { return }
                let loc = NSPoint(x: parts[0], y: parts[1])
                func log(_ text: String) {
                    let line = "[LPC] \(text) folder=\(self.contentView.hasOpenFolder) visible=\(self.window.isVisible)\n"
                    if let h = FileHandle(forWritingAtPath: "/tmp/lp_click.log") {
                        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile()
                    } else {
                        try? line.write(toFile: "/tmp/lp_click.log", atomically: true, encoding: .utf8)
                    }
                }
                FileHandle.standardError.write("[LPC] enter spec=\(clickSpec)\n".data(using: .utf8)!)
                log("before click at \(loc)")
                let t = ProcessInfo.processInfo.systemUptime
                if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: loc, modifierFlags: [],
                                                 timestamp: t, windowNumber: self.window.windowNumber,
                                                 context: nil, eventNumber: 1, clickCount: 1, pressure: 1) {
                    NSApp.postEvent(down, atStart: false)
                }
                if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: loc, modifierFlags: [],
                                               timestamp: t + 0.06, windowNumber: self.window.windowNumber,
                                               context: nil, eventNumber: 2, clickCount: 1, pressure: 0) {
                    NSApp.postEvent(up, atStart: false)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { log("after click") }
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_OPEN"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.contentView.debugOpenAnimation()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_FAST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                self.contentView.debugWatchInvariants(seconds: 14)
                // 模拟触控板：密集的横向滚动 + 抬手后的惯性尾巴
                var swipeIndex = 0
                func swipe() {
                    swipeIndex += 1
                    if swipeIndex > 10 { return }
                    let dir: CGFloat = swipeIndex % 2 == 0 ? 26 : -24
                    var posts = 0
                    func step() {
                        posts += 1
                        if posts > 8 {
                            self.contentView.endInteractiveScroll()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { swipe() }
                            return
                        }
                        self.contentView.interactiveScroll(delta: dir, ended: false)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { step() }
                    }
                    step()
                }
                swipe()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_STRESS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.contentView.debugScrollStress()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_SCROLL"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.contentView.debugScrollSweep()
            }
        }

        // 把第 0 格的图标"丢"进第 7 格的文件夹，验证吸收动画这条路径不炸
        if ProcessInfo.processInfo.environment["LP_TEST_ABSORB"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                guard let self else { return }
                self.contentView.debugAbsorbTest()
            }
        }

        if ProcessInfo.processInfo.environment["LP_SORT_APPS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.model.sortAppsAlphabetically()
                self.contentView.reloadData()
                let head = self.model.slots.prefix(10).map { slot -> String in
                    switch slot {
                    case .app(let p): return self.model.info(for: p)?.name ?? p
                    case .folder(let f): return "[夹]\(f.name)"
                    }
                }
                FileHandle.standardError.write("[LPSORT] slots=\(self.model.slots.count) head=\(head.joined(separator: " | "))\n".data(using: .utf8)!)
                let detail = self.model.slots.prefix(20).compactMap { slot -> String? in
                    if case .app(let p) = slot {
                        let n = self.model.info(for: p)?.name ?? "?"
                        return "\(n)︱\(launchpadPinyin(n).lowercased())"
                    }
                    return nil
                }
                FileHandle.standardError.write("[LPSORTK] \(detail.joined(separator: "  "))\n".data(using: .utf8)!)
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_SORT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.contentView.debugSortTest()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_HIT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                FileHandle.standardError.write("[LPH] \(self.contentView.debugHitReport())\n".data(using: .utf8)!)
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_XPAGE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.contentView.debugCrossPageTest()
            }
        }

        if ProcessInfo.processInfo.environment["LP_TEST_FOLDER"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                if self.model.slots.count > 5 {
                    for _ in 0..<3 {
                        let token = self.model.slots[0].id
                        self.model.drop(token: token, at: 1, centerHit: true)
                    }
                    self.contentView.reloadData()
                    self.contentView.debugShowFirstFolder()
                }
            }
        }
    }

    private func logTiming(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        FileHandle.standardError.write(data)
    }

    private func grabFocus() {
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        window.makeKeyAndOrderFront(nil)
        window.makeKey()
    }

    @objc private func windowDidBecomeKey() {
        becameKeySinceShow = true
    }

    /// 轻量生命周期日志：排查「点桌面为什么把启动台也关了」
    func logLife(_ text: String) {
        guard ProcessInfo.processInfo.environment["LP_LIFE_LOG"] != "0" else { return }
        let line = "[\(String(format: "%.3f", Date().timeIntervalSince1970))] \(text) active=\(NSApp.isActive) visible=\(window.isVisible) folder=\(contentView.hasOpenFolder)\n"
        if let h = FileHandle(forWritingAtPath: "/tmp/lp_life.log") {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile()
        } else {
            try? line.write(toFile: "/tmp/lp_life.log", atomically: true, encoding: .utf8)
        }
    }

    /// 文件夹打开期间，卡片之外也要能接住点击：只收文件夹，不关启动台。
    /// 现在由 FolderPanelView 自己的 hitTest 负责（整块遮罩区域都算），
    /// 之前那个铺满全屏、压在 normal+3 的接收层窗口完全在启动台窗口（mainMenu+1）之下，
    /// 一次点击都收不到，反而每次开文件夹都要新建一个全屏窗口——纯开销，已删。
    func setFolderCatcher(_ active: Bool) {
        _ = active
    }

    /// 一轮交互自检：把常用的几条路径真跑一遍（先激活 app，否则合成点击会被系统吞掉）
    func runSelfTest() {
        func log(_ t: String) {
            let line = "[ST] \(t)\n"
            FileHandle.standardError.write(line.data(using: .utf8)!)
            if let data = line.data(using: .utf8),
               let fh = FileHandle(forWritingAtPath: "/tmp/lp_selftest.log") {
                fh.seekToEndOfFile(); fh.write(data); try? fh.close()
            }
        }
        try? "".write(toFile: "/tmp/lp_selftest.log", atomically: true, encoding: .utf8)
        contentView.selfTestMode = true
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeKey()
        guard let idx = contentView.debugFirstFolderIndex else { log("FAIL 没有文件夹，跳过"); return }
        log("开始 文件夹槽位=\(idx) visible=\(window.isVisible)")

        // 逻辑层用例（不依赖窗口激活，合成鼠标事件在无前台时会丢）
        contentView.debugOpenSlotDirect(index: idx)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            let open = self.contentView.hasOpenFolder
            log("L1 打开文件夹：folderOpen=\(open) → \(open ? "PASS" : "FAIL")")

            // L2：卡片留白处不应被判定为「拖出网格」
            if let overlay = self.contentView.folderOverlay {
                let card = overlay.debugCardFrameInWindow
                let padPoint = NSPoint(x: card.midX, y: card.maxY - 6)
                let outside = overlay.isOutsideGrid(padPoint)
                log("L2 卡片留白算不算拖出：isOutsideGrid=\(outside) → \(outside ? "FAIL" : "PASS")")
            }

            // L3：点内页图标应触发打开
            self.contentView.debugTriggerFolderItemClick()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                log("L3 点内页图标后：folderOpen=\(self.contentView.hasOpenFolder)（日志里应有 folderLaunch）")

                // L4：关文件夹后主面板还在
                if self.contentView.hasOpenFolder { self.contentView.closeFolder() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self else { return }
                    log("L4 关文件夹：folderOpen=\(self.contentView.hasOpenFolder) visible=\(self.window.isVisible) → \(!self.contentView.hasOpenFolder && self.window.isVisible ? "PASS" : "FAIL")")
                    // L5：空判定抽查
                    let size = self.window.frame.size
                    let p1 = NSPoint(x: 40, y: size.height - 40)
                    log("L5 左上空白 isBackground=\(self.contentView.isBackgroundPoint(p1)) → \(self.contentView.isBackgroundPoint(p1) ? "PASS" : "FAIL")")
                    self.contentView.selfTestMode = false
                    log("结束")
                }
            }
        }
    }

    /// 谁把启动台关掉的：把调用栈栈顶几帧记进生命周期日志，排查「点文件夹却关了」用
    func hide(_ reason: String = "unknown") {
        logLife("hide(\(reason)) stack=\(Thread.callStackSymbols.prefix(5).joined(separator: " ← "))")
        trackpadArmed = false
        if ProcessInfo.processInfo.environment["LP_DEBUG"] == "1" {
            FileHandle.standardError.write("[LP] hide() from \(Thread.callStackSymbols.prefix(6).joined(separator: " | "))\n".data(using: .utf8)!)
        }
        // 自测时把「自动收起」整个关掉：日志/截图期间机器一失焦窗口就没了，没法取证
        if ProcessInfo.processInfo.environment["LP_TEST_STAY"] == "1", reason != "toggle" { return }
        guard window.isVisible, !isHiding else { return }
        // 收起瞬间把主网格的按下/拖拽状态清干净，避免拖拽幽灵窗口留在桌面上
        contentView.resetSearch()
        contentView.cancelPendingInteractions()
        setFolderCatcher(false)
        isHiding = true
        let t0 = CFAbsoluteTimeGetCurrent()
        let timing = ProcessInfo.processInfo.environment["LP_TIMING"] == "1"
        if timing { logTiming(String(format: "[T] hide 开始 %.0fms", t0 * 1000)) }
        // 看门狗：万一动画完成回调没来，到点强制收掉并把 isHiding 复位，
        // 否则 isHiding 会一直是 true，后面每次点空白都被静默忽略（表现为「关闭功能失效」）
        DispatchQueue.main.asyncAfter(deadline: .now() + LaunchpadView.closeAnimationDuration + 0.6) { [weak self] in
            guard let self, self.isHiding else { return }
            FileHandle.standardError.write("[LP] close 看门狗触发，强制收尾\n".data(using: .utf8)!)
            self.window.orderOut(nil)
            self.isHiding = false
        }

        let finishClose = { [weak self] in
            guard let self, self.isHiding else { return }
            let t1 = CFAbsoluteTimeGetCurrent()
            if timing { logTiming(String(format: "[T] 关闭动画结束 %.0fms（动画 %.0fms）", t1 * 1000, (t1 - t0) * 1000)) }
            self.window.orderOut(nil)
            self.isHiding = false
            if timing {
                let t2 = CFAbsoluteTimeGetCurrent()
                logTiming(String(format: "[T] orderOut 完成 %.0fms（耗时 %.0fms）", t2 * 1000, (t2 - t1) * 1000))
            }
        }

        // 文件夹开着就先把文件夹收回，再收启动台，避免两层动画叠在一起
        if contentView.hasOpenFolder {
            contentView.closeFolder {
                self.contentView.playCloseAppearance(duration: LaunchpadView.closeAnimationDuration,
                                                     completion: finishClose)
            }
        } else {
            contentView.playCloseAppearance(duration: LaunchpadView.closeAnimationDuration,
                                            completion: finishClose)
        }
    }

    @objc private func appDidResignActive() {
        // 刚张开时系统可能先给一次 resigned（激活顺序抖动），这时收掉会变成「自己闪一下没了」
        guard CACurrentMediaTime() - shownAt > 0.45 else {
            logLife("resign ignored (刚张开 \(String(format: "%.2f", CACurrentMediaTime() - shownAt))s)")
            return
        }

        if ProcessInfo.processInfo.environment["LP_KEEP"] == "1" { return }
        guard window.isVisible else { return }
        // 这一次失焦就是刚才那下「点窗外收浮层」带来的：别再顺手关掉启动台
        if CACurrentMediaTime() - overlayDismissedAt < 0.8 {
            logLife("resign ignored (刚收掉浮层 \(String(format: "%.2f", CACurrentMediaTime() - overlayDismissedAt))s)")
            reactivateLaunchpad()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, !NSApp.isActive else { return }
            // 正在等访达的系统授权框：窗口是我们自己藏的，绝不能抢回焦点把授权框压下去
            if self.contentView.awaitingFinderAuth { return }
            // 刚弹出来就失焦（典型的双击启动被 Finder 抢回焦点），留一点缓冲，不立刻收
            if Date().timeIntervalSince(self.visibleSince) < 0.6 { return }
            // 文件夹开着时点了卡片外的桌面：只收文件夹，然后把启动台拉回前台，绝不关窗口
            if self.contentView.hasOpenFolder {
                self.logLife("resign -> closeFolder only")
                self.contentView.closeFolder()
                self.reactivateLaunchpad()
                return
            }
            // 设置面板/提示框开着时点到桌面（焦点被系统抢走）：只收那一层，窗口留着。
            // 以前这里直接 hide，表现是「点面板外，设置关了、启动台也关了」
            if self.contentView.hasOpenSettings || self.contentView.hasOpenPrompt
                || self.contentView.hasOpenUninstall {
                self.logLife("resign -> closeOverlay only settings=\(self.contentView.hasOpenSettings) prompt=\(self.contentView.hasOpenPrompt) uninstall=\(self.contentView.hasOpenUninstall)")
                self.contentView.handleOutsideClick()
                self.reactivateLaunchpad()
                return
            }
            self.logLife("resign -> hide")
            self.hide("resignActive")
        }
    }

    /// 把焦点轻轻拉回来：只做 app 级激活，绝不动窗口的层级/顺序。
    /// 之前这里 makeKeyAndOrderFront + orderFrontRegardless，窗口被重新排一次，
    /// 液态玻璃整层重绘，用户看到的就是「主面板闪一下」。
    private func reactivateLaunchpad() {
        guard !NSApp.isActive else { return }
        NSRunningApplication.current.activate(options: [])
        NSApp.activate(ignoringOtherApps: true)
        // macOS 14 的协作式激活可能吞掉第一次请求，稍后再补一次；仍然不碰窗口
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.window.isVisible, !NSApp.isActive else { return }
            NSRunningApplication.current.activate(options: [])
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: 事件

    private func installMonitors() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.window.isVisible else { return event }
            // 窗口刚弹出、或刚收完面板时可能还不是 key，但按键已经发给我们了：
            // 以前这里要求 isKeyWindow，结果「敲字没反应」，搜索就像不能用
            guard self.window.isKeyWindow || NSApp.isActive else { return event }
            if !self.window.isKeyWindow { self.window.makeKey() }
            return self.handleKey(event)
        }

        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, self.window.isVisible, self.window.isKeyWindow else { return event }
            // 设置面板开着时主面板不许翻页
            if self.contentView.hasOpenSettings { return nil }
            // 卸载卡片开着同样不许翻页：卡片内的滚动放行给残留清单，卡片外直接吞掉
            if self.contentView.hasOpenUninstall {
                return self.contentView.uninstallAllowsScroll(at: event.locationInWindow) ? event : nil
            }
            self.handleScroll(event)
            return event
        }

        // 点到启动台窗口之外（桌面空白、别的 app、另一块屏）：直接关掉。
        // 以前只靠窗口内的本地监视，窗外的点击这个 app 根本收不到，看起来就是「点空白没反应」
        if globalClickMonitor == nil {
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
                guard let self, self.window.isVisible, !self.isHiding else { return }
                guard CACurrentMediaTime() - self.shownAt > 0.25 else { return }
                // 刚在图标上按过（可能这一下被系统当成别的 app 的点击转发过来）：不算点空白
                guard CACurrentMediaTime() - self.lastGridClickAt > 0.4 else { return }
                // 落在自己窗口里的点击一律不归这里管：窗口自己会处理（齿轮/设置面板/图标）。
                // 以前这里不判断位置，点设置按钮时这条全局监视也会触发，直接把启动台收掉 ——
                // 表现就是「点设置，启动台关了」。日志里 down 与 hide(globalClickMonitor) 只差 3ms。
                let screenPoint = NSEvent.mouseLocation
                if self.window.frame.contains(screenPoint) {
                    lpLog("globalIgnored inside \(screenPoint)")
                    return
                }
                // 窗外的点击遵守和窗内空白一样的层级：先收提示框/文件夹/设置面板，
                // 都没有开的才关启动台
                if self.contentView.handleOutsideClick() {
                    lpLog("globalHandled outside \(screenPoint)")
                    self.overlayDismissedAt = CACurrentMediaTime()
                    return
                }
                self.hide("globalClickMonitor")
            }
        }

        // 空白处按下：先不关，可能是要拖窗口；抬起时没移动才算「点一下」
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let self, self.window.isVisible, !self.isHiding else { return event }
            // 只处理发给自己窗口的事件；不再要求 isKeyWindow：
            // 窗口刚弹出来、或刚收完文件夹时它可能还不是 key，要求 key 会让第一下点击被整个吞掉
            if let w = event.window, w !== self.window { return event }
            if !self.window.isKeyWindow {
                NSApp.activate(ignoringOtherApps: true)
                self.window.makeKey()
            }
            // 设置面板开着：主面板一律不响应，面板外点一下只收起面板
            if self.contentView.settingsBlocksClick(at: event.locationInWindow) {
                self.pressScreenPoint = nil
                return nil
            }
            // 文件夹开着（或刚收完）时，这一下点击只用于关文件夹，不算「点空白」
            if self.contentView.consumeClick(at: event.locationInWindow) {
                self.pressScreenPoint = nil
                self.pressStartedWithFolderOpen = self.contentView.hasOpenFolder
                return event
            }
            let onItem = self.contentView.isGridItemPoint(event.locationInWindow)
            if onItem { self.lastGridClickAt = CACurrentMediaTime() }
            lpLog("down loc=\(event.locationInWindow) bg=\(self.contentView.isBackgroundPoint(event.locationInWindow)) gridItem=\(onItem)")
            self.pressStartedWithFolderOpen = false
            if self.contentView.isBackgroundPoint(event.locationInWindow) {
                self.pressScreenPoint = NSEvent.mouseLocation
                self.windowOriginAtPress = self.contentView.frame.origin
                self.pressMoved = false
            } else {
                self.pressScreenPoint = nil
            }
            return event
        }

        dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] event in
            guard let self, let start = self.pressScreenPoint, self.window.isVisible else { return event }
            let now = NSEvent.mouseLocation
            let dx = now.x - start.x
            let dy = now.y - start.y
            // 手抖 6pt 以内不算拖窗口，否则「想点空白关掉」会变成把整块面板拖走
            if !self.pressMoved && hypot(dx, dy) < 6 { return event }
            self.pressMoved = true
            self.contentView.setFrameOrigin(NSPoint(x: self.windowOriginAtPress.x + dx,
                                                    y: self.windowOriginAtPress.y + dy))
            self.updateCardShadow()
            return event
        }

        upMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            // 文件夹里正在把 app 往外拖：这一下抬起由这里收尾（内页图标多半收不到）
            if self.contentView.hasOpenFolder,
               self.contentView.completeFolderPullOut(at: event.locationInWindow) {
                self.pressScreenPoint = nil
                return event
            }
            lpLog("up loc=\(event.locationInWindow) win=\(event.window?.windowNumber ?? -1) press=\(self.pressScreenPoint != nil) gridItem=\(self.contentView.isGridItemPoint(event.locationInWindow))")
            guard self.pressScreenPoint != nil else { return event }
            let moved = self.pressMoved
            self.pressScreenPoint = nil
            self.pressMoved = false
            // 从「文件夹开着」开始的这一次点击：收掉文件夹就结束，绝不关启动台
            if self.pressStartedWithFolderOpen {
                self.pressStartedWithFolderOpen = false
                return event
            }
            // 位移很小（手抖）时把窗口弹回原位，仍然按「点空白」处理：
            // 以前只要挪了 5pt 就不关也不回位，看起来就是「点了空白没反应」
            let drift = self.contentView.frame.origin
            let startOrigin = self.windowOriginAtPress
            let driftDistance = hypot(drift.x - startOrigin.x, drift.y - startOrigin.y)
            if moved, driftDistance < 24 {
                self.contentView.setFrameOrigin(startOrigin)
            }
            // 最后一道保险：按下点或抬起点只要有一个落在图标格子里（含格内空隙），绝不关启动台。
            // 点图标只该「开」，不该变成「关」
            if self.contentView.isGridItemPoint(event.locationInWindow) { return event }
            if CACurrentMediaTime() - self.lastGridClickAt < 0.4 { return event }
            if self.window.isVisible, !self.isHiding, (!moved || driftDistance < 24) {
                self.hide("upMonitor")
            } else if moved {
                self.rememberWindowOrigin()
            }
            return event
        }
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) {
            // 菜单栏图标已去掉，原菜单里的功能改为窗口内快捷键
            switch Int(event.keyCode) {
            case 12: // ⌘Q 退出
                NSApp.terminate(nil)
                return nil
            case 45: // ⌘N 新建文件夹
                contentView.newFolder()
                return nil
            case 3: // ⌘F 聚焦搜索条（有旧关键词时，下一次输入整词替换）
                contentView.focusSearchBar()
                return nil
            case 15: // ⌘R 重新扫描，⌘⌥R 恢复默认排序
                if modifiers.contains(.option) {
                    model.resetLayout()
                } else {
                    model.reload()
                }
                contentView.reloadData()
                return nil
            default:
                return event
            }
        }

        // 正在别的输入框里打字（重命名文件夹、新建文件夹的提示框）：一律放行，
        // 否则字母会被"敲字即搜"吃进搜索框
        if window.firstResponder is NSTextView, Int(event.keyCode) != 53 {
            return event
        }

        // 正在搜索框里打字：方向键、回车、退格都交给输入框自己处理
        if contentView.isEditingSearch {
            switch Int(event.keyCode) {
            case 123, 124, 125, 126, 36, 76, 51, 117:
                return event
            default:
                break
            }
        }

        switch Int(event.keyCode) {
        case 53: // esc
            if contentView.handleEscape() { return nil }
            hide("escape")
            return nil

        case 36, 76: // return / enter
            contentView.activateSelection()
            return nil

        case 123:
            contentView.moveSelection(by: -1)
            return nil

        case 124:
            contentView.moveSelection(by: 1)
            return nil

        case 126:
            let metrics = launchpadMetrics(for: contentView.bounds.size)
            contentView.moveSelection(by: -metrics.cols)
            return nil

        case 125:
            let metrics = launchpadMetrics(for: contentView.bounds.size)
            contentView.moveSelection(by: metrics.cols)
            return nil

        case 51: // delete
            contentView.backspaceSearch()
            return nil

        default:
            // 直接敲字就开始搜索：不用先精确点进搜索框
            if !contentView.isEditingSearch,
               let chars = event.charactersIgnoringModifiers,
               !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
                contentView.typeToSearch(chars)
                return nil
            }
            return event
        }
    }

    private func handleScroll(_ event: NSEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastScrollTime > 0.4 { scrollAccumulator = 0 }
        lastScrollTime = now

        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        // 触控板给横纵两轴：只有横向占主导时才当翻页手势，避免纵向滚动误触发/抢走手势
        let raw: CGFloat
        if event.hasPreciseScrollingDeltas {
            guard abs(dx) >= abs(dy) * 0.6 else { return }
            raw = dx
        } else {
            raw = abs(dx) >= abs(dy) ? dx : dy
        }

        // 抬手那一帧通常增量为 0，必须单独识别，否则跟手状态永远收不了尾
        if event.hasPreciseScrollingDeltas,
           event.phase == .ended || event.phase == .cancelled {
            contentView.endInteractiveScroll()
            return
        }

        guard raw != 0 else { return }

        // 惯性阶段不驱动翻页（触控板与线式滚轮都适用）：抬手即吸附
        if event.momentumPhase != [] { return }

        if !event.hasPreciseScrollingDeltas {
            // 传统鼠标滚轮：一格只有 1~10 的量，直接「一格翻一页」；
            // 走 wheelTurnPage 以套用开屏屏蔽期，挡掉残留滚动尾巴
            guard now - lastPageTurnTime > 0.16 else { return }
            lastPageTurnTime = now
            contentView.wheelTurnPage(raw < 0 ? 1 : -1)
            return
        }

        // 重开后只认「新手势」：收起前残留的 .changed 序列没有 .began，一律丢弃，
        // 否则旧滑动会在重开后把第一页推走（触控板特有，鼠标滚轮不受影响）
        if !trackpadArmed {
            if event.phase == .began { trackpadArmed = true } else { return }
        }

        let ended = event.phase == .ended || event.phase == .cancelled
        contentView.interactiveScroll(delta: raw, ended: ended)
    }
}

// MARK: - App 入口

final class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: LaunchpadController?

    /// 用户主动打开的事件比 applicationDidFinishLaunching 还早，先记下来
    private var pendingOpen = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 图标由 Assets.car 原生按外观渲染；启动时把旧版留下的自定义图标和守护进程清掉
        IconLegacyCleanup.runIfNeeded()
        // 后台清理超期的磁盘图标位图，避免只增不减
        DispatchQueue.global(qos: .utility).async { IconStore.pruneDiskCache() }
        let controller = LaunchpadController()
        self.controller = controller
        // 登录项自启发生在开机后不久，而且那时 Finder 还是前台：这种启动静默驻留，
        // 等热键或 Dock 点击再展开；平时用户双击打开则照旧直接展开。
        let launchedAtLogin = ProcessInfo.processInfo.systemUptime < 180 && !NSApp.isActive
        if launchedAtLogin {
            pendingOpen = true
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                controller.show()
            }
        }
        // 自检：翻到第2页→收起→重开，应停在第2页而不是回第一页
        if ProcessInfo.processInfo.environment["LP_TEST_PAGE_RESTORE"] == "1" {
            controller.debugPageRestoreProbe()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard pendingOpen else { return }
        pendingOpen = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.controller?.show()
        }
    }

    /// 只有用户主动打开（访达/Dock 双击、open）才会收到「打开应用」Apple 事件；
    /// 登录项自启时没有这个事件，那就静默驻留在后台，别把面板弹到桌面上。
    @objc func handleOpenApplicationEvent(_ event: NSAppleEventDescriptor,
                                         withReply reply: NSAppleEventDescriptor) {
        guard let controller else {
            pendingOpen = true
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            controller.show()
        }
    }

    /// 应用已在后台驻留（菜单栏图标还在）时，再从 Finder 或 Dock 打开它
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 和普通 App 一样：点 Dock 图标，开着就收起，收着就展开
        controller?.toggle()
        return false
    }
}

@main
struct LaunchpadMain {
    static let delegate = AppDelegate()

    static func main() {
        // 单实例：多份同时挂着时，各自都有全局点击监视和整屏窗口，
        // 点设置/点空白会互相抢——表现为「设置打不开」「点一下就关掉了」。
        // 已经有一份在跑：把面板叫出来，自己直接退。
        let bundleID = Bundle.main.bundleIdentifier ?? "com.iwinkers.launchpad"
        let me = ProcessInfo.processInfo.processIdentifier
        let siblings = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != me && !$0.isTerminated }
        if !siblings.isEmpty {
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("com.iwinkers.launchpad.show"),
                object: nil, userInfo: nil, deliverImmediately: true)
            Thread.sleep(forTimeInterval: 0.15)
            exit(0)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        // 必须在 run() 之前挂上：「打开应用」事件可能早于 didFinishLaunching 就送达
        NSAppleEventManager.shared().setEventHandler(
            delegate,
            andSelector: #selector(AppDelegate.handleOpenApplicationEvent(_:withReply:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEOpenApplication))
        app.run()
    }
}

/// 卡片之外的空白点击接收层：点一下只关文件夹
final class FolderCatcherView: NSView {
    var onClick: (() -> Void)?
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }
}
