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
