import AppKit
import Foundation

// MARK: - 版本比较

/// 按点分段做数值比较（3.0.13 < 3.1.0 < 3.1.0.1），不按字符串比
func launchpadVersionCompare(_ lhs: String, _ rhs: String) -> ComparisonResult {
    let a = lhs.split(separator: ".").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
    let b = rhs.split(separator: ".").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
    for i in 0..<max(a.count, b.count) {
        let x = i < a.count ? a[i] : 0
        let y = i < b.count ? b[i] : 0
        if x != y { return x < y ? .orderedAscending : .orderedDescending }
    }
    return .orderedSame
}

// MARK: - 更新清单

struct UpdateManifest {
    var version: String
    var build: Int
    var url: String
    var notes: String

    var versionText: String { build > 0 ? "\(version) (\(build))" : version }
}

struct UpdateFailure: Error {
    var message: String
}

enum UpdateCheckResult {
    case upToDate(current: String)
    case available(UpdateManifest)
    case failed(String)
}

// MARK: - 更新检查

/// 启动时比对远端版本号：清单按优先级取三处
/// 1. 环境变量 LP_UPDATE_MANIFEST（自测用）
/// 2. iCloud 的「启动台/update.json」（两台 Mac 自动同步，不依赖外部托管）
/// 3. 设置里的远端地址（UserDefaults key = LaunchpadUpdateManifestURL，可填 https 链接）
final class UpdateChecker {
    static let shared = UpdateChecker()

    private let lastCheckKey = "LaunchpadLastUpdateCheck"
    private let manifestURLKey = "LaunchpadUpdateManifestURL"
    /// 自动检查的节流：半小时内只查一次（启动时若刚查过就不再打扰），手动点「检查更新」不受限
    private let autoInterval: TimeInterval = 30 * 60
    private var running = false

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    static var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    }

    static var icloudManifestURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/启动台/update.json")
    }

    private func manifestLocations() -> [URL] {
        var urls: [URL] = []
        if let path = ProcessInfo.processInfo.environment["LP_UPDATE_MANIFEST"], !path.isEmpty {
            urls.append(URL(fileURLWithPath: path))
        }
        urls.append(UpdateChecker.icloudManifestURL)
        if let raw = UserDefaults.standard.string(forKey: manifestURLKey),
           !raw.isEmpty, let remote = URL(string: raw) {
            urls.append(remote)
        }
        return urls
    }

    /// force = true 是用户主动点「检查更新」，跳过节流
    func check(force: Bool, completion: @escaping (UpdateCheckResult) -> Void) {
        if running { return }
        let now = Date().timeIntervalSince1970
        if !force, now - UserDefaults.standard.double(forKey: lastCheckKey) < autoInterval { return }
        running = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let result = self.performCheck()
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: self.lastCheckKey)
            DispatchQueue.main.async {
                self.running = false
                completion(result)
            }
        }
    }

    private func performCheck() -> UpdateCheckResult {
        var lastError = "未找到更新清单"
        for location in manifestLocations() {
            guard let data = loadData(from: location) else { continue }
            guard let manifest = parseManifest(data) else {
                lastError = "更新清单格式不正确"
                continue
            }
            if launchpadVersionCompare(manifest.version, UpdateChecker.currentVersion) == .orderedDescending {
                return .available(manifest)
            }
            return .upToDate(current: UpdateChecker.currentVersion)
        }
        return .failed(lastError)
    }

    private func loadData(from url: URL) -> Data? {
        if url.isFileURL { return try? Data(contentsOf: url) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("Launchpad/\(UpdateChecker.currentVersion)", forHTTPHeaderField: "User-Agent")
        var payload: Data?
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, _, _ in
            payload = data
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 10)
        return payload
    }

    private func parseManifest(_ data: Data) -> UpdateManifest? {
        guard let raw = try? JSONSerialization.jsonObject(with: data),
              let object = raw as? [String: Any] else { return nil }
        guard let version = (object["version"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty else { return nil }
        guard let link = object["url"] as? String, !link.isEmpty else { return nil }
        var build = 0
        if let number = object["build"] as? NSNumber { build = number.intValue }
        else if let text = object["build"] as? String { build = Int(text) ?? 0 }
        let notes = (object["notes"] as? String) ?? ""
        return UpdateManifest(version: version, build: build, url: link, notes: notes)
    }

    // MARK: 下载并覆盖安装

    func install(_ manifest: UpdateManifest,
                 status: @escaping (String) -> Void,
                 failure: @escaping (String) -> Void) {
        guard let url = URL(string: manifest.url) else {
            failure("更新地址无效")
            return
        }
        status("正在下载…")
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.downloadTask(with: request) { [weak self] temp, _, error in
            guard let self else { return }
            guard let temp, error == nil else {
                let message = error?.localizedDescription ?? "未知错误"
                DispatchQueue.main.async { failure("下载失败：\(message)") }
                return
            }
            // 下载回来的临时文件在 handler 返回后就会被系统删掉，
            // 必须在这里立刻搬到自己的目录，再异步解压
            let staging = URL(fileURLWithPath: "/tmp/launchpad-update-\(manifest.version).zip")
            do {
                if FileManager.default.fileExists(atPath: staging.path) {
                    try FileManager.default.removeItem(at: staging)
                }
                try FileManager.default.moveItem(at: temp, to: staging)
            } catch {
                let message = "保存更新包失败：\(error.localizedDescription)"
                self.logUpdate(message)
                DispatchQueue.main.async { failure(message) }
                return
            }
            DispatchQueue.main.async { status("正在解压…") }
            DispatchQueue.global(qos: .userInitiated).async {
                let result = self.unpack(staging, manifest: manifest)
                DispatchQueue.main.async {
                    switch result {
                    case .success(let appPath):
                        status("正在安装，启动台马上重启…")
                        self.runInstaller(source: appPath)
                    case .failure(let error):
                        self.logUpdate("unpack failed: \(error.message)")
                        failure(error.message)
                    }
                }
            }
        }.resume()
    }

    private func logUpdate(_ text: String) {
        let line = "[\(Date())] \(text)\n"
        lpLog("update: \(text)")
        if let data = line.data(using: .utf8) {
            let path = "/tmp/launchpad-update.log"
            if let handle = FileHandle(forWritingAtPath: path) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            } else {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
    }

    private func unpack(_ zip: URL, manifest: UpdateManifest) -> Result<String, UpdateFailure> {
        let fm = FileManager.default
        let work = URL(fileURLWithPath: "/tmp/launchpad-update-\(manifest.version)")
        do {
            if fm.fileExists(atPath: work.path) { try fm.removeItem(at: work) }
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            let local = work.appendingPathComponent("pkg.zip")
            try fm.moveItem(at: zip, to: local)
            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-x", "-k", local.path, work.path]
            try unzip.run()
            unzip.waitUntilExit()
            guard unzip.terminationStatus == 0 else { return .failure(UpdateFailure(message: "解压失败")) }
        } catch {
            return .failure(UpdateFailure(message: "解压失败：\(error.localizedDescription)"))
        }

        let items = (try? fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)) ?? []
        guard let app = items.first(where: { $0.pathExtension == "app" }) else {
            return .failure(UpdateFailure(message: "更新包里没有应用"))
        }
        // 自检：包里的版本必须和清单一致，避免把旧包/错包装上去
        if let bundle = Bundle(url: app),
           let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           launchpadVersionCompare(version, manifest.version) != .orderedSame {
            return .failure(UpdateFailure(message: "更新包版本不符（包内 \(version)）"))
        }
        return .success(app.path)
    }

    private func runInstaller(source: String) {
        // 目标取当前正在运行的 App 所在目录，不再写死 /Applications；
        // 先拷到旁侧临时 bundle，校验通过后再替换，拷贝失败就保留旧包。
        let currentURL = URL(fileURLWithPath: Bundle.main.bundlePath)
        let destDir = currentURL.deletingLastPathComponent().path
        let destName = currentURL.lastPathComponent
        let script = """
        #!/bin/sh
        exec >>/tmp/launchpad-update.log 2>&1
        echo "=== $(date) install from \(source)"
        sleep 1.6
        for p in $(pgrep -x Launchpad); do kill -9 "$p" 2>/dev/null; done
        sleep 0.4
        dest="\(destDir)/\(destName)"
        incoming="\(destDir)/\(destName).incoming"
        rm -rf "$incoming"
        echo "=== ditto to incoming"
        /usr/bin/ditto "\(source)" "$incoming"
        if [ ! -f "$incoming/Contents/Info.plist" ]; then
          echo "=== incoming copy failed, keep old bundle"
          rm -rf "$incoming"
          exit 1
        fi
        echo "=== replace old bundle"
        rm -rf "$dest"
        mv "$incoming" "$dest"
        /usr/bin/xattr -dr com.apple.quarantine "$dest" 2>/dev/null
        echo "=== replaced, reopening"
        /usr/bin/open "$dest"
        """
        let path = "/tmp/launchpad-update.sh"
        do {
            try script.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            lpLog("update: 写安装脚本失败 \(error.localizedDescription)")
            return
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = [path]
        do {
            try task.run()
        } catch {
            lpLog("update: 启动安装脚本失败 \(error.localizedDescription)")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            NSApp.terminate(nil)
        }
    }

    /// 仅用于自测：把版本比较的结果写进日志
    func debugVersionProbe() {
        let cases: [(String, String, String)] = [
            ("3.0.13", "3.1.0", "升"),
            ("3.1.0", "3.1.0", "平"),
            ("3.1.10", "3.1.9", "降"),
            ("3.0.9", "3.0.13", "升")
        ]
        var lines = ["current=\(UpdateChecker.currentVersion) (\(UpdateChecker.currentBuild))"]
        for (a, b, expect) in cases {
            let result: String
            switch launchpadVersionCompare(a, b) {
            case .orderedAscending: result = "<"
            case .orderedDescending: result = ">"
            case .orderedSame: result = "="
            }
            lines.append("\(a) \(result) \(b)  expect \(expect)")
        }
        let locations = manifestLocations().map { $0.path }.joined(separator: " | ")
        lines.append("manifest locations: \(locations)")
        try? lines.joined(separator: "\n").write(toFile: "/tmp/lp_update_probe.log", atomically: true, encoding: .utf8)
    }
}

// MARK: - 更新提示卡片（窗内自绘，不用 NSAlert）

final class UpdatePanel: NSView {
    static let panelSize = NSSize(width: 420, height: 186)

    var onInstall: (() -> Void)?
    var onLater: (() -> Void)?

    private var backdrop: NSView = NSView()
    /// 玻璃上面一层薄霜：卡片浮在图标上，不加这层字会被图标吃掉
    private let veil = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let versionLabel = NSTextField(labelWithString: "")
    private let notesLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let installButton = NSButton()
    private let laterButton = NSButton()
    private var busy = false

    /// 下载/安装过程中不许按 Esc、也不许点外面关掉
    var allowsEscape: Bool { !busy }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(manifest: UpdateManifest) {
        super.init(frame: NSRect(origin: .zero, size: UpdatePanel.panelSize))
        setup(manifest: manifest)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setup(manifest: UpdateManifest) {
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.cornerCurve = .continuous
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.26
        layer?.shadowRadius = 26
        layer?.shadowOffset = CGSize(width: 0, height: -10)

        // 和设置面板、输入卡片同一套观感
        backdrop = LiquidGlass.make(frame: bounds, radius: 18, material: .popover, blending: .withinWindow)
        addSubview(backdrop)
        GlassTuning.register(backdrop, .promptBox)

        veil.wantsLayer = true
        veil.layer?.cornerRadius = 18
        veil.layer?.cornerCurve = .continuous
        veil.layer?.masksToBounds = true
        addSubview(veil)
        refreshVeil()

        titleLabel.stringValue = "发现新版本 \(manifest.versionText)"
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        addSubview(titleLabel)

        versionLabel.stringValue = "当前 \(UpdateChecker.currentVersion) (\(UpdateChecker.currentBuild))  →  \(manifest.versionText)"
        versionLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        versionLabel.textColor = .secondaryLabelColor
        addSubview(versionLabel)

        let notes = manifest.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        notesLabel.stringValue = notes.isEmpty ? "修复已知问题并改进稳定性。" : notes
        notesLabel.font = NSFont.systemFont(ofSize: 12)
        notesLabel.textColor = .secondaryLabelColor
        notesLabel.maximumNumberOfLines = 3
        notesLabel.lineBreakMode = .byWordWrapping
        notesLabel.cell?.wraps = true
        notesLabel.cell?.isScrollable = false
        addSubview(notesLabel)

        statusLabel.stringValue = ""
        statusLabel.font = NSFont.systemFont(ofSize: 11.5)
        statusLabel.textColor = .tertiaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        addSubview(statusLabel)

        installButton.title = "下载并安装"
        installButton.bezelStyle = .rounded
        installButton.controlSize = .regular
        installButton.font = NSFont.systemFont(ofSize: 13)
        installButton.keyEquivalent = "\r"
        installButton.target = self
        installButton.action = #selector(installTapped)
        addSubview(installButton)

        laterButton.title = "稍后"
        laterButton.bezelStyle = .rounded
        laterButton.controlSize = .regular
        laterButton.font = NSFont.systemFont(ofSize: 13)
        laterButton.target = self
        laterButton.action = #selector(laterTapped)
        addSubview(laterButton)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshVeil()
    }

    /// 浅色压白、深色压黑，只为了让标题和说明压得住底下的图标
    private func refreshVeil() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        veil.layer?.backgroundColor = (dark
            ? NSColor(calibratedWhite: 0.10, alpha: 0.72)
            : NSColor.white.withAlphaComponent(0.92)).cgColor
        layer?.borderWidth = 0.8
        layer?.borderColor = (dark
            ? NSColor.white.withAlphaComponent(0.18)
            : NSColor.white.withAlphaComponent(0.90)).cgColor
    }

    override func layout() {
        super.layout()
        backdrop.frame = bounds
        veil.frame = bounds
        let inset: CGFloat = 20
        let width = bounds.width - inset * 2
        titleLabel.frame = NSRect(x: inset, y: 20, width: width, height: 20)
        versionLabel.frame = NSRect(x: inset, y: 46, width: width, height: 16)
        notesLabel.frame = NSRect(x: inset, y: 72, width: width, height: 46)
        statusLabel.frame = NSRect(x: inset, y: 120, width: width, height: 16)
        installButton.frame = NSRect(x: bounds.width - inset - 108, y: 138, width: 108, height: 30)
        laterButton.frame = NSRect(x: installButton.frame.minX - 10 - 74, y: 138, width: 74, height: 30)
    }

    /// 下载/安装过程中的状态文案，顺便把按钮锁住
    func showStatus(_ text: String) {
        statusLabel.stringValue = text
        if !text.isEmpty {
            busy = true
            installButton.isEnabled = false
            laterButton.isEnabled = false
        }
    }

    func showFailure(_ text: String) {
        busy = false
        statusLabel.textColor = .systemRed
        statusLabel.stringValue = text
        installButton.isEnabled = true
        laterButton.isEnabled = true
    }

    /// 仅用于自测：等价于点「下载并安装」
    func triggerInstallForTest() {
        guard !busy else { return }
        onInstall?()
    }

    @objc private func installTapped() {
        guard !busy else { return }
        onInstall?()
    }

    @objc private func laterTapped() {
        onLater?()
    }

    override func cancelOperation(_ sender: Any?) {
        guard !busy else { return }
        onLater?()
    }

    /// 卡片里吃到点击就别再往外传（否则会被当成「点空白」，连启动台一起关掉）
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? super.hitTest(point) : nil
    }
}