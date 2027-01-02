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

// MARK: - Twelve New Key Effects (377): Parsing, Limits, and Dart-Verified Geometry

func closeColor(_ a: KeyTaoIOSPressFx.Color, _ b: KeyTaoIOSPressFx.Color, tol: CGFloat = 0.000_05) -> Bool {
    abs(a.red - b.red) < tol && abs(a.green - b.green) < tol && abs(a.blue - b.blue) < tol && abs(a.alpha - b.alpha) < tol
}

func closePoint(_ a: CGPoint, _ b: CGPoint, tol: CGFloat = 0.000_1) -> Bool {
    abs(a.x - b.x) < tol && abs(a.y - b.y) < tol
}

func closeVal(_ a: CGFloat, _ b: CGFloat, tol: CGFloat = 0.000_1) -> Bool {
    abs(a - b) < tol
}

// 1. Decode all 12 new values.
for bodyName in ["shine", "swing"] {
    expect(KeyTaoIOSPressFx(effect: bodyName).body.rawValue == bodyName, "new body \(bodyName) decodes")
}
for overlayName in ["firework", "snow", "petals", "hearts", "coins", "lanterns", "bolt", "pixels"] {
    let parsed = KeyTaoIOSPressFx(overlay: overlayName)
    expect(parsed.overlay.rawValue == overlayName && parsed.overlay.isCanvasDrawn, "new overlay \(overlayName) decodes as canvas")
}
for neighborName in ["lightWave", "rainbowWave"] {
    let parsed = KeyTaoIOSPressFx(neighbors: neighborName)
    expect(parsed.neighbors.rawValue == neighborName && parsed.neighbors.isLightWave, "new neighbor \(neighborName) decodes as lightWave")
}
expect(KeyTaoIOSPressFx(effect: "Shine", overlay: "Firework", neighbors: "LightWave").body == .sink,
       "case-mismatched new effect names fail closed")

// Flight and light-wave duration clamps.
expect(KeyTaoIOSPressFx(duration: 0).flight == 0 && KeyTaoIOSPressFx(duration: 0).lightWaveDuration == 0,
       "duration 0 keeps flight and lightWave static")
expect(KeyTaoIOSPressFx(duration: 60).flight == 480 && KeyTaoIOSPressFx(duration: 200).flight == 900,
       "flight clamps between 480 and 900 ms")
expect(KeyTaoIOSPressFx(duration: 60).lightWaveDuration == 400 && KeyTaoIOSPressFx(duration: 200).lightWaveDuration == 900,
       "lightWaveDuration clamps between 400 and 900 ms")

// Highlight & shadow padding & body slot cap for shine and swing.
for effect in ["shine", "swing"] {
    expect(pressFrame(effect).showsHighlight, "a held \(effect) key keeps its fill and highlight")
}
let swingPad = keyShadowPadding(styles: [KeyShadowGeometry(body: .swing)])
expect(swingPad.height >= 13, "swing shadow padding accommodates wide rotated keys (got \(swingPad))")

// Shared overlay cap (6 groups / 72 primitives) across new overlays.
bursts.clear()
let fireworkFx = KeyTaoIOSPressFx(overlay: "firework", duration: 180)
let lanternFx = KeyTaoIOSPressFx(overlay: "lanterns", duration: 180)
let pixelFx = KeyTaoIOSPressFx(overlay: "pixels", duration: 180)
let firstNew = addBurst(fireworkFx, at: 30).burst
_ = addBurst(lanternFx, at: 30.01)
_ = addBurst(pixelFx, at: 30.02)
_ = addBurst(fireworkFx, at: 30.03)
_ = addBurst(lanternFx, at: 30.04)
_ = addBurst(pixelFx, at: 30.05)
expect(bursts.count == 6 && bursts.primitiveCount == 72, "six 12-primitive new bursts fill the 6/72 cap")
let seventhNew = addBurst(fireworkFx, at: 30.06)
expect(seventhNew.evicted?.id == firstNew.id && bursts.count == 6 && bursts.primitiveCount == 72,
       "seventh new overlay evicts the oldest burst while keeping the 6/72 cap")
expect(bursts.insert(KeyTaoIOSPressFx(overlay: "firework", duration: 0), now: 30.07) == nil,
       "duration 0 inserts no new overlay burst")

// Light wave cap (at most 2 active waves).
let dartColor = KeyTaoIOSPressFx.Color(red: 222.0 / 255, green: 123.0 / 255, blue: 42.0 / 255, alpha: 1)
let lwBounds = CGRect(origin: CGPoint(x: 0, y: 0), size: CGSize(width: 390, height: 260))
let lwOrigin = CGPoint(x: 120, y: 90)
let lwKey = KeyTaoIOSLightWaves.KeyCap(
    rect: CGRect(origin: CGPoint(x: 200, y: 140), size: CGSize(width: 40, height: 50)),
    cornerRadius: 10
)
var lightWaves = KeyTaoIOSLightWaves()
let lwFx = KeyTaoIOSPressFx(neighbors: "lightWave", duration: 180, color: dartColor)
let rwFx = KeyTaoIOSPressFx(neighbors: "rainbowWave", duration: 180, color: dartColor)
let w1 = lightWaves.start(lwFx, origin: lwOrigin, keyboardBounds: lwBounds, keys: [lwKey], seed: 1, now: 40)!
let w2 = lightWaves.start(rwFx, origin: lwOrigin, keyboardBounds: lwBounds, keys: [lwKey], seed: 2, now: 40.05)!
expect(lightWaves.count == 2, "up to two light waves run together")
let w3 = lightWaves.start(rwFx, origin: lwOrigin, keyboardBounds: lwBounds, keys: [lwKey], seed: 3, now: 40.10)!
expect(lightWaves.count == 2 && lightWaves.active.map(\.id) == [w2.id, w3.id] && w1.id != w2.id,
       "a third light wave evicts the oldest")
expect(lightWaves.start(KeyTaoIOSPressFx(neighbors: "lightWave", duration: 0, color: dartColor),
                        origin: lwOrigin, keyboardBounds: lwBounds, keys: [lwKey], seed: 4, now: 40.11) == nil,
       "duration 0 starts no light wave")
expect(lightWaves.start(KeyTaoIOSPressFx(neighbors: "lightWave", duration: 180, color: nil),
                        origin: lwOrigin, keyboardBounds: lwBounds, keys: [lwKey], seed: 4, now: 40.11) == nil,
       "absent color starts no light wave")
lightWaves.prune(now: 42.0)
expect(lightWaves.isEmpty, "expired light waves prune cleanly")

// Exact Dart-verified geometry & colors (reference values from `dart run` of `press_fx_preview.dart`,
// base color #DE7B2A, duration=180 ms, seed=3, origin=(120, 90)).

// 1. shine (dur=468ms, age=117ms -> t=0.25)
do {
    let shineSlots = KeyTaoIOSPressSlots()
    let shineFx = KeyTaoIOSPressFx(effect: "shine", duration: 180, color: dartColor)
    _ = shineSlots.acquire(keyIndex: 0, fx: shineFx, origin: lwOrigin, now: 50, pressCounter: 3)
    expect(shineSlots.advance(now: 50.117, invalidate: { _ in }), "shine is active at 117 ms")
    let g = shineSlots.state(for: 0)!.shineGeometry(in: CGSize(width: 40, height: 50))!
    expect(closeVal(g.band, 18.0) && closeVal(g.centerX, 40.129719) && closeVal(g.skewX, -0.35) && closeVal(g.peakAlpha, 0.75),
           "shine geometry matches Dart at t=0.25 (got band=\(g.band), x=\(g.centerX))")
    let narrow = shineSlots.state(for: 0)!.shineGeometry(in: CGSize(width: 20, height: 50))!
    expect(closeVal(narrow.band, 14.0), "shine band respects 14 pt floor")
    expect(!shineSlots.advance(now: 50.470, invalidate: { _ in }), "shine stops advancing after 468 ms")
    expect(shineSlots.state(for: 0)?.shineGeometry(in: CGSize(width: 40, height: 50)) == nil, "completed shine draws nothing")
}

// 2. swing (dur=480ms, keyframes [0, -6, 5, -3, 1.5, 0])
do {
    let swingSlots = KeyTaoIOSPressSlots()
    let swingFx = KeyTaoIOSPressFx(effect: "swing", duration: 180, color: dartColor)
    _ = swingSlots.acquire(keyIndex: 0, fx: swingFx, origin: lwOrigin, now: 60, pressCounter: 3)
    let checks: [(Double, CGFloat, CGFloat)] = [
        (0.096, -6.0, -0.104720),
        (0.144, -0.5, -0.008727),
        (0.288, -3.0, -0.052360),
        (0.384, 1.5, 0.026180),
    ]
    for (age, deg, rad) in checks {
        expect(swingSlots.advance(now: 60 + age, invalidate: { _ in }), "swing active at \(age)s")
        let frame = swingSlots.state(for: 0)!
        expect(frame.drawOnTop, "active swing draws on top")
        expect(closeVal(frame.turnDegrees, deg) && closeVal(frame.turnRadians(width: 40), rad),
               "swing turn matches Dart at \(age)s (got \(frame.turnDegrees) deg)")
        expect(abs(225 * sin(frame.turnRadians(width: 450))) <= 12.1, "a wide key stays inside the redrawn area")
    }
    expect(!swingSlots.advance(now: 60.481, invalidate: { _ in }), "swing stops after 480 ms")
    expect(swingSlots.state(for: 0)?.turnDegrees == 0, "completed swing returns to 0 deg")
}

// 3. firework (ascent age=108ms, burst age=540ms, upper-edge apex clamp)
do {
    var ascent: [KeyTaoIOSCanvasOverlaySampler.FireworkLine] = []
    KeyTaoIOSCanvasOverlaySampler.forEachFireworkLine(
        origin: lwOrigin, color: dartColor, seed: 3, ageMs: 108, durationMs: 900
    ) { ascent.append($0) }
    expect(ascent.count == 1
           && closePoint(ascent[0].end, CGPoint(x: 120, y: 38.821752))
           && closePoint(ascent[0].start, CGPoint(x: 120, y: 42.553318))
           && closeVal(ascent[0].width, 2.4)
           && closeColor(ascent[0].color, KeyTaoIOSPressFx.Color(red: 0.922353, green: 0.689412, blue: 0.498824, alpha: 1)),
           "firework ascent matches Dart")

    var rays: [KeyTaoIOSCanvasOverlaySampler.FireworkLine] = []
    KeyTaoIOSCanvasOverlaySampler.forEachFireworkLine(
        origin: lwOrigin, color: dartColor, seed: 3, ageMs: 540, durationMs: 900
    ) { rays.append($0) }
    expect(rays.count == 12, "firework burst emits 12 rays")
    expect(closePoint(rays[0].start, CGPoint(x: 140.093435, y: 43.333459))
           && closePoint(rays[0].end, CGPoint(x: 159.970811, y: 48.082067))
           && closeVal(rays[0].width, 1.972973)
           && closeColor(rays[0].color, KeyTaoIOSPressFx.Color(red: 0.870588, green: 0.482353, blue: 0.164706, alpha: 0.788897)),
           "firework ray 0 matches Dart")
    expect(closePoint(rays[1].start, CGPoint(x: 133.818779, y: 48.505346))
           && closePoint(rays[1].end, CGPoint(x: 147.488970, y: 58.370229))
           && closeColor(rays[1].color, KeyTaoIOSPressFx.Color(red: 0.935294, green: 0.741176, blue: 0.582353, alpha: 0.788897)),
           "firework ray 1 matches Dart")
    expect(closePoint(rays[2].start, CGPoint(x: 124.672804, y: 60.996061))
           && closePoint(rays[2].end, CGPoint(x: 129.295362, y: 83.217350))
           && closeColor(rays[2].color, KeyTaoIOSPressFx.Color(red: 0.788235, green: 0.883529, blue: 0.248235, alpha: 0.788897)),
           "firework ray 2 matches Dart")

    var clamped: [KeyTaoIOSCanvasOverlaySampler.FireworkLine] = []
    KeyTaoIOSCanvasOverlaySampler.forEachFireworkLine(
        origin: CGPoint(x: 120, y: 40), color: dartColor, seed: 3, ageMs: 233, durationMs: 900
    ) { clamped.append($0) }
    expect(clamped.count == 1 && clamped[0].end.y >= 18.0 - 0.001, "firework apex clamps at y=18")
}

// 4. snow (age=360ms)
do {
    var flakes: [KeyTaoIOSCanvasOverlaySampler.SnowFlake] = []
    KeyTaoIOSCanvasOverlaySampler.forEachSnowFlake(
        origin: lwOrigin, color: dartColor, seed: 3, ageMs: 360, durationMs: 900
    ) { flakes.append($0) }
    expect(flakes.map(\.index) == [0, 1, 2, 3, 4, 5, 6, 7], "snow active indices match Dart")
    expect(closePoint(flakes[0].position, CGPoint(x: 74.916934, y: 100.695385))
           && closeVal(flakes[0].size, 9.06) && closeVal(flakes[0].rotation, 2.843329)
           && closeVal(flakes[0].color.alpha, 0.961538) && closeVal(flakes[0].lineWidth, 0.165563),
           "snow flake 0 matches Dart")
    expect(closePoint(flakes[2].position, CGPoint(x: 104.586705, y: 68.913846))
           && closeVal(flakes[2].size, 10.81) && closeVal(flakes[2].rotation, 3.043465)
           && closeVal(flakes[2].color.alpha, 0.769231) && closeVal(flakes[2].lineWidth, 0.138760),
           "snow flake 2 matches Dart")
}

// 5. petals (age=450ms)
do {
    var petals: [KeyTaoIOSCanvasOverlaySampler.Petal] = []
    KeyTaoIOSCanvasOverlaySampler.forEachPetal(
        origin: lwOrigin, color: dartColor, seed: 3, ageMs: 450, durationMs: 900
    ) { petals.append($0) }
    expect(petals.count == 8, "petals emits 8 petals")
    expect(closePoint(petals[0].position, CGPoint(x: 164.970538, y: 118.597588))
           && closeVal(petals[0].scaleX, 3.87) && closeVal(petals[0].scaleY, 12.9)
           && closeVal(petals[0].rotation, 5.509734)
           && closeColor(petals[0].color, KeyTaoIOSPressFx.Color(red: 0.870588, green: 0.482353, blue: 0.164706, alpha: 1)),
           "petal 0 (flip floor) matches Dart")
    expect(closePoint(petals[1].position, CGPoint(x: 148.142460, y: 119.226832))
           && closeVal(petals[1].scaleX, 5.840512) && closeVal(petals[1].scaleY, 10.9)
           && closeVal(petals[1].rotation, 3.122124)
           && closeColor(petals[1].color, KeyTaoIOSPressFx.Color(red: 0.915882, green: 0.663529, blue: 0.457059, alpha: 1)),
           "petal 1 matches Dart")
    expect(closePoint(petals[2].position, CGPoint(x: 112.218696, y: 137.844737))
           && closeVal(petals[2].scaleX, -13.705452) && closeVal(petals[2].scaleY, 14.15)
           && closeVal(petals[2].rotation, 7.017699)
           && closeColor(petals[2].color, KeyTaoIOSPressFx.Color(red: 0.890000, green: 0.560000, blue: 0.290000, alpha: 1)),
           "petal 2 (negative flip) matches Dart")
    expect(closePoint(petals[3].position, CGPoint(x: 117.639229, y: 114.729640))
           && closeVal(petals[3].scaleX, -9.263245) && closeVal(petals[3].scaleY, 11.45)
           && closeVal(petals[3].rotation, 1.614159),
           "petal 3 matches Dart")
}

// 6. hearts (age=300ms)
do {
    var hearts: [KeyTaoIOSCanvasOverlaySampler.Heart] = []
    KeyTaoIOSCanvasOverlaySampler.forEachHeart(
        origin: lwOrigin, color: dartColor, seed: 3, ageMs: 300, durationMs: 900
    ) { hearts.append($0) }
    expect(hearts.map(\.index) == [0, 1, 2, 3, 4, 5], "hearts active indices match Dart")
    expect(closePoint(hearts[0].position, CGPoint(x: 87.902500, y: 33.529956))
           && closeVal(hearts[0].size, 15.64) && closeVal(hearts[0].rotation, 0.136)
           && closeColor(hearts[0].color, KeyTaoIOSPressFx.Color(red: 0.870588, green: 0.482353, blue: 0.164706, alpha: 1)),
           "heart 0 matches Dart")
    expect(closePoint(hearts[1].position, CGPoint(x: 94.754483, y: 45.648684))
           && closeVal(hearts[1].size, 12.44) && closeVal(hearts[1].rotation, -0.168)
           && closeColor(hearts[1].color, KeyTaoIOSPressFx.Color(red: 0.909412, green: 0.637647, blue: 0.415294, alpha: 1)),
           "heart 1 matches Dart")
    expect(closePoint(hearts[5].position, CGPoint(x: 154.910245, y: 60.066241))
           && closeVal(hearts[5].size, 13.417780) && closeVal(hearts[5].rotation, -0.112),
           "heart 5 (pop-in scale) matches Dart")
}

// 7. coins (age=360ms and age=675ms)
do {
    var coins360: [KeyTaoIOSCanvasOverlaySampler.Coin] = []
    KeyTaoIOSCanvasOverlaySampler.forEachCoin(
        origin: lwOrigin, color: dartColor, seed: 3, ageMs: 360, durationMs: 900
    ) { coins360.append($0) }
    expect(coins360.count == 5, "coins emits 5 coins")
    expect(closePoint(coins360[0].position, CGPoint(x: 60.402402, y: 39.9))
           && closeVal(coins360[0].scaleX, 7.325679) && closeVal(coins360[0].scaleY, 19.9)
           && closeVal(coins360[0].rotation, 0.119)
           && closeColor(coins360[0].color, KeyTaoIOSPressFx.Color(red: 0.870588, green: 0.482353, blue: 0.164706, alpha: 1)),
           "coin 0 at 360 ms matches Dart")
    expect(closePoint(coins360[2].position, CGPoint(x: 125.551610, y: 32.7))
           && closeVal(coins360[2].scaleX, 20.114845) && closeVal(coins360[2].scaleY, 21.15)
           && closeVal(coins360[2].rotation, 0.287),
           "coin 2 at 360 ms matches Dart")

    var coins675: [KeyTaoIOSCanvasOverlaySampler.Coin] = []
    KeyTaoIOSCanvasOverlaySampler.forEachCoin(
        origin: lwOrigin, color: dartColor, seed: 3, ageMs: 675, durationMs: 900
    ) { coins675.append($0) }
    expect(closePoint(coins675[0].position, CGPoint(x: 58.380140, y: 78.257812))
           && closeVal(coins675[0].scaleX, 13.622487)
           && closeColor(coins675[0].color, KeyTaoIOSPressFx.Color(red: 0.902941, green: 0.611765, blue: 0.373529, alpha: 0.714286)),
           "coin 0 at 675 ms (flip > 0 glint + fade) matches Dart")
    expect(closePoint(coins675[2].position, CGPoint(x: 125.739987, y: 76.570312))
           && closeVal(coins675[2].scaleX, 16.296355),
           "coin 2 at 675 ms matches Dart")
}

// 8. lanterns (age=450ms)
do {
    var lanterns: [KeyTaoIOSCanvasOverlaySampler.Lantern] = []
    KeyTaoIOSCanvasOverlaySampler.forEachLantern(
        origin: lwOrigin, color: dartColor, seed: 3, ageMs: 450, durationMs: 900
    ) { lanterns.append($0) }
    expect(lanterns.count == 3, "lanterns emits 3 lanterns")
    let expectedHalo = KeyTaoIOSPressFx.Color(red: 0.896471, green: 0.821176, blue: 0.331765, alpha: 0.12)
    let expectedBody = KeyTaoIOSPressFx.Color(red: 0.870588, green: 0.482353, blue: 0.164706, alpha: 1)
    let expectedCore = KeyTaoIOSPressFx.Color(red: 0.948235, green: 0.934118, blue: 0.665882, alpha: 0.75)
    expect(closePoint(lanterns[0].position, CGPoint(x: 83.628920, y: 36.546482))
           && closeVal(lanterns[0].size, 23.06) && closeVal(lanterns[0].sway, 0.105157)
           && closeColor(lanterns[0].haloColor, expectedHalo)
           && closeColor(lanterns[0].bodyColor, expectedBody)
           && closeColor(lanterns[0].coreColor, expectedCore),
           "lantern 0 matches Dart")
    expect(closePoint(lanterns[1].position, CGPoint(x: 117.094251, y: 48.236894))
           && closeVal(lanterns[1].size, 20.26) && closeVal(lanterns[1].sway, -0.116230),
           "lantern 1 matches Dart")
    expect(closePoint(lanterns[2].position, CGPoint(x: 160.607480, y: 29.163064))
           && closeVal(lanterns[2].size, 24.81) && closeVal(lanterns[2].sway, 0.064299),
           "lantern 2 matches Dart")
}

// 9. bolt (age=120ms, step=2, flicker=0.95)
do {
    var bolts: [KeyTaoIOSCanvasOverlaySampler.BoltStroke] = []
    KeyTaoIOSCanvasOverlaySampler.forEachBoltStroke(
        origin: lwOrigin, color: dartColor, seed: 3, ageMs: 120
    ) { bolts.append($0) }
    expect(bolts.count == 4 && bolts[0].points.count == 6 && bolts[1].points.count == 6, "bolt emits 4 5-segment strokes")
    let expectedOuter = KeyTaoIOSPressFx.Color(red: 0.870588, green: 0.482353, blue: 0.164706, alpha: 0.304)
    let expectedInner = KeyTaoIOSPressFx.Color(red: 0.954706, green: 0.818824, blue: 0.707647, alpha: 0.95)
    let b0Pts = [
        CGPoint(x: 120.0, y: 90.0), CGPoint(x: 121.029956, y: 97.724817), CGPoint(x: 133.073414, y: 98.393489),
        CGPoint(x: 127.080999, y: 110.617407), CGPoint(x: 141.498927, y: 109.764800), CGPoint(x: 139.042958, y: 119.722984),
    ]
    for (p, e) in zip(bolts[0].points, b0Pts) {
        expect(closePoint(p, e), "bolt 0 vertex matches Dart (got \(p), expected \(e))")
    }
    let b1Pts = [
        CGPoint(x: 120.0, y: 90.0), CGPoint(x: 113.053079, y: 98.302667), CGPoint(x: 124.198758, y: 107.601431),
        CGPoint(x: 111.141091, y: 115.567667), CGPoint(x: 122.166952, y: 124.859835), CGPoint(x: 117.616402, y: 133.294435),
    ]
    for (p, e) in zip(bolts[1].points, b1Pts) {
        expect(closePoint(p, e), "bolt 1 vertex matches Dart (got \(p), expected \(e))")
    }
    expect(bolts[0].outerWidth == 6 && bolts[0].innerWidth == 2
           && closeColor(bolts[0].outerColor, expectedOuter) && closeColor(bolts[0].innerColor, expectedInner),
           "bolt widths and colors match Dart")
}

// 10. pixels (age=270ms, dur=540ms, t=0.5)
do {
    var pixels: [KeyTaoIOSCanvasOverlaySampler.Pixel] = []
    KeyTaoIOSCanvasOverlaySampler.forEachPixel(
        origin: lwOrigin, color: dartColor, seed: 3, ageMs: 270, durationMs: 540
    ) { pixels.append($0) }
    expect(pixels.count == 12, "pixels emits 12 squares")
    let expected: [(CGFloat, CGFloat, CGFloat, KeyTaoIOSPressFx.Color)] = [
        (156.0, 104.0, 8.0, KeyTaoIOSPressFx.Color(red: 0.870588, green: 0.482353, blue: 0.164706, alpha: 0.5)),
        (145.5, 113.5, 5.0, KeyTaoIOSPressFx.Color(red: 0.552941, green: 0.870588, blue: 0.164706, alpha: 0.5)),
        (120.0, 140.0, 8.0, KeyTaoIOSPressFx.Color(red: 0.164706, green: 0.552941, blue: 0.870588, alpha: 0.5)),
        (117.5, 121.5, 5.0, KeyTaoIOSPressFx.Color(red: 0.870588, green: 0.164706, blue: 0.552941, alpha: 0.5)),
    ]
    for (idx, exp) in expected.enumerated() {
        let p = pixels[idx]
        expect(closeVal(p.rect.origin.x, exp.0) && closeVal(p.rect.origin.y, exp.1)
               && closeVal(p.rect.size.width, exp.2) && closeVal(p.rect.size.height, exp.2)
               && closeColor(p.color, exp.3),
               "pixel \(idx) matches Dart (got rect=\(p.rect), color=\(p.color))")
    }
}

// 11 & 12. lightWave & rainbowWave (age=360ms, dur=900ms, seed=3)
do {
    var waves = KeyTaoIOSLightWaves()
    let lw = waves.start(lwFx, origin: lwOrigin, keyboardBounds: lwBounds, keys: [lwKey], seed: 3, now: 70)!
    let rw = waves.start(rwFx, origin: lwOrigin, keyboardBounds: lwBounds, keys: [lwKey], seed: 3, now: 70)!
    expect(closeVal(lw.reach, 319.061123), "lightWave reach matches Dart")
    var lwLit: [KeyTaoIOSLightWaves.LitKey] = []
    KeyTaoIOSLightWaves.forEachLitKey(in: lw, at: 70.360) { lwLit.append($0) }
    expect(lwLit.count == 1
           && closeColor(lwLit[0].fill, KeyTaoIOSPressFx.Color(red: 0.870588, green: 0.482353, blue: 0.164706, alpha: 0.269505))
           && closeColor(lwLit[0].stroke, KeyTaoIOSPressFx.Color(red: 0.870588, green: 0.482353, blue: 0.164706, alpha: 0.792662)),
           "lightWave colors match Dart")
    var rwLit: [KeyTaoIOSLightWaves.LitKey] = []
    KeyTaoIOSLightWaves.forEachLitKey(in: rw, at: 70.360) { rwLit.append($0) }
    expect(rwLit.count == 1
           && closeColor(rwLit[0].fill, KeyTaoIOSPressFx.Color(red: 0.613712, green: 0.220000, blue: 1.000000, alpha: 0.269505))
           && closeColor(rwLit[0].stroke, KeyTaoIOSPressFx.Color(red: 0.613712, green: 0.220000, blue: 1.000000, alpha: 0.792662)),
           "rainbowWave HSV colors match Dart")
}

print("Press FX parsing, body and overlay caps, neighbor timing and clamps, shake replacement, snapshot budget, shadow padding, highlight rule and 12 new effects passed")
