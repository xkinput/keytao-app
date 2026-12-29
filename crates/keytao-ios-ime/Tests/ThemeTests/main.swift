import CoreText
import Darwin
import Foundation
import ObjectiveC.runtime
import UIKit

/// Stands in for the Rust resolver and finds nothing, so the bundled theme has to do.
@_cdecl("keytao_resolve_theme_json_with_system_scheme")
func resolveNothing(
    _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? { nil }

@_cdecl("keytao_resolve_keyboard_json")
func resolveNoKeyboard(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? { nil }

@_cdecl("keytao_free_string")
func freeString(_: UnsafeMutablePointer<CChar>?) {}

private var directoryListingCount = 0

extension FileManager {
    @objc func keytaoIOSTest_contentsOfDirectory(atPath path: String) throws -> [String] {
        directoryListingCount += 1
        return try keytaoIOSTest_contentsOfDirectory(atPath: path)
    }

    @objc func keytaoIOSTest_contentsOfDirectory(
        at url: URL,
        includingPropertiesForKeys keys: [URLResourceKey]?,
        options mask: FileManager.DirectoryEnumerationOptions
    ) throws -> [URL] {
        directoryListingCount += 1
        return try keytaoIOSTest_contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }
}

private func installDirectoryListingCounter() {
    let pairs: [(Selector, Selector)] = [
        (
            #selector(FileManager.contentsOfDirectory(atPath:)),
            #selector(FileManager.keytaoIOSTest_contentsOfDirectory(atPath:))
        ),
        (
            #selector(FileManager.contentsOfDirectory(at:includingPropertiesForKeys:options:)),
            #selector(FileManager.keytaoIOSTest_contentsOfDirectory(at:includingPropertiesForKeys:options:))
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

private func fontURL(_ font: UIFont) -> URL? {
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
    out.append(contentsOf: [0, 1, 0, 0])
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

// Every start of the keyboard reads this one. A field that it lacks ends the process here.
precondition(KeyTaoImeTheme.fallback.mobile.candidateBar.material == "liquid")
expect(!KeyTaoImeTheme.fallback.mobile.isDark, "Bundled iOS fallback must be liquid-glass light")
expect(KeyTaoImeTheme.fallback.font.effectiveFile == nil, "Bundled fallback should not have effectiveFile")
expect(KeyTaoImeTheme.fallback.font.effectiveIndex == nil, "Bundled fallback should not have effectiveIndex")

for path in CommandLine.arguments.dropFirst() {
    do {
        let decoded = try JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        expect(decoded.font.effectiveFile == nil, "\(path) should not have effectiveFile")
        let kb = decoded.mobile.keyboard
        expect(kb.functionCommands?.contains("reset") == true, "\(path) functionCommands should include reset")
        expect(kb.functionCommands?.contains("keyboardPicker") == true, "\(path) functionCommands should include keyboardPicker")
        expect(kb.functionCommands?.contains("nextInputMethod") == true, "\(path) functionCommands should include nextInputMethod")
        for cmd in ["mode", "keyboardMode", "space", "enter", "backspace", "reset", "keyboardPicker", "nextInputMethod"] {
            expect(kb.isFunctionCommand(cmd), "\(path) should classify \(cmd) as function")
        }
        for cmd in ["input", "directInput", "rimeInput", "shift", "unknown"] {
            expect(!kb.isFunctionCommand(cmd), "\(path) should classify \(cmd) as non-function")
        }
    } catch {
        print("FAIL: \(path): \(error)")
        exit(1)
    }
}

// Decode optional effectiveFile & effectiveIndex from JSON.
let baseJSON = try! JSONSerialization.jsonObject(
    with: try! JSONEncoder().encode(KeyTaoImeTheme.fallback)
) as! [String: Any]
var withImported = baseJSON
var fontObj = withImported["font"] as! [String: Any]
fontObj["effectiveFamily"] = "KeyTaoTestA"
fontObj["effectiveFile"] = "/tmp/fake-imported.ttc"
fontObj["effectiveIndex"] = 2
withImported["font"] = fontObj
let decodedImported = try! JSONDecoder().decode(
    KeyTaoImeTheme.self,
    from: try! JSONSerialization.data(withJSONObject: withImported)
)
expect(decodedImported.font.effectiveFile == "/tmp/fake-imported.ttc", "effectiveFile should decode")
expect(decodedImported.font.effectiveIndex == 2, "effectiveIndex should decode")

// Imported font tests using the repository's bundled free font copied to a temporary directory.
guard let sourceFontPath = ProcessInfo.processInfo.environment["KEYTAO_TEST_FONT_PATH"],
      let sourceFontData = try? Data(contentsOf: URL(fileURLWithPath: sourceFontPath)) else {
    fail("KEYTAO_TEST_FONT_PATH must point to a readable repository font")
}

let tempDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("keytao-ios-font-tests-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
defer {
    KeyTaoIOSImportedFontRegistry.shared.activate(file: nil)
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

let registry = KeyTaoIOSImportedFontRegistry.shared

// 1. Registered from file is used for the family (and already-registered is success).
expect(!isFamilyRegistered("KeyTaoTestA"), "KeyTaoTestA should not be registered initially")
expect(registry.activate(family: "KeyTaoTestA", file: fontAURL.path, index: 0), "Activating fontA should succeed")
expect(registry.activate(family: "KeyTaoTestA", file: fontAURL.path, index: 0), "Re-activating same fontA should succeed")

let byFamily = UIFont.keytaoThemeFont(family: "KeyTaoTestA", size: 18, weight: .regular)
expect(fontURL(byFamily) == fontAURL, "Family lookup should resolve to fontA, got \(fontURL(byFamily)?.path ?? "nil")")

let byFile = UIFont.keytaoThemeFont(family: "KeyTaoTestA", file: fontAURL.path, index: 0, size: 18, weight: .bold)
expect(fontURL(byFile) == fontAURL, "File lookup with bold on single-face font should keep fontA, got \(fontURL(byFile)?.path ?? "nil")")

// Localized Chinese family name matches even on an English-locale OS.
expect(registry.activate(family: "键道测试字体", file: localizedURL.path, index: 0), "Activating localized font should succeed")
let localizedFont = UIFont.keytaoThemeFont(family: "键道测试字体", file: localizedURL.path, index: 0, size: 18, weight: .regular)
expect(fontURL(localizedFont) == localizedURL, "Localized family name should resolve to localizedURL, got \(fontURL(localizedFont)?.path ?? "nil")")

// 2. Family name that also exists in the system takes the imported file.
expect(registry.activate(family: "Arial", file: collidingArialURL.path, index: 0), "Activating colliding Arial should succeed")
let importedArial = UIFont.keytaoThemeFont(family: "Arial", file: collidingArialURL.path, index: 0, size: 18, weight: .regular)
expect(
    fontURL(importedArial) == collidingArialURL,
    "Colliding system family should use imported file, got \(fontURL(importedArial)?.path ?? "nil")"
)
let importedArialBold = UIFont.keytaoThemeFont(family: "Arial", file: collidingArialURL.path, index: 0, size: 18, weight: .bold)
expect(
    fontURL(importedArialBold) == collidingArialURL,
    "Colliding system family with bold weight should still use imported file, got \(fontURL(importedArialBold)?.path ?? "nil")"
)

// 3. Missing glyph falls back to system font.
let zhScalar = UnicodeScalar(0x4E2D)! // '中'
expect(glyph(for: zhScalar, in: importedArial as CTFont) == 0, "Test font should not contain glyph for 中")
let zhFallback = CTFontCreateForString(importedArial as CTFont, "中" as CFString, CFRange(location: 0, length: 1))
expect(glyph(for: zhScalar, in: zhFallback) != 0, "Fallback font should provide a glyph for 中")

// 4. Multi-face static TTC selects matching weight and falls back on out-of-range index when no name matches.
expect(registry.activate(family: "KeyTaoTestCol", file: collectionURL.path, index: 0), "Activating TTC should succeed")
let colRegular = UIFont.keytaoThemeFont(family: "KeyTaoTestCol", file: collectionURL.path, index: 0, size: 18, weight: .regular)
let colBold = UIFont.keytaoThemeFont(family: "KeyTaoTestCol", file: collectionURL.path, index: 0, size: 18, weight: .bold)
expect(colRegular.fontName == "KeyTaoTestCol-Regular", "TTC regular should pick regular face, got \(colRegular.fontName)")
expect(colBold.fontName == "KeyTaoTestCol-Bold", "TTC bold should pick bold face, got \(colBold.fontName)")
let colOutOfRange = UIFont.keytaoThemeFont(family: nil, file: collectionURL.path, index: 99, size: 18, weight: .regular)
expect(colOutOfRange.fontName == UIFont.systemFont(ofSize: 18, weight: .regular).fontName, "Out-of-range index should fall back to system font")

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
    let vttcFont = UIFont.keytaoThemeFont(family: face1Family, file: vttcCopy.path, index: 1, size: 18, weight: .bold)
    let actualFamily = CTFontCopyFamilyName(vttcFont as CTFont) as String
    expect(actualFamily == face1Family, "Variable TTC index 1 should pick \(face1Family), got \(actualFamily)")
    expect(fontURL(vttcFont) == vttcCopy, "Variable TTC font should come from imported file, got \(fontURL(vttcFont)?.path ?? "nil")")

    expect(!registry.activate(family: "NonExistentVTTCFamily", file: vttcCopy.path, index: 1), "Unmatched family on expanded TTC should fail")
    let unmatchedFont = UIFont.keytaoThemeFont(family: "NonExistentVTTCFamily", file: vttcCopy.path, index: 1, size: 18, weight: .regular)
    expect(
        unmatchedFont.fontName == UIFont.systemFont(ofSize: 18, weight: .regular).fontName,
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
        let regFont = UIFont.keytaoThemeFont(family: candidate.family, file: multiAxisCopy.path, index: 0, size: 18, weight: .regular)
        let regTraits = (CTFontCopyTraits(regFont as CTFont) as? [CFString: Any]) ?? [:]
        let regWidth = regTraits[kCTFontWidthTrait] as? Double ?? 0
        let regVars = (CTFontCopyVariation(regFont as CTFont) as? [NSNumber: Double]) ?? [:]
        expect(fontURL(regFont) == multiAxisCopy, "Multi-axis regular should come from imported file")
        expect(abs(regWidth) < 0.05, "Multi-axis regular should select normal width (~0), got widthTrait=\(regWidth) font=\(regFont.fontName)")
        if let actualWdth = regVars[wdthTag] {
            expect(abs(actualWdth - defaultWdth) < 0.5, "Multi-axis regular wdth should equal default \(defaultWdth), got \(actualWdth)")
        }

        let boldFont = UIFont.keytaoThemeFont(family: candidate.family, file: multiAxisCopy.path, index: 0, size: 18, weight: .bold)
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

// 7. No directory listing and no second parse over 100 paints / checks.
let fontsDir = tempDir.appendingPathComponent("fonts", isDirectory: true)
try! FileManager.default.createDirectory(at: fontsDir, withIntermediateDirectories: true)
let managedFontURL = fontsDir.appendingPathComponent("managed-a.ttf").standardizedFileURL
try! fontAData.write(to: managedFontURL)
expect(chmod(fontsDir.path, 0o311) == 0, "chmod 0311 on temp fonts dir should succeed")

directoryListingCount = 0
let regBefore100 = registry.registerAttemptCount
let parseBefore100 = registry.descriptorLoadCount
let stampBefore = KeyTaoIOSImportedFontRegistry.directoryMtimeSignature(at: fontsDir.path)
expect(stampBefore != "missing", "Fonts dir stat should succeed even without read permission")
expect(registry.activate(family: "KeyTaoTestA", file: managedFontURL.path, index: 0, directoryStamp: stampBefore), "Activating managed font should succeed")

for _ in 0..<100 {
    let stamp = KeyTaoIOSImportedFontRegistry.directoryMtimeSignature(at: fontsDir.path)
    expect(stamp == stampBefore, "Unchanged fonts dir should keep same mtime stamp")
    expect(registry.activate(family: "KeyTaoTestA", file: managedFontURL.path, index: 0, directoryStamp: stamp), "Re-activating same stamp should stay active")
    let drawn = UIFont.keytaoThemeFont(family: "KeyTaoTestA", file: managedFontURL.path, index: 0, size: 18, weight: .regular)
    expect(fontURL(drawn) == managedFontURL, "100-paint loop should draw managedFontURL")
}
expect(directoryListingCount == 0, "100 paints/checks must perform 0 directory listings, got \(directoryListingCount)")
expect(registry.registerAttemptCount - regBefore100 == 1, "100 paints must register once, got \(registry.registerAttemptCount - regBefore100)")
expect(registry.descriptorLoadCount - parseBefore100 == 1, "100 paints must parse descriptors once, got \(registry.descriptorLoadCount - parseBefore100)")

// Adding a file to fonts/ updates mtime without any directory listing.
usleep(10_000)
try! fontBData.write(to: fontsDir.appendingPathComponent("managed-b.ttf"))
let stampAfterAdd = KeyTaoIOSImportedFontRegistry.directoryMtimeSignature(at: fontsDir.path)
expect(stampAfterAdd != stampBefore && stampAfterAdd != "missing", "Adding a file must change dir mtime stamp")
expect(directoryListingCount == 0, "Checking updated dir mtime must perform 0 directory listings")

expect(
    KeyTaoIOSImportedFontRegistry.directoryMtimeSignature(at: tempDir.appendingPathComponent("no-such-fonts").path) == "missing",
    "Absent fonts dir should return missing"
)
expect(directoryListingCount == 0, "Checking absent fonts dir must perform 0 directory listings")

// 8. Broken or missing file is opened once across 100 paints, and unregistered font is never drawn.
registry.activate(file: nil)
let brokenRegBefore = registry.registerAttemptCount
let brokenParseBefore = registry.descriptorLoadCount
expect(!registry.activate(family: "Arial", file: brokenURL.path, index: 0, directoryStamp: "stamp-1"), "Activating broken file should fail")
for _ in 0..<100 {
    let brokenFont = UIFont.keytaoThemeFont(family: "Arial", file: brokenURL.path, index: 0, size: 18, weight: .bold)
    expect(
        brokenFont.fontName == UIFont.systemFont(ofSize: 18, weight: .bold).fontName,
        "Broken file should fall back to system font, got \(brokenFont.fontName)"
    )
}
expect(registry.registerAttemptCount - brokenRegBefore == 1, "Broken file should be attempted once, got \(registry.registerAttemptCount - brokenRegBefore)")
expect(registry.descriptorLoadCount - brokenParseBefore == 0, "Broken file failing registration must never load descriptors")
expect(!registry.activate(family: "Arial", file: brokenURL.path, index: 0, directoryStamp: "stamp-1"), "Unusable file stays cached for same stamp")
expect(registry.registerAttemptCount - brokenRegBefore == 1, "Unusable file must not be re-opened before directoryStamp changes")

let missingRegBefore = registry.registerAttemptCount
let missingParseBefore = registry.descriptorLoadCount
for _ in 0..<100 {
    let missingFont = UIFont.keytaoThemeFont(family: "KeyTaoMissing", file: missingURL.path, index: 0, size: 18, weight: .semiBold)
    expect(
        missingFont.fontName == UIFont.systemFont(ofSize: 18, weight: .semibold).fontName,
        "Missing file should fall back to system font, got \(missingFont.fontName)"
    )
}
expect(registry.registerAttemptCount - missingRegBefore == 1, "Missing file should be attempted once")
expect(registry.descriptorLoadCount - missingParseBefore == 0, "Missing file must not load descriptors")

registry.activate(file: nil)
let realRegister = registry.registerFontURL
registry.registerFontURL = { _, _ in false }
let failRegBefore = registry.registerAttemptCount
let failParseBefore = registry.descriptorLoadCount
expect(!registry.activate(family: "KeyTaoTestA", file: fontAURL.path, index: 0, directoryStamp: "stamp-fail"), "Forced registration failure should return false")
for _ in 0..<100 {
    let fallback = UIFont.keytaoThemeFont(family: "KeyTaoTestA", file: fontAURL.path, index: 0, size: 18, weight: .regular)
    expect(fontURL(fallback) != fontAURL, "Must never draw a font whose registration failed")
    expect(
        fallback.fontName == UIFont.systemFont(ofSize: 18, weight: .regular).fontName,
        "Registration failure should draw system font, got \(fallback.fontName)"
    )
}
expect(registry.registerAttemptCount - failRegBefore == 1, "Failed registration should be attempted once")
expect(registry.descriptorLoadCount - failParseBefore == 0, "Failed registration must never parse descriptors")
registry.registerFontURL = realRegister
expect(registry.activate(family: "KeyTaoTestA", file: fontAURL.path, index: 0, directoryStamp: "stamp-ok"), "Directory stamp change should retry and succeed")
let recovered = UIFont.keytaoThemeFont(family: "KeyTaoTestA", file: fontAURL.path, index: 0, size: 18, weight: .regular)
expect(fontURL(recovered) == fontAURL, "Recovered font should draw from fontAURL")

// 9. Bundled picture IDs: 12 new built-ins, 3 retired built-ins, and custom-<64 hex>.
do {
    let root = tempDir
    let validBuiltins = [
        "ridge-day", "ridge-day-panel", "ridge-night", "ridge-night-panel",
        "sky-day", "sky-day-panel", "sky-night", "sky-night-panel",
        "leaves-day", "leaves-day-panel", "leaves-night", "leaves-night-panel",
        "ink-mist", "tidal-blue", "dune-light",
    ]
    for id in validBuiltins {
        let url = KeyboardBackgroundImage.file(root: root, id: id)
        expect(url?.lastPathComponent == "\(id).png", "bundled background id '\(id)' must be accepted")
    }
    let customId = "custom-" + String(repeating: "a1b2c3d4", count: 8)
    expect(
        KeyboardBackgroundImage.file(root: root, id: customId)?.lastPathComponent == "\(customId).png",
        "custom 64-hex background id must be accepted"
    )
    for bad in ["", "ridge", "ridge-day-extra", "../ridge-day", "custom-1234", "custom-" + String(repeating: "A", count: 64)] {
        expect(KeyboardBackgroundImage.file(root: root, id: bad) == nil, "invalid background id '\(bad)' must be rejected")
    }
}

// 10. Ink-based text metrics & placement: extreme font tables never clip or shift off center,
//     metrics are cached per font+size, and icon font keeps legacy placement.
do {
    func patchVerticalMetrics(_ source: Data, ascEm: Double?, descEm: Double?, gapEm: Double?) -> Data {
        func u16(_ d: Data, _ o: Int) -> UInt16 { UInt16(d[o]) << 8 | UInt16(d[o + 1]) }
        func u32(_ d: Data, _ o: Int) -> UInt32 {
            UInt32(d[o]) << 24 | UInt32(d[o + 1]) << 16 | UInt32(d[o + 2]) << 8 | UInt32(d[o + 3])
        }
        func writeI16(_ d: inout Data, at o: Int, _ v: Int16) {
            writeU16(&d, at: o, UInt16(bitPattern: v))
        }
        let numTables = Int(u16(source, 4))
        var tables: [(Data, Data)] = []
        var upem: Double = 1000
        for i in 0..<numTables {
            let rec = 12 + i * 16
            let tag = Data(source[rec..<(rec + 4)])
            let off = Int(u32(source, rec + 8))
            let len = Int(u32(source, rec + 12))
            let content = Data(source[off..<(off + len)])
            if String(data: tag, encoding: .ascii) == "head" {
                upem = Double(u16(content, 18))
            }
            tables.append((tag, content))
        }
        for i in 0..<tables.count {
            let tagStr = String(data: tables[i].0, encoding: .ascii) ?? ""
            if tagStr == "head" {
                writeU32(&tables[i].1, at: 8, 0)
            } else if tagStr == "hhea", tables[i].1.count >= 10 {
                if let a = ascEm { writeI16(&tables[i].1, at: 4, Int16((a * upem).rounded())) }
                if let d = descEm { writeI16(&tables[i].1, at: 6, Int16((-d * upem).rounded())) }
                if let g = gapEm { writeI16(&tables[i].1, at: 8, Int16((g * upem).rounded())) }
            } else if tagStr == "OS/2", tables[i].1.count >= 78 {
                let fs = u16(tables[i].1, 62) | (1 << 7)
                writeU16(&tables[i].1, at: 62, fs)
                if let a = ascEm {
                    let v = Int16((a * upem).rounded())
                    writeI16(&tables[i].1, at: 68, v)
                    writeU16(&tables[i].1, at: 74, UInt16(max(0, Int(v))))
                }
                if let d = descEm {
                    let v = Int16((-d * upem).rounded())
                    writeI16(&tables[i].1, at: 70, v)
                    writeU16(&tables[i].1, at: 76, UInt16(max(0, -Int(v))))
                }
                if let g = gapEm {
                    writeI16(&tables[i].1, at: 72, Int16((g * upem).rounded()))
                }
            }
        }
        var out = Data(source[0..<12])
        let dirStart = out.count
        out.append(Data(count: numTables * 16))
        var headOffset = 0
        for (i, (tag, content)) in tables.enumerated() {
            while out.count % 4 != 0 { out.append(0) }
            let off = out.count
            if String(data: tag, encoding: .ascii) == "head" { headOffset = off }
            out.append(content)
            let rec = dirStart + i * 16
            out.replaceSubrange(rec..<(rec + 4), with: tag)
            writeU32(&out, at: rec + 4, sfntChecksum(content))
            writeU32(&out, at: rec + 8, UInt32(off))
            writeU32(&out, at: rec + 12, UInt32(content.count))
        }
        while out.count % 4 != 0 { out.append(0) }
        writeU32(&out, at: headOffset + 8, 0xB1B0AFBA &- sfntChecksum(out))
        return out
    }

    func measureDrawnInk(boxHeight: CGFloat, draw: (CGRect) -> Void) -> (minY: CGFloat, maxY: CGFloat) {
        let scale: CGFloat = 2
        let padY: CGFloat = 30
        let boxW: CGFloat = 180
        let w = Int(ceil(boxW * scale))
        let h = Int(ceil((boxHeight + padY * 2) * scale))
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: 0, y: padY)
        UIGraphicsPushContext(ctx)
        draw(CGRect(x: 0, y: 0, width: boxW, height: boxHeight))
        UIGraphicsPopContext()
        var minPy = h, maxPy = -1
        for py in 0..<h {
            let row = py * w * 4
            for px in 0..<w where pixels[row + px * 4 + 3] > 12 {
                if py < minPy { minPy = py }
                if py > maxPy { maxPy = py }
            }
        }
        expect(maxPy >= minPy, "expected non-empty drawn ink")
        return (CGFloat(minPy) / scale - padY, CGFloat(maxPy + 1) / scale - padY)
    }

    let extremeSpecs: [(String, Double?, Double?, Double?)] = [
        ("KeyTaoMetricsTall", 1.8, 1.0, 0.0),
        ("KeyTaoMetricsFlat", 0.6, 0.05, 0.0),
        ("KeyTaoMetricsHigh", 1.9, 0.1, 0.0),
        ("KeyTaoMetricsLow", 0.7, 1.2, 0.0),
        ("KeyTaoMetricsGap", nil, nil, 1.0),
    ]
    var testFonts: [(String, UIFont)] = [
        ("system", UIFont.systemFont(ofSize: 20, weight: .medium)),
        ("Songti", UIFont.keytaoThemeFont(family: "Songti SC", size: 20, weight: .medium)),
        ("Menlo", UIFont.keytaoThemeFont(family: "Menlo", size: 20, weight: .medium)),
    ]
    for (family, asc, desc, gap) in extremeSpecs {
        let baseData = makeTestTTF(from: sourceFontData, family: family, postScript: family)
        let patched = patchVerticalMetrics(baseData, ascEm: asc, descEm: desc, gapEm: gap)
        let url = tempDir.appendingPathComponent("\(family).ttf")
        try patched.write(to: url)
        let f = UIFont.keytaoThemeFont(family: family, file: url.path, index: 0, size: 20, weight: .regular)
        testFonts.append((family, f))
    }

    // Prove that naive NSString.draw(at: midY - size.height/2) fails on High/Low metrics.
    if let highFont = testFonts.first(where: { $0.0 == "KeyTaoMetricsHigh" })?.1 {
        let naive = measureDrawnInk(boxHeight: 28) { rect in
            let attrs: [NSAttributedString.Key: Any] = [.font: highFont, .foregroundColor: UIColor.black]
            let sz = ("AgypÉ国" as NSString).size(withAttributes: attrs)
            ("AgypÉ国" as NSString).draw(at: CGPoint(x: 10, y: rect.midY - sz.height / 2), withAttributes: attrs)
        }
        expect(naive.maxY > 29.0, "naive NSString.draw must overflow high-ascent font (got maxY=\(naive.maxY))")
    }

    // Verify ink-based placement fits and centers every font across tight & standard box heights.
    let cases: [(boxH: CGFloat, pt: CGFloat)] = [
        (10.4, 8.2), (14, 11), (20, 18), (22.3, 18), (28, 16), (30, 22), (44, 20),
    ]
    for (name, baseFont) in testFonts {
        for (boxH, pt) in cases {
            let font = baseFont.withSize(pt)
            let placed = KeyTaoIOSTextMetrics.placement(for: font, boxHeight: boxH)
            let guo = measureDrawnInk(boxHeight: boxH) { rect in
                KeyTaoIOSTextMetrics.drawText("国", in: rect, color: .black, font: font, alignment: .center)
            }
            let full = measureDrawnInk(boxHeight: boxH) { rect in
                KeyTaoIOSTextMetrics.drawText("AgypÉ国", in: rect, color: .black, font: font, alignment: .center, truncation: .byTruncatingTail)
            }
            let cutT = max(0, -full.minY)
            let cutB = max(0, full.maxY - boxH)
            let errPct = abs((guo.minY + guo.maxY) * 0.5 - boxH * 0.5) / max(1, placed.font.pointSize) * 100
            expect(cutT <= 0.5 && cutB <= 0.5, "\(name) boxH=\(boxH) pt=\(pt) cut=\(cutT)/\(cutB)")
            expect(errPct <= 6.0, "\(name) boxH=\(boxH) pt=\(pt) centerErr=\(errPct)% > 6%")
        }
    }

    // Verify caching: 100 repeated lookups for an already-measured font perform 0 new measurements.
    let cachedFont = UIFont.systemFont(ofSize: 17, weight: .regular)
    _ = KeyTaoIOSTextMetrics.metrics(for: cachedFont)
    let beforeCount = KeyTaoIOSTextMetrics.uncachedMeasureCount
    for _ in 0..<100 {
        _ = KeyTaoIOSTextMetrics.metrics(for: cachedFont)
    }
    expect(KeyTaoIOSTextMetrics.uncachedMeasureCount == beforeCount, "cached ink metrics must not re-measure per frame")
}

print("The keyboard reads its bundled theme and \(CommandLine.arguments.count - 1) resolved themes, and imported font tests passed")
