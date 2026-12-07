import CoreGraphics
import Foundation

private func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func expectClose(_ actual: CGFloat, _ expected: CGFloat, tolerance: CGFloat = 0.001, _ message: String) {
    expect(abs(actual - expected) <= tolerance, "\(message): got \(actual), expected \(expected)")
}

// 1. Light Liquid Glass preset (white glass #FAFCFFD8 + dark ink #18263D) uses light Aqua glass, not dark glass.
expect(
    !GlassBackdropPolicy.requiresDarkGlass(
        isLiquidMaterial: true,
        isLightScheme: true,
        foregroundRed: 0x18,
        foregroundGreen: 0x26,
        foregroundBlue: 0x3D
    ),
    "white light Liquid Glass with dark ink must not force dark glass"
)
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillAlpha: 0xD8,
        isDarkGlass: false,
        hasBackgroundImage: false,
        strongGlassTint: false
    ),
    CGFloat(0xD8) / 255 * 0.78,
    "light Liquid Glass without image uses 78% tint multiplier"
)

// 2. Dark Liquid Glass preset (#20293A66 + light ink #F2F6FF) remains unchanged at 16% tint multiplier.
expect(
    !GlassBackdropPolicy.requiresDarkGlass(
        isLiquidMaterial: true,
        isLightScheme: false,
        foregroundRed: 0xF2,
        foregroundGreen: 0xF6,
        foregroundBlue: 0xFF
    ),
    "dark scheme does not set light-mode dark-glass override"
)
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillAlpha: 0x66,
        isDarkGlass: true,
        hasBackgroundImage: false,
        strongGlassTint: false
    ),
    CGFloat(0x66) / 255 * 0.16,
    "dark Liquid Glass preserves exact 16% tint multiplier"
)

// 3. Custom light theme that explicitly pairs Liquid Glass with white ink keeps dark-glass safeguard.
expect(
    GlassBackdropPolicy.requiresDarkGlass(
        isLiquidMaterial: true,
        isLightScheme: true,
        foregroundRed: 0xFF,
        foregroundGreen: 0xFF,
        foregroundBlue: 0xFF
    ),
    "custom light Liquid Glass with white ink keeps dark-glass override"
)
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillAlpha: 0xCD,
        isDarkGlass: true,
        hasBackgroundImage: false,
        strongGlassTint: true
    ),
    CGFloat(0xCD) / 255 * 0.85,
    "strongGlassTint keeps 85% tint multiplier"
)

// 4. Light Liquid Glass with a background image keeps 16% tint so wallpaper is not washed out.
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillAlpha: 0xD8,
        isDarkGlass: false,
        hasBackgroundImage: true,
        strongGlassTint: false
    ),
    CGFloat(0xD8) / 255 * 0.16,
    "light Liquid Glass with background image stays at 16%"
)

// 5. Non-liquid material never requests dark-glass override.
expect(
    !GlassBackdropPolicy.requiresDarkGlass(
        isLiquidMaterial: false,
        isLightScheme: true,
        foregroundRed: 0xFF,
        foregroundGreen: 0xFF,
        foregroundBlue: 0xFF
    ),
    "frosted/flat material does not trigger Liquid Glass override"
)

print("Glass backdrop policy tests passed")
