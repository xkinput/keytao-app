import CryptoKit
import Foundation
import QuartzCore
import UIKit

@_silgen_name("kt_alloc_start") func kt_alloc_start()
@_silgen_name("kt_alloc_stop") func kt_alloc_stop()
@_silgen_name("kt_alloc_count") func kt_alloc_count() -> UInt64
@_silgen_name("kt_alloc_bytes") func kt_alloc_bytes() -> UInt64
@_silgen_name("kt_phys_footprint") func kt_phys_footprint() -> UInt64

// MARK: - C FFI Stubs for Handwriting (Faithful Contract State Machine)

final class ContractFakeSession: KeyTaoHandwritingSessionProtocol {
    static var globalGeneration: UInt64 = 1

    var phase: KeyTaoHandwritingSessionPhase = .idle
    var generation: UInt64 = 1
    var strokeCount: UInt32 = 0
    var waitingKeyCommit = false
    var recognitionPending = false
    var selectedIndex = 0
    var candidates: [KeyTaoHandwritingCandidate] = []
    var committedText: String? = nil

    private var savedPhase: KeyTaoHandwritingSessionPhase = .idle
    private var savedReplaceable = false
    private var savedRecognitionPending = false
    private var savedCandidates: [KeyTaoHandwritingCandidate] = []
    private var savedSelectedIndex = 0
    private var savedCommittedText: String? = nil

    var recognitionResultCalls = 0
    var sawCancelledPayload = false

    init() {
        ContractFakeSession.globalGeneration &+= 1
        generation = ContractFakeSession.globalGeneration
    }

    private func nextGen() -> UInt64 {
        ContractFakeSession.globalGeneration &+= 1
        generation = ContractFakeSession.globalGeneration
        return generation
    }

    private func snapshotState() -> KeyTaoHandwritingSessionState {
        KeyTaoHandwritingSessionState(
            phase: phase,
            generation: generation,
            strokeCount: strokeCount,
            replaceable: phase == .replaceable,
            waitingKeyCommit: waitingKeyCommit,
            selectedIndex: selectedIndex,
            candidates: candidates
        )
    }

    private func delayMs(for cands: [KeyTaoHandwritingCandidate], elapsedMs: UInt32) -> UInt32? {
        guard let top = cands.first else { return nil }
        let certain = top.score >= 0.85 && (cands.count == 1 || (top.score - cands[1].score) >= 0.25)
        let base: UInt32 = certain ? 500 : 700
        return elapsedMs >= base ? 0 : (base - elapsedMs)
    }

    func strokeDown() -> KeyTaoHandwritingSessionResponse? {
        if waitingKeyCommit {
            let text = candidates.first?.text
            let effect: KeyTaoHandwritingSessionEffect = (text != nil) ? .commit : .none
            waitingKeyCommit = false
            recognitionPending = false
            strokeCount = 0
            candidates = []
            selectedIndex = 0
            committedText = nil
            savedPhase = .idle
            savedReplaceable = false
            savedRecognitionPending = false
            savedCandidates = []
            savedSelectedIndex = 0
            savedCommittedText = nil
            phase = .writing
            _ = nextGen()
            return KeyTaoHandwritingSessionResponse(
                effect: effect,
                text: text,
                consumed: true,
                strokesCleared: true,
                cancelTimer: true,
                flushPendingKeys: true,
                state: snapshotState()
            )
        }
        savedPhase = phase
        savedReplaceable = (phase == .replaceable)
        savedRecognitionPending = recognitionPending
        savedCandidates = candidates
        savedSelectedIndex = selectedIndex
        savedCommittedText = committedText

        if phase == .replaceable {
            candidates = []
            selectedIndex = 0
            committedText = nil
        }
        recognitionPending = false
        phase = .writing
        _ = nextGen()
        return KeyTaoHandwritingSessionResponse(
            effect: .none,
            consumed: true,
            cancelTimer: true,
            state: snapshotState()
        )
    }

    func strokeUp() -> KeyTaoHandwritingSessionResponse? {
        strokeCount += 1
        phase = .composing
        recognitionPending = true
        _ = nextGen()
        return KeyTaoHandwritingSessionResponse(
            effect: .none,
            consumed: true,
            needRecognize: true,
            cancelTimer: true,
            state: snapshotState()
        )
    }

    func strokeCancel() -> KeyTaoHandwritingSessionResponse? {
        guard phase == .writing else {
            return KeyTaoHandwritingSessionResponse(effect: .none, consumed: true, state: snapshotState())
        }
        if savedPhase == .replaceable && savedReplaceable {
            phase = .replaceable
            candidates = savedCandidates
            selectedIndex = savedSelectedIndex
            committedText = savedCommittedText
            return KeyTaoHandwritingSessionResponse(effect: .none, consumed: true, state: snapshotState())
        }
        if savedPhase == .composing && strokeCount > 0 {
            phase = .composing
            if savedRecognitionPending {
                recognitionPending = true
                _ = nextGen()
                return KeyTaoHandwritingSessionResponse(
                    effect: .none,
                    consumed: true,
                    needRecognize: true,
                    state: snapshotState()
                )
            }
            let delay = delayMs(for: candidates, elapsedMs: 0)
            return KeyTaoHandwritingSessionResponse(
                effect: .none,
                consumed: true,
                autoCommitDelayMs: delay,
                state: snapshotState()
            )
        }
        phase = .idle
        candidates = []
        selectedIndex = 0
        committedText = nil
        return KeyTaoHandwritingSessionResponse(effect: .none, consumed: true, state: snapshotState())
    }

    func recognitionResult(generation gen: UInt64, candidatesJson: String, elapsedMs: UInt32) -> KeyTaoHandwritingSessionResponse? {
        recognitionResultCalls += 1
        if let parsed = KeyTaoHandwritingRecognizeResult.decode(json: candidatesJson) {
            if parsed.cancelled {
                sawCancelledPayload = true
                return KeyTaoHandwritingSessionResponse(stale: true, state: snapshotState())
            }
        }
        guard gen == generation, strokeCount > 0 else {
            return KeyTaoHandwritingSessionResponse(stale: true, state: snapshotState())
        }
        let decoded: [KeyTaoHandwritingCandidate]
        if let full = KeyTaoHandwritingRecognizeResult.decode(json: candidatesJson) {
            decoded = full.ok ? full.candidates : []
        } else if let data = candidatesJson.data(using: .utf8),
                  let arr = try? JSONDecoder().decode([KeyTaoHandwritingCandidate].self, from: data) {
            decoded = arr
        } else {
            decoded = []
        }
        recognitionPending = false
        if waitingKeyCommit {
            waitingKeyCommit = false
            strokeCount = 0
            phase = .idle
            candidates = []
            selectedIndex = 0
            committedText = nil
            let text = decoded.first?.text
            let effect: KeyTaoHandwritingSessionEffect = text != nil ? .commit : .none
            return KeyTaoHandwritingSessionResponse(
                effect: effect,
                text: text,
                consumed: true,
                strokesCleared: true,
                cancelTimer: true,
                flushPendingKeys: true,
                state: snapshotState()
            )
        }
        candidates = decoded
        selectedIndex = 0
        let delay = (phase == .composing) ? delayMs(for: decoded, elapsedMs: elapsedMs) : nil
        return KeyTaoHandwritingSessionResponse(
            effect: .none,
            consumed: true,
            autoCommitDelayMs: delay,
            state: snapshotState()
        )
    }

    func timerFired(generation gen: UInt64) -> KeyTaoHandwritingSessionResponse? {
        if waitingKeyCommit && gen == generation && strokeCount > 0 {
            waitingKeyCommit = false
            recognitionPending = false
            let text = candidates.first?.text
            let effect: KeyTaoHandwritingSessionEffect = text != nil ? .commit : .none
            strokeCount = 0
            candidates = []
            selectedIndex = 0
            committedText = nil
            phase = .idle
            return KeyTaoHandwritingSessionResponse(
                effect: effect,
                text: text,
                consumed: true,
                strokesCleared: true,
                cancelTimer: true,
                flushPendingKeys: true,
                state: snapshotState()
            )
        }
        guard gen == generation, phase == .composing, strokeCount > 0, let top = candidates.first else {
            return KeyTaoHandwritingSessionResponse(stale: true, state: snapshotState())
        }
        strokeCount = 0
        recognitionPending = false
        selectedIndex = 0
        committedText = top.text
        phase = .replaceable
        return KeyTaoHandwritingSessionResponse(
            effect: .commit,
            text: top.text,
            consumed: true,
            strokesCleared: true,
            state: snapshotState()
        )
    }

    func selectCandidate(index: UInt32) -> KeyTaoHandwritingSessionResponse? {
        let idx = Int(index)
        guard candidates.indices.contains(idx) else {
            return KeyTaoHandwritingSessionResponse(effect: .none, consumed: false, state: snapshotState())
        }
        if strokeCount > 0 {
            let wasWaiting = waitingKeyCommit
            let chosen = candidates[idx].text
            waitingKeyCommit = false
            recognitionPending = false
            strokeCount = 0
            candidates = []
            selectedIndex = 0
            committedText = nil
            phase = .idle
            _ = nextGen()
            return KeyTaoHandwritingSessionResponse(
                effect: .commit,
                text: chosen,
                consumed: true,
                strokesCleared: true,
                cancelTimer: true,
                flushPendingKeys: wasWaiting,
                state: snapshotState()
            )
        }
        if phase == .replaceable {
            if idx == selectedIndex {
                return KeyTaoHandwritingSessionResponse(effect: .none, consumed: true, state: snapshotState())
            }
            let prev = committedText ?? candidates[selectedIndex].text
            let nextText = candidates[idx].text
            selectedIndex = idx
            committedText = nextText
            return KeyTaoHandwritingSessionResponse(
                effect: .replace,
                text: nextText,
                previousText: prev,
                deleteChars: prev.unicodeScalars.count,
                deleteUtf16: prev.utf16.count,
                consumed: true,
                state: snapshotState()
            )
        }
        return KeyTaoHandwritingSessionResponse(effect: .none, consumed: false, state: snapshotState())
    }

    func backspace() -> KeyTaoHandwritingSessionResponse? {
        if waitingKeyCommit {
            let text = candidates.first?.text
            let effect: KeyTaoHandwritingSessionEffect = text != nil ? .commit : .none
            waitingKeyCommit = false
            recognitionPending = false
            strokeCount = 0
            candidates = []
            selectedIndex = 0
            committedText = nil
            phase = .idle
            _ = nextGen()
            return KeyTaoHandwritingSessionResponse(
                effect: effect,
                text: text,
                consumed: false,
                popStroke: false,
                strokesCleared: true,
                cancelTimer: true,
                flushPendingKeys: true,
                state: snapshotState()
            )
        }
        if strokeCount > 0 {
            strokeCount -= 1
            if strokeCount > 0 {
                phase = .composing
                recognitionPending = true
                _ = nextGen()
                return KeyTaoHandwritingSessionResponse(
                    effect: .none,
                    consumed: true,
                    popStroke: true,
                    needRecognize: true,
                    cancelTimer: true,
                    state: snapshotState()
                )
            } else {
                phase = .idle
                recognitionPending = false
                candidates = []
                selectedIndex = 0
                committedText = nil
                _ = nextGen()
                return KeyTaoHandwritingSessionResponse(
                    effect: .none,
                    consumed: true,
                    popStroke: true,
                    cancelTimer: true,
                    state: snapshotState()
                )
            }
        }
        phase = .idle
        candidates = []
        selectedIndex = 0
        committedText = nil
        return KeyTaoHandwritingSessionResponse(effect: .none, consumed: false, state: snapshotState())
    }

    func beforeKeyCommit() -> KeyTaoHandwritingSessionResponse? {
        if waitingKeyCommit {
            return KeyTaoHandwritingSessionResponse(effect: .wait, consumed: true, state: snapshotState())
        }
        if phase == .writing {
            strokeCount += 1
            phase = .composing
            waitingKeyCommit = true
            recognitionPending = true
            _ = nextGen()
            return KeyTaoHandwritingSessionResponse(
                effect: .wait,
                consumed: true,
                needRecognize: true,
                cancelTimer: true,
                autoCommitDelayMs: 2000,
                state: snapshotState()
            )
        }
        if strokeCount > 0 && recognitionPending {
            waitingKeyCommit = true
            return KeyTaoHandwritingSessionResponse(
                effect: .wait,
                consumed: true,
                cancelTimer: true,
                autoCommitDelayMs: 2000,
                state: snapshotState()
            )
        }
        if strokeCount > 0 && !candidates.isEmpty {
            let text = candidates[0].text
            strokeCount = 0
            candidates = []
            selectedIndex = 0
            committedText = nil
            phase = .idle
            _ = nextGen()
            return KeyTaoHandwritingSessionResponse(
                effect: .commit,
                text: text,
                consumed: true,
                strokesCleared: true,
                cancelTimer: true,
                state: snapshotState()
            )
        }
        if strokeCount > 0 {
            strokeCount = 0
            candidates = []
            selectedIndex = 0
            committedText = nil
            phase = .idle
            _ = nextGen()
            return KeyTaoHandwritingSessionResponse(
                effect: .none,
                consumed: true,
                strokesCleared: true,
                cancelTimer: true,
                state: snapshotState()
            )
        }
        if phase == .replaceable {
            phase = .idle
            candidates = []
            selectedIndex = 0
            committedText = nil
        }
        return KeyTaoHandwritingSessionResponse(effect: .none, consumed: true, state: snapshotState())
    }

    func invalidateReplace() -> KeyTaoHandwritingSessionResponse? {
        savedReplaceable = false
        if phase == .replaceable {
            phase = .idle
            candidates = []
            selectedIndex = 0
            committedText = nil
        }
        return KeyTaoHandwritingSessionResponse(effect: .none, consumed: true, state: snapshotState())
    }

    func reset() -> KeyTaoHandwritingSessionResponse? {
        let hadStrokes = strokeCount > 0
        let wasWaiting = waitingKeyCommit
        waitingKeyCommit = false
        recognitionPending = false
        strokeCount = 0
        candidates = []
        selectedIndex = 0
        committedText = nil
        savedPhase = .idle
        savedReplaceable = false
        phase = .idle
        _ = nextGen()
        return KeyTaoHandwritingSessionResponse(
            effect: .none,
            consumed: true,
            strokesCleared: hadStrokes,
            cancelTimer: true,
            flushPendingKeys: wasWaiting,
            state: snapshotState()
        )
    }

    func state() -> KeyTaoHandwritingSessionResponse? {
        KeyTaoHandwritingSessionResponse(effect: .none, consumed: true, state: snapshotState())
    }
}

// Stubs for C FFI symbols referenced by KeyTaoIOSEngine.swift
@_cdecl("keytao_free_string")
func stub_free_string(_ p: UnsafeMutablePointer<CChar>?) { free(p) }

@_cdecl("keytao_utf16_offset_from_chars")
func stub_utf16(_: UnsafePointer<CChar>?, _ n: Int) -> Int { n }

@_cdecl("keytao_handwriting_model_info_json")
func stub_hw_model_info() -> UnsafeMutablePointer<CChar>? {
    let info = KeyTaoHandwritingModelInfo.fallbackIPhone
    guard let data = try? JSONEncoder().encode(info),
          let str = String(data: data, encoding: .utf8) else { return nil }
    return strdup(str)
}

@_cdecl("keytao_handwriting_model_is_ready")
func stub_hw_is_ready(_ path: UnsafePointer<CChar>?) -> Bool {
    guard let path else { return false }
    let p = String(cString: path)
    return FileManager.default.fileExists(atPath: p)
}

@_cdecl("keytao_handwriting_models_dir")
func stub_hw_models_dir(_ userRoot: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let userRoot else { return nil }
    let url = URL(fileURLWithPath: String(cString: userRoot))
        .deletingLastPathComponent()
        .appendingPathComponent("handwriting-models", isDirectory: true)
    return strdup(url.path)
}

private let stubHandleLock = NSLock()
private var stubNextHandle: UInt = 0x2000
private var stubActiveHandles: Set<UInt> = []
private var stubMaxConcurrentHandles = 0
private var stubLoadCalls = 0
private var stubUnloadCalls = 0
private var stubLoadOnMain = 0
private var stubFailNextLoad = false

func stubResetHandleStats() {
    stubHandleLock.lock()
    stubActiveHandles.removeAll()
    stubMaxConcurrentHandles = 0
    stubLoadCalls = 0
    stubUnloadCalls = 0
    stubLoadOnMain = 0
    stubFailNextLoad = false
    stubHandleLock.unlock()
}

func stubSetFailNextLoad(_ fail: Bool) {
    stubHandleLock.lock()
    stubFailNextLoad = fail
    stubHandleLock.unlock()
}

func stubHandleStats() -> (active: Int, maxConcurrent: Int, loads: Int, unloads: Int, loadOnMain: Int) {
    stubHandleLock.lock()
    let out = (stubActiveHandles.count, stubMaxConcurrentHandles, stubLoadCalls, stubUnloadCalls, stubLoadOnMain)
    stubHandleLock.unlock()
    return out
}

@_cdecl("keytao_handwriting_load_file")
func stub_hw_load_file(_: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    stubHandleLock.lock()
    stubLoadCalls += 1
    if Thread.isMainThread { stubLoadOnMain += 1 }
    if stubFailNextLoad {
        stubFailNextLoad = false
        stubHandleLock.unlock()
        return nil
    }
    stubNextHandle += 1
    let id = stubNextHandle
    stubActiveHandles.insert(id)
    if stubActiveHandles.count > stubMaxConcurrentHandles {
        stubMaxConcurrentHandles = stubActiveHandles.count
    }
    stubHandleLock.unlock()
    return UnsafeMutableRawPointer(bitPattern: id)
}
@_cdecl("keytao_handwriting_load_bytes")
func stub_hw_load_bytes(_: UnsafePointer<UInt8>?, _: UInt) -> UnsafeMutableRawPointer? {
    stub_hw_load_file(nil)
}
@_cdecl("keytao_handwriting_unload")
func stub_hw_unload(_ ptr: UnsafeMutableRawPointer?) {
    guard let ptr else { return }
    stubHandleLock.lock()
    stubUnloadCalls += 1
    stubActiveHandles.remove(UInt(bitPattern: ptr))
    stubHandleLock.unlock()
}
@_cdecl("keytao_handwriting_recognize_json")
func stub_hw_recognize(_: UnsafeMutableRawPointer?, _: UnsafePointer<Float>?, _: UInt, _: UnsafePointer<UInt32>?, _: UInt, _: Float, _: Float, _ gen: UInt64, _: UInt32, _: Bool) -> UnsafeMutablePointer<CChar>? {
    strdup("{\"ok\":true,\"generation\":\(gen),\"cancelled\":false,\"candidates\":[{\"text\":\"谢\",\"score\":0.97}]}")
}
@_cdecl("keytao_handwriting_session_new")
func stub_hw_session_new() -> UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: 0x3001) }
@_cdecl("keytao_handwriting_session_free")
func stub_hw_session_free(_: UnsafeMutableRawPointer?) {}
@_cdecl("keytao_handwriting_session_stroke_down_json")
func stub_hw_s_down(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? { nil }
@_cdecl("keytao_handwriting_session_stroke_up_json")
func stub_hw_s_up(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? { nil }
@_cdecl("keytao_handwriting_session_stroke_cancel_json")
func stub_hw_s_cancel(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? { nil }
@_cdecl("keytao_handwriting_session_recognition_result_json")
func stub_hw_s_rec(_: UnsafeMutableRawPointer?, _: UInt64, _: UnsafePointer<CChar>?, _: UInt32) -> UnsafeMutablePointer<CChar>? { nil }
@_cdecl("keytao_handwriting_session_timer_fired_json")
func stub_hw_s_timer(_: UnsafeMutableRawPointer?, _: UInt64) -> UnsafeMutablePointer<CChar>? { nil }
@_cdecl("keytao_handwriting_session_select_candidate_json")
func stub_hw_s_sel(_: UnsafeMutableRawPointer?, _: UInt32) -> UnsafeMutablePointer<CChar>? { nil }
@_cdecl("keytao_handwriting_session_backspace_json")
func stub_hw_s_bs(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? { nil }
@_cdecl("keytao_handwriting_session_before_key_commit_json")
func stub_hw_s_bkc(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? { nil }
@_cdecl("keytao_handwriting_session_invalidate_replace_json")
func stub_hw_s_inv(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? { nil }
@_cdecl("keytao_handwriting_session_reset_json")
func stub_hw_s_reset(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? { nil }
@_cdecl("keytao_handwriting_session_state_json")
func stub_hw_s_state(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? { nil }

// MARK: - Assertions

var failures: [String] = []
var checks = 0

func expect(_ condition: Bool, _ message: String) {
    checks += 1
    if !condition {
        failures.append("FAIL: \(message)")
    }
}

func expectClose(_ a: CGFloat, _ b: CGFloat, tol: CGFloat = 1.0, _ message: String) {
    expect(abs(a - b) <= tol, "\(message) (got \(a), expected \(b) ± \(tol))")
}

// MARK: - Fake URLProtocol for Offline Downloader Tests (Zero Network Calls)

final class FakeHandwritingURLProtocol: URLProtocol {
    enum Mode {
        case success(data: Data, chunks: Int, overrideContentLength: Int64?)
        case redirect(to: String, data: Data)
        case httpStatus(Int)
        case urlError(URLError.Code)
    }

    static var mode: Mode = .httpStatus(404)
    static var receivedRequests: [URLRequest] = []
    private var cancelled = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.receivedRequests.append(request)
        switch Self.mode {
        case .httpStatus(let code):
            let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .urlError(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .redirect(let target, let data):
            if request.url?.absoluteString == target {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": String(data.count)])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } else if let nextURL = URL(string: target) {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!
                var nextReq = URLRequest(url: nextURL)
                nextReq.httpMethod = "GET"
                client?.urlProtocol(self, wasRedirectedTo: nextReq, redirectResponse: resp)
            }
        case .success(let data, let chunks, let overrideLen):
            var headers: [String: String] = [:]
            if let overrideLen {
                headers["Content-Length"] = String(overrideLen)
            } else {
                headers["Content-Length"] = String(data.count)
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            let chunkCount = max(1, chunks)
            let chunkSize = max(1, (data.count + chunkCount - 1) / chunkCount)
            var offset = 0
            while offset < data.count && !cancelled {
                let end = min(data.count, offset + chunkSize)
                client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
                offset = end
            }
            if !cancelled {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {
        cancelled = true
    }
}

// MARK: - Helpers to Load Fixtures & Build Views

let args = CommandLine.arguments
guard args.count >= 5 else {
    fputs("Usage: handwriting-tests <light-theme.json> <dark-theme.json> <handwriting-layout.json> <default-config.json> [--render-shots <dir>]\n", stderr)
    exit(2)
}

let lightThemeData = try! Data(contentsOf: URL(fileURLWithPath: args[1]))
let darkThemeData = try! Data(contentsOf: URL(fileURLWithPath: args[2]))
let hwLayoutData = try! Data(contentsOf: URL(fileURLWithPath: args[3]))
let defaultConfigData = try! Data(contentsOf: URL(fileURLWithPath: args[4]))

let lightTheme = try! JSONDecoder().decode(KeyTaoImeTheme.self, from: lightThemeData)
let darkTheme = try! JSONDecoder().decode(KeyTaoImeTheme.self, from: darkThemeData)
let hwConfig = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: String(data: hwLayoutData, encoding: .utf8)!).config!
let defaultConfig = try! JSONDecoder().decode(KeyTaoIOSImeConfig.self, from: defaultConfigData)

class BaseKeyboardDelegate: KeyTaoIOSKeyboardViewDelegate {
    func keyboardViewWillEnterDirectInputPage(_ view: KeyTaoIOSKeyboardView) -> Bool { true }
    func keyboardViewWillBeginChord(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTriggerChordKey event: KeyTaoChordKeyEvent) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didSelectCandidate index: Int, global: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, candidateIsUserPhrase index: Int) -> Bool { false }
    func candidateWordRequest(globalIndex: Int, word: String, schema: String) -> KeyTaoCandidateWordRequest? { nil }
    func performCandidateWordAction(globalIndex: Int, request: KeyTaoCandidateWordRequest, action: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteCandidate index: Int) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestExpandedCandidates completion: @escaping ([KeyTaoCandidate]) -> Void) { completion([]) }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestClipboardHistory completion: @escaping ([ClipboardEntry]) -> Void) { completion([]) }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteClipboardEntry key: String, media: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, toggleClipboardPin key: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitEmojiSearchResult text: String) {}
    func keyboardViewEmojiSearchModeDidChange(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, searchLanguageDidChange english: Bool, dropComposition: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, searchDidEnd restoreEnglish: Bool) {}
    func keyboardViewClearClipboardHistory(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitClipboardMedia key: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, previewSetting key: String, value: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, persistSetting key: String, value: String) {}
    func keyboardViewCanUndo(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewCanRedo(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewNeedsFullAccessForHaptics(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewDidDismissClipboardSuggestion(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadVisibilityChanged visible: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadSizeDidChange size: CGSize) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeDown pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float) -> Bool { true }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeMove pointerID: Int, points: [(Float, Float)], areaWidth: Float, areaHeight: Float) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeUp pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeCancel pointerID: Int) {}
    func keyboardViewDidTapHandwritingDownloadButton(_ view: KeyTaoIOSKeyboardView) {}
}

func makeKeyboardView(
    config: KeyTaoIOSImeConfig = hwConfig,
    theme: KeyTaoImeTheme = lightTheme,
    width: CGFloat = 390,
    height: CGFloat? = nil,
    showsGlobe: Bool = true
) -> KeyTaoIOSKeyboardView {
    let engine = KeyTaoIOSEngine()
    let view = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: theme, state: .empty)
    view.updateInputModeSwitchKey(visible: showsGlobe)
    let h = height ?? (config.candidateBarHeightDp + config.keyboardHeightDp)
    view.frame = CGRect(x: 0, y: 0, width: width, height: h)
    view.layoutIfNeeded()
    return view
}

// MARK: - Test 1: Rule 1 — rowSpan: 3 Geometry, Custom Gaps/Heights, Globe On/Off, 0 & 2 Pads

func testRule1LayoutAndRowSpan() {
    // 1a. Standard portrait with and without globe key
    for showsGlobe in [false, true] {
        let view = makeKeyboardView(config: hwConfig, width: 390, showsGlobe: showsGlobe)
        expect(view.hasVisibleHandwritingPad, "Rule 1: handwriting layout shows visible pad (globe=\(showsGlobe))")
        let padFrame = view.handwritingPadFrameForTesting
        let padHit = view.handwritingPadHitRectForTesting
        expect(padFrame.width > 200 && padFrame.height > 120, "Rule 1: pad has generous size (got \(padFrame))")
        expect(padHit.height >= padFrame.height, "Rule 1: pad hit rect encompasses drawn frame")

        // Verify exact rowSpan: 3 height matches 3 rows + 2 vertical gaps
        let rows = hwConfig.rows
        expect(rows.count == 4, "Rule 1: handwriting has 4 rows")
        expect(rows[0][0].rowSpan == 3, "Rule 1: pad key has rowSpan == 3")

        // Inspect keys on row 0 (⌫), row 1 (？), row 2 (！) via accessibility elements
        let elements = (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
        let bs = elements.first { $0.accessibilityLabel == "删除" }
        let qm = elements.first { $0.accessibilityLabel == "问号" }
        let em = elements.first { $0.accessibilityLabel == "感叹号" }
        let padEl = elements.first { $0.accessibilityIdentifier == "keytao-handwriting-pad" }
        expect(bs != nil && qm != nil && em != nil && padEl != nil, "Rule 1: right-column keys and pad element exist (globe=\(showsGlobe))")
        if let bs, let qm, let em {
            let threeRowsWithGaps = em.accessibilityFrameInContainerSpace.maxY - bs.accessibilityFrameInContainerSpace.minY
            expectClose(padHit.height, threeRowsWithGaps, tol: 1.5, "Rule 1: pad hit height equals exact 3 rows + 2 gaps (globe=\(showsGlobe))")
            expectClose(padHit.minY, bs.accessibilityFrameInContainerSpace.minY, tol: 1.0, "Rule 1: pad top aligns with row 0 ⌫ (globe=\(showsGlobe))")
            expectClose(padHit.maxY, em.accessibilityFrameInContainerSpace.maxY, tol: 1.0, "Rule 1: pad bottom aligns with row 2 ！ (globe=\(showsGlobe))")
            expect(qm.accessibilityFrameInContainerSpace.minX >= padHit.maxX - 0.5, "Rule 1: ？ sits to the right of pad (globe=\(showsGlobe))")
        }
        let globeEl = elements.first { $0.accessibilityLabel == "切换键盘" }
        expect((globeEl != nil) == showsGlobe, "Rule 1: globe key presence matches showsGlobe=\(showsGlobe)")
    }

    // The space key keeps its own label here, and shows the scheme on other keyboards.
    var schemeState = KeyTaoImeState.empty
    schemeState.schemaName = "键道6"
    let hwView = makeKeyboardView(config: hwConfig)
    hwView.update(state: schemeState)
    expect(hwView.spaceKeyLabelForTesting == "空格", "handwriting space key (got \(hwView.spaceKeyLabelForTesting ?? "nil"))")
    let letterView = makeKeyboardView(config: defaultConfig)
    letterView.update(state: schemeState)
    expect(letterView.spaceKeyLabelForTesting == "键道6", "letter space key (got \(letterView.spaceKeyLabelForTesting ?? "nil"))")

    // 1b. Custom row gaps and custom heights (own copies of keyboard)
    for (gap, height) in [(CGFloat(0), CGFloat(220)), (CGFloat(10), CGFloat(260)), (CGFloat(14), CGFloat(300)), (CGFloat(4), CGFloat(150))] {
        var custom = hwConfig
        custom.verticalGapDp = gap
        custom.keyboardHeightDp = height
        let view = makeKeyboardView(config: custom, width: 390, height: custom.candidateBarHeightDp + height, showsGlobe: true)
        let padHit = view.handwritingPadHitRectForTesting
        let elements = (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
        if let bs = elements.first(where: { $0.accessibilityLabel == "删除" }),
           let em = elements.first(where: { $0.accessibilityLabel == "感叹号" }) {
            let expectedH = em.accessibilityFrameInContainerSpace.maxY - bs.accessibilityFrameInContainerSpace.minY
            expectClose(padHit.height, expectedH, tol: 1.5, "Rule 1: custom gap=\(gap) height=\(height) pad spans exact 3 rows+gaps")
        } else {
            expect(false, "Rule 1: missing ⌫/！ for custom gap=\(gap) height=\(height)")
        }
    }

    // 1c. Zero pads -> normal keyboard, no pad, no crash
    let normalView = makeKeyboardView(config: defaultConfig, width: 390, showsGlobe: true)
    expect(!normalView.hasVisibleHandwritingPad, "Rule 1: layout without handwriting key has no pad")
    expect(normalView.handwritingPadViewForTesting == nil, "Rule 1: layout without handwriting key allocates no pad view")

    // 1d. Two pads in one layout -> only the first writes, no crash
    var twoPadConfig = hwConfig
    twoPadConfig.rows[1].insert(
        KeyTaoKeySpec(
            label: "手写2",
            accessibilityLabel: "第二手写区",
            weight: 2.0,
            action: KeyTaoKeyCommand(type: KeyTaoCommandType.handwriting, value: nil, fallbackValue: nil)
        ),
        at: 0
    )
    final class TouchSpy: BaseKeyboardDelegate {
        var downs = 0
        override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeDown pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float) -> Bool {
            downs += 1
            return true
        }
    }
    let spy = TouchSpy()
    let twoPadView = makeKeyboardView(config: twoPadConfig, width: 390, showsGlobe: false)
    twoPadView.delegate = spy
    twoPadView.updateHandwritingUI(downloadState: .ready, modelInfo: .fallbackIPhone, animateReadyFade: false)
    let firstPadCenter = CGPoint(x: twoPadView.handwritingPadHitRectForTesting.midX, y: twoPadView.handwritingPadHitRectForTesting.midY)
    let dummyA = NSObject()
    expect(twoPadView.handwritingTouchDownForTesting(id: ObjectIdentifier(dummyA), at: firstPadCenter), "Rule 1: first pad accepts touch")
    twoPadView.handwritingTouchUpForTesting(id: ObjectIdentifier(dummyA), at: firstPadCenter)
    expect(spy.downs == 1, "Rule 1: first pad fires strokeDown")
    let padAccessibilityCount = ((twoPadView.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement })
        .filter { $0.accessibilityIdentifier == "keytao-handwriting-pad" }.count
    expect(padAccessibilityCount == 1, "Rule 1: only first pad exposes handwriting pad element (got \(padAccessibilityCount))")
}

// MARK: - Test 2: Rule 2 & 3 — Vector Layers, Stroke Width, Coalesced Points, Clamping, Touch Lock, Cancel, Perf Budget

func testRule2And3InkAndTouchesAndPerf() {
    final class PadDelegateSpy: BaseKeyboardDelegate {
        var downEvents: [(Int, Float, Float)] = []
        var moveEvents: [(Int, [(Float, Float)])] = []
        var upEvents: [(Int, Float, Float)] = []
        var cancelEvents: [Int] = []
        var downloadTaps = 0
        var triggeredCommands: [KeyTaoKeyCommand] = []

        override func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand) {
            triggeredCommands.append(command)
        }
        override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeDown pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float) -> Bool {
            downEvents.append((pointerID, x, y))
            return true
        }
        override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeMove pointerID: Int, points: [(Float, Float)], areaWidth: Float, areaHeight: Float) {
            moveEvents.append((pointerID, points))
        }
        override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeUp pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float) {
            upEvents.append((pointerID, x, y))
        }
        override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeCancel pointerID: Int) {
            cancelEvents.append(pointerID)
        }
        override func keyboardViewDidTapHandwritingDownloadButton(_ view: KeyTaoIOSKeyboardView) {
            downloadTaps += 1
        }
    }

    let view = makeKeyboardView(config: hwConfig, width: 390, showsGlobe: true)
    let spy = PadDelegateSpy()
    view.delegate = spy
    view.updateHandwritingUI(downloadState: .ready, modelInfo: .fallbackIPhone, animateReadyFade: false)

    guard let padView = view.handwritingPadViewForTesting else {
        expect(false, "Rule 2: padView must exist")
        return
    }

    // Rule 2: Pure CAShapeLayer, zero pad-size bitmap or UIImageView
    let hasImageView = padView.subviews.contains { $0 is UIImageView }
    let shapeSublayers = (padView.layer.sublayers ?? []).compactMap { $0 as? CAShapeLayer }
    expect(!hasImageView, "Rule 2: pad uses zero UIImageView")
    expect(shapeSublayers.count == 2, "Rule 2: pad uses committed + active CAShapeLayer (got \(shapeSublayers.count))")
    expect(padView.layer.contents == nil, "Rule 2: pad layer has no bitmap contents")
    expectClose(KeyTaoIOSHandwritingPadView.strokeWidth(forPadHeight: 176), 6.0, tol: 0.01, "Rule 2: stroke width is 6 at pad height 176")
    expectClose(KeyTaoIOSHandwritingPadView.strokeWidth(forPadHeight: 88), 3.0, tol: 0.01, "Rule 2: stroke width scales with pad height")

    // Rule 3: Single-pointer lock, coalesced points, clamping outside pad, cancel
    let padRect = view.handwritingPadHitRectForTesting
    let t1 = NSObject()
    let t2 = NSObject()
    let startPt = CGPoint(x: padRect.minX + 20, y: padRect.minY + 20)
    expect(view.handwritingTouchDownForTesting(id: ObjectIdentifier(t1), at: startPt), "Rule 3: touch on pad starts writing")
    expect(spy.downEvents.count == 1, "Rule 3: strokeDown delivered")

    // Second finger on pad must be ignored while first is active
    expect(view.handwritingTouchDownForTesting(id: ObjectIdentifier(t2), at: CGPoint(x: padRect.midX, y: padRect.midY)), "Rule 3: second touch on pad consumed")
    expect(spy.downEvents.count == 1, "Rule 3: second finger on pad does NOT fire strokeDown")

    // Coalesced move points including points outside pad bounds
    let outsideLeft = CGPoint(x: padRect.minX - 50, y: padRect.minY - 30)
    let inside = CGPoint(x: padRect.midX, y: padRect.midY)
    let outsideRight = CGPoint(x: padRect.maxX + 80, y: padRect.maxY + 40)
    view.handwritingTouchMoveForTesting(id: ObjectIdentifier(t1), points: [outsideLeft, inside, outsideRight])
    expect(spy.moveEvents.count == 1 && spy.moveEvents[0].1.count == 3, "Rule 3: all 3 coalesced move points forwarded")

    // Verify model clamps out-of-bounds coordinates
    let fakeSession = ContractFakeSession()
    let clampModel = KeyTaoIOSHandwritingModel<String>(session: fakeSession)
    _ = clampModel.onReadinessResult(ready: true, modelPath: "/tmp/fake.kthw", hasFullAccess: true, hasAppGroup: true)
    _ = clampModel.onStrokeDown(pointerID: 1, x: 10, y: 10, areaWidth: 300, areaHeight: 176)
    _ = clampModel.onStrokeMove(pointerID: 1, points: [(-50, -30), (150, 88), (380, 220)], areaWidth: 300, areaHeight: 176)
    expect(clampModel.activePointsXY[2] == 0 && clampModel.activePointsXY[3] == 0, "Rule 3: negative coordinates clamped to 0")
    expect(clampModel.activePointsXY[6] == 300 && clampModel.activePointsXY[7] == 176, "Rule 3: overflow coordinates clamped to area bounds")

    // touchesCancelled -> strokeCancel
    view.handwritingTouchCancelForTesting(id: ObjectIdentifier(t1))
    expect(spy.cancelEvents.count == 1, "Rule 3: touchesCancelled triggers strokeCancel")
    expect(!padView.hasActiveStrokeForTesting, "Rule 3: active ink cleared on cancel")
    expect(padView.committedStrokeCountForTesting == 0, "Rule 3: cancelled stroke not committed")

    // Touch starting on a key (right column ⌫/？/！) never writes on pad
    let keyPt = CGPoint(x: padRect.maxX + 20, y: padRect.midY)
    let keyTouch = NSObject()
    expect(!view.handwritingTouchDownForTesting(id: ObjectIdentifier(keyTouch), at: keyPt), "Rule 3: touch starting on key is NOT claimed by pad")
    view.handwritingTouchMoveForTesting(id: ObjectIdentifier(keyTouch), points: [CGPoint(x: padRect.midX, y: padRect.midY)])
    expect(spy.moveEvents.count == 1, "Rule 3: drag from key into pad never writes")

    // No key popup on pad touch
    expect(view.feedbackOverlayViewForTesting.isHidden, "Rule 3: no key popup shown on pad touch")

    // Rule 2: Main-thread move performance benchmark (<= 4 ms budget per move event)
    // Pre-populate 8 finished strokes (multi-character scenario) so we prove finished strokes are NOT recalculated per move.
    for s in 0..<8 {
        let baseX = CGFloat(20 + s * 30)
        padView.beginStroke(at: CGPoint(x: baseX, y: 20))
        padView.appendStrokePoints((1...12).map { CGPoint(x: baseX + CGFloat($0) * 1.5, y: 20 + CGFloat($0) * 8) })
        padView.endStroke(at: CGPoint(x: baseX + 20, y: 120))
    }
    expect(padView.committedStrokeCountForTesting == 8, "Perf setup: 8 committed strokes ready")

    let moveBatches = 500
    var samplesMs: [Double] = []
    samplesMs.reserveCapacity(moveBatches)
    padView.beginStroke(at: CGPoint(x: 10, y: 10))
    kt_alloc_start()
    for i in 0..<moveBatches {
        let x0 = CGFloat(10 + (i % 250))
        let y0 = CGFloat(20 + (i % 130))
        let pts = [
            CGPoint(x: x0, y: y0),
            CGPoint(x: x0 + 1.2, y: y0 + 0.8),
            CGPoint(x: x0 + 2.4, y: y0 + 1.6),
            CGPoint(x: x0 + 3.6, y: y0 + 2.4),
        ]
        let t0 = CACurrentMediaTime()
        padView.appendStrokePoints(pts)
        let dtMs = (CACurrentMediaTime() - t0) * 1000.0
        samplesMs.append(dtMs)
    }
    kt_alloc_stop()
    padView.endStroke(at: CGPoint(x: 260, y: 150))

    let sorted = samplesMs.sorted()
    let avgMs = samplesMs.reduce(0, +) / Double(samplesMs.count)
    let p99Ms = sorted[Int(Double(sorted.count) * 0.99)]
    let maxMs = sorted.last ?? 0
    let bytesPerMove = Double(kt_alloc_bytes()) / Double(moveBatches)
    print(String(format: "PERF [pad move 4 coalesced pts, 8 finished strokes]: avg=%.4f ms p99=%.4f ms max=%.4f ms alloc=%.0f B/move", avgMs, p99Ms, maxMs, bytesPerMove))
    expect(avgMs < 4.0 && p99Ms < 4.0, "Rule 2: main-thread move latency under 4 ms budget (avg=\(avgMs) p99=\(p99Ms))")

    // Measure UIKit pad physical memory footprint delta
    let beforeFootprint = kt_phys_footprint()
    var extraPads: [KeyTaoIOSHandwritingPadView] = []
    for _ in 0..<10 {
        let p = KeyTaoIOSHandwritingPadView(frame: CGRect(x: 0, y: 0, width: 320, height: 176))
        p.layoutIfNeeded()
        p.beginStroke(at: CGPoint(x: 20, y: 20))
        p.appendStrokePoints((1...40).map { CGPoint(x: 20 + CGFloat($0) * 5, y: 20 + CGFloat($0) * 3) })
        p.endStroke(at: CGPoint(x: 220, y: 140))
        extraPads.append(p)
    }
    let afterFootprint = kt_phys_footprint()
    let deltaBytes = afterFootprint > beforeFootprint ? (afterFootprint - beforeFootprint) : 0
    let perPadKB = Double(deltaBytes) / 1024.0 / 10.0
    print(String(format: "MEM [10 UIKit vector pads with strokes]: total_delta=%.1f KB (%.1f KB/pad, phys=%.2f MB)", Double(deltaBytes) / 1024.0, perPadKB, Double(afterFootprint) / 1048576.0))
    _ = extraPads
    expect(perPadKB < 512.0, "Memory: vector pad overhead well below 512 KB/pad (got \(perPadKB) KB)")
}

// MARK: - Test 3: Rules 4, 5, 6, 7, 8 — Pure Model & Session Contract Rules

func testRules4To8ModelContract() {
    let session = ContractFakeSession()
    let model = KeyTaoIOSHandwritingModel<String>(session: session)

    // Initial appear: readiness check runs; pad stays writable/empty during check
    let appearOut = model.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
    expect(appearOut.contains(.cancelIdleUnload), "Appear cancels idle unload")
    expect(appearOut.contains(.requestReadinessCheck), "Appear requests readiness check")
    expect(model.downloadState == .checking && model.downloadState.isWritable, "Pad empty and writable during initial readiness check")

    // Stroke written during initial check is dropped if check answers missing
    _ = model.onStrokeDown(pointerID: 1, x: 10, y: 10, areaWidth: 300, areaHeight: 176)
    _ = model.onStrokeUp(pointerID: 1, x: 50, y: 50, areaWidth: 300, areaHeight: 176, nowMs: 100)
    expect(model.completedStrokeCount == 1, "Stroke recorded during initial check")
    let missingOut = model.onReadinessResult(ready: false, modelPath: nil, hasFullAccess: true, hasAppGroup: true)
    expect(missingOut.contains(.clearPadStrokes), "Stroke dropped when initial readiness answers missing")
    expect(model.completedStrokeCount == 0, "Completed strokes cleared after missing answer")
    expect(model.downloadState == .missing(needsFullAccess: false), "Transitions to missing")

    // Now simulate download succeeded -> ready with fade
    let tapDl = model.onDownloadButtonTapped()
    let dlID1: UInt64 = tapDl.compactMap { if case .startDownload(_, let id) = $0 { return id }; return nil }.first ?? 0
    expect(dlID1 > 0, "startDownload carries monotonic downloadID")
    let dlDone = model.onDownloadSucceeded(downloadID: dlID1, verifiedPath: "/tmp/ppocrv6-tiny.kthw")
    expect(dlDone.contains(.updatePadUIState(.ready, animateReadyFade: true)), "Ready after download animates fade")
    expect(!model.isModelLoaded && !model.isModelLoading, "Model NOT loaded until first strokeDown")

    // First strokeDown triggers lazy model load
    let down1 = model.onStrokeDown(pointerID: 1, x: 20, y: 20, areaWidth: 300, areaHeight: 176)
    let loadID1: UInt64 = down1.compactMap { if case .requestModelLoad(let p, let id) = $0, p == "/tmp/ppocrv6-tiny.kthw" { return id }; return nil }.first ?? 0
    expect(loadID1 > 0, "Lazy model load starts on first strokeDown with loadID")
    expect(model.isModelLoading, "Model loading flag set")

    // StrokeUp while model still loading defers recognition until load finishes
    let up1 = model.onStrokeUp(pointerID: 1, x: 80, y: 80, areaWidth: 300, areaHeight: 176, nowMs: 200)
    expect(!up1.contains(where: { if case .requestRecognize = $0 { return true }; return false }), "Recognition deferred while model loading")
    let loadDone = model.onModelLoadResult(succeeded: true, path: "/tmp/ppocrv6-tiny.kthw", loadID: loadID1)
    let recReq: KeyTaoHandwritingRecognizeRequest? = loadDone.compactMap {
        if case .requestRecognize(let r) = $0 { return r }; return nil
    }.first
    expect(recReq != nil && recReq?.preferSimplified == true && recReq?.maxCandidates == 10, "Deferred recognition fires once model loads with preferSimplified=true")

    // Cancelled recognition answer must NEVER be forwarded to session
    let prevCalls = session.recognitionResultCalls
    let cancelRes = KeyTaoHandwritingRecognizeResult(ok: true, generation: recReq!.generation, cancelled: true, candidates: [KeyTaoHandwritingCandidate(text: "错", score: 0.99)])
    let cancelOut = model.onRecognitionResult(cancelRes, rawJson: nil, nowMs: 220)
    expect(cancelOut.isEmpty && session.recognitionResultCalls == prevCalls && !session.sawCancelledPayload, "Rule 3/Contract: cancelled response dropped before session")

    // Certain candidate (>=0.85, gap>=0.25) gives 500 - elapsedMs auto-commit delay
    let certainRes = KeyTaoHandwritingRecognizeResult(
        ok: true,
        generation: recReq!.generation,
        candidates: [
            KeyTaoHandwritingCandidate(text: "谢", score: 0.96),
            KeyTaoHandwritingCandidate(text: "謝", score: 0.65),
        ]
    )
    let recOut = model.onRecognitionResult(certainRes, rawJson: nil, nowMs: 240) // elapsed 40 ms
    expect(recOut.contains(.startAutoCommitTimer(generation: recReq!.generation, delayMs: 460)), "Auto-commit delay subtracts elapsedMs (500 - 40 = 460)")
    expect(model.hasCandidates, "Rule 4: candidates populated")

    // Timer fires -> auto-commits first candidate, clears pad, enters replaceable keeping candidates
    let timerOut = model.onAutoCommitTimerFired(generation: recReq!.generation)
    expect(timerOut.contains(.commitText("谢")), "Auto-commit emits commitText(谢)")
    expect(timerOut.contains(.clearPadStrokes), "Auto-commit clears pad strokes")
    expect(model.sessionState.replaceable && model.hasCandidates, "Enters replaceable keeping candidates")

    // Tapping candidate 1 replaces committed text and stays replaceable
    let repOut = model.onSelectCandidate(index: 1)
    expect(repOut.contains(.replaceText(previousText: "谢", deleteChars: 1, deleteUtf16: 1, text: "謝")), "Replace emits exact replaceText")
    expect(model.sessionState.replaceable && model.sessionState.selectedIndex == 1, "Stays replaceable with selectedIndex=1")

    // Rule 6: invalidateReplace clears replaceable candidates
    let invOut = model.onInvalidateReplace()
    expect(!model.sessionState.replaceable && !model.hasCandidates, "Rule 6: invalidateReplace clears replaceable state")
    expect(invOut.contains(.updateCandidates([], selectedIndex: 0, replaceable: false)), "Rule 6: clears candidate bar")

    // Rule 5: FIFO beforeKeyCommit while recognition is pending
    _ = model.onStrokeDown(pointerID: 2, x: 30, y: 30, areaWidth: 300, areaHeight: 176)
    let up2 = model.onStrokeUp(pointerID: 2, x: 90, y: 90, areaWidth: 300, areaHeight: 176, nowMs: 500)
    let gen2 = up2.compactMap { if case .requestRecognize(let r) = $0 { return r.generation }; return nil }.first!
    let k1 = model.onBeforeKeyCommit(key: "space", nowMs: 510)
    let k2 = model.onBeforeKeyCommit(key: "comma", nowMs: 515)
    let k3 = model.onBeforeKeyCommit(key: "enter", nowMs: 520)
    expect(k1.contains(.startAutoCommitTimer(generation: gen2, delayMs: 2000)), "Rule 5: pending recognition starts 2000 ms safety timer")
    expect(!k1.contains(.executeKey("space")) && !k2.contains(.executeKey("comma")) && !k3.contains(.executeKey("enter")), "Rule 5: keys wait in FIFO queue")
    expect(model.pendingKeyCount == 3, "Rule 5: 3 keys queued")

    let res2 = KeyTaoHandwritingRecognizeResult(ok: true, generation: gen2, candidates: [KeyTaoHandwritingCandidate(text: "好", score: 0.90)])
    let resolved2 = model.onRecognitionResult(res2, rawJson: nil, nowMs: 540)
    // Verify mandatory order: commitText -> clearPadStrokes -> replayPendingKeys(["space", "comma", "enter"])
    let commitIdx = resolved2.firstIndex(of: .commitText("好"))
    let clearIdx = resolved2.firstIndex(of: .clearPadStrokes)
    let replayIdx = resolved2.firstIndex(of: .replayPendingKeys(["space", "comma", "enter"]))
    expect(commitIdx != nil && clearIdx != nil && replayIdx != nil, "Rule 5: commit, clear, and replay all emitted")
    if let c = commitIdx, let cl = clearIdx, let rp = replayIdx {
        expect(c < cl && cl < rp, "Rule 5: strict mandatory order commit < clear < replayPendingKeys")
    }

    // Rule 5: beforeKeyCommit while finger is still down finishes active stroke and ignores later lift
    _ = model.onStrokeDown(pointerID: 3, x: 40, y: 40, areaWidth: 300, areaHeight: 176)
    _ = model.onStrokeMove(pointerID: 3, points: [(60, 60)], areaWidth: 300, areaHeight: 176)
    let bkcDown = model.onBeforeKeyCommit(key: "123", nowMs: 600)
    expect(bkcDown.contains(.finishActivePadStroke), "Rule 5: beforeKeyCommit while writing finishes active stroke")
    let gen3 = bkcDown.compactMap { if case .requestRecognize(let r) = $0 { return r.generation }; return nil }.first
    expect(gen3 != nil && model.completedStrokeCount == 1, "Rule 5: active stroke promoted to completed and recognized")
    let ignoredLift = model.onStrokeUp(pointerID: 3, x: 70, y: 70, areaWidth: 300, areaHeight: 176, nowMs: 620)
    expect(ignoredLift.isEmpty && model.completedStrokeCount == 1, "Rule 5: subsequent lift of finished finger ignored")
    let res3 = KeyTaoHandwritingRecognizeResult(ok: true, generation: gen3!, candidates: [KeyTaoHandwritingCandidate(text: "一", score: 0.92)])
    let out3 = model.onRecognitionResult(res3, rawJson: nil, nowMs: 640)
    expect(out3.contains(.commitText("一")) && out3.contains(.replayPendingKeys(["123"])), "Rule 8: commits strokes before switching to 123")

    // Rule 5: Backspace pops strokes one by one, then passes through to editor text
    _ = model.onStrokeDown(pointerID: 4, x: 10, y: 10, areaWidth: 300, areaHeight: 176)
    _ = model.onStrokeUp(pointerID: 4, x: 30, y: 30, areaWidth: 300, areaHeight: 176, nowMs: 700)
    _ = model.onStrokeDown(pointerID: 5, x: 40, y: 40, areaWidth: 300, areaHeight: 176)
    _ = model.onStrokeUp(pointerID: 5, x: 60, y: 60, areaWidth: 300, areaHeight: 176, nowMs: 720)
    expect(model.completedStrokeCount == 2, "Rule 5: 2 strokes before backspace")
    let bs1 = model.onBackspace()
    expect(bs1.contains(.popLastPadStroke) && !bs1.contains(.passthroughBackspace) && model.completedStrokeCount == 1, "Rule 5: first ⌫ pops stroke 2")
    let bs2 = model.onBackspace()
    expect(bs2.contains(.popLastPadStroke) && !bs2.contains(.passthroughBackspace) && model.completedStrokeCount == 0, "Rule 5: second ⌫ pops stroke 1")
    let bs3 = model.onBackspace()
    expect(bs3.contains(.passthroughBackspace), "Rule 5: third ⌫ passes through to delete text")

    // Rule 6 & Hide: keyboard disappear cancels pending keys without replaying, schedules 20 s idle unload
    _ = model.onStrokeDown(pointerID: 6, x: 10, y: 10, areaWidth: 300, areaHeight: 176)
    _ = model.onStrokeUp(pointerID: 6, x: 30, y: 30, areaWidth: 300, areaHeight: 176, nowMs: 800)
    _ = model.onBeforeKeyCommit(key: "space", nowMs: 810)
    let hideOut = model.onKeyboardDisappear()
    expect(!hideOut.contains(where: { if case .replayPendingKeys = $0 { return true }; return false }), "Rule 6/Hide: pending keys discarded on hide")
    expect(hideOut.contains(.scheduleIdleUnload(seconds: 20.0)), "Memory: idle unload scheduled 20 s after hide")
    let idleFire = model.onIdleUnloadTimerFired()
    expect(idleFire.contains(.requestModelUnload(force: false)) && !model.isModelLoaded, "Memory: idle timer unloads model (non-forced lease release)")

    // Corrupt model load failure -> reset + replay kept keys + delete file once + missing state
    _ = model.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
    _ = model.onReadinessResult(ready: true, modelPath: "/tmp/corrupt.kthw", hasFullAccess: true, hasAppGroup: true)
    let corruptDown = model.onStrokeDown(pointerID: 7, x: 10, y: 10, areaWidth: 300, areaHeight: 176)
    let corruptLoadID: UInt64 = corruptDown.compactMap { if case .requestModelLoad(_, let id) = $0 { return id }; return nil }.first ?? 0
    _ = model.onStrokeUp(pointerID: 7, x: 40, y: 40, areaWidth: 300, areaHeight: 176, nowMs: 900)
    _ = model.onBeforeKeyCommit(key: "comma", nowMs: 910)
    let corruptOut = model.onModelLoadResult(succeeded: false, path: "/tmp/corrupt.kthw", loadID: corruptLoadID)
    expect(corruptOut.contains(.clearPadStrokes), "Corrupt load clears pad")
    expect(corruptOut.contains(.replayPendingKeys(["comma"])), "Corrupt load replays kept keys")
    expect(corruptOut.contains(.deleteCorruptModelFile(path: "/tmp/corrupt.kthw")), "Corrupt load deletes file once")
    expect(model.downloadState == .missing(needsFullAccess: false), "Corrupt load returns to missing state")

    // Memory warning unloads immediately
    _ = model.onReadinessResult(ready: true, modelPath: "/tmp/ok.kthw", hasFullAccess: true, hasAppGroup: true)
    let okDown = model.onStrokeDown(pointerID: 8, x: 10, y: 10, areaWidth: 300, areaHeight: 176)
    let okLoadID: UInt64 = okDown.compactMap { if case .requestModelLoad(_, let id) = $0 { return id }; return nil }.first ?? 0
    _ = model.onModelLoadResult(succeeded: true, path: "/tmp/ok.kthw", loadID: okLoadID)
    expect(model.isModelLoaded, "Model loaded before memory warning")
    let memWarnOut = model.onMemoryWarning()
    expect(memWarnOut.contains(.requestModelUnload(force: true)) && !model.isModelLoaded, "Memory warning unloads model immediately")
}

// MARK: - Test 4: Rule 4 — Candidate Bar Priority Over AI Row & Clipboard (UIKit View)

func testRule4CandidateRowPriority() {
    let view = makeKeyboardView(config: hwConfig, width: 390, showsGlobe: true)
    view.update(clipboardFullAccess: true)

    // 4a. With no clipboard suggestions, AI row is allowed before handwriting candidates arrive,
    // blocked while handwriting candidates are present, and restored when they clear.
    expect(view.allowsCloudBar, "Rule 4: allowsCloudBar is true before handwriting candidates")
    view.updateHandwritingHasCandidates(true)
    expect(!view.allowsCloudBar, "Rule 4: allowsCloudBar is false while handwriting candidates exist")
    view.updateHandwritingHasCandidates(false)
    expect(view.allowsCloudBar, "Rule 4: allowsCloudBar restored when handwriting candidates clear")

    // 4b. With clipboard suggestion present, handwriting candidates take candidate bar WITHOUT consuming clipboard.
    view.update(clipboardSuggestions: [
        KeyTaoClipboardSuggestionItem(key: "c1", text: "剪贴板测试", copiedAt: Date().timeIntervalSince1970, preview: "剪贴板测试"),
    ])
    expect(view.hasVisibleClipboardSuggestions, "Rule 4 setup: clipboard suggestion visible before writing")

    view.updateHandwritingHasCandidates(true)
    expect(!view.allowsCloudBar, "Rule 4: allowsCloudBar stays false with handwriting candidates")
    var hwState = KeyTaoImeState.empty
    hwState.candidates = [
        KeyTaoCandidate(text: "谢", comment: nil, index: 0),
        KeyTaoCandidate(text: "謝", comment: nil, index: 1),
    ]
    hwState.candidatePanel = KeyTaoPanelModel(
        preedit: nil,
        candidates: [
            KeyTaoPanelCandidate(index: 0, label: "1", text: "谢", comment: nil, selected: true),
            KeyTaoPanelCandidate(index: 1, label: "2", text: "謝", comment: nil, selected: false),
        ],
        navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
    )
    view.update(state: hwState)
    expect(view.hasVisibleClipboardSuggestions, "Rule 4: clipboard suggestion hidden by candidate bar, NOT permanently consumed")

    // Clear handwriting candidates -> row returns to previous state
    view.updateHandwritingHasCandidates(false)
    view.update(state: .empty)
    expect(view.hasVisibleClipboardSuggestions, "Rule 4: clipboard suggestion still available once handwriting candidates clear without commit")
}

// MARK: - Test 5: Rule 9 & 10 — Offline Downloader, Error Texts, Stale Cleanup, Full Access, Accessibility

func testRule9And10DownloaderAndAccessibility() {
    // Verify URLSessionConfiguration matches Contract
    let cfg = KeyTaoIOSHandwritingDownloader.defaultConfiguration()
    expect(cfg.waitsForConnectivity == false, "Rule 9: waitsForConnectivity is false")
    expect(cfg.timeoutIntervalForRequest == 30.0, "Rule 9: data timeout is 30 s")
    expect(cfg.httpShouldSetCookies == false && cfg.httpCookieStorage == nil, "Rule 9: no cookies")
    expect(cfg.urlCache == nil && cfg.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData, "Rule 9: no cache")

    // Verify error classification
    expect(KeyTaoIOSHandwritingDownloader.classifyError(URLError(.notConnectedToInternet)) == .networkOrTimeout, "Rule 9: offline -> networkOrTimeout")
    expect(KeyTaoIOSHandwritingDownloader.classifyError(URLError(.timedOut)) == .networkOrTimeout, "Rule 9: timeout -> networkOrTimeout")
    expect(KeyTaoIOSHandwritingDownloader.classifyError(URLError(.networkConnectionLost)) == .networkOrTimeout, "Rule 9: connection lost -> networkOrTimeout")
    expect(KeyTaoIOSHandwritingDownloader.classifyError(URLError(.badServerResponse)) == .other, "Rule 9: badServerResponse -> other")
    expect(KeyTaoHandwritingDownloadErrorKind.networkOrTimeout.userMessage == "网断了，重试", "Rule 9: network error text exact")
    expect(KeyTaoHandwritingDownloadErrorKind.other.userMessage == "下载失败，重试", "Rule 9: other error text exact")
    expect(KeyTaoHandwritingDownloadErrorKind.appGroupUnavailable.userMessage == "无法访问共享容器", "Rule 9: App Group error text exact")

    // Offline local URLProtocol downloader tests
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("hw-dl-test-\(UUID().uuidString)", isDirectory: true)
    try! fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let modelsDir = root.appendingPathComponent("handwriting-models", isDirectory: true)
    let tmpDir = root.appendingPathComponent("tmp-handwriting", isDirectory: true)
    try! fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)

    // Stale temp cleanup: > 1 hour deleted, < 1 hour kept
    let now = Date()
    let oldTmp = tmpDir.appendingPathComponent("old.tmp")
    let freshTmp = tmpDir.appendingPathComponent("fresh.tmp")
    try! Data([1, 2, 3]).write(to: oldTmp)
    try! Data([4, 5, 6]).write(to: freshTmp)
    try! fm.setAttributes([.modificationDate: now.addingTimeInterval(-3601)], ofItemAtPath: oldTmp.path)
    try! fm.setAttributes([.modificationDate: now.addingTimeInterval(-1800)], ofItemAtPath: freshTmp.path)
    KeyTaoIOSHandwritingDownloader.cleanupStaleTempFiles(in: tmpDir, now: now)
    expect(!fm.fileExists(atPath: oldTmp.path), "Rule 9: temp file older than 1 hour deleted")
    expect(fm.fileExists(atPath: freshTmp.path), "Rule 9: fresh temp file (< 1 hour) preserved")

    let payload = Data((0..<32_768).map { UInt8($0 & 0xFF) })
    let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    let info = KeyTaoHandwritingModelInfo(
        id: "handwriting-tiny",
        fileName: "ppocrv6-tiny.kthw",
        size: Int64(payload.count),
        sha256: digest,
        url: "https://fake.local/ppocrv6-tiny.kthw"
    )

    func makeDownloader() -> KeyTaoIOSHandwritingDownloader {
        KeyTaoIOSHandwritingDownloader(
            sessionConfigurationFactory: {
                let c = KeyTaoIOSHandwritingDownloader.defaultConfiguration()
                c.protocolClasses = [FakeHandwritingURLProtocol.self]
                return c
            },
            nowProvider: { now }
        )
    }

    func runDownload(_ mode: FakeHandwritingURLProtocol.Mode, info: KeyTaoHandwritingModelInfo) -> (progress: [(Int64, Int64)], success: String?, failure: KeyTaoHandwritingDownloadErrorKind?) {
        FakeHandwritingURLProtocol.mode = mode
        let dl = makeDownloader()
        var progress: [(Int64, Int64)] = []
        var success: String?
        var failure: KeyTaoHandwritingDownloadErrorKind?
        var done = false
        dl.start(
            info: info,
            appGroupContainer: root,
            modelsDir: modelsDir,
            callbacks: .init(
                onProgress: { d, t in progress.append((d, t)) },
                onSuccess: { path in success = path; done = true },
                onFailure: { kind in failure = kind; done = true }
            )
        )
        let deadline = Date().addingTimeInterval(5.0)
        while !done && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        dl.invalidateAndCancel()
        return (progress, success, failure)
    }

    // 5a. Pre-existing older version file is NOT deleted if new download fails Content-Length mismatch
    try! fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
    let finalFile = modelsDir.appendingPathComponent(info.fileName)
    let oldContent = Data("old-version-bytes".utf8)
    try! oldContent.write(to: finalFile)

    let badLen = runDownload(.success(data: payload, chunks: 4, overrideContentLength: Int64(payload.count + 10)), info: info)
    expect(badLen.failure == .other && badLen.success == nil, "Rule 9: Content-Length mismatch refused")
    expect((try? Data(contentsOf: finalFile)) == oldContent, "Rule 9: older file preserved when download fails")

    // 5b. Wrong SHA-256 refused and older file preserved
    let badHashInfo = KeyTaoHandwritingModelInfo(id: info.id, fileName: info.fileName, size: info.size, sha256: String(repeating: "0", count: 64), url: info.url)
    let badHash = runDownload(.success(data: payload, chunks: 4, overrideContentLength: nil), info: badHashInfo)
    expect(badHash.failure == .other && badHash.success == nil, "Rule 9: SHA-256 mismatch refused")
    expect((try? Data(contentsOf: finalFile)) == oldContent, "Rule 9: older file preserved on SHA-256 mismatch")

    // 5c. Network timeout -> .networkOrTimeout ("网断了，重试")
    let timeoutRes = runDownload(.urlError(.timedOut), info: info)
    expect(timeoutRes.failure == .networkOrTimeout, "Rule 9: URLError.timedOut maps to networkOrTimeout")

    // 5d. Happy path: streams chunks, verifies SHA-256, atomically replaces older file, excludes from backup
    let okRes = runDownload(.success(data: payload, chunks: 4, overrideContentLength: nil), info: info)
    expect(okRes.success == finalFile.path && okRes.failure == nil, "Rule 9: verified download installs atomically via Darwin.rename")
    expect(!okRes.progress.isEmpty && okRes.progress.last?.0 == Int64(payload.count), "Rule 9: progress reported up to full size")
    expect((try? Data(contentsOf: finalFile)) == payload, "Rule 9: final file bytes match exact payload")
    let excluded = (try? finalFile.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
    expect(excluded, "Rule 9: installed model file excluded from backup")

    // 5e. Full Access off -> 去 App 下载 + re-check readiness when keyboard comes back
    let session = ContractFakeSession()
    let faModel = KeyTaoIOSHandwritingModel<String>(session: session)
    _ = faModel.onKeyboardAppear(hasFullAccess: false, hasAppGroup: false, padVisible: true)
    _ = faModel.onReadinessResult(ready: false, modelPath: nil, hasFullAccess: false, hasAppGroup: false)
    expect(faModel.downloadState == .missing(needsFullAccess: true), "Rule 9: Full Access off shows missing(needsFullAccess: true)")
    let tapOut = faModel.onDownloadButtonTapped()
    expect(tapOut == [.openContainingAppForDownload], "Rule 9: tap without Full Access opens App")
    // When keyboard comes back, readiness is checked again
    let returnOut = faModel.onKeyboardAppear(hasFullAccess: false, hasAppGroup: true, padVisible: true)
    expect(returnOut.contains(.requestReadinessCheck), "Rule 9: returning to keyboard re-checks readiness")

    // 5f. Failed download preserves lastProgress strokes; keyboard hide during download cancels and returns to missing
    let dlModel = KeyTaoIOSHandwritingModel<String>(session: ContractFakeSession())
    _ = dlModel.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
    _ = dlModel.onReadinessResult(ready: false, modelPath: nil, hasFullAccess: true, hasAppGroup: true)
    let dlStart1 = dlModel.onDownloadButtonTapped()
    let dlIdA: UInt64 = dlStart1.compactMap { if case .startDownload(_, let id) = $0 { return id }; return nil }.first ?? 0
    _ = dlModel.onDownloadProgress(downloadID: dlIdA, done: 645_590, total: 1_241_519) // ~52%
    expect(dlModel.downloadState.buttonAccessibilityLabel(modelInfo: .fallbackIPhone) == "取消下载，已下载 52%", "Rule 10: downloading VoiceOver label exact")
    _ = dlModel.onDownloadFailed(downloadID: dlIdA, kind: .networkOrTimeout)
    if case .failed(let msg, let lastP, let canRetry) = dlModel.downloadState {
        expect(msg == "网断了，重试" && abs(lastP - 0.52) < 0.01 && canRetry, "Rule 9: failed keeps progress strokes & exact error text")
    } else {
        expect(false, "Rule 9: expected failed state")
    }
    _ = dlModel.onDownloadButtonTapped() // retry -> downloading
    let padHideDuringDl = dlModel.onPadVisibilityChanged(visible: false, hasFullAccess: true, hasAppGroup: true)
    expect(padHideDuringDl.contains(.cancelDownload) && dlModel.downloadState == .missing(needsFullAccess: false), "Rule 8/9: leaving pad layer cancels download")
    _ = dlModel.onPadVisibilityChanged(visible: true, hasFullAccess: true, hasAppGroup: true)
    _ = dlModel.onDownloadButtonTapped() // start downloading again
    let hideDuringDl = dlModel.onKeyboardDisappear()
    expect(hideDuringDl.contains(.cancelDownload), "Rule 9: hide cancels active download")
    expect(dlModel.downloadState == .missing(needsFullAccess: false), "Rule 9: hide returns downloading state to missing")

    // Rule 10: Screen reader labels & non-trapping pad
    let view = makeKeyboardView(config: hwConfig, width: 390, showsGlobe: true)
    view.updateHandwritingUI(downloadState: .missing(needsFullAccess: false), modelInfo: .fallbackIPhone, animateReadyFade: false)
    let a11y = (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let padEl = a11y.first { $0.accessibilityIdentifier == "keytao-handwriting-pad" }
    let btnEl = a11y.first { $0.accessibilityIdentifier == "keytao-handwriting-download-button" }
    expect(padEl?.accessibilityLabel == "手写区" && padEl?.accessibilityTraits == UIAccessibilityTraits.none, "Rule 10: pad label is 手写区 and does not trap focus")
    expect(btnEl?.accessibilityLabel == "下载手写识别，1.2 MB", "Rule 10: download button VoiceOver label matches Contract")
    view.updateHandwritingUI(downloadState: .missing(needsFullAccess: true), modelInfo: .fallbackIPhone, animateReadyFade: false)
    let btnNoFA = ((view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }).first { $0.accessibilityIdentifier == "keytao-handwriting-download-button" }
    expect(btnNoFA?.accessibilityLabel == "去 App 下载", "Rule 10: no Full Access button label is 去 App 下载")
}

// MARK: - Test 6: Randomized Fuzz Test (>= 10,000 Sequences)

struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
    mutating func int(_ upper: Int) -> Int {
        Int(next() % UInt64(upper))
    }
}

func testRandomizedFuzz25000Sequences() {
    var rng = SplitMix64(state: 0x5EED_2026_1231)
    let totalSequences = 25_000
    var totalSteps = 0

    var strokeDesyncCount = 0
    var keyOrderCount = 0
    var keyDupCount = 0
    var keyLossCount = 0
    var textMismatchCount = 0
    var crossFieldCommitCount = 0
    var cancelledLeakCount = 0
    var outputOrderCount = 0
    var checkingKeyLossCount = 0
    var memWarnStrandedCount = 0
    var staleLoadClobberCount = 0
    var staleDownloadCorruptCount = 0
    var padDeadAfterSeqCount = 0

    for seq in 0..<totalSequences {
        let session = ContractFakeSession()
        let model = KeyTaoIOSHandwritingModel<Int>(session: session)
        var pendingRecs: [KeyTaoHandwritingRecognizeRequest] = []
        var activeTimer: UInt64? = nil
        var inFlightLoads: [(path: String, loadID: UInt64)] = []
        var inFlightDownloadIDs: [UInt64] = []
        var nextKeyID = 1
        var executedKeys: [Int] = []
        var executedKeySet: Set<Int> = []
        var discardedKeys: Set<Int> = []
        var currentFieldID = 1
        var commitLog: [(field: Int, text: String)] = []
        var editorText = ""
        var expectedEditorText = ""

        // Mirror KeyTaoIOSKeyboardView's ignored-touch state machine so fingers stay down
        // across candidate commits, auto-commits, memory warnings, key waits, and backspaces.
        var viewTouchID: Int? = nil
        var viewTouchIgnored = false
        var dispatchingStrokeDownID: Int? = nil
        var nextPointer = 1
        var nowMs: Int64 = 1_000
        var areaW: Float = 316
        var areaH: Float = 176
        var padStrokes = 0
        var padHasActive = false

        func process(_ outputs: [KeyTaoHandwritingModelOutput<Int>], field: Int) {
            var stage = 0
            for out in outputs {
                let s: Int
                switch out {
                case .commitText(let t):
                    s = 1
                    commitLog.append((field, t))
                    editorText.append(t)
                    expectedEditorText.append(t)
                case .replaceText(let prev, _, _, let t):
                    s = 1
                    commitLog.append((field, t))
                    if editorText.hasSuffix(prev) {
                        editorText.removeLast(prev.count)
                        editorText.append(t)
                    } else {
                        textMismatchCount += 1
                    }
                    if expectedEditorText.hasSuffix(prev) {
                        expectedEditorText.removeLast(prev.count)
                        expectedEditorText.append(t)
                    } else {
                        textMismatchCount += 1
                    }
                case .finishActivePadStroke:
                    s = 0
                    if padHasActive {
                        padHasActive = false
                        padStrokes += 1
                    }
                    if let active = viewTouchID, active != dispatchingStrokeDownID {
                        viewTouchIgnored = true
                    }
                case .clearPadStrokes:
                    s = 2
                    padStrokes = 0
                    padHasActive = false
                    if let active = viewTouchID, active != dispatchingStrokeDownID {
                        viewTouchIgnored = true
                    }
                case .popLastPadStroke:
                    s = 2
                    padStrokes = max(0, padStrokes - 1)
                case .discardActivePadStroke:
                    s = 2
                    padHasActive = false
                    if let active = viewTouchID, active != dispatchingStrokeDownID {
                        viewTouchIgnored = true
                    }
                case .replayPendingKeys(let keys):
                    s = 3
                    for k in keys {
                        if executedKeySet.contains(k) { keyDupCount += 1 }
                        if let last = executedKeys.last, k <= last { keyOrderCount += 1 }
                        executedKeySet.insert(k)
                        executedKeys.append(k)
                        editorText.append("[K\(k)]")
                        expectedEditorText.append("[K\(k)]")
                    }
                case .executeKey(let k):
                    s = 4
                    if executedKeySet.contains(k) { keyDupCount += 1 }
                    if let last = executedKeys.last, k <= last { keyOrderCount += 1 }
                    executedKeySet.insert(k)
                    executedKeys.append(k)
                    editorText.append("[K\(k)]")
                    expectedEditorText.append("[K\(k)]")
                case .passthroughBackspace:
                    s = 4
                    if !editorText.isEmpty { editorText.removeLast() }
                    if !expectedEditorText.isEmpty { expectedEditorText.removeLast() }
                case .cancelAutoCommitTimer:
                    s = 5
                    activeTimer = nil
                case .startAutoCommitTimer(let gen, _):
                    s = 5
                    activeTimer = gen
                case .requestRecognize(let req):
                    s = 5
                    pendingRecs.append(req)
                case .requestModelLoad(let path, let loadID):
                    s = 5
                    inFlightLoads.append((path, loadID))
                case .requestModelUnload:
                    s = 5
                case .startDownload(_, let downloadID):
                    s = 5
                    inFlightDownloadIDs.append(downloadID)
                default:
                    s = stage
                }
                if s > 0 && s < stage {
                    outputOrderCount += 1
                }
                if s > stage { stage = s }
            }
            if model.completedStrokeCount != Int(session.strokeCount) || padStrokes != Int(session.strokeCount) {
                strokeDesyncCount += 1
            }
            if session.sawCancelledPayload {
                cancelledLeakCount += 1
            }
            if editorText != expectedEditorText {
                textMismatchCount += 1
            }
        }

        func cancelViewTouch() {
            guard let p = viewTouchID else { return }
            let wasIgnored = viewTouchIgnored
            viewTouchID = nil
            viewTouchIgnored = false
            if !wasIgnored { padHasActive = false }
            process(model.onStrokeCancel(pointerID: p), field: currentFieldID)
        }

        // Start visible: 25% start in .checking (exercises M8.1), 60% ready, 15% missing
        process(model.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true), field: currentFieldID)
        let initMode = seq % 20
        if initMode < 12 {
            process(model.onReadinessResult(ready: true, modelPath: "/tmp/fuzz.kthw", hasFullAccess: true, hasAppGroup: true), field: currentFieldID)
        } else if initMode < 15 {
            process(model.onReadinessResult(ready: false, modelPath: nil, hasFullAccess: true, hasAppGroup: true), field: currentFieldID)
        }

        let steps = 24 + rng.int(22)
        for _ in 0..<steps {
            totalSteps += 1
            nowMs += Int64(10 + rng.int(120))
            let op = rng.int(20)
            switch op {
            case 0, 1, 2: // strokeDown (second finger blocked while first is down, even if ignored)
                if viewTouchID == nil && model.downloadState.isWritable {
                    let p = nextPointer; nextPointer += 1
                    viewTouchID = p
                    viewTouchIgnored = false
                    dispatchingStrokeDownID = p
                    let out = model.onStrokeDown(pointerID: p, x: Float(rng.int(Int(areaW))), y: Float(rng.int(Int(areaH))), areaWidth: areaW, areaHeight: areaH)
                    process(out, field: currentFieldID)
                    dispatchingStrokeDownID = nil
                    if model.isTrackingPointer(p) && viewTouchID == p && !viewTouchIgnored {
                        padHasActive = true
                    } else if !model.isTrackingPointer(p) && viewTouchID == p {
                        viewTouchID = nil
                        viewTouchIgnored = false
                    }
                } else if viewTouchID != nil && !model.isTrackingPointer {
                    // View still holds an ignored touch (e.g. after readiness-false reset); second finger stays blocked.
                } else if viewTouchID != nil {
                    let p2 = nextPointer; nextPointer += 1
                    let out = model.onStrokeDown(pointerID: p2, x: 50, y: 50, areaWidth: areaW, areaHeight: areaH)
                    if !out.isEmpty { strokeDesyncCount += 1 }
                }
            case 3: // strokeMove (ignored touch draws nothing and does not forward)
                if let p = viewTouchID, !viewTouchIgnored {
                    _ = model.onStrokeMove(pointerID: p, points: [(Float(rng.int(380) - 30), Float(rng.int(220) - 20))], areaWidth: areaW, areaHeight: areaH)
                }
            case 4, 5: // strokeUp (always notifies model even if ignored!)
                if let p = viewTouchID {
                    let wasIgnored = viewTouchIgnored
                    viewTouchID = nil
                    viewTouchIgnored = false
                    if !wasIgnored {
                        let wasActive = padHasActive
                        padHasActive = false
                        if wasActive { padStrokes += 1 }
                    }
                    process(model.onStrokeUp(pointerID: p, x: Float(rng.int(Int(areaW))), y: Float(rng.int(Int(areaH))), areaWidth: areaW, areaHeight: areaH, nowMs: nowMs), field: currentFieldID)
                }
            case 6: // strokeCancel (always notifies model even if ignored!)
                cancelViewTouch()
            case 7, 8: // recognitionResult (can arrive while finger is down!)
                if !pendingRecs.isEmpty {
                    let pick = rng.int(pendingRecs.count)
                    let req = pendingRecs.remove(at: pick)
                    let kind = rng.int(6)
                    let res: KeyTaoHandwritingRecognizeResult
                    switch kind {
                    case 0:
                        res = KeyTaoHandwritingRecognizeResult(ok: true, generation: req.generation, cancelled: true, candidates: [KeyTaoHandwritingCandidate(text: "坏", score: 0.99)])
                    case 1:
                        res = KeyTaoHandwritingRecognizeResult(ok: true, generation: req.generation, candidates: [])
                    case 2:
                        res = KeyTaoHandwritingRecognizeResult(ok: false, generation: req.generation, error: "err", candidates: [])
                    case 3:
                        res = KeyTaoHandwritingRecognizeResult(ok: false, generation: req.generation, error: "not_loaded", candidates: [])
                    default:
                        res = KeyTaoHandwritingRecognizeResult(ok: true, generation: req.generation, candidates: [
                            KeyTaoHandwritingCandidate(text: "字\(req.generation % 9)", score: 0.92),
                            KeyTaoHandwritingCandidate(text: "詞\(req.generation % 9)", score: 0.71),
                        ])
                    }
                    process(model.onRecognitionResult(res, rawJson: nil, nowMs: nowMs), field: currentFieldID)
                }
            case 9: // timerFired (auto-commit can fire while finger is down!)
                if let g = activeTimer {
                    let targetGen = (rng.int(4) == 0 && g > 1) ? (g - 1) : g
                    process(model.onAutoCommitTimerFired(generation: targetGen), field: currentFieldID)
                }
            case 10, 11: // beforeKeyCommit (key wait while finger is down!)
                let key = nextKeyID; nextKeyID += 1
                process(model.onBeforeKeyCommit(key: key, nowMs: nowMs), field: currentFieldID)
            case 12: // backspace (while finger is down or composing)
                process(model.onBackspace(), field: currentFieldID)
            case 13: // selectCandidate (two-thumb commit while finger is down!)
                let idx = rng.int(3)
                process(model.onSelectCandidate(index: idx), field: currentFieldID)
            case 14: // invalidateReplace
                process(model.onInvalidateReplace(), field: currentFieldID)
            case 15: // model load completion (including active & stale unloadedDuringLoad)
                if !inFlightLoads.isEmpty {
                    let pick = rng.int(inFlightLoads.count)
                    let entry = inFlightLoads.remove(at: pick)
                    let isStale = (model.activeLoadID != entry.loadID)
                    let wasActiveLoad = model.activeLoadID
                    let mode = rng.int(10)
                    let outs: [KeyTaoHandwritingModelOutput<Int>]
                    if mode < 2 {
                        outs = model.onModelLoadResult(succeeded: false, path: entry.path, unloadedDuringLoad: true, loadID: entry.loadID)
                    } else if mode == 2 {
                        outs = model.onModelLoadResult(succeeded: false, path: entry.path, unloadedDuringLoad: false, loadID: entry.loadID)
                    } else {
                        outs = model.onModelLoadResult(succeeded: true, path: entry.path, unloadedDuringLoad: false, loadID: entry.loadID)
                    }
                    if isStale && (!outs.isEmpty || model.activeLoadID != wasActiveLoad) {
                        staleLoadClobberCount += 1
                    }
                    process(outs, field: currentFieldID)
                }
            case 16: // download lifecycle
                let sub = rng.int(5)
                if sub == 0 {
                    process(model.onDownloadButtonTapped(), field: currentFieldID)
                } else if !inFlightDownloadIDs.isEmpty {
                    let pick = rng.int(inFlightDownloadIDs.count)
                    let dlID = inFlightDownloadIDs[pick]
                    let isStale = (model.activeDownloadID != dlID)
                    let stateBefore = model.downloadState
                    let outs: [KeyTaoHandwritingModelOutput<Int>]
                    if sub == 1 {
                        outs = model.onDownloadProgress(downloadID: dlID, done: Int64(rng.int(1_241_519)), total: 1_241_519)
                    } else if sub == 2 {
                        inFlightDownloadIDs.remove(at: pick)
                        outs = model.onDownloadSucceeded(downloadID: dlID, verifiedPath: "/tmp/fuzz.kthw")
                    } else {
                        inFlightDownloadIDs.remove(at: pick)
                        outs = model.onDownloadFailed(downloadID: dlID, kind: rng.int(2) == 0 ? .networkOrTimeout : .other)
                    }
                    if isStale && (!outs.isEmpty || model.downloadState != stateBefore) {
                        staleDownloadCorruptCount += 1
                    }
                    process(outs, field: currentFieldID)
                }
            case 17: // readiness completes if .checking
                if model.downloadState == .checking {
                    let ready = (rng.int(3) != 0)
                    let pendingBefore = model.pendingKeyCount
                    let outs = model.onReadinessResult(ready: ready, modelPath: ready ? "/tmp/fuzz.kthw" : nil, hasFullAccess: true, hasAppGroup: true)
                    process(outs, field: currentFieldID)
                    if !ready && pendingBefore > 0 && !outs.contains(where: { if case .replayPendingKeys = $0 { return true }; return false }) {
                        checkingKeyLossCount += pendingBefore
                    }
                }
            case 18: // rotation or memory warning (explicitly while finger may be down!)
                if rng.int(2) == 0 {
                    areaW = (areaW == 316) ? 500 : 316
                    areaH = (areaH == 176) ? 110 : 176
                    cancelViewTouch()
                    process(model.onPadSizeChanged(areaWidth: areaW, areaHeight: areaH), field: currentFieldID)
                } else {
                    let wasLoadingWithStrokes = model.isModelLoading && model.completedStrokeCount > 0
                    process(model.onMemoryWarning(), field: currentFieldID)
                    if wasLoadingWithStrokes && !model.isModelLoading && model.completedStrokeCount > 0 {
                        memWarnStrandedCount += 1
                    }
                }
            default: // field switch / hide-show
                if rng.int(2) == 0 {
                    currentFieldID += 1
                    editorText = ""
                    expectedEditorText = ""
                    let pendingCountBefore = model.pendingKeyCount
                    if pendingCountBefore > 0 {
                        for k in (nextKeyID - pendingCountBefore)..<nextKeyID { discardedKeys.insert(k) }
                    }
                    process(model.onReset(discardPendingKeys: true), field: currentFieldID)
                    let commitsBefore = commitLog.count
                    if let oldReq = pendingRecs.first {
                        let staleRes = KeyTaoHandwritingRecognizeResult(ok: true, generation: oldReq.generation, cancelled: false, candidates: [KeyTaoHandwritingCandidate(text: "LEAK", score: 0.99)])
                        process(model.onRecognitionResult(staleRes, rawJson: nil, nowMs: nowMs), field: currentFieldID)
                    }
                    if commitLog.count != commitsBefore {
                        crossFieldCommitCount += 1
                    }
                } else {
                    cancelViewTouch()
                    let pendingCountBefore = model.pendingKeyCount
                    if pendingCountBefore > 0 {
                        for k in (nextKeyID - pendingCountBefore)..<nextKeyID { discardedKeys.insert(k) }
                    }
                    process(model.onKeyboardDisappear(), field: currentFieldID)
                    if rng.int(2) == 0 {
                        process(model.onIdleUnloadTimerFired(), field: currentFieldID)
                    }
                    process(model.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true), field: currentFieldID)
                    process(model.onReadinessResult(ready: true, modelPath: "/tmp/fuzz.kthw", hasFullAccess: true, hasAppGroup: true), field: currentFieldID)
                }
            }
        }

        // Lift any finger still held down at the end of the sequence (even if ignored).
        if let p = viewTouchID {
            let wasIgnored = viewTouchIgnored
            viewTouchID = nil
            viewTouchIgnored = false
            if !wasIgnored {
                let wasActive = padHasActive
                padHasActive = false
                if wasActive { padStrokes += 1 }
            }
            process(model.onStrokeUp(pointerID: p, x: 40, y: 40, areaWidth: areaW, areaHeight: areaH, nowMs: nowMs + 10), field: currentFieldID)
        }

        // Drain pending loads so key accounting settles cleanly.
        for _ in 0..<4 where !inFlightLoads.isEmpty {
            let loads = inFlightLoads; inFlightLoads.removeAll()
            for entry in loads {
                process(model.onModelLoadResult(succeeded: true, path: entry.path, unloadedDuringLoad: false, loadID: entry.loadID), field: currentFieldID)
            }
        }

        // Ensure pad is ready, then prove the pad ALWAYS accepts a brand-new stroke afterwards!
        if case .downloading = model.downloadState {
            process(model.onDownloadButtonTapped(), field: currentFieldID)
        }
        if !model.downloadState.isWritable {
            process(model.onReadinessResult(ready: true, modelPath: "/tmp/fuzz.kthw", hasFullAccess: true, hasAppGroup: true), field: currentFieldID)
        }
        if model.isTrackingPointer {
            padDeadAfterSeqCount += 1
        } else {
            let probePtr = nextPointer; nextPointer += 1
            dispatchingStrokeDownID = probePtr
            viewTouchID = probePtr
            viewTouchIgnored = false
            let downOut = model.onStrokeDown(pointerID: probePtr, x: 30, y: 30, areaWidth: areaW, areaHeight: areaH)
            process(downOut, field: currentFieldID)
            dispatchingStrokeDownID = nil
            let accepted = model.isTrackingPointer(probePtr)
            if accepted {
                padHasActive = true
                _ = model.onStrokeMove(pointerID: probePtr, points: [(60, 60)], areaWidth: areaW, areaHeight: areaH)
                viewTouchID = nil
                padHasActive = false
                padStrokes += 1
                let strokesBeforeUp = model.completedStrokeCount
                process(model.onStrokeUp(pointerID: probePtr, x: 80, y: 80, areaWidth: areaW, areaHeight: areaH, nowMs: nowMs + 20), field: currentFieldID)
                if model.completedStrokeCount != strokesBeforeUp + 1 || model.isTrackingPointer {
                    padDeadAfterSeqCount += 1
                }
            } else {
                padDeadAfterSeqCount += 1
            }
        }

        // Verify total key accounting (zero silent losses!)
        let expectedTotal = nextKeyID - 1
        let accounted = executedKeySet.count + discardedKeys.count + model.pendingKeyCount
        if accounted < expectedTotal {
            keyLossCount += (expectedTotal - accounted)
        }
    }

    print("FUZZ [\(totalSequences) sequences, \(totalSteps) steps]: strokeDesync=\(strokeDesyncCount) keyOrder=\(keyOrderCount) keyDup=\(keyDupCount) keyLoss=\(keyLossCount) textMismatch=\(textMismatchCount) crossFieldCommit=\(crossFieldCommitCount) cancelledLeak=\(cancelledLeakCount) outputOrder=\(outputOrderCount) checkingKeyLoss=\(checkingKeyLossCount) memWarnStranded=\(memWarnStrandedCount) staleLoadClobber=\(staleLoadClobberCount) staleDownloadCorrupt=\(staleDownloadCorruptCount) padDeadAfterSeq=\(padDeadAfterSeqCount)")
    expect(strokeDesyncCount == 0, "Fuzz 25k: strokeDesync == 0 (got \(strokeDesyncCount))")
    expect(keyOrderCount == 0, "Fuzz 25k: keyOrder == 0 (got \(keyOrderCount))")
    expect(keyDupCount == 0, "Fuzz 25k: keyDup == 0 (got \(keyDupCount))")
    expect(keyLossCount == 0, "Fuzz 25k: keyLoss == 0 (got \(keyLossCount))")
    expect(textMismatchCount == 0, "Fuzz 25k: textMismatch == 0 (got \(textMismatchCount))")
    expect(crossFieldCommitCount == 0, "Fuzz 25k: crossFieldCommit == 0 (got \(crossFieldCommitCount))")
    expect(cancelledLeakCount == 0, "Fuzz 25k: cancelledLeak == 0 (got \(cancelledLeakCount))")
    expect(outputOrderCount == 0, "Fuzz 25k: outputOrder == 0 (got \(outputOrderCount))")
    expect(checkingKeyLossCount == 0, "Fuzz 25k: checkingKeyLoss == 0 (got \(checkingKeyLossCount))")
    expect(memWarnStrandedCount == 0, "Fuzz 25k: memWarnStranded == 0 (got \(memWarnStrandedCount))")
    expect(staleLoadClobberCount == 0, "Fuzz 25k: staleLoadClobber == 0 (got \(staleLoadClobberCount))")
    expect(staleDownloadCorruptCount == 0, "Fuzz 25k: staleDownloadCorrupt == 0 (got \(staleDownloadCorruptCount))")
    expect(padDeadAfterSeqCount == 0, "Fuzz 25k: pad always accepts new stroke after finger-down sequences (got \(padDeadAfterSeqCount))")
}

// MARK: - Test 7: First-Review Repair Regressions (M1-M4, M7-M10, S1-S6, S8)

func srgbLuminance(_ c: UIColor) -> Double {
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    c.getRed(&r, green: &g, blue: &b, alpha: &a)
    func lin(_ v: CGFloat) -> Double {
        let x = max(0.0, min(1.0, Double(v)))
        return x <= 0.03928 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
}

func compositeOver(_ fg: UIColor, bg: UIColor) -> UIColor {
    var fr: CGFloat = 0, fg2: CGFloat = 0, fb: CGFloat = 0, fa: CGFloat = 0
    var br: CGFloat = 0, bg2: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
    fg.getRed(&fr, green: &fg2, blue: &fb, alpha: &fa)
    bg.getRed(&br, green: &bg2, blue: &bb, alpha: &ba)
    return UIColor(
        red: fr * fa + br * (1 - fa),
        green: fg2 * fa + bg2 * (1 - fa),
        blue: fb * fa + bb * (1 - fa),
        alpha: 1
    )
}

func wcagContrast(_ fg: UIColor, over bg: UIColor) -> Double {
    let eff = compositeOver(fg, bg: bg)
    let l1 = srgbLuminance(eff)
    let l2 = srgbLuminance(bg)
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
}

func auditThemePalette(label: String, theme: KeyTaoImeTheme, isGlass: Bool) {
    let keyStyle = theme.mobile.keyboard.key
    let fnStyle = keyStyle.applying(theme.mobile.keyboard.keyTypes["function"])
    let pal = KeyTaoIOSHandwritingPadView.resolvePalette(
        theme: theme,
        keyStyle: keyStyle,
        fnStyle: fnStyle,
        isGlass: isGlass,
        displayScale: 2.0
    )
    let rBtn = wcagContrast(pal.onAccent, over: pal.accent)
    let rTrack = wcagContrast(pal.downloadingText, over: pal.downloadingTrack)
    let rFill = wcagContrast(pal.downloadingText, over: pal.downloadingFill)
    let rInk = wcagContrast(pal.ink, over: pal.padBackground)
    let rCloseTrack = wcagContrast(pal.downloadingClose, over: pal.downloadingTrack)
    let rCloseFill = wcagContrast(pal.downloadingClose, over: pal.downloadingFill)
    let rCellsBorder = wcagContrast(pal.fnBorder, over: pal.padBackground)
    let rPale = wcagContrast(pal.paleStroke, over: pal.padBackground)
    let rFillVsTrack = wcagContrast(pal.downloadingFill, over: pal.downloadingTrack)

    expect(rBtn >= 4.5, "M10 [\(label)]: button text >= 4.5:1 (got \(String(format: "%.2f", rBtn)))")
    expect(rTrack >= 4.5, "M10 [\(label)]: dl text on track >= 4.5:1 (got \(String(format: "%.2f", rTrack)))")
    expect(rFill >= 4.5, "M10 [\(label)]: dl text on fill >= 4.5:1 (got \(String(format: "%.2f", rFill)))")
    expect(rInk >= 4.5, "M10 [\(label)]: ink on pad >= 4.5:1 (got \(String(format: "%.2f", rInk)))")
    expect(rCloseTrack >= 3.5, "M10 [\(label)]: close icon on track >= 3.5:1 (got \(String(format: "%.2f", rCloseTrack)))")
    expect(rCloseFill >= 3.5, "M10 [\(label)]: close icon on fill >= 3.5:1 (got \(String(format: "%.2f", rCloseFill)))")
    expect(rCellsBorder >= 1.50, "M10 [\(label)]: practice cells visible >= 1.50:1 (got \(String(format: "%.2f", rCellsBorder)))")
    expect(rPale >= 1.30 && rPale <= 1.90, "M10 [\(label)]: pale strokes visible & pale in [1.30, 1.90] (got \(String(format: "%.2f", rPale)))")
    expect(rFillVsTrack >= 1.15, "M10 [\(label)]: downloading fill visible over track >= 1.15:1 (got \(String(format: "%.2f", rFillVsTrack)))")

    // Accent color of the theme stays untouched wherever it already passes >= 4.5:1 against white/darkInk
    // and >= 3.0:1 against padBackground.
    if let rawAccent = theme.ui.accentColor {
        let accentUIColor = rawAccent.uiColor
        let white = UIColor.white
        let darkInk = UIColor(red: 16.0 / 255.0, green: 33.0 / 255.0, blue: 60.0 / 255.0, alpha: 1)
        let alreadyPasses = max(wcagContrast(white, over: accentUIColor), wcagContrast(darkInk, over: accentUIColor)) >= 4.5
            && wcagContrast(accentUIColor, over: pal.padBackground) >= 3.0
        if alreadyPasses {
            var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
            var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
            accentUIColor.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
            pal.accent.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
            expect(abs(r1 - r2) < 0.01 && abs(g1 - g2) < 0.01 && abs(b1 - b2) < 0.01,
                   "M10 [\(label)]: passing theme accent color preserved untouched")
        }
    }
}

func testRepairRegressions() {
    let fm = FileManager.default
    let tmpRoot = fm.temporaryDirectory.appendingPathComponent("hw-repair-tests-\(UUID().uuidString)", isDirectory: true)
    try! fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpRoot) }

    // M1: URLSession retain cycle fixed — downloader deallocates after completion without manual invalidateAndCancel()
    do {
        let payload = Data((0..<16_384).map { UInt8(($0 * 7) & 0xFF) })
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let info = KeyTaoHandwritingModelInfo(id: "handwriting-tiny", fileName: "ppocrv6-tiny.kthw", size: Int64(payload.count), sha256: digest, url: "https://fake.local/m1.kthw")
        FakeHandwritingURLProtocol.mode = .success(data: payload, chunks: 3, overrideContentLength: nil)
        let modelsDir = tmpRoot.appendingPathComponent("m1/handwriting-models", isDirectory: true)
        weak var weakDL: KeyTaoIOSHandwritingDownloader?
        var completed = false
        autoreleasepool {
            let dl = KeyTaoIOSHandwritingDownloader(sessionConfigurationFactory: {
                let c = KeyTaoIOSHandwritingDownloader.defaultConfiguration()
                c.protocolClasses = [FakeHandwritingURLProtocol.self]
                return c
            })
            weakDL = dl
            dl.start(info: info, appGroupContainer: tmpRoot.appendingPathComponent("m1"), modelsDir: modelsDir, callbacks: .init(
                onProgress: { _, _ in },
                onSuccess: { _ in completed = true },
                onFailure: { _ in completed = true }
            ))
            let deadline = Date().addingTimeInterval(4.0)
            while !completed && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            // Intentionally do NOT call dl.invalidateAndCancel()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        expect(completed, "M1: download completed")
        expect(weakDL == nil, "M1: downloader deallocated after completion (no URLSession retain cycle)")
    }

    // M2 + S8: One process-wide runtime + controller lease refcounting (second controller shares 1 handle;
    // leaving controller 1 keeps handle while controller 2 uses it; leaving last controller unloads handle)
    do {
        stubResetHandleStats()
        var rt1: KeyTaoIOSHandwritingRuntime? = KeyTaoIOSHandwritingRuntime()
        var rt2: KeyTaoIOSHandwritingRuntime? = KeyTaoIOSHandwritingRuntime()
        var doneCount = 0
        rt1?.loadFile(path: "/tmp/a.kthw") { outcome in
            if case .loaded = outcome { doneCount += 1 }
        }
        rt2?.loadFile(path: "/tmp/b.kthw") { outcome in
            if case .loaded = outcome { doneCount += 1 }
        }
        let deadline = Date().addingTimeInterval(3.0)
        while doneCount < 2 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let statsBoth = stubHandleStats()
        expect(doneCount == 2, "M2: both controllers completed load")
        expect(statsBoth.maxConcurrent == 1 && statsBoth.active == 1, "M2: process keeps at most 1 handle (max=\(statsBoth.maxConcurrent), active=\(statsBoth.active))")
        expect(statsBoth.loadOnMain == 0, "M2: model load runs off main thread")

        // Controller 1 goes away while Controller 2 still uses the model -> MUST NOT unload!
        rt1 = nil
        let statsAfterFirstGone = stubHandleStats()
        expect(statsAfterFirstGone.active == 1 && KeyTaoIOSHandwritingRuntime.hasLoadedHandleForTesting, "M2: controller 1 deinit does NOT unload model while controller 2 uses it")

        // Controller 2 still recognizes cleanly
        var recOK = false
        let req = KeyTaoHandwritingRecognizeRequest(generation: 1, pointsXY: [10, 10, 20, 20], strokeLengths: [2], areaWidth: 300, areaHeight: 176)
        rt2?.recognize(request: req) { res, _ in recOK = res.ok }
        let d2 = Date().addingTimeInterval(2.0)
        while !recOK && Date() < d2 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        expect(recOK, "M2: controller 2 still recognizes after controller 1 left")

        // Controller 2 (the last one) goes away -> MUST unload!
        rt2 = nil
        let statsAfterLastGone = stubHandleStats()
        expect(statsAfterLastGone.active == 0 && !KeyTaoIOSHandwritingRuntime.hasLoadedHandleForTesting, "M2: last controller deinit unloads model (active=\(statsAfterLastGone.active))")

        // S8: unloadForIdle on last active controller unloads handle cleanly
        let rtIdle = KeyTaoIOSHandwritingRuntime()
        var idleLoaded = false
        rtIdle.loadFile(path: "/tmp/idle.kthw") { if case .loaded = $0 { idleLoaded = true } }
        let d3 = Date().addingTimeInterval(2.0)
        while !idleLoaded && Date() < d3 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        expect(stubHandleStats().active == 1, "S8: loaded before idle unload")
        rtIdle.unloadForIdle()
        expect(stubHandleStats().active == 0, "S8: unloadForIdle releases model when last active controller")
    }

    // M3 (coordinator decision): password field shows English keyboard; private field keeps pad with learning off
    do {
        let view = makeKeyboardView(config: hwConfig, width: 390, showsGlobe: true)
        expect(view.hasVisibleHandwritingPad, "M3: normal field shows handwriting pad")

        // Private / no-learning non-password field: keeps pad and learning stays off
        let privateTraits = KeyTaoHostTraits(returnKeyType: .default, keyboardType: .default, autocapitalizationType: .none, isSecureTextEntry: false)
        view.learningEnabled = false
        view.update(hostTraits: privateTraits)
        view.layoutIfNeeded()
        expect(view.hasVisibleHandwritingPad && !view.learningEnabled, "M3: private field keeps handwriting pad and disables learning")

        // Password field (isSecureTextEntry == true): switches to English letters like every other Chinese keyboard
        let passwordTraits = KeyTaoHostTraits(returnKeyType: .default, keyboardType: .default, autocapitalizationType: .none, isSecureTextEntry: true)
        view.update(hostTraits: passwordTraits)
        view.layoutIfNeeded()
        expect(!view.hasVisibleHandwritingPad, "M3: password field hides handwriting pad and shows English keyboard")
    }

    // M4: Tapping candidate expand button (⌄) keeps handwriting candidates & strokes alive
    do {
        final class ExpandSpy: BaseKeyboardDelegate {
            var visibilityChanges: [Bool] = []
            override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadVisibilityChanged visible: Bool) {
                visibilityChanges.append(visible)
            }
            override func keyboardView(_ view: KeyTaoIOSKeyboardView, requestExpandedCandidates completion: @escaping ([KeyTaoCandidate]) -> Void) {
                completion(["你", "您", "妳", "称", "弥", "祢", "尔", "仍"].enumerated().map { KeyTaoCandidate(text: $1, comment: nil, index: $0) })
            }
        }
        let view = makeKeyboardView(config: hwConfig, width: 390, showsGlobe: true)
        let spy = ExpandSpy()
        view.delegate = spy
        view.updateHandwritingUI(downloadState: .ready, modelInfo: .fallbackIPhone, animateReadyFade: false)
        view.handwritingPadViewForTesting?.setStrokesForRendering([[CGPoint(x: 20, y: 20), CGPoint(x: 80, y: 80)]])
        view.updateHandwritingHasCandidates(true)
        var st = KeyTaoImeState.empty
        let cands = ["你", "您", "妳", "称", "弥", "祢", "尔", "仍"]
        st.candidates = cands.enumerated().map { KeyTaoCandidate(text: $1, comment: nil, index: $0) }
        st.candidatePanel = KeyTaoPanelModel(
            preedit: nil,
            candidates: cands.enumerated().map { KeyTaoPanelCandidate(index: $0, label: "\($0 + 1)", text: $1, comment: nil, selected: $0 == 0) },
            navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
        )
        view.update(state: st)
        view.layoutIfNeeded()
        spy.visibilityChanges.removeAll()

        let a11y = (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
        if let expandEl = a11y.first(where: { ($0.accessibilityIdentifier ?? "").contains("expand") || ($0.accessibilityLabel ?? "").contains("展开") }) {
            _ = expandEl.accessibilityActivate()
        } else {
            view.tapForTesting(at: CGPoint(x: 325, y: 22))
        }
        view.layoutIfNeeded()
        expect(!spy.visibilityChanges.contains(false), "M4: expanding candidates does NOT emit handwritingPadVisibilityChanged(false)")
        expect(view.handwritingPadViewForTesting?.isHidden == true, "M4: pad view hidden while expanded candidate panel covers it")
        expect(view.handwritingPadViewForTesting?.committedStrokeCountForTesting == 1, "M4: committed strokes preserved while candidate panel expanded")

        // Collapse expanded candidates -> pad reappears with strokes still intact and no visibility churn
        view.tapForTesting(at: CGPoint(x: 325, y: 22))
        view.layoutIfNeeded()
        expect(!spy.visibilityChanges.contains(false), "M4: collapsing candidates never dropped handwriting visibility")
        expect(view.handwritingPadViewForTesting?.isHidden == false, "M4: pad view visible again after collapsing candidate panel")
        expect(view.handwritingPadViewForTesting?.committedStrokeCountForTesting == 1, "M4: strokes still intact after collapsing candidate panel")
    }

    // M7: Field switch right before touch down (handwritingStrokeDown returns false) leaves 0 phantom strokes
    do {
        final class RejectSpy: BaseKeyboardDelegate {
            var calls = 0
            override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeDown pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float) -> Bool {
                calls += 1
                return false
            }
        }
        let view = makeKeyboardView(config: hwConfig, width: 390, showsGlobe: true)
        let spy = RejectSpy()
        view.delegate = spy
        view.updateHandwritingUI(downloadState: .ready, modelInfo: .fallbackIPhone, animateReadyFade: false)
        let padRect = view.handwritingPadHitRectForTesting
        let padView = view.handwritingPadViewForTesting!
        let tok = NSObject()
        let tid = ObjectIdentifier(tok)
        _ = view.handwritingTouchDownForTesting(id: tid, at: CGPoint(x: padRect.midX, y: padRect.midY))
        view.handwritingTouchMoveForTesting(id: tid, points: [CGPoint(x: padRect.midX + 30, y: padRect.midY + 20)])
        view.handwritingTouchUpForTesting(id: tid, at: CGPoint(x: padRect.midX + 40, y: padRect.midY + 25))
        expect(spy.calls == 1, "M7: strokeDown was delegated")
        expect(padView.committedStrokeCountForTesting == 0 && !padView.hasActiveStrokeForTesting, "M7: rejected strokeDown leaves 0 phantom strokes on pad")
    }

    // M8 (all 4 deterministic races)
    do {
        // M8.1: key pressed during .checking before readiness answers missing is replayed in FIFO order
        let core1 = ContractFakeSession()
        let m1 = KeyTaoIOSHandwritingModel<Int>(session: core1)
        _ = m1.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
        _ = m1.onStrokeDown(pointerID: 1, x: 50, y: 50, areaWidth: 300, areaHeight: 176)
        _ = m1.onStrokeUp(pointerID: 1, x: 80, y: 80, areaWidth: 300, areaHeight: 176, nowMs: 100)
        _ = m1.onBeforeKeyCommit(key: 42, nowMs: 110)
        let missOuts = m1.onReadinessResult(ready: false, modelPath: nil, hasFullAccess: true, hasAppGroup: true)
        expect(missOuts.contains(.replayPendingKeys([42])), "M8.1: key pressed during .checking replayed when readiness answers missing")

        // M8.2: memory warning while model loading resets cleanly without stranding strokes, and not_loaded never sends "[]"
        let core2 = ContractFakeSession()
        let m2 = KeyTaoIOSHandwritingModel<Int>(session: core2)
        _ = m2.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
        _ = m2.onReadinessResult(ready: true, modelPath: "/tmp/m.kthw", hasFullAccess: true, hasAppGroup: true)
        let dOut = m2.onStrokeDown(pointerID: 1, x: 10, y: 10, areaWidth: 300, areaHeight: 176)
        let lid: UInt64 = dOut.compactMap { if case .requestModelLoad(_, let id) = $0 { return id }; return nil }.first ?? 0
        _ = m2.onStrokeUp(pointerID: 1, x: 60, y: 60, areaWidth: 300, areaHeight: 176, nowMs: 100)
        _ = m2.onBeforeKeyCommit(key: 7, nowMs: 110)
        let memOuts = m2.onMemoryWarning()
        _ = m2.onModelLoadResult(succeeded: false, path: "/tmp/m.kthw", unloadedDuringLoad: true, loadID: lid)
        expect(memOuts.contains(.clearPadStrokes) && memOuts.contains(.replayPendingKeys([7])), "M8.2: memory warning during load resets pad and replays waiting key")
        expect(m2.completedStrokeCount == 0 && !core2.recognitionPending, "M8.2: zero stranded strokes after memory warning")
        // Verify not_loaded triggers reload instead of passing "[]" to session
        let d2 = m2.onStrokeDown(pointerID: 2, x: 10, y: 10, areaWidth: 300, areaHeight: 176)
        let lid2: UInt64 = d2.compactMap { if case .requestModelLoad(_, let id) = $0 { return id }; return nil }.first ?? 0
        _ = m2.onModelLoadResult(succeeded: true, path: "/tmp/m.kthw", loadID: lid2)
        let u2 = m2.onStrokeUp(pointerID: 2, x: 60, y: 60, areaWidth: 300, areaHeight: 176, nowMs: 200)
        let gen2 = u2.compactMap { if case .requestRecognize(let r) = $0 { return r.generation }; return nil }.first!
        let callsBefore = core2.recognitionResultCalls
        let notLoadedOuts = m2.onRecognitionResult(KeyTaoHandwritingRecognizeResult(ok: false, generation: gen2, error: "not_loaded"), rawJson: nil, nowMs: 210)
        expect(core2.recognitionResultCalls == callsBefore, "M8.2: not_loaded is never passed as [] to session")
        expect(notLoadedOuts.contains(where: { if case .requestModelLoad = $0 { return true }; return false }), "M8.2: not_loaded schedules reload for visible pad")

        // M8.3: stale loadID (.unloadedDuringLoad) does not clobber newer loadID or deferredRecognize
        let core3 = ContractFakeSession()
        let m3 = KeyTaoIOSHandwritingModel<Int>(session: core3)
        _ = m3.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
        _ = m3.onReadinessResult(ready: true, modelPath: "/tmp/m.kthw", hasFullAccess: true, hasAppGroup: true)
        let l1Out = m3.onStrokeDown(pointerID: 1, x: 10, y: 10, areaWidth: 300, areaHeight: 176)
        let loadID1: UInt64 = l1Out.compactMap { if case .requestModelLoad(_, let id) = $0 { return id }; return nil }.first ?? 0
        _ = m3.onKeyboardDisappear()
        _ = m3.onMemoryWarning()
        _ = m3.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
        let l2Out = m3.onStrokeDown(pointerID: 2, x: 20, y: 20, areaWidth: 300, areaHeight: 176)
        let loadID2: UInt64 = l2Out.compactMap { if case .requestModelLoad(_, let id) = $0 { return id }; return nil }.first ?? 0
        _ = m3.onStrokeUp(pointerID: 2, x: 90, y: 90, areaWidth: 300, areaHeight: 176, nowMs: 200)
        // Stale Load #1 arrives first -> ignored!
        let staleOut = m3.onModelLoadResult(succeeded: false, path: "/tmp/m.kthw", unloadedDuringLoad: true, loadID: loadID1)
        expect(staleOut.isEmpty && m3.isModelLoading, "M8.3: stale loadID #1 ignored")
        // Load #2 succeeds -> deferred recognize fires!
        let l2Done = m3.onModelLoadResult(succeeded: true, path: "/tmp/m.kthw", loadID: loadID2)
        expect(l2Done.contains(where: { if case .requestRecognize = $0 { return true }; return false }), "M8.3: loadID #2 still fires deferredRecognize")

        // M8.4: stale downloadID callback after cancel + restart does not corrupt download #2
        let core4 = ContractFakeSession()
        let m4 = KeyTaoIOSHandwritingModel<Int>(session: core4)
        _ = m4.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
        _ = m4.onReadinessResult(ready: false, modelPath: nil, hasFullAccess: true, hasAppGroup: true)
        let dl1Out = m4.onDownloadButtonTapped()
        let dlID1: UInt64 = dl1Out.compactMap { if case .startDownload(_, let id) = $0 { return id }; return nil }.first ?? 0
        _ = m4.onDownloadButtonTapped() // cancel #1
        let dl2Out = m4.onDownloadButtonTapped() // start #2
        let dlID2: UInt64 = dl2Out.compactMap { if case .startDownload(_, let id) = $0 { return id }; return nil }.first ?? 0
        expect(dlID2 > dlID1, "M8.4: restarted download gets fresh downloadID")
        let staleFail = m4.onDownloadFailed(downloadID: dlID1, kind: .networkOrTimeout)
        expect(staleFail.isEmpty, "M8.4: stale failure from download #1 ignored")
        if case .downloading = m4.downloadState {
            expect(true, "M8.4: active download #2 stays downloading")
        } else {
            expect(false, "M8.4: active download #2 corrupted to \(m4.downloadState)")
        }
    }

    // M9: Downloader refuses cross-host 302 redirect and HTTPS -> HTTP downgrade
    do {
        let payload = Data((0..<8_192).map { UInt8($0 & 0xFF) })
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        for (name, target) in [
            ("cross-host", "https://evil.example/redirected.kthw"),
            ("https-downgrade", "http://fake.local/ppocrv6-tiny.kthw"),
        ] {
            FakeHandwritingURLProtocol.mode = .redirect(to: target, data: payload)
            let dl = KeyTaoIOSHandwritingDownloader(sessionConfigurationFactory: {
                let c = KeyTaoIOSHandwritingDownloader.defaultConfiguration()
                c.protocolClasses = [FakeHandwritingURLProtocol.self]
                return c
            })
            let info = KeyTaoHandwritingModelInfo(id: "handwriting-tiny", fileName: "ppocrv6-tiny.kthw", size: Int64(payload.count), sha256: digest, url: "https://fake.local/ppocrv6-tiny.kthw")
            let subRoot = tmpRoot.appendingPathComponent("m9-\(name)", isDirectory: true)
            let modelsDir = subRoot.appendingPathComponent("handwriting-models", isDirectory: true)
            var succeeded: String?
            var failed: KeyTaoHandwritingDownloadErrorKind?
            var done = false
            dl.start(info: info, appGroupContainer: subRoot, modelsDir: modelsDir, callbacks: .init(
                onProgress: { _, _ in },
                onSuccess: { p in succeeded = p; done = true },
                onFailure: { k in failed = k; done = true }
            ))
            let deadline = Date().addingTimeInterval(4.0)
            while !done && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            dl.invalidateAndCancel()
            expect(succeeded == nil && failed == .other, "M9 [\(name)]: redirect refused cleanly (succeeded=\(String(describing: succeeded)), failed=\(String(describing: failed)))")
            let tmpLeftovers = (try? fm.contentsOfDirectory(atPath: subRoot.appendingPathComponent("tmp-handwriting").path)) ?? []
            expect(tmpLeftovers.isEmpty, "M9 [\(name)]: zero temp files left behind")
        }
    }

    // M10: Contrast, pale strokes, visible practice cells, and untouched passing accent across fixtures
    do {
        auditThemePalette(label: "default-light", theme: lightTheme, isGlass: false)
        auditThemePalette(label: "default-dark", theme: darkTheme, isGlass: false)
        let fixturesDir = URL(fileURLWithPath: args[1]).deletingLastPathComponent()
        for fname in ["blank-light.json", "blank-dark.json", "standard-light.json", "standard-dark.json"] {
            let url = fixturesDir.appendingPathComponent(fname)
            if let data = try? Data(contentsOf: url),
               let th = try? JSONDecoder().decode(KeyTaoImeTheme.self, from: data) {
                auditThemePalette(label: fname, theme: th, isGlass: false)
            }
        }
        // Synthetic keycap-day (dark teal fnBg on cream pad), liquid-glass-night, flow-day (transparent white)
        var keycapDay = lightTheme
        keycapDay.ui.accentColor = KeyTaoThemeColor(red: 194, green: 72, blue: 21, alpha: 255)
        keycapDay.mobile.keyboard.background = KeyTaoThemeColor(red: 200, green: 192, blue: 173, alpha: 255)
        keycapDay.mobile.keyboard.key.background = KeyTaoThemeColor(red: 244, green: 238, blue: 224, alpha: 255)
        keycapDay.mobile.keyboard.key.borderColor = KeyTaoThemeColor(red: 0, green: 0, blue: 0, alpha: 0)
        keycapDay.mobile.keyboard.key.borderWidth = 0
        keycapDay.mobile.keyboard.keyTypes["function"]?.background = KeyTaoThemeColor(red: 77, green: 106, blue: 109, alpha: 255)
        keycapDay.mobile.keyboard.keyTypes["function"]?.borderColor = KeyTaoThemeColor(red: 0, green: 0, blue: 0, alpha: 0)
        auditThemePalette(label: "synthetic-keycap-day", theme: keycapDay, isGlass: false)

        var glassNight = darkTheme
        glassNight.ui.accentColor = KeyTaoThemeColor(red: 169, green: 195, blue: 255, alpha: 255)
        glassNight.mobile.keyboard.background = KeyTaoThemeColor(red: 26, green: 35, blue: 56, alpha: 166)
        glassNight.mobile.keyboard.key.background = KeyTaoThemeColor(red: 61, green: 79, blue: 113, alpha: 133)
        glassNight.mobile.keyboard.key.borderColor = KeyTaoThemeColor(red: 189, green: 207, blue: 255, alpha: 107)
        glassNight.mobile.keyboard.key.borderWidth = 0.75
        glassNight.mobile.keyboard.keyTypes["function"]?.background = KeyTaoThemeColor(red: 74, green: 93, blue: 129, alpha: 135)
        glassNight.mobile.keyboard.keyTypes["function"]?.borderColor = KeyTaoThemeColor(red: 0, green: 0, blue: 0, alpha: 0)
        auditThemePalette(label: "synthetic-liquid-glass-night", theme: glassNight, isGlass: true)

        var flowDay = lightTheme
        flowDay.ui.accentColor = KeyTaoThemeColor(red: 75, green: 95, blue: 232, alpha: 255)
        flowDay.mobile.keyboard.background = KeyTaoThemeColor(red: 230, green: 225, blue: 250, alpha: 255)
        flowDay.mobile.keyboard.key.background = KeyTaoThemeColor(red: 255, green: 255, blue: 255, alpha: 166)
        flowDay.mobile.keyboard.key.borderColor = KeyTaoThemeColor(red: 255, green: 255, blue: 255, alpha: 204)
        flowDay.mobile.keyboard.keyTypes["function"]?.background = KeyTaoThemeColor(red: 255, green: 255, blue: 255, alpha: 89)
        flowDay.mobile.keyboard.keyTypes["function"]?.borderColor = KeyTaoThemeColor(red: 255, green: 255, blue: 255, alpha: 128)
        auditThemePalette(label: "synthetic-flow-day", theme: flowDay, isGlass: false)
    }

    // S1: Edge-touch deferral sets delaysTouchesBegan = false while pad is active and restores true on leave
    do {
        let vc = KeyTaoKeyboardViewController()
        let g1 = UIPanGestureRecognizer()
        g1.delaysTouchesBegan = true
        let g2 = UITapGestureRecognizer()
        g2.delaysTouchesBegan = false
        vc.applyHandwritingEdgeTouches(enabled: true, recognizers: [g1, g2])
        expect(g1.delaysTouchesBegan == false && g2.delaysTouchesBegan == false, "S1: edge-touch deferral disables delaysTouchesBegan on window recognizers")
        vc.applyHandwritingEdgeTouches(enabled: false, recognizers: [])
        expect(g1.delaysTouchesBegan == true && g2.delaysTouchesBegan == false, "S1: leaving handwriting restores delaysTouchesBegan only on modified recognizers")
    }

    // S2: Rotation while writing drops drawing and Rust session at the same moment
    do {
        // S2a: Pure model rotation between strokes drops portrait strokes before landscape stroke
        let core = ContractFakeSession()
        let m = KeyTaoIOSHandwritingModel<Int>(session: core)
        _ = m.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
        _ = m.onReadinessResult(ready: true, modelPath: "/tmp/m.kthw", hasFullAccess: true, hasAppGroup: true)
        let d1 = m.onStrokeDown(pointerID: 1, x: 100, y: 160, areaWidth: 316, areaHeight: 176)
        let lid: UInt64 = d1.compactMap { if case .requestModelLoad(_, let id) = $0 { return id }; return nil }.first ?? 0
        _ = m.onModelLoadResult(succeeded: true, path: "/tmp/m.kthw", loadID: lid)
        _ = m.onStrokeUp(pointerID: 1, x: 120, y: 170, areaWidth: 316, areaHeight: 176, nowMs: 100)
        // Rotate to landscape (500 x 110) and draw stroke 2
        let rotDown = m.onStrokeDown(pointerID: 2, x: 200, y: 50, areaWidth: 500, areaHeight: 110)
        expect(rotDown.contains(.clearPadStrokes), "S2: rotation on strokeDown clears old portrait strokes")
        let rotUp = m.onStrokeUp(pointerID: 2, x: 220, y: 60, areaWidth: 500, areaHeight: 110, nowMs: 200)
        let req = rotUp.compactMap { if case .requestRecognize(let r) = $0 { return r }; return nil }.first
        let maxY = req.flatMap { r in stride(from: 1, to: r.pointsXY.count, by: 2).map { r.pointsXY[$0] }.max() } ?? 999
        expect(req != nil && maxY <= req!.areaHeight && m.completedStrokeCount == 1 && core.strokeCount == 1,
               "S2: landscape recognition contains only landscape coordinates (maxY=\(maxY) <= \(req?.areaHeight ?? 0))")

        // S2b: UIKit view rotation drops pad strokes and emits handwritingPadSizeDidChange at the same moment
        final class ResizeSpy: BaseKeyboardDelegate {
            var resizedSizes: [CGSize] = []
            override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadSizeDidChange size: CGSize) {
                resizedSizes.append(size)
            }
        }
        let view = makeKeyboardView(config: hwConfig, width: 390, height: 270, showsGlobe: true)
        let rSpy = ResizeSpy()
        view.delegate = rSpy
        view.updateHandwritingUI(downloadState: .ready, modelInfo: .fallbackIPhone, animateReadyFade: false)
        view.handwritingPadViewForTesting?.setStrokesForRendering([[CGPoint(x: 20, y: 140), CGPoint(x: 60, y: 150)]])
        expect(view.handwritingPadViewForTesting?.committedStrokeCountForTesting == 1, "S2b: 1 stroke before rotation")
        view.frame = CGRect(x: 0, y: 0, width: 568, height: 190)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        expect(rSpy.resizedSizes.count == 1, "S2b: rotation notifies delegate handwritingPadSizeDidChange")
        expect(view.handwritingPadViewForTesting?.committedStrokeCountForTesting == 0, "S2b: rotation clears pad drawing immediately")
    }

    // S3: VoiceOver download button precedes enclosing padElement
    do {
        let view = makeKeyboardView(config: hwConfig, width: 390, showsGlobe: true)
        for st in [
            KeyTaoHandwritingDownloadState.missing(needsFullAccess: false),
            .missing(needsFullAccess: true),
            .downloading(done: 645_590, total: 1_241_519),
            .failed(message: "网断了，重试", lastProgress: 0.52, canRetryInKeyboard: true),
        ] {
            view.updateHandwritingUI(downloadState: st, modelInfo: .fallbackIPhone, animateReadyFade: false)
            view.layoutIfNeeded()
            let els = (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
            let btnIdx = els.firstIndex { $0.accessibilityIdentifier == "keytao-handwriting-download-button" }
            let padIdx = els.firstIndex { $0.accessibilityIdentifier == "keytao-handwriting-pad" }
            expect(btnIdx != nil && padIdx != nil && btnIdx! < padIdx!, "S3: download button precedes pad element in accessibilityElements")
        }
    }

    // S4: deleteCorruptFile runs asynchronously off main thread and deletes file
    do {
        let corruptPath = tmpRoot.appendingPathComponent("corrupt-s4.kthw").path
        try! Data("bad".utf8).write(to: URL(fileURLWithPath: corruptPath))
        let rt = KeyTaoIOSHandwritingRuntime()
        rt.deleteCorruptFile(atPath: corruptPath)
        let deadline = Date().addingTimeInterval(2.0)
        while fm.fileExists(atPath: corruptPath) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        expect(!fm.fileExists(atPath: corruptPath), "S4: deleteCorruptFile removes corrupt file off main thread")
    }

    // S5: Dynamic Type scales download button font (capped <= 19) & no double border when keyStyle.borderWidth > 0
    do {
        let view = makeKeyboardView(config: hwConfig, theme: lightTheme, width: 390, showsGlobe: true)
        let padView = view.handwritingPadViewForTesting!
        expect(lightTheme.mobile.keyboard.key.borderWidth > 0, "S5 setup: default-light keyStyle has borderWidth > 0")
        expect(padView.layer.borderWidth == 0, "S5: no double border on padView when keyStyle already draws border (got \(padView.layer.borderWidth))")
        expect(padView.buttonTitleFontPointSizeForTesting >= 16 && padView.buttonTitleFontPointSizeForTesting <= 19, "S5: Dynamic Type font within bounds")
    }

    // S6: Non-retryable failed state (无法访问共享容器) hides refresh icon; retryable shows it
    do {
        let view = makeKeyboardView(config: hwConfig, theme: lightTheme, width: 390, showsGlobe: true)
        let padView = view.handwritingPadViewForTesting!
        view.updateHandwritingUI(downloadState: .failed(message: "无法访问共享容器", lastProgress: 0, canRetryInKeyboard: false), modelInfo: .fallbackIPhone, animateReadyFade: false)
        view.layoutIfNeeded()
        expect(padView.isDownloadButtonIconHiddenForTesting, "S6: non-retryable App Group error hides refresh icon")
        view.updateHandwritingUI(downloadState: .failed(message: "网断了，重试", lastProgress: 0.52, canRetryInKeyboard: true), modelInfo: .fallbackIPhone, animateReadyFade: false)
        view.layoutIfNeeded()
        expect(!padView.isDownloadButtonIconHiddenForTesting, "S6: retryable network error displays refresh icon")
    }
}

struct RepairThemeManifestEntry: Codable {
    let id: String
    let name: String
    let scheme: String
    let file: String
    let hasBackgroundImage: Bool
    let backgroundImage: String?
}

func renderRepairThemeSheets(themesDir: String, backgroundsDir: String, outputDir: String) {
    let fm = FileManager.default
    try! fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
    let manifestData = try! Data(contentsOf: URL(fileURLWithPath: "\(themesDir)/manifest.json"))
    let manifest = try! JSONDecoder().decode([RepairThemeManifestEntry].self, from: manifestData)

    // Link built-in theme backgrounds into temp userRoot
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("hw-repair-bg-\(UUID().uuidString)", isDirectory: true)
    try! fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    try! fm.createSymbolicLink(at: tempRoot.appendingPathComponent("theme-backgrounds"), withDestinationURL: URL(fileURLWithPath: backgroundsDir))
    defer { try? fm.removeItem(at: tempRoot) }

    let bgEngine = KeyTaoIOSEngine()
    bgEngine.userRoot = tempRoot

    func renderOnTheme(_ th: KeyTaoImeTheme, state: KeyTaoHandwritingDownloadState, hasBG: Bool) -> UIImage {
        let view = KeyTaoIOSKeyboardView(engine: bgEngine, config: hwConfig, theme: th, state: .empty)
        view.updateInputModeSwitchKey(visible: true)
        view.updateHandwritingUI(downloadState: state, modelInfo: .fallbackIPhone, animateReadyFade: false)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 270)
        view.layoutIfNeeded()
        if hasBG {
            RunLoop.main.run(until: Date().addingTimeInterval(0.20))
            view.layoutIfNeeded()
        }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 2.0
        fmt.opaque = false
        return UIGraphicsImageRenderer(size: view.bounds.size, format: fmt).image { ctx in
            view.layer.render(in: ctx.cgContext)
        }
    }

    // Audit all 20 built-in theme variants (default light/dark + all 18 built-in themes day & night)
    auditThemePalette(label: "default-light", theme: lightTheme, isGlass: false)
    auditThemePalette(label: "default-dark", theme: darkTheme, isGlass: false)

    var dayPanels: [(String, UIImage)] = []
    var nightPanels: [(String, UIImage)] = []
    var dayExtraPanels: [(String, UIImage)] = []
    var nightExtraPanels: [(String, UIImage)] = []

    for entry in manifest {
        let data = try! Data(contentsOf: URL(fileURLWithPath: "\(themesDir)/\(entry.file)"))
        let th = try! JSONDecoder().decode(KeyTaoImeTheme.self, from: data)
        let isGlass = entry.id == "keytao.liquid-glass"
        auditThemePalette(label: "\(entry.id)-\(entry.scheme)", theme: th, isGlass: isGlass)

        let imgMissing = renderOnTheme(th, state: .missing(needsFullAccess: false), hasBG: entry.hasBackgroundImage)
        let img52 = renderOnTheme(th, state: .downloading(done: 645_590, total: 1_241_519), hasBG: entry.hasBackgroundImage)
        let imgFailed = renderOnTheme(th, state: .failed(message: "网断了，重试", lastProgress: 0.52, canRetryInKeyboard: true), hasBG: entry.hasBackgroundImage)
        let imgReady = renderOnTheme(th, state: .ready, hasBG: entry.hasBackgroundImage)

        let lbl = "\(entry.name) (\(entry.id))"
        if entry.scheme == "light" {
            dayPanels.append(("\(lbl) — missing", imgMissing))
            dayPanels.append(("\(lbl) — 52%", img52))
            dayExtraPanels.append(("\(lbl) — failed", imgFailed))
            dayExtraPanels.append(("\(lbl) — ready", imgReady))
        } else {
            nightPanels.append(("\(lbl) — missing", imgMissing))
            nightPanels.append(("\(lbl) — 52%", img52))
            nightExtraPanels.append(("\(lbl) — failed", imgFailed))
            nightExtraPanels.append(("\(lbl) — ready", imgReady))
        }
    }

    saveCompositeSheet(
        title: "Repair-1 Sheet 1: All 9 Built-in Themes — Day (missing & 52%)",
        panels: dayPanels,
        columns: 2,
        darkCanvas: false,
        to: "\(outputDir)/all-themes-day-missing-52.png"
    )
    saveCompositeSheet(
        title: "Repair-1 Sheet 2: All 9 Built-in Themes — Day (failed & ready)",
        panels: dayExtraPanels,
        columns: 2,
        darkCanvas: false,
        to: "\(outputDir)/all-themes-day-failed-ready.png"
    )
    saveCompositeSheet(
        title: "Repair-1 Sheet 3: All 9 Built-in Themes — Night (missing & 52%)",
        panels: nightPanels,
        columns: 2,
        darkCanvas: true,
        to: "\(outputDir)/all-themes-night-missing-52.png"
    )
    saveCompositeSheet(
        title: "Repair-1 Sheet 4: All 9 Built-in Themes — Night (failed & ready)",
        panels: nightExtraPanels,
        columns: 2,
        darkCanvas: true,
        to: "\(outputDir)/all-themes-night-failed-ready.png"
    )
    print("Rendered 4 repair-1 all-themes sheets to \(outputDir) (audited \(manifest.count + 2) theme variants, failures=\(failures.count))")
}

// MARK: - Screenshot Rendering Harness (--render-shots <dir>)

func makePhotoBackgroundTheme(base: KeyTaoImeTheme, backgroundID: String) -> KeyTaoImeTheme {
    var t = base
    t.mobile.keyboard.backgroundImage = backgroundID
    t.mobile.keyboard.background = KeyTaoThemeColor(red: 233, green: 240, blue: 252, alpha: 120)
    t.mobile.keyboard.key.background = KeyTaoThemeColor(red: 255, green: 255, blue: 255, alpha: 210)
    t.mobile.keyboard.key.borderColor = KeyTaoThemeColor(red: 180, green: 202, blue: 232, alpha: 160)
    t.mobile.keyboard.keyTypes["function"]?.background = KeyTaoThemeColor(red: 213, green: 228, blue: 251, alpha: 205)
    t.mobile.keyboard.keyTypes["function"]?.borderColor = KeyTaoThemeColor(red: 141, green: 183, blue: 248, alpha: 200)
    return t
}

func makeGlassStyleTheme(base: KeyTaoImeTheme) -> KeyTaoImeTheme {
    var t = base
    t.ui.accentColor = KeyTaoThemeColor(red: 47, green: 111, blue: 224, alpha: 255)
    t.mobile.keyboard.background = KeyTaoThemeColor(red: 232, green: 242, blue: 255, alpha: 220)
    t.mobile.keyboard.key.background = KeyTaoThemeColor(red: 255, green: 255, blue: 255, alpha: 190)
    t.mobile.keyboard.key.borderColor = KeyTaoThemeColor(red: 168, green: 200, blue: 236, alpha: 180)
    t.mobile.keyboard.key.borderWidth = 1.0
    t.mobile.keyboard.key.cornerRadius = 14.0
    t.mobile.keyboard.keyTypes["function"]?.background = KeyTaoThemeColor(red: 210, green: 228, blue: 252, alpha: 185)
    t.mobile.keyboard.keyTypes["function"]?.borderColor = KeyTaoThemeColor(red: 139, green: 184, blue: 240, alpha: 210)
    t.mobile.keyboard.keyTypes["function"]?.borderWidth = 1.0
    return t
}

func createScenicBackgroundImage(in userRoot: URL, id: String) {
    let dir = userRoot.appendingPathComponent("theme-backgrounds", isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent(id + ".jpg")
    let size = CGSize(width: 420, height: 300)
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 2.0
    let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
        let cg = ctx.cgContext
        let colors = [
            UIColor(red: 0.14, green: 0.34, blue: 0.62, alpha: 1).cgColor,
            UIColor(red: 0.28, green: 0.58, blue: 0.78, alpha: 1).cgColor,
            UIColor(red: 0.88, green: 0.68, blue: 0.52, alpha: 1).cgColor,
        ] as CFArray
        let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.55, 1.0])!
        cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
        UIColor(red: 0.10, green: 0.22, blue: 0.38, alpha: 0.45).setFill()
        let m1 = UIBezierPath()
        m1.move(to: CGPoint(x: 0, y: 240))
        m1.addLine(to: CGPoint(x: 110, y: 120))
        m1.addLine(to: CGPoint(x: 240, y: 210))
        m1.addLine(to: CGPoint(x: 340, y: 95))
        m1.addLine(to: CGPoint(x: 420, y: 190))
        m1.addLine(to: CGPoint(x: 420, y: 300))
        m1.addLine(to: CGPoint(x: 0, y: 300))
        m1.close()
        m1.fill()
    }
    try! img.jpegData(compressionQuality: 0.92)!.write(to: file)
}

func sampleCharStrokesNi(in size: CGSize) -> [[CGPoint]] {
    // Character "你" scaled cleanly to pad bounds (matches handwriting-download-2.html)
    let sx = size.width / 316.0
    let sy = size.height / 176.0
    func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * sx, y: y * sy) }
    return [
        [pt(96, 34), pt(88, 52), pt(77, 69), pt(64, 82)],
        [pt(81, 66), pt(82, 92), pt(81.5, 118), pt(80.5, 145)],
        [pt(128, 32), pt(121, 45), pt(113, 57), pt(104, 67)],
        [pt(121, 52), pt(142, 49.5), pt(168, 45.5), pt(173, 48), pt(164, 62)],
        [pt(137, 62), pt(140, 86), pt(140, 110), pt(137, 134), pt(131, 138), pt(121, 129)],
        [pt(118, 84), pt(113, 97), pt(107, 107), pt(100, 116)],
        [pt(156, 80), pt(164, 88), pt(171, 97), pt(177, 107)],
    ]
}

func renderSingleKeyboard(
    config: KeyTaoIOSImeConfig = hwConfig,
    theme: KeyTaoImeTheme,
    width: CGFloat,
    height: CGFloat? = nil,
    showsGlobe: Bool = true,
    downloadState: KeyTaoHandwritingDownloadState,
    withWrittenChar: Bool = false
) -> UIImage {
    let view = makeKeyboardView(config: config, theme: theme, width: width, height: height, showsGlobe: showsGlobe)
    view.updateHandwritingUI(downloadState: downloadState, modelInfo: .fallbackIPhone, animateReadyFade: false)
    if withWrittenChar {
        view.updateHandwritingHasCandidates(true)
        var st = KeyTaoImeState.empty
        let cands = ["你", "您", "妳", "称", "弥", "祢"]
        st.candidates = cands.enumerated().map { KeyTaoCandidate(text: $1, comment: nil, index: $0) }
        st.candidatePanel = KeyTaoPanelModel(
            preedit: nil,
            candidates: cands.enumerated().map {
                KeyTaoPanelCandidate(index: $0, label: "\($0 + 1)", text: $1, comment: nil, selected: $0 == 0)
            },
            navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
        )
        view.update(state: st)
        if let pad = view.handwritingPadViewForTesting {
            pad.layoutIfNeeded()
            pad.setStrokesForRendering(sampleCharStrokesNi(in: pad.bounds.size))
        }
    }
    if theme.mobile.keyboard.backgroundImage != nil {
        // Wait briefly for async backgroundImage decode on backgroundImageQueue
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    }
    view.layoutIfNeeded()
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 2.0
    fmt.opaque = false
    return UIGraphicsImageRenderer(size: view.bounds.size, format: fmt).image { ctx in
        view.layer.render(in: ctx.cgContext)
    }
}

func saveCompositeSheet(
    title: String,
    panels: [(caption: String, image: UIImage)],
    columns: Int,
    darkCanvas: Bool = false,
    to path: String
) {
    let pad: CGFloat = 20
    let gap: CGFloat = 20
    let titleH: CGFloat = 32
    let capH: CGFloat = 24
    let cols = max(1, min(columns, panels.count))
    let rows = (panels.count + cols - 1) / cols
    let colWidths: [CGFloat] = (0..<cols).map { c in
        (0..<rows).compactMap { r -> CGFloat? in
            let idx = r * cols + c
            return idx < panels.count ? panels[idx].image.size.width : nil
        }.max() ?? 390
    }
    let rowHeights: [CGFloat] = (0..<rows).map { r in
        (0..<cols).compactMap { c -> CGFloat? in
            let idx = r * cols + c
            return idx < panels.count ? (capH + panels[idx].image.size.height) : nil
        }.max() ?? 300
    }
    let totalW = pad * 2 + colWidths.reduce(0, +) + gap * CGFloat(max(0, cols - 1))
    let totalH = pad * 2 + titleH + rowHeights.reduce(0, +) + gap * CGFloat(max(0, rows - 1))

    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 2.0
    fmt.opaque = true
    let sheet = UIGraphicsImageRenderer(size: CGSize(width: totalW, height: totalH), format: fmt).image { ctx in
        (darkCanvas ? UIColor(white: 0.09, alpha: 1) : UIColor(white: 0.95, alpha: 1)).setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 16, weight: .bold),
            .foregroundColor: darkCanvas ? UIColor.white : UIColor(white: 0.12, alpha: 1),
        ]
        (title as NSString).draw(at: CGPoint(x: pad, y: pad), withAttributes: titleAttrs)

        let capAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: darkCanvas ? UIColor(white: 0.85, alpha: 1) : UIColor(white: 0.22, alpha: 1),
        ]

        var y = pad + titleH
        for r in 0..<rows {
            var x = pad
            for c in 0..<cols {
                let idx = r * cols + c
                if idx < panels.count {
                    let p = panels[idx]
                    (p.caption as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: capAttrs)
                    let imgRect = CGRect(x: x, y: y + capH, width: p.image.size.width, height: p.image.size.height)
                    let border = UIBezierPath(roundedRect: imgRect, cornerRadius: 12)
                    ctx.cgContext.saveGState()
                    border.addClip()
                    p.image.draw(in: imgRect)
                    ctx.cgContext.restoreGState()
                    (darkCanvas ? UIColor(white: 0.28, alpha: 1) : UIColor(white: 0.78, alpha: 1)).setStroke()
                    border.lineWidth = 1
                    border.stroke()
                }
                x += colWidths[c] + gap
            }
            y += rowHeights[r] + gap
        }
    }
    try! sheet.pngData()!.write(to: URL(fileURLWithPath: path))
}

func renderAllScreenshots(to outputDir: String) {
    let fm = FileManager.default
    try! fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

    // Sheet 1: All 6 states on Day (390 pt, with globe key)
    let dayPanels: [(String, UIImage)] = [
        ("1. missing (Full Access ON)", renderSingleKeyboard(theme: lightTheme, width: 390, showsGlobe: true, downloadState: .missing(needsFullAccess: false))),
        ("2. missing (Full Access OFF)", renderSingleKeyboard(theme: lightTheme, width: 390, showsGlobe: true, downloadState: .missing(needsFullAccess: true))),
        ("3. downloading 52%", renderSingleKeyboard(theme: lightTheme, width: 390, showsGlobe: true, downloadState: .downloading(done: 645_590, total: 1_241_519))),
        ("4. failed (网断了，重试 @ 52%)", renderSingleKeyboard(theme: lightTheme, width: 390, showsGlobe: true, downloadState: .failed(message: "网断了，重试", lastProgress: 0.52, canRetryInKeyboard: true))),
        ("5. ready / empty", renderSingleKeyboard(theme: lightTheme, width: 390, showsGlobe: true, downloadState: .ready)),
        ("6. written character + candidates", renderSingleKeyboard(theme: lightTheme, width: 390, showsGlobe: true, downloadState: .ready, withWrittenChar: true)),
    ]
    saveCompositeSheet(
        title: "iPhone Handwriting Keyboard — All States (Day, 390 pt, Globe ON)",
        panels: dayPanels,
        columns: 2,
        darkCanvas: false,
        to: "\(outputDir)/hw-states-light-390.png"
    )

    // Sheet 2: Night theme (390 pt, with globe key)
    let nightPanels: [(String, UIImage)] = [
        ("Night — missing (Full Access ON)", renderSingleKeyboard(theme: darkTheme, width: 390, showsGlobe: true, downloadState: .missing(needsFullAccess: false))),
        ("Night — missing (Full Access OFF)", renderSingleKeyboard(theme: darkTheme, width: 390, showsGlobe: true, downloadState: .missing(needsFullAccess: true))),
        ("Night — downloading 52%", renderSingleKeyboard(theme: darkTheme, width: 390, showsGlobe: true, downloadState: .downloading(done: 645_590, total: 1_241_519))),
        ("Night — failed (网断了，重试)", renderSingleKeyboard(theme: darkTheme, width: 390, showsGlobe: true, downloadState: .failed(message: "网断了，重试", lastProgress: 0.52, canRetryInKeyboard: true))),
        ("Night — ready / empty", renderSingleKeyboard(theme: darkTheme, width: 390, showsGlobe: true, downloadState: .ready)),
        ("Night — written character + candidates", renderSingleKeyboard(theme: darkTheme, width: 390, showsGlobe: true, downloadState: .ready, withWrittenChar: true)),
    ]
    saveCompositeSheet(
        title: "iPhone Handwriting Keyboard — All States (Night, 390 pt, Globe ON)",
        panels: nightPanels,
        columns: 2,
        darkCanvas: true,
        to: "\(outputDir)/hw-states-dark-390.png"
    )

    // Sheet 3: Picture background & Liquid Glass style
    let engineForRoot = KeyTaoIOSEngine()
    createScenicBackgroundImage(in: engineForRoot.userRoot, id: "ridge-day")
    let photoTheme = makePhotoBackgroundTheme(base: lightTheme, backgroundID: "ridge-day")
    let glassTheme = makeGlassStyleTheme(base: lightTheme)
    let themePanels: [(String, UIImage)] = [
        ("Photo BG — missing", renderSingleKeyboard(theme: photoTheme, width: 390, showsGlobe: true, downloadState: .missing(needsFullAccess: false))),
        ("Photo BG — downloading 52%", renderSingleKeyboard(theme: photoTheme, width: 390, showsGlobe: true, downloadState: .downloading(done: 645_590, total: 1_241_519))),
        ("Photo BG — written + candidates", renderSingleKeyboard(theme: photoTheme, width: 390, showsGlobe: true, downloadState: .ready, withWrittenChar: true)),
        ("Liquid Glass — missing", renderSingleKeyboard(theme: glassTheme, width: 390, showsGlobe: true, downloadState: .missing(needsFullAccess: false))),
        ("Liquid Glass — downloading 52%", renderSingleKeyboard(theme: glassTheme, width: 390, showsGlobe: true, downloadState: .downloading(done: 645_590, total: 1_241_519))),
        ("Liquid Glass — written + candidates", renderSingleKeyboard(theme: glassTheme, width: 390, showsGlobe: true, downloadState: .ready, withWrittenChar: true)),
    ]
    saveCompositeSheet(
        title: "iPhone Handwriting Keyboard — Picture Background & Liquid Glass Themes",
        panels: themePanels,
        columns: 2,
        darkCanvas: false,
        to: "\(outputDir)/hw-themes-photo-and-glass.png"
    )

    // Sheet 4: Small phone (320 pt portrait & compact landscape) + Big phone (430 pt, with & without globe)
    var landscapeConfig = hwConfig
    landscapeConfig.keyboardHeightDp = 152
    landscapeConfig.candidateBarHeightDp = 38
    let sizePanels: [(String, UIImage)] = [
        ("Small iPhone 320 pt — missing", renderSingleKeyboard(theme: lightTheme, width: 320, showsGlobe: true, downloadState: .missing(needsFullAccess: false))),
        ("Small iPhone 320 pt — written + candidates", renderSingleKeyboard(theme: lightTheme, width: 320, showsGlobe: true, downloadState: .ready, withWrittenChar: true)),
        ("Big iPhone 430 pt — Globe OFF (5-key bottom)", renderSingleKeyboard(theme: lightTheme, width: 430, showsGlobe: false, downloadState: .downloading(done: 645_590, total: 1_241_519))),
        ("Big iPhone 430 pt — Globe ON (6-key bottom)", renderSingleKeyboard(theme: lightTheme, width: 430, showsGlobe: true, downloadState: .ready, withWrittenChar: true)),
        ("Small Landscape 568×190 — downloading 52% (pad < 176)", renderSingleKeyboard(config: landscapeConfig, theme: lightTheme, width: 568, height: 190, showsGlobe: true, downloadState: .downloading(done: 645_590, total: 1_241_519))),
        ("Small Landscape 568×190 — written + candidates", renderSingleKeyboard(config: landscapeConfig, theme: darkTheme, width: 568, height: 190, showsGlobe: true, downloadState: .ready, withWrittenChar: true)),
    ]
    saveCompositeSheet(
        title: "iPhone Handwriting Keyboard — Small (320 pt), Big (430 pt), Landscape & Globe ON/OFF",
        panels: sizePanels,
        columns: 2,
        darkCanvas: false,
        to: "\(outputDir)/hw-sizes-small-big-landscape.png"
    )
    print("Rendered 4 screenshot sheets to \(outputDir)")
}

func findPadActionButton(in view: UIView) -> UIControl? {
    for sub in view.subviews {
        if let ctrl = sub as? UIControl { return ctrl }
        if let found = findPadActionButton(in: sub) { return found }
    }
    return nil
}

func applyIOSXXXLButtonFonts(to padView: KeyTaoIOSHandwritingPadView) {
    guard let btn = findPadActionButton(in: padView) else { return }
    for sub in btn.subviews {
        guard let lbl = sub as? UILabel else { continue }
        let pt = lbl.font.pointSize
        if abs(pt - 16.0) < 0.2 && lbl.textAlignment == .center && lbl.adjustsFontSizeToFitWidth {
            lbl.font = .systemFont(ofSize: 19, weight: .semibold)
        } else if abs(pt - 13.0) < 0.2 {
            lbl.font = .systemFont(ofSize: 15, weight: .medium)
        } else if abs(pt - 14.0) < 0.2 && lbl.textAlignment == .left {
            lbl.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        }
    }
    padView.setNeedsLayout()
    padView.layoutIfNeeded()
}

func testRepair2Regressions() {
    let fm = FileManager.default
    let tmpRoot = fm.temporaryDirectory.appendingPathComponent("hw-repair2-tests-\(UUID().uuidString)", isDirectory: true)
    try! fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpRoot) }

    final class LiveTouchDelegate: BaseKeyboardDelegate {
        let model: KeyTaoIOSHandwritingModel<Int>
        weak var view: KeyTaoIOSKeyboardView?
        init(model: KeyTaoIOSHandwritingModel<Int>) { self.model = model }
        func apply(_ outputs: [KeyTaoHandwritingModelOutput<Int>]) {
            for out in outputs {
                switch out {
                case .clearPadStrokes: view?.clearHandwritingStrokes()
                case .popLastPadStroke: view?.popLastHandwritingStroke()
                case .finishActivePadStroke: view?.finishActiveHandwritingStroke()
                case .discardActivePadStroke: view?.discardActiveHandwritingStroke()
                default: break
                }
            }
        }
        override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadVisibilityChanged visible: Bool) {
            apply(model.onPadVisibilityChanged(visible: visible, hasFullAccess: true, hasAppGroup: true))
        }
        override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadSizeDidChange size: CGSize) {
            apply(model.onPadSizeChanged(areaWidth: Float(size.width), areaHeight: Float(size.height)))
        }
        override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeDown pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float) -> Bool {
            apply(model.onStrokeDown(pointerID: pointerID, x: x, y: y, areaWidth: areaWidth, areaHeight: areaHeight))
            return model.isTrackingPointer(pointerID)
        }
        override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeMove pointerID: Int, points: [(Float, Float)], areaWidth: Float, areaHeight: Float) {
            _ = model.onStrokeMove(pointerID: pointerID, points: points, areaWidth: areaWidth, areaHeight: areaHeight)
        }
        override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeUp pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float) {
            apply(model.onStrokeUp(pointerID: pointerID, x: x, y: y, areaWidth: areaWidth, areaHeight: areaHeight, nowMs: 200))
        }
        override func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeCancel pointerID: Int) {
            apply(model.onStrokeCancel(pointerID: pointerID))
        }
    }

    // R2-1a: clearPadStrokes while finger down keeps touch ignored (blocks 2nd finger until 1st lifts; then accepts new stroke)
    do {
        let sess = ContractFakeSession()
        let model = KeyTaoIOSHandwritingModel<Int>(session: sess)
        _ = model.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
        _ = model.onReadinessResult(ready: true, modelPath: "/tmp/m.kthw", hasFullAccess: true, hasAppGroup: true)
        let view = makeKeyboardView(config: hwConfig, width: 390, showsGlobe: true)
        let del = LiveTouchDelegate(model: model)
        del.view = view
        view.delegate = del
        view.updateHandwritingUI(downloadState: .ready, modelInfo: .fallbackIPhone, animateReadyFade: false)
        view.layoutIfNeeded()
        let p = CGPoint(x: view.handwritingPadFrameForTesting.midX, y: view.handwritingPadFrameForTesting.midY)

        // Stroke 1 + recognition -> candidates ready
        let t1 = NSObject()
        _ = view.handwritingTouchDownForTesting(id: ObjectIdentifier(t1), at: p)
        view.handwritingTouchUpForTesting(id: ObjectIdentifier(t1), at: CGPoint(x: p.x + 20, y: p.y))
        del.apply(model.onModelLoadResult(succeeded: true, path: "/tmp/m.kthw", loadID: model.activeLoadID ?? 1))
        del.apply(model.onRecognitionResult(.init(ok: true, generation: model.sessionState.generation, candidates: [.init(text: "一", score: 0.95)]), rawJson: nil, nowMs: 120))

        // Finger 2 down -> candidate tap clears strokes while finger 2 stays down
        let t2 = NSObject()
        _ = view.handwritingTouchDownForTesting(id: ObjectIdentifier(t2), at: p)
        del.apply(model.onSelectCandidate(index: 0))

        // Moving ignored finger 2 draws nothing; finger 3 while finger 2 is down is still blocked
        view.handwritingTouchMoveForTesting(id: ObjectIdentifier(t2), points: [CGPoint(x: p.x + 15, y: p.y)])
        let tBlocked = NSObject()
        _ = view.handwritingTouchDownForTesting(id: ObjectIdentifier(tBlocked), at: p)
        expect(view.handwritingPadViewForTesting?.hasActiveStrokeForTesting == false, "R2-1a: ignored finger draws nothing and blocks 2nd finger")

        // Lifting ignored finger 2 notifies model to clear activePointerID, without drawing ghost stroke
        view.handwritingTouchUpForTesting(id: ObjectIdentifier(t2), at: CGPoint(x: p.x + 25, y: p.y))
        expect(!model.isTrackingPointer && view.handwritingPadViewForTesting?.committedStrokeCountForTesting == 0, "R2-1a: lifting ignored finger clears model pointer cleanly")

        // Finger 4 starts and finishes a new stroke cleanly
        let t4 = NSObject()
        _ = view.handwritingTouchDownForTesting(id: ObjectIdentifier(t4), at: p)
        view.handwritingTouchUpForTesting(id: ObjectIdentifier(t4), at: CGPoint(x: p.x + 30, y: p.y))
        expect(view.handwritingPadViewForTesting?.committedStrokeCountForTesting == 1 && model.completedStrokeCount == 1, "R2-1a: pad accepts new stroke after clearPadStrokes with finger down")
    }

    // R2-1b/c/d/e: Memory warning, finishActivePadStroke, rotation, and keyboard switch with a finger down
    do {
        let sess = ContractFakeSession()
        let model = KeyTaoIOSHandwritingModel<Int>(session: sess)
        _ = model.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
        _ = model.onReadinessResult(ready: true, modelPath: "/tmp/m.kthw", hasFullAccess: true, hasAppGroup: true)
        let view = makeKeyboardView(config: hwConfig, width: 390, height: 240, showsGlobe: true)
        let del = LiveTouchDelegate(model: model)
        del.view = view
        view.delegate = del
        view.updateHandwritingUI(downloadState: .ready, modelInfo: .fallbackIPhone, animateReadyFade: false)
        view.layoutIfNeeded()
        let p = CGPoint(x: view.handwritingPadFrameForTesting.midX, y: view.handwritingPadFrameForTesting.midY)

        // Memory warning while finger down
        let tm = NSObject()
        _ = view.handwritingTouchDownForTesting(id: ObjectIdentifier(tm), at: p)
        del.apply(model.onMemoryWarning())
        view.handwritingTouchUpForTesting(id: ObjectIdentifier(tm), at: CGPoint(x: p.x + 10, y: p.y))
        expect(!model.isTrackingPointer, "R2-1b: memory warning with finger down clears pointer on lift")

        // finishActivePadStroke (beforeKeyCommit while writing) + subsequent move/up -> zero ghost stroke
        let tk = NSObject()
        _ = view.handwritingTouchDownForTesting(id: ObjectIdentifier(tk), at: p)
        view.handwritingTouchMoveForTesting(id: ObjectIdentifier(tk), points: [CGPoint(x: p.x + 10, y: p.y)])
        del.apply(model.onBeforeKeyCommit(key: 1, nowMs: 150))
        view.handwritingTouchMoveForTesting(id: ObjectIdentifier(tk), points: [CGPoint(x: p.x + 25, y: p.y)])
        view.handwritingTouchUpForTesting(id: ObjectIdentifier(tk), at: CGPoint(x: p.x + 30, y: p.y))
        expect(view.handwritingPadViewForTesting?.committedStrokeCountForTesting == model.completedStrokeCount && !model.isTrackingPointer, "R2-1c: finishActivePadStroke ignores later moves and clears pointer on lift")

        // Rotation while finger is down
        let tr = NSObject()
        _ = view.handwritingTouchDownForTesting(id: ObjectIdentifier(tr), at: p)
        view.frame = CGRect(x: 0, y: 0, width: 568, height: 190)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        expect(!model.isTrackingPointer && model.completedStrokeCount == 0, "R2-1d: rotation with finger down cancels pointer and resets strokes")
        let pr = CGPoint(x: view.handwritingPadFrameForTesting.midX, y: view.handwritingPadFrameForTesting.midY)
        let tr2 = NSObject()
        _ = view.handwritingTouchDownForTesting(id: ObjectIdentifier(tr2), at: pr)
        view.handwritingTouchUpForTesting(id: ObjectIdentifier(tr2), at: CGPoint(x: pr.x + 20, y: pr.y))
        expect(view.handwritingPadViewForTesting?.committedStrokeCountForTesting == 1 && model.completedStrokeCount == 1, "R2-1d: pad accepts new stroke after rotation with finger down")

        // Keyboard switch away & back with finger down
        let ts = NSObject()
        _ = view.handwritingTouchDownForTesting(id: ObjectIdentifier(ts), at: pr)
        view.update(config: .fallback)
        view.layoutIfNeeded()
        expect(!model.isTrackingPointer, "R2-1e: keyboard switch with finger down cancels pointer")
        view.update(config: hwConfig)
        view.updateHandwritingUI(downloadState: .ready, modelInfo: .fallbackIPhone, animateReadyFade: false)
        view.layoutIfNeeded()
        let ps = CGPoint(x: view.handwritingPadFrameForTesting.midX, y: view.handwritingPadFrameForTesting.midY)
        let ts2 = NSObject()
        _ = view.handwritingTouchDownForTesting(id: ObjectIdentifier(ts2), at: ps)
        view.handwritingTouchUpForTesting(id: ObjectIdentifier(ts2), at: CGPoint(x: ps.x + 20, y: ps.y))
        expect(view.handwritingPadViewForTesting?.committedStrokeCountForTesting == 1 && model.completedStrokeCount == 1, "R2-1e: pad accepts new stroke after switching back")
    }

    // R2-1f & R2-4 (controller): view recreation with finger down & openWordCard/selectWordCardSuggestedCode end replace state
    do {
        let vc = KeyTaoKeyboardViewController()
        let view1 = makeKeyboardView(config: hwConfig, width: 390, height: 240, showsGlobe: true)
        vc.installKeyboardViewForTesting(view1)
        view1.updateHandwritingUI(downloadState: .ready, modelInfo: .fallbackIPhone, animateReadyFade: false)
        view1.layoutIfNeeded()
        let p = CGPoint(x: view1.handwritingPadFrameForTesting.midX, y: view1.handwritingPadFrameForTesting.midY)
        let t1 = NSObject()
        _ = view1.handwritingTouchDownForTesting(id: ObjectIdentifier(t1), at: p)
        // Recreate view while finger is down
        let view2 = makeKeyboardView(config: hwConfig, width: 390, height: 240, showsGlobe: true)
        vc.installKeyboardViewForTesting(view2)
        view2.updateHandwritingUI(downloadState: .ready, modelInfo: .fallbackIPhone, animateReadyFade: false)
        view2.layoutIfNeeded()
        let t2 = NSObject()
        let accepted = view2.handwritingTouchDownForTesting(id: ObjectIdentifier(t2), at: p)
        view2.handwritingTouchUpForTesting(id: ObjectIdentifier(t2), at: CGPoint(x: p.x + 20, y: p.y))
        expect(accepted, "R2-1f: recreated keyboard view accepts stroke after previous view had finger down")

        // Word card open & suggested code selection end handwriting replace state
        vc.handwritingReplaceableTextForTesting = "好"
        vc.openWordCardForTesting(word: "词", code: "")
        expect(vc.handwritingReplaceableTextForTesting == nil, "R2-4: openWordCard ends handwriting replace state")
        vc.handwritingReplaceableTextForTesting = "好"
        vc.selectWordCardSuggestedCodeForTesting("ci")
        expect(vc.handwritingReplaceableTextForTesting == nil, "R2-4: selectWordCardSuggestedCode ends handwriting replace state")
    }

    // R2-3a: Failed loadFile releases lease so later controller teardown unloads handle
    do {
        stubResetHandleStats()
        let rtA = KeyTaoIOSHandwritingRuntime()
        stubSetFailNextLoad(true)
        var outA: KeyTaoIOSHandwritingRuntime.LoadOutcome?
        rtA.loadFile(path: "/tmp/corrupt.kthw") { outA = $0 }
        let d1 = Date().addingTimeInterval(2.0)
        while outA == nil && Date() < d1 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        expect(outA == .failed && KeyTaoIOSHandwritingRuntime.activeLeaseCountForTesting == 0, "R2-3a: failed loadFile gives its lease back")

        var rtB: KeyTaoIOSHandwritingRuntime? = KeyTaoIOSHandwritingRuntime()
        var outB: KeyTaoIOSHandwritingRuntime.LoadOutcome?
        rtB?.loadFile(path: "/tmp/good.kthw") { outB = $0 }
        let d2 = Date().addingTimeInterval(2.0)
        while outB == nil && Date() < d2 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        expect(outB == .loaded && stubHandleStats().active == 1, "R2-3a: peer loads cleanly")
        rtB = nil
        expect(stubHandleStats().active == 0 && KeyTaoIOSHandwritingRuntime.activeLeaseCountForTesting == 0, "R2-3a: handle unloads when last valid controller leaves")
        _ = rtA
    }

    // R2-3b: unloadedDuringLoad retries once while pad visible, then resets & replays kept keys on second failure
    do {
        let sess = ContractFakeSession()
        let m = KeyTaoIOSHandwritingModel<Int>(session: sess)
        _ = m.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
        _ = m.onReadinessResult(ready: true, modelPath: "/tmp/m.kthw", hasFullAccess: true, hasAppGroup: true)
        let down = m.onStrokeDown(pointerID: 1, x: 10, y: 10, areaWidth: 300, areaHeight: 176)
        let lid1: UInt64 = down.compactMap { if case .requestModelLoad(_, let id) = $0 { return id }; return nil }.first ?? 0
        _ = m.onStrokeUp(pointerID: 1, x: 60, y: 60, areaWidth: 300, areaHeight: 176, nowMs: 100)
        _ = m.onBeforeKeyCommit(key: 99, nowMs: 110)

        // First unloadedDuringLoad while pad is visible -> reloads once, keeps stroke & waiting key!
        let retryOut = m.onModelLoadResult(succeeded: false, path: "/tmp/m.kthw", unloadedDuringLoad: true, loadID: lid1)
        let lid2 = retryOut.compactMap { if case .requestModelLoad(_, let id) = $0 { return id }; return nil }.first
        expect(lid2 != nil && m.completedStrokeCount == 1 && m.pendingKeyCount == 1, "R2-3b: first unloadedDuringLoad reloads once preserving strokes and waiting keys")

        // Second unloadedDuringLoad -> resets pad and replays waiting key in FIFO order!
        let fail2Out = m.onModelLoadResult(succeeded: false, path: "/tmp/m.kthw", unloadedDuringLoad: true, loadID: lid2!)
        expect(fail2Out.contains(.clearPadStrokes) && fail2Out.contains(.replayPendingKeys([99])) && m.completedStrokeCount == 0 && !sess.recognitionPending,
               "R2-3b: second unloadedDuringLoad resets and replays kept keys")

        // Separate check: retry succeeds -> deferredRecognize runs so nothing written is lost!
        let sess2 = ContractFakeSession()
        let m2 = KeyTaoIOSHandwritingModel<Int>(session: sess2)
        _ = m2.onKeyboardAppear(hasFullAccess: true, hasAppGroup: true, padVisible: true)
        _ = m2.onReadinessResult(ready: true, modelPath: "/tmp/m.kthw", hasFullAccess: true, hasAppGroup: true)
        let d2 = m2.onStrokeDown(pointerID: 1, x: 10, y: 10, areaWidth: 300, areaHeight: 176)
        let idA: UInt64 = d2.compactMap { if case .requestModelLoad(_, let id) = $0 { return id }; return nil }.first ?? 0
        _ = m2.onStrokeUp(pointerID: 1, x: 60, y: 60, areaWidth: 300, areaHeight: 176, nowMs: 100)
        let retry2 = m2.onModelLoadResult(succeeded: false, path: "/tmp/m.kthw", unloadedDuringLoad: true, loadID: idA)
        let idB = retry2.compactMap { if case .requestModelLoad(_, let id) = $0 { return id }; return nil }.first!
        let ok2 = m2.onModelLoadResult(succeeded: true, path: "/tmp/m.kthw", unloadedDuringLoad: false, loadID: idB)
        expect(ok2.contains(where: { if case .requestRecognize = $0 { return true }; return false }), "R2-3b: successful reload dispatches deferred recognition")
    }

    // R2-5: 320 pt portrait with iOS XXXL fonts keeps button width 176, centered, zero overlap/truncation across all 7 states
    do {
        let states: [(String, KeyTaoHandwritingDownloadState)] = [
            ("missing-full", .missing(needsFullAccess: false)),
            ("missing-no-fa", .missing(needsFullAccess: true)),
            ("dl-52", .downloading(done: 645_590, total: 1_241_519)),
            ("dl-100", .downloading(done: 1_241_519, total: 1_241_519)),
            ("fail-net", .failed(message: "网断了，重试", lastProgress: 0.52, canRetryInKeyboard: true)),
            ("fail-other", .failed(message: "下载失败，重试", lastProgress: 0.30, canRetryInKeyboard: true)),
            ("fail-group", .failed(message: "无法访问共享容器", lastProgress: 0.0, canRetryInKeyboard: false)),
        ]
        for (sizeLabel, frame) in [("320x228", CGRect(x: 0, y: 0, width: 320, height: 228)), ("312x228", CGRect(x: 0, y: 0, width: 312, height: 228))] {
            let kb = makeKeyboardView(config: hwConfig, theme: lightTheme, width: frame.width, height: frame.height, showsGlobe: true)
            for (label, st) in states {
                kb.updateHandwritingUI(downloadState: st, modelInfo: .fallbackIPhone, animateReadyFade: false)
                kb.layoutIfNeeded()
                guard let pad = kb.handwritingPadViewForTesting, let btn = findPadActionButton(in: pad) else {
                    expect(false, "R2-5 [\(sizeLabel)-\(label)]: missing button")
                    continue
                }
                applyIOSXXXLButtonFonts(to: pad)
                expectClose(btn.bounds.width, 176, tol: 0.5, "R2-5 [\(sizeLabel)-\(label)]: button width stays 176")
                let visibleLabels = btn.subviews.compactMap { $0 as? UILabel }.filter { !$0.isHidden && !($0.text ?? "").isEmpty }
                let sorted = visibleLabels.sorted { $0.frame.minX < $1.frame.minX }
                var ok = true
                for (idx, lbl) in sorted.enumerated() {
                    let f = lbl.frame
                    if f.minX < -0.5 || f.maxX > btn.bounds.width + 0.5 { ok = false }
                    let nat = lbl.sizeThatFits(CGSize(width: 1000, height: 1000))
                    let minW = nat.width * (lbl.adjustsFontSizeToFitWidth ? lbl.minimumScaleFactor : 1.0)
                    if minW > f.width + 1.0 { ok = false }
                    if idx > 0 && sorted[idx - 1].frame.maxX > f.minX + 0.5 { ok = false }
                }
                expect(ok, "R2-5 [\(sizeLabel)-\(label)]: zero overlap/truncation at XXXL")
            }
        }
    }

    // R2-S2: HTTPS redirect with explicit :443 succeeds; non-default :8443 still refused
    do {
        let payload = Data((0..<4096).map { UInt8(($0 * 13) & 0xFF) })
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let info = KeyTaoHandwritingModelInfo(id: "handwriting-tiny", fileName: "ppocrv6-tiny.kthw", size: Int64(payload.count), sha256: digest, url: "https://fake.local/ppocrv6-tiny.kthw")

        for (label, target, shouldSucceed) in [
            ("https-443", "https://fake.local:443/cdn/ppocrv6-tiny.kthw", true),
            ("https-8443", "https://fake.local:8443/cdn/ppocrv6-tiny.kthw", false),
        ] {
            FakeHandwritingURLProtocol.mode = .redirect(to: target, data: payload)
            let dl = KeyTaoIOSHandwritingDownloader(sessionConfigurationFactory: {
                let c = KeyTaoIOSHandwritingDownloader.defaultConfiguration()
                c.protocolClasses = [FakeHandwritingURLProtocol.self]
                return c
            })
            let sub = tmpRoot.appendingPathComponent("r2s2-\(label)", isDirectory: true)
            var succeeded: String?
            var failed: KeyTaoHandwritingDownloadErrorKind?
            var done = false
            dl.start(info: info, appGroupContainer: sub, modelsDir: sub.appendingPathComponent("handwriting-models"), callbacks: .init(
                onProgress: { _, _ in },
                onSuccess: { p in succeeded = p; done = true },
                onFailure: { k in failed = k; done = true }
            ))
            let deadline = Date().addingTimeInterval(4.0)
            while !done && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            dl.invalidateAndCancel()
            if shouldSucceed {
                expect(succeeded != nil && failed == nil, "R2-S2 [\(label)]: :443 redirect succeeds")
            } else {
                expect(succeeded == nil && failed == .other, "R2-S2 [\(label)]: :8443 redirect refused")
            }
        }
    }
}

func renderRepair2ButtonShots(to outputDir: String) {
    let fm = FileManager.default
    try! fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

    let states: [(String, KeyTaoHandwritingDownloadState)] = [
        ("missing (Full Access ON)", .missing(needsFullAccess: false)),
        ("missing (Full Access OFF)", .missing(needsFullAccess: true)),
        ("downloading 52%", .downloading(done: 645_590, total: 1_241_519)),
        ("downloading 100%", .downloading(done: 1_241_519, total: 1_241_519)),
        ("failed (network)", .failed(message: "网断了，重试", lastProgress: 0.52, canRetryInKeyboard: true)),
        ("failed (other)", .failed(message: "下载失败，重试", lastProgress: 0.30, canRetryInKeyboard: true)),
        ("failed (no App Group)", .failed(message: "无法访问共享容器", lastProgress: 0.0, canRetryInKeyboard: false)),
    ]

    func renderBoard(width: CGFloat, height: CGFloat, xxxl: Bool, state: KeyTaoHandwritingDownloadState) -> UIImage {
        let kb = makeKeyboardView(config: hwConfig, theme: lightTheme, width: width, height: height, showsGlobe: true)
        kb.updateHandwritingUI(downloadState: state, modelInfo: .fallbackIPhone, animateReadyFade: false)
        kb.layoutIfNeeded()
        if xxxl, let pad = kb.handwritingPadViewForTesting {
            applyIOSXXXLButtonFonts(to: pad)
        }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 2.0
        fmt.opaque = false
        return UIGraphicsImageRenderer(size: kb.bounds.size, format: fmt).image { ctx in
            kb.layer.render(in: ctx.cgContext)
        }
    }

    let xxxl320Panels = states.map { (label, st) in
        ("320×228 XXXL — \(label)", renderBoard(width: 320, height: 228, xxxl: true, state: st))
    }
    saveCompositeSheet(
        title: "Repair-2: Handwriting Button at 320 pt — Largest Text Size (iOS XXXL 19/15/17 pt)",
        panels: xxxl320Panels,
        columns: 2,
        darkCanvas: false,
        to: "\(outputDir)/button-320pt-xxxl.png"
    )

    let normal320Panels = states.map { (label, st) in
        ("320×228 Normal — \(label)", renderBoard(width: 320, height: 228, xxxl: false, state: st))
    }
    saveCompositeSheet(
        title: "Repair-2: Handwriting Button at 320 pt — Normal Text Size (16/13/14 pt)",
        panels: normal320Panels,
        columns: 2,
        darkCanvas: false,
        to: "\(outputDir)/button-320pt-normal.png"
    )

    let normal390Panels = states.prefix(6).map { (label, st) in
        ("390×270 Normal — \(label)", renderBoard(width: 390, height: 270, xxxl: false, state: st))
    }
    saveCompositeSheet(
        title: "Repair-2: Handwriting Button at 390 pt — Normal Text Size (Approved Look)",
        panels: normal390Panels,
        columns: 2,
        darkCanvas: false,
        to: "\(outputDir)/button-390pt-normal.png"
    )
    print("Rendered repair-2 button shots to \(outputDir)")
}

// MARK: - Main

if let r2Idx = args.firstIndex(of: "--render-repair-2-shots"), r2Idx + 1 < args.count {
    renderRepair2ButtonShots(to: args[r2Idx + 1])
    exit(0)
}

if let repairIdx = args.firstIndex(of: "--render-repair-sheets"), repairIdx + 3 < args.count {
    renderRepairThemeSheets(
        themesDir: args[repairIdx + 1],
        backgroundsDir: args[repairIdx + 2],
        outputDir: args[repairIdx + 3]
    )
    if failures.isEmpty {
        exit(0)
    } else {
        for f in failures { fputs("\(f)\n", stderr) }
        exit(1)
    }
}

if let shotIdx = args.firstIndex(of: "--render-shots"), shotIdx + 1 < args.count {
    renderAllScreenshots(to: args[shotIdx + 1])
    exit(0)
}

testRule1LayoutAndRowSpan()
testRule2And3InkAndTouchesAndPerf()
testRules4To8ModelContract()
testRule4CandidateRowPriority()
testRule9And10DownloaderAndAccessibility()
testRepairRegressions()
testRepair2Regressions()
testRandomizedFuzz25000Sequences()

if failures.isEmpty {
    print("HandwritingTests passed (\(checks) checks)")
} else {
    for f in failures {
        fputs("\(f)\n", stderr)
    }
    fputs("HandwritingTests FAILED (\(failures.count) failures / \(checks) checks)\n", stderr)
    exit(1)
}
