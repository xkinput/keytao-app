import Foundation

struct KeyTaoIOSPressFx {
    enum Body: String {
        case none, sink, scale, bounce, jelly, lift, glow, flash, ripple, outline, labelPop, colorCycle
    }

    enum Overlay: String {
        case none, ring, sparkle, confetti, stars, bubble, wave, ink, charFly
    }

    enum Neighbors: String {
        case none, avoid, shrink, domino, shake
    }

    struct Color {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat
    }

    let body: Body
    let overlay: Overlay
    let neighbors: Neighbors
    let duration: CGFloat
    let color: Color?

    init(
        effect: String? = nil, overlay: String? = nil, neighbors: String? = nil,
        duration: CGFloat? = nil, color: Color? = nil
    ) {
        body = effect.flatMap(Body.init(rawValue:)) ?? .sink
        self.overlay = overlay.flatMap(Overlay.init(rawValue:)) ?? .none
        self.neighbors = neighbors.flatMap(Neighbors.init(rawValue:)) ?? .none
        let milliseconds = duration ?? 80
        self.duration = milliseconds.isNaN ? 80 : min(max(milliseconds, 0), 200)
        self.color = color
    }

    func lifetime(_ multiplier: CGFloat) -> CGFloat {
        duration == 0 ? 0 : min(max(multiplier * duration, 120), 600)
    }

    static let jitter: [CGFloat] = [0.12, 0.83, 0.45, 0.67, 0.29, 0.91, 0.05, 0.58, 0.36, 0.74, 0.18, 0.97]

    static func ease(_ t: CGFloat) -> CGFloat {
        let u = 1 - t
        return 1 - u * u * u
    }

    static func back(_ t: CGFloat) -> CGFloat {
        let u = t - 1
        return 1 + (2.70158 * u + 1.70158) * u * u
    }

    static func sinkDepth(shadowBlur: CGFloat?, shadowOffsetY: CGFloat) -> CGFloat {
        let blur = shadowBlur ?? 0
        let offset = max(0, shadowOffsetY)
        return blur == 0 && offset > 0 ? max(1, offset) : 1
    }

    static func hardShadowSink(
        offsetX: CGFloat, offsetY: CGFloat, blur: CGFloat, sinkAmount: CGFloat
    ) -> (offsetX: CGFloat, offsetY: CGFloat, visible: Bool) {
        let clampedY = max(0, offsetY)
        guard sinkAmount > 0, blur == 0, clampedY > 0 else {
            return (offsetX, offsetY, true)
        }
        if sinkAmount >= 0.999 {
            return (0, 0, false)
        }
        let remaining = 1 - sinkAmount
        return (offsetX * remaining, clampedY * remaining, true)
    }
}

struct KeyTaoIOSOverlayBursts {
    struct Burst {
        let id: Int
        let overlay: KeyTaoIOSPressFx.Overlay
        let primitiveCount: Int
        let duration: TimeInterval
        let expiry: TimeInterval
    }

    struct Insertion {
        let burst: Burst
        let evicted: Burst?
    }

    private var active: [Burst] = []
    private var nextID = 0

    init() { active.reserveCapacity(6) }

    var count: Int { active.count }
    var primitiveCount: Int { active.reduce(0) { $0 + $1.primitiveCount } }

    mutating func insert(_ fx: KeyTaoIOSPressFx, now: TimeInterval) -> Insertion? {
        guard fx.duration > 0 else { return nil }
        let count: Int
        let milliseconds: CGFloat
        switch fx.overlay {
        case .none: return nil
        case .ring: (count, milliseconds) = (1, fx.lifetime(1.8))
        case .sparkle: (count, milliseconds) = (8, fx.lifetime(2.2))
        case .confetti: (count, milliseconds) = (12, fx.lifetime(2.2))
        case .stars: (count, milliseconds) = (5, max(120, fx.lifetime(2.4) - 160) + 160)
        case .bubble, .wave: (count, milliseconds) = (1, fx.lifetime(3))
        case .ink: (count, milliseconds) = (3, fx.lifetime(3))
        case .charFly: (count, milliseconds) = (1, fx.lifetime(2.5))
        }
        active.removeAll { $0.expiry <= now }
        var evicted: Burst?
        if fx.overlay == .wave, let index = active.firstIndex(where: { $0.overlay == .wave }) {
            evicted = active.remove(at: index)
        }
        if active.count == 6 || primitiveCount + count > 72 { evicted = active.removeFirst() }
        let duration = TimeInterval(milliseconds) / 1_000
        nextID += 1
        let burst = Burst(id: nextID, overlay: fx.overlay, primitiveCount: count,
                          duration: duration, expiry: now + duration)
        active.append(burst)
        return Insertion(burst: burst, evicted: evicted)
    }

    mutating func clear() { active.removeAll(keepingCapacity: true) }
}

struct KeyTaoIOSOverlayLayerSlots {
    enum Kind { case plain, shape, text }

    private struct Slot {
        let kind: Kind
        let burstID: Int
        var expiry: TimeInterval
    }

    private var slots = [Slot?](repeating: nil, count: 80)

    mutating func acquire(kind: Kind, burstID: Int, expiry: TimeInterval, now: TimeInterval) -> Int? {
        var firstFree: Int?
        for index in slots.indices {
            guard let slot = slots[index] else {
                if firstFree == nil { firstFree = index }
                break
            }
            if slot.expiry <= now {
                if firstFree == nil { firstFree = index }
                if slot.kind == kind {
                    firstFree = index
                    break
                }
            }
        }
        guard let index = firstFree else { return nil }
        slots[index] = Slot(kind: kind, burstID: burstID, expiry: expiry)
        return index
    }

    mutating func release(burstID: Int, hide: (Int) -> Void) {
        for index in slots.indices where slots[index]?.burstID == burstID {
            slots[index]?.expiry = 0
            hide(index)
        }
    }
}

struct KeyTaoIOSNeighborTimelines {
    enum Kind { case avoid, shrink, domino, wave, shake }

    struct Transform {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var scale: CGFloat = 1
    }

    struct Target {
        let beginTime: TimeInterval
        let duration: TimeInterval
        fileprivate let outward: TimeInterval
        fileprivate let peak: Transform
        fileprivate let eased: Bool

        var peakTime: TimeInterval { beginTime + outward }
        var expiry: TimeInterval { beginTime + duration }

        func sample(at now: TimeInterval) -> Transform {
            guard now > beginTime, now < expiry else { return Transform() }
            let returning = now >= peakTime
            let progress = returning ? (now - peakTime) / (duration - outward) : (now - beginTime) / outward
            let t = CGFloat(min(max(progress, 0), 1))
            let motion = eased ? KeyTaoIOSPressFx.ease(t) : t
            let amount = returning ? 1 - motion : motion
            return Transform(x: peak.x * amount, y: peak.y * amount, scale: mix(1, peak.scale, amount))
        }
    }

    struct Pulse {
        let id: Int
        let kind: Kind
        let sourceKey: Int
        let origin: CGPoint
        let started: TimeInterval
        let duration: TimeInterval
        fileprivate let range: CGFloat
        fileprivate let outward: TimeInterval

        var expiry: TimeInterval { started + duration }

        func target(at center: CGPoint) -> Target? {
            let dx = center.x - origin.x
            let dy = center.y - origin.y
            let distance = hypot(dx, dy)
            switch kind {
            case .avoid, .shrink:
                guard distance > 0, distance < range else { return nil }
                let falloff = 1 - distance / range
                let peak = kind == .avoid
                    ? Transform(x: dx / distance * 7 * falloff, y: dy / distance * 7 * falloff)
                    : Transform(scale: 1 - 0.12 * falloff)
                return Target(beginTime: started, duration: duration, outward: outward, peak: peak, eased: true)
            case .wave, .domino:
                guard range > 0 else { return nil }
                let wave = kind == .wave
                let motionDuration = wave ? 0.18 : 0.4 * duration
                let delay = TimeInterval(distance / range) * max(0, duration - motionDuration)
                return Target(beginTime: started + delay, duration: motionDuration,
                              outward: wave ? 0.09 : 0.4 * motionDuration,
                              peak: wave ? Transform(scale: 0.94) : Transform(y: -6), eased: true)
            case .shake:
                return nil
            }
        }
    }

    static let shakeOffsets: [CGFloat] = [0, -4, 4, -3, 2, 0]
    static let shakeAnimationKey = "keytao.fx.shake"

    private(set) var near: [Pulse] = []
    private(set) var wave: Pulse?
    private(set) var domino: Pulse?
    private(set) var shake: Pulse?
    private var nextID = 0

    mutating func start(
        _ fx: KeyTaoIOSPressFx, keyIndex: Int, origin: CGPoint, keyRect: CGRect, keyboardRect: CGRect,
        now: TimeInterval, allowsSnapshots: Bool = true, allowsShake: Bool = true
    ) {
        guard fx.duration > 0 else { return }
        prune(now: now)
        let seconds = TimeInterval(fx.duration) / 1_000
        if allowsShake && fx.neighbors == .shake {
            shake = makePulse(kind: .shake, keyIndex: keyIndex, origin: origin, now: now,
                              duration: min(max(1.6 * seconds, 0.18), 0.6))
        }
        guard allowsSnapshots else { return }
        let startsWave = fx.overlay == .wave && fx.color != nil
        if startsWave || fx.neighbors == .domino {
            let dx = keyboardRect.origin.x - origin.x
            let dy = keyboardRect.origin.y - origin.y
            let radius = hypot(max(abs(dx), abs(dx + keyboardRect.size.width)),
                               max(abs(dy), abs(dy + keyboardRect.size.height)))
            if startsWave {
                wave = makePulse(kind: .wave, keyIndex: keyIndex, origin: origin, now: now,
                                 duration: max(0.18, TimeInterval(fx.lifetime(3)) / 1_000), range: radius)
            }
            if fx.neighbors == .domino {
                domino = makePulse(kind: .domino, keyIndex: keyIndex, origin: origin, now: now,
                                   duration: min(max(3 * seconds, 0.16), 0.6), range: radius)
            }
        }
        if fx.neighbors == .avoid || fx.neighbors == .shrink {
            let outward = max(seconds, 0.06)
            let range = 2.1 * min(keyRect.size.width, keyRect.size.height)
            if near.count == 2 { near.removeFirst() }
            near.append(makePulse(kind: fx.neighbors == .avoid ? .avoid : .shrink,
                                  keyIndex: keyIndex, origin: origin, now: now,
                                  duration: outward + seconds, range: range, outward: outward))
        }
    }

    mutating func prune(now: TimeInterval) {
        near.removeAll { $0.expiry <= now }
        if let wave, wave.expiry <= now { self.wave = nil }
        if let domino, domino.expiry <= now { self.domino = nil }
        if let shake, shake.expiry <= now { self.shake = nil }
    }

    mutating func clearSnapshots() {
        near.removeAll(keepingCapacity: true)
        wave = nil
        domino = nil
    }

    mutating func clearWave() { wave = nil }

    static func transform(for targets: [Target], at now: TimeInterval) -> Transform {
        var result = Transform()
        var dominoOffset: CGFloat = 0
        for target in targets {
            let sample = target.sample(at: now)
            result.scale *= sample.scale
            if target.eased {
                result.x += sample.x
                result.y += sample.y
            } else {
                dominoOffset += sample.y
            }
        }
        let distance = hypot(result.x, result.y)
        if distance > 7 {
            result.x *= 7 / distance
            result.y *= 7 / distance
        }
        result.y += dominoOffset
        result.scale = max(0.88, result.scale)
        return result
    }

    private mutating func makePulse(
        kind: Kind, keyIndex: Int, origin: CGPoint, now: TimeInterval, duration: TimeInterval,
        range: CGFloat = 0, outward: TimeInterval = 0
    ) -> Pulse {
        nextID += 1
        return Pulse(id: nextID, kind: kind, sourceKey: keyIndex, origin: origin, started: now,
                     duration: duration, range: range, outward: outward)
    }
}

struct KeyTaoIOSSnapshotBudget {
    static let renderLimit = 8
    static let byteLimit = 4 * 1_024 * 1_024

    private(set) var renders = 0
    private(set) var bytes = 0

    mutating func beginTick() { renders = 0 }

    mutating func reserve(bytes cost: Int) -> Bool {
        guard cost > 0, cost <= Self.byteLimit - bytes, renders < Self.renderLimit else { return false }
        bytes += cost
        renders += 1
        return true
    }

    mutating func release(bytes cost: Int) {
        bytes -= cost
    }
}

struct KeyPressAnimationState {
    private(set) var progress: CGFloat
    private(set) var target: CGFloat = 1
    let downTime: TimeInterval
    private(set) var releaseTime: TimeInterval?
    let origin: CGPoint
    let fx: KeyTaoIOSPressFx
    let pressCounter: Int

    private let startProgress: CGFloat
    private var run: CGFloat = 0
    private var decay: CGFloat = 0
    private var needsDisplay = true

    fileprivate init(fx: KeyTaoIOSPressFx, origin: CGPoint, downTime: TimeInterval, pressCounter: Int, startProgress: CGFloat) {
        self.fx = fx
        self.origin = origin
        self.downTime = downTime
        self.pressCounter = pressCounter
        self.startProgress = startProgress
        progress = startProgress
    }

    var swapFill: Bool {
        target == 1 && (fx.body == .none || fx.body == .sink || fx.body == .scale)
    }

    var swapForeground: Bool { swapFill || fx.body == .ripple }

    /// The highlight sits on a raised key only (D2): a key that swaps to its pressed colours hides it, while
    /// effects that keep the fill, such as lift and glow, keep it whatever their progress.
    var showsHighlight: Bool { !swapFill }

    var drawOnTop: Bool {
        switch fx.body {
        case .jelly, .labelPop: return run > 0 && run < 1
        case .sink, .scale, .bounce, .lift: return progress != 0
        case .glow: return fx.color != nil && progress > 0
        default: return false
        }
    }

    var sinkAmount: CGFloat { fx.body == .sink ? progress : 0 }

    var offsetY: CGFloat { offsetY(shadowBlur: nil, shadowOffsetY: 0) }

    func offsetY(shadowBlur: CGFloat?, shadowOffsetY: CGFloat) -> CGFloat {
        switch fx.body {
        case .sink: return KeyTaoIOSPressFx.sinkDepth(shadowBlur: shadowBlur, shadowOffsetY: shadowOffsetY) * progress
        case .lift: return -3 * progress
        default: return 0
        }
    }

    func scale(horizontal: Bool) -> CGFloat {
        switch fx.body {
        case .scale: return 1 - 0.08 * progress
        case .bounce: return 1 - 0.10 * progress
        case .jelly:
            let first: CGFloat = horizontal ? 1.18 : 0.82
            let second: CGFloat = horizontal ? 0.90 : 1.10
            let third: CGFloat = horizontal ? 1.05 : 0.95
            if run < 0.3 { return mix(1, first, run / 0.3) }
            if run < 0.5 { return mix(first, second, (run - 0.3) / 0.2) }
            if run < 0.7 { return mix(second, third, (run - 0.5) / 0.2) }
            return mix(third, 1, (run - 0.7) / 0.3)
        default: return 1
        }
    }

    var flashOpacity: CGFloat { 0.6 * (1 - run) }
    var outlineWidth: CGFloat { 2.5 * progress }
    var labelEnvelope: CGFloat { run < 1 ? sin(.pi * run) : 0 }
    var colorCycleMix: CGFloat { decay }
    var rippleOpacity: CGFloat { 1 - decay }

    func rippleRadius(in rect: CGRect) -> CGFloat {
        let dx = rect.origin.x - origin.x
        let dy = rect.origin.y - origin.y
        let x = max(abs(dx), abs(dx + rect.size.width))
        let y = max(abs(dy), abs(dy + rect.size.height))
        let amount = releaseTime.map { mix(downAmount(at: $0), 1, KeyTaoIOSPressFx.ease(decay)) } ?? progress
        return hypot(x, y) * amount
    }

    private var runDuration: CGFloat {
        switch fx.body {
        case .jelly: return min(max(2 * fx.duration, 200), 400)
        case .flash: return fx.lifetime(1.6)
        case .labelPop: return min(max(2 * fx.duration, 120), 400)
        default: return 0
        }
    }

    private var releaseDuration: CGFloat {
        switch fx.body {
        case .none, .jelly, .flash, .labelPop: return 0
        case .colorCycle: return min(max(3 * fx.duration, 300), 600)
        default: return fx.duration
        }
    }

    private func downAmount(at now: TimeInterval) -> CGFloat {
        mix(startProgress, 1, KeyTaoIOSPressFx.ease(fraction(now - downTime, fx.duration)))
    }

    fileprivate func amount(at now: TimeInterval) -> CGFloat {
        guard let releaseTime else { return downAmount(at: now) }
        let t = fraction(now - releaseTime, fx.duration)
        let easing = fx.body == .bounce ? KeyTaoIOSPressFx.back(t) : KeyTaoIOSPressFx.ease(t)
        return downAmount(at: releaseTime) * (1 - easing)
    }

    fileprivate mutating func release(at time: TimeInterval) {
        guard releaseTime == nil else { return }
        releaseTime = time
        target = 0
        needsDisplay = true
    }

    fileprivate mutating func advance(to now: TimeInterval) -> (running: Bool, finished: Bool, redraw: Bool) {
        let lifetime = runDuration
        let tracksPressure = lifetime == 0 && fx.body != .none && fx.body != .colorCycle
        let newProgress = tracksPressure ? amount(at: now) : progress
        let newRun = lifetime > 0 ? fraction(now - downTime, lifetime) : 0
        let newDecay = releaseTime.map { fraction(now - $0, releaseDuration) } ?? 0
        let redraw = needsDisplay || newProgress != progress || newRun != run || newDecay != decay
        progress = newProgress
        run = newRun
        decay = newDecay
        needsDisplay = false

        let running: Bool
        if lifetime > 0 {
            running = run < 1
        } else if releaseTime != nil {
            running = decay < 1
        } else {
            running = tracksPressure && progress < 1
        }
        let finished = !running && releaseTime != nil
        return (running, finished, redraw || finished)
    }
}

typealias KeyTaoIOSPressFrame = KeyPressAnimationState

struct KeyTaoIOSPressReleaseQueue {
    struct Release {
        let keyIndex: Int
        let time: TimeInterval
    }

    private var storage = [Release?](repeating: nil, count: 8)
    private var head = 0
    private var count = 0

    var isEmpty: Bool { count == 0 }

    @discardableResult
    mutating func append(keyIndex: Int, time: TimeInterval) -> Release? {
        let displaced = count == storage.count ? popFirst() : nil
        storage[(head + count) % storage.count] = Release(keyIndex: keyIndex, time: time)
        count += 1
        return displaced
    }

    mutating func popFirst() -> Release? {
        guard count > 0 else { return nil }
        let release = storage[head]
        head = (head + 1) % storage.count
        count -= 1
        return release
    }

    func releaseTime(for keyIndex: Int, since downTime: TimeInterval) -> TimeInterval? {
        for offset in 0..<count {
            if let release = storage[(head + offset) % storage.count],
               release.keyIndex == keyIndex, release.time >= downTime {
                return release.time
            }
        }
        return nil
    }

    mutating func clear() {
        head = 0
        count = 0
    }
}

final class KeyTaoIOSPressSlots {
    private struct Slot {
        let keyIndex: Int
        var frame: KeyPressAnimationState
        var displacedReleaseTime: TimeInterval?
    }

    private var slots = [Slot?](repeating: nil, count: 4)
    private var releases = KeyTaoIOSPressReleaseQueue()

    var hasPendingReleases: Bool { !releases.isEmpty }
    var hasSlots: Bool { slots.contains { $0 != nil } }

    func state(for keyIndex: Int) -> KeyTaoIOSPressFrame? {
        index(for: keyIndex).flatMap { slots[$0]?.frame }
    }

    func forEachSlot(_ visit: (Int, KeyTaoIOSPressFrame) -> Void) {
        for case let slot? in slots { visit(slot.keyIndex, slot.frame) }
    }

    func remove(keyIndex: Int) {
        if let index = index(for: keyIndex) { slots[index] = nil }
    }

    func acquire(
        keyIndex: Int, fx: KeyTaoIOSPressFx, origin: CGPoint, now: TimeInterval, pressCounter: Int
    ) -> (acquired: Bool, evicted: Int?) {
        var start: CGFloat = 0
        let destination: Int
        if let index = index(for: keyIndex), let slot = slots[index] {
            guard let releaseTime = pendingRelease(for: slot) else { return (true, nil) }
            var previous = slot.frame
            previous.release(at: releaseTime)
            if fx.body == previous.fx.body && fx.body != .ripple {
                start = min(max(previous.amount(at: now), 0), 1)
            }
            destination = index
        } else if let index = slots.firstIndex(where: { $0 == nil }) {
            destination = index
        } else {
            var oldest: (index: Int, time: TimeInterval)?
            for index in slots.indices {
                guard let slot = slots[index] else { continue }
                guard let time = pendingRelease(for: slot) else { continue }
                if oldest.map({ time < $0.time }) ?? true { oldest = (index, time) }
            }
            guard let oldest else { return (false, nil) }
            destination = oldest.index
        }
        let evicted = slots[destination]?.keyIndex
        slots[destination] = Slot(keyIndex: keyIndex, frame: KeyPressAnimationState(
            fx: fx, origin: origin, downTime: now, pressCounter: pressCounter, startProgress: start
        ))
        return (true, evicted == keyIndex ? nil : evicted)
    }

    func enqueueRelease(keyIndex: Int, time: TimeInterval) {
        guard let dropped = releases.append(keyIndex: keyIndex, time: time),
              let index = index(for: dropped.keyIndex), let slot = slots[index],
              dropped.time >= slot.frame.downTime, slot.displacedReleaseTime == nil else { return }
        // Losing a queued request must not leave its body slot held forever.
        slots[index]?.displacedReleaseTime = dropped.time
    }

    func drainReleases() {
        guard !releases.isEmpty else { return }
        for index in slots.indices {
            guard let time = slots[index]?.displacedReleaseTime else { continue }
            slots[index]?.frame.release(at: time)
            slots[index]?.displacedReleaseTime = nil
        }
        while let release = releases.popFirst() {
            guard let index = index(for: release.keyIndex), let slot = slots[index],
                  release.time >= slot.frame.downTime else { continue }
            slots[index]?.frame.release(at: release.time)
        }
    }

    @discardableResult
    func advance(now: TimeInterval, invalidate: (Int) -> Void) -> Bool {
        var running = false
        for index in slots.indices {
            guard let keyIndex = slots[index]?.keyIndex, let step = slots[index]?.frame.advance(to: now) else { continue }
            if step.finished { slots[index] = nil }
            if step.redraw { invalidate(keyIndex) }
            running = running || step.running
        }
        return running
    }

    func clear() {
        for index in slots.indices { slots[index] = nil }
        releases.clear()
    }

    private func index(for keyIndex: Int) -> Int? {
        slots.firstIndex { $0?.keyIndex == keyIndex }
    }

    private func pendingRelease(for slot: Slot) -> TimeInterval? {
        slot.frame.releaseTime ?? slot.displacedReleaseTime
            ?? releases.releaseTime(for: slot.keyIndex, since: slot.frame.downTime)
    }
}

/// Dirty-rect padding around a key for its shadow layers. The largest blur and the largest offset on each axis
/// add up even when they come from different layers, so the padding never shrinks below the old fold.
func keyShadowPadding(_ layers: [(dx: CGFloat, dy: CGFloat, blur: CGFloat)], growth: CGFloat) -> CGSize {
    var blur: CGFloat = 0
    var dx: CGFloat = 0
    var dy: CGFloat = 0
    for layer in layers {
        blur = max(blur, layer.blur)
        dx = max(dx, abs(layer.dx))
        dy = max(dy, abs(layer.dy))
    }
    return CGSize(width: max(6, blur + 1 + dx) + growth, height: max(5, blur + 1 + dy) + growth)
}

/// One resolved key style's shadow geometry; nil is unset.
struct KeyShadowGeometry {
    var shadowOffsetX: CGFloat?
    var shadowOffsetY: CGFloat?
    var shadowBlur: CGFloat?
    var highlightOffsetX: CGFloat?
    var highlightOffsetY: CGFloat?
    var highlightBlur: CGFloat?
    var body: KeyTaoIOSPressFx.Body?

    init(shadowOffsetX: CGFloat? = nil, shadowOffsetY: CGFloat? = nil, shadowBlur: CGFloat? = nil,
         highlightOffsetX: CGFloat? = nil, highlightOffsetY: CGFloat? = nil, highlightBlur: CGFloat? = nil,
         body: KeyTaoIOSPressFx.Body? = nil) {
        self.shadowOffsetX = shadowOffsetX
        self.shadowOffsetY = shadowOffsetY
        self.shadowBlur = shadowBlur
        self.highlightOffsetX = highlightOffsetX
        self.highlightOffsetY = highlightOffsetY
        self.highlightBlur = highlightBlur
        self.body = body
    }
}

/// Folds every style per axis, with the renderer's clamps. Highlight extents
/// count with or without a colour: keyStates, keyRows and keyIds may add
/// highlightColor on top of another layer's offsets and blur.
func keyShadowPadding(styles: [KeyShadowGeometry]) -> CGSize {
    func clamp(_ value: CGFloat?, _ range: ClosedRange<CGFloat>) -> CGFloat {
        guard let value, !value.isNaN else { return 0 }
        return min(max(value, range.lowerBound), range.upperBound)
    }
    var layers: [(dx: CGFloat, dy: CGFloat, blur: CGFloat)] = []
    var growth: CGFloat = 0
    for style in styles {
        let shadowY = style.shadowOffsetY ?? 0
        let shadowBlur = style.shadowBlur ?? 0
        let highlightY = clamp(style.highlightOffsetY, -4...4)
        layers.append((dx: clamp(style.shadowOffsetX, -4...4), dy: shadowY, blur: shadowBlur))
        layers.append((dx: clamp(style.highlightOffsetX, -4...4), dy: highlightY,
                       blur: clamp(style.highlightBlur, 0...8)))
        if (style.body == nil || style.body == .sink) && shadowBlur == 0 && shadowY > 0 {
            let sink = KeyTaoIOSPressFx.sinkDepth(shadowBlur: shadowBlur, shadowOffsetY: shadowY)
            layers.append((dx: 0, dy: sink + max(0, highlightY), blur: 0))
        }
        guard let body = style.body, body != .sink else { continue }
        growth = 6
        if body == .lift { layers.append((dx: 0, dy: 3, blur: 6)) }
        if body == .glow { layers.append((dx: 0, dy: 0, blur: 8)) }
    }
    return keyShadowPadding(layers, growth: growth)
}

private func fraction(_ time: TimeInterval, _ duration: CGFloat) -> CGFloat {
    duration > 0 ? min(max(CGFloat(time * 1000) / duration, 0), 1) : 1
}

private func mix(_ from: CGFloat, _ to: CGFloat, _ amount: CGFloat) -> CGFloat {
    from + (to - from) * amount
}
