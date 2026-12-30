import CoreText
import Darwin
import Foundation
import ImageIO
import UIKit
import CKeytaoCore

enum KeyboardBackgroundImage {
    private static let bundledIDs: Set<String> = [
        "ridge-day", "ridge-day-panel", "ridge-night", "ridge-night-panel",
        "sky-day", "sky-day-panel", "sky-night", "sky-night-panel",
        "leaves-day", "leaves-day-panel", "leaves-night", "leaves-night-panel",
        "ink-mist", "tidal-blue", "dune-light",
    ]

    static func file(root: URL, id: String?) -> URL? {
        guard let id else { return nil }
        let bundled = bundledIDs.contains(id)
        let custom = id.hasPrefix("custom-") && id.utf8.count == 71 &&
            id.utf8.dropFirst(7).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        guard bundled || custom else { return nil }
        let dir = root.appendingPathComponent("theme-backgrounds", isDirectory: true)
        let jpg = dir.appendingPathComponent(id + ".jpg")
        if FileManager.default.fileExists(atPath: jpg.path) {
            return jpg
        }
        return dir.appendingPathComponent(id + ".png")
    }

    static func decode(_ file: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let imageType = CGImageSourceGetType(source) as String?,
              (imageType == "public.png" || imageType == "public.jpeg") else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

public enum KeyTaoThemeFontWeight: String, Codable {
    case ultraLight = "ultralight"
    case thin
    case light
    case regular
    case medium
    case semiBold = "semibold"
    case bold
    case heavy
    case black

    var uiWeight: UIFont.Weight {
        switch self {
        case .ultraLight:
            return .ultraLight
        case .thin:
            return .thin
        case .light:
            return .light
        case .regular:
            return .regular
        case .medium:
            return .medium
        case .semiBold:
            return .semibold
        case .bold:
            return .bold
        case .heavy:
            return .heavy
        case .black:
            return .black
        }
    }

    var cssWeight: Double {
        switch self {
        case .ultraLight: return 100
        case .thin: return 200
        case .light: return 300
        case .regular: return 400
        case .medium: return 500
        case .semiBold: return 600
        case .bold: return 700
        case .heavy: return 800
        case .black: return 900
        }
    }
}

public struct KeyTaoThemeColor: Codable, Hashable {
    public var red: Int
    public var green: Int
    public var blue: Int
    public var alpha: Int

    public var uiColor: UIColor {
        UIColor(
            red: CGFloat(red.clampedColor) / 255,
            green: CGFloat(green.clampedColor) / 255,
            blue: CGFloat(blue.clampedColor) / 255,
            alpha: CGFloat(alpha.clampedColor) / 255
        )
    }

    var pressFxColor: KeyTaoIOSPressFx.Color {
        KeyTaoIOSPressFx.Color(
            red: CGFloat(red.clampedColor) / 255,
            green: CGFloat(green.clampedColor) / 255,
            blue: CGFloat(blue.clampedColor) / 255,
            alpha: CGFloat(alpha.clampedColor) / 255
        )
    }

    var rgba: KeyTaoRgba {
        KeyTaoRgba(red: red, green: green, blue: blue, alpha: alpha)
    }

    var hex: String {
        String(format: "#%02X%02X%02X", red.clampedColor, green.clampedColor, blue.clampedColor)
    }

    static func from(hex value: String) -> KeyTaoThemeColor? {
        let hex = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard (hex.count == 6 || hex.count == 8), let number = UInt64(hex, radix: 16) else { return nil }
        if hex.count == 8 {
            return KeyTaoThemeColor(
                red: Int((number >> 24) & 0xFF),
                green: Int((number >> 16) & 0xFF),
                blue: Int((number >> 8) & 0xFF),
                alpha: Int(number & 0xFF)
            )
        }
        return KeyTaoThemeColor(
            red: Int((number >> 16) & 0xFF),
            green: Int((number >> 8) & 0xFF),
            blue: Int(number & 0xFF),
            alpha: 0xFF
        )
    }
}

extension KeyTaoRgba {
    var uiColor: UIColor {
        UIColor(
            red: CGFloat(red) / 255,
            green: CGFloat(green) / 255,
            blue: CGFloat(blue) / 255,
            alpha: CGFloat(alpha) / 255
        )
    }
}

public struct KeyTaoImeTheme: Codable {
    public struct Ui: Codable {
        public var colorScheme: String
        public var effectiveColorScheme: String
        public var accentColor: KeyTaoThemeColor?
    }

    public struct Font: Codable {
        public var family: String?
        public var effectiveFamily: String?
        public var effectiveFile: String?
        public var effectiveIndex: Int?
        public var size: CGFloat
        public var labelSize: CGFloat
        public var commentSize: CGFloat
        public var preeditSize: CGFloat
        public var weight: KeyTaoThemeFontWeight
    }

    public struct Panel: Codable {
        public var orientation: String
        public var background: KeyTaoThemeColor
        public var borderColor: KeyTaoThemeColor
        public var borderWidth: CGFloat
        public var cornerRadius: CGFloat
        public var paddingX: CGFloat
        public var paddingY: CGFloat
        public var gap: CGFloat
        public var minWidth: CGFloat
        public var maxWidth: CGFloat
        public var maxHeight: CGFloat
        public var screenMargin: CGFloat
        public var shadow: Bool
    }

    public struct Candidate: Codable {
        public var background: KeyTaoThemeColor
        public var hoverBackground: KeyTaoThemeColor
        public var pressedBackground: KeyTaoThemeColor
        public var pressedForeground: KeyTaoThemeColor
        public var selectedBackground: KeyTaoThemeColor
        public var foreground: KeyTaoThemeColor
        public var selectedForeground: KeyTaoThemeColor
        public var labelColor: KeyTaoThemeColor
        public var selectedLabelColor: KeyTaoThemeColor
        public var commentColor: KeyTaoThemeColor
        public var selectedCommentColor: KeyTaoThemeColor
        public var borderColor: KeyTaoThemeColor
        public var selectedBorderColor: KeyTaoThemeColor
        public var borderWidth: CGFloat
        public var cornerRadius: CGFloat
        public var paddingX: CGFloat
        public var paddingY: CGFloat
        public var inlineGap: CGFloat
        public var minHeight: CGFloat
        public var maxWidth: CGFloat
        public var separatorVisible: Bool
        public var separatorColor: KeyTaoThemeColor
        public var labelSuffix: String
    }

    public struct Navigation: Codable {
        public var foreground: KeyTaoThemeColor
        public var disabledForeground: KeyTaoThemeColor
        public var hoverBackground: KeyTaoThemeColor
        public var buttonSize: CGFloat
        public var cornerRadius: CGFloat
    }

    public struct ModeHint: Codable {
        public var background: KeyTaoThemeColor
        public var foreground: KeyTaoThemeColor
        public var fontSize: CGFloat
        public var width: CGFloat
        public var height: CGFloat
        public var cornerRadius: CGFloat
        public var duration: TimeInterval
        public var shadow: Bool
        public var chineseText: String
        public var englishText: String
    }

    public struct KeyStyle: Codable {
        public var background: KeyTaoThemeColor
        public var foreground: KeyTaoThemeColor
        public var hintForeground: KeyTaoThemeColor
        public var pressedBackground: KeyTaoThemeColor
        public var pressedForeground: KeyTaoThemeColor
        public var borderColor: KeyTaoThemeColor
        public var borderWidth: CGFloat
        public var cornerRadius: CGFloat
        public var shadowColor: KeyTaoThemeColor
        public var shadowOffsetX: CGFloat?
        public var shadowOffsetY: CGFloat
        public var shadowBlur: CGFloat?
        public var pressedShadowColor: KeyTaoThemeColor?
        public var highlightColor: KeyTaoThemeColor?
        public var highlightOffsetX: CGFloat?
        public var highlightOffsetY: CGFloat?
        public var highlightBlur: CGFloat?
        public var fontScale: CGFloat
        public var hintFontScale: CGFloat
        public var fontWeight: KeyTaoThemeFontWeight
        public var swipeHintForeground: KeyTaoThemeColor
        public var swipeHintVisible: Bool
        public var pressEffect: String?
        public var pressOverlay: String?
        public var pressNeighbors: String?
        public var pressDuration: CGFloat?
        public var pressEffectColor: KeyTaoThemeColor?
        public var backgroundGradient: [KeyTaoThemeColor]?
        public var backgroundGradientAngle: CGFloat?

        var hasPressFx: Bool {
            pressEffect != nil || pressOverlay != nil || pressNeighbors != nil || pressDuration != nil
        }

        var pressFx: KeyTaoIOSPressFx? {
            guard hasPressFx else { return nil }
            return KeyTaoIOSPressFx(
                effect: pressEffect, overlay: pressOverlay, neighbors: pressNeighbors,
                duration: pressDuration, color: pressEffectColor?.pressFxColor
            )
        }

        func applying(_ overlay: KeyStyleOverride?) -> KeyStyle {
            guard let overlay else { return self }
            var style = self
            style.background = overlay.background ?? background
            style.foreground = overlay.foreground ?? foreground
            style.hintForeground = overlay.hintForeground ?? hintForeground
            style.pressedBackground = overlay.pressedBackground ?? pressedBackground
            style.pressedForeground = overlay.pressedForeground ?? pressedForeground
            style.borderColor = overlay.borderColor ?? borderColor
            style.borderWidth = overlay.borderWidth ?? borderWidth
            style.cornerRadius = overlay.cornerRadius ?? cornerRadius
            style.shadowColor = overlay.shadowColor ?? shadowColor
            style.shadowOffsetX = overlay.shadowOffsetX ?? shadowOffsetX
            style.shadowOffsetY = overlay.shadowOffsetY ?? shadowOffsetY
            style.shadowBlur = overlay.shadowBlur ?? shadowBlur
            style.pressedShadowColor = overlay.pressedShadowColor ?? pressedShadowColor
            style.highlightColor = overlay.highlightColor ?? highlightColor
            style.highlightOffsetX = overlay.highlightOffsetX ?? highlightOffsetX
            style.highlightOffsetY = overlay.highlightOffsetY ?? highlightOffsetY
            style.highlightBlur = overlay.highlightBlur ?? highlightBlur
            style.fontScale = overlay.fontScale ?? fontScale
            style.hintFontScale = overlay.hintFontScale ?? hintFontScale
            style.fontWeight = overlay.fontWeight ?? fontWeight
            style.pressEffect = overlay.pressEffect ?? pressEffect
            style.pressOverlay = overlay.pressOverlay ?? pressOverlay
            style.pressNeighbors = overlay.pressNeighbors ?? pressNeighbors
            style.pressDuration = overlay.pressDuration ?? pressDuration
            style.pressEffectColor = overlay.pressEffectColor ?? pressEffectColor
            style.backgroundGradient = overlay.backgroundGradient ?? backgroundGradient
            style.backgroundGradientAngle = overlay.backgroundGradientAngle ?? backgroundGradientAngle
            return style
        }

        func applying(groupStyle: KeyTaoKeyGroupStyle?, backgroundOpacity: CGFloat) -> KeyStyle {
            guard let groupStyle else { return self }
            var style = self
            if let hex = groupStyle.background, var color = KeyTaoThemeColor.from(hex: hex) {
                color.alpha = Int((CGFloat(color.alpha) * backgroundOpacity).rounded())
                style.background = color
                style.backgroundGradient = nil
                style.backgroundGradientAngle = nil
            }
            if let hex = groupStyle.foreground, let color = KeyTaoThemeColor.from(hex: hex) {
                style.foreground = color
            }
            if let hex = groupStyle.hintForeground, let color = KeyTaoThemeColor.from(hex: hex) {
                style.hintForeground = color
            }
            if let hex = groupStyle.borderColor, let color = KeyTaoThemeColor.from(hex: hex) {
                style.borderColor = color
                if style.borderWidth <= 0 {
                    style.borderWidth = 1
                }
            }
            return style
        }
    }

    public struct KeyStyleOverride: Codable {
        public var background: KeyTaoThemeColor?
        public var foreground: KeyTaoThemeColor?
        public var hintForeground: KeyTaoThemeColor?
        public var pressedBackground: KeyTaoThemeColor?
        public var pressedForeground: KeyTaoThemeColor?
        public var borderColor: KeyTaoThemeColor?
        public var borderWidth: CGFloat?
        public var cornerRadius: CGFloat?
        public var shadowColor: KeyTaoThemeColor?
        public var shadowOffsetX: CGFloat?
        public var shadowOffsetY: CGFloat?
        public var shadowBlur: CGFloat?
        public var pressedShadowColor: KeyTaoThemeColor?
        public var highlightColor: KeyTaoThemeColor?
        public var highlightOffsetX: CGFloat?
        public var highlightOffsetY: CGFloat?
        public var highlightBlur: CGFloat?
        public var fontScale: CGFloat?
        public var hintFontScale: CGFloat?
        public var fontWeight: KeyTaoThemeFontWeight?
        public var softBackground: KeyTaoThemeColor?
        public var pressEffect: String?
        public var pressOverlay: String?
        public var pressNeighbors: String?
        public var pressDuration: CGFloat?
        public var pressEffectColor: KeyTaoThemeColor?
        public var backgroundGradient: [KeyTaoThemeColor]?
        public var backgroundGradientAngle: CGFloat?

        var hasPressFx: Bool {
            pressEffect != nil || pressOverlay != nil || pressNeighbors != nil || pressDuration != nil
        }
    }

    public struct ShadowLayer: Codable {
        public var color: KeyTaoThemeColor
        public var offsetY: CGFloat
        public var blurRadius: CGFloat
    }

    public struct Mobile: Codable {
        public struct Keyboard: Codable {
            /// The bubble above a pressed key. Without a width or height, or with 0, it follows the key.
            public struct Bubble: Codable {
                public var background: KeyTaoThemeColor
                public var backgroundGradient: [KeyTaoThemeColor]?
                public var backgroundGradientAngle: CGFloat?
                public var foreground: KeyTaoThemeColor
                public var borderColor: KeyTaoThemeColor
                public var cornerRadius: CGFloat
                public var shadowLayers: [ShadowLayer]?
                public var width: CGFloat?
                public var height: CGFloat?
                public var gap: CGFloat
                public var fontSize: CGFloat
            }

            public struct Toolbar: Codable {
                public var background: KeyTaoThemeColor
                public var foreground: KeyTaoThemeColor
                public var selectedForeground: KeyTaoThemeColor
                public var buttonBackground: KeyTaoThemeColor
                public var buttonBorderColor: KeyTaoThemeColor
                public var activeBackground: KeyTaoThemeColor
                public var selectedBackground: KeyTaoThemeColor
                public var pressedBackground: KeyTaoThemeColor
                public var activeBorderColor: KeyTaoThemeColor
                public var buttonBorderWidth: CGFloat
                public var buttonCornerRadius: CGFloat
            }

            public struct Floating: Codable {
                public var borderColor: KeyTaoThemeColor
                public var shadowColor: KeyTaoThemeColor
            }

            public struct Motion: Codable {
                public var keyPressDuration: CGFloat?
                public var panelTransitionDuration: CGFloat?
                public var tabSwitchDuration: CGFloat?
                public var popupEnterDuration: CGFloat?
            }

            public var background: KeyTaoThemeColor
            public var backgroundImage: String?
            public var backgroundGradient: [KeyTaoThemeColor]?
            public var backgroundGradientAngle: CGFloat?
            public var backgroundOpacity: CGFloat?
            public var pageBackground: KeyTaoThemeColor
            public var key: KeyStyle
            public var functionCommands: [String]?
            public var keyTypes: [String: KeyStyleOverride]
            public var keyClasses: [String: KeyStyleOverride]
            public var keyStates: [String: KeyStyleOverride]
            public var toolbar: Toolbar
            public var floating: Floating
            public var motion: Motion?
            public var keyRows: [String: KeyStyleOverride]?
            public var keyIds: [String: KeyStyleOverride]?
            public var backgroundTexture: String?
            public var backgroundTextureColor: KeyTaoThemeColor?
            public var backgroundTextureScale: CGFloat?
            public var keyInsetX: CGFloat?
            public var keyInsetY: CGFloat?
            public var enterIcon: Bool?
            public var bubble: Bubble?

            private static let defaultFunctionCommands: Set<String> = [
                "mode", "keyboardMode", "space", "enter", "backspace",
                "reset", "keyboardPicker", "nextInputMethod",
            ]

            public func isFunctionCommand(_ command: String) -> Bool {
                if let functionCommands {
                    return functionCommands.contains(command)
                }
                return Self.defaultFunctionCommands.contains(command)
            }

            public var resolvedKeyPressDuration: TimeInterval {
                guard let ms = motion?.keyPressDuration, ms.isFinite else { return KeyTaoMotion.keyPressDuration }
                return TimeInterval(min(max(ms, 0), 250)) / 1_000
            }

            public var resolvedPanelTransitionDuration: TimeInterval {
                guard let ms = motion?.panelTransitionDuration, ms.isFinite else { return KeyTaoMotion.panelTransitionDuration }
                return TimeInterval(min(max(ms, 0), 500)) / 1_000
            }

            public var resolvedTabSwitchDuration: TimeInterval {
                guard let ms = motion?.tabSwitchDuration, ms.isFinite else { return KeyTaoMotion.tabSwitchDuration }
                return TimeInterval(min(max(ms, 0), 400)) / 1_000
            }

            public var resolvedPopupEnterDuration: TimeInterval {
                guard let ms = motion?.popupEnterDuration, ms.isFinite else { return KeyTaoMotion.popupEnterDuration }
                return TimeInterval(min(max(ms, 0), 350)) / 1_000
            }
        }

        public struct CandidateBar: Codable {
            public var material: String?
            public var background: KeyTaoThemeColor
            public var itemBackground: KeyTaoThemeColor
            public var foreground: KeyTaoThemeColor
            public var selectedForeground: KeyTaoThemeColor
            public var selectedBackground: KeyTaoThemeColor
            public var commentColor: KeyTaoThemeColor
            public var selectedCommentColor: KeyTaoThemeColor
            public var labelColor: KeyTaoThemeColor
            public var selectedLabelColor: KeyTaoThemeColor
            public var borderColor: KeyTaoThemeColor
            public var selectedBorderColor: KeyTaoThemeColor
            public var selectedIndicatorColor: KeyTaoThemeColor?
            public var borderWidth: CGFloat
            public var selectedBorderWidth: CGFloat
            public var cornerRadius: CGFloat
            public var paddingX: CGFloat
            public var inlineGap: CGFloat
            public var fontScale: CGFloat
            public var commentFontSize: CGFloat?
            public var showComment: Bool
            public var commentPosition: String?
            public var preeditForeground: KeyTaoThemeColor
            public var preeditBackground: KeyTaoThemeColor
            public var expandedBackground: KeyTaoThemeColor
            public var selectedBackgroundGradient: [KeyTaoThemeColor]?
            public var selectedBackgroundGradientAngle: CGFloat?
            public var labelSuffix: String?
            public var labelFontSize: CGFloat?
            public var separatorColor: KeyTaoThemeColor?
        }

        public var isDark: Bool
        public var keyboard: Keyboard
        public var candidateBar: CandidateBar
    }

    public var version: Int
    public var ui: Ui
    public var font: Font
    public var panel: Panel
    public var candidate: Candidate
    public var navigation: Navigation
    public var modeHint: ModeHint
    public var mobile: Mobile

    var hasPressFx: Bool {
        let keyboard = mobile.keyboard
        return keyboard.key.hasPressFx
            || keyboard.keyTypes.values.contains(where: \.hasPressFx)
            || keyboard.keyClasses.values.contains(where: \.hasPressFx)
    }

    /// The label of a candidate in the bar. The runtime builds it for the panel of a desktop.
    func candidateLabel(_ label: String) -> String {
        guard let suffix = mobile.candidateBar.labelSuffix else { return label }
        let number = label.hasSuffix(candidate.labelSuffix) ? String(label.dropLast(candidate.labelSuffix.count)) : label
        return number + suffix
    }

    public static let fallback: KeyTaoImeTheme = {
        if let theme = KeyTaoIOSThemeResolver.decode(
            json: KeyTaoIOSThemeResolver.resolveJson(userThemePath: nil, systemColorScheme: .light)
        ) {
            return theme
        }
        let url = KeyTaoIOSBundle.url(forResource: "default-theme-light", withExtension: "json")!
        return try! JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(contentsOf: url))
    }()
}

public enum KeyTaoEffectiveColorScheme: String {
    case light
    case dark
}

enum KeyTaoIOSThemeResolver {
    static func resolveJson(
        userThemePath: String?,
        systemColorScheme: KeyTaoEffectiveColorScheme?
    ) -> String? {
        let ptr: UnsafeMutablePointer<CChar>? = withOptionalCString(userThemePath) { userPtr in
            withOptionalCString(systemColorScheme?.rawValue) { schemePtr in
                keytao_resolve_theme_json_with_system_scheme(nil, userPtr, schemePtr)
            }
        }
        guard let ptr else {
            return nil
        }
        defer { keytao_free_string(ptr) }
        return String(cString: ptr)
    }

    static func decode(json: String?) -> KeyTaoImeTheme? {
        guard let json, let data = json.data(using: .utf8) else {
            return nil
        }
        KeyTaoDecodeCounters.themeDecodes += 1
        return try? JSONDecoder().decode(KeyTaoImeTheme.self, from: data)
    }

    static func resolve(
        userThemePath: String?,
        systemColorScheme: KeyTaoEffectiveColorScheme?
    ) -> KeyTaoImeTheme {
        decode(json: resolveJson(userThemePath: userThemePath, systemColorScheme: systemColorScheme)) ?? .fallback
    }
}

final class KeyTaoIOSImportedFontRegistry {
    static let shared = KeyTaoIOSImportedFontRegistry()

    private struct RequestKey: Equatable {
        let path: String
        let family: String?
        let index: Int
        let directoryStamp: String?

        func matchesLookup(path: String, family: String?, index: Int) -> Bool {
            self.path == path && self.family == family && self.index == index
        }
    }

    private struct KeptFace {
        let descriptor: CTFontDescriptor
        let widthTrait: Double
        let weightTrait: Double
        let weightAxisRange: ClosedRange<Double>?
        let defaultWidthAxis: Double?
    }

    private struct VariationAxes {
        let weightRange: ClosedRange<Double>?
        let defaultWidth: Double?
    }

    private enum State {
        case none
        case active(key: RequestKey, url: URL, faces: [KeptFace])
        case unusable(key: RequestKey)
    }

    private static let weightAxisTag = NSNumber(value: 0x77676874) // 'wght'
    private static let widthAxisTag = NSNumber(value: 0x77647468) // 'wdth'

    private let lock = NSLock()
    private var state: State = .none
    private(set) var registerAttemptCount = 0
    private(set) var descriptorLoadCount = 0

    var registerFontURL: (URL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Bool = { url, error in
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, error)
    }
    var unregisterFontURL: (URL) -> Bool = { url in
        CTFontManagerUnregisterFontsForURL(url as CFURL, .process, nil)
    }
    var createDescriptorsForURL: (URL) -> [CTFontDescriptor]? = { url in
        CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
    }

    /// `stat` of the fonts directory and any font files inside it so in-place
    /// font edits (which do not change directory mtime) are always detected.
    static func directoryMtimeSignature(at path: String) -> String {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            return "missing"
        }
        guard let dir = opendir(path) else {
            return "\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec)"
        }
        defer { closedir(dir) }
        var parts: [String] = ["\(st.st_ino):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec)"]
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            var est = stat()
            if stat(path + "/" + name, &est) == 0 {
                parts.append("\(name):\(est.st_ino):\(est.st_mtimespec.tv_sec).\(est.st_mtimespec.tv_nsec):\(est.st_ctimespec.tv_sec).\(est.st_ctimespec.tv_nsec):\(est.st_size)")
            }
        }
        parts.sort()
        return parts.joined(separator: ";")
    }

    @discardableResult
    func activate(
        family: String? = nil,
        file path: String?,
        index: Int? = nil,
        directoryStamp: String? = nil
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activateLocked(family: family, file: path, index: index, directoryStamp: directoryStamp)
    }

    private func activateLocked(
        family: String?,
        file path: String?,
        index: Int?,
        directoryStamp: String?
    ) -> Bool {
        let normalizedPath = path.flatMap { $0.isEmpty ? nil : $0 }
        let normalizedFamily = Self.normalizeFamily(family)
        let normalizedIndex = max(0, index ?? 0)

        guard let normalizedPath else {
            if case .active(_, let previousURL, _) = state {
                _ = unregisterFontURL(previousURL)
            }
            state = .none
            return true
        }

        let request = RequestKey(
            path: normalizedPath,
            family: normalizedFamily,
            index: normalizedIndex,
            directoryStamp: directoryStamp
        )

        switch state {
        case .active(let currentKey, _, _) where currentKey == request:
            return true
        case .unusable(let failedKey) where failedKey == request:
            return false
        default:
            break
        }

        var reusableRegisteredURL: URL?
        if case .active(let oldKey, let oldURL, _) = state {
            if oldKey.path == normalizedPath && oldKey.directoryStamp == directoryStamp {
                reusableRegisteredURL = oldURL
            } else {
                _ = unregisterFontURL(oldURL)
            }
        }

        let url = reusableRegisteredURL ?? URL(fileURLWithPath: normalizedPath)
        if reusableRegisteredURL == nil {
            registerAttemptCount += 1
            var cfError: Unmanaged<CFError>?
            let registered = registerFontURL(url, &cfError)
            let alreadyRegistered: Bool
            if registered {
                alreadyRegistered = false
            } else if let error = cfError?.takeRetainedValue() {
                alreadyRegistered = CFErrorGetDomain(error) as String == kCTFontManagerErrorDomain as String
                    && CFErrorGetCode(error) == CTFontManagerError.alreadyRegistered.rawValue
            } else {
                alreadyRegistered = false
            }
            guard registered || alreadyRegistered else {
                state = .unusable(key: request)
                return false
            }
        }

        descriptorLoadCount += 1
        guard let allDescriptors = createDescriptorsForURL(url), !allDescriptors.isEmpty else {
            _ = unregisterFontURL(url)
            state = .unusable(key: request)
            return false
        }

        let selectedDescriptors = Self.selectDescriptors(
            allDescriptors,
            url: url,
            targetFamily: normalizedFamily,
            faceIndex: normalizedIndex
        )
        guard !selectedDescriptors.isEmpty else {
            _ = unregisterFontURL(url)
            state = .unusable(key: request)
            return false
        }

        let faces = Self.buildKeptFaces(from: selectedDescriptors)
        state = .active(key: request, url: url, faces: faces)
        KeyTaoIOSTextMetrics.clearCaches()
        return true
    }

    func font(
        family: String? = nil,
        file path: String,
        index: Int?,
        size: CGFloat,
        weight: KeyTaoThemeFontWeight
    ) -> UIFont? {
        let normalizedFamily = Self.normalizeFamily(family)
        let normalizedIndex = max(0, index ?? 0)

        lock.lock()
        let faces: [KeptFace]?
        switch state {
        case .active(let activeKey, _, let kept)
            where activeKey.matchesLookup(path: path, family: normalizedFamily, index: normalizedIndex):
            faces = kept
        case .unusable(let failedKey)
            where failedKey.matchesLookup(path: path, family: normalizedFamily, index: normalizedIndex):
            faces = nil
        default:
            if activateLocked(family: family, file: path, index: index, directoryStamp: nil),
               case .active(_, _, let kept) = state {
                faces = kept
            } else {
                faces = nil
            }
        }
        lock.unlock()

        guard let faces, let chosen = Self.bestFace(in: faces, targetWeight: Double(weight.uiWeight.rawValue)) else {
            return nil
        }

        var descriptor = chosen.descriptor
        if let defaultWidth = chosen.defaultWidthAxis {
            descriptor = CTFontDescriptorCreateCopyWithVariation(
                descriptor,
                Self.widthAxisTag as CFNumber,
                CGFloat(defaultWidth)
            )
        }
        if let range = chosen.weightAxisRange {
            let clamped = min(max(weight.cssWeight, range.lowerBound), range.upperBound)
            descriptor = CTFontDescriptorCreateCopyWithVariation(
                descriptor,
                Self.weightAxisTag as CFNumber,
                CGFloat(clamped)
            )
        }
        return CTFontCreateWithFontDescriptor(descriptor, size, nil) as UIFont
    }

    private static func normalizeFamily(_ family: String?) -> String? {
        guard let trimmed = family?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func selectDescriptors(
        _ descriptors: [CTFontDescriptor],
        url: URL,
        targetFamily: String?,
        faceIndex: Int
    ) -> [CTFontDescriptor] {
        if let targetFamily {
            var englishMatches: [CTFontDescriptor] = []
            var groupOrder: [String] = []
            var groupsByEnglish: [String: [CTFontDescriptor]] = [:]
            var ungrouped: [CTFontDescriptor] = []

            for descriptor in descriptors {
                if let eng = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String {
                    if eng.caseInsensitiveCompare(targetFamily) == .orderedSame {
                        englishMatches.append(descriptor)
                    }
                    if groupsByEnglish[eng] == nil {
                        groupOrder.append(eng)
                        groupsByEnglish[eng] = [descriptor]
                    } else {
                        groupsByEnglish[eng]?.append(descriptor)
                    }
                } else {
                    ungrouped.append(descriptor)
                }
            }
            if !englishMatches.isEmpty {
                return englishMatches
            }

            // Check OS-localized family name once per unique English family group.
            var localizedMatches: [CTFontDescriptor] = []
            for key in groupOrder {
                guard let group = groupsByEnglish[key], let first = group.first else { continue }
                if let loc = CTFontDescriptorCopyLocalizedAttribute(first, kCTFontFamilyNameAttribute, nil) as? String,
                   loc.caseInsensitiveCompare(targetFamily) == .orderedSame {
                    localizedMatches.append(contentsOf: group)
                }
            }
            for descriptor in ungrouped {
                if let loc = CTFontDescriptorCopyLocalizedAttribute(descriptor, kCTFontFamilyNameAttribute, nil) as? String,
                   loc.caseInsensitiveCompare(targetFamily) == .orderedSame {
                    localizedMatches.append(descriptor)
                }
            }
            if !localizedMatches.isEmpty {
                return localizedMatches
            }

            // Check all localized name-table entries (e.g. CJK family name on an English-locale OS).
            var nameTableMatches: [CTFontDescriptor] = []
            for key in groupOrder {
                guard let group = groupsByEnglish[key], let first = group.first else { continue }
                if fontNameTableMatchesFamily(first, targetFamily: targetFamily) {
                    nameTableMatches.append(contentsOf: group)
                }
            }
            for descriptor in ungrouped {
                if fontNameTableMatchesFamily(descriptor, targetFamily: targetFamily) {
                    nameTableMatches.append(descriptor)
                }
            }
            if !nameTableMatches.isEmpty {
                return nameTableMatches
            }
        }

        // Index fallback only when no name matched and CoreText did not expand named instances.
        guard let faceCount = sfntFaceCount(at: url),
              descriptors.count == faceCount,
              faceIndex < descriptors.count else {
            return []
        }
        let chosen = descriptors[faceIndex]
        if let chosenFamily = CTFontDescriptorCopyAttribute(chosen, kCTFontFamilyNameAttribute) as? String {
            let sameFamily = descriptors.filter {
                (CTFontDescriptorCopyAttribute($0, kCTFontFamilyNameAttribute) as? String) == chosenFamily
            }
            if !sameFamily.isEmpty {
                return sameFamily
            }
        }
        return [chosen]
    }

    private static func buildKeptFaces(from descriptors: [CTFontDescriptor]) -> [KeptFace] {
        let upright = descriptors.filter { !isItalic($0) }
        let kept = upright.isEmpty ? descriptors : upright

        var cachedVariableAxes = VariationAxes(weightRange: nil, defaultWidth: nil)
        var probedVariableAxes = false
        var faces: [KeptFace] = []
        faces.reserveCapacity(kept.count)

        for descriptor in kept {
            let (width, weight) = widthAndWeightTraits(descriptor)
            let axes: VariationAxes
            if CTFontDescriptorCopyAttribute(descriptor, kCTFontVariationAttribute) != nil {
                if !probedVariableAxes {
                    cachedVariableAxes = variationAxes(for: descriptor)
                    probedVariableAxes = true
                }
                axes = cachedVariableAxes
            } else {
                axes = variationAxes(for: descriptor)
            }
            faces.append(KeptFace(
                descriptor: descriptor,
                widthTrait: width,
                weightTrait: weight,
                weightAxisRange: axes.weightRange,
                defaultWidthAxis: axes.defaultWidth
            ))
        }
        return faces
    }

    private static func bestFace(in faces: [KeptFace], targetWeight: Double) -> KeptFace? {
        guard var best = faces.first else { return nil }
        var bestWidth = abs(best.widthTrait)
        var bestWeight = abs(best.weightTrait - targetWeight)
        for face in faces.dropFirst() {
            let width = abs(face.widthTrait)
            let weight = abs(face.weightTrait - targetWeight)
            if width + 1e-6 < bestWidth
                || (abs(width - bestWidth) <= 1e-6 && weight + 1e-6 < bestWeight) {
                best = face
                bestWidth = width
                bestWeight = weight
            }
        }
        return best
    }

    private static func widthAndWeightTraits(_ descriptor: CTFontDescriptor) -> (width: Double, weight: Double) {
        guard let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any] else {
            return (0, 0)
        }
        let width = traits[kCTFontWidthTrait] as? Double ?? 0
        let weight = traits[kCTFontWeightTrait] as? Double ?? 0
        return (width, weight)
    }

    private static func isItalic(_ descriptor: CTFontDescriptor) -> Bool {
        guard let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any],
              let symbolic = traits[kCTFontSymbolicTrait] as? UInt32 else {
            return false
        }
        return (symbolic & CTFontSymbolicTraits.traitItalic.rawValue) != 0
    }

    private static func variationAxes(for descriptor: CTFontDescriptor) -> VariationAxes {
        let ctFont = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
        guard let axes = CTFontCopyVariationAxes(ctFont) as? [[CFString: Any]] else {
            return VariationAxes(weightRange: nil, defaultWidth: nil)
        }
        var weightRange: ClosedRange<Double>?
        var defaultWidth: Double?
        for axis in axes {
            guard let id = axis[kCTFontVariationAxisIdentifierKey] as? Int else { continue }
            if id == Self.weightAxisTag.intValue,
               let minValue = axis[kCTFontVariationAxisMinimumValueKey] as? Double,
               let maxValue = axis[kCTFontVariationAxisMaximumValueKey] as? Double,
               minValue <= maxValue {
                weightRange = minValue...maxValue
            } else if id == Self.widthAxisTag.intValue,
                      let defValue = axis[kCTFontVariationAxisDefaultValueKey] as? Double {
                defaultWidth = defValue
            }
        }
        return VariationAxes(weightRange: weightRange, defaultWidth: defaultWidth)
    }

    private static func fontNameTableMatchesFamily(_ descriptor: CTFontDescriptor, targetFamily: String) -> Bool {
        let ctFont = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
        guard let table = CTFontCopyTable(ctFont, CTFontTableTag(kCTFontTableName), []) as Data?,
              table.count >= 6 else {
            return false
        }
        func u16(_ offset: Int) -> Int {
            Int(table[offset]) << 8 | Int(table[offset + 1])
        }
        let count = u16(2)
        let stringOffset = u16(4)
        guard stringOffset <= table.count else { return false }
        for i in 0..<count {
            let rec = 6 + i * 12
            guard rec + 12 <= table.count else { break }
            let nameID = u16(rec + 6)
            guard nameID == 1 || nameID == 16 else { continue }
            let platformID = u16(rec)
            let encodingID = u16(rec + 2)
            let length = u16(rec + 8)
            let offset = u16(rec + 10)
            let start = stringOffset + offset
            guard length > 0, start >= stringOffset, start + length <= table.count else { continue }
            let slice = table[start..<(start + length)]
            let decoded: String?
            if platformID == 0 || platformID == 3 {
                decoded = String(data: slice, encoding: .utf16BigEndian)
            } else if platformID == 1 && encodingID == 0 {
                decoded = String(data: slice, encoding: .macOSRoman)
            } else {
                decoded = nil
            }
            if let name = decoded?.trimmingCharacters(in: .whitespacesAndNewlines),
               name.caseInsensitiveCompare(targetFamily) == .orderedSame {
                return true
            }
        }
        return false
    }

    private static func sfntFaceCount(at url: URL) -> Int? {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var header = [UInt8](repeating: 0, count: 12)
        let count = header.withUnsafeMutableBytes { buf in
            read(fd, buf.baseAddress, buf.count)
        }
        guard count >= 4 else { return nil }
        if header[0] == 0x74, header[1] == 0x74, header[2] == 0x63, header[3] == 0x66 {
            guard count >= 12 else { return nil }
            let faces = (UInt32(header[8]) << 24)
                | (UInt32(header[9]) << 16)
                | (UInt32(header[10]) << 8)
                | UInt32(header[11])
            return faces > 0 ? Int(faces) : nil
        }
        let tag = (UInt32(header[0]) << 24)
            | (UInt32(header[1]) << 16)
            | (UInt32(header[2]) << 8)
            | UInt32(header[3])
        switch tag {
        case 0x00010000, 0x4F54544F, 0x74727565, 0x74797031:
            return 1
        default:
            return nil
        }
    }
}

extension UIFont {
    static func keytaoThemeFont(
        family: String?,
        file: String? = nil,
        index: Int? = nil,
        size: CGFloat,
        weight: KeyTaoThemeFontWeight
    ) -> UIFont {
        if let file, !file.isEmpty {
            return KeyTaoIOSImportedFontRegistry.shared.font(
                family: family,
                file: file,
                index: index,
                size: size,
                weight: weight
            ) ?? .systemFont(ofSize: size, weight: weight.uiWeight)
        }
        if let family, !family.isEmpty {
            let descriptor = UIFontDescriptor(fontAttributes: [
                .family: family,
                .traits: [UIFontDescriptor.TraitKey.weight: weight.uiWeight.rawValue],
            ])
            return UIFont(descriptor: descriptor, size: size)
        }
        return .systemFont(ofSize: size, weight: weight.uiWeight)
    }
}

private extension Int {
    var clampedColor: Int {
        Swift.min(Swift.max(self, 0), 255)
    }
}
