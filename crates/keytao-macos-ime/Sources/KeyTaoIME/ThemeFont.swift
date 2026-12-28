import Cocoa
import CoreText

enum ThemeFontWeight: String, Codable {
    case ultraLight = "ultralight"
    case thin
    case light
    case regular
    case medium
    case semiBold = "semibold"
    case bold
    case heavy
    case black

    var nsWeight: NSFont.Weight {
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

final class ThemeImportedFontRegistry {
    static let shared = ThemeImportedFontRegistry()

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

    func font(file path: String, index: Int?, size: CGFloat, weight: ThemeFontWeight) -> NSFont? {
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
            targetWeight: Double(weight.nsWeight.rawValue)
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
        return CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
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

extension NSFont {
    static func keytaoThemeFont(
        family: String?,
        file: String? = nil,
        index: Int? = nil,
        size: CGFloat,
        weight: ThemeFontWeight
    ) -> NSFont {
        if let file, !file.isEmpty {
            return ThemeImportedFontRegistry.shared.font(
                file: file,
                index: index,
                size: size,
                weight: weight
            ) ?? .systemFont(ofSize: size, weight: weight.nsWeight)
        }
        return keytaoThemeFontFromFamily(family, size: size, weight: weight.nsWeight)
            ?? .systemFont(ofSize: size, weight: weight.nsWeight)
    }

    static func keytaoThemeFont(
        family: String?,
        file: String? = nil,
        index: Int? = nil,
        size: CGFloat
    ) -> NSFont {
        if let file, !file.isEmpty {
            return ThemeImportedFontRegistry.shared.font(
                file: file,
                index: index,
                size: size,
                weight: .regular
            ) ?? .systemFont(ofSize: size)
        }
        return keytaoThemeFontFromFamily(family, size: size, weight: .regular)
            ?? .systemFont(ofSize: size)
    }

    private static func keytaoThemeFontFromFamily(
        _ family: String?,
        size: CGFloat,
        weight: NSFont.Weight
    ) -> NSFont? {
        guard let family else {
            return nil
        }
        for candidate in family.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !candidate.isEmpty {
            let descriptor = NSFontDescriptor(fontAttributes: [
                .family: candidate,
                .traits: [NSFontDescriptor.TraitKey.weight: weight.rawValue],
            ])
            if let font = NSFont(descriptor: descriptor, size: size) {
                return font
            }
            if let named = NSFont(name: candidate, size: size) {
                if let familyName = named.familyName {
                    let familyDescriptor = NSFontDescriptor(fontAttributes: [
                        .family: familyName,
                        .traits: [NSFontDescriptor.TraitKey.weight: weight.rawValue],
                    ])
                    if let weighted = NSFont(descriptor: familyDescriptor, size: size) {
                        return weighted
                    }
                }
                return named
            }
        }
        return nil
    }
}
