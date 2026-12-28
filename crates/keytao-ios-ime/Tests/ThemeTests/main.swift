import CoreText
import Foundation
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
    subfamily: String = "Regular",
    postScript: String,
    weightClass: UInt16 = 400
) -> Data {
    func u16(_ o: Int) -> UInt16 { UInt16(source[o]) << 8 | UInt16(source[o + 1]) }
    func u32(_ o: Int) -> UInt32 {
        UInt32(source[o]) << 24 | UInt32(source[o + 1]) << 16 | UInt32(source[o + 2]) << 8 | UInt32(source[o + 3])
    }

    let fullName = subfamily == "Regular" ? family : "\(family) \(subfamily)"
    let records: [(UInt16, String)] = [
        (1, family),
        (2, subfamily),
        (4, fullName),
        (6, postScript),
    ]
    var nameTable = Data()
    let headerLen = 6 + records.count * 12
    nameTable.append(contentsOf: [
        0, 0,
        UInt8(records.count >> 8), UInt8(records.count & 0xff),
        UInt8(headerLen >> 8), UInt8(headerLen & 0xff),
    ])
    var stringStorage = Data()
    for (nameID, value) in records {
        var utf16 = Data()
        for unit in value.utf16 {
            utf16.append(UInt8(unit >> 8))
            utf16.append(UInt8(unit & 0xff))
        }
        let fields: [UInt16] = [3, 1, 1033, nameID, UInt16(utf16.count), UInt16(stringStorage.count)]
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

// Every start of the keyboard reads this one. A field that it lacks ends the process here.
precondition(KeyTaoImeTheme.fallback.mobile.keyboard.bubble != nil)
expect(KeyTaoImeTheme.fallback.font.effectiveFile == nil, "Bundled fallback should not have effectiveFile")
expect(KeyTaoImeTheme.fallback.font.effectiveIndex == nil, "Bundled fallback should not have effectiveIndex")

for path in CommandLine.arguments.dropFirst() {
    do {
        let decoded = try JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        expect(decoded.font.effectiveFile == nil, "\(path) should not have effectiveFile")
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
    try? FileManager.default.removeItem(at: tempDir)
}

let fontAURL = tempDir.appendingPathComponent("font-a.ttf").standardizedFileURL
let fontBURL = tempDir.appendingPathComponent("font-b.ttf").standardizedFileURL
let collidingArialURL = tempDir.appendingPathComponent("arial-imported.ttf").standardizedFileURL
let collectionURL = tempDir.appendingPathComponent("collection.ttc").standardizedFileURL
let brokenURL = tempDir.appendingPathComponent("broken.ttf").standardizedFileURL
let missingURL = tempDir.appendingPathComponent("missing.ttf").standardizedFileURL

let fontAData = makeTestTTF(from: sourceFontData, family: "KeyTaoTestA", postScript: "KeyTaoTestA")
let fontBData = makeTestTTF(from: sourceFontData, family: "KeyTaoTestB", postScript: "KeyTaoTestB")
let collidingArialData = makeTestTTF(from: sourceFontData, family: "Arial", postScript: "ArialMT")
let colRegularData = makeTestTTF(from: sourceFontData, family: "KeyTaoTestCol", subfamily: "Regular", postScript: "KeyTaoTestCol-Regular", weightClass: 400)
let colBoldData = makeTestTTF(from: sourceFontData, family: "KeyTaoTestCol", subfamily: "Bold", postScript: "KeyTaoTestCol-Bold", weightClass: 700)
let collectionData = makeTestTTC(faces: [colRegularData, colBoldData])

try! fontAData.write(to: fontAURL)
try! fontBData.write(to: fontBURL)
try! collidingArialData.write(to: collidingArialURL)
try! collectionData.write(to: collectionURL)
try! Data("not a valid font".utf8).write(to: brokenURL)

// 1. Registered from file is used for the family (and already-registered is success).
expect(!isFamilyRegistered("KeyTaoTestA"), "KeyTaoTestA should not be registered initially")
expect(KeyTaoIOSImportedFontRegistry.shared.activate(file: fontAURL.path), "Activating fontA should succeed")
expect(KeyTaoIOSImportedFontRegistry.shared.activate(file: fontAURL.path), "Re-activating same fontA should succeed")

let byFamily = UIFont.keytaoThemeFont(family: "KeyTaoTestA", size: 18, weight: .regular)
expect(fontURL(byFamily) == fontAURL, "Family lookup should resolve to fontA, got \(fontURL(byFamily)?.path ?? "nil")")

let byFile = UIFont.keytaoThemeFont(family: "KeyTaoTestA", file: fontAURL.path, index: 0, size: 18, weight: .bold)
expect(fontURL(byFile) == fontAURL, "File lookup with bold on single-face font should keep fontA, got \(fontURL(byFile)?.path ?? "nil")")

// 2. Family name that also exists in the system takes the imported file.
expect(KeyTaoIOSImportedFontRegistry.shared.activate(file: collidingArialURL.path), "Activating colliding Arial should succeed")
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

// 4. Multi-face TTC uses effectiveIndex and selects matching weight within the collection.
expect(KeyTaoIOSImportedFontRegistry.shared.activate(file: collectionURL.path), "Activating TTC should succeed")
let colRegular = UIFont.keytaoThemeFont(family: "KeyTaoTestCol", file: collectionURL.path, index: 0, size: 18, weight: .regular)
let colBold = UIFont.keytaoThemeFont(family: "KeyTaoTestCol", file: collectionURL.path, index: 0, size: 18, weight: .bold)
expect(colRegular.fontName == "KeyTaoTestCol-Regular", "TTC regular should pick regular face, got \(colRegular.fontName)")
expect(colBold.fontName == "KeyTaoTestCol-Bold", "TTC bold should pick bold face, got \(colBold.fontName)")
let colOutOfRange = UIFont.keytaoThemeFont(family: "KeyTaoTestCol", file: collectionURL.path, index: 99, size: 18, weight: .regular)
expect(colOutOfRange.fontName == UIFont.systemFont(ofSize: 18, weight: .regular).fontName, "Out-of-range index should fall back to system font")

// 5. Switching unregisters the first font.
expect(KeyTaoIOSImportedFontRegistry.shared.activate(file: fontAURL.path), "Activating fontA should succeed")
expect(isFamilyRegistered("KeyTaoTestA"), "KeyTaoTestA should be registered after activation")
expect(KeyTaoIOSImportedFontRegistry.shared.activate(file: fontBURL.path), "Switching to fontB should succeed")
expect(isFamilyRegistered("KeyTaoTestB"), "KeyTaoTestB should be registered after switch")
expect(!isFamilyRegistered("KeyTaoTestA"), "KeyTaoTestA should be unregistered after switching to fontB")

// Already registered externally is still treated as success.
KeyTaoIOSImportedFontRegistry.shared.activate(file: nil)
expect(!isFamilyRegistered("KeyTaoTestB"), "KeyTaoTestB should be unregistered after activating nil")
expect(CTFontManagerRegisterFontsForURL(fontAURL as CFURL, .process, nil), "Pre-registering fontA should succeed")
expect(KeyTaoIOSImportedFontRegistry.shared.activate(file: fontAURL.path), "Activating already-registered fontA should succeed")
KeyTaoIOSImportedFontRegistry.shared.activate(file: nil)
expect(!isFamilyRegistered("KeyTaoTestA"), "Deactivating should unregister fontA")

// 6. Missing or broken file falls back to normal system font without crash.
expect(!KeyTaoIOSImportedFontRegistry.shared.activate(file: missingURL.path), "Activating missing file should return false")
let missingFont = UIFont.keytaoThemeFont(family: "KeyTaoMissing", file: missingURL.path, index: 0, size: 18, weight: .semiBold)
expect(
    missingFont.fontName == UIFont.systemFont(ofSize: 18, weight: .semibold).fontName,
    "Missing file should fall back to system font, got \(missingFont.fontName)"
)
expect(!KeyTaoIOSImportedFontRegistry.shared.activate(file: brokenURL.path), "Activating broken file should return false")
let brokenFont = UIFont.keytaoThemeFont(family: "Arial", file: brokenURL.path, index: 0, size: 18, weight: .bold)
expect(
    brokenFont.fontName == UIFont.systemFont(ofSize: 18, weight: .bold).fontName,
    "Broken file should fall back to system font, got \(brokenFont.fontName)"
)

print("The keyboard reads its bundled theme and \(CommandLine.arguments.count - 1) resolved themes, and imported font tests passed")
