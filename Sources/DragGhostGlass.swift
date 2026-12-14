import AppKit

/// 拖拽时跟手的那块「液态玻璃托盘」。
///
/// 目标就是 macOS 26/27 系统启动台拖文件夹时的观感：一块真正的系统玻璃瓦片，
/// 底下被压住的图标会被磨砂、透光，而不是一张画好的半透明白方块。
/// 所以这里直接用系统的 `NSGlassEffectView`，并把文件夹缩略图放进它的
/// `contentView`（玻璃自己负责材质，内容只负责图标），这样玻璃和内容严丝合缝，
/// 不会出现「玻璃比图标大一圈」的白边。
enum DragGhost {
    /// App 图标圆角 ≈ 边长 22.37%（和系统图标一致的连续圆角比例）
    static let plateRadiusRatio: CGFloat = 0.2237

    static func makeWindow(icon: NSImage, side: CGFloat, cornerRadius: CGFloat? = nil, glass: Bool = false) -> NSWindow {
        let s = max(24, side)
        let panel = NSWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: s, height: s)),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // 玻璃瓦片自己就有边缘高光，再叠窗口投影会在外面留一圈黑边
        panel.hasShadow = !glass
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]

        let host = NSView(frame: NSRect(x: 0, y: 0, width: s, height: s))
        host.wantsLayer = true

        // 瓦片图案自己内缩了 1.5%、圆角 22%，玻璃底板按同样的尺寸和圆角裁，
        // 这样玻璃的边和缩略图的边完全重合，看着才是一块玻璃，而不是两个方块叠着
        let inset = s * 0.015
        let plateFrame = host.bounds.insetBy(dx: inset, dy: inset)
        let radius = cornerRadius ?? plateFrame.width * 0.22

        if glass, let plate = makeGlassPlate(frame: plateFrame, radius: radius) {
            // 玻璃只当底板，缩略图作为兄弟视图压在它上面。
            // 不用 glass.contentView 挂图：玻璃会把图的固有尺寸（256pt）顶成窗口最小尺寸，拖起来就变大了。
            host.addSubview(plate)
            let imageView = NSImageView(frame: plateFrame)
            imageView.image = icon
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.autoresizingMask = [.width, .height]
            imageView.translatesAutoresizingMaskIntoConstraints = true
            host.addSubview(imageView)
        } else {
            let imageView = NSImageView(frame: host.bounds)
            imageView.image = icon
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.autoresizingMask = [.width, .height]
            host.addSubview(imageView)
        }

        panel.contentView = host
        // NSGlassEffectView 会把自己的 contentView（256pt 的瓦片图）的固有尺寸报成窗口的最小内容尺寸，
        // 一赋 contentView 窗口就被撑到 259pt —— 拖起来肉眼可见地变大。
        // 这里强制把窗口尺寸钉回 s，并把内容层重新贴满。
        panel.contentMinSize = NSSize(width: 1, height: 1)
        panel.setContentSize(NSSize(width: s, height: s))
        host.frame = NSRect(x: 0, y: 0, width: s, height: s)
        if glass {
            // 系统窗口投影会在玻璃瓦片外面留一圈黑边，玻璃自己已有边缘高光，这里彻底关掉并让系统重算
            panel.hasShadow = false
            panel.invalidateShadow()
        }
        return panel
    }

    /// 系统液态玻璃：材质交给 NSGlassEffectView，缩略图塞进 contentView
    private static func makeGlassPlate(frame: NSRect, radius: CGFloat) -> NSView? {
        guard #available(macOS 26.0, *) else { return nil }

        let glass = NSGlassEffectView(frame: frame)
        glass.style = .clear
        glass.cornerRadius = radius
        glass.autoresizingMask = [.width, .height]
        glass.translatesAutoresizingMaskIntoConstraints = true
        GlassTuning.register(glass, .dragGhost)
        return glass
    }
}