import Cocoa
import ImageIO

final class PanelBackdrop {
    private let layer = CALayer()
    private static let cache = ImageCache()
    private weak var host: NSView?
    private weak var content: NSView?
    private var materialView: NSView?
    private var currentMaterial: CandidatePanelMaterial = .flat
    private let tintView = NSView()
    private let glassRim = GlassRimView()
    private let finish = FinishView()
    private var maskRadius: CGFloat?
    private(set) var usesDarkGlass = false

    var usesNativeGlass: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { return materialView is NSGlassEffectView }
        #endif
        return false
    }

    var nativeGlassScheme: EffectiveThemeColorScheme? {
        usesNativeGlass ? (usesDarkGlass ? .dark : .light) : nil
    }

    func attach(to view: NSView, content: NSView, imageGravity: CALayerContentsGravity = .resizeAspectFill) {
        host = view
        self.content = content
        content.frame = view.bounds
        content.autoresizingMask = [.width, .height]
        content.wantsLayer = true
        view.addSubview(content)
        layer.contentsGravity = imageGravity
        layer.masksToBounds = true
        layer.actions = ["contents": NSNull(), "opacity": NSNull(), "bounds": NSNull(),
                         "position": NSNull(), "cornerRadius": NSNull()]
        layer.frame = content.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        content.layer?.insertSublayer(layer, at: 0)
        finish.frame = content.bounds
        finish.autoresizingMask = [.width, .height]
        finish.layerContentsRedrawPolicy = .duringViewResize
        finish.isHidden = true
        content.addSubview(finish, positioned: .below, relativeTo: nil)
    }

    /// The gradient and the light line belong to a flat panel. An image or a material wins over them.
    func finish(_ gradient: ThemeGradient?, highlight: ThemeColor?, radius: CGFloat, borderWidth: CGFloat) {
        let flat = currentMaterial == .flat
        finish.look = .init(gradient: flat && layer.contents == nil ? gradient : nil,
                            highlight: flat ? highlight : nil, radius: radius, borderWidth: borderWidth)
        finish.isHidden = !flat || gradient == nil && highlight == nil
    }

    static func clearImageCache() {
        cache.clear()
    }

    func refreshBackgroundImageIfNeeded(_ id: String?) -> Bool {
        guard let id else { return false }
        let latest = Self.cache.image(for: id)
        let current = layer.contents as AnyObject?
        return (latest as AnyObject?) !== current
    }

    func apply(_ id: String?, fill: ThemeColor, material: CandidatePanelMaterial?, radius: CGFloat,
               scheme: EffectiveThemeColorScheme, showsGlassRim: Bool = false,
               strongGlassTint: Bool = false) {
        let image = Self.cache.image(for: id)
        layer.contents = image
        layer.opacity = Float(fill.alpha) / 255
        let requested = material ?? .flat
        if requested != currentMaterial, let host, let content {
            currentMaterial = requested
            #if compiler(>=6.2)
            if #available(macOS 26.0, *), let glass = materialView as? NSGlassEffectView {
                glass.contentView = nil
            }
            #endif
            content.removeFromSuperview()
            content.translatesAutoresizingMaskIntoConstraints = true
            tintView.removeFromSuperview()
            glassRim.removeFromSuperview()
            layer.removeFromSuperlayer()
            layer.frame = content.bounds
            layer.cornerRadius = 0
            content.layer?.insertSublayer(layer, at: 0)
            materialView?.removeFromSuperview()
            materialView = requested == .flat ? nil : makeMaterialView(requested)
            maskRadius = nil
            if let materialView {
                materialView.frame = host.bounds
                materialView.autoresizingMask = [.width, .height]
                host.addSubview(materialView)
                content.frame = materialView.bounds
                #if compiler(>=6.2)
                if #available(macOS 26.0, *), let glass = materialView as? NSGlassEffectView {
                    // Let the native glass sample the image or desktop directly.
                    layer.removeFromSuperlayer()
                    layer.frame = host.bounds
                    host.layer?.insertSublayer(layer, at: 0)
                    glass.contentView = content
                    glassRim.frame = content.bounds
                    glassRim.autoresizingMask = [.width, .height]
                    glassRim.layerContentsRedrawPolicy = .duringViewResize
                    content.addSubview(glassRim, positioned: .below, relativeTo: nil)
                } else {
                    materialView.addSubview(content)
                }
                #else
                materialView.addSubview(content)
                #endif
            } else {
                content.frame = host.bounds
                host.addSubview(content)
            }
        }
        host?.layer?.backgroundColor = image == nil && materialView == nil ? fill.cgColor : nil
        usesDarkGlass = scheme == .dark
        if let materialView {
            let appearance: NSAppearance.Name = usesDarkGlass ? .darkAqua : .aqua
            if materialView.appearance?.name != appearance {
                materialView.appearance = NSAppearance(named: appearance)
            }
        }
        if let frost = materialView as? NSVisualEffectView {
            tintView.layer?.backgroundColor = fill.nsColor.withAlphaComponent(CGFloat(fill.alpha) / 255 * 0.28).cgColor
            if radius != maskRadius {
                maskRadius = radius
                frost.maskImage = Self.roundedMask(radius)
            }
        }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), let glass = materialView as? NSGlassEffectView {
            // `.clear` stays live and refractive while the host text app keeps key focus;
            // `.regular` collapses into its inactive muted grey in non-activating panels.
            if glass.style != .clear { glass.style = .clear }
            if glass.cornerRadius != radius { glass.cornerRadius = radius }
            if layer.cornerRadius != radius { layer.cornerRadius = radius }
            glassRim.isHidden = !showsGlassRim
            if glassRim.radius != radius { glassRim.radius = radius }
            glassRim.appearanceStyle = usesDarkGlass ? .darkOuterRim : .lightOuterGlass
            let tint: NSColor?
            if let tintAlpha = GlassBackdropPolicy.liquidGlassTintAlpha(
                fillAlpha: fill.alpha,
                isDarkGlass: usesDarkGlass,
                hasBackgroundImage: image != nil,
                strongGlassTint: strongGlassTint
            ) {
                tint = fill.nsColor.withAlphaComponent(tintAlpha)
            } else {
                tint = nil
            }
            if glass.tintColor != tint { glass.tintColor = tint }
        }
        #endif
    }

    private final class FinishView: NSView {
        struct Look: Equatable {
            var gradient: ThemeGradient?
            var highlight: ThemeColor?
            var radius: CGFloat
            var borderWidth: CGFloat
        }

        var look: Look? {
            didSet { if oldValue != look { needsDisplay = true } }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let look, let context = NSGraphicsContext.current?.cgContext else { return }
            look.gradient?.fill(bounds, radius: look.radius, in: context)
            // It follows the corners and fades out on them, like an inset shadow of one pixel.
            let inset = max(1, look.borderWidth) + 0.5
            let line = bounds.insetBy(dx: inset, dy: inset)
            guard let highlight = look.highlight, line.width > 0, line.height > 0 else { return }
            let corner = max(1, min(look.radius - inset, line.width / 2, line.height / 2))
            context.addPath(CGPath(roundedRect: line, cornerWidth: corner, cornerHeight: corner, transform: nil))
            context.setLineWidth(1)
            context.replacePathWithStrokedPath()
            context.clip()
            NSGradient(starting: highlight.nsColor, ending: highlight.nsColor.withAlphaComponent(0))?
                .draw(from: NSPoint(x: line.midX, y: line.maxY), to: NSPoint(x: line.midX, y: line.maxY - corner),
                      options: [.drawsBeforeStartingLocation])
        }
    }

    final class GlassRimView: NSView {
        enum AppearanceStyle: Equatable {
            case darkOuterRim
            case lightOuterGlass
            case lightSelectedPill
            case darkSelectedPill
        }

        var radius: CGFloat = 0 {
            didSet { if oldValue != radius { needsDisplay = true } }
        }
        var appearanceStyle: AppearanceStyle = .darkOuterRim {
            didSet { if oldValue != appearanceStyle { needsDisplay = true } }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard !bounds.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
            let width: CGFloat
            let sheen: NSGradient?
            let rim: NSGradient?
            let coolReturn = NSColor(srgbRed: 0.59, green: 0.77, blue: 1, alpha: 1)
            switch appearanceStyle {
            case .lightOuterGlass:
                width = 0.75
                sheen = NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.46), 0),
                    (.white.withAlphaComponent(0.12), 0.19),
                    (.white.withAlphaComponent(0.02), 0.38),
                    (.white.withAlphaComponent(0), 0.54)
                )
                rim = NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.98), 0),
                    (.white.withAlphaComponent(0.82), 0.22),
                    (.white.withAlphaComponent(0.14), 0.53),
                    (coolReturn.withAlphaComponent(0.08), 0.72),
                    (.white.withAlphaComponent(0.63), 1)
                )
            case .darkOuterRim:
                width = 0.85
                sheen = NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.29), 0),
                    (coolReturn.withAlphaComponent(0.09), 0.19),
                    (coolReturn.withAlphaComponent(0), 0.52)
                )
                rim = NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.86), 0),
                    (coolReturn.withAlphaComponent(0.50), 0.24),
                    (coolReturn.withAlphaComponent(0.09), 0.52),
                    (coolReturn.withAlphaComponent(0.14), 0.74),
                    (coolReturn.withAlphaComponent(0.63), 1)
                )
            case .lightSelectedPill, .darkSelectedPill:
                let dark = appearanceStyle == .darkSelectedPill
                width = 0.75
                sheen = NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(dark ? 0.31 : 0.38), 0),
                    (coolReturn.withAlphaComponent(0.10), 0.24),
                    (coolReturn.withAlphaComponent(0), 0.55)
                )
                rim = NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.74), 0),
                    (.white.withAlphaComponent(0.15), 0.49),
                    (coolReturn.withAlphaComponent(dark ? 0.50 : 0.40), 1)
                )
            }

            let corner = max(0, min(radius, min(bounds.width, bounds.height) / 2))
            context.saveGState()
            context.addPath(CGPath(roundedRect: bounds, cornerWidth: corner, cornerHeight: corner, transform: nil))
            context.clip()
            sheen?.draw(from: NSPoint(x: bounds.midX, y: bounds.maxY),
                        to: NSPoint(x: bounds.midX, y: bounds.minY), options: [])
            context.restoreGState()

            let inset = width / 2
            let rect = bounds.insetBy(dx: inset, dy: inset)
            guard !rect.isEmpty else { return }
            let innerCorner = max(0, corner - inset)
            context.saveGState()
            defer { context.restoreGState() }
            context.addPath(CGPath(roundedRect: rect, cornerWidth: innerCorner, cornerHeight: innerCorner, transform: nil))
            context.setLineWidth(width)
            context.replacePathWithStrokedPath()
            context.clip()
            let slant = rect.height * 0.035
            rim?.draw(from: NSPoint(x: rect.midX - slant, y: rect.maxY),
                      to: NSPoint(x: rect.midX + slant, y: rect.minY),
                      options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])
        }
    }

    private func makeMaterialView(_ material: CandidatePanelMaterial) -> NSView {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), material == .liquid {
            let glass = NSGlassEffectView()
            glass.style = .clear
            return glass
        }
        #endif
        let frost = NSVisualEffectView()
        frost.blendingMode = .behindWindow
        frost.material = .popover
        frost.state = .active
        tintView.wantsLayer = true
        tintView.frame = frost.bounds
        tintView.autoresizingMask = [.width, .height]
        frost.addSubview(tintView)
        return frost
    }

    private static func roundedMask(_ radius: CGFloat) -> NSImage? {
        guard radius > 0 else { return nil }
        let inset = ceil(radius)
        let size = NSSize(width: inset * 2 + 1, height: inset * 2 + 1)
        let mask = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        return mask
    }

    static let allowedBuiltInBackgroundIDs: Set<String> = [
        "ridge-day", "ridge-day-panel", "ridge-night", "ridge-night-panel",
        "sky-day", "sky-day-panel", "sky-night", "sky-night-panel",
        "leaves-day", "leaves-day-panel", "leaves-night", "leaves-night-panel",
        "ink-mist", "tidal-blue", "dune-light",
    ]

    static func isAllowedBackgroundID(_ id: String) -> Bool {
        if allowedBuiltInBackgroundIDs.contains(id) {
            return true
        }
        let hex = id.utf8.dropFirst(7)
        return id.hasPrefix("custom-") && hex.count == 64 && hex.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    // Both floating panels are drawn on the main thread and can reuse the decoded image.
    private final class ImageCache {
        private struct FileStamp: Equatable {
            let sec: Int
            let nsec: Int
            let ctimeSec: Int
            let ctimeNsec: Int
            let ino: UInt64
            let size: Int64
        }

        private var cachedID: String?
        private var stamp: FileStamp?
        private var nextCheck: TimeInterval = 0
        private var cachedImage: CGImage?

        func clear() {
            cachedID = nil
            stamp = nil
            nextCheck = 0
            cachedImage = nil
        }

        func image(for id: String?) -> CGImage? {
            guard let id else {
                cachedID = nil
                stamp = nil
                cachedImage = nil
                return nil
            }
            let now = ProcessInfo.processInfo.systemUptime
            let changed = cachedID != id
            guard changed || now >= nextCheck else { return cachedImage }
            nextCheck = now + 2
            cachedID = id
            guard PanelBackdrop.isAllowedBackgroundID(id) else {
                stamp = nil
                cachedImage = nil
                return nil
            }
            let backgrounds = ImeThemeManager.shared.backgroundsDirectory
            let candidates = [
                backgrounds.appendingPathComponent("\(id).jpg"),
                backgrounds.appendingPathComponent("\(id).png"),
            ]
            var st = stat()
            guard let url = candidates.first(where: {
                lstat($0.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
            }) else {
                stamp = nil
                cachedImage = nil
                return nil
            }
            let currentStamp = FileStamp(
                sec: st.st_mtimespec.tv_sec,
                nsec: st.st_mtimespec.tv_nsec,
                ctimeSec: st.st_ctimespec.tv_sec,
                ctimeNsec: st.st_ctimespec.tv_nsec,
                ino: st.st_ino,
                size: st.st_size
            )
            guard changed || stamp != currentStamp else { return cachedImage }
            stamp = currentStamp
            cachedImage = nil
            guard currentStamp.size > 0, currentStamp.size <= 16 * 1024 * 1024,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let imageType = CGImageSourceGetType(source) as String?,
                  (imageType == "public.png" || imageType == "public.jpeg"),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int,
                  (1...1600).contains(width), (1...1600).contains(height) else { return nil }
            cachedImage = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            return cachedImage
        }
    }
}

/// Renders an exterior-only drop shadow strictly outside the glass/panel capsules so
/// translucent Liquid Glass interiors stay clean while casting visible elevation depth
/// over both light and dark desktop windows.
final class PanelShadowBackdropView: NSView {
    private let shadowHost = CALayer()
    private let shadowLayer = CAShapeLayer()
    private let contactShadowLayer = CAShapeLayer()
    private let exteriorMask = CAShapeLayer()
    private struct ShadowRectKey: Equatable {
        let rect: NSRect
        let radius: CGFloat
    }
    private var lastSize: NSSize = .zero
    private var lastRects: [ShadowRectKey] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        exteriorMask.fillRule = .evenOdd
        shadowHost.mask = exteriorMask
        for sublayer in [shadowHost, shadowLayer, contactShadowLayer, exteriorMask] {
            sublayer.actions = Dictionary(uniqueKeysWithValues: [
                "bounds", "position", "path", "shadowPath", "hidden", "shadowColor",
                "shadowRadius", "shadowOpacity", "shadowOffset", "contentsScale"
            ].map { ($0, NSNull()) })
        }
        contactShadowLayer.isHidden = true
        // First CSS shadow layer sits on top of the second layer.
        shadowHost.addSublayer(contactShadowLayer)
        shadowHost.addSublayer(shadowLayer)
        layer?.addSublayer(shadowHost)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(style: ImeTheme.ShadowStyle?, enabled: Bool, liquidGlassScheme: EffectiveThemeColorScheme?) {
        isHidden = !enabled
        if enabled, let liquidGlassScheme {
            let dark = liquidGlassScheme == .dark
            let shadows = GlassBackdropPolicy.liquidShadows(isDarkGlass: dark)
            let ink = dark ? NSColor.black : NSColor(srgbRed: 0.05, green: 0.09, blue: 0.17, alpha: 1)
            contactShadowLayer.isHidden = false
            for (layer, shadow) in [(contactShadowLayer, shadows.ambient), (shadowLayer, shadows.contact)] {
                layer.shadowOpacity = 1
                layer.shadowColor = ink.withAlphaComponent(shadow.opacity).cgColor
                layer.shadowOffset = CGSize(width: 0, height: -shadow.offsetY)
                layer.shadowRadius = shadow.radius
            }
        } else {
            shadowLayer.shadowOpacity = 1
            shadowLayer.shadowColor = style?.color.cgColor
            shadowLayer.shadowOffset = CGSize(width: 0, height: -(style?.offsetY ?? 0))
            shadowLayer.shadowRadius = (style?.blurRadius ?? 0) / 2
            contactShadowLayer.isHidden = style?.contact == nil
            if let contact = style?.contact {
                contactShadowLayer.shadowOpacity = 1
                contactShadowLayer.shadowColor = contact.color.cgColor
                contactShadowLayer.shadowOffset = CGSize(width: 0, height: -contact.offsetY)
                contactShadowLayer.shadowRadius = contact.blurRadius / 2
            }
        }
    }

    func updateGeometry(in size: NSSize, rects: [(NSRect, CGFloat)], scale: CGFloat) {
        let nextFrame = NSRect(origin: .zero, size: size)
        if frame != nextFrame {
            frame = nextFrame
        }
        let effectiveScale = max(1, scale)
        if shadowHost.contentsScale != effectiveScale {
            for sublayer in [shadowHost, shadowLayer, contactShadowLayer, exteriorMask] {
                sublayer.contentsScale = effectiveScale
            }
        }
        let rectKeys = rects.map { ShadowRectKey(rect: $0.0, radius: $0.1) }
        guard lastSize != size || lastRects != rectKeys else { return }
        lastSize = size
        lastRects = rectKeys

        let boundsRect = CGRect(origin: .zero, size: size)
        let combined = CGMutablePath()
        for (rect, rawCorner) in rects where !rect.isEmpty {
            let corner = max(0, min(rawCorner, min(rect.width, rect.height) / 2))
            combined.addRoundedRect(in: rect, cornerWidth: corner, cornerHeight: corner)
        }
        shadowHost.frame = boundsRect
        shadowLayer.frame = boundsRect
        shadowLayer.path = combined
        shadowLayer.shadowPath = combined
        contactShadowLayer.frame = boundsRect
        contactShadowLayer.path = combined
        contactShadowLayer.shadowPath = combined
        exteriorMask.frame = boundsRect
        let exterior = CGMutablePath()
        exterior.addRect(boundsRect)
        exterior.addPath(combined)
        exteriorMask.path = exterior
    }
}
