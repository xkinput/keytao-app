import Cocoa
import CKeytaoCore

enum CandidatePanelOrientation: String, Codable {
    case horizontal
    case vertical
}

enum CandidatePanelMaterial: String, Codable {
    case flat
    case frosted
    case liquid
}

enum CandidateCommentPosition: String, Codable {
    case inline
    case below
}

enum ThemeColorScheme: String, Codable {
    case auto
    case light
    case dark
}

enum EffectiveThemeColorScheme: String, Codable {
    case light
    case dark
}

struct ThemeColor: Codable, Equatable {
    static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    var red: Int
    var green: Int
    var blue: Int
    var alpha: Int

    var nsColor: NSColor {
        NSColor(
            srgbRed: CGFloat(red.clampedColor) / 255,
            green: CGFloat(green.clampedColor) / 255,
            blue: CGFloat(blue.clampedColor) / 255,
            alpha: CGFloat(alpha.clampedColor) / 255
        )
    }

    var cgColor: CGColor {
        CGColor(
            colorSpace: Self.srgbColorSpace,
            components: [
                CGFloat(red.clampedColor) / 255,
                CGFloat(green.clampedColor) / 255,
                CGFloat(blue.clampedColor) / 255,
                CGFloat(alpha.clampedColor) / 255,
            ]
        ) ?? nsColor.cgColor
    }
}

/// A gradient beside a solid color, with the angles of CSS: 180 runs down, 90 to the right.
struct ThemeGradient: Equatable {
    var stops: [ThemeColor]
    var angle: CGFloat

    init?(_ stops: [ThemeColor]?, _ angle: CGFloat?) {
        guard let stops, stops.count > 1 else { return nil }
        self.stops = stops
        self.angle = angle ?? 180
    }

    /// Fills a rounded rectangle. The y axis of `context` points up.
    func fill(_ rect: CGRect, radius: CGFloat, in context: CGContext) {
        guard !rect.isEmpty, let gradient = CGGradient(
            colorsSpace: ThemeColor.srgbColorSpace, colors: stops.map(\.cgColor) as CFArray, locations: nil
        ) else { return }
        let turn = angle * .pi / 180
        let reach = (abs(rect.width * sin(turn)) + abs(rect.height * cos(turn))) / 2
        let way = CGPoint(x: sin(turn) * reach, y: cos(turn) * reach)
        let corner = max(0, min(radius, rect.width / 2, rect.height / 2))
        context.saveGState()
        context.addPath(CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil))
        context.clip()
        context.drawLinearGradient(gradient, start: CGPoint(x: rect.midX - way.x, y: rect.midY - way.y),
                                   end: CGPoint(x: rect.midX + way.x, y: rect.midY + way.y),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }
}

struct ImeTheme: Codable {
    struct ShadowLayer: Codable {
        var color: ThemeColor
        var offsetY: CGFloat
        var blurRadius: CGFloat
    }

    struct ShadowStyle: Codable {
        var color: ThemeColor
        var offsetY: CGFloat
        var blurRadius: CGFloat
        var margin: CGFloat
        /// The smaller second layer close to the panel.
        var contact: ShadowLayer?
    }

    struct Ui: Codable {
        var colorScheme: ThemeColorScheme
        var effectiveColorScheme: EffectiveThemeColorScheme
        var accentColor: ThemeColor?
        var embeddedComposition: Bool
        var hideCandidatePanel: Bool
        var candidatePanelMaxWidth: CGFloat?

        var effectiveEmbeddedComposition: Bool {
            embeddedComposition || hideCandidatePanel
        }
    }

    struct Font: Codable {
        var family: String?
        var effectiveFamily: String?
        var effectiveFile: String?
        var effectiveIndex: Int?
        var size: CGFloat
        var labelSize: CGFloat
        var commentSize: CGFloat
        var preeditSize: CGFloat
        var weight: ThemeFontWeight
    }

    struct Panel: Codable {
        var orientation: CandidatePanelOrientation
        var background: ThemeColor
        var backgroundGradient: [ThemeColor]?
        var backgroundGradientAngle: CGFloat?
        var highlightColor: ThemeColor?
        var backgroundImage: String?
        var material: CandidatePanelMaterial?
        var borderColor: ThemeColor
        var borderWidth: CGFloat
        var cornerRadius: CGFloat
        var paddingX: CGFloat
        var paddingY: CGFloat
        var paddingTop: CGFloat
        var paddingRight: CGFloat
        var paddingBottom: CGFloat
        var paddingLeft: CGFloat
        var gap: CGFloat
        var preeditGap: CGFloat
        var preeditPaddingX: CGFloat?
        var preeditMinHeight: CGFloat?
        var minWidth: CGFloat
        var maxWidth: CGFloat
        var maxHeight: CGFloat
        var screenMargin: CGFloat
        var shadow: Bool
        var shadowStyle: ShadowStyle?
    }

    struct CandidateOption: Codable {
        var background: ThemeColor
        var hoverBackground: ThemeColor
        var pressedBackground: ThemeColor
        var pressedForeground: ThemeColor
        var preeditCaretColor: ThemeColor
        var selectedBackground: ThemeColor
        var selectedBackgroundGradient: [ThemeColor]?
        var selectedBackgroundGradientAngle: CGFloat?
        var foreground: ThemeColor
        var selectedForeground: ThemeColor
        var labelColor: ThemeColor
        var selectedLabelColor: ThemeColor
        var commentColor: ThemeColor
        var selectedCommentColor: ThemeColor
        var commentPosition: CandidateCommentPosition?
        var borderColor: ThemeColor
        var selectedBorderColor: ThemeColor
        var selectedIndicatorColor: ThemeColor?
        var borderWidth: CGFloat
        var cornerRadius: CGFloat
        var paddingX: CGFloat
        var paddingY: CGFloat
        var inlineGap: CGFloat
        var minHeight: CGFloat
        var maxWidth: CGFloat
        var separatorVisible: Bool
        var separatorColor: ThemeColor
        var labelSuffix: String
        var verticalFullWidth: Bool?
    }

    struct Navigation: Codable {
        var foreground: ThemeColor
        var disabledForeground: ThemeColor
        var hoverBackground: ThemeColor
        var buttonSize: CGFloat
        var cornerRadius: CGFloat
        var hideHorizontal: Bool?
        var hideHorizontalEmbedded: Bool?
        var hideVertical: Bool?
        var hideVerticalEmbedded: Bool?

        func isHidden(horizontal: Bool, embedded: Bool) -> Bool {
            if horizontal {
                return embedded ? (hideHorizontalEmbedded ?? false) : (hideHorizontal ?? false)
            }
            return embedded ? (hideVerticalEmbedded ?? false) : (hideVertical ?? false)
        }
    }

    struct ModeHint: Codable {
        var background: ThemeColor
        var backgroundGradient: [ThemeColor]?
        var backgroundGradientAngle: CGFloat?
        var highlightColor: ThemeColor?
        var foreground: ThemeColor
        var textOutlineColor: ThemeColor?
        var borderColor: ThemeColor
        var borderWidth: CGFloat
        var fontSize: CGFloat
        var width: CGFloat
        var height: CGFloat
        var cornerRadius: CGFloat
        var duration: TimeInterval
        var shadow: Bool
        var shadowStyle: ShadowStyle?
        var chineseText: String
        var englishText: String
    }

    var version: Int
    var ui: Ui
    var font: Font
    var panel: Panel
    var candidate: CandidateOption
    var navigation: Navigation
    var modeHint: ModeHint

    static let `default`: ImeTheme = {
        let json: String? = "light".withCString { schemePtr in
            guard let ptr = keytao_resolve_renderer_theme_json_with_system_scheme(nil, nil, schemePtr) else {
                return nil
            }
            defer { keytao_free_string(ptr) }
            return String(cString: ptr)
        }
        if let json, let theme = try? JSONDecoder().decode(ImeTheme.self, from: Data(json.utf8)) {
            return theme
        }
        return try! JSONDecoder().decode(ImeTheme.self, from: Data(fallbackJSON.utf8))
    }()

    private static let fallbackJSON = #"{"candidate":{"background":{"alpha":0,"blue":0,"green":0,"red":0},"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"borderWidth":0.0,"commentColor":{"alpha":255,"blue":118,"green":92,"red":81},"commentPosition":"inline","cornerRadius":8.0,"foreground":{"alpha":255,"blue":46,"green":29,"red":22},"hoverBackground":{"alpha":18,"blue":217,"green":115,"red":59},"inlineGap":6.0,"labelColor":{"alpha":255,"blue":118,"green":92,"red":81},"labelSuffix":"","maxWidth":190.0,"minHeight":34.0,"paddingX":10.0,"paddingY":4.0,"preeditCaretColor":{"alpha":89,"blue":46,"green":29,"red":22},"pressedBackground":{"alpha":66,"blue":225,"green":154,"red":102},"pressedForeground":{"alpha":255,"blue":133,"green":66,"red":32},"selectedBackground":{"alpha":66,"blue":225,"green":154,"red":102},"selectedBackgroundGradient":[{"alpha":66,"blue":225,"green":154,"red":102},{"alpha":61,"blue":227,"green":113,"red":110}],"selectedBackgroundGradientAngle":135.0,"selectedBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"selectedCommentColor":{"alpha":255,"blue":133,"green":66,"red":32},"selectedForeground":{"alpha":255,"blue":133,"green":66,"red":32},"selectedLabelColor":{"alpha":255,"blue":133,"green":66,"red":32},"separatorColor":{"alpha":255,"blue":247,"green":231,"red":220},"separatorVisible":false,"verticalFullWidth":true},"font":{"commentSize":13.0,"effectiveFamily":null,"family":"","labelSize":12.0,"preeditSize":13.0,"size":17.0,"weight":"medium"},"mobile":{"candidateBar":{"background":{"alpha":0,"blue":0,"green":0,"red":0},"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"borderWidth":0.0,"commentColor":{"alpha":255,"blue":118,"green":92,"red":81},"commentPosition":"inline","cornerRadius":8.0,"expandedBackground":{"alpha":255,"blue":247,"green":232,"red":225},"fontScale":1.0,"foreground":{"alpha":255,"blue":46,"green":29,"red":22},"inlineGap":6.0,"itemBackground":{"alpha":0,"blue":0,"green":0,"red":0},"labelColor":{"alpha":255,"blue":118,"green":92,"red":81},"labelFontSize":12.0,"labelSuffix":"","paddingX":8.0,"preeditBackground":{"alpha":0,"blue":0,"green":0,"red":0},"preeditForeground":{"alpha":255,"blue":66,"green":52,"red":38},"selectedBackground":{"alpha":66,"blue":225,"green":154,"red":102},"selectedBackgroundGradient":[{"alpha":66,"blue":225,"green":154,"red":102},{"alpha":61,"blue":227,"green":113,"red":110}],"selectedBackgroundGradientAngle":135.0,"selectedBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"selectedBorderWidth":0.0,"selectedCommentColor":{"alpha":255,"blue":133,"green":66,"red":32},"selectedForeground":{"alpha":255,"blue":133,"green":66,"red":32},"selectedLabelColor":{"alpha":255,"blue":133,"green":66,"red":32},"showComment":true},"isDark":false,"keyboard":{"background":{"alpha":255,"blue":247,"green":232,"red":225},"backgroundGradient":[{"alpha":255,"blue":247,"green":232,"red":225},{"alpha":255,"blue":236,"green":213,"red":201}],"backgroundGradientAngle":180.0,"bubble":{"background":{"alpha":255,"blue":255,"green":255,"red":255},"backgroundGradient":[{"alpha":255,"blue":255,"green":255,"red":255},{"alpha":255,"blue":255,"green":247,"red":244}],"borderColor":{"alpha":31,"blue":134,"green":63,"red":31},"cornerRadius":12.0,"fontSize":28.0,"foreground":{"alpha":255,"blue":46,"green":29,"red":22},"gap":-6.0,"shadowLayers":[{"blurRadius":24.0,"color":{"alpha":56,"blue":104,"green":48,"red":28},"offsetY":8.0},{"blurRadius":6.0,"color":{"alpha":31,"blue":104,"green":48,"red":28},"offsetY":2.0}]},"enterIcon":true,"floating":{"borderColor":{"alpha":38,"blue":134,"green":63,"red":31},"shadowColor":{"alpha":0,"blue":0,"green":0,"red":0}},"key":{"background":{"alpha":250,"blue":255,"green":255,"red":255},"backgroundGradient":[{"alpha":250,"blue":255,"green":255,"red":255},{"alpha":219,"blue":255,"green":255,"red":255}],"backgroundGradientAngle":180.0,"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"borderWidth":0.0,"cornerRadius":8.0,"fontScale":1.1,"fontWeight":"regular","foreground":{"alpha":255,"blue":46,"green":29,"red":22},"hintFontScale":1.05,"hintForeground":{"alpha":255,"blue":118,"green":92,"red":81},"pressedBackground":{"alpha":255,"blue":245,"green":207,"red":190},"pressedForeground":{"alpha":255,"blue":46,"green":29,"red":22},"shadowColor":{"alpha":0,"blue":0,"green":0,"red":0},"shadowOffsetY":0.0,"swipeHintForeground":{"alpha":255,"blue":118,"green":92,"red":81},"swipeHintVisible":true},"keyClasses":{"accent":{"background":{"alpha":56,"blue":189,"green":112,"red":71},"backgroundGradient":[{"alpha":56,"blue":189,"green":112,"red":71},{"alpha":66,"blue":189,"green":108,"red":66}],"backgroundGradientAngle":180.0,"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"fontScale":1.07,"foreground":{"alpha":255,"blue":46,"green":29,"red":22},"highlightBlur":0.0,"highlightColor":{"alpha":107,"blue":255,"green":255,"red":255},"highlightOffsetY":-1.0,"hintForeground":{"alpha":255,"blue":94,"green":74,"red":65},"pressedBackground":{"alpha":255,"blue":245,"green":207,"red":190},"pressedForeground":{"alpha":255,"blue":46,"green":29,"red":22},"shadowBlur":1.5,"shadowColor":{"alpha":36,"blue":104,"green":48,"red":28},"shadowOffsetY":1.0}},"keyStates":{"selected":{"background":{"alpha":66,"blue":225,"green":154,"red":102},"backgroundGradient":[{"alpha":66,"blue":225,"green":154,"red":102},{"alpha":61,"blue":227,"green":113,"red":110}],"backgroundGradientAngle":180.0,"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"foreground":{"alpha":255,"blue":133,"green":66,"red":32},"hintForeground":{"alpha":255,"blue":100,"green":78,"red":69},"softBackground":{"alpha":66,"blue":225,"green":154,"red":102}},"shiftOn":{"background":{"alpha":66,"blue":225,"green":154,"red":102},"backgroundGradient":[{"alpha":66,"blue":225,"green":154,"red":102},{"alpha":61,"blue":227,"green":113,"red":110}],"backgroundGradientAngle":180.0,"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"foreground":{"alpha":255,"blue":133,"green":66,"red":32},"highlightColor":{"alpha":107,"blue":255,"green":255,"red":255},"hintForeground":{"alpha":255,"blue":100,"green":78,"red":69},"pressedBackground":{"alpha":255,"blue":245,"green":207,"red":190},"pressedForeground":{"alpha":255,"blue":46,"green":29,"red":22},"shadowColor":{"alpha":36,"blue":104,"green":48,"red":28}}},"keyTypes":{"backspace":{},"character":{"background":{"alpha":250,"blue":255,"green":255,"red":255},"backgroundGradient":[{"alpha":250,"blue":255,"green":255,"red":255},{"alpha":219,"blue":255,"green":255,"red":255}],"backgroundGradientAngle":180.0,"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"highlightBlur":0.0,"highlightColor":{"alpha":255,"blue":255,"green":255,"red":255},"highlightOffsetY":-1.0,"hintForeground":{"alpha":255,"blue":118,"green":92,"red":81},"pressedBackground":{"alpha":255,"blue":245,"green":207,"red":190},"pressedForeground":{"alpha":255,"blue":46,"green":29,"red":22},"shadowBlur":1.5,"shadowColor":{"alpha":51,"blue":104,"green":48,"red":28},"shadowOffsetY":1.0},"enter":{"background":{"alpha":255,"blue":217,"green":115,"red":59},"backgroundGradient":[{"alpha":255,"blue":217,"green":115,"red":59},{"alpha":255,"blue":220,"green":88,"red":85}],"backgroundGradientAngle":135.0,"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"foreground":{"alpha":255,"blue":255,"green":255,"red":255},"highlightBlur":0.0,"highlightColor":{"alpha":128,"blue":255,"green":255,"red":255},"highlightOffsetY":-1.0,"hintForeground":{"alpha":255,"blue":255,"green":255,"red":255},"pressedBackground":{"alpha":255,"blue":161,"green":85,"red":44},"pressedForeground":{"alpha":255,"blue":255,"green":255,"red":255},"shadowBlur":1.5,"shadowColor":{"alpha":107,"blue":220,"green":88,"red":85},"shadowOffsetY":1.0},"function":{"background":{"alpha":56,"blue":189,"green":112,"red":71},"backgroundGradient":[{"alpha":56,"blue":189,"green":112,"red":71},{"alpha":66,"blue":189,"green":108,"red":66}],"backgroundGradientAngle":180.0,"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"fontScale":1.07,"foreground":{"alpha":255,"blue":46,"green":29,"red":22},"highlightBlur":0.0,"highlightColor":{"alpha":107,"blue":255,"green":255,"red":255},"highlightOffsetY":-1.0,"hintForeground":{"alpha":255,"blue":94,"green":74,"red":65},"pressedBackground":{"alpha":255,"blue":245,"green":207,"red":190},"pressedForeground":{"alpha":255,"blue":46,"green":29,"red":22},"shadowBlur":1.5,"shadowColor":{"alpha":36,"blue":104,"green":48,"red":28},"shadowOffsetY":1.0},"shift":{"background":{"alpha":56,"blue":189,"green":112,"red":71},"backgroundGradient":[{"alpha":56,"blue":189,"green":112,"red":71},{"alpha":66,"blue":189,"green":108,"red":66}],"backgroundGradientAngle":180.0,"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"fontScale":1.07,"foreground":{"alpha":255,"blue":46,"green":29,"red":22},"highlightBlur":0.0,"highlightColor":{"alpha":107,"blue":255,"green":255,"red":255},"highlightOffsetY":-1.0,"hintForeground":{"alpha":255,"blue":94,"green":74,"red":65},"pressedBackground":{"alpha":255,"blue":245,"green":207,"red":190},"pressedForeground":{"alpha":255,"blue":46,"green":29,"red":22},"shadowBlur":1.5,"shadowColor":{"alpha":36,"blue":104,"green":48,"red":28},"shadowOffsetY":1.0},"space":{"background":{"alpha":250,"blue":255,"green":255,"red":255},"backgroundGradient":[{"alpha":250,"blue":255,"green":255,"red":255},{"alpha":219,"blue":255,"green":255,"red":255}],"backgroundGradientAngle":180.0,"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"foreground":{"alpha":255,"blue":118,"green":92,"red":81},"highlightBlur":0.0,"highlightColor":{"alpha":255,"blue":255,"green":255,"red":255},"highlightOffsetY":-1.0,"hintForeground":{"alpha":255,"blue":118,"green":92,"red":81},"pressedBackground":{"alpha":255,"blue":245,"green":207,"red":190},"pressedForeground":{"alpha":255,"blue":46,"green":29,"red":22},"shadowBlur":1.5,"shadowColor":{"alpha":51,"blue":104,"green":48,"red":28},"shadowOffsetY":1.0}},"pageBackground":{"alpha":255,"blue":247,"green":232,"red":225},"toolbar":{"activeBackground":{"alpha":0,"blue":0,"green":0,"red":0},"activeBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"background":{"alpha":0,"blue":0,"green":0,"red":0},"buttonBackground":{"alpha":0,"blue":0,"green":0,"red":0},"buttonBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"buttonBorderWidth":0.0,"buttonCornerRadius":8.0,"foreground":{"alpha":255,"blue":94,"green":67,"red":56},"pressedBackground":{"alpha":66,"blue":225,"green":154,"red":102},"selectedBackground":{"alpha":66,"blue":225,"green":154,"red":102},"selectedForeground":{"alpha":255,"blue":133,"green":66,"red":32}}}},"modeHint":{"background":{"alpha":255,"blue":255,"green":252,"red":251},"backgroundGradient":[{"alpha":255,"blue":255,"green":255,"red":255},{"alpha":255,"blue":252,"green":244,"red":240}],"backgroundGradientAngle":180.0,"borderColor":{"alpha":38,"blue":134,"green":63,"red":31},"borderWidth":1.0,"chineseText":"中","cornerRadius":10.0,"duration":0.75,"englishText":"英","fontSize":18.0,"foreground":{"alpha":255,"blue":133,"green":66,"red":32},"height":32.0,"highlightColor":{"alpha":255,"blue":255,"green":255,"red":255},"shadow":true,"shadowStyle":{"blurRadius":32.0,"color":{"alpha":41,"blue":104,"green":48,"red":28},"contact":{"blurRadius":6.0,"color":{"alpha":20,"blue":104,"green":48,"red":28},"offsetY":2.0},"margin":44.0,"offsetY":12.0},"textOutlineColor":{"alpha":0,"blue":0,"green":0,"red":0},"width":40.0},"navigation":{"buttonSize":28.0,"cornerRadius":8.0,"disabledForeground":{"alpha":128,"blue":118,"green":92,"red":81},"foreground":{"alpha":255,"blue":118,"green":92,"red":81},"hideHorizontal":false,"hideHorizontalEmbedded":false,"hideVertical":false,"hideVerticalEmbedded":false,"hoverBackground":{"alpha":20,"blue":217,"green":115,"red":59}},"panel":{"background":{"alpha":255,"blue":255,"green":252,"red":251},"backgroundGradient":[{"alpha":255,"blue":255,"green":255,"red":255},{"alpha":255,"blue":252,"green":244,"red":240}],"backgroundGradientAngle":180.0,"borderColor":{"alpha":38,"blue":134,"green":63,"red":31},"borderWidth":1.0,"cornerRadius":12.0,"gap":2.0,"highlightColor":{"alpha":255,"blue":255,"green":255,"red":255},"maxHeight":460.0,"maxWidth":320.0,"minWidth":0.0,"orientation":"horizontal","paddingBottom":4.0,"paddingLeft":4.0,"paddingRight":4.0,"paddingTop":4.0,"paddingX":4.0,"paddingY":4.0,"preeditGap":2.0,"preeditMinHeight":20.75,"preeditPaddingX":10.0,"screenMargin":8.0,"shadow":true,"shadowLayers":[{"blurRadius":32.0,"color":{"alpha":41,"blue":104,"green":48,"red":28},"offsetY":12.0},{"blurRadius":6.0,"color":{"alpha":20,"blue":104,"green":48,"red":28},"offsetY":2.0}],"shadowStyle":{"blurRadius":32.0,"color":{"alpha":41,"blue":104,"green":48,"red":28},"contact":{"blurRadius":6.0,"color":{"alpha":20,"blue":104,"green":48,"red":28},"offsetY":2.0},"margin":44.0,"offsetY":12.0}},"ui":{"accentColor":{"alpha":255,"blue":217,"green":115,"red":59},"backgroundColor":null,"colorScheme":"auto","cornerRadius":null,"effectiveColorScheme":"light","effectiveEmbeddedComposition":true,"embeddedComposition":true,"hideCandidatePanel":false,"showTrayModeIndicator":true},"version":2}"#
}

extension ImeTheme.Ui {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        colorScheme = try container.decode(ThemeColorScheme.self, forKey: .colorScheme)
        effectiveColorScheme = try container.decode(EffectiveThemeColorScheme.self, forKey: .effectiveColorScheme)
        accentColor = try container.decodeIfPresent(ThemeColor.self, forKey: .accentColor)
        embeddedComposition = try container.decode(Bool.self, forKey: .embeddedComposition)
        hideCandidatePanel = try container.decodeIfPresent(Bool.self, forKey: .hideCandidatePanel) ?? false
        candidatePanelMaxWidth = try container.decodeIfPresent(CGFloat.self, forKey: .candidatePanelMaxWidth)
    }
}

final class ImeThemeManager {
    static let shared = ImeThemeManager()

    private let defaultThemePath: String?
    private let userThemePath: String
    var backgroundsDirectory: URL {
        URL(fileURLWithPath: userThemePath).deletingLastPathComponent().appendingPathComponent("theme-backgrounds")
    }
    private var fontsDirectory: URL {
        URL(fileURLWithPath: userThemePath).deletingLastPathComponent().appendingPathComponent("fonts", isDirectory: true)
    }
    private let colorSchemeOverride: EffectiveThemeColorScheme?
    private let lock = NSLock()
    private var cachedTheme = ImeTheme.default
    private var cachedSignature: String?
    private var pushedColorScheme: EffectiveThemeColorScheme?

    init() {
        let bundle = Bundle.main
        defaultThemePath = (bundle.url(forResource: "default-theme", withExtension: "yaml")
            ?? bundle.resourceURL?.appendingPathComponent("default-theme.yaml"))?.path

        let environment = ProcessInfo.processInfo.environment
        if let override = environment["KEYTAO_IME_THEME_PATH"], !override.isEmpty {
            userThemePath = URL(fileURLWithPath: (override as NSString).expandingTildeInPath).path
        } else {
            userThemePath = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/keytao/theme.yaml").path
        }

        switch environment["KEYTAO_IME_SYSTEM_COLOR_SCHEME"]?.lowercased() {
        case "dark", "night": colorSchemeOverride = .dark
        case "light", "day": colorSchemeOverride = .light
        default: colorSchemeOverride = nil
        }
    }

    /// Recompile theme.yaml when an upgraded binary ships updated built-in presets,
    /// leaving custom themes and manual edits untouched.
    @discardableResult
    func refreshInstalledTheme() -> Bool {
        let updated = userThemePath.withCString { userPtr in
            keytao_refresh_current_theme(userPtr)
        }
        if updated {
            lock.lock()
            cachedSignature = nil
            lock.unlock()
        }
        return updated
    }

    /// Point the shared runtime at the same theme files this renderer reads, so
    /// the candidate panel model it builds for the JSON state uses the user's
    /// theme instead of the built-in defaults.
    func installThemeSources() {
        _ = refreshInstalledTheme()
        withOptionalCString(defaultThemePath) { defaultPtr in
            userThemePath.withCString { userPtr in
                keytao_set_theme_paths(defaultPtr, userPtr)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        pushSystemColorSchemeLocked(systemColorScheme())
    }

    func theme() -> ImeTheme {
        lock.lock()
        defer { lock.unlock() }

        let colorScheme = systemColorScheme()
        pushSystemColorSchemeLocked(colorScheme)
        let defaultSignature = defaultThemePath.map { fileSignature(for: $0) } ?? "missing"
        let fontsStamp = ThemeImportedFontRegistry.directoryMtimeSignature(at: fontsDirectory.path)
        let signature = "\(defaultSignature)|\(fileSignature(for: userThemePath))|\(fontsStamp)|\(colorScheme.rawValue)"

        if signature == cachedSignature {
            return cachedTheme
        }

        let theme = loadTheme(
            defaultPath: defaultThemePath,
            userPath: userThemePath,
            systemColorScheme: colorScheme
        ) ?? .default
        ThemeImportedFontRegistry.shared.activate(
            family: theme.font.effectiveFamily,
            file: theme.font.effectiveFile,
            index: theme.font.effectiveIndex,
            directoryStamp: fontsStamp
        )
        cachedSignature = signature
        cachedTheme = theme
        return theme
    }

    /// Hand the appearance to the runtime instead of letting keytao-theme probe
    /// for it: probing means spawning `defaults` from inside the IME process.
    private func pushSystemColorSchemeLocked(_ scheme: EffectiveThemeColorScheme) {
        guard scheme != pushedColorScheme else { return }
        pushedColorScheme = scheme
        scheme.rawValue.withCString { keytao_set_system_color_scheme($0) }
    }

    private func loadTheme(
        defaultPath: String?,
        userPath: String?,
        systemColorScheme: EffectiveThemeColorScheme
    ) -> ImeTheme? {
        let json: String?
        if let defaultPath {
            json = defaultPath.withCString { defaultPtr in
                resolveThemeJSON(
                    defaultThemePath: defaultPtr,
                    userThemePath: userPath,
                    systemColorScheme: systemColorScheme.rawValue
                )
            }
        } else {
            json = resolveThemeJSON(
                defaultThemePath: nil,
                userThemePath: userPath,
                systemColorScheme: systemColorScheme.rawValue
            )
        }

        guard let data = json?.data(using: .utf8) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(ImeTheme.self, from: data)
        } catch {
            NSLog("KeyTao: failed to decode resolved theme JSON: %@", "\(error)")
            return nil
        }
    }

    private func resolveThemeJSON(
        defaultThemePath: UnsafePointer<CChar>?,
        userThemePath: String?,
        systemColorScheme: String
    ) -> String? {
        let ptr: UnsafeMutablePointer<CChar>? = withOptionalCString(userThemePath) { userPtr in
            systemColorScheme.withCString { schemePtr in
                keytao_resolve_renderer_theme_json_with_system_scheme(defaultThemePath, userPtr, schemePtr)
            }
        }

        guard let ptr else {
            return nil
        }
        defer { keytao_free_string(ptr) }
        return String(cString: ptr)
    }

    private func withOptionalCString<Result>(
        _ value: String?,
        _ body: (UnsafePointer<CChar>?) -> Result
    ) -> Result {
        if let value {
            return value.withCString { body($0) }
        }
        return body(nil)
    }

    private func fileSignature(for path: String) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return "missing"
        }
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return "\(modified):\(size)"
    }

    private func systemColorScheme() -> EffectiveThemeColorScheme {
        if let colorSchemeOverride { return colorSchemeOverride }
        let appearance = NSApp.effectiveAppearance
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }
}

private extension Int {
    var clampedColor: Int {
        Swift.min(Swift.max(self, 0), 255)
    }
}
