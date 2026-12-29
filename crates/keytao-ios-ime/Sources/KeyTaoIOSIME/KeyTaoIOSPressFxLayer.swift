import UIKit
import os

final class KeyTaoIOSPressFxLayer {
    private struct SnapshotMotion {
        let pulseID: Int
        let distance: CGFloat
        let eased: Bool
        let target: KeyTaoIOSNeighborTimelines.Target
    }

    private struct SnapshotTarget {
        let rect: CGRect
        var motions: [SnapshotMotion]
    }

    private struct Snapshot {
        let layer: CALayer
        let rect: CGRect
        let bytes: Int
    }

    private weak var parent: CALayer?
    private var fxHost: CALayer?
    private var snapHost: CALayer?
    private var bursts = KeyTaoIOSOverlayBursts()
    private var slots = KeyTaoIOSOverlayLayerSlots()
    private var layers: [CALayer] = []
    private var motionObserver: NSObjectProtocol?
    private var timelines = KeyTaoIOSNeighborTimelines()
    private var snapshotTargets: [Int: SnapshotTarget] = [:]
    private var snapshots: [Int: Snapshot] = [:]
    private var freeSnapshotLayers: [CALayer] = []
    private var pendingSnapshots: [Int] = []
    private var snapshotBudget = KeyTaoIOSSnapshotBudget()
    private var invalidateSnapshots: ((CGRect) -> Void)?
    private var sessionEnd: DispatchWorkItem?
    private var sessionDeadline: TimeInterval?
    private var snapshotMemoryWarning = false
    private weak var shakeLayer: CALayer?

    var hasPendingSnapshots: Bool { !pendingSnapshots.isEmpty }
    var hasSnapshotSession: Bool { !snapshotTargets.isEmpty }

    private static let frameRate = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
    private static let linear = CAMediaTimingFunction(name: .linear)
    private static let easeOut = CAMediaTimingFunction(controlPoints: 1.0 / 3, 1, 2.0 / 3, 1)
    private static let fall = CAMediaTimingFunction(controlPoints: 1.0 / 3, 0, 2.0 / 3, 1.0 / 3)
    // Explicit types: the CI Swift toolchain timed out inferring the literal map.
    private static let confettiRGB: [Int] = [0xff6fa5, 0x3ccfa8, 0xffc93c, 0x6c8cff, 0xb98cff]
    private static let confetti: [CGColor] = confettiRGB.map { (rgb: Int) -> CGColor in
        let red: CGFloat = CGFloat((rgb >> 16) & 255) / 255
        let green: CGFloat = CGFloat((rgb >> 8) & 255) / 255
        let blue: CGFloat = CGFloat(rgb & 255) / 255
        return UIColor(red: red, green: green, blue: blue, alpha: 1).cgColor
    }
    private static let star: CGPath = {
        let path = CGMutablePath()
        path.addLines(between: [CGPoint(x: 0, y: -0.5), CGPoint(x: 0.12, y: -0.12), CGPoint(x: 0.5, y: 0),
                                CGPoint(x: 0.12, y: 0.12), CGPoint(x: 0, y: 0.5), CGPoint(x: -0.12, y: 0.12),
                                CGPoint(x: -0.5, y: 0), CGPoint(x: -0.12, y: -0.12)])
        path.closeSubpath()
        return path
    }()

    init(parent: CALayer) {
        self.parent = parent
        motionObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            if UIAccessibility.isReduceMotionEnabled { self?.clear() }
        }
    }

    deinit {
        if let motionObserver { NotificationCenter.default.removeObserver(motionObserver) }
        sessionEnd?.cancel()
        shakeLayer?.removeAnimation(forKey: KeyTaoIOSNeighborTimelines.shakeAnimationKey)
        fxHost?.removeFromSuperlayer()
        snapHost?.removeFromSuperlayer()
    }

    func clear() {
        clearNeighbors()
        bursts.clear()
        slots = KeyTaoIOSOverlayLayerSlots()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in layers {
            layer.removeAllAnimations()
            layer.removeFromSuperlayer()
        }
        layers.removeAll()
        CATransaction.commit()
    }

    func startNeighbors(
        _ fx: KeyTaoIOSPressFx, keyIndex: Int, origin: CGPoint, rect: CGRect, keyboardBounds: CGRect,
        targets: [Int: CGRect], allowsSnapshots: Bool, shakeLayer: CALayer?, now: TimeInterval = CACurrentMediaTime(),
        invalidate: @escaping (CGRect) -> Void
    ) -> Bool {
        guard !UIAccessibility.isReduceMotionEnabled, fx.duration > 0 else { return false }
        let previous = Set(snapshotPulses.map(\.id))
        let hasMemory = (allowsSnapshots || hasSnapshotSession) && !snapshotMemoryWarning && Self.hasSnapshotMemory
        if !hasMemory && hasSnapshotSession { clearSnapshotSession() }
        timelines.start(fx, keyIndex: keyIndex, origin: origin, keyRect: rect, keyboardRect: keyboardBounds, now: now,
                        allowsSnapshots: allowsSnapshots && hasMemory, allowsShake: shakeLayer != nil)
        if let shakeLayer, fx.neighbors == .shake, let shake = timelines.shake {
            restartShake(shake, on: shakeLayer)
        }
        let added = snapshotPulses.filter { !previous.contains($0.id) }
        if !added.isEmpty || previous.count != snapshotPulses.count {
            invalidateSnapshots = invalidate
            updateSnapshotTargets(now: now, added: added, geometry: targets)
        }
        return hasPendingSnapshots
    }

    func isKeySuppressed(_ index: Int) -> Bool { snapshots[index] != nil }

    func markSnapshotsStale() -> Bool {
        guard hasSnapshotSession else { return false }
        pendingSnapshots = orderedSnapshots(snapshotTargets.keys, now: CACurrentMediaTime())
        return hasPendingSnapshots
    }

    func pruneSnapshots(where invalid: (Int) -> Bool) {
        let dropped = snapshotTargets.keys.filter(invalid)
        guard !dropped.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var dirty = CGRect.null
        for index in dropped {
            snapshotTargets[index] = nil
            dirty = dirty.union(removeSnapshot(index))
        }
        pendingSnapshots.removeAll { snapshotTargets[$0] == nil }
        invalidateSnapshotRect(dirty)
        scheduleSessionEnd()
    }

    func drainSnapshots(scale: CGFloat, drawingBounds: (Int) -> CGRect?, draw: (Int) -> Void) -> Bool {
        guard hasPendingSnapshots, let parent else { return false }
        guard !UIAccessibility.isReduceMotionEnabled, !snapshotMemoryWarning else {
            clearSnapshotSession()
            return false
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.preferredRange = .standard
        format.opaque = false
        snapshotBudget.beginTick()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var dirty = CGRect.null
        var processed = 0
        for index in pendingSnapshots {
            if snapshotBudget.renders == KeyTaoIOSSnapshotBudget.renderLimit { break }
            guard Self.hasSnapshotMemory else {
                clearSnapshotSession(additionalDirty: dirty)
                return false
            }
            processed += 1
            dirty = dirty.union(removeSnapshot(index))
            guard let target = snapshotTargets[index], let drawingRect = drawingBounds(index),
                  !drawingRect.isEmpty, target.motions.contains(where: { $0.target.expiry > CACurrentMediaTime() }),
                  snapshots.count < Self.snapshotLayerLimit else {
                snapshotTargets[index] = nil
                continue
            }
            let pixelRect = drawingRect.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
            let frame = pixelRect.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            // Bitmap rows may be padded to a 64-byte boundary.
            let rowBytes = (Int(pixelRect.width) * 4 + 63) / 64 * 64
            let bytes = rowBytes * Int(pixelRect.height)
            guard snapshotBudget.reserve(bytes: bytes) else {
                snapshotTargets[index] = nil
                continue
            }
            let image = autoreleasepool {
                UIGraphicsImageRenderer(size: frame.size, format: format).image { renderer in
                    renderer.cgContext.translateBy(x: -frame.minX, y: -frame.minY)
                    draw(index)
                }.cgImage
            }
            guard let image, image.bytesPerRow * image.height <= bytes else {
                snapshotBudget.release(bytes: bytes)
                snapshotTargets[index] = nil
                continue
            }
            let layer = freeSnapshotLayers.popLast() ?? CALayer()
            layer.contents = image
            layer.contentsScale = scale
            layer.bounds = CGRect(origin: .zero, size: frame.size)
            layer.anchorPoint = CGPoint(x: (target.rect.midX - frame.minX) / frame.width,
                                        y: (target.rect.midY - frame.minY) / frame.height)
            layer.position = CGPoint(x: target.rect.midX, y: target.rect.midY)
            snapshotHost(in: parent).addSublayer(layer)
            animateSnapshot(layer, motions: target.motions)
            snapshots[index] = Snapshot(layer: layer, rect: frame, bytes: bytes)
            dirty = dirty.union(frame)
        }
        pendingSnapshots.removeFirst(processed)
        invalidateSnapshotRect(dirty)
        scheduleSessionEnd()
        return hasPendingSnapshots
    }

    func clearNeighbors() {
        clearSnapshotSession()
        shakeLayer?.removeAnimation(forKey: KeyTaoIOSNeighborTimelines.shakeAnimationKey)
        shakeLayer = nil
        timelines = KeyTaoIOSNeighborTimelines()
    }

    func memoryWarning() {
        snapshotMemoryWarning = true
        clearSnapshotSession()
    }

    private static let snapshotLayerLimit = 80

    private static var hasSnapshotMemory: Bool { os_proc_available_memory() >= 16 * 1_024 * 1_024 }

    private var snapshotPulses: [KeyTaoIOSNeighborTimelines.Pulse] {
        timelines.near + [timelines.domino, timelines.wave].compactMap { $0 }
    }

    private func updateSnapshotTargets(
        now: TimeInterval, added: [KeyTaoIOSNeighborTimelines.Pulse] = [], geometry: [Int: CGRect] = [:]
    ) {
        let active = Set(snapshotPulses.map(\.id))
        var changed = Set<Int>()
        for (index, record) in snapshotTargets {
            let live = record.motions.filter { active.contains($0.pulseID) && $0.target.expiry > now }
            if live.count != record.motions.count {
                snapshotTargets[index]?.motions = live
                changed.insert(index)
            }
        }
        for pulse in added {
            for (index, rect) in geometry where index != pulse.sourceKey {
                let center = CGPoint(x: rect.midX, y: rect.midY)
                guard let target = pulse.target(at: center) else { continue }
                let distance = hypot(center.x - pulse.origin.x, center.y - pulse.origin.y)
                let motion = SnapshotMotion(pulseID: pulse.id, distance: distance,
                                            eased: pulse.kind == .avoid || pulse.kind == .shrink, target: target)
                snapshotTargets[index, default: SnapshotTarget(rect: rect, motions: [])].motions.append(motion)
                changed.insert(index)
            }
        }
        if !changed.isEmpty {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            var dirty = CGRect.null
            var pending = Set(pendingSnapshots)
            for index in changed {
                guard let motions = snapshotTargets[index]?.motions, !motions.isEmpty else {
                    snapshotTargets[index] = nil
                    pending.remove(index)
                    dirty = dirty.union(removeSnapshot(index))
                    continue
                }
                if let snapshot = snapshots[index] { animateSnapshot(snapshot.layer, motions: motions) }
                else { pending.insert(index) }
            }
            pendingSnapshots = orderedSnapshots(pending, now: now)
            invalidateSnapshotRect(dirty)
        }
        scheduleSessionEnd()
    }

    private func orderedSnapshots(_ keys: some Sequence<Int>, now: TimeInterval) -> [Int] {
        keys.compactMap { index -> (Int, TimeInterval, CGFloat)? in
            guard let motions = snapshotTargets[index]?.motions,
                  let first = motions.lazy.filter({ $0.target.expiry > now }).min(by: {
                      (max($0.target.beginTime, now), $0.distance) < (max($1.target.beginTime, now), $1.distance)
                  })
            else { return nil }
            return (index, max(first.target.beginTime, now), first.distance)
        }.sorted { ($0.1, $0.2, $0.0) < ($1.1, $1.2, $1.0) }.map { $0.0 }
    }

    private func removeSnapshot(_ index: Int) -> CGRect {
        guard let snapshot = snapshots.removeValue(forKey: index) else { return .null }
        snapshot.layer.contents = nil
        snapshot.layer.removeAllAnimations()
        snapshot.layer.removeFromSuperlayer()
        freeSnapshotLayers.append(snapshot.layer)
        snapshotBudget.release(bytes: snapshot.bytes)
        return snapshot.rect
    }

    private func invalidateSnapshotRect(_ dirty: CGRect) {
        if !dirty.isNull { invalidateSnapshots?(dirty) }
    }

    private func scheduleSessionEnd() {
        let expiry = snapshotTargets.values.lazy.flatMap(\.motions).map(\.target.expiry).max()
        guard let expiry else {
            clearSnapshotSession()
            return
        }
        if sessionDeadline == expiry { return }
        sessionEnd?.cancel()
        let finish = DispatchWorkItem { [weak self] in self?.clearSnapshotSession() }
        sessionEnd = finish
        sessionDeadline = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, expiry - CACurrentMediaTime()), execute: finish)
    }

    private func clearSnapshotSession(additionalDirty: CGRect = .null) {
        sessionEnd?.cancel()
        sessionEnd = nil
        sessionDeadline = nil
        timelines.clearSnapshots()
        snapshotTargets.removeAll(keepingCapacity: true)
        pendingSnapshots.removeAll(keepingCapacity: true)
        var dirty = additionalDirty
        if !snapshots.isEmpty {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for index in Array(snapshots.keys) { dirty = dirty.union(removeSnapshot(index)) }
            CATransaction.commit()
        }
        invalidateSnapshotRect(dirty)
        invalidateSnapshots = nil
    }

    private func restartShake(_ pulse: KeyTaoIOSNeighborTimelines.Pulse, on layer: CALayer) {
        let key = KeyTaoIOSNeighborTimelines.shakeAnimationKey
        shakeLayer?.removeAnimation(forKey: key)
        shakeLayer = layer
        let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
        animation.values = KeyTaoIOSNeighborTimelines.shakeOffsets
        animation.calculationMode = .linear
        animation.isAdditive = true
        animation.beginTime = layer.convertTime(pulse.started, from: nil)
        animation.duration = pulse.duration
        animation.preferredFrameRateRange = Self.frameRate
        layer.add(animation, forKey: key)
    }

    private func animateSnapshot(_ layer: CALayer, motions: [SnapshotMotion]) {
        let targets = motions.map(\.target)
        guard let begin = targets.map(\.beginTime).min(), let end = targets.map(\.expiry).max(), begin < end else { return }
        var knots = Set(targets.flatMap { [$0.beginTime, $0.peakTime, $0.expiry] })
        if targets.count > 1 {
            // Evaluate overlapping motions together so the additive transform respects the clamps.
            for index in 0..<Int(ceil((end - begin) * 60)) { knots.insert(begin + Double(index) / 60) }
        }
        let times = knots.sorted()
        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = times.map { time in
            let motion = KeyTaoIOSNeighborTimelines.transform(for: targets, at: time)
            var transform = CATransform3DMakeScale(motion.scale, motion.scale, 1)
            transform.m41 = motion.x
            transform.m42 = motion.y
            return NSValue(caTransform3D: transform)
        }
        animation.keyTimes = times.map { NSNumber(value: ($0 - begin) / (end - begin)) }
        if motions.count == 1, motions[0].eased { animation.timingFunctions = [Self.easeOut, Self.easeOut] }
        animation.calculationMode = .linear
        animation.isAdditive = true
        animation.beginTime = layer.convertTime(begin, from: nil)
        animation.duration = end - begin
        animation.preferredFrameRateRange = Self.frameRate
        layer.add(animation, forKey: "keytao.fx.neighbors")
    }

    func spawn(
        _ fx: KeyTaoIOSPressFx, rect: CGRect, origin: CGPoint, radius: CGFloat = 0, seed: Int = 0,
        glyph: String? = nil, font: UIFont? = nil, target: CGPoint? = nil, contentsScale: CGFloat = 1,
        now: TimeInterval = CACurrentMediaTime()
    ) {
        guard !UIAccessibility.isReduceMotionEnabled, let rgba = fx.color, let parent else { return }
        let color = UIColor(red: rgba.red, green: rgba.green, blue: rgba.blue, alpha: rgba.alpha).cgColor
        guard let insertion = bursts.insert(fx, now: now) else { return }
        let burst = insertion.burst
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let duration = burst.duration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let fxHost = overlayHost(in: parent)
        if let evicted = insertion.evicted {
            slots.release(burstID: evicted.id) { index in layers[index].removeAllAnimations() }
            if evicted.overlay == .wave && burst.overlay != .wave && timelines.wave != nil {
                timelines.clearWave()
                updateSnapshotTargets(now: now)
            }
        }

        func layer(_ kind: KeyTaoIOSOverlayLayerSlots.Kind, index: Int = 0,
                   expiry: TimeInterval = 0) -> CALayer? {
            acquire(kind, in: fxHost, burst: burst, index: index, expiry: expiry == 0 ? burst.expiry : expiry, now: now)
        }
        func jitter(_ i: Int) -> CGFloat {
            KeyTaoIOSPressFx.jitter[(i + seed) % KeyTaoIOSPressFx.jitter.count]
        }
        func fade(_ alpha: CGFloat = 1) -> CABasicAnimation { Self.basic("opacity", alpha, 0) }
        switch burst.overlay {
        case .none:
            break
        case .ring:
            guard let layer = layer(.plain) else { return }
            let corner = min(radius, min(rect.width, rect.height) / 2)
            Self.ring(layer, center: center, size: rect.size, endSize: CGSize(width: 1.7 * rect.width, height: 1.7 * rect.height),
                      corner: corner, endCorner: 1.7 * corner, color: color, stroke: 2, alpha: 0.9, at: now, duration: duration)
        case .sparkle, .confetti:
            let confetti = burst.overlay == .confetti
            for i in 0..<burst.primitiveCount {
                guard let layer = layer(.plain, index: i) else { break }
                let j = jitter(i)
                let angle = CGFloat(i) * .pi / (confetti ? 6 : 4) + 0.5 * j
                let distance = 30 + 22 * j
                let end = CGPoint(x: origin.x + cos(angle) * distance, y: origin.y + sin(angle) * distance)
                layer.bounds.size = confetti ? CGSize(width: 5, height: 9) : CGSize(width: 6, height: 6)
                layer.cornerRadius = confetti ? 0 : 3
                layer.backgroundColor = confetti ? Self.confetti[i % Self.confetti.count] : color
                let rotation = j * 2 * .pi
                let motion: [CAAnimation]
                if confetti {
                    layer.position = CGPoint(x: end.x, y: end.y + 18)
                    layer.transform = CATransform3DMakeRotation(rotation, 0, 0, 1)
                    let fall = Self.basic("position", NSValue(cgPoint: CGPoint(x: 0, y: -18)),
                                          NSValue(cgPoint: .zero), timing: Self.fall)
                    fall.isAdditive = true
                    let start = CGPoint(x: origin.x, y: origin.y + 18)
                    motion = [Self.move(from: start, to: layer.position, timing: Self.easeOut), fall,
                              Self.basic("transform.rotation.z", 0, rotation)]
                } else {
                    layer.position = end
                    layer.transform = CATransform3DMakeScale(0.5, 0.5, 1)
                    motion = [Self.move(from: origin, to: end, timing: Self.easeOut), Self.basic("transform.scale", 1, 0.5)]
                }
                Self.run(layer, motion + [fade()], at: now, duration: duration)
            }
        case .stars:
            let starLife = duration - 0.16
            for i in 0..<burst.primitiveCount {
                let start = now + 0.040 * Double(i)
                guard let layer = layer(.shape, index: i, expiry: start + starLife) as? CAShapeLayer else { break }
                let j = jitter(i)
                let size = 10 + 8 * j
                layer.bounds = CGRect(x: -0.5, y: -0.5, width: 1, height: 1)
                layer.path = Self.star
                layer.fillColor = color
                layer.position = CGPoint(x: center.x + (j - 0.5) * 1.8 * rect.width,
                                         y: center.y + (jitter(2 * i + 8) - 0.5) * 1.6 * rect.height)
                layer.transform = CATransform3DScale(CATransform3DMakeRotation(.pi / 2, 0, 0, 1), size, size, 1)
                let opacity = CAKeyframeAnimation(keyPath: "opacity")
                opacity.values = [0, 1, 0]
                opacity.keyTimes = [0, 0.3, 1]
                opacity.timingFunctions = [Self.linear, Self.linear]
                Self.run(layer, [opacity, Self.basic("transform.scale", 0.2 * size, size),
                                 Self.basic("transform.rotation.z", 0, CGFloat.pi / 2)], at: start, duration: starLife)
            }
        case .wave:
            guard let layer = layer(.plain) else { return }
            let bounds = fxHost.bounds
            let end = hypot(max(abs(origin.x - bounds.minX), abs(origin.x - bounds.maxX)),
                            max(abs(origin.y - bounds.minY), abs(origin.y - bounds.maxY)))
            Self.ring(layer, center: origin, size: .zero, endSize: CGSize(width: 2 * end, height: 2 * end),
                      corner: 0, endCorner: end, color: color, stroke: 3, alpha: 0.8, at: now, duration: duration)
        case .ink:
            for i in 0..<burst.primitiveCount {
                guard let layer = layer(.shape, index: i) as? CAShapeLayer else { break }
                let j = jitter(i)
                let width = rect.width * (0.9 + 0.7 * j)
                let height = width * (0.8 + 0.4 * j)
                layer.bounds = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
                layer.path = CGPath(ellipseIn: layer.bounds, transform: nil)
                layer.fillColor = color
                layer.position = origin
                layer.transform = CATransform3DScale(CATransform3DMakeRotation(j * 2 * .pi, 0, 0, 1), 1.3, 1.3, 1)
                let scale = Self.basic("transform.scale", 0.2, 1.3)
                scale.duration = TimeInterval(fx.lifetime(2.4)) / 1_000
                Self.run(layer, [scale, fade(0.35)], at: now, duration: duration)
            }
        case .bubble, .charFly:
            guard let glyph, let font, let layer = layer(.text) else { return }
            let end = target ?? CGPoint(x: center.x, y: center.y - 40)
            let scale: CGFloat = burst.overlay == .bubble ? 1.4 : 0.6
            let uiColor = UIColor(cgColor: color)
            let boxSize: CGSize
            if KeyTaoIOSTextMetrics.isIconFont(font) {
                let size = (glyph as NSString).size(withAttributes: [.font: font])
                boxSize = CGSize(width: ceil(size.width) + 2, height: ceil(size.height) + 2)
            } else {
                let metrics = KeyTaoIOSTextMetrics.metrics(for: font)
                let width = ceil(KeyTaoIOSTextMetrics.measureWidth(glyph, font: font))
                let height = ceil(metrics.requiredBoxHeight(forPointSize: font.pointSize))
                boxSize = CGSize(width: max(2, width + 4), height: max(2, height + 4))
            }
            let format = UIGraphicsImageRendererFormat()
            format.scale = max(1, contentsScale)
            format.opaque = false
            let rendered = UIGraphicsImageRenderer(size: boxSize, format: format).image { _ in
                KeyTaoIOSTextMetrics.drawText(
                    glyph,
                    in: CGRect(origin: .zero, size: boxSize),
                    color: uiColor,
                    font: font,
                    alignment: .center
                )
            }
            layer.contents = rendered.cgImage
            layer.contentsScale = max(1, contentsScale)
            layer.contentsGravity = .resizeAspect
            layer.bounds = CGRect(origin: .zero, size: boxSize)
            layer.position = end
            layer.transform = CATransform3DMakeScale(scale, scale, 1)
            Self.run(layer, [Self.move(from: center, to: end, timing: target == nil ? Self.linear : Self.easeOut),
                             Self.basic("transform.scale", 1, scale), fade()], at: now, duration: duration)
        }
    }

    private func overlayHost(in parent: CALayer) -> CALayer {
        if let fxHost { return fxHost }
        let host = CALayer()
        host.frame = parent.bounds
        host.masksToBounds = true
        if let snapHost { parent.insertSublayer(host, above: snapHost) }
        else { parent.insertSublayer(host, at: 0) }
        fxHost = host
        return host
    }

    private func snapshotHost(in parent: CALayer) -> CALayer {
        if let snapHost { return snapHost }
        let host = CALayer()
        host.frame = parent.bounds
        host.masksToBounds = true
        if let fxHost { parent.insertSublayer(host, below: fxHost) }
        else { parent.insertSublayer(host, at: 0) }
        snapHost = host
        return host
    }

    private func acquire(_ kind: KeyTaoIOSOverlayLayerSlots.Kind, in host: CALayer, burst: KeyTaoIOSOverlayBursts.Burst,
                         index: Int, expiry: TimeInterval, now: TimeInterval) -> CALayer? {
        guard let slot = slots.acquire(kind: kind, burstID: burst.id, expiry: expiry, now: now) else { return nil }
        let previous = slot < layers.count ? layers[slot] : nil
        let layer: CALayer
        switch kind {
        case .plain: layer = previous.flatMap { type(of: $0) == CALayer.self ? $0 : nil } ?? CALayer()
        case .shape: layer = (previous as? CAShapeLayer) ?? CAShapeLayer()
        case .text: layer = (previous as? GlyphLayer) ?? GlyphLayer()
        }
        if previous !== layer {
            previous?.removeFromSuperlayer()
            if previous == nil { layers.append(layer) } else { layers[slot] = layer }
            host.addSublayer(layer)
        }
        layer.removeAllAnimations()
        layer.opacity = 0
        layer.bounds = .zero
        layer.contents = nil
        layer.cornerRadius = 0
        layer.borderWidth = 0
        layer.backgroundColor = nil
        layer.transform = CATransform3DIdentity
        layer.zPosition = CGFloat(burst.id) * 12 + CGFloat(index)
        return layer
    }

    private static func basic(_ path: String, _ from: Any, _ to: Any,
                              timing: CAMediaTimingFunction = linear) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: path)
        animation.fromValue = from
        animation.toValue = to
        animation.timingFunction = timing
        return animation
    }

    private static func move(from: CGPoint, to: CGPoint, timing: CAMediaTimingFunction) -> CABasicAnimation {
        basic("position", NSValue(cgPoint: from), NSValue(cgPoint: to), timing: timing)
    }

    private static func run(_ layer: CALayer, _ animations: [CAAnimation], at start: TimeInterval, duration: TimeInterval) {
        for animation in animations {
            if animation.duration == 0 { animation.duration = duration }
            animation.preferredFrameRateRange = frameRate
            animation.fillMode = .both
        }
        let group = CAAnimationGroup()
        group.animations = animations
        group.beginTime = layer.convertTime(start, from: nil)
        group.duration = duration
        group.timingFunction = linear
        group.fillMode = .backwards
        group.preferredFrameRateRange = frameRate
        layer.add(group, forKey: "keytao.fx.overlay")
    }

    private static func ring(_ layer: CALayer, center: CGPoint, size: CGSize, endSize: CGSize, corner: CGFloat,
                             endCorner: CGFloat, color: CGColor, stroke: CGFloat, alpha: CGFloat,
                             at start: TimeInterval, duration: TimeInterval) {
        // A border is inset, so its outer edge extends half a stroke beyond the preview path.
        let from = CGRect(x: 0, y: 0, width: size.width + stroke, height: size.height + stroke)
        let to = CGRect(x: 0, y: 0, width: endSize.width + stroke, height: endSize.height + stroke)
        layer.position = center
        layer.bounds = to
        layer.cornerRadius = endCorner + stroke / 2
        layer.borderColor = color
        layer.borderWidth = stroke
        run(layer, [basic("bounds", NSValue(cgRect: from), NSValue(cgRect: to)),
                    basic("cornerRadius", corner + stroke / 2, layer.cornerRadius), basic("opacity", alpha, 0)],
            at: start, duration: duration)
    }

    private final class GlyphLayer: CALayer {}
}
