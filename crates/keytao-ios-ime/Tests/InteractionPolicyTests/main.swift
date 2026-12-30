import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

var failures: [String] = []
var checks = 0

expect(
    keyTaoCandidateWordActions(hasTarget: true, hasPackage: true, canDelete: false),
    ["pin_candidate", "hide_candidate", "edit_code_order", "insert_code_word"],
    "a stock candidate can be hidden and edited without trying to delete a learned word"
)
expect(
    keyTaoCandidateWordActions(hasTarget: true, hasPackage: true, canDelete: true),
    ["pin_candidate", "delete", "edit_code_order", "insert_code_word"],
    "a learned candidate exposes one removal action"
)
expect(keyTaoCandidateWordActions(hasTarget: false, hasPackage: false, canDelete: false), [],
       "without a valid source there is no empty candidate menu")

do {
    let viewport = CGRect(x: 20, y: 8, width: 48, height: 132)
    let four = KeyTaoSymbolStackLayout(height: 132, count: 4, requested: nil, gap: 4)
    expect(four.itemHeight, 30, "small stacks share the viewport")
    expect(four.maxOffset, 0, "four keys fit without scrolling")
    let ten = KeyTaoSymbolStackLayout(height: 132, count: 10, requested: nil, gap: 4)
    expect(ten.itemHeight, 30, "long stacks keep the first four keys legible")
    expect(ten.offset(500), 204, "scrolling stops at the last key")
    expect(ten.index(at: CGPoint(x: 30, y: 138), viewport: viewport, offset: 500, count: 10), 9, "tap selects the visible last key")
    expect(ten.index(at: CGPoint(x: 30, y: 40), viewport: viewport, offset: 0, count: 10), nil, "gaps are not keys")
    expect(ten.index(at: CGPoint(x: 30, y: 142), viewport: viewport, offset: 500, count: 10), nil, "clipped rows cannot be tapped")
    expect(KeyTaoSymbolStackLayout(height: 90, count: 3, requested: 12, gap: 4).itemHeight, 24, "configured minimum")
    expect(KeyTaoSymbolStackLayout(height: 90, count: 3, requested: 125, gap: 4).itemHeight, 96, "configured maximum")
    var drag = KeyTaoSymbolStackDrag(start: CGPoint(x: 20, y: 70), initialOffset: 40)
    expect(drag.update(at: CGPoint(x: 22, y: 71)), nil, "tap jitter does not scroll")
    expect(drag.update(at: CGPoint(x: 20, y: 50)), 60, "finger and stack move together")
    expect(drag.update(at: CGPoint(x: 20, y: 70)), 40, "returning to the starting position still cancels the tap")
}

func expect<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: Int = #line) {
    checks += 1
    if actual != expected {
        failures.append("line \(line): \(message) (expected \(expected), got \(actual))")
    }
}

do {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("keytao-pending-action-\(UUID().uuidString)")
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    let marker = root.appendingPathComponent(".keytao-pending-action.json")
    let first = Data(#"{"action":"edit_code_order","word":"甲"}"#.utf8)
    let second = Data(#"{"action":"insert_code_word","word":"乙"}"#.utf8)
    expect(try KeyTaoPendingWordAction.stage(first, in: root), .staged, "first request is published")
    expect(try KeyTaoPendingWordAction.stage(second, in: root), .occupied, "a pending request cannot be overwritten")
    let claimed = root.appendingPathComponent("claimed")
    try files.moveItem(at: marker, to: claimed)
    expect(try Data(contentsOf: claimed), first, "claim reads the complete first request")
    expect(try KeyTaoPendingWordAction.stage(second, in: root), .staged, "claim releases the slot for the next request")
    expect(try Data(contentsOf: marker), second, "second request survives publication")
    try files.removeItem(at: marker)
    expect(try KeyTaoPendingWordAction.stage(Data(count: 4097), in: root), .tooLarge, "oversized requests cannot block the slot")
    expect(try files.contentsOfDirectory(atPath: root.path), ["claimed"], "completed writes clean up staging files")
} catch {
    failures.append("pending word action: \(error)")
}

do {
    let bar = CGRect(x: 0, y: 0, width: 320, height: 44)
    let expand = CGRect(x: 276, y: 5, width: 32, height: 34)
    func layout(_ previous: Bool, _ next: Bool) -> KeyTaoInlineCandidateBarLayout {
        KeyTaoInlineCandidateBarLayout(bounds: bar, expand: expand, gap: 4,
            previousAvailable: previous, nextAvailable: next)
    }
    let single = layout(false, false), first = layout(false, true)
    let middle = layout(true, true), last = layout(true, false)
    expect(single.previous, nil, "single page has no previous button")
    expect(single.next(contentWidth: 60, offset: 0), nil, "single page has no next button")
    expect(first.previous, nil, "first page hides previous")
    let shortNext = first.next(contentWidth: 60 + first.trailingSpace, offset: 0)
    expect(shortNext?.minX, first.viewport.minX + 60 + 4, "next follows the last word on short pages")
    expect(last.previous != nil, true, "last page offers previous")
    expect(last.next(contentWidth: 60, offset: 0), nil, "last page hides next")
    expect(last.trailingSpace, 0, "last page reserves no space for next")
    expect(middle.previous!.maxX < middle.viewport.minX, true, "previous button stays outside candidate hit area")
    let content = 350 + middle.trailingSpace
    expect(middle.next(contentWidth: content, offset: 0), nil, "long pages show next only after scrolling towards the end")
    let end = content - middle.viewport.width
    let next = middle.next(contentWidth: content, offset: end)
    expect(next?.maxX, middle.viewport.maxX, "last scroll position fully exposes next")
    expect(middle.viewport.maxX < expand.minX, true, "expand stays independently accessible")
    for (offset, expected) in [(-200.0, 0.0), (45.0, 45.0), (500.0, 150.0)] {
        expect(KeyTaoInlineCandidateBarLayout.offset(offset, contentWidth: 350, viewportWidth: 200),
            expected, "drag distance clamps inside the current page")
    }
    expect(KeyTaoInlineCandidateBarLayout.offset(100, contentWidth: 120, viewportWidth: 200), 0,
        "a page that fits cannot scroll")
    expect(KeyTaoInlineCandidateBarLayout.isTap(from: .zero, to: CGPoint(x: 2, y: 3)), true,
        "a tap can activate a page button")
    expect(KeyTaoInlineCandidateBarLayout.isTap(from: .zero, to: CGPoint(x: 12, y: 0)), false,
        "a horizontal swipe on a page button cancels activation")
}

var memoryReclamation = KeyTaoMemoryReclamationPolicy()
expect(memoryReclamation.releaseReason(now: 100, composing: false, busy: false), nil, "visible idle keyboards keep their session")
memoryReclamation.hiddenSince = 100
expect(memoryReclamation.releaseReason(now: 160, composing: false, busy: false), nil, "the hidden timeout is strictly greater than 60 seconds")
expect(memoryReclamation.releaseReason(now: 161, composing: false, busy: false), "hidden_timeout", "hidden keyboards release after 60 seconds")
expect(memoryReclamation.releaseReason(now: 161, composing: true, busy: false), nil, "a hidden composition keeps its session")
expect(memoryReclamation.releaseReason(now: 161, composing: false, busy: true), nil, "startup and queued input prevent release")
memoryReclamation.hiddenSince = nil
memoryReclamation.memoryWarningPending = true
expect(memoryReclamation.releaseReason(now: 120, composing: true, busy: false), nil, "memory warnings defer while composing")
expect(memoryReclamation.memoryWarningPending, true, "a deferred warning remains pending")
expect(memoryReclamation.releaseReason(now: 121, composing: false, busy: false), "memory_warning", "a deferred warning releases after composition ends")
memoryReclamation.didRelease()
expect(memoryReclamation.releaseReason(now: 200, composing: false, busy: false), nil, "a completed release does not run twice")

do {
    let engineURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/KeyTaoIOSIME/KeyTaoIOSEngine.swift")
    let source = try String(contentsOf: engineURL, encoding: .utf8)
    func engineMethod(_ declaration: String) throws -> String {
        guard let start = source.range(of: "    \(declaration)")?.lowerBound,
              let end = source.range(of: "\n    }\n", range: start..<source.endIndex)?.upperBound else {
            throw NSError(domain: "EngineHarness", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing engine method: \(declaration)"])
        }
        return String(source[start..<end])
    }
    let methods = try [
        "private func installPreparedSession(", "private func sessionConfigurationSignature(",
        "private func fileSignature(", "func releaseIdleSession(", "func close(",
        "func selectSchema(", "func setOption(", "private static func readAlgorithmEnabled(",
        "func refreshAlgorithmEnabled(", "func suspendAlgorithm(",
    ].map(engineMethod).joined(separator: "\n")
    guard let suspendedDeclaration = source.split(separator: "\n").first(where: { $0.contains("private var suspendedSession:") }) else {
        throw NSError(domain: "EngineHarness", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing suspended session declaration"])
    }
    let harnessDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("keytao-session-restore-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: harnessDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: harnessDirectory) }
    let harness = #"""
    import Foundation

    struct KeyTaoImeState {
        var schemaID = ""
        var options: [String: Bool] = [:]
        var hasComposition = false
        static let empty = Self()
        func withoutTransientCommit() -> Self { self }
    }
    struct KeyTaoRimeSchema { var id: String }
    struct KeyTaoRimeSchemaSwitch { var optionNames: [String] }
    enum KeyTaoLog {
        static func now() -> TimeInterval { 0 }
        static func event(_ category: String, _ name: String, duration: Double = .nan, fields: () -> [String: Any]) {}
    }
    enum Native {
        static var sessions: [UnsafeMutableRawPointer: KeyTaoImeState] = [:]
        static var creations = 0
        static var failAtCreation = -1
        static var failSchema = false
        static var failOption: String?
        static var schemaSelections = 0
        static var defaultSchema = "old"
    }
    func keytao_create_session() -> UnsafeMutableRawPointer? {
        Native.creations += 1
        guard Native.creations != Native.failAtCreation else { return nil }
        let pointer = UnsafeMutableRawPointer(bitPattern: Native.creations)!
        Native.sessions[pointer] = KeyTaoImeState(schemaID: Native.defaultSchema)
        return pointer
    }
    func keytao_destroy_session(_ pointer: UnsafeMutableRawPointer) { Native.sessions.removeValue(forKey: pointer) }
    func keytao_session_state_json(_ pointer: UnsafeMutableRawPointer) -> KeyTaoImeState? { Native.sessions[pointer] }
    func decodeState(_ state: KeyTaoImeState?) -> KeyTaoImeState? { state }
    func keytao_session_select_schema_json(_ pointer: UnsafeMutableRawPointer, _ schema: UnsafePointer<CChar>) -> KeyTaoImeState? {
        Native.schemaSelections += 1
        Native.sessions[pointer]?.schemaID = String(cString: schema)
        return Native.failSchema ? nil : Native.sessions[pointer]
    }
    func keytao_session_set_option_json(_ pointer: UnsafeMutableRawPointer, _ name: UnsafePointer<CChar>, _ enabled: Bool) -> KeyTaoImeState? {
        let name = String(cString: name)
        Native.sessions[pointer]?.options[name] = enabled
        return Native.failOption == name ? nil : Native.sessions[pointer]
    }
    func keytao_reload_stamp_path_at(_ root: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? {
        strdup(URL(fileURLWithPath: String(cString: root)).appendingPathComponent("canonical-reload").path)
    }
    func keytao_engine_enabled_at(_ root: UnsafePointer<CChar>) -> Bool {
        let marker = URL(fileURLWithPath: String(cString: root)).appendingPathComponent("engine-enabled")
        return (try? String(contentsOf: marker, encoding: .utf8)) != "0"
    }
    var reloadCalls = 0
    func keytao_reload() -> Bool { reloadCalls += 1; return true }
    func ownedCString(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    final class HarnessEngine {
        let userRoot: URL
        var session: UnsafeMutableRawPointer?
        var nativeReady = false
        var algorithmEnabled = true
        var algorithmGeneration: UInt64 = 0
        let startupQueue = DispatchQueue(label: "engine-harness.startup")
        var startupInFlight = false
        var lastState = KeyTaoImeState.empty
        var schemaLogoGeneration: UInt64 = 0
        var schemaLogoKey: Int?
        var schemaLogoImage: Int?
        var onSchemaLogoChanged: ((Int?) -> Void)?
        var capabilitySession: UnsafeMutableRawPointer?
    \#(suspendedDeclaration)
        init(_ userRoot: URL) { self.userRoot = userRoot }
        var hasSnapshot: Bool { suspendedSession != nil }
        func resume() -> Bool { installPreparedSession(keytao_create_session()) }
        @discardableResult func refreshRuntimeLogCollection() -> Bool { false }
        func refreshCapabilities() { capabilitySession = session }
        func releaseCaches() {}
        func state() -> KeyTaoImeState { session.flatMap { Native.sessions[$0] } ?? .empty }
        func stableSchemaState(_ state: KeyTaoImeState) -> KeyTaoImeState { state }
        func currentSchema() -> KeyTaoRimeSchema? { session.flatMap { Native.sessions[$0] }.map { KeyTaoRimeSchema(id: $0.schemaID) } }
        func schemaSwitches() -> [KeyTaoRimeSchemaSwitch] { [KeyTaoRimeSchemaSwitch(optionNames: ["switch_on", "switch_off"])] }
        func getOption(_ name: String) -> Bool { state().options[name] ?? false }
    \#(methods)
    }

    var checks = 0
    func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        guard condition() else {
            FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
            exit(1)
        }
    }
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    func suspendedEngine(_ name: String) throws -> HarnessEngine {
        Native.sessions = [:]
        Native.defaultSchema = "old"
        Native.failSchema = false
        Native.failOption = nil
        Native.failAtCreation = -1
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("build"), withIntermediateDirectories: true)
        for file in ["canonical-reload", "build/.keytao-deployed"] {
            try Data("generation-a".utf8).write(to: directory.appendingPathComponent(file))
        }
        let engine = HarnessEngine(directory)
        require(engine.resume(), "initial session starts")
        Native.sessions[engine.session!]?.options = ["switch_on": true, "switch_off": false, "ascii_mode": true]
        require(engine.releaseIdleSession(), "idle session releases")
        require(engine.hasSnapshot && !engine.nativeReady && engine.session == nil, "release records the suspended session")
        Native.defaultSchema = "app-default"
        return engine
    }
    func requireDefault(_ engine: HarnessEngine, _ scenario: String) {
        require(engine.nativeReady && engine.session != nil, "\(scenario) leaves the engine ready")
        require(!engine.hasSnapshot, "\(scenario) consumes suspended state")
        require(engine.state().schemaID == "app-default" && engine.state().options.isEmpty, "\(scenario) keeps the fresh default session untouched")
        require(engine.capabilitySession == engine.session && engine.lastState.schemaID == "app-default", "\(scenario) refreshes capabilities and last state")
        require(Native.sessions.count == 1, "\(scenario) keeps exactly one live session")
    }
    for failure in ["schema", "option", "allocation"] {
        let engine = try suspendedEngine(failure)
        Native.failSchema = failure == "schema"
        Native.failOption = failure == "option" ? "switch_on" : nil
        Native.failAtCreation = failure == "allocation" ? Native.creations + 2 : -1
        require(engine.resume(), "\(failure) restore failure returns success for the usable default")
        requireDefault(engine, failure)
        engine.close()
        Native.failSchema = false
        Native.failOption = nil
        let selections = Native.schemaSelections
        require(engine.resume(), "the next appearance succeeds after \(failure) failure")
        requireDefault(engine, "next appearance after \(failure)")
        require(Native.schemaSelections == selections, "the next appearance does not retry stale restore after \(failure)")
    }
    for file in ["canonical-reload", "build/.keytao-deployed"] {
        let engine = try suspendedEngine(file.replacingOccurrences(of: "/", with: "-"))
        let changed = engine.userRoot.appendingPathComponent(file)
        let modified = try FileManager.default.attributesOfItem(atPath: changed.path)[.modificationDate]!
        try Data("generation-b".utf8).write(to: changed)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: changed.path)
        let selections = Native.schemaSelections
        require(engine.resume(), "changed \(file) starts the default session")
        requireDefault(engine, "changed \(file)")
        require(Native.schemaSelections == selections, "changed \(file) skips the old schema even when metadata is unchanged")
    }
    let restored = try suspendedEngine("unchanged")
    require(restored.resume(), "unchanged configuration restores successfully")
    require(restored.nativeReady && !restored.hasSnapshot, "successful restoration consumes the snapshot")
    require(restored.state().schemaID == "old" && restored.state().options["switch_on"] == true && restored.state().options["switch_off"] == false && restored.state().options["ascii_mode"] == true, "unchanged configuration restores the schema and options")
    require(Native.sessions.count == 1 && restored.capabilitySession == restored.session, "successful restoration replaces and destroys the fresh spare")
    let marker = restored.userRoot.appendingPathComponent("engine-enabled")
    try Data("0".utf8).write(to: marker)
    require(restored.refreshAlgorithmEnabled() && !restored.algorithmEnabled, "the live keyboard observes disable")
    restored.suspendAlgorithm()
    restored.startupQueue.sync {}
    require(!restored.nativeReady && Native.sessions.isEmpty && reloadCalls == 1, "disable destroys the session and releases the backend")
    require(!restored.resume() && Native.sessions.isEmpty, "a prepared session cannot be installed while disabled")
    try Data("1".utf8).write(to: marker)
    require(restored.refreshAlgorithmEnabled() && restored.algorithmEnabled, "the keyboard observes re-enable")
    require(restored.resume() && restored.state().schemaID == "app-default", "re-enable starts the current configured schema")
    print("engine session restore harness passed (\(checks) checks)")
    """#
    let harnessFile = harnessDirectory.appendingPathComponent("main.swift")
    let executable = harnessDirectory.appendingPathComponent("session-restore-tests")
    try harness.write(to: harnessFile, atomically: true, encoding: .utf8)
    func runHarnessProcess(_ executable: URL, _ arguments: [String]) throws -> (Int32, String) {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
    let compilation = try runHarnessProcess(URL(fileURLWithPath: "/usr/bin/xcrun"), ["swiftc", "-o", executable.path, harnessFile.path])
    expect(compilation.0, 0, "actual engine session restore methods compile in the host harness: \(compilation.1)")
    if compilation.0 == 0 {
        let execution = try runHarnessProcess(executable, [harnessDirectory.path])
        expect(execution.0, 0, "actual engine session restore methods pass the host harness: \(execution.1)")
        if execution.0 == 0 { print(execution.1, terminator: "") }
    }
} catch {
    failures.append("engine session restore harness failed: \(error)")
}

let toolbarIDs = ["rime", "language", "editor", "clipboard", "emoji", "layout"]
let configuredToolbarIDs = ["clipboard", "emoji", "clipboard", "unknown", "rime"]
expect(
    keyTaoToolbarActionOrder(configuredToolbarIDs, available: toolbarIDs, clipboardHistoryEnabled: false),
    ["emoji", "rime", "language", "editor", "layout"],
    "disabled clipboard is excluded from toolbar and customization order while remaining items reflow"
)
expect(
    keyTaoToolbarActionOrder(configuredToolbarIDs, available: toolbarIDs, clipboardHistoryEnabled: true),
    ["clipboard", "emoji", "rime", "language", "editor", "layout"],
    "re-enabling clipboard restores its configured toolbar position"
)
expect(
    keyTaoToolbarActionOrder([], available: toolbarIDs, clipboardHistoryEnabled: false),
    ["rime", "language", "editor", "emoji", "layout"],
    "default toolbar order also excludes disabled clipboard"
)

let mathSymbols = KeyTaoKeyboardLayer("symbols_math")
let animalEmoji = KeyTaoKeyboardLayer("symbols_emoji_animal")
let editorPage = KeyTaoKeyboardLayer("editor")
var navigation = KeyTaoKeyboardNavigation()
expect(navigation.resolve(nil), .letters, "an unspecified field layer resolves to letters")
expect(navigation.resolve("symbols:last"), .symbols, "symbols initially open the default category")
do {
    var bilingual = KeyTaoKeyboardNavigation()
    let englishSymbols = KeyTaoKeyboardLayer("symbols_en")
    bilingual.setSymbolLanguage(english: true, hasEnglishSymbols: true)
    expect(bilingual.resolve("symbols:last"), englishSymbols, "English opens the English punctuation category")
    bilingual.navigate(to: .layer(englishSymbols))
    bilingual.setSymbolLanguage(english: false, hasEnglishSymbols: true)
    expect(bilingual.layer, .symbols, "switching to Chinese updates the visible punctuation category")
    bilingual.navigate(to: .layer(mathSymbols))
    bilingual.setSymbolLanguage(english: true, hasEnglishSymbols: true)
    expect(bilingual.layer, mathSymbols, "math stays open when switching language")
    expect(bilingual.resolve("symbols:last"), mathSymbols, "an explicit math category stays remembered")
    bilingual.navigate(to: .layer(.symbols))
    bilingual.setSymbolLanguage(english: true, hasEnglishSymbols: false)
    expect(bilingual.layer, .symbols, "custom keyboards without English symbols keep their symbols page")
}
expect(navigation.resolve("emoji:last"), KeyTaoKeyboardLayer("symbols_emoji_face"), "emoji initially open the face category")
navigation.navigate(to: .layer(.numbers))
expect(navigation.returnLayer, .letters, "numbers remember letters as their origin")
navigation.navigate(to: .layer(mathSymbols))
expect(navigation.returnLayer, .letters, "numbers and symbols share the original return target")
navigation.navigate(to: .layer(animalEmoji))
expect(navigation.returnLayer, .letters, "switching symbols to emoji preserves the original return target")
expect(navigation.resolve("symbols:last"), mathSymbols, "symbol category memory is independent of emoji")
expect(navigation.resolve("emoji:last"), animalEmoji, "emoji category memory follows the current category")
navigation.navigate(to: .back)
expect(navigation.layer, .letters, "back from the numbers-symbols-emoji group returns to letters")
navigation.navigate(to: .layer(navigation.resolve("symbols:last")))
expect(navigation.layer, mathSymbols, "re-entering symbols restores the previous category")
navigation.navigate(to: .layer(editorPage))
expect(navigation.returnLayer, mathSymbols, "editor remembers the page from which it was opened")
navigation.navigate(to: .back)
expect(navigation.layer, mathSymbols, "editor back returns to its symbol origin")
expect(navigation.returnLayer, .letters, "return memory has one level rather than a navigation stack")
navigation.navigate(to: .back)
expect(navigation.layer, .letters, "a second back does not restore a consumed editor origin")
navigation.navigate(to: .layer(editorPage))
navigation.navigate(to: .layer(.numbers))
expect(navigation.resolve("back"), .letters, "numbers back always resolves to letters even when opened from editor")
navigation.navigate(to: .back)
expect(navigation.layer, .letters, "numbers back returns to letters")

for source in [KeyTaoKeyboardLayer.numbers, mathSymbols, animalEmoji, editorPage] {
    for panel in [KeyTaoNavigationPanel.candidates, .function(.clipboard), .function(.rime), .function(.settings), .function(.phrases)] {
        var coveredPage = KeyTaoKeyboardNavigation()
        coveredPage.navigate(to: .layer(source))
        let origin = coveredPage.returnLayer
        coveredPage.navigate(to: .panel(panel))
        expect(coveredPage.layer, source, "opening \(panel) preserves \(source.id)")
        expect(coveredPage.panel, panel, "the requested overlay is active")
        coveredPage.navigate(to: .back)
        expect(coveredPage.panel, nil, "back closes the overlay before leaving its page")
        expect(coveredPage.layer, source, "back from \(panel) stays on \(source.id)")
        expect(coveredPage.returnLayer, origin, "closing an overlay preserves its page origin")
        coveredPage.navigate(to: .panel(panel))
        coveredPage.navigate(to: .panel(nil))
        expect(coveredPage.layer, source, "explicit overlay close stays on \(source.id)")
        expect(coveredPage.panel, nil, "explicit overlay close clears the panel")
    }
}

navigation.navigate(to: .layer(mathSymbols))
navigation.navigate(to: .layer(animalEmoji))
navigation.shift = .locked
navigation.navigate(to: .layer(.numbers))
expect(navigation.shift == .locked, true, "page switches retain caps lock")
navigation.navigate(to: .back)
expect(navigation.shift == .locked, true, "back retains caps lock")
navigation.shift = .once
navigation.navigate(to: .layer(mathSymbols))
expect(navigation.shift == .off, true, "page switches clear one-shot shift")
navigation.shift = .once
navigation.navigate(to: .panel(.function(.clipboard)))
expect(navigation.shift == .once, true, "opening an overlay is not a page switch")
navigation.navigate(to: .back)
expect(navigation.shift == .once, true, "closing an overlay preserves one-shot shift on its page")

for forcedLayer: KeyTaoKeyboardLayer? in [nil, .numbers] {
    navigation.shift = .locked
    navigation.navigate(to: .panel(.function(.phrases)))
    navigation.navigate(to: .reset(forcedLayer ?? navigation.resolve(nil)))
    expect(navigation.layer, forcedLayer ?? .letters, "new fields choose their forced layer or letters")
    expect(navigation.returnLayer, .letters, "new fields discard the previous origin")
    expect(navigation.panel, nil, "new fields close overlays")
    expect(navigation.shift == .off, true, "new fields clear caps lock")
    expect(navigation.resolve("symbols:last"), mathSymbols, "new fields retain the last symbol category")
    expect(navigation.resolve("emoji:last"), animalEmoji, "new fields retain the last emoji category")
}
navigation.shift = .once
navigation.navigate(to: .reset(.letters))
expect(navigation.shift == .off, true, "new fields also clear one-shot shift")

navigation.navigate(to: .layer(mathSymbols))
expect(navigation.shouldReturnAfterDirectCommit(symbolAutoReturn: false), false, "symbol commits stay on the page by default")
expect(navigation.layer, mathSymbols, "checking the default symbol commit policy leaves the category intact")
expect(navigation.shouldReturnAfterDirectCommit(symbolAutoReturn: true), true, "enabled symbol auto-return requests letters after a commit")
navigation.navigate(to: .panel(.function(.phrases)))
expect(navigation.shouldReturnAfterDirectCommit(symbolAutoReturn: true), false, "overlay commits do not trigger symbol auto-return")
navigation.navigate(to: .panel(nil))
navigation.navigate(to: .layer(animalEmoji))
expect(navigation.shouldReturnAfterDirectCommit(symbolAutoReturn: true), false, "emoji commits stay on emoji even with symbol auto-return enabled")
navigation.navigate(to: .layer(.numbers))
expect(navigation.shouldReturnAfterDirectCommit(symbolAutoReturn: true), false, "number commits do not trigger symbol auto-return")

for target in [KeyTaoKeyboardLayer.numbers, mathSymbols, animalEmoji, editorPage] {
    expect(KeyTaoNavigationAction.layer(target).requiresCompositionCommit, true, "entering \(target.id) first commits pending composition")
}
expect(KeyTaoNavigationAction.panel(.function(.clipboard)).requiresCompositionCommit, true, "clipboard entry first commits pending composition")
expect(KeyTaoNavigationAction.panel(.function(.phrases)).requiresCompositionCommit, true, "phrase entry first commits pending composition")
for action in [KeyTaoNavigationAction.layer(.letters), .back, .panel(nil), .panel(.candidates), .panel(.function(.rime)), .panel(.function(.settings)), .reset(.numbers)] {
    expect(action.requiresCompositionCommit, false, "non-insertion navigation leaves composition handling to its existing path")
}

let clipboardAccessCases: [(enabled: Bool, hideSensitive: Bool, sensitive: Bool, record: Bool, show: Bool)] = [
    (false, false, false, false, true),
    (false, false, true, false, true),
    (false, true, false, false, true),
    (false, true, true, false, false),
    (true, false, false, true, true),
    (true, false, true, true, true),
    (true, true, false, true, true),
    (true, true, true, false, false),
]
for item in clipboardAccessCases {
    let access = KeyTaoClipboardAccessPolicy(
        historyEnabled: item.enabled, hideSensitive: item.hideSensitive, isSensitive: item.sensitive
    )
    let settings = "enabled=\(item.enabled), hideSensitive=\(item.hideSensitive), sensitive=\(item.sensitive)"
    expect(access.canRecord, item.record, "clipboard recording decision for \(settings)")
    expect(access.canShowHistory, item.show, "clipboard visibility decision for \(settings)")
    for suggestionsEnabled in [false, true] {
        expect(
            access.canSuggest(enabled: suggestionsEnabled), suggestionsEnabled && item.record,
            "clipboard suggestion decision for \(settings), suggestionsEnabled=\(suggestionsEnabled)"
        )
    }
}

var clipboard = KeyTaoClipboardHistory()
clipboard.upsert(KeyTaoClipboardRecord(key: "pinned", text: "Keep me", timestamp: 0))
clipboard.togglePin("pinned")
for index in 1...60 {
    clipboard.upsert(KeyTaoClipboardRecord(key: "text-\(index)", text: "Text \(index)", timestamp: Double(index)))
}
expect(clipboard.records.count, 51, "fifty unpinned entries do not count the pinned entry")
expect(clipboard.records.filter { !$0.pinned }.count, 50, "clipboard unpinned capacity is fifty")
expect(clipboard.records.first?.key, "pinned", "an old pin stays above new unpinned entries")
expect(clipboard.records.dropFirst().first?.key, "text-60", "unpinned clipboard entries use descending recency")
expect(clipboard.records.last?.key, "text-11", "oldest unpinned clipboard entries are evicted")
clipboard.upsert(KeyTaoClipboardRecord(key: "pinned", text: "Updated pin", timestamp: 100))
expect(clipboard.records.count, 51, "recapturing a clipboard entry deduplicates its key")
expect(clipboard.records.first?.pinned, true, "recapturing a pinned entry preserves its pin")
expect(clipboard.records.first?.text, "Updated pin", "recapturing a pinned entry updates its payload")
clipboard.upsert(KeyTaoClipboardRecord(key: "text-11", text: "Recaptured", timestamp: 101))
expect(clipboard.records.count, 51, "recapturing an unpinned entry does not consume capacity")
expect(clipboard.records.dropFirst().first?.key, "text-11", "recapturing an unpinned entry updates its recency")
clipboard.togglePin("text-11")
expect(clipboard.records.first?.key, "text-11", "pins are also sorted by recency")
clipboard.togglePin("missing")
clipboard.remove("text-60")
expect(clipboard.records.contains { $0.key == "text-60" }, false, "individual unpinned entries can be deleted")
clipboard.clearUnpinned()
expect(clipboard.records.map(\.key), ["text-11", "pinned"], "clear-all preserves every pin")
expect(clipboard.records.allSatisfy(\.pinned), true, "clear-all removes all unpinned entries")
clipboard.remove("pinned")
expect(clipboard.records.map(\.key), ["text-11"], "individual deletion may remove a pinned entry")

var unpinOverflow = KeyTaoClipboardHistory(records: [
    KeyTaoClipboardRecord(key: "old-pin", timestamp: 0, pinned: true),
] + (1...50).map { KeyTaoClipboardRecord(key: "new-\($0)", timestamp: Double($0)) })
unpinOverflow.togglePin("old-pin")
expect(unpinOverflow.records.count, 50, "unpinning re-applies the unpinned capacity")
expect(unpinOverflow.records.contains { $0.key == "old-pin" }, false, "an old unpinned item is evicted before newer entries")
let duplicateHistory = KeyTaoClipboardHistory(records: [
    KeyTaoClipboardRecord(key: "same", text: "Old", timestamp: 1),
    KeyTaoClipboardRecord(key: "same", text: "New", timestamp: 2),
])
expect(duplicateHistory.records.count, 1, "initial clipboard records are deduplicated")
expect(duplicateHistory.records.first?.text, "New", "initial clipboard deduplication keeps the most recent value")

let clipboardLimitRecords = [KeyTaoClipboardRecord(key: "limit-pin", timestamp: 0, pinned: true)]
    + (1...210).map { KeyTaoClipboardRecord(key: "limit-\($0)", timestamp: Double($0)) }
do {
    let saved = KeyTaoClipboardHistory(records: clipboardLimitRecords, limit: 200)
    var loading = try KeyTaoClipboardHistory(data: saved.encoded(), limit: 200)
    for _ in 0..<2 {
        expect(loading.setLimit(nil), false, "unknown configuration does not trim history below two hundred entries")
        expect(loading.limit, 200, "history loading and presentation use the maximum cap before config loads")
        expect(loading.records, saved.records, "unknown configuration preserves all two hundred entries and pins")
    }
    let historyFile = FileManager.default.temporaryDirectory.appendingPathComponent("keytao-clipboard-loading-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: historyFile) }
    var editing = loading
    editing.togglePin("limit-210")
    try editing.encoded().write(to: historyFile, options: .atomic)
    expect(try KeyTaoClipboardHistory(contentsOf: historyFile, limit: 200).records, editing.records, "pinning persists while configuration is unknown")
    editing.togglePin("limit-210")
    try editing.encoded().write(to: historyFile, options: .atomic)
    expect(try KeyTaoClipboardHistory(contentsOf: historyFile, limit: 200).records, saved.records, "unpinning persists without trimming below two hundred entries while configuration is unknown")
    editing.remove("limit-209")
    try editing.encoded().write(to: historyFile, options: .atomic)
    expect(try KeyTaoClipboardHistory(contentsOf: historyFile, limit: 200).records, editing.records, "deletion persists while configuration is unknown")
    editing.clearUnpinned()
    try editing.encoded().write(to: historyFile, options: .atomic)
    expect(try KeyTaoClipboardHistory(contentsOf: historyFile, limit: 200).records, saved.records.filter(\.pinned), "clearing persists and preserves pins while configuration is unknown")
    expect(loading.setLimit(200), false, "loading the user's two hundred entry limit preserves history")
    expect(loading.records, saved.records, "the user's larger history survives config loading")
    expect(loading.setLimit(50), true, "a known smaller user limit requests persistence of its trim")
    expect(loading.records.filter { !$0.pinned }.count, 50, "a known smaller user limit trims unpinned history")
    expect(loading.records.first?.key, "limit-pin", "applying a known limit preserves pins")
} catch {
    failures.append("clipboard history before config load failed: \(error)")
}
for (requested, expected) in [(10, 10), (200, 200), (-1, 10), (201, 200)] {
    let limited = KeyTaoClipboardHistory(records: clipboardLimitRecords, limit: requested)
    expect(limited.records.count, expected + 1, "requested limit \(requested) caps only unpinned records at \(expected)")
    expect(limited.records.first?.key, "limit-pin", "requested limit \(requested) preserves an old pin")
    expect(limited.records.dropFirst().first?.key, "limit-210", "requested limit \(requested) keeps the newest unpinned item")
    expect(limited.records.last?.key, "limit-\(211 - expected)", "requested limit \(requested) evicts the oldest unpinned items")
}
var customClipboard = KeyTaoClipboardHistory(records: Array(clipboardLimitRecords.prefix(11)), limit: 10)
customClipboard.upsert(KeyTaoClipboardRecord(key: "limit-11", timestamp: 11))
expect(customClipboard.records.count, 11, "insertion applies the configured unpinned limit")
expect(customClipboard.records.contains { $0.key == "limit-1" }, false, "insertion evicts the oldest unpinned item at the configured limit")
customClipboard.togglePin("limit-2")
customClipboard.upsert(KeyTaoClipboardRecord(key: "limit-12", timestamp: 12))
expect(customClipboard.records.count, 12, "pinning frees an unpinned slot without evicting a record")
expect(customClipboard.records.filter(\.pinned).map(\.key), ["limit-2", "limit-pin"], "configured limits preserve every pin")
customClipboard.togglePin("limit-pin")
expect(customClipboard.records.count, 11, "unpinning re-applies the configured limit")
expect(customClipboard.records.contains { $0.key == "limit-pin" }, false, "unpinning an old item evicts it before recent entries")

var resizedClipboard = KeyTaoClipboardHistory(records: clipboardLimitRecords, limit: 200)
resizedClipboard.setLimit(10)
expect(resizedClipboard.records.count, 11, "lowering the limit trims existing history immediately")
expect(resizedClipboard.records.last?.key, "limit-201", "lowering the limit keeps the ten newest unpinned items")
expect(resizedClipboard.records.first?.key, "limit-pin", "lowering the limit never evicts a pin")
resizedClipboard.setLimit(-1)
expect(resizedClipboard.records.count, 11, "changing the limit clamps below ten")
resizedClipboard.setLimit(500)
for index in 211...410 {
    resizedClipboard.upsert(KeyTaoClipboardRecord(key: "limit-\(index)", timestamp: Double(index)))
}
expect(resizedClipboard.records.count, 201, "raising the limit clamps at two hundred and permits new entries")
expect(resizedClipboard.records.last?.key, "limit-211", "raised limits retain the newest two hundred unpinned items")
do {
    let restoredLimited = try KeyTaoClipboardHistory(data: resizedClipboard.encoded(), limit: 10)
    expect(restoredLimited.records.count, 11, "loading persisted history applies the current limit")
    expect(restoredLimited.records.first?.key, "limit-pin", "loading with a smaller limit preserves pins")
    expect(restoredLimited.records.last?.key, "limit-401", "loading with a smaller limit evicts oldest unpinned entries")
    var restoredInsertion = restoredLimited
    restoredInsertion.upsert(KeyTaoClipboardRecord(key: "limit-411", timestamp: 411))
    expect(restoredInsertion.records.count, 11, "restored stores keep using their configured limit on insertion")
    expect(restoredInsertion.records.last?.key, "limit-402", "restored store insertion evicts its oldest unpinned item")
} catch {
    failures.append("configured clipboard limit roundtrip failed: \(error)")
}

let mediaRecord = KeyTaoClipboardRecord(
    key: "media:image", mime: "image/png", name: "photo.png", size: 123,
    width: 30, height: 40, timestamp: 102, pinned: true
)
clipboard.upsert(mediaRecord)
let mediaRecords = (1...9).map {
    KeyTaoClipboardRecord(key: "media:\($0)", mime: "image/png", timestamp: Double($0), pinned: $0 == 1)
}
let retainedMediaKeys = ["media:1"] + (3...9).reversed().map { "media:\($0)" }
var mediaClipboard = KeyTaoClipboardHistory(records: Array(mediaRecords.dropLast()))
mediaClipboard.upsert(mediaRecords[8])
expect(mediaClipboard.records.map(\.key), retainedMediaKeys, "the ninth medium evicts the oldest unpinned medium")
do {
    let restored = try KeyTaoClipboardHistory(data: JSONEncoder().encode(mediaRecords))
    expect(restored.records.map(\.key), retainedMediaKeys, "loading legacy media history applies the eight-item cap")
} catch {
    failures.append("media clipboard cap failed: \(error)")
}
let clipboardTextByteLimit = 64 * 1024
let clipboardHistoryByteLimit = 1024 * 1024
let boundaryText = String(repeating: "a", count: clipboardTextByteLimit)
var boundedClipboard = KeyTaoClipboardHistory()
boundedClipboard.upsert(KeyTaoClipboardRecord(key: boundaryText, text: boundaryText, timestamp: 1))
expect(boundedClipboard.records.count, 1, "text at the UTF-8 byte limit is retained")
boundedClipboard.upsert(KeyTaoClipboardRecord(key: "oversized", text: boundaryText + "a", timestamp: 2))
boundedClipboard.upsert(KeyTaoClipboardRecord(key: "unicode", text: String(repeating: "😀", count: clipboardTextByteLimit / 4 + 1), timestamp: 3))
expect(boundedClipboard.records.map(\.key) == [boundaryText], true, "oversized ASCII and multibyte text are rejected")
let oversizedLegacyClipboard = KeyTaoClipboardHistory(records: [
    KeyTaoClipboardRecord(key: "legacy", text: boundaryText + "a", timestamp: 1, pinned: true),
    mediaRecord,
])
expect(oversizedLegacyClipboard.records == [mediaRecord], true, "legacy oversized text is discarded even when pinned")
do {
    // Control characters exercise JSON escaping, and real text keys duplicate the payload.
    var budgetClipboard = KeyTaoClipboardHistory()
    for index in 1...60 {
        let text = "\(index)" + String(repeating: "\u{0001}", count: 16 * 1024)
        budgetClipboard.upsert(KeyTaoClipboardRecord(key: text, text: text, timestamp: Double(index)))
    }
    expect(try budgetClipboard.encoded().count <= clipboardHistoryByteLimit, true, "serialized history stays within its total byte budget")
    expect(budgetClipboard.records.count < 50, true, "the byte budget evicts old text before the count limit")
    expect(budgetClipboard.records.first?.timestamp, 60, "byte eviction retains the newest unpinned entry")
    for record in budgetClipboard.records { budgetClipboard.togglePin(record.key) }
    for index in 61...120 {
        let text = "\(index)" + String(repeating: "\u{0001}", count: 16 * 1024)
        budgetClipboard.upsert(KeyTaoClipboardRecord(key: text, text: text, timestamp: Double(index)))
        budgetClipboard.togglePin(text)
    }
    expect(try budgetClipboard.encoded().count <= clipboardHistoryByteLimit, true, "pins cannot bypass the serialized byte budget")
    expect(budgetClipboard.records.first?.pinned, true, "byte eviction retains pinned-entry priority")
} catch {
    failures.append("clipboard byte budget failed: \(error)")
}
do {
    let restoredClipboard = try KeyTaoClipboardHistory(data: clipboard.encoded())
    expect(restoredClipboard.records, clipboard.records, "clipboard text, media metadata and pins persist through JSON")
    var restoredCleared = restoredClipboard
    restoredCleared.clearUnpinned()
    expect(restoredCleared.records, clipboard.records, "restored pins survive clear-all")
    let emptyClipboard = try KeyTaoClipboardHistory(data: KeyTaoClipboardHistory().encoded())
    expect(emptyClipboard.records.isEmpty, true, "empty clipboard history persists")
    let historyFile = FileManager.default.temporaryDirectory.appendingPathComponent("keytao-clipboard-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: historyFile) }
    try clipboard.encoded().write(to: historyFile, options: .atomic)
    var diskClipboard = try KeyTaoClipboardHistory(contentsOf: historyFile)
    expect(diskClipboard.records, clipboard.records, "clipboard history survives an atomic file write and a fresh load")
    for index in 200...260 {
        diskClipboard.upsert(KeyTaoClipboardRecord(key: "after-restart-\(index)", timestamp: Double(index)))
    }
    expect(diskClipboard.records.filter(\.pinned), clipboard.records, "restored pins survive later eviction")
    diskClipboard.clearUnpinned()
    expect(diskClipboard.records, clipboard.records, "restored pins survive clear-all after later captures")
    let oversizedData = Data(repeating: 0, count: clipboardHistoryByteLimit + 1)
    expect(try KeyTaoClipboardHistory(data: oversizedData).records.isEmpty, true, "oversized JSON is skipped before decoding")
    let handle = try FileHandle(forWritingTo: historyFile)
    try handle.truncate(atOffset: 20 * 1024 * 1024)
    try handle.close()
    expect(try KeyTaoClipboardHistory(contentsOf: historyFile).records.isEmpty, true, "a bloated legacy file is skipped before reading its contents")
    try clipboard.encoded().write(to: historyFile, options: .atomic)
    expect(try KeyTaoClipboardHistory(contentsOf: historyFile).records, clipboard.records, "valid history can be saved and loaded after skipping a bloated file")
} catch {
    failures.append("clipboard roundtrip failed: \(error)")
}
for invalidData in ["not json", "{}", "[{}]", "[{\"key\":\"missing-timestamp\"}]"] {
    do {
        _ = try KeyTaoClipboardHistory(data: Data(invalidData.utf8))
        failures.append("malformed clipboard data was accepted: \(invalidData)")
    } catch {
        checks += 1
    }
}

// Unified character search index (emoji): 0..5 name-aware ranking, Han single-char contains, shorter word > starts > data order
let emojiIndex = KeyTaoCharacterSearchIndex(entries: [
    KeyTaoCharacterSearchEntry(text: "😀", keywords: ["笑", "笑脸", "GRINNING FACE", "smile"]),
    KeyTaoCharacterSearchEntry(text: "😁", keywords: ["笑颜", "smile"]),
    KeyTaoCharacterSearchEntry(text: "😂", keywords: ["笑哭", "喜极而泣", "lol", "laugh cry"]),
    KeyTaoCharacterSearchEntry(text: "😄", keywords: ["哈哈大笑", "开心", "happy laugh"]),
    KeyTaoCharacterSearchEntry(text: "😺", keywords: ["笑脸猫", "cat smile"]),
    KeyTaoCharacterSearchEntry(text: "🧑🏽‍💻", keywords: ["程序员", "Coder"]),
])
// Single Han char matches contains in name too ("哈哈大笑" has rank 3, len 4 -> after shorter rank-3 names "笑颜","笑哭","笑脸猫")
expect(emojiIndex.search(query: "笑", recents: []), ["😀", "😁", "😂", "😺", "😄"], "single Han query ranks name exact (0) before name contains (3) ordered by shorter word")
expect(emojiIndex.search(query: "大笑", recents: []), ["😄"], "2+ char query matches contains")
expect(emojiIndex.search(query: "笑", recents: ["😂", "😁"]), ["😀", "😂", "😁", "😺", "😄"], "recents boost results within their match rank")
expect(emojiIndex.search(query: "笑", recents: ["😂", "😁", "😂"]), ["😀", "😂", "😁", "😺", "😄"], "duplicate recents preserve their first ranking")
expect(emojiIndex.search(query: "  grinning FACE\n", recents: []), ["😀"], "search normalizes query and keyword case")
expect(emojiIndex.search(query: "cat smile", recents: []), ["😺"], "multi-word query requires all space-separated words to match")
expect(emojiIndex.search(query: "cat cry", recents: []), [], "multi-word query rejects partial word matches")
expect(emojiIndex.search(query: "喜极而泣", recents: []), ["😂"], "search matches Chinese keywords")
expect(emojiIndex.search(query: "程序", recents: []), ["🧑🏽‍💻"], "search preserves joined skin-tone Unicode results")
expect(emojiIndex.search(query: "🧑🏽‍💻", recents: []), ["🧑🏽‍💻"], "search may match the complete character itself")
expect(emojiIndex.search(query: "missing", recents: ["😀"]), [], "recents do not inject unrelated results")
expect(emojiIndex.search(query: " \n", recents: ["😄", "😀", "😄"]), ["😄", "😀"], "empty queries return unique recents in recency order")
expect(emojiIndex.search(query: "笑", recents: [], limit: 2), ["😀", "😁"], "search caps ranked results")
expect(emojiIndex.search(query: "", recents: ["😄", "😀"], limit: 1), ["😄"], "empty-query recents respect the result cap")
expect(emojiIndex.search(query: "笑", recents: [], limit: 0), [], "zero result cap is a no-op")
expect(emojiIndex.search(query: "", recents: ["😀"], limit: -1), [], "negative result caps are a no-op")
expect(emojiIndex.firstKeyword(for: "😂"), "笑哭", "firstKeyword returns primary keyword for VoiceOver")
let orderedEmojiIndex = KeyTaoCharacterSearchIndex(entries: [
    KeyTaoCharacterSearchEntry(text: "😺", keywords: ["笑脸猫"]),
    KeyTaoCharacterSearchEntry(text: "😂", keywords: ["笑哭"]),
    KeyTaoCharacterSearchEntry(text: "😁", keywords: ["笑颜"]),
])
expect(orderedEmojiIndex.search(query: "笑", recents: []), ["😂", "😁", "😺"], "within same rank, shorter matching word precedes longer word, then data order")
let singleLatinIndex = KeyTaoCharacterSearchIndex(entries: [
    KeyTaoCharacterSearchEntry(text: "A", keywords: ["alpha"]),
    KeyTaoCharacterSearchEntry(text: "B", keywords: ["cat"]),
])
expect(singleLatinIndex.search(query: "a"), ["A"], "single Latin letter matches word start only, not inside 'cat'")
let tabRankIndex = KeyTaoCharacterSearchIndex(entries: [
    KeyTaoCharacterSearchEntry(text: "T", keywords: ["其他"], tabKeywords: ["数学"]),
    KeyTaoCharacterSearchEntry(text: "K", keywords: ["高等数学"]),
])
expect(tabRankIndex.search(query: "数学"), ["K", "T"], "tab label words rank 5 at best, below real keyword name match")
let manyEntries = (0..<55).map { KeyTaoCharacterSearchEntry(text: "E\($0)", keywords: ["star"]) }
expect(KeyTaoCharacterSearchIndex(entries: manyEntries).search(query: "star").count, 40, "default search limit caps at 40")

// Reference search-order.json verification against real emoji-keywords-zh.json & symbol-keywords.json
do {
    let thisDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let repoRoot = thisDir.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let expectedURL = thisDir.appendingPathComponent("search-order.json")
    let emojiDataURL = repoRoot.appendingPathComponent("crates/keytao-theme/resources/emoji-keywords-zh.json")
    let symbolDataURL = repoRoot.appendingPathComponent("crates/keytao-theme/resources/symbol-keywords.json")

    let expectedData = try Data(contentsOf: expectedURL)
    struct ExpectedSearchOrder: Decodable {
        let emoji: [String]
        let symbols: [String]
    }
    let expectedMap = try JSONDecoder().decode([String: ExpectedSearchOrder].self, from: expectedData)
    let emojiOrdered = KeyTaoCharacterSearchIndex.parseOrderedKeywordJSON(try Data(contentsOf: emojiDataURL))
    let symbolOrdered = KeyTaoCharacterSearchIndex.parseOrderedKeywordJSON(try Data(contentsOf: symbolDataURL))
    expect(emojiOrdered.count > 1000, true, "loaded full emoji-keywords-zh.json in file order (\(emojiOrdered.count) entries)")
    expect(symbolOrdered.count > 300, true, "loaded full symbol-keywords.json in file order (\(symbolOrdered.count) entries)")

    let realEmojiIndex = KeyTaoCharacterSearchIndex(orderedEntries: emojiOrdered)
    let realSymbolIndex = KeyTaoCharacterSearchIndex(orderedEntries: symbolOrdered)
    let queries = expectedMap.keys.sorted()
    for query in queries {
        let exp = expectedMap[query]!
        let actualEmoji = realEmojiIndex.search(query: query, recents: [], limit: 12)
        let actualSymbols = realSymbolIndex.search(query: query, recents: [], limit: 12)
        expect(actualEmoji, exp.emoji, "search-order emoji mismatch for '\(query)'")
        expect(actualSymbols, exp.symbols, "search-order symbols mismatch for '\(query)'")
    }

    // Measure average time of one unified search (emoji + symbols) across all 27 queries
    let iterations = 10
    let start = ProcessInfo.processInfo.systemUptime
    var totalHits = 0
    for _ in 0..<iterations {
        for query in queries {
            totalHits += realEmojiIndex.search(query: query).count
            totalHits += realSymbolIndex.search(query: query).count
        }
    }
    let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1000.0
    let avgMs = elapsedMs / Double(iterations * queries.count)
    print(String(format: "search-order benchmark: %d queries x %d runs, avg %.3f ms/search (hits=%d)", queries.count, iterations, avgMs, totalHits))
} catch {
    failures.append("search-order reference check failed: \(error)")
}

let profile = KeyTaoIMEInteractionTuning.backspaceProfile(for: .standard)
let policy = KeyTaoBackspaceRepeatPolicy(profile: profile)

expect(profile.initialDelayMs, 400, "standard initial delay")
expect(profile.intervalMs, 50, "standard repeat interval")
expect(profile.segmentThresholdMs, 1_500, "standard segment threshold")
expect(policy.repeatCount(at: 399), 0, "no repeat before initial delay")
expect(policy.repeatCount(at: 1_000), 13, "one second produces thirteen repeats after the initial deletion")
expect(policy.granularity(at: 1_499), .character, "character deletion before escalation")
expect(policy.granularity(at: 1_500), .segment, "segment deletion at escalation threshold")

expect(keyTaoTrailingDeletionSegmentLength("前文，测试"), 2, "Chinese segment")
expect(keyTaoTrailingDeletionSegmentLength("测试hello"), 5, "Latin word after Chinese")
expect(keyTaoTrailingDeletionSegmentLength("hello中文"), 2, "Chinese run after Latin")
expect(keyTaoTrailingDeletionSegmentLength("hello！"), 1, "punctuation is its own segment")
expect(keyTaoTrailingDeletionSegmentsLength("中文 hello", count: 1), 5, "one selection step covers one trailing segment")
expect(keyTaoTrailingDeletionSegmentsLength("中文 hello", count: 2), 6, "two selection steps include the preceding segment")
expect(keyTaoTrailingDeletionSegmentsLength("中文 hello", count: 3), 8, "selection steps stop at segment boundaries")

let longDeletionContext = String(repeating: "中😀e\u{301}", count: 2_000)
let boundedDeletion = keyTaoBackwardDeletionBatch(longDeletionContext, remainingLimit: 4_096)
expect(boundedDeletion.count, 4_096, "delete-all stops at the character budget")
expect(
    String(longDeletionContext.dropLast(boundedDeletion.count)) + boundedDeletion.reversed().joined(),
    longDeletionContext,
    "undo restores only the deleted suffix without duplicating the untouched prefix"
)
expect(
    keyTaoBackwardDeletionBatch("a中😀e\u{301}", remainingLimit: 2),
    ["e\u{301}", "😀"],
    "deletion batches preserve supplementary and combining characters"
)
expect(keyTaoBackwardDeletionBatch("中", remainingLimit: 0), [], "an exhausted deletion budget is a no-op")
expect(keyTaoBackwardDeletionBatch("中", remainingLimit: -1), [], "a negative deletion budget is a no-op")

let firstMarkedDocument = UUID()
let nextMarkedDocument = UUID()
var markedOwnership = KeyTaoMarkedTextOwnership()
expect(markedOwnership.belongs(to: nil), false, "unknown documents do not share marked-text ownership")
expect(markedOwnership.release(for: nil), false, "unknown documents cannot clear unowned marked text")
markedOwnership.claim(firstMarkedDocument)
expect(markedOwnership.belongs(to: nil), false, "unknown identity cannot reuse an existing document's mark")
expect(markedOwnership.release(for: nil), false, "unknown identity discards ownership without clearing host text")
expect(markedOwnership.belongs(to: firstMarkedDocument), false, "ownership stays discarded if the old document returns")
markedOwnership.claim(firstMarkedDocument)
markedOwnership.claim(nil)
expect(markedOwnership.belongs(to: nil), false, "claiming unknown identity never creates reusable ownership")
expect(markedOwnership.belongs(to: firstMarkedDocument), false, "claiming unknown identity forgets the old mark")
expect(markedOwnership.release(for: nil), false, "two unknown identities never authorize a marked-text clear")
markedOwnership.claim(firstMarkedDocument)
expect(markedOwnership.belongs(to: firstMarkedDocument), true, "mode changes see the current document's marked text")
expect(markedOwnership.belongs(to: nextMarkedDocument), false, "mode changes do not own another document's mark")
expect(markedOwnership.release(for: firstMarkedDocument), true, "the owning document may clear its marked text")
expect(markedOwnership.belongs(to: firstMarkedDocument), false, "released marked text is absent from mode-change checks")
expect(markedOwnership.release(for: firstMarkedDocument), false, "a reentrant callback cannot clear an already released mark")
markedOwnership.claim(firstMarkedDocument)
expect(markedOwnership.release(for: nextMarkedDocument), false, "a switched document must not receive the old mark's clear")
expect(markedOwnership.release(for: firstMarkedDocument), false, "discarded ownership cannot revive on a late callback")
markedOwnership.claim(nextMarkedDocument)
expect(markedOwnership.release(for: nextMarkedDocument), true, "the next document can own a fresh mark")

var replayGeneration = 0
var replayedCommands: [String] = []
keyTaoReplayPendingCommands(
    ["first", "old second"],
    isCurrent: { replayGeneration == 0 },
    perform: {
        replayedCommands.append($0)
        replayGeneration += 1
    }
)
expect(replayedCommands, ["first"], "a synchronous context reset stops an already copied startup queue")
keyTaoReplayPendingCommands(
    ["already stale"],
    isCurrent: { false },
    perform: { replayedCommands.append($0) }
)
expect(replayedCommands, ["first"], "a stale queue never invokes its first command")
keyTaoReplayPendingCommands(
    ["new first", "new second"],
    isCurrent: { true },
    perform: { replayedCommands.append($0) }
)
expect(replayedCommands, ["first", "new first", "new second"], "a stable context preserves replay order")

expect(KeyTaoBackspaceGestureMode(setting: nil), .immediate, "backspace gesture defaults to immediate deletion")
expect(KeyTaoBackspaceGestureMode(setting: "selectThenDelete"), .selectThenDelete, "selection mode parses from runtime settings")
expect(
    KeyTaoBackspaceGesturePolicy.dragCommand(mode: .immediate, currentUnits: 1, requestedUnits: 3, maximumUnits: 96),
    KeyTaoBackspaceGestureCommand(action: "delete", count: 2),
    "immediate mode deletes the forward delta"
)
expect(
    KeyTaoBackspaceGesturePolicy.dragCommand(mode: .immediate, currentUnits: 3, requestedUnits: 1, maximumUnits: 96),
    KeyTaoBackspaceGestureCommand(action: "restore", count: 2),
    "immediate mode restores the reverse delta"
)
expect(
    KeyTaoBackspaceGesturePolicy.dragCommand(mode: .selectThenDelete, currentUnits: 1, requestedUnits: 3, maximumUnits: 96),
    KeyTaoBackspaceGestureCommand(action: "select", count: 3),
    "selection mode updates the pending selection without deleting"
)
expect(
    KeyTaoBackspaceGesturePolicy.dragCommand(mode: .selectThenDelete, currentUnits: 3, requestedUnits: -2, maximumUnits: 96),
    KeyTaoBackspaceGestureCommand(action: "cancelSelection", count: 0),
    "selection mode cancels after dragging back to zero"
)
expect(
    KeyTaoBackspaceGesturePolicy.releaseCommand(mode: .selectThenDelete, selectedUnits: 3),
    KeyTaoBackspaceGestureCommand(action: "commitSelection", count: 3),
    "selection mode deletes only on release"
)

expect(
    keyTaoEnglishSchemaID(schemas: [("english", "English"), ("easy_en", "Easy English")]),
    "easy_en",
    "English schema resolution prefers easy_en"
)
expect(keyTaoEnglishSchemaID(schemas: [("english", "English")]), "english", "English schema ID fallback")
expect(keyTaoEnglishSchemaID(schemas: [("custom_easy", "Easy English")]), "custom_easy", "Easy English name fallback")
expect(keyTaoEnglishSchemaID(schemas: [("custom_english", "eNgLiSh")]), "custom_english", "English name fallback")
expect(keyTaoEnglishSchemaID(schemas: [("keytao", "键道")]), nil, "missing English schema")

let legacyAscii = keyTaoLanguageModeDecision(
    englishMode: "schema",
    englishSchemaID: nil,
    value: "ascii",
    currentSchemaID: "keytao",
    asciiMode: false
)
let legacyChinese = keyTaoLanguageModeDecision(
    englishMode: "schema",
    englishSchemaID: nil,
    value: "chinese",
    currentSchemaID: "keytao",
    asciiMode: true
)
let legacyToggle = keyTaoLanguageModeDecision(
    englishMode: "schema",
    englishSchemaID: nil,
    value: nil,
    currentSchemaID: "keytao",
    asciiMode: false
)
let configuredAscii = keyTaoLanguageModeDecision(
    englishMode: "ascii",
    englishSchemaID: "easy_en",
    value: nil,
    currentSchemaID: "keytao",
    asciiMode: false
)
let schemaEnglish = keyTaoLanguageModeDecision(
    englishMode: "schema",
    englishSchemaID: "easy_en",
    value: "ascii",
    currentSchemaID: "keytao",
    asciiMode: false
)
let schemaChinese = keyTaoLanguageModeDecision(
    englishMode: "schema",
    englishSchemaID: "easy_en",
    value: "chinese",
    currentSchemaID: "easy_en",
    asciiMode: true
)
let schemaToggleToEnglish = keyTaoLanguageModeDecision(
    englishMode: "schema",
    englishSchemaID: "easy_en",
    value: nil,
    currentSchemaID: "keytao",
    asciiMode: false
)
let schemaToggleToChinese = keyTaoLanguageModeDecision(
    englishMode: "schema",
    englishSchemaID: "easy_en",
    value: nil,
    currentSchemaID: "easy_en",
    asciiMode: false
)

expect(legacyAscii.usesEnglishSchema, false, "legacy ASCII request keeps the ascii_mode path")
expect(legacyAscii.targetEnglish, true, "legacy ASCII request enables ascii_mode")
expect(legacyChinese.targetEnglish, false, "legacy Chinese request disables ascii_mode")
expect(legacyToggle.targetEnglish, true, "legacy toggle flips ascii_mode")
expect(configuredAscii.usesEnglishSchema, false, "ASCII setting ignores an installed English schema")
expect(configuredAscii.targetEnglish, true, "ASCII setting toggles ascii_mode")
expect(schemaEnglish.usesEnglishSchema, true, "English schema selects the schema path")
expect(schemaEnglish.targetEnglish, true, "ASCII request selects the English schema")
expect(schemaChinese.targetEnglish, false, "Chinese request selects the Chinese schema")
expect(schemaToggleToEnglish.targetEnglish, true, "Chinese schema toggles to English")
for request: String? in [nil, "chinese"] {
    let decision = keyTaoLanguageModeDecision(
        englishMode: "schema", englishSchemaID: "easy_en", value: request, currentSchemaID: "keytao", asciiMode: true
    )
    expect(decision, KeyTaoLanguageModeDecision(usesEnglishSchema: false, targetEnglish: false), "leave ASCII on the current Chinese schema")
    let manual = keyTaoLanguageModeDecision(
        englishMode: "ascii", englishSchemaID: "easy_en", value: request, currentSchemaID: "easy_en", asciiMode: false
    )
    expect(manual, KeyTaoLanguageModeDecision(usesEnglishSchema: true, targetEnglish: false), "return from a manually selected English schema")
}
expect(schemaToggleToChinese.targetEnglish, false, "English schema toggles to Chinese")

let switchValues = [
    "ascii_mode": true,
    "simplification": false,
    "emoji_cn": true,
    "danzi_mode": false,
    "ascii_punct": true,
]
let switchSnapshot = keyTaoChineseSwitchSnapshot(names: Array(switchValues.keys)) {
    switchValues[$0] ?? false
}
expect(
    switchSnapshot,
    ["simplification": false, "emoji_cn": true, "danzi_mode": false, "ascii_punct": true],
    "Chinese switch snapshot and restore exclude ascii_mode"
)
expect(switchSnapshot["ascii_mode"], nil, "ascii_mode is never restored across schema changes")

let cursorTracker = KeyTaoCursorGestureTracker(startX: 100)
expect(cursorTracker.update(x: 112.5), KeyTaoCursorGestureUpdate(active: false, stepDelta: 0), "cursor gesture ignores touch noise")
expect(cursorTracker.update(x: 112.6), KeyTaoCursorGestureUpdate(active: true, stepDelta: 1), "cursor gesture activates at the threshold")
expect(cursorTracker.update(x: 120), KeyTaoCursorGestureUpdate(active: true, stepDelta: 1), "cursor gesture emits fixed forward steps")
expect(cursorTracker.update(x: 90), KeyTaoCursorGestureUpdate(active: true, stepDelta: -3), "cursor gesture emits reverse steps")

let sameKeyTracker = KeyTaoPerPointerBounceTracker<Int>()
var sameKeyCommitCount = 0
if !sameKeyTracker.isBounceDown(pointerID: 0, eventTimeMs: 0, x: 10, y: 10) { sameKeyCommitCount += 1 }
sameKeyTracker.recordUp(pointerID: 0, eventTimeMs: 25, x: 10, y: 10)
if !sameKeyTracker.isBounceDown(pointerID: 0, eventTimeMs: 85, x: 10, y: 10) { sameKeyCommitCount += 1 }
sameKeyTracker.recordUp(pointerID: 0, eventTimeMs: 110, x: 10, y: 10)
expect(sameKeyCommitCount, 2, "same-key 60ms-gap double tap commits both clean 25ms taps")

let differentKeyTracker = KeyTaoPerPointerBounceTracker<Int>()
var differentKeyCommitCount = 0
if !differentKeyTracker.isBounceDown(pointerID: 0, eventTimeMs: 0, x: 10, y: 10) { differentKeyCommitCount += 1 }
differentKeyTracker.recordUp(pointerID: 0, eventTimeMs: 25, x: 10, y: 10)
if !differentKeyTracker.isBounceDown(pointerID: 0, eventTimeMs: 55, x: 30, y: 10) { differentKeyCommitCount += 1 }
differentKeyTracker.recordUp(pointerID: 0, eventTimeMs: 80, x: 30, y: 10)
expect(differentKeyCommitCount, 2, "different-key 30ms-gap typing commits both clean 25ms taps")

let bounceTracker = KeyTaoPerPointerBounceTracker<Int>()
expect(bounceTracker.isBounceDown(pointerID: 0, eventTimeMs: 0, x: 10, y: 10), false, "first down is accepted")
bounceTracker.recordUp(pointerID: 0, eventTimeMs: 25, x: 10, y: 10)
expect(bounceTracker.isBounceDown(pointerID: 0, eventTimeMs: 45, x: 10, y: 10), true, "same-position down 20ms after up is rejected")
expect(bounceTracker.isBounceDown(pointerID: 1, eventTimeMs: 45, x: 10, y: 10), false, "a separate pointer remains independent")

expect(KeyTaoIMEInteractionTuning.isBounceDown(sinceLastUpMs: 39, distanceFromLastUp: 12.59), true, "bounce stays below both boundaries")
expect(KeyTaoIMEInteractionTuning.isBounceDown(sinceLastUpMs: 40, distanceFromLastUp: 12.59), false, "40ms down is accepted")
expect(KeyTaoIMEInteractionTuning.isBounceDown(sinceLastUpMs: 39, distanceFromLastUp: 12.6), false, "12.6pt movement is accepted")
expect(KeyTaoIMEInteractionTuning.isBounceDown(sinceLastUpMs: -1, distanceFromLastUp: 1), false, "out-of-order down is accepted")

var alternateTracker = KeyTaoAlternateSelectionTracker(startX: 100, movementThreshold: 8)
expect(alternateTracker.selectedIndex(x: 100, insideSelection: true, panelLeft: 20, itemWidth: 40, itemCount: 4), 0, "alternate defaults to first item")
expect(alternateTracker.selectedIndex(x: 106, insideSelection: true, panelLeft: 20, itemWidth: 40, itemCount: 4), 0, "touch slop preserves default alternate")
expect(alternateTracker.selectedIndex(x: 61, insideSelection: true, panelLeft: 20, itemWidth: 40, itemCount: 4), 1, "drag updates alternate selection")
expect(alternateTracker.selectedIndex(x: 61, insideSelection: false, panelLeft: 20, itemWidth: 40, itemCount: 4), nil, "release outside cancels alternate selection")

let doubleSpaceTracker = KeyTaoDoubleSpacePeriodTracker()
expect(doubleSpaceTracker.shouldReplaceSpace(nowMs: 1_000, contextBefore: "字", enabled: true, hasComposition: false), false, "first eligible space arms replacement")
expect(doubleSpaceTracker.shouldReplaceSpace(nowMs: 2_100, contextBefore: "字 ", enabled: true, hasComposition: false), true, "replacement includes the 1100ms boundary")
expect(doubleSpaceTracker.shouldReplaceSpace(nowMs: 3_000, contextBefore: "字。", enabled: true, hasComposition: false), false, "punctuation does not arm replacement")
expect(doubleSpaceTracker.shouldReplaceSpace(nowMs: 3_100, contextBefore: "字。 ", enabled: true, hasComposition: false), false, "punctuation followed by space does not replace")
expect(doubleSpaceTracker.shouldReplaceSpace(nowMs: 5_000, contextBefore: "word", enabled: true, hasComposition: false), false, "Latin text arms replacement")
expect(doubleSpaceTracker.shouldReplaceSpace(nowMs: 6_101, contextBefore: "word ", enabled: true, hasComposition: false), false, "replacement expires after 1100ms")
expect(doubleSpaceTracker.shouldReplaceSpace(nowMs: 7_000, contextBefore: "word", enabled: false, hasComposition: false), false, "disabled setting stays inactive")
expect(doubleSpaceTracker.shouldReplaceSpace(nowMs: 7_100, contextBefore: "word ", enabled: true, hasComposition: true), false, "composition stays inactive")

for hex in ["#3B73D9", "#0F9F8F", "#D87A32", "#8B5CF6", "#FFFFFF", "#000000"] {
    guard let hsv = KeyTaoColorMath.hsv(fromHex: hex) else {
        failures.append("\(hex) failed to parse")
        continue
    }
    expect(
        KeyTaoColorMath.hex(hue: hsv.hue, saturation: hsv.saturation, value: hsv.value),
        hex,
        "\(hex) survives a hex to HSV round trip"
    )
}

if let lowercase = KeyTaoColorMath.hsv(fromHex: "#3b73d9") {
    expect(
        KeyTaoColorMath.hex(hue: lowercase.hue, saturation: lowercase.saturation, value: lowercase.value),
        "#3B73D9",
        "lowercase hex round trips to the canonical uppercase form"
    )
} else {
    failures.append("#3b73d9 failed to parse")
}

expect(KeyTaoColorMath.normalizeHue(360), 0, "360 wraps to 0")
expect(KeyTaoColorMath.normalizeHue(-10), 350, "negative hue wraps forward")
expect(KeyTaoColorMath.normalizeHue(730), 10, "hue wraps repeatedly")
expect(
    KeyTaoColorMath.hex(hue: 360, saturation: 1, value: 1),
    KeyTaoColorMath.hex(hue: 0, saturation: 1, value: 1),
    "wrapped hue produces the same colour"
)

expect(KeyTaoColorMath.hex(hue: 210, saturation: 0, value: 0.5019608), "#808080", "zero saturation is grey")
expect(KeyTaoColorMath.hex(hue: 210, saturation: 1, value: 0), "#000000", "zero value is black")
expect(KeyTaoColorMath.hsv(red: 128, green: 128, blue: 128).saturation, 0, "grey has no saturation")
expect(KeyTaoColorMath.hsv(red: 0, green: 0, blue: 0).value, 0, "black has no value")

expect(KeyTaoColorMath.hex(hue: 0, saturation: 1, value: 1), "#FF0000", "hue 0 is red")
expect(KeyTaoColorMath.hex(hue: 120, saturation: 1, value: 1), "#00FF00", "hue 120 is green")
expect(KeyTaoColorMath.hex(hue: 240, saturation: 1, value: 1), "#0000FF", "hue 240 is blue")
expect(KeyTaoColorMath.hsv(red: 0, green: 0, blue: 255).hue, 240, "blue reads back as hue 240")

expect(KeyTaoColorMath.hsv(fromHex: "#12345") == nil, true, "short hex is rejected")
expect(KeyTaoColorMath.hsv(fromHex: "#GGGGGG") == nil, true, "non-hex digits are rejected")
expect(KeyTaoColorMath.hsv(fromHex: "custom") == nil, true, "the custom swatch sentinel is not a colour")
expect(KeyTaoColorMath.hsv(fromHex: "+12345") == nil, true, "a signed literal is not a colour")

// Swipe direction and command chain: 4 directions × zh/en × set/unset × below threshold (same table as Android).
do {
    func resolve(_ dx: CGFloat, _ dy: CGFloat, _ key: KeyTaoSwipeKey<String>, english: Bool, flick: Bool = true) -> String? {
        let horizontal = key.swipeLeft != nil || key.swipeRight != nil
        return keyTaoSwipeCommand(
            keyTaoSwipeDirection(dx: dx, dy: dy, threshold: 34, horizontalEnabled: horizontal),
            key: key, english: english, flickKeysEnabled: flick, tap: "tap", input: { "input:\($0)" }
        )
    }
    let set = KeyTaoSwipeKey<String>(swipeUp: "up", swipeDown: "down", swipeLeft: "left", swipeRight: "right",
                                     asciiLongPress: "asciiLongPress", longPress: "longPress", hint: "1")
    let unset = KeyTaoSwipeKey<String>(asciiLongPress: "asciiLongPress", longPress: "longPress", hint: "1")
    let moves: [(String, CGFloat, CGFloat)] = [("up", 0, -40), ("down", 0, 40), ("left", -40, 0), ("right", 40, 0), ("below threshold", 20, -20)]
    for english in [false, true] {
        let longPress = english ? "asciiLongPress" : "longPress"
        let table: [(String, KeyTaoSwipeKey<String>, [String?])] = [
            ("set", set, ["up", "down", "left", "right", "tap"]),
            ("unset", unset, [longPress, longPress, "tap", "tap", "tap"]),
        ]
        for (name, key, expected) in table {
            for (move, outcome) in zip(moves, expected) {
                expect(resolve(move.1, move.2, key, english: english), outcome, "\(name) \(move.0), english=\(english)")
            }
        }
    }
    expect(resolve(0, -40, KeyTaoSwipeKey<String>(hint: "1"), english: true), "input:1", "a 1-char hint comes before the tail")
    expect(resolve(0, -40, KeyTaoSwipeKey<String>(hint: "ab"), english: true), "tap", "a longer hint is skipped; the tail is the tap")
    expect(resolve(0, 40, KeyTaoSwipeKey<String>(), english: true), "tap", "an empty down chain ends at the tap")
    expect(resolve(0, -40, KeyTaoSwipeKey<String>(asciiLongPress: "asciiLongPress"), english: false), "tap",
           "asciiLongPress only applies in English")
    expect(resolve(0, 40, unset, english: true, flick: false), "tap", "flick keys off: an unset swipe down is the tap")
    expect(resolve(0, 40, set, english: true, flick: false), "down", "flick keys off still honours swipeDown")
    expect(resolve(0, -40, unset, english: false, flick: false), "longPress", "flick keys off leaves swipe up's chain")
    let leftOnly = KeyTaoSwipeKey<String>(swipeLeft: "left", longPress: "longPress")
    expect(resolve(-40, 0, leftOnly, english: false), "left", "a left-only key swipes left")
    expect(resolve(40, 0, leftOnly, english: false), nil as String?, "its unset right swipe does nothing")
    expect(keyTaoSwipeDirection(dx: 0, dy: -34, threshold: 34, horizontalEnabled: false), .up, "exactly the threshold is a swipe")
    expect(keyTaoSwipeDirection(dx: 0, dy: 33.5, threshold: 34, horizontalEnabled: false), .tap, "just below the threshold is a tap")
    expect(keyTaoSwipeDirection(dx: -34, dy: 0, threshold: 34, horizontalEnabled: true), .left, "exactly the threshold sideways")
    expect(keyTaoSwipeDirection(dx: 40, dy: 40, threshold: 34, horizontalEnabled: true), .down, "a diagonal tie stays vertical")
    expect(keyTaoSwipeDirection(dx: 50, dy: 40, threshold: 34, horizontalEnabled: false), .down, "no left/right: dy alone decides")
    expect(keyTaoSwipeDirection(dx: 50, dy: 10, threshold: 34, horizontalEnabled: false), .tap, "no left/right: sideways is a tap")
    expect(keyTaoAcceptsVerticalSwipeRelease(dx: 25, dy: -45, keyWidth: 32), true, "diagonal vertical flick within 45 deg is accepted")
    expect(keyTaoAcceptsVerticalSwipeRelease(dx: 50, dy: -50, keyWidth: 32), true, "45 deg cone scales with |dy|")
    expect(keyTaoAcceptsVerticalSwipeRelease(dx: 30, dy: -20, keyWidth: 32), true, "short flick accepts up to one key width horizontally")
    expect(keyTaoAcceptsVerticalSwipeRelease(dx: 90, dy: -35, keyWidth: 32), false, "wide horizontal slide-off still cancels")
    expect(keyTaoAcceptsVerticalSwipeRelease(dx: 44, dy: 13, keyWidth: 32), false, "sideways slide with small vertical drift still cancels")
}

// Unified non-linear motion curve (cubic-bezier(0.22, 1.0, 0.36, 1.0))
do {
    expect(KeyTaoMotion.easeOut(-0.5), 0, "clamps negative progress to 0")
    expect(KeyTaoMotion.easeOut(0), 0, "starts at 0")
    expect(KeyTaoMotion.easeOut(1), 1, "ends at 1")
    expect(KeyTaoMotion.easeOut(1.5), 1, "clamps overflow progress to 1")
    var previous: CGFloat = 0
    for step in 1...20 {
        let t = CGFloat(step) / 20
        let value = KeyTaoMotion.easeOut(t)
        expect(value >= previous && value <= 1, true, "monotonic non-decreasing at t=\(t)")
        previous = value
    }
    expect(KeyTaoMotion.easeOut(0.25) > 0.55, true, "emphasized ease-out moves briskly early")
    expect(KeyTaoMotion.easeOut(0.50) > 0.85, true, "emphasized ease-out settles gently")
}

// Unified character search index (symbols) + shared ranking rule with recents & tab words
do {
    let index = KeyTaoCharacterSearchIndex(entries: [
        KeyTaoCharacterSearchEntry(text: "→", keywords: ["右箭头", "箭头", "arrow", "right", "符号"]),
        KeyTaoCharacterSearchEntry(text: "↔", keywords: ["双向箭头", "左右箭头", "箭头", "arrow", "符号"]),
        KeyTaoCharacterSearchEntry(text: "¥", keywords: ["人民币", "货币", "rmb", "中文"]),
        KeyTaoCharacterSearchEntry(text: "→", keywords: ["重复条目"]),
        KeyTaoCharacterSearchEntry(text: "【", keywords: ["中括号", "括号", "bracket", "中文"]),
        KeyTaoCharacterSearchEntry(text: "＋", keywords: ["加号", "plus", "数学"]),
    ])
    expect(index.search(query: "", recents: ["↔", "¥"], limit: 10), ["↔", "¥"], "empty query returns recents in recency order")
    expect(index.search(query: "箭头", recents: [], limit: 10), ["→", "↔"], "exact Chinese keyword matches in data order")
    expect(index.search(query: "箭头", recents: ["↔"], limit: 10), ["↔", "→"], "recent symbol ranks first among equal-rank matches")
    expect(index.search(query: "ARROW", recents: [], limit: 10), ["→", "↔"], "case-insensitive English keyword match")
    expect(index.search(query: "arrow right", recents: [], limit: 10), ["→"], "multi-word English symbol query intersects words")
    expect(index.search(query: "数学", recents: [], limit: 10), ["＋"], "tab label word matches entries of the tab")
    expect(index.search(query: "→", recents: [], limit: 10), ["→"], "exact symbol match")
    expect(index.search(query: "人民", recents: [], limit: 10), ["¥"], "prefix keyword match")
    expect(index.search(query: "括号", recents: [], limit: 10), ["【"], "exact bracket match")
    expect(index.search(query: "完全不匹配", recents: [], limit: 10), [], "unmatched query returns empty")
    expect(index.firstKeyword(for: "→"), "右箭头", "symbol firstKeyword returns primary keyword")
}

// Step 2 pure browse grid layout: columns, reading order, fillers skipped, long entries, 2-row recent cap
do {
    expect(KeyTaoBrowseGridLayout.regularColumns(bodyWidth: 378), 8, "phone width uses 8 regular columns")
    expect(KeyTaoBrowseGridLayout.regularColumns(bodyWidth: 672), 12, "tablet width scales regular columns by floor(w/56)")
    expect(KeyTaoBrowseGridLayout.wideColumns(bodyWidth: 378), 4, "phone width uses 4 wide columns")
    expect(KeyTaoBrowseGridLayout.wideColumns(bodyWidth: 672), 6, "tablet width scales wide columns by floor(w/112)")

    // Empty fillers skipped, reading order preserved, max 2 rows recents
    let recents = (0..<20).map { "R\($0)" }
    let entries = ["😀", " ", "", "😃", "😄", "(^_^)", "ʕ•ᴥ•ʔ", "😁"]
    let layout = KeyTaoBrowseGridLayout.layout(
        bodyWidth: 378,
        recentTexts: recents,
        mainTexts: entries,
        forceWideMain: false
    )
    expect(layout.recentLabelRect != nil, true, "non-empty recents renders recent section")
    expect(layout.recentLabelRect?.height, 20, "recent label height is 20")
    expect(layout.dividerY != nil, true, "divider present when recents exist")
    expect(layout.recentCells.count, 16, "recents capped at 2 rows x 8 cols = 16")
    expect(layout.mainCells.map { entries[$0.index] }, ["😀", "😃", "😄", "(^_^)", "ʕ•ᴥ•ʔ", "😁"], "empty fillers skipped in reading order")
    expect(layout.mainCells[0].wide, false, "short emoji cell is regular width")
    expect(layout.mainCells[3].wide, true, "entry > 3 chars switches to wide cell")
    expect(layout.mainCells[4].wide, true, "kaomoji switches to wide cell")
    expect(abs(layout.mainCells[3].rect.width - 378.0 / 4.0) < 0.5, true, "wide cell spans 1/4 width on phone")
    expect(abs(layout.mainCells[0].rect.width - 378.0 / 8.0) < 0.5, true, "regular cell spans 1/8 width on phone")
    expect(layout.mainCells[0].rect.minX < layout.mainCells[1].rect.minX, true, "reading order flows left to right")

    // No recents: no label, no divider
    let noRecent = KeyTaoBrowseGridLayout.layout(
        bodyWidth: 378,
        recentTexts: [],
        mainTexts: ["(^_^)", "(T_T)", "(¬_¬)", "ʕ•ᴥ•ʔ", "(•̀ᴗ•́)"],
        forceWideMain: true
    )
    expect(noRecent.recentLabelRect == nil && noRecent.dividerY == nil, true, "no recents omits label and divider")
    expect(noRecent.mainCells.allSatisfy(\.wide), true, "kaomoji tab forces wide columns")
    expect(noRecent.mainCells[4].rect.minY > noRecent.mainCells[0].rect.minY, true, "5th wide cell wraps to second row in 4-col grid")
}

// Step 2 pure footer weights: with and without segment + little room height
do {
    let withSeg = KeyTaoBrowseFooterLayout.layout(
        width: 390,
        outerInset: 6,
        horizontalGap: 4,
        top: 230,
        height: 44,
        hasBothPages: true
    )
    expect(
        withSeg.slots.map(\.kind),
        [.abc, .numbers, .segmentEmoji, .segmentSymbol, .space, .backspace, .enter],
        "footer with both pages includes segment halves"
    )
    expect(withSeg.segmentTrackRect != nil, true, "segment track rect present when both pages exist")
    expect(abs((withSeg.slots.last?.rect.maxX ?? 0) - 384) < 0.5, true, "footer with segment fills exact body width")
    let unitWith = (378.0 - 5.0 * 4.0) / 10.2
    expect(abs((withSeg.segmentTrackRect?.width ?? 0) - unitWith * 2.3) < 0.5, true, "segment track has weight 2.3")
    expect(abs(withSeg.slots[4].rect.width - unitWith * 3.2) < 0.5, true, "space has weight 3.2 when segment is present")

    let withoutSeg = KeyTaoBrowseFooterLayout.layout(
        width: 390,
        outerInset: 6,
        horizontalGap: 4,
        top: 230,
        height: 44,
        hasBothPages: false
    )
    expect(
        withoutSeg.slots.map(\.kind),
        [.abc, .numbers, .space, .backspace, .enter],
        "footer without both pages omits segment"
    )
    expect(withoutSeg.segmentTrackRect == nil, true, "no segment track rect when single page")
    let unitWithout = (378.0 - 4.0 * 4.0) / 10.2
    expect(abs(withoutSeg.slots[2].rect.width - unitWithout * 5.5) < 0.5, true, "space takes segment weight (2.3 + 3.2 = 5.5)")
    expect(abs((withoutSeg.slots.last?.rect.maxX ?? 0) - 384) < 0.5, true, "footer without segment fills exact body width")

    expect(KeyTaoBrowseFooterLayout.footerHeight(totalHeight: 288, headerBottom: 44, verticalGap: 6), 44, "normal height keeps 44pt footer")
    expect(KeyTaoBrowseFooterLayout.footerHeight(totalHeight: 150, headerBottom: 44, verticalGap: 6), 36, "little room shrinks footer to 36pt floor")
}

// Step 2 search session origin restore, search language isolation, and legacy recent emoji redirect
do {
    var nav = KeyTaoKeyboardNavigation()
    nav.navigate(to: .layer(KeyTaoKeyboardLayer("symbols_emoji_recent")))
    expect(nav.layer, KeyTaoKeyboardLayer("symbols_emoji_face"), "legacy symbols_emoji_recent redirects to first emoji category")

    nav.navigate(to: .layer(KeyTaoKeyboardLayer("symbols_math")))
    var session = KeyTaoSearchSession(
        originNavigation: nav,
        originScrollY: 84,
        originTabScrollX: 42,
        keyboardEnglish: false
    )
    expect(session.searchEnglish, false, "search starts in keyboard language mode")
    session.toggleLanguage()
    expect(session.searchEnglish, true, "toggling changes search language only")
    expect(session.savedKeyboardEnglish, false, "saved keyboard mode remains untouched for restore on close")
    expect(session.originNavigation.layer, KeyTaoKeyboardLayer("symbols_math"), "origin page and tab preserved")
    expect(session.originScrollY, 84, "origin scrollY preserved")
    expect(session.originTabScrollX, 42, "origin tabScrollX preserved")
}

// Step 2 recent symbols policy with private fields and learning off
do {
    let first = KeyTaoRecentCharactersPolicy.record("→", into: ["。", "，"], isSensitive: false, learningEnabled: true)
    expect(first, ["→", "。", "，"], "recording moves symbol to front")
    let bumped = KeyTaoRecentCharactersPolicy.record("，", into: first, isSensitive: false, learningEnabled: true)
    expect(bumped, ["，", "→", "。"], "re-recording deduplicates and moves to front")
    let blockedPrivate = KeyTaoRecentCharactersPolicy.record("★", into: bumped, isSensitive: true, learningEnabled: true)
    expect(blockedPrivate, bumped, "private field does not store recent symbols")
    expect(KeyTaoRecentCharactersPolicy.visible(bumped, isSensitive: true, learningEnabled: true), [], "private field hides recent symbols")
    let blockedLearning = KeyTaoRecentCharactersPolicy.record("★", into: bumped, isSensitive: false, learningEnabled: false)
    expect(blockedLearning, bumped, "learning off does not store recent symbols")
    expect(KeyTaoRecentCharactersPolicy.visible(bumped, isSensitive: false, learningEnabled: false), [], "learning off hides recent symbols")
}

// Contrast guard & unified panel typography tests
do {
    let white = KeyTaoRgba(red: 255, green: 255, blue: 255)
    let black = KeyTaoRgba(red: 12, green: 14, blue: 18)
    let softLightPill = KeyTaoRgba(red: 230, green: 234, blue: 238) // windows11 light
    let softDarkPill = KeyTaoRgba(red: 54, green: 63, blue: 70) // windows11 dark
    let sakuraPill = KeyTaoRgba(red: 201, green: 72, blue: 111) // sakura-plum light
    let terminalPill = KeyTaoRgba(red: 51, green: 255, blue: 102) // terminal dark

    // White foreground on pale light pill must be replaced with readable dark ink
    let fixedOnLight = KeyTaoColorMath.readableForeground(preferred: white, over: softLightPill)
    expect(KeyTaoColorMath.contrastRatio(fixedOnLight, softLightPill) >= 4.5, true, "white on pale light pill gets >= 4.5 contrast")

    // Black foreground on dark pill must be replaced with readable light ink
    let fixedOnDark = KeyTaoColorMath.readableForeground(preferred: black, over: softDarkPill)
    expect(KeyTaoColorMath.contrastRatio(fixedOnDark, softDarkPill) >= 4.5, true, "dark on dark pill gets >= 4.5 contrast")

    // Solid-accent themes keep their own readable ink
    let onSakura = KeyTaoColorMath.readableForeground(preferred: white, over: sakuraPill)
    expect(onSakura, white, "white on sakura pill stays white")
    let onTerminal = KeyTaoColorMath.readableForeground(preferred: black, over: terminalPill)
    expect(onTerminal, black, "black on terminal neon pill stays black")

    // Readable accent skips invisible white-on-light or black-on-dark selectedLabelColor
    let accentOnLight = KeyTaoColorMath.readableAccent(
        candidates: [white, sakuraPill],
        over: softLightPill,
        fallbackForeground: black
    )
    expect(accentOnLight, sakuraPill, "readableAccent skips white on light and picks contrasting accent")
    expect(KeyTaoColorMath.contrastRatio(accentOnLight, softLightPill) >= 3.0, true, "accent contrast >= 3.0 on light")

    let accentOnDark = KeyTaoColorMath.readableAccent(
        candidates: [black, terminalPill],
        over: softDarkPill,
        fallbackForeground: white
    )
    expect(accentOnDark, terminalPill, "readableAccent skips dark on dark and picks bright accent")

    // Unified panel typography follows candidate scale gently and stays compact
    let primaryDefault = KeyTaoPanelTypography.primarySize(candidateFontScale: 1.0, themeFontScale: 1.0)
    let secondaryDefault = KeyTaoPanelTypography.secondarySize(candidateFontScale: 1.0, themeFontScale: 1.0)
    let primarySmall = KeyTaoPanelTypography.primarySize(candidateFontScale: 0.8, themeFontScale: 1.0)
    let primaryLarge = KeyTaoPanelTypography.primarySize(candidateFontScale: 1.4, themeFontScale: 1.0)
    let primaryExtreme = KeyTaoPanelTypography.primarySize(candidateFontScale: 2.0, themeFontScale: 1.5)
    expect(primaryDefault, 14.0, "default panel primary text matches settings 14pt")
    expect(secondaryDefault, 12.0, "default panel secondary text matches settings 12pt")
    expect(primarySmall < primaryDefault && primarySmall >= 12.5, true, "smaller candidate scale gently shrinks panel text")
    expect(primaryLarge > primaryDefault && primaryLarge <= 16.0, true, "larger candidate scale gently grows panel text without becoming oversized")
    expect(primaryExtreme <= 16.0, true, "extreme scale is capped at 16pt")
}

// Clipboard suggestion single-offer, persistence, dismissal, and expiry parity with Android
do {
    let suiteName = "ink.rea.keytao.tests.clipboard.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)
    defer { defaults?.removePersistentDomain(forName: suiteName) }

    var tracker = KeyTaoClipboardSuggestionTracker()
    let first = tracker.evaluateOffer(text: "验证码 123456", changeCount: 7, now: 1000, timeoutSec: 30, enabled: true)
    expect(first?.text, "验证码 123456", "fresh clipboard text is offered once")
    expect(first?.copiedAt, 1000, "fresh clipboard offer records observation timestamp")
    tracker.save(to: defaults)

    // Reopening the keyboard extension reloads persisted tracker state and must not re-offer the same item.
    var reloaded = KeyTaoClipboardSuggestionTracker()
    reloaded.load(from: defaults)
    let second = reloaded.evaluateOffer(text: "验证码 123456", changeCount: 7, now: 1005, timeoutSec: 30, enabled: true)
    expect(second == nil, true, "reloading keyboard extension does not re-offer already offered clipboard item")
    expect(reloaded.observedAt, 1000, "reloaded tracker preserves original observation timestamp")

    // Observing without offering (e.g. opening clipboard panel) records timestamp; after timeout it must not offer.
    let manualObservedAt = reloaded.observe(text: "稍后粘贴", changeCount: 8, now: 2000)
    expect(manualObservedAt, 2000, "manual observe records timestamp for new changeCount")
    let expired = reloaded.evaluateOffer(text: "稍后粘贴", changeCount: 8, now: 2035, timeoutSec: 30, enabled: true)
    expect(expired == nil, true, "expired clipboard item is not offered after timeoutSec")

    // New copy resets observation and is offered once; dismiss prevents re-offer.
    let fresh = reloaded.evaluateOffer(text: "新复制内容", changeCount: 9, now: 2100, timeoutSec: 30, enabled: true)
    expect(fresh?.text, "新复制内容", "new changeCount is offered")
    reloaded.markDismissedCurrent()
    reloaded.save(to: defaults)
    var afterDismiss = KeyTaoClipboardSuggestionTracker()
    afterDismiss.load(from: defaults)
    expect(afterDismiss.evaluateOffer(text: "新复制内容", changeCount: 9, now: 2102, timeoutSec: 30, enabled: true) == nil, true, "dismissed item is never re-offered")

    // Same changeCount after reboot with different text is treated as new.
    let differentText = afterDismiss.evaluateOffer(text: "重启后的新内容", changeCount: 9, now: 2110, timeoutSec: 30, enabled: true)
    expect(differentText?.text, "重启后的新内容", "different text fingerprint with same changeCount is treated as new")

    // Blank or disabled never offers.
    expect(afterDismiss.evaluateOffer(text: "   \n", changeCount: 10, now: 2120, timeoutSec: 30, enabled: true) == nil, true, "blank text is never offered")
    expect(afterDismiss.evaluateOffer(text: "关闭建议", changeCount: 11, now: 2120, timeoutSec: 30, enabled: false) == nil, true, "disabled setting never offers")
}

// Round-corner hint inset (spec 407) and pressed toolbar button foreground readability.
do {
    let sharp = keyTaoKeyHintInset(cornerRadius: 6, keyWidth: 34)
    expect(abs(sharp.x - 5) < 0.001 && abs(sharp.y - 3) < 0.001, true, "sharp corner keeps (5, 3) hint inset")

    let blank = keyTaoKeyHintInset(cornerRadius: 16, keyWidth: 34)
    expect(abs(blank.x - 8.6) < 0.001 && abs(blank.y - 4.44) < 0.001, true, "blank radius 16 insets hint to (8.6, 4.44)")

    let capsuleNarrow = keyTaoKeyHintInset(cornerRadius: 24, keyWidth: 34)
    expect(abs(capsuleNarrow.x - 9.05) < 0.001 && abs(capsuleNarrow.y - 4.62) < 0.001, true, "narrow capsule clamps by keyWidth/2")

    let capsuleWide = keyTaoKeyHintInset(cornerRadius: 24, keyWidth: 80)
    expect(abs(capsuleWide.x - 12.2) < 0.001 && abs(capsuleWide.y - 5.88) < 0.001, true, "wide capsule insets by radius-8")

    let darkInk = KeyTaoRgba(red: 0x2F, green: 0x2A, blue: 0x25, alpha: 255)
    let paleCream = KeyTaoRgba(red: 0xFB, green: 0xF4, blue: 0xE6, alpha: 255)
    let ridgeBarBg = KeyTaoRgba(red: 0xEF, green: 0xE9, blue: 0xDB, alpha: 255)
    let ridgeIdle = KeyTaoRgba(red: 0xFB, green: 0xF7, blue: 0xEC, alpha: 0x59)
    let ridgeSel = KeyTaoRgba(red: 0xA9, green: 0x2C, blue: 0x1D, alpha: 255)
    let ridgePrs = KeyTaoRgba(red: 0xFB, green: 0xF7, blue: 0xEC, alpha: 0xCC)

    let ridgePressedFg = KeyTaoColorMath.toolbarButtonForeground(
        foreground: darkInk,
        selectedForeground: paleCream,
        buttonBackground: ridgeIdle,
        activeBackground: ridgeIdle,
        selectedBackground: ridgeSel,
        pressedBackground: ridgePrs,
        barBackground: ridgeBarBg,
        pressed: true
    )
    expect(ridgePressedFg, darkInk, "ridge light pressed toolbar keeps dark foreground over pale pressedBackground")

    let unchangedFg = KeyTaoColorMath.toolbarButtonForeground(
        foreground: KeyTaoRgba(red: 0x50, green: 0x50, blue: 0x50, alpha: 255),
        selectedForeground: KeyTaoRgba(red: 0xFF, green: 0xFF, blue: 0xFF, alpha: 255),
        buttonBackground: ridgeIdle,
        activeBackground: ridgeIdle,
        selectedBackground: ridgeSel,
        pressedBackground: ridgeIdle,
        barBackground: ridgeBarBg,
        pressed: true
    )
    expect(unchangedFg, KeyTaoRgba(red: 0x50, green: 0x50, blue: 0x50, alpha: 255), "unchanged pressedBackground keeps toolbar.foreground")

    let macBlue = KeyTaoRgba(red: 0x1E, green: 0x6B, blue: 0xFC, alpha: 255)
    let macFg = KeyTaoColorMath.toolbarButtonForeground(
        foreground: KeyTaoRgba(red: 0x1D, green: 0x1D, blue: 0x1F, alpha: 255),
        selectedForeground: KeyTaoRgba(red: 0xFF, green: 0xFF, blue: 0xFF, alpha: 255),
        buttonBackground: KeyTaoRgba(red: 0, green: 0, blue: 0, alpha: 0),
        activeBackground: KeyTaoRgba(red: 0, green: 0, blue: 0, alpha: 0),
        selectedBackground: macBlue,
        pressedBackground: macBlue,
        barBackground: KeyTaoRgba(red: 0xEC, green: 0xEC, blue: 0xEE, alpha: 255),
        pressed: true
    )
    expect(macFg, KeyTaoRgba(red: 0xFF, green: 0xFF, blue: 0xFF, alpha: 255), "pressed == selected uses selectedForeground when readable")

    let darkPrs = KeyTaoRgba(red: 0x14, green: 0x14, blue: 0x18, alpha: 255)
    let rescued = KeyTaoColorMath.toolbarButtonForeground(
        foreground: KeyTaoRgba(red: 0x20, green: 0x20, blue: 0x24, alpha: 255),
        selectedForeground: KeyTaoRgba(red: 0x22, green: 0x22, blue: 0x26, alpha: 255),
        buttonBackground: ridgeIdle,
        activeBackground: ridgeIdle,
        selectedBackground: ridgeSel,
        pressedBackground: darkPrs,
        barBackground: ridgeBarBg,
        pressed: true
    )
    let surface = KeyTaoColorMath.compositeOver(KeyTaoColorMath.deepened(darkPrs, factor: 0.14), background: ridgeBarBg)
    expect(KeyTaoColorMath.contrastRatio(rescued, surface) >= 4.5, true, "unreadable pair falls back to >= 4.5:1")
}

// Two-line candidate bar layout: bar heights 36..60 (plus 32 floating floor) x scales 0.85 / 1 / 1.5.
do {
    let heights: [CGFloat] = [32, 36, 40, 44, 50, 56, 60]
    let scales: [CGFloat] = [0.85, 1.0, 1.5]
    for height in heights {
        for scale in scales {
            let layout = KeyTaoCandidateBarTwoLineLayout.compute(barHeight: height, fontScale: scale)
            expect(layout.preeditTop >= 0, true, "h=\(height) s=\(scale): preeditTop inside bar")
            expect(layout.preeditHeight > 0, true, "h=\(height) s=\(scale): preeditHeight positive")
            expect(layout.candidateHeight > 0, true, "h=\(height) s=\(scale): candidateHeight positive")
            expect(layout.preeditBottom < layout.candidateTop, true, "h=\(height) s=\(scale): positive gap between preedit and candidates (no overlap)")
            expect(layout.candidateBottom <= height + 0.001, true, "h=\(height) s=\(scale): candidate row stays inside bar")
            expect(
                layout.preeditFontSize * KeyTaoCandidateBarTwoLineLayout.preeditLineHeightFactor <= layout.preeditHeight + 0.001,
                true,
                "h=\(height) s=\(scale): preedit glyph height fits preedit line"
            )
            expect(
                layout.candidateFontSize * KeyTaoCandidateBarTwoLineLayout.cjkLineHeightFactor <= layout.candidateHeight + 0.001,
                true,
                "h=\(height) s=\(scale): candidate glyph height fits candidate line"
            )
            expect(
                layout.candidateLabelSize * KeyTaoCandidateBarTwoLineLayout.cjkLineHeightFactor <= layout.candidateHeight + 0.001,
                true,
                "h=\(height) s=\(scale): candidate label fits candidate line"
            )
            expect(
                layout.candidateCommentSize * KeyTaoCandidateBarTwoLineLayout.cjkLineHeightFactor <= layout.candidateHeight + 0.001,
                true,
                "h=\(height) s=\(scale): candidate comment fits candidate line"
            )
            if height < KeyTaoCandidateBarTwoLineLayout.nominalBarHeight {
                let preeditRatio = layout.preeditHeight / KeyTaoCandidateBarTwoLineLayout.nominalPreeditHeight
                let candidateRatio = layout.candidateHeight / KeyTaoCandidateBarTwoLineLayout.nominalCandidateHeight
                expect(
                    abs(preeditRatio - candidateRatio) < 0.01,
                    true,
                    "h=\(height) s=\(scale): shorter bar shrinks both lines evenly"
                )
            }
        }
    }
    let nominal = KeyTaoCandidateBarTwoLineLayout.compute(barHeight: 50, fontScale: 1.0)
    expect(nominal.preeditFontSize, 11, "nominal 50pt bar uses 11pt preedit font")
    expect(nominal.preeditHeight, 14, "nominal 50pt bar uses 14pt preedit line")
    let small = KeyTaoCandidateBarTwoLineLayout.compute(barHeight: 36, fontScale: 0.85)
    let mid = KeyTaoCandidateBarTwoLineLayout.compute(barHeight: 36, fontScale: 1.0)
    let large = KeyTaoCandidateBarTwoLineLayout.compute(barHeight: 36, fontScale: 1.5)
    expect(small.candidateFontSize < mid.candidateFontSize && mid.candidateFontSize < large.candidateFontSize, true,
           "scales 0.85 < 1.0 < 1.5 stay monotonically ordered even at 36pt")
}

// Preedit head truncation and internal caret positioning.
do {
    let measure: (String) -> CGFloat = { CGFloat($0.count) * 7 }
    let short = keyTaoFitPreedit("jin tian", cursor: 8, maxWidth: 100, measure: measure)
    expect(short, KeyTaoVisiblePreedit(text: "jin tian", caretScalarOffset: nil), "short code fits with no internal caret at end")

    let midCaret = keyTaoFitPreedit("jin tian", cursor: 3, maxWidth: 100, measure: measure)
    expect(midCaret, KeyTaoVisiblePreedit(text: "jin tian", caretScalarOffset: 3), "internal caret reports scalar offset")

    let longCode = "jin tian tian qi zhen hao wo men qu gong yuan"
    let truncated = keyTaoFitPreedit(longCode, cursor: longCode.unicodeScalars.count, maxWidth: 70, measure: measure)
    expect(truncated.text.hasPrefix("…"), true, "long code loses its beginning with ellipsis")
    expect(truncated.text.hasSuffix("gong yuan"), true, "long code keeps its end visible")
    expect(measure(truncated.text) <= 70, true, "truncated code fits within maxWidth")
    expect(truncated.caretScalarOffset, nil, "caret at end of long code stays hidden")

    let longCaret = keyTaoFitPreedit(longCode, cursor: longCode.unicodeScalars.count - 4, maxWidth: 70, measure: measure)
    expect(longCaret.caretScalarOffset, longCaret.text.unicodeScalars.count - 4, "caret inside visible tail maps to shifted offset")
}

// Globe overlay button placement and no-op guard (prevents layout loops).
do {
    let globe = CGRect(x: 4, y: 230, width: 26, height: 48)
    let wideGlobe = CGRect(x: 4, y: 230, width: 42, height: 48)

    let hiddenNoKey = KeyTaoInputModeSwitchOverlayPolicy.resolve(needsInputModeSwitchKey: false, globeKeyFrameInHost: globe)
    expect(hiddenNoKey, .init(isHidden: true, frame: nil), "hidden when system does not need globe key")

    let hiddenNoGlobe = KeyTaoInputModeSwitchOverlayPolicy.resolve(needsInputModeSwitchKey: true, globeKeyFrameInHost: nil)
    expect(hiddenNoGlobe, .init(isHidden: true, frame: nil), "hidden when no globe key is drawn (panel/emoji)")

    let hiddenEmpty = KeyTaoInputModeSwitchOverlayPolicy.resolve(needsInputModeSwitchKey: true, globeKeyFrameInHost: .zero)
    expect(hiddenEmpty, .init(isHidden: true, frame: nil), "hidden when globe frame is empty")

    let shown = KeyTaoInputModeSwitchOverlayPolicy.resolve(needsInputModeSwitchKey: true, globeKeyFrameInHost: globe)
    expect(shown, .init(isHidden: false, frame: globe), "shown on exact drawn globe frame")

    expect(
        KeyTaoInputModeSwitchOverlayPolicy.needsUpdate(
            currentHidden: false, currentFrame: globe, isTopmost: true, target: shown
        ),
        false,
        "unchanged visible frame and z-order is a no-op"
    )
    expect(
        KeyTaoInputModeSwitchOverlayPolicy.needsUpdate(
            currentHidden: true, currentFrame: globe, isTopmost: true, target: hiddenNoGlobe
        ),
        false,
        "already hidden button is a no-op"
    )
    expect(
        KeyTaoInputModeSwitchOverlayPolicy.needsUpdate(
            currentHidden: false, currentFrame: wideGlobe, isTopmost: true, target: shown
        ),
        true,
        "narrowed globe frame triggers update"
    )
    expect(
        KeyTaoInputModeSwitchOverlayPolicy.needsUpdate(
            currentHidden: true, currentFrame: globe, isTopmost: true, target: shown
        ),
        true,
        "reappearing globe key unhides button"
    )
    expect(
        KeyTaoInputModeSwitchOverlayPolicy.needsUpdate(
            currentHidden: false, currentFrame: globe, isTopmost: false, target: shown
        ),
        true,
        "covered button updates z-order"
    )
}

// Feedback overlay dirty-rect union and release-cleaning rule.
do {
    var state = KeyTaoFeedbackOverlayDirtyState()
    let b1 = CGRect(x: 10, y: 120, width: 50, height: 65)
    let b2 = CGRect(x: 70, y: 120, width: 50, height: 65)
    let b3 = CGRect(x: 300, y: 120, width: 50, height: 65)

    expect(state.sync(currentRect: nil), .init(isHidden: true, dirtyRect: nil), "idle stays hidden with no dirty rect")
    expect(state.sync(currentRect: b1), .init(isHidden: false, dirtyRect: b1), "first bubble invalidates only its own rect")
    expect(state.sync(currentRect: b1), .init(isHidden: false, dirtyRect: b1), "in-place preview update invalidates only b1")
    expect(state.sync(currentRect: b2), .init(isHidden: false, dirtyRect: b1.union(b2)), "moving bubble invalidates union of old and new")

    // Two-thumb press then first release: union cleans old bubble while keeping remaining bubble.
    expect(state.sync(currentRect: b1.union(b2)), .init(isHidden: false, dirtyRect: b1.union(b2)), "two thumbs union both bubbles")
    expect(state.sync(currentRect: b2), .init(isHidden: false, dirtyRect: b1.union(b2)), "releasing first thumb invalidates union to erase b1")

    // Last release cleans b2 and hides overlay.
    expect(state.sync(currentRect: nil), .init(isHidden: true, dirtyRect: b2), "last release requests cleaning of b2 and hides")
    // If UIKit skipped draw while hidden, next press still includes b2 so no ghost remains.
    expect(state.sync(currentRect: b3), .init(isHidden: false, dirtyRect: b2.union(b3)), "uncleaned hidden rect unions with next press")

    // When draw actually clears the released rect, the next press redraws only its own rect.
    expect(state.sync(currentRect: nil), .init(isHidden: true, dirtyRect: b3), "release schedules clean of b3")
    state.didDraw(rect: b3, currentRect: nil)
    expect(state.sync(currentRect: b1), .init(isHidden: false, dirtyRect: b1), "after draw clears b3, next press invalidates only b1")

    state.reset()
    expect(state.sync(currentRect: nil), .init(isHidden: true, dirtyRect: nil), "reset clears pending painted rect")
}

// iOS pasteboard changeCount monitor and multi-item planner.
do {
    var monitor = KeyTaoClipboardChangeMonitor()
    let allowed = KeyTaoClipboardAccessPolicy(historyEnabled: true, hideSensitive: true, isSensitive: false)
    let sensitiveBlocked = KeyTaoClipboardAccessPolicy(historyEnabled: true, hideSensitive: true, isSensitive: true)
    let sensitiveAllowed = KeyTaoClipboardAccessPolicy(historyEnabled: true, hideSensitive: false, isSensitive: true)
    let historyOff = KeyTaoClipboardAccessPolicy(historyEnabled: false, hideSensitive: true, isSensitive: false)

    expect(monitor.shouldPoll(visible: true, hasFullAccess: true, configLoaded: true, access: allowed), true,
           "polling runs when visible, full access, config loaded, and allowed")
    expect(monitor.shouldPoll(visible: false, hasFullAccess: true, configLoaded: true, access: allowed), false,
           "polling stops while keyboard is hidden")
    expect(monitor.shouldPoll(visible: true, hasFullAccess: false, configLoaded: true, access: allowed), false,
           "polling stops without Full Access")
    expect(monitor.shouldPoll(visible: true, hasFullAccess: true, configLoaded: false, access: allowed), false,
           "polling waits until config loads")
    expect(monitor.shouldPoll(visible: true, hasFullAccess: true, configLoaded: true, access: historyOff), false,
           "polling stops when clipboard history is off")
    expect(monitor.shouldPoll(visible: true, hasFullAccess: true, configLoaded: true, access: sensitiveBlocked), false,
           "polling stops in sensitive fields when hideSensitive is on")
    expect(monitor.shouldPoll(visible: true, hasFullAccess: true, configLoaded: true, access: sensitiveAllowed), true,
           "polling stays on in sensitive fields when hideSensitive is off")

    expect(monitor.beginReadIfChanged(changeCount: 10, visible: true, hasFullAccess: true, configLoaded: true, access: allowed), true,
           "first observed changeCount triggers a read")
    expect(monitor.beginReadIfChanged(changeCount: 10, visible: true, hasFullAccess: true, configLoaded: true, access: allowed), false,
           "unchanged changeCount never re-reads pasteboard content")
    expect(monitor.beginReadIfChanged(changeCount: 11, visible: true, hasFullAccess: true, configLoaded: true, access: allowed), true,
           "incremented changeCount triggers a read for the new copy")
    expect(monitor.beginReadIfChanged(changeCount: 12, visible: true, hasFullAccess: true, configLoaded: true, access: sensitiveBlocked), false,
           "sensitive field refuses to read or advance observed changeCount")
    expect(monitor.lastObservedChangeCount, 11, "blocked read leaves lastObservedChangeCount intact")

    monitor.suppress(changeCount: 12)
    expect(monitor.beginReadIfChanged(changeCount: 12, visible: true, hasFullAccess: true, configLoaded: true, access: allowed), false,
           "suppressed changeCount is not re-read after clear/delete/sensitive field")
    expect(monitor.beginReadIfChanged(changeCount: 13, visible: true, hasFullAccess: true, configLoaded: true, access: allowed), true,
           "new copy increments changeCount and clears suppression")

    monitor.rewindIfMatching(changeCount: 13)
    expect(monitor.beginReadIfChanged(changeCount: 13, visible: true, hasFullAccess: true, configLoaded: true, access: allowed), true,
           "aborted read rewinds so next check can retry")

    // Multi-item pasteboard plan: texts, compressed image preference, mixed order, limits.
    let multiText = KeyTaoClipboardPasteboardPlan.build(
        itemTypes: [
            ["public.utf8-plain-text"],
            ["public.utf8-plain-text", "public.rtf"],
            ["public.plain-text"],
        ],
        historyLimit: 50
    )
    expect(multiText.items, [
        .init(index: 0, kind: .text(typeIdentifier: "public.utf8-plain-text")),
        .init(index: 1, kind: .text(typeIdentifier: "public.utf8-plain-text")),
        .init(index: 2, kind: .text(typeIdentifier: "public.plain-text")),
    ], "multi-text pasteboard plans every text entry in order")

    let multiImages = KeyTaoClipboardPasteboardPlan.build(
        itemTypes: [
            ["public.tiff", "public.heic", "public.jpeg"],
            ["public.tiff", "public.png"],
            ["public.file-url"],
            ["public.utf8-plain-text"],
            ["public.jpeg"],
        ],
        historyLimit: 50
    )
    expect(multiImages.items, [
        .init(index: 0, kind: .media(typeIdentifier: "public.heic", mime: "image/heic", fileExtension: "heic")),
        .init(index: 1, kind: .media(typeIdentifier: "public.png", mime: "image/png", fileExtension: "png")),
        .init(index: 3, kind: .text(typeIdentifier: "public.utf8-plain-text")),
        .init(index: 4, kind: .media(typeIdentifier: "public.jpeg", mime: "image/jpeg", fileExtension: "jpg")),
    ], "mixed pasteboard prefers compressed image UTIs, skips file URLs, and preserves order")

    let cappedImages = KeyTaoClipboardPasteboardPlan.build(
        itemTypes: Array(repeating: ["public.png"], count: 12),
        historyLimit: 50,
        mediaLimit: KeyTaoClipboardHistory.maxMediaCount
    )
    expect(cappedImages.items.count, KeyTaoClipboardHistory.maxMediaCount,
           "multi-image pasteboard stops at the media limit without reading excess items")

    // Verify itemTimestamp preserves exact multi-item order through KeyTaoClipboardHistory JSON round-trip.
    var history = KeyTaoClipboardHistory(limit: 50)
    let base: TimeInterval = 1_700_000_000
    for (idx, text) in ["Alpha", "Beta", "Gamma"].enumerated() {
        history.upsert(KeyTaoClipboardRecord(
            key: text,
            text: text,
            timestamp: KeyTaoClipboardPasteboardPlan.itemTimestamp(baseTimestamp: base, index: idx)
        ))
    }
    expect(history.records.map(\.key), ["Alpha", "Beta", "Gamma"],
           "multi-item timestamps preserve pasteboard order inside KeyTaoClipboardHistory")
    if let encoded = try? history.encoded(),
       let decoded = try? KeyTaoClipboardHistory(data: encoded, limit: 50) {
        expect(decoded.records.map(\.key), ["Alpha", "Beta", "Gamma"],
               "KeyTaoClipboardHistory file format and multi-item order survive JSON round-trip")
    } else {
        failures.append("KeyTaoClipboardHistory failed JSON round-trip")
    }

    // Multi-copy suggestion bar offers, consumption, relative timestamps, and shift touch guard.
    var tracker = KeyTaoClipboardSuggestionTracker()
    let now: TimeInterval = 1_798_612_200 // 2026-12-30 14:30:00 +0800
    let records = [
        KeyTaoClipboardRecord(key: "old-pin", text: "old-pin", timestamp: now - 120, pinned: true),
        KeyTaoClipboardRecord(key: "c1", text: "c1", timestamp: now - 25),
        KeyTaoClipboardRecord(key: "c2", text: "c2", timestamp: now - 20),
        KeyTaoClipboardRecord(key: "c3", text: "c3", timestamp: now - 15),
        KeyTaoClipboardRecord(key: "c4", text: "c4", timestamp: now - 10),
        KeyTaoClipboardRecord(key: "c5", text: "c5", timestamp: now - 5),
        KeyTaoClipboardRecord(key: "c6", text: "c6", timestamp: now - 1),
        KeyTaoClipboardRecord(key: "media:img", mime: "image/png", name: "a.png", size: 100, timestamp: now - 2),
    ]
    let offers = tracker.eligibleOffers(from: records, now: now, timeoutSec: 30, enabled: true)
    expect(offers.map(\.key), ["c6", "c5", "c4", "c3", "c2"],
           "bar offers up to 5 recent text copies newest-first and skips images on iOS")
    tracker.markConsumed([offers[0]])
    let afterTap = tracker.eligibleOffers(from: records, now: now, timeoutSec: 30, enabled: true)
    expect(afterTap.map(\.key), ["c5", "c4", "c3", "c2", "c1"],
           "consuming one chip removes only that chip and leaves the rest")
    tracker.markConsumed(afterTap)
    expect(tracker.eligibleOffers(from: records, now: now, timeoutSec: 30, enabled: true), [],
           "dismissing consumes all offered chips")

    var tzCal = Calendar(identifier: .gregorian)
    tzCal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    expect(keyTaoFormatClipboardRelativeTime(timestamp: 0, now: now, calendar: tzCal), "", "zero timestamp hides label")
    expect(keyTaoFormatClipboardRelativeTime(timestamp: now - 15, now: now, calendar: tzCal), "刚刚", "under 1m shows 刚刚")
    expect(keyTaoFormatClipboardRelativeTime(timestamp: now - 60, now: now, calendar: tzCal), "1 分钟前", "1m shows 1 分钟前")
    expect(keyTaoFormatClipboardRelativeTime(timestamp: now - 150, now: now, calendar: tzCal), "2 分钟前", "2m shows 2 分钟前")
    expect(keyTaoFormatClipboardRelativeTime(timestamp: now - 24 * 3600, now: now, calendar: tzCal), "昨天", "yesterday shows 昨天")

    var guardState = KeyTaoClipboardSuggestionTouchGuard(shiftLockoutSec: 0.24)
    expect(guardState.beginPress(chipID: "a", chipMinX: 100, now: 10.0), true, "stationary press begins")
    expect(guardState.canActivate(chipID: "a", currentChipMinX: 100), true, "stationary tap activates")
    expect(guardState.beginPress(chipID: "b", chipMinX: 120, now: 11.0), true, "press on chip b begins")
    expect(guardState.canActivate(chipID: "b", currentChipMinX: 40), false, "shifted chip never activates")
    guardState.recordShift(now: 12.0)
    expect(guardState.beginPress(chipID: "c", chipMinX: 40, now: 12.1), false, "tap during shift lockout is blocked")
    expect(guardState.beginPress(chipID: "c", chipMinX: 40, now: 12.3), true, "tap after shift lockout succeeds")

    // M11: touch cancel invalidates press and signals pending expiry prune to run immediately.
    expect(guardState.beginPress(chipID: "d", chipMinX: 40, now: 13.0), true, "press on chip d begins")
    expect(guardState.onTouchCancelled(prunePending: true), true, "touch cancel flushes pending expiry prune")
    expect(guardState.canActivate(chipID: "d", currentChipMinX: 40), false, "cancelled press cannot activate")
    expect(guardState.onTouchCancelled(prunePending: false), false, "touch cancel without pending prune returns false")

    // M1 & M8: KeyTaoClipboardChangeMonitor persists lastObservedChangeCount, suppressedChangeCount,
    // and bounded deletedFingerprints across controller recreations via App Group UserDefaults.
    let suiteName = "ink.rea.keytao.test.clipboard-monitor.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    var persisted = KeyTaoClipboardChangeMonitor()
    expect(persisted.beginReadIfChanged(changeCount: 100, visible: true, hasFullAccess: true, configLoaded: true, access: allowed), true,
           "initial changeCount 100 reads once")
    persisted.markDeleted(fingerprint: KeyTaoClipboardChangeMonitor.textFingerprint("secret"))
    persisted.markDeleted(fingerprint: KeyTaoClipboardChangeMonitor.mediaFingerprint(digest: "abc123"))
    persisted.suppress(changeCount: 100)
    persisted.save(to: defaults)

    var recreated = KeyTaoClipboardChangeMonitor()
    recreated.load(from: defaults)
    expect(recreated.lastObservedChangeCount, 100, "recreated controller restores lastObservedChangeCount")
    expect(recreated.beginReadIfChanged(changeCount: 100, visible: true, hasFullAccess: true, configLoaded: true, access: allowed), false,
           "recreated controller never re-reads unchanged pasteboard (prevents repeated Allow Paste)")
    expect(recreated.isDeleted(fingerprint: KeyTaoClipboardChangeMonitor.textFingerprint("secret")), true,
           "deleted text fingerprint survives controller recreation")
    expect(recreated.isDeleted(fingerprint: KeyTaoClipboardChangeMonitor.mediaFingerprint(digest: "abc123")), true,
           "deleted media fingerprint survives controller recreation")
    expect(KeyTaoClipboardChangeMonitor.mediaDigest(fromKey: "media:deadbeef.1111.png"), "deadbeef",
           "mediaDigest extracts digest from media key")
    // After a reboot the count starts again: the pasteboard still holds the deleted copy.
    var rebooted = recreated
    expect(rebooted.beginReadIfChanged(changeCount: 3, visible: true, hasFullAccess: true, configLoaded: true, access: allowed), true,
           "a restarted change count is read")
    expect(rebooted.isDeleted(fingerprint: KeyTaoClipboardChangeMonitor.textFingerprint("secret")), true,
           "deleted text stays deleted after a reboot")
    // Copying the deleted text again is a new copy and must be recorded.
    var copiedAgain = recreated
    expect(copiedAgain.beginReadIfChanged(changeCount: 101, visible: true, hasFullAccess: true, configLoaded: true, access: allowed), true,
           "a new copy is read")
    expect(copiedAgain.isDeleted(fingerprint: KeyTaoClipboardChangeMonitor.textFingerprint("secret")), false,
           "a new copy of deleted text is recorded again")
    // Bounded to 64 fingerprints.
    for i in 0..<80 {
        recreated.markDeleted(fingerprint: "fp-\(i)")
    }
    expect(recreated.deletedFingerprints.count, KeyTaoClipboardChangeMonitor.maxDeletedFingerprints,
           "deleted fingerprints list stays bounded")
    expect(recreated.isDeleted(fingerprint: "fp-0"), false, "oldest deleted fingerprint is evicted")
    expect(recreated.isDeleted(fingerprint: "fp-79"), true, "newest deleted fingerprint is kept")
    // Ends when clipboard changes to other content.
    expect(recreated.clearDeletedFingerprints(), true, "clearing deleted marks returns true when non-empty")
    expect(recreated.deletedFingerprints.isEmpty, true, "deleted marks clear on other clipboard content")

    // M4: Bounded preview text (120 scalars, whitespace joined), built once on record/item creation.
    expect(keyTaoBuildClipboardPreview("  hello \n\t  world  \r\n "), "hello world",
           "preview joins whitespace runs and trims edges")
    let huge = String(repeating: "a", count: 65_000)
    let bounded = keyTaoBuildClipboardPreview(huge)
    expect(bounded.unicodeScalars.count, 120, "preview bounds huge strings to 120 scalars")
    let emojiRun = String(repeating: "😀", count: 150)
    expect(keyTaoBuildClipboardPreview(emojiRun).unicodeScalars.count, 120, "preview counts emoji by Unicode scalar")
    let rec = KeyTaoClipboardRecord(key: "k", text: "  行一\n\n行二\t" + String(repeating: "测", count: 300), timestamp: now)
    expect(rec.preview.unicodeScalars.count, 120, "record precomputes 120-scalar preview")
    expect(rec.preview.hasPrefix("行一 行二 测"), true, "record preview collapses newlines/tabs")
    let offerItem = KeyTaoClipboardSuggestionItem(key: rec.key, text: rec.text!, copiedAt: rec.timestamp, preview: rec.preview)
    expect(offerItem.preview, rec.preview, "suggestion item reuses bounded preview")

    // M5: Visible chip surface across opaque toolbar, transparent toolbar + opaque key, and blank (space key) themes.
    let clear = KeyTaoRgba(red: 0, green: 0, blue: 0, alpha: 0)
    let white = KeyTaoRgba(red: 255, green: 255, blue: 255, alpha: 255)
    let ink = KeyTaoRgba(red: 28, green: 28, blue: 26, alpha: 255)
    let lightBar = KeyTaoRgba(red: 245, green: 245, blue: 242, alpha: 255)
    let keyBorder = KeyTaoRgba(red: 0, green: 0, blue: 0, alpha: 24)
    let spaceBg = KeyTaoRgba(red: 236, green: 235, blue: 230, alpha: 255)
    let spaceBorder = KeyTaoRgba(red: 28, green: 28, blue: 26, alpha: 26)
    let keySurface = keyTaoResolveClipboardChipSurface(
        toolbarButtonBg: clear,
        toolbarButtonBorder: clear,
        toolbarButtonBorderWidth: 0,
        toolbarPressedBg: KeyTaoRgba(red: 220, green: 220, blue: 220, alpha: 255),
        toolbarActiveBorder: clear,
        toolbarCornerRadius: 8,
        toolbarForeground: ink,
        toolbarSelectedForeground: ink,
        keyBg: white,
        keyPressedBg: KeyTaoRgba(red: 230, green: 230, blue: 230, alpha: 255),
        keyBorder: keyBorder,
        keyBorderWidth: 1,
        keyCornerRadius: 6,
        keyForeground: ink,
        spaceKeyBg: spaceBg,
        spaceKeyPressedBg: spaceBg,
        spaceKeyBorder: spaceBorder,
        spaceKeyBorderWidth: 1,
        barBackground: lightBar,
        pressed: false
    )
    expect(keySurface.fill, white, "transparent toolbar falls back to key background")
    expect(keySurface.borderColor, keyBorder, "transparent toolbar falls back to key border")
    let blankSurface = keyTaoResolveClipboardChipSurface(
        toolbarButtonBg: clear,
        toolbarButtonBorder: clear,
        toolbarButtonBorderWidth: 0,
        toolbarPressedBg: KeyTaoRgba(red: 224, green: 223, blue: 216, alpha: 255),
        toolbarActiveBorder: clear,
        toolbarCornerRadius: 16,
        toolbarForeground: ink,
        toolbarSelectedForeground: ink,
        keyBg: clear,
        keyPressedBg: KeyTaoRgba(red: 224, green: 223, blue: 216, alpha: 255),
        keyBorder: clear,
        keyBorderWidth: 0,
        keyCornerRadius: 16,
        keyForeground: ink,
        spaceKeyBg: spaceBg,
        spaceKeyPressedBg: KeyTaoRgba(red: 224, green: 223, blue: 216, alpha: 255),
        spaceKeyBorder: spaceBorder,
        spaceKeyBorderWidth: 1,
        barBackground: lightBar,
        pressed: false
    )
    expect(blankSurface.fill, spaceBg, "frameless blank theme falls back to space key background")
    expect(blankSurface.borderColor, spaceBorder, "frameless blank theme uses space key border")
    expect(blankSurface.fill.alpha > 0, true, "resolved chip surface is always visible")

    // Transparent accent candidates (#00000000) must never turn into solid black on dark chips (e.g. gnome dark #5D5D5D).
    let gnomeDarkKeyBg = KeyTaoRgba(red: 93, green: 93, blue: 93, alpha: 255)
    let gnomeAccent = KeyTaoColorMath.readableAccent(
        candidates: [KeyTaoRgba(red: 53, green: 132, blue: 228, alpha: 255), clear],
        over: gnomeDarkKeyBg,
        fallbackForeground: white,
        minRatio: 3.0
    )
    expect(gnomeAccent, white, "readableAccent ignores transparent #00000000 candidates instead of returning black")

    // M6 & M7: Viewport clipping for Liquid Glass & VoiceOver + accessibility scroll offset.
    let viewport = CGRect(x: 10, y: 4, width: 280, height: 36)
    expect(keyTaoClipRectToViewport(CGRect(x: 310, y: 4, width: 100, height: 36), viewport: viewport), nil,
           "offscreen chip covering fixed buttons is omitted")
    expect(keyTaoClipRectToViewport(CGRect(x: 240, y: 4, width: 100, height: 36), viewport: viewport),
           CGRect(x: 240, y: 4, width: 50, height: 36),
           "partially visible chip is clipped to viewport right edge")
    expect(keyTaoNextClipboardSuggestionScrollOffset(current: 0, maxScroll: 400, viewportWidth: 280, forward: true), 256,
           "VoiceOver scroll forward steps within bounds")
    expect(keyTaoNextClipboardSuggestionScrollOffset(current: 256, maxScroll: 400, viewportWidth: 280, forward: true), 400,
           "VoiceOver scroll forward clamps to maxScroll")
    expect(keyTaoNextClipboardSuggestionScrollOffset(current: 400, maxScroll: 400, viewportWidth: 280, forward: false), 144,
           "VoiceOver scroll backward steps back")

    // M12: Broken history.json is moved aside to history.json.broken (one copy) and starts fresh.
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("keytao-broken-history-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let historyURL = tempDir.appendingPathComponent("history.json")
    let brokenURL = tempDir.appendingPathComponent("history.json.broken")
    try? Data("{truncated".utf8).write(to: historyURL)
    let firstRecovery = KeyTaoClipboardHistory.loadOrRecoverRecords(contentsOf: historyURL)
    expect(firstRecovery.recoveredFromBrokenFile, true, "broken history.json reports recovery")
    expect(firstRecovery.records.isEmpty, true, "broken history.json starts with empty records")
    expect(FileManager.default.fileExists(atPath: historyURL.path), false, "broken history.json is moved away")
    expect(try? String(contentsOf: brokenURL, encoding: .utf8), "{truncated", "broken file is preserved at history.json.broken")
    // Second corruption overwrites history.json.broken so only one copy exists.
    try? Data("not-json-2".utf8).write(to: historyURL)
    let secondRecovery = KeyTaoClipboardHistory.loadOrRecoverRecords(contentsOf: historyURL)
    expect(secondRecovery.recoveredFromBrokenFile, true, "second broken history.json recovers cleanly")
    expect(try? String(contentsOf: brokenURL, encoding: .utf8), "not-json-2", "only one history.json.broken copy is kept")
    let dirFiles = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []
    expect(dirFiles.sorted(), ["history.json.broken"], "no duplicate .broken files accumulate")

    // S8: On first paste denial, reading stops immediately without retrying remaining items.
    let fiveTextPlan = KeyTaoClipboardPasteboardPlan.build(
        itemTypes: Array(repeating: ["public.utf8-plain-text"], count: 5),
        historyLimit: 50
    )
    var readCalls = 0
    let deniedOutcome = keyTaoReadPlannedPasteboardItems(plan: fiveTextPlan) { _, _ in
        readCalls += 1
        return .denied
    }
    expect(deniedOutcome?.denied, true, "denial is surfaced to caller")
    expect(readCalls, 1, "paste denial aborts immediately after 1 read instead of 2xN retries")
}

if failures.isEmpty {
    print("interaction policy tests passed (\(checks) checks)")
} else {
    for failure in failures {
        FileHandle.standardError.write(Data("FAIL \(failure)\n".utf8))
    }
    exit(1)
}
