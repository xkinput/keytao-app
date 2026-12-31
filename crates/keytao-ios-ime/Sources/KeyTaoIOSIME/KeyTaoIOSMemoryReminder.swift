import Foundation
import UIKit

public enum KeyTaoMemoryReminder {
    public static let actionLabel = "登录同步"
    public static let shownVisibleDelay: TimeInterval = 1.0

    public static func formatCount(_ step: Int) -> String {
        let digits = Array(String(max(0, step)))
        guard digits.count > 3 else { return String(digits) }
        return digits.enumerated().map { idx, ch in
            (idx > 0 && (digits.count - idx) % 3 == 0 ? "," : "") + String(ch)
        }.joined()
    }

    public static func message(forStep step: Int) -> String {
        "已记住 \(formatCount(step)) 条，还没有同步"
    }
}

public func isNormalTextFieldForMemoryReminder(
    isSecureTextEntry: Bool,
    keyboardType: UIKeyboardType,
    textContentType: UITextContentType?
) -> Bool {
    if isSecureTextEntry { return false }
    if [.numberPad, .decimalPad, .phonePad, .asciiCapableNumberPad].contains(keyboardType) { return false }
    if let textContentType, [.password, .newPassword, .oneTimeCode, .creditCardNumber].contains(textContentType) {
        return false
    }
    return true
}

public final class KeyTaoMemoryReminderController {
    private let scheduleOneSecondTimer: (TimeInterval, @escaping () -> Void) -> Void
    private let cancelOneSecondTimer: () -> Void
    private let onDisplayChanged: (Int?) -> Void
    private let onCommitShown: (Int) -> Void
    private let onOpenLogin: () -> Void

    public private(set) var openingGeneration: UInt64 = 0
    public private(set) var activeStep: Int?
    private var checkedGeneration: UInt64?
    private var openingBlocked = false
    private var committedInOpening = false

    public init(
        scheduleOneSecondTimer: @escaping (TimeInterval, @escaping () -> Void) -> Void,
        cancelOneSecondTimer: @escaping () -> Void,
        onDisplayChanged: @escaping (Int?) -> Void,
        onCommitShown: @escaping (Int) -> Void,
        onOpenLogin: @escaping () -> Void
    ) {
        self.scheduleOneSecondTimer = scheduleOneSecondTimer
        self.cancelOneSecondTimer = cancelOneSecondTimer
        self.onDisplayChanged = onDisplayChanged
        self.onCommitShown = onCommitShown
        self.onOpenLogin = onOpenLogin
    }

    public func onOpeningStarted() {
        openingGeneration &+= 1
        openingBlocked = false
        committedInOpening = false
        hideInternal()
    }

    public func beginBackgroundCheck(canShow: Bool) -> UInt64? {
        if openingBlocked || checkedGeneration == openingGeneration { return nil }
        guard canShow else {
            openingBlocked = true
            return nil
        }
        checkedGeneration = openingGeneration
        return openingGeneration
    }

    public func onBackgroundCheckResult(generation: UInt64, step: Int?, canShow: Bool) {
        guard generation == openingGeneration, !openingBlocked, let step, step > 0 else { return }
        guard canShow else {
            openingBlocked = true
            return
        }
        activeStep = step
        committedInOpening = false
        onDisplayChanged(step)
        cancelOneSecondTimer()
        scheduleOneSecondTimer(KeyTaoMemoryReminder.shownVisibleDelay) { [weak self] in
            self?.onOneSecondTimerFired(generation: generation, step: step)
        }
    }

    public func onOneSecondTimerFired(generation: UInt64, step: Int) {
        guard generation == openingGeneration, activeStep == step, !committedInOpening else { return }
        committedInOpening = true
        onCommitShown(step)
    }

    public func onKeyPressed() {
        openingBlocked = true
        hideInternal()
    }

    public func onCompetingStripAppeared() {
        openingBlocked = true
        hideInternal()
    }

    public func onLoginTapped() {
        openingBlocked = true
        let wasVisible = activeStep != nil
        hideInternal()
        if wasVisible { onOpenLogin() }
    }

    public func onKeyboardHidden() {
        openingGeneration &+= 1
        openingBlocked = false
        committedInOpening = false
        hideInternal()
    }

    private func hideInternal() {
        cancelOneSecondTimer()
        if activeStep != nil {
            activeStep = nil
            onDisplayChanged(nil)
        }
    }
}

public struct KeyTaoMemoryStripColors: Equatable {
    public let surfaceBackground: KeyTaoRgba
    public let textColor: KeyTaoRgba
    public let iconColor: KeyTaoRgba
    public let actionTextColor: KeyTaoRgba
    public let actionPressedBackground: KeyTaoRgba
    public let actionPressedTextColor: KeyTaoRgba
}

public func resolveMemoryStripColors(theme: KeyTaoImeTheme) -> KeyTaoMemoryStripColors {
    let isDark = theme.mobile.isDark
    let kb = theme.mobile.keyboard
    let tb = kb.toolbar
    let cb = theme.mobile.candidateBar
    let fallbackBase = isDark ? KeyTaoRgba(red: 28, green: 30, blue: 38) : KeyTaoRgba(red: 236, green: 239, blue: 244)
    let kbBase = KeyTaoColorMath.compositeOver(kb.background.rgba, background: fallbackBase)
    let barSurface = tb.background.alpha > 0 ? KeyTaoColorMath.compositeOver(tb.background.rgba, background: kbBase) : kbBase

    let fgCandidates = [tb.foreground.rgba, cb.foreground.rgba, kb.key.foreground.rgba].filter { $0.alpha >= 120 }
    let fallbackText = isDark ? KeyTaoRgba(red: 242, green: 244, blue: 248) : KeyTaoRgba(red: 28, green: 32, blue: 40)
    let textColor = KeyTaoColorMath.readableForeground(
        preferred: fgCandidates.first ?? fallbackText,
        over: barSurface,
        fallbacks: Array(fgCandidates.dropFirst()),
        minRatio: 4.5
    )

    let softIcon = textColor.withAlpha(isDark ? 235 : 224)
    let iconColor = KeyTaoColorMath.compositeOver(
        KeyTaoColorMath.readableForeground(preferred: softIcon, over: barSurface, fallbacks: [textColor], minRatio: 3.5),
        background: barSurface
    )

    let rawAccent = [theme.ui.accentColor?.rgba, cb.selectedLabelColor.rgba, tb.activeBorderColor.rgba, cb.selectedBackground.rgba]
        .compactMap { $0 }.first { $0.alpha >= 120 }
        ?? (isDark ? KeyTaoRgba(red: 122, green: 174, blue: 255) : KeyTaoRgba(red: 59, green: 102, blue: 214))
    let tint = KeyTaoColorMath.relativeLuminance(barSurface) < 0.18
        ? KeyTaoRgba(red: 255, green: 255, blue: 255)
        : KeyTaoRgba(red: 12, green: 18, blue: 32)
    let toned: (KeyTaoRgba) -> [KeyTaoRgba] = { base in
        stride(from: 0, through: 240, by: 6).map {
            KeyTaoColorMath.compositeOver(tint.withAlpha($0), background: base.withAlpha(255))
        }
    }
    let actionTextColor = KeyTaoColorMath.readableAccent(
        candidates: toned(rawAccent),
        over: barSurface,
        fallbackForeground: textColor,
        minRatio: 4.5
    )
    let pressedBg = KeyTaoColorMath.compositeOver(actionTextColor.withAlpha(isDark ? 42 : 28), background: barSurface)
    let pressedTextColor = KeyTaoColorMath.readableAccent(
        candidates: toned(actionTextColor),
        over: pressedBg,
        fallbackForeground: textColor,
        minRatio: 4.5
    )

    return KeyTaoMemoryStripColors(
        surfaceBackground: barSurface,
        textColor: textColor,
        iconColor: iconColor,
        actionTextColor: actionTextColor,
        actionPressedBackground: pressedBg,
        actionPressedTextColor: pressedTextColor
    )
}

public struct KeyTaoMemoryStripLayout: Equatable {
    public let iconRect: CGRect
    public let textRect: CGRect
    public let actionRect: CGRect
    public let centerY: CGFloat
    public var fits: Bool { textRect.width > 0 && actionRect.width > 0 }
}

public func computeMemoryStripLayout(
    width: CGFloat,
    barHeight: CGFloat,
    actionTextWidth: CGFloat,
    leftPadding: CGFloat
) -> KeyTaoMemoryStripLayout {
    let safeW = max(1, width), safeH = max(1, barHeight), pad = max(leftPadding, 12)
    let iconSize = min(max(12, 15), safeH * 0.48), vInset = max(2, min(4, safeH * 0.10))
    let actionWidth = min(max(44, actionTextWidth + 20), max(1, safeW - pad * 2))
    let actionRight = min(safeW - 4, safeW - pad + 4)
    let actionLeft = max(pad, actionRight - actionWidth)
    let centerY = safeH * 0.5
    let iconRect = CGRect(x: pad, y: centerY - iconSize * 0.5, width: iconSize, height: iconSize)
    let textLeft = iconRect.maxX + 6
    let textRight = max(textLeft, actionLeft - 8)
    return KeyTaoMemoryStripLayout(
        iconRect: iconRect,
        textRect: CGRect(x: textLeft, y: 0, width: max(0, textRight - textLeft), height: safeH),
        actionRect: CGRect(x: actionLeft, y: vInset, width: max(1, actionRight - actionLeft), height: max(1, safeH - vInset * 2)),
        centerY: centerY
    )
}
