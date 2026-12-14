import AppKit

/// 全 App 统一的「液态玻璃」入口。
///
/// 用户要的是 macOS 26/27 系统自带的那种真玻璃：有折射、有边缘高光、会随底下内容变化。
/// 所以只要系统给 `NSGlassEffectView` 就用它；老系统才退回 `NSVisualEffectView` 的模糊，
/// 保证低版本不会因为缺 API 变成一块死色块。
enum LiquidGlass {
    static var isAvailable: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// 直接造一块玻璃（调用方自己决定放哪儿、多大）
    static func make(frame: NSRect = .zero,
                     radius: CGFloat,
                     material: NSVisualEffectView.Material = .underWindowBackground,
                     blending: NSVisualEffectView.BlendingMode = .behindWindow) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .regular
            glass.cornerRadius = radius
            glass.autoresizingMask = [.width, .height]
            if #available(macOS 27.0, *) {
                glass.effectIsInteractive = true
            }
            return glass
        }
        let effect = NSVisualEffectView(frame: frame)
        effect.material = material
        effect.blendingMode = blending
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = radius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        return effect
    }

    /// 把玻璃铺在最底层（内容都在它上面）
    @discardableResult
    static func install(in host: NSView,
                        frame: NSRect,
                        radius: CGFloat,
                        material: NSVisualEffectView.Material = .underWindowBackground,
                        blending: NSVisualEffectView.BlendingMode = .behindWindow) -> NSView {
        let glass = make(frame: frame, radius: radius, material: material, blending: blending)
        if let first = host.subviews.first {
            host.addSubview(glass, positioned: .below, relativeTo: first)
        } else {
            host.addSubview(glass, positioned: .below, relativeTo: nil)
        }
        return glass
    }
}
// MARK: - 玻璃通透度总控

/// App 里每一处玻璃都有独立滑杆，这里统一登记、统一落盘。
/// 滑杆值 0…100：100 = 玻璃最实（默认，观感不变），越小越透。
enum GlassSurface: String, CaseIterable {
    case folderTile
    case dragGhost
    case searchBar
    case cornerButtons
    case settingsPanel
    case promptBox

    var title: String {
        switch self {
        case .folderTile: return "文件夹图标玻璃"
        case .dragGhost: return "拖拽瓦片玻璃"
        case .searchBar: return "搜索框玻璃"
        case .cornerButtons: return "右上按钮玻璃"
        case .settingsPanel: return "设置面板玻璃"
        case .promptBox: return "输入弹框玻璃"
        }
    }

    var defaultsKey: String { "LaunchpadGlassAlpha_" + rawValue }
}

enum GlassTuning {
    private final class WeakView {
        weak var view: NSView?
        init(_ v: NSView) { view = v }
    }

    private static var registry: [GlassSurface: [WeakView]] = [:]

    static func value(_ surface: GlassSurface) -> Double {
        (UserDefaults.standard.object(forKey: surface.defaultsKey) as? Double) ?? 100
    }

    static func alpha(_ surface: GlassSurface) -> CGFloat {
        let v = max(0, min(100, value(surface))) / 100
        return CGFloat(0.20 + 0.80 * v)
    }

    /// 造好玻璃就登记一下，滑杆一改立刻同步
    static func register(_ view: NSView, _ surface: GlassSurface) {
        view.alphaValue = alpha(surface)
        var list = registry[surface] ?? []
        list.removeAll { $0.view == nil }
        list.append(WeakView(view))
        registry[surface] = list
    }

    static func set(_ raw: Double, for surface: GlassSurface) {
        let v = max(0, min(100, raw))
        UserDefaults.standard.set(v, forKey: surface.defaultsKey)
        guard let list = registry[surface] else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for box in list { box.view?.alphaValue = alpha(surface) }
        CATransaction.commit()
    }

    static func applyAll() {
        for surface in GlassSurface.allCases {
            guard let list = registry[surface] else { continue }
            for box in list { box.view?.alphaValue = alpha(surface) }
        }
    }
}
