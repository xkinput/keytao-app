import UIKit
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import CKeytaoCore
import Darwin
import os

private let rimeKeySpace: UInt32 = 0x0020
private let rimeKeyBackspace: UInt32 = 0xff08
private let rimeKeyEscape: UInt32 = 0xff1b
private let rimeKeyHome: UInt32 = 0xff50
private let rimeKeyLeft: UInt32 = 0xff51
private let rimeKeyUp: UInt32 = 0xff52
private let rimeKeyRight: UInt32 = 0xff53
private let rimeKeyDown: UInt32 = 0xff54
private let rimeKeyEnd: UInt32 = 0xff57
private let rimeKeyDelete: UInt32 = 0xffff
private let keyTaoKeyboardLog = Logger(subsystem: "ink.rea.keytao-app.keyboard", category: "Keyboard")
private let keyTaoKeyboardTraitsLog = OSLog(subsystem: "ink.rea.keytao-app.keyboard", category: "Keyboard")

/// `UIInputView` subclass that opts the keyboard into the standard system click
/// sound; whether it is audible is the user's "Keyboard Clicks" preference.
private final class KeyTaoInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

private final class KeyTaoVoiceProxyAdapter: KeyTaoVoiceTextProxy {
    private weak var controller: KeyTaoKeyboardViewController?

    init(controller: KeyTaoKeyboardViewController) {
        self.controller = controller
    }

    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        controller?.voiceSetMarkedText(markedText, selectedRange: selectedRange)
    }

    func unmarkText() {
        controller?.voiceUnmarkText()
    }

    func insertText(_ text: String) {
        controller?.voiceInsertText(text)
    }
}

/// Cancels unfinished snapshots when the input context changes.
private final class KeyTaoClipboardMediaLifetime {
    private let lock = NSLock()
    private var generation = 0

    func currentGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func write(_ data: Data, to file: URL, generation expected: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expected else { return false }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            try? FileManager.default.removeItem(at: file)
            return false
        }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
    }
}

open class KeyTaoKeyboardViewController: UIInputViewController, KeyTaoIOSKeyboardViewDelegate {
    private static let clipboardMediaMaxBytes = 8 * 1024 * 1024
    private static let clipboardMediaTotalBytes = 48 * 1024 * 1024
    private static let clipboardThumbPx = 176
    private static let clipboardMaxPixels = 20_000_000
    private struct ClipboardMedia {
        var id: String
        var file: URL
        var pasteboardType: String
        var mime: String
        var name: String
        var size: Int
        var width: Int
        var height: Int
        var timestamp: TimeInterval
        var thumb: UIImage?

        var entry: ClipboardEntry {
            ClipboardEntry(key: "media:\(id)", mime: mime, name: name, size: size, width: width, height: height, thumb: thumb)
        }
    }
    private static let expandedCandidateLimit = 96
    private static let queuedCommandLimit = 32
    private static let deleteAllBatchLimit = 4096

    private let extensionStarted = ProcessInfo.processInfo.systemUptime
    private var startupLatencyRecorded = false
    private var commandCounts: [String: UInt64] = [:]
    private var applyHistogram = KeyTaoDurationHistogram()
    private var pendingKeystrokeStarted: TimeInterval?
    private var resettingInputContext = false
    private var runtimeMetricsEnabled = true
    private let engine = KeyTaoIOSEngine()
    private let candidateQueue = DispatchQueue(label: "ink.rea.keytao-app.keyboard.candidates", qos: .userInitiated)
    var layoutStateStore = KeyTaoIOSKeyboardLayoutStateStore()
    private var keyboardView: KeyTaoIOSKeyboardView?
    private var keyboardContainer: KeyTaoResizableKeyboardContainerView?
    private let floatingShadow = CAShapeLayer()
    private let floatingShadowMask = CAShapeLayer()
    private var layoutSideButton: UIButton?
    private var inputModeSwitchButton: UIButton?
    private var heightConstraint: NSLayoutConstraint?
    private static weak var predictionOwner: KeyTaoKeyboardViewController?
    private var keyboardCloudInset: NSLayoutConstraint?
    private var predictionAccess = false
    private var wordCardModel = KeyTaoWordCardModel()
    private var wordCardViewStorage: KeyTaoIOSWordCardView?
    private var wordCardHeightConstraint: NSLayoutConstraint?
    private var wordCardSuggestDebounceWorkItem: DispatchWorkItem?
    private var wordCardSuggestClient: KeyTaoIOSCodeSuggestClient?
    private var wordCardSuggestCancelForTesting: (() -> Void)?
    var wordCardSuggestFetcherForTesting: ((String, @escaping (KeyTaoWordCodeSuggestResponse?) -> Void) -> (() -> Void)?)?
    var wordCardSuggestDebounceMsOverrideForTesting: Int?
    private var handwritingModel: KeyTaoIOSHandwritingModel<KeyTaoKeyCommand>?
    private var handwritingRuntime: KeyTaoIOSHandwritingRuntime?
    private var handwritingDownloader: KeyTaoIOSHandwritingDownloader?
    private var handwritingAutoCommitWorkItem: DispatchWorkItem?
    private var handwritingIdleUnloadWorkItem: DispatchWorkItem?
    private var handwritingCandidates: [KeyTaoHandwritingCandidate] = []
    private var handwritingSelectedIndex: Int = 0
    private var handwritingReplaceable: Bool = false
    private var handwritingReplaceableText: String?
    private var handwritingReplaceContext: KeyTaoHandwritingReplaceContext?
    private var handwritingBackspaceConsumedSession: Bool = false
    private var handwritingTallPreferred: Bool = false
    private var appliedHandwritingTallExtraHeight: CGFloat = 0
    private var appliedHandwritingTallAvailable: Bool = false
    private var pendingHandwritingTallSync: Bool = false
    private var isApplyingKeyboardPresentation: Bool = false
    private let deferredEdgeGestureRecognizers = NSHashTable<UIGestureRecognizer>.weakObjects()
    var overrideScreenBoundsForTesting: CGRect?
    var overrideUserInterfaceIdiomForTesting: UIUserInterfaceIdiom?
    var overrideHorizontalSizeClassForTesting: UIUserInterfaceSizeClass?
    var overrideVerticalSizeClassForTesting: UIUserInterfaceSizeClass?
    var overrideVoiceActiveForTesting: Bool?
    var applyPresentationCountForTesting: Int = 0
    var handwritingTallExtraHeightForTesting: CGFloat { appliedHandwritingTallExtraHeight }
    var handwritingTallPreferredForTesting: Bool { handwritingTallPreferred }
    var handwritingTallAvailableForTesting: Bool { appliedHandwritingTallAvailable }
    var keyboardHeightConstraintConstantForTesting: CGFloat { keyboardHeightConstraint?.constant ?? 0 }
    var rootHeightConstraintConstantForTesting: CGFloat { heightConstraint?.constant ?? 0 }

    public override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        if keyboardView?.hasVisibleHandwritingPad == true {
            return [.left, .right]
        }
        return super.preferredScreenEdgesDeferringSystemGestures
    }

    private func ensureWordCardView() -> KeyTaoIOSWordCardView {
        if let existing = wordCardViewStorage { return existing }
        let card = KeyTaoIOSWordCardView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.onSelectField = { [weak self] field in self?.selectWordCardField(field) }
        card.onSelectSuggestedCode = { [weak self] code in self?.selectWordCardSuggestedCode(code) }
        card.onPaste = { [weak self] in self?.pasteIntoWordCard() }
        card.onSubmit = { [weak self] in self?.submitWordCardFromButton() }
        card.onClose = { [weak self] in self?.closeWordCard() }
        if let container = keyboardContainer {
            if let overlay = keyboardView?.feedbackOverlayViewForTesting, overlay.superview === container {
                container.insertSubview(card, belowSubview: overlay)
            } else {
                container.addSubview(card)
            }
            let height = card.heightAnchor.constraint(equalToConstant: 0)
            self.wordCardHeightConstraint = height
            NSLayoutConstraint.activate([
                card.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                card.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                card.topAnchor.constraint(equalTo: container.topAnchor),
                height,
            ])
        }
        wordCardViewStorage = card
        return card
    }
    private var wordCardPackageKey: String?
    private var wordCardSubmitGeneration: UInt64 = 0
    private var keyboardWidthConstraint: NSLayoutConstraint?
    private var keyboardHeightConstraint: NSLayoutConstraint?
    private var keyboardLeadingConstraint: NSLayoutConstraint?
    private var keyboardTopConstraint: NSLayoutConstraint?
    private var baseKeyboardConfig: KeyTaoIOSImeConfig?
    private var layoutState = KeyTaoIOSKeyboardLayoutState(enabled: false, scale: 0.88)
    private var layoutPresentation = KeyTaoIOSKeyboardLayoutPresentation(
        mode: .full,
        alternativeMode: .oneHanded,
        side: .right
    )
    private var _currentTheme: KeyTaoImeTheme?
    private var currentTheme: KeyTaoImeTheme {
        get { _currentTheme ?? .fallback }
        set { _currentTheme = newValue }
    }
    private var aiPanel: KeyTaoIOSAiPanel?
    private var departingAiPanel: KeyTaoIOSAiPanel?
    private var aiPanelAnchorInContainer: CGPoint?
    private var aiLiveHeight: CGFloat { aiPanel?.live == true ? 38 : 0 }
    private var currentThemeCacheKey: String?
    private var rimeOptionsReloadStamp: String?
    private var lastPresentationLandscape: Bool?
    private var lastPresentationWideTablet = false
    private var lastPresentationHorizontalSizeClass: UIUserInterfaceSizeClass?
    private var lastPresentationVerticalSizeClass: UIUserInterfaceSizeClass?
    private var presentationNeedsReapply = false
    private var currentState = KeyTaoImeState.empty
    private var bypassAsciiActive = false
    private var asciiModeBeforeBypass = false
    private var englishSchemaID: String?
    private var currentRimeSchemaID: String?
    private var lastChineseSchemaID: String?
    private var chineseSwitchSnapshot: [String: Bool] = [:]
    private var inputAvailable = false
    private var unavailableMessage = "请先在 KeyTao App 安装键道方案"
    private var clipboardHistory = KeyTaoClipboardHistory()
    private var clipboardHistoryLoaded = false
    private var clipboardHistoryNeedsSave = false
    private var clipboardMedia: [ClipboardMedia] = []
    private var clipboardChangeMonitor = KeyTaoClipboardChangeMonitor()
    private var clipboardChangeMonitorLoaded = false
    private var activeMediaCaptureChangeCount: Int?
    private var clipboardPollTimer: Timer?
    private let clipboardMediaQueue = DispatchQueue(label: "ink.rea.keytao.clipboard-media", qos: .userInitiated)
    private var clipboardSuggestionTracker = KeyTaoClipboardSuggestionTracker()
    private var clipboardSuggestionTrackerLoaded = false
    private var clipboardChangeObserver: NSObjectProtocol?
    private var clipboardMediaCapturePending = false
    private var clipboardMediaCompletions: [([ClipboardEntry]) -> Void] = []
    private let clipboardMediaLifetime = KeyTaoClipboardMediaLifetime()
    private var memoryReminderTimerWorkItem: DispatchWorkItem?
    private lazy var memoryReminderController: KeyTaoMemoryReminderController = {
        KeyTaoMemoryReminderController(
            scheduleOneSecondTimer: { [weak self] delay, action in
                guard let self else { return }
                self.memoryReminderTimerWorkItem?.cancel()
                let workItem = DispatchWorkItem { [weak self] in
                    self?.memoryReminderTimerWorkItem = nil
                    action()
                }
                self.memoryReminderTimerWorkItem = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
            },
            cancelOneSecondTimer: { [weak self] in
                self?.memoryReminderTimerWorkItem?.cancel()
                self?.memoryReminderTimerWorkItem = nil
            },
            onDisplayChanged: { [weak self] step in
                self?.keyboardView?.update(memoryReminderStep: step)
            },
            onCommitShown: { [weak self] step in
                guard let self, self.hasFullAccess, KeyTaoIOSPaths.hasSharedAppGroup() else { return }
                self.engine.markMemoryReminderShownAsync(step: step)
            },
            onOpenLogin: { [weak self] in
                self?.openContainingApp(page: "ai-subscribe", aiReason: "AUTH_REQUIRED")
            }
        )
    }()
    private enum EditUndoKind {
        case insert
        case deleteBackward
        case deleteForward
    }
    private struct EditUndoEntry {
        let kind: EditUndoKind
        let text: String
    }
    private var editUndoStack: [EditUndoEntry] = [] {
        didSet {
            if oldValue.isEmpty != editUndoStack.isEmpty {
                keyboardView?.invalidateEditAvailabilityIfNeeded()
            }
        }
    }
    private var editRedoStack: [EditUndoEntry] = [] {
        didSet {
            if oldValue.isEmpty != editRedoStack.isEmpty {
                keyboardView?.invalidateEditAvailabilityIfNeeded()
            }
        }
    }
    private var backspaceRestoreStack: [String] = [] {
        didSet {
            if oldValue.isEmpty != backspaceRestoreStack.isEmpty {
                keyboardView?.invalidateEditAvailabilityIfNeeded()
            }
        }
    }
    private var backspaceGestureRestoreStart = 0
    private var backspaceGestureComposing = false
    private struct BackspaceSelectionSession {
        var documentIdentifier: UUID?
        var originalBefore: String
        var selectedText: String
    }
    private var backspaceSelectionSession: BackspaceSelectionSession?
    private var lastCommittedText: String?
    private let doubleSpacePeriodTracker = KeyTaoDoubleSpacePeriodTracker()
    private var hostTraits = KeyTaoHostTraits.default
    private var inputDocumentIdentifier: UUID?
    private var inputContextGeneration: UInt64 = 0
    private var markedTextOwnership = KeyTaoMarkedTextOwnership()
    private var hostMarkedTextDeferred = false
    private var hostInsertGeneration: UInt64 = 0
    private var pendingHostInsert: (text: String, document: UUID)?
    private var hostClearPending = false
    private var hostInsertSettling = false
    private var pendingHostActions: [() -> Void] = []
    private var replayingPendingHostAction = false
    private var hostTextMutationDepth = 0
    private var runtimeStarting = false
    private var runtimeReleased = false
    private var runtimeResumeFailed = false
    private var keyboardVisible = false
    private var wasCloudPredictionAllowed = false
    private var engineControlWatcher: DispatchSourceFileSystemObject?
    private var memoryReclamation = KeyTaoMemoryReclamationPolicy()
    private var hiddenMemoryReleaseWorkItem: DispatchWorkItem?
    private var queuedCommands: [KeyTaoKeyCommand] = []
    /// Starts at the ABI-level answer, which is already available while the
    /// runtime boots, then follows the live session's own mask.
    private var engineCapabilities = KeyTaoEngineCapabilities.current
    private let voiceInstanceId = "kb-\(UUID().uuidString.prefix(8))"
    private var voiceAppGroup: KeyTaoIOSAppGroup?
    private var voiceSwitchEnabled = false
    private var voiceInstalledModel: KeyTaoVoiceInstalledModel?
    private var voiceManager: KeyTaoVoiceSessionManager?
    private var voiceStateObserver: KeyTaoVoiceObserver?
    private var voicePollTimer: Timer?
    private var voiceFallbackWorkItem: DispatchWorkItem?
    private var voiceDidAppear = false
    private var extensionHostWillResignActiveObserver: NSObjectProtocol?
    private var extensionHostDidEnterBackgroundObserver: NSObjectProtocol?
    private var extensionHostDidBecomeActiveObserver: NSObjectProtocol?
    private lazy var voiceProxyAdapter = KeyTaoVoiceProxyAdapter(controller: self)

    private var isVoiceDictationActive: Bool {
        overrideVoiceActiveForTesting ?? (voiceManager?.isActive == true)
    }

    private var voiceFeatureAvailable: Bool {
        hasFullAccess && voiceAppGroup != nil && voiceSwitchEnabled && voiceInstalledModel != nil
    }

    private var voiceFieldAllowed: Bool {
        hostTraits.allowsVoiceInput && keyboardView?.isEmojiSearching != true
    }

    public override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        keyTaoKeyboardLog.info("KeyTao keyboard init")
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        KeyTaoLog.event("lifecycle", "ext_init") { ["t0_uptime": extensionStarted] }
    }

    public required init?(coder: NSCoder) {
        keyTaoKeyboardLog.info("KeyTao keyboard init coder")
        super.init(coder: coder)
        KeyTaoLog.event("lifecycle", "ext_init") { ["t0_uptime": extensionStarted] }
    }

    deinit {
        handwritingAutoCommitWorkItem?.cancel()
        handwritingIdleUnloadWorkItem?.cancel()
        handwritingDownloader?.invalidateAndCancel()
        handwritingRuntime?.unloadForIdle()
        for recognizer in deferredEdgeGestureRecognizers.allObjects {
            recognizer.delaysTouchesBegan = true
        }
        deferredEdgeGestureRecognizers.removeAllObjects()
        wordCardSuggestDebounceWorkItem?.cancel()
        wordCardSuggestCancelForTesting?()
        wordCardSuggestClient?.invalidateAndCancel()
        hiddenMemoryReleaseWorkItem?.cancel()
        engineControlWatcher?.cancel()
        voiceStateObserver?.cancel()
        voicePollTimer?.invalidate()
        voiceFallbackWorkItem?.cancel()
        voiceManager?.deactivate()
        if let extensionHostWillResignActiveObserver {
            NotificationCenter.default.removeObserver(extensionHostWillResignActiveObserver)
        }
        if let extensionHostDidEnterBackgroundObserver {
            NotificationCenter.default.removeObserver(extensionHostDidEnterBackgroundObserver)
        }
        if let extensionHostDidBecomeActiveObserver {
            NotificationCenter.default.removeObserver(extensionHostDidBecomeActiveObserver)
        }
        if let clipboardChangeObserver { NotificationCenter.default.removeObserver(clipboardChangeObserver) }
        stopClipboardPolling()
        clipboardMediaLifetime.cancel()
        // UIInputView itself may outlive the controller in UIKit; detach our subviews so
        // KeyTaoIOSKeyboardView, KeyTaoIOSEngine, and caches deallocate immediately.
        keyboardContainer?.onStateChanged = nil
        keyboardContainer?.onLayoutSubviews = nil
        keyboardContainer?.hitTestOverride = nil
        keyboardView?.delegate = nil
        viewIfLoaded?.subviews.forEach { $0.removeFromSuperview() }
    }

    public override func loadView() {
        let inputView = KeyTaoInputView(frame: .zero, inputViewStyle: .default)
        inputView.allowsSelfSizing = true
        self.inputView = inputView
        self.view = inputView
    }

    public override func viewDidLoad() {
        let started = KeyTaoLog.now()
        defer { KeyTaoLog.event("lifecycle", "view_did_load", duration: (KeyTaoLog.now() - started) * 1000) }
        super.viewDidLoad()
        keyTaoKeyboardLog.info("KeyTao keyboard viewDidLoad")

        let systemColorScheme = currentSystemColorScheme()
        let resolvedTheme = engine.resolveTheme(systemColorScheme: systemColorScheme)
        let theme = resolvedTheme.theme
        let config = engine.loadConfig()
        let view = KeyTaoIOSKeyboardView(
            engine: engine,
            config: config,
            theme: theme,
            state: currentState
        )
        let container = KeyTaoResizableKeyboardContainerView(frame: .zero)
        container.backgroundColor = .clear
        floatingShadowMask.fillRule = .evenOdd
        floatingShadow.mask = floatingShadowMask
        container.layer.insertSublayer(floatingShadow, at: 0)
        container.translatesAutoresizingMaskIntoConstraints = false
        container.onStateChanged = { [weak self] state, finished in
            self?.handleLayoutStateChanged(state, finished: finished)
        }
        container.onLayoutSubviews = { [weak self] in
            self?.keyboardView?.syncHostBackdropFrames()
            self?.layoutAiPanel()
        }
        let sideButton = UIButton(type: .system)
        sideButton.isHidden = true
        sideButton.accessibilityIdentifier = "keytao-layout-side-toggle"
        sideButton.addTarget(self, action: #selector(switchOneHandedSide), for: .touchUpInside)
        // Transparent overlay on top of the drawn globe key. Binding
        // handleInputModeList(from:with:) to .allTouchEvents is Apple's
        // documented way to get "tap advances, long press opens the picker".
        let switchButton = UIButton(type: .custom)
        switchButton.isHidden = true
        switchButton.backgroundColor = .clear
        switchButton.accessibilityIdentifier = "keytao-key-keyboardpicker"
        switchButton.accessibilityLabel = "切换键盘"
        switchButton.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        view.delegate = self
        view.translatesAutoresizingMaskIntoConstraints = false
        self.view.backgroundColor = .clear
        self.view.isOpaque = false
        applyInterfaceStyle(for: theme)
        view.update(engineCapabilities: engineCapabilities)
        view.updateInputModeSwitchKey(visible: needsInputModeSwitchKey)
        self.view.addSubview(container)
        self.view.addSubview(sideButton)
        self.view.addSubview(switchButton)
        container.addSubview(view)
        view.attachFeedbackOverlay(to: container)
        container.hitTestOverride = { [weak view, weak container] point in
            guard let view, let container else { return nil }
            let local = view.convert(point, from: container)
            return view.openAlternatePanelContains(local) ? view : nil
        }
        let keyboardCloudInset = view.topAnchor.constraint(equalTo: container.topAnchor)
        self.keyboardCloudInset = keyboardCloudInset
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            keyboardCloudInset,
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        view.onSelectCloudCandidate = { [weak self] candidate in self?.selectCloudCandidate(candidate) }
        view.onDismissCloudPrediction = { [weak self] in self?.dismissCloudPrediction() }
        view.onPredictionInUse = { [weak self] in self?.engine.markPredictionInUse() }
        view.onForgetHabitSuggestion = { [weak self] text in self?.forgetHabitSuggestion(text) }
        currentTheme = theme
        currentThemeCacheKey = resolvedTheme.cacheKey
        keyboardView?.clearActiveTouches()
        keyboardContainer = container
        layoutSideButton = sideButton
        inputModeSwitchButton = switchButton
        keyboardView = view
        if handwritingModel != nil {
            resetHandwritingForContextChange()
        }
        handwritingTallPreferred = layoutStateStore.loadHandwritingTallMode()
        refreshRuntimeLogCollection()
        view.update(hapticsAvailable: hasFullAccess)
        applyKeyboardPresentation(config: config)
        applyHostTraits()
        observeExtensionHostLifecycle()
        startRuntimeIfNeeded()
    }

    public override func viewWillAppear(_ animated: Bool) {
        let started = KeyTaoLog.now()
        defer {
            KeyTaoLog.event("lifecycle", "view_will_appear", duration: (KeyTaoLog.now() - started) * 1000)
            if !startupLatencyRecorded {
                startupLatencyRecorded = true
                KeyTaoLog.event("lifecycle", "startup_latency", duration: (KeyTaoLog.now() - extensionStarted) * 1000)
            }
            KeyTaoLog.memorySnapshot("view_will_appear")
        }
        super.viewWillAppear(animated)
        keyboardVisible = true
        memoryReminderController.onOpeningStarted()
        Self.predictionOwner = self
        keytao_set_prediction_callback({ _ in
            DispatchQueue.main.async { KeyTaoKeyboardViewController.predictionOwner?.refreshCloudPrediction() }
        }, nil)
        refreshCloudPredictionAccess(force: true)
        engine.syncInputHabits()
        watchAlgorithmControl()
        hiddenMemoryReleaseWorkItem?.cancel()
        hiddenMemoryReleaseWorkItem = nil
        releaseMemoryIfNeeded()
        memoryReclamation.hiddenSince = nil
        let statusDefaults = KeyTaoIOSAppGroup.resolve()?.defaults
        statusDefaults?.set(hasFullAccess, forKey: "keyboardFullAccess")
        statusDefaults?.set(Date().timeIntervalSince1970, forKey: "keyboardStatusUpdatedAt")
        refreshRuntimeLogCollection()
        // The keyboard is coming back for a (possibly different) input context:
        // start from a clean composition instead of resurrecting whatever the
        // librime session still held from the previous one.
        resetInputContextCaches(resetNavigation: true)
        reloadIfNeeded()
        let systemColorScheme = currentSystemColorScheme()
        keyboardView?.update(hapticsAvailable: hasFullAccess)
        keyboardView?.updateInputModeSwitchKey(visible: needsInputModeSwitchKey)
        let config = engine.loadConfig()
        let isLandscape = currentInterfaceIsLandscape()
        let persistedLayout = layoutStateStore.load(
            isLandscape: isLandscape,
            fallback: config.floating.profile(isLandscape: isLandscape)
        ).normalized()
        let persistedTall = layoutStateStore.loadHandwritingTallMode()
        let tallPreferenceChanged = persistedTall != handwritingTallPreferred
        handwritingTallPreferred = persistedTall
        let needsPresentation = presentationNeedsReapply
            || tallPreferenceChanged
            || config != baseKeyboardConfig
            || persistedLayout != layoutState
            || lastPresentationLandscape != isLandscape
            || lastPresentationWideTablet != isWideTabletKeyboard
            || lastPresentationHorizontalSizeClass != effectiveHorizontalSizeClass()
            || lastPresentationVerticalSizeClass != effectiveVerticalSizeClass()
        if needsPresentation {
            presentationNeedsReapply = false
            applyKeyboardPresentation(config: config)
        } else {
            updateHostMarkedText()
            syncClipboardPolling()
            keyboardView?.refreshKeySoundPlayer()
        }
        keyboardView?.warmUpKeySoundPlayer()
        updateThemeForCurrentAppearance(systemColorScheme: systemColorScheme)
        applyHostTraits()
        startRuntimeIfNeeded()
        updateKeyboardState()
        refreshVoiceFeatureOnAppear()
        handleHandwritingAppear()
        keyboardView?.ensureKeywordsLoadedIfNeeded()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        let started = KeyTaoLog.now()
        defer {
            KeyTaoLog.event("lifecycle", "view_will_disappear", duration: (KeyTaoLog.now() - started) * 1000)
            KeyTaoLog.memorySnapshot("view_will_disappear")
            flushRuntimeMetrics()
        }
        super.viewWillDisappear(animated)
        memoryReminderController.onKeyboardHidden()
        performVoiceLeave(event: .viewWillDisappear, flushLog: false)
        keyboardVisible = false
        engineControlWatcher?.cancel()
        engineControlWatcher = nil
        voiceDidAppear = false
        keyboardView?.setVoiceAnimationVisible(false)
        stopVoicePolling()
        voiceFallbackWorkItem?.cancel()
        voiceFallbackWorkItem = nil
        voiceStateObserver?.cancel()
        voiceStateObserver = nil
        voiceManager?.deactivate()
        if Self.predictionOwner === self {
            Self.predictionOwner = nil
            keytao_set_prediction_callback(nil, nil)
            KeyTaoIOSEngine.configureCloudPrediction(authFile: nil)
        }
        predictionAccess = false
        if let clipboardChangeObserver { NotificationCenter.default.removeObserver(clipboardChangeObserver) }
        clipboardChangeObserver = nil
        stopClipboardPolling()
        keyboardView?.clearActiveTouches()
        keyboardView?.cancelPressEffects()
        // Equivalent of macOS deactivateServer / Android onFinishInput: the
        // input context is over, so nothing may survive into the next one.
        cancelWordCardSuggest(invalidateSession: true)
        handleHandwritingDisappear()
        resetInputContextCaches(resetNavigation: true)
        keyboardView?.releaseTransientCachesOnDisappear()
        keyboardView?.releaseKeywordCaches()
    }

    public override func viewDidAppear(_ animated: Bool) {
        let started = KeyTaoLog.now()
        super.viewDidAppear(animated)
        refreshRuntimeLogCollection()
        if clipboardChangeObserver == nil {
            clipboardChangeObserver = NotificationCenter.default.addObserver(
                forName: UIPasteboard.changedNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.checkClipboardChangeCount(automatic: true)
            }
        }
        syncClipboardPolling()
        // Defer pasteboard inspection past the opening frame so a newly copied image or
        // large history file never blocks first paint on the main thread.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.keyboardVisible else { return }
            self.checkClipboardChangeCount(automatic: true)
            self.refreshClipboardSuggestionBar()
            self.scheduleMemoryReminderCheck()
        }
        activateVoiceOnDidAppear()
        configureHandwritingEdgeTouches(enabled: keyboardView?.hasVisibleHandwritingPad == true)
        KeyTaoLog.event("lifecycle", "view_did_appear", duration: (KeyTaoLog.now() - started) * 1000)
    }

    public override func viewDidDisappear(_ animated: Bool) {
        let started = KeyTaoLog.now()
        super.viewDidDisappear(animated)
        keyboardView?.pauseKeySoundPlayer()
        memoryReclamation.hiddenSince = KeyTaoLog.now()
        hiddenMemoryReleaseWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in self?.releaseMemoryIfNeeded() }
        hiddenMemoryReleaseWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 60.001, execute: workItem)
        KeyTaoLog.event("lifecycle", "view_did_disappear", duration: (KeyTaoLog.now() - started) * 1000)
        KeyTaoLog.flush(200)
    }

    private func flushRuntimeMetrics() {
        let counts = commandCounts
        commandCounts.removeAll(keepingCapacity: true)
        if !counts.isEmpty {
            KeyTaoLog.event("input", "command_summary") { ["counts": counts] }
        }
        if let fields = applyHistogram.drain() {
            KeyTaoLog.event("input", "apply_summary") { fields }
        }
        keyboardView?.flushRuntimeMetrics()
        engine.flushRuntimeMetrics()
        keytao_log_drain_key_stats()
        // viewDidDisappear flushes the writer after these summaries are queued.
    }

    private func refreshRuntimeLogCollection() {
        runtimeMetricsEnabled = engine.refreshRuntimeLogCollection()
        keyboardView?.runtimeMetricsEnabled = runtimeMetricsEnabled
    }

    public override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        aiPanel?.editorChanged()
        guard hostTextMutationDepth == 0 else {
            return
        }
        if refreshInputDocumentIfNeeded() {
            invalidateHandwritingReplaceIfHostDiverged()
            if currentState.hasComposition {
                resetInputContextCaches(resetNavigation: false, preserveComposition: true)
            }
        }
        reloadIfNeeded()
        keyboardView?.updateInputModeSwitchKey(visible: needsInputModeSwitchKey)
        applyHostTraits()
        updateThemeForCurrentAppearance()
        checkClipboardChangeCount(automatic: true)
    }

    public override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        closeWordCard()
        handleHandwritingMemoryWarning()
        KeyTaoLog.event("memory", "mem_warning")
        KeyTaoLog.memorySnapshot("memory_warning")
        autoreleasepool {
            if !keyboardVisible {
                resetClipboardState()
                for index in clipboardMedia.indices { clipboardMedia[index].thumb = nil }
            } else if keyboardView?.isClipboardPanelOpen != true {
                for index in clipboardMedia.indices { clipboardMedia[index].thumb = nil }
            }
            engine.releaseCaches()
            currentThemeCacheKey = nil
            presentationNeedsReapply = !keyboardVisible
            KeyTaoIOSTextMetrics.clearCaches()
            if !wordCardModel.isOpen, let card = wordCardViewStorage {
                card.removeFromSuperview()
                wordCardHeightConstraint = nil
                wordCardViewStorage = nil
            }
            keyboardView?.releaseCaches(redraw: keyboardVisible)
        }
        memoryReclamation.memoryWarningPending = true
        releaseMemoryIfNeeded()
        malloc_zone_pressure_relief(nil, 0)
    }

    private func releaseMemoryIfNeeded() {
        guard let reason = memoryReclamation.releaseReason(
            now: KeyTaoLog.now(), composing: currentState.hasComposition,
            busy: runtimeStarting || !queuedCommands.isEmpty || hasPendingHostCommit || !pendingHostActions.isEmpty
        ) else { return }
        let before = KeyTaoLog.memoryFootprint()
        // Candidate enumeration holds the same native handle off the main queue.
        candidateQueue.sync {}
        guard engine.releaseIdleSession() else { return }
        autoreleasepool {
            clipboardMediaLifetime.cancel()
            rewindActiveMediaCaptureIfNeeded()
            clipboardMediaCapturePending = false
            let completions = clipboardMediaCompletions
            clipboardMediaCompletions.removeAll()
            for index in clipboardMedia.indices { clipboardMedia[index].thumb = nil }
            keyboardView?.releaseCaches(redraw: keyboardVisible)
            completions.forEach { $0([]) }
            currentThemeCacheKey = nil
            KeyTaoIOSTextMetrics.clearCaches()
        }
        inputAvailable = false
        runtimeReleased = true
        memoryReclamation.didRelease()
        let after = KeyTaoLog.memoryFootprint()
        KeyTaoLog.event("memory", "release_idle_resources") {
            ["reason": reason, "before_bytes": before.map { $0 as Any } ?? NSNull(),
             "after_bytes": after.map { $0 as Any } ?? NSNull()]
        }
        KeyTaoLog.flush(200)
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            updateThemeForCurrentAppearance()
        }
        applyKeyboardPresentationIfOrientationChanged(
            force: previousTraitCollection?.verticalSizeClass != traitCollection.verticalSizeClass
                || previousTraitCollection?.horizontalSizeClass != traitCollection.horizontalSizeClass
        )
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory,
           wordCardModel.isOpen {
            updateCloudBar()
        }
    }

    public override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.applyKeyboardPresentationIfOrientationChanged(force: true)
        }
    }

    public override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        keyboardView?.updateInputModeSwitchKey(visible: needsInputModeSwitchKey)
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutAiPanel()
        refreshCloudPredictionAccess()
        applyKeyboardPresentationIfOrientationChanged()
        updateKeyboardPositionConstraints()
        updateLayoutSideButton()
        updateInputModeSwitchButton()
        updateFloatingShadow()
    }

    public override func textWillChange(_ textInput: UITextInput?) {
        super.textWillChange(textInput)
        guard hostTextMutationDepth == 0 else {
            return
        }
        let documentChanged = currentDocumentIdentifier() != inputDocumentIdentifier
        resetInputContextCaches(
            resetNavigation: documentChanged,
            preserveComposition: !documentChanged && !hasTypingHostMarkedText,
            preserveClipboard: !documentChanged
        )
    }

    public override func selectionWillChange(_ textInput: UITextInput?) {
        super.selectionWillChange(textInput)
        guard hostTextMutationDepth == 0 else {
            return
        }
        let documentChanged = currentDocumentIdentifier() != inputDocumentIdentifier
        resetInputContextCaches(
            resetNavigation: documentChanged,
            preserveComposition: !documentChanged && !hasTypingHostMarkedText,
            preserveClipboard: !documentChanged
        )
    }

    public override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        aiPanel?.editorChanged()
        guard hostTextMutationDepth == 0 else { return }
        if refreshInputDocumentIfNeeded() {
            invalidateHandwritingReplaceIfHostDiverged()
            if currentState.hasComposition {
                resetInputContextCaches(resetNavigation: false, preserveComposition: true)
            }
        }
        applyHostTraits()
        checkClipboardChangeCount(automatic: true)
        refreshClipboardSuggestionBar()
    }

    private func currentDocumentIdentifier() -> UUID? {
        // Some hosts return nil before attaching a document, despite Swift's non-optional import.
        let identifier = (textDocumentProxy as AnyObject)
            .perform(#selector(getter: UITextDocumentProxy.documentIdentifier))?
            .takeUnretainedValue() as? NSUUID
        return identifier.map { $0 as UUID }
    }

    /// Everything bound to "the text field the user is in right now": the Rime
    /// composition, the host marked text, the backspace restore stack and the
    /// clipboard snapshot. Called whenever the input context ends or changes.
    /// When `preserveComposition` is true on the same document with an open code,
    /// only caret-bound caches are cleared; the open code, candidates, queued
    /// keystrokes and held chords stay intact.
    private func resetInputContextCaches(
        resetNavigation: Bool = false,
        preserveComposition: Bool = false,
        preserveClipboard: Bool = false
    ) {
        let keepComposition = preserveComposition && !resetNavigation && currentState.hasComposition
        if resetNavigation || !preserveComposition {
            closeWordCard(clearComposition: false)
        }
        resettingInputContext = true
        closeAiPanel()
        defer {
            resettingInputContext = false
            releaseMemoryIfNeeded()
        }
        invalidateCloudPredictionContext()
        cancelBackspaceSelection()
        backspaceRestoreStack.removeAll()
        editUndoStack.removeAll()
        editRedoStack.removeAll()
        doubleSpacePeriodTracker.reset()
        // The text to repeat is not bound to the caret: only another field forgets it.
        if resetNavigation {
            lastCommittedText = nil
            resetHandwritingForContextChange()
        }
        if keepComposition {
            return
        }
        keyboardView?.releaseChordTouches()
        inputContextGeneration &+= 1
        inputDocumentIdentifier = currentDocumentIdentifier()
        // Cold-start keystrokes belong to the context where they were queued.
        // Runtime initialization may finish after a field change or dismissal.
        queuedCommands.removeAll()
        pendingHostActions.removeAll()
        hostClearPending = false
        hostInsertSettling = false
        backspaceGestureComposing = false
        if !preserveClipboard {
            resetClipboardState()
        }
        if let pending = pendingHostInsert {
            if currentDocumentIdentifier() != pending.document {
                pendingHostInsert = nil
            } else {
                scheduleHostMarkedText()
            }
        }
        clearHostMarkedText()
        if resetNavigation {
            keyboardView?.resetNavigation(forcedLayer: KeyTaoHostTraits(proxy: textDocumentProxy).forcedLayer)
        }
        guard engine.nativeReady else {
            currentState = currentState.withoutTransientCommit()
            updateKeyboardState()
            return
        }
        currentState = engine.reset().withoutTransientCommit()
        updateKeyboardState()
    }

    /// Host notifications can arrive after the proxy has already switched.
    /// Check identity at input entry points before using undo, queued input or
    /// candidate state cached for the preceding document.
    @discardableResult
    private func refreshInputDocumentIfNeeded() -> Bool {
        // A host that never attaches an identifier keeps reporting nil; treating
        // nil as a field change would reset the composition on every keystroke.
        let currentDoc = currentDocumentIdentifier()
        guard currentDoc == inputDocumentIdentifier else {
            let newTraits = KeyTaoHostTraits(proxy: textDocumentProxy)
            voiceManager?.handleFieldChanged(
                to: currentDoc,
                fieldAllowsVoice: newTraits.allowsVoiceInput && keyboardView?.isEmojiSearching != true,
                proxy: voiceProxyAdapter
            )
            resetInputContextCaches(resetNavigation: true)
            applyHostTraits()
            return false
        }
        return true
    }

    private func inputContextIsCurrent(_ generation: UInt64, documentIdentifier: UUID?) -> Bool {
        generation == inputContextGeneration && currentDocumentIdentifier() == documentIdentifier
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand) {
        memoryReminderController.onKeyPressed()
        let started = KeyTaoLog.now()
        let previousKeystrokeStarted = pendingKeystrokeStarted
        pendingKeystrokeStarted = started
        defer { pendingKeystrokeStarted = previousKeystrokeStarted }
        if runtimeMetricsEnabled {
            commandCounts[KeyTaoLog.commandType(command.type), default: 0] += 1
        }
        performCommand(command)
    }

    func keyboardViewWillBeginChord(_ view: KeyTaoIOSKeyboardView) -> Bool {
        handleVoiceUserInteraction()
        _ = refreshInputDocumentIfNeeded()
        return inputAvailable && engine.nativeReady && !runtimeStarting
            && currentState.chordComposer && !isEnglishMode
            && (!wordCardModel.isOpen || wordCardModel.usesNormalScheme)
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTriggerChordKey event: KeyTaoChordKeyEvent) {
        memoryReminderController.onKeyPressed()
        handleVoiceUserInteraction()
        if wordCardModel.isOpen && !wordCardModel.usesNormalScheme {
            if !event.released {
                if event.key == rimeKeyBackspace {
                    backspaceWordCard()
                } else if event.key == 0xff0d || event.key == 0xff8d {
                    handleWordCardEnter()
                } else if event.key >= 0x20 && event.key <= 0x7e, let scalar = UnicodeScalar(event.key) {
                    appendWordCardText(String(scalar))
                }
            }
            return
        }
        refreshCloudPredictionAccess()
        // Release before a context reset: the ending touch has already left the view's held-key store.
        let result = engine.processKey(event.key, modifiers: event.modifiers)
        if !resettingInputContext, refreshInputDocumentIfNeeded() {
            if !event.released, !result.accepted, let character = UnicodeScalar(event.key) {
                applyRejectedKeyFallback(result, text: String(character))
            } else {
                apply(result)
            }
        }
    }

    private func performCommand(_ command: KeyTaoKeyCommand) {
        handleVoiceUserInteraction()
        refreshInputDocumentIfNeeded()
        refreshCloudPredictionAccess()
        defer { releaseMemoryIfNeeded() }
        if !wordCardModel.isOpen && isCloudPredictionAllowedNow() {
            let acceptsCorrection = command.type == KeyTaoCommandType.edit && command.value == "tab"
            if acceptsCorrection, let first = currentState.cloudCandidates.first, first.replace != nil {
                selectCloudCandidate(first)
                return
            }
        }
        if runtimeReleased && (command.requiresInstalledSchema || command.type == KeyTaoCommandType.rimeMenu) {
            startRuntimeIfNeeded()
        }
        // The runtime is still coming up on the startup queue. Queue the key
        // instead of committing it raw, otherwise the first few characters of
        // every cold start would land in the host as latin letters. Once text
        // is pending, later deletes, direct text and document edits must wait
        // behind it rather than changing the host before those keys arrive.
        if engine.algorithmEnabled && runtimeStarting && (command.requiresInstalledSchema
            || (!queuedCommands.isEmpty && command.editsHostDocument)) {
            if queuedCommands.count < Self.queuedCommandLimit {
                queuedCommands.append(command)
            }
            return
        }
        let directsWhileDisabled = !engine.algorithmEnabled
            && [KeyTaoCommandType.enter, KeyTaoCommandType.space].contains(command.type)
        if !inputAvailable && command.requiresInstalledSchema && !directsWhileDisabled {
            if runtimeResumeFailed {
                showMessage(unavailableMessage)
                return
            }
            if commitFallbackInput(for: command) {
                return
            }
            showUnavailableMessage()
            return
        }

        switch command.type {
        case KeyTaoCommandType.input:
            handleTextInput(command.value.orEmpty, fallbackValue: command.fallbackValue)
        case KeyTaoCommandType.directInput:
            commitDirect(command.value.orEmpty)
        case KeyTaoCommandType.rimeInput:
            handleRimeInput(command.value.orEmpty, fallbackValue: command.fallbackValue)
        case KeyTaoCommandType.backspace:
            if !handleHandwritingBackspaceCommand() {
                handleBackspace()
            }
        case KeyTaoCommandType.backspaceGesture:
            let gestureAction = command.value.orEmpty
            if !handleHandwritingBackspaceGestureCommand(action: gestureAction) {
                handleBackspaceGesture(
                    gestureAction,
                    count: Int(command.fallbackValue ?? "") ?? 1
                )
            }
        case KeyTaoCommandType.enter:
            handleEnter()
        case KeyTaoCommandType.space:
            handleSpace()
        case KeyTaoCommandType.shift:
            keyboardView?.toggleShift()
        case KeyTaoCommandType.mode:
            if keyboardView?.isEmojiSearching == true {
                keyboardView?.toggleSearchLanguage()
            } else {
                handleMode(command.value)
            }
        case KeyTaoCommandType.keyboardPicker:
            // Reached only when the transparent handleInputModeList overlay is
            // not in place (expanded panel, custom layout position).
            KeyTaoLog.event("ui", "input_mode_switch")
            advanceToNextInputMode()
        case KeyTaoCommandType.nextInputMethod:
            KeyTaoLog.event("ui", "input_mode_switch")
            advanceToNextInputMode()
        case KeyTaoCommandType.dismissKeyboard:
            dismissKeyboard()
        case KeyTaoCommandType.keyboardMode:
            keyboardView?.setLayer(command.value)
        case KeyTaoCommandType.nextCandidatePage:
            changeCandidatePage(backward: false)
        case KeyTaoCommandType.previousCandidatePage:
            changeCandidatePage(backward: true)
        case KeyTaoCommandType.reset:
            if handwritingModel?.hasActiveStrokes == true || !handwritingCandidates.isEmpty {
                resetHandwritingForContextChange()
            }
            if keyboardView?.isEmojiSearching == true {
                if currentState.hasComposition {
                    apply(engine.reset())
                } else {
                    keyboardView?.endSearch()
                }
            } else {
                apply(engine.reset())
            }
        case KeyTaoCommandType.rimeMenu:
            guard inputAvailable else {
                updateUnavailableRimeOptions()
                keyboardView?.updateSchemeOperationProgress(engine.schemeOperationProgress())
                return
            }
            if currentState.isPackageSwitcher {
                apply(engine.processKey(rimeKeyEscape))
            }
            refreshRimeOptions()
        case KeyTaoCommandType.rimeSchema:
            if let view = keyboardView, view.isRimeMenuOpen {
                let generation = inputContextGeneration
                let document = currentDocumentIdentifier()
                view.selectRimeSchemaAfterFrame(command) { [weak self] in
                    guard let self, self.keyboardVisible, self.inputAvailable,
                          self.inputContextIsCurrent(generation, documentIdentifier: document) else { return }
                    self.selectRimeSchema(command.value, packageKey: command.fallbackValue)
                }
            } else {
                selectRimeSchema(command.value, packageKey: command.fallbackValue)
            }
        case KeyTaoCommandType.rimeOption:
            if keyboardView?.rimeSchemaSelectionPending != true {
                setRimeOption(command.value, action: command.fallbackValue)
            }
        case KeyTaoCommandType.openPage:
            if command.value == "add-word" {
                openWordCard(word: "", code: "", packageKey: nil, fromCandidateMenu: false)
            } else {
                openContainingApp(page: command.value)
            }
        case KeyTaoCommandType.edit:
            handleEditAction(command.value.orEmpty, value: command.fallbackValue)
        case KeyTaoCommandType.floating, KeyTaoCommandType.oneHanded:
            toggleKeyboardLayout()
        case KeyTaoCommandType.panel:
            if command.value == "ai" {
                openAiPanel()
            } else if command.value == "addWord" {
                openWordCard(word: "", code: "", packageKey: nil, fromCandidateMenu: false)
            }
        default:
            break
        }
    }

    func keyboardViewNeedsFullAccessForHaptics(_ view: KeyTaoIOSKeyboardView) {
        showNotice("请在系统设置中允许 KeyTao 完全访问后使用按键振动")
    }

    func keyboardViewDidDismissClipboardSuggestion(_ view: KeyTaoIOSKeyboardView) {
        loadClipboardSuggestionTrackerIfNeeded()
        clipboardSuggestionTracker.markDismissedCurrent()
        clipboardSuggestionTracker.save(to: KeyTaoIOSAppGroup.resolve()?.defaults)
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, didConsumeClipboardSuggestions items: [KeyTaoClipboardSuggestionItem]) {
        loadClipboardSuggestionTrackerIfNeeded()
        clipboardSuggestionTracker.markConsumed(items)
        clipboardSuggestionTracker.save(to: KeyTaoIOSAppGroup.resolve()?.defaults)
    }

    func keyboardViewDidUpdateInteractiveRects(_ view: KeyTaoIOSKeyboardView) {
        updateInputModeSwitchButton()
        if isCloudPredictionAllowedNow() != wasCloudPredictionAllowed {
            updateCloudBar()
        }
    }

    func keyboardViewWillEnterDirectInputPage(_ view: KeyTaoIOSKeyboardView) -> Bool {
        defer { releaseMemoryIfNeeded() }
        guard refreshInputDocumentIfNeeded() else { return false }
        return commitPendingComposition()
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitEmojiSearchResult text: String) {
        defer { releaseMemoryIfNeeded() }
        guard refreshInputDocumentIfNeeded(), view.isEmojiSearching else { return }
        if currentState.hasComposition {
            apply(engine.reset())
        }
        invalidatePredictionBeforeHostEdit()
        if deferHostActionIfPending({ [weak self] in
            _ = self?.insertHostText(text, intoSearch: false)
        }) {
            return
        }
        _ = insertHostText(text, intoSearch: false)
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, searchLanguageDidChange searchEnglish: Bool, dropComposition: Bool) {
        if dropComposition && currentState.hasComposition {
            apply(engine.reset())
        }
        if !searchEnglish && isEnglishMode {
            handleMode("chinese")
        }
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, searchDidEnd restoreEnglish: Bool) {
        if currentState.hasComposition {
            apply(engine.reset())
        }
        if isEnglishMode != restoreEnglish {
            handleMode(restoreEnglish ? "ascii" : "chinese")
        }
    }

    func keyboardViewEmojiSearchModeDidChange(_ view: KeyTaoIOSKeyboardView) {
        if view.isEmojiSearching {
            closeWordCard()
            handleVoiceUserInteraction()
        }
        keyboardView?.updateVoiceInput(
            featureAvailable: voiceFeatureAvailable,
            fieldAllowed: voiceFieldAllowed,
            phase: voiceManager?.displayPhase ?? .idle
        )
        guard let config = baseKeyboardConfig else { return }
        applyKeyboardPresentation(config: config)
    }

    func keyboardViewDidUserInteract(_ view: KeyTaoIOSKeyboardView) {
        handleVoiceUserInteraction()
    }

    func keyboardViewDidRequestVoiceInput(_ view: KeyTaoIOSKeyboardView) -> Bool {
        memoryReminderController.onCompetingStripAppeared()
        guard refreshInputDocumentIfNeeded() else { return false }
        if hasFullAccess, voiceSwitchEnabled, let group = voiceAppGroup {
            voiceInstalledModel = KeyTaoIOSEngine.installedSpeechModel(userRoot: group.userRoot)
        }
        guard voiceFeatureAvailable,
              voiceFieldAllowed,
              !currentState.hasComposition,
              backspaceSelectionSession == nil,
              let model = voiceInstalledModel,
              let voiceManager else {
            keyboardView?.updateVoiceInput(
                featureAvailable: voiceFeatureAvailable,
                fieldAllowed: voiceFieldAllowed,
                phase: .idle
            )
            return false
        }
        closeWordCard()
        if deferHostActionIfPending({ [weak self, weak view] in
            guard let self, let view else { return }
            _ = self.keyboardViewDidRequestVoiceInput(view)
        }) {
            return true
        }
        closeAiPanel()
        invalidatePredictionBeforeHostEdit()
        let outcome = voiceManager.startDictation(
            model: model,
            currentDocument: currentDocumentIdentifier()
        )
        switch outcome {
        case .startedNoJump:
            scheduleVoiceNoJumpFallback()
            return true
        case .openedApp:
            return true
        case .failedToOpenApp:
            return false
        }
    }

    func keyboardViewDidRequestVoiceFinish(_ view: KeyTaoIOSKeyboardView) {
        voiceFallbackWorkItem?.cancel()
        voiceFallbackWorkItem = nil
        voiceManager?.finishDictation()
    }

    func keyboardViewDidRequestVoiceCancel(_ view: KeyTaoIOSKeyboardView) {
        handleVoiceUserInteraction()
    }

    func installKeyboardViewForTesting(_ view: KeyTaoIOSKeyboardView) {
        keyboardView?.clearActiveTouches()
        keyboardView = view
        view.delegate = self
        inputAvailable = true
        keyboardVisible = true
        if handwritingModel != nil {
            resetHandwritingForContextChange()
        }
    }

    func applyStateForTesting(_ state: KeyTaoImeState) {
        apply(state)
    }

    func setCurrentStateForTesting(_ state: KeyTaoImeState) {
        currentState = state
        updateKeyboardState()
    }

    func handleCommandForTesting(_ command: KeyTaoKeyCommand) {
        performCommand(command)
    }

    func applyHostTraitsForTesting() {
        applyHostTraits()
        checkClipboardChangeCount(automatic: true)
    }

    var isWordCardOpenForTesting: Bool { wordCardModel.isOpen }
    var wordCardWordForTesting: String { wordCardModel.word }
    var wordCardCodeForTesting: String { wordCardModel.code }
    var wordCardActiveFieldForTesting: KeyTaoWordCardField { wordCardModel.activeField }
    var wordCardUpdateCountForTesting: Int { wordCardViewStorage?.updateCountForTesting ?? 0 }
    var wordCardSuggestedCodesForTesting: [KeyTaoWordCodeChip] { wordCardModel.suggestedCodes }
    var wordCardShowsSuggestRowSlotForTesting: Bool { wordCardModel.showsSuggestRowSlot }
    var wordCardIsCodeSuggestionSelectedForTesting: Bool { wordCardModel.isCodeSuggestionSelected }
    var handwritingReplaceableTextForTesting: String? {
        get { handwritingReplaceableText }
        set { handwritingReplaceableText = newValue }
    }

    func selectWordCardFieldForTesting(_ field: KeyTaoWordCardField) {
        selectWordCardField(field)
    }

    func selectWordCardSuggestedCodeForTesting(_ code: String) {
        selectWordCardSuggestedCode(code)
    }

    func openWordCardForTesting(word: String = "", code: String = "", packageKey: String? = nil) {
        openWordCard(word: word, code: code, packageKey: packageKey, fromCandidateMenu: false)
    }

    func closeWordCardForTesting() {
        closeWordCard()
    }

    func openAiPanelForTesting() {
        openAiPanel()
    }

    func closeAiPanelForTesting() {
        closeAiPanel(animated: false)
    }

    func submitWordCardFromButtonForTesting() {
        submitWordCardFromButton()
    }

    func setEmbeddedCompositionForTesting(_ embedded: Bool, config: KeyTaoIOSImeConfig) {
        var next = config
        next.embeddedComposition = embedded
        baseKeyboardConfig = next
    }

    func insertHostTextForTesting(_ text: String) {
        _ = insertHostText(text)
    }

    func setKeyboardVisibleForTesting(_ visible: Bool) {
        keyboardVisible = visible
    }

    func setInputAvailableForTesting(_ available: Bool) {
        inputAvailable = available
    }

    func updateCloudBarForTesting() {
        updateCloudBar()
    }

    func presentMemoryReminderForTesting(step: Int) {
        keyboardVisible = true
        memoryReminderController.onOpeningStarted()
        if let gen = memoryReminderController.beginBackgroundCheck(canShow: true) {
            memoryReminderController.onBackgroundCheckResult(generation: gen, step: step, canShow: true)
        }
    }

    var memoryReminderActiveStepForTesting: Int? { memoryReminderController.activeStep }
    var hasPendingMemoryReminderTimerForTesting: Bool { memoryReminderTimerWorkItem != nil }

    func refreshCloudPredictionForTesting() {
        refreshCloudPrediction()
    }

    func voiceInsertTextForTesting(_ text: String) {
        voiceInsertText(text)
    }

    func voiceSetMarkedTextForTesting(_ text: String) {
        voiceSetMarkedText(text, selectedRange: NSRange(location: 0, length: text.utf16.count))
    }

    func keyboardViewForTesting() -> KeyTaoIOSKeyboardView? { keyboardView }

    /// The layout drops paging keys when the runtime cannot turn a page
    /// natively, but swipes, long presses and key stacks can carry the same
    /// command, so the capability is checked here as well: without
    /// `RimeChangePage` the common layer synthesizes `-`/`=`, which a schema
    /// without the default paging bindings types into the composition (D4).
    private func changeCandidatePage(backward: Bool) {
        guard engineCapabilities.nativePaging else {
            showNotice("当前 RIME 运行库不支持候选翻页")
            return
        }
        apply(engine.changePage(backward: backward))
    }

    private func commitFallbackInput(for command: KeyTaoKeyCommand) -> Bool {
        switch command.type {
        case KeyTaoCommandType.input, KeyTaoCommandType.rimeInput:
            let text = command.fallbackValue ?? command.value.orEmpty
            guard !text.isEmpty else {
                return false
            }
            commitDirect(text)
            return true
        default:
            return false
        }
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, didSelectCandidate index: Int, global: Bool) {
        handleVoiceUserInteraction()
        defer { releaseMemoryIfNeeded() }
        guard refreshInputDocumentIfNeeded() else { return }
        if !handwritingCandidates.isEmpty {
            handleHandwritingSelectCandidate(index: index)
            return
        }
        if !inputAvailable {
            showUnavailableMessage()
            return
        }
        // Both entry points exist in the vendored librime; the guard keeps
        // a future runtime without them from falling back to sending a select
        // key, which lands in the composition when the schema has none (D4).
        let supported = global
            ? engineCapabilities.globalCandidateSelection
            : engineCapabilities.candidateSelection
        guard supported else {
            showNotice("当前 RIME 运行库不支持点击选词")
            return
        }
        let firstIndex = global ? (currentState.candidates.first?.index ?? currentState.page * currentState.pageSize) : 0
        if index == firstIndex && confirmQuickAdd() { return }
        apply(global ? engine.selectCandidateGlobal(index) : engine.selectCandidate(index))
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, candidateIsUserPhrase index: Int) -> Bool {
        guard handwritingCandidates.isEmpty else { return false }
        return refreshInputDocumentIfNeeded() && inputAvailable && engineCapabilities.candidateDeletion && engine.candidateIsUserPhrase(index)
    }

    func candidateWordRequest(globalIndex: Int, word: String, schema: String) -> KeyTaoCandidateWordRequest? {
        guard handwritingCandidates.isEmpty else { return nil }
        guard refreshInputDocumentIfNeeded(), inputAvailable, globalIndex >= 0,
              !hostTraits.bypassesRime, !hostTraits.isSensitive, schema == currentState.schemaId else { return nil }
        guard let request = engine.candidateWordRequest(globalIndex: globalIndex),
              request.schema == schema, request.word == word else { return nil }
        return request
    }

    func performCandidateWordAction(globalIndex: Int, request: KeyTaoCandidateWordRequest, action: String) {
        guard candidateWordRequest(globalIndex: globalIndex, word: request.word, schema: request.schema) == request else {
            showNotice("候选词已变化，请重新选择")
            return
        }
        guard hasFullAccess else {
            showNotice("请开启键盘「允许完全访问」以编辑词库")
            return
        }
        guard KeyTaoIOSAppGroup.resolve() != nil else {
            showNotice("签名缺少 App Group，请重新签名 KeyTao")
            return
        }
        if action == "insert_code_word" {
            apply(engine.clearComposition())
            openWordCard(
                word: "",
                code: request.code,
                packageKey: request.packageKey,
                fromCandidateMenu: true
            )
            return
        }
        do {
            var request = request
            request.action = action
            switch try KeyTaoPendingWordAction.stage(JSONEncoder().encode(request), in: KeyTaoIOSPaths.userRoot()) {
            case .staged:
                apply(engine.clearComposition())
                openContainingApp(page: "ime/open")
            case .occupied:
                showNotice("已有词条请求，请先在 KeyTao App 中处理")
            case .tooLarge:
                showNotice("词条请求过长，请在 KeyTao App 中编辑")
            }
        } catch {
            showNotice("无法写入词库编辑请求")
        }
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteCandidate index: Int) -> Bool {
        guard handwritingCandidates.isEmpty else { return false }
        handleVoiceUserInteraction()
        defer { releaseMemoryIfNeeded() }
        guard refreshInputDocumentIfNeeded() else { return false }
        guard inputAvailable, engineCapabilities.candidateDeletion else {
            return false
        }
        let result = engine.deleteCandidate(index)
        apply(result.state)
        showNotice(result.deleted ? "已删除用户词" : "未能删除用户词")
        return result.deleted
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestExpandedCandidates completion: @escaping ([KeyTaoCandidate]) -> Void) {
        handleVoiceUserInteraction()
        guard refreshInputDocumentIfNeeded() else { completion([]); return }
        if !handwritingCandidates.isEmpty {
            let expanded = handwritingCandidates.enumerated().map { idx, cand in
                KeyTaoCandidate(text: cand.text, comment: nil, index: idx)
            }
            completion(expanded)
            return
        }
        if !inputAvailable {
            showUnavailableMessage()
            completion([])
            return
        }
        candidateQueue.async { [weak self] in
            let candidates = self?.engine.allCandidates(limit: Self.expandedCandidateLimit) ?? []
            DispatchQueue.main.async {
                completion(candidates)
            }
        }
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestClipboardHistory completion: @escaping ([ClipboardEntry]) -> Void) {
        refreshInputDocumentIfNeeded()
        view.update(clipboardFullAccess: hasFullAccess)
        loadClipboardHistoryIfNeeded()
        guard clipboardAccessPolicy.canShowHistory else {
            resetClipboardState()
            completion([])
            return
        }
        guard clipboardCaptureAllowed else {
            completion(clipboardEntries())
            return
        }
        if clipboardMediaCapturePending {
            clipboardMediaCompletions.append(completion)
            return
        }
        loadClipboardChangeMonitorIfNeeded()
        let changeCount = UIPasteboard.general.changeCount
        guard clipboardChangeMonitor.beginReadIfChanged(
            changeCount: changeCount,
            visible: keyboardVisible,
            hasFullAccess: hasFullAccess,
            configLoaded: clipboardConfigLoaded,
            access: clipboardAccessPolicy
        ) else {
            completion(clipboardEntries())
            return
        }
        saveClipboardChangeMonitor()
        capturePasteboardItems(expectedChangeCount: changeCount, automatic: false, completion: completion)
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteClipboardEntry key: String, media: Bool) {
        guard clipboardAccessPolicy.canShowHistory else { return }
        loadClipboardChangeMonitorIfNeeded()
        clipboardHistory.remove(key)
        reconcileClipboardMedia()
        persistClipboardHistory()
        if media {
            if let digest = KeyTaoClipboardChangeMonitor.mediaDigest(fromKey: key) {
                clipboardChangeMonitor.markDeleted(fingerprint: KeyTaoClipboardChangeMonitor.mediaFingerprint(digest: digest))
            }
        } else {
            clipboardChangeMonitor.markDeleted(fingerprint: KeyTaoClipboardChangeMonitor.textFingerprint(key))
        }
        if hasFullAccess {
            let changeCount = UIPasteboard.general.changeCount
            clipboardChangeMonitor.suppress(changeCount: changeCount)
        }
        saveClipboardChangeMonitor()
        refreshClipboardSuggestionBar()
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, toggleClipboardPin key: String) {
        guard clipboardAccessPolicy.canShowHistory else { return }
        clipboardHistory.togglePin(key)
        reconcileClipboardMedia()
        persistClipboardHistory()
    }

    func keyboardViewClearClipboardHistory(_ view: KeyTaoIOSKeyboardView) {
        guard clipboardAccessPolicy.canShowHistory else { return }
        loadClipboardChangeMonitorIfNeeded()
        let changeCount = hasFullAccess ? UIPasteboard.general.changeCount : nil
        let clearedFingerprints: [String] = clipboardHistory.records.compactMap { record in
            guard !record.pinned else { return nil }
            if let text = record.text {
                return KeyTaoClipboardChangeMonitor.textFingerprint(text)
            }
            if let digest = KeyTaoClipboardChangeMonitor.mediaDigest(fromKey: record.key) {
                return KeyTaoClipboardChangeMonitor.mediaFingerprint(digest: digest)
            }
            return nil
        }
        resetClipboardState()
        clipboardHistory.clearUnpinned()
        reconcileClipboardMedia()
        persistClipboardHistory()
        clipboardChangeMonitor.markDeleted(fingerprints: clearedFingerprints)
        if let changeCount {
            clipboardChangeMonitor.suppress(changeCount: changeCount)
        }
        saveClipboardChangeMonitor()
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitClipboardMedia key: String) {
        handleVoiceUserInteraction()
        guard !isHostTextProxyLockedBySearch else { return }
        guard refreshInputDocumentIfNeeded() else { return }
        guard clipboardReadAllowed else {
            resetClipboardState()
            return
        }
        guard let item = clipboardMedia.first(where: { "media:\($0.id)" == key }) else { return }
        let generation = clipboardMediaLifetime.currentGeneration()
        clipboardMediaQueue.async { [weak self] in
            let data = try? Data(contentsOf: item.file, options: .mappedIfSafe)
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.clipboardMediaLifetime.currentGeneration() else { return }
                guard self.clipboardReadAllowed else {
                    self.resetClipboardState()
                    return
                }
                guard self.clipboardMedia.contains(where: { $0.id == item.id }),
                      let data, data.count <= Self.clipboardMediaMaxBytes else { return }
                UIPasteboard.general.setData(data, forPasteboardType: item.pasteboardType)
                let changeCount = UIPasteboard.general.changeCount
                self.loadClipboardChangeMonitorIfNeeded()
                self.clipboardChangeMonitor.suppress(changeCount: changeCount)
                self.saveClipboardChangeMonitor()
                self.showNotice("已复制到剪贴板，请在输入框长按粘贴")
            }
        }
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, previewSetting key: String, value: String) {
        guard let current = baseKeyboardConfig,
              let next = applySetting(to: current, key: key, value: value) else { return }
        previewKeyboardPresentation(config: next)
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, persistSetting key: String, value: String) {
        if key == "accentColor" || key == "colorScheme" {
            persistThemeSetting(key: key, value: value)
            return
        }
        if key == "theme" {
            guard hasFullAccess, KeyTaoIOSAppGroup.resolve() != nil, engine.applyTheme(id: value) else {
                keyboardView?.showSwitchHint("切换主题失败", duration: 2.5)
                return
            }
            keyboardView?.markCurrentTheme(value)
            engine.releaseCaches()
            currentThemeCacheKey = nil
            updateThemeForCurrentAppearance()
            return
        }
        if key == "keyboardProfile" || key == "keyboardProfileCycle" {
            guard hasFullAccess, KeyTaoIOSAppGroup.resolve() != nil else {
                keyboardView?.showSwitchHint(
                    hasFullAccess ? "切换键盘方案失败" : "开启「允许完全访问」后可切换主题和键盘",
                    duration: 2.5
                )
                return
            }
            let targetId: String
            if key == "keyboardProfileCycle" {
                let ids = engine.listKeyboardIds()
                guard ids.count > 1 else { return }
                let idx = ids.firstIndex(of: value) ?? -1
                targetId = ids[(idx + 1) % ids.count]
            } else {
                targetId = value
            }
            guard engine.applyKeyboard(id: targetId) else {
                keyboardView?.showSwitchHint("切换键盘方案失败", duration: 2.5)
                return
            }
            if currentState.hasComposition || hasTypingHostMarkedText {
                apply(engine.reset())
            }
            engine.releaseCaches()
            let reloaded = engine.loadConfig()
            baseKeyboardConfig = reloaded
            applyKeyboardPresentation(config: reloaded)
            keyboardView?.showSwitchHint("已切换：\(reloaded.name)", duration: 2.0)
            refreshRimeOptions()
            return
        }
        if key == "reset" {
            let configWritten = engine.persistSettings(patch: defaultPanelSettingsPatch())
            let themeWritten = engine.persistThemeUi(colorScheme: "auto", accentHex: "", resetAppearance: true)
            engine.releaseCaches()
            if configWritten { applyKeyboardPresentation(config: engine.loadConfig()) }
            updateThemeForCurrentAppearance()
            if !configWritten || !themeWritten {
                keyboardView?.showSwitchHint("键盘内设置恢复失败", duration: 2.5)
            }
            return
        }
        guard let patchValue = settingPatch(key: key, value: value) else { return }
        if let current = baseKeyboardConfig {
            applyKeyboardPresentation(config: current)
        }
        if !engine.persistSettings(patch: [key: patchValue]) {
            keyboardView?.showSwitchHint("设置保存失败", duration: 2.5)
        }
    }

    private func persistThemeSetting(key: String, value: String) {
        let currentScheme = keyboardView?.currentThemeColorScheme() ?? "auto"
        let scheme = key == "colorScheme" ? value : currentScheme
        let accent: String? = key == "accentColor" ? value : nil
        guard engine.persistThemeUi(colorScheme: scheme, accentHex: accent) else {
            showNotice("主题设置保存失败")
            return
        }
        engine.releaseCaches()
        updateThemeForCurrentAppearance()
    }

    private func settingPatch(key: String, value: String) -> Any? {
        switch key {
        case "keyboardHeightDp":
            // The standard height means "not set" in this file, so the slider stores its neighbour.
            return Double(value).map { Int($0.rounded()) }
                .map { $0 == Int(KeyTaoIOSImeConfig.fallback.keyboardHeightDp) ? $0 + 1 : $0 }
        case "haptics.intensity":
            return Double(value).map { Int($0.rounded()) }
                .map { $0 == KeyTaoIOSImeConfig.unchosenHapticIntensity ? $0 + 1 : $0 }
        case "candidateBarHeightDp", "keySoundVolume":
            return Double(value).map { Int($0.rounded()) }
        case "candidateFontScale":
            return Double(value)
        case "keyHintVisible", "mnemonicHintsEnabled", "numberRowEnabled", "haptics.enabled", "keySoundEnabled", "keyPreviewEnabled":
            return Bool(value)
        default:
            return nil
        }
    }

    private func applySetting(
        to current: KeyTaoIOSImeConfig,
        key: String,
        value: String
    ) -> KeyTaoIOSImeConfig? {
        var next = current
        switch key {
        case "keyboardHeightDp":
            guard let number = Double(value) else { return nil }
            next.keyboardHeightDp = max(160, min(420, CGFloat(number.rounded())))
            next.hasCustomKeyboardHeight = true
        case "candidateBarHeightDp":
            guard let number = Double(value) else { return nil }
            next.candidateBarHeightDp = max(36, min(96, CGFloat(number.rounded())))
        case "candidateFontScale":
            guard let number = Double(value) else { return nil }
            next.candidateFontScale = max(0.8, min(1.4, CGFloat(number)))
        case "keyHintVisible":
            guard let enabled = Bool(value) else { return nil }
            next.keyHintVisible = enabled
        case "mnemonicHintsEnabled":
            guard let enabled = Bool(value) else { return nil }
            next.mnemonicHintsEnabled = enabled
        case "numberRowEnabled":
            guard let enabled = Bool(value) else { return nil }
            next.numberRowEnabled = enabled
        case "haptics.enabled":
            guard let enabled = Bool(value) else { return nil }
            next.hapticsEnabled = enabled
        case "haptics.intensity":
            guard let number = Double(value) else { return nil }
            next.hapticIntensity = max(1, min(100, Int(number.rounded())))
        case "keySoundEnabled":
            guard let enabled = Bool(value) else { return nil }
            next.keySoundEnabled = enabled
        case "keySoundVolume":
            guard let number = Double(value) else { return nil }
            next.keySoundVolume = max(0, min(100, Int(number.rounded())))
        case "keyPreviewEnabled":
            guard let enabled = Bool(value) else { return nil }
            next.keyPreviewEnabled = enabled
        default:
            return nil
        }
        return next
    }

    private func previewKeyboardPresentation(config: KeyTaoIOSImeConfig) {
        guard let keyboardView else { return }
        baseKeyboardConfig = config
        let normalized = layoutState.normalized()
        let isLandscape = currentInterfaceIsLandscape()
        let presentation = keyboardLayoutPresentation(state: normalized, isLandscape: isLandscape)
        let settingsConfig = screenSizedKeyboardConfig(config, isLandscape: isLandscape)
        let presented = presentedKeyboardConfig(settingsConfig, state: normalized, presentation: presentation)
        keyboardView.update(settingsConfig: settingsConfig)
        keyboardView.update(config: presented)
        let extraSearch = searchExtraHeight(for: presented, presentation: presentation)
        let keyboardHeight = presented.effectiveKeyboardHeightDp + presented.candidateBarHeightDp
            + extraSearch + (keyboardCloudInset?.constant ?? 0)
        keyboardHeightConstraint?.constant = keyboardHeight
        let margin = presentation.isCompact ? config.floating.marginDp : 0
        heightConstraint?.constant = keyboardHeight + (presentation.isCompact ? margin * 2 : 0)
        self.view.layoutIfNeeded()
    }

    private func defaultPanelSettingsPatch() -> [String: Any] {
        [
            "candidateFontScale": 1.0,
            "keyHintVisible": true,
            "mnemonicHintsEnabled": false,
            "keyboardHeightDp": NSNull(),
            "keyboardHeightScale": NSNull(),
            "candidateBarHeightDp": NSNull(),
            "numberRowEnabled": false,
            "haptics.enabled": true,
            "haptics.intensity": KeyTaoIOSImeConfig.unchosenHapticIntensity,
            "keySoundEnabled": false,
            "keySoundVolume": 100,
            "keyPreviewEnabled": true,
        ]
    }

    func keyboardViewCanUndo(_ view: KeyTaoIOSKeyboardView) -> Bool {
        currentState.hasComposition || !editUndoStack.isEmpty || !backspaceRestoreStack.isEmpty
    }

    func keyboardViewCanRedo(_ view: KeyTaoIOSKeyboardView) -> Bool {
        !editRedoStack.isEmpty
    }

    private func recordEditForUndo(_ kind: EditUndoKind, text: String) {
        guard !text.isEmpty, !hostTraits.isSensitive else { return }
        editUndoStack.append(EditUndoEntry(kind: kind, text: text))
        if editUndoStack.count > 100 {
            editUndoStack.removeFirst(editUndoStack.count - 100)
        }
        editRedoStack.removeAll()
    }

    /// Every mode goes through Rime first (D6). English mode is a librime
    /// option, not a keyboard-side shortcut: with `ascii_mode` on the schema's
    /// punctuation, `ascii_composer` and `key_binder` rules still apply, and
    /// librime rejects whatever it does not want so the host path below runs.
    private static func digitTargetsUnlabeledAiEntry(_ text: String, state: KeyTaoImeState) -> Bool {
        guard let first = text.first, first.isASCII, let ascii = first.asciiValue,
              ascii >= 0x30, ascii <= 0x39 else {
            return false
        }
        let digitIndex: Int
        if let keyPos = state.selectKeys.firstIndex(of: first) {
            digitIndex = state.selectKeys.distance(from: state.selectKeys.startIndex, to: keyPos)
        } else {
            digitIndex = ascii == 0x30 ? 9 : Int(ascii - 0x31)
        }
        if state.prediction {
            return digitIndex < state.candidates.count
        }
        guard let cloudStart = state.cloudStart else {
            return false
        }
        let targetIndex = state.cloudFocused ? (cloudStart + digitIndex) : digitIndex
        return targetIndex >= cloudStart && targetIndex < state.candidates.count
    }

    private func handleTextInput(_ text: String, fallbackValue: String?) {
        guard !text.isEmpty else {
            return
        }
        let fallbackText = fallbackValue ?? text
        if wordCardModel.isOpen && !wordCardModel.usesNormalScheme {
            appendWordCardText(text)
            return
        }
        if keyboardView?.isSearchEnglish == true {
            _ = keyboardView?.appendEmojiSearchText(fallbackText)
            return
        }
        // Secure and non-composing hosts (D9) are the only bypass: the session
        // policy already refuses to compose there, so do not even build a key.
        if hostTraits.bypassesRime {
            commitDirect(fallbackText)
            return
        }
        if Self.digitTargetsUnlabeledAiEntry(text, state: currentState) {
            if currentState.prediction {
                invalidatePredictionBeforeHostEdit()
                commitDirect(fallbackText)
                return
            }
            invalidateCloudPredictionContext()
        }
        guard let key = KeyTaoIOSEngine.keysym(for: text) else {
            commitDirect(fallbackText)
            return
        }
        let result = engine.processKey(key)
        if result.accepted {
            apply(result)
            return
        }
        // The common layer maps every printable character to a keysym, so Rime
        // gets a say even for full-width punctuation. When it declines, the
        // character still has to reach the host or it would be dropped.
        applyRejectedKeyFallback(result, text: fallbackText)
    }

    private func handleRimeInput(_ sequence: String, fallbackValue: String?) {
        guard !sequence.isEmpty else {
            return
        }
        let fallbackText = fallbackValue ?? sequence
        if wordCardModel.isOpen && !wordCardModel.usesNormalScheme {
            appendWordCardText(sequence)
            return
        }
        if keyboardView?.isSearchEnglish == true {
            _ = keyboardView?.appendEmojiSearchText(fallbackText)
            return
        }
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        if hostTraits.bypassesRime {
            commitDirect(fallbackText)
            return
        }
        if Self.digitTargetsUnlabeledAiEntry(sequence, state: currentState) {
            if currentState.prediction {
                invalidatePredictionBeforeHostEdit()
                if sequence.count == 1 {
                    commitDirect(fallbackText)
                    return
                }
            } else {
                invalidateCloudPredictionContext()
            }
        }

        // The key falls back as a whole only while nothing has been sent yet:
        // once a prefix is inside Rime, replaying the declared fallback text
        // would duplicate whatever that prefix already committed.
        var keys: [UInt32] = []
        keys.reserveCapacity(sequence.count)
        for character in sequence {
            guard let key = KeyTaoIOSEngine.keysym(for: String(character)) else {
                commitDirect(fallbackText)
                return
            }
            keys.append(key)
        }

        // Each keystroke of the sequence is applied before the next one is sent:
        // a mid-sequence auto-commit has to reach the host right away, otherwise
        // the following state would overwrite it and the text would be lost.
        var consumed = 0
        for key in keys {
            guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
            let result = engine.processKey(key)
            if result.accepted {
                apply(result)
                guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
                consumed += 1
                continue
            }
            // Rime declined this keystroke: apply what it still returned, then
            // hand the host only the part of the sequence Rime never consumed.
            let rejectedText = consumed == 0
                ? fallbackText
                : String(sequence.dropFirst(consumed))
            applyRejectedKeyFallback(result, text: rejectedText)
            return
        }
    }

    private func applyRejectedKeyFallback(_ result: KeyTaoImeState, text: String) {
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        apply(result)
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
        if currentState.hasComposition {
            apply(engine.commitComposition())
            guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
        }
        insertHostText(text)
    }

    private func handleBackspace() {
        if wordCardModel.isOpen {
            if wordCardModel.usesNormalScheme && currentState.hasComposition {
                let result = engine.processKey(rimeKeyBackspace)
                if result.accepted || result.hasComposition {
                    apply(result)
                } else {
                    apply(engine.reset())
                }
            } else {
                backspaceWordCard()
            }
            return
        }
        if !replayingPendingHostAction && currentState.hasComposition {
            let result = engine.processKey(rimeKeyBackspace)
            if result.accepted || result.hasComposition {
                apply(result)
            } else {
                apply(engine.reset())
            }
            return
        }
        if keyboardView?.deleteEmojiSearchText() == true { return }
        if deferHostActionIfPending({ [weak self] in
            self?.handleBackspace()
        }) {
            return
        }
        if !replayingPendingHostAction,
           markedTextOwnership.belongs(to: currentDocumentIdentifier()),
           !markedTextOwnership.text.isEmpty {
            clearHostMarkedText()
            return
        }
        backspaceGestureComposing = false
        discardPredictionAfterHostDelete()
        _ = deleteOneBeforeCursorForRestore()
    }

    private func handleBackspaceGesture(_ action: String, count: Int) {
        if wordCardModel.isOpen {
            if ["delete", "deleteSegment", "deleteAll"].contains(action) { handleBackspace() }
            return
        }
        if keyboardView?.isEmojiSearching == true {
            if ["delete", "deleteSegment", "deleteAll"].contains(action) { handleBackspace() }
            return
        }
        if !replayingPendingHostAction && !currentState.hasComposition && !backspaceGestureComposing {
            if deferHostActionIfPending({ [weak self] in
                self?.handleBackspaceGesture(action, count: count)
            }) {
                return
            }
        }
        if action == "end" {
            backspaceGestureComposing = false
            return
        }
        if action == "begin" {
            backspaceGestureComposing = !replayingPendingHostAction && currentState.hasComposition
            if backspaceGestureComposing { return }
            backspaceGestureRestoreStart = backspaceRestoreStack.count
        }
        if !replayingPendingHostAction && (currentState.hasComposition || backspaceGestureComposing) {
            switch action {
            case "delete":
                if currentState.hasComposition { handleBackspace() }
            case "deleteSegment", "deleteAll":
                if currentState.hasComposition { apply(engine.reset()) }
            case "select":
                backspaceGestureComposing = true
            case "commitSelection":
                if currentState.hasComposition { apply(engine.reset()) }
                backspaceGestureComposing = false
            case "cancelSelection":
                backspaceGestureComposing = false
            default:
                break
            }
            return
        }
        switch action {
        case "begin":
            break
        case "delete":
            discardPredictionAfterHostDelete()
            _ = deleteOneBeforeCursorForRestore()
        case "deleteSegment":
            discardPredictionAfterHostDelete()
            deleteTrailingSegmentBeforeCursorForRestore()
        case "restore":
            invalidatePredictionBeforeHostEdit()
            _ = restoreOneBackspaceText()
        case "deleteAll":
            discardPredictionAfterHostDelete()
            deleteAllBeforeCursorForRestore()
            backspaceGestureRestoreStart = 0
        case "restoreAll":
            invalidatePredictionBeforeHostEdit()
            restoreAllBackspaceText()
            backspaceGestureRestoreStart = 0
        case "restoreGesture":
            let count = max(0, backspaceRestoreStack.count - backspaceGestureRestoreStart)
            for _ in 0..<count {
                guard restoreOneBackspaceText() else { break }
            }
        case "select":
            updateBackspaceSelection(count: count)
        case "cancelSelection":
            cancelBackspaceSelection()
        case "commitSelection":
            commitBackspaceSelection()
        default:
            break
        }
        let preview = hostTraits.isSensitive
            ? ""
            : backspaceRestoreStack[
                min(backspaceGestureRestoreStart, backspaceRestoreStack.count)...
            ].reversed().joined()
        if !["select", "cancelSelection", "commitSelection"].contains(action) {
            keyboardView?.showBackspaceDeletionPreview(preview)
        }
    }

    private func updateBackspaceSelection(count: Int) {
        guard !hostTraits.isSensitive else { return }
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        resetCompositionBeforeBackspaceGesture()
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
        let originalBefore = backspaceSelectionSession.flatMap {
            $0.documentIdentifier == documentIdentifier ? $0.originalBefore : nil
        }
            ?? textDocumentProxy.documentContextBeforeInput
            ?? ""
        restoreBackspaceSelectionMarkup()
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
        let selectionLength = keyTaoTrailingDeletionSegmentsLength(
            originalBefore,
            count: max(1, min(count, 96))
        )
        let selectedText = String(originalBefore.suffix(selectionLength))
        guard !selectedText.isEmpty else {
            backspaceSelectionSession = nil
            keyboardView?.showBackspaceDeletionPreview("")
            return
        }
        withHostTextMutation {
            for _ in selectedText {
                guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
                textDocumentProxy.deleteBackward()
            }
            guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
            markedTextOwnership.claim(documentIdentifier)
            backspaceSelectionSession = BackspaceSelectionSession(
                documentIdentifier: documentIdentifier,
                originalBefore: originalBefore,
                selectedText: selectedText
            )
            textDocumentProxy.setMarkedText(
                selectedText,
                selectedRange: NSRange(location: 0, length: selectedText.utf16.count)
            )
        }
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
        keyboardView?.showBackspaceDeletionPreview(selectedText, pendingSelection: true)
    }

    private func restoreBackspaceSelectionMarkup() {
        guard let session = backspaceSelectionSession else { return }
        backspaceSelectionSession = nil
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        _ = markedTextOwnership.release(for: documentIdentifier)
        guard let documentIdentifier, session.documentIdentifier == documentIdentifier else { return }
        withHostTextMutation {
            textDocumentProxy.insertText(session.selectedText)
            guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
            textDocumentProxy.unmarkText()
        }
    }

    private func cancelBackspaceSelection() {
        restoreBackspaceSelectionMarkup()
        keyboardView?.showBackspaceDeletionPreview("")
    }

    private func commitBackspaceSelection() {
        guard let session = backspaceSelectionSession else { return }
        backspaceSelectionSession = nil
        discardPredictionAfterHostDelete()
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        guard let documentIdentifier, session.documentIdentifier == documentIdentifier else {
            _ = markedTextOwnership.release(for: documentIdentifier)
            keyboardView?.showBackspaceDeletionPreview("")
            return
        }
        let selectedText = session.selectedText
        backspaceRestoreStack.removeAll()
        backspaceGestureRestoreStart = 0
        clearHostMarkedText()
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
        backspaceRestoreStack.append(contentsOf: selectedText.reversed().map(String.init))
        keyboardView?.showBackspaceDeletionPreview(selectedText)
    }

    private func deleteTrailingSegmentBeforeCursorForRestore() {
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        let count = keyTaoTrailingDeletionSegmentLength(before)
        for _ in 0..<count {
            guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
            guard deleteOneBeforeCursorForRestore() else {
                break
            }
        }
    }

    private func deleteOneBeforeCursorForRestore() -> Bool {
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        resetCompositionBeforeBackspaceGesture()
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return false }
        return withHostTextMutation {
            if let selected = textDocumentProxy.selectedText, !selected.isEmpty {
                textDocumentProxy.deleteBackward()
                guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return false }
                backspaceRestoreStack.append(selected)
                recordEditForUndo(.deleteBackward, text: selected)
                return true
            }
            guard let before = textDocumentProxy.documentContextBeforeInput,
                  let deleted = before.last else {
                textDocumentProxy.deleteBackward()
                if embeddedCompositionEnabled {
                    hostInsertSettling = true
                    scheduleHostMarkedText()
                }
                return false
            }
            textDocumentProxy.deleteBackward()
            guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return false }
            let deletedText = String(deleted)
            backspaceRestoreStack.append(deletedText)
            recordEditForUndo(.deleteBackward, text: deletedText)
            if embeddedCompositionEnabled {
                hostInsertSettling = true
                scheduleHostMarkedText()
            }
            return true
        } ?? false
    }

    /// `documentContextBeforeInput` only returns the slice the host chose to
    /// hand over, so "delete everything before the caret" has to re-read it
    /// after every batch until the host stops giving text back.
    private func deleteAllBeforeCursorForRestore() {
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        resetCompositionBeforeBackspaceGesture()
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
        withHostTextMutation {
            var deleted = 0
            var removedChunks: [String] = []
            while deleted < Self.deleteAllBatchLimit {
                guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
                guard let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty else {
                    break
                }
                let batch = keyTaoBackwardDeletionBatch(
                    before,
                    remainingLimit: Self.deleteAllBatchLimit - deleted
                )
                for removedText in batch {
                    guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
                    textDocumentProxy.deleteBackward()
                    guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
                    backspaceRestoreStack.append(removedText)
                    removedChunks.append(removedText)
                    deleted += 1
                }
            }
            if !removedChunks.isEmpty {
                recordEditForUndo(.deleteBackward, text: removedChunks.reversed().joined())
            }
        }
    }

    private func restoreOneBackspaceText() -> Bool {
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        guard let text = backspaceRestoreStack.popLast() else {
            return false
        }
        clearHostMarkedText()
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return false }
        withHostTextMutation {
            textDocumentProxy.insertText(text)
        }
        return inputContextIsCurrent(generation, documentIdentifier: documentIdentifier)
    }

    private func restoreAllBackspaceText() {
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        guard !backspaceRestoreStack.isEmpty else {
            return
        }
        var restored = ""
        while let text = backspaceRestoreStack.popLast() {
            restored.append(text)
        }
        clearHostMarkedText()
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
        withHostTextMutation {
            textDocumentProxy.insertText(restored)
        }
    }

    private func resetCompositionBeforeBackspaceGesture() {
        guard !replayingPendingHostAction, currentState.hasComposition else {
            return
        }
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        _ = engine.reset()
        clearHostMarkedText()
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
        currentState = engine.nativeReady ? engine.state().withoutTransientCommit() : currentState.withoutTransientCommit()
        updateKeyboardState()
    }

    private func handleEnter() {
        if wordCardModel.isOpen {
            if wordCardModel.usesNormalScheme && currentState.hasComposition {
                if confirmQuickAdd(enter: true) { return }
                apply(engine.processEnter())
            } else {
                handleWordCardEnter()
            }
            return
        }
        if !replayingPendingHostAction && currentState.hasComposition {
            if confirmQuickAdd(enter: true) { return }
            // Single cross-platform Enter semantics: hand XK_Return to Rime and
            // let the common layer decide, never commit the preedit literally.
            apply(engine.processEnter())
            return
        }
        if isHostTextProxyLockedBySearch {
            return
        }
        if deferHostActionIfPending({ [weak self] in
            self?.handleEnter()
        }) {
            return
        }
        let behavior = keyboardView?.currentConfig().enterKeyBehavior ?? KeyTaoEnterKeyBehavior.system
        invalidatePredictionBeforeHostEdit()
        if behavior == KeyTaoEnterKeyBehavior.newline {
            commitLineBreak()
        } else {
            performSystemEnter()
        }
    }

    private func commitLineBreak() {
        insertHostText("\n")
    }

    private func performSystemEnter() {
        // Custom keyboards expose text insertion only; the host control interprets Return semantics.
        insertHostText("\n")
    }

    /// Space is a key like any other (D6): a schema may bind it in `key_binder`
    /// and `full_shape` turns it into U+3000, so Rime decides even when there is
    /// no composition to select from.
    private func handleSpace() {
        if wordCardModel.isOpen {
            if wordCardModel.usesNormalScheme && currentState.hasComposition {
                if confirmQuickAdd() { return }
                let result = engine.processKey(rimeKeySpace)
                if result.accepted {
                    apply(result)
                } else {
                    applyRejectedKeyFallback(result, text: " ")
                }
            } else if wordCardModel.activeField == .word {
                appendWordCardText(" ")
            }
            return
        }
        if keyboardView?.isSearchEnglish == true {
            _ = keyboardView?.appendEmojiSearchText(" ")
            return
        }
        if confirmQuickAdd() { return }
        if !replayingPendingHostAction && !currentState.hasComposition && deferHostActionIfPending({ [weak self] in
            self?.handleSpace()
        }) {
            return
        }
        let config = keyboardView?.currentConfig() ?? .fallback
        let contextBefore = textDocumentProxy.documentContextBeforeInput ?? ""
        let replace = doubleSpacePeriodTracker.shouldReplaceSpace(
            nowMs: Int(ProcessInfo.processInfo.systemUptime * 1_000),
            contextBefore: contextBefore,
            enabled: config.doubleSpacePeriodEnabled && keyboardView?.isEmojiSearching != true,
            hasComposition: currentState.hasComposition
        )
        if replace {
            _ = deleteOneBeforeCursorForRestore()
            commitDirect(isEnglishMode ? ". " : "。")
            return
        }
        if !engine.algorithmEnabled || hostTraits.bypassesRime {
            commitDirect(" ")
            return
        }
        let result = engine.processKey(rimeKeySpace)
        if result.accepted {
            apply(result)
            return
        }
        applyRejectedKeyFallback(result, text: " ")
    }

    private func confirmQuickAdd(enter: Bool = false) -> Bool {
        _ = enter
        guard !hostTraits.bypassesRime, !hostTraits.isSensitive, currentState.hasComposition,
              currentState.highlightedCandidateIndex == 0,
              currentState.candidates.first?.text == "添加自造词", engine.rawInput() == "ozz" else { return false }
        if wordCardModel.isOpen {
            apply(engine.clearComposition())
            return true
        }
        openWordCard(word: "", code: "", packageKey: nil, fromCandidateMenu: false)
        return true
    }

    private func handleMode(_ value: String?, selectEnglishSchema: Bool = false) {
        let schemaID = currentState.schemaId.isEmpty ? currentRimeSchemaID : currentState.schemaId
        let decision = keyTaoLanguageModeDecision(
            englishMode: selectEnglishSchema ? "schema" : configuredEnglishMode,
            englishSchemaID: englishSchemaID,
            value: value,
            currentSchemaID: schemaID,
            asciiMode: currentState.asciiMode
        )
        guard decision.usesEnglishSchema else {
            apply(engine.setAsciiMode(decision.targetEnglish))
            return
        }
        guard let englishSchemaID else {
            return
        }
        if (schemaID == englishSchemaID) == decision.targetEnglish {
            if currentState.asciiMode { apply(engine.setAsciiMode(false)) }
            return
        }

        let schemas = engine.listSchemas()
        let targetSchemaID: String?
        if decision.targetEnglish {
            targetSchemaID = englishSchemaID
        } else if let lastChineseSchemaID,
                  schemas.contains(where: { $0.id == lastChineseSchemaID && $0.id != englishSchemaID }) {
            targetSchemaID = lastChineseSchemaID
        } else {
            targetSchemaID = schemas.first(where: { $0.id != englishSchemaID })?.id
        }
        guard let targetSchemaID else {
            showNotice("没有可用的中文输入方案")
            refreshRimeOptions()
            return
        }

        if backspaceSelectionSession != nil {
            cancelBackspaceSelection()
        }
        if currentState.hasComposition {
            apply(engine.clearComposition())
        }
        if decision.targetEnglish,
           let current = engine.currentSchema(),
           current.id != englishSchemaID {
            lastChineseSchemaID = current.id
            chineseSwitchSnapshot = keyTaoChineseSwitchSnapshot(
                names: engine.schemaSwitches().flatMap(\.optionNames) + ["ascii_punct"],
                optionValue: engine.getOption
            )
        }

        guard var state = switchEngineSchema(targetSchemaID) else {
            showNotice("无法切换输入方案")
            refreshRimeOptions()
            return
        }
        var failedOptions: [String] = []
        if state.asciiMode { state = engine.setAsciiMode(false) }
        if !decision.targetEnglish {
            for (optionName, enabled) in chineseSwitchSnapshot {
                guard let restoredState = engine.setOption(optionName, enabled: enabled) else {
                    failedOptions.append(optionName)
                    continue
                }
                state = restoredState
            }
        }
        apply(state)
        if !failedOptions.isEmpty {
            showNotice("无法恢复 Rime 选项：\(failedOptions.joined(separator: "、"))")
        }
        refreshRimeOptions()
    }

    private func switchEngineSchema(_ schemaID: String, packageKey: String? = nil) -> KeyTaoImeState? {
        closeWordCard()
        if let packageKey {
            return engine.selectPackageSchema(packageKey, schemaID: schemaID)
        }
        return engine.selectSchema(schemaID)
    }

    private func selectRimeSchema(_ schemaID: String?, packageKey: String?) {
        guard let schemaID, !schemaID.isEmpty else {
            return
        }
        if let packageKey {
            let state = switchEngineSchema(schemaID, packageKey: packageKey)
            if let state {
                if state.accepted {
                    lastChineseSchemaID = nil
                    chineseSwitchSnapshot = [:]
                    refreshEngineCapabilities()
                }
                apply(state)
            }
            if state?.accepted != true { showNotice("无法切换输入方案") }
            refreshRimeOptions()
            return
        }
        if schemaID == englishSchemaID {
            handleMode("ascii", selectEnglishSchema: true)
            return
        }
        if englishSchemaID != nil, currentRimeSchemaID == englishSchemaID {
            lastChineseSchemaID = schemaID
            handleMode("chinese")
            return
        }
        guard let state = switchEngineSchema(schemaID) else {
            showNotice("无法切换输入方案")
            refreshRimeOptions()
            return
        }
        apply(state)
        refreshRimeOptions()
    }

    private func setRimeOption(_ optionName: String?, action: String?) {
        guard let optionName, !optionName.isEmpty, let action else {
            return
        }
        let state: KeyTaoImeState?
        if action == "true" || action == "false" {
            let enabled = action == "true"
            state = engine.setSwitchOptions([(optionName, enabled)])
        } else if let groupOptions = KeyTaoRimeSwitchPanel.decodeRadioGroupAction(action) {
            let updates = KeyTaoRimeSwitchPanel.buildRadioOptionUpdates(
                selectedOption: optionName,
                allGroupOptions: groupOptions
            )
            guard !updates.isEmpty else { return }
            state = engine.setSwitchOptions(updates)
        } else {
            return
        }
        guard let state else {
            showNotice("无法更新 Rime 选项")
            return
        }
        apply(state)
        refreshRimeOptions()
    }

    private func updateUnavailableRimeOptions() {
        var options = KeyTaoRimeOptionsState.empty
        options.showThemeAccessHint = !(hasFullAccess && KeyTaoIOSPaths.hasSharedAppGroup())
        keyboardView?.update(rimeOptions: options)
    }

    private func refreshRimeOptions() {
        let optionsOpen = keyboardView?.isRimeMenuOpen == true
        let progress = optionsOpen ? engine.schemeOperationProgress() : nil
        if optionsOpen { rimeOptionsReloadStamp = engine.loadedReloadStampSignature() }
        let schemas = engine.listSchemas()
        let currentSchema = engine.currentSchema()
        englishSchemaID = keyTaoEnglishSchemaID(schemas: schemas.map { ($0.id, $0.name) })
        currentRimeSchemaID = currentSchema?.id
        if let currentSchema, currentSchema.id != englishSchemaID {
            lastChineseSchemaID = currentSchema.id
        }
        var switches = engine.schemaSwitches()
        if !switches.contains(where: { $0.name == "ascii_punct" }) {
            switches.append(KeyTaoRimeSchemaSwitch(
                name: "ascii_punct",
                options: [],
                states: ["中文标点", "英文标点"],
                reset: nil,
                title: "标点",
                toggle: false
            ))
        }
        var optionStates: [String: Bool] = [:]
        for optionName in switches.flatMap(\.optionNames) {
            optionStates[optionName] = engine.getOption(optionName)
        }
        let fullAccess = hasFullAccess && KeyTaoIOSPaths.hasSharedAppGroup()
        var themes: [KeyTaoThemeOption] = []
        if optionsOpen, inputAvailable, fullAccess, let keyboardView {
            if let cachedThemes = keyboardView.themeOptionsForOpenPanel {
                themes = cachedThemes
            } else {
                let started = KeyTaoLog.now()
                themes = engine.listThemes()
                keyboardView.themeOptionsForOpenPanel = themes
                KeyTaoLog.event("ui", "list_themes", duration: (KeyTaoLog.now() - started) * 1000)
            }
        }
        keyboardView?.update(rimeOptions: KeyTaoRimeOptionsState(
            schemas: schemas,
            currentSchema: currentSchema,
            englishSchemaID: englishSchemaID,
            switches: switches,
            options: optionStates,
            packages: optionsOpen ? engine.listSwitcherPackages() : [],
            keyboards: (optionsOpen && fullAccess) ? engine.listKeyboards(recommendedFor: currentSchema?.id) : [],
            themes: themes,
            showThemeAccessHint: optionsOpen && !fullAccess
        ))
        if optionsOpen {
            keyboardView?.updateSchemeOperationProgress(progress)
        }
    }

    private func handleEditAction(_ action: String, value: String?) {
        if isHostTextProxyLockedBySearch,
           !["paste", "pasteText"].contains(action) { return }
        if !replayingPendingHostAction && currentState.hasComposition, handleComposingEditAction(action) {
            return
        }
        if !currentState.hasComposition && deferHostActionIfPending({ [weak self] in
            self?.handleEditAction(action, value: value)
        }) {
            return
        }
        switch action {
        case "paste":
            pasteClipboard()
        case "pasteText":
            if let text = value?.takeIfNotEmpty {
                commitDirect(text)
            }
        case "tab":
            commitDirect("\t")
        case "lineStart":
            moveToLineBoundary(start: true)
        case "lineEnd":
            moveToLineBoundary(start: false)
        case "cursorLeft":
            moveCursor(byCharacterOffset: -1)
        case "cursorRight":
            moveCursor(byCharacterOffset: 1)
        case "cursorUp":
            moveCursor(lineOffset: -1)
        case "cursorDown":
            moveCursor(lineOffset: 1)
        case "undo":
            performUndo()
        case "deleteWord":
            deleteTrailingSegmentBeforeCursorForRestore()
        case "insertPair":
            if let pair = value?.takeIfNotEmpty {
                commitDirect(pair)
                moveCursor(byCharacterOffset: -1)
            }
        case "redo":
            performRedo()
        case "clearAll":
            handleBackspaceGesture("deleteAll", count: 1)
        case "forwardDelete":
            forwardDelete()
        case "copy":
            copySelection(cut: false)
        case "cut":
            copySelection(cut: true)
        case "selectAll", "toggleSelection", "selectLeft", "selectRight":
            break
        case "repeatCommit":
            if let lastCommittedText {
                commitDirect(lastCommittedText)
            }
        default:
            break
        }
    }

    private func handleComposingEditAction(_ action: String) -> Bool {
        switch action {
        case "cursorLeft":
            let result = engine.processKey(rimeKeyLeft)
            if result.accepted { apply(result) }
            return true
        case "cursorRight":
            let result = engine.processKey(rimeKeyRight)
            if result.accepted { apply(result) }
            return true
        case "cursorUp":
            let result = engine.processKey(rimeKeyUp)
            if result.accepted { apply(result) }
            return true
        case "cursorDown":
            let result = engine.processKey(rimeKeyDown)
            if result.accepted { apply(result) }
            return true
        case "lineStart":
            let result = engine.processKey(rimeKeyHome)
            if result.accepted { apply(result) }
            return true
        case "lineEnd":
            let result = engine.processKey(rimeKeyEnd)
            if result.accepted { apply(result) }
            return true
        case "forwardDelete":
            let result = engine.processKey(rimeKeyDelete)
            if result.accepted { apply(result) }
            return true
        case "deleteWord", "undo", "clearAll":
            apply(engine.reset())
            return true
        case "redo":
            return true
        case "copy", "cut":
            let code = currentState.candidatePanel.preedit ?? currentState.preedit
            if !code.isEmpty, clipboardAccessPolicy.canShowHistory {
                guard hasFullAccess else {
                    showNotice("请在系统设置中允许 KeyTao 完全访问后使用剪贴板")
                    return true
                }
                UIPasteboard.general.string = code
                checkClipboardChangeCount(automatic: false)
            }
            if action == "cut" {
                apply(engine.reset())
            }
            return true
        default:
            return false
        }
    }

    private func copySelection(cut: Bool) {
        clearCompositionBeforeEdit()
        guard clipboardAccessPolicy.canShowHistory else {
            return
        }
        guard hasFullAccess else {
            showNotice("请在系统设置中允许 KeyTao 完全访问后使用剪贴板")
            return
        }
        guard let selectedText = textDocumentProxy.selectedText, !selectedText.isEmpty else {
            return
        }
        UIPasteboard.general.string = selectedText
        if cut {
            withHostTextMutation {
                textDocumentProxy.deleteBackward()
            }
        }
        checkClipboardChangeCount(automatic: false)
    }

    private func pasteClipboard() {
        guard hasFullAccess else {
            showNotice("请在系统设置中允许 KeyTao 完全访问后使用剪贴板")
            return
        }
        guard let text = currentClipboardText() else {
            showNotice("剪贴板为空")
            return
        }
        commitDirect(text)
    }

    private func moveToLineBoundary(start: Bool) {
        if deferHostActionIfPending({ [weak self] in
            self?.moveToLineBoundary(start: start)
        }) {
            return
        }
        clearCompositionBeforeEdit()
        withHostTextMutation {
            if start {
                let before = textDocumentProxy.documentContextBeforeInput ?? ""
                let offset = -(before.split(separator: "\n", omittingEmptySubsequences: false).last?.count ?? before.count)
                if offset != 0 {
                    textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
                }
            } else {
                let after = textDocumentProxy.documentContextAfterInput ?? ""
                let offset = after.split(separator: "\n", omittingEmptySubsequences: false).first?.count ?? after.count
                if offset != 0 {
                    textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
                }
            }
        }
    }

    private func moveCursor(byCharacterOffset offset: Int) {
        if deferHostActionIfPending({ [weak self] in
            self?.moveCursor(byCharacterOffset: offset)
        }) {
            return
        }
        clearCompositionBeforeEdit()
        withHostTextMutation {
            textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
        }
    }

    /// UIKit exposes only logical text around the caret, not wrapped visual
    /// lines, so vertical movement is best-effort within the host-provided slice.
    private func moveCursor(lineOffset: Int) {
        guard lineOffset == -1 || lineOffset == 1 else {
            return
        }
        if deferHostActionIfPending({ [weak self] in
            self?.moveCursor(lineOffset: lineOffset)
        }) {
            return
        }
        clearCompositionBeforeEdit()
        withHostTextMutation {
            let before = textDocumentProxy.documentContextBeforeInput ?? ""
            let after = textDocumentProxy.documentContextAfterInput ?? ""
            let beforeLines = before.split(separator: "\n", omittingEmptySubsequences: false)
            let currentColumn = beforeLines.last?.utf16.count ?? 0
            let offset: Int
            if lineOffset < 0 {
                guard beforeLines.count > 1 else {
                    return
                }
                let previousLineLength = beforeLines[beforeLines.count - 2].utf16.count
                offset = -currentColumn - 1 - previousLineLength + min(currentColumn, previousLineLength)
            } else {
                let afterLines = after.split(separator: "\n", omittingEmptySubsequences: false)
                guard afterLines.count > 1 else {
                    return
                }
                let currentLineRemainder = afterLines[0].utf16.count
                let nextLineLength = afterLines[1].utf16.count
                offset = currentLineRemainder + 1 + min(currentColumn, nextLineLength)
            }
            if offset != 0 {
                textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
            }
        }
    }

    private func forwardDelete() {
        clearCompositionBeforeEdit()
        discardPredictionAfterHostDelete()
        if let selected = textDocumentProxy.selectedText, !selected.isEmpty {
            withHostTextMutation {
                textDocumentProxy.deleteBackward()
            }
            recordEditForUndo(.deleteForward, text: selected)
            return
        }
        guard let after = textDocumentProxy.documentContextAfterInput,
              let firstChar = after.first else {
            return
        }
        let deleted = String(firstChar)
        let utf16Count = max(1, deleted.utf16.count)
        withHostTextMutation {
            textDocumentProxy.adjustTextPosition(byCharacterOffset: utf16Count)
            textDocumentProxy.deleteBackward()
        }
        recordEditForUndo(.deleteForward, text: deleted)
    }

    private func performUndo() {
        clearCompositionBeforeEdit()
        discardPredictionAfterHostDelete()
        guard !hostTraits.isSensitive else { return }
        if let entry = editUndoStack.popLast() {
            var applied = false
            switch entry.kind {
            case .insert:
                if (textDocumentProxy.documentContextBeforeInput ?? "").hasSuffix(entry.text) {
                    withHostTextMutation {
                        for _ in 0..<entry.text.count {
                            textDocumentProxy.deleteBackward()
                        }
                    }
                    applied = true
                } else {
                    editUndoStack.removeAll()
                    editRedoStack.removeAll()
                }
            case .deleteBackward:
                withHostTextMutation {
                    textDocumentProxy.insertText(entry.text)
                }
                if backspaceRestoreStack.last == entry.text {
                    _ = backspaceRestoreStack.popLast()
                }
                applied = true
            case .deleteForward:
                let utf16Count = entry.text.utf16.count
                withHostTextMutation {
                    textDocumentProxy.insertText(entry.text)
                    if utf16Count > 0 {
                        textDocumentProxy.adjustTextPosition(byCharacterOffset: -utf16Count)
                    }
                }
                applied = true
            }
            if applied {
                editRedoStack.append(entry)
                if editRedoStack.count > 100 {
                    editRedoStack.removeFirst(editRedoStack.count - 100)
                }
                if embeddedCompositionEnabled {
                    hostInsertSettling = true
                    scheduleHostMarkedText()
                }
                return
            }
        }
        if restoreOneBackspaceText(), embeddedCompositionEnabled {
            hostInsertSettling = true
            scheduleHostMarkedText()
        }
    }

    private func performRedo() {
        clearCompositionBeforeEdit()
        guard !hostTraits.isSensitive, let entry = editRedoStack.popLast() else { return }
        var applied = false
        switch entry.kind {
        case .insert:
            withHostTextMutation {
                textDocumentProxy.insertText(entry.text)
            }
            applied = true
        case .deleteBackward:
            if (textDocumentProxy.documentContextBeforeInput ?? "").hasSuffix(entry.text) {
                withHostTextMutation {
                    for _ in 0..<entry.text.count {
                        textDocumentProxy.deleteBackward()
                    }
                }
                applied = true
            }
        case .deleteForward:
            if (textDocumentProxy.documentContextAfterInput ?? "").hasPrefix(entry.text) {
                let utf16Count = entry.text.utf16.count
                withHostTextMutation {
                    if utf16Count > 0 {
                        textDocumentProxy.adjustTextPosition(byCharacterOffset: utf16Count)
                    }
                    for _ in 0..<entry.text.count {
                        textDocumentProxy.deleteBackward()
                    }
                }
                applied = true
            }
        }
        if applied {
            editUndoStack.append(entry)
            if editUndoStack.count > 100 {
                editUndoStack.removeFirst(editUndoStack.count - 100)
            }
            if embeddedCompositionEnabled {
                hostInsertSettling = true
                scheduleHostMarkedText()
            }
        }
    }

    private func clearCompositionBeforeEdit() {
        guard !replayingPendingHostAction else { return }
        invalidatePredictionBeforeHostEdit()
        if !currentState.hasComposition {
            return
        }
        _ = engine.reset()
        clearHostMarkedText()
        currentState = engine.nativeReady ? engine.state().withoutTransientCommit() : currentState.withoutTransientCommit()
        updateKeyboardState()
    }

    /// Reading `UIPasteboard.general.string` needs Full Access, and since iOS 16
    /// it also raises the system paste prompt. `hasStrings` is metadata only, so
    /// it lets an empty clipboard be reported without bothering the user.
    private func currentClipboardText() -> String? {
        guard clipboardReadAllowed,
              !UIPasteboard.general.hasImages, UIPasteboard.general.hasStrings else {
            return nil
        }
        return UIPasteboard.general.string?.takeIfNotEmpty
    }

    private func fallbackClipboardMediaInfo(for identifier: String) -> (mime: String, ext: String)? {
        guard let type = UTType(identifier), type.conforms(to: .data),
              !type.conforms(to: .text), !type.conforms(to: .url) else {
            return nil
        }
        let ext = type.preferredFilenameExtension ?? "bin"
        let mime = type.preferredMIMEType ?? (type.conforms(to: .image) ? "image/*" : "application/octet-stream")
        return (mime: mime, ext: ext)
    }

    private func decodePasteboardTextData(_ data: Data, typeIdentifier: String) -> String? {
        switch typeIdentifier {
        case "public.utf16-external-plain-text", "public.utf16-plain-text":
            return String(data: data, encoding: .utf16) ?? String(data: data, encoding: .utf8)
        default:
            return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16)
        }
    }

    private func readPasteboardText(
        pasteboard: UIPasteboard,
        typeIdentifier: String,
        index: Int
    ) -> KeyTaoPasteboardTextReadResult {
        autoreleasepool {
            let itemSet = IndexSet(integer: index)
            // Single pasteboard read API per item: nil means paste was denied or unavailable,
            // so never fall back to a second API call that would trigger another paste prompt.
            guard let values = pasteboard.values(forPasteboardType: typeIdentifier, inItemSet: itemSet) else {
                return .denied
            }
            guard let value = values.first else {
                return .empty
            }
            if let text = value as? String {
                return text.takeIfNotEmpty.map(KeyTaoPasteboardTextReadResult.text) ?? .empty
            }
            if let data = value as? Data,
               let text = decodePasteboardTextData(data, typeIdentifier: typeIdentifier) {
                return text.takeIfNotEmpty.map(KeyTaoPasteboardTextReadResult.text) ?? .empty
            }
            return .empty
        }
    }

    private func syncClipboardPolling() {
        let shouldPoll = clipboardChangeMonitor.shouldPoll(
            visible: keyboardVisible,
            hasFullAccess: hasFullAccess,
            configLoaded: clipboardConfigLoaded,
            access: clipboardAccessPolicy
        )
        if !shouldPoll {
            stopClipboardPolling()
            return
        }
        guard clipboardPollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkClipboardChangeCount(automatic: true)
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        clipboardPollTimer = timer
    }

    private func stopClipboardPolling() {
        clipboardPollTimer?.invalidate()
        clipboardPollTimer = nil
    }

    private static func clipboardThumbnail(file: URL, mime: String) -> (image: UIImage?, width: Int, height: Int) {
        guard mime.hasPrefix("image/"),
              let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return (nil, 0, 0)
        }
        let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard width > 0, height > 0, width <= clipboardMaxPixels / height else {
            return (nil, width, height)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: clipboardThumbPx,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
        return (image, width, height)
    }

    private func clipboardEntries() -> [ClipboardEntry] {
        guard clipboardAccessPolicy.canShowHistory else { return [] }
        return clipboardHistory.records.compactMap { record in
            guard clipboardConfig.clipboardHistoryEnabled || record.pinned else { return nil }
            if let text = record.text {
                return ClipboardEntry(
                    key: record.key,
                    text: text,
                    pinned: record.pinned,
                    timestamp: record.timestamp,
                    preview: record.preview
                )
            }
            guard let index = clipboardMedia.firstIndex(where: { "media:\($0.id)" == record.key }) else { return nil }
            if clipboardMedia[index].thumb == nil {
                clipboardMedia[index].thumb = Self.clipboardThumbnail(
                    file: clipboardMedia[index].file, mime: clipboardMedia[index].mime
                ).image
            }
            var entry = clipboardMedia[index].entry
            entry.pinned = record.pinned
            entry.timestamp = record.timestamp
            return entry
        }
    }

    private var clipboardHistoryFile: URL? {
        guard hasFullAccess else { return nil }
        return KeyTaoIOSAppGroup.resolve()?.userRoot.appendingPathComponent("clipboard/history.json")
    }

    private var clipboardConfig: KeyTaoIOSImeConfig {
        baseKeyboardConfig ?? .fallback
    }

    private var clipboardConfigLoaded: Bool {
        baseKeyboardConfig != nil && engine.clipboardConfigLoaded
    }

    private var clipboardAccessPolicy: KeyTaoClipboardAccessPolicy {
        KeyTaoClipboardAccessPolicy(
            historyEnabled: clipboardConfig.clipboardHistoryEnabled,
            hideSensitive: clipboardConfig.clipboardHideSensitive,
            isSensitive: KeyTaoHostTraits(proxy: textDocumentProxy).isSensitive
        )
    }

    private var clipboardReadAllowed: Bool {
        hasFullAccess && clipboardAccessPolicy.canShowHistory
    }

    private var clipboardCaptureAllowed: Bool {
        hasFullAccess && clipboardConfigLoaded && clipboardAccessPolicy.canRecord
    }

    private func loadClipboardHistoryIfNeeded() {
        if clipboardHistory.setLimit(clipboardConfigLoaded ? clipboardConfig.clipboardHistoryLimit : nil) {
            reconcileClipboardMedia()
            persistClipboardHistory()
        }
        guard !clipboardHistoryLoaded, let file = clipboardHistoryFile else { return }
        let loaded = KeyTaoClipboardHistory.loadOrRecoverRecords(contentsOf: file)
        if loaded.recoveredFromBrokenFile {
            keyTaoKeyboardLog.error("Clipboard history file was broken; moved aside to history.json.broken and started fresh")
        }
        let saved = loaded.records
        var loadedMediaIDs = Set<String>()
        let records = saved.filter { record in
            if record.text != nil { return true }
            guard record.key.hasPrefix("media:"), let mime = record.mime else { return false }
            let id = String(record.key.dropFirst("media:".count))
            if loadedMediaIDs.contains(id) { return true }
            let url = file.deletingLastPathComponent().appendingPathComponent(id)
            let components = id.split(separator: ".")
            let digest = components.first.map(String.init) ?? ""
            guard id == url.lastPathComponent,
                  digest.count == 64, digest.allSatisfy(\.isHexDigit),
                  components.count == 3, UUID(uuidString: String(components[1])) != nil,
                  let type = UTType(filenameExtension: url.pathExtension) ?? UTType(mimeType: mime),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? NSNumber,
                  size.intValue > 0, size.intValue <= Self.clipboardMediaMaxBytes else { return false }
            clipboardMedia.append(ClipboardMedia(
                id: id, file: url, pasteboardType: type.identifier, mime: mime,
                name: record.name ?? "剪贴板文件", size: size.intValue,
                width: record.width, height: record.height, timestamp: record.timestamp, thumb: nil
            ))
            loadedMediaIDs.insert(id)
            return true
        }
        clipboardHistory = KeyTaoClipboardHistory(records: clipboardHistory.records + records, limit: clipboardHistory.limit)
        reconcileClipboardMedia()
        clipboardHistoryLoaded = true
        if loaded.recoveredFromBrokenFile || clipboardHistoryNeedsSave || clipboardHistory.records != saved {
            persistClipboardHistory()
        }
    }

    private func persistClipboardHistory() {
        clipboardHistoryNeedsSave = true
        guard clipboardHistoryLoaded, let file = clipboardHistoryFile else { return }
        do {
            let data = try clipboardHistory.encoded()
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            clipboardHistoryNeedsSave = false
        } catch {
            showNotice("剪贴板历史保存失败")
        }
    }

    private func reconcileClipboardMedia() {
        let retained = Set(clipboardHistory.records.filter { $0.mime != nil }.map(\.key))
        clipboardMedia.removeAll { media in
            guard !retained.contains("media:\(media.id)") else { return false }
            if hasFullAccess { try? FileManager.default.removeItem(at: media.file) }
            return true
        }
    }

    private func loadClipboardChangeMonitorIfNeeded() {
        guard !clipboardChangeMonitorLoaded else { return }
        clipboardChangeMonitorLoaded = true
        clipboardChangeMonitor.load(from: KeyTaoIOSAppGroup.resolve()?.defaults)
    }

    private func saveClipboardChangeMonitor() {
        clipboardChangeMonitor.save(to: KeyTaoIOSAppGroup.resolve()?.defaults)
    }

    private func rewindActiveMediaCaptureIfNeeded() {
        guard let pendingChangeCount = activeMediaCaptureChangeCount else { return }
        activeMediaCaptureChangeCount = nil
        loadClipboardChangeMonitorIfNeeded()
        clipboardChangeMonitor.rewindIfMatching(changeCount: pendingChangeCount)
        saveClipboardChangeMonitor()
    }

    private func resetClipboardState() {
        clipboardMediaLifetime.cancel()
        rewindActiveMediaCaptureIfNeeded()
        clipboardMediaCapturePending = false
        let completions = clipboardMediaCompletions
        clipboardMediaCompletions.removeAll()
        keyboardView?.clearClipboardItems()
        keyboardView?.clearClipboardSuggestion(consume: false)
        completions.forEach { $0([]) }
        logClipboardMedia()
    }

    private func logClipboardMedia() {
        KeyTaoLog.event("ui", "clipboard_media") {
            ["count": clipboardMedia.count, "bytes": clipboardMedia.reduce(0, { $0 + $1.size })]
        }
    }

    private func loadClipboardSuggestionTrackerIfNeeded() {
        guard !clipboardSuggestionTrackerLoaded else { return }
        clipboardSuggestionTrackerLoaded = true
        clipboardSuggestionTracker.load(from: KeyTaoIOSAppGroup.resolve()?.defaults)
    }

    private func checkClipboardChangeCount(automatic: Bool = false) {
        keyboardView?.update(clipboardFullAccess: hasFullAccess)
        loadClipboardChangeMonitorIfNeeded()
        guard clipboardAccessPolicy.canShowHistory else {
            keyboardView?.clearClipboardSuggestion(consume: false)
            return
        }
        guard clipboardCaptureAllowed else {
            if !clipboardAccessPolicy.canSuggest(enabled: clipboardConfig.clipboardSuggestionEnabled) {
                keyboardView?.clearClipboardSuggestion(consume: false)
            }
            return
        }
        guard !clipboardMediaCapturePending else { return }
        let changeCount = UIPasteboard.general.changeCount
        guard clipboardChangeMonitor.beginReadIfChanged(
            changeCount: changeCount,
            visible: keyboardVisible,
            hasFullAccess: hasFullAccess,
            configLoaded: clipboardConfigLoaded,
            access: clipboardAccessPolicy
        ) else {
            return
        }
        loadClipboardHistoryIfNeeded()
        saveClipboardChangeMonitor()
        capturePasteboardItems(expectedChangeCount: changeCount, automatic: automatic, completion: nil)
    }

    private func refreshClipboardSuggestionBar(now: TimeInterval = Date().timeIntervalSince1970) {
        guard keyboardVisible, clipboardCaptureAllowed else {
            keyboardView?.clearClipboardSuggestion(consume: false)
            return
        }
        if !clipboardHistoryLoaded {
            // Skip reading history.json on cold open when the file has not been modified within
            // the suggestion timeout window (no item inside can be an unexpired suggestion).
            guard let file = clipboardHistoryFile,
                  let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let mtime = attrs[.modificationDate] as? Date else {
                keyboardView?.clearClipboardSuggestion(consume: false)
                return
            }
            let window = TimeInterval(max(5, min(120, clipboardConfig.clipboardSuggestionTimeoutSec))) + 5
            if now - mtime.timeIntervalSince1970 > window {
                keyboardView?.clearClipboardSuggestion(consume: false)
                return
            }
        }
        loadClipboardHistoryIfNeeded()
        loadClipboardSuggestionTrackerIfNeeded()
        let enabled = clipboardAccessPolicy.canSuggest(enabled: clipboardConfig.clipboardSuggestionEnabled)
        let offers = clipboardSuggestionTracker.eligibleOffers(
            from: clipboardHistory.records,
            now: now,
            timeoutSec: clipboardConfig.clipboardSuggestionTimeoutSec,
            enabled: enabled,
            maxCount: 5
        )
        if offers.isEmpty {
            keyboardView?.clearClipboardSuggestion(consume: false)
        } else {
            memoryReminderController.onCompetingStripAppeared()
            keyboardView?.update(clipboardSuggestions: offers)
        }
    }

    private func capturePasteboardItems(
        expectedChangeCount: Int,
        automatic: Bool,
        completion: (([ClipboardEntry]) -> Void)?
    ) {
        let lifetime = clipboardMediaLifetime
        let generation = lifetime.currentGeneration()
        let pasteboard = UIPasteboard.general
        let itemCount = min(pasteboard.numberOfItems, KeyTaoClipboardPasteboardPlan.maxItemsPerPaste)
        guard itemCount > 0 else {
            if automatic { keyboardView?.clearClipboardSuggestion(consume: false) }
            completion?(clipboardEntries())
            return
        }
        let itemTypes = pasteboard.types(forItemSet: IndexSet(integersIn: 0..<itemCount)) ?? []
        let plan = KeyTaoClipboardPasteboardPlan.build(
            itemTypes: itemTypes,
            historyLimit: clipboardHistory.limit,
            mediaLimit: KeyTaoClipboardHistory.maxMediaCount,
            fallbackMedia: fallbackClipboardMediaInfo(for:)
        )

        guard let readOutcome = keyTaoReadPlannedPasteboardItems(
            plan: plan,
            maxTextBytes: KeyTaoClipboardHistory.maxTextBytes,
            canContinue: { [weak self] in
                guard let self else { return false }
                return generation == lifetime.currentGeneration() &&
                    self.clipboardCaptureAllowed &&
                    pasteboard.changeCount == expectedChangeCount
            },
            readText: { typeIdentifier, index in
                self.readPasteboardText(pasteboard: pasteboard, typeIdentifier: typeIdentifier, index: index)
            }
        ) else {
            clipboardChangeMonitor.rewindIfMatching(changeCount: expectedChangeCount)
            saveClipboardChangeMonitor()
            completion?(clipboardEntries())
            return
        }

        if readOutcome.denied {
            // User denied paste or pasteboard refused access: keep lastObservedChangeCount
            // persisted so we never re-prompt for this unchanged pasteboard.
            completion?(clipboardEntries())
            return
        }

        var textEntries: [(index: Int, text: String)] = readOutcome.entries.map { ($0.index, $0.text) }
        let mediaEntries = readOutcome.mediaItems

        if plan.items.isEmpty, !pasteboard.hasImages, pasteboard.hasStrings {
            let strings = autoreleasepool { pasteboard.strings ?? [] }
            guard generation == lifetime.currentGeneration(),
                  clipboardCaptureAllowed,
                  pasteboard.changeCount == expectedChangeCount else {
                clipboardChangeMonitor.rewindIfMatching(changeCount: expectedChangeCount)
                saveClipboardChangeMonitor()
                completion?(clipboardEntries())
                return
            }
            for (index, raw) in strings.prefix(KeyTaoClipboardPasteboardPlan.maxItemsPerPaste).enumerated() {
                if let text = raw.takeIfNotEmpty, text.utf8.count <= KeyTaoClipboardHistory.maxTextBytes {
                    textEntries.append((index, text))
                }
            }
        }

        let baseTimestamp = Date().timeIntervalSince1970
        let defaults = KeyTaoIOSAppGroup.resolve()?.defaults
        if !textEntries.isEmpty {
            loadClipboardSuggestionTrackerIfNeeded()
            let hasOtherText = textEntries.contains { entry in
                !clipboardChangeMonitor.isDeleted(fingerprint: KeyTaoClipboardChangeMonitor.textFingerprint(entry.text))
            }
            if hasOtherText {
                if clipboardChangeMonitor.clearDeletedFingerprints() {
                    saveClipboardChangeMonitor()
                }
            }
            textEntries.removeAll { entry in
                clipboardChangeMonitor.isDeleted(fingerprint: KeyTaoClipboardChangeMonitor.textFingerprint(entry.text))
            }
            if !textEntries.isEmpty {
                let primaryText = textEntries[0].text
                let suggestionEnabled = clipboardAccessPolicy.canSuggest(enabled: clipboardConfig.clipboardSuggestionEnabled)
                let observedAt = clipboardSuggestionTracker.observe(
                    text: primaryText,
                    changeCount: expectedChangeCount,
                    now: baseTimestamp
                )
                clipboardSuggestionTracker.save(to: defaults)
                for entry in textEntries {
                    let ts = KeyTaoClipboardPasteboardPlan.itemTimestamp(
                        baseTimestamp: observedAt,
                        index: entry.index
                    )
                    clipboardHistory.upsert(KeyTaoClipboardRecord(key: entry.text, text: entry.text, timestamp: ts))
                }
                reconcileClipboardMedia()
                persistClipboardHistory()
                if keyboardView?.isClipboardPanelOpen == true {
                    keyboardView?.refreshClipboardItems(clipboardEntries())
                }
                if automatic {
                    dismissCloudPrediction()
                }
                if automatic && suggestionEnabled {
                    refreshClipboardSuggestionBar(now: baseTimestamp)
                } else if !suggestionEnabled {
                    keyboardView?.clearClipboardSuggestion(consume: false)
                }
            }
        } else if automatic && mediaEntries.isEmpty {
            refreshClipboardSuggestionBar(now: baseTimestamp)
        }

        guard !mediaEntries.isEmpty else {
            completion?(clipboardEntries())
            return
        }

        activeMediaCaptureChangeCount = expectedChangeCount
        clipboardMediaCapturePending = true
        if let completion {
            clipboardMediaCompletions.append(completion)
        }
        capturePlannedMediaSequentially(
            remaining: mediaEntries[...],
            expectedChangeCount: expectedChangeCount,
            baseTimestamp: baseTimestamp,
            generation: generation
        )
    }

    /// Reads and persists media items strictly one at a time so the keyboard
    /// extension never holds more than a single picture's bytes in memory.
    private func capturePlannedMediaSequentially(
        remaining: ArraySlice<KeyTaoClipboardPasteboardPlan.PlannedItem>,
        expectedChangeCount: Int,
        baseTimestamp: TimeInterval,
        generation: Int
    ) {
        let lifetime = clipboardMediaLifetime
        func finishMediaBatch(completed: Bool) {
            if completed {
                activeMediaCaptureChangeCount = nil
            } else {
                rewindActiveMediaCaptureIfNeeded()
            }
            clipboardMediaCapturePending = false
            let completions = clipboardMediaCompletions
            clipboardMediaCompletions.removeAll()
            let entries = clipboardEntries()
            if keyboardView?.isClipboardPanelOpen == true {
                keyboardView?.refreshClipboardItems(entries)
            }
            completions.forEach { $0(entries) }
        }

        guard generation == lifetime.currentGeneration(), clipboardCaptureAllowed else {
            finishMediaBatch(completed: false)
            return
        }
        guard let nextItem = remaining.first else {
            finishMediaBatch(completed: true)
            return
        }
        let rest = remaining.dropFirst()
        guard case .media(let typeIdentifier, let mime, let fileExtension) = nextItem.kind else {
            capturePlannedMediaSequentially(
                remaining: rest,
                expectedChangeCount: expectedChangeCount,
                baseTimestamp: baseTimestamp,
                generation: generation
            )
            return
        }
        guard UIPasteboard.general.changeCount == expectedChangeCount else {
            finishMediaBatch(completed: false)
            return
        }

        let itemTimestamp = KeyTaoClipboardPasteboardPlan.itemTimestamp(
            baseTimestamp: baseTimestamp,
            index: nextItem.index
        )
        let loaded: (data: Data, digest: String)? = autoreleasepool {
            guard let data = UIPasteboard.general.data(
                forPasteboardType: typeIdentifier,
                inItemSet: IndexSet(integer: nextItem.index)
            )?.first else { return nil }
            guard UIPasteboard.general.changeCount == expectedChangeCount,
                  !data.isEmpty,
                  data.count <= Self.clipboardMediaMaxBytes else { return nil }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return (data, digest)
        }
        guard let loaded else {
            capturePlannedMediaSequentially(
                remaining: rest,
                expectedChangeCount: expectedChangeCount,
                baseTimestamp: baseTimestamp,
                generation: generation
            )
            return
        }

        let mediaFingerprint = KeyTaoClipboardChangeMonitor.mediaFingerprint(digest: loaded.digest)
        if clipboardChangeMonitor.isDeleted(fingerprint: mediaFingerprint) {
            capturePlannedMediaSequentially(
                remaining: rest,
                expectedChangeCount: expectedChangeCount,
                baseTimestamp: baseTimestamp,
                generation: generation
            )
            return
        }
        if clipboardChangeMonitor.clearDeletedFingerprints() {
            saveClipboardChangeMonitor()
        }

        if let existing = clipboardMedia.first(where: { $0.id.hasPrefix(loaded.digest + ".") }) {
            clipboardHistory.upsert(KeyTaoClipboardRecord(
                key: "media:\(existing.id)", mime: existing.mime, name: existing.name, size: existing.size,
                width: existing.width, height: existing.height, timestamp: itemTimestamp
            ))
            reconcileClipboardMedia()
            persistClipboardHistory()
            if keyboardView?.isClipboardPanelOpen == true {
                keyboardView?.refreshClipboardItems(clipboardEntries())
            }
            capturePlannedMediaSequentially(
                remaining: rest,
                expectedChangeCount: expectedChangeCount,
                baseTimestamp: baseTimestamp,
                generation: generation
            )
            return
        }

        let byteCount = loaded.data.count
        while clipboardMedia.reduce(0, { $0 + $1.size }) + byteCount > Self.clipboardMediaTotalBytes {
            guard let evicted = clipboardHistory.records.last(where: { $0.mime != nil && !$0.pinned }) else {
                capturePlannedMediaSequentially(
                    remaining: rest,
                    expectedChangeCount: expectedChangeCount,
                    baseTimestamp: baseTimestamp,
                    generation: generation
                )
                return
            }
            clipboardHistory.remove(evicted.key)
            reconcileClipboardMedia()
            persistClipboardHistory()
        }

        let id = loaded.digest + "." + UUID().uuidString + "." + fileExtension
        let name = "剪贴板文件.\(fileExtension)"
        let directory = clipboardHistoryFile?.deletingLastPathComponent() ?? KeyTaoIOSPaths.clipboardDir()
        let file = directory.appendingPathComponent(id)
        var pendingData: Data? = loaded.data
        clipboardMediaQueue.async { [weak self] in
            let media: ClipboardMedia? = autoreleasepool {
                guard let bytes = pendingData else { return nil }
                pendingData = nil
                guard lifetime.write(bytes, to: file, generation: generation) else { return nil }
                let preview = Self.clipboardThumbnail(file: file, mime: mime)
                return ClipboardMedia(
                    id: id, file: file, pasteboardType: typeIdentifier, mime: mime,
                    name: name, size: byteCount, width: preview.width, height: preview.height,
                    timestamp: itemTimestamp, thumb: preview.image
                )
            }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      generation == lifetime.currentGeneration() else {
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                guard self.clipboardCaptureAllowed else {
                    try? FileManager.default.removeItem(at: file)
                    self.resetClipboardState()
                    return
                }
                if let media {
                    self.clipboardMedia.insert(media, at: 0)
                    self.clipboardHistory.upsert(KeyTaoClipboardRecord(
                        key: "media:\(media.id)", mime: media.mime, name: media.name, size: media.size,
                        width: media.width, height: media.height, timestamp: media.timestamp
                    ))
                    self.reconcileClipboardMedia()
                    self.persistClipboardHistory()
                    self.logClipboardMedia()
                    if self.keyboardView?.isClipboardPanelOpen == true {
                        self.keyboardView?.refreshClipboardItems(self.clipboardEntries())
                    }
                }
                self.capturePlannedMediaSequentially(
                    remaining: rest,
                    expectedChangeCount: expectedChangeCount,
                    baseTimestamp: baseTimestamp,
                    generation: generation
                )
            }
        }
    }

    @discardableResult
    private func commitPendingComposition() -> Bool {
        guard !runtimeStarting || queuedCommands.isEmpty else { return false }
        guard currentState.hasComposition else { return true }
        guard engine.nativeReady else { return false }
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        if currentState.isPackageSwitcher {
            apply(engine.processKey(rimeKeyEscape))
            guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier),
                  !currentState.isPackageSwitcher else { return false }
        }
        if !currentState.candidates.isEmpty || !currentState.candidatePanel.candidates.isEmpty {
            if engineCapabilities.candidateSelection {
                apply(engine.selectCandidate(0))
            } else if engineCapabilities.globalCandidateSelection {
                let index = currentState.candidates.first?.index
                    ?? currentState.candidatePanel.candidates.first?.index
                    ?? currentState.page * currentState.pageSize
                apply(engine.selectCandidateGlobal(index))
            } else {
                showNotice("当前 RIME 运行库不支持提交首选")
                return false
            }
            guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return false }
            if currentState.hasComposition {
                apply(engine.commitComposition())
                guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return false }
            }
        }
        if currentState.hasComposition {
            // Enter uses the core's raw-input fallback; display preedit is not raw code.
            apply(engine.processEnter())
            guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return false }
        }
        return !currentState.hasComposition
    }

    private func commitDirect(_ text: String) {
        guard !text.isEmpty else { return }
        if !replayingPendingHostAction && !currentState.hasComposition && deferHostActionIfPending({ [weak self] in
            self?.commitDirect(text)
        }) {
            return
        }
        if !replayingPendingHostAction {
            guard commitPendingComposition() else { return }
        }
        if keyboardView?.isPastingClipboardSuggestion != true {
            keyboardView?.clearClipboardSuggestion(consume: true)
        }
        invalidatePredictionBeforeHostEdit()
        guard insertHostText(text) else { return }
        if !replayingPendingHostAction {
            currentState = engine.nativeReady ? engine.state().withoutTransientCommit() : currentState.withoutTransientCommit()
            updateKeyboardState()
        }
        keyboardView?.didCommitDirectInput()
    }

    private func apply(_ state: KeyTaoImeState) {
        let keystrokeStarted = pendingKeystrokeStarted
        pendingKeystrokeStarted = nil
        let started = runtimeMetricsEnabled ? KeyTaoLog.now() : nil
        defer {
            if let keystrokeStarted {
                keytao_log_keystroke((KeyTaoLog.now() - keystrokeStarted) * 1000)
            }
            if let started { applyHistogram.record((KeyTaoLog.now() - started) * 1000) }
        }
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        if state.hasComposition || !state.committed.isEmpty {
            keyboardView?.clearClipboardSuggestion(consume: true)
        }
        if state.deleteBefore > 0 {
            if wordCardModel.isOpen {
                if !state.committed.isEmpty {
                    appendWordCardText(state.committed)
                }
            } else if keyboardView?.isEmojiSearching == true {
                _ = keyboardView?.applyEmojiSearchReplacement(
                    deleteBefore: state.deleteBefore,
                    replaceOriginal: state.replaceOriginal,
                    committed: state.committed
                )
            } else if !state.committed.isEmpty {
                if deferHostActionIfPending({ [weak self] in
                    guard let self else { return }
                    if !self.applyInlineCorrection(state) {
                        self.invalidateCloudPredictionContext()
                    }
                }) {
                    // Pending host commit will settle first, then apply inline correction in order.
                } else if !applyInlineCorrection(state) {
                    invalidateCloudPredictionContext()
                }
            }
        } else if !state.committed.isEmpty {
            guard insertHostText(state.committed) else { return }
        }
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
        currentState = state.withoutTransientCommit()
        updateHostMarkedText()
        guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
        updateKeyboardState()
        if let hint = state.switchHint, !hint.isEmpty {
            keyboardView?.showSwitchHint(hint)
        }
    }

    private func applyInlineCorrection(_ state: KeyTaoImeState) -> Bool {
        let proxy = textDocumentProxy
        guard pendingHostInsert == nil, markedTextOwnership.text.isEmpty,
              backspaceSelectionSession == nil,
              proxy.selectedText?.isEmpty != false,
              let original = state.replaceOriginal else { return false }
        if let context = proxy.documentContextBeforeInput {
            guard context.hasSuffix(original) else { return false }
        } else if original.unicodeScalars.count != state.deleteBefore {
            return false
        }
        // Trim the longest shared grapheme-cluster prefix so UITextDocumentProxy
        // deletes and inserts only the differing suffix (minimal IPC & flicker).
        var origIdx = original.startIndex
        var commIdx = state.committed.startIndex
        while origIdx < original.endIndex && commIdx < state.committed.endIndex
                && original[origIdx] == state.committed[commIdx] {
            origIdx = original.index(after: origIdx)
            commIdx = state.committed.index(after: commIdx)
        }
        let deleteCount = original[origIdx...].count
        let insertSuffix = String(state.committed[commIdx...])
        backspaceRestoreStack.removeAll()
        rememberTextToRepeat(state.committed)
        withHostTextMutation {
            for _ in 0..<deleteCount { proxy.deleteBackward() }
            if !insertSuffix.isEmpty {
                proxy.insertText(insertSuffix)
            }
        }
        return true
    }

    private func aiPanelCollapsedTransform(for panel: UIView, anchor: CGPoint?) -> CGAffineTransform {
        let sx: CGFloat = 0.18
        let sy: CGFloat = 0.12
        let target = anchor ?? CGPoint(x: panel.bounds.width * 0.35, y: 20)
        let dx = target.x - panel.center.x
        let dy = target.y - panel.center.y - 6
        return CGAffineTransform(translationX: dx, y: dy).scaledBy(x: sx, y: sy)
    }

    private func layoutAiPanel() {
        guard let aiPanel, let keyboardView, let container = keyboardView.superview else { return }
        let savedTransform = aiPanel.transform
        aiPanel.transform = .identity
        aiPanel.frame = aiPanel.live
            ? CGRect(x: 0, y: 0, width: container.bounds.width, height: aiLiveHeight)
            : container.bounds
        aiPanel.transform = savedTransform
    }

    private func closeAiPanel(animated: Bool = false) {
        departingAiPanel?.layer.removeAllAnimations()
        departingAiPanel?.removeFromSuperview()
        departingAiPanel = nil
        keyboardView?.setAiPanelLoading(false)
        guard let aiPanel else { return }
        aiPanel.cancel()
        self.aiPanel = nil
        keyboardView?.accessibilityElementsHidden = false
        updateCloudBar()
        syncHandwritingTallPresentationIfNeeded()
        if animated && !aiPanel.live && !UIAccessibility.isReduceMotionEnabled {
            departingAiPanel = aiPanel
            let anchor = aiPanelAnchorInContainer
            let collapsed = aiPanelCollapsedTransform(for: aiPanel, anchor: anchor)
            UIView.animate(
                withDuration: 0.17,
                delay: 0,
                options: [.curveEaseIn, .beginFromCurrentState],
                animations: {
                    aiPanel.transform = collapsed
                    aiPanel.alpha = 0
                },
                completion: { [weak self] _ in
                    aiPanel.removeFromSuperview()
                    if self?.departingAiPanel === aiPanel {
                        self?.departingAiPanel = nil
                    }
                }
            )
        } else {
            aiPanel.removeFromSuperview()
        }
    }

    private func captureAiSource() -> KeyTaoIOSAiSource? {
        guard !hostTraits.isSensitive, !hostTraits.bypassesRime,
              !currentState.hasComposition, backspaceSelectionSession == nil,
              keyboardView?.isEmojiSearching != true else { return nil }
        let proxy = textDocumentProxy
        let selection = proxy.selectedText ?? ""
        let before = String((proxy.documentContextBeforeInput ?? "").suffix(200))
        let after = String((proxy.documentContextAfterInput ?? "").prefix(32))
        let text = selection.isEmpty ? KeyTaoIOSAiSource.latestSentence(before) : selection
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return KeyTaoIOSAiSource(text: text, selected: !selection.isEmpty, before: before, after: after)
    }

    private func openAiPanel() {
        memoryReminderController.onCompetingStripAppeared()
        handleVoiceUserInteraction()
        closeWordCard()
        if deferHostActionIfPending({ [weak self] in
            self?.openAiPanel()
        }) {
            return
        }
        guard let keyboardView, let container = keyboardView.superview else { return }
        guard !hostTraits.isSensitive, !hostTraits.bypassesRime else {
            showNotice("当前输入框不支持 AI")
            return
        }
        let anchor = keyboardView.aiToolbarAnchorCenter().map { keyboardView.convert($0, to: container) }
        aiPanelAnchorInContainer = anchor
        closeAiPanel(animated: false)
        let generation = inputContextGeneration
        let document = currentDocumentIdentifier()
        let panel = KeyTaoIOSAiPanel(
            theme: currentTheme,
            capture: { [weak self] in
                guard let self, self.inputContextIsCurrent(generation, documentIdentifier: document) else { return nil }
                return self.captureAiSource()
            },
            write: { [weak self] source, result, replace in
                guard let self, self.hasFullAccess,
                      self.inputContextIsCurrent(generation, documentIdentifier: document),
                      self.captureAiSource() == source else { return false }
                self.withHostTextMutation {
                    if replace && !source.selected {
                        for _ in source.text { self.textDocumentProxy.deleteBackward() }
                    }
                    self.textDocumentProxy.insertText(!replace && source.selected ? source.text + result : result)
                }
                self.backspaceRestoreStack.removeAll()
                self.editUndoStack.removeAll()
                self.editRedoStack.removeAll()
                self.lastCommittedText = result
                // Suggestions for the old sentence do not fit the rewritten one.
                self.discardPredictionAfterHostDelete()
                return true
            },
            hasFullAccess: { [weak self] in self?.hasFullAccess == true },
            modeChanged: { [weak self] in
                guard let self else { return }
                self.keyboardView?.accessibilityElementsHidden = self.aiPanel?.live != true
                self.updateCloudBar()
                self.layoutAiPanel()
            },
            openSubscription: { [weak self] reason in
                self?.openContainingApp(page: "ai-subscribe", aiReason: reason)
            },
            close: { [weak self] in self?.closeAiPanel(animated: true) },
            onLoadingChanged: { [weak self] loading in
                self?.keyboardView?.setAiPanelLoading(loading)
            }
        )
        aiPanel = panel
        keyboardView.accessibilityElementsHidden = true
        container.addSubview(panel)
        updateCloudBar()
        syncHandwritingTallPresentationIfNeeded()
        layoutAiPanel()
        if !UIAccessibility.isReduceMotionEnabled {
            panel.transform = aiPanelCollapsedTransform(for: panel, anchor: anchor)
            panel.alpha = 0
            UIView.animate(
                withDuration: 0.28,
                delay: 0,
                usingSpringWithDamping: 0.86,
                initialSpringVelocity: 0.4,
                options: [.curveEaseOut, .allowUserInteraction],
                animations: {
                    panel.transform = .identity
                    panel.alpha = 1
                }
            )
        }
        panel.open()
    }

    private func updateKeyboardState(isAsyncPredictionUpdate: Bool = false) {
        aiPanel?.editorChanged()
        keyboardView?.update(state: handwritingOverlaidState(from: currentState))
        updateCloudBar(isAsyncPredictionUpdate: isAsyncPredictionUpdate)
    }

    private func isCloudPredictionAllowedNow() -> Bool {
        keyboardVisible
            && inputAvailable
            && !hostTraits.bypassesRime
            && !hostTraits.isSensitive
            && !wordCardModel.isOpen
            && aiPanel == nil
            && keyboardView?.allowsCloudBar == true
    }

    private func refreshCloudPredictionAccess(force: Bool = false) {
        guard keyboardVisible, Self.predictionOwner === self else { return }
        let allowed = hasFullAccess
        guard force || allowed != predictionAccess else { return }
        predictionAccess = allowed
        let file = allowed ? KeyTaoIOSAppGroup.resolve()?.predictionAuthFile : nil
        KeyTaoIOSEngine.configureCloudPrediction(authFile: file)
        if file == nil, currentState.hasVisiblePrediction || currentState.cloudStart != nil {
            currentState = engine.state().withoutTransientCommit()
            updateKeyboardState()
        }
    }

    private func refreshCloudPrediction() {
        refreshCloudPredictionAccess()
        guard isCloudPredictionAllowedNow(), engine.nativeReady,
              !resettingInputContext,
              refreshInputDocumentIfNeeded() else { return }
        let state = engine.state().withoutTransientCommit()
        if keyboardView?.hasVisibleClipboardSuggestions == true, !state.hasComposition {
            if state.hasVisiblePrediction {
                dismissCloudPrediction()
            }
            return
        }
        guard state != currentState,
              state.hasVisiblePrediction || state.cloudStart != nil
                || state.predictionSource != currentState.predictionSource
                || currentState.hasVisiblePrediction || currentState.cloudStart != nil
        else { return }
        currentState = state
        updateKeyboardState(isAsyncPredictionUpdate: true)
    }

    private func selectCloudCandidate(_ candidate: KeyTaoCandidate) {
        handleVoiceUserInteraction()
        refreshCloudPredictionAccess()
        guard isCloudPredictionAllowedNow(), refreshInputDocumentIfNeeded() else { return }
        let liveCloud = engine.state().cloudCandidates
        if let live = liveCloud.first(where: { $0.text == candidate.text && $0.replace == candidate.replace }),
           let index = live.index {
            apply(engine.selectCandidate(index))
            return
        }
        // Finger-locked suggestion whose live list refreshed or cleared mid-touch:
        // commit exactly what the finger touched.
        if let replace = candidate.replace, !replace.isEmpty {
            invalidateCloudPredictionContext()
            var synthetic = (engine.nativeReady ? engine.clearComposition() : engine.state()).withoutTransientCommit()
            synthetic.prediction = false
            synthetic.predictionLoading = false
            synthetic.cloudStart = nil
            synthetic.cloudFocused = false
            synthetic.candidates = []
            synthetic.committed = candidate.text
            synthetic.deleteBefore = candidate.deleteChars ?? replace.unicodeScalars.count
            synthetic.replaceOriginal = replace
            apply(synthetic)
            return
        }
        if currentState.hasComposition {
            currentState = engine.clearComposition().withoutTransientCommit()
            keyboardView?.update(state: currentState)
        }
        commitDirect(candidate.text)
    }

    private func dismissCloudPrediction() {
        guard !resettingInputContext else { return }
        if engine.nativeReady, !currentState.hasComposition {
            // Also ends a request that is still running, so a late answer cannot bring the row
            // back. The habit chain stays: the next word is still learned.
            currentState = engine.clearComposition().withoutTransientCommit()
            updateKeyboardState()
        } else if currentState.prediction {
            currentState.prediction = false
            currentState.predictionSource = nil
            currentState.candidates = []
            updateKeyboardState()
        } else if currentState.cloudStart != nil || currentState.predictionLoading {
            if let start = currentState.cloudStart {
                currentState.candidates = Array(currentState.candidates.prefix(start))
                currentState.cloudStart = nil
            }
            currentState.predictionLoading = false
            updateKeyboardState()
        }
    }

    private func forgetHabitSuggestion(_ text: String) {
        guard !resettingInputContext, !text.isEmpty, engine.nativeReady else { return }
        guard let next = engine.forgetHabitSuggestion(text) else { return }
        currentState = next.withoutTransientCommit()
        updateKeyboardState()
    }

    private func discardPredictionAfterHostDelete() {
        guard !resettingInputContext, !currentState.hasComposition else { return }
        engine.discardPredictionAfterDelete()
        if currentState.hasVisiblePrediction, engine.nativeReady {
            currentState = engine.state().withoutTransientCommit()
            updateKeyboardState()
        }
    }

    private func invalidatePredictionBeforeHostEdit() {
        guard !resettingInputContext, !currentState.hasComposition else { return }
        invalidateCloudPredictionContext()
        if currentState.hasVisiblePrediction, engine.nativeReady {
            currentState = engine.state().withoutTransientCommit()
            updateKeyboardState()
        }
    }

    private func invalidateCloudPredictionContext() {
        if Self.predictionOwner === self { keytao_clear_prediction_context() }
    }

    private func updateCloudBar(isAsyncPredictionUpdate: Bool = false) {
        guard let keyboardView, let keyboardCloudInset else { return }
        if wordCardModel.isOpen {
            wordCardModel.setMaxCardHeight(wordCardMaxHeight())
        }
        let wordCardVisible = wordCardModel.isOpen
        let wordCardHeight = wordCardModel.cardHeight
        let canShowCloud = isCloudPredictionAllowedNow()
        let becameAllowed = canShowCloud && !wasCloudPredictionAllowed
        wasCloudPredictionAllowed = canShowCloud
        if becameAllowed, !isAsyncPredictionUpdate, engine.nativeReady, !resettingInputContext {
            let liveState = engine.state().withoutTransientCommit()
            if liveState != currentState {
                currentState = liveState
                keyboardView.update(state: handwritingOverlaidState(from: currentState))
            }
        }
        let candidates = canShowCloud ? currentState.cloudCandidates : []
        let postCommit = canShowCloud && currentState.prediction && !candidates.isEmpty
        let loading = canShowCloud && currentState.predictionLoading
        let source = canShowCloud ? currentState.predictionSource : nil
        let inset = KeyTaoKeyboardTopBarInset.topInset(
            aiLiveHeight: aiLiveHeight,
            hasTypingAiSuggestions: !postCommit && !candidates.isEmpty,
            hasAfterCommitAiSuggestions: postCommit,
            wordCardHeight: wordCardHeight
        )
        let delta = inset - keyboardCloudInset.constant
        if delta != 0, appliedHandwritingTallExtraHeight > 0, hasAnyFingerDownForHandwritingTallGuard {
            pendingHandwritingTallSync = true
            return
        }
        if wordCardVisible {
            let card = ensureWordCardView()
            card.isHidden = false
            card.isUserInteractionEnabled = true
            wordCardHeightConstraint?.constant = wordCardHeight
            card.update(
                model: wordCardModel,
                theme: currentTheme,
                fontScale: keyboardView.currentConfig().candidateFontScale,
                traitCollection: traitCollection
            )
        } else if let card = wordCardViewStorage {
            card.isHidden = true
            card.isUserInteractionEnabled = false
            wordCardHeightConstraint?.constant = 0
        }
        keyboardView.updateCloudPredictions(
            candidates: candidates,
            postCommit: postCommit,
            loading: loading,
            predictionSource: source,
            isAsyncPredictionUpdate: isAsyncPredictionUpdate
        )
        guard delta != 0 else { return }
        keyboardCloudInset.constant = inset
        if appliedHandwritingTallExtraHeight > 0, !isApplyingKeyboardPresentation,
           syncHandwritingTallPresentationIfNeeded() {
            return
        }
        if let keyboardHeightConstraint { keyboardHeightConstraint.constant += delta }
        if let heightConstraint { heightConstraint.constant += delta }
        guard !isApplyingKeyboardPresentation else { return }
        if keyboardVisible && !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                self.view.layoutIfNeeded()
            }
        } else {
            view.layoutIfNeeded()
        }
    }

    // MARK: - Word card

    private func openWordCard(word: String, code: String, packageKey: String?, fromCandidateMenu: Bool) {
        memoryReminderController.onCompetingStripAppeared()
        handleVoiceUserInteraction()
        guard !hostTraits.bypassesRime, !hostTraits.isSensitive else {
            showNotice("当前输入框不支持快捷加词")
            return
        }
        if wordCardModel.isOpen && word.isEmpty && code.isEmpty {
            return
        }
        // The open card locks the host document: finish what is still on its way there first.
        clearHostMarkedText()
        if deferHostActionIfPending({ [weak self] in
            self?.openWordCard(word: word, code: code, packageKey: packageKey, fromCandidateMenu: fromCandidateMenu)
        }) {
            return
        }
        let effectivePackageKey = packageKey ?? engine.activePackageKey()
        let effectiveSchemaID = currentState.schemaId.isEmpty ? currentRimeSchemaID : currentState.schemaId
        let outcome = wordCardModel.open(
            word: word,
            code: code,
            hasFullAccess: hasFullAccess,
            hasAppGroup: KeyTaoIOSAppGroup.resolve() != nil,
            fromCandidateMenu: fromCandidateMenu,
            packageKey: effectivePackageKey,
            schemaId: effectiveSchemaID,
            maxCardHeight: wordCardMaxHeight()
        )
        switch outcome {
        case .denied(let message):
            showNotice(message)
        case .opened:
            invalidateHandwritingReplace()
            wordCardSubmitGeneration &+= 1
            if keyboardView?.isEmojiSearching == true {
                keyboardView?.endSearch()
            }
            closeAiPanel(animated: false)
            wordCardPackageKey = effectivePackageKey
            invalidateCloudPredictionContext()
            if currentState.hasComposition || currentState.prediction {
                apply(engine.clearComposition())
            }
            if engine.nativeReady {
                _ = engine.setInputPolicy(composing: true, learning: false)
            }
            updateCloudBar()
            syncHandwritingTallPresentationIfNeeded()
            syncWordCardSuggestTrigger()
        }
    }

    private func closeWordCard(clearComposition: Bool = true) {
        guard wordCardModel.isOpen else {
            cancelWordCardSuggest(invalidateSession: true)
            return
        }
        invalidateHandwritingReplace()
        wordCardSubmitGeneration &+= 1
        cancelWordCardSuggest(invalidateSession: true)
        wordCardModel.close()
        _ = wordCardModel.takePendingSuggestTrigger()
        wordCardPackageKey = nil
        if engine.nativeReady {
            if clearComposition, currentState.hasComposition {
                currentState = engine.clearComposition().withoutTransientCommit()
                keyboardView?.update(state: currentState)
            }
            let composing = !hostTraits.bypassesRime
            let learning = composing && !hostTraits.isSensitive
            _ = engine.setInputPolicy(composing: composing, learning: learning)
        }
        updateCloudBar()
        syncHandwritingTallPresentationIfNeeded()
    }

    private func selectWordCardField(_ field: KeyTaoWordCardField) {
        guard wordCardModel.isOpen else { return }
        invalidateHandwritingReplace()
        if currentState.hasComposition, engine.nativeReady {
            currentState = engine.clearComposition().withoutTransientCommit()
            keyboardView?.update(state: currentState)
        }
        wordCardModel.selectField(field)
        updateCloudBar()
    }

    private func selectWordCardSuggestedCode(_ code: String) {
        guard wordCardModel.isOpen else { return }
        invalidateHandwritingReplace()
        if currentState.hasComposition, engine.nativeReady {
            currentState = engine.clearComposition().withoutTransientCommit()
            keyboardView?.update(state: currentState)
        }
        if wordCardModel.selectSuggestedCode(code) {
            updateCloudBar()
        }
    }

    private func appendWordCardText(_ text: String) {
        guard wordCardModel.isOpen else { return }
        wordCardModel.insertText(text)
        updateCloudBar()
        syncWordCardSuggestTrigger()
    }

    private func replaceWordCardText(previousText: String, deleteChars: Int, with text: String) {
        guard wordCardModel.isOpen else { return }
        if wordCardModel.replaceTrailingText(previousText, deleteChars: deleteChars, with: text) {
            updateCloudBar()
            syncWordCardSuggestTrigger()
        }
    }

    private func backspaceWordCard() {
        guard wordCardModel.isOpen else { return }
        _ = wordCardModel.backspace()
        updateCloudBar()
        syncWordCardSuggestTrigger()
    }

    private func pasteIntoWordCard() {
        guard wordCardModel.isOpen else { return }
        guard let text = currentClipboardText() else {
            showNotice("剪贴板为空")
            return
        }
        invalidateHandwritingReplace()
        if wordCardModel.pasteIntoWord(text) {
            updateCloudBar()
            syncWordCardSuggestTrigger()
        }
    }

    private func handleWordCardEnter() {
        guard wordCardModel.isOpen else { return }
        applyWordCardSubmitAction(wordCardModel.handleEnter())
    }

    private func submitWordCardFromButton() {
        guard wordCardModel.isOpen else { return }
        if wordCardModel.usesNormalScheme, currentState.hasComposition {
            guard engine.nativeReady, !currentState.candidates.isEmpty else {
                return
            }
            let committed = engine.commitComposition()
            currentState = committed.withoutTransientCommit()
            keyboardView?.update(state: currentState)
            if !committed.committed.isEmpty {
                wordCardModel.insertText(committed.committed)
                syncWordCardSuggestTrigger()
            }
            updateCloudBar()
            return
        }
        applyWordCardSubmitAction(wordCardModel.handleSubmitButton())
    }

    private func wordCardMaxHeight() -> CGFloat? {
        guard traitCollection.userInterfaceIdiom == .phone,
              traitCollection.verticalSizeClass == .compact,
              currentInterfaceIsLandscape() else {
            return nil
        }
        let screenH = (view.window?.windowScene?.screen.bounds ?? UIScreen.main.bounds).height
        guard screenH > 0 else { return KeyTaoWordCardModel.rowHeight }
        let baseTotal = keyboardView.map {
            let cfg = $0.currentConfig()
            return cfg.effectiveKeyboardHeightDp + cfg.candidateBarHeightDp
        } ?? 200
        let maxTotal = screenH * 0.65
        return max(KeyTaoWordCardModel.rowHeight, maxTotal - baseTotal)
    }

    private var canRunWordCardSuggest: Bool {
        wordCardModel.isOpen
            && wordCardModel.codeSuggestEnabled
            && !wordCardModel.isSubmitting
            && hasFullAccess
            && !hostTraits.isSensitive
            && !hostTraits.bypassesRime
    }

    private func syncWordCardSuggestTrigger() {
        switch wordCardModel.takePendingSuggestTrigger() {
        case .none:
            return
        case .cancel:
            cancelWordCardSuggest(invalidateSession: false)
        case .fetch(let word, let generation, let delayMs):
            cancelWordCardSuggest(invalidateSession: false)
            guard canRunWordCardSuggest else { return }
            let effectiveDelayMs = delayMs == 0 ? 0 : (wordCardSuggestDebounceMsOverrideForTesting ?? delayMs)
            if effectiveDelayMs <= 0 {
                startWordCardSuggestFetch(word: word, generation: generation)
            } else {
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.canRunWordCardSuggest,
                          self.wordCardModel.suggestGeneration == generation else { return }
                    self.wordCardSuggestDebounceWorkItem = nil
                    self.startWordCardSuggestFetch(word: word, generation: generation)
                }
                wordCardSuggestDebounceWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(effectiveDelayMs), execute: item)
            }
        }
    }

    private func startWordCardSuggestFetch(word: String, generation: UInt64) {
        guard canRunWordCardSuggest, wordCardModel.suggestGeneration == generation else { return }
        let completion: (KeyTaoWordCodeSuggestResponse?) -> Void = { [weak self] response in
            guard let self, self.canRunWordCardSuggest,
                  self.wordCardModel.suggestGeneration == generation else { return }
            if let response {
                if self.wordCardModel.applySuggestResponse(response, forWord: word, generation: generation) {
                    self.updateCloudBar()
                }
            } else {
                self.wordCardModel.applySuggestFailure(forWord: word, generation: generation)
                self.updateCloudBar()
            }
        }
        if let fetcher = wordCardSuggestFetcherForTesting {
            wordCardSuggestCancelForTesting = fetcher(word, completion)
            return
        }
        let client = wordCardSuggestClient ?? KeyTaoIOSCodeSuggestClient()
        wordCardSuggestClient = client
        client.fetch(word: word, hasFullAccess: hasFullAccess, completion: completion)
    }

    private func cancelWordCardSuggest(invalidateSession: Bool) {
        wordCardSuggestDebounceWorkItem?.cancel()
        wordCardSuggestDebounceWorkItem = nil
        wordCardSuggestCancelForTesting?()
        wordCardSuggestCancelForTesting = nil
        if invalidateSession {
            wordCardSuggestClient?.invalidateAndCancel()
            wordCardSuggestClient = nil
        } else {
            wordCardSuggestClient?.cancelCurrent()
        }
    }

    private func applyWordCardSubmitAction(_ action: KeyTaoWordCardSubmitAction) {
        switch action {
        case .moveToCode:
            updateCloudBar()
        case .error:
            updateCloudBar()
        case .submit(let word, let code):
            guard !wordCardModel.isSubmitting else { return }
            wordCardModel.beginSubmit()
            _ = wordCardModel.takePendingSuggestTrigger()
            cancelWordCardSuggest(invalidateSession: false)
            let generation = wordCardSubmitGeneration
            let packageKey = wordCardPackageKey
            let schemaID = currentState.schemaId.isEmpty ? currentRimeSchemaID : currentState.schemaId
            let engine = self.engine
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = engine.quickAddUserWord(
                    packageKey: packageKey,
                    schemaId: schemaID,
                    word: word,
                    code: code
                )
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.wordCardSubmitGeneration == generation, self.wordCardModel.isOpen else {
                        return
                    }
                    if result.ok {
                        let message = KeyTaoWordCardModel.successMessage(
                            word: result.word ?? word,
                            alreadyExists: result.alreadyExists == true,
                            coreMessage: result.message
                        )
                        self.closeWordCard()
                        self.showNotice(message)
                    } else {
                        self.wordCardModel.endSubmitFailed()
                        self.wordCardModel.showError(result.error ?? "保存词条失败")
                        self.updateCloudBar()
                        self.syncWordCardSuggestTrigger()
                    }
                }
            }
        }
    }

    // MARK: - Host text

    private var isHostTextProxyLockedBySearch: Bool {
        keyboardView?.isEmojiSearching == true || wordCardModel.blocksHostDocument
    }

    private var embeddedCompositionEnabled: Bool {
        (baseKeyboardConfig?.embeddedComposition ?? false) && hostTraits.allowsEmbeddedComposition
    }

    private var hasTypingHostMarkedText: Bool {
        pendingHostInsert != nil
            || hostClearPending
            || (markedTextOwnership.belongs(to: currentDocumentIdentifier()) && !markedTextOwnership.text.isEmpty)
    }

    private var hasPendingHostCommit: Bool {
        pendingHostInsert != nil || hostClearPending || hostInsertSettling
    }

    @discardableResult
    private func deferHostActionIfPending(_ action: @escaping () -> Void) -> Bool {
        guard hasPendingHostCommit || !pendingHostActions.isEmpty else {
            return false
        }
        if pendingHostActions.count < 64 {
            pendingHostActions.append(action)
        }
        scheduleHostMarkedText()
        return true
    }

    /// Single gate for every mutation of `textDocumentProxy`.
    /// While Unified Search is open, only a tapped search result
    /// (`allowDuringSearch: true`) may reach the host application's text field;
    /// every other write, deletion, marked-text update, or cursor movement is
    /// routed to the search query at its caller or dropped here.
    /// Also tracks `hostTextMutationDepth` so our own callbacks do not look like
    /// the user moving to a different field.
    @discardableResult
    private func withHostTextMutation<Result>(allowDuringSearch: Bool = false, _ body: () -> Result) -> Result? {
        guard !wordCardModel.blocksHostDocument,
              allowDuringSearch || !isHostTextProxyLockedBySearch else {
            return nil
        }
        hostTextMutationDepth += 1
        let result = body()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.hostTextMutationDepth > 0 else {
                return
            }
            self.hostTextMutationDepth -= 1
        }
        return result
    }

    /// What `repeatCommit` types again, whichever way the text was committed.
    private func rememberTextToRepeat(_ text: String) {
        guard !text.isEmpty else { return }
        lastCommittedText = hostTraits.isSensitive ? nil : text
    }

    @discardableResult
    private func insertHostText(_ text: String, intoSearch: Bool = true) -> Bool {
        guard !text.isEmpty else {
            return true
        }
        if wordCardModel.isOpen {
            appendWordCardText(text)
            return true
        }
        if intoSearch, keyboardView?.appendEmojiSearchText(text) == true { return true }
        let allowDuringSearch = !intoSearch
        guard allowDuringSearch || !isHostTextProxyLockedBySearch else { return true }
        if !allowDuringSearch && (hostClearPending || hostInsertSettling || !pendingHostActions.isEmpty) {
            _ = deferHostActionIfPending { [weak self] in
                _ = self?.insertHostText(text, intoSearch: intoSearch)
            }
            return true
        }
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        backspaceRestoreStack.removeAll()
        recordEditForUndo(.insert, text: text)
        if text != "\n" { rememberTextToRepeat(text) }
        let code = markedTextOwnership.text
        if !allowDuringSearch, let pending = pendingHostInsert, pending.document == documentIdentifier {
            pendingHostInsert = (pending.text + text, pending.document)
        } else if !allowDuringSearch, !code.isEmpty, let documentIdentifier, markedTextOwnership.release(for: documentIdentifier) {
            withHostTextMutation {
                textDocumentProxy.setMarkedText(code, selectedRange: NSRange(location: 0, length: code.utf16.count))
            }
            guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return false }
            pendingHostInsert = (text, documentIdentifier)
        } else {
            if !allowDuringSearch {
                clearHostMarkedText()
                guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return false }
            }
            withHostTextMutation(allowDuringSearch: allowDuringSearch) {
                textDocumentProxy.insertText(text)
            }
            hostInsertGeneration &+= 1
            if !allowDuringSearch && embeddedCompositionEnabled {
                hostInsertSettling = true
            }
        }
        if !isHostTextProxyLockedBySearch && (pendingHostInsert != nil || embeddedCompositionEnabled) {
            scheduleHostMarkedText()
        }
        return inputContextIsCurrent(generation, documentIdentifier: documentIdentifier)
    }

    private func flushPendingHostInsert(allowDuringSearch: Bool = false) {
        guard allowDuringSearch || !isHostTextProxyLockedBySearch else { return }
        guard let pending = pendingHostInsert else { return }
        pendingHostInsert = nil
        guard currentDocumentIdentifier() == pending.document else { return }
        withHostTextMutation(allowDuringSearch: allowDuringSearch) {
            textDocumentProxy.insertText(pending.text)
        }
        hostInsertGeneration &+= 1
        hostInsertSettling = true
    }

    private func scheduleHostMarkedText(in context: (generation: UInt64, document: UUID?)? = nil) {
        guard !hostMarkedTextDeferred else { return }
        hostMarkedTextDeferred = true
        let insertGeneration = hostInsertGeneration
        let (generation, documentIdentifier) = context ?? (inputContextGeneration, currentDocumentIdentifier())
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hostMarkedTextDeferred = false
            if self.pendingHostInsert != nil {
                self.flushPendingHostInsert(allowDuringSearch: true)
                self.scheduleHostMarkedText(in: (generation, documentIdentifier))
                return
            }
            if self.hostClearPending {
                self.hostClearPending = false
                if self.inputContextIsCurrent(generation, documentIdentifier: documentIdentifier),
                   !self.markedTextOwnership.belongs(to: documentIdentifier) {
                    self.withHostTextMutation {
                        self.textDocumentProxy.unmarkText()
                    }
                }
            }
            if self.hostInsertSettling {
                self.hostInsertSettling = false
            }
            guard insertGeneration == self.hostInsertGeneration else {
                self.scheduleHostMarkedText(in: (generation, documentIdentifier))
                return
            }
            if !self.pendingHostActions.isEmpty {
                let actions = self.pendingHostActions
                self.pendingHostActions.removeAll()
                self.replayingPendingHostAction = true
                defer { self.replayingPendingHostAction = false }
                keyTaoReplayPendingCommands(
                    actions,
                    isCurrent: { self.inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) },
                    perform: { $0() }
                )
                if self.hasPendingHostCommit || !self.pendingHostActions.isEmpty
                    || insertGeneration != self.hostInsertGeneration {
                    self.scheduleHostMarkedText(in: (generation, documentIdentifier))
                    return
                }
            }
            guard self.inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
            self.updateHostMarkedText()
        }
    }

    private func updateHostMarkedText() {
        guard !isVoiceDictationActive, backspaceSelectionSession == nil,
              !currentState.isPackageSwitcher, !hostMarkedTextDeferred else { return }
        let preedit = currentState.candidatePanel.preedit ?? currentState.preedit
        guard !isHostTextProxyLockedBySearch, embeddedCompositionEnabled, !preedit.isEmpty,
              let documentIdentifier = currentDocumentIdentifier() else {
            if !markedTextOwnership.text.isEmpty {
                clearHostMarkedText()
            }
            return
        }
        let selected = keyTaoMarkedTextSelectedRange(preedit: preedit, cursor: currentState.cursor)
        markedTextOwnership.claim(documentIdentifier, text: preedit)
        withHostTextMutation {
            textDocumentProxy.setMarkedText(preedit, selectedRange: selected)
        }
    }

    /// Clears marked text owned by typing embedded mode or backspace select-then-delete.
    private func clearHostMarkedText() {
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        let clearedCode = markedTextOwnership.text
        guard markedTextOwnership.release(for: documentIdentifier) else {
            return
        }
        if clearedCode.isEmpty {
            withHostTextMutation {
                textDocumentProxy.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
                guard inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) else { return }
                textDocumentProxy.unmarkText()
            }
            return
        }
        withHostTextMutation {
            textDocumentProxy.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
        }
        hostClearPending = true
        scheduleHostMarkedText(in: (generation, documentIdentifier))
    }

    /// `keytao_init` plus the librime session handshake are the only slow part
    /// of a cold keyboard start, so they run off the main thread and the UI
    /// shows a loading hint until they land.
    private func startRuntimeIfNeeded() {
        guard engine.algorithmEnabled else {
            refreshInputAvailability()
            return
        }
        if engine.nativeReady {
            refreshInputAvailability()
            return
        }
        guard !runtimeStarting else {
            return
        }
        let resuming = runtimeReleased || runtimeResumeFailed
        runtimeReleased = false
        runtimeStarting = true
        keyboardView?.updateAvailability(message: "正在加载键道方案…")
        engine.ensureReadyAsync { [weak self] ready in
            guard let self else {
                return
            }
            self.runtimeStarting = false
            self.refreshAlgorithmControl()
            self.runtimeResumeFailed = self.engine.algorithmEnabled && resuming && !ready
            self.refreshRuntimeLogCollection()
            self.refreshInputAvailability()
            self.applyInputPolicyForHost()
            self.flushQueuedCommands()
            self.releaseMemoryIfNeeded()
        }
    }

    private func flushQueuedCommands() {
        guard !runtimeStarting, !queuedCommands.isEmpty else {
            return
        }
        guard refreshInputDocumentIfNeeded() else { return }
        let generation = inputContextGeneration
        let documentIdentifier = currentDocumentIdentifier()
        let pending = queuedCommands
        queuedCommands.removeAll()
        guard keyboardView != nil else {
            return
        }
        keyTaoReplayPendingCommands(
            pending,
            isCurrent: { self.inputContextIsCurrent(generation, documentIdentifier: documentIdentifier) },
            perform: { self.performCommand($0) }
        )
    }

    /// Re-reads what the session behind the engine can do and hands it to the
    /// view. Runs on every availability refresh, which covers the cold start,
    /// every `viewWillAppear` and every reload, so a session rebuilt against a
    /// different librime cannot leave the UI offering controls it lost.
    private func refreshEngineCapabilities() {
        let capabilities = engine.capabilities
        guard capabilities != engineCapabilities else {
            return
        }
        engineCapabilities = capabilities
        keyboardView?.update(engineCapabilities: capabilities)
    }

    private func refreshInputAvailability() {
        refreshEngineCapabilities()
        let message: String
        let (installed, deployed, deploying) = engine.algorithmEnabled ? engine.schemaAvailability() : (false, false, false)
        let ready = deployed && engine.nativeReady
        if !engine.algorithmEnabled {
            message = "算法引擎已关闭"
        } else if ready {
            message = ""
        } else if deploying {
            message = "正在部署方案…"
        } else if !installed && !hasFullAccess {
            message = "请在系统设置中允许 KeyTao 完全访问"
        } else if !installed && KeyTaoIOSAppGroup.resolve() == nil {
            message = "签名缺少 App Group，请重新签名 KeyTao"
        } else if !installed {
            message = "请先在 KeyTao App 安装键道方案"
        } else if !deployed {
            message = "请打开 KeyTao App 完成升级"
        } else {
            message = "RIME 运行库未就绪，请重新安装 KeyTao"
        }

        inputAvailable = message.isEmpty
        unavailableMessage = message.isEmpty ? "请先在 KeyTao App 安装键道方案" : message
        if inputAvailable {
            currentState = engine.state().withoutTransientCommit()
            keyboardView?.updateAvailability(message: nil)
            refreshRimeOptions()
        } else {
            currentState = .empty
            if !engine.algorithmEnabled { currentState.asciiMode = true }
            keyboardView?.updateAvailability(message: unavailableMessage)
            if keyboardView?.isRimeMenuOpen == true {
                updateUnavailableRimeOptions()
            }
        }
        updateKeyboardState()
    }

    private var configuredEnglishMode: String {
        baseKeyboardConfig?.englishMode ?? keyboardView?.currentConfig().englishMode ?? "schema"
    }

    private var usesEnglishSchema: Bool {
        configuredEnglishMode == "schema" && englishSchemaID != nil
    }

    private var isEnglishMode: Bool {
        let schemaID = currentState.schemaId.isEmpty ? currentRimeSchemaID : currentState.schemaId
        return hostTraits.bypassesRime || currentState.asciiMode || (englishSchemaID != nil && schemaID == englishSchemaID)
    }

    private func reloadIfNeeded() {
        refreshAlgorithmControl()
        guard engine.reloadIfNeeded() else {
            if inputAvailable, keyboardView?.isRimeMenuOpen == true,
               engine.loadedReloadStampSignature() != rimeOptionsReloadStamp {
                refreshRimeOptions()
            }
            return
        }
        refreshEngineCapabilities()
        currentState = engine.state().withoutTransientCommit()
        let systemColorScheme = currentSystemColorScheme()
        updateThemeForCurrentAppearance(systemColorScheme: systemColorScheme)
        applyKeyboardPresentation(config: engine.loadConfig())
        updateKeyboardState()
        if keyboardView?.isRimeMenuOpen == true { refreshRimeOptions() }
    }

    private func watchAlgorithmControl() {
        guard engineControlWatcher == nil else { return }
        let descriptor = open(engine.userRoot.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .revoke],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if self.keyboardVisible, self.keyboardView?.isRimeMenuOpen == true {
                self.reloadIfNeeded()
                let nextConfig = self.engine.loadConfig()
                if nextConfig != self.baseKeyboardConfig {
                    self.applyKeyboardPresentation(config: nextConfig)
                }
                let progress = self.engine.schemeOperationProgress()
                let schemeWorkFinished = self.keyboardView?.updateSchemeOperationProgress(progress) == true
                if schemeWorkFinished, self.inputAvailable {
                    self.refreshRimeOptions()
                } else if progress == nil, self.engine.algorithmEnabled, !self.engine.nativeReady, !self.runtimeStarting,
                   self.engine.hasDeployedSchema() {
                    self.startRuntimeIfNeeded()
                }
            } else {
                self.refreshAlgorithmControl()
                if self.keyboardVisible {
                    let nextConfig = self.engine.loadConfig()
                    if nextConfig != self.baseKeyboardConfig {
                        self.applyKeyboardPresentation(config: nextConfig)
                    }
                }
            }
        }
        source.setCancelHandler { close(descriptor) }
        engineControlWatcher = source
        source.resume()
    }

    private func refreshAlgorithmControl() {
        guard engine.refreshAlgorithmEnabled() else { return }
        if engine.algorithmEnabled {
            if keyboardVisible { startRuntimeIfNeeded() }
            return
        }
        if keyboardVisible {
            if refreshInputDocumentIfNeeded() { _ = commitPendingComposition() }
            resetInputContextCaches(resetNavigation: true)
        }
        candidateQueue.sync {}
        engine.suspendAlgorithm()
        runtimeReleased = false
        runtimeResumeFailed = false
        bypassAsciiActive = false
        englishSchemaID = nil
        currentRimeSchemaID = nil
        lastChineseSchemaID = nil
        chineseSwitchSnapshot = [:]
        keyboardView?.update(rimeOptions: .empty)
        refreshInputAvailability()
    }

    // MARK: - Host traits

    /// `textDocumentProxy` inherits `UITextInputTraits`; it is the only channel
    /// through which an iOS host declares what it expects from the keyboard.
    private func applyHostTraits(_ overrideTraits: KeyTaoHostTraits? = nil) {
        let traits = overrideTraits ?? KeyTaoHostTraits(proxy: textDocumentProxy)
        keyboardView?.update(clipboardFullAccess: hasFullAccess)
        if !hasFullAccess && clipboardMediaCapturePending {
            resetClipboardState()
        }
        defer {
            os_log(
                "host traits kb=%{public}d secure=%{public}d bypass=%{public}d",
                log: keyTaoKeyboardTraitsLog,
                type: .info,
                traits.keyboardType.rawValue,
                traits.isSecureTextEntry ? 1 : 0,
                traits.bypassesRime ? 1 : 0
            )
        }
        if traits.isSensitive || traits.bypassesRime {
            closeWordCard()
        }
        if !isNormalTextFieldForMemoryReminder(
            isSecureTextEntry: traits.isSecureTextEntry,
            keyboardType: traits.keyboardType,
            textContentType: traits.textContentType
        ) {
            memoryReminderController.onCompetingStripAppeared()
        }
        guard traits != hostTraits else {
            keyboardView?.learningEnabled = !traits.bypassesRime && !traits.isSensitive
            keyboardView?.updateVoiceInput(
                featureAvailable: voiceFeatureAvailable,
                fieldAllowed: voiceFieldAllowed,
                phase: voiceManager?.displayPhase ?? .idle
            )
            return
        }
        let previouslySensitive = hostTraits.isSensitive
        let previousForcedLayer = hostTraits.forcedLayer
        hostTraits = traits
        if traits.isSensitive && !previouslySensitive {
            if clipboardConfig.clipboardHideSensitive {
                if hasFullAccess {
                    loadClipboardChangeMonitorIfNeeded()
                    clipboardChangeMonitor.suppress(changeCount: UIPasteboard.general.changeCount)
                    saveClipboardChangeMonitor()
                }
                resetClipboardState()
            }
            backspaceRestoreStack.removeAll()
            lastCommittedText = nil
        }
        syncClipboardPolling()
        if !voiceFieldAllowed && isVoiceDictationActive {
            voiceManager?.handleFieldChanged(
                to: currentDocumentIdentifier(),
                fieldAllowsVoice: false,
                proxy: voiceProxyAdapter
            )
        }
        keyboardView?.update(hostTraits: traits)
        applyInputPolicyForHost()
        updateCloudBar()
        keyboardView?.updateVoiceInput(
            featureAvailable: voiceFeatureAvailable,
            fieldAllowed: voiceFieldAllowed,
            phase: voiceManager?.displayPhase ?? .idle
        )
        if traits.forcedLayer != previousForcedLayer {
            keyboardView?.resetNavigation(forcedLayer: traits.forcedLayer)
        }
        syncHandwritingTallPresentationIfNeeded()
    }

    /// Secure or non-composing host fields must never reach librime: no
    /// preedit, no candidates, and nothing that could be learnt into the user
    /// dictionary (D9).
    private func applyInputPolicyForHost() {
        let bypass = hostTraits.bypassesRime
        let composing = !bypass
        let learning = composing && !hostTraits.isSensitive
        keyboardView?.learningEnabled = learning
        guard engine.nativeReady else {
            return
        }
        // The open word card keeps learning off; closing it restores the policy of the field.
        let state = engine.setInputPolicy(
            composing: composing, learning: learning && !wordCardModel.isOpen)
        if !composing {
            clearHostMarkedText()
        }
        currentState = state.withoutTransientCommit()
        if bypass && !bypassAsciiActive {
            bypassAsciiActive = true
            asciiModeBeforeBypass = currentState.asciiMode
            currentState = engine.setAsciiMode(true).withoutTransientCommit()
        } else if !bypass && bypassAsciiActive {
            bypassAsciiActive = false
            currentState = engine.setAsciiMode(asciiModeBeforeBypass).withoutTransientCommit()
        }
        updateKeyboardState()
    }

    private func updateThemeForCurrentAppearance(systemColorScheme: KeyTaoEffectiveColorScheme? = nil) {
        let resolved = engine.resolveTheme(systemColorScheme: systemColorScheme ?? currentSystemColorScheme())
        guard resolved.cacheKey == nil || resolved.cacheKey != currentThemeCacheKey else {
            keyboardView?.refreshBackgroundImage()
            return
        }
        let theme = resolved.theme
        currentTheme = theme
        currentThemeCacheKey = resolved.cacheKey
        applyInterfaceStyle(for: theme)
        keyboardView?.update(theme: theme)
        aiPanel?.updateTheme(theme)
        updateCloudBar()
        updateLayoutAppearance()
        updateLayoutSideButton()
    }

    private func applyInterfaceStyle(for theme: KeyTaoImeTheme) {
        let style: UIUserInterfaceStyle = theme.ui.effectiveColorScheme == "dark" ? .dark : .light
        self.view.overrideUserInterfaceStyle = style
        keyboardView?.overrideUserInterfaceStyle = style
    }

    private func applyKeyboardPresentationIfOrientationChanged(force: Bool = false) {
        guard let config = baseKeyboardConfig else {
            return
        }
        let isLandscape = currentInterfaceIsLandscape()
        guard force || lastPresentationLandscape != isLandscape
            || lastPresentationWideTablet != isWideTabletKeyboard
            || lastPresentationHorizontalSizeClass != effectiveHorizontalSizeClass()
            || lastPresentationVerticalSizeClass != effectiveVerticalSizeClass() else {
            return
        }
        applyKeyboardPresentation(config: config)
    }

    private func applyKeyboardPresentation(config: KeyTaoIOSImeConfig) {
        guard let keyboardView else {
            return
        }
        baseKeyboardConfig = config
        updateHostMarkedText()
        if clipboardHistory.setLimit(clipboardConfigLoaded ? config.clipboardHistoryLimit : nil) {
            reconcileClipboardMedia()
            persistClipboardHistory()
        }
        if !clipboardCaptureAllowed || !config.clipboardSuggestionEnabled {
            keyboardView.update(clipboardSuggestion: nil, copiedAt: 0)
        }
        syncClipboardPolling()
        let isLandscape = currentInterfaceIsLandscape()
        let fallbackProfile = config.floating.profile(isLandscape: isLandscape)
        let state = layoutStateStore.load(isLandscape: isLandscape, fallback: fallbackProfile)
        lastPresentationLandscape = isLandscape
        lastPresentationWideTablet = isWideTabletKeyboard
        lastPresentationHorizontalSizeClass = effectiveHorizontalSizeClass()
        lastPresentationVerticalSizeClass = effectiveVerticalSizeClass()
        applyKeyboardPresentation(config: config, state: state)
    }

    private func applyKeyboardPresentation(
        config: KeyTaoIOSImeConfig,
        state: KeyTaoIOSKeyboardLayoutState
    ) {
        guard let keyboardView,
              let container = keyboardContainer else {
            return
        }
        let wasApplying = isApplyingKeyboardPresentation
        isApplyingKeyboardPresentation = true
        defer { isApplyingKeyboardPresentation = wasApplying }
        applyPresentationCountForTesting += 1

        let normalized = state.normalized()
        let isLandscape = currentInterfaceIsLandscape()
        let presentation = keyboardLayoutPresentation(state: normalized, isLandscape: isLandscape)
        layoutState = normalized
        layoutPresentation = presentation
        let settingsConfig = screenSizedKeyboardConfig(config, isLandscape: isLandscape)
        let presentedConfig = presentedKeyboardConfig(settingsConfig, state: normalized, presentation: presentation)
        let tall = resolveHandwritingTallPresentation(
            config: config,
            presentedConfig: presentedConfig,
            state: normalized,
            presentation: presentation,
            isLandscape: isLandscape
        )
        let previousTallExtra = appliedHandwritingTallExtraHeight
        appliedHandwritingTallAvailable = tall.available
        appliedHandwritingTallExtraHeight = tall.activeExtraHeight
        pendingHandwritingTallSync = false

        keyboardView.updateHandwritingTallPresentation(
            available: tall.available,
            isTall: tall.activeExtraHeight > 0,
            extraHeight: tall.activeExtraHeight
        )
        keyboardView.update(settingsConfig: settingsConfig)
        keyboardView.update(config: presentedConfig)
        keyboardView.updateLayoutPresentation(presentation)

        NSLayoutConstraint.deactivate(
            [
                keyboardWidthConstraint,
                keyboardHeightConstraint,
                keyboardLeadingConstraint,
                keyboardTopConstraint,
                heightConstraint,
            ]
                .compactMap { $0 }
        )
        keyboardWidthConstraint = container.widthAnchor.constraint(
            equalTo: self.view.widthAnchor,
            multiplier: presentation.isCompact ? normalized.scale : 1
        )
        let extraSearch = searchExtraHeight(for: presentedConfig, presentation: presentation)
        let totalKeyboardHeight = presentedConfig.effectiveKeyboardHeightDp
            + presentedConfig.candidateBarHeightDp
            + extraSearch
            + tall.activeExtraHeight
            + (keyboardCloudInset?.constant ?? 0)
        keyboardHeightConstraint = container.heightAnchor.constraint(
            equalToConstant: totalKeyboardHeight
        )
        keyboardLeadingConstraint = container.leadingAnchor.constraint(
            equalTo: self.view.leadingAnchor
        )
        keyboardTopConstraint = container.topAnchor.constraint(
            equalTo: self.view.topAnchor
        )
        let margin = presentation.isCompact ? config.floating.marginDp : 0
        heightConstraint = self.view.heightAnchor.constraint(
            equalToConstant: totalKeyboardHeight + (presentation.isCompact ? margin * 2 : 0)
        )
        heightConstraint?.priority = .defaultHigh
        NSLayoutConstraint.activate(
            [
                keyboardWidthConstraint,
                keyboardHeightConstraint,
                keyboardLeadingConstraint,
                keyboardTopConstraint,
                heightConstraint,
            ]
                .compactMap { $0 }
        )
        container.configure(state: normalized, presentation: presentation)
        updateCloudBar()
        self.view.setNeedsLayout()
        self.view.layoutIfNeeded()
        if abs(previousTallExtra - tall.activeExtraHeight) > 0.5 {
            keyboardView.setNeedsDisplay()
        }
        updateKeyboardPositionConstraints()
        updateLayoutAppearance()
        updateLayoutSideButton()
        updateInputModeSwitchButton()
    }

    private func handleLayoutStateChanged(
        _ state: KeyTaoIOSKeyboardLayoutState,
        finished: Bool
    ) {
        guard layoutPresentation.isCompact,
              let config = baseKeyboardConfig else {
            return
        }
        let normalized = state.normalized()
        let scaleChanged = abs(normalized.scale - layoutState.scale) >= 0.001
        let heightChanged = abs(normalized.heightScale - layoutState.heightScale) >= 0.001
        layoutState = normalized
        if scaleChanged || heightChanged {
            applyKeyboardPresentation(config: config, state: normalized)
        } else {
            keyboardContainer?.configure(
                state: normalized,
                presentation: layoutPresentation
            )
            updateKeyboardPositionConstraints()
            self.view.layoutIfNeeded()
            updateLayoutSideButton()
        }
        if finished {
            layoutStateStore.save(
                isLandscape: currentInterfaceIsLandscape(),
                state: normalized
            )
        }
    }

    private func toggleKeyboardLayout() {
        guard let config = baseKeyboardConfig else {
            return
        }
        let next = KeyTaoIOSKeyboardLayoutState(
            enabled: !layoutState.enabled,
            scale: layoutState.scale,
            heightScale: layoutState.heightScale,
            side: layoutState.side,
            orientation: layoutState.orientation
        ).normalized()
        layoutStateStore.save(
            isLandscape: currentInterfaceIsLandscape(),
            state: next
        )
        applyKeyboardPresentation(config: config, state: next)
    }

    @objc private func switchOneHandedSide() {
        guard layoutPresentation.isCompact,
              let config = baseKeyboardConfig else {
            return
        }
        let next = KeyTaoIOSKeyboardLayoutState(
            enabled: true,
            scale: layoutState.scale,
            heightScale: layoutState.heightScale,
            side: layoutState.side.opposite,
            orientation: layoutState.orientation
        ).normalized()
        layoutStateStore.save(
            isLandscape: currentInterfaceIsLandscape(),
            state: next
        )
        applyKeyboardPresentation(config: config, state: next)
    }

    private func keyboardLayoutPresentation(
        state: KeyTaoIOSKeyboardLayoutState,
        isLandscape: Bool
    ) -> KeyTaoIOSKeyboardLayoutPresentation {
        let alternativeMode: KeyTaoIOSKeyboardLayoutMode = isLandscape ? .split : .oneHanded
        return KeyTaoIOSKeyboardLayoutPresentation(
            mode: state.enabled ? alternativeMode : .full,
            alternativeMode: alternativeMode,
            side: state.side
        )
    }

    private func keyboardLayoutProfile(
        state: KeyTaoIOSKeyboardLayoutState,
        presentation: KeyTaoIOSKeyboardLayoutPresentation
    ) -> KeyTaoFloatingKeyboardProfile {
        KeyTaoFloatingKeyboardProfile(
            enabled: presentation.isEnabled,
            scale: state.scale,
            orientation: state.orientation
        )
    }

    private func effectiveScreenBounds() -> CGRect {
        if let override = overrideScreenBoundsForTesting {
            return override
        }
        return view.window?.windowScene?.screen.bounds ?? UIScreen.main.bounds
    }

    private func effectiveUserInterfaceIdiom() -> UIUserInterfaceIdiom {
        overrideUserInterfaceIdiomForTesting ?? traitCollection.userInterfaceIdiom
    }

    private func effectiveHorizontalSizeClass() -> UIUserInterfaceSizeClass {
        overrideHorizontalSizeClassForTesting ?? traitCollection.horizontalSizeClass
    }

    private func effectiveVerticalSizeClass() -> UIUserInterfaceSizeClass {
        overrideVerticalSizeClassForTesting ?? traitCollection.verticalSizeClass
    }

    private var isWideTabletKeyboard: Bool {
        guard effectiveUserInterfaceIdiom() == .pad else { return false }
        let screen = effectiveScreenBounds()
        let width = view.bounds.width > 0 ? view.bounds.width : screen.width
        return width >= 600
    }

    private func screenSizedKeyboardConfig(_ config: KeyTaoIOSImeConfig, isLandscape: Bool) -> KeyTaoIOSImeConfig {
        let idiom = effectiveUserInterfaceIdiom()
        guard idiom == .pad || (idiom == .phone && !isLandscape) else { return config }
        let bounds = effectiveScreenBounds()
        return config.fittedToDefaultHeight(screenHeight: bounds.height, wide: isWideTabletKeyboard)
    }

    private func searchExtraHeight(
        for presentedConfig: KeyTaoIOSImeConfig,
        presentation: KeyTaoIOSKeyboardLayoutPresentation
    ) -> CGFloat {
        guard let keyboardView, keyboardView.isEmojiSearching else { return 0 }
        let wanted = keyboardView.emojiSearchExtraHeight
        guard wanted > 0 else { return 0 }
        let baseTotal = presentedConfig.effectiveKeyboardHeightDp + presentedConfig.candidateBarHeightDp
        let isCompactLandscape = presentation.mode == .full
            && effectiveUserInterfaceIdiom() == .phone
            && effectiveVerticalSizeClass() == .compact
            && currentInterfaceIsLandscape()
        if isCompactLandscape {
            let screenH = effectiveScreenBounds().height
            let maxTotal = screenH > 0 ? screenH * 0.55 : baseTotal
            return max(0, min(wanted, maxTotal - baseTotal))
        }
        if presentation.isCompact {
            return 0
        }
        let maxAllowedTotal = 420 + presentedConfig.candidateBarHeightDp
        return max(0, min(wanted, maxAllowedTotal - baseTotal))
    }

    private func presentedKeyboardConfig(
        _ config: KeyTaoIOSImeConfig,
        state: KeyTaoIOSKeyboardLayoutState,
        presentation: KeyTaoIOSKeyboardLayoutPresentation
    ) -> KeyTaoIOSImeConfig {
        let profile = keyboardLayoutProfile(state: state, presentation: presentation)
        let presented = config.scaledForFloating(profile, heightScale: state.heightScale)
        guard presentation.mode == .full,
              effectiveUserInterfaceIdiom() == .phone,
              effectiveVerticalSizeClass() == .compact,
              currentInterfaceIsLandscape() else {
            return presented
        }
        let bounds = effectiveScreenBounds()
        return presented.fittedToCompactLandscape(screenHeight: bounds.height)
    }

    private var hasAnyFingerDownForHandwritingTallGuard: Bool {
        if keyboardView?.hasAnyActiveTouch == true { return true }
        if let model = handwritingModel, model.isTrackingPointer { return true }
        return false
    }

    private func resolveHandwritingTallPresentation(
        config: KeyTaoIOSImeConfig,
        presentedConfig: KeyTaoIOSImeConfig,
        state: KeyTaoIOSKeyboardLayoutState,
        presentation: KeyTaoIOSKeyboardLayoutPresentation,
        isLandscape: Bool
    ) -> (available: Bool, activeExtraHeight: CGFloat, targetPadSize: CGSize?) {
        guard let keyboardView else { return (false, 0, nil) }
        // Keyboards without a pad exit after a single check.
        guard keyboardView.isHandwritingPadSurfaceActive(for: presentedConfig) else {
            return (false, 0, nil)
        }
        let liveTraits = KeyTaoHostTraits(proxy: textDocumentProxy)
        guard aiPanel == nil,
              !wordCardModel.isOpen,
              !isVoiceDictationActive,
              !hostTraits.isSensitive,
              !hostTraits.bypassesRime,
              hostTraits.forcedLayer == nil,
              !liveTraits.isSensitive,
              !liveTraits.bypassesRime,
              liveTraits.forcedLayer == nil else {
            return (false, 0, nil)
        }
        guard let model = handwritingModel, case .ready = model.downloadState else {
            return (false, 0, nil)
        }
        let idiom = effectiveUserInterfaceIdiom()
        let screen = effectiveScreenBounds()
        let hostWidth = view.bounds.width > 0 ? view.bounds.width : screen.width
        let isPadFloating = idiom == .pad
            && (presentation.isCompact || effectiveHorizontalSizeClass() == .compact || hostWidth < 600)
        guard !isPadFloating else {
            return (false, 0, nil)
        }
        let keyboardWidth = hostWidth * (presentation.isCompact ? state.scale : 1.0)
        let compactLandscape = presentation.mode == .full
            && idiom == .phone
            && effectiveVerticalSizeClass() == .compact
            && isLandscape
        guard let normalPadSize = keyboardView.estimatedNormalHandwritingPadSize(
            for: presentedConfig,
            keyboardWidth: keyboardWidth,
            compactLandscape: compactLandscape
        ) else {
            return (false, 0, nil)
        }
        let margin = presentation.isCompact ? config.floating.marginDp * 2 : 0
        let topInset = keyboardCloudInset?.constant ?? 0
        let calc = KeyTaoHandwritingTallPadSizing.calculate(
            screenHeight: screen.height,
            normalKeyboardHeight: presentedConfig.effectiveKeyboardHeightDp,
            candidateBarHeight: presentedConfig.candidateBarHeightDp,
            topInset: topInset,
            floatingVerticalMargin: margin,
            normalPadWidth: normalPadSize.width,
            normalPadHeight: normalPadSize.height,
            isPadFloating: false
        )
        guard calc.canUseTallMode else {
            return (false, 0, nil)
        }
        let activeExtra = handwritingTallPreferred ? calc.extraHeight : 0
        let targetPadSize = CGSize(width: normalPadSize.width, height: normalPadSize.height + activeExtra)
        return (true, activeExtra, targetPadSize)
    }

    @discardableResult
    private func syncHandwritingTallPresentationIfNeeded() -> Bool {
        guard !isApplyingKeyboardPresentation,
              let keyboardView,
              let config = baseKeyboardConfig else {
            return false
        }
        if appliedHandwritingTallExtraHeight == 0
            && !appliedHandwritingTallAvailable
            && !keyboardView.hasHandwritingKeyInConfig {
            return false
        }
        let normalized = layoutState.normalized()
        let isLandscape = currentInterfaceIsLandscape()
        let presentation = keyboardLayoutPresentation(state: normalized, isLandscape: isLandscape)
        let settingsConfig = screenSizedKeyboardConfig(config, isLandscape: isLandscape)
        let presentedConfig = presentedKeyboardConfig(settingsConfig, state: normalized, presentation: presentation)
        let tall = resolveHandwritingTallPresentation(
            config: config,
            presentedConfig: presentedConfig,
            state: normalized,
            presentation: presentation,
            isLandscape: isLandscape
        )
        let extraChanged = abs(tall.activeExtraHeight - appliedHandwritingTallExtraHeight) > 0.5
        let availableChanged = tall.available != appliedHandwritingTallAvailable

        guard extraChanged || availableChanged else {
            pendingHandwritingTallSync = false
            return false
        }

        if extraChanged {
            // Task Rule 2: never change height while a finger is down; defer expansion only
            // when active strokes were drawn on a pad of a different size.
            let strokesDrawnAtAnotherSize: Bool = {
                guard tall.activeExtraHeight > 0,
                      appliedHandwritingTallExtraHeight == 0,
                      let model = handwritingModel,
                      model.hasActiveStrokes else {
                    return false
                }
                guard let targetSize = tall.targetPadSize,
                      model.lastAreaWidth > 0, model.lastAreaHeight > 0 else {
                    return true
                }
                return abs(CGFloat(model.lastAreaWidth) - targetSize.width) > 0.5
                    || abs(CGFloat(model.lastAreaHeight) - targetSize.height) > 0.5
            }()
            if hasAnyFingerDownForHandwritingTallGuard || strokesDrawnAtAnotherSize {
                pendingHandwritingTallSync = true
                if availableChanged {
                    appliedHandwritingTallAvailable = tall.available
                    keyboardView.updateHandwritingTallPresentation(
                        available: tall.available,
                        isTall: appliedHandwritingTallExtraHeight > 0,
                        extraHeight: appliedHandwritingTallExtraHeight
                    )
                }
                return false
            }
            applyKeyboardPresentation(config: config, state: normalized)
            return true
        }

        appliedHandwritingTallAvailable = tall.available
        pendingHandwritingTallSync = false
        keyboardView.updateHandwritingTallPresentation(
            available: tall.available,
            isTall: appliedHandwritingTallExtraHeight > 0,
            extraHeight: appliedHandwritingTallExtraHeight
        )
        return false
    }

    private func updateKeyboardPositionConstraints() {
        guard let config = baseKeyboardConfig,
              let leading = keyboardLeadingConstraint,
              let top = keyboardTopConstraint else {
            return
        }
        guard layoutPresentation.isCompact else {
            leading.constant = 0
            top.constant = 0
            return
        }
        let margin = config.floating.marginDp
        let hostWidth = self.view.bounds.width
        let keyboardWidth = hostWidth * layoutState.scale
        leading.constant = layoutState.side == .left
            ? margin
            : max(margin, hostWidth - margin - keyboardWidth)
        top.constant = margin
    }

    private func updateLayoutSideButton() {
        guard let button = layoutSideButton,
              let container = keyboardContainer,
              layoutPresentation.isCompact else {
            layoutSideButton?.isHidden = true
            return
        }
        let emptyRect: CGRect
        if layoutState.side == .left {
            emptyRect = CGRect(
                x: container.frame.maxX,
                y: 0,
                width: max(0, self.view.bounds.width - container.frame.maxX),
                height: self.view.bounds.height
            )
        } else {
            emptyRect = CGRect(
                x: 0,
                y: 0,
                width: max(0, container.frame.minX),
                height: self.view.bounds.height
            )
        }
        guard emptyRect.width >= 36 else {
            button.isHidden = true
            return
        }
        let size = min(44, emptyRect.width - 8, emptyRect.height - 16)
        button.frame = CGRect(
            x: emptyRect.midX - size / 2,
            y: emptyRect.midY - size / 2,
            width: size,
            height: size
        )
        let destination: KeyTaoIOSKeyboardSide = layoutState.side.opposite
        let iconFont = KeyTaoIOSKeyboardView.iconFont
        let arrow = destination == .left ? "\u{ea60}" : "\u{ea61}"
        button.titleLabel?.font = iconFont?.withSize(22) ?? .systemFont(ofSize: 22)
        button.setTitle(iconFont == nil ? (destination == .left ? "‹" : "›") : arrow, for: .normal)
        button.accessibilityLabel = destination == .left ? "切换到左侧单手键盘" : "切换到右侧单手键盘"
        button.setTitleColor(currentTheme.mobile.keyboard.key.foreground.uiColor, for: .normal)
        button.backgroundColor = currentTheme.mobile.keyboard.key.background.uiColor
        button.layer.cornerRadius = currentTheme.mobile.keyboard.key.cornerRadius
        button.layer.borderWidth = currentTheme.mobile.keyboard.key.borderWidth
        button.layer.borderColor = currentTheme.mobile.keyboard.key.borderColor.uiColor.cgColor
        button.isHidden = false
        self.view.bringSubviewToFront(button)
    }

    private func updateInputModeSwitchButton() {
        guard let button = inputModeSwitchButton else {
            return
        }
        let convertedFrame = keyboardView.flatMap { view in
            view.inputModeSwitchKeyFrame().map { view.convert($0, to: self.view) }
        }
        let placement = KeyTaoInputModeSwitchOverlayPolicy.resolve(
            needsInputModeSwitchKey: needsInputModeSwitchKey,
            globeKeyFrameInHost: convertedFrame
        )
        guard KeyTaoInputModeSwitchOverlayPolicy.needsUpdate(
            currentHidden: button.isHidden,
            currentFrame: button.frame,
            isTopmost: self.view.subviews.last === button,
            target: placement
        ) else {
            return
        }
        if placement.isHidden {
            button.isHidden = true
            return
        }
        if let frame = placement.frame, button.frame != frame {
            button.frame = frame
        }
        if button.isHidden {
            button.isHidden = false
        }
        if self.view.subviews.last !== button {
            self.view.bringSubviewToFront(button)
        }
    }

    private func updateLayoutAppearance() {
        guard let keyboardView else { return }
        let compact = layoutPresentation.isCompact
        let radius = compact ? currentTheme.panel.cornerRadius : 0
        keyboardView.layer.cornerRadius = radius
        keyboardView.layer.cornerCurve = .continuous
        keyboardView.layer.masksToBounds = compact
        updateFloatingShadow()
    }

    private func updateFloatingShadow() {
        guard let container = keyboardContainer else { return }
        let offset = currentTheme.mobile.keyboard.key.shadowOffsetY
        floatingShadow.isHidden = !layoutPresentation.isCompact || offset == 0
        guard !floatingShadow.isHidden, !container.bounds.isEmpty else { return }
        let frame = container.bounds.union(container.bounds.offsetBy(dx: 0, dy: offset))
        let panel = container.bounds.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let radius = currentTheme.panel.cornerRadius
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        floatingShadow.frame = frame
        floatingShadow.fillColor = currentTheme.mobile.keyboard.floating.shadowColor.uiColor.cgColor
        floatingShadow.path = UIBezierPath(roundedRect: panel.offsetBy(dx: 0, dy: offset), cornerRadius: radius).cgPath
        let outside = UIBezierPath(rect: floatingShadow.bounds)
        outside.append(UIBezierPath(roundedRect: panel, cornerRadius: radius))
        floatingShadowMask.frame = floatingShadow.bounds
        floatingShadowMask.path = outside.cgPath
        CATransaction.commit()
    }

    /// Test-only hook for Mac Catalyst harnesses whose screen is landscape.
    var forcePortraitForTesting = false

    /// Keyboard extensions have no scene of their own, and on iPad the host
    /// window can be a narrow column while the device is landscape, so the
    /// keyboard's own bounds and size classes decide the layout.
    private func currentInterfaceIsLandscape() -> Bool {
        if forcePortraitForTesting {
            return false
        }
        // The keyboard view is always wider than tall, so only the screen tells orientation.
        let bounds = effectiveScreenBounds()
        if bounds.width > 0, bounds.height > 0 {
            return bounds.width > bounds.height
        }
        if effectiveVerticalSizeClass() == .compact {
            return true
        }
        return effectiveHorizontalSizeClass() == .regular
    }

    private func currentSystemColorScheme() -> KeyTaoEffectiveColorScheme {
        if let simulatorScheme = simulatorSystemColorScheme() {
            return simulatorScheme
        }

        // The host's keyboardAppearance is an explicit request and outranks the
        // device style; a dark UI app on a light device asks for .dark here.
        switch textDocumentProxy.keyboardAppearance {
        case .dark, .alert:
            return .dark
        case .light:
            return .light
        default:
            break
        }

        let systemStyles: [UIUserInterfaceStyle?] = [
            view.window?.windowScene?.traitCollection.userInterfaceStyle,
            UITraitCollection.current.userInterfaceStyle,
            traitCollection.userInterfaceStyle,
            view.traitCollection.userInterfaceStyle,
        ]
        for style in systemStyles {
            switch style {
            case .dark:
                return .dark
            case .light:
                return .light
            default:
                continue
            }
        }

        return .light
    }

    private func simulatorSystemColorScheme() -> KeyTaoEffectiveColorScheme? {
        #if targetEnvironment(simulator)
        let domain = "com.apple.uikitservices.userInterfaceStyleMode"
        let key = "UserInterfaceStyleMode"
        let rawValue = UserDefaults.standard.persistentDomain(forName: domain)?[key]
            ?? UserDefaults(suiteName: domain)?.object(forKey: key)
        switch rawValue {
        case let value as Int:
            return value == 2 ? .dark : value == 1 ? .light : nil
        case let value as NSNumber:
            return value.intValue == 2 ? .dark : value.intValue == 1 ? .light : nil
        default:
            return nil
        }
        #else
        return nil
        #endif
    }

    private func showUnavailableMessage() {
        startRuntimeIfNeeded()
        guard !runtimeStarting else {
            return
        }
        refreshInputAvailability()
        if !inputAvailable {
            showMessage(unavailableMessage)
        }
    }

    private func showMessage(_ message: String) {
        keyboardView?.updateAvailability(message: message)
    }

    private func showNotice(_ message: String, duration: TimeInterval = 2.5) {
        keyboardView?.showSwitchHint(message, duration: duration)
    }

    private func openContainingApp(page: String?, aiReason: String? = nil) {
        if currentState.hasComposition || hasTypingHostMarkedText {
            resetInputContextCaches(resetNavigation: false)
        }
        let page = page ?? "home"
        let destination = page == "ai-subscribe" ? "ime/ai-subscribe" : page
        var components = URLComponents(string: "keytao://\(destination)")
        if let aiReason {
            components?.queryItems = [URLQueryItem(name: "reason", value: aiReason)]
        }
        guard let url = components?.url else {
            showNotice("请打开 KeyTao App")
            return
        }
        extensionContext?.open(url) { [weak self] success in
            if !success {
                self?.showNotice("请打开 KeyTao App")
            }
        }
    }

    func keyboardViewDidTapMemoryReminderLogin(_ view: KeyTaoIOSKeyboardView) {
        memoryReminderController.onLoginTapped()
    }

    private func canShowMemoryReminderNow() -> Bool {
        guard keyboardVisible,
              hasFullAccess,
              KeyTaoIOSPaths.hasSharedAppGroup(),
              isNormalTextFieldForMemoryReminder(
                  isSecureTextEntry: hostTraits.isSecureTextEntry,
                  keyboardType: hostTraits.keyboardType,
                  textContentType: hostTraits.textContentType
              ) else {
            return false
        }
        let hasComposition = currentState.hasComposition
            || !currentState.candidatePanel.candidates.isEmpty
            || hasTypingHostMarkedText
        let hasCompetingUi = (!currentState.cloudCandidates.isEmpty && !isEnglishMode)
            || aiPanel != nil
            || voiceManager?.isActive == true
            || wordCardModel.isOpen
            || keyboardView?.hasCompetingBarContentForMemoryReminder() == true
        return !hasComposition && !hasCompetingUi
    }

    private func scheduleMemoryReminderCheck() {
        guard keyboardVisible, hasFullAccess, KeyTaoIOSPaths.hasSharedAppGroup() else { return }
        guard let generation = memoryReminderController.beginBackgroundCheck(canShow: canShowMemoryReminderNow()) else {
            return
        }
        engine.checkMemoryReminderAsync { [weak self] step in
            guard let self else { return }
            self.memoryReminderController.onBackgroundCheckResult(
                generation: generation,
                step: step,
                canShow: self.canShowMemoryReminderNow()
            )
        }
    }

    private func handleMemoryReminderHostLeave() {
        memoryReminderController.onKeyboardHidden()
    }

    // MARK: - Voice Input (iOS SenseVoice IPC)

    fileprivate func voiceSetMarkedText(_ markedText: String, selectedRange: NSRange) {
        keyboardView?.clearClipboardSuggestion(consume: true)
        withHostTextMutation {
            textDocumentProxy.setMarkedText(markedText, selectedRange: selectedRange)
        }
    }

    fileprivate func voiceUnmarkText() {
        withHostTextMutation {
            textDocumentProxy.unmarkText()
        }
    }

    fileprivate func voiceInsertText(_ text: String) {
        invalidateCloudPredictionContext()
        keyboardView?.clearClipboardSuggestion(consume: true)
        withHostTextMutation {
            textDocumentProxy.insertText(text)
        }
    }

    private func observeExtensionHostLifecycle() {
        let center = NotificationCenter.default
        if extensionHostWillResignActiveObserver == nil {
            extensionHostWillResignActiveObserver = center.addObserver(
                forName: .NSExtensionHostWillResignActive,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                self?.handleExtensionHostLeave(notification, event: .hostWillResignActive)
            }
        }
        if extensionHostDidEnterBackgroundObserver == nil {
            extensionHostDidEnterBackgroundObserver = center.addObserver(
                forName: .NSExtensionHostDidEnterBackground,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                self?.handleExtensionHostLeave(notification, event: .hostDidEnterBackground)
            }
        }
        // Control Centre and similar covers end without `viewDidAppear`.
        if extensionHostDidBecomeActiveObserver == nil {
            extensionHostDidBecomeActiveObserver = center.addObserver(
                forName: .NSExtensionHostDidBecomeActive,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let self, self.isOwnExtensionHost(notification), self.keyboardVisible else { return }
                self.keyboardView?.setVoiceAnimationVisible(true)
                self.handleHandwritingHostBecomeActive()
            }
        }
    }

    private func isOwnExtensionHost(_ notification: Notification) -> Bool {
        guard let notifContext = notification.object as? NSExtensionContext,
              let ownContext = extensionContext else { return true }
        return notifContext === ownContext
    }

    private func handleExtensionHostLeave(_ notification: Notification, event: KeyTaoVoiceLeaveEvent) {
        guard isOwnExtensionHost(notification) else { return }
        handleMemoryReminderHostLeave()
        performVoiceLeave(event: event, flushLog: true)
        handleHandwritingHostLeave(event: event)
        keyboardView?.setVoiceAnimationVisible(false)
        if event == .hostDidEnterBackground, hasTypingHostMarkedText {
            resetInputContextCaches(resetNavigation: false, preserveClipboard: true)
        }
    }

    private func performVoiceLeave(event: KeyTaoVoiceLeaveEvent, flushLog: Bool) {
        guard let voiceManager else { return }
        let result = voiceManager.handleLeave(
            event: event,
            proxy: voiceProxyAdapter,
            currentDocument: currentDocumentIdentifier()
        )
        if result.committed {
            voiceFallbackWorkItem?.cancel()
            voiceFallbackWorkItem = nil
        }
        KeyTaoLog.event("ipc", "voice_leave") {
            [
                "event": result.event.rawValue,
                "had_marked": result.hadMarkedText,
                "committed": result.committed,
                "phase": result.phaseBefore.logName,
            ]
        }
        if flushLog || result.committed {
            KeyTaoLog.flush(50)
        }
    }

    private func handleVoiceUserInteraction() {
        guard let voiceManager, voiceManager.isActive else { return }
        voiceFallbackWorkItem?.cancel()
        voiceFallbackWorkItem = nil
        voiceManager.cancelDictation(proxy: voiceProxyAdapter, clearProxyMarkedText: true)
    }

    private func refreshVoiceFeatureOnAppear() {
        voiceDidAppear = false
        let group = KeyTaoIOSAppGroup.resolve()
        voiceAppGroup = group
        let enabled = KeyTaoVoiceSettings.isEnabled(in: group?.defaults)
        voiceSwitchEnabled = enabled
        if hasFullAccess, enabled, let group {
            voiceInstalledModel = KeyTaoIOSEngine.installedSpeechModel(userRoot: group.userRoot)
        } else {
            voiceInstalledModel = nil
        }

        guard voiceFeatureAvailable, let group else {
            stopVoicePolling()
            voiceFallbackWorkItem?.cancel()
            voiceFallbackWorkItem = nil
            voiceStateObserver?.cancel()
            voiceStateObserver = nil
            voiceManager?.deactivate()
            keyboardView?.updateVoiceInput(
                featureAvailable: false,
                fieldAllowed: voiceFieldAllowed,
                phase: .idle
            )
            return
        }

        let voiceDir = group.container.appendingPathComponent(KeyTaoVoiceConstants.folderName, isDirectory: true)
        if let existing = voiceManager, (existing.store as? KeyTaoVoiceStore)?.baseURL == voiceDir {
            // Keep existing manager; jump binding and `state.json` sync happen in `viewDidAppear`.
        } else {
            let store = KeyTaoVoiceStore(baseURL: voiceDir)
            let commandNotification = KeyTaoVoiceConstants.commandNotification(group: group.identifier)
            let created = KeyTaoVoiceSessionManager(
                instanceId: voiceInstanceId,
                store: store,
                lease: .shared,
                postCommandNotification: {
                    KeyTaoVoiceNotifier.post(name: commandNotification)
                },
                openAppURL: { [weak self] url, completion in
                    guard let self else {
                        completion(false)
                        return
                    }
                    KeyTaoVoiceResponderOpener.openURL(url, from: self) { _, success in
                        completion(success)
                    }
                }
            )
            created.onDisplayStateChanged = { [weak self] phase, _ in
                guard let self else { return }
                self.keyboardView?.updateVoiceInput(
                    featureAvailable: self.voiceFeatureAvailable,
                    fieldAllowed: self.voiceFieldAllowed,
                    phase: phase
                )
                self.updateCloudBar()
                if phase == .idle {
                    self.voiceFallbackWorkItem?.cancel()
                    self.voiceFallbackWorkItem = nil
                }
            }
            created.onActiveChanged = { [weak self] active in
                guard let self else { return }
                self.keyboardView?.setVoiceAnimationVisible(active && self.keyboardVisible)
                self.syncHandwritingTallPresentationIfNeeded()
            }
            created.onPollingChanged = { [weak self] active in
                if active {
                    self?.startVoicePolling()
                } else {
                    self?.stopVoicePolling()
                }
            }
            created.onCommittedText = { [weak self] text in
                guard let self else { return }
                self.backspaceRestoreStack.removeAll()
                self.recordEditForUndo(.insert, text: text)
                self.doubleSpacePeriodTracker.reset()
                self.lastCommittedText = text
                self.invalidatePredictionBeforeHostEdit()
            }
            created.onOpenAppFailed = { [weak self] message in
                self?.keyboardView?.resetSpaceKeyAfterVoiceOpenFailure(message)
            }
            voiceManager = created
        }

        keyboardView?.voiceLiveLevelProvider = { [weak self] in
            self?.voiceManager?.readLiveLevelSample()
        }
        keyboardView?.updateVoiceInput(
            featureAvailable: true,
            fieldAllowed: voiceFieldAllowed,
            phase: voiceManager?.displayPhase ?? .idle
        )
    }

    /// Binds a jump dictation and reads `state.json` once the keyboard has appeared
    /// (`viewDidAppear`), when `textDocumentProxy.documentIdentifier` has settled.
    private func activateVoiceOnDidAppear() {
        voiceDidAppear = true
        guard keyboardVisible else { return }
        guard voiceFeatureAvailable, let group = voiceAppGroup, let voiceManager else {
            voiceManager?.cancelForFeatureUnavailable(
                proxy: voiceProxyAdapter,
                currentDocument: currentDocumentIdentifier()
            )
            keyboardView?.updateVoiceInput(
                featureAvailable: false,
                fieldAllowed: voiceFieldAllowed,
                phase: .idle
            )
            return
        }

        voiceStateObserver?.cancel()
        let stateNotification = KeyTaoVoiceConstants.stateNotification(group: group.identifier)
        voiceStateObserver = KeyTaoVoiceNotifier.observe(name: stateNotification) { [weak self] in
            DispatchQueue.main.async {
                self?.syncVoiceFromStore()
            }
        }

        keyboardView?.setVoiceAnimationVisible(true)
        let appearResult = voiceManager.syncOnAppearWithDiagnostics(
            proxy: voiceProxyAdapter,
            currentDocument: currentDocumentIdentifier(),
            fieldAllowsVoice: voiceFieldAllowed && !currentState.hasComposition
        )
        KeyTaoLog.event("ipc", "voice_return") {
            [
                "field": appearResult.fieldStatus.rawValue,
                "state_phase": appearResult.statePhase?.rawValue ?? "none",
                "committed": appearResult.summary?.didCommit ?? false,
                "ignored": appearResult.summary?.ignoredReason ?? "none",
            ]
        }
        keyboardView?.updateVoiceInput(
            featureAvailable: true,
            fieldAllowed: voiceFieldAllowed,
            phase: voiceManager.displayPhase
        )
        updateCloudBar()
    }

    private func syncVoiceFromStore() {
        guard keyboardVisible, voiceDidAppear, voiceFeatureAvailable, let voiceManager else { return }
        voiceManager.syncFromStore(
            proxy: voiceProxyAdapter,
            currentDocument: currentDocumentIdentifier(),
            fieldAllowsVoice: voiceFieldAllowed && !currentState.hasComposition
        )
    }

    private func startVoicePolling() {
        guard keyboardVisible, voicePollTimer == nil else { return }
        let timer = Timer(
            timeInterval: KeyTaoVoiceSessionManager.pollIntervalSeconds,
            repeats: true
        ) { [weak self] _ in
            self?.syncVoiceFromStore()
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        voicePollTimer = timer
    }

    private func stopVoicePolling() {
        voicePollTimer?.invalidate()
        voicePollTimer = nil
    }

    private func scheduleVoiceNoJumpFallback() {
        voiceFallbackWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.keyboardVisible else { return }
            self.voiceFallbackWorkItem = nil
            self.voiceManager?.checkNoJumpFallbackIfDue()
        }
        voiceFallbackWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + KeyTaoVoiceSessionManager.noJumpFallbackSeconds,
            execute: workItem
        )
    }

    // MARK: - Handwriting Keyboard (Contract Sections 2, 3, 4, 6)

    private func ensureHandwritingModel() -> KeyTaoIOSHandwritingModel<KeyTaoKeyCommand> {
        if let existing = handwritingModel {
            return existing
        }
        let info = KeyTaoIOSHandwritingRuntime.modelInfo()
        let nativeSession = KeyTaoIOSHandwritingNativeSession()
        let model = KeyTaoIOSHandwritingModel<KeyTaoKeyCommand>(
            session: nativeSession,
            modelInfo: info,
            isKeyboardVisible: keyboardVisible
        )
        handwritingModel = model
        if handwritingRuntime == nil {
            handwritingRuntime = KeyTaoIOSHandwritingRuntime()
        }
        return model
    }

    private func handwritingNowMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1_000.0)
    }

    private func handwritingModelsDirectory() -> (group: KeyTaoIOSAppGroup, modelsDir: URL)? {
        guard let group = KeyTaoIOSAppGroup.resolve() else { return nil }
        guard let dir = KeyTaoIOSHandwritingRuntime.modelsDirectory(userRoot: group.userRoot) else {
            return nil
        }
        return (group, dir)
    }

    private func configureHandwritingEdgeTouches(enabled: Bool) {
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        applyHandwritingEdgeTouches(enabled: enabled, recognizers: view.window?.gestureRecognizers ?? [])
    }

    func applyHandwritingEdgeTouches(enabled: Bool, recognizers: [UIGestureRecognizer]) {
        if enabled {
            for recognizer in recognizers where recognizer.delaysTouchesBegan {
                recognizer.delaysTouchesBegan = false
                deferredEdgeGestureRecognizers.add(recognizer)
            }
        } else {
            for recognizer in deferredEdgeGestureRecognizers.allObjects {
                recognizer.delaysTouchesBegan = true
            }
            deferredEdgeGestureRecognizers.removeAllObjects()
        }
    }

    private func handleHandwritingAppear() {
        let padVisible = keyboardView?.hasVisibleHandwritingPad == true
        guard padVisible || handwritingModel != nil else { return }
        let model = ensureHandwritingModel()
        let hasGroup = KeyTaoIOSAppGroup.resolve() != nil
        if model.isKeyboardVisible && model.isPadVisible == padVisible
            && model.hasFullAccess == hasFullAccess && model.hasAppGroup == hasGroup {
            configureHandwritingEdgeTouches(enabled: padVisible)
            return
        }
        let outputs = model.onKeyboardAppear(
            hasFullAccess: hasFullAccess,
            hasAppGroup: hasGroup,
            padVisible: padVisible
        )
        applyHandwritingOutputs(outputs)
        configureHandwritingEdgeTouches(enabled: padVisible)
    }

    private func handleHandwritingHostBecomeActive() {
        guard keyboardVisible, keyboardView?.hasVisibleHandwritingPad == true else { return }
        let model = ensureHandwritingModel()
        let hasGroup = KeyTaoIOSAppGroup.resolve() != nil
        let outputs = model.onKeyboardAppear(
            hasFullAccess: hasFullAccess,
            hasAppGroup: hasGroup,
            padVisible: true
        )
        applyHandwritingOutputs(outputs)
    }

    private func handleHandwritingDisappear() {
        configureHandwritingEdgeTouches(enabled: false)
        guard let model = handwritingModel else { return }
        handwritingBackspaceConsumedSession = false
        let outputs = model.onKeyboardDisappear()
        applyHandwritingOutputs(outputs)
    }

    private func handleHandwritingHostLeave(event: KeyTaoVoiceLeaveEvent) {
        guard event == .hostDidEnterBackground, let model = handwritingModel else { return }
        keyboardView?.clearActiveTouches()
        handwritingBackspaceConsumedSession = false
        let outputs = model.onKeyboardDisappear()
        applyHandwritingOutputs(outputs)
    }

    private func handleHandwritingMemoryWarning() {
        guard let model = handwritingModel else { return }
        let outputs = model.onMemoryWarning()
        applyHandwritingOutputs(outputs)
    }

    private func invalidateHandwritingReplace() {
        handwritingReplaceableText = nil
        handwritingReplaceContext = nil
        guard let model = handwritingModel,
              model.sessionState.replaceable || model.sessionState.phase == .writing else { return }
        let outputs = model.onInvalidateReplace()
        applyHandwritingOutputs(outputs)
    }

    /// Ends the replace state early in `textDidChange`/`selectionDidChange` only when the
    /// host field clearly differs from the remembered post-commit snapshot; `nil` context
    /// means "not known yet" so late echoes never cancel replacement prematurely.
    private func invalidateHandwritingReplaceIfHostDiverged() {
        guard let expected = handwritingReplaceableText, !expected.isEmpty,
              !wordCardModel.isOpen,
              keyboardView?.isEmojiSearching != true else { return }
        let proxy = textDocumentProxy
        let context = handwritingReplaceContext ?? KeyTaoHandwritingReplaceContext(
            committedText: expected,
            expectedBefore: expected,
            expectedAfter: ""
        )
        if context.clearlyDivergedInCallback(
            before: proxy.documentContextBeforeInput,
            after: proxy.documentContextAfterInput,
            selectedText: proxy.selectedText
        ) {
            invalidateHandwritingReplace()
        }
    }

    private func resetHandwritingForContextChange() {
        handwritingReplaceableText = nil
        handwritingReplaceContext = nil
        guard let model = handwritingModel else { return }
        handwritingBackspaceConsumedSession = false
        let outputs = model.onReset(discardPendingKeys: true)
        applyHandwritingOutputs(outputs)
    }

    private func handwritingOverlaidState(from base: KeyTaoImeState) -> KeyTaoImeState {
        guard !handwritingCandidates.isEmpty else { return base }
        var overlaid = base
        overlaid.preedit = ""
        overlaid.cursor = 0
        overlaid.selStart = 0
        overlaid.selEnd = 0
        overlaid.prediction = false
        overlaid.predictionLoading = false
        overlaid.predictionSource = nil
        overlaid.cloudStart = nil
        overlaid.cloudFocused = false
        overlaid.candidates = handwritingCandidates.enumerated().map { idx, cand in
            KeyTaoCandidate(text: cand.text, comment: nil, index: idx)
        }
        let clampedSelected = max(0, min(handwritingSelectedIndex, max(0, handwritingCandidates.count - 1)))
        overlaid.highlightedCandidateIndex = clampedSelected
        overlaid.page = 0
        overlaid.pageSize = handwritingCandidates.count
        overlaid.isLastPage = true
        overlaid.candidatePanel = KeyTaoPanelModel(
            preedit: nil,
            candidates: handwritingCandidates.enumerated().map { idx, cand in
                KeyTaoPanelCandidate(
                    index: idx,
                    label: "\(idx + 1)",
                    text: cand.text,
                    comment: nil,
                    selected: idx == clampedSelected
                )
            },
            navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
        )
        return overlaid
    }

    private func handleHandwritingSelectCandidate(index: Int) {
        guard let model = handwritingModel else { return }
        let outputs = model.onSelectCandidate(index: index)
        applyHandwritingOutputs(outputs)
    }

    private func handleHandwritingBackspaceCommand() -> Bool {
        guard let model = handwritingModel else { return false }
        guard model.hasActiveStrokes || model.sessionState.waitingKeyCommit || model.sessionState.replaceable else {
            return false
        }
        let outputs = model.onBackspace()
        var passthrough = false
        for output in outputs {
            if case .passthroughBackspace = output {
                passthrough = true
            } else {
                applySingleHandwritingOutput(output)
            }
        }
        return !passthrough
    }

    private func handleHandwritingBackspaceGestureCommand(action: String) -> Bool {
        guard let model = handwritingModel else { return false }
        let hasStrokesOrWait = model.hasActiveStrokes || model.sessionState.waitingKeyCommit
        if action == "begin" {
            handwritingBackspaceConsumedSession = hasStrokesOrWait
            return hasStrokesOrWait
        }
        if action == "end" || action == "cancelSelection" || action == "commitSelection" {
            let wasHandwriting = handwritingBackspaceConsumedSession
            handwritingBackspaceConsumedSession = false
            return wasHandwriting
        }
        if ["delete", "deleteSegment", "deleteAll"].contains(action) {
            if hasStrokesOrWait {
                handwritingBackspaceConsumedSession = true
                return handleHandwritingBackspaceCommand()
            }
            if handwritingBackspaceConsumedSession {
                // Strokes finished: subsequent hold steps delete text normally.
                handwritingBackspaceConsumedSession = false
            }
            return false
        }
        return handwritingBackspaceConsumedSession
    }

    private static func commandRequiresHandwritingBeforeKeyCommit(_ command: KeyTaoKeyCommand) -> Bool {
        switch command.type {
        case KeyTaoCommandType.backspace,
             KeyTaoCommandType.backspaceGesture,
             KeyTaoCommandType.dismissKeyboard,
             KeyTaoCommandType.keyboardPicker,
             KeyTaoCommandType.nextInputMethod,
             KeyTaoCommandType.shift,
             KeyTaoCommandType.handwriting,
             KeyTaoCommandType.setting:
            return false
        case KeyTaoCommandType.panel:
            switch command.value {
            case "close", "dismissClipboardSuggestion", "colorPickerDrag", "colorPickerConfirm", "colorPickerCancel":
                return false
            default:
                return true
            }
        default:
            return true
        }
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, shouldInterceptHandwritingKeyCommand command: KeyTaoKeyCommand) -> Bool {
        guard let model = handwritingModel else { return false }
        guard Self.commandRequiresHandwritingBeforeKeyCommit(command) else { return false }
        guard model.hasActiveStrokes || model.sessionState.waitingKeyCommit || model.sessionState.replaceable else {
            return false
        }
        let outputs = model.onBeforeKeyCommit(key: command, nowMs: handwritingNowMs())
        applyHandwritingOutputs(outputs)
        return true
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadVisibilityChanged visible: Bool) {
        configureHandwritingEdgeTouches(enabled: visible)
        if !visible && handwritingModel == nil {
            return
        }
        let model = ensureHandwritingModel()
        let hasGroup = KeyTaoIOSAppGroup.resolve() != nil
        let outputs = model.onPadVisibilityChanged(
            visible: visible,
            hasFullAccess: hasFullAccess,
            hasAppGroup: hasGroup
        )
        applyHandwritingOutputs(outputs)
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadSizeDidChange size: CGSize) {
        guard let model = handwritingModel else { return }
        let outputs = model.onPadSizeChanged(
            areaWidth: Float(size.width),
            areaHeight: Float(size.height)
        )
        applyHandwritingOutputs(outputs)
    }

    func keyboardView(
        _ view: KeyTaoIOSKeyboardView,
        handwritingStrokeDown pointerID: Int,
        x: Float,
        y: Float,
        areaWidth: Float,
        areaHeight: Float
    ) -> Bool {
        memoryReminderController.onKeyPressed()
        handleVoiceUserInteraction()
        guard refreshInputDocumentIfNeeded() else { return false }
        // Contract Section 4: there is never a Rime composition while strokes exist.
        if currentState.hasComposition {
            apply(engine.clearComposition())
        }
        let model = ensureHandwritingModel()
        let outputs = model.onStrokeDown(
            pointerID: pointerID,
            x: x,
            y: y,
            areaWidth: areaWidth,
            areaHeight: areaHeight
        )
        applyHandwritingOutputs(outputs)
        return model.isTrackingPointer(pointerID)
    }

    func keyboardView(
        _ view: KeyTaoIOSKeyboardView,
        handwritingStrokeMove pointerID: Int,
        points: [(Float, Float)],
        areaWidth: Float,
        areaHeight: Float
    ) {
        guard let model = handwritingModel else { return }
        _ = model.onStrokeMove(
            pointerID: pointerID,
            points: points,
            areaWidth: areaWidth,
            areaHeight: areaHeight
        )
    }

    func keyboardView(
        _ view: KeyTaoIOSKeyboardView,
        handwritingStrokeUp pointerID: Int,
        x: Float,
        y: Float,
        areaWidth: Float,
        areaHeight: Float
    ) {
        guard let model = handwritingModel else { return }
        let outputs = model.onStrokeUp(
            pointerID: pointerID,
            x: x,
            y: y,
            areaWidth: areaWidth,
            areaHeight: areaHeight,
            nowMs: handwritingNowMs()
        )
        applyHandwritingOutputs(outputs)
    }

    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeCancel pointerID: Int) {
        guard let model = handwritingModel else { return }
        let outputs = model.onStrokeCancel(pointerID: pointerID)
        applyHandwritingOutputs(outputs)
    }

    func keyboardViewDidTapHandwritingDownloadButton(_ view: KeyTaoIOSKeyboardView) {
        handleVoiceUserInteraction()
        let model = ensureHandwritingModel()
        let outputs = model.onDownloadButtonTapped()
        applyHandwritingOutputs(outputs)
    }

    func keyboardViewDidTapHandwritingTallToggle(_ view: KeyTaoIOSKeyboardView) {
        guard !hasAnyFingerDownForHandwritingTallGuard else { return }
        guard let model = handwritingModel,
              case .ready = model.downloadState,
              !model.hasActiveStrokes,
              !model.isTrackingPointer,
              view.handwritingPadViewForTesting?.hasInk != true,
              appliedHandwritingTallAvailable,
              let config = baseKeyboardConfig else {
            return
        }
        handwritingTallPreferred.toggle()
        layoutStateStore.saveHandwritingTallMode(handwritingTallPreferred)
        applyKeyboardPresentation(config: config, state: layoutState)
    }

    func keyboardViewSyncHandwritingTallPresentationIfNeeded(_ view: KeyTaoIOSKeyboardView) -> Bool {
        syncHandwritingTallPresentationIfNeeded()
    }

    func keyboardViewDidFinishAllTouches(_ view: KeyTaoIOSKeyboardView) {
        if pendingHandwritingTallSync {
            if !syncHandwritingTallPresentationIfNeeded() {
                updateCloudBar()
            }
        }
    }

    func setHandwritingModelForTesting(_ model: KeyTaoIOSHandwritingModel<KeyTaoKeyCommand>, config: KeyTaoIOSImeConfig) {
        inputDocumentIdentifier = currentDocumentIdentifier()
        handwritingModel = model
        handwritingTallPreferred = layoutStateStore.loadHandwritingTallMode()
        applyKeyboardPresentation(config: config)
        let info = model.modelInfo
        keyboardView?.updateHandwritingUI(downloadState: model.downloadState, modelInfo: info, animateReadyFade: false)
        syncHandwritingTallPresentationIfNeeded()
    }

    func applyHostTraitsForTesting(_ traits: KeyTaoHostTraits) {
        applyHostTraits(traits)
    }

    func triggerVoiceActiveForTesting(_ active: Bool) {
        overrideVoiceActiveForTesting = active
        syncHandwritingTallPresentationIfNeeded()
    }

    func applyHandwritingReadinessForTesting(ready: Bool, modelPath: String?) {
        guard let model = handwritingModel else { return }
        let outputs = model.onReadinessResult(ready: ready, modelPath: modelPath, hasFullAccess: true, hasAppGroup: true)
        applyHandwritingOutputs(outputs)
    }

    func simulateOrientationChangeForTesting() {
        applyKeyboardPresentationIfOrientationChanged(force: true)
    }

    private func applyHandwritingOutputs(_ outputs: [KeyTaoHandwritingModelOutput<KeyTaoKeyCommand>]) {
        for output in outputs {
            applySingleHandwritingOutput(output)
        }
    }

    private func applySingleHandwritingOutput(_ output: KeyTaoHandwritingModelOutput<KeyTaoKeyCommand>) {
        switch output {
        case .commitText(let text):
            commitHandwritingText(text)
        case .replaceText(let previousText, let deleteChars, let deleteUtf16, let text):
            replaceHandwritingText(
                previousText: previousText,
                deleteChars: deleteChars,
                deleteUtf16: deleteUtf16,
                text: text
            )
        case .clearPadStrokes:
            keyboardView?.clearHandwritingStrokes()
            if pendingHandwritingTallSync && !hasAnyFingerDownForHandwritingTallGuard {
                syncHandwritingTallPresentationIfNeeded()
            }
        case .popLastPadStroke:
            keyboardView?.popLastHandwritingStroke()
        case .finishActivePadStroke:
            keyboardView?.finishActiveHandwritingStroke()
        case .discardActivePadStroke:
            keyboardView?.discardActiveHandwritingStroke()
        case .replayPendingKeys(let keys):
            for key in keys {
                keyboardView?.replayHandwritingDeferredCommand(key)
            }
        case .executeKey(let key):
            keyboardView?.replayHandwritingDeferredCommand(key)
        case .passthroughBackspace:
            handleBackspace()
        case .cancelAutoCommitTimer:
            handwritingAutoCommitWorkItem?.cancel()
            handwritingAutoCommitWorkItem = nil
        case .startAutoCommitTimer(let generation, let delayMs):
            handwritingAutoCommitWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, let model = self.handwritingModel else { return }
                self.handwritingAutoCommitWorkItem = nil
                let next = model.onAutoCommitTimerFired(generation: generation)
                self.applyHandwritingOutputs(next)
            }
            handwritingAutoCommitWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(delayMs)), execute: item)
        case .requestReadinessCheck:
            let model = ensureHandwritingModel()
            let runtime = handwritingRuntime ?? KeyTaoIOSHandwritingRuntime()
            handwritingRuntime = runtime
            guard let resolved = handwritingModelsDirectory() else {
                let next = model.onReadinessResult(
                    ready: false,
                    modelPath: nil,
                    hasFullAccess: hasFullAccess,
                    hasAppGroup: false
                )
                applyHandwritingOutputs(next)
                return
            }
            let fileName = model.modelInfo.fileName
            runtime.checkReadiness(modelsDir: resolved.modelsDir, fileName: fileName) { [weak self] ready, path in
                guard let self, let model = self.handwritingModel else { return }
                let next = model.onReadinessResult(
                    ready: ready,
                    modelPath: path,
                    hasFullAccess: self.hasFullAccess,
                    hasAppGroup: KeyTaoIOSAppGroup.resolve() != nil
                )
                self.applyHandwritingOutputs(next)
            }
        case .requestModelLoad(let path, let loadID):
            let runtime = handwritingRuntime ?? KeyTaoIOSHandwritingRuntime()
            handwritingRuntime = runtime
            runtime.loadFile(path: path) { [weak self] outcome in
                guard let self, let model = self.handwritingModel else { return }
                let next: [KeyTaoHandwritingModelOutput<KeyTaoKeyCommand>]
                switch outcome {
                case .loaded:
                    next = model.onModelLoadResult(succeeded: true, path: path, unloadedDuringLoad: false, loadID: loadID)
                case .failed:
                    next = model.onModelLoadResult(succeeded: false, path: path, unloadedDuringLoad: false, loadID: loadID)
                case .unloadedDuringLoad:
                    next = model.onModelLoadResult(succeeded: false, path: path, unloadedDuringLoad: true, loadID: loadID)
                }
                self.applyHandwritingOutputs(next)
            }
        case .requestModelUnload(let force):
            if force {
                handwritingRuntime?.unload()
            } else {
                handwritingRuntime?.unloadForIdle()
            }
        case .deleteCorruptModelFile(let path):
            let runtime = handwritingRuntime ?? KeyTaoIOSHandwritingRuntime()
            handwritingRuntime = runtime
            runtime.deleteCorruptFile(atPath: path)
        case .requestRecognize(let req):
            guard let runtime = handwritingRuntime else { return }
            runtime.recognize(request: req) { [weak self] result, rawJson in
                guard let self, let model = self.handwritingModel else { return }
                let next = model.onRecognitionResult(result, rawJson: rawJson, nowMs: self.handwritingNowMs())
                self.applyHandwritingOutputs(next)
            }
        case .startDownload(let info, let downloadID):
            guard let resolved = handwritingModelsDirectory() else {
                if let model = handwritingModel {
                    applyHandwritingOutputs(model.onDownloadFailed(downloadID: downloadID, kind: .appGroupUnavailable))
                }
                return
            }
            let downloader = handwritingDownloader ?? KeyTaoIOSHandwritingDownloader()
            handwritingDownloader = downloader
            downloader.start(
                info: info,
                appGroupContainer: resolved.group.container,
                modelsDir: resolved.modelsDir,
                callbacks: KeyTaoIOSHandwritingDownloader.Callbacks(
                    onProgress: { [weak self] done, total in
                        guard let self, let model = self.handwritingModel else { return }
                        self.applyHandwritingOutputs(model.onDownloadProgress(downloadID: downloadID, done: done, total: total))
                    },
                    onSuccess: { [weak self] verifiedPath in
                        guard let self, let model = self.handwritingModel else { return }
                        self.applyHandwritingOutputs(model.onDownloadSucceeded(downloadID: downloadID, verifiedPath: verifiedPath))
                    },
                    onFailure: { [weak self] kind in
                        guard let self, let model = self.handwritingModel else { return }
                        self.applyHandwritingOutputs(model.onDownloadFailed(downloadID: downloadID, kind: kind))
                    }
                )
            )
        case .cancelDownload:
            handwritingDownloader?.cancel()
        case .openContainingAppForDownload:
            openContainingAppForHandwritingDownload()
        case .scheduleIdleUnload(let seconds):
            handwritingIdleUnloadWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, let model = self.handwritingModel else { return }
                self.handwritingIdleUnloadWorkItem = nil
                self.applyHandwritingOutputs(model.onIdleUnloadTimerFired())
            }
            handwritingIdleUnloadWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        case .cancelIdleUnload:
            handwritingIdleUnloadWorkItem?.cancel()
            handwritingIdleUnloadWorkItem = nil
        case .updateCandidates(let candidates, let selectedIndex, let replaceable):
            let effectiveCandidates = handwritingModel?.sessionState.candidates ?? candidates
            let effectiveSelectedIndex = handwritingModel?.sessionState.selectedIndex ?? selectedIndex
            let effectiveReplaceable = handwritingModel?.sessionState.replaceable ?? replaceable
            handwritingCandidates = effectiveCandidates
            handwritingSelectedIndex = effectiveSelectedIndex
            handwritingReplaceable = effectiveReplaceable
            if effectiveReplaceable && effectiveCandidates.indices.contains(effectiveSelectedIndex) {
                handwritingReplaceableText = effectiveCandidates[effectiveSelectedIndex].text
            } else if handwritingModel?.sessionState.phase != .writing {
                handwritingReplaceableText = nil
                handwritingReplaceContext = nil
            }
            keyboardView?.updateHandwritingHasCandidates(!effectiveCandidates.isEmpty)
            updateKeyboardState()
        case .updatePadUIState(let state, let animateReadyFade):
            let info = handwritingModel?.modelInfo ?? .fallbackIPhone
            keyboardView?.updateHandwritingUI(
                downloadState: state,
                modelInfo: info,
                animateReadyFade: animateReadyFade
            )
            syncHandwritingTallPresentationIfNeeded()
        }
    }

    private func openContainingAppForHandwritingDownload() {
        guard let url = URL(string: KeyTaoIOSHandwritingModel<KeyTaoKeyCommand>.containingAppHandwritingURL) else {
            showNotice("请打开 KeyTao App")
            return
        }
        // Open the App the exact same way this keyboard does for voice input.
        KeyTaoVoiceResponderOpener.openURL(url, from: self) { [weak self] responderFound, success in
            guard let self else { return }
            if success { return }
            if !responderFound {
                self.extensionContext?.open(url) { [weak self] fallbackOK in
                    if !fallbackOK {
                        self?.showNotice("请打开 KeyTao App")
                    }
                }
            } else {
                self.showNotice("请打开 KeyTao App")
            }
        }
    }

    private func commitHandwritingText(_ text: String) {
        guard !text.isEmpty else { return }
        if currentState.hasComposition {
            currentState = engine.clearComposition().withoutTransientCommit()
        }
        keyboardView?.clearClipboardSuggestion(consume: true)
        invalidatePredictionBeforeHostEdit()
        if wordCardModel.isOpen || keyboardView?.isEmojiSearching == true {
            handwritingReplaceContext = nil
        } else {
            let proxy = textDocumentProxy
            handwritingReplaceContext = .afterCommit(
                before: proxy.documentContextBeforeInput,
                after: proxy.documentContextAfterInput,
                committedText: text
            )
        }
        _ = insertHostText(text)
    }

    private func replaceHandwritingText(
        previousText: String,
        deleteChars: Int,
        deleteUtf16: Int,
        text: String
    ) {
        guard !text.isEmpty else { return }
        _ = deleteUtf16
        keyboardView?.clearClipboardSuggestion(consume: true)
        invalidateCloudPredictionContext()
        if wordCardModel.isOpen {
            replaceWordCardText(previousText: previousText, deleteChars: deleteChars, with: text)
            return
        }
        if keyboardView?.isEmojiSearching == true {
            _ = keyboardView?.applyEmojiSearchReplacement(
                deleteBefore: deleteChars,
                replaceOriginal: previousText,
                committed: text
            )
            return
        }
        // Read now: the closing candidate list clears it before a deferred replacement runs.
        let expected = handwritingReplaceContext ?? KeyTaoHandwritingReplaceContext(
            committedText: previousText,
            expectedBefore: previousText,
            expectedAfter: ""
        )
        let performReplace: () -> Void = { [weak self] in
            guard let self else { return }
            let proxy = self.textDocumentProxy
            guard expected.matchesForReplace(
                before: proxy.documentContextBeforeInput,
                after: proxy.documentContextAfterInput,
                selectedText: proxy.selectedText,
                previousText: previousText
            ) else {
                self.invalidateHandwritingReplace()
                return
            }
            var synthetic = self.currentState.withoutTransientCommit()
            synthetic.committed = text
            synthetic.deleteBefore = deleteChars
            synthetic.replaceOriginal = previousText
            if !self.applyInlineCorrection(synthetic) {
                self.invalidateHandwritingReplace()
            }
        }
        if deferHostActionIfPending(performReplace) {
            return
        }
        performReplace()
    }

}

/// The `UITextInputTraits` the host declares on its `textDocumentProxy`.
struct KeyTaoHostTraits: Equatable {
    var returnKeyType: UIReturnKeyType
    var keyboardType: UIKeyboardType
    var autocapitalizationType: UITextAutocapitalizationType
    var isSecureTextEntry: Bool
    var textContentType: UITextContentType?

    static let `default` = KeyTaoHostTraits(
        returnKeyType: .default,
        keyboardType: .default,
        autocapitalizationType: .sentences,
        isSecureTextEntry: false,
        textContentType: nil
    )

    init(
        returnKeyType: UIReturnKeyType,
        keyboardType: UIKeyboardType,
        autocapitalizationType: UITextAutocapitalizationType,
        isSecureTextEntry: Bool,
        textContentType: UITextContentType? = nil
    ) {
        self.returnKeyType = returnKeyType
        self.keyboardType = keyboardType
        self.autocapitalizationType = autocapitalizationType
        self.isSecureTextEntry = isSecureTextEntry
        self.textContentType = textContentType
    }

    init(proxy: UITextDocumentProxy) {
        let contentType: UITextContentType? = proxy.textContentType ?? nil
        self.init(
            returnKeyType: proxy.returnKeyType ?? .default,
            keyboardType: proxy.keyboardType ?? .default,
            autocapitalizationType: proxy.autocapitalizationType ?? .sentences,
            isSecureTextEntry: proxy.isSecureTextEntry ?? false,
            textContentType: contentType
        )
    }

    /// Password-like fields: nothing may reach Rime, nothing may be cached.
    var isSensitive: Bool {
        isSecureTextEntry
    }

    /// Secure fields and number/phone pads never offer or accept voice input.
    var allowsVoiceInput: Bool {
        if isSecureTextEntry {
            return false
        }
        switch keyboardType {
        case .numberPad, .decimalPad, .phonePad, .asciiCapableNumberPad:
            return false
        default:
            return true
        }
    }

    /// Secure fields and hosts that require digits do not want Rime conversion;
    /// keys go straight to the document. Text-oriented keyboard types are only
    /// presentation hints and still allow Chinese composition.
    var bypassesRime: Bool {
        if isSensitive {
            return true
        }
        switch keyboardType {
        case .numberPad, .decimalPad, .phonePad, .asciiCapableNumberPad:
            return true
        default:
            return false
        }
    }

    var allowsEmbeddedComposition: Bool {
        if bypassesRime {
            return false
        }
        switch keyboardType {
        case .URL, .emailAddress, .webSearch, .numbersAndPunctuation:
            return false
        default:
            break
        }
        if let textContentType {
            switch textContentType {
            case .URL, .emailAddress, .password, .newPassword, .oneTimeCode, .telephoneNumber, .creditCardNumber:
                return false
            default:
                break
            }
        }
        return true
    }

    /// Layer the host effectively requires, or nil when the user stays in
    /// control of the layer.
    var forcedLayer: String? {
        switch keyboardType {
        case .numberPad, .decimalPad, .phonePad, .asciiCapableNumberPad:
            return KeyTaoKeyboardLayer.numbers.id
        default:
            return nil
        }
    }

    /// Label the Return key must carry, following the host's declared action.
    var returnKeyLabel: String? {
        switch returnKeyType {
        case .go:
            return "前往"
        case .google, .yahoo, .search:
            return "搜索"
        case .join:
            return "加入"
        case .next:
            return "下一项"
        case .route:
            return "路线"
        case .send:
            return "发送"
        case .done:
            return "完成"
        case .emergencyCall:
            return "紧急呼叫"
        case .continue:
            return "继续"
        default:
            return nil
        }
    }
}

private extension Optional where Wrapped == String {
    var orEmpty: String {
        self ?? ""
    }
}

private extension String {
    var takeIfNotEmpty: String? {
        isEmpty ? nil : self
    }
}

private extension KeyTaoKeyCommand {
    var editsHostDocument: Bool {
        switch type {
        case KeyTaoCommandType.backspace,
            KeyTaoCommandType.backspaceGesture,
            KeyTaoCommandType.directInput,
            KeyTaoCommandType.edit:
            return true
        default:
            return false
        }
    }

    var requiresInstalledSchema: Bool {
        switch type {
        case KeyTaoCommandType.openPage,
            KeyTaoCommandType.rimeMenu,
            KeyTaoCommandType.backspace,
            KeyTaoCommandType.backspaceGesture,
            KeyTaoCommandType.keyboardPicker,
            KeyTaoCommandType.nextInputMethod,
            KeyTaoCommandType.dismissKeyboard,
            KeyTaoCommandType.keyboardMode,
            KeyTaoCommandType.shift,
            KeyTaoCommandType.directInput,
            KeyTaoCommandType.edit,
            KeyTaoCommandType.floating,
            KeyTaoCommandType.panel:
            return false
        default:
            return true
        }
    }
}
