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

// 1. Built-in light Liquid Glass (#FCFDFFBA + dark ink #142238):
//    stays on live `.clear` (avoids `.regular` inactive grey collapse in non-activating panels),
//    uses a 17.5% white tint and enables the optical outer rim.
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
    !GlassBackdropPolicy.prefersRegularGlass(
        isDarkGlass: false,
        hasBackgroundImage: false,
        strongGlassTint: false
    ),
    "floating non-activating light Liquid Glass stays on live .clear style"
)
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillAlpha: 0xBA,
        isDarkGlass: false,
        hasBackgroundImage: false,
        strongGlassTint: false
    ),
    0.175,
    "neutral white light Liquid Glass uses a 17.5% tint"
)
expect(
    GlassBackdropPolicy.showsSyntheticOuterRim(requested: true, isDarkGlass: false),
    "light borderless .clear Liquid Glass renders optical dome sheen and hairline rim"
)
expect(
    !GlassBackdropPolicy.showsSyntheticOuterRim(requested: false, isDarkGlass: false),
    "light outer rim respects requested=false"
)

// 2. Colored custom light Liquid Glass (e.g., pastel rose #FFDDE8C0) uses `.clear` + delicate 24% tint.
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillAlpha: 0xC0,
        isDarkGlass: false,
        hasBackgroundImage: false,
        strongGlassTint: false
    ),
    CGFloat(0xC0) / 255 * 0.24,
    "colored custom light Liquid Glass uses delicate 24% tint multiplier"
)

// 3. Dark Liquid Glass (#20293A66 + light ink) uses a 44% cool tint.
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
        fillAlpha: 0x66,
        isDarkGlass: true,
        hasBackgroundImage: false,
        strongGlassTint: false
    ),
    0.44,
    "dark Liquid Glass uses a 44% tint for light ink over bright backdrops"
)
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
        fillAlpha: 0xFF, isDarkGlass: true, hasBackgroundImage: false, strongGlassTint: false
    ),
    0.44,
    "opaque dark theme fills are capped to preserve native glass transparency"
)
expect(
    GlassBackdropPolicy.showsSyntheticOuterRim(requested: true, isDarkGlass: true),
    "dark .clear Liquid Glass keeps synthetic outer rim when borderless"
)
expect(
    !GlassBackdropPolicy.showsSyntheticOuterRim(requested: false, isDarkGlass: true),
    "dark outer rim respects requested=false"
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

// 5. Light Liquid Glass with a background image keeps `.clear` + 16% tint so wallpaper shines through.
expectClose(
    GlassBackdropPolicy.liquidGlassTintAlpha(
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

// 8. Both native appearances have a close contact shadow and a wider ambient shadow.
let lightShadows = GlassBackdropPolicy.liquidShadows(isDarkGlass: false)
let darkShadows = GlassBackdropPolicy.liquidShadows(isDarkGlass: true)
for shadows in [lightShadows, darkShadows] {
    expect(shadows.contact.opacity > 0 && shadows.ambient.opacity > 0, "both shadow passes are visible")
    expect(shadows.contact.offsetY > 0 && shadows.ambient.offsetY > shadows.contact.offsetY,
           "both shadows fall below the panel edge")
    expect(shadows.ambient.radius > shadows.contact.radius, "ambient shadow diffuses farther than contact")
    expect(GlassBackdropPolicy.liquidShadowInset >= shadows.ambient.offsetY + 2 * shadows.ambient.radius,
           "inset contains the ambient shadow")
}
expect(darkShadows.contact.opacity > lightShadows.contact.opacity, "dark glass contact shadow anchors on light surfaces")

print("Glass backdrop policy tests passed")
