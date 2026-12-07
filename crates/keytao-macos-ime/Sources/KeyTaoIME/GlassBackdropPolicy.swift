import CoreGraphics

enum GlassBackdropPolicy {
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

    /// Computes the `NSGlassEffectView.tintColor` alpha from the theme fill alpha.
    ///
    /// Dark glass stays at 16% (unchanged); light glass without a background image uses 78%
    /// so white Liquid Glass keeps a luminous frosted-white body and legible dark text over
    /// both bright and dark windows behind the floating panel.
    static func liquidGlassTintAlpha(
        fillAlpha: Int,
        isDarkGlass: Bool,
        hasBackgroundImage: Bool,
        strongGlassTint: Bool
    ) -> CGFloat {
        let baseAlpha = CGFloat(min(max(fillAlpha, 0), 255)) / 255
        let factor: CGFloat
        if strongGlassTint {
            factor = 0.85
        } else if !isDarkGlass && !hasBackgroundImage {
            factor = 0.78
        } else {
            factor = 0.16
        }
        return baseAlpha * factor
    }
}
