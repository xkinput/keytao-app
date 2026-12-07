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
    private var maskRadius: CGFloat?
    private(set) var usesDarkGlass = false

    var usesNativeGlass: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { return materialView is NSGlassEffectView }
        #endif
        return false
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
            let preferredStyle: NSGlassEffectView.Style = GlassBackdropPolicy.prefersRegularGlass(
                isDarkGlass: usesDarkGlass,
                hasBackgroundImage: image != nil,
                strongGlassTint: strongGlassTint
            ) ? .regular : .clear
            if glass.style != preferredStyle { glass.style = preferredStyle }
            if glass.cornerRadius != radius { glass.cornerRadius = radius }
            if layer.cornerRadius != radius { layer.cornerRadius = radius }
            let showsRim = GlassBackdropPolicy.showsSyntheticOuterRim(
                requested: showsGlassRim,
                isDarkGlass: usesDarkGlass
            )
            glassRim.isHidden = !showsRim
            if glassRim.radius != radius { glassRim.radius = radius }
            glassRim.appearanceStyle = usesDarkGlass ? .darkOuterRim : .lightOuterGlass
            let tint: NSColor?
            if let tintAlpha = GlassBackdropPolicy.liquidGlassTintAlpha(
                fillRed: fill.red,
                fillGreen: fill.green,
                fillBlue: fill.blue,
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

    final class GlassRimView: NSView {
        enum AppearanceStyle: Equatable {
            case darkOuterRim
            case lightOuterGlass
            case lightSelectedPill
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
            switch appearanceStyle {
            case .darkOuterRim:
                let width: CGFloat = 1.25
                let inset = width / 2
                let rect = bounds.insetBy(dx: inset, dy: inset)
                let corner = max(0, min(radius, min(bounds.width, bounds.height) / 2) - inset)
                guard !rect.isEmpty else { return }
                context.saveGState()
                defer { context.restoreGState() }
                context.addPath(CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil))
                context.setLineWidth(width)
                context.replacePathWithStrokedPath()
                context.clip()
                let highlight = NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.52), 0),
                    (.white.withAlphaComponent(0.14), 0.48),
                    (.black.withAlphaComponent(0.24), 1)
                )
                highlight?.draw(from: NSPoint(x: rect.minX, y: rect.maxY),
                                to: NSPoint(x: rect.maxX, y: rect.minY), options: [])
            case .lightOuterGlass:
                let outerCorner = max(0, min(radius, min(bounds.width, bounds.height) / 2))
                // Luminous curved-glass upper reflection so light Liquid Glass reads as bright
                // lit crystal rather than flat grey over bright white/light-grey apps.
                context.saveGState()
                context.addPath(CGPath(roundedRect: bounds, cornerWidth: outerCorner, cornerHeight: outerCorner, transform: nil))
                context.clip()
                let dome = NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.38), 0),
                    (.white.withAlphaComponent(0.12), 0.28),
                    (.white.withAlphaComponent(0.0), 0.54)
                )
                dome?.draw(from: NSPoint(x: bounds.midX, y: bounds.maxY),
                           to: NSPoint(x: bounds.midX, y: bounds.minY), options: [])
                context.restoreGState()

                // Delicate 0.75pt optical meniscus rim: bright specular top-left catchlight
                // fading to a whisper-fine glass refraction edge at bottom-right.
                let width: CGFloat = 0.75
                let inset = width / 2
                let rect = bounds.insetBy(dx: inset, dy: inset)
                let corner = max(0, min(radius, min(bounds.width, bounds.height) / 2) - inset)
                guard !rect.isEmpty else { return }
                context.saveGState()
                defer { context.restoreGState() }
                context.addPath(CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil))
                context.setLineWidth(width)
                context.replacePathWithStrokedPath()
                context.clip()
                let meniscus = NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.92), 0),
                    (.white.withAlphaComponent(0.38), 0.42),
                    (NSColor(calibratedRed: 0.07, green: 0.14, blue: 0.27, alpha: 0.10), 1)
                )
                meniscus?.draw(from: NSPoint(x: rect.minX, y: rect.maxY),
                               to: NSPoint(x: rect.maxX, y: rect.minY), options: [])
            case .lightSelectedPill:
                let outerCorner = max(0, min(radius, min(bounds.width, bounds.height) / 2))
                // Subtle top specular sheen for a curved Liquid Glass selection capsule.
                context.saveGState()
                context.addPath(CGPath(roundedRect: bounds, cornerWidth: outerCorner, cornerHeight: outerCorner, transform: nil))
                context.clip()
                let sheen = NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.24), 0),
                    (.white.withAlphaComponent(0.06), 0.36),
                    (.white.withAlphaComponent(0.0), 0.62)
                )
                sheen?.draw(from: NSPoint(x: bounds.midX, y: bounds.maxY),
                            to: NSPoint(x: bounds.midX, y: bounds.minY), options: [])
                context.restoreGState()

                // Delicate luminous hairline catchlight without any opaque grey border.
                let width: CGFloat = 0.75
                let inset = width / 2
                let rect = bounds.insetBy(dx: inset, dy: inset)
                let corner = max(0, min(radius, min(bounds.width, bounds.height) / 2) - inset)
                guard !rect.isEmpty else { return }
                context.saveGState()
                defer { context.restoreGState() }
                context.addPath(CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil))
                context.setLineWidth(width)
                context.replacePathWithStrokedPath()
                context.clip()
                let rim = NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.52), 0),
                    (.white.withAlphaComponent(0.18), 0.5),
                    (.white.withAlphaComponent(0.08), 1)
                )
                rim?.draw(from: NSPoint(x: rect.minX, y: rect.maxY),
                          to: NSPoint(x: rect.maxX, y: rect.minY), options: [])
            }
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

    // Both floating panels are drawn on the main thread and can reuse the decoded image.
    private final class ImageCache {
        private var cachedID: String?
        private var stamp: Date?
        private var bytes: Int?
        private var nextCheck: TimeInterval = 0
        private var cachedImage: CGImage?

        func image(for id: String?) -> CGImage? {
            guard let id else {
                cachedID = nil
                cachedImage = nil
                return nil
            }
            let now = ProcessInfo.processInfo.systemUptime
            let changed = cachedID != id
            guard changed || now >= nextCheck else { return cachedImage }
            nextCheck = now + 2
            cachedID = id
            let hex = id.utf8.dropFirst(7)
            let validCustom = id.hasPrefix("custom-") && hex.count == 64 && hex.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
            guard validCustom || ["ink-mist", "tidal-blue", "dune-light"].contains(id) else {
                cachedImage = nil
                return nil
            }
            let url = ImeThemeManager.shared.backgroundsDirectory.appendingPathComponent("\(id).png")
            let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard changed || stamp != info?.contentModificationDate || bytes != info?.fileSize else { return cachedImage }
            stamp = info?.contentModificationDate
            bytes = info?.fileSize
            cachedImage = nil
            guard info?.isRegularFile == true, info?.isSymbolicLink != true,
                  let size = info?.fileSize, size > 0, size <= 16 * 1024 * 1024,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  CGImageSourceGetType(source) as String? == "public.png",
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
/// over pure white and light-grey desktop windows.
final class PanelShadowBackdropView: NSView {
    private let shadowHost = CALayer()
    private let shadowLayer = CAShapeLayer()
    private let contactShadowLayer = CAShapeLayer()
    private let exteriorMask = CAShapeLayer()
    private var lastSize: NSSize = .zero
    private var lastPathKey = ""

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
        shadowHost.addSublayer(shadowLayer)
        shadowHost.addSublayer(contactShadowLayer)
        layer?.addSublayer(shadowHost)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(style: ImeTheme.ShadowStyle?, enabled: Bool, lightLiquidGlass: Bool) {
        isHidden = !enabled
        if lightLiquidGlass && enabled {
            shadowLayer.shadowOpacity = 1
            shadowLayer.shadowColor = NSColor(calibratedRed: 0.05, green: 0.09, blue: 0.17, alpha: 0.24).cgColor
            shadowLayer.shadowOffset = CGSize(width: 0, height: -8)
            shadowLayer.shadowRadius = 14
            contactShadowLayer.isHidden = false
            contactShadowLayer.shadowOpacity = 1
            contactShadowLayer.shadowColor = NSColor(calibratedRed: 0.05, green: 0.09, blue: 0.17, alpha: 0.16).cgColor
            contactShadowLayer.shadowOffset = CGSize(width: 0, height: -2)
            contactShadowLayer.shadowRadius = 3.5
        } else {
            shadowLayer.shadowOpacity = 1
            shadowLayer.shadowColor = style?.color.cgColor
            shadowLayer.shadowOffset = CGSize(width: 0, height: -(style?.offsetY ?? 0))
            shadowLayer.shadowRadius = (style?.blurRadius ?? 0) / 2
            contactShadowLayer.isHidden = true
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
        let pathKey = rects.map {
            "\($0.0.origin.x),\($0.0.origin.y),\($0.0.width),\($0.0.height),\($0.1)"
        }.joined(separator: ";")
        guard lastSize != size || lastPathKey != pathKey else { return }
        lastSize = size
        lastPathKey = pathKey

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
