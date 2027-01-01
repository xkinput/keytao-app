import Foundation

struct KeyTaoIOSBarGeometry: Equatable {
    let inset: CGFloat
    let itemTop: CGFloat
    let itemHeight: CGFloat
}

struct KeyTaoIOSRowLayout: Equatable {
    let startOffset: CGFloat
    let rowHeight: CGFloat
    let verticalGap: CGFloat
    let barInset: CGFloat
}

struct KeyTaoIOSKeySlot: Equatable {
    let weight: CGFloat
    let gapLeft: CGFloat
    let gapRight: CGFloat

    init(weight: CGFloat? = nil, gapLeft: CGFloat? = nil, gapRight: CGFloat? = nil) {
        self.weight = max(weight ?? 1, 0.25)
        self.gapLeft = KeyTaoIOSKeyboardSizing.sanitizedKeyGap(gapLeft) ?? 0
        self.gapRight = KeyTaoIOSKeyboardSizing.sanitizedKeyGap(gapRight) ?? 0
    }

    var placeWeight: CGFloat { gapLeft + weight + gapRight }
}

enum KeyTaoIOSKeyboardSizing {
    static let minimumLandscapeKeyHeight: CGFloat = 32
    static let minimumPortraitKeyHeight: CGFloat = 36

    static func sanitizedKeyGap(_ value: CGFloat?) -> CGFloat? {
        guard let value, value.isFinite else { return nil }
        let clamped = min(max(value, 0), 3)
        return clamped > 0 ? clamped : nil
    }

    static func barGeometry(
        barHeight: CGFloat,
        verticalGap: CGFloat,
        keyInsetY: CGFloat = 0
    ) -> KeyTaoIOSBarGeometry {
        let height = max(0, barHeight)
        let iy = max(0, keyInsetY)
        let maxInset = max(0, (height - 30) / 2)
        let inset = min(maxInset, max(4, max(0, verticalGap) + iy))
        return KeyTaoIOSBarGeometry(
            inset: inset,
            itemTop: inset,
            itemHeight: max(0, height - 2 * inset)
        )
    }

    static func rowLayout(
        availableHeight: CGFloat,
        rowCount: Int,
        verticalGap: CGFloat,
        barHeight: CGFloat,
        minimumRowHeight: CGFloat = minimumPortraitKeyHeight,
        includeStartOffset: Bool = true,
        keyInsetY: CGFloat = 0
    ) -> KeyTaoIOSRowLayout {
        let rows = CGFloat(max(1, rowCount))
        let height = max(0, availableHeight)
        let configuredGap = max(0, verticalGap)
        let iy = max(0, keyInsetY)
        let initialBar = barGeometry(barHeight: barHeight, verticalGap: configuredGap, keyInsetY: iy)
        let initialStart = includeStartOffset ? max(0, configuredGap + iy - initialBar.inset) : 0
        let initialRowHeight = (height - initialStart - rows * configuredGap) / rows
        if initialRowHeight >= minimumRowHeight {
            return KeyTaoIOSRowLayout(
                startOffset: initialStart,
                rowHeight: initialRowHeight,
                verticalGap: configuredGap,
                barInset: initialBar.inset
            )
        }
        let floorGap = min(configuredGap, 2)
        let fittedGap = min(configuredGap, max(floorGap, (height - rows * minimumRowHeight) / rows))
        let fittedBar = barGeometry(barHeight: barHeight, verticalGap: fittedGap, keyInsetY: iy)
        let fittedStart = includeStartOffset ? max(0, fittedGap + iy - fittedBar.inset) : 0
        let fittedRowHeight = max(0, (height - fittedStart - rows * fittedGap) / rows)
        return KeyTaoIOSRowLayout(
            startOffset: fittedStart,
            rowHeight: fittedRowHeight,
            verticalGap: fittedGap,
            barInset: fittedBar.inset
        )
    }

    static func defaultHeights(
        screenHeight: CGFloat,
        wide: Bool = false,
        candidateBarHeight: CGFloat,
        rowCount: Int,
        verticalGap: CGFloat,
        bottomInset: CGFloat
    ) -> (keyboard: CGFloat, verticalGap: CGFloat) {
        let range: ClosedRange<CGFloat> = wide ? 280...324 : 240...280
        let totalHeight = min(range.upperBound, max(range.lowerBound, (screenHeight * 0.15 + 152).rounded()))
        let rows = CGFloat(max(1, rowCount))
        let preferredKeyHeight: CGFloat = rowCount <= 4 ? 44 : 36
        let keyboard = max(totalHeight - candidateBarHeight, preferredKeyHeight * rows + bottomInset)
        // Shrink gaps first so compact phones keep a comfortable key height.
        let gap = min(verticalGap, (keyboard - preferredKeyHeight * rows - bottomInset) / rows)
        return (keyboard, max(0, gap))
    }

    static func compactLandscapeHeights(
        screenHeight: CGFloat,
        keyboardHeight: CGFloat,
        candidateBarHeight: CGFloat,
        rowCount: Int,
        verticalGap: CGFloat
    ) -> (keyboard: CGFloat, candidateBar: CGFloat, verticalGap: CGFloat) {
        guard screenHeight > 0, keyboardHeight > 0 else {
            return (keyboardHeight, candidateBarHeight, verticalGap)
        }
        let totalHeight = keyboardHeight + candidateBarHeight
        let targetHeight = min(totalHeight, screenHeight * 0.55)
        let candidateHeight = min(candidateBarHeight, max(32, candidateBarHeight * targetHeight / totalHeight))
        let rows = CGFloat(max(1, rowCount))
        let targetKeyboardHeight = targetHeight - candidateHeight
        let minimumKeyboardHeight = minimumLandscapeKeyHeight * rows
        let gap = min(
            verticalGap * targetKeyboardHeight / keyboardHeight,
            max(0, (targetKeyboardHeight - minimumKeyboardHeight) / rows)
        )
        // Reduce gaps before compromising tappable keys on short screens.
        return (max(targetKeyboardHeight, minimumKeyboardHeight), candidateHeight, gap)
    }
}

/// Which orientation a floating / one-handed keyboard profile belongs to.
///
/// `keytao-theme::mobile_layout` sanitises the shared layout with a different
/// floor per orientation (portrait `0.70`, landscape `0.45`), so iOS has to
/// accept the same ranges. Clamping both orientations to `0.70` would silently
/// widen a landscape keyboard that Android renders exactly as `keyboard.yaml`
/// asked for.
///
/// Everything in this file stays free of UIKit so that the decode and clamp
/// rules can be exercised by `Tests/FloatingLayoutTests` on the host toolchain.
public enum KeyTaoFloatingOrientation: String, Codable, Equatable {
    case portrait
    case landscape

    public init(isLandscape: Bool) {
        self = isLandscape ? .landscape : .portrait
    }

    public var minimumScale: CGFloat {
        switch self {
        case .portrait:
            return 0.70
        case .landscape:
            return 0.45
        }
    }

    public var maximumScale: CGFloat {
        1
    }
}

/// Deliberately `Encodable` only: the clamp depends on the orientation, which a
/// bare `Decoder` cannot supply. `KeyTaoFloatingKeyboardConfig` decodes the raw
/// numbers and runs them through this initialiser with the right orientation.
public struct KeyTaoFloatingKeyboardProfile: Encodable, Equatable {
    public var enabled: Bool
    public var scale: CGFloat

    public init(enabled: Bool, scale: CGFloat, orientation: KeyTaoFloatingOrientation) {
        self.enabled = enabled
        // keyboard.yaml may spell the scale as a percentage.
        let ratio = scale > 1.5 ? scale / 100 : scale
        self.scale = Swift.min(Swift.max(ratio, orientation.minimumScale), orientation.maximumScale)
    }
}

public struct KeyTaoFloatingKeyboardConfig: Codable, Equatable {
    /// Shared-layer defaults, mirroring `MobileFloatingLayout::default()`.
    public static let defaultMargin: CGFloat = 8
    public static let defaultPortraitScale: CGFloat = 0.88
    public static let defaultLandscapeScale: CGFloat = 0.62
    public static let defaultHeightScale: CGFloat = 1.0

    public var marginDp: CGFloat
    public var portrait: KeyTaoFloatingKeyboardProfile
    public var landscape: KeyTaoFloatingKeyboardProfile

    private enum CodingKeys: String, CodingKey {
        case margin
        case marginDp
        case portrait
        case landscape
    }

    public init(
        marginDp: CGFloat = KeyTaoFloatingKeyboardConfig.defaultMargin,
        portrait: KeyTaoFloatingKeyboardProfile = .init(
            enabled: false,
            scale: KeyTaoFloatingKeyboardConfig.defaultPortraitScale,
            orientation: .portrait
        ),
        landscape: KeyTaoFloatingKeyboardProfile = .init(
            enabled: true,
            scale: KeyTaoFloatingKeyboardConfig.defaultLandscapeScale,
            orientation: .landscape
        )
    ) {
        self.marginDp = Swift.min(Swift.max(marginDp, 0), 24)
        self.portrait = portrait
        self.landscape = landscape
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let margin = (try? container.decode(CGFloat.self, forKey: .margin))
            ?? (try? container.decode(CGFloat.self, forKey: .marginDp))
            ?? Self.defaultMargin
        let portrait = (try? container.decode(KeyTaoPartialFloatingProfile.self, forKey: .portrait))
        let landscape = (try? container.decode(KeyTaoPartialFloatingProfile.self, forKey: .landscape))
        self.init(
            marginDp: margin,
            portrait: KeyTaoFloatingKeyboardProfile(
                enabled: portrait?.enabled ?? false,
                scale: portrait?.scale ?? Self.defaultPortraitScale,
                orientation: .portrait
            ),
            landscape: KeyTaoFloatingKeyboardProfile(
                enabled: landscape?.enabled ?? true,
                scale: landscape?.scale ?? Self.defaultLandscapeScale,
                orientation: .landscape
            )
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(marginDp, forKey: .margin)
        try container.encode(portrait, forKey: .portrait)
        try container.encode(landscape, forKey: .landscape)
    }

    public func profile(isLandscape: Bool) -> KeyTaoFloatingKeyboardProfile {
        isLandscape ? landscape : portrait
    }
}

struct KeyTaoPartialFloatingProfile: Decodable {
    var enabled: Bool?
    var scale: CGFloat?

    func applying(
        to profile: KeyTaoFloatingKeyboardProfile,
        orientation: KeyTaoFloatingOrientation
    ) -> KeyTaoFloatingKeyboardProfile {
        KeyTaoFloatingKeyboardProfile(
            enabled: enabled ?? profile.enabled,
            scale: scale ?? profile.scale,
            orientation: orientation
        )
    }
}

struct KeyTaoPartialFloatingConfig: Decodable {
    var margin: CGFloat?
    var marginDp: CGFloat?
    var portrait: KeyTaoPartialFloatingProfile?
    var landscape: KeyTaoPartialFloatingProfile?
}

enum KeyTaoIOSKeyboardSide: String, Equatable {
    case left
    case right

    var opposite: KeyTaoIOSKeyboardSide {
        self == .left ? .right : .left
    }
}

struct KeyTaoIOSKeyboardLayoutState: Equatable {
    /// Upper bound of the *interactive* resize only: past this the drag edge
    /// would sit under the screen edge and the keyboard could never be shrunk
    /// again. The lower bound follows the shared layout contract instead, which
    /// is orientation dependent.
    static let maximumScale: CGFloat = 0.94
    static let minimumHeightScale: CGFloat = 0.55
    static let maximumHeightScale: CGFloat = 1.15

    var enabled: Bool
    var scale: CGFloat
    var heightScale: CGFloat = KeyTaoFloatingKeyboardConfig.defaultHeightScale
    var side: KeyTaoIOSKeyboardSide = .right
    var orientation: KeyTaoFloatingOrientation = .portrait

    func normalized() -> KeyTaoIOSKeyboardLayoutState {
        KeyTaoIOSKeyboardLayoutState(
            enabled: enabled,
            scale: min(max(scale, orientation.minimumScale), Self.maximumScale),
            heightScale: min(max(heightScale, Self.minimumHeightScale), Self.maximumHeightScale),
            side: side,
            orientation: orientation
        )
    }
}

public struct KeyTaoHandwritingTallPadCalculation: Equatable, Sendable {
    public let normalPadHeight: CGFloat
    public let targetPadHeight: CGFloat
    public let extraHeight: CGFloat
    public let canUseTallMode: Bool

    public static let unavailable = KeyTaoHandwritingTallPadCalculation(
        normalPadHeight: 0,
        targetPadHeight: 0,
        extraHeight: 0,
        canUseTallMode: false
    )
}

public enum KeyTaoHandwritingTallPadSizing {
    /// Target pad height ratio from approved page (176 -> 340, about 1.9x).
    public static let targetHeightRatio: CGFloat = 340.0 / 176.0
    /// Whole keyboard height may not exceed 62% of the screen height.
    public static let maxScreenHeightFraction: CGFloat = 0.62
    /// At least 200 pt must remain for the host App.
    public static let minAppRemainingHeight: CGFloat = 200.0
    /// Less than 40 pt gained -> no button and no big mode.
    public static let minHeightGain: CGFloat = 40.0
    /// Minimum pad size (120 x 100) to show the toggle button and enable big mode.
    public static let minPadWidth: CGFloat = 120.0
    public static let minPadHeight: CGFloat = 100.0
    /// Distance threshold (in pt) separating a corner toggle tap from starting a stroke.
    public static let toggleTouchSlop: CGFloat = 10.0

    public static func calculate(
        screenHeight: CGFloat,
        normalKeyboardHeight: CGFloat,
        candidateBarHeight: CGFloat,
        topInset: CGFloat,
        floatingVerticalMargin: CGFloat,
        normalPadWidth: CGFloat,
        normalPadHeight: CGFloat,
        isPadFloating: Bool
    ) -> KeyTaoHandwritingTallPadCalculation {
        guard !isPadFloating,
              screenHeight > 0,
              normalKeyboardHeight > 0,
              normalPadWidth >= minPadWidth,
              normalPadHeight >= minPadHeight else {
            return .unavailable
        }
        let normalTotalHeight = normalKeyboardHeight
            + max(0, candidateBarHeight)
            + max(0, topInset)
            + max(0, floatingVerticalMargin)
        let maxKeyboardTotal = min(
            screenHeight * maxScreenHeightFraction,
            screenHeight - minAppRemainingHeight
        )
        let maxGain = max(0, maxKeyboardTotal - normalTotalHeight)
        let wantedGain = max(0, (normalPadHeight * (targetHeightRatio - 1.0)).rounded())
        let gain = floor(min(wantedGain, maxGain))
        guard gain >= minHeightGain else {
            return KeyTaoHandwritingTallPadCalculation(
                normalPadHeight: normalPadHeight,
                targetPadHeight: normalPadHeight,
                extraHeight: 0,
                canUseTallMode: false
            )
        }
        return KeyTaoHandwritingTallPadCalculation(
            normalPadHeight: normalPadHeight,
            targetPadHeight: normalPadHeight + gain,
            extraHeight: gain,
            canUseTallMode: true
        )
    }
}
