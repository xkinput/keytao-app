import CoreGraphics
import Foundation
import QuartzCore
import UIKit

final class PressFxStubRuntime {
    static let shared = PressFxStubRuntime()
    var themeJson: String = ""
}

private let embeddedKeyboardJson: String = {
    let qRow = ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p"].map { #"{"label":"\#($0)","value":"\#($0)"}"# }.joined(separator: ",")
    let aRow = ["a", "s", "d", "f", "g", "h", "j", "k", "l"].map { #"{"label":"\#($0)","value":"\#($0)"}"# }.joined(separator: ",")
    let zRow = [#"{"label":"⇧","style":"function","weight":1.5,"action":{"type":"shift"}}"#]
        + ["z", "x", "c", "v", "b", "n", "m"].map { #"{"label":"\#($0)","value":"\#($0)"}"# }
        + [#"{"label":"⌫","style":"function","weight":1.5,"action":{"type":"backspace"}}"#]
    let bRow = [
        #"{"label":"123","style":"function","weight":1.3,"action":{"type":"keyboardMode","value":"numbers"}}"#,
        #"{"label":"空格","style":"space","weight":4.6,"action":{"type":"space"}}"#,
        #"{"label":"↵","style":"accent","weight":1.6,"action":{"type":"enter"}}"#,
    ].joined(separator: ",")
    return """
    {
      "version": 1,
      "meta": { "id": "keytao.qwerty26", "name": "QWERTY 26" },
      "preferences": { "keyPreviewEnabled": false, "keyHintVisible": false },
      "rows": [[\(qRow)], [\(aRow)], [\(zRow.joined(separator: ","))], [\(bRow)]],
      "numberRows": [[\(qRow)]],
      "symbolRows": [[\(qRow)]]
    }
    """
}()

@_cdecl("keytao_resolve_theme_json_with_system_scheme")
func pfx_resolve_theme(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    let json = PressFxStubRuntime.shared.themeJson
    return json.isEmpty ? nil : strdup(json)
}

@_cdecl("keytao_resolve_keyboard_json")
func pfx_resolve_keyboard(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    strdup(embeddedKeyboardJson)
}

@_cdecl("keytao_free_string")
func pfx_free_string(_ p: UnsafeMutablePointer<CChar>?) { free(p) }

private var failures = 0
private var checks = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    checks += 1
    if !condition() {
        fputs("FAIL (\(file):\(line)): \(message)\n", stderr)
        failures += 1
    }
}

private func renderBitmap(size: CGSize, scale: CGFloat = 2, draw: (CGContext) -> Void) -> [UInt8] {
    let w = Int(ceil(size.width * scale))
    let h = Int(ceil(size.height * scale))
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: scale, y: -scale)
    UIGraphicsPushContext(ctx)
    draw(ctx)
    UIGraphicsPopContext()
    return pixels
}

private func nonZeroAlphaPixels(_ pixels: [UInt8], widthPx: Int, rect: CGRect, scale: CGFloat = 2) -> Int {
    let minX = max(0, Int(floor(rect.minX * scale)))
    let maxX = min(widthPx, Int(ceil(rect.maxX * scale)))
    let heightPx = pixels.count / (widthPx * 4)
    let minY = max(0, Int(floor(rect.minY * scale)))
    let maxY = min(heightPx, Int(ceil(rect.maxY * scale)))
    var count = 0
    for py in minY..<maxY {
        let row = py * widthPx * 4
        for px in minX..<maxX where pixels[row + px * 4 + 3] > 0 {
            count += 1
        }
    }
    return count
}

private func diffPixels(_ a: [UInt8], _ b: [UInt8]) -> Int {
    precondition(a.count == b.count)
    var count = 0
    var i = 0
    while i < a.count {
        if a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] || a[i + 3] != b[i + 3] {
            count += 1
        }
        i += 4
    }
    return count
}

private let testUserRoot: URL = {
    let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KEYTAO_IOS_USER_DATA_DIR"] ?? NSTemporaryDirectory())
        .appendingPathComponent("press-fx-render-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}()

private let testConfig: KeyTaoIOSImeConfig = {
    let data = Data(embeddedKeyboardJson.utf8)
    return try! JSONDecoder().decode(KeyTaoIOSImeConfig.self, from: data)
}()

private func makeKeyboardHost(theme: KeyTaoImeTheme) -> (UIView, KeyTaoIOSKeyboardView) {
    KeyTaoIOSKeyboardView.allowDetachedPressFxForTesting = true
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 320))
    let engine = KeyTaoIOSEngine(userRoot: testUserRoot)
    let kbView = KeyTaoIOSKeyboardView(engine: engine, config: testConfig, theme: theme, state: .empty)
    kbView.frame = CGRect(x: 0, y: 0, width: 390, height: 260)
    host.addSubview(kbView)
    kbView.update(theme: theme)
    kbView.layoutIfNeeded()
    return (host, kbView)
}

private func loadTheme(at path: String) -> KeyTaoImeTheme {
    let data = try! Data(contentsOf: URL(fileURLWithPath: path))
    return try! JSONDecoder().decode(KeyTaoImeTheme.self, from: data)
}

private func patchTheme(
    _ base: KeyTaoImeTheme,
    effect: String? = nil,
    overlay: String? = nil,
    neighbors: String? = nil,
    duration: CGFloat? = 180,
    color: KeyTaoThemeColor? = KeyTaoThemeColor(red: 255, green: 211, blue: 107, alpha: 255)
) -> KeyTaoImeTheme {
    var t = base
    t.mobile.keyboard.key.pressEffect = effect
    t.mobile.keyboard.key.pressOverlay = overlay
    t.mobile.keyboard.key.pressNeighbors = neighbors
    t.mobile.keyboard.key.pressDuration = duration
    t.mobile.keyboard.key.pressEffectColor = color
    return t
}

// MARK: - 1. Market Themes End-to-End (Theme JSON -> KeyTaoImeTheme -> KeyboardView -> Drawn Effect -> DisplayLink Stops)

@main
enum PressFxRenderTests {
static func main() {
let themePaths = Array(CommandLine.arguments.dropFirst())
expect(themePaths.count >= 2, "at least two resolved market themes must be provided")

let midnightTheme = loadTheme(at: themePaths[0])
let firstSnowTheme = loadTheme(at: themePaths[1])

expect(midnightTheme.hasPressFx, "midnight-fireworks enables pressFx")
expect(midnightTheme.mobile.keyboard.key.pressFx?.body == .glow, "midnight-fireworks key body is glow")
expect(midnightTheme.mobile.keyboard.key.pressFx?.overlay == .firework, "midnight-fireworks key overlay is firework")
expect(midnightTheme.mobile.keyboard.keyTypes["enter"]?.pressNeighbors == "lightWave", "midnight-fireworks enter uses lightWave")

expect(firstSnowTheme.hasPressFx, "first-snow enables pressFx")
expect(firstSnowTheme.mobile.keyboard.key.pressFx?.body == .lift, "first-snow key body is lift")
expect(firstSnowTheme.mobile.keyboard.key.pressFx?.overlay == .snow, "first-snow key overlay is snow")

// Midnight Fireworks: press "a" (firework) and "↵" (lightWave + firework)
do {
    let (window, kbView) = makeKeyboardHost(theme: midnightTheme)
    _ = window
    let aCenter = kbView.keyCenterForTesting(label: "a")!
    let tokA = NSObject()
    let idA = ObjectIdentifier(tokA)
    let t0 = CACurrentMediaTime()
    kbView.touchDownForTesting(id: idA, at: aCenter, timestamp: t0)
    expect(kbView.isPressDisplayLinkActiveForTesting, "midnight-fireworks firework starts display link")
    let fxLayer = kbView.pressFxLayerForTesting!
    expect(fxLayer.hasActiveCanvasEffects && fxLayer.activeCanvasBurstCountForTesting == 1,
           "midnight-fireworks spawns firework canvas burst")

    let ascentPixels = renderBitmap(size: kbView.bounds.size) { ctx in
        fxLayer.drawCanvasEffects(in: ctx, at: t0 + 0.12)
    }
    let burstPixels = renderBitmap(size: kbView.bounds.size) { ctx in
        fxLayer.drawCanvasEffects(in: ctx, at: t0 + 0.50)
    }
    let wPx = Int(ceil(kbView.bounds.width * 2))
    expect(nonZeroAlphaPixels(ascentPixels, widthPx: wPx, rect: kbView.bounds) > 0, "firework ascent draws visible pixels")
    expect(nonZeroAlphaPixels(burstPixels, widthPx: wPx, rect: kbView.bounds) > 100, "firework burst draws visible rays")

    kbView.touchUpForTesting(id: idA, at: aCenter, timestamp: t0 + 0.05)
    let stillLive = kbView.stepPressFxForTesting(now: t0 + 2.0)
    expect(!stillLive, "firework finishes after expiry")
    expect(!kbView.isPressDisplayLinkActiveForTesting, "display link stops after firework finishes")
    expect(!fxLayer.hasActiveCanvasEffects && fxLayer.isCanvasLayerHiddenForTesting && !fxLayer.hasCanvasBackingForTesting,
           "canvas layer hides and drops backing bitmap after firework finishes")

    // Now press Enter -> lightWave + firework together
    let enterCenter = kbView.keyCenterForTesting(label: "↵")!
    let tokE = NSObject()
    let idE = ObjectIdentifier(tokE)
    let t1 = CACurrentMediaTime()
    kbView.touchDownForTesting(id: idE, at: enterCenter, timestamp: t1)
    expect(kbView.isPressDisplayLinkActiveForTesting, "midnight-fireworks Enter lightWave starts display link")
    expect(fxLayer.activeLightWaveCountForTesting == 1 && fxLayer.activeCanvasBurstCountForTesting == 1,
           "Enter triggers both lightWave and firework")

    let wavePixels = renderBitmap(size: kbView.bounds.size) { ctx in
        fxLayer.drawCanvasEffects(in: ctx, at: t1 + 0.35)
    }
    // Check pixels in the left half of the keyboard (far from Enter on the bottom-right!)
    let leftHalf = CGRect(x: 0, y: 40, width: kbView.bounds.width * 0.5, height: kbView.bounds.height - 40)
    expect(nonZeroAlphaPixels(wavePixels, widthPx: wPx, rect: leftHalf) > 200,
           "lightWave from Enter illuminates keys across the keyboard")

    kbView.touchUpForTesting(id: idE, at: enterCenter, timestamp: t1 + 0.05)
    let waveStillLive = kbView.stepPressFxForTesting(now: t1 + 2.0)
    expect(!waveStillLive && !kbView.isPressDisplayLinkActiveForTesting && !fxLayer.hasCanvasBackingForTesting,
           "display link stops and backing clears after lightWave + firework expire")
}

// A light wave follows the keys it was made for: other key places end it, a new label does not.
do {
    let (window, kbView) = makeKeyboardHost(theme: midnightTheme)
    _ = window
    let enter = kbView.keyCenterForTesting(label: "↵")!
    let id = ObjectIdentifier(NSObject())
    let t0 = CACurrentMediaTime()
    kbView.touchDownForTesting(id: id, at: enter, timestamp: t0)
    kbView.touchUpForTesting(id: id, at: enter, timestamp: t0 + 0.05)
    let fxLayer = kbView.pressFxLayerForTesting!
    let rebuilds = kbView.keyboardLayoutRebuildCountForTesting
    for full in [true, false] { kbView.update(clipboardFullAccess: full) }
    expect(kbView.keyboardLayoutRebuildCountForTesting > rebuilds, "the keys were laid out again")
    expect(fxLayer.activeLightWaveCountForTesting == 1, "a rebuild with the same key places keeps the light wave")
    // The press itself is over, only its wave still runs.
    _ = kbView.stepPressFxForTesting(now: t0 + 0.4)
    expect(fxLayer.activeLightWaveCountForTesting == 1, "the light wave outlives the press")
    let moved = embeddedKeyboardJson.replacingOccurrences(of: #""weight":4.6"#, with: #""weight":3.6"#)
    kbView.update(config: try! JSONDecoder().decode(KeyTaoIOSImeConfig.self, from: Data(moved.utf8)))
    expect(kbView.pressFxLayerForTesting?.activeLightWaveCountForTesting != 1, "other key places end the light wave")

    kbView.touchDownForTesting(id: id, at: kbView.keyCenterForTesting(label: "↵")!, timestamp: t0 + 1)
    let again = kbView.pressFxLayerForTesting!
    expect(again.hasActiveCanvasEffects, "the next press draws again")
    NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    expect(!again.hasActiveCanvasEffects && !again.hasCanvasBackingForTesting, "a memory warning frees the canvas")
}

// First Snow: press "j" (lift + snow)
do {
    let (window, kbView) = makeKeyboardHost(theme: firstSnowTheme)
    _ = window
    let jCenter = kbView.keyCenterForTesting(label: "j")!
    let tok = NSObject()
    let id = ObjectIdentifier(tok)
    let t0 = CACurrentMediaTime()
    kbView.touchDownForTesting(id: id, at: jCenter, timestamp: t0)
    expect(kbView.isPressDisplayLinkActiveForTesting, "first-snow snow starts display link")
    let fxLayer = kbView.pressFxLayerForTesting!
    expect(fxLayer.activeCanvasBurstCountForTesting == 1, "first-snow spawns snow canvas burst")

    let snowPixels = renderBitmap(size: kbView.bounds.size) { ctx in
        fxLayer.drawCanvasEffects(in: ctx, at: t0 + 0.35)
    }
    let wPx = Int(ceil(kbView.bounds.width * 2))
    expect(nonZeroAlphaPixels(snowPixels, widthPx: wPx, rect: kbView.bounds) > 50, "snow renders visible snowflakes")

    kbView.touchUpForTesting(id: id, at: jCenter, timestamp: t0 + 0.05)
    let live = kbView.stepPressFxForTesting(now: t0 + 2.0)
    expect(!live && !kbView.isPressDisplayLinkActiveForTesting && !fxLayer.hasCanvasBackingForTesting,
           "display link stops after snow finishes")
}

// Any additional resolved themes passed on CLI also decode cleanly.
for extraPath in themePaths.dropFirst(2) {
    let extra = loadTheme(at: extraPath)
    expect(extra.hasPressFx, "extra theme \(extraPath) enables pressFx")
}

// MARK: - 2. Body Effects: shine & swing Rendered End-to-End + Display Link Stops

for bodyName in ["shine", "swing"] {
    let themed = patchTheme(
        firstSnowTheme,
        effect: bodyName,
        overlay: "none",
        neighbors: "none",
        duration: 180,
        color: KeyTaoThemeColor(red: 255, green: 255, blue: 255, alpha: 255)
    )
    let (window, kbView) = makeKeyboardHost(theme: themed)
    _ = window
    let idleBitmap = renderBitmap(size: kbView.bounds.size) { _ in kbView.draw(kbView.bounds) }
    let aCenter = kbView.keyCenterForTesting(label: "a")!
    let tok = NSObject()
    let id = ObjectIdentifier(tok)
    let t0 = CACurrentMediaTime()
    kbView.touchDownForTesting(id: id, at: aCenter, timestamp: t0)
    expect(kbView.isPressDisplayLinkActiveForTesting, "\(bodyName) starts display link")
    let midLive = kbView.stepPressFxForTesting(now: t0 + 0.10)
    expect(midLive, "\(bodyName) is live at 100 ms")
    let activeBitmap = renderBitmap(size: kbView.bounds.size) { _ in kbView.draw(kbView.bounds) }
    expect(diffPixels(idleBitmap, activeBitmap) > 40, "\(bodyName) visibly changes rendered key pixels")

    kbView.touchUpForTesting(id: id, at: aCenter, timestamp: t0 + 0.12)
    let endLive = kbView.stepPressFxForTesting(now: t0 + 1.0)
    expect(!endLive && !kbView.isPressDisplayLinkActiveForTesting, "display link stops after \(bodyName) finishes")
}

// MARK: - 3. Remaining Overlays & rainbowWave Rendered + Static Paths Once Per Process + Backing Cleanup

do {
    let parentLayer = CALayer()
    parentLayer.bounds = CGRect(x: 0, y: 0, width: 390, height: 260)
    let fxLayer = KeyTaoIOSPressFxLayer(parent: parentLayer)
    let color = KeyTaoIOSPressFx.Color(red: 0.9, green: 0.35, blue: 0.2, alpha: 1)
    let keyRect = CGRect(x: 160, y: 120, width: 40, height: 50)
    let origin = CGPoint(x: 180, y: 145)
    let wPx = Int(ceil(parentLayer.bounds.width * 2))

    for overlayName in ["firework", "snow", "petals", "hearts", "coins", "lanterns", "bolt", "pixels"] {
        fxLayer.clear()
        let fx = KeyTaoIOSPressFx(overlay: overlayName, duration: 180, color: color)
        let started = fxLayer.spawn(fx, rect: keyRect, origin: origin, radius: 8, seed: 3, contentsScale: 2, now: 100)
        expect(started && fxLayer.hasActiveCanvasEffects, "\(overlayName) spawns canvas burst")
        let sampleTime: TimeInterval = overlayName == "bolt" ? 100.12 : 100.35
        let pixels = renderBitmap(size: parentLayer.bounds.size) { ctx in
            fxLayer.drawCanvasEffects(in: ctx, at: sampleTime)
        }
        expect(nonZeroAlphaPixels(pixels, widthPx: wPx, rect: parentLayer.bounds) > 20,
               "\(overlayName) renders non-empty pixels")
        expect(!fxLayer.stepCanvasEffects(now: 102.0), "\(overlayName) stops after expiry")
        expect(fxLayer.isCanvasLayerHiddenForTesting && !fxLayer.hasCanvasBackingForTesting,
               "\(overlayName) clears canvas backing after expiry")
    }

    // rainbowWave
    fxLayer.clear()
    let rwFx = KeyTaoIOSPressFx(neighbors: "rainbowWave", duration: 180, color: color)
    let keyCaps = [
        KeyTaoIOSLightWaves.KeyCap(rect: CGRect(x: 40, y: 80, width: 40, height: 50), cornerRadius: 10),
        KeyTaoIOSLightWaves.KeyCap(rect: CGRect(x: 160, y: 120, width: 40, height: 50), cornerRadius: 10),
        KeyTaoIOSLightWaves.KeyCap(rect: CGRect(x: 280, y: 160, width: 40, height: 50), cornerRadius: 10),
    ]
    let rwStarted = fxLayer.startLightWave(rwFx, origin: origin, keyboardBounds: parentLayer.bounds,
                                           keys: keyCaps, seed: 3, contentsScale: 2, now: 200)
    expect(rwStarted && fxLayer.activeLightWaveCountForTesting == 1, "rainbowWave starts")
    let rwPixels = renderBitmap(size: parentLayer.bounds.size) { ctx in
        fxLayer.drawCanvasEffects(in: ctx, at: 200.28)
    }
    expect(nonZeroAlphaPixels(rwPixels, widthPx: wPx, rect: parentLayer.bounds) > 100,
           "rainbowWave renders non-empty pixels")
    expect(!fxLayer.stepCanvasEffects(now: 202.0) && !fxLayer.hasCanvasBackingForTesting,
           "rainbowWave stops and frees backing after expiry")

    // Static paths allocated once per process (identity check).
    let pathIDsA = [
        ObjectIdentifier(KeyTaoIOSPressFxLayer.snowflakePath),
        ObjectIdentifier(KeyTaoIOSPressFxLayer.petalPath),
        ObjectIdentifier(KeyTaoIOSPressFxLayer.heartPath),
        ObjectIdentifier(KeyTaoIOSPressFxLayer.coinPath),
        ObjectIdentifier(KeyTaoIOSPressFxLayer.lanternPath),
    ]
    let pathIDsB = [
        ObjectIdentifier(KeyTaoIOSPressFxLayer.snowflakePath),
        ObjectIdentifier(KeyTaoIOSPressFxLayer.petalPath),
        ObjectIdentifier(KeyTaoIOSPressFxLayer.heartPath),
        ObjectIdentifier(KeyTaoIOSPressFxLayer.coinPath),
        ObjectIdentifier(KeyTaoIOSPressFxLayer.lanternPath),
    ]
    expect(pathIDsA == pathIDsB && Set(pathIDsA).count == 5, "all 5 static effect paths are unique and created once per process")
    expect(!KeyTaoIOSPressFxLayer.snowflakePath.isEmpty
           && !KeyTaoIOSPressFxLayer.petalPath.isEmpty
           && !KeyTaoIOSPressFxLayer.heartPath.isEmpty
           && !KeyTaoIOSPressFxLayer.coinPath.isEmpty
           && !KeyTaoIOSPressFxLayer.lanternPath.isEmpty,
           "all 5 static effect paths are non-empty")
}

// MARK: - 4. Upper-Edge Clipping (Keyboard Extension View Bounds)

do {
    let container = CALayer()
    container.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
    let kbLayer = CALayer()
    kbLayer.frame = CGRect(x: 0, y: 40, width: 390, height: 260)
    container.addSublayer(kbLayer)

    let fxLayer = KeyTaoIOSPressFxLayer(parent: kbLayer)
    let color = KeyTaoIOSPressFx.Color(red: 1, green: 0.7, blue: 0.2, alpha: 1)
    let fx = KeyTaoIOSPressFx(overlay: "firework", duration: 180, color: color)
    _ = fxLayer.spawn(fx, rect: CGRect(x: 180, y: 5, width: 40, height: 40),
                      origin: CGPoint(x: 200, y: 20), radius: 8, seed: 3, contentsScale: 2, now: 300)
    _ = fxLayer.stepCanvasEffects(now: 300.50)
    expect(fxLayer.overlayHostMasksToBoundsForTesting, "overlay host masks to keyboard bounds")

    // Render container (y=0..40 is above the keyboard's top edge, y=40..300 is the keyboard).
    let pixels = renderBitmap(size: container.bounds.size) { ctx in
        container.render(in: ctx)
    }
    let wPx = Int(ceil(container.bounds.width * 2))
    let aboveTop = nonZeroAlphaPixels(pixels, widthPx: wPx, rect: CGRect(x: 0, y: 0, width: 390, height: 39))
    let insideTop = nonZeroAlphaPixels(pixels, widthPx: wPx, rect: CGRect(x: 120, y: 40, width: 160, height: 100))
    expect(aboveTop == 0, "effect at upper edge is clipped at keyboard top (leaked \(aboveTop) px above y=0)")
    expect(insideTop > 20, "effect at upper edge still draws inside keyboard top (got \(insideTop) px)")
}

// MARK: - 5. iOS 26 Glass Keys Policy & Duration 0 Static Policy

do {
    expect(KeyTaoIOSKeyboardView.runsBodyOnGlassForTesting(.shine), "iOS 26 glass keys draw shine")
    expect(KeyTaoIOSKeyboardView.ignoresBodyOnGlassForTesting(.swing), "iOS 26 glass keys ignore swing")
    expect(KeyTaoIOSKeyboardView.ignoresBodyOnGlassForTesting(.bounce), "iOS 26 glass keys still ignore bounce")
    expect(KeyTaoIOSKeyboardView.ignoresBodyOnGlassForTesting(.jelly), "iOS 26 glass keys still ignore jelly")

    let staticTheme = patchTheme(
        firstSnowTheme,
        effect: "shine",
        overlay: "firework",
        neighbors: "lightWave",
        duration: 0
    )
    let (window, kbView) = makeKeyboardHost(theme: staticTheme)
    _ = window
    let aCenter = kbView.keyCenterForTesting(label: "a")!
    let tok = NSObject()
    kbView.touchDownForTesting(id: ObjectIdentifier(tok), at: aCenter, timestamp: CACurrentMediaTime())
    expect(!kbView.isPressDisplayLinkActiveForTesting, "duration 0 never starts display link")
    expect(kbView.pressFxLayerForTesting?.hasActiveCanvasEffects != true, "duration 0 spawns no canvas effects")
}

if failures > 0 {
    fputs("PressFx RenderTests FAILED: \(failures) of \(checks) checks failed\n", stderr)
    exit(1)
}
print("PressFx RenderTests PASSED: \(checks) checks passed (market themes, all 12 effects rendered, static paths, upper-edge clipping, glass policy, display link stop)")
}
}
