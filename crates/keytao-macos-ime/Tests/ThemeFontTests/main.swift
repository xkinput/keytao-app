import Cocoa
import CoreText
import Darwin
import Foundation
import ObjectiveC.runtime

private var stubThemeJSON: String?
private var stubThemeResolveCount = 0

@_cdecl("keytao_resolve_renderer_theme_json_with_system_scheme")
func stubResolveRendererTheme(
    _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    stubThemeResolveCount += 1
    guard let json = stubThemeJSON else { return nil }
    return strdup(json)
}

@_cdecl("keytao_free_string")
func stubFreeString(_ ptr: UnsafeMutablePointer<CChar>?) {
    free(ptr)
}

@_cdecl("keytao_refresh_current_theme")
func stubRefreshTheme(_: UnsafePointer<CChar>?) -> Bool { false }

@_cdecl("keytao_set_theme_paths")
func stubSetThemePaths(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) {}

@_cdecl("keytao_set_system_color_scheme")
func stubSetSystemColorScheme(_: UnsafePointer<CChar>?) {}

private var directoryListingCount = 0

extension FileManager {
    @objc func keytaoTest_contentsOfDirectory(atPath path: String) throws -> [String] {
        directoryListingCount += 1
        return try keytaoTest_contentsOfDirectory(atPath: path)
    }

    @objc func keytaoTest_contentsOfDirectory(
        at url: URL,
        includingPropertiesForKeys keys: [URLResourceKey]?,
        options mask: FileManager.DirectoryEnumerationOptions
    ) throws -> [URL] {
        directoryListingCount += 1
        return try keytaoTest_contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }
}

private func installDirectoryListingCounter() {
    let pairs: [(Selector, Selector)] = [
        (
            #selector(FileManager.contentsOfDirectory(atPath:)),
            #selector(FileManager.keytaoTest_contentsOfDirectory(atPath:))
        ),
        (
            #selector(FileManager.contentsOfDirectory(at:includingPropertiesForKeys:options:)),
            #selector(FileManager.keytaoTest_contentsOfDirectory(at:includingPropertiesForKeys:options:))
        ),
    ]
    for (orig, swiz) in pairs {
        if let m1 = class_getInstanceMethod(FileManager.self, orig),
           let m2 = class_getInstanceMethod(FileManager.self, swiz) {
            method_exchangeImplementations(m1, m2)
        }
    }
}

private func fail(_ message: String, file: StaticString = #file, line: UInt = #line) -> Never {
    fputs("FAIL (\(file):\(line)): \(message)\n", stderr)
    exit(1)
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        fail(message, file: file, line: line)
    }
}

private func fontURL(_ font: NSFont) -> URL? {
    (CTFontCopyAttribute(font as CTFont, kCTFontURLAttribute) as? URL)?.standardizedFileURL
}

private func isFamilyRegistered(_ family: String) -> Bool {
    let descriptor = CTFontDescriptorCreateWithAttributes(
        [kCTFontFamilyNameAttribute: family] as CFDictionary
    )
    let matches = CTFontDescriptorCreateMatchingFontDescriptors(descriptor, nil) as? [CTFontDescriptor]
    return !(matches ?? []).isEmpty
}

private func glyph(for scalar: UnicodeScalar, in font: CTFont) -> CGGlyph {
    var ch = UniChar(scalar.value)
    var g: CGGlyph = 0
    _ = CTFontGetGlyphsForCharacters(font, &ch, &g, 1)
    return g
}

private func sfntChecksum(_ bytes: Data) -> UInt32 {
    var sum: UInt32 = 0
    var i = 0
    while i < bytes.count {
        let b0 = UInt32(bytes[i])
        let b1 = i + 1 < bytes.count ? UInt32(bytes[i + 1]) : 0
        let b2 = i + 2 < bytes.count ? UInt32(bytes[i + 2]) : 0
        let b3 = i + 3 < bytes.count ? UInt32(bytes[i + 3]) : 0
        sum &+= (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
        i += 4
    }
    return sum
}

private func writeU16(_ data: inout Data, at offset: Int, _ value: UInt16) {
    data[offset] = UInt8((value >> 8) & 0xff)
    data[offset + 1] = UInt8(value & 0xff)
}

private func writeU32(_ data: inout Data, at offset: Int, _ value: UInt32) {
    data[offset] = UInt8((value >> 24) & 0xff)
    data[offset + 1] = UInt8((value >> 16) & 0xff)
    data[offset + 2] = UInt8((value >> 8) & 0xff)
    data[offset + 3] = UInt8(value & 0xff)
}

private func makeTestTTF(
    from source: Data,
    family: String,
    localizedChineseFamily: String? = nil,
    subfamily: String = "Regular",
    postScript: String,
    weightClass: UInt16 = 400
) -> Data {
    func u16(_ o: Int) -> UInt16 { UInt16(source[o]) << 8 | UInt16(source[o + 1]) }
    func u32(_ o: Int) -> UInt32 {
        UInt32(source[o]) << 24 | UInt32(source[o + 1]) << 16 | UInt32(source[o + 2]) << 8 | UInt32(source[o + 3])
    }

    let fullName = subfamily == "Regular" ? family : "\(family) \(subfamily)"
    var records: [(UInt16, UInt16, String)] = [
        (1033, 1, family),
        (1033, 2, subfamily),
        (1033, 4, fullName),
        (1033, 6, postScript),
    ]
    if let localizedChineseFamily {
        records.append((2052, 1, localizedChineseFamily))
        records.append((2052, 4, localizedChineseFamily))
    }
    records.sort { ($0.0, $0.1) < ($1.0, $1.1) }

    var nameTable = Data()
    let headerLen = 6 + records.count * 12
    nameTable.append(contentsOf: [
        0, 0,
        UInt8(records.count >> 8), UInt8(records.count & 0xff),
        UInt8(headerLen >> 8), UInt8(headerLen & 0xff),
    ])
    var stringStorage = Data()
    for (langID, nameID, value) in records {
        var utf16 = Data()
        for unit in value.utf16 {
            utf16.append(UInt8(unit >> 8))
            utf16.append(UInt8(unit & 0xff))
        }
        let fields: [UInt16] = [3, 1, langID, nameID, UInt16(utf16.count), UInt16(stringStorage.count)]
        for field in fields {
            nameTable.append(UInt8(field >> 8))
            nameTable.append(UInt8(field & 0xff))
        }
        stringStorage.append(utf16)
    }
    nameTable.append(stringStorage)

    let numTables = Int(u16(4))
    var tables: [(Data, Data)] = []
    for i in 0..<numTables {
        let entryOffset = 12 + i * 16
        let tag = Data(source[entryOffset..<(entryOffset + 4)])
        let tagStr = String(data: tag, encoding: .ascii) ?? ""
        let tOff = Int(u32(entryOffset + 8))
        let tLen = Int(u32(entryOffset + 12))
        if tagStr == "name" {
            tables.append((tag, nameTable))
        } else {
            var content = Data(source[tOff..<(tOff + tLen)])
            if tagStr == "head" {
                writeU32(&content, at: 8, 0)
                if weightClass >= 700 {
                    writeU16(&content, at: 44, (UInt16(content[44]) << 8 | UInt16(content[45])) | 1)
                }
            } else if tagStr == "OS/2", content.count >= 64 {
                writeU16(&content, at: 4, weightClass)
                let fsSelection: UInt16 = weightClass >= 700 ? 0x0020 : 0x0040
                writeU16(&content, at: 62, fsSelection)
            }
            tables.append((tag, content))
        }
    }

    var out = Data(source[0..<12])
    let dirStart = out.count
    out.append(Data(count: numTables * 16))
    var headOffset = 0
    for (i, (tag, content)) in tables.enumerated() {
        while out.count % 4 != 0 { out.append(0) }
        let tOff = out.count
        if String(data: tag, encoding: .ascii) == "head" { headOffset = tOff }
        out.append(content)
        let recOff = dirStart + i * 16
        out.replaceSubrange(recOff..<(recOff + 4), with: tag)
        writeU32(&out, at: recOff + 4, sfntChecksum(content))
        writeU32(&out, at: recOff + 8, UInt32(tOff))
        writeU32(&out, at: recOff + 12, UInt32(content.count))
    }
    while out.count % 4 != 0 { out.append(0) }
    writeU32(&out, at: headOffset + 8, 0xB1B0AFBA &- sfntChecksum(out))
    return out
}

private func makeTestTTC(faces: [Data]) -> Data {
    var out = Data()
    out.append(contentsOf: "ttcf".utf8)
    out.append(contentsOf: [0, 1, 0, 0]) // version 1.0
    var countBytes = Data(count: 4)
    writeU32(&countBytes, at: 0, UInt32(faces.count))
    out.append(countBytes)
    let offsetsStart = out.count
    out.append(Data(count: faces.count * 4))

    var faceOffsets: [Int] = []
    for face in faces {
        while out.count % 4 != 0 { out.append(0) }
        let base = out.count
        faceOffsets.append(base)
        var shifted = face
        let numTables = Int(UInt16(shifted[4]) << 8 | UInt16(shifted[5]))
        for i in 0..<numTables {
            let recOff = 12 + i * 16
            let oldOff = UInt32(shifted[recOff + 8]) << 24
                | UInt32(shifted[recOff + 9]) << 16
                | UInt32(shifted[recOff + 10]) << 8
                | UInt32(shifted[recOff + 11])
            writeU32(&shifted, at: recOff + 8, oldOff + UInt32(base))
        }
        out.append(shifted)
    }
    for (i, off) in faceOffsets.enumerated() {
        writeU32(&out, at: offsetsStart + i * 4, UInt32(off))
    }
    return out
}

installDirectoryListingCounter()

for family in ["PingFang SC", "Songti SC", "Arial", "Menlo"] {
    let regular = NSFont.keytaoThemeFont(family: family, size: 20, weight: .regular)
    let semibold = NSFont.keytaoThemeFont(family: family, size: 20, weight: .semiBold)
    let bold = NSFont.keytaoThemeFont(family: family, size: 20, weight: .bold)

    expect(
        semibold.fontName != regular.fontName,
        "\(family) semibold resolved to regular face \(semibold.fontName)"
    )
    expect(
        bold.fontName != regular.fontName,
        "\(family) bold resolved to regular face \(bold.fontName)"
    )
}

let postScriptBold = NSFont.keytaoThemeFont(family: "Menlo-Regular", size: 20, weight: .bold)
let postScriptRegular = NSFont.keytaoThemeFont(family: "Menlo-Regular", size: 20, weight: .regular)
expect(
    postScriptBold.fontName != postScriptRegular.fontName,
    "PostScript regular name should still resolve bold face within its family, got \(postScriptBold.fontName)"
)

let fallbackBold = NSFont.keytaoThemeFont(family: "NonExistentKeyTaoFont123, Arial", size: 20, weight: .bold)
expect(
    fallbackBold.fontName == "Arial-BoldMT",
    "Comma fallback should pick Arial-BoldMT, got \(fallbackBold.fontName)"
)

let systemBold = NSFont.keytaoThemeFont(family: "NonExistentKeyTaoFont123", size: 20, weight: .bold)
let systemRegular = NSFont.keytaoThemeFont(family: nil, size: 20, weight: .regular)
expect(
    systemBold.fontName != systemRegular.fontName,
    "Missing family should fall back to weighted system font, got \(systemBold.fontName)"
)

// Imported font tests using the repository's bundled free font copied to a temporary directory.
guard let sourceFontPath = ProcessInfo.processInfo.environment["KEYTAO_TEST_FONT_PATH"],
      let sourceFontData = try? Data(contentsOf: URL(fileURLWithPath: sourceFontPath)) else {
    fail("KEYTAO_TEST_FONT_PATH must point to a readable repository font")
}

let tempDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("keytao-macos-font-tests-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
defer {
    ThemeImportedFontRegistry.shared.activate(file: nil)
    _ = chmod(tempDir.appendingPathComponent("fonts").path, 0o755)
    try? FileManager.default.removeItem(at: tempDir)
}

let fontAURL = tempDir.appendingPathComponent("font-a.ttf").standardizedFileURL
let fontBURL = tempDir.appendingPathComponent("font-b.ttf").standardizedFileURL
let localizedURL = tempDir.appendingPathComponent("localized.ttf").standardizedFileURL
let collidingArialURL = tempDir.appendingPathComponent("arial-imported.ttf").standardizedFileURL
let collectionURL = tempDir.appendingPathComponent("collection.ttc").standardizedFileURL
let brokenURL = tempDir.appendingPathComponent("broken.ttf").standardizedFileURL
let missingURL = tempDir.appendingPathComponent("missing.ttf").standardizedFileURL

let fontAData = makeTestTTF(from: sourceFontData, family: "KeyTaoTestA", postScript: "KeyTaoTestA")
let fontBData = makeTestTTF(from: sourceFontData, family: "KeyTaoTestB", postScript: "KeyTaoTestB")
let localizedData = makeTestTTF(
    from: sourceFontData,
    family: "KeyTaoLocEn",
    localizedChineseFamily: "键道测试字体",
    postScript: "KeyTaoLocEn"
)
let collidingArialData = makeTestTTF(from: sourceFontData, family: "Arial", postScript: "ArialMT")
let colRegularData = makeTestTTF(from: sourceFontData, family: "KeyTaoTestCol", subfamily: "Regular", postScript: "KeyTaoTestCol-Regular", weightClass: 400)
let colBoldData = makeTestTTF(from: sourceFontData, family: "KeyTaoTestCol", subfamily: "Bold", postScript: "KeyTaoTestCol-Bold", weightClass: 700)
let collectionData = makeTestTTC(faces: [colRegularData, colBoldData])

try! fontAData.write(to: fontAURL)
try! fontBData.write(to: fontBURL)
try! localizedData.write(to: localizedURL)
try! collidingArialData.write(to: collidingArialURL)
try! collectionData.write(to: collectionURL)
try! Data("not a valid font".utf8).write(to: brokenURL)

let registry = ThemeImportedFontRegistry.shared

// 1. Registered from file is used for the family (and already-registered is success).
expect(!isFamilyRegistered("KeyTaoTestA"), "KeyTaoTestA should not be registered initially")
expect(registry.activate(family: "KeyTaoTestA", file: fontAURL.path, index: 0), "Activating fontA should succeed")
expect(registry.activate(family: "KeyTaoTestA", file: fontAURL.path, index: 0), "Re-activating same fontA should succeed")

let byFamily = NSFont.keytaoThemeFont(family: "KeyTaoTestA", size: 18, weight: .regular)
expect(fontURL(byFamily) == fontAURL, "Family lookup should resolve to fontA, got \(fontURL(byFamily)?.path ?? "nil")")

let byFile = NSFont.keytaoThemeFont(family: "KeyTaoTestA", file: fontAURL.path, index: 0, size: 18, weight: .bold)
expect(fontURL(byFile) == fontAURL, "File lookup with bold on single-face font should keep fontA, got \(fontURL(byFile)?.path ?? "nil")")

// Localized Chinese family name matches even on an English-locale OS.
expect(registry.activate(family: "键道测试字体", file: localizedURL.path, index: 0), "Activating localized font should succeed")
let localizedFont = NSFont.keytaoThemeFont(family: "键道测试字体", file: localizedURL.path, index: 0, size: 18, weight: .regular)
expect(fontURL(localizedFont) == localizedURL, "Localized family name should resolve to localizedURL, got \(fontURL(localizedFont)?.path ?? "nil")")

// 2. Family name that also exists in the system takes the imported file.
expect(registry.activate(family: "Arial", file: collidingArialURL.path, index: 0), "Activating colliding Arial should succeed")
let importedArial = NSFont.keytaoThemeFont(family: "Arial", file: collidingArialURL.path, index: 0, size: 18, weight: .regular)
expect(
    fontURL(importedArial) == collidingArialURL,
    "Colliding system family should use imported file, got \(fontURL(importedArial)?.path ?? "nil")"
)
let importedArialBold = NSFont.keytaoThemeFont(family: "Arial", file: collidingArialURL.path, index: 0, size: 18, weight: .bold)
expect(
    fontURL(importedArialBold) == collidingArialURL,
    "Colliding system family with bold weight should still use imported file, got \(fontURL(importedArialBold)?.path ?? "nil")"
)

// 3. Missing glyph falls back to system font (imported icon/Latin font still renders Chinese).
let zhScalar = UnicodeScalar(0x4E2D)! // '中'
expect(glyph(for: zhScalar, in: importedArial as CTFont) == 0, "Test font should not contain glyph for 中")
let zhFallback = CTFontCreateForString(importedArial as CTFont, "中" as CFString, CFRange(location: 0, length: 1))
expect(glyph(for: zhScalar, in: zhFallback) != 0, "Fallback font should provide a glyph for 中")

// 4. Multi-face static TTC selects matching weight and falls back on out-of-range index when no name matches.
expect(registry.activate(family: "KeyTaoTestCol", file: collectionURL.path, index: 0), "Activating TTC should succeed")
let colRegular = NSFont.keytaoThemeFont(family: "KeyTaoTestCol", file: collectionURL.path, index: 0, size: 18, weight: .regular)
let colBold = NSFont.keytaoThemeFont(family: "KeyTaoTestCol", file: collectionURL.path, index: 0, size: 18, weight: .bold)
expect(colRegular.fontName == "KeyTaoTestCol-Regular", "TTC regular should pick regular face, got \(colRegular.fontName)")
expect(colBold.fontName == "KeyTaoTestCol-Bold", "TTC bold should pick bold face, got \(colBold.fontName)")
let colOutOfRange = NSFont.keytaoThemeFont(family: nil, file: collectionURL.path, index: 99, size: 18, weight: .regular)
expect(colOutOfRange.fontName == NSFont.systemFont(ofSize: 18, weight: .regular).fontName, "Out-of-range index should fall back to system font")

// 5. Variable-font TTC with named instances picks the right family for face index 1 (and falls back on unknown family).
let variableTTCCandidates = [
    "/System/Library/Fonts/CJKSymbolsFallback.ttc",
    "/System/Library/Fonts/ThonburiUI.ttc",
]
if let systemVTTC = variableTTCCandidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
    let vttcCopy = tempDir.appendingPathComponent("variable-collection.ttc").standardizedFileURL
    try! FileManager.default.copyItem(at: URL(fileURLWithPath: systemVTTC), to: vttcCopy)
    let rawDescriptors = (CTFontManagerCreateFontDescriptorsFromURL(vttcCopy as CFURL) as? [CTFontDescriptor]) ?? []
    var orderedFamilies: [String] = []
    for desc in rawDescriptors {
        if let fam = CTFontDescriptorCopyAttribute(desc, kCTFontFamilyNameAttribute) as? String,
           !orderedFamilies.contains(fam) {
            orderedFamilies.append(fam)
        }
    }
    expect(orderedFamilies.count >= 2, "System variable TTC should contain at least 2 families")
    let face0Family = orderedFamilies[0]
    let face1Family = orderedFamilies[1]
    let desc1Family = CTFontDescriptorCopyAttribute(rawDescriptors[1], kCTFontFamilyNameAttribute) as? String
    expect(desc1Family == face0Family, "Descriptor[1] should be a named instance of face 0 (\(face0Family)), got \(desc1Family ?? "nil")")

    expect(registry.activate(family: face1Family, file: vttcCopy.path, index: 1), "Activating variable TTC face 1 should succeed")
    let vttcFont = NSFont.keytaoThemeFont(family: face1Family, file: vttcCopy.path, index: 1, size: 18, weight: .bold)
    let actualFamily = CTFontCopyFamilyName(vttcFont as CTFont) as String
    expect(actualFamily == face1Family, "Variable TTC index 1 should pick \(face1Family), got \(actualFamily)")
    expect(fontURL(vttcFont) == vttcCopy, "Variable TTC font should come from imported file, got \(fontURL(vttcFont)?.path ?? "nil")")

    // Unmatched family on a collection where descriptor count != face count must fall back to system font.
    expect(!registry.activate(family: "NonExistentVTTCFamily", file: vttcCopy.path, index: 1), "Unmatched family on expanded TTC should fail")
    let unmatchedFont = NSFont.keytaoThemeFont(family: "NonExistentVTTCFamily", file: vttcCopy.path, index: 1, size: 18, weight: .regular)
    expect(
        unmatchedFont.fontName == NSFont.systemFont(ofSize: 18, weight: .regular).fontName,
        "Unmatched family on expanded TTC should fall back to system font, got \(unmatchedFont.fontName)"
    )
} else {
    print("SKIP: no system variable-font TTC available for named-instance test")
}

// 5b. Multi-axis variable font with wdth + wght prefers normal width (default wdth) and wanted weight.
let multiAxisCandidates: [(path: String, family: String)] = [
    ("/System/Library/Fonts/ADTNumeric.ttc", ".SF Numeric"),
    ("/System/Library/Fonts/SFNS.ttf", ".SF NS"),
]
if let candidate = multiAxisCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
    let multiAxisCopy = tempDir.appendingPathComponent("multi-axis-\(URL(fileURLWithPath: candidate.path).lastPathComponent)").standardizedFileURL
    try! FileManager.default.copyItem(at: URL(fileURLWithPath: candidate.path), to: multiAxisCopy)
    let wdthTag = NSNumber(value: 0x77647468)
    let wghtTag = NSNumber(value: 0x77676874)
    let rawDescs = (CTFontManagerCreateFontDescriptorsFromURL(multiAxisCopy as CFURL) as? [CTFontDescriptor]) ?? []
    let familyDescs = rawDescs.filter {
        (CTFontDescriptorCopyAttribute($0, kCTFontFamilyNameAttribute) as? String) == candidate.family
    }
    let axes = (familyDescs.first.flatMap { CTFontCopyVariationAxes(CTFontCreateWithFontDescriptor($0, 12, nil)) as? [[CFString: Any]] }) ?? []
    let defaultWdth = axes.first { ($0[kCTFontVariationAxisIdentifierKey] as? Int) == wdthTag.intValue }?[kCTFontVariationAxisDefaultValueKey] as? Double

    if let defaultWdth {
        expect(registry.activate(family: candidate.family, file: multiAxisCopy.path, index: 0), "Activating multi-axis variable font should succeed")
        let regFont = NSFont.keytaoThemeFont(family: candidate.family, file: multiAxisCopy.path, index: 0, size: 18, weight: .regular)
        let regTraits = (CTFontCopyTraits(regFont as CTFont) as? [CFString: Any]) ?? [:]
        let regWidth = regTraits[kCTFontWidthTrait] as? Double ?? 0
        let regVars = (CTFontCopyVariation(regFont as CTFont) as? [NSNumber: Double]) ?? [:]
        expect(fontURL(regFont) == multiAxisCopy, "Multi-axis regular should come from imported file")
        expect(abs(regWidth) < 0.05, "Multi-axis regular should select normal width (~0), got widthTrait=\(regWidth) font=\(regFont.fontName)")
        if let actualWdth = regVars[wdthTag] {
            expect(abs(actualWdth - defaultWdth) < 0.5, "Multi-axis regular wdth should equal default \(defaultWdth), got \(actualWdth)")
        }

        let boldFont = NSFont.keytaoThemeFont(family: candidate.family, file: multiAxisCopy.path, index: 0, size: 18, weight: .bold)
        let boldTraits = (CTFontCopyTraits(boldFont as CTFont) as? [CFString: Any]) ?? [:]
        let boldWidth = boldTraits[kCTFontWidthTrait] as? Double ?? 0
        let boldVars = (CTFontCopyVariation(boldFont as CTFont) as? [NSNumber: Double]) ?? [:]
        expect(fontURL(boldFont) == multiAxisCopy, "Multi-axis bold should come from imported file")
        expect(abs(boldWidth) < 0.05, "Multi-axis bold should keep normal width (~0), got widthTrait=\(boldWidth) font=\(boldFont.fontName)")
        if let actualWdth = boldVars[wdthTag] {
            expect(abs(actualWdth - defaultWdth) < 0.5, "Multi-axis bold wdth should equal default \(defaultWdth), got \(actualWdth)")
        }
        let actualWght = boldVars[wghtTag] ?? 0
        expect(abs(actualWght - 700.0) < 1.0, "Multi-axis bold wght should be 700, got \(actualWght)")
    } else {
        print("SKIP: \(candidate.path) lacks wdth axis for multi-axis width test")
    }
} else {
    print("SKIP: no system multi-axis variable font with wdth axis available")
}

// 6. Switching unregisters the first font.
expect(registry.activate(family: "KeyTaoTestA", file: fontAURL.path, index: 0), "Activating fontA should succeed")
expect(isFamilyRegistered("KeyTaoTestA"), "KeyTaoTestA should be registered after activation")
expect(registry.activate(family: "KeyTaoTestB", file: fontBURL.path, index: 0), "Switching to fontB should succeed")
expect(isFamilyRegistered("KeyTaoTestB"), "KeyTaoTestB should be registered after switch")
expect(!isFamilyRegistered("KeyTaoTestA"), "KeyTaoTestA should be unregistered after switching to fontB")

// Already registered externally is still treated as success.
registry.activate(file: nil)
expect(!isFamilyRegistered("KeyTaoTestB"), "KeyTaoTestB should be unregistered after activating nil")
expect(CTFontManagerRegisterFontsForURL(fontAURL as CFURL, .process, nil), "Pre-registering fontA should succeed")
expect(registry.activate(family: "KeyTaoTestA", file: fontAURL.path, index: 0), "Activating already-registered fontA should succeed")
registry.activate(file: nil)
expect(!isFamilyRegistered("KeyTaoTestA"), "Deactivating should unregister fontA")

// 7. No directory listing and no second parse over 100 key presses / paints (via real ImeThemeManager).
let fontsDir = tempDir.appendingPathComponent("fonts", isDirectory: true)
try! FileManager.default.createDirectory(at: fontsDir, withIntermediateDirectories: true)
let managedFontURL = fontsDir.appendingPathComponent("managed-a.ttf").standardizedFileURL
try! fontAData.write(to: managedFontURL)
let userThemeURL = tempDir.appendingPathComponent("theme.yaml")
try! Data("font:\n  family: KeyTaoTestA\n".utf8).write(to: userThemeURL)

let defaultThemeObj = try! JSONSerialization.jsonObject(
    with: try! JSONEncoder().encode(ImeTheme.default)
) as! [String: Any]
var importedThemeObj = defaultThemeObj
var importedFontObj = importedThemeObj["font"] as! [String: Any]
importedFontObj["family"] = "KeyTaoTestA"
importedFontObj["effectiveFamily"] = "KeyTaoTestA"
importedFontObj["effectiveFile"] = managedFontURL.path
importedFontObj["effectiveIndex"] = 0
importedThemeObj["font"] = importedFontObj
stubThemeJSON = String(data: try! JSONSerialization.data(withJSONObject: importedThemeObj), encoding: .utf8)

// Remove read permission on fonts/ (mode 0311) so any directory listing would fail with EACCES,
// while stat() and adding/removing entries still succeed.
expect(chmod(fontsDir.path, 0o311) == 0, "chmod 0311 on temp fonts dir should succeed")

setenv("KEYTAO_IME_THEME_PATH", userThemeURL.path, 1)
setenv("KEYTAO_IME_SYSTEM_COLOR_SCHEME", "light", 1)
registry.activate(file: nil)
let manager = ImeThemeManager()

directoryListingCount = 0
stubThemeResolveCount = 0
let regBefore100 = registry.registerAttemptCount
let parseBefore100 = registry.descriptorLoadCount

for _ in 0..<100 {
    let activeTheme = manager.theme()
    expect(activeTheme.font.effectiveFile == managedFontURL.path, "ImeTheme should decode effectiveFile")
    expect(activeTheme.font.effectiveIndex == 0, "ImeTheme should decode effectiveIndex")
    let drawn = NSFont.keytaoThemeFont(
        family: activeTheme.font.effectiveFamily,
        file: activeTheme.font.effectiveFile,
        index: activeTheme.font.effectiveIndex,
        size: 18,
        weight: .regular
    )
    expect(fontURL(drawn) == managedFontURL, "100 key-press/paint loop should draw managedFontURL")
}
expect(directoryListingCount == 0, "100 key presses must perform 0 directory listings, got \(directoryListingCount)")
expect(stubThemeResolveCount == 1, "100 key presses must resolve theme once, got \(stubThemeResolveCount)")
expect(registry.registerAttemptCount - regBefore100 == 1, "100 key presses must register once, got \(registry.registerAttemptCount - regBefore100)")
expect(registry.descriptorLoadCount - parseBefore100 == 1, "100 key presses must parse descriptors once, got \(registry.descriptorLoadCount - parseBefore100)")

// Adding a file to fonts/ updates directory mtime and triggers a single reload (still 0 directory listings).
usleep(10_000)
let addedFontURL = fontsDir.appendingPathComponent("managed-b.ttf")
try! fontBData.write(to: addedFontURL)
_ = manager.theme()
expect(directoryListingCount == 0, "Reload after adding font must perform 0 directory listings, got \(directoryListingCount)")
expect(stubThemeResolveCount == 2, "Adding a file to fonts/ must trigger theme reload via dir mtime, got \(stubThemeResolveCount)")

// Absent fonts/ directory returns "missing" with 0 directory listings.
expect(
    ThemeImportedFontRegistry.directoryMtimeSignature(at: tempDir.appendingPathComponent("no-such-fonts").path) == "missing",
    "Absent fonts dir should return missing"
)
expect(directoryListingCount == 0, "Checking absent fonts dir must perform 0 directory listings")

// 8. Broken or missing file is opened once across 100 paints, and unregistered font is never drawn.
registry.activate(file: nil)
let brokenRegBefore = registry.registerAttemptCount
let brokenParseBefore = registry.descriptorLoadCount
expect(!registry.activate(family: "Arial", file: brokenURL.path, index: 0, directoryStamp: "stamp-1"), "Activating broken file should fail")
for _ in 0..<100 {
    let brokenFont = NSFont.keytaoThemeFont(family: "Arial", file: brokenURL.path, index: 0, size: 18, weight: .bold)
    expect(
        brokenFont.fontName == NSFont.systemFont(ofSize: 18, weight: .bold).fontName,
        "Broken file should fall back to system font, got \(brokenFont.fontName)"
    )
}
expect(registry.registerAttemptCount - brokenRegBefore == 1, "Broken file should be attempted once, got \(registry.registerAttemptCount - brokenRegBefore)")
expect(registry.descriptorLoadCount - brokenParseBefore == 0, "Broken file failing registration must never load descriptors, got \(registry.descriptorLoadCount - brokenParseBefore)")
// Re-activating with the same directoryStamp must not touch disk again.
expect(!registry.activate(family: "Arial", file: brokenURL.path, index: 0, directoryStamp: "stamp-1"), "Unusable file stays cached for same stamp")
expect(registry.registerAttemptCount - brokenRegBefore == 1, "Unusable file must not be re-opened before directoryStamp changes")

// Missing file is also attempted once across 100 paints.
let missingRegBefore = registry.registerAttemptCount
let missingParseBefore = registry.descriptorLoadCount
for _ in 0..<100 {
    let missingFont = NSFont.keytaoThemeFont(family: "KeyTaoMissing", file: missingURL.path, index: 0, size: 18, weight: .semiBold)
    expect(
        missingFont.fontName == NSFont.systemFont(ofSize: 18, weight: .semibold).fontName,
        "Missing file should fall back to system font, got \(missingFont.fontName)"
    )
}
expect(registry.registerAttemptCount - missingRegBefore == 1, "Missing file should be attempted once, got \(registry.registerAttemptCount - missingRegBefore)")
expect(registry.descriptorLoadCount - missingParseBefore == 0, "Missing file must not load descriptors")

// Never draw a font whose registration failed, even if the file itself is parseable.
registry.activate(file: nil)
let realRegister = registry.registerFontURL
registry.registerFontURL = { _, _ in false }
let failRegBefore = registry.registerAttemptCount
let failParseBefore = registry.descriptorLoadCount
expect(!registry.activate(family: "KeyTaoTestA", file: fontAURL.path, index: 0, directoryStamp: "stamp-fail"), "Forced registration failure should return false")
for _ in 0..<100 {
    let fallback = NSFont.keytaoThemeFont(family: "KeyTaoTestA", file: fontAURL.path, index: 0, size: 18, weight: .regular)
    expect(fontURL(fallback) != fontAURL, "Must never draw a font whose registration failed")
    expect(
        fallback.fontName == NSFont.systemFont(ofSize: 18, weight: .regular).fontName,
        "Registration failure should draw system font, got \(fallback.fontName)"
    )
}
expect(registry.registerAttemptCount - failRegBefore == 1, "Failed registration should be attempted once")
expect(registry.descriptorLoadCount - failParseBefore == 0, "Failed registration must never parse descriptors")
// Once directoryStamp changes and registration succeeds, the font becomes usable again.
registry.registerFontURL = realRegister
expect(registry.activate(family: "KeyTaoTestA", file: fontAURL.path, index: 0, directoryStamp: "stamp-ok"), "Directory stamp change should retry and succeed")
let recovered = NSFont.keytaoThemeFont(family: "KeyTaoTestA", file: fontAURL.path, index: 0, size: 18, weight: .regular)
expect(fontURL(recovered) == fontAURL, "Recovered font should draw from fontAURL")

// 9. ThemeColor and ThemeGradient render exact sRGB values into an sRGB bitmap without Generic RGB shift.
do {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    func renderBitmap(_ width: Int, _ height: Int, draw: (CGContext) -> Void) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { buf in
            let ctx = CGContext(
                data: buf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            draw(ctx)
        }
        return bytes
    }
    func pixel(_ bytes: [UInt8], width: Int, x: Int, y: Int) -> (Int, Int, Int, Int) {
        let off = (y * width + x) * 4
        return (Int(bytes[off]), Int(bytes[off + 1]), Int(bytes[off + 2]), Int(bytes[off + 3]))
    }
    func expectRgb(_ actual: (Int, Int, Int, Int), _ expected: ThemeColor, _ label: String) {
        let dr = abs(actual.0 - expected.red)
        let dg = abs(actual.1 - expected.green)
        let db = abs(actual.2 - expected.blue)
        expect(
            dr <= 2 && dg <= 2 && db <= 2,
            "\(label): expected sRGB (\(expected.red),\(expected.green),\(expected.blue)) within 2, got (\(actual.0),\(actual.1),\(actual.2))"
        )
    }

    let darkTop = ThemeColor(red: 32, green: 41, blue: 65, alpha: 255)
    let darkBottom = ThemeColor(red: 27, green: 33, blue: 54, alpha: 255)

    // Color spaces must stay explicitly sRGB (reverting to calibrated/device RGB must fail).
    expect(
        darkTop.cgColor.colorSpace?.name == CGColorSpace.sRGB,
        "cgColor must use CGColorSpace.sRGB, got \(String(describing: darkTop.cgColor.colorSpace?.name))"
    )
    expect(
        darkBottom.cgColor.colorSpace?.name == CGColorSpace.sRGB,
        "gradient stop cgColor must use CGColorSpace.sRGB, got \(String(describing: darkBottom.cgColor.colorSpace?.name))"
    )
    expect(
        darkTop.nsColor.colorSpace == .sRGB,
        "nsColor must use NSColorSpace.sRGB, got \(darkTop.nsColor.colorSpace)"
    )

    // Solid panel fill via both cgColor and nsColor.
    let solidCg = renderBitmap(8, 8) { ctx in
        ctx.setFillColor(darkTop.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    }
    expectRgb(pixel(solidCg, width: 8, x: 4, y: 4), darkTop, "solid cgColor")

    let solidNs = renderBitmap(8, 8) { ctx in
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        darkTop.nsColor.setFill()
        NSRect(x: 0, y: 0, width: 8, height: 8).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
    expectRgb(pixel(solidNs, width: 8, x: 4, y: 4), darkTop, "solid nsColor")

    // Vertical gradient (CSS 180deg: top -> bottom; CGContext y points up, bitmap row 0 is top).
    let gradient = ThemeGradient([darkTop, darkBottom], 180)!
    let gradBytes = renderBitmap(8, 64) { ctx in
        gradient.fill(CGRect(x: 0, y: 0, width: 8, height: 64), radius: 0, in: ctx)
    }
    expectRgb(pixel(gradBytes, width: 8, x: 4, y: 0), darkTop, "gradient top stop")
    expectRgb(pixel(gradBytes, width: 8, x: 4, y: 63), darkBottom, "gradient bottom stop")
}

// The tables of these fonts claim nearly all of the line above ("high") or below
// ("low") the baseline; the letters are the same, so the text must sit the same.
do {
    let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KEYTAO_TEST_THEME_FONTS"]!)
    let boxHeight: CGFloat = 30
    let baselines = ["high", "low"].map { name -> CGFloat in
        let url = folder.appendingPathComponent("theme-font-\(name).ttf") as CFURL
        let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url) as! [CTFontDescriptor]
        let font = CTFontCreateWithFontDescriptor(descriptors[0], 20, nil) as NSFont
        return ThemeFontInkMetrics.metrics(for: font).centeredBaselineY(inHeight: boxHeight)
    }
    expect(abs(baselines[0] - baselines[1]) <= 1, "font tables must not move the text: \(baselines)")
    expect(baselines.allSatisfy { $0 > 5 && $0 < boxHeight - 15 }, "text must stay in its box: \(baselines)")
}

// Work-counting checks for key-path caches (non-flaky, zero wall-clock assertions).
do {
    let font = NSFont.systemFont(ofSize: 16, weight: .regular)
    let color = ThemeColor(red: 24, green: 28, blue: 36, alpha: 255).nsColor
    let view = ThemeInkTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))

    // Warm one entry, then repeat 50 times across alternating strings to prove CTLine reuse.
    view.setPlainText("键道", font: font, color: color)
    view.setPlainText("输入法", font: font, color: color)
    let hitsBefore = ThemeInkTextView.plainLineCacheHits
    let missesBefore = ThemeInkTextView.plainLineCacheMisses
    for i in 0..<50 {
        view.setPlainText(i % 2 == 0 ? "键道" : "输入法", font: font, color: color)
    }
    expect(
        ThemeInkTextView.plainLineCacheMisses == missesBefore,
        "Repeated plain text must not reshape CTLine (misses \(ThemeInkTextView.plainLineCacheMisses - missesBefore))"
    )
    expect(
        ThemeInkTextView.plainLineCacheHits == hitsBefore + 50,
        "Repeated plain text must hit plainLineCache 50 times, got \(ThemeInkTextView.plainLineCacheHits - hitsBefore)"
    )

    // Bounded cache: inserting 600 distinct strings must evict/reset without unbounded growth.
    for i in 0..<600 {
        view.setPlainText("cand-\(i)", font: font, color: color)
    }
    // Re-warming after eviction works cleanly.
    let missesAfterBurst = ThemeInkTextView.plainLineCacheMisses
    view.setPlainText("cand-599", font: font, color: color)
    view.setPlainText("cand-598", font: font, color: color)
    expect(
        ThemeInkTextView.plainLineCacheMisses == missesAfterBurst,
        "Recent entries after bounded eviction must remain cached"
    )

    // Proof 6.2 (Small 1): attributedText must stay in sync with text on plainLineCache hit.
    view.setPlainText("甲", font: font, color: color)
    view.setPlainText("乙", font: font, color: color)
    view.setPlainText("甲", font: font, color: color)
    expect(
        view.attributedText.string == "甲",
        "ThemeInkTextView.attributedText must match text on plainLineCache hit (got \(view.attributedText.string))"
    )
    let missesBeforeClear = ThemeInkTextView.plainLineCacheMisses
    ThemeInkTextView.clearPlainLineCache()
    view.setPlainText("乙", font: font, color: color)
    view.setPlainText("甲", font: font, color: color)
    expect(
        ThemeInkTextView.plainLineCacheMisses >= missesBeforeClear + 2,
        "ThemeInkTextView.clearPlainLineCache must evict cached CTLine entries"
    )
}

// Proof 6.1 (M5): ThemeFontInkMetrics fastFontCache must not return stale metrics on NSFont address reuse.
do {
    var seenAddresses = Set<ObjectIdentifier>()
    var staleMetricsReturned = false
    var expectedSize: CGFloat = 0
    var actualSize: CGFloat = 0

    let fontPath = ProcessInfo.processInfo.environment["KEYTAO_TEST_FONT_PATH"] ?? ""
    if !fontPath.isEmpty,
       let descs = CTFontManagerCreateFontDescriptorsFromURL(URL(fileURLWithPath: fontPath) as CFURL) as? [CTFontDescriptor],
       let baseDesc = descs.first {
        for i in 0..<250 {
            autoreleasepool {
                var identity = CGAffineTransform.identity
                let attrs: [CFString: Any] = [
                    kCTFontSizeAttribute: CGFloat(12.0),
                    kCTFontMatrixAttribute: NSValue(bytes: &identity, objCType: "{CGAffineTransform=dddddd}"),
                ]
                let desc = CTFontDescriptorCreateCopyWithAttributes(baseDesc, attrs as CFDictionary)
                let ct = CTFontCreateWithFontDescriptor(desc, 12.0 + CGFloat(i % 3) * 0.001, nil)
                let ns = ct as NSFont
                seenAddresses.insert(ObjectIdentifier(ns))
                _ = ThemeFontInkMetrics.metrics(for: ns)
            }
        }
        for i in 0..<500 {
            autoreleasepool {
                let targetSize: CGFloat = 36.0 + CGFloat(i % 7) * 0.001
                let ct = CTFontCreateWithFontDescriptor(baseDesc, targetSize, nil)
                let ns = ct as NSFont
                let m = ThemeFontInkMetrics.metrics(for: ns)
                if abs(m.pointSize - targetSize) > 1.0 {
                    staleMetricsReturned = true
                    expectedSize = targetSize
                    actualSize = m.pointSize
                }
            }
            if staleMetricsReturned { break }
        }
    }
    expect(
        !staleMetricsReturned,
        "ThemeFontInkMetrics fast cache returned stale pointSize=\(actualSize) for \(expectedSize)pt NSFont"
    )
}

print("ThemeFontTests passed")
