import Foundation

struct KeyTaoIOSAppGroup {
    private static let defaultIdentifier = "group.ink.rea.keytao-app"
    private static let keyboardSuffix = ".keyboard"

    static let mainSignedGroups = Bundle.main.executableURL.flatMap { signedGroups(executable: $0) }

    private static let mainPeerSignedGroups: [String]? = {
        let bundle = Bundle.main
        let peerURL = bundle.bundleURL.pathExtension == "appex"
            ? bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            : bundle.builtInPlugInsURL?.appendingPathComponent("KeyTaoKeyboard.appex")
        guard let peerURL, let executable = Bundle(url: peerURL)?.executableURL else { return nil }
        return signedGroups(executable: executable)
    }()

    let identifier: String
    let container: URL

    var userRoot: URL {
        container.appendingPathComponent("keytao", isDirectory: true)
    }

    var predictionAuthFile: URL {
        userRoot.appendingPathComponent("cloud-prediction-auth.json", isDirectory: false)
    }

    var inputHabitsFile: URL {
        userRoot.appendingPathComponent(".keytao-input-habits", isDirectory: false)
    }

    static func excludeInputHabitsFromBackup(at userRoot: URL) {
        // Only this file: the folder also holds the user's words, keyboards and themes.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var fileURL = userRoot.appendingPathComponent(".keytao-input-habits", isDirectory: false)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? fileURL.setResourceValues(values)
        }
    }

    var defaults: UserDefaults? {
        UserDefaults(suiteName: identifier)
    }

    static var testOverride: Self?

    static func resolve(
        bundle: Bundle = .main,
        signedGroups: [String]? = KeyTaoIOSAppGroup.mainSignedGroups,
        peerGroups: [String]? = KeyTaoIOSAppGroup.mainPeerSignedGroups,
        hasUserRoot: (URL) -> Bool = KeyTaoIOSAppGroup.containsUserRoot,
        containerURL: (String) -> URL? = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:)
    ) -> Self? {
        if let testOverride { return testOverride }
        let configured = bundle.object(forInfoDictionaryKey: "KeyTaoAppGroupIdentifier") as? String
        var candidates = [defaultIdentifier]
        if let configured {
            candidates = [configured]
        } else {
            if let bundleID = bundle.bundleIdentifier {
                let appID = bundle.bundleURL.pathExtension == "appex" && bundleID.hasSuffix(keyboardSuffix)
                    ? String(bundleID.dropLast(keyboardSuffix.count))
                    : bundleID
                let groupID = "group." + appID
                if groupID != defaultIdentifier {
                    candidates.append(groupID)
                }
            }
            if let groups = bundle.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
                candidates += groups.filter { $0.hasPrefix(defaultIdentifier + ".") && !candidates.contains($0) }.sorted()
            }
        }

        for identifier in candidates where identifier.hasPrefix("group.") {
            if let container = containerURL(identifier) {
                return Self(identifier: identifier, container: container)
            }
        }
        guard configured == nil, let signedGroups else { return nil }

        let own = Set(signedGroups)
        let shared = peerGroups.map { own.intersection($0) } ?? own
        var firstAccessible: Self?
        for identifier in shared.subtracting(candidates).sorted() where identifier.hasPrefix("group.") {
            guard let container = containerURL(identifier) else { continue }
            let group = Self(identifier: identifier, container: container)
            if hasUserRoot(container) { return group }
            if firstAccessible == nil { firstAccessible = group }
        }
        return firstAccessible
    }

    private static func containsUserRoot(_ container: URL) -> Bool {
        var isDirectory: ObjCBool = false
        let path = container.appendingPathComponent("keytao", isDirectory: true).path
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    static func signedGroups(executable: URL) -> [String]? {
        guard let file = try? FileHandle(forReadingFrom: executable) else { return nil }
        defer { try? file.close() }
        guard let fileSize = try? file.seekToEnd(), let header = read(file, at: 0, count: 8) else { return nil }

        let slice: (start: UInt64, size: UInt64)
        switch header.big32(at: 0) {
        case 0xcafebabe, 0xcafebabf:
            guard let selected = fatSlice(file, header: header, fileSize: fileSize) else { return nil }
            slice = selected
        default:
            slice = (0, fileSize)
        }
        guard let signature = codeSignature(file, start: slice.start, size: slice.size) else { return nil }
        return applicationGroups(in: signature)
    }

    private static func read(_ file: FileHandle, at offset: UInt64, count: Int) -> Data? {
        do {
            try file.seek(toOffset: offset)
            guard let bytes = try file.read(upToCount: count), bytes.count == count else { return nil }
            return bytes
        } catch {
            return nil
        }
    }

    private static func fatSlice(
        _ file: FileHandle, header: Data, fileSize: UInt64
    ) -> (start: UInt64, size: UInt64)? {
        let wide = header.big32(at: 0) == 0xcafebabf
        let entrySize = wide ? 32 : 20
        let count = UInt64(header.big32(at: 4))
        let tableEnd = 8 + count * UInt64(entrySize)
        guard count > 0, tableEnd <= fileSize else { return nil }

        var first: (UInt64, UInt64)?
        var arm64: (UInt64, UInt64)?
        for index in 0..<count {
            let offset = 8 + index * UInt64(entrySize)
            guard let entry = read(file, at: offset, count: entrySize) else { return nil }
            let start = wide ? entry.big64(at: 8) : UInt64(entry.big32(at: 8))
            let size = wide ? entry.big64(at: 16) : UInt64(entry.big32(at: 12))
            guard start >= tableEnd, start <= fileSize, size >= 32, size <= fileSize - start else { return nil }
            if first == nil { first = (start, size) }
            if arm64 == nil, entry.big32(at: 0) == 0x0100000c { arm64 = (start, size) }
        }
        return arm64 ?? first
    }

    private static func codeSignature(_ file: FileHandle, start: UInt64, size: UInt64) -> Data? {
        guard size >= 32, let header = read(file, at: start, count: 32),
              header.little32(at: 0) == 0xfeedfacf else { return nil }
        let count = Int(header.little32(at: 16))
        let commandBytes = Int(header.little32(at: 20))
        let commandsEnd = UInt64(32 + commandBytes)
        guard count > 0, count <= commandBytes / 8, commandBytes <= 1 << 20, commandsEnd <= size,
              let commands = read(file, at: start + 32, count: commandBytes) else { return nil }

        var offset = 0
        var signature: (offset: UInt64, length: Int)?
        for _ in 0..<count {
            guard commandBytes - offset >= 8 else { return nil }
            let command = commands.little32(at: offset)
            let length = Int(commands.little32(at: offset + 4))
            guard length >= 8, length.isMultiple(of: 8), length <= commandBytes - offset else { return nil }
            if command == 0x1d {
                guard length == 16, signature == nil else { return nil }
                let dataOffset = UInt64(commands.little32(at: offset + 8))
                let dataSize = Int(commands.little32(at: offset + 12))
                guard dataOffset >= commandsEnd, dataOffset <= size, dataSize >= 12, dataSize <= 4 << 20,
                      UInt64(dataSize) <= size - dataOffset else { return nil }
                signature = (dataOffset, dataSize)
            }
            offset += length
        }
        guard offset == commandBytes, let signature else { return nil }
        return read(file, at: start + signature.offset, count: signature.length)
    }

    private static func applicationGroups(in signature: Data) -> [String]? {
        guard signature.big32(at: 0) == 0xfade0cc0 else { return nil }
        let length = Int(signature.big32(at: 4))
        let count = Int(signature.big32(at: 8))
        guard length >= 12, length <= signature.count, count > 0, count <= (length - 12) / 8 else { return nil }
        let indicesEnd = 12 + count * 8

        var entitlements: Range<Int>?
        for index in stride(from: 12, to: indicesEnd, by: 8) {
            let offset = Int(signature.big32(at: index + 4))
            guard offset >= indicesEnd, offset <= length - 8 else { return nil }
            let blobLength = Int(signature.big32(at: offset + 4))
            guard blobLength >= 8, blobLength <= length - offset else { return nil }
            if signature.big32(at: index) == 5 {
                guard entitlements == nil, signature.big32(at: offset) == 0xfade7171,
                      blobLength <= 1 << 20 else { return nil }
                entitlements = (offset + 8)..<(offset + blobLength)
            }
        }
        guard let entitlements else { return [] }
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let plist = try? PropertyListSerialization.propertyList(
            from: signature.subdata(in: entitlements), format: &format
        ) as? [String: Any], format == .xml else { return nil }
        guard let groups = plist["com.apple.security.application-groups"] else { return [] }
        return (groups as? [String])?.filter { $0.hasPrefix("group.") }
    }
}

private extension Data {
    func big32(at offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    func big64(at offset: Int) -> UInt64 {
        withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }

    func little32(at offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
}
