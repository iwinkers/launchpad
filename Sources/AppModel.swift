import Foundation
import AppKit
import Combine

// MARK: - 数据模型

final class AppModel: ObservableObject {
    @Published private(set) var apps: [String: AppInfo] = [:]
    @Published var slots: [Slot] = []
    @Published private(set) var scanCount: Int = 0

    private let storeKey = "LaunchpadLayout.v1"
    private var pinyinCache: [String: String] = [:]
    private var initialsCache: [String: String] = [:]
    /// Finder 本地化显示名（如 Messages→信息）：bundle 名拿不到中文时靠它命中中文搜索
    private var localNameCache: [String: String] = [:]
    private var localPinyinCache: [String: String] = [:]
    private var localInitialsCache: [String: String] = [:]
    private var scanOrder: [String] = []

    /// 云端布局被套用后回调（用来刷新界面）
    var onCloudApply: (() -> Void)?
    /// 应用目录（/Applications 等）有增删后回调：新装的 App 不用手动重扫就能出现
    var onAppsChanged: (() -> Void)?

    // MARK: - 监听应用目录

    /// 每个扫描根目录挂一个文件系统事件源，装/删 App 立刻知道
    private var rootWatches: [String: DispatchSourceFileSystemObject] = [:]
    /// 去抖：装一个 App 会连着触发好几次事件
    private var rescanWork: DispatchWorkItem?
    private let cloudStampKey = "LaunchpadLayoutCloudStamp"
    private var applyingRemote = false

    // MARK: - 回退

    /// 每一步真正改了布局的操作都压一版快照，点回退就还原上一版
    private var undoStack: [[Slot]] = []
    /// 最近一次落盘时的布局，用来判断这次 persist 是真的有变化
    private var lastCommitted: [Slot] = []
    private let undoLimit = 30

    var canUndo: Bool { !undoStack.isEmpty }
    var undoDepth: Int { undoStack.count }
    private var cloudWatcher: DispatchSourceFileSystemObject?

    static let defaultFolderName = "文件夹"

    init() {
        reload()
        lastCommitted = slots
    }

    // MARK: 扫描

    /// 开始盯着应用目录；调用一次即可（重复调用不会重复挂）
    func startWatchingAppRoots() {
        for root in AppScanner.searchRoots { watch(root) }
    }

    private func watch(_ path: String) {
        guard rootWatches[path] == nil else { return }
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self] in self?.scheduleRescan() }
        source.setCancelHandler { close(fd) }
        source.resume()
        rootWatches[path] = source
    }

    private func scheduleRescan() {
        rescanWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let before = self.scanOrder
            self.reload()
            // 只在新装了/删掉了应用时才让界面重排，别为了一个无关事件闪一下
            if self.scanOrder != before {
                lpLog("应用目录有变化：\(before.count) → \(self.scanOrder.count)，已重扫")
                self.onAppsChanged?()
            }
        }
        rescanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    func reload() {
        let scanned = AppScanner.scan(excluding: Bundle.main.bundlePath)
        var map: [String: AppInfo] = [:]
        var order: [String] = []
        pinyinCache.removeAll()
        initialsCache.removeAll()
        localNameCache.removeAll()
        localPinyinCache.removeAll()
        localInitialsCache.removeAll()
        for info in scanned {
            map[info.path] = info
            order.append(info.path)
            pinyinCache[info.path] = launchpadPinyin(info.name)
            initialsCache[info.path] = launchpadInitials(info.name)
        }
        apps = map
        scanOrder = order
        scanCount = order.count
        refreshLocalizedNames()

        if let saved = loadSaved() {
            slots = merge(saved: saved, order: order)
        } else {
            slots = order.map { Slot.app($0) }
        }
        pullOrPushCloud()
        persistLocal()
        // 重新扫描后旧布局已经不可比对，历史作废
        undoStack.removeAll()
        lastCommitted = slots
    }

    private func merge(saved: [Slot], order: [String]) -> [Slot] {
        let valid = Set(order)
        var used = Set<String>()
        var result: [Slot] = []

        for slot in saved {
            switch slot {
            case .app(let path):
                guard valid.contains(path), !used.contains(path) else { continue }
                used.insert(path)
                result.append(.app(path))
            case .folder(var folder):
                let inside = folder.apps.filter { valid.contains($0) && !used.contains($0) }
                inside.forEach { used.insert($0) }
                let wasEmpty = folder.apps.isEmpty
                folder.apps = inside
                if inside.count >= 2 {
                    result.append(.folder(folder))
                } else if let only = inside.first {
                    // 只剩 1 个 → 自动解散成普通应用
                    result.append(.app(only))
                } else if wasEmpty {
                    // 手动新建、还没放应用的空文件夹：保留
                    result.append(.folder(folder))
                }
            }
        }
        for path in order where !used.contains(path) {
            result.append(.app(path))
        }
        return result
    }

    // MARK: 持久化

    private func loadSaved() -> [Slot]? {
        guard let data = UserDefaults.standard.data(forKey: storeKey) else { return nil }
        return try? JSONDecoder().decode([Slot].self, from: data)
    }

    private func persistLocal() {
        if let data = try? JSONEncoder().encode(slots) {
            UserDefaults.standard.set(data, forKey: storeKey)
        }
    }

    func persist() {
        // 布局真的变了：先把变化前的那版存起来，回退时用
        if !applyingRemote, lastCommitted != slots {
            undoStack.append(lastCommitted)
            if undoStack.count > undoLimit {
                undoStack.removeFirst(undoStack.count - undoLimit)
            }
            lastCommitted = slots
        }
        // 自测专用：跑拖拽/文件夹用例时不要污染真布局
        if ProcessInfo.processInfo.environment["LP_TEST_NO_PERSIST"] == "1" { return }
        persistLocal()
        guard !applyingRemote else { return }
        pushCloud()
    }

    /// 回退一步：把布局还原到上一次操作之前
    @discardableResult
    func undo() -> Bool {
        guard let previous = undoStack.popLast() else { return false }
        slots = previous
        lastCommitted = previous
        persistLocal()
        guard !applyingRemote else { return true }
        pushCloud()
        return true
    }

    // MARK: - iCloud 同步

    /// 设置面板里的「iCloud 同步」开关：关掉就只读本机布局，不读也不写云端
    static let cloudSyncEnabledKey = "LaunchpadCloudSyncEnabled"

    var cloudSyncEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.cloudSyncEnabledKey) as? Bool ?? false
    }

    /// 切换开关：立刻生效，并重新对齐一次（开=拉/推，关=撤掉监听）
    func setCloudSyncEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.cloudSyncEnabledKey)
        if enabled {
            pullOrPushCloud()
        } else {
            cloudWatcher?.cancel()
            cloudWatcher = nil
        }
    }

    private struct CloudPayload: Codable {
        var version: Int
        var updatedAt: Double
        var device: String
        var slots: [Slot]
        /// 外观/偏好设置（主题、标签、通透度、遮罩、各处玻璃 alpha），随布局一起跨机同步
        var settings: [String: SettingValue]?
    }

    private var cloudFolderURL: URL? {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: base.path) else { return nil }
        let dir = base.appendingPathComponent("启动台", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var cloudFileURL: URL? {
        cloudFolderURL?.appendingPathComponent("布局.json")
    }

    private var localStamp: Double {
        get { UserDefaults.standard.double(forKey: cloudStampKey) }
        set { UserDefaults.standard.set(newValue, forKey: cloudStampKey) }
    }

    private func readCloud() -> CloudPayload? {
        guard let url = cloudFileURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CloudPayload.self, from: data)
    }

    private func pushCloud() {
        guard cloudSyncEnabled, let url = cloudFileURL else { return }
        let payload = CloudPayload(
            version: 1,
            updatedAt: Date().timeIntervalSince1970,
            device: Host.current().localizedName ?? "Mac",
            slots: slots,
            settings: SyncedSettings.collect()
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        if (try? data.write(to: url, options: .atomic)) != nil {
            localStamp = payload.updatedAt
        }
    }

    /// 偏好设置改了之后调用：把本机设置随当前布局一起推到 iCloud。
    /// 正在套用远端版本时不推，避免云端刚下来的设置被本机旧值盖回去。
    func pushSettingsToCloud() {
        guard !applyingRemote else { return }
        pushCloud()
    }

    /// 启动对齐：云端更新就套用，本地更新就上传
    private func pullOrPushCloud() {
        guard cloudSyncEnabled else {
            // 关掉同步：连监听一起撤掉，云端改了也不来打扰本机布局
            cloudWatcher?.cancel()
            cloudWatcher = nil
            return
        }
        startCloudWatcher()
        guard let cloud = readCloud() else {
            pushCloud()
            return
        }
        if cloud.updatedAt > localStamp + 0.5 {
            apply(cloud)
        } else if localStamp > cloud.updatedAt + 0.5 {
            pushCloud()
        }
    }

    private func apply(_ cloud: CloudPayload) {
        applyingRemote = true
        slots = merge(saved: cloud.slots, order: scanOrder)
        // 远端偏好写回本机：落在 applyingRemote 内，pushSettingsToCloud 不会把它再推回去
        SyncedSettings.apply(cloud.settings)
        applyingRemote = false
        localStamp = cloud.updatedAt
        persistLocal()
        onCloudApply?()
    }

    /// 设置面板里显示的一行同步状态：已同步 / 同步中 / 未启用
    func cloudStatus() -> (text: String, ok: Bool) {
        guard cloudSyncEnabled else { return ("已关闭 · 只用本机布局", false) }
        guard let folder = cloudFolderURL else { return ("未启用 · 未登录 iCloud", false) }
        let url = folder.appendingPathComponent("布局.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return ("尚未同步", false) }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let date = attrs?[.modificationDate] as? Date else { return ("尚未同步", false) }
        let stamp = date.timeIntervalSince1970
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        let clock = f.string(from: date)
        if abs(stamp - localStamp) < 3 { return ("已同步 · \(clock)", true) }
        return (stamp > localStamp ? "同步中 · 正在应用云端版本" : "同步中 · 正在上传本机布局", false)
    }

    /// 盯着云文件：另一台改完落地后这边几秒内自动跟上
    private func startCloudWatcher() {
        cloudWatcher?.cancel()
        cloudWatcher = nil
        guard cloudSyncEnabled else { return }
        guard let url = cloudFileURL, FileManager.default.fileExists(atPath: url.path) else { return }
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete],
            queue: .main
        )
        src.setEventHandler { [weak self] in
            guard let self else { return }
            if src.data.contains(.rename) || src.data.contains(.delete) {
                // iCloud 原子替换后句柄失效，稍后重新挂监听
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.startCloudWatcher() }
                return
            }
            guard let cloud = self.readCloud(), cloud.updatedAt > self.localStamp + 0.5 else { return }
            self.apply(cloud)
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        cloudWatcher = src
    }

    /// 把所有 app 图标按名称排成 A→Z（和系统启动台一样按显示名排，中文按拼音），
    /// 文件夹留在原来的格子里不动，文件夹内部的顺序也不动
    func sortAppsAlphabetically() {
        let folderIndices = slots.indices.filter { if case .folder = slots[$0] { return true } else { return false } }
        // 只排「摆在主面板上」的 app：文件夹里的不参与，免得把它们也拽出来造成重复
        var paths = Set<String>()
        for slot in slots { if case .app(let path) = slot { paths.insert(path) } }

        func sortKey(_ path: String) -> String {
            if let cached = pinyinCache[path], !cached.isEmpty { return cached.lowercased() }
            let name = apps[path]?.name ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let py = launchpadPinyin(name).lowercased()
            return py.isEmpty ? name.lowercased() : py
        }
        let sorted = paths.sorted { a, b in
            let ka = sortKey(a), kb = sortKey(b)
            if ka != kb { return ka.localizedStandardCompare(kb) == .orderedAscending }
            return a < b
        }

        var result: [Slot] = []
        var next = 0
        for index in slots.indices {
            if folderIndices.contains(index) {
                result.append(slots[index])
            } else if next < sorted.count {
                result.append(.app(sorted[next]))
                next += 1
            }
        }
        while next < sorted.count {
            result.append(.app(sorted[next]))
            next += 1
        }
        slots = result
        persist()
    }

    func resetLayout() {
        UserDefaults.standard.removeObject(forKey: storeKey)
        slots = apps.values
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { Slot.app($0.path) }
        persist()
    }

    // MARK: 检索

    /// 搜索结果按「像不像」排序，第一条就是回车会打开的那一个。
    /// 匹配面：原名 / 全拼 / 拼音首字母 / 子序列模糊（wxz → weixinzhushou）。
    /// 多个关键词用空格隔开时按「全部命中」处理。
    func displaySlots(query: String) -> [Slot] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return slots }
        let tokens = trimmed
            .split(whereSeparator: { $0 == " " || $0 == "\u{3000}" })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return slots }

        var hits: [(slot: Slot, score: Int, order: Int)] = []
        for (order, slot) in slots.enumerated() {
            switch slot {
            case .app(let path):
                if let score = appScore(path: path, tokens: tokens) {
                    hits.append((slot, score, order))
                }
            case .folder(let folder):
                if let score = textScore(folder.name, tokens: tokens) {
                    // 文件夹名命中比「文件夹里某个 app 命中」更贴近意图，往前排
                    hits.append((slot, score + 120, order))
                } else {
                    for path in folder.apps {
                        if let score = appScore(path: path, tokens: tokens) {
                            hits.append((.app(path), score, order))
                        }
                    }
                }
            }
        }
        hits.sort { $0.score == $1.score ? $0.order < $1.order : $0.score > $1.score }
        return hits.map { $0.slot }
    }

    /// 系统 App 的 bundle 里拿不到中文名（Messages 的 zh 资源是空的），Finder/Spotlight 才有「信息」。
    /// 后台一次 mdls 批量取显示名作中文别名，回填后中文/拼音搜索就能命中。
    private func refreshLocalizedNames() {
        let paths = scanOrder.filter { FileManager.default.fileExists(atPath: $0) }
        guard !paths.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/mdls")
            proc.arguments = ["-name", "kMDItemDisplayName"] + paths
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = Pipe()
            var collected = Data()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                collected.append(handle.availableData)
            }
            do { try proc.run() } catch { return }
            // 等退出，8 秒还不结束就终止，避免 mdls 卡住一直挂着
            let exitSem = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { proc.waitUntilExit(); exitSem.signal() }
            if exitSem.wait(timeout: .now() + 8) == .timedOut {
                proc.terminate()
                pipe.fileHandleForReading.readabilityHandler = nil
                try? pipe.fileHandleForReading.close()
                return
            }
            pipe.fileHandleForReading.readabilityHandler = nil
            try? pipe.fileHandleForReading.close()
            let out = String(data: collected, encoding: .utf8) ?? ""
            var names: [String] = []
            for line in out.split(separator: "\n") {
                guard let r = line.range(of: "kMDItemDisplayName = ") else { continue }
                var v = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                if v.hasPrefix("\""), v.hasSuffix("\""), v.count >= 2 { v = String(v.dropFirst().dropLast()) }
                names.append(v)
            }
            // 不要求整批等长：能对上多少回填多少，个别解析失败不拖垮其余
            var alias: [String: String] = [:]
            for i in 0..<min(paths.count, names.count) {
                let p = paths[i], n = names[i]
                if !n.isEmpty && n != "null" { alias[p] = n }
            }
            guard !alias.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                for (p, n) in alias {
                    self.localNameCache[p] = n
                    self.localPinyinCache[p] = launchpadPinyin(n)
                    self.localInitialsCache[p] = launchpadInitials(n)
                }
            }
        }
    }

    private func appScore(path: String, tokens: [String]) -> Int? {
        guard let info = apps[path] else { return nil }
        let base = textScore(info.name,
                             tokens: tokens,
                             pinyin: pinyinCache[path],
                             initials: initialsCache[path])
        // bundle 名可能是英文（Messages），Finder 本地化名才是中文（信息）；两路都试取高分
        let loc = localNameCache[path] ?? info.name
        guard loc != info.name else { return base }
        let alt = textScore(loc,
                            tokens: tokens,
                            pinyin: localPinyinCache[path],
                            initials: localInitialsCache[path])
        switch (base, alt) {
        case let (b?, a?): return max(b, a)
        case let (b?, nil): return b
        case let (nil, a?): return a
        default: return nil
        }
    }

    /// 每个关键词都要命中（多词是「并且」），命中分相加
    private func textScore(_ text: String,
                           tokens: [String],
                           pinyin: String? = nil,
                           initials: String? = nil) -> Int? {
        let name = text.lowercased()
        let py = pinyin ?? launchpadPinyin(text)
        let ini = initials ?? launchpadInitials(text)
        var total = 0
        for token in tokens {
            var best = 0
            best = max(best, matchScore(name, token))
            best = max(best, matchScore(py, token))
            best = max(best, matchScore(ini, token))
            if best == 0 {
                // 兜底：查询词里带空格、逐词都对不上时，用整串再试一次
                best = matchScore(name, tokens.joined())
            }
            guard best > 0 else { return nil }
            total += best
        }
        // 关键词越长命中越可信，避免短词尾巴上的模糊命中压过精确命中
        return total
    }

    /// 精确 > 前缀 > 包含 > 子序列模糊
    private func matchScore(_ haystack: String, _ needle: String) -> Int {
        guard !needle.isEmpty, !haystack.isEmpty else { return 0 }
        if haystack == needle { return 1000 }
        if haystack.hasPrefix(needle) {
            return 900 - min(200, haystack.count - needle.count)
        }
        if let range = haystack.range(of: needle) {
            let offset = haystack.distance(from: haystack.startIndex, to: range.lowerBound)
            return 700 - min(300, offset * 12)
        }
        // 子序列模糊：字要按顺序出现，而且总跨度不能太散（太散就是噪音）
        guard needle.count >= 2 else { return 0 }
        var cursor = haystack.startIndex
        var first: String.Index?
        for character in needle {
            guard let found = haystack[cursor...].firstIndex(of: character) else { return 0 }
            if first == nil { first = found }
            cursor = haystack.index(after: found)
        }
        guard let start = first else { return 0 }
        let span = haystack.distance(from: start, to: cursor)
        guard span <= needle.count * 4 + 4 else { return 0 }
        return 400 - min(200, span * 6)
    }

    func info(for path: String) -> AppInfo? { apps[path] }

    // MARK: 拖拽落位

    func drop(token: String, at targetIndex: Int, centerHit: Bool) {
        guard slots.indices.contains(targetIndex) else { return }
        guard let sourceIndex = slots.firstIndex(where: { $0.id == token }) else { return }
        if sourceIndex == targetIndex { return }

        let source = slots[sourceIndex]
        let target = slots[targetIndex]

        if centerHit {
            switch (source, target) {
            case (.app(let draggedPath), .app(let targetPath)):
                makeFolder(paths: [targetPath, draggedPath], first: targetIndex, second: sourceIndex)
                persist()
                return
            case (.app(let draggedPath), .folder(let folder)):
                addToFolder(folder.id, path: draggedPath)
                slots.remove(at: sourceIndex)
                persist()
                return
            // 文件夹之间不允许互相吞并：拖文件夹压到另一个文件夹上，按普通排序处理
            default:
                break
            }
        }

        let item = slots.remove(at: sourceIndex)
        var destination = targetIndex
        if sourceIndex < targetIndex { destination -= 1 }
        destination = max(0, min(destination, slots.count))
        slots.insert(item, at: destination)
        persist()
    }

    private func makeFolder(paths: [String], first: Int, second: Int) {
        let lower = min(first, second)
        let upper = max(first, second)
        slots.remove(at: upper)
        slots.remove(at: lower)
        let folder = FolderRef(name: Self.defaultFolderName, apps: paths)
        slots.insert(.folder(folder), at: lower)
    }

    // MARK: 新建文件夹

    @discardableResult
    func createFolder(name: String, at index: Int) -> UUID {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = FolderRef(name: trimmed.isEmpty ? Self.defaultFolderName : trimmed, apps: [])
        let position = max(0, min(index, slots.count))
        slots.insert(.folder(folder), at: position)
        persist()
        return folder.id
    }

    // MARK: 文件夹操作

    func folder(id: UUID) -> FolderRef? {
        for slot in slots {
            if case .folder(let folder) = slot, folder.id == id { return folder }
        }
        return nil
    }

    func folderIndex(id: UUID) -> Int? {
        slots.firstIndex { slot in
            if case .folder(let folder) = slot { return folder.id == id }
            return false
        }
    }

    func renameFolder(id: UUID, to newName: String) {
        guard let index = folderIndex(id: id) else { return }
        guard case .folder(var folder) = slots[index] else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        folder.name = trimmed.isEmpty ? Self.defaultFolderName : trimmed
        slots[index] = .folder(folder)
        persist()
    }

    /// 文件夹内换位：把第 from 个 app 移到第 to 个位置（文件夹内页拖动排序用）
    func moveApp(inFolder folderID: UUID, from: Int, to: Int) {
        guard let index = folderIndex(id: folderID) else { return }
        guard case .folder(var folder) = slots[index] else { return }
        guard folder.apps.indices.contains(from), from != to else { return }
        let item = folder.apps.remove(at: from)
        var destination = to
        if from < to { destination -= 1 }
        destination = max(0, min(destination, folder.apps.count))
        folder.apps.insert(item, at: destination)
        slots[index] = .folder(folder)
        persist()
    }

    func addToFolder(_ folderID: UUID, path: String) {
        guard let index = folderIndex(id: folderID) else { return }
        guard case .folder(var folder) = slots[index] else { return }
        if !folder.apps.contains(path) { folder.apps.append(path) }
        slots[index] = .folder(folder)
    }

    func removeFromFolder(_ folderID: UUID, path: String) {
        guard let index = folderIndex(id: folderID) else { return }
        guard case .folder(var folder) = slots[index] else { return }
        folder.apps.removeAll { $0 == path }
        // 剩不到 2 个应用就自动解散：1 个退回成普通应用图标，0 个直接消失
        if folder.apps.count >= 2 {
            slots[index] = .folder(folder)
        } else if let only = folder.apps.first {
            slots[index] = .app(only)
        } else {
            slots.remove(at: index)
        }
        slots.append(.app(path))
        persist()
    }

    /// 把应用从文件夹里拖出来：落在哪儿就插到哪儿（targetIndex 为松手位置对应的槽位）
    func pullOutOfFolder(_ folderID: UUID, path: String, to targetIndex: Int?) {
        guard let index = folderIndex(id: folderID),
              case .folder(var folder) = slots[index] else { return }
        folder.apps.removeAll { $0 == path }

        var removedSlot = false
        if folder.apps.count >= 2 {
            slots[index] = .folder(folder)
        } else if let only = folder.apps.first {
            slots[index] = .app(only)
        } else {
            slots.remove(at: index)
            removedSlot = true
        }

        var insertAt = targetIndex ?? (index + 1)
        if removedSlot && insertAt > index { insertAt -= 1 }
        insertAt = max(0, min(insertAt, slots.count))
        slots.insert(.app(path), at: insertAt)
        persist()
    }

    func dissolveFolder(_ folderID: UUID) {
        guard let index = folderIndex(id: folderID),
              case .folder(let folder) = slots[index] else { return }
        slots.remove(at: index)
        slots.insert(contentsOf: folder.apps.map { Slot.app($0) }, at: index)
        persist()
    }

    func remove(slotID: String) {
        slots.removeAll { $0.id == slotID }
        persist()
    }

    /// 应用被卸载后，把它从主面板和所有文件夹里一并抹掉。
    /// 文件夹里剩不到 2 个就按既有规则自动解散，别留一个空壳。
    func purgeApp(path: String) {
        var changed = false
        var next: [Slot] = []
        for slot in slots {
            switch slot {
            case .app(let p):
                if p == path { changed = true } else { next.append(slot) }
            case .folder(var folder):
                let before = folder.apps.count
                folder.apps.removeAll { $0 == path }
                if folder.apps.count == before { next.append(slot); continue }
                changed = true
                if folder.apps.count >= 2 {
                    next.append(.folder(folder))
                } else if let only = folder.apps.first {
                    next.append(.app(only))
                }
            }
        }
        guard changed else { return }
        slots = next
        persist()
    }

    // MARK: 启动

    func launch(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    }
}

