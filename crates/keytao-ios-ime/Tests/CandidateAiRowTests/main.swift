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

testFreeRoomPlacement()
testOverlayPlacementAndScrollReachability()
testShrinkPersistsUntilCompositionEnds()
testHandleTapPullAndSnap()
testGraceWindow300ms()
testDelayStaleAndFingerLock()
testLoadingWaitingAndAfterCommitAndHeightInvariance()
testInputHabitsSourceTouchSwapAndForget()
testSeededRandomWalks()

if failures == 0 {
    print("CandidateAiRowTests passed (including 250 seeded random walks)")
} else {
    fputs("CandidateAiRowTests failed with \(failures) failure(s)\n", stderr)
    exit(1)
}
