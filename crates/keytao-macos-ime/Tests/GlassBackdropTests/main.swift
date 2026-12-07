import CoreGraphics
import Foundation

private func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func expectClose(_ actual: CGFloat?, _ expected: CGFloat, tolerance: CGFloat = 0.001, _ message: String) {
    guard let actual else {
        fputs("FAIL: \(message): got nil, expected \(expected)\n", stderr)
        exit(1)
    }
    expect(abs(actual - expected) <= tolerance, "\(message): got \(actual), expected \(expected)")
}

// 1. Built-in light Liquid Glass (#F5F9FFBA + dark ink #142238):
//    uses native `.regular` glass, `tintColor = nil`, and no synthetic outer rim.
expect(
    !GlassBackdropPolicy.requiresDarkGlass(
        isLiquidMaterial: true,
        isLightScheme: true,
        foregroundRed: 0x14,
        foregroundGreen: 0x22,
        foregroundBlue: 0x38
    ),
    "white light Liquid Glass with dark ink must not force dark glass"
)
expect(
    GlassBackdropPolicy.prefersRegularGlass(
        isDarkGlass: false,
        hasBackgroundImage: false,
        strongGlassTint: false
    ),
    "light Liquid Glass without image uses native .regular style"
)
expect(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillRed: 0xF5,
        fillGreen: 0xF9,
        fillBlue: 0xFF,
        fillAlpha: 0xBA,
        isDarkGlass: false,
        hasBackgroundImage: false,
        strongGlassTint: false
    ) == nil,
    "neutral white light Liquid Glass must stay untinted (nil) so refraction is preserved"
)
expect(
    !GlassBackdropPolicy.showsSyntheticOuterRim(requested: true, isDarkGlass: false),
    "light native .regular Liquid Glass must not draw a synthetic outer rim"
)

// 2. Colored custom light Liquid Glass (e.g., pastel rose #FFDDE8C0) uses `.regular` + subtle 16% tint.
expect(
    GlassBackdropPolicy.prefersRegularGlass(
        isDarkGlass: false,
        hasBackgroundImage: false,
        strongGlassTint: false
    ),
    "colored custom light Liquid Glass uses .regular style"
)
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillRed: 0xFF,
        fillGreen: 0xDD,
        fillBlue: 0xE8,
        fillAlpha: 0xC0,
        isDarkGlass: false,
        hasBackgroundImage: false,
        strongGlassTint: false
    ),
    CGFloat(0xC0) / 255 * 0.16,
    "colored custom light Liquid Glass uses subtle 16% tint multiplier"
)

// 3. Dark Liquid Glass preset (#20293A66 + light ink #F2F6FF) stays completely unchanged.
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
expect(
    !GlassBackdropPolicy.prefersRegularGlass(
        isDarkGlass: true,
        hasBackgroundImage: false,
        strongGlassTint: false
    ),
    "dark Liquid Glass preserves .clear style"
)
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillRed: 0x20,
        fillGreen: 0x29,
        fillBlue: 0x3A,
        fillAlpha: 0x66,
        isDarkGlass: true,
        hasBackgroundImage: false,
        strongGlassTint: false
    ),
    CGFloat(0x66) / 255 * 0.16,
    "dark Liquid Glass preserves exact 16% tint multiplier"
)
expect(
    GlassBackdropPolicy.showsSyntheticOuterRim(requested: true, isDarkGlass: true),
    "dark .clear Liquid Glass keeps synthetic outer rim when borderless"
)
expect(
    !GlassBackdropPolicy.showsSyntheticOuterRim(requested: false, isDarkGlass: true),
    "outer rim respects requested=false"
)

// 4. Custom light theme that explicitly pairs Liquid Glass with white ink keeps dark-glass safeguard.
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
expect(
    !GlassBackdropPolicy.prefersRegularGlass(
        isDarkGlass: true,
        hasBackgroundImage: false,
        strongGlassTint: true
    ),
    "dark-glass override stays on .clear style"
)
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillRed: 0x2B,
        fillGreen: 0x36,
        fillBlue: 0x4B,
        fillAlpha: 0xCD,
        isDarkGlass: true,
        hasBackgroundImage: false,
        strongGlassTint: true
    ),
    CGFloat(0xCD) / 255 * 0.85,
    "strongGlassTint keeps 85% tint multiplier"
)

// 5. Light Liquid Glass with a background image keeps `.clear` + 16% tint so wallpaper shines through.
expect(
    !GlassBackdropPolicy.prefersRegularGlass(
        isDarkGlass: false,
        hasBackgroundImage: true,
        strongGlassTint: false
    ),
    "light Liquid Glass with background image stays on .clear style"
)
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillRed: 0xF5,
        fillGreen: 0xF9,
        fillBlue: 0xFF,
        fillAlpha: 0xBA,
        isDarkGlass: false,
        hasBackgroundImage: true,
        strongGlassTint: false
    ),
    CGFloat(0xBA) / 255 * 0.16,
    "light Liquid Glass with background image stays at 16%"
)

// 6. Fully transparent fill produces nil tintColor.
expect(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillRed: 0x20,
        fillGreen: 0x29,
        fillBlue: 0x3A,
        fillAlpha: 0,
        isDarkGlass: true,
        hasBackgroundImage: false,
        strongGlassTint: false
    ) == nil,
    "zero-alpha fill produces nil tintColor"
)

// 7. Non-liquid material never requests dark-glass override.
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
