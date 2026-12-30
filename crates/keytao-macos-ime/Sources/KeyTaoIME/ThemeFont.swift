import Cocoa
import CoreText
import Darwin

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

    /// Single `stat` of the fonts directory's modification time; never lists entries.
    static func directoryMtimeSignature(at path: String) -> String {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            return "missing"
        }
        return "\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec)"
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
        return true
    }

    func font(
        family: String? = nil,
        file path: String,
        index: Int?,
        size: CGFloat,
        weight: ThemeFontWeight
    ) -> NSFont? {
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

        guard let faces, let chosen = Self.bestFace(in: faces, targetWeight: Double(weight.nsWeight.rawValue)) else {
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
        return CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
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
                family: family,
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
                family: family,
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

/// Cached glyph-ink vertical metrics measured from real outlines (not font-file
/// hhea/OS2 ascent/descent/lineGap claims). All coordinates are CoreText
/// bottom-up points relative to the alphabetic baseline (`y = 0`):
/// `inkMinY < 0` extends below the baseline, `inkMaxY > 0` extends above.
struct ThemeFontInkMetrics: Equatable {
    static let centerReference = "国"
    static let envelopeReference = "国AgypÉ"

    let pointSize: CGFloat
    /// Ink bounds of `"国"` used to vertically center single-line text.
    let refMinY: CGFloat
    let refMaxY: CGFloat
    /// Full ink envelope of `"国AgypÉ"` covering CJK, ascenders, descenders, and accents.
    let inkMinY: CGFloat
    let inkMaxY: CGFloat

    var refMidY: CGFloat { (refMinY + refMaxY) * 0.5 }
    var inkHeight: CGFloat { max(1, inkMaxY - inkMinY) }

    /// Single-line box height sized from real glyph ink rather than font-file line metrics.
    var lineHeight: CGFloat {
        ceil(max(inkHeight + max(1.5, pointSize * 0.08), pointSize * 1.12))
    }

    /// Multi-line baseline step sized from real glyph ink rather than font-file line metrics.
    var lineAdvance: CGFloat {
        ceil(max(inkHeight + max(3.0, pointSize * 0.20), pointSize * 1.25))
    }

    /// Baseline Y inside a bottom-up box `[0, boxHeight]` that centers `"国"` while
    /// keeping the full `"国AgypÉ"` ink inside `[0, boxHeight]` whenever it fits.
    func centeredBaselineY(inHeight boxHeight: CGFloat) -> CGFloat {
        let ideal = boxHeight * 0.5 - refMidY
        var y = ideal
        let minAllowed = -inkMinY
        let maxAllowed = boxHeight - inkMaxY
        if minAllowed <= maxAllowed {
            y = min(max(y, minAllowed), maxAllowed)
        } else {
            // Box is tighter than inkHeight: keep ink vertically centered as evenly as possible.
            y = boxHeight * 0.5 - (inkMinY + inkMaxY) * 0.5
        }
        return y.rounded()
    }

    /// Minimum height required so that `"国"` stays centered within `<= 6%` and
    /// full `"国AgypÉ"` ink stays inside `[minPad, boxHeight - minPad]`.
    func requiredCenteredHeight(minPad: CGFloat = 1.0) -> CGFloat {
        let maxShift = pointSize * 0.055
        let upper = max(0, inkMaxY - refMidY - maxShift)
        let lower = max(0, refMidY - inkMinY - maxShift)
        let span = max(inkHeight, max(upper, lower) * 2.0)
        return span + minPad * 2.0
    }

    private struct CacheKey: Hashable {
        let postScriptName: String
        let sizeMilli: Int
        let weightRaw: Int
    }

    private struct RetainedFontKey: Hashable {
        let font: NSFont

        func hash(into hasher: inout Hasher) {
            hasher.combine(ObjectIdentifier(font))
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.font === rhs.font
        }
    }

    private static let cacheLock = NSLock()
    private static var cache: [CacheKey: ThemeFontInkMetrics] = [:]
    private static var fastFontCache: [RetainedFontKey: ThemeFontInkMetrics] = [:]
    private static let maxCacheEntries = 512
    private static let maxFastFontEntries = 64

    static func metrics(for font: NSFont) -> ThemeFontInkMetrics {
        let fontKey = RetainedFontKey(font: font)
        cacheLock.lock()
        if let hit = fastFontCache[fontKey] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let ctFont = font as CTFont
        let psName = CTFontCopyPostScriptName(ctFont) as String
        let sizeMilli = Int((font.pointSize * 1000).rounded())
        let traits = CTFontCopyTraits(ctFont) as? [CFString: Any]
        let weightVal = (traits?[kCTFontWeightTrait] as? Double) ?? 0
        let key = CacheKey(
            postScriptName: psName,
            sizeMilli: sizeMilli,
            weightRaw: Int((weightVal * 1000).rounded())
        )

        cacheLock.lock()
        if let hit = cache[key] {
            if fastFontCache.count >= maxFastFontEntries {
                fastFontCache.removeAll(keepingCapacity: true)
            }
            fastFontCache[fontKey] = hit
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let measured = measureUncached(font: font)

        cacheLock.lock()
        if cache.count >= maxCacheEntries {
            cache.removeAll(keepingCapacity: true)
        }
        if fastFontCache.count >= maxFastFontEntries {
            fastFontCache.removeAll(keepingCapacity: true)
        }
        cache[key] = measured
        fastFontCache[fontKey] = measured
        cacheLock.unlock()
        return measured
    }

    private static func measureUncached(font: NSFont) -> ThemeFontInkMetrics {
        let sz = max(1, font.pointSize)
        let refLine = CTLineCreateWithAttributedString(
            NSAttributedString(string: centerReference, attributes: [.font: font])
        )
        let refBounds = CTLineGetBoundsWithOptions(refLine, .useGlyphPathBounds)

        let envLine = CTLineCreateWithAttributedString(
            NSAttributedString(string: envelopeReference, attributes: [.font: font])
        )
        let envBounds = CTLineGetBoundsWithOptions(envLine, .useGlyphPathBounds)

        let refMinY: CGFloat
        let refMaxY: CGFloat
        if refBounds.height > 0 && refBounds.origin.y.isFinite && refBounds.height.isFinite {
            refMinY = refBounds.origin.y
            refMaxY = refBounds.origin.y + refBounds.height
        } else {
            refMinY = -sz * 0.12
            refMaxY = sz * 0.78
        }

        let inkMinY: CGFloat
        let inkMaxY: CGFloat
        if envBounds.height > 0 && envBounds.origin.y.isFinite && envBounds.height.isFinite {
            inkMinY = min(refMinY, envBounds.origin.y)
            inkMaxY = max(refMaxY, envBounds.origin.y + envBounds.height)
        } else {
            inkMinY = min(refMinY, -sz * 0.24)
            inkMaxY = max(refMaxY, sz * 0.92)
        }

        return ThemeFontInkMetrics(
            pointSize: sz,
            refMinY: refMinY,
            refMaxY: refMaxY,
            inkMinY: inkMinY,
            inkMaxY: inkMaxY
        )
    }

    /// Fits `font` into a fixed-height box `[0, boxHeight]` so that full ink
    /// (`"国AgypÉ"`) stays inside `[minPad, boxHeight - minPad]` and `"国"` stays
    /// centered. Leaves `font` untouched whenever it already fits.
    static func fit(
        font: NSFont,
        inHeight boxHeight: CGFloat,
        minPad: CGFloat = 1.5
    ) -> (font: NSFont, metrics: ThemeFontInkMetrics, baselineY: CGFloat) {
        let initial = metrics(for: font)
        guard boxHeight > 0 else {
            return (font, initial, initial.centeredBaselineY(inHeight: boxHeight))
        }
        let needed = initial.requiredCenteredHeight(minPad: minPad)
        if needed <= boxHeight + 0.5 || font.pointSize <= 8.0 {
            return (font, initial, initial.centeredBaselineY(inHeight: boxHeight))
        }
        let avail = max(4.0, boxHeight - minPad * 2.0)
        let ratio = avail / max(1.0, needed - minPad * 2.0)
        var targetSize = max(8.0, floor(font.pointSize * ratio * 2.0) / 2.0)
        var currentFont = CTFontCreateCopyWithAttributes(font as CTFont, targetSize, nil, nil) as NSFont
        var currentMetrics = metrics(for: currentFont)
        while currentMetrics.requiredCenteredHeight(minPad: minPad) > boxHeight + 0.5 && targetSize > 8.0 {
            targetSize = max(8.0, targetSize - 0.5)
            currentFont = CTFontCreateCopyWithAttributes(font as CTFont, targetSize, nil, nil) as NSFont
            currentMetrics = metrics(for: currentFont)
        }
        return (currentFont, currentMetrics, currentMetrics.centeredBaselineY(inHeight: boxHeight))
    }
}

/// Shared CoreText text view that sizes and places single-line and wrapped text
/// purely from cached `ThemeFontInkMetrics`, ignoring arbitrary font-file
/// hhea/OS2 ascent/descent/lineGap values.
final class ThemeInkTextView: NSView {
    enum Alignment {
        case leading
        case center
    }

    private(set) var text: String = ""
    private(set) var attributedText: NSAttributedString = NSAttributedString()
    private(set) var font: NSFont = .systemFont(ofSize: 15)
    private(set) var textColor: NSColor = .labelColor
    private(set) var alignment: Alignment = .leading
    private(set) var strokeColor: NSColor?
    private(set) var strokeWidth: CGFloat = 0
    private(set) var inkMetrics: ThemeFontInkMetrics = ThemeFontInkMetrics.metrics(for: .systemFont(ofSize: 15))
    private(set) var maxWidthForWrapping: CGFloat?
    /// Optional explicit baseline Y in this view's bottom-up bounds (used to
    /// align label, candidate word, and comment on one shared baseline).
    var customBaselineY: CGFloat? {
        didSet {
            if oldValue != customBaselineY { needsDisplay = true }
        }
    }
    /// When true (e.g. navigation chevrons `‹`/`›`), centers the drawn glyph's own
    /// ink bounds horizontally and vertically instead of `"国"`.
    var centersOwnGlyphInk: Bool = false
    /// When true, shrinks the font if `bounds.height` is smaller than ink height.
    var shrinksToFitHeight: Bool = false

    private struct PlainLineCacheKey: Hashable {
        let text: String
        let font: NSFont
        let colorKey: UInt32

        func hash(into hasher: inout Hasher) {
            hasher.combine(text)
            hasher.combine(ObjectIdentifier(font))
            hasher.combine(colorKey)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.colorKey == rhs.colorKey
                && lhs.font === rhs.font
                && lhs.text == rhs.text
        }
    }

    private struct PlainLineEntry {
        let line: CTLine
        let width: CGFloat
        let attributed: NSAttributedString
    }

    // Bounded main-thread cache for shaped single-line CTLine objects (labels,
    // recurring candidates, comments). Prevents repeated CoreText shaping per key.
    private static var plainLineCache: [PlainLineCacheKey: PlainLineEntry] = [:]
    private static let maxPlainLineCacheEntries = 256
    static var plainLineCacheHits: Int = 0
    static var plainLineCacheMisses: Int = 0

    static func clearPlainLineCache() {
        if Thread.isMainThread {
            plainLineCache.removeAll(keepingCapacity: false)
        } else {
            DispatchQueue.main.async {
                plainLineCache.removeAll(keepingCapacity: false)
            }
        }
    }
    private var isPlainText: Bool = true

    private static func colorKey(_ color: NSColor) -> UInt32? {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        let r = UInt32(min(max((srgb.redComponent * 255).rounded(), 0), 255))
        let g = UInt32(min(max((srgb.greenComponent * 255).rounded(), 0), 255))
        let b = UInt32(min(max((srgb.blueComponent * 255).rounded(), 0), 255))
        let a = UInt32(min(max((srgb.alphaComponent * 255).rounded(), 0), 255))
        return (r << 24) | (g << 16) | (b << 8) | a
    }

    private var cachedSingleLine: CTLine?
    private var cachedSingleLineWidth: CGFloat = 0
    private var cachedStrokeLine: CTLine?
    private var cachedWrappedLines: [CTLine] = []
    private(set) var naturalSize: NSSize = .zero

    // Audit metadata for automated ink-containment and centering verification.
    var auditLabel: String = ""
    weak var auditBoxView: NSView?
    var auditCheckCentered: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var isMultiLine: Bool {
        maxWidthForWrapping != nil && cachedWrappedLines.count > 1
    }

    func setPlainText(
        _ string: String,
        font: NSFont,
        color: NSColor,
        alignment: Alignment = .leading,
        strokeColor: NSColor? = nil,
        strokeWidth: CGFloat = 0
    ) {
        let changed = !self.isPlainText
            || self.text != string
            || self.font != font
            || self.textColor != color
            || self.alignment != alignment
            || self.strokeColor != strokeColor
            || self.strokeWidth != strokeWidth
            || self.maxWidthForWrapping != nil
        self.isPlainText = true
        self.text = string
        self.font = font
        self.textColor = color
        self.alignment = alignment
        self.strokeColor = strokeColor
        self.strokeWidth = strokeWidth
        self.maxWidthForWrapping = nil
        if changed {
            self.inkMetrics = ThemeFontInkMetrics.metrics(for: font)
            rebuildPlainLine(string: string, font: font, color: color)
            needsDisplay = true
        }
    }

    private func rebuildPlainLine(string: String, font: NSFont, color: NSColor) {
        cachedSingleLine = nil
        cachedSingleLineWidth = 0
        cachedStrokeLine = nil
        cachedWrappedLines = []

        guard !string.isEmpty else {
            attributedText = NSAttributedString()
            naturalSize = .zero
            return
        }

        let extraStroke = strokeColor != nil ? ceil(strokeWidth * 0.5) : 0
        if strokeColor == nil, Thread.isMainThread, let cKey = Self.colorKey(color) {
            let key = PlainLineCacheKey(text: string, font: font, colorKey: cKey)
            if let hit = Self.plainLineCache[key] {
                Self.plainLineCacheHits += 1
                self.attributedText = hit.attributed
                cachedSingleLine = hit.line
                cachedSingleLineWidth = hit.width
                naturalSize = NSSize(width: ceil(hit.width), height: inkMetrics.lineHeight)
                return
            }
            Self.plainLineCacheMisses += 1
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
            ]
            let attributed = NSAttributedString(string: string, attributes: attrs)
            self.attributedText = attributed
            let line = CTLineCreateWithAttributedString(attributed)
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            if Self.plainLineCache.count >= Self.maxPlainLineCacheEntries {
                Self.plainLineCache.removeAll(keepingCapacity: true)
            }
            Self.plainLineCache[key] = PlainLineEntry(line: line, width: width, attributed: attributed)
            cachedSingleLine = line
            cachedSingleLineWidth = width
            naturalSize = NSSize(width: ceil(width), height: inkMetrics.lineHeight)
            return
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let attributed = NSAttributedString(string: string, attributes: attrs)
        self.attributedText = attributed
        let line = CTLineCreateWithAttributedString(attributed)
        cachedSingleLine = line
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        cachedSingleLineWidth = width
        if let strokeColor, strokeWidth > 0 {
            let strokeAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .strokeColor: strokeColor,
                .strokeWidth: strokeWidth,
            ]
            cachedStrokeLine = CTLineCreateWithAttributedString(
                NSAttributedString(string: text, attributes: strokeAttrs)
            )
        }
        naturalSize = NSSize(
            width: ceil(width) + extraStroke * 2,
            height: inkMetrics.lineHeight + extraStroke * 2
        )
    }

    func setAttributedText(
        _ attributed: NSAttributedString,
        primaryFont: NSFont,
        wrapWidth: CGFloat? = nil,
        alignment: Alignment = .leading
    ) {
        if !self.isPlainText
            && self.font == primaryFont
            && self.alignment == alignment
            && self.strokeColor == nil
            && self.strokeWidth == 0
            && self.maxWidthForWrapping == wrapWidth
            && self.attributedText.isEqual(to: attributed)
        {
            return
        }
        self.isPlainText = false
        self.text = attributed.string
        self.attributedText = attributed
        self.font = primaryFont
        self.alignment = alignment
        self.strokeColor = nil
        self.strokeWidth = 0
        self.maxWidthForWrapping = wrapWidth
        self.inkMetrics = Self.combinedMetrics(for: attributed, fallbackFont: primaryFont)
        rebuildLines()
        needsDisplay = true
    }

    private static func combinedMetrics(
        for attributed: NSAttributedString,
        fallbackFont: NSFont
    ) -> ThemeFontInkMetrics {
        let base = ThemeFontInkMetrics.metrics(for: fallbackFont)
        guard attributed.length > 0 else { return base }
        var inkMinY = base.inkMinY
        var inkMaxY = base.inkMaxY
        attributed.enumerateAttributes(
            in: NSRange(location: 0, length: attributed.length),
            options: []
        ) { attrs, _, _ in
            let runFont = (attrs[.font] as? NSFont) ?? fallbackFont
            let shift = (attrs[.baselineOffset] as? CGFloat) ?? 0
            let m = ThemeFontInkMetrics.metrics(for: runFont)
            inkMinY = min(inkMinY, m.inkMinY + shift)
            inkMaxY = max(inkMaxY, m.inkMaxY + shift)
        }
        return ThemeFontInkMetrics(
            pointSize: base.pointSize,
            refMinY: base.refMinY,
            refMaxY: base.refMaxY,
            inkMinY: inkMinY,
            inkMaxY: inkMaxY
        )
    }

    private func rebuildLines() {
        cachedSingleLine = nil
        cachedSingleLineWidth = 0
        cachedStrokeLine = nil
        cachedWrappedLines = []

        guard attributedText.length > 0 else {
            naturalSize = .zero
            return
        }

        if let wrapWidth = maxWidthForWrapping, wrapWidth > 0 {
            let typesetter = CTTypesetterCreateWithAttributedString(attributedText)
            var start = 0
            let total = attributedText.length
            var maxLineW: CGFloat = 0
            while start < total {
                var count = CTTypesetterSuggestClusterBreak(typesetter, start, Double(wrapWidth))
                if count <= 0 { count = 1 }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
                cachedWrappedLines.append(line)
                let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                maxLineW = max(maxLineW, w)
                start += count
            }
            let lineCount = max(1, cachedWrappedLines.count)
            let h = inkMetrics.lineHeight + CGFloat(lineCount - 1) * inkMetrics.lineAdvance
            naturalSize = NSSize(width: ceil(maxLineW), height: ceil(h))
            return
        }

        let line = CTLineCreateWithAttributedString(attributedText)
        cachedSingleLine = line
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        cachedSingleLineWidth = width
        let extraStroke = strokeColor != nil ? ceil(strokeWidth * 0.5) : 0
        if let strokeColor, strokeWidth > 0 {
            let strokeAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .strokeColor: strokeColor,
                .strokeWidth: strokeWidth,
            ]
            cachedStrokeLine = CTLineCreateWithAttributedString(
                NSAttributedString(string: text, attributes: strokeAttrs)
            )
        }
        naturalSize = NSSize(
            width: ceil(width) + extraStroke * 2,
            height: inkMetrics.lineHeight + extraStroke * 2
        )
    }

    func resolvedDrawBaselineY() -> CGFloat {
        if let custom = customBaselineY {
            return custom
        }
        if centersOwnGlyphInk, let line = cachedSingleLine {
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            if ink.height > 0 && ink.origin.y.isFinite && ink.height.isFinite {
                return (bounds.height * 0.5 - (ink.origin.y + ink.height * 0.5)).rounded()
            }
        }
        if isMultiLine {
            let step = inkMetrics.lineAdvance
            let spanTop = inkMetrics.inkMaxY
            let spanBottom = inkMetrics.inkMinY - CGFloat(cachedWrappedLines.count - 1) * step
            let mid = (spanTop + spanBottom) * 0.5
            return (bounds.height * 0.5 - mid).rounded()
        }
        if shrinksToFitHeight {
            return ThemeFontInkMetrics.fit(font: font, inHeight: bounds.height).baselineY
        }
        return inkMetrics.centeredBaselineY(inHeight: bounds.height)
    }

    func resolvedAuditLines() -> [(font: NSFont, baselineY: CGFloat, inkRect: CGRect)] {
        guard !text.isEmpty else { return [] }
        if isMultiLine {
            let firstBase = resolvedDrawBaselineY()
            let step = inkMetrics.lineAdvance
            return cachedWrappedLines.enumerated().map { idx, line in
                (font, firstBase - CGFloat(idx) * step, CTLineGetBoundsWithOptions(line, .useGlyphPathBounds))
            }
        }
        if shrinksToFitHeight {
            let fitted = ThemeFontInkMetrics.fit(font: font, inHeight: bounds.height)
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: text, attributes: [.font: fitted.font])
            )
            return [(fitted.font, fitted.baselineY, CTLineGetBoundsWithOptions(line, .useGlyphPathBounds))]
        }
        guard let line = cachedSingleLine else { return [] }
        let baseY = resolvedDrawBaselineY()
        var ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        if strokeColor != nil && strokeWidth > 0 {
            let half = font.pointSize * (strokeWidth / 100.0) * 0.5
            ink = ink.insetBy(dx: -half, dy: -half)
        }
        return [(font, baseY, ink)]
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty, !bounds.isEmpty,
              let context = NSGraphicsContext.current?.cgContext else { return }

        context.saveGState()
        context.textMatrix = .identity

        if isMultiLine {
            let firstBaseline = resolvedDrawBaselineY()
            let step = inkMetrics.lineAdvance
            for (idx, line) in cachedWrappedLines.enumerated() {
                let y = firstBaseline - CGFloat(idx) * step
                let drawX: CGFloat
                if alignment == .center {
                    let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                    drawX = ((bounds.width - w) * 0.5).rounded()
                } else {
                    drawX = 0
                }
                context.textPosition = CGPoint(x: drawX, y: y)
                CTLineDraw(line, context)
            }
            context.restoreGState()
            return
        }

        if shrinksToFitHeight {
            let fitted = ThemeFontInkMetrics.fit(font: font, inHeight: bounds.height)
            let attr = NSAttributedString(
                string: text,
                attributes: [.font: fitted.font, .foregroundColor: textColor]
            )
            let line = CTLineCreateWithAttributedString(attr)
            let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let drawX = alignment == .center ? ((bounds.width - w) * 0.5).rounded() : 0
            context.textPosition = CGPoint(x: drawX, y: fitted.baselineY)
            CTLineDraw(line, context)
            context.restoreGState()
            return
        }

        guard let baseLine = cachedSingleLine else {
            context.restoreGState()
            return
        }

        let drawLine: CTLine
        let lineW = cachedSingleLineWidth
        if bounds.width > 1 && lineW > bounds.width + 0.5 && strokeColor == nil {
            let token = CTLineCreateWithAttributedString(
                NSAttributedString(string: "…", attributes: [.font: font, .foregroundColor: textColor])
            )
            drawLine = CTLineCreateTruncatedLine(baseLine, Double(bounds.width), .end, token) ?? baseLine
        } else {
            drawLine = baseLine
        }

        let baselineY = resolvedDrawBaselineY()
        let drawX: CGFloat
        if centersOwnGlyphInk {
            let ink = CTLineGetBoundsWithOptions(drawLine, .useGlyphPathBounds)
            drawX = ((bounds.width - ink.width) * 0.5 - ink.origin.x).rounded()
        } else if alignment == .center {
            let w = drawLine === baseLine ? lineW : CGFloat(CTLineGetTypographicBounds(drawLine, nil, nil, nil))
            drawX = ((bounds.width - w) * 0.5).rounded()
        } else {
            drawX = 0
        }

        if let strokeLine = cachedStrokeLine {
            context.textPosition = CGPoint(x: drawX, y: baselineY)
            CTLineDraw(strokeLine, context)
        }
        context.textPosition = CGPoint(x: drawX, y: baselineY)
        CTLineDraw(drawLine, context)
        context.restoreGState()
    }
}
