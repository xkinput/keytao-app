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
            if glass.cornerRadius != radius { glass.cornerRadius = radius }
            if layer.cornerRadius != radius { layer.cornerRadius = radius }
            glassRim.isHidden = !showsGlassRim
            if glassRim.radius != radius { glassRim.radius = radius }
            glassRim.isDark = usesDarkGlass
            let tintAlpha = GlassBackdropPolicy.liquidGlassTintAlpha(
                fillAlpha: fill.alpha,
                isDarkGlass: usesDarkGlass,
                hasBackgroundImage: image != nil,
                strongGlassTint: strongGlassTint
            )
            let tint = fill.nsColor.withAlphaComponent(tintAlpha)
            if glass.tintColor != tint { glass.tintColor = tint }
        }
        #endif
    }

    final class GlassRimView: NSView {
        var radius: CGFloat = 0 {
            didSet { needsDisplay = true }
        }
        var isDark: Bool = true {
            didSet { if oldValue != isDark { needsDisplay = true } }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            let width: CGFloat = 1.25
            let inset = width / 2
            let rect = bounds.insetBy(dx: inset, dy: inset)
            let corner = max(0, min(radius, min(bounds.width, bounds.height) / 2) - inset)
            guard !rect.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
            context.saveGState()
            defer { context.restoreGState() }
            context.addPath(CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil))
            context.setLineWidth(width)
            context.replacePathWithStrokedPath()
            context.clip()
            let highlight = isDark
                ? NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.52), 0),
                    (.white.withAlphaComponent(0.14), 0.48),
                    (.black.withAlphaComponent(0.24), 1)
                )
                : NSGradient(colorsAndLocations:
                    (.white.withAlphaComponent(0.85), 0),
                    (NSColor(calibratedRed: 0.14, green: 0.22, blue: 0.36, alpha: 0.10), 0.5),
                    (NSColor(calibratedRed: 0.10, green: 0.18, blue: 0.32, alpha: 0.20), 1)
                )
            highlight?.draw(from: NSPoint(x: rect.minX, y: rect.maxY),
                            to: NSPoint(x: rect.maxX, y: rect.minY), options: [])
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
