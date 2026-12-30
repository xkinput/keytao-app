import Cocoa
import CKeytaoCore
import Darwin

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

struct ImeTheme: Codable, Equatable {
    struct ShadowLayer: Codable, Equatable {
        var color: ThemeColor
        var offsetY: CGFloat
        var blurRadius: CGFloat
    }

    struct ShadowStyle: Codable, Equatable {
        var color: ThemeColor
        var offsetY: CGFloat
        var blurRadius: CGFloat
        var margin: CGFloat
        /// The smaller second layer close to the panel.
        var contact: ShadowLayer?
    }

    struct Ui: Codable, Equatable {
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

    struct Font: Codable, Equatable {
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

    struct Panel: Codable, Equatable {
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

    struct CandidateOption: Codable, Equatable {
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

    struct Navigation: Codable, Equatable {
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

    struct ModeHint: Codable, Equatable {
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

    static let `default`: ImeTheme = defaultTheme(for: .light)

    static func defaultTheme(for scheme: EffectiveThemeColorScheme) -> ImeTheme {
        let json: String? = scheme.rawValue.withCString { schemePtr in
            guard let ptr = keytao_resolve_renderer_theme_json_with_system_scheme(nil, nil, schemePtr) else {
                return nil
            }
            defer { keytao_free_string(ptr) }
            return String(cString: ptr)
        }
        if let json, let theme = try? JSONDecoder().decode(ImeTheme.self, from: Data(json.utf8)) {
            return theme
        }
        return fallback(for: scheme)
    }

    static func fallback(for scheme: EffectiveThemeColorScheme) -> ImeTheme {
        try! JSONDecoder().decode(ImeTheme.self, from: Data(fallbackJSON(for: scheme).utf8))
    }

    static func fallbackJSON(for scheme: EffectiveThemeColorScheme) -> String {
        scheme == .dark ? fallbackDarkJSON : fallbackLightJSON
    }

    private static let fallbackLightJSON = #"{"candidate":{"background":{"alpha":0,"blue":0,"green":0,"red":0},"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"borderWidth":0.0,"commentColor":{"alpha":255,"blue":105,"green":105,"red":105},"commentPosition":"inline","cornerRadius":12.75,"foreground":{"alpha":255,"blue":38,"green":38,"red":38},"hoverBackground":{"alpha":255,"blue":234,"green":234,"red":234},"inlineGap":5.0,"labelColor":{"alpha":255,"blue":105,"green":105,"red":105},"labelSuffix":"","maxWidth":190.0,"minHeight":25.5,"paddingX":8.0,"paddingY":0.0,"preeditCaretColor":{"alpha":89,"blue":38,"green":38,"red":38},"pressedBackground":{"alpha":255,"blue":234,"green":234,"red":234},"pressedForeground":{"alpha":255,"blue":38,"green":38,"red":38},"selectedBackground":{"alpha":255,"blue":252,"green":107,"red":30},"selectedBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"selectedCommentColor":{"alpha":255,"blue":255,"green":255,"red":255},"selectedForeground":{"alpha":255,"blue":255,"green":255,"red":255},"selectedLabelColor":{"alpha":255,"blue":255,"green":255,"red":255},"separatorColor":{"alpha":255,"blue":247,"green":231,"red":220},"separatorVisible":false,"verticalFullWidth":true},"font":{"commentSize":12.0,"effectiveFamily":null,"family":"","labelSize":10.0,"preeditSize":13.0,"size":17.0,"weight":"medium"},"mobile":{"candidateBar":{"background":{"alpha":0,"blue":0,"green":0,"red":0},"borderColor":{"alpha":89,"blue":255,"green":122,"red":0},"borderWidth":0.0,"commentColor":{"alpha":255,"blue":105,"green":105,"red":105},"commentFontSize":12.0,"commentPosition":"inline","cornerRadius":24.0,"expandedBackground":{"alpha":255,"blue":238,"green":238,"red":238},"fontScale":1.0,"foreground":{"alpha":255,"blue":38,"green":38,"red":38},"inlineGap":5.0,"itemBackground":{"alpha":0,"blue":0,"green":0,"red":0},"labelColor":{"alpha":255,"blue":105,"green":105,"red":105},"labelFontSize":11.0,"labelSuffix":"","paddingX":11.0,"preeditBackground":{"alpha":0,"blue":0,"green":0,"red":0},"preeditForeground":{"alpha":255,"blue":38,"green":38,"red":38},"selectedBackground":{"alpha":255,"blue":252,"green":107,"red":30},"selectedBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"selectedBorderWidth":0.0,"selectedCommentColor":{"alpha":255,"blue":255,"green":255,"red":255},"selectedForeground":{"alpha":255,"blue":255,"green":255,"red":255},"selectedLabelColor":{"alpha":255,"blue":255,"green":255,"red":255},"showComment":true},"isDark":false,"keyboard":{"background":{"alpha":255,"blue":238,"green":238,"red":238},"bubble":{"background":{"alpha":255,"blue":255,"green":255,"red":255},"borderColor":{"alpha":0,"blue":255,"green":122,"red":0},"cornerRadius":14.0,"fontSize":34.0,"foreground":{"alpha":255,"blue":0,"green":0,"red":0},"gap":3.0,"height":64.0,"shadowLayers":[{"blurRadius":14.0,"color":{"alpha":56,"blue":0,"green":0,"red":0},"offsetY":2.0}],"width":57.0},"enterIcon":true,"floating":{"borderColor":{"alpha":255,"blue":177,"green":177,"red":177},"shadowColor":{"alpha":0,"blue":0,"green":0,"red":0}},"functionCommands":["mode","keyboardMode","space","enter","backspace","reset","keyboardPicker","nextInputMethod"],"key":{"background":{"alpha":255,"blue":255,"green":255,"red":255},"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"borderWidth":0.0,"cornerRadius":8.0,"fontScale":1.2,"fontWeight":"regular","foreground":{"alpha":255,"blue":0,"green":0,"red":0},"hintFontScale":1.0,"hintForeground":{"alpha":255,"blue":102,"green":102,"red":102},"pressedBackground":{"alpha":255,"blue":230,"green":230,"red":230},"pressedForeground":{"alpha":255,"blue":0,"green":0,"red":0},"shadowColor":{"alpha":0,"blue":0,"green":0,"red":0},"shadowOffsetY":0.0,"swipeHintForeground":{"alpha":255,"blue":102,"green":102,"red":102},"swipeHintVisible":true},"keyClasses":{"accent":{"background":{"alpha":255,"blue":255,"green":255,"red":255},"foreground":{"alpha":255,"blue":0,"green":0,"red":0}}},"keyInsetX":1.0,"keyInsetY":2.5,"keyStates":{"selected":{"background":{"alpha":255,"blue":230,"green":230,"red":230},"foreground":{"alpha":255,"blue":0,"green":0,"red":0},"hintForeground":{"alpha":255,"blue":102,"green":102,"red":102},"pressedBackground":{"alpha":255,"blue":230,"green":230,"red":230},"pressedForeground":{"alpha":255,"blue":0,"green":0,"red":0},"softBackground":{"alpha":255,"blue":230,"green":230,"red":230}},"shiftOn":{"background":{"alpha":255,"blue":230,"green":230,"red":230},"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"foreground":{"alpha":255,"blue":0,"green":0,"red":0}}},"keyTypes":{"backspace":{},"character":{},"enter":{"background":{"alpha":255,"blue":238,"green":114,"red":0},"foreground":{"alpha":255,"blue":255,"green":255,"red":255},"hintForeground":{"alpha":255,"blue":255,"green":255,"red":255},"pressedBackground":{"alpha":255,"blue":209,"green":100,"red":0},"pressedForeground":{"alpha":255,"blue":255,"green":255,"red":255}},"function":{"background":{"alpha":255,"blue":255,"green":255,"red":255},"fontScale":1.13,"foreground":{"alpha":255,"blue":0,"green":0,"red":0}},"shift":{"fontScale":1.13},"space":{"foreground":{"alpha":255,"blue":102,"green":102,"red":102}}},"pageBackground":{"alpha":255,"blue":238,"green":238,"red":238},"toolbar":{"activeBackground":{"alpha":0,"blue":0,"green":0,"red":0},"activeBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"background":{"alpha":0,"blue":0,"green":0,"red":0},"buttonBackground":{"alpha":0,"blue":0,"green":0,"red":0},"buttonBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"buttonBorderWidth":0.0,"buttonCornerRadius":24.0,"foreground":{"alpha":255,"blue":38,"green":38,"red":38},"pressedBackground":{"alpha":255,"blue":252,"green":107,"red":30},"selectedBackground":{"alpha":255,"blue":252,"green":107,"red":30},"selectedForeground":{"alpha":255,"blue":255,"green":255,"red":255}}}},"modeHint":{"background":{"alpha":255,"blue":252,"green":107,"red":30},"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"borderWidth":0.0,"chineseText":"中","cornerRadius":12.0,"duration":0.75,"englishText":"英","fontSize":14.0,"foreground":{"alpha":255,"blue":255,"green":255,"red":255},"height":23.0,"shadow":true,"shadowStyle":{"blurRadius":16.0,"color":{"alpha":61,"blue":0,"green":0,"red":0},"margin":20.0,"offsetY":4.0},"textOutlineColor":{"alpha":0,"blue":0,"green":0,"red":0},"width":32.0},"navigation":{"buttonSize":25.5,"cornerRadius":12.75,"disabledForeground":{"alpha":255,"blue":184,"green":176,"red":165},"foreground":{"alpha":255,"blue":133,"green":133,"red":133},"hideHorizontal":false,"hideHorizontalEmbedded":false,"hideVertical":false,"hideVerticalEmbedded":false,"hoverBackground":{"alpha":255,"blue":234,"green":234,"red":234}},"panel":{"background":{"alpha":255,"blue":249,"green":249,"red":249},"borderColor":{"alpha":255,"blue":177,"green":177,"red":177},"borderWidth":0.5,"cornerRadius":15.0,"gap":2.0,"maxHeight":460.0,"maxWidth":320.0,"minWidth":0.0,"orientation":"horizontal","paddingBottom":2.25,"paddingLeft":2.25,"paddingRight":2.25,"paddingTop":2.25,"paddingX":2.25,"paddingY":2.25,"preeditGap":0.0,"preeditMinHeight":20.75,"preeditPaddingX":8.0,"screenMargin":8.0,"shadow":true,"shadowLayers":[{"blurRadius":16.0,"color":{"alpha":61,"blue":0,"green":0,"red":0},"offsetY":4.0}],"shadowStyle":{"blurRadius":16.0,"color":{"alpha":61,"blue":0,"green":0,"red":0},"margin":20.0,"offsetY":4.0}},"ui":{"accentColor":{"alpha":255,"blue":255,"green":122,"red":0},"backgroundColor":{"alpha":255,"blue":249,"green":249,"red":249},"colorScheme":"auto","cornerRadius":15.0,"effectiveColorScheme":"light","effectiveEmbeddedComposition":true,"embeddedComposition":true,"hideCandidatePanel":false,"showTrayModeIndicator":true},"version":2}"#
    private static let fallbackDarkJSON = #"{"candidate":{"background":{"alpha":0,"blue":0,"green":0,"red":0},"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"borderWidth":0.0,"commentColor":{"alpha":255,"blue":170,"green":170,"red":170},"commentPosition":"inline","cornerRadius":12.75,"foreground":{"alpha":255,"blue":223,"green":223,"red":223},"hoverBackground":{"alpha":255,"blue":58,"green":58,"red":58},"inlineGap":5.0,"labelColor":{"alpha":255,"blue":170,"green":170,"red":170},"labelSuffix":"","maxWidth":190.0,"minHeight":25.5,"paddingX":8.0,"paddingY":0.0,"preeditCaretColor":{"alpha":89,"blue":223,"green":223,"red":223},"pressedBackground":{"alpha":255,"blue":58,"green":58,"red":58},"pressedForeground":{"alpha":255,"blue":223,"green":223,"red":223},"selectedBackground":{"alpha":255,"blue":252,"green":107,"red":30},"selectedBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"selectedCommentColor":{"alpha":255,"blue":255,"green":255,"red":255},"selectedForeground":{"alpha":255,"blue":255,"green":255,"red":255},"selectedLabelColor":{"alpha":255,"blue":255,"green":255,"red":255},"separatorColor":{"alpha":255,"blue":71,"green":60,"red":52},"separatorVisible":false,"verticalFullWidth":true},"font":{"commentSize":12.0,"effectiveFamily":null,"family":"","labelSize":10.0,"preeditSize":13.0,"size":17.0,"weight":"medium"},"mobile":{"candidateBar":{"background":{"alpha":0,"blue":0,"green":0,"red":0},"borderColor":{"alpha":62,"blue":255,"green":122,"red":0},"borderWidth":0.0,"commentColor":{"alpha":255,"blue":170,"green":170,"red":170},"commentFontSize":12.0,"commentPosition":"inline","cornerRadius":24.0,"expandedBackground":{"alpha":255,"blue":48,"green":48,"red":48},"fontScale":1.0,"foreground":{"alpha":255,"blue":223,"green":223,"red":223},"inlineGap":5.0,"itemBackground":{"alpha":0,"blue":0,"green":0,"red":0},"labelColor":{"alpha":255,"blue":170,"green":170,"red":170},"labelFontSize":11.0,"labelSuffix":"","paddingX":11.0,"preeditBackground":{"alpha":0,"blue":0,"green":0,"red":0},"preeditForeground":{"alpha":255,"blue":223,"green":223,"red":223},"selectedBackground":{"alpha":255,"blue":252,"green":107,"red":30},"selectedBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"selectedBorderWidth":0.0,"selectedCommentColor":{"alpha":255,"blue":255,"green":255,"red":255},"selectedForeground":{"alpha":255,"blue":255,"green":255,"red":255},"selectedLabelColor":{"alpha":255,"blue":255,"green":255,"red":255},"showComment":true},"isDark":true,"keyboard":{"background":{"alpha":255,"blue":48,"green":48,"red":48},"bubble":{"background":{"alpha":255,"blue":75,"green":74,"red":74},"backgroundGradient":[{"alpha":255,"blue":65,"green":63,"red":63},{"alpha":255,"blue":85,"green":85,"red":85}],"borderColor":{"alpha":0,"blue":255,"green":122,"red":0},"cornerRadius":14.0,"fontSize":34.0,"foreground":{"alpha":255,"blue":255,"green":255,"red":255},"gap":3.0,"height":64.0,"shadowLayers":[{"blurRadius":14.0,"color":{"alpha":128,"blue":0,"green":0,"red":0},"offsetY":2.0}],"width":57.0},"enterIcon":true,"floating":{"borderColor":{"alpha":255,"blue":5,"green":5,"red":5},"shadowColor":{"alpha":0,"blue":0,"green":0,"red":0}},"functionCommands":["mode","keyboardMode","space","enter","backspace","reset","keyboardPicker","nextInputMethod"],"key":{"background":{"alpha":255,"blue":81,"green":81,"red":81},"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"borderWidth":0.0,"cornerRadius":8.0,"fontScale":1.2,"fontWeight":"regular","foreground":{"alpha":255,"blue":255,"green":255,"red":255},"hintFontScale":1.0,"hintForeground":{"alpha":255,"blue":214,"green":214,"red":214},"pressedBackground":{"alpha":255,"blue":93,"green":93,"red":93},"pressedForeground":{"alpha":255,"blue":255,"green":255,"red":255},"shadowColor":{"alpha":0,"blue":0,"green":0,"red":0},"shadowOffsetY":0.0,"swipeHintForeground":{"alpha":255,"blue":214,"green":214,"red":214},"swipeHintVisible":true},"keyClasses":{"accent":{"background":{"alpha":255,"blue":81,"green":81,"red":81},"foreground":{"alpha":255,"blue":255,"green":255,"red":255}}},"keyInsetX":1.0,"keyInsetY":2.5,"keyStates":{"selected":{"background":{"alpha":255,"blue":93,"green":93,"red":93},"foreground":{"alpha":255,"blue":255,"green":255,"red":255},"hintForeground":{"alpha":255,"blue":214,"green":214,"red":214},"pressedBackground":{"alpha":255,"blue":93,"green":93,"red":93},"pressedForeground":{"alpha":255,"blue":255,"green":255,"red":255},"softBackground":{"alpha":255,"blue":93,"green":93,"red":93}},"shiftOn":{"background":{"alpha":255,"blue":93,"green":93,"red":93},"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"foreground":{"alpha":255,"blue":255,"green":255,"red":255}}},"keyTypes":{"backspace":{},"character":{},"enter":{"background":{"alpha":255,"blue":238,"green":114,"red":0},"foreground":{"alpha":255,"blue":255,"green":255,"red":255},"hintForeground":{"alpha":255,"blue":255,"green":255,"red":255},"pressedBackground":{"alpha":255,"blue":209,"green":100,"red":0},"pressedForeground":{"alpha":255,"blue":255,"green":255,"red":255}},"function":{"background":{"alpha":255,"blue":81,"green":81,"red":81},"fontScale":1.13,"foreground":{"alpha":255,"blue":255,"green":255,"red":255}},"shift":{"fontScale":1.13},"space":{"foreground":{"alpha":255,"blue":200,"green":200,"red":200}}},"pageBackground":{"alpha":255,"blue":48,"green":48,"red":48},"toolbar":{"activeBackground":{"alpha":0,"blue":0,"green":0,"red":0},"activeBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"background":{"alpha":0,"blue":0,"green":0,"red":0},"buttonBackground":{"alpha":0,"blue":0,"green":0,"red":0},"buttonBorderColor":{"alpha":0,"blue":0,"green":0,"red":0},"buttonBorderWidth":0.0,"buttonCornerRadius":24.0,"foreground":{"alpha":255,"blue":223,"green":223,"red":223},"pressedBackground":{"alpha":255,"blue":252,"green":107,"red":30},"selectedBackground":{"alpha":255,"blue":252,"green":107,"red":30},"selectedForeground":{"alpha":255,"blue":255,"green":255,"red":255}}}},"modeHint":{"background":{"alpha":255,"blue":252,"green":107,"red":30},"borderColor":{"alpha":0,"blue":0,"green":0,"red":0},"borderWidth":0.0,"chineseText":"中","cornerRadius":12.0,"duration":0.75,"englishText":"英","fontSize":14.0,"foreground":{"alpha":255,"blue":255,"green":255,"red":255},"height":23.0,"shadow":true,"shadowStyle":{"blurRadius":16.0,"color":{"alpha":115,"blue":0,"green":0,"red":0},"margin":20.0,"offsetY":4.0},"textOutlineColor":{"alpha":0,"blue":0,"green":0,"red":0},"width":32.0},"navigation":{"buttonSize":25.5,"cornerRadius":12.75,"disabledForeground":{"alpha":255,"blue":124,"green":113,"red":102},"foreground":{"alpha":255,"blue":134,"green":134,"red":134},"hideHorizontal":false,"hideHorizontalEmbedded":false,"hideVertical":false,"hideVerticalEmbedded":false,"hoverBackground":{"alpha":255,"blue":58,"green":58,"red":58}},"panel":{"background":{"alpha":255,"blue":48,"green":48,"red":48},"borderColor":{"alpha":255,"blue":5,"green":5,"red":5},"borderWidth":0.5,"cornerRadius":15.0,"gap":2.0,"maxHeight":460.0,"maxWidth":320.0,"minWidth":0.0,"orientation":"horizontal","paddingBottom":2.25,"paddingLeft":2.25,"paddingRight":2.25,"paddingTop":2.25,"paddingX":2.25,"paddingY":2.25,"preeditGap":0.0,"preeditMinHeight":20.75,"preeditPaddingX":8.0,"screenMargin":8.0,"shadow":true,"shadowLayers":[{"blurRadius":16.0,"color":{"alpha":115,"blue":0,"green":0,"red":0},"offsetY":4.0}],"shadowStyle":{"blurRadius":16.0,"color":{"alpha":115,"blue":0,"green":0,"red":0},"margin":20.0,"offsetY":4.0}},"ui":{"accentColor":{"alpha":255,"blue":255,"green":122,"red":0},"backgroundColor":{"alpha":255,"blue":48,"green":48,"red":48},"colorScheme":"auto","cornerRadius":15.0,"effectiveColorScheme":"dark","effectiveEmbeddedComposition":true,"embeddedComposition":true,"hideCandidatePanel":false,"showTrayModeIndicator":true},"version":2}"#
}

extension ImeTheme {
    var modeHintFollowsPanel: Bool {
        modeHint.background == panel.background
    }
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
    private struct FileStamp: Equatable {
        let sec: Int
        let nsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
        let ino: UInt64
        let size: Int64
    }

    private struct ThemeSignature: Equatable {
        let defaultStamp: FileStamp?
        let userStamp: FileStamp?
        let userContent: Data?
        let fontsStamp: FileStamp?
        let colorScheme: EffectiveThemeColorScheme
    }

    private static let keyPathStatInterval: TimeInterval = 0.5
    private static let maxStampContentBytes: Int64 = 64 * 1024

    private let colorSchemeOverride: EffectiveThemeColorScheme?
    private let lock = NSLock()
    private var cachedTheme = ImeTheme.default
    private var cachedSignature: ThemeSignature?
    private var lastCheckedUptime: TimeInterval = 0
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
            invalidateCache()
        }
        return updated
    }

    func invalidateCache() {
        lock.lock()
        cachedSignature = nil
        lastCheckedUptime = 0
        lock.unlock()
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

    /// Fast key-path lookup that skips filesystem `stat()` calls while the
    /// cached theme was verified within `keyPathStatInterval`.
    func themeForKeyPath() -> ImeTheme {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if cachedSignature != nil && (now - lastCheckedUptime) < Self.keyPathStatInterval {
            let cached = cachedTheme
            lock.unlock()
            return cached
        }
        lock.unlock()
        return theme()
    }

    func theme() -> ImeTheme {
        lock.lock()
        defer { lock.unlock() }

        let colorScheme = systemColorScheme()
        pushSystemColorSchemeLocked(colorScheme)
        let defaultStamp = defaultThemePath.flatMap { Self.fileStamp(for: $0) }
        let userStamp = Self.fileStamp(for: userThemePath)
        let userContent: Data? = if let userStamp, userStamp.size <= Self.maxStampContentBytes {
            try? Data(contentsOf: URL(fileURLWithPath: userThemePath))
        } else {
            nil
        }
        let fontsStamp = Self.dirStamp(for: fontsDirectory.path)
        let signature = ThemeSignature(
            defaultStamp: defaultStamp,
            userStamp: userStamp,
            userContent: userContent,
            fontsStamp: fontsStamp,
            colorScheme: colorScheme
        )
        lastCheckedUptime = ProcessInfo.processInfo.systemUptime

        if signature == cachedSignature {
            return cachedTheme
        }

        let theme = loadTheme(
            defaultPath: defaultThemePath,
            userPath: userThemePath,
            systemColorScheme: colorScheme
        ) ?? .defaultTheme(for: colorScheme)
        let fontsStampString = fontsStamp.map { "\($0.sec):\($0.nsec)" } ?? "missing"
        ThemeImportedFontRegistry.shared.activate(
            family: theme.font.effectiveFamily,
            file: theme.font.effectiveFile,
            index: theme.font.effectiveIndex,
            directoryStamp: fontsStampString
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

    private static func fileStamp(for path: String) -> FileStamp? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileStamp(
            sec: st.st_mtimespec.tv_sec,
            nsec: st.st_mtimespec.tv_nsec,
            ctimeSec: st.st_ctimespec.tv_sec,
            ctimeNsec: st.st_ctimespec.tv_nsec,
            ino: st.st_ino,
            size: st.st_size
        )
    }

    private static func dirStamp(for path: String) -> FileStamp? {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return FileStamp(
            sec: st.st_mtimespec.tv_sec,
            nsec: st.st_mtimespec.tv_nsec,
            ctimeSec: st.st_ctimespec.tv_sec,
            ctimeNsec: st.st_ctimespec.tv_nsec,
            ino: st.st_ino,
            size: 0
        )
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
