import AppKit

final class IconStore {
    static let shared = IconStore()
    /// 后台准备好一枚新图标就广播一次（已合并，最多 20Hz）
    static let didUpdate = Notification.Name("LaunchpadIconStoreDidUpdate")

    private let lock = NSLock()
    private var appIcons: [String: NSImage] = [:]
    private var folderIcons: [String: NSImage] = [:]
    private var loading: Set<String> = []
    /// 当前外观：缓存必须按外观分桶，否则切浅色/深色后旧位图会一直用下去
    private var darkFlag = false

    /// 栅格化尺寸：图标显示最大约 96pt，2x 屏 192px 足够，比原来 256 省 44% 位图开销
    static let rasterSide: CGFloat = 192

    private let queue = DispatchQueue(
        label: "com.iwinkers.launchpad.icons",
        qos: .userInitiated,
        attributes: .concurrent
    )

    var isDark: Bool {
        lock.lock(); defer { lock.unlock() }
        return darkFlag
    }

    /// 外观变化时调用：换桶并丢掉另一套外观的位图
    func setAppearance(dark: Bool) {
        lock.lock()
        let changed = darkFlag != dark
        darkFlag = dark
        if changed {
            appIcons.removeAll()
            folderIcons.removeAll()
            loading.removeAll()
        }
        lock.unlock()
    }

    /// 自测用：看某枚已栅格化图标的平均亮度，判断是哪一套外观
    func debugIconBrightness(for path: String) -> Double {
        guard let image = cachedIcon(for: path),
              let rep = image.representations.first as? NSBitmapImageRep,
              let data = rep.bitmapData else { return -1 }
        let bpp = max(1, rep.bitsPerPixel / 8)
        var sum = 0.0
        var n = 0.0
        for i in stride(from: 0, to: rep.bytesPerRow * rep.pixelsHigh, by: bpp) {
            sum += 0.299 * Double(data[i]) + 0.587 * Double(data[i + 1]) + 0.114 * Double(data[i + 2])
            n += 1
        }
        return n > 0 ? sum / n : -1
    }

    private var appearancePrefix: String { darkFlag ? "D|" : "L|" }

    /// 还没栅格化好的图标用这个顶着：主线程绝不为一张位图等下去
    lazy var placeholderIcon: NSImage = IconStore.makePlaceholder(side: IconStore.rasterSide)
    lazy var placeholderFolder: NSImage = IconStore.makeFolderPlaceholder(side: IconStore.rasterSide)

    // MARK: 取图标

    /// 永不阻塞：有缓存直接给，没有就给占位图并排进后台队列
    func icon(for path: String) -> NSImage {
        if let cached = cachedIcon(for: path) { return cached }
        schedule(path)
        return placeholderIcon
    }

    func cachedIcon(for path: String) -> NSImage? {
        lock.lock(); defer { lock.unlock() }
        return appIcons[appearancePrefix + path]
    }

    func isCached(_ path: String) -> Bool {
        cachedIcon(for: path) != nil
    }

    /// 卸载应用时用：先取到浅/深两套磁盘缓存的位置（此时 App 还在，时间戳才算得准）
    func cacheURLs(for path: String) -> [URL] {
        [IconStore.cacheFile(path: path, dark: false), IconStore.cacheFile(path: path, dark: true)]
    }

    /// 再把内存里那两份丢掉，免得卸载后还画得出图标
    func forget(path: String) {
        lock.lock(); defer { lock.unlock() }
        appIcons.removeValue(forKey: "L|" + path)
        appIcons.removeValue(forKey: "D|" + path)
    }

    /// 预热：全部丢后台，主线程立刻返回
    func preload(paths: [String]) {
        for path in Set(paths) { schedule(path) }
    }

    /// 取到的其实是系统「无自定义图标」的灰底通用图（应用正在被替换/打包不完整时就会这样）：
    /// 这种图绝不能写进磁盘缓存，否则应用装好了也一直顶着通用图
    private var retries: [String: Int] = [:]
    /// 正在后台合成的文件夹缩略图键，避免重复排合成任务
    private var composing: Set<String> = []

    private func schedule(_ path: String) {
        lock.lock()
        let key = appearancePrefix + path
        if appIcons[key] != nil || loading.contains(key) {
            lock.unlock()
            return
        }
        loading.insert(key)
        let dark = darkFlag
        lock.unlock()

        queue.async { [weak self] in
            let (image, generic) = IconStore.loadIcon(path: path, dark: dark)
            guard let self else { return }
            self.lock.lock()
            self.appIcons[key] = image
            self.loading.remove(key)
            var retry = false
            if generic {
                let n = (self.retries[key] ?? 0) + 1
                self.retries[key] = n
                // 最多再试 3 次：应用刚被覆盖安装时图标可能还取不到，过一会儿自己就好了
                retry = n <= 3
            } else {
                self.retries[key] = nil
            }
            // 成员图标到齐了，只作废「含该成员」的文件夹缩略图；不再连坐清空所有文件夹，
            // 冷启动上百颗图标陆续到齐时避免反复重合成无关文件夹
            self.folderIcons = self.folderIcons.filter { !$0.key.contains(path) }
            self.lock.unlock()
            self.notifyUpdate()

            if retry {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    self.appIcons[key] = nil
                    self.lock.unlock()
                    self.schedule(path)
                }
            }
        }
    }

    private var notifyScheduled = false
    private func notifyUpdate() {
        lock.lock()
        if notifyScheduled {
            lock.unlock()
            return
        }
        notifyScheduled = true
        lock.unlock()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.notifyScheduled = false
            self.lock.unlock()
            NotificationCenter.default.post(name: IconStore.didUpdate, object: nil)
        }
    }

    // MARK: 栅格化（后台线程）

    /// 返回 (图标, 是否为系统通用图)。通用图意味着这颗 App 现在没取到自己的图标。
    private static func loadIcon(path: String, dark: Bool) -> (NSImage, Bool) {
        let file = cacheFile(path: path, dark: dark)
        // 磁盘缓存只在「要的外观 == 系统当前外观」时可信：
        // NSWorkspace 的动态图标是在创建那一刻按系统外观定型的，系统深色时去要浅色版，
        // 拿回来画的还是深色那套。这种跨外观写盘的位图不能留，否则下次真到那套外观时读到错的。
        let cacheSafe = dark == systemIsDark
        if cacheSafe,
           let data = try? Data(contentsOf: file),
           let image = NSImage(data: data), image.isValid {
            return (image, false)
        }
        // 冷启动：向系统要图标再栅格化，顺手写盘
        // 系统图标按"取的时候"的外观解析：必须在外观上下文里取，不然深色桶拿到的是浅色版
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        var painted: NSImage?
        let paint = {
            let source = NSWorkspace.shared.icon(forFile: path)
            source.size = NSSize(width: rasterSide, height: rasterSide)
            painted = rasterize(source, side: rasterSide, dark: dark)
        }
        if let appearance {
            appearance.performAsCurrentDrawingAppearance(paint)
        } else {
            paint()
        }
        let fallback = NSWorkspace.shared.icon(forFile: path)
        guard let raster = painted else { return (fallback, true) }
        // 画出来是空的（一张含 0 个不透明像素的位图）就别写盘，否则空白占位图会一直粘在缓存里
        guard !isEmptyRaster(raster), let rep = raster.representations.first as? NSBitmapImageRep,
              let png = rep.representation(using: .png, properties: [:]) else {
            return (fallback, true)
        }
        // 取到的是系统通用图（应用正在被覆盖安装、包还没写全时会出现）：
        // 不写盘、也不当成正确结果，让调用方稍后重取，免得通用图粘在缓存里永远不走
        if looksLikeGenericApp(raster) {
            return (fallback, true)
        }
        if cacheSafe {
            try? png.write(to: file, options: .atomic)
        }
        return (raster, false)
    }

    /// 系统「无自定义图标」那张通用 App 图的栅格版，用来比对是不是没取到真图标
    private static let genericAppRaster: NSImage? = {
        let generic = NSWorkspace.shared.icon(forFileType: "app")
        return rasterize(generic, side: rasterSide)
    }()

    /// 抽样比对：跟系统通用图几乎一模一样就当没取到
    private static func looksLikeGenericApp(_ image: NSImage) -> Bool {
        guard let generic = genericAppRaster,
              let a = image.representations.first as? NSBitmapImageRep,
              let b = generic.representations.first as? NSBitmapImageRep,
              let da = a.bitmapData, let db = b.bitmapData,
              a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return false }
        let bpp = max(1, a.bitsPerPixel / 8)
        let bppB = max(1, b.bitsPerPixel / 8)
        var diff = 0.0
        var n = 0.0
        for y in stride(from: 0, to: a.pixelsHigh, by: 8) {
            for x in stride(from: 0, to: a.pixelsWide, by: 8) {
                let ia = y * a.bytesPerRow + x * bpp
                let ib = y * b.bytesPerRow + x * bppB
                diff += abs(Double(da[ia]) - Double(db[ib]))
                    + abs(Double(da[ia + 1]) - Double(db[ib + 1]))
                    + abs(Double(da[ia + 2]) - Double(db[ib + 2]))
                n += 3
            }
        }
        return n > 0 && diff / n < 3.0
    }

    /// 系统当前是不是深色外观（后台队列里也安全：直接读偏好，不看 NSApp 外观）
    static var systemIsDark: Bool {
        UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    }

    /// 栅格化结果是不是一整张透明图（渲染失败时会是这样）
    private static func isEmptyRaster(_ image: NSImage) -> Bool {
        guard let rep = image.representations.first as? NSBitmapImageRep, let data = rep.bitmapData else { return true }
        let bpp = max(1, rep.bitsPerPixel / 8)
        guard bpp == 4 else { return false }
        for y in stride(from: 0, to: rep.pixelsHigh, by: 4) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 4) {
                if data[y * rep.bytesPerRow + x * bpp + 3] > 8 { return false }
            }
        }
        return true
    }

    static func rasterize(_ source: NSImage, side: CGFloat, dark: Bool = false) -> NSImage {
        let px = Int(side.rounded())
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px, pixelsHigh: px,
            bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return source }

        rep.size = NSSize(width: side, height: side)
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return source }

        // 系统图标是"动态图标"：同一张 NSImage 在浅色/深色下画出不同外观。
        // 后台队列里没有当前外观上下文，不显式指定就会一直沿用它启动时那一套，
        // 所以这里按目标外观包一层，浅色桶的位图一定是浅色版。
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        appearance?.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            source.draw(
                in: NSRect(x: 0, y: 0, width: side, height: side),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )
            NSGraphicsContext.restoreGraphicsState()
        }

        let image = NSImage(size: NSSize(width: side, height: side))
        image.addRepresentation(rep)
        return image
    }

    // MARK: 磁盘缓存

    private static let cacheDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("com.iwinkers.launchpad/icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// 清掉磁盘上超期的图标位图：卸载/升级后旧 hash png 不会一直残留堆积
    static func pruneDiskCache(olderThan days: Int = 7) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: []) else { return }
        let cutoff = Date().timeIntervalSince1970 - TimeInterval(days * 86400)
        for file in files {
            guard file.pathExtension == "png" else { continue }
            if let date = (try? fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date),
               date.timeIntervalSince1970 < cutoff {
                try? fm.removeItem(at: file)
            }
        }
    }

    private static func cacheFile(path: String, dark: Bool) -> URL {
        // 带上 App 的修改时间：应用升级后旧位图自动失效
        let stamp = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
            .flatMap { $0 }?.timeIntervalSince1970 ?? 0
        // 只靠目录时间戳不够：ditto 覆盖安装会沿用源文件的旧时间戳，包换了时间戳没变，旧位图就被一直复用。
        // 再带上版本号和图标的资源时间，包一换缓存必然换。
        let raw = "\(path)|\(Int(stamp))|\(bundleStamp(path))|\(dark ? 1 : 0)|\(Int(rasterSide))|v7"
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in raw.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        return cacheDirectory.appendingPathComponent(String(hash, radix: 36) + ".png")
    }

    /// 版本号 + 图标资源最后修改时间（取不到就退化成空串，不影响旧逻辑）
    private static func bundleStamp(_ path: String) -> String {
        var version = ""
        let info = path + "/Contents/Info.plist"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: info)),
           let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
           let dict = object as? [String: Any] {
            let short = dict["CFBundleShortVersionString"] as? String ?? ""
            let build = dict["CFBundleVersion"] as? String ?? ""
            version = "\(short)/\(build)"
        }
        var newest = 0.0
        for rel in ["/Contents/Resources/AppIcon.icns", "/Contents/Resources/Assets.car", "/Contents/Resources/AppIcon-Dark.icns"] {
            if let date = (try? FileManager.default.attributesOfItem(atPath: path + rel)[.modificationDate] as? Date)
                .flatMap({ $0 }) {
                newest = max(newest, date.timeIntervalSince1970)
            }
        }
        return "\(version)|\(Int(newest))"
    }

    // MARK: 占位图

    private static func makePlaceholder(side: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        let rect = NSRect(x: 0, y: 0, width: side, height: side)
        let inset = rect.insetBy(dx: side * 0.06, dy: side * 0.06)
        let path = NSBezierPath(roundedRect: inset, xRadius: side * 0.22, yRadius: side * 0.22)
        NSColor(calibratedWhite: 0.5, alpha: 0.22).setFill()
        path.fill()
        image.unlockFocus()
        return image
    }

    private static func makeFolderPlaceholder(side: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        let rect = NSRect(x: 0, y: 0, width: side, height: side)
        let inset = rect.insetBy(dx: side * 0.015, dy: side * 0.015)
        let path = NSBezierPath(roundedRect: inset, xRadius: side * 0.22, yRadius: side * 0.22)
        NSColor(calibratedWhite: 1.0, alpha: 0.20).setFill()
        path.fill()
        image.unlockFocus()
        return image
    }

    /// dragStyle：拖拽跟手那一版。系统启动台拖文件夹时是一块磨砂白托盘（能透出底下被压住的图标，
    /// 但不是透明的），所以这里把白底加厚到 0.72，边线提亮，看着才是"液态玻璃"而不是一块灰。
    func folderIcon(apps: [String], folderID: UUID, plateAlpha: CGFloat = 0.20, strokeAlpha: CGFloat = 0.18) -> NSImage {
        lock.lock()
        let key = appearancePrefix + String(format: "p%.2f-", plateAlpha) + folderID.uuidString + "-" + apps.joined(separator: "|")
        let cached = folderIcons[key]
        let ready = apps.allSatisfy { appIcons[appearancePrefix + $0] != nil }
        let busy = composing.contains(key)
        lock.unlock()
        if let cached { return cached }
        // 成员图标还在后台栅格化：先给个底，等它们到齐再合成
        guard ready else {
            for path in apps { schedule(path) }
            return placeholderFolder
        }
        // 合成一次约 8ms×文件夹数，放主线程会卡开面板；改后台合成，先给占位、好了通知换图
        if !busy {
            lock.lock(); composing.insert(key); lock.unlock()
            queue.async { [weak self] in
                guard let self else { return }
                _ = self.composeFolder(apps: apps, folderID: folderID,
                                       plateAlpha: plateAlpha, strokeAlpha: strokeAlpha, key: key)
                self.lock.lock(); self.composing.remove(key); self.lock.unlock()
                self.notifyUpdate()
            }
        }
        return placeholderFolder
    }

    private func composeFolder(apps: [String], folderID: UUID, plateAlpha: CGFloat, strokeAlpha: CGFloat, key: String) -> NSImage {
        let tCompose = ProcessInfo.processInfo.systemUptime
        let size: CGFloat = 256
        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus()

        let rect = NSRect(x: 0, y: 0, width: size, height: size)
        let inset = rect.insetBy(dx: size * 0.015, dy: size * 0.015)
        let path = NSBezierPath(roundedRect: inset, xRadius: size * 0.22, yRadius: size * 0.22)
        NSColor(calibratedWhite: 1.0, alpha: plateAlpha).setFill()
        path.fill()
        NSColor(calibratedWhite: 1.0, alpha: strokeAlpha).setStroke()
        path.lineWidth = size * 0.006
        path.stroke()

        let inner = rect.insetBy(dx: size * 0.125, dy: size * 0.125)
        let items = Array(apps.prefix(9))

        // 缩略图标走「居中的等距网格」：1 个居中，2 个并排，3 个一行，4 个 2×2，更多 3×3
        let cols: Int = {
            switch items.count {
            case 0, 1: return 1
            case 2: return 2
            case 3: return 3
            case 4: return 2
            default: return 3
            }
        }()
        let rows = max(1, Int(ceil(Double(items.count) / Double(cols))))
        let cell = inner.width / CGFloat(cols)
        let gridHeight = cell * CGFloat(rows)
        let top = inner.midY + gridHeight / 2
        let slot = cell * 0.84

        for (index, appPath) in items.enumerated() {
            let row = index / cols
            let column = index % cols
            let inRow = (row == rows - 1) ? (items.count - row * cols) : cols
            let rowWidth = CGFloat(inRow) * cell
            let rowLeft = inner.midX - rowWidth / 2
            let cx = rowLeft + (CGFloat(column) + 0.5) * cell
            let cy = top - (CGFloat(row) + 0.5) * cell
            icon(for: appPath).draw(
                in: NSRect(x: cx - slot / 2, y: cy - slot / 2, width: slot, height: slot),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )
        }

        if items.isEmpty {
            // 空文件夹：中间画一个淡淡的加号，提示还能往里放东西
            let c = NSPoint(x: rect.midX, y: rect.midY)
            let arm = size * 0.11
            let plus = NSBezierPath()
            plus.move(to: NSPoint(x: c.x - arm, y: c.y))
            plus.line(to: NSPoint(x: c.x + arm, y: c.y))
            plus.move(to: NSPoint(x: c.x, y: c.y - arm))
            plus.line(to: NSPoint(x: c.x, y: c.y + arm))
            plus.lineCapStyle = .round
            plus.lineWidth = size * 0.026
            NSColor(calibratedWhite: 1.0, alpha: 0.55).setStroke()
            plus.stroke()
        }

        image.unlockFocus()
        Perf.add("folderCompose", (ProcessInfo.processInfo.systemUptime - tCompose) * 1000)

        lock.lock()
        folderIcons[key] = image
        lock.unlock()
        return image
    }
}