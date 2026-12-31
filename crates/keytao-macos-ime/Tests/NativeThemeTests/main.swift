import Cocoa
import CKeytaoCore
import Foundation

enum KeyTaoRuntime {
    static func openAppAction(_: URL) {}
}

extension NSRect {
    var isUsableTextInputRect: Bool {
        !isNull
            && origin.x.isFinite
            && origin.y.isFinite
            && size.width.isFinite
            && size.height.isFinite
            && size.width >= 0
            && size.height > 0
            && abs(origin.x) < 100_000
            && abs(origin.y) < 100_000
    }

    var textInputLookupRect: NSRect {
        NSRect(
            x: minX,
            y: minY,
            width: max(width, 1),
            height: max(height, 1)
        )
    }
}

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
    if !condition() {
        fputs("FAIL (line \(line)): \(message)\n", stderr)
        failures += 1
    }
}

private func makeSolidPNG(red: UInt8, green: UInt8, blue: UInt8, width: Int = 16, height: Int = 16) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    for y in 0..<height {
        for x in 0..<width {
            let offset = y * rep.bytesPerRow + x * 4
            rep.bitmapData![offset] = red
            rep.bitmapData![offset + 1] = green
            rep.bitmapData![offset + 2] = blue
            rep.bitmapData![offset + 3] = 255
        }
    }
    return rep.representation(using: .png, properties: [:])!
}

private func resolveCoreRendererJSON(userPath: String?, scheme: String) -> String {
    let ptr: UnsafeMutablePointer<CChar>? = scheme.withCString { schemePtr in
        if let userPath {
            return userPath.withCString { userPtr in
                keytao_resolve_renderer_theme_json_with_system_scheme(nil, userPtr, schemePtr)
            }
        }
        return keytao_resolve_renderer_theme_json_with_system_scheme(nil, nil, schemePtr)
    }
    guard let ptr else {
        fputs("FAIL: keytao_resolve_renderer_theme_json_with_system_scheme returned nil\n", stderr)
        exit(1)
    }
    defer { keytao_free_string(ptr) }
    return String(cString: ptr)
}

private func canonicalJSON(_ text: String) -> String {
    let obj = try! JSONSerialization.jsonObject(with: Data(text.utf8), options: [])
    let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    return String(data: data, encoding: .utf8)!
}

private func srgbLuminance(_ c: ThemeColor) -> Double {
    func lin(_ v: Int) -> Double {
        let s = Double(v) / 255.0
        return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * lin(c.red) + 0.7152 * lin(c.green) + 0.0722 * lin(c.blue)
}

private func contrastRatio(_ a: ThemeColor, _ b: ThemeColor) -> Double {
    let l1 = srgbLuminance(a)
    let l2 = srgbLuminance(b)
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
}

private func applyContentsScale(_ scale: CGFloat, to view: NSView) {
    view.layer?.contentsScale = scale
    func applyToSublayers(_ layer: CALayer) {
        layer.contentsScale = scale
        for sub in layer.sublayers ?? [] {
            applyToSublayers(sub)
        }
    }
    if let rootLayer = view.layer {
        applyToSublayers(rootLayer)
    }
    for subview in view.subviews {
        applyContentsScale(scale, to: subview)
    }
}

private func markNeedsDisplayRecursively(_ view: NSView) {
    view.needsDisplay = true
    view.layer?.setNeedsDisplay()
    for subview in view.subviews {
        markNeedsDisplayRecursively(subview)
    }
}

private func captureWindow(_ window: NSWindow, scale: CGFloat = 2.0) -> NSBitmapImageRep {
    guard let rootView = window.contentView else {
        fputs("FAIL: window has no contentView\n", stderr)
        exit(1)
    }
    rootView.layoutSubtreeIfNeeded()
    applyContentsScale(scale, to: rootView)
    markNeedsDisplayRecursively(rootView)
    CATransaction.flush()

    let size = rootView.bounds.size
    let pixelW = max(1, Int(ceil(size.width * scale)))
    let pixelH = max(1, Int(ceil(size.height * scale)))
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelW,
        pixelsHigh: pixelH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = size
    rootView.cacheDisplay(in: rootView.bounds, to: rep)
    if let data = rep.bitmapData {
        memset(data, 0, rep.bytesPerRow * rep.pixelsHigh)
    }
    NSGraphicsContext.saveGraphicsState()
    if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
        NSGraphicsContext.current = ctx
        ctx.cgContext.saveGState()
        rootView.layer?.render(in: ctx.cgContext)
        // NSGlassEffectView composites its contentView in WindowServer rather than
        // CALayer.render(in:); render any glass contentView in its exact window coords.
        func renderGlassContent(in view: NSView) {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *), let glass = view as? NSGlassEffectView, let content = glass.contentView {
                let origin = content.convert(NSPoint.zero, to: rootView)
                ctx.cgContext.saveGState()
                ctx.cgContext.translateBy(x: origin.x, y: origin.y)
                content.layer?.render(in: ctx.cgContext)
                ctx.cgContext.restoreGState()
                return
            }
            #endif
            for sub in view.subviews {
                renderGlassContent(in: sub)
            }
        }
        renderGlassContent(in: rootView)
        ctx.cgContext.restoreGState()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

private func samplePixel(_ rep: NSBitmapImageRep, x: Int, y: Int) -> (Int, Int, Int, Int) {
    let offset = y * rep.bytesPerRow + x * 4
    let data = rep.bitmapData!
    return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]))
}

_ = NSApplication.shared

let themePath = ProcessInfo.processInfo.environment["KEYTAO_IME_THEME_PATH"]!
let workspaceDir = ProcessInfo.processInfo.environment["KEYTAO_WORKSPACE_DIR"]!
let themeDir = URL(fileURLWithPath: themePath).deletingLastPathComponent()
let bgDir = themeDir.appendingPathComponent("theme-backgrounds", isDirectory: true)
try! FileManager.default.createDirectory(at: bgDir, withIntermediateDirectories: true)

// ── 1. Bundled pictures (12 new + 3 retired + custom-64hex; missing = plain bg) ──

let newBuiltinIDs = [
    "ridge-day", "ridge-day-panel", "ridge-night", "ridge-night-panel",
    "sky-day", "sky-day-panel", "sky-night", "sky-night-panel",
    "leaves-day", "leaves-day-panel", "leaves-night", "leaves-night-panel",
]
let retiredBuiltinIDs = ["ink-mist", "tidal-blue", "dune-light"]
let validCustomID = "custom-" + String(repeating: "a", count: 64)
let invalidIDs = [
    "../ridge-day", "unknown-id", "custom-1234",
    "custom-" + String(repeating: "A", count: 64),
]

let greenPNG = makeSolidPNG(red: 10, green: 230, blue: 30)
for id in newBuiltinIDs + retiredBuiltinIDs + [validCustomID] {
    try! greenPNG.write(to: bgDir.appendingPathComponent("\(id).png"))
}

let redFill = ThemeColor(red: 210, green: 30, blue: 40, alpha: 255)
for id in newBuiltinIDs + retiredBuiltinIDs + [validCustomID] {
    let host = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
    host.wantsLayer = true
    let content = NSView(frame: host.bounds)
    let backdrop = PanelBackdrop()
    backdrop.attach(to: host, content: content)
    backdrop.apply(id, fill: redFill, material: .flat, radius: 6, scheme: .light)
    expect(
        host.layer?.backgroundColor == nil,
        "allowed background id '\(id)' must load its PNG instead of plain background"
    )
}

for id in invalidIDs {
    let host = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
    host.wantsLayer = true
    let content = NSView(frame: host.bounds)
    let backdrop = PanelBackdrop()
    backdrop.attach(to: host, content: content)
    backdrop.apply(id, fill: redFill, material: .flat, radius: 6, scheme: .light)
    expect(
        host.layer?.backgroundColor != nil,
        "invalid background id '\(id)' must fall back to plain background"
    )
}

// Missing file for a valid built-in id falls back to the theme's plain background.
try! FileManager.default.removeItem(at: bgDir.appendingPathComponent("sky-night-panel.png"))
do {
    let host = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
    host.wantsLayer = true
    let content = NSView(frame: host.bounds)
    let backdrop = PanelBackdrop()
    backdrop.attach(to: host, content: content)
    backdrop.apply("sky-night-panel", fill: redFill, material: .flat, radius: 6, scheme: .dark)
    expect(
        host.layer?.backgroundColor != nil,
        "missing PNG file for 'sky-night-panel' must fall back to plain background"
    )
}

// ── 2. First look: macOS fallback JSON matches real core keytao.macos light & dark ──

let imeThemeSource = try! String(
    contentsOfFile: "\(workspaceDir)/crates/keytao-macos-ime/Sources/KeyTaoIME/ImeTheme.swift",
    encoding: .utf8
)
let coreLightJSON = resolveCoreRendererJSON(userPath: nil, scheme: "light")
let coreDarkJSON = resolveCoreRendererJSON(userPath: nil, scheme: "dark")

func extractSwiftRawString(named name: String, from source: String) -> String? {
    let marker = "let \(name) = #\""
    guard let startRange = source.range(of: marker) else { return nil }
    let tail = source[startRange.upperBound...]
    guard let endRange = tail.range(of: "\"#") else { return nil }
    return String(tail[..<endRange.lowerBound])
}

if let lightFallback = extractSwiftRawString(named: "fallbackLightJSON", from: imeThemeSource) {
    expect(
        canonicalJSON(lightFallback) == canonicalJSON(coreLightJSON),
        "ImeTheme.fallbackLightJSON must match real core keytao.macos light JSON"
    )
} else {
    expect(false, "ImeTheme.swift must define fallbackLightJSON for keytao.macos light")
}

if let darkFallback = extractSwiftRawString(named: "fallbackDarkJSON", from: imeThemeSource) {
    expect(
        canonicalJSON(darkFallback) == canonicalJSON(coreDarkJSON),
        "ImeTheme.fallbackDarkJSON must match real core keytao.macos dark JSON"
    )
} else {
    expect(false, "ImeTheme.swift must define fallbackDarkJSON for keytao.macos dark")
}

// Missing or unreadable theme.yaml resolves to keytao.macos light & dark.
let missingPath = themeDir.appendingPathComponent("does-not-exist.yaml").path
let corruptPath = themeDir.appendingPathComponent("corrupt.yaml").path
try! ":::invalid yaml[[[".write(toFile: corruptPath, atomically: true, encoding: .utf8)
for (scheme, expectedJSON) in [("light", coreLightJSON), ("dark", coreDarkJSON)] {
    expect(
        canonicalJSON(resolveCoreRendererJSON(userPath: missingPath, scheme: scheme)) == canonicalJSON(expectedJSON),
        "missing theme.yaml in \(scheme) must resolve to keytao.macos"
    )
    expect(
        canonicalJSON(resolveCoreRendererJSON(userPath: corruptPath, scheme: scheme)) == canonicalJSON(expectedJSON),
        "corrupt theme.yaml in \(scheme) must resolve to keytao.macos"
    )
}

// ── 3. Mode sign (中/英): picture/gradient/material only when modeHint follows panel ──

func resolveTheme(id: String, scheme: String) -> ImeTheme {
    let ok = themePath.withCString { pathPtr in
        id.withCString { idPtr in
            keytao_apply_theme(pathPtr, idPtr)
        }
    }
    expect(ok, "keytao_apply_theme(\(id)) must succeed")
    let json = resolveCoreRendererJSON(userPath: themePath, scheme: scheme)
    return try! JSONDecoder().decode(ImeTheme.self, from: Data(json.utf8))
}

// Ensure bright green PNGs exist for ridge-day-panel and sky-day-panel.
try! greenPNG.write(to: bgDir.appendingPathComponent("ridge-day-panel.png"))
try! greenPNG.write(to: bgDir.appendingPathComponent("sky-day-panel.png"))

do {
    // keytao.ridge light: panel bg #F6F0E2, modeHint bg #A92C1D (does NOT follow panel).
    var ridge = resolveTheme(id: "keytao.ridge", scheme: "light")
    ridge.modeHint.shadow = false
    let panel = ModeIndicatorPanel()
    panel.show(
        modeHint: KeyTaoModeHintModel(asciiMode: false, text: ""),
        theme: ridge,
        windowLevel: .popUpMenu,
        near: NSRect(x: 200, y: 400, width: 2, height: 20)
    )
    let rep = captureWindow(panel, scale: 1.0)
    panel.orderOut(nil)
    let (r, g, b, a) = samplePixel(rep, x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)
    expect(
        a > 240 && r > 140 && g < 80,
        "ridge mode hint does not follow panel and must stay solid cinnabar, got RGBA (\(r),\(g),\(b),\(a))"
    )
    expect(
        contrastRatio(ridge.modeHint.foreground, ridge.modeHint.background) >= 4.5,
        "ridge light modeHint contrast must be >= 4.5"
    )
}

do {
    // keytao.sky light: panel bg #CFE6FA, modeHint bg #CFE6FA (FOLLOWS panel).
    var sky = resolveTheme(id: "keytao.sky", scheme: "light")
    sky.modeHint.shadow = false
    let panel = ModeIndicatorPanel()
    panel.show(
        modeHint: KeyTaoModeHintModel(asciiMode: false, text: ""),
        theme: sky,
        windowLevel: .popUpMenu,
        near: NSRect(x: 200, y: 400, width: 2, height: 20)
    )
    let rep = captureWindow(panel, scale: 1.0)
    panel.orderOut(nil)
    let (r, g, b, a) = samplePixel(rep, x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)
    expect(
        a > 240 && g > 200 && r < 40,
        "sky mode hint follows panel and must show sky-day-panel PNG, got RGBA (\(r),\(g),\(b),\(a))"
    )
    expect(
        contrastRatio(sky.modeHint.foreground, sky.modeHint.background) >= 4.5,
        "sky light modeHint contrast must be >= 4.5"
    )
}

// ── 4. Optional full-suite PNG rendering of all 13 themes when KEYTAO_NATIVE_THEME_SHOTS is set ──

if let shotsDir = ProcessInfo.processInfo.environment["KEYTAO_NATIVE_THEME_SHOTS"], !shotsDir.isEmpty {
    let outURL = URL(fileURLWithPath: shotsDir, isDirectory: true)
    try! FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

    // Copy all real bundled background JPEGs into temp theme-backgrounds dir.
    let bundledBGDir = URL(fileURLWithPath: "\(workspaceDir)/crates/keytao-theme/backgrounds", isDirectory: true)
    for id in newBuiltinIDs {
        let src = bundledBGDir.appendingPathComponent("\(id).jpg")
        let dst = bgDir.appendingPathComponent("\(id).jpg")
        try? FileManager.default.removeItem(at: bgDir.appendingPathComponent("\(id).png"))
        try? FileManager.default.removeItem(at: dst)
        try! FileManager.default.copyItem(at: src, to: dst)
    }

    // Install sample Material You palette so keytao.material-you resolves.
    let themesSubdir = themeDir.appendingPathComponent("themes", isDirectory: true)
    try! FileManager.default.createDirectory(at: themesSubdir, withIntermediateDirectories: true)
    let sdkPalette = #"""
    {
      "accent1_0": "#FFFFFF", "accent1_100": "#D9E2FF", "accent1_200": "#B0C6FF",
      "accent1_300": "#94AAE4", "accent1_600": "#475D92", "accent1_700": "#2F4578",
      "accent1_800": "#152E60", "accent2_100": "#DCE2F9", "accent2_700": "#404659",
      "neutral1_10": "#FEFBFF", "neutral1_50": "#F1F0F7", "neutral1_100": "#E2E2E9",
      "neutral1_700": "#45464C", "neutral1_800": "#2F3036", "neutral1_900": "#1A1B20",
      "neutral2_200": "#C5C6D0", "neutral2_700": "#44464F"
    }
    """#
    try! sdkPalette.write(
        to: themesSubdir.appendingPathComponent(".system-palette.json"),
        atomically: true,
        encoding: .utf8
    )

    let allThemeIDs = [
        "keytao.blank",
        "keytao.peach",
        "keytao.phosphor",
        "keytao.flow",
        "keytao.keycap",
        "keytao.ridge",
        "keytao.sky",
        "keytao.leaves",
        "keytao.material-you",
        "keytao.liquid-glass",
        "keytao.macos",
        "keytao.windows",
        "keytao.gnome",
    ]

    let candPanel = CandidatePanel()
    let modePanel = ModeIndicatorPanel()
    let anchor = NSRect(x: 300, y: 500, width: 2, height: 22)

    for themeID in allThemeIDs {
        let slug = themeID.replacingOccurrences(of: "keytao.", with: "")
        for scheme in ["light", "dark"] {
            var theme = resolveTheme(id: themeID, scheme: scheme)
            theme.ui.embeddedComposition = false
            // Verify mode hint contrast >= 4.5 for every theme and appearance.
            expect(
                contrastRatio(theme.modeHint.foreground, theme.modeHint.background) >= 4.5,
                "\(themeID) \(scheme) modeHint contrast < 4.5"
            )

            // Render ModeIndicatorPanel (中/ZH)
            modePanel.show(
                modeHint: KeyTaoModeHintModel(asciiMode: false, text: theme.modeHint.chineseText),
                theme: theme,
                windowLevel: .popUpMenu,
                near: anchor
            )
            let modeRep = captureWindow(modePanel, scale: 2.0)
            modePanel.orderOut(nil)
            try! modeRep.representation(using: .png, properties: [:])!
                .write(to: outURL.appendingPathComponent("\(slug)-\(scheme)-mode.png"))

            // Render CandidatePanel in horizontal and vertical with selected SECOND candidate,
            // preedit, comments, and both page arrows.
            let suffix = theme.candidate.labelSuffix
            for (orientName, orientation) in [("horizontal", CandidatePanelOrientation.horizontal), ("vertical", CandidatePanelOrientation.vertical)] {
                var t = theme
                t.panel.orientation = orientation
                let model = KeyTaoPanelModel(
                    preedit: "jin tian",
                    orientation: orientation,
                    candidates: [
                        KeyTaoPanelCandidate(index: 0, label: "1\(suffix)", text: "今天", comment: "jīn tiān", selected: false),
                        KeyTaoPanelCandidate(index: 1, label: "2\(suffix)", text: "进", comment: "jìn", selected: true),
                        KeyTaoPanelCandidate(index: 2, label: "3\(suffix)", text: "近", comment: "jìn", selected: false),
                        KeyTaoPanelCandidate(index: 3, label: "4\(suffix)", text: "仅", comment: "jǐn", selected: false),
                    ],
                    navigation: KeyTaoPanelNavigation(canGoPrevious: true, canGoNext: true)
                )
                candPanel.update(model: model, theme: t, windowLevel: .popUpMenu, near: anchor)
                let rep = captureWindow(candPanel, scale: 2.0)
                candPanel.orderOut(nil)
                try! rep.representation(using: .png, properties: [:])!
                    .write(to: outURL.appendingPathComponent("\(slug)-\(scheme)-\(orientName).png"))
            }
        }
    }
    print("Rendered all 13 themes to \(shotsDir)")
}

// Proof 6.3 (M6): ImeThemeManager detects same-mtime same-size atomic rename and in-place edit.
do {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("keytao-native-theme-stamp-\(getpid())")
    try? FileManager.default.removeItem(at: tmpDir)
    try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let prevThemeEnv = ProcessInfo.processInfo.environment["KEYTAO_IME_THEME_PATH"]
    let prevSchemeEnv = ProcessInfo.processInfo.environment["KEYTAO_IME_SYSTEM_COLOR_SCHEME"]
    defer {
        if let prevThemeEnv { setenv("KEYTAO_IME_THEME_PATH", prevThemeEnv, 1) } else { unsetenv("KEYTAO_IME_THEME_PATH") }
        if let prevSchemeEnv { setenv("KEYTAO_IME_SYSTEM_COLOR_SCHEME", prevSchemeEnv, 1) } else { unsetenv("KEYTAO_IME_SYSTEM_COLOR_SCHEME") }
    }

    let themeFile = tmpDir.appendingPathComponent("theme.yaml")
    let tmpFile = tmpDir.appendingPathComponent("theme.yaml.tmp")
    let yaml1 = "version: 2\nui:\n  colorScheme: light\n  accentColor: '#1E6BFC'\n"
    let yaml2 = "version: 2\nui:\n  colorScheme: light\n  accentColor: '#FF3B30'\n"
    let yaml3 = "version: 2\nui:\n  colorScheme: light\n  accentColor: '#34C759'\n"
    precondition(yaml1.utf8.count == yaml2.utf8.count && yaml2.utf8.count == yaml3.utf8.count)

    try! yaml1.write(to: themeFile, atomically: false, encoding: .utf8)
    var st1 = stat()
    precondition(stat(themeFile.path, &st1) == 0)

    setenv("KEYTAO_IME_THEME_PATH", themeFile.path, 1)
    setenv("KEYTAO_IME_SYSTEM_COLOR_SCHEME", "light", 1)
    let manager = ImeThemeManager()
    let t1 = manager.theme()
    if t1.ui.accentColor != ThemeColor(red: 0x1E, green: 0x6B, blue: 0xFC, alpha: 255) {
        fputs("FAIL: Proof 6.3 precondition failed: \(String(describing: t1.ui.accentColor))\n", stderr)
        failures += 1
    }

    // 1. Atomic replacement (new inode) with identical size and mtime.
    try! yaml2.write(to: tmpFile, atomically: false, encoding: .utf8)
    var times = [st1.st_atimespec, st1.st_mtimespec]
    _ = tmpFile.path.withCString { p in utimensat(AT_FDCWD, p, &times, 0) }
    _ = rename(tmpFile.path, themeFile.path)
    let t2 = manager.theme()
    if t2.ui.accentColor != ThemeColor(red: 0xFF, green: 0x3B, blue: 0x30, alpha: 255) {
        fputs("FAIL: Proof 6.3 atomic same-mtime same-size replace missed: \(String(describing: t2.ui.accentColor))\n", stderr)
        failures += 1
    }

    // 2. In-place overwrite (same inode) with identical size and mtime.
    var st2 = stat()
    precondition(stat(themeFile.path, &st2) == 0)
    try! yaml3.write(to: themeFile, atomically: false, encoding: .utf8)
    var times2 = [st2.st_atimespec, st2.st_mtimespec]
    _ = themeFile.path.withCString { p in utimensat(AT_FDCWD, p, &times2, 0) }
    let t3 = manager.theme()
    if t3.ui.accentColor != ThemeColor(red: 0x34, green: 0xC7, blue: 0x59, alpha: 255) {
        fputs("FAIL: Proof 6.3 in-place same-mtime same-size edit missed: \(String(describing: t3.ui.accentColor))\n", stderr)
        failures += 1
    }
}

// Visual identity, click-through transparency, delayed shrink, and soft-hide checks for CandidatePanel.
do {
    let theme = ImeTheme.defaultTheme(for: .light)
    let anchor = NSRect(x: 240, y: 420, width: 2, height: 18)
    let wideModel = KeyTaoPanelModel(
        preedit: "zhongguo",
        orientation: .horizontal,
        candidates: [
            KeyTaoPanelCandidate(index: 0, label: "1", text: "中国输入法性能测试", comment: "zhōng guó", selected: true),
            KeyTaoPanelCandidate(index: 1, label: "2", text: "候选面板延迟缩窗", comment: "hòu xuǎn", selected: false),
            KeyTaoPanelCandidate(index: 2, label: "3", text: "透明阴影点击穿透", comment: "tòu míng", selected: false),
        ],
        navigation: KeyTaoPanelNavigation(canGoPrevious: true, canGoNext: true)
    )
    let shortModel = KeyTaoPanelModel(
        preedit: "a",
        orientation: .horizontal,
        candidates: [
            KeyTaoPanelCandidate(index: 0, label: "1", text: "甲", comment: nil, selected: true),
        ],
        navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
    )

    let panel = CandidatePanel()
    panel.update(model: wideModel, theme: theme, windowLevel: .popUpMenu, near: anchor)
    let wideWidth = panel.frame.width

    // Shrink to a short word: backing window must not shrink immediately.
    panel.update(model: shortModel, theme: theme, windowLevel: .popUpMenu, near: anchor)
    let keptWidth = panel.frame.width
    if keptWidth < wideWidth {
        fputs("FAIL: CandidatePanel shrank immediately (\(keptWidth) < \(wideWidth))\n", stderr)
        failures += 1
    }
    let unshrunkFrame = panel.frame
    let unshrunkRep = captureWindow(panel, scale: 1.0)

    // Verify extra right-hand transparent margin is alpha == 0 and hitTest == nil (click-through).
    let probeX = Int(keptWidth - 6)
    let probeY = Int(panel.frame.height / 2)
    if let bitmap = unshrunkRep.colorAt(x: probeX, y: probeY) {
        if bitmap.alphaComponent > 0.01 {
            fputs("FAIL: extra unshrunk margin is not transparent (alpha=\(bitmap.alphaComponent))\n", stderr)
            failures += 1
        }
    }
    if panel.contentView?.hitTest(NSPoint(x: keptWidth - 6, y: panel.frame.height / 2)) != nil {
        fputs("FAIL: extra unshrunk margin intercepted hitTest instead of passing clicks through\n", stderr)
        failures += 1
    }

    // Pump main run loop past the 450ms shrink pause -> window must shrink back to exact logical frame.
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    let shrunkFrame = panel.frame
    let shrunkWidth = shrunkFrame.width
    if shrunkWidth >= wideWidth {
        fputs("FAIL: CandidatePanel did not shrink after idle pause (\(shrunkWidth) vs \(wideWidth))\n", stderr)
        failures += 1
    }
    let shrunkRep = captureWindow(panel, scale: 1.0)

    // Pixel-for-pixel check on the exact logical screen region (shadow + rounded corners + content).
    let dxPx = Int((shrunkFrame.minX - unshrunkFrame.minX).rounded())
    let dyTopPx = Int((unshrunkFrame.maxY - shrunkFrame.maxY).rounded())
    let cmpW = shrunkRep.pixelsWide
    let cmpH = shrunkRep.pixelsHigh
    var diffPixels = 0
    var maxChannelDiff: CGFloat = 0
    for y in 0..<cmpH {
        for x in 0..<cmpW {
            let ux = x + dxPx
            let uy = y + dyTopPx
            guard ux >= 0, ux < unshrunkRep.pixelsWide, uy >= 0, uy < unshrunkRep.pixelsHigh else {
                diffPixels += 1
                continue
            }
            if let a = shrunkRep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
               let b = unshrunkRep.colorAt(x: ux, y: uy)?.usingColorSpace(.sRGB) {
                let d = max(
                    abs(a.redComponent - b.redComponent),
                    abs(a.greenComponent - b.greenComponent),
                    abs(a.blueComponent - b.blueComponent),
                    abs(a.alphaComponent - b.alphaComponent)
                )
                if d > 0.01 {
                    diffPixels += 1
                    maxChannelDiff = max(maxChannelDiff, d)
                }
            }
        }
    }
    if diffPixels > 0 {
        fputs("FAIL: unshrunk CandidatePanel visual output differed by \(diffPixels) pixels (maxDiff=\(maxChannelDiff)) from shrunk panel\n", stderr)
        failures += 1
    }

    // hideBetweenWords keeps window ordered-in briefly with alpha=0 and ignoresMouseEvents=true,
    // restores immediately on next update, and closes completely after the pause.
    panel.hideBetweenWords()
    if panel.isShowingCandidates || !panel.ignoresMouseEvents || panel.alphaValue != 0 || !panel.isVisible {
        fputs("FAIL: hideBetweenWords state mismatch\n", stderr)
        failures += 1
    }
    panel.update(model: shortModel, theme: theme, windowLevel: .popUpMenu, near: anchor)
    if !panel.isShowingCandidates || panel.ignoresMouseEvents || panel.alphaValue != 1 {
        fputs("FAIL: CandidatePanel did not restore cleanly after hideBetweenWords\n", stderr)
        failures += 1
    }
    panel.hideBetweenWords()
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    if panel.isVisible || panel.isShowingCandidates {
        fputs("FAIL: CandidatePanel did not orderOut after hideBetweenWords pause\n", stderr)
        failures += 1
    }
}

// MARK: - Input Habits Panel (unfocused/focused, light/dark, horizontal/vertical) & Key Rule

do {
    let habitCandidates = [
        KeyTaoPanelCandidate(index: 0, label: "1.", text: "下午", comment: nil, selected: true),
        KeyTaoPanelCandidate(index: 1, label: "2.", text: "开会", comment: nil, selected: false),
        KeyTaoPanelCandidate(index: 2, label: "3.", text: "见", comment: nil, selected: false),
    ]
    let anchor = NSRect(x: 320, y: 420, width: 2, height: 20)
    let shotsDir = ProcessInfo.processInfo.environment["KEYTAO_HABIT_PANEL_SHOTS"]
    if let shotsDir, !shotsDir.isEmpty {
        try? FileManager.default.createDirectory(atPath: shotsDir, withIntermediateDirectories: true)
    }

    // Verify Swift habit sparkle colour matches the Rust single source of truth (#8B93A1).
    let rustRgba = keytao_theme_habit_sparkle_rgba()
    let swiftColor = VoiceBarLayoutEngine.habitSparkleColor
    let swiftRgba = (UInt32(swiftColor.red) << 24)
        | (UInt32(swiftColor.green) << 16)
        | (UInt32(swiftColor.blue) << 8)
        | UInt32(swiftColor.alpha)
    expect(swiftRgba == rustRgba && rustRgba == 0x8B93_A1FF, "macOS habit sparkle grey must equal Rust HABIT_SPARKLE_COLOR (#8B93A1)")

    for (sysPrefix, themeId) in [("macos", "keytao.macos"), ("linux-gnome", "keytao.gnome")] {
        for schemeName in ["light", "dark"] {
            let baseTheme = resolveTheme(id: themeId, scheme: schemeName)

            for orientation in [CandidatePanelOrientation.horizontal, CandidatePanelOrientation.vertical] {
                var theme = baseTheme
                theme.panel.orientation = orientation
                let orientName = orientation == .horizontal ? "horizontal" : "vertical"

                func makeModel(source: String, loading: Bool) -> KeyTaoPanelModel {
                    var model = KeyTaoPanelModel(
                        preedit: nil,
                        orientation: orientation,
                        candidates: habitCandidates,
                        navigation: .empty
                    )
                    model.isPrediction = true
                    model.predictionSource = source
                    model.isPredictionLoading = loading
                    model.cloudFocused = true
                    return model
                }

                func render(_ model: KeyTaoPanelModel) -> NSBitmapImageRep {
                    let panel = CandidatePanel()
                    panel.update(model: model, theme: theme, windowLevel: .popUpMenu, near: anchor)
                    let rep = captureWindow(panel, scale: 2.0)
                    panel.orderOut(nil)
                    return rep
                }

                let habitStill = render(makeModel(source: "habit", loading: false))
                let habitLoading = render(makeModel(source: "habit", loading: true))
                let aiStill = render(makeModel(source: "ai", loading: false))
                let mixedStill = render(makeModel(source: "mixed", loading: false))

                expect(habitStill.pixelsWide > 0 && habitStill.pixelsHigh > 0, "habit-still render \(sysPrefix)-\(schemeName)-\(orientName)")
                expect(
                    habitStill.pixelsWide == aiStill.pixelsWide && habitStill.pixelsHigh == aiStill.pixelsHigh,
                    "habit and ai card must have identical geometry (\(sysPrefix)-\(schemeName)-\(orientName))"
                )
                expect(
                    habitStill.pixelsWide == habitLoading.pixelsWide && habitStill.pixelsHigh == habitLoading.pixelsHigh,
                    "habit-loading card must keep identical geometry (\(sysPrefix)-\(schemeName)-\(orientName))"
                )
                expect(
                    aiStill.pixelsWide == mixedStill.pixelsWide && aiStill.pixelsHigh == mixedStill.pixelsHigh,
                    "mixed card must have identical geometry (\(sysPrefix)-\(schemeName)-\(orientName))"
                )
                expect(
                    habitStill.representation(using: .png, properties: [:]) != aiStill.representation(using: .png, properties: [:]),
                    "habit-still (#8B93A1) and ai-still (accent) sparkle colours must differ (\(sysPrefix)-\(schemeName)-\(orientName))"
                )

                if let shotsDir, !shotsDir.isEmpty {
                    let outputs: [(String, NSBitmapImageRep)] = [
                        ("habit-still", habitStill),
                        ("habit-loading", habitLoading),
                        ("ai-still", aiStill),
                        ("mixed-still", mixedStill),
                    ]
                    for (tag, rep) in outputs {
                        let path = (shotsDir as NSString).appendingPathComponent("\(sysPrefix)-\(tag)-\(orientName)-\(schemeName).png")
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                }
            }
        }
    }

    // Verify FFI state JSON decoding of prediction_source / prediction_loading / cloud_focused, plus null-safety.
    let decodedHabit = try! JSONDecoder().decode(
        KeyTaoImeState.self,
        from: Data("""
            {"prediction":true,"prediction_source":"habit","prediction_loading":true,"cloud_focused":true,"selectKeys":"123"}
            """.utf8)
    )
    expect(decodedHabit.prediction && decodedHabit.predictionSource == "habit" && decodedHabit.predictionLoading && decodedHabit.cloudFocused, "decoded habit+loading state")
    let decodedMixed = try! JSONDecoder().decode(
        KeyTaoImeState.self,
        from: Data("""
            {"prediction":true,"prediction_source":"mixed","cloud_focused":true,"selectKeys":"123"}
            """.utf8)
    )
    expect(decodedMixed.prediction && decodedMixed.predictionSource == "mixed" && decodedMixed.cloudFocused, "decoded mixed state")
    expect(!keytao_key_policy_should_bypass(nil, 0xff09, 0), "null session should_bypass returns false safely")
}

if failures > 0 {
    fputs("NativeThemeTests FAILED with \(failures) failure(s)\n", stderr)
    exit(1)
}
print("NativeThemeTests passed")
