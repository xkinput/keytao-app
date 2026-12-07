import CoreGraphics

enum GlassBackdropPolicy {
    static let lightLiquidShadowInset: CGFloat = 36

    /// Preserves dark-glass rendering for custom light-mode themes that explicitly pair
    /// Liquid Glass with light/white candidate text.
    static func requiresDarkGlass(
        isLiquidMaterial: Bool,
        isLightScheme: Bool,
        foregroundRed: Int,
        foregroundGreen: Int,
        foregroundBlue: Int
    ) -> Bool {
        isLiquidMaterial && isLightScheme && min(foregroundRed, foregroundGreen, foregroundBlue) >= 208
    }

    /// Keeps floating non-activating IME panels on `.clear` Liquid Glass so macOS 26/27
    /// `NSGlassEffectView` stays live and refractive while the host text app keeps key focus
    /// (instead of collapsing into `.regular`'s inactive muted grey `#F1F1F1` fallback).
    static func prefersRegularGlass(
        isDarkGlass: Bool,
        hasBackgroundImage: Bool,
        strongGlassTint: Bool
    ) -> Bool {
        false
    }

    /// Computes the `NSGlassEffectView.tintColor` alpha from the theme fill, or `nil`
    /// when the fill is completely transparent.
    ///
    /// - Neutral light white glass (high luminance, low chroma) uses 50% of the theme fill
    ///   alpha (~36.5% on `#F5F9FFBA`) so `.clear` Liquid Glass stays bright, luminous white
    ///   over white/light-grey apps while keeping clear refraction and dark-window legibility.
    /// - Colored custom light glass uses a delicate 24% tint factor so custom pastel hues stay
    ///   translucent and refractive.
    /// - Dark glass (16%), wallpaper glass (16%), and dark-glass overrides (85%) are unchanged.
    static func liquidGlassTintAlpha(
        fillRed: Int,
        fillGreen: Int,
        fillBlue: Int,
        fillAlpha: Int,
        isDarkGlass: Bool,
        hasBackgroundImage: Bool,
        strongGlassTint: Bool
    ) -> CGFloat? {
        let alpha = min(max(fillAlpha, 0), 255)
        guard alpha > 0 else { return nil }
        let baseAlpha = CGFloat(alpha) / 255
        if strongGlassTint {
            return baseAlpha * 0.85
        }
        if !isDarkGlass && !hasBackgroundImage {
            let red = min(max(fillRed, 0), 255)
            let green = min(max(fillGreen, 0), 255)
            let blue = min(max(fillBlue, 0), 255)
            let minChannel = min(red, green, blue)
            let chroma = max(red, green, blue) - minChannel
            if minChannel >= 235 && chroma <= 20 {
                return baseAlpha * 0.50
            }
            return baseAlpha * 0.24
        }
        return baseAlpha * 0.16
    }

    /// Borderless `.clear` Liquid Glass keeps a subtle optical rim on both light
    /// (top specular glass sheen + hairline 0.75pt meniscus rim) and dark glass.
    static func showsSyntheticOuterRim(requested: Bool, isDarkGlass: Bool) -> Bool {
        requested
    }
}
