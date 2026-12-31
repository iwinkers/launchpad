import Foundation

/// 随 iCloud 布局一起跨机同步的外观/偏好设置。
///
/// 不同步：开机自启（本机系统登录项，另一台 Mac 需要重新授权注册）、
/// 窗口位置（跟各自屏幕走）、远端更新清单地址（本机网络配置）、更新检查时间戳、一次性清理标记。
enum SyncedSettings {

    /// 每个键在 UserDefaults 里的真实类型，云端解码后要还原成对应类型
    enum ValueKind {
        case bool, integer, number
    }

    static let kinds: [String: ValueKind] = [
        "LaunchpadThemeMode": .integer,            // 0 跟随系统 / 1 浅色 / 2 深色
        "LaunchpadShowLabels": .bool,              // 显示应用名称
        "LaunchpadGlassTransparency": .number,    // 主面板液态玻璃通透度
        "LaunchpadFolderGlassTransparency": .number, // 文件夹液态玻璃通透度
        "LaunchpadScrimStrength": .number,         // 主面板遮罩强度
        "LaunchpadGlassAlpha_folderTile": .number, // 文件夹图标玻璃
        "LaunchpadGlassAlpha_dragGhost": .number,  // 拖拽瓦片玻璃
        "LaunchpadGlassAlpha_searchBar": .number,  // 搜索框玻璃
        "LaunchpadGlassAlpha_cornerButtons": .number, // 右上按钮玻璃
        "LaunchpadGlassAlpha_settingsPanel": .number, // 设置面板玻璃
        "LaunchpadGlassAlpha_promptBox": .number, // 输入弹框玻璃
    ]

    static var keys: [String] { Array(kinds.keys) }

    /// 从本机 UserDefaults 收集当前偏好，打包进云端载荷
    static func collect() -> [String: SettingValue] {
        var out: [String: SettingValue] = [:]
        let def = UserDefaults.standard
        for (key, kind) in kinds {
            switch kind {
            case .bool:
                if let v = def.object(forKey: key) as? Bool { out[key] = .bool(v) }
            case .integer:
                if let v = def.object(forKey: key) as? Int { out[key] = .integer(v) }
                else if let v = def.object(forKey: key) as? Double { out[key] = .integer(Int(v)) }
            case .number:
                if let v = def.object(forKey: key) as? Double { out[key] = .number(v) }
                else if let v = def.object(forKey: key) as? Int { out[key] = .number(Double(v)) }
            }
        }
        return out
    }

    /// 把云端偏好写回本机 UserDefaults（套用远端时调用，落在 applyingRemote 保护内，不会再推上去）
    static func apply(_ dict: [String: SettingValue]?) {
        guard let dict else { return }
        let def = UserDefaults.standard
        for (key, value) in dict {
            switch value {
            case .bool(let v): def.set(v, forKey: key)
            case .integer(let v): def.set(v, forKey: key)
            case .number(let v): def.set(v, forKey: key)
            }
        }
    }
}

/// 云端包里的一个偏好值：自带类型标记，解码后还原成 UserDefaults 里的正确类型
enum SettingValue: Codable {
    case bool(Bool)
    case integer(Int)
    case number(Double)

    private enum CodingKeys: String, CodingKey { case b, i, d }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let v = try? c.decode(Bool.self, forKey: .b) { self = .bool(v); return }
        if let v = try? c.decode(Int.self, forKey: .i) { self = .integer(v); return }
        if let v = try? c.decode(Double.self, forKey: .d) { self = .number(v); return }
        throw DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "未知偏好值"))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .bool(let v): try c.encode(v, forKey: .b)
        case .integer(let v): try c.encode(v, forKey: .i)
        case .number(let v): try c.encode(v, forKey: .d)
        }
    }
}
