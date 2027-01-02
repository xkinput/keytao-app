import Foundation

struct KeyTaoIOSPressFx {
    enum Body: String {
        case none, sink, scale, bounce, jelly, lift, glow, flash, ripple, outline, labelPop, colorCycle, shine, swing
    }

    enum Overlay: String {
        case none, ring, sparkle, confetti, stars, bubble, wave, ink, charFly
        case firework, snow, petals, hearts, coins, lanterns, bolt, pixels

        var isCanvasDrawn: Bool {
            switch self {
            case .firework, .snow, .petals, .hearts, .coins, .lanterns, .bolt, .pixels:
                return true
            default:
                return false
            }
        }
    }

    enum Neighbors: String {
        case none, avoid, shrink, domino, shake, lightWave, rainbowWave

        var isLightWave: Bool {
            self == .lightWave || self == .rainbowWave
        }
    }

    struct Color: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        func faded(_ opacity: CGFloat) -> Color {
            Color(red: red, green: green, blue: blue, alpha: alpha * min(max(opacity, 0), 1))
        }

        func toned(turn: CGFloat, white: CGFloat = 0) -> Color {
            let turned: Color
            if turn == 0 {
                turned = self
            } else {
                let hsv = toHSV()
                turned = Color.fromHSV(
                    hue: KeyTaoIOSPressFx.positiveModulo(hsv.hue + turn, 360),
                    saturation: hsv.saturation,
                    value: hsv.value,
                    alpha: alpha
                )
            }
            if white == 0 { return turned }
            return Color(
                red: turned.red + (1 - turned.red) * white,
                green: turned.green + (1 - turned.green) * white,
                blue: turned.blue + (1 - turned.blue) * white,
                alpha: turned.alpha + (1 - turned.alpha) * white
            )
        }

        func toHSV() -> (hue: CGFloat, saturation: CGFloat, value: CGFloat) {
            let mx = max(red, max(green, blue))
            let mn = min(red, min(green, blue))
            let delta = mx - mn
            let hue: CGFloat
            if delta == 0 {
                hue = 0
            } else if mx == red {
                hue = KeyTaoIOSPressFx.positiveModulo(60 * ((green - blue) / delta) + 360, 360)
            } else if mx == green {
                hue = KeyTaoIOSPressFx.positiveModulo(60 * ((blue - red) / delta) + 120, 360)
            } else {
                hue = KeyTaoIOSPressFx.positiveModulo(60 * ((red - green) / delta) + 240, 360)
            }
            return (hue: hue, saturation: mx == 0 ? 0 : delta / mx, value: mx)
        }

        static func fromHSV(hue: CGFloat, saturation: CGFloat, value: CGFloat, alpha: CGFloat = 1) -> Color {
            let h = KeyTaoIOSPressFx.positiveModulo(hue, 360)
            let chroma = saturation * value
            let secondary = chroma * (1 - abs(KeyTaoIOSPressFx.positiveModulo(h / 60, 2) - 1))
            let match = value - chroma
            let r: CGFloat
            let g: CGFloat
            let b: CGFloat
            if h < 60 {
                (r, g, b) = (chroma, secondary, 0)
            } else if h < 120 {
                (r, g, b) = (secondary, chroma, 0)
            } else if h < 180 {
                (r, g, b) = (0, chroma, secondary)
            } else if h < 240 {
                (r, g, b) = (0, secondary, chroma)
            } else if h < 300 {
                (r, g, b) = (secondary, 0, chroma)
            } else {
                (r, g, b) = (chroma, 0, secondary)
            }
            return Color(red: r + match, green: g + match, blue: b + match, alpha: alpha)
        }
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

    /// Particles that rise, fall or float need longer than a flash.
    var flight: CGFloat {
        duration == 0 ? 0 : min(max(5 * duration, 480), 900)
    }

    var lightWaveDuration: CGFloat {
        duration == 0 ? 0 : min(max(5 * duration, 400), 900)
    }

    static let jitter: [CGFloat] = [0.12, 0.83, 0.45, 0.67, 0.29, 0.91, 0.05, 0.58, 0.36, 0.74, 0.18, 0.97]

    static func jitterValue(particle: Int, seed: Int) -> CGFloat {
        let count = jitter.count
        let idx = ((particle + seed) % count + count) % count
        return jitter[idx]
    }

    static func ease(_ t: CGFloat) -> CGFloat {
        let u = 1 - t
        return 1 - u * u * u
    }

    /// Emphasized ease-out cubic-bezier(0.22, 1.0, 0.36, 1.0), matching Flutter `_ease` in `press_fx_preview.dart`.
    static func emphasizedEase(_ t: CGFloat) -> CGFloat {
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        let x = Double(t)
        let x1 = 0.22
        let y1 = 1.0
        let x2 = 0.36
        let y2 = 1.0
        var u = x
        for _ in 0..<6 {
            let inv = 1.0 - u
            let bx = 3.0 * inv * inv * u * x1 + 3.0 * inv * u * u * x2 + u * u * u
            let dx = 3.0 * inv * inv * x1 + 6.0 * inv * u * (x2 - x1) + 3.0 * u * u * (1.0 - x2)
            if abs(dx) < 1e-6 { break }
            u = min(max(u - (bx - x) / dx, 0.0), 1.0)
        }
        let inv = 1.0 - u
        return CGFloat(min(max(3.0 * inv * inv * u * y1 + 3.0 * inv * u * u * y2 + u * u * u, 0.0), 1.0))
    }

    static func keyframes(_ values: [CGFloat], _ t: CGFloat) -> CGFloat {
        let clamped = min(max(t, 0), 1)
        let position = clamped * CGFloat(values.count - 1)
        let index = Int(floor(position))
        if index >= values.count - 1 { return values[values.count - 1] }
        return mix(values[index], values[index + 1], position - CGFloat(index))
    }

    static func farthestCorner(in rect: CGRect, from point: CGPoint) -> CGFloat {
        let dx = max(abs(rect.origin.x - point.x), abs(rect.origin.x + rect.size.width - point.x))
        let dy = max(abs(rect.origin.y - point.y), abs(rect.origin.y + rect.size.height - point.y))
        return hypot(dx, dy)
    }

    static func positiveModulo(_ value: CGFloat, _ modulus: CGFloat) -> CGFloat {
        let r = value.truncatingRemainder(dividingBy: modulus)
        return r < 0 ? r + modulus : r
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
        case .firework: (count, milliseconds) = (12, fx.flight)
        case .snow, .petals: (count, milliseconds) = (8, fx.flight)
        case .hearts: (count, milliseconds) = (6, fx.flight)
        case .coins: (count, milliseconds) = (5, fx.flight)
        case .lanterns: (count, milliseconds) = (12, fx.flight)
        case .bolt: (count, milliseconds) = (8, min(max(2 * fx.duration, 200), 360))
        case .pixels: (count, milliseconds) = (12, fx.lifetime(3))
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

    mutating func prune(now: TimeInterval) {
        active.removeAll { $0.expiry <= now }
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
        case .jelly, .labelPop, .swing: return run > 0 && run < 1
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

    /// Degrees around the centre of the key for `swing`.
    var turnDegrees: CGFloat {
        fx.body == .swing && run < 1
            ? KeyTaoIOSPressFx.keyframes([0, -6, 5, -3, 1.5, 0], run)
            : 0
    }

    /// The ends of a wide key move at most 12 points, the same room that `scale` has.
    func turnRadians(width: CGFloat) -> CGFloat {
        let full = turnDegrees * .pi / 180
        return full * min(1, 12 / max(1, width / 2 * sin(.pi / 30)))
    }

    struct ShineGeometry {
        let band: CGFloat
        let centerX: CGFloat
        let skewX: CGFloat
        let rect: CGRect
        let peakAlpha: CGFloat
    }

    func shineGeometry(in size: CGSize) -> ShineGeometry? {
        guard fx.body == .shine, fx.color != nil, run < 1 else { return nil }
        let band = max(14, size.width * 0.45)
        let centerX = mix(-band, size.width + band, KeyTaoIOSPressFx.emphasizedEase(run))
        let rect = CGRect(origin: CGPoint(x: -band / 2, y: -size.height / 2),
                          size: CGSize(width: band, height: size.height))
        return ShineGeometry(band: band, centerX: centerX, skewX: -0.35, rect: rect, peakAlpha: 0.75)
    }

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
        case .shine: return fx.lifetime(2.6)
        case .swing: return fx.duration == 0 ? 0 : min(max(3 * fx.duration, 240), 480)
        default: return 0
        }
    }

    private var releaseDuration: CGFloat {
        switch fx.body {
        case .none, .jelly, .flash, .labelPop, .shine, .swing: return 0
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
        if body == .swing { layers.append((dx: 0, dy: 6, blur: 0)) }
    }
    return keyShadowPadding(layers, growth: growth)
}

// MARK: - Light Waves (lightWave / rainbowWave)

struct KeyTaoIOSLightWaves {
    struct KeyCap {
        let rect: CGRect
        let cornerRadius: CGFloat
    }

    struct Wave {
        let id: Int
        let rainbow: Bool
        let color: KeyTaoIOSPressFx.Color
        let origin: CGPoint
        let reach: CGFloat
        let keys: [KeyCap]
        let seed: Int
        let started: TimeInterval
        let duration: TimeInterval

        var expiry: TimeInterval { started + duration }
    }

    struct LitKey {
        let rect: CGRect
        let cornerRadius: CGFloat
        let fill: KeyTaoIOSPressFx.Color
        let stroke: KeyTaoIOSPressFx.Color
    }

    static let limit = 2

    private(set) var active: [Wave] = []
    private var nextID = 0

    var isEmpty: Bool { active.isEmpty }
    var count: Int { active.count }

    @discardableResult
    mutating func start(
        _ fx: KeyTaoIOSPressFx, origin: CGPoint, keyboardBounds: CGRect,
        keys: [KeyCap], seed: Int, now: TimeInterval
    ) -> Wave? {
        guard fx.duration > 0, let color = fx.color, fx.neighbors.isLightWave else { return nil }
        prune(now: now)
        let reach = KeyTaoIOSPressFx.farthestCorner(in: keyboardBounds, from: origin)
        guard reach > 0 else { return nil }
        let duration = TimeInterval(fx.lightWaveDuration) / 1_000
        guard duration > 0 else { return nil }
        if active.count == Self.limit { active.removeFirst() }
        nextID += 1
        let wave = Wave(
            id: nextID,
            rainbow: fx.neighbors == .rainbowWave,
            color: color,
            origin: origin,
            reach: reach,
            keys: keys,
            seed: seed,
            started: now,
            duration: duration
        )
        active.append(wave)
        return wave
    }

    mutating func prune(now: TimeInterval) {
        active.removeAll { now - $0.started >= $0.duration }
    }

    mutating func clear() {
        active.removeAll(keepingCapacity: true)
    }

    static func forEachLitKey(in wave: Wave, at now: TimeInterval, visit: (LitKey) -> Void) {
        let age = now - wave.started
        guard age >= 0, age < wave.duration, wave.reach > 0, wave.duration > 0 else { return }
        for key in wave.keys {
            let centerX = key.rect.origin.x + key.rect.size.width / 2
            let centerY = key.rect.origin.y + key.rect.size.height / 2
            let dist = hypot(centerX - wave.origin.x, centerY - wave.origin.y)
            let d = min(max(dist / wave.reach, 0), 1)
            let k = (age - Double(d) * 0.6 * wave.duration) / (0.4 * wave.duration)
            if k <= 0 || k >= 1 { continue }
            let amount = CGFloat(sin(.pi * k)) * (1 - 0.45 * d)
            let base: KeyTaoIOSPressFx.Color
            if wave.rainbow {
                let hue = KeyTaoIOSPressFx.positiveModulo(330 * d + 47 * CGFloat(wave.seed), 360)
                base = KeyTaoIOSPressFx.Color.fromHSV(hue: hue, saturation: 0.78, value: 1, alpha: 1)
            } else {
                base = wave.color
            }
            visit(LitKey(
                rect: key.rect,
                cornerRadius: key.cornerRadius,
                fill: base.faded(0.34 * amount),
                stroke: base.faded(amount)
            ))
        }
    }
}

// MARK: - Canvas Overlay Samplers (Exact Flutter `press_fx_preview.dart` formulas)

enum KeyTaoIOSCanvasOverlaySampler {
    struct FireworkLine {
        let start: CGPoint
        let end: CGPoint
        let width: CGFloat
        let color: KeyTaoIOSPressFx.Color
    }

    struct SnowFlake {
        let index: Int
        let position: CGPoint
        let size: CGFloat
        let rotation: CGFloat
        let lineWidth: CGFloat
        let color: KeyTaoIOSPressFx.Color
    }

    struct Petal {
        let position: CGPoint
        let scaleX: CGFloat
        let scaleY: CGFloat
        let rotation: CGFloat
        let color: KeyTaoIOSPressFx.Color
    }

    struct Heart {
        let index: Int
        let position: CGPoint
        let size: CGFloat
        let rotation: CGFloat
        let color: KeyTaoIOSPressFx.Color
    }

    struct Coin {
        let position: CGPoint
        let scaleX: CGFloat
        let scaleY: CGFloat
        let rotation: CGFloat
        let color: KeyTaoIOSPressFx.Color
    }

    struct Lantern {
        let position: CGPoint
        let size: CGFloat
        let sway: CGFloat
        let haloColor: KeyTaoIOSPressFx.Color
        let bodyColor: KeyTaoIOSPressFx.Color
        let coreRect: CGRect
        let coreColor: KeyTaoIOSPressFx.Color
    }

    struct BoltStroke {
        let points: [CGPoint]
        let outerWidth: CGFloat
        let outerColor: KeyTaoIOSPressFx.Color
        let innerWidth: CGFloat
        let innerColor: KeyTaoIOSPressFx.Color
    }

    struct Pixel {
        let rect: CGRect
        let color: KeyTaoIOSPressFx.Color
    }

    private static let fireworkHueTurns: [CGFloat] = [0, 0, 42]
    private static let fireworkWhiteMixes: [CGFloat] = [0, 0.5, 0.1]
    private static let petalWhiteMixes: [CGFloat] = [0, 0.35, 0.15]
    private static let heartWhiteMixes: [CGFloat] = [0, 0.3]
    private static let boltFlicker: [CGFloat] = [1.0, 0.45, 0.95, 0.3, 0.7, 0.4, 0.2]
    private static let pixelHueTurns: [CGFloat] = [0, 60, 180, -60]

    static func forEachFireworkLine(
        origin: CGPoint, color: KeyTaoIOSPressFx.Color, seed: Int,
        ageMs: CGFloat, durationMs: CGFloat, visit: (FireworkLine) -> Void
    ) {
        let t = progress(ageMs, durationMs)
        let apex = CGPoint(x: origin.x, y: max(18, origin.y - 54))
        if t < 0.26 {
            let up = KeyTaoIOSPressFx.emphasizedEase(t / 0.26)
            let head = CGPoint(x: mix(origin.x, apex.x, up), y: mix(origin.y, apex.y, up))
            let tail = CGPoint(x: head.x, y: head.y + 14 * (1 - up) + 3)
            visit(FireworkLine(start: tail, end: head, width: 2.4, color: color.toned(turn: 0, white: 0.4)))
            return
        }
        let q = (t - 0.26) / 0.74
        let easeQ = KeyTaoIOSPressFx.emphasizedEase(q)
        let startFrac = mix(0.25, 0.8, q)
        let dropY = 12 * q * q
        let width = mix(2.8, 1, q)
        let alpha = 1 - q * q
        for i in 0..<12 {
            let j = KeyTaoIOSPressFx.jitterValue(particle: i, seed: seed)
            let angle = CGFloat(i) * .pi / 6 + 0.35 * j
            let rx = cos(angle)
            let ry = sin(angle)
            let far = (30 + 20 * j) * easeQ
            let start = CGPoint(x: apex.x + rx * far * startFrac, y: apex.y + ry * far * startFrac + dropY)
            let end = CGPoint(x: apex.x + rx * far, y: apex.y + ry * far + dropY)
            let toned = color.toned(turn: fireworkHueTurns[i % 3], white: fireworkWhiteMixes[i % 3])
            visit(FireworkLine(start: start, end: end, width: width, color: toned.faded(alpha)))
        }
    }

    static func forEachSnowFlake(
        origin: CGPoint, color: KeyTaoIOSPressFx.Color, seed: Int,
        ageMs: CGFloat, durationMs: CGFloat, visit: (SnowFlake) -> Void
    ) {
        let t = progress(ageMs, durationMs)
        for i in 0..<8 {
            let p = (t - 0.05 * CGFloat((3 * i) % 8)) / 0.65
            if p <= 0 || p >= 1 { continue }
            let j = KeyTaoIOSPressFx.jitterValue(particle: i, seed: seed)
            let size = 5 + 7 * KeyTaoIOSPressFx.jitterValue(particle: 3 * i + 4, seed: seed)
            let x = origin.x + (CGFloat(i) / 7 - 0.5) * 104 + 12 * (j - 0.5) + 5 * sin(2 * .pi * (p + j))
            let y = origin.y - 34 + 26 * KeyTaoIOSPressFx.jitterValue(particle: 2 * i + 5, seed: seed) + (40 + 26 * j) * p
            let rotation = j * .pi + 1.2 * p
            let alpha = p < 0.2 ? p / 0.2 : min(1, (1 - p) / 0.4)
            visit(SnowFlake(
                index: i,
                position: CGPoint(x: x, y: y),
                size: size,
                rotation: rotation,
                lineWidth: 1.5 / size,
                color: color.faded(alpha)
            ))
        }
    }

    static func forEachPetal(
        origin: CGPoint, color: KeyTaoIOSPressFx.Color, seed: Int,
        ageMs: CGFloat, durationMs: CGFloat, visit: (Petal) -> Void
    ) {
        let t = progress(ageMs, durationMs)
        let burstEase = KeyTaoIOSPressFx.emphasizedEase(min(1, 2.2 * t))
        let alpha = t < 0.6 ? 1 : (1 - t) / 0.4
        for i in 0..<8 {
            let j = KeyTaoIOSPressFx.jitterValue(particle: i, seed: seed)
            let size = 10 + 5 * KeyTaoIOSPressFx.jitterValue(particle: 3 * i + 4, seed: seed)
            let flip = cos(2 * .pi * (1.1 * t + j))
            let angle = CGFloat(i) * .pi / 4 + 0.6 * j
            let dist = (20 + 22 * j) * burstEase
            let x = origin.x + cos(angle) * dist + 26 * t
            let y = origin.y + sin(angle) * dist + 46 * t * t + 4 * sin(2 * .pi * (t + j))
            let scaleX = size * (abs(flip) < 0.3 ? 0.3 : flip)
            let rotation = j * 2 * .pi + 2.6 * t
            let fill = color.toned(turn: 0, white: petalWhiteMixes[i % 3]).faded(alpha)
            visit(Petal(position: CGPoint(x: x, y: y), scaleX: scaleX, scaleY: size, rotation: rotation, color: fill))
        }
    }

    static func forEachHeart(
        origin: CGPoint, color: KeyTaoIOSPressFx.Color, seed: Int,
        ageMs: CGFloat, durationMs: CGFloat, visit: (Heart) -> Void
    ) {
        let heartSpan = durationMs - 200
        guard heartSpan > 0 else { return }
        for i in 0..<6 {
            let p = progress(ageMs - 40 * CGFloat(i), heartSpan)
            if p <= 0 || p >= 1 { continue }
            let j = KeyTaoIOSPressFx.jitterValue(particle: i, seed: seed)
            let pop = min(max(KeyTaoIOSPressFx.back(min(1, p / 0.3)), 0), 1.3)
            let size = (11 + 8 * KeyTaoIOSPressFx.jitterValue(particle: 3 * i + 4, seed: seed)) * pop
            let x = origin.x + (CGFloat(i) / 5 - 0.5) * 70 + 5 * sin(2 * .pi * (p + j))
            let y = origin.y - 6 - (34 + 30 * j) * KeyTaoIOSPressFx.emphasizedEase(p)
            let rotation = (j - 0.5) * 0.8
            let alpha = p < 0.55 ? 1 : (1 - p) / 0.45
            let fill = color.toned(turn: 0, white: heartWhiteMixes[i % 2]).faded(alpha)
            visit(Heart(index: i, position: CGPoint(x: x, y: y), size: size, rotation: rotation, color: fill))
        }
    }

    static func forEachCoin(
        origin: CGPoint, color: KeyTaoIOSPressFx.Color, seed: Int,
        ageMs: CGFloat, durationMs: CGFloat, visit: (Coin) -> Void
    ) {
        let t = progress(ageMs, durationMs)
        let spreadEase = KeyTaoIOSPressFx.emphasizedEase(min(1, 1.3 * t))
        let arc = (t - 0.4) / 0.4
        let heightFactor = 1 - arc * arc
        let alpha = t < 0.65 ? 1 : (1 - t) / 0.35
        for i in 0..<5 {
            let j = KeyTaoIOSPressFx.jitterValue(particle: i, seed: seed)
            let size = 17 + 5 * KeyTaoIOSPressFx.jitterValue(particle: 3 * i + 4, seed: seed)
            let flip = cos(2 * .pi * (1.6 * t + j))
            let x = origin.x + ((CGFloat(i) / 4 - 0.5) * 128 + 14 * (j - 0.5)) * spreadEase
            let y = origin.y - (30 + 30 * j) * heightFactor
            let scaleX = size * (abs(flip) < 0.18 ? 0.18 : abs(flip))
            let rotation = (j - 0.5) * 0.7
            let fill = color.toned(turn: 0, white: flip > 0 ? 0.25 : 0).faded(alpha)
            visit(Coin(position: CGPoint(x: x, y: y), scaleX: scaleX, scaleY: size, rotation: rotation, color: fill))
        }
    }

    static func forEachLantern(
        origin: CGPoint, color: KeyTaoIOSPressFx.Color, seed: Int,
        ageMs: CGFloat, durationMs: CGFloat, visit: (Lantern) -> Void
    ) {
        let t = progress(ageMs, durationMs)
        let alpha: CGFloat = t < 0.15 ? t / 0.15 : (t < 0.6 ? 1 : (1 - t) / 0.4)
        let easeT = KeyTaoIOSPressFx.emphasizedEase(t)
        let haloColor = color.toned(turn: 25, white: 0.2).faded(0.12 * alpha)
        let bodyColor = color.faded(alpha)
        let coreColor = color.toned(turn: 30, white: 0.6).faded(0.75 * alpha)
        for i in 0..<3 {
            let j = KeyTaoIOSPressFx.jitterValue(particle: i, seed: seed)
            let size = 19 + 7 * KeyTaoIOSPressFx.jitterValue(particle: 3 * i + 4, seed: seed)
            let phase = sin(2 * .pi * (t + j))
            let x = origin.x + (CGFloat(i) / 2 - 0.5) * 78 + 3 * phase
            let y = origin.y - 4 - (30 + 32 * j) * easeT
            let sway = 0.12 * phase
            let coreW = size * 0.42
            let coreH = size * 0.5
            let coreRect = CGRect(
                origin: CGPoint(x: x - coreW / 2, y: y - size * 0.04 - coreH / 2),
                size: CGSize(width: coreW, height: coreH)
            )
            visit(Lantern(
                position: CGPoint(x: x, y: y),
                size: size,
                sway: sway,
                haloColor: haloColor,
                bodyColor: bodyColor,
                coreRect: coreRect,
                coreColor: coreColor
            ))
        }
    }

    static func forEachBoltStroke(
        origin: CGPoint, color: KeyTaoIOSPressFx.Color, seed: Int,
        ageMs: CGFloat, visit: (BoltStroke) -> Void
    ) {
        let step = max(0, Int(floor(ageMs / 55)))
        let flicker = boltFlicker[min(step, boltFlicker.count - 1)]
        let outerColor = color.faded(0.32 * flicker)
        let innerColor = color.toned(turn: 0, white: 0.65).faded(flicker)
        for i in 0..<4 {
            let heading = CGFloat(i) * .pi / 2 + 1.1 * KeyTaoIOSPressFx.jitterValue(particle: i + step, seed: seed)
            let rx = cos(heading)
            let ry = sin(heading)
            let sx = -ry
            let sy = rx
            let reach = 34 + 26 * KeyTaoIOSPressFx.jitterValue(particle: 2 * i + step + 1, seed: seed)
            var points: [CGPoint] = []
            points.reserveCapacity(6)
            points.append(origin)
            for k in 1...5 {
                let sideOffset: CGFloat
                if k == 5 {
                    sideOffset = 0
                } else {
                    let sign: CGFloat = (k % 2 == 1) ? 1 : -1
                    sideOffset = sign * (3 + 6 * KeyTaoIOSPressFx.jitterValue(particle: i + k + step, seed: seed))
                }
                let dist = reach * CGFloat(k) / 5
                points.append(CGPoint(x: origin.x + rx * dist + sx * sideOffset,
                                      y: origin.y + ry * dist + sy * sideOffset))
            }
            visit(BoltStroke(points: points, outerWidth: 6, outerColor: outerColor, innerWidth: 2, innerColor: innerColor))
        }
    }

    static func forEachPixel(
        origin: CGPoint, color: KeyTaoIOSPressFx.Color, seed: Int,
        ageMs: CGFloat, durationMs: CGFloat, visit: (Pixel) -> Void
    ) {
        let t = progress(ageMs, durationMs)
        let easeT = KeyTaoIOSPressFx.emphasizedEase(t)
        let dropY = 16 * t * t
        let alpha = 1 - floor(4 * t) / 4
        for i in 0..<12 {
            let j = KeyTaoIOSPressFx.jitterValue(particle: i, seed: seed)
            let angle = CGFloat(i) * .pi / 6 + 0.5 * j
            let dist = (28 + 26 * j) * easeT
            let ax = origin.x + cos(angle) * dist
            let ay = origin.y + sin(angle) * dist + dropY
            let size: CGFloat = j > 0.5 ? 8 : 5
            let rx = (ax / 4).rounded() * 4 - size / 2
            let ry = (ay / 4).rounded() * 4 - size / 2
            let fill = color.toned(turn: pixelHueTurns[i % 4]).faded(alpha)
            let rect = CGRect(origin: CGPoint(x: rx, y: ry), size: CGSize(width: size, height: size))
            visit(Pixel(rect: rect, color: fill))
        }
    }

    private static func progress(_ timeMs: CGFloat, _ durationMs: CGFloat) -> CGFloat {
        durationMs > 0 ? min(max(timeMs / durationMs, 0), 1) : 1
    }
}

private func fraction(_ time: TimeInterval, _ duration: CGFloat) -> CGFloat {
    duration > 0 ? min(max(CGFloat(time * 1000) / duration, 0), 1) : 1
}

private func mix(_ from: CGFloat, _ to: CGFloat, _ amount: CGFloat) -> CGFloat {
    from + (to - from) * amount
}
