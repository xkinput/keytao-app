import CoreText
import Foundation
import ImageIO
import UIKit
import CKeytaoCore

enum KeyboardBackgroundImage {
    static func file(root: URL, id: String?) -> URL? {
        guard let id else { return nil }
        let bundled = ["ink-mist", "tidal-blue", "dune-light"].contains(id)
        let custom = id.hasPrefix("custom-") && id.utf8.count == 71 &&
            id.utf8.dropFirst(7).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        guard bundled || custom else { return nil }
        return root.appendingPathComponent("theme-backgrounds", isDirectory: true).appendingPathComponent(id + ".png")
    }

    static func decode(_ file: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetType(source) as String? == "public.png" else { return nil }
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

    private struct ActiveFont {
        let path: String
        let url: URL
        let descriptors: [CTFontDescriptor]
        let weightRanges: [Int: ClosedRange<Double>]
    }

    private static let weightAxisTag = NSNumber(value: 0x77676874) // 'wght'

    private let lock = NSLock()
    private var active: ActiveFont?

    @discardableResult
    func activate(file path: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let normalized = path.flatMap { $0.isEmpty ? nil : $0 }
        if active?.path == normalized {
            return true
        }

        if let previous = active {
            CTFontManagerUnregisterFontsForURL(previous.url as CFURL, .process, nil)
            active = nil
        }

        guard let normalized else {
            return true
        }

        let url = URL(fileURLWithPath: normalized)
        var cfError: Unmanaged<CFError>?
        let registered = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &cfError)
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
            return false
        }

        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              !descriptors.isEmpty else {
            if registered {
                CTFontManagerUnregisterFontsForURL(url as CFURL, .process, nil)
            }
            return false
        }

        active = ActiveFont(
            path: normalized,
            url: url,
            descriptors: descriptors,
            weightRanges: Self.variationWeightRanges(for: descriptors)
        )
        return true
    }

    func font(file path: String, index: Int?, size: CGFloat, weight: KeyTaoThemeFontWeight) -> UIFont? {
        lock.lock()
        let cached = active?.path == path ? active : nil
        lock.unlock()

        let descriptors: [CTFontDescriptor]
        let weightRanges: [Int: ClosedRange<Double>]
        if let cached {
            descriptors = cached.descriptors
            weightRanges = cached.weightRanges
        } else {
            let url = URL(fileURLWithPath: path)
            guard let loaded = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
                  !loaded.isEmpty else {
                return nil
            }
            descriptors = loaded
            weightRanges = Self.variationWeightRanges(for: loaded)
        }

        let baseIndex = max(0, index ?? 0)
        guard baseIndex < descriptors.count else {
            return nil
        }

        let selectedIndex = Self.bestFaceIndex(
            in: descriptors,
            baseIndex: baseIndex,
            targetWeight: Double(weight.uiWeight.rawValue)
        )
        var descriptor = descriptors[selectedIndex]
        if let range = weightRanges[selectedIndex] {
            let clamped = min(max(weight.cssWeight, range.lowerBound), range.upperBound)
            descriptor = CTFontDescriptorCreateCopyWithVariation(
                descriptor,
                Self.weightAxisTag as CFNumber,
                CGFloat(clamped)
            )
        }
        return CTFontCreateWithFontDescriptor(descriptor, size, nil) as UIFont
    }

    private static func bestFaceIndex(
        in descriptors: [CTFontDescriptor],
        baseIndex: Int,
        targetWeight: Double
    ) -> Int {
        guard descriptors.count > 1 else { return baseIndex }
        let base = descriptors[baseIndex]
        guard let baseFamily = CTFontDescriptorCopyAttribute(base, kCTFontFamilyNameAttribute) as? String else {
            return baseIndex
        }
        let baseItalic = isItalic(base)
        var bestIndex = baseIndex
        var bestDistance = abs(weightTrait(base) - targetWeight)
        for index in descriptors.indices where index != baseIndex {
            let candidate = descriptors[index]
            guard (CTFontDescriptorCopyAttribute(candidate, kCTFontFamilyNameAttribute) as? String) == baseFamily,
                  isItalic(candidate) == baseItalic else {
                continue
            }
            let distance = abs(weightTrait(candidate) - targetWeight)
            if distance + 1e-6 < bestDistance {
                bestDistance = distance
                bestIndex = index
            }
        }
        return bestIndex
    }

    private static func weightTrait(_ descriptor: CTFontDescriptor) -> Double {
        guard let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any],
              let weight = traits[kCTFontWeightTrait] as? Double else {
            return 0
        }
        return weight
    }

    private static func isItalic(_ descriptor: CTFontDescriptor) -> Bool {
        guard let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any],
              let symbolic = traits[kCTFontSymbolicTrait] as? UInt32 else {
            return false
        }
        return (symbolic & CTFontSymbolicTraits.traitItalic.rawValue) != 0
    }

    private static func variationWeightRanges(for descriptors: [CTFontDescriptor]) -> [Int: ClosedRange<Double>] {
        var ranges: [Int: ClosedRange<Double>] = [:]
        for (index, descriptor) in descriptors.enumerated() {
            let ctFont = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
            guard let axes = CTFontCopyVariationAxes(ctFont) as? [[CFString: Any]] else { continue }
            for axis in axes {
                guard let id = axis[kCTFontVariationAxisIdentifierKey] as? Int,
                      id == Self.weightAxisTag.intValue,
                      let minValue = axis[kCTFontVariationAxisMinimumValueKey] as? Double,
                      let maxValue = axis[kCTFontVariationAxisMaximumValueKey] as? Double,
                      minValue <= maxValue else {
                    continue
                }
                ranges[index] = minValue...maxValue
                break
            }
        }
        return ranges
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
