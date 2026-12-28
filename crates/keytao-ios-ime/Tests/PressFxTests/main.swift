import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        print("FAIL: \(message)")
        exit(1)
    }
}

let invalid = KeyTaoIOSPressFx(effect: "Scale", overlay: "glow", neighbors: "wave", duration: .nan)
expect(invalid.body == .sink && invalid.overlay == .none && invalid.neighbors == .none,
       "unknown effects fail closed")
expect(invalid.duration == 80 && KeyTaoIOSPressFx().duration == 80, "NaN and absent durations default to 80 ms")
expect(KeyTaoIOSPressFx(duration: -1).duration == 0 && KeyTaoIOSPressFx(duration: 201).duration == 200,
       "out-of-range durations are clamped")

let fx = KeyTaoIOSPressFx(effect: "ripple", overlay: "ring", neighbors: "avoid", duration: 200)
expect(fx.body == .ripple && fx.overlay == .ring && fx.neighbors == .avoid, "known effect names decode")
expect(KeyTaoIOSPressFx(duration: 60).lifetime(1.6) == 120, "short lifetimes hit the 120 ms floor")
expect(KeyTaoIOSPressFx().lifetime(2.5) == 200, "interior lifetime uses the factor")
expect(fx.lifetime(3) == 600 && KeyTaoIOSPressFx(duration: 0).lifetime(3) == 0,
       "lifetime reaches at most 600 ms and zero duration stays instant")

let slots = KeyTaoIOSPressSlots()
func press(_ key: Int, at time: TimeInterval) -> (acquired: Bool, evicted: Int?) {
    slots.acquire(keyIndex: key, fx: fx, origin: CGPoint(x: time, y: 2), now: time, pressCounter: key)
}

for key in 0..<4 {
    expect(press(key, at: 1 + Double(key) / 100).acquired, "first four keys get a body slot")
}
expect(!press(4, at: 1.04).acquired, "a fifth held key must fall back to plain sink")
slots.enqueueRelease(keyIndex: 2, time: 1.05)
slots.enqueueRelease(keyIndex: 1, time: 1.06)
let next = press(4, at: 1.07)
expect(next.acquired && next.evicted == 2 && slots.state(for: 2) == nil,
       "the oldest queued release is evicted before held keys or newer releases")
expect(slots.state(for: 0) != nil && slots.state(for: 3) != nil, "held keys survive eviction")

slots.enqueueRelease(keyIndex: 4, time: 1.08)
expect(press(4, at: 1.09).acquired, "an immediate re-press replaces the same slot")
slots.drainReleases()
expect(slots.state(for: 4)?.releaseTime == nil, "an old release cannot end a newer press")
expect(slots.state(for: 4)?.origin.x == 1.09, "re-press captures the new origin")

var queue = KeyTaoIOSPressReleaseQueue()
for key in 0..<10 {
    queue.append(keyIndex: key, time: Double(key))
}
for key in 2..<10 {
    expect(queue.popFirst()?.keyIndex == key, "the release queue retains the newest eight in FIFO order")
}
expect(queue.popFirst() == nil, "the ring is empty after eight pops")

slots.enqueueRelease(keyIndex: 0, time: 1.10)
for key in 10..<18 {
    slots.enqueueRelease(keyIndex: key, time: 1.11 + Double(key) / 100)
}
slots.drainReleases()
expect(slots.state(for: 0)?.releaseTime == 1.10 && slots.state(for: 3)?.releaseTime == nil,
       "a dropped release is reconciled without ending a held press")
expect(!slots.advance(now: 2, invalidate: { _ in }), "settled held slots and ended releases need no frames")
expect(slots.state(for: 0) == nil && slots.state(for: 1) == nil, "expired releases free their slots")

slots.clear()
for key in 0..<4 { _ = press(key, at: 2 + Double(key) / 100) }
slots.enqueueRelease(keyIndex: 2, time: 2.05)
slots.enqueueRelease(keyIndex: 1, time: 2.06)
for key in 10..<18 { slots.enqueueRelease(keyIndex: key, time: 2.07 + Double(key) / 100) }
expect(press(4, at: 2.25).evicted == 2, "the exact oldest release is replaced after ring overflow")
expect(press(1, at: 2.26).acquired && slots.state(for: 1)?.origin.x == 2.26,
       "re-press captures a new origin even after its release drops out of the ring")
slots.drainReleases()
expect(slots.state(for: 1)?.releaseTime == nil, "a displaced release cannot end a new press")

slots.clear()
let bounce = KeyTaoIOSPressFx(effect: "bounce", duration: 200)
_ = slots.acquire(keyIndex: 0, fx: bounce, origin: CGPoint(x: 0, y: 0), now: 3, pressCounter: 0)
slots.advance(now: 3.21, invalidate: { _ in })
expect(slots.state(for: 0)?.scale(horizontal: true) == 0.9, "bounce compresses fully while held")
slots.enqueueRelease(keyIndex: 0, time: 3.25)
slots.drainReleases()
slots.advance(now: 3.37, invalidate: { _ in })
expect((slots.state(for: 0)?.scale(horizontal: true) ?? 1) > 1, "bounce overshoots on release")

var bursts = KeyTaoIOSOverlayBursts()
let confetti = KeyTaoIOSPressFx(overlay: "confetti", duration: 200)
func addBurst(_ fx: KeyTaoIOSPressFx, at now: TimeInterval) -> KeyTaoIOSOverlayBursts.Insertion {
    bursts.insert(fx, now: now)!
}
let first = addBurst(confetti, at: 4).burst
for index in 1..<6 { _ = addBurst(confetti, at: 4 + Double(index) / 100) }
expect(bursts.count == 6 && bursts.primitiveCount == 72, "six confetti bursts fill the primitive budget")
let seventh = addBurst(confetti, at: 4.06)
expect(seventh.evicted?.id == first.id && bursts.count == 6 && bursts.primitiveCount == 72,
       "the seventh burst evicts the oldest, keeping both caps")

bursts.clear()
let wave = KeyTaoIOSPressFx(overlay: "wave", duration: 200)
let oldWave = addBurst(wave, at: 5).burst
_ = addBurst(confetti, at: 5.01)
let newWave = addBurst(wave, at: 5.02)
expect(newWave.evicted?.id == oldWave.id && bursts.count == 2 && bursts.primitiveCount == 13,
       "a wave replaces the old wave and leaves other bursts live")
let afterExpiry = addBurst(wave, at: 6)
expect(afterExpiry.evicted == nil && bursts.count == 1, "expired bursts do not count against either cap")

var pool = KeyTaoIOSOverlayLayerSlots()
for index in 0..<80 {
    expect(pool.acquire(kind: .shape, burstID: 1, expiry: 8, now: 7) == index, "pool allocates up to 80 slots")
}
expect(pool.acquire(kind: .shape, burstID: 2, expiry: 9, now: 7) == nil, "pool has a hard cap of 80 slots")
expect(pool.acquire(kind: .text, burstID: 2, expiry: 9, now: 8) == 0, "an expired slot can be reused across layer kinds")
var releasedLayers = 0
pool.release(burstID: 1) { _ in releasedLayers += 1 }
expect(releasedLayers == 79, "eviction releases only the corresponding burst's layers")

func close(_ actual: CGFloat, _ expected: CGFloat) -> Bool {
    abs(actual - expected) < 0.000_001
}

var neighbors = KeyTaoIOSNeighborTimelines()
let rectOrigin = CGPoint(x: -60, y: -50)
let source = CGRect(origin: rectOrigin, size: CGSize(width: 100, height: 100))
let keyboard = CGRect(origin: rectOrigin, size: CGSize(width: 180, height: 100))
let origin = CGPoint(x: -10, y: 0)
let center = CGPoint(x: 0, y: 0)
let avoid = KeyTaoIOSPressFx(neighbors: "avoid", duration: 40)
for key in 0..<3 {
    neighbors.start(avoid, keyIndex: key, origin: origin, keyRect: source, keyboardRect: keyboard, now: 10)
}
expect(neighbors.near.map(\.sourceKey) == [1, 2], "near motion retains only the most recent two pulses")
let pushes = neighbors.near.compactMap { $0.target(at: center) }
expect(pushes.count == 2 && close(pushes[0].duration, 0.10) && close(pushes[0].peakTime - 10, 0.06),
       "avoid uses a 60 ms outward floor plus the original duration to return")
expect(close(KeyTaoIOSNeighborTimelines.transform(for: pushes, at: 10.06).x, 7),
       "the combined avoid displacement is clamped to seven points")
expect(close(pushes[0].sample(at: 10.03).x, 7 * (1 - 10 / 210.0) * 0.875), "avoid uses cubic ease-out")
expect(close(pushes[0].sample(at: 10.08).x, 7 * (1 - 10 / 210.0) * 0.125), "avoid uses cubic ease-out to return")
expect(neighbors.near[0].target(at: CGPoint(x: 201, y: 0)) == nil, "avoid excludes keys outside its radius")

neighbors.clearSnapshots()
let shrink = KeyTaoIOSPressFx(neighbors: "shrink", duration: 90)
for key in 0..<2 {
    neighbors.start(shrink, keyIndex: key, origin: origin, keyRect: source, keyboardRect: keyboard, now: 11)
}
let shrinks = neighbors.near.compactMap { $0.target(at: center) }
expect(close(shrinks[0].sample(at: 11.09).scale, 1 - 0.12 * (1 - 10 / 210.0)),
       "a single shrink follows the linear distance falloff")
expect(close(KeyTaoIOSNeighborTimelines.transform(for: shrinks, at: 11.09).scale, 0.88),
       "two overlapping shrink effects stay at or above 0.88")

let waveColor = KeyTaoIOSPressFx.Color(red: 0, green: 0, blue: 0, alpha: 1)
let shortWave = KeyTaoIOSPressFx(overlay: "wave", duration: 20, color: waveColor)
let longWave = KeyTaoIOSPressFx(overlay: "wave", duration: 200, color: waveColor)
neighbors.start(shortWave, keyIndex: 0, origin: origin, keyRect: source, keyboardRect: keyboard, now: 11)
let originalWave = neighbors.wave!
let shortDip = originalWave.target(at: center)!
expect(shortDip.beginTime == 11 && close(shortDip.duration, 0.18)
       && close(shortDip.sample(at: 11.045).scale, 1 - KeyTaoIOSPressFx.ease(0.5) * 0.06)
       && close(shortDip.sample(at: 11.09).scale, 0.94),
       "a wave with D below 60 ms has no negative delay and still takes 90 ms out and back")
expect(close(KeyTaoIOSNeighborTimelines.transform(for: shrinks + [shortDip], at: 11.09).scale, 0.88),
       "the final scale floor includes wave dips")
neighbors.start(longWave, keyIndex: 1, origin: origin, keyRect: source, keyboardRect: keyboard, now: 11.01)
let longDip = neighbors.wave!.target(at: center)!
expect(neighbors.wave?.sourceKey == 1 && neighbors.wave?.id != originalWave.id && neighbors.near.count == 2,
       "a new dip replaces the previous wave without displacing nearby shrink pulses")
let proportion = 10 / hypot(130.0, 50.0)
expect(close(longDip.beginTime - 11.01, 0.42 * proportion), "wave delay is proportional to the farthest keyboard corner")

let domino = KeyTaoIOSPressFx(neighbors: "domino", duration: 20)
neighbors.start(domino, keyIndex: 0, origin: origin, keyRect: source, keyboardRect: keyboard, now: 11.02)
let originalDomino = neighbors.domino
neighbors.start(domino, keyIndex: 1, origin: origin, keyRect: source, keyboardRect: keyboard, now: 11.03)
let bob = neighbors.domino!.target(at: center)!
expect(neighbors.domino?.sourceKey == 1 && neighbors.domino?.id != originalDomino?.id && neighbors.wave != nil,
       "a domino replaces only the previous domino")
expect(close(bob.beginTime - 11.03, 0.096 * proportion) && close(bob.duration, 0.064)
       && close(bob.peakTime - bob.beginTime, 0.064 * 0.4) && close(bob.sample(at: bob.peakTime).y, -6),
       "domino uses a 160 ms lifetime floor with a 40 percent bob peaking at minus six points")

let shake = KeyTaoIOSPressFx(neighbors: "shake", duration: 80)
neighbors.start(shake, keyIndex: 0, origin: origin, keyRect: source, keyboardRect: keyboard, now: 12, allowsSnapshots: false)
let originalShake = neighbors.shake
neighbors.start(shake, keyIndex: 1, origin: origin, keyRect: source, keyboardRect: keyboard, now: 12.01, allowsSnapshots: false)
expect(neighbors.shake?.started == 12.01 && neighbors.shake?.id != originalShake?.id
       && neighbors.shake?.duration == 0.18 && KeyTaoIOSNeighborTimelines.shakeOffsets == [0, -4, 4, -3, 2, 0],
       "shake restarts at the latest press with one fixed sequence and a duration floor")
neighbors.start(KeyTaoIOSPressFx(neighbors: "shake", duration: 0), keyIndex: 0, origin: origin,
                keyRect: source, keyboardRect: keyboard, now: 12.02)
expect(neighbors.shake?.started == 12.01, "zero duration does not restart shake")
neighbors.start(shake, keyIndex: 0, origin: origin, keyRect: source, keyboardRect: keyboard, now: 12.03,
                allowsShake: false)
expect(neighbors.shake?.started == 12.01, "slide retarget does not restart shake")
neighbors.clearSnapshots()
expect(neighbors.near.isEmpty && neighbors.wave == nil && neighbors.domino == nil && neighbors.shake != nil, "snapshot teardown leaves shake live")
neighbors.prune(now: 13)
expect(neighbors.shake == nil, "the finished shake leaves no live timeline")

var budget = KeyTaoIOSSnapshotBudget()
expect(KeyTaoIOSSnapshotBudget.byteLimit == 4 * 1_024 * 1_024, "snapshot cap is four MiB")
for _ in 0..<8 { expect(budget.reserve(bytes: 100), "the first eight renders fit in a tick") }
expect(!budget.reserve(bytes: 100) && budget.bytes == 800, "a ninth render cannot charge the budget in the same tick")
budget.beginTick()
expect(budget.reserve(bytes: KeyTaoIOSSnapshotBudget.byteLimit - 800), "budget allows exactly the four MiB cap")
expect(!budget.reserve(bytes: 1), "a new tick does not reset the session's live bytes")
budget.release(bytes: 100)
expect(budget.reserve(bytes: 100), "dropping an image frees its part of the byte budget")
expect(!budget.reserve(bytes: Int.max), "oversized reservations cannot overflow the budget")

func pads(_ layers: [(dx: CGFloat, dy: CGFloat, blur: CGFloat)], growth: CGFloat = 0,
          width: CGFloat, height: CGFloat) -> Bool {
    let padding = keyShadowPadding(layers, growth: growth)
    return padding.width == width && padding.height == height
}
expect(pads([], width: 6, height: 5), "keys without shadows keep the minimum padding")
expect(pads([(dx: 0, dy: 2, blur: 4)], width: 6, height: 7), "a legacy shadow keeps its padding")
expect(pads([(dx: 0, dy: 1, blur: 2), (dx: 0, dy: 3, blur: 6)], growth: 6, width: 13, height: 16),
       "lift padding adds the largest blur, the largest offset and the growth")
expect(pads([(dx: -2, dy: -2, blur: 4), (dx: 2, dy: 2, blur: 4)], width: 7, height: 7),
       "a highlight and a shadow pad by blur plus offset on both axes")
expect(pads([(dx: 4, dy: 0, blur: 0), (dx: 0, dy: 0, blur: 8)], width: 13, height: 9),
       "blur and offset from different layers both count")
expect(pads([(dx: -4, dy: 0, blur: 4)], width: 9, height: 5), "a negative-only offset pads by its magnitude")

// key has no highlightColor, keyTypes.function sets {highlightOffsetY: -4, highlightBlur: 8} and
// keyStates.selected sets only {highlightColor: #FFFFFF}: an active function key draws the highlight.
let litFunctionKey = keyShadowPadding(styles: [
    KeyShadowGeometry(), KeyShadowGeometry(highlightOffsetY: -4, highlightBlur: 8), KeyShadowGeometry(),
])
expect(litFunctionKey.width == 9 && litFunctionKey.height == 13,
       "highlight extents pad without their colour (got \(litFunctionKey))")
let reclampedPadding = keyShadowPadding(styles: [
    KeyShadowGeometry(shadowOffsetX: -9, highlightOffsetX: .nan, highlightOffsetY: 9, highlightBlur: 20),
])
expect(reclampedPadding.width == 13 && reclampedPadding.height == 13, "the fold re-clamps like the renderer")
let liftPadding = keyShadowPadding(styles: [KeyShadowGeometry(shadowOffsetY: 1, shadowBlur: 2, body: .lift)])
expect(liftPadding.width == 13 && liftPadding.height == 16, "lift adds its layer and the growth")
let glowPadding = keyShadowPadding(styles: [KeyShadowGeometry(), KeyShadowGeometry(body: .glow)])
expect(glowPadding.width == 15 && glowPadding.height == 15, "glow pads its blur without a colour")

func pressFrame(_ effect: String, released: Bool = false) -> KeyTaoIOSPressFrame {
    let slots = KeyTaoIOSPressSlots()
    _ = slots.acquire(keyIndex: 0, fx: KeyTaoIOSPressFx(effect: effect, color: waveColor), origin: CGPoint(x: 0, y: 0),
                      now: 20, pressCounter: 0)
    slots.advance(now: 20.04) { _ in }
    if released {
        slots.enqueueRelease(keyIndex: 0, time: 20.05)
        slots.drainReleases()
    }
    return slots.state(for: 0)!
}
for effect in ["sink", "scale", "none"] {
    expect(!pressFrame(effect).showsHighlight, "a held \(effect) key swaps its fill and hides the highlight")
    expect(pressFrame(effect, released: true).showsHighlight, "a released \(effect) key shows the highlight again")
}
for effect in ["lift", "glow", "bounce", "jelly", "flash", "ripple", "outline", "labelPop", "colorCycle"] {
    let frame = pressFrame(effect)
    expect(frame.showsHighlight, "a held \(effect) key keeps its fill and its highlight")
}
expect(pressFrame("lift").progress > 0 && pressFrame("glow").progress > 0,
       "lift and glow keep the highlight while their progress is above zero")

// Hard-shadow sink (spec 373): shadowBlur == 0 && shadowOffsetY > 0 -> sink by max(1, shadowOffsetY) and hide shadow.
expect(close(KeyTaoIOSPressFx.sinkDepth(shadowBlur: 0, shadowOffsetY: 4), 4), "hard shadow sinks by shadowOffsetY")
expect(close(KeyTaoIOSPressFx.sinkDepth(shadowBlur: 0, shadowOffsetY: 0.5), 1), "small hard shadow sinks by at least 1")
expect(close(KeyTaoIOSPressFx.sinkDepth(shadowBlur: 4, shadowOffsetY: 4), 1), "blurred shadow keeps 1 pt sink")
expect(close(KeyTaoIOSPressFx.sinkDepth(shadowBlur: 0, shadowOffsetY: 0), 1), "zero shadow keeps 1 pt sink")

let midHard = KeyTaoIOSPressFx.hardShadowSink(offsetX: 2, offsetY: 4, blur: 0, sinkAmount: 0.5)
expect(midHard.visible && close(midHard.offsetX, 1) && close(midHard.offsetY, 2), "halfway hard sink halves shadow offset")
let fullHard = KeyTaoIOSPressFx.hardShadowSink(offsetX: 2, offsetY: 4, blur: 0, sinkAmount: 1.0)
expect(!fullHard.visible && close(fullHard.offsetX, 0) && close(fullHard.offsetY, 0), "full hard sink hides shadow")
let softSink = KeyTaoIOSPressFx.hardShadowSink(offsetX: 0, offsetY: 4, blur: 6, sinkAmount: 1.0)
expect(softSink.visible && close(softSink.offsetY, 4), "blurred shadow stays intact during sink")

let sinkState = pressFrame("sink")
expect(close(sinkState.offsetY(shadowBlur: 0, shadowOffsetY: 4), 4 * sinkState.progress),
       "sink frame moves down by 4 * progress for hard shadow")
expect(close(sinkState.offsetY(shadowBlur: 6, shadowOffsetY: 4), sinkState.progress),
       "sink frame moves down by 1 * progress for blurred shadow")
let hardSinkPad = keyShadowPadding(styles: [
    KeyShadowGeometry(shadowOffsetY: 4, shadowBlur: 0, highlightOffsetY: 3, highlightBlur: 0, body: .sink),
])
expect(hardSinkPad.height == 8, "hard sink padding covers sunken key plus downward release highlight (got \(hardSinkPad))")

print("Press FX parsing, body and overlay caps, neighbor timing and clamps, shake replacement, snapshot budget, shadow padding and highlight rule passed")
