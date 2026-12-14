import Foundation
import AppKit

// MARK: - 应用信息

struct AppInfo: Hashable {
    let path: String
    let name: String
}

// MARK: - 磁盘扫描

enum AppScanner {
    static var searchRoots: [String] {
        [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Volumes/Preboot/Cryptexes/App/System/Applications",
            "/Applications/Utilities",
            NSHomeDirectory() + "/Applications"
        ]
    }

    static func scan(excluding excludedPath: String) -> [AppInfo] {
        var found: [String: AppInfo] = [:]
        for root in searchRoots {
            collect(in: root, depth: 0, excluded: excludedPath, into: &found)
        }
        return found.values.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private static func collect(in dir: String, depth: Int, excluded: String, into out: inout [String: AppInfo]) {
        guard depth <= 2 else { return }
        let url = URL(fileURLWithPath: dir)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsPackageDescendants, .skipsHiddenFiles]
        ) else { return }

        for item in items {
            let path = item.path
            if path == excluded { continue }
            if item.pathExtension.lowercased() == "app" {
                if out[path] == nil {
                    let name = displayName(for: path) ?? item.deletingPathExtension().lastPathComponent
                    out[path] = AppInfo(path: path, name: name)
                }
            } else if depth < 2 {
                let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir { collect(in: path, depth: depth + 1, excluded: excluded, into: &out) }
            }
        }
    }

    static func displayName(for path: String) -> String? {
        guard let bundle = Bundle(path: path) else { return nil }
        let localized = bundle.localizedInfoDictionary
        let candidates: [String?] = [
            localized?["CFBundleDisplayName"] as? String,
            localized?["CFBundleName"] as? String,
            bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
            bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
        ]
        return candidates.compactMap { $0 }.first(where: { !$0.isEmpty })
    }
}

// MARK: - 拼音

private let pinyinLock = NSLock()

func launchpadPinyin(_ text: String) -> String {
    pinyinLock.lock()
    defer { pinyinLock.unlock() }
    let mutable = NSMutableString(string: text) as CFMutableString
    CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
    CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
    return (mutable as String)
        .replacingOccurrences(of: " ", with: "")
        .lowercased()
}

func launchpadInitials(_ text: String) -> String {
    var result = ""
    for ch in text {
        if let first = launchpadPinyin(String(ch)).first {
            result.append(first)
        }
    }
    return result
}

// MARK: - 布局数据

struct FolderRef: Codable, Hashable, Identifiable {
    var id: UUID = UUID()
    var name: String
    var apps: [String]
}

enum Slot: Codable, Hashable, Identifiable {
    case app(String)
    case folder(FolderRef)

    var id: String {
        switch self {
        case .app(let path): return "app:" + path
        case .folder(let folder): return "folder:" + folder.id.uuidString
        }
    }

    var kindLabel: String {
        switch self {
        case .app: return "app"
        case .folder: return "folder"
        }
    }

    var appPaths: [String] {
        switch self {
        case .app(let path): return [path]
        case .folder(let folder): return folder.apps
        }
    }
}