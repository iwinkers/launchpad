import AppKit

/// 玻璃边缘：用一圈「上亮下暗 + 内侧细高光 + 极轻的冷暖色边」画出玻璃的厚度与折射感。
/// 系统材质只能给毛玻璃，这里靠光的关系让它看起来像一块有厚度的玻璃板。
final class GlassEdgeView: NSView {
    var cornerRadius: CGFloat = 30
    /// 小控件（搜索框这类）用 0.5 左右的缩放，避免高光比例失真
    var scale: CGFloat = 1
    /// 玻璃底色，nil 表示只画边缘
    var fill: NSColor?
    /// 深色模式下光比要更硬一点，否则整块糊成一团
    var isDark = false
    /// false = 不画那圈 1px 的白色描边，只留漫射光（大面板用）
    var showsHairline = true
    /// 液态玻璃：多画顶面受光、一道斜向高光、一圈渐变倒角，以及跟随指针的镜面反光
    var liquid = false
    /// 指针位置（本视图坐标），nil = 用左上角那团固定反光
    var pointer: NSPoint?

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = min(cornerRadius, min(bounds.width, bounds.height) / 2)
        let h = bounds.height
        let w = bounds.width
        guard h > 10, w > 10 else { return }

        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: r, yRadius: r)
        ctx.saveGState()
        card.addClip()
        if let fill {
            fill.setFill()
            card.fill()
        }

        // 1. 上沿亮边：光从左上来，顶边最亮，很快淡下去
        linear(ctx,
               colors: [NSColor.white.withAlphaComponent(isDark ? 0.34 : 0.50),
                        NSColor.white.withAlphaComponent(isDark ? 0.10 : 0.14),
                        NSColor.white.withAlphaComponent(0.0)],
               locations: [0, 0.018, 0.075],
               from: CGPoint(x: 0, y: h), to: CGPoint(x: 0, y: h * 0.925))

        // 2. 底部内阴影：让下沿显得厚实
        linear(ctx,
               colors: [NSColor.black.withAlphaComponent(isDark ? 0.34 : 0.16),
                        NSColor.black.withAlphaComponent(isDark ? 0.12 : 0.05),
                        NSColor.black.withAlphaComponent(0.0)],
               locations: [0, 0.02, 0.09],
               from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: h * 0.09))

        // 3. 左右两侧的极淡内阴影，收出玻璃的边
        linear(ctx,
               colors: [NSColor.black.withAlphaComponent(isDark ? 0.18 : 0.10), NSColor.black.withAlphaComponent(0.0)],
               locations: [0, 1],
               from: CGPoint(x: 0, y: 0), to: CGPoint(x: w * 0.035, y: 0))
        linear(ctx,
               colors: [NSColor.black.withAlphaComponent(isDark ? 0.18 : 0.10), NSColor.black.withAlphaComponent(0.0)],
               locations: [0, 1],
               from: CGPoint(x: w, y: 0), to: CGPoint(x: w * 0.965, y: 0))

        if liquid {
            drawLiquid(ctx, w: w, h: h, r: r)
        }

        ctx.restoreGState()

        guard showsHairline else { return }

        // 4. 内侧一圈细高光（玻璃的倒角反光）
        let inner = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.4 * scale, dy: 1.4 * scale),
                                 xRadius: max(0, r - 1.2), yRadius: max(0, r - 1.2))
        inner.lineWidth = max(0.6, 1.0 * scale)
        NSColor.white.withAlphaComponent(isDark ? 0.20 : 0.26).setStroke()
        inner.stroke()

        // 5. 极轻的冷暖色偏，模拟光在玻璃边缘折射出的色散
        let cool = NSBezierPath(roundedRect: bounds.insetBy(dx: 2.6 * scale, dy: 2.6 * scale),
                                xRadius: max(0, r - 2.4), yRadius: max(0, r - 2.4))
        cool.lineWidth = max(0.5, 0.8 * scale)
        NSColor(calibratedRed: 0.72, green: 0.88, blue: 1.0, alpha: 0.10).setStroke()
        cool.stroke()

        // 6. 左上角的一小团反光
        ctx.saveGState()
        card.addClip()
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [NSColor.white.withAlphaComponent(0.10).cgColor,
                                       NSColor.white.withAlphaComponent(0.0).cgColor] as CFArray,
                              locations: [0, 1]) {
            ctx.drawRadialGradient(g,
                                   startCenter: CGPoint(x: r * 1.1, y: h - r * 0.9), startRadius: 0,
                                   endCenter: CGPoint(x: r * 1.1, y: h - r * 0.9), endRadius: 190 * scale,
                                   options: [])
        }
        ctx.restoreGState()
    }

    /// 液态玻璃的三层光：顶面受光 → 斜向高光 → 跟随指针的镜面反射
    private func drawLiquid(_ ctx: CGContext, w: CGFloat, h: CGFloat, r: CGFloat) {
        // A. 顶面受光：只有上三分之一，越往下越淡，避免整块发白
        linear(ctx,
               colors: [NSColor.white.withAlphaComponent(isDark ? 0.13 : 0.16),
                        NSColor.white.withAlphaComponent(isDark ? 0.05 : 0.06),
                        NSColor.white.withAlphaComponent(0.0)],
               locations: [0, 0.42, 1],
               from: CGPoint(x: 0, y: h), to: CGPoint(x: 0, y: h * 0.66))

        // B. 一道很宽的斜向高光，像光在玻璃表面滑过去
        linear(ctx,
               colors: [NSColor.white.withAlphaComponent(0.0),
                        NSColor.white.withAlphaComponent(isDark ? 0.045 : 0.06),
                        NSColor.white.withAlphaComponent(0.0)],
               locations: [0.18, 0.5, 0.82],
               from: CGPoint(x: w * 0.02, y: 0),
               to: CGPoint(x: w * 0.98, y: h * 0.92))

        // C. 一圈渐变倒角：左上白到几乎没有，右下压一点暗，玻璃才有厚度
        ctx.saveGState()
        let outer = NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r)
        let band = 2.2 * scale
        let innerPath = NSBezierPath(roundedRect: bounds.insetBy(dx: band, dy: band),
                                     xRadius: max(0, r - band), yRadius: max(0, r - band))
        outer.append(innerPath)
        outer.windingRule = .evenOdd
        outer.addClip()
        linear(ctx,
               colors: [NSColor.white.withAlphaComponent(isDark ? 0.42 : 0.62),
                        NSColor.white.withAlphaComponent(isDark ? 0.06 : 0.12),
                        NSColor.black.withAlphaComponent(isDark ? 0.28 : 0.12)],
               locations: [0, 0.52, 1],
               from: CGPoint(x: 0, y: h),
               to: CGPoint(x: w, y: 0))
        ctx.restoreGState()

        // D. 指针附近的镜面反光（鼠标移动时整块玻璃像被擦亮一块）
        let center: NSPoint
        let radius: CGFloat
        let strength: CGFloat
        if let p = pointer, bounds.contains(p) {
            center = p
            radius = 360 * scale
            strength = isDark ? 0.13 : 0.17
        } else {
            center = NSPoint(x: w * 0.30, y: h * 0.84)
            radius = 320 * scale
            strength = isDark ? 0.09 : 0.11
        }
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [NSColor.white.withAlphaComponent(strength).cgColor,
                                       NSColor.white.withAlphaComponent(strength * 0.38).cgColor,
                                       NSColor.white.withAlphaComponent(0.0).cgColor] as CFArray,
                              locations: [0, 0.55, 1]) {
            ctx.drawRadialGradient(g, startCenter: center, startRadius: 0,
                                   endCenter: center, endRadius: radius, options: [])
        }
        // D2. 反光中心再压一个小热点，玻璃才有"被擦亮"的焦点
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [NSColor.white.withAlphaComponent(isDark ? 0.10 : 0.13).cgColor,
                                       NSColor.white.withAlphaComponent(0.0).cgColor] as CFArray,
                              locations: [0, 1]) {
            ctx.drawRadialGradient(g, startCenter: center, startRadius: 0,
                                   endCenter: center, endRadius: 120 * scale, options: [])
        }

        // E. 底沿内侧的一道极淡反光：玻璃把桌面反上来的光，下边缘不至于死黑
        ctx.saveGState()
        let innerBand = NSBezierPath(roundedRect: bounds.insetBy(dx: 2.0 * scale, dy: 2.0 * scale),
                                     xRadius: max(0, r - 2.0 * scale),
                                     yRadius: max(0, r - 2.0 * scale))
        innerBand.addClip()
        linear(ctx,
               colors: [NSColor.white.withAlphaComponent(0.0),
                        NSColor.white.withAlphaComponent(isDark ? 0.045 : 0.06)],
               locations: [0, 1],
               from: CGPoint(x: 0, y: 16 * scale),
               to: CGPoint(x: 0, y: 0))
        ctx.restoreGState()
    }

    private func linear(_ ctx: CGContext, colors: [NSColor], locations: [CGFloat],
                        from: CGPoint, to: CGPoint) {
        guard let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                 colors: colors.map { $0.cgColor } as CFArray,
                                 locations: locations) else { return }
        ctx.drawLinearGradient(g, start: from, end: to,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
}

/// 玻璃底色层：上薄下厚的竖向渐变，比整块压白的"白纱"更像玻璃
final class GlassVeilView: NSView {
    var baseColor: NSColor = .white { didSet { needsDisplay = true } }
    var intensity: CGFloat = 0 {
        didSet {
            isHidden = intensity < 0.004
            needsDisplay = true
        }
    }
    var cornerRadius: CGFloat = 30 { didSet { needsDisplay = true } }

    override var isOpaque: Bool { false }
    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard intensity > 0.002, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = min(cornerRadius, min(bounds.width, bounds.height) / 2)
        let path = NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r)
        ctx.saveGState()
        path.addClip()
        let top = min(1, intensity * 0.55)
        let mid = min(1, intensity)
        let bottom = min(1, intensity * 1.18)
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [baseColor.withAlphaComponent(top).cgColor,
                                       baseColor.withAlphaComponent(mid).cgColor,
                                       baseColor.withAlphaComponent(bottom).cgColor] as CFArray,
                              locations: [0, 0.55, 1]) {
            ctx.drawLinearGradient(g,
                                   start: CGPoint(x: 0, y: bounds.height),
                                   end: CGPoint(x: 0, y: 0),
                                   options: [])
        }
        ctx.restoreGState()
    }
}
