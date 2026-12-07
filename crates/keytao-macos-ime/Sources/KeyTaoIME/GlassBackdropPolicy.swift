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

    /// Uses macOS 26's standard adaptive `.regular` Liquid Glass for light-mode panels
    /// without a background image so the glass preserves real optical refraction,
    /// Fresnel edge highlights, and adaptive contrast over both bright and dark windows.
    /// Dark glass, wallpaper glass, and custom dark-glass overrides remain on `.clear`.
    static func prefersRegularGlass(
        isDarkGlass: Bool,
        hasBackgroundImage: Bool,
        strongGlassTint: Bool
    ) -> Bool {
        !isDarkGlass && !hasBackgroundImage && !strongGlassTint
    }

    /// Computes the `NSGlassEffectView.tintColor` alpha from the theme fill, or `nil`
    /// when untinted native light Liquid Glass should be used (`tintColor = nil`).
    ///
    /// - Neutral light white glass (high luminance, low chroma) returns `nil` so macOS 26
    ///   `.regular` glass renders pure optical lensing instead of milky white paint.
    /// - Colored custom light glass uses a subtle 16% tint factor so custom pastel hues
    ///   stay translucent and refractive.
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
                return nil
            }
            return baseAlpha * 0.16
        }
        return baseAlpha * 0.16
    }

    /// Native macOS 26 `.regular` light Liquid Glass already renders its own optical
    /// Fresnel rim and specular edge; drawing a synthetic stroke on top flattens it.
    static func showsSyntheticOuterRim(requested: Bool, isDarkGlass: Bool) -> Bool {
        requested && isDarkGlass
    }
}
