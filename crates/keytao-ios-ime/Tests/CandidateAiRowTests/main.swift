import CoreGraphics
import Foundation

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        failures += 1
        fputs("FAIL \(file):\(line): \(message)\n", stderr)
    }
}

private func expectClose(_ actual: CGFloat, _ expected: CGFloat, tolerance: CGFloat = 0.01, _ message: String, file: StaticString = #file, line: UInt = #line) {
    expect(abs(actual - expected) <= tolerance, "\(message) (actual=\(actual), expected=\(expected))", file: file, line: line)
}

private struct SeededRng {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
    mutating func int(in range: Range<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound)
        return range.lowerBound + Int(next() % span)
    }
    mutating func cgFloat(in range: ClosedRange<CGFloat>) -> CGFloat {
        let unit = CGFloat(next() & 0xFFFF) / CGFloat(0xFFFF)
        return range.lowerBound + (range.upperBound - range.lowerBound) * unit
    }
}

private func makeSuggestions(_ prefix: String, count: Int = 3) -> [KeyTaoCandidateAiItem] {
    (0..<count).map { KeyTaoCandidateAiItem(index: 100 + $0, text: "\(prefix)\($0)") }
}

private func testFreeRoomPlacement() {
    var model = KeyTaoCandidateAiRowModel(delayMs: 0)
    // rowWidth = 300, candidates take 110 -> free = 190 (> 30% = 90)
    model.setGeometry(rowWidth: 300, candidatesNaturalWidth: 110)
    model.onKeyPressed(newCode: "sjdm", nowMs: 100)
    model.onSuggestionsArrived(makeSuggestions("三点", count: 2), forCode: "sjdm", nowMs: 100)

    let layout = model.currentLayout()
    expect(layout.isVisible, "free room AI should be visible")
    expect(layout.placement == .freeRoom, "should use freeRoom placement")
    expectClose(layout.width, 190, "freeRoom width must equal exact free width")
    expect(!layout.showsSoftEdge, "freeRoom must not show soft edge")
    expect(!layout.showsCloseButton, "typing mode must not show close button")
    expectClose(layout.extraCandidateTrailingPadding, 0, "freeRoom adds zero trailing padding")
    expectClose(layout.heightDelta, 0, "heightDelta must be 0")
}

private func testOverlayPlacementAndScrollReachability() {
    var model = KeyTaoCandidateAiRowModel(delayMs: 0)
    // rowWidth = 300, candidates take 460 -> free = 0 (<= 30%)
    model.setGeometry(rowWidth: 300, candidatesNaturalWidth: 460)
    model.onKeyPressed(newCode: "sj", nowMs: 100)
    model.onSuggestionsArrived(makeSuggestions("时间", count: 3), forCode: "sj", nowMs: 100)

    let layout = model.currentLayout()
    expect(layout.isVisible, "overlay AI should be visible")
    expect(layout.placement == .overlay, "should use overlay placement")
    expectClose(layout.width, 150, "overlay width must be 50%")
    expect(layout.showsSoftEdge, "overlay must show soft edge")
    expectClose(layout.extraCandidateTrailingPadding, 150, "trailing padding equals overlay width")
    expectClose(layout.heightDelta, 0, "heightDelta must be 0")

    // Verify last candidate is reachable by scrolling to the end.
    let totalWithPadding = 460 + layout.extraCandidateTrailingPadding
    let maxScroll = max(0, totalWithPadding - 300)
    let lastCandidateVisibleMaxX = 460 - maxScroll
    expect(lastCandidateVisibleMaxX <= 300 - layout.width + 0.01, "last candidate must scroll clear of overlay")
}

private func testShrinkPersistsUntilCompositionEnds() {
    var model = KeyTaoCandidateAiRowModel(delayMs: 0)
    model.setGeometry(rowWidth: 300, candidatesNaturalWidth: 420)
    model.onKeyPressed(newCode: "sj", nowMs: 100)
    model.onSuggestionsArrived(makeSuggestions("时间"), forCode: "sj", nowMs: 100)

    expect(model.onCandidateScrollStarted(), "scrolling candidates shrinks open overlay")
    var layout = model.currentLayout()
    expect(layout.isCollapsed, "must be collapsed after candidate scroll")
    expect(layout.width >= 40, "handle must be at least 40 pt wide")
    expectClose(layout.width, 40, "collapsed handle is 40 pt")
    expect(!layout.showsChips, "collapsed handle hides chips")

    // Next key in same composition: hides stale suggestions immediately, keeps userCollapsed.
    model.onKeyPressed(newCode: "sjd", nowMs: 250)
    expect(!model.currentLayout().isVisible, "key press hides stale suggestions at once")
    expect(model.userCollapsed, "userCollapsed stays true within composition")

    // New suggestions arrive for next key: still stays collapsed to sparkle!
    model.onSuggestionsArrived(makeSuggestions("时间到"), forCode: "sjd", nowMs: 400)
    layout = model.currentLayout()
    expect(layout.isVisible && layout.isCollapsed, "must remain collapsed on new suggestions in same composition")
    expectClose(layout.width, 40, "still 40 pt")

    // End composition -> resets userCollapsed for the next composition.
    model.endComposition()
    expect(!model.userCollapsed, "composition end resets userCollapsed")

    model.onKeyPressed(newCode: "nh", nowMs: 600)
    model.onSuggestionsArrived(makeSuggestions("你好"), forCode: "nh", nowMs: 600)
    expect(!model.currentLayout().isCollapsed, "new composition opens AI again")
}

private func testHandleTapPullAndSnap() {
    var model = KeyTaoCandidateAiRowModel(delayMs: 0)
    model.setGeometry(rowWidth: 320, candidatesNaturalWidth: 450)
    model.onKeyPressed(newCode: "sj", nowMs: 100)
    model.onSuggestionsArrived(makeSuggestions("时间"), forCode: "sj", nowMs: 100)
    // Open width = 160, collapsed = 40, midpoint = 100.

    // Tap sparkle on open area -> shrinks.
    expect(model.toggleHandle(), "toggleHandle shrinks open area")
    expect(model.currentLayout().isCollapsed, "collapsed after tap")

    // Pull handle left from collapsed (40) by 80pt -> width 120 (> midpoint 100), slow release snaps open.
    expect(model.beginHandleDrag(atX: 300), "begin drag from collapsed")
    model.updateHandleDrag(toX: 220)
    let mid = model.currentLayout()
    expect(mid.isDraggingHandle, "dragging flag true")
    expectClose(mid.width, 120, "width follows finger while pulling out")
    expect(mid.showsChips, "chips visible while pulled open")
    expect(model.endHandleDrag(velocityX: 0), "release past midpoint snaps open")
    expect(!model.currentLayout().isCollapsed, "snapped open")

    // Pull handle right slightly (160 -> 130, still > midpoint) with fast flick right -> snaps closed!
    expect(model.beginHandleDrag(atX: 170), "begin drag from open")
    model.updateHandleDrag(toX: 200)
    expectClose(model.currentLayout().width, 130, "width tracks rightward pull")
    expect(!model.endHandleDrag(velocityX: 420), "fast rightward flick closes despite width > midpoint")
    expect(model.currentLayout().isCollapsed, "snapped closed by flick")

    // Pull handle left slightly (40 -> 60, < midpoint) with fast flick left -> snaps open!
    expect(model.beginHandleDrag(atX: 300), "begin drag from collapsed")
    model.updateHandleDrag(toX: 280)
    expectClose(model.currentLayout().width, 60, "width tracks leftward pull")
    expect(model.endHandleDrag(velocityX: -360), "fast leftward flick opens despite width < midpoint")
    expect(!model.currentLayout().isCollapsed, "snapped open by flick")

    // Release closer to collapsed with low velocity -> snaps closed.
    expect(model.beginHandleDrag(atX: 170), "begin drag to close slowly")
    model.updateHandleDrag(toX: 250) // 160 - 80 = 80 (< 100)
    expectClose(model.currentLayout().width, 80, "width is 80")
    expect(!model.endHandleDrag(velocityX: 10), "slow release below midpoint snaps closed")
    expect(model.currentLayout().isCollapsed, "snapped closed")
}

private func testGraceWindow300ms() {
    var model = KeyTaoCandidateAiRowModel(delayMs: 0)
    model.setGeometry(rowWidth: 320, candidatesNaturalWidth: 420)
    model.onKeyPressed(newCode: "sj", nowMs: 1000)
    let candidates = [
        KeyTaoCandidateSlot(index: 0, minX: 0, maxX: 80),
        KeyTaoCandidateSlot(index: 1, minX: 85, maxX: 165),
        KeyTaoCandidateSlot(index: 2, minX: 170, maxX: 245),
        KeyTaoCandidateSlot(index: 3, minX: 250, maxX: 320),
    ]
    // Overlay arrives at t=1500, covering x in [160, 320]. Candidates 2 and 3 were visible there.
    model.onSuggestionsArrived(makeSuggestions("时间"), forCode: "sj", nowMs: 1500)

    // Tap at t=1650 (150 ms after arrival) at x=200 (where candidate 2 sits) -> goes to candidate 2!
    let earlyTap = model.resolveTap(atX: 200, touchDownTimeMs: 1650, candidates: candidates, tappedSuggestionIndex: 0)
    expect(earlyTap == .candidate(2), "tap within 300ms where candidate was visible must select candidate 2, got \(earlyTap)")

    // Tap at t=1799 (299 ms) on handle area x=175 -> still goes to candidate 2!
    let edgeTap = model.resolveTap(atX: 175, touchDownTimeMs: 1799, candidates: candidates, tappedHandle: true)
    expect(edgeTap == .candidate(2), "tap at 299ms over candidate 2 must select candidate 2, got \(edgeTap)")

    // Tap at t=1800 (300 ms) at x=200 -> goes to AI suggestion 0!
    let afterGrace = model.resolveTap(atX: 200, touchDownTimeMs: 1800, candidates: candidates, tappedSuggestionIndex: 0)
    expect(afterGrace == .suggestion(0), "tap at 300ms must select AI suggestion 0, got \(afterGrace)")

    // Tap at x=100 (left of AI area) always selects candidate 1.
    let leftTap = model.resolveTap(atX: 100, touchDownTimeMs: 2500, candidates: candidates, tappedSuggestionIndex: 0)
    expect(leftTap == .candidate(1), "tap left of AI area must select candidate 1")

    // Explicit user reopen via sparkle does NOT trigger 300ms grace window.
    model.toggleHandle() // shrink
    model.toggleHandle() // reopen manually
    let manualReopenTap = model.resolveTap(atX: 200, touchDownTimeMs: 2510, candidates: candidates, tappedSuggestionIndex: 0)
    expect(manualReopenTap == .suggestion(0), "manual reopen must allow immediate AI tap")
}

private func testDelayStaleAndFingerLock() {
    var model = KeyTaoCandidateAiRowModel(delayMs: 300)
    model.setGeometry(rowWidth: 320, candidatesNaturalWidth: 420)
    model.onKeyPressed(newCode: "s", nowMs: 100)
    let gen1 = model.codeGeneration

    // Arrives early (t=200 < 400): stays hidden until delay elapses.
    model.onSuggestionsArrived(makeSuggestions("是"), forCode: "s", generation: gen1, nowMs: 200)
    expect(!model.currentLayout().isVisible, "must stay hidden before delayMs")
    expect(!model.tick(nowMs: 399), "tick at 399ms must not reveal yet")
    expect(!model.currentLayout().isVisible, "still hidden at 399ms")

    // New key pressed before delay elapses cancels pending suggestions.
    model.onKeyPressed(newCode: "sj", nowMs: 350)
    let gen2 = model.codeGeneration
    expect(!model.tick(nowMs: 500), "old pending suggestions cancelled by new key")
    expect(!model.currentLayout().isVisible, "stale pending suggestions never appear")

    // Late arrival for old code "s" / gen1 is rejected.
    model.onSuggestionsArrived(makeSuggestions("是"), forCode: "s", generation: gen1, nowMs: 700)
    expect(!model.currentLayout().isVisible, "stale code arrival must be dropped")

    // Valid arrival for "sj" / gen2 after delay appears immediately.
    let firstBatch = makeSuggestions("时间A", count: 2)
    model.onSuggestionsArrived(firstBatch, forCode: "sj", generation: gen2, nowMs: 700)
    expect(model.visibleSuggestions == firstBatch, "valid arrival appears")

    // Finger lock: while user presses/scrolls suggestions, new arrival does not swap under finger.
    model.beginSuggestionInteraction()
    let secondBatch = makeSuggestions("时间B", count: 2)
    model.onSuggestionsArrived(secondBatch, forCode: "sj", generation: gen2, nowMs: 800)
    expect(model.visibleSuggestions == firstBatch, "suggestions must not change under finger")
    model.endSuggestionInteraction(nowMs: 900)
    expect(model.visibleSuggestions == secondBatch, "deferred suggestions apply after finger lifts")
}

private func testLoadingWaitingAndAfterCommitAndHeightInvariance() {
    var model = KeyTaoCandidateAiRowModel(delayMs: 0)
    model.setGeometry(rowWidth: 320, candidatesNaturalWidth: 400)
    model.onKeyPressed(newCode: "sj", nowMs: 100)
    model.setLoading(true)
    let waitingLayout = model.currentLayout()
    expect(waitingLayout.isVisible && waitingLayout.shouldPulseSparkle, "the moving sparkle shows that AI works")
    expect(!waitingLayout.showsChips && waitingLayout.width == KeyTaoCandidateAiRowModel.minHandleWidth,
           "a full row gives the waiting sparkle only its own width")
    expect(waitingLayout.extraCandidateTrailingPadding == 0, "waiting adds no trailing padding so nothing jumps when AI ends empty")
    // In free room the sparkle waits where the answer opens.
    model.setGeometry(rowWidth: 320, candidatesNaturalWidth: 100)
    let freeRoomWaiting = model.currentLayout()
    expect(freeRoomWaiting.isVisible && freeRoomWaiting.placement == .freeRoom && freeRoomWaiting.shouldPulseSparkle,
           "freeRoom waiting sparkle is visible and pulses")
    expect(freeRoomWaiting.width == freeRoomWaiting.openWidth && !freeRoomWaiting.showsChips,
           "free room: the sparkle does not jump when the answer arrives")
    expect(freeRoomWaiting.extraCandidateTrailingPadding == 0, "freeRoom waiting adds zero trailing padding")
    model.setGeometry(rowWidth: 320, candidatesNaturalWidth: 400)
    model.setLoading(false)
    expect(!model.currentLayout().isVisible, "without an answer the sparkle leaves again")
    model.setLoading(true)

    model.onSuggestionsArrived(makeSuggestions("时间"), forCode: "sj", nowMs: 200)
    expect(model.currentLayout().shouldPulseSparkle, "sparkle may pulse when button is already there")

    // After commit takes whole row with close button.
    model.showAfterCommit(suggestions: makeSuggestions("到了告诉你", count: 3), nowMs: 300)
    let after = model.currentLayout()
    expect(after.isVisible && after.placement == .afterCommit, "afterCommit active")
    expectClose(after.width, 320, "afterCommit fills whole row")
    expect(after.showsCloseButton, "afterCommit shows close button")
    expect(!after.showsSoftEdge, "afterCommit has no soft edge")
    expectClose(after.heightDelta, 0, "afterCommit adds zero height")
    let closeResult = model.resolveTap(atX: 305, touchDownTimeMs: 310, candidates: [], tappedClose: true)
    expect(closeResult == .dismiss, "tapping close returns dismiss")
    model.dismissAfterCommit()
    expect(!model.currentLayout().isVisible, "dismiss hides afterCommit")

    // No candidate row -> nothing shown.
    model.setGeometry(rowWidth: 320, candidatesNaturalWidth: 100, hasCandidateRow: false)
    model.showAfterCommit(suggestions: makeSuggestions("测试"), nowMs: 400)
    expect(!model.currentLayout().isVisible, "no candidate row means nothing shown")

    // Height/inset invariance check across no AI, AI while typing, AI after commit.
    let noAiInset = KeyTaoKeyboardTopBarInset.topInset(aiLiveHeight: 0, hasTypingAiSuggestions: false, hasAfterCommitAiSuggestions: false)
    let typingAiInset = KeyTaoKeyboardTopBarInset.topInset(aiLiveHeight: 0, hasTypingAiSuggestions: true, hasAfterCommitAiSuggestions: false)
    let afterCommitInset = KeyTaoKeyboardTopBarInset.topInset(aiLiveHeight: 0, hasTypingAiSuggestions: false, hasAfterCommitAiSuggestions: true)
    expectClose(noAiInset, 0, "no AI top inset is 0")
    expectClose(typingAiInset, noAiInset, "typing AI top inset equals no AI")
    expectClose(afterCommitInset, noAiInset, "after commit AI top inset equals no AI")
    // Live polish/translate bar stays untouched.
    let liveInset = KeyTaoKeyboardTopBarInset.topInset(aiLiveHeight: 38, hasTypingAiSuggestions: false, hasAfterCommitAiSuggestions: false)
    expectClose(liveInset, 38, "live polish/translate bar inset stays 38")
}

private func testSeededRandomWalks() {
    let widths: [CGFloat] = [228, 280, 320, 411, 680]
    let codes = ["s", "sj", "sjd", "sjdm", "nh", "zg", "gtz"]
    var rng = SeededRng(state: 0x2026_1230_A105)
    let walkCount = 250
    let stepsPerWalk = 45

    for walk in 0..<walkCount {
        let delay: Int64 = [0, 150, 350][walk % 3]
        var model = KeyTaoCandidateAiRowModel(delayMs: delay)
        var nowMs: Int64 = 1000
        var rowWidth = widths[rng.int(in: 0..<widths.count)]
        var candWidths: [CGFloat] = []
        var candScrollX: CGFloat = 0
        var history: [(String, UInt64)] = []
        var nextCandId = 0

        func rebuildCandidates(count: Int) {
            candWidths = (0..<count).map { _ in rng.cgFloat(in: 38...78) }
            candScrollX = 0
            nextCandId += 10
        }

        func naturalWidth() -> CGFloat {
            guard !candWidths.isEmpty else { return 0 }
            return candWidths.reduce(0, +) + CGFloat(candWidths.count - 1) * 6
        }

        func candidateSlots() -> [KeyTaoCandidateSlot] {
            var x = -candScrollX
            var slots: [KeyTaoCandidateSlot] = []
            for (i, w) in candWidths.enumerated() {
                let minX = max(0, x)
                let maxX = min(rowWidth, x + w)
                if maxX > minX {
                    slots.append(KeyTaoCandidateSlot(index: nextCandId + i, minX: minX, maxX: maxX))
                }
                x += w + 6
            }
            return slots
        }

        func verifyInvariants(step: Int) {
            let layout = model.currentLayout()
            // 1. Height & insets unchanged.
            expectClose(layout.heightDelta, 0, "walk \(walk) step \(step): heightDelta must stay 0")
            let inset = KeyTaoKeyboardTopBarInset.topInset(
                aiLiveHeight: 0,
                hasTypingAiSuggestions: layout.placement == .freeRoom || layout.placement == .overlay,
                hasAfterCommitAiSuggestions: layout.placement == .afterCommit
            )
            expectClose(inset, 0, "walk \(walk) step \(step): topInset must stay 0")

            // 2. Nothing stale is ever visible; without a list only the moving sparkle may show.
            if model.visibleSuggestions.isEmpty {
                expect(!layout.isVisible || (layout.shouldPulseSparkle && !layout.showsChips),
                       "walk \(walk) step \(step): empty row visible")
            } else if layout.placement == .freeRoom || layout.placement == .overlay {
                expect(model.visibleSuggestionsCode == model.currentCode, "walk \(walk) step \(step): stale code visible")
                expect(model.visibleSuggestionsGeneration == model.codeGeneration, "walk \(walk) step \(step): stale generation visible")
                expect(nowMs >= model.lastKeyPressTimeMs + model.delayMs, "walk \(walk) step \(step): suggestions visible before delayMs")
            }

            // 3. No candidate is unreachable in typing mode.
            if model.compositionActive, !candWidths.isEmpty {
                let nat = naturalWidth()
                let totalWithPad = nat + layout.extraCandidateTrailingPadding
                let maxScroll = max(0, totalWithPad - rowWidth)
                let lastRightAtMaxScroll = nat - maxScroll
                let uncoveredRight: CGFloat = (!model.visibleSuggestions.isEmpty && layout.isVisible && layout.placement == .overlay)
                    ? (rowWidth - layout.width)
                    : rowWidth
                expect(
                    lastRightAtMaxScroll <= uncoveredRight + 0.05,
                    "walk \(walk) step \(step): last candidate unreachable (lastRight=\(lastRightAtMaxScroll) > uncoveredRight=\(uncoveredRight), placement=\(layout.placement), width=\(layout.width), nat=\(nat), rowW=\(rowWidth))"
                )
            }

            // 4. Tap resolves to what is visible under the finger.
            let slots = candidateSlots()
            if layout.isVisible, layout.placement == .overlay, !layout.isCollapsed, !layout.isDraggingHandle {
                if let appeared = model.appearedAtMs, let coveredSlot = slots.first(where: { $0.maxX > rowWidth - layout.width && $0.minX < model.previousUncoveredRightX }) {
                    let probeX = max(rowWidth - layout.width + 0.5, coveredSlot.minX + 0.5)
                    if probeX < min(coveredSlot.maxX, model.previousUncoveredRightX) {
                        let duringGrace = model.resolveTap(
                            atX: probeX,
                            touchDownTimeMs: appeared + 50,
                            candidates: slots,
                            tappedSuggestionIndex: 0
                        )
                        expect(duringGrace == .candidate(coveredSlot.index), "walk \(walk) step \(step): tap in 300ms grace must hit candidate")
                        let afterGrace = model.resolveTap(
                            atX: probeX,
                            touchDownTimeMs: appeared + 350,
                            candidates: slots,
                            tappedSuggestionIndex: 0
                        )
                        expect(afterGrace == .suggestion(0), "walk \(walk) step \(step): tap after 300ms must hit suggestion")
                    }
                }
            }
        }

        for step in 0..<stepsPerWalk {
            nowMs += Int64(rng.int(in: 20..<421))
            let action = rng.int(in: 0..<11)
            switch action {
            case 0, 1: // key press
                let code = codes[rng.int(in: 0..<codes.count)]
                let count = rng.int(in: 1..<11)
                rebuildCandidates(count: count)
                model.setGeometry(rowWidth: rowWidth, candidatesNaturalWidth: naturalWidth())
                model.onKeyPressed(newCode: code, nowMs: nowMs)
                history.append((code, model.codeGeneration))
            case 2, 3: // arrival (fresh or stale)
                let useStale = !history.isEmpty && rng.int(in: 0..<3) == 0
                let (code, gen) = useStale
                    ? history[rng.int(in: 0..<history.count)]
                    : (model.currentCode, model.codeGeneration)
                model.onSuggestionsArrived(makeSuggestions(code, count: rng.int(in: 1..<5)), forCode: code, generation: gen, nowMs: nowMs)
            case 4: // tick delayed suggestions
                model.tick(nowMs: nowMs)
            case 5: // scroll candidates
                let layout = model.currentLayout()
                let total = naturalWidth() + layout.extraCandidateTrailingPadding
                let maxScroll = max(0, total - rowWidth)
                if maxScroll > 1 {
                    model.onCandidateScrollStarted()
                    let nextLayout = model.currentLayout()
                    let nextMax = max(0, naturalWidth() + nextLayout.extraCandidateTrailingPadding - rowWidth)
                    candScrollX = rng.cgFloat(in: 0...nextMax)
                }
            case 6: // pull handle
                let startX = rng.cgFloat(in: (rowWidth * 0.4)...rowWidth)
                if model.beginHandleDrag(atX: startX) {
                    model.updateHandleDrag(toX: rng.cgFloat(in: 0...rowWidth))
                    verifyInvariants(step: step)
                    let vel = rng.cgFloat(in: -500...500)
                    model.endHandleDrag(velocityX: vel)
                }
            case 7: // tap somewhere
                let tapX = rng.cgFloat(in: 0...max(1, rowWidth - 1))
                let slots = candidateSlots()
                let layout = model.currentLayout()
                let tappedHandle = layout.isVisible && tapX >= rowWidth - layout.width && tapX < rowWidth - layout.width + 40
                let tappedSug: Int? = (layout.showsChips && !model.visibleSuggestions.isEmpty) ? 0 : nil
                let res = model.resolveTap(
                    atX: tapX,
                    touchDownTimeMs: nowMs,
                    candidates: slots,
                    tappedHandle: tappedHandle,
                    tappedSuggestionIndex: tappedSug,
                    tappedClose: layout.showsCloseButton && tapX > rowWidth - 36
                )
                switch res {
                case .toggleHandle:
                    model.toggleHandle()
                case .dismiss:
                    model.dismissAfterCommit()
                case .candidate, .suggestion:
                    // Commit ends composition and optionally shows after-commit suggestions.
                    candWidths = []
                    candScrollX = 0
                    if rng.int(in: 0..<2) == 0 {
                        model.showAfterCommit(suggestions: makeSuggestions("联想", count: 3), nowMs: nowMs)
                    } else {
                        model.endComposition()
                    }
                case .none:
                    break
                }
            case 8: // begin / end finger interaction on suggestions
                if model.isInteractingWithSuggestions {
                    model.endSuggestionInteraction(nowMs: nowMs)
                } else {
                    model.beginSuggestionInteraction()
                }
            case 9: // commit directly or switch width
                if rng.int(in: 0..<2) == 0 {
                    candWidths = []
                    candScrollX = 0
                    model.showAfterCommit(suggestions: makeSuggestions("上屏后", count: 3), nowMs: nowMs)
                } else {
                    rowWidth = widths[rng.int(in: 0..<widths.count)]
                    model.setGeometry(rowWidth: rowWidth, candidatesNaturalWidth: naturalWidth())
                }
            default: // toggle loading
                model.setLoading(rng.int(in: 0..<2) == 0)
            }
            verifyInvariants(step: step)
        }
    }
}

func testInputHabitsSourceTouchSwapAndForget() {
    var model = KeyTaoCandidateAiRowModel(delayMs: 0)
    model.setGeometry(rowWidth: 390, candidatesNaturalWidth: 0)

    let habits = [
        KeyTaoCandidateAiItem(index: 0, text: "下午"),
        KeyTaoCandidateAiItem(index: 1, text: "开会"),
        KeyTaoCandidateAiItem(index: 2, text: "见"),
    ]
    // 1. Own words only, no AI running: soft grey sparkle, still.
    model.syncEngineState(
        composing: false, code: "", postCommit: true,
        suggestions: habits, loading: false, predictionSource: "habit", nowMs: 900
    )
    let habitStillLayout = model.currentLayout()
    expect(habitStillLayout.placement == .afterCommit, "habit post-commit uses afterCommit placement")
    expect(habitStillLayout.usesHabitSparkleColor, "still habit source uses soft grey sparkle")
    expect(habitStillLayout.canForgetSuggestion, "habit source enables long-press forget")
    expect(!habitStillLayout.shouldPulseSparkle, "still habit sparkle does not pulse")

    // 2. Own words visible while AI is thinking: AI-colour sparkle, pulsing.
    model.syncEngineState(
        composing: false, code: "", postCommit: true,
        suggestions: habits, loading: true, predictionSource: "habit", nowMs: 1_000,
        isAsyncPredictionUpdate: true
    )
    let habitLoadingLayout = model.currentLayout()
    expect(!habitLoadingLayout.usesHabitSparkleColor, "loading over habit uses AI theme colour sparkle")
    expect(habitLoadingLayout.canForgetSuggestion, "habit source still enables long-press forget while loading")
    expect(habitLoadingLayout.shouldPulseSparkle, "sparkle pulses while AI is thinking over habits")

    // 3. Mixed answer: AI-colour sparkle, still, long-press forget stays enabled.
    let mixed = [
        KeyTaoCandidateAiItem(index: 0, text: "下午三点"),
        KeyTaoCandidateAiItem(index: 1, text: "开会"),
        KeyTaoCandidateAiItem(index: 2, text: "都可以"),
    ]
    model.syncEngineState(
        composing: false, code: "", postCommit: true,
        suggestions: mixed, loading: false, predictionSource: "mixed", nowMs: 1_200,
        isAsyncPredictionUpdate: true
    )
    let mixedLayout = model.currentLayout()
    expect(!mixedLayout.usesHabitSparkleColor, "mixed source uses AI colour sparkle")
    expect(mixedLayout.canForgetSuggestion, "mixed source still allows long-press forget")
    expect(!mixedLayout.shouldPulseSparkle, "mixed answer stops pulsing")
    expect(model.visibleSuggestions.map(\.text) == ["下午三点", "开会", "都可以"], "untouched habit row swaps on AI arrival")

    let aiOnly = [KeyTaoCandidateAiItem(index: 0, text: "收到")]
    model.syncEngineState(
        composing: false, code: "", postCommit: true,
        suggestions: aiOnly, loading: true, predictionSource: "ai", nowMs: 1_400
    )
    let aiLayout = model.currentLayout()
    expect(!aiLayout.usesHabitSparkleColor, "ai source uses AI colour sparkle")
    expect(!aiLayout.canForgetSuggestion, "ai-only source does not show habit forget")
    expect(aiLayout.shouldPulseSparkle, "ai source keeps loading sparkle pulse")

    // Fresh commit -> habit row -> first touch down marks in-use -> finger lifts -> async AI arrival must not swap.
    model.syncEngineState(
        composing: false, code: "", postCommit: true,
        suggestions: habits, loading: false, predictionSource: "habit", nowMs: 2_000,
        isAsyncPredictionUpdate: false
    )
    expect(model.markPredictionInUse(), "first touch down marks prediction in use")
    expect(!model.markPredictionInUse(), "second markPredictionInUse returns false")
    model.syncEngineState(
        composing: false, code: "", postCommit: true,
        suggestions: mixed, loading: false, predictionSource: "mixed", nowMs: 2_300,
        isAsyncPredictionUpdate: true
    )
    expect(model.visibleSuggestions.map(\.text) == ["下午", "开会", "见"], "touch stops later async AI swap")
    expect(model.currentLayout().usesHabitSparkleColor, "sparkle remains soft grey after touch stopped swap")

    // Forget (non-async) updates visible suggestions immediately.
    let remaining = [
        KeyTaoCandidateAiItem(index: 0, text: "开会"),
        KeyTaoCandidateAiItem(index: 1, text: "见"),
    ]
    model.syncEngineState(
        composing: false, code: "", postCommit: true,
        suggestions: remaining, loading: false, predictionSource: "habit", nowMs: 2_400,
        isAsyncPredictionUpdate: false
    )
    expect(model.visibleSuggestions.map(\.text) == ["开会", "见"], "forget replaces visible suggestions immediately")
}

func testSwipeGrowRules1Through7() {
    // Rule 1: open, reserve = min(firstCand + gap, 30%), widest = min(row - reserve, answersNeeded), never below open.
    do {
        var model = KeyTaoCandidateAiRowModel(delayMs: 0)
        // Row 400, overlay open = 200. First candidate + gap = 70 (< 30% = 120) -> reserve = 70, maxByReserve = 330.
        model.setGeometry(
            rowWidth: 400,
            candidatesNaturalWidth: 520,
            firstCandidateExtent: 70,
            answersNeededWidth: 460
        )
        model.onKeyPressed(newCode: "sj", nowMs: 100)
        model.onSuggestionsArrived(makeSuggestions("时间还没定", count: 4), forCode: "sj", nowMs: 100)
        var layout = model.currentLayout()
        expectClose(layout.openWidth, 200, "R1: open width is 50% overlay")
        expectClose(layout.widestWidth, 330, "R1: widest capped by rowWidth - firstCandidateExtent")
        expectClose(layout.width, 200, "R1: initial resting width is open")

        // Wide first candidate (160 > 30% = 120) -> reserve capped at 30% (120), maxByReserve = 280.
        model.setGeometry(
            rowWidth: 400,
            candidatesNaturalWidth: 520,
            firstCandidateExtent: 160,
            answersNeededWidth: 460
        )
        layout = model.currentLayout()
        expectClose(layout.widestWidth, 280, "R1: reserve caps at 30% of row")

        // Medium answers (260 < 280) -> widest stops at answersNeededWidth (260), no empty extra room.
        model.setAnswersNeededWidth(260)
        layout = model.currentLayout()
        expectClose(layout.widestWidth, 260, "R1: widest stops at room all answers need")

        // Short answers fitting inside open (170 <= 200) -> widest == open, nothing grows.
        model.setAnswersNeededWidth(170)
        layout = model.currentLayout()
        expectClose(layout.widestWidth, 200, "R1: widest == open when all answers fit")
        expect(model.beginAreaDrag(atX: 350), "R1: beginAreaDrag allowed")
        let (wShort, sShort) = model.updateAreaDrag(toX: 250)
        expectClose(wShort, 200, "R1: dragging left does not grow when answers fit")
        expectClose(sShort, 0, "R1: no scroll when answers fit")
        let resShort = model.endAreaDrag(velocityX: -500)
        expect(!resShort.targetWidened && abs(resShort.width - 200) < 0.01, "R1: release stays at open")
    }

    // Rule 2 & Rule 3: 1:1 left widen then scroll; right scroll back to 0 then narrow to open (never below);
    // release moved left or scrolled -> widest; moved right at start -> open; fling keeps scroll speed.
    do {
        var model = KeyTaoCandidateAiRowModel(delayMs: 0)
        // row = 400, open = 200, reserve = 80, widest = 320 (room = 120), needed = 460 (maxScroll = 140).
        model.setGeometry(
            rowWidth: 400,
            candidatesNaturalWidth: 520,
            firstCandidateExtent: 80,
            answersNeededWidth: 460
        )
        model.onKeyPressed(newCode: "sj", nowMs: 100)
        model.onSuggestionsArrived(makeSuggestions("时间", count: 4), forCode: "sj", nowMs: 100)

        expect(model.beginAreaDrag(atX: 350), "R2: start drag")
        // Below dragSlop (5 < 6) -> unchanged.
        let (wSlop, sSlop) = model.updateAreaDrag(toX: 345)
        expectClose(wSlop, 200, "R2: below dragSlop keeps open")
        expectClose(sSlop, 0, "R2: below dragSlop keeps scroll 0")

        // Drag left 50pt -> width widens 1:1 to 250, scroll stays 0.
        let (w1, s1) = model.updateAreaDrag(toX: 300)
        expectClose(w1, 250, "R2: 1:1 widening before widest")
        expectClose(s1, 0, "R2: scroll stays 0 while widening")
        expectClose(model.currentLayout().width, 250, "R2: layout width matches drag")

        // Drag left another 100pt (total 150pt = 120 room + 30 scroll) -> width caps at 320, scroll = 30.
        let (w2, s2) = model.updateAreaDrag(toX: 200)
        expectClose(w2, 320, "R2: width caps at widest")
        expectClose(s2, 30, "R2: overflow goes 1:1 into scroll")

        // Drag right 20pt (total -130pt) -> scroll drops 30 -> 10 first, width stays at widest (320).
        let (w3, s3) = model.updateAreaDrag(toX: 220)
        expectClose(w3, 320, "R2: width stays widest while scrolling back")
        expectClose(s3, 10, "R2: scroll decreases first on rightward drag")

        // Drag right 50pt more (total -80pt) -> scroll reaches 0, width narrows by 40 to 280.
        let (w4, s4) = model.updateAreaDrag(toX: 270)
        expectClose(w4, 280, "R2: narrows after scroll hits 0")
        expectClose(s4, 0, "R2: scroll clamped at 0 while narrowing")

        // Drag far right past start (+60pt) -> clamps at open (200), never below.
        let (w5, s5) = model.updateAreaDrag(toX: 410)
        expectClose(w5, 200, "R2: never narrower than open")
        expectClose(s5, 0, "R2: scroll stays 0")
        let endRight = model.endAreaDrag(velocityX: 100)
        expect(!endRight.targetWidened && abs(endRight.width - 200) < 0.01, "R3: release moved right at start -> open")
        expect(!model.currentLayout().isDraggingArea, "R3: not stuck dragging after release")

        // Release mid-widen after moving left (with fast leftward fling) -> glide to widest + carry fling speed!
        expect(model.beginAreaDrag(atX: 350), "R3: begin left swipe")
        _ = model.updateAreaDrag(toX: 270) // delta = -80 -> width = 280 (40 short of widest), scroll = 0
        let endLeftFling = model.endAreaDrag(velocityX: -1000)
        expect(endLeftFling.targetWidened, "R3: moved left glides to widest")
        expectClose(endLeftFling.width, 320, "R3: target width is widest")
        expect(endLeftFling.flingScrollVelocityX > 800, "R3: leftward fling carries scroll speed (\(endLeftFling.flingScrollVelocityX))")
        expectClose(model.currentLayout().width, 320, "R3: resting width is widest")

        // Release while scrolled (even after moving right) -> stays at widest!
        expect(model.beginAreaDrag(atX: 200, currentScrollX: 80, currentDisplayedWidth: 320), "R3: begin scrolled drag")
        _ = model.updateAreaDrag(toX: 230) // moved right 30 -> scroll 50 > 0
        let endScrolledRight = model.endAreaDrag(velocityX: 400)
        expect(endScrolledRight.targetWidened, "R3: scrolled release stays widest even when moving right")
        expectClose(endScrolledRight.scrollX, 50, "R3: scroll preserved")
        expect(endScrolledRight.flingScrollVelocityX < -300, "R3: rightward fling while scrolled coasts toward 0")

        // Now drag right from scroll 20 by 60 -> hits scroll 0 and narrows -> release goes to open!
        expect(model.beginAreaDrag(atX: 200, currentScrollX: 20, currentDisplayedWidth: 320), "R3: begin narrow drag")
        let (wn, sn) = model.updateAreaDrag(toX: 260) // delta = +60 -> scroll 0, width 280
        expectClose(wn, 280, "R3: narrowed to 280")
        expectClose(sn, 0, "R3: scroll reached 0")
        let endNarrow = model.endAreaDrag(velocityX: 200)
        expect(!endNarrow.targetWidened && abs(endNarrow.width - 200) < 0.01, "R3: moved right at scroll 0 -> open")
        expectClose(endNarrow.flingScrollVelocityX, 0, "R3: narrowing to open has no scroll fling")
    }

    // Rule 4: Back to open on next key, other code, commit, tap on ✦, candidate scroll, row hidden;
    // refresh with same answers keeps width; new answers under finger follow interaction lock.
    do {
        var model = KeyTaoCandidateAiRowModel(delayMs: 0)
        model.setGeometry(rowWidth: 400, candidatesNaturalWidth: 520, firstCandidateExtent: 80, answersNeededWidth: 440)
        let batchA = makeSuggestions("时间A", count: 4)
        model.onKeyPressed(newCode: "sj", nowMs: 100)
        model.onSuggestionsArrived(batchA, forCode: "sj", nowMs: 100)

        func widenNow() {
            _ = model.beginAreaDrag(atX: 350)
            _ = model.updateAreaDrag(toX: 200)
            _ = model.endAreaDrag(velocityX: 0)
            expect(model.currentLayout().isWidened, "helper: must be widened")
        }

        // Refresh with SAME answers (both via syncEngineState and direct onSuggestionsArrived) keeps width and scroll!
        widenNow()
        let scrollBeforeRefresh = model.areaScrollX
        model.syncEngineState(composing: true, code: "sj", postCommit: false, suggestions: batchA, loading: false, nowMs: 150)
        expect(model.currentLayout().isWidened && abs(model.currentLayout().width - 320) < 0.01, "R4: same-answers sync keeps width")
        expectClose(model.areaScrollX, scrollBeforeRefresh, "R4: same-answers sync keeps scroll")
        model.onSuggestionsArrived(batchA, forCode: "sj", nowMs: 160)
        expect(model.currentLayout().isWidened && abs(model.currentLayout().width - 320) < 0.01, "R4: same-answers arrival keeps width")
        expectClose(model.areaScrollX, scrollBeforeRefresh, "R4: same-answers arrival keeps scroll")

        // New answers under finger -> interaction lock defers swap & keeps width until finger lifts.
        model.beginSuggestionInteraction()
        let batchB = makeSuggestions("时间B", count: 4)
        model.syncEngineState(composing: true, code: "sj", postCommit: false, suggestions: batchB, loading: false, nowMs: 180)
        expect(model.visibleSuggestions == batchA && model.currentLayout().isWidened, "R4: interaction lock holds answers and width")
        model.endSuggestionInteraction(nowMs: 200)
        expect(model.visibleSuggestions == batchB && !model.currentLayout().isWidened, "R4: after finger lifts, new answers reset to open")

        // Tap on ✦ while widened in overlay -> shrinks straight to collapsed ✦; next tap opens to open (50%)!
        widenNow()
        expect(model.toggleHandle(), "R4: tap sparkle while widened in overlay")
        expect(model.currentLayout().isCollapsed && abs(model.currentLayout().width - 40) < 0.01, "R4: overlay tap sparkle shrinks straight to collapsed")
        expect(model.toggleHandle(), "R4: second tap opens")
        expect(!model.currentLayout().isCollapsed && !model.currentLayout().isWidened && abs(model.currentLayout().width - 200) < 0.01,
               "R4: next tap opens to open (50%), forgetting widened")

        // Candidates scrolled while widened in overlay -> shrinks to ✦ and forgets widened.
        widenNow()
        expect(model.onCandidateScrollStarted(), "R4: candidate scroll shrinks widened overlay")
        expect(model.currentLayout().isCollapsed && !model.userWidened, "R4: candidate scroll collapses and clears widened")
        _ = model.toggleHandle()
        expectClose(model.currentLayout().width, 200, "R4: reopened at open")

        // Next key -> clears widened.
        widenNow()
        model.onKeyPressed(newCode: "sjd", nowMs: 300)
        expect(!model.userWidened && model.areaScrollX == 0, "R4: next key clears widened")
        model.onSuggestionsArrived(makeSuggestions("时间到", count: 4), forCode: "sjd", nowMs: 300)
        expectClose(model.currentLayout().width, 200, "R4: new key arrives at open")

        // Other code via syncEngineState -> clears widened.
        widenNow()
        model.syncEngineState(composing: true, code: "nh", postCommit: false, suggestions: makeSuggestions("你好", count: 4), loading: false, nowMs: 400)
        expect(!model.currentLayout().isWidened && abs(model.currentLayout().width - 200) < 0.01, "R4: other code resets to open")

        // Row hidden -> clears widened.
        widenNow()
        model.onRowHidden()
        expect(!model.currentLayout().isWidened && abs(model.currentLayout().width - 200) < 0.01, "R4: row hidden resets to open")

        // Commit -> clears widened.
        widenNow()
        model.showAfterCommit(suggestions: makeSuggestions("继续", count: 3), nowMs: 500)
        expect(!model.userWidened && model.currentLayout().placement == .afterCommit, "R4/R7: commit resets widened and afterCommit fills row")
        expectClose(model.currentLayout().width, 400, "R7: afterCommit unchanged")
        expect(!model.beginAreaDrag(atX: 250), "R7: area drag does not activate in afterCommit")
    }

    // Rule 5: Free room widened gets overlay panel look (showsSoftEdge) & trailing padding stays that of open.
    do {
        var model = KeyTaoCandidateAiRowModel(delayMs: 0)
        // Free room: row 400, 2 candidates taking 180 (firstCand = 80), free = 220 (> 30% = 120).
        // widest = min(400 - 80, 420) = 320.
        model.setGeometry(rowWidth: 400, candidatesNaturalWidth: 180, firstCandidateExtent: 80, answersNeededWidth: 420)
        model.onKeyPressed(newCode: "sj", nowMs: 100)
        model.onSuggestionsArrived(makeSuggestions("时间", count: 4), forCode: "sj", nowMs: 100)
        let openFree = model.currentLayout()
        expect(openFree.placement == .freeRoom && !openFree.showsSoftEdge && openFree.extraCandidateTrailingPadding == 0,
               "R5: freeRoom at open has no soft edge and 0 trailing padding")
        expectClose(openFree.width, 220, "R5: freeRoom open width = 220")
        expectClose(openFree.widestWidth, 320, "R5: freeRoom widest = 320")

        // Widen into candidate 2!
        expect(model.beginAreaDrag(atX: 350), "R5: begin drag in freeRoom")
        _ = model.updateAreaDrag(toX: 300) // +50 -> width 270 > 220
        let midFree = model.currentLayout()
        expect(midFree.placement == .freeRoom && midFree.showsSoftEdge && midFree.extraCandidateTrailingPadding == 0,
               "R5: widened freeRoom shows overlay soft edge/backdrop and keeps 0 trailing padding")
        _ = model.endAreaDrag(velocityX: 0)
        let wideFree = model.currentLayout()
        expectClose(wideFree.width, 320, "R5: freeRoom settled at widest")
        expect(wideFree.showsSoftEdge && wideFree.extraCandidateTrailingPadding == 0, "R5: freeRoom widest panel look + 0 trailing padding")

        // Tap on ✦ while widened in freeRoom -> returns to open (NOT collapsed)!
        expect(model.toggleHandle(), "R4: tap sparkle while widened in freeRoom")
        let backOpenFree = model.currentLayout()
        expect(!backOpenFree.isCollapsed && !backOpenFree.isWidened && !backOpenFree.showsSoftEdge,
               "R4/R5: freeRoom tap sparkle returns to open without soft edge")
        expectClose(backOpenFree.width, 220, "R4: freeRoom returned to open width")

        // Overlay widened: extraCandidateTrailingPadding stays that of open (200), NOT widest (320)!
        model.setGeometry(rowWidth: 400, candidatesNaturalWidth: 520, firstCandidateExtent: 80, answersNeededWidth: 420)
        _ = model.beginAreaDrag(atX: 350)
        _ = model.updateAreaDrag(toX: 250)
        _ = model.endAreaDrag(velocityX: 0)
        let wideOverlay = model.currentLayout()
        expectClose(wideOverlay.width, 320, "R5: overlay at widest")
        expectClose(wideOverlay.extraCandidateTrailingPadding, 200, "R5: overlay trailing padding stays open width so candidates do not move")
    }

    // Rule 6: Widened part belongs to AI (chips / ✦); left of it belongs to candidates; 300ms grace stays as is.
    do {
        var model = KeyTaoCandidateAiRowModel(delayMs: 0)
        model.setGeometry(rowWidth: 400, candidatesNaturalWidth: 520, firstCandidateExtent: 80, answersNeededWidth: 440)
        let slots = [
            KeyTaoCandidateSlot(index: 0, minX: 0, maxX: 74),
            KeyTaoCandidateSlot(index: 1, minX: 80, maxX: 160),
            KeyTaoCandidateSlot(index: 2, minX: 166, maxX: 250),
        ]
        model.onKeyPressed(newCode: "sj", nowMs: 1000)
        model.onSuggestionsArrived(makeSuggestions("时间", count: 4), forCode: "sj", nowMs: 1000)

        // Before widening, 300ms grace still protects underlying candidate 2 at x=220.
        let graceTap = model.resolveTap(atX: 220, touchDownTimeMs: 1100, candidates: slots, tappedSuggestionIndex: 0)
        expect(graceTap == .candidate(2), "R6: 300ms protection stays intact before widening")

        // Widen to 320 (aiLeftX = 80). Now x in [80, 200) is the widened part!
        _ = model.beginAreaDrag(atX: 350)
        _ = model.updateAreaDrag(toX: 200)
        _ = model.endAreaDrag(velocityX: 0)
        // Tap at x=95 (handle in widened part) -> toggleHandle; x=140 (chip in widened part) -> suggestion; x=40 (left of AI) -> candidate 0!
        expect(model.resolveTap(atX: 95, touchDownTimeMs: 1150, candidates: slots, tappedHandle: true) == .toggleHandle,
               "R6: widened sparkle belongs to AI")
        expect(model.resolveTap(atX: 140, touchDownTimeMs: 1150, candidates: slots, tappedSuggestionIndex: 0) == .suggestion(0),
               "R6: widened chip belongs to AI")
        expect(model.resolveTap(atX: 40, touchDownTimeMs: 1150, candidates: slots, tappedSuggestionIndex: 0) == .candidate(0),
               "R6: left of widened area belongs to first candidate")
    }

    // Rule 7: Waiting ✦ without answers cannot be widened.
    do {
        var model = KeyTaoCandidateAiRowModel(delayMs: 0)
        model.setGeometry(rowWidth: 400, candidatesNaturalWidth: 520, firstCandidateExtent: 80, answersNeededWidth: 0)
        model.onKeyPressed(newCode: "sj", nowMs: 100)
        model.setLoading(true)
        expect(!model.beginAreaDrag(atX: 380), "R7: waiting sparkle without answers rejects area drag")
        expectClose(model.currentLayout().width, 40, "R7: waiting sparkle width unchanged")
    }
}

func testSwipeGrowRandom10000Sequences() {
    var rng = SeededRng(state: 0x2027_0101_0359)
    let rowWidths: [CGFloat] = [320, 360, 390, 411, 430]
    let codes = ["s", "sj", "sjd", "nh", "zg", "wm"]

    for seq in 0..<10_000 {
        var model = KeyTaoCandidateAiRowModel(delayMs: 0)
        var nowMs: Int64 = 1000
        let rowWidth = rowWidths[rng.int(in: 0..<rowWidths.count)]
        var firstCandExtent: CGFloat = 0
        var candNatWidth: CGFloat = 0
        var answersNeeded: CGFloat = 0
        var code = codes[rng.int(in: 0..<codes.count)]

        func setupTyping(composing: Bool) {
            if !composing {
                model.endComposition()
                firstCandExtent = 0
                candNatWidth = 0
                return
            }
            let candCount = rng.int(in: 1..<10)
            let c0 = rng.cgFloat(in: 42...110)
            let gap: CGFloat = 6
            firstCandExtent = c0 + gap
            candNatWidth = firstCandExtent + CGFloat(candCount - 1) * rng.cgFloat(in: 42...72)
            answersNeeded = rng.cgFloat(in: 100...620)
            model.setGeometry(
                rowWidth: rowWidth,
                candidatesNaturalWidth: candNatWidth,
                hasCandidateRow: true,
                firstCandidateExtent: firstCandExtent,
                answersNeededWidth: answersNeeded
            )
            model.onKeyPressed(newCode: code, nowMs: nowMs)
            if rng.int(in: 0..<5) != 0 {
                let count = rng.int(in: 1..<6)
                model.onSuggestionsArrived(makeSuggestions(code, count: count), forCode: code, nowMs: nowMs)
            } else {
                model.setLoading(true)
            }
        }

        setupTyping(composing: true)

        for step in 0..<12 {
            nowMs += Int64(rng.int(in: 15..<200))
            let op = rng.int(in: 0..<10)
            switch op {
            case 0, 1, 2: // Full area swipe gesture (down -> move(s) -> up/cancel)
                let startX = rng.cgFloat(in: (rowWidth * 0.3)...rowWidth)
                if model.beginAreaDrag(atX: startX) {
                    let moves = rng.int(in: 1..<5)
                    for _ in 0..<moves {
                        _ = model.updateAreaDrag(toX: rng.cgFloat(in: -80...(rowWidth + 80)))
                        let mid = model.currentLayout()
                        expect(mid.width >= mid.collapsedWidth - 0.01 && mid.width <= mid.widestWidth + 0.01,
                               "seq \(seq) step \(step): mid-drag width out of bounds [\(mid.collapsedWidth), \(mid.widestWidth)]: \(mid.width)")
                    }
                    if rng.int(in: 0..<8) == 0 {
                        model.cancelAreaDrag()
                    } else {
                        _ = model.endAreaDrag(velocityX: rng.cgFloat(in: -1400...1400))
                    }
                    expect(!model.isDraggingArea, "seq \(seq) step \(step): stuck in isDraggingArea after release")
                }
            case 3: // Handle drag
                let startX = rng.cgFloat(in: (rowWidth * 0.3)...rowWidth)
                if model.beginHandleDrag(atX: startX) {
                    model.updateHandleDrag(toX: rng.cgFloat(in: 0...rowWidth))
                    _ = model.endHandleDrag(velocityX: rng.cgFloat(in: -900...900))
                    expect(!model.isDraggingHandle, "seq \(seq) step \(step): stuck in isDraggingHandle after release")
                }
            case 4: // Tap ✦
                _ = model.toggleHandle()
            case 5: // Candidate scroll
                _ = model.onCandidateScrollStarted()
            case 6: // New key / code
                code = codes[rng.int(in: 0..<codes.count)]
                setupTyping(composing: true)
            case 7: // Refresh same or new answers
                let same = rng.int(in: 0..<2) == 0
                let items = same && !model.visibleSuggestions.isEmpty
                    ? model.visibleSuggestions
                    : makeSuggestions(code + "x", count: rng.int(in: 1..<5))
                if !same {
                    answersNeeded = rng.cgFloat(in: 100...620)
                    model.setAnswersNeededWidth(answersNeeded)
                }
                model.syncEngineState(composing: true, code: code, postCommit: false, suggestions: items, loading: false, nowMs: nowMs)
            case 8: // Row hidden or commit
                if rng.int(in: 0..<2) == 0 {
                    model.onRowHidden()
                } else {
                    model.showAfterCommit(suggestions: makeSuggestions("后", count: 3), nowMs: nowMs)
                }
            default: // Begin/end interaction
                if model.isInteractingWithSuggestions {
                    model.endSuggestionInteraction(nowMs: nowMs)
                } else {
                    model.beginSuggestionInteraction()
                }
            }

            let layout = model.currentLayout()
            if layout.isVisible {
                expect(layout.width >= layout.collapsedWidth - 0.01 && layout.width <= layout.widestWidth + 0.01,
                       "seq \(seq) step \(step): width \(layout.width) outside [\(layout.collapsedWidth), \(layout.widestWidth)]")
                if layout.placement == .overlay || layout.placement == .freeRoom {
                    let reserve = min(firstCandExtent, rowWidth * KeyTaoCandidateAiRowModel.firstCandidateReserveMaxRatio)
                    let aiLeftX = rowWidth - layout.width
                    // First candidate (up to 30% reserve) must never be covered when open <= rowWidth - reserve.
                    if layout.openWidth <= rowWidth - reserve + 0.01 {
                        expect(aiLeftX >= reserve - 0.05,
                               "seq \(seq) step \(step): first candidate covered! aiLeftX=\(aiLeftX) < reserve=\(reserve) (row=\(rowWidth), w=\(layout.width), open=\(layout.openWidth), widest=\(layout.widestWidth))")
                    }
                }
            }
            expect(!model.isDraggingArea && !model.isDraggingHandle,
                   "seq \(seq) step \(step): never stuck dragging at step boundary")
        }
    }
}

func testSwipeGrowReviewFindingsMF5AndSmall7() {
    // MF5: Re-anchoring at a clamp edge must not snap the opposite direction on release.
    do {
        var model = KeyTaoCandidateAiRowModel(delayMs: 0)
        // row = 400, open = 200, reserve = 80, widest = 320 (room = 120), needed = 460 (maxScroll = 140).
        model.setGeometry(
            rowWidth: 400,
            candidatesNaturalWidth: 520,
            firstCandidateExtent: 80,
            answersNeededWidth: 460
        )
        model.onKeyPressed(newCode: "sj", nowMs: 100)
        model.onSuggestionsArrived(makeSuggestions("时间", count: 4), forCode: "sj", nowMs: 100)

        // Case A: Start at open, drag right +40 (clamped & re-anchored), then drag left -35 -> visibly widened to 235 -> must widen!
        expect(model.beginAreaDrag(atX: 300), "MF5-A: begin drag")
        _ = model.updateAreaDrag(toX: 340) // clamped at open, re-anchored at 340
        let (midW, midS) = model.updateAreaDrag(toX: 305) // moved left -35 from anchor, still +5 right of startX
        expectClose(midW, 235, "MF5-A: widened 35pt from anchor")
        expectClose(midS, 0, "MF5-A: scroll stays 0")
        _ = model.updateAreaDrag(toX: 307) // the finger trembles while it lifts
        let resA = model.endAreaDrag(velocityX: 0)
        expect(resA.targetWidened && abs(resA.width - 320) < 0.01,
               "MF5-A: release after leftward movement from clamp must glide to widest (got widened=\(resA.targetWidened), w=\(resA.width))")

        // Case B: Start at widest with scroll 100, drag left past maxScroll (clamped & re-anchored),
        // then drag right back to scroll 0 and width 280 while still left of startX -> must close to open!
        expect(model.beginAreaDrag(atX: 350, currentScrollX: 100, currentDisplayedWidth: 320), "MF5-B: begin drag")
        _ = model.updateAreaDrag(toX: 150) // -200 left: past maxScroll (140), clamped & re-anchored at 150
        let (midWB, midSB) = model.updateAreaDrag(toX: 330) // +180 right from anchor (140 scroll + 40 narrow -> width 280), still -20 left of startX!
        expectClose(midWB, 280, "MF5-B: narrowed to 280")
        expectClose(midSB, 0, "MF5-B: scroll back to 0")
        let resB = model.endAreaDrag(velocityX: 0)
        expect(!resB.targetWidened && abs(resB.width - 200) < 0.01,
               "MF5-B: release after rightward movement from maxScroll clamp must glide to open (got widened=\(resB.targetWidened), w=\(resB.width))")
    }

    // Small 7: 300ms grace window rejects area/handle drag, and freeRoom handle never collapses to 40pt.
    do {
        var model = KeyTaoCandidateAiRowModel(delayMs: 0)
        model.setGeometry(rowWidth: 400, candidatesNaturalWidth: 520, firstCandidateExtent: 80, answersNeededWidth: 460)
        model.onKeyPressed(newCode: "sj", nowMs: 1000)
        model.onSuggestionsArrived(makeSuggestions("时间", count: 4), forCode: "sj", nowMs: 1000)
        expect(model.isInGraceWindow(nowMs: 1150), "S7: overlay is in 300ms grace window")
        expect(!model.beginAreaDrag(atX: 320, nowMs: 1150), "S7: area drag rejected during 300ms grace window")
        expect(!model.beginHandleDrag(atX: 210, nowMs: 1150), "S7: handle drag rejected during 300ms grace window")
        expect(!model.isInGraceWindow(nowMs: 1300), "S7: grace window ends at 300ms")
        expect(model.beginAreaDrag(atX: 320, nowMs: 1300), "S7: area drag allowed after 300ms")
        model.cancelAreaDrag()

        // Free room: unwidened handle cannot collapse to 40pt; widened handle clamps to [open, widest].
        model.setGeometry(rowWidth: 400, candidatesNaturalWidth: 180, firstCandidateExtent: 80, answersNeededWidth: 420)
        expect(!model.toggleHandle(), "S7: unwidened freeRoom toggleHandle returns false")
        expect(!model.currentLayout().isCollapsed, "S7: unwidened freeRoom never collapses")
        expect(!model.beginHandleDrag(atX: 190), "S7: unwidened freeRoom rejects handle drag")
        expect(model.beginAreaDrag(atX: 350), "S7: widen freeRoom")
        _ = model.updateAreaDrag(toX: 250)
        _ = model.endAreaDrag(velocityX: 0)
        expect(model.currentLayout().isWidened, "S7: freeRoom widened")
        expect(model.beginHandleDrag(atX: 90), "S7: widened freeRoom allows handle drag")
        model.updateHandleDrag(toX: 380) // far right -> clamps at open (220), never collapsed (40)!
        expectClose(model.currentLayout().width, 220, "S7: freeRoom handle drag clamps at open, never collapses")
        expect(model.endHandleDrag(velocityX: 600), "S7: freeRoom handle flick right stays open")
        expect(!model.currentLayout().isCollapsed && !model.currentLayout().isWidened, "S7: freeRoom returns to open, not collapsed")
    }
}

testFreeRoomPlacement()
testOverlayPlacementAndScrollReachability()
testShrinkPersistsUntilCompositionEnds()
testHandleTapPullAndSnap()
testGraceWindow300ms()
testDelayStaleAndFingerLock()
testLoadingWaitingAndAfterCommitAndHeightInvariance()
testInputHabitsSourceTouchSwapAndForget()
testSeededRandomWalks()
testSwipeGrowRules1Through7()
testSwipeGrowRandom10000Sequences()
testSwipeGrowReviewFindingsMF5AndSmall7()

if failures == 0 {
    print("CandidateAiRowTests passed (including 250 seeded random walks)")
} else {
    fputs("CandidateAiRowTests failed with \(failures) failure(s)\n", stderr)
    exit(1)
}
