import CoreGraphics

enum GlassBackdropPolicy {
    static let liquidShadowInset: CGFloat = 36

    struct Shadow {
        let opacity: CGFloat
        let offsetY: CGFloat
        let radius: CGFloat
    }

    static func liquidShadows(isDarkGlass: Bool) -> (ambient: Shadow, contact: Shadow) {
        if isDarkGlass {
            return (Shadow(opacity: 0.32, offsetY: 8, radius: 13),
                    Shadow(opacity: 0.25, offsetY: 2, radius: 2.5))
        }
        return (Shadow(opacity: 0.18, offsetY: 7, radius: 13),
                Shadow(opacity: 0.16, offsetY: 2, radius: 2.5))
    }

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
    /// Light glass uses 24% of the fill alpha (17.5% on `#FCFDFFBA`).
    /// Dark glass deepens the tint beneath light ink and caps it at 44% to keep color visible.
    /// Wallpaper glass and strong dark overrides keep their own tint factors.
    static func liquidGlassTintAlpha(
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
        if hasBackgroundImage {
            return baseAlpha * 0.16
        }
        return isDarkGlass ? min(baseAlpha * 1.1, 0.44) : baseAlpha * 0.24
    }

    /// Borderless `.clear` Liquid Glass keeps a subtle optical rim on both light
    /// (top specular glass sheen + hairline 0.75pt meniscus rim) and dark glass.
    static func showsSyntheticOuterRim(requested: Bool, isDarkGlass: Bool) -> Bool {
        requested
    }
}
