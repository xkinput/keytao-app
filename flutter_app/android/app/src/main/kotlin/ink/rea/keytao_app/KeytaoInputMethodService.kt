package ink.rea.keytao_app

import android.app.ActivityManager
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.ComponentCallbacks2
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.Region
import android.graphics.drawable.ColorDrawable
import android.inputmethodservice.InputMethodService
import android.icu.text.BreakIterator
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Debug
import android.os.FileObserver
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.provider.OpenableColumns
import android.provider.Settings
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.text.InputType
import android.text.Spanned
import android.text.style.ReplacementSpan
import android.util.Base64
import android.util.Log
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.CursorAnchorInfo
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.ExtractedTextRequest
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.Toast
import android.webkit.MimeTypeMap
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.view.WindowCompat
import androidx.core.view.inputmethod.EditorInfoCompat
import androidx.core.view.inputmethod.InputConnectionCompat
import androidx.core.view.inputmethod.InputContentInfoCompat
import java.io.File
import java.io.InputStream
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.max
import kotlin.math.roundToInt

class KeytaoInputMethodService : InputMethodService(), KeytaoKeyboardView.Listener {
    private var createdAtMs = 0L
    private var startupLatencyLogged = false
    private val inputCounts = KeytaoInputCounts()
    private val applyStateDurations = KeytaoDurationHistogram()
    private var pendingKeystrokeStartNs = 0L
    private var releasingPreviousInput = false
    private val hardwareChordKeys = KeytaoHardwareChordKeys()
    private val consumedKeyUps = KeytaoConsumedKeyUps()
    private var loggedHardwareDevice = false
    private lateinit var engine: KeytaoImeEngine
    private val mainHandler = Handler(Looper.getMainLooper())
    private val voiceInput = KeytaoVoiceInput()
    private var speechRecognizer: KeytaoVoiceRecognizer? = null
    private var voiceInputConnection: InputConnection? = null
    private var voiceEditorInfo: EditorInfo? = null
    @Volatile private var voiceRecognitionAvailable = false
    private var voiceNoSpeechTimeoutRunnable: Runnable? = null
    private var voiceScreenOffReceiver: BroadcastReceiver? = null
    private val candidateExecutor = Executors.newSingleThreadExecutor()
    private val aiExecutor = Executors.newSingleThreadExecutor()
    private val codeSuggestDispatcher = KeytaoCodeSuggestDispatcher(
        deliverOnMain = { action -> mainHandler.post(action) },
        fetchBlocking = { word -> KeytaoNativeBridge.suggestKeytaoCodes(word) },
        canSend = { allowsCodeSuggestRequest(privacyMode, directInputEditor) },
        dismissCard = { dismissQuickAddPopup() },
    )
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val handwritingDownloadExecutorDelegate = lazy {
        Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "keytao-hw-dl").apply { isDaemon = true }
        }
    }
    private val handwritingDownloadExecutor by handwritingDownloadExecutorDelegate
    private var handwritingSessionTimerRunnable: Runnable? = null
    private var handwritingDownloadPollRunnable: Runnable? = null
    private var handwritingIdleUnloadRunnable: Runnable? = null
    private val handwritingControllerDelegate = lazy {
        KeytaoHandwritingController(
            native = KeytaoNativeBridgeHandwriting,
            host = object : KeytaoHandwritingHost<() -> Unit> {
                override fun commitText(text: String) {
                    commitHandwritingText(text)
                }

                override fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String) {
                    replaceHandwritingText(deleteChars, deleteUtf16, previousText, text)
                }

                override fun clearStrokes() {
                    val overlay = keyboardHost?.handwritingOverlayView
                    if (overlay != null) {
                        overlay.clearStrokes()
                        keyboardView?.invalidate()
                    } else {
                        keyboardView?.clearHandwritingStrokes()
                    }
                    if (!handwritingFullScreenActive && keyboardLayoutStateStore.handwritingFullScreen) {
                        syncHandwritingFullScreenState()
                    }
                }

                override fun popStroke() {
                    val overlay = keyboardHost?.handwritingOverlayView
                    if (overlay != null) {
                        overlay.popStroke()
                    } else {
                        keyboardView?.popHandwritingStroke()
                    }
                }

                override fun startNewStroke(x: Float, y: Float) {
                    val overlay = keyboardHost?.handwritingOverlayView
                    if (overlay != null) {
                        overlay.startStrokeAt(x, y)
                    } else {
                        keyboardView?.startHandwritingStrokeAt(x, y)
                    }
                }

                override fun finishActiveStrokeForWait() {
                    val overlay = keyboardHost?.handwritingOverlayView
                    if (overlay != null) {
                        overlay.finishActiveStrokeForWait()
                    } else {
                        keyboardView?.finishHandwritingActiveStrokeForWait()
                    }
                }

                override fun ignoreActivePointerUntilDown() {
                    val overlay = keyboardHost?.handwritingOverlayView
                    if (overlay != null) {
                        overlay.ignoreActivePointer()
                    } else {
                        keyboardView?.ignoreActiveHandwritingPointer()
                    }
                }

                override fun snapshotStrokes(): HandwritingStrokeSnapshot? =
                    keyboardHost?.handwritingOverlayView?.snapshotStrokes()
                        ?: keyboardView?.snapshotHandwritingStrokes()

                override fun writingSurfaceToken(): Int = when {
                    handwritingFullScreenActive && keyboardHost?.handwritingOverlayView != null -> 2
                    keyboardView?.isHandwritingPadVisible() == true -> 1
                    else -> 0
                }

                override fun replayPendingKey(key: () -> Unit) {
                    if (!serviceDestroyed) key()
                }

                override fun onPendingKeysDiscarded() {
                    if (!serviceDestroyed) {
                        handwritingFullScreenExit.onPendingKeysDiscarded {
                            exitHandwritingFullScreenByUser()
                        }
                    }
                }

                override fun scheduleSessionTimer(generation: Long, delayMs: Long) {
                    handwritingSessionTimerRunnable?.let(mainHandler::removeCallbacks)
                    val runnable = Runnable {
                        handwritingSessionTimerRunnable = null
                        if (!serviceDestroyed) handwritingController.onTimerFired(generation)
                    }
                    handwritingSessionTimerRunnable = runnable
                    mainHandler.postDelayed(runnable, delayMs.coerceAtLeast(0L))
                }

                override fun cancelSessionTimer() {
                    handwritingSessionTimerRunnable?.let(mainHandler::removeCallbacks)
                    handwritingSessionTimerRunnable = null
                }

                override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String) {
                    handwritingRecognizeExecutor.execute {
                        if (serviceDestroyed) return@execute
                        if (!KeytaoNativeBridge.handwritingIsLoaded() && !KeytaoNativeBridge.handwritingLoadFile(path)) {
                            mainHandler.post {
                                if (!serviceDestroyed) handwritingController.onLoadFileFinished(path, false)
                            }
                            return@execute
                        }
                        if (serviceDestroyed) return@execute
                        val raw = KeytaoNativeBridge.handwritingRecognize(
                            pointsXy = snapshot.pointsXy,
                            strokeLengths = snapshot.strokeLengths,
                            areaWidth = snapshot.areaWidth,
                            areaHeight = snapshot.areaHeight,
                            generation = generation,
                            maxCandidates = HANDWRITING_MAX_CANDIDATES,
                            preferSimplified = true,
                        )
                        val result = HandwritingRecognizeResult.fromJson(raw, generation)
                        mainHandler.post {
                            if (!serviceDestroyed) handwritingController.onRecognitionFinished(result)
                        }
                    }
                }

                override fun runLoadFileAsync(path: String) {
                    handwritingRecognizeExecutor.execute {
                        if (serviceDestroyed || KeytaoNativeBridge.handwritingIsLoaded()) return@execute
                        if (!KeytaoNativeBridge.handwritingLoadFile(path)) {
                            mainHandler.post {
                                if (!serviceDestroyed) handwritingController.onLoadFileFinished(path, false)
                            }
                        }
                    }
                }

                override fun runUnloadAsync() {
                    if (!handwritingRecognizeExecutorDelegate.isInitialized()) return
                    handwritingRecognizeExecutor.execute {
                        if (KeytaoNativeBridge.handwritingIsLoaded()) {
                            KeytaoNativeBridge.handwritingUnload()
                        }
                    }
                }

                override fun runCheckModelStatusAsync() {
                    val dataDir = applicationContext.dataDir.absolutePath
                    ioExecutor.execute {
                        val status = HandwritingModelStatus.fromJson(
                            KeytaoNativeBridge.handwritingModelStatus(dataDir),
                        )
                        mainHandler.post {
                            if (!serviceDestroyed) {
                                handwritingController.onModelStatusChecked(status)
                            }
                        }
                    }
                }

                override fun runDownloadModelAsync() {
                    val hasNetPerm = runCatching {
                        checkSelfPermission(android.Manifest.permission.INTERNET) ==
                            android.content.pm.PackageManager.PERMISSION_GRANTED
                    }.getOrDefault(false)
                    if (!hasNetPerm) {
                        mainHandler.post {
                            if (!serviceDestroyed) {
                                handwritingController.onDownloadFinished(
                                    HandwritingModelStatus(
                                        state = HandwritingModelState.FAILED,
                                        error = "网络异常，请重试",
                                    ),
                                )
                            }
                        }
                        return
                    }
                    val dataDir = applicationContext.dataDir.absolutePath
                    handwritingDownloadExecutor.execute {
                        val status = HandwritingModelStatus.fromJson(
                            KeytaoNativeBridge.handwritingModelDownload(dataDir),
                        )
                        mainHandler.post {
                            if (!serviceDestroyed) {
                                handwritingController.onDownloadFinished(status)
                            }
                        }
                    }
                }

                override fun scheduleDownloadPoll(delayMs: Long) {
                    handwritingDownloadPollRunnable?.let(mainHandler::removeCallbacks)
                    val runnable = Runnable {
                        handwritingDownloadPollRunnable = null
                        if (!serviceDestroyed) handwritingController.onDownloadPollTick()
                    }
                    handwritingDownloadPollRunnable = runnable
                    mainHandler.postDelayed(runnable, delayMs.coerceAtLeast(1L))
                }

                override fun cancelDownloadPoll() {
                    handwritingDownloadPollRunnable?.let(mainHandler::removeCallbacks)
                    handwritingDownloadPollRunnable = null
                }

                override fun scheduleIdleUnload(delayMs: Long) {
                    handwritingIdleUnloadRunnable?.let(mainHandler::removeCallbacks)
                    val runnable = Runnable {
                        handwritingIdleUnloadRunnable = null
                        if (!serviceDestroyed) handwritingController.onIdleUnloadTimerFired()
                    }
                    handwritingIdleUnloadRunnable = runnable
                    mainHandler.postDelayed(runnable, delayMs.coerceAtLeast(0L))
                }

                override fun cancelIdleUnload() {
                    handwritingIdleUnloadRunnable?.let(mainHandler::removeCallbacks)
                    handwritingIdleUnloadRunnable = null
                }

                override fun onUiStateChanged(uiState: HandwritingUiState) {
                    keyboardView?.updateHandwritingUiState(uiState)
                    syncHandwritingFullScreenState()
                }

                override fun onCandidatesChanged(
                    candidates: List<HandwritingCandidate>,
                    selectedIndex: Int,
                    replaceable: Boolean,
                ) {
                    keyboardView?.updateHandwritingCandidates(candidates, selectedIndex, replaceable)
                    keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
                }

                override fun onDownloadCompletedFadeOut() {
                    keyboardView?.startHandwritingDownloadFadeOut()
                }
            },
            clockMs = { SystemClock.uptimeMillis() },
        )
    }
    private val handwritingController: KeytaoHandwritingController<() -> Unit> by handwritingControllerDelegate
    private var aiSelectionStart = -1
    private var clipboardHistory = ClipboardHistoryState()
    private val clipboardPreferences by lazy { getSharedPreferences("keytao_ime_clipboard", MODE_PRIVATE) }
    private val clipboardExecutor = Executors.newSingleThreadExecutor()
    private var clipboardHistoryLoaded = false
    private data class ClipboardPersistence(
        val items: List<StoredClipboardItem>,
        val historyLimit: Int,
        val captureSuppressed: Boolean,
        val deletedFingerprints: List<String>,
        val lastMediaFingerprint: String?,
        val lastObservedClipTimestamp: Long,
    )
    private val clipboardPersistenceLock = Any()
    private var pendingClipboardPersistence: ClipboardPersistence? = null
    private var clipboardPersistenceRunning = false
    private var clipboardCaptureSuppressed = false
    private val deletedClipboardMarks = ClipboardDeletedMarks(capacity = 64)
    private var lastObservedClipTimestamp = 0L
    private var lastClipboardMediaFingerprint: String? = null
    private data class ClipboardMedia(
        val id: String,
        val file: File,
        val mime: String,
        val name: String,
        val size: Long,
        val width: Int,
        val height: Int,
        val ts: Long,
        val thumb: Bitmap?,
        val sourceFingerprint: String? = null,
    )
    private val clipboardMedia = mutableListOf<ClipboardMedia>()
    private val pendingClipboardQueue = PendingClipboardQueue<StoredClipboardItem>(capacity = 200)
    private val pendingClipboardMediaLock = Any()
    private val pendingClipboardMedia = mutableMapOf<String, ClipboardMedia>()
    private val lastSeenClipboardMediaFingerprints = mutableSetOf<String>()
    private data class ClipboardMediaSnapshot(val uri: String, val timestamp: Long)
    private var lastSeenClipboardMedia: ClipboardMediaSnapshot? = null
    @Volatile private var clipboardMediaGeneration = 0L
    private val clipboardMediaFileLock = Any()
    private val clipboardMediaStreams = mutableMapOf<String, InputStream>()
    private val clipboardMediaReservedBytes = mutableMapOf<String, Long>()
    private data class ClipboardSnapshot(val text: String, val timestamp: Long)
    private var lastOfferedClip: ClipboardSuggestionOffer? = null
    private var lastCapturedTextOffer: ClipboardSuggestionOffer? = null
    private val consumedClipboardOffers = LinkedHashSet<Pair<String, Long>>()
    private val clipboardListener = ClipboardManager.OnPrimaryClipChangedListener {
        if (serviceDestroyed || !clipboardConfigLoaded) return@OnPrimaryClipChangedListener
        if (!canReadClipboardForRecording(ClipboardCaptureSource.CLIP_CHANGED)) {
            if (clipboardActiveSensitiveField && baseKeyboardConfig?.clipboardHideSensitive != false) {
                suppressSensitiveClipboardCapture()
            }
            return@OnPrimaryClipChangedListener
        }
        handleClipData(source = ClipboardCaptureSource.CLIP_CHANGED, suggestIfVisible = inputViewShown)
    }
    private var clipboardManager: ClipboardManager? = null
    private var keyboardView: KeytaoKeyboardView? = null
    private var keyboardHost: KeytaoKeyboardHost? = null
    private val floatingTouchableRegion = Region()
    private val keyboardHostLocation = IntArray(2)
    private val keyboardLayoutStateStore by lazy { KeytaoKeyboardLayoutStateStore(applicationContext) }
    private var baseKeyboardConfig: KeytaoAndroidImeConfig? = null
    private var clipboardConfigLoaded = false
    private val clipboardActiveSensitiveField: Boolean
        get() = (inputViewShown || inputStarted) && !privacyMode.allowsClipboard
    private val clipboardHistoryVisible: Boolean
        get() = clipboardConfigLoaded && shouldShowClipboardHistory(
            hideSensitive = baseKeyboardConfig?.clipboardHideSensitive ?: true,
            sensitiveField = clipboardActiveSensitiveField,
        )
    private val clipboardRecordingAllowed: Boolean
        get() = clipboardConfigLoaded && clipboardCaptureAllowed && shouldRecordClipboard(
            historyEnabled = baseKeyboardConfig?.clipboardHistoryEnabled ?: true,
            hideSensitive = baseKeyboardConfig?.clipboardHideSensitive ?: true,
            sensitiveField = clipboardActiveSensitiveField,
        )
    private val clipboardSuggestionAllowed: Boolean
        get() = clipboardConfigLoaded && clipboardCaptureAllowed && shouldSuggestClipboard(
            historyEnabled = baseKeyboardConfig?.clipboardHistoryEnabled ?: true,
            suggestionEnabled = baseKeyboardConfig?.clipboardSuggestionEnabled ?: true,
            hideSensitive = baseKeyboardConfig?.clipboardHideSensitive ?: true,
            sensitiveField = clipboardActiveSensitiveField,
        )
    private val clipboardCaptureAllowed: Boolean
        get() = !clipboardCaptureSuppressed || baseKeyboardConfig?.clipboardHideSensitive == false
    private var keyboardLayoutState = KeyboardLayoutState(
        mode = KeyboardLayoutMode.FULL,
        floatingScale = 1f,
    )
    private var presentationIsLandscape = false
    private var currentState = KeytaoImeState.empty()
    private var bypassAsciiActive = false
    private var asciiModeBeforeBypass = false
    private var englishSchemaId: String? = null
    private var currentRimeSchemaId: String? = null
    private var lastChineseSchemaId: String? = null
    private var chineseSwitchSnapshot: Map<String, Boolean> = emptyMap()

    /**
     * Where the editor put our composing region, in absolute UTF-16 offsets, or
     * -1 while we do not know. Seeded by `onUpdateSelection`, which is the only
     * place the framework reports it, and carried forward across the commits we
     * make ourselves.
     */
    private var composingRegionStart = -1
    private val hostComposingTracker = KeytaoHostComposingTracker()
    private var lastImeConfigSignature: String? = null
    private var composing = false
        set(value) {
            field = value
            // The tracked region only describes a live composition; keeping it
            // past the end of one would aim setSelection at stale offsets.
            if (!value) composingRegionStart = -1
        }
    private var preeditPresentation = PreeditPresentation.FLOATING_LABEL
    private data class EditorIdentity(
        val packageName: String?,
        val fieldId: Int,
        val inputType: Int,
        val imeOptions: Int,
        val hintText: String?,
    )
    private var lastEditorIdentity: EditorIdentity? = null
    private var keptFloatingRestart = false
    private var selectionModeLocked = false
    private var selectionModeActive = false
        set(value) {
            field = value
            if (!value) selectionModeLocked = false
            keyboardView?.updateSelectionMode(value)
        }
    private var hasKnownCursor = false
    private var knownSelectionEnd = -1
    private var emojiSearchQuery: String? = null
    private val searchLanguageSession = KeytaoSearchLanguageSession()
    private var searchMutatedEngineMode = false
    private var searchSavedEngineAsciiMode = false
    private var searchSavedSchemaId: String? = null
    private var searchMaxContentHeightDp = 420f
    private var quickAddPopup: KeytaoQuickAddPopup? = null
    private val pendingWordCardQueue = PendingWordCardQueue<EditorIdentity>()
    private var cursorLineTopInWindow: Int? = null
    private var cursorLineBottomInWindow: Int? = null
    private var cursorMonitorActive = false
    private val cursorAnchorPoints = FloatArray(4)
    private var pendingModifierTap: KeyEvent? = null
    private var inputAvailable = false
    // Readiness is probed on a background thread, so the first frames of the
    // keyboard must say "still starting up" rather than accuse the user of not
    // having installed a schema.
    private var unavailableMessage = preparingMessage
    private val backspaceRestoreStack = mutableListOf<String>()
    private enum class EditUndoKind { INSERT, DELETE_BACKWARD, DELETE_FORWARD }
    private data class EditUndoEntry(val kind: EditUndoKind, val text: String)
    private val editUndoStack = mutableListOf<EditUndoEntry>()
    private val editRedoStack = mutableListOf<EditUndoEntry>()
    private data class HostBackspaceSnapshot(val selectionStart: Int, val beforeCursor: String)
    private var pendingHostBackspace: HostBackspaceSnapshot? = null
    private var outstandingHostBackspaces = 0
    private var hostBackspaceGeneration = 0L
    private var backspaceGestureRestoreStart = 0
    private data class BackspaceSelectionSession(
        val anchor: Int,
        val beforeUnits: List<String>,
        var selectedText: String = "",
        var selectionApplied: Boolean = false,
    )
    private var backspaceSelectionSession: BackspaceSelectionSession? = null
    private val recentCommittedUnits = mutableListOf<String>()
    private val doubleSpacePeriodTracker = DoubleSpacePeriodTracker()
    private var lastCommittedText: String? = null
    private var restoreAllOnNextDirectionalRestore = false
    @Volatile private var privacyMode = InputPrivacyMode()
    private var inputStarted = false
    @Volatile private var directInputEditor = false
    @Volatile private var currentEditorInputType = InputType.TYPE_NULL
    private var memoryReminderTimerRunnable: Runnable? = null
    private val memoryReminderController by lazy {
        KeytaoMemoryReminderController(
            scheduleOneSecondTimer = { delayMs, action ->
                memoryReminderTimerRunnable?.let(mainHandler::removeCallbacks)
                val runnable = Runnable {
                    memoryReminderTimerRunnable = null
                    action()
                }
                memoryReminderTimerRunnable = runnable
                mainHandler.postDelayed(runnable, delayMs)
            },
            cancelOneSecondTimer = {
                memoryReminderTimerRunnable?.let(mainHandler::removeCallbacks)
                memoryReminderTimerRunnable = null
            },
            onDisplayChanged = { step ->
                keyboardView?.updateMemoryReminder(step)
            },
            onCommitShown = { step ->
                if (::engine.isInitialized) {
                    engine.runInBackground { engine.markMemoryReminderShown(step) }
                }
            },
            onOpenLogin = {
                openAppPage("ai-subscribe", "AUTH_REQUIRED")
            },
        )
    }
    private var clipboardListenerRegistered = false
    private var availabilityRefreshPending = false
    private var lastReadiness: Readiness? = null
    private var presentationLoadedWithoutRoot = false
    private var inputViewShown = false
    private var windowHidden = false
    private var candidateStripOnly = false
    private var configuredKeyboard = Configuration.KEYBOARD_UNDEFINED
    private var configuredHardKeyboardHidden = Configuration.HARDKEYBOARDHIDDEN_UNDEFINED
    private var navigationResetOnShow = true
    private var configurationChanging = false
    private var creatingInputView = false
    private var windowHiddenDuringConfigChange = false
    private var panelBackDownConsumed = false
    private var handwritingFullScreenActive = false
    private val handwritingFullScreenExit = HandwritingFullScreenExitCoordinator()
    private var handwritingPresentationRestoreNeeded = false
    private var handwritingScreenOff = false
    private var syncingHandwritingFullScreen = false
    private var handwritingScreenOffReceiver: BroadcastReceiver? = null
    private var handwritingBackInvokedCallback: Any? = null
    private val handwritingOverlayListener = object : KeytaoHandwritingOverlayView.Listener {
        override fun onOverlayStrokeDown(x: Float, y: Float, areaWidth: Float, areaHeight: Float): Boolean {
            val ctrl = if (handwritingControllerDelegate.isInitialized()) handwritingController else null
            if (handwritingFullScreenExit.isClosing(ctrl)) return false
            memoryReminderController.onKeyPressed()
            onUserInteraction()
            return handwritingController.onStrokeDown(x, y)
        }

        override fun onOverlayStrokeUp() {
            handwritingController.onStrokeUp()
        }

        override fun onOverlayStrokeCancel() {
            handwritingController.onStrokeCancel()
        }

        override fun onOverlayAreaSizeChanged(width: Int, height: Int) {
            if (handwritingControllerDelegate.isInitialized()) {
                handwritingController.onFieldChanged()
            }
        }
    }
    @Volatile private var serviceDestroyed = false
    private var deploymentInputGeneration = 0L
    private var deploymentKeyScheduled = false
    private var runningDeferredDeploymentKey = false
    private val deferredDeploymentKeys = ArrayDeque<() -> Unit>()
    private var readinessRetryCount = 0
    private var readinessRetryDelayMs = 500L
    private var pendingDeploymentHint: String? = null
    private var schemeProgressShown = false
    private var lastReloadStampSignature: String? = null
    private var lastHardwareStampCheckMs = -1_000L
    private var reloadStampObserver: FileObserver? = null
    private var reloadStampObservedDir: String? = null
    private var reloadStampRefreshPending = false
    private var presentedTheme: KeytaoImeTheme? = null
    private var lastNavBarTheme: KeytaoImeTheme? = null
    private var voiceAvailabilityRefreshPending = false
    private var voiceAvailabilityRefreshQueued = false
    @Volatile private var cachedVoicePermanentlyDenied = false
    private val readinessRetry = Runnable {
        scheduleAvailabilityRefresh(pollReloadStamp = true)
    }
    private var editorUpdatePending = false
    @Volatile private var editorUpdateGeneration = 0L
    private var rimeOptionsGeneration = 0L
    private var systemBottomInsetDp = -1
    private var navigationBottomInsetDp = -1
    private val graphemeIterator: BreakIterator by lazy {
        BreakIterator.getCharacterInstance(Locale.ROOT)
    }
    private val hostInputGate = KeytaoHostInputGate(
        isSearchActive = { emojiSearchQuery != null },
        // The view is told by the caller once it also has the new engine state. Before that
        // its first candidate is the word just committed, and "笑" would be searched as "笑笑".
        onSearchAppend = { text -> emojiSearchQuery = emojiSearchQuery.orEmpty() + text },
        onSearchDeleteBefore = { deleteCodePoints, replaceOriginal ->
            emojiSearchQuery = KeytaoHostInputGate.applyDeleteBeforeToQuery(
                query = emojiSearchQuery.orEmpty(),
                deleteCodePoints = deleteCodePoints,
                replaceOriginal = replaceOriginal,
            )
        },
        isWordCardActive = { isWordCardVisible() },
        onWordCardAppend = { text -> quickAddPopup?.appendText(text) },
        onWordCardDeleteBefore = { deleteCodePoints, replaceOriginal ->
            quickAddPopup?.deleteBefore(deleteCodePoints, replaceOriginal)
        },
    )

    override fun onCreate() {
        createdAtMs = SystemClock.elapsedRealtime()
        super.onCreate()
        refreshVoiceRecognitionAvailability()
        configuredKeyboard = resources.configuration.keyboard
        configuredHardKeyboardHidden = resources.configuration.hardKeyboardHidden
        KeytaoRuntimeLog.event("lifecycle", "ime_create")
        KeytaoThemeResolver.configureImeFontCache {
            mainHandler.post {
                if (serviceDestroyed) return@post
                KeytaoThemeResolver.invalidate()
                val refreshed = resolvePresentationTheme()
                if (keyboardView?.hasTheme(refreshed) != true) {
                    updatePresentedTheme(refreshed)
                }
            }
        }
        engine = KeytaoImeEngine(applicationContext)
        engine.onPredictionChanged = {
            if (canUseCloudBar()) {
                val state = engine.state()
                // This notification only changes suggestions or loading state. The key path owns the editor.
                if (state != currentState && (
                    state.cloudCandidates.isNotEmpty() || currentState.cloudCandidates.isNotEmpty() ||
                        state.predictionLoading != currentState.predictionLoading ||
                        state.predictionSource != currentState.predictionSource
                    )
                ) {
                    currentState = state
                    keyboardView?.updateState(state, isAsyncPredictionUpdate = true)
                }
            }
        }
        engine.onReloadStarted = {
            val generation = editorUpdateGeneration
            val completed: (Long) -> Unit = { session ->
                mainHandler.post {
                    if (!serviceDestroyed && generation == editorUpdateGeneration && !editorUpdatePending) {
                        engine.drainPendingState(session)?.let(::applyState)
                        applyAvailability()
                    }
                }
            }
            completed
        }
        clipboardManager = getSystemService(ClipboardManager::class.java)
        restoreClipboardHistory()
        scheduleAvailabilityRefresh()
    }

    override fun onDestroy() {
        releaseHardwareChordKeys()
        keyboardView?.clearActiveKeyTouches()
        keyboardView?.trimCachesWhileHidden()
        keyboardView?.releaseKeySoundPlayer()
        releaseClipboardMediaThumbnails()
        resetDeploymentInput()
        leaveVoiceInput()
        ink.rea.keytao_app.speech.KeytaoSpeechConnection.unbindSharedIfCreated()
        discardPendingHostBackspace(resetOutstanding = true)
        serviceDestroyed = true
        KeytaoThemeResolver.clearImeFontCacheCallback()
        inputViewShown = false
        inputStarted = false
        pendingWordCardQueue.clear()
        dismissQuickAddPopup()
        stopCursorAnchorMonitoring()
        stopReloadStampObserver()
        cancelVoiceNoSpeechTimeout()
        memoryReminderController.onKeyboardHidden()
        mainHandler.removeCallbacksAndMessages(null)
        editorUpdateGeneration++
        rimeOptionsGeneration++
        unregisterClipboardListener()
        cancelClipboardCaptures()
        clearPendingClipboardQueue()
        if (::engine.isInitialized) {
            engine.close()
        }
        if (handwritingControllerDelegate.isInitialized()) {
            handwritingController.destroy()
        }
        syncHandwritingFullScreenState(reapplyPresentation = false, forceExit = true)
        unregisterHandwritingFullScreenGuards()
        closeAiPanel()
        aiExecutor.shutdownNow()
        codeSuggestDispatcher.shutdown()
        candidateExecutor.shutdownNow()
        ioExecutor.shutdownNow()
        if (handwritingDownloadExecutorDelegate.isInitialized()) {
            handwritingDownloadExecutor.shutdownNow()
        }
        clipboardExecutor.shutdown()
        runCatching { clipboardExecutor.awaitTermination(250, TimeUnit.MILLISECONDS) }
        super.onDestroy()
        KeytaoRuntimeLog.flush(200)
    }

    override fun onCreateInputView(): View {
        val started = System.nanoTime()
        onEvaluateInputViewShown()
        window?.window?.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
        val host = KeytaoKeyboardHost(this)
        host.listener = object : KeytaoKeyboardHost.Listener {
            override fun onLayoutStateChanged(state: KeyboardLayoutState, finished: Boolean) {
                handleKeyboardLayoutStateChanged(state, finished)
            }

            override fun onSystemBottomInsetChanged(insetPx: Int, navigationInsetPx: Int) {
                handleSystemBottomInsetChanged(insetPx, navigationInsetPx)
            }

            override fun onHostSizeChanged(widthPx: Int, heightPx: Int) {
                syncHandwritingFullScreenState()
            }
        }
        val (initialTheme, initialConfig) = withSingleStorageCheckForOpening {
            markPresentationLoad()
            resolvePresentationTheme() to loadPresentationConfig()
        }
        val view = KeytaoKeyboardView(this, initialConfig = initialConfig, initialTheme = initialTheme)
        view.candidateStripOnly = candidateStripOnly
        view.listener = this
        view.voiceBarView = host.voiceBarView
        host.voiceBarView.listener = object : KeytaoVoiceBarView.Listener {
            override fun onCancelRequested() = onUserInteraction()
            override fun onStopRequested() = onVoiceInputStopRequested()
        }
        engine.onSchemaLogoChanged = {
            mainHandler.post { keyboardView?.updateSchemaLogo(engine.schemaLogo) }
        }
        view.updateSchemaLogo(engine.schemaLogo)
        host.addView(
            view,
            0,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        presentedTheme = initialTheme
        view.updateTheme(initialTheme)
        applyNavigationBarAppearance(initialTheme)
        view.setCloudSuggestionsAllowed(canUseCloudBar())
        view.updateState(currentState)
        view.updateSelectionMode(selectionModeActive)
        view.updateEmojiHistoryLearningAllowed(privacyMode.allowsLearning)
        view.updateTextRecallAllowed(privacyMode.allowsTextRecall)
        val previousKeyboardView = keyboardView
        previousKeyboardView?.clearHandwritingStrokes()
        syncHandwritingFullScreenState(reapplyPresentation = false, forceExit = true)
        keyboardHost = host
        keyboardView = view
        applyFullHeightImeWindow(host)
        creatingInputView = true
        try {
            applyKeyboardPresentation(initialConfig, resolvedTheme = initialTheme)
        } finally {
            creatingInputView = false
        }
        if (handwritingControllerDelegate.isInitialized() || view.hasHandwritingLayout()) {
            handwritingController.onViewRecreated(isHandwritingWritingSurfaceVisible())
        }
        syncHandwritingFullScreenState()
        applySearchLifecycleAction(
            KeytaoUnifiedSearchLifecycle.onCreateInputView(emojiSearchQuery != null),
            targetView = view,
        )
        view.updateInputMethodSwitching(canOfferNextInputMethod())
        applyAvailability()
        refreshVoiceInput()
        refreshVoiceRecognitionAvailability()
        KeytaoRuntimeLog.event("lifecycle", "ime_create_input_view", KeytaoRuntimeLog.elapsedMs(started))
        return host
    }

    override fun setInputView(view: View) {
        super.setInputView(view)
        // InputMethodService attaches the input view with WRAP_CONTENT layout params.
        applyFullHeightImeWindow(view)
    }

    /**
     * Keeps the transparent IME window full height so onComputeInsets reports a
     * non-zero keyboard top inset instead of zero, allowing system floating-window
     * avoidance (such as Huawei Multi-Window) to lift windows above the keyboard.
     */
    private fun applyFullHeightImeWindow(host: View? = keyboardHost) {
        val matchParent = ViewGroup.LayoutParams.MATCH_PARENT
        val dialogWindow = window?.window ?: return
        val attrs = dialogWindow.attributes
        if (attrs.width != matchParent || attrs.height != matchParent) {
            dialogWindow.setLayout(matchParent, matchParent)
        }
        val target = host ?: return
        ensureMatchParent(target)
        // InputMethodService's inputArea FrameLayout defaults to wrap_content;
        // aligning it to MATCH_PARENT keeps the full-height chain consistent across OEMs.
        (target.parent as? View)?.let(::ensureMatchParent)
    }

    private fun ensureMatchParent(view: View) {
        val matchParent = ViewGroup.LayoutParams.MATCH_PARENT
        val params = view.layoutParams ?: return
        if (params.width != matchParent || params.height != matchParent) {
            params.width = matchParent
            params.height = matchParent
            view.layoutParams = params
        }
    }

    override fun onComputeInsets(outInsets: Insets) {
        super.onComputeInsets(outInsets)
        if (!isInputViewShown || isExtractViewShown) return
        val host = keyboardHost ?: return
        val mode = presentedKeyboardLayoutMode()
        val overlayVisible = isInputViewShown &&
            !isExtractViewShown &&
            !windowHidden &&
            handwritingFullScreenActive &&
            host.isHandwritingOverlayVisible
        host.getLocationInWindow(keyboardHostLocation)
        val plan = resolveImeWindowInsets(
            mode = mode,
            hostWidth = host.width,
            hostHeight = host.height,
            hasLaidOutKeyboard = host.hasLaidOutKeyboard,
            keyboardTop = host.effectiveKeyboardTop,
            hostWindowY = keyboardHostLocation[1],
            decorHeight = window?.window?.decorView?.height ?: 0,
            handwritingOverlayVisible = overlayVisible,
        )
        if (plan.useEmptyTouchableRegion) {
            if (plan.requestInsetsAfterLayout) host.requestInsetsAfterLayout()
            outInsets.contentTopInsets = plan.contentTopInsets
            outInsets.visibleTopInsets = plan.visibleTopInsets
            outInsets.touchableInsets = Insets.TOUCHABLE_INSETS_REGION
            outInsets.touchableRegion.setEmpty()
            return
        }
        if (plan.useFullWindowTouchableRegion) {
            floatingTouchableRegion.set(0, 0, host.width, host.height)
        } else if (mode == KeyboardLayoutMode.FULL) {
            floatingTouchableRegion.set(0, host.effectiveKeyboardTop, host.width, host.height)
        } else if (!host.populateFloatingTouchableRegion(floatingTouchableRegion)) {
            host.requestInsetsAfterLayout()
            floatingTouchableRegion.setEmpty()
        }

        host.unionCloudTouchableRegion(floatingTouchableRegion)
        floatingTouchableRegion.translate(keyboardHostLocation[0], keyboardHostLocation[1])

        outInsets.contentTopInsets = plan.contentTopInsets
        outInsets.visibleTopInsets = plan.visibleTopInsets
        outInsets.touchableInsets = Insets.TOUCHABLE_INSETS_REGION
        outInsets.touchableRegion.set(floatingTouchableRegion)
    }

    override fun onStartInput(attribute: EditorInfo?, restarting: Boolean) {
        releasingPreviousInput = true
        try {
            releaseHardwareChordKeys()
            // Drain the old chord before clearing Rime, preserving ordinary rollover on host restarts.
            if (restarting) keyboardView?.releaseChordTouches() else keyboardView?.clearActiveKeyTouches()
        } finally {
            releasingPreviousInput = false
        }
        resetDeploymentInput()
        val voiceFinishedConnection = leaveVoiceInput()
        refreshVoiceRecognitionAvailability()
        val started = System.nanoTime()
        super.onStartInput(attribute, restarting)
        inputStarted = true
        onEvaluateInputViewShown()
        pendingModifierTap = null
        if (restarting && configurationChanging) {
            keptFloatingRestart = false
            pendingWordCardQueue.clear()
            dismissQuickAddPopup()
            applyEditorInfo(attribute, reloadIfNeeded = true)
            logStartInput("input", attribute, restarting, started)
            return
        }
        val nextIdentity = editorIdentity(attribute)
        val initialSelStart = attribute?.initialSelStart ?: -1
        val initialSelEnd = attribute?.initialSelEnd ?: -1
        val hasFloatingPreedit = !composing &&
            preeditPresentation == PreeditPresentation.FLOATING_LABEL &&
            !editorUpdatePending &&
            inputAvailable &&
            currentState.hasComposition &&
            !currentState.isPackageSwitcher &&
            emojiSearchQuery == null &&
            quickAddPopup?.isShowing != true
        if (KeytaoEditorPolicy.shouldKeepFloatingCompositionOnRestart(
                restarting = restarting,
                hasFloatingPreedit = hasFloatingPreedit,
                sameEditor = nextIdentity == lastEditorIdentity,
                inputViewShown = inputViewShown,
            )
        ) {
            keptFloatingRestart = true
            if (initialSelStart >= 0 && initialSelEnd >= 0) {
                hasKnownCursor = true
                aiSelectionStart = initialSelStart
                knownSelectionEnd = initialSelEnd
            }
            syncFloatingCodeView()
            logStartInput("input", attribute, restarting, started)
            return
        }
        keptFloatingRestart = false
        lastEditorIdentity = nextIdentity
        handwritingController.onFieldChanged()
        pendingWordCardQueue.clear()
        dismissQuickAddPopup()
        stopCursorAnchorMonitoring()
        discardPendingHostBackspace(resetOutstanding = true)
        hostComposingTracker.reset(initialSelStart, initialSelEnd)
        preeditPresentation = defaultPreeditPresentation()
        hasKnownCursor = initialSelStart >= 0 && initialSelEnd >= 0
        closeAiPanel()
        aiSelectionStart = initialSelStart
        knownSelectionEnd = initialSelEnd
        onEmojiSearchRequested(false)
        backspaceSelectionSession = null
        // doStartInput() skips doFinishInput() when restarting, so a hardware
        // session can still hold a composing region from the previous round.
        if (composing && restarting && voiceFinishedConnection !== currentInputConnection) {
            currentInputConnection?.commitText("", 1)
        }
        // Hardware keyboards can start an editor without showing an input view.
        // They need the same deployment/reload check as the soft keyboard path.
        currentState = KeytaoImeState.empty(asciiMode = currentState.asciiMode)
        composing = false
        applyEditorInfo(attribute, clearComposition = true, reloadIfNeeded = true)
        if (!restarting && !configurationChanging) {
            keyboardView?.resetNavigation()
            navigationResetOnShow = true
        }
        if (!configurationChanging && (!restarting || navigationResetOnShow)) {
            selectionModeActive = false
        }
        backspaceRestoreStack.clear()
        editUndoStack.clear()
        editRedoStack.clear()
        restoreAllOnNextDirectionalRestore = false
        recentCommittedUnits.clear()
        doubleSpacePeriodTracker.reset()
        // Some apps restart the same field after every commit.
        if (!restarting) lastCommittedText = null
        keyboardView?.updateState(currentState)
        syncHandwritingFullScreenState()
        syncFloatingCodeView()
        refreshVoiceInput()
        updateReloadStampObserver()
        scheduleAvailabilityRefresh()
        logStartInput("input", attribute, restarting, started)
    }

    private fun editorIdentity(info: EditorInfo?) = EditorIdentity(
        packageName = info?.packageName,
        fieldId = info?.fieldId ?: 0,
        inputType = info?.inputType ?: InputType.TYPE_NULL,
        imeOptions = info?.imeOptions ?: EditorInfo.IME_ACTION_NONE,
        hintText = info?.hintText?.toString(),
    )

    override fun onStartInputView(info: EditorInfo?, restarting: Boolean) {
        if (voiceInput.state != KeytaoVoiceInput.State.IDLE) leaveVoiceInput()
        val started = System.nanoTime()
        super.onStartInputView(info, restarting)
        applyFullHeightImeWindow()
        onEvaluateInputViewShown()
        val keptRestart = keptFloatingRestart &&
            restarting &&
            inputViewShown &&
            !configurationChanging &&
            editorIdentity(info) == lastEditorIdentity
        keptFloatingRestart = false
        inputViewShown = true
        windowHidden = false
        handwritingScreenOff = false
        if (keptRestart) {
            migrateOpenCompositionPresentation(defaultPreeditPresentation())
            keyboardView?.updateState(currentState)
            syncFloatingCodeView()
            logStartInput("input_view", info, restarting, started)
            return
        }
        migrateOpenCompositionPresentation(defaultPreeditPresentation())
        windowHiddenDuringConfigChange = false
        readinessRetryCount = 0
        readinessRetryDelayMs = 500L
        mainHandler.removeCallbacks(readinessRetry)
        keyboardView?.beginRenderSession()
        memoryReminderController.onOpeningStarted()
        applyEditorInfo(info, reloadIfNeeded = true)
        val resetNavigationForShow = !configurationChanging && (navigationResetOnShow || !restarting)
        applySearchLifecycleAction(
            KeytaoUnifiedSearchLifecycle.onStartInputView(
                searchActive = emojiSearchQuery != null,
                resetNavigationForShow = resetNavigationForShow,
            ),
        )
        if (resetNavigationForShow) {
            keyboardView?.resetNavigation()
            selectionModeActive = false
            navigationResetOnShow = false
        }
        if (!KeytaoAndroidPaths.isUserRootResolved() ||
            lastReadiness == Readiness.PERMISSION_MISSING ||
            lastReadiness == Readiness.STORAGE_NOT_READY
        ) {
            KeytaoAndroidPaths.retryResolution()
        }
        val viewField = editorIdentity(info)
        lastEditorIdentity = viewField
        pendingWordCardQueue.onFieldChanged(viewField)
        dismissQuickAddPopup()
        stopCursorAnchorMonitoring()
        withSingleStorageCheckForOpening {
            val theme = resolvePresentationTheme()
            presentedTheme = theme
            keyboardView?.updateTheme(theme)
            applyNavigationBarAppearance(theme)
            applyKeyboardPresentation(loadPresentationConfig(), resolvedTheme = theme)
        }
        keyboardView?.warmUpKeySoundPlayerDeferred()
        syncClipboardListener()
        rememberCurrentClipboard(suggest = false)
        if (resetNavigationForShow) offerCurrentClipboardSuggestionOnShow()
        keyboardView?.updateInputMethodSwitching(canOfferNextInputMethod())
        applyAvailability()
        keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
        keyboardView?.updateState(currentState)
        syncFloatingCodeView()
        refreshVoiceInput()
        refreshVoiceRecognitionAvailability()
        keyboardView?.syncHandwritingPadOnShow()
        syncHandwritingFullScreenState()
        if (handwritingControllerDelegate.isInitialized() || keyboardView?.hasHandwritingLayout() == true) {
            handwritingController.onKeyboardShownWithPad(isHandwritingWritingSurfaceVisible())
        }
        if (!configurationChanging) scheduleAvailabilityRefresh()
        drainPendingWordCardPlan()
        if (!configurationChanging && isInputViewShown) {
            keyboardView?.post { scheduleMemoryReminderCheck() }
        }
        logStartInput("input_view", info, restarting, started)
        logMemorySnapshot("start_input_view")
        if (!startupLatencyLogged) {
            startupLatencyLogged = true
            KeytaoRuntimeLog.event("lifecycle", "startup_latency", (SystemClock.elapsedRealtime() - createdAtMs).toDouble())
        }
    }

    override fun onFinishInputView(finishingInput: Boolean) {
        closeAiPanel()
        releaseHardwareChordKeys()
        memoryReminderController.onKeyboardHidden()
        keyboardView?.clearActiveKeyTouches()
        keyboardView?.onKeyboardHidden()
        val started = System.nanoTime()
        discardPendingHostBackspace(resetOutstanding = true)
        keptFloatingRestart = false
        inputViewShown = false
        keyboardView?.setCloudSuggestionsAllowed(false)
        keyboardHost?.floatingCodeView?.updateCode("", null)
        if (!configurationChanging) dropFloatingCompositionIfOpen()
        applySearchLifecycleAction(
            KeytaoUnifiedSearchLifecycle.onFinishInputView(
                searchActive = emojiSearchQuery != null,
                configurationChanging = configurationChanging,
            ),
        )
        if (finishingInput) pendingWordCardQueue.clear()
        dismissQuickAddPopup()
        stopCursorAnchorMonitoring()
        if (!configurationChanging) navigationResetOnShow = true
        leaveVoiceInput()
        mainHandler.removeCallbacks(readinessRetry)
        if (!configurationChanging) {
            handwritingController.onKeyboardHidden()
            keyboardView?.clearRecentClipboardSuggestion()
            keyboardView?.resetClipboardClearConfirmation()
        }
        syncHandwritingFullScreenState(reapplyPresentation = false, forceExit = true)
        super.onFinishInputView(finishingInput)
        flushSessionHistograms()
        logMemorySnapshot("finish_input_view")
        KeytaoRuntimeLog.event("lifecycle", "ime_finish_input", KeytaoRuntimeLog.elapsedMs(started)) {
            put("phase", "input_view")
            put("finishing_input", finishingInput)
        }
        updateReloadStampObserver()
        if (!finishingInput) scheduleReadinessRetry()
    }

    override fun onWindowShown() {
        val started = System.nanoTime()
        super.onWindowShown()
        windowHiddenDuringConfigChange = false
        windowHidden = false
        handwritingScreenOff = false
        keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
        if (::engine.isInitialized) engine.runInBackground { engine.syncInputHabits() }
        keyboardView?.post { scheduleMemoryReminderCheck() }
        keyboardView?.syncHandwritingPadOnShow()
        syncHandwritingFullScreenState()
        if (handwritingControllerDelegate.isInitialized() || keyboardView?.hasHandwritingLayout() == true) {
            handwritingController.onKeyboardShownWithPad(isHandwritingWritingSurfaceVisible())
        }
        applyFullHeightImeWindow()
        val theme = presentedTheme ?: resolvePresentationTheme().also { presentedTheme = it }
        applyNavigationBarAppearance(theme)
        drainPendingWordCardPlan()
        if (pendingWordCardQueue.hasPending()) {
            keyboardView?.post { drainPendingWordCardPlan() }
        }
        val mode = presentedKeyboardLayoutMode().name.lowercase(Locale.ROOT)
        val hostHeight = keyboardHost?.height ?: 0
        val keyboardTop = keyboardHost?.keyboardTop ?: 0
        val childHeight = keyboardView?.height ?: 0
        val diagnostics = keyboardView?.renderDiagnostics() ?: mapOf(
            "view_w" to 0,
            "view_h" to 0,
            "key_rects" to 0,
            "toolbar_rects" to 0,
            "layer" to "unknown",
            "schema_ready" to false,
            "panel_expanded" to false,
        )
        KeytaoRuntimeLog.event("lifecycle", "window_shown", KeytaoRuntimeLog.elapsedMs(started)) {
            put("mode", mode)
            put("host_h", hostHeight)
            put("kb_top", keyboardTop)
            put("child_h", childHeight)
            diagnostics.forEach { (key, value) -> put(key, value) }
        }
    }

    override fun onWindowHidden() {
        closeAiPanel()
        dismissQuickAddPopup()
        memoryReminderController.onKeyboardHidden()
        consumedKeyUps.clear()
        releaseHardwareChordKeys()
        windowHidden = true
        keyboardView?.setCloudSuggestionsAllowed(false)
        keyboardView?.clearActiveKeyTouches()
        keyboardView?.onKeyboardHidden()
        leaveVoiceInput()
        if (configurationChanging) {
            windowHiddenDuringConfigChange = true
        }
        applySearchLifecycleAction(
            KeytaoUnifiedSearchLifecycle.onWindowHidden(
                searchActive = emojiSearchQuery != null,
                configurationChanging = configurationChanging,
            ),
        )
        if (!configurationChanging) {
            navigationResetOnShow = true
            dropFloatingCompositionIfOpen()
            handwritingController.onKeyboardHidden()
        }
        syncHandwritingFullScreenState(reapplyPresentation = false, forceExit = true)
        keyboardHost?.floatingCodeView?.updateCode("", null)
        panelBackDownConsumed = false
        val started = System.nanoTime()
        discardPendingHostBackspace(resetOutstanding = true)
        super.onWindowHidden()
        KeytaoRuntimeLog.event("lifecycle", "window_hidden", KeytaoRuntimeLog.elapsedMs(started))
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (shouldUnloadHandwritingForTrimMemory(level) && handwritingControllerDelegate.isInitialized()) {
            handwritingController.onMemoryWarning()
        }
        releaseClipboardMediaThumbnails()
        keyboardView?.onTrimMemory(level)
        // Android dispatches TRIM_MEMORY_UI_HIDDEN (20) whenever the keyboard hides; releasing
        // SoundPool on every hide forces cold reload + 200-400ms first-key audio lag on reopen.
        // Only tear down the decoded SoundPool under real system memory pressure
        // (TRIM_MEMORY_RUNNING_CRITICAL = 15, TRIM_MEMORY_MODERATE = 60, TRIM_MEMORY_COMPLETE = 80).
        if (level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL ||
            level >= ComponentCallbacks2.TRIM_MEMORY_MODERATE
        ) {
            keyboardView?.trimKeySoundPlayer()
        }
        KeytaoRuntimeLog.event("memory", "mem_trim") { put("level", level) }
        logMemorySnapshot("trim_memory")
    }

    override fun onLowMemory() {
        super.onLowMemory()
        if (handwritingControllerDelegate.isInitialized()) {
            handwritingController.onMemoryWarning()
        }
        releaseClipboardMediaThumbnails()
        keyboardView?.onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_COMPLETE)
        keyboardView?.trimKeySoundPlayer()
        // Snapshots belong only to start/finish input view and onTrimMemory.
        KeytaoRuntimeLog.event("memory", "mem_low")
    }

    private fun logStartInput(phase: String, info: EditorInfo?, restarting: Boolean, started: Long) {
        val pkg = info?.packageName
        val secure = !privacyMode.allowsComposing
        val config = resources.configuration
        val keyboard = config.keyboard
        val hardKeyboardHidden = config.hardKeyboardHidden
        val showImeWithHardwareKeyboard = runCatching {
            Settings.Secure.getInt(contentResolver, "show_ime_with_hard_keyboard", 0)
        }.getOrDefault(-1)
        val stripOnly = candidateStripOnly
        val readiness = lastReadiness?.name ?: "unknown"
        val available = inputAvailable
        KeytaoRuntimeLog.event("lifecycle", "ime_start_input", KeytaoRuntimeLog.elapsedMs(started)) {
            put("phase", phase)
            pkg?.let { put("pkg", it) }
            put("restarting", restarting)
            put("secure", secure)
            put("kb", keyboard)
            put("hkh", hardKeyboardHidden)
            put("show_ime_hw", showImeWithHardwareKeyboard)
            put("strip_only", stripOnly)
            put("readiness", readiness)
            put("input_available", available)
        }
    }

    private fun logMemorySnapshot(moment: String) {
        // Defer only scalar metadata when the native logger has not initialized yet.
        if (!KeytaoRuntimeLog.collecting) return
        // ActivityManager.getMemoryInfo crosses Binder to system_server; never block the UI thread.
        runCatching {
            ioExecutor.execute {
                KeytaoRuntimeLog.refreshEnabled()
                if (!KeytaoRuntimeLog.collecting) return@execute
                val nativeBytes = Debug.getNativeHeapAllocatedSize()
                val runtime = Runtime.getRuntime()
                val javaBytes = runtime.totalMemory() - runtime.freeMemory()
                val memory = ActivityManager.MemoryInfo()
                val manager = getSystemService(ActivityManager::class.java)
                val available = runCatching { manager?.getMemoryInfo(memory); manager != null }.getOrDefault(false)
                val availableBytes = memory.availMem
                val totalBytes = memory.totalMem
                val lowMemory = memory.lowMemory
                KeytaoRuntimeLog.event("memory", "snapshot") {
                    put("moment", moment)
                    put("native_heap_mb", nativeBytes / 1_048_576.0)
                    put("java_heap_mb", javaBytes / 1_048_576.0)
                    if (available) {
                        put("available_mb", availableBytes / 1_048_576.0)
                        put("total_mb", totalBytes / 1_048_576.0)
                        put("low_memory", lowMemory)
                    }
                }
            }
        }
    }

    private fun flushSessionHistograms() {
        inputCounts.drain()
        applyStateDurations.drain("input", "apply_state")
        keyboardView?.flushRuntimeHistograms()
        if (::engine.isInitialized) {
            // The histogram has its own short lock; this never takes the engine monitor.
            engine.flushRuntimeHistograms()
            if (engine.nativeReady) {
                runCatching { KeytaoNativeBridge.nativeLogDrainKeyStats() }
            }
        }
    }

    /**
     * Apply what the editor declared about itself: privacy contract first, then
     * the keyboard shape (layer and Enter label) it asked for.
     */
    private fun applyEditorInfo(
        info: EditorInfo?,
        clearComposition: Boolean = false,
        reloadIfNeeded: Boolean = false,
    ) {
        val inputType = info?.inputType ?: InputType.TYPE_NULL
        currentEditorInputType = inputType
        val imeOptions = info?.imeOptions ?: EditorInfo.IME_ACTION_NONE
        val nextPrivacy = KeytaoEditorPolicy.resolvePrivacyMode(inputType, imeOptions)
        val nextDirectInput = KeytaoEditorPolicy.isDirectInputEditor(inputType)
        val directInputChanged = nextDirectInput != directInputEditor
        directInputEditor = nextDirectInput
        if (nextPrivacy != privacyMode) {
            leaveVoiceInput()
            privacyMode = nextPrivacy
            suppressSensitiveClipboardCapture()
            refreshVoiceInput()
            if (!clipboardHistoryVisible) {
                cancelClipboardCaptures()
                if (inputViewShown) keyboardView?.clearRecentClipboardSuggestion()
            }
            if (inputViewShown) keyboardView?.refreshClipboardItems(clipboardEntries())
            if (!nextPrivacy.allowsTextRecall) {
                discardPendingHostBackspace()
                cancelBackspaceSelection()
                backspaceRestoreStack.clear()
                editUndoStack.clear()
                editRedoStack.clear()
                recentCommittedUnits.clear()
                lastCommittedText = null
                restoreAllOnNextDirectionalRestore = false
            }
        } else if (directInputChanged) {
            if (directInputEditor) leaveVoiceInput()
            refreshVoiceInput()
        }
        // Some hosts move to a password field without a new onStartInputView.
        if (!isNormalTextFieldForMemoryReminder(inputType, privacyMode)) {
            memoryReminderController.onCompetingStripAppeared()
        }
        val bypass = !privacyMode.allowsComposing || directInputEditor
        val targetAsciiMode = if (bypass && !bypassAsciiActive) {
            bypassAsciiActive = true
            asciiModeBeforeBypass = currentState.asciiMode
            true
        } else if (!bypass && bypassAsciiActive) {
            bypassAsciiActive = false
            asciiModeBeforeBypass
        } else {
            if (bypass) true else currentState.asciiMode
        }
        currentState = currentState.copy(asciiMode = targetAsciiMode)
        if (!configurationChanging) {
            scheduleEditorUpdate(nextPrivacy, targetAsciiMode, clearComposition, reloadIfNeeded)
        }
        val behavior = keyboardView?.currentConfig()?.enterKeyBehavior ?: EnterKeyBehaviors.SYSTEM
        keyboardView?.updateEditorPresentation(
            enterLabel = KeytaoEditorPolicy.resolveEnterLabel(
                inputType = inputType,
                imeOptions = imeOptions,
                actionLabel = info?.actionLabel,
                forceNewline = behavior == EnterKeyBehaviors.NEWLINE,
            ),
            requestedLayer = KeytaoEditorPolicy.resolveInitialLayer(inputType),
            forceEnglish = bypass,
        )
        keyboardView?.updateEmojiHistoryLearningAllowed(privacyMode.allowsLearning)
        keyboardView?.updateTextRecallAllowed(privacyMode.allowsTextRecall)
        keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
        Log.d(
            "KeytaoIme",
            "editor pkg=${currentInputEditorInfo?.packageName} " +
                "inputType=0x${inputType.toString(16)} " +
                "imeOptions=0x${imeOptions.toString(16)} " +
                "composing=${privacyMode.allowsComposing} " +
                "direct=$directInputEditor ready=$inputAvailable",
        )
    }

    private fun scheduleEditorUpdate(
        policy: InputPrivacyMode,
        targetAsciiMode: Boolean,
        clearComposition: Boolean,
        reloadIfNeeded: Boolean,
    ) {
        if (!::engine.isInitialized) return
        val generation = ++editorUpdateGeneration
        rimeOptionsGeneration++
        editorUpdatePending = true
        inputAvailable = false
        unavailableMessage = preparingMessage
        applyAvailability()
        // Show callbacks never take the engine monitor, even for no-op setters.
        // Keep input gated until the current editor's privacy policy is installed.
        engine.runInBackground {
            val result = runCatching {
                KeytaoEditorUpdate.run(
                    object : KeytaoEditorEngineUpdate {
                        override val ready: Boolean get() = engine.nativeReady
                        override fun reloadIfNeeded() { engine.reloadIfNeeded() }
                        override fun applyPolicy() { engine.setInputPolicy(policy) }
                        override fun clearComposition() { engine.clearComposition() }
                        override fun restoreMode() { engine.setAsciiMode(targetAsciiMode) }
                        override fun state() = engine.state()
                    },
                    reloadIfNeeded,
                    clearComposition,
                )
            }
            val state = result.getOrNull()
            val runtimeReady = engine.nativeReady
            mainHandler.post {
                if (generation != editorUpdateGeneration) return@post
                val readiness = if (!runtimeReady && lastReadiness == Readiness.READY) {
                    Readiness.NATIVE_UNAVAILABLE
                } else lastReadiness
                if (state?.hasComposition == true && !currentState.hasComposition) {
                    // The editor may move its caret while show work is pending.
                    // Clear the stale engine composition before releasing the gate.
                    scheduleEditorUpdate(policy, targetAsciiMode, clearComposition = true, reloadIfNeeded = false)
                    return@post
                }
                // A failed policy/mode update has not opened this editor for
                // input. A stale READY snapshot must not release its gate.
                // The next input/view lifecycle request retries the update.
                editorUpdatePending = result.isFailure
                readiness?.let(::applyReadiness)
                if (readiness != Readiness.ENGINE_DISABLED) {
                    state?.let {
                        currentState = it
                        composing = it.hasComposition && preeditPresentation == PreeditPresentation.EDITOR_COMPOSING
                        keyboardView?.updateState(it)
                        syncFloatingCodeView()
                    }
                }
                keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
            }
            if (result.isFailure) KeytaoRuntimeLog.event("error", "editor_update_failed")
        }
    }

    /**
     * The framework reports every caret move here, including the ones an app makes
     * behind our back. A composition that no longer covers the caret must be given
     * up, otherwise the next setComposingText rewrites text at the old position.
     */
    override fun onUpdateSelection(
        oldSelStart: Int,
        oldSelEnd: Int,
        newSelStart: Int,
        newSelEnd: Int,
        candidatesStart: Int,
        candidatesEnd: Int,
    ) {
        super.onUpdateSelection(
            oldSelStart,
            oldSelEnd,
            newSelStart,
            newSelEnd,
            candidatesStart,
            candidatesEnd,
        )
        reconcilePendingHostBackspace(
            oldSelStart, oldSelEnd, newSelStart, newSelEnd,
            hasComposition = composing || currentState.hasComposition ||
                candidatesStart >= 0 || candidatesEnd >= 0,
        )
        val selectionOutcome = if (emojiSearchQuery == null) {
            hostComposingTracker.onUpdateSelection(
                oldSelStart = oldSelStart,
                oldSelEnd = oldSelEnd,
                newSelStart = newSelStart,
                newSelEnd = newSelEnd,
                candidatesStart = candidatesStart,
                candidatesEnd = candidatesEnd,
                hostComposing = composing,
            )
        } else {
            HostSelectionUpdateOutcome.EXTERNAL
        }
        if (selectionOutcome == HostSelectionUpdateOutcome.OWN_STALE) {
            if (newSelStart >= 0 && newSelEnd >= 0) hasKnownCursor = true
            return
        }
        // A valid report makes buffer editing available for this input session.
        if (newSelStart >= 0 && newSelEnd >= 0) hasKnownCursor = true
        knownSelectionEnd = newSelEnd
        aiSelectionStart = newSelStart
        keyboardHost?.aiPanel?.editorChanged()
        if (emojiSearchQuery != null) return
        selectionModeActive = selectionModeLocked || newSelStart != newSelEnd
        composingRegionStart = when {
            candidatesStart >= 0 && candidatesEnd >= candidatesStart -> candidatesStart
            selectionOutcome == HostSelectionUpdateOutcome.OWN_CURRENT && composing -> hostComposingTracker.spanStart
            else -> -1
        }
        if (selectionOutcome == HostSelectionUpdateOutcome.EXTERNAL) {
            handwritingController.onExternalSelectionChanged()
        }
        if (composing && selectionOutcome == HostSelectionUpdateOutcome.EXTERNAL) {
            abandonCompositionAfterExternalEdit(newSelStart, newSelEnd, candidatesStart, candidatesEnd)
        }
    }

    private fun abandonCompositionAfterExternalEdit(
        newSelStart: Int = -1,
        newSelEnd: Int = -1,
        candidatesStart: Int = -1,
        candidatesEnd: Int = -1,
    ) {
        if (composing) {
            val connection = hostInputGate.hostConnection(currentInputConnection)
            val spanStart = if (candidatesStart >= 0 && candidatesEnd > candidatesStart) {
                candidatesStart
            } else {
                hostComposingTracker.spanStart
            }
            val spanEnd = if (candidatesStart >= 0 && candidatesEnd > candidatesStart) {
                candidatesEnd
            } else {
                hostComposingTracker.spanEnd
            }
            val adjStart = if (newSelStart >= 0 && newSelEnd >= 0) {
                KeytaoEditorPolicy.adjustOffsetAfterRemovingSpan(newSelStart, spanStart, spanEnd)
            } else -1
            val adjEnd = if (newSelStart >= 0 && newSelEnd >= 0) {
                KeytaoEditorPolicy.adjustOffsetAfterRemovingSpan(newSelEnd, spanStart, spanEnd)
            } else -1
            if (connection != null) {
                connection.beginBatchEdit()
                try {
                    // Collapse an active range selection before clearing when the editor omitted
                    // candidatesStart/End so commitText("", 1) can never delete user-selected text
                    // if the editor already removed the composing span.
                    if (candidatesStart < 0 && newSelStart >= 0 && newSelEnd >= 0 && newSelStart != newSelEnd) {
                        connection.setSelection(newSelStart, newSelStart)
                    }
                    connection.commitText("", 1)
                    if (newSelStart >= 0 && newSelEnd >= 0) {
                        if (spanStart >= 0 && spanEnd > spanStart) {
                            connection.setSelection(adjStart, adjEnd)
                        } else if (newSelStart != newSelEnd) {
                            connection.setSelection(newSelStart, newSelEnd)
                        }
                    }
                } finally {
                    connection.endBatchEdit()
                }
            }
            composing = false
            hostComposingTracker.reset(adjStart, adjEnd)
        }
        backspaceRestoreStack.clear()
        editUndoStack.clear()
        editRedoStack.clear()
        restoreAllOnNextDirectionalRestore = false
        recentCommittedUnits.clear()
        currentState = if (inputAvailable) {
            engine.clearComposition().withoutTransientCommit()
        } else {
            KeytaoImeState.empty(asciiMode = currentState.asciiMode)
        }
        keyboardView?.updateState(currentState)
        syncFloatingCodeView()
    }

    private fun defaultPreeditPresentation(): PreeditPresentation =
        KeytaoEditorPolicy.defaultPreeditPresentation(
            inputViewShown = inputViewShown,
            candidateStripOnly = candidateStripOnly,
            embeddedComposition = baseKeyboardConfig?.embeddedComposition == true,
            editorAllowsEmbedded = KeytaoEditorPolicy.allowsEmbeddedComposition(
                currentInputEditorInfo?.inputType ?: InputType.TYPE_NULL,
            ),
        )

    private fun syncFloatingCodeView() {
        val host = keyboardHost ?: return
        val show = KeytaoEditorPolicy.shouldShowFloatingCode(
            inputViewShown = inputViewShown,
            editorUpdatePending = editorUpdatePending,
            emojiSearchActive = emojiSearchQuery != null,
            quickAddShowing = quickAddPopup?.isShowing == true,
            voiceActive = voiceInput.state != KeytaoVoiceInput.State.IDLE,
            aiPanelBlocking = host.aiPanel != null && host.aiPanel?.live != true,
            isPackageSwitcher = currentState.isPackageSwitcher,
            preedit = currentState.preedit,
        )
        if (!show) {
            host.floatingCodeView.updateCode("", null)
            return
        }
        val preedit = currentState.preedit
        val caret = KeytaoEditorPolicy.resolveComposingCaret(
            preeditCharCount = preedit.codePointCount(0, preedit.length),
            cursor = currentState.cursor,
            selStart = currentState.selStart,
            selEnd = currentState.selEnd,
        )
        host.floatingCodeView.updateCode(preedit, caret)
    }

    private fun dropFloatingCompositionIfOpen() {
        if (!composing && !currentState.hasComposition) return
        if (composing) {
            if (hostInputGate.hostConnection(currentInputConnection)?.commitText("", 1) == true) {
                hostComposingTracker.onClearComposing()
            }
            composing = false
        }
        currentState = if (::engine.isInitialized && engine.nativeReady && !editorUpdatePending) {
            engine.clearComposition().withoutTransientCommit()
        } else {
            KeytaoImeState.empty(asciiMode = currentState.asciiMode)
        }
        keyboardView?.updateState(currentState)
        syncFloatingCodeView()
    }

    private fun migrateOpenCompositionPresentation(next: PreeditPresentation) {
        if (preeditPresentation == next) return
        preeditPresentation = next
        if (!currentState.hasComposition || currentState.isPackageSwitcher ||
            emojiSearchQuery != null || quickAddPopup?.isShowing == true
        ) {
            syncFloatingCodeView()
            return
        }
        val connection = hostInputGate.hostConnection(currentInputConnection)
        if (next == PreeditPresentation.EDITOR_COMPOSING) {
            if (!composing && currentState.preedit.isNotEmpty() && connection != null) {
                if (connection.setComposingText(currentState.preedit, 1)) {
                    composing = true
                    val regionStart = if (composingRegionStart >= 0) composingRegionStart else aiSelectionStart
                    val caretUtf16 = applyPreeditCaret(connection, currentState, regionStart)
                    hostComposingTracker.onSetComposing(currentState.preedit.length, caretUtf16)
                }
            }
        } else if (composing && connection != null) {
            connection.commitText("", 1)
            hostComposingTracker.onClearComposing()
            composing = false
        }
        syncFloatingCodeView()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        val keyboard = newConfig.keyboard
        val hardKeyboardHidden = newConfig.hardKeyboardHidden
        if (keyboard != configuredKeyboard || hardKeyboardHidden != configuredHardKeyboardHidden) {
            val previousKeyboard = configuredKeyboard
            val previousHardKeyboardHidden = configuredHardKeyboardHidden
            configuredKeyboard = keyboard
            configuredHardKeyboardHidden = hardKeyboardHidden
            KeytaoRuntimeLog.event("lifecycle", "ime_keyboard_config") {
                put("from_kb", previousKeyboard)
                put("from_hkh", previousHardKeyboardHidden)
                put("kb", keyboard)
                put("hkh", hardKeyboardHidden)
            }
        }
        val previousView = keyboardView
        val wasStripOnly = candidateStripOnly
        val resetOnShow = navigationResetOnShow
        pendingWordCardQueue.clear()
        dismissQuickAddPopup()
        windowHiddenDuringConfigChange = false
        configurationChanging = true
        try {
            super.onConfigurationChanged(newConfig)
            applyFullHeightImeWindow()
            if (previousView != null && keyboardView !== previousView) {
                keyboardView?.restoreNavigationFrom(previousView)
            }
            onEvaluateInputViewShown()
        } finally {
            configurationChanging = false
            navigationResetOnShow = resetOnShow
        }
        applySearchLifecycleAction(
            KeytaoUnifiedSearchLifecycle.onConfigurationChangedFinished(
                searchActive = emojiSearchQuery != null,
                inputViewShown = inputViewShown,
                hasInputView = keyboardView != null,
                windowHiddenDuringConfigChange = windowHiddenDuringConfigChange,
                enteredCandidateStripOnly = !wasStripOnly && candidateStripOnly,
            ),
        )
        windowHiddenDuringConfigChange = false
        if (wasStripOnly != candidateStripOnly) {
            migrateOpenCompositionPresentation(defaultPreeditPresentation())
        }
        if (!KeytaoAndroidPaths.isUserRootResolved() ||
            lastReadiness == Readiness.PERMISSION_MISSING ||
            lastReadiness == Readiness.STORAGE_NOT_READY
        ) {
            KeytaoAndroidPaths.retryResolution()
        }
        lastNavBarTheme = null
        withSingleStorageCheckForOpening {
            val theme = resolvePresentationTheme()
            presentedTheme = theme
            keyboardView?.updateTheme(theme)
            applyNavigationBarAppearance(theme)
            applyKeyboardPresentation(loadPresentationConfig(), resolvedTheme = theme)
        }
        if (handwritingControllerDelegate.isInitialized() && keyboardView !== previousView) {
            handwritingController.onViewRecreated(isHandwritingWritingSurfaceVisible())
        }
        syncHandwritingFullScreenState()
        syncFloatingCodeView()
        if (!inputViewShown) scheduleReadinessRetry()
    }

    private inline fun <T> withSingleStorageCheckForOpening(block: (File?) -> T): T =
        KeytaoAndroidPaths.withSingleStorageCheck(this, block)

    private fun markPresentationLoad() {
        // Main thread only. Check before loading: resolving the root is irreversible.
        if (!KeytaoAndroidPaths.isUserRootResolved()) presentationLoadedWithoutRoot = true
    }

    private fun loadPresentationConfig(): KeytaoAndroidImeConfig {
        markPresentationLoad()
        val rootAvailable = KeytaoAndroidPaths.userRootOrNull(this) != null
        if (!rootAvailable) presentationLoadedWithoutRoot = true
        val config = KeytaoAndroidImeConfig.load(this)
        clipboardConfigLoaded = rootAvailable
        return config
    }

    private fun resolvePresentationTheme(): KeytaoImeTheme {
        markPresentationLoad()
        if (KeytaoAndroidPaths.userRootOrNull(this) == null) presentationLoadedWithoutRoot = true
        return KeytaoThemeResolver.resolve(this)
    }

    private fun updatePresentedTheme(theme: KeytaoImeTheme) {
        presentedTheme = theme
        keyboardView?.updateTheme(theme)
        keyboardHost?.updateTheme(theme)
        quickAddPopup?.updateTheme(theme)
        applyNavigationBarAppearance(theme)
        if (!configurationChanging && !creatingInputView) {
            applySearchLifecycleAction(
                KeytaoUnifiedSearchLifecycle.onPresentationReload(
                    searchActive = emojiSearchQuery != null,
                    inputViewShown = inputViewShown,
                    hasInputView = keyboardView != null,
                ),
            )
            syncHandwritingFullScreenState()
        }
    }

    private fun applyNavigationBarAppearance(theme: KeytaoImeTheme) {
        if (lastNavBarTheme === theme) return
        val imeWindow = window?.window ?: return
        lastNavBarTheme = theme
        val bottomStop = theme.backgroundGradient?.takeIf { it.isNotEmpty() }?.let { stops ->
            val normalized = ((theme.backgroundGradientAngle % 360.0) + 360.0) % 360.0
            val argb = if (normalized < 90.0 || normalized > 270.0) stops.first() else stops.last()
            KeytaoRgba(Color.red(argb), Color.green(argb), Color.blue(argb), Color.alpha(argb))
        }
        val lightBackground = KeytaoColorMath.isLightNavigationBarBackground(
            panelBackground = KeytaoRgba(
                theme.panelBackground.red,
                theme.panelBackground.green,
                theme.panelBackground.blue,
                theme.panelBackground.alpha,
            ),
            bottomGradientStop = bottomStop,
            isDark = theme.isDark,
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            imeWindow.isNavigationBarContrastEnforced = false
        }
        WindowCompat.getInsetsController(imeWindow, imeWindow.decorView).isAppearanceLightNavigationBars = lightBackground
    }

    private fun applyKeyboardPresentation(
        config: KeytaoAndroidImeConfig,
        resolvedTheme: KeytaoImeTheme? = null,
    ) {
        val isLandscape = resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
        val previousEmbedded = baseKeyboardConfig?.embeddedComposition == true
        baseKeyboardConfig = config
        if (previousEmbedded != config.embeddedComposition) {
            migrateOpenCompositionPresentation(defaultPreeditPresentation())
        }
        suppressSensitiveClipboardCapture()
        presentationIsLandscape = isLandscape
        keyboardLayoutState = keyboardLayoutStateStore.load(isLandscape, config.floating.profile(isLandscape))
        applyKeyboardPresentation(config, keyboardLayoutState, resolvedTheme = resolvedTheme)
    }

    private fun presentedKeyboardLayoutMode(): KeyboardLayoutMode =
        if (candidateStripOnly || handwritingFullScreenActive) KeyboardLayoutMode.FULL else keyboardLayoutState.mode

    private fun applyKeyboardPresentation(
        config: KeytaoAndroidImeConfig,
        state: KeyboardLayoutState,
        resolvedTheme: KeytaoImeTheme? = null,
    ) {
        val normalized = state.normalized(
            allowOneHanded = !presentationIsLandscape,
            isLandscape = presentationIsLandscape,
        )
        keyboardLayoutState = normalized
        handwritingPresentationRestoreNeeded = false
        val layoutMode = presentedKeyboardLayoutMode()
        val screen = resources.configuration
        val wide = screen.smallestScreenWidthDp >= 600 && screen.screenWidthDp >= 600
        val compactLandscape = presentationIsLandscape && !wide && screen.screenHeightDp in 1 until 600
        val settingsConfig = if (compactLandscape) config else config.fittedToDefaultHeight(screen.screenHeightDp, wide)
        val presentedConfig = when (layoutMode) {
            KeyboardLayoutMode.FULL -> if (compactLandscape) {
                settingsConfig.fittedToCompactLandscape(screen.screenHeightDp)
            } else settingsConfig
            KeyboardLayoutMode.ONE_HANDED -> settingsConfig.scaledForOneHanded(normalized.oneHandedScale)
            KeyboardLayoutMode.FLOATING -> settingsConfig.scaledForFloating(
                FloatingKeyboardProfile(enabled = true, scale = normalized.floatingScale),
                isLandscape = presentationIsLandscape,
            )
        }
        val theme = resolvedTheme ?: presentedTheme ?: resolvePresentationTheme()
        presentedTheme = theme
        applyNavigationBarAppearance(theme)
        val flushBottom = layoutMode != KeyboardLayoutMode.FLOATING && keyboardLayoutStateStore.flushBottom
        val safeBottomInset = resolveKeyboardBottomInsetDp(
            systemBottomInsetDp, navigationBottomInsetDp, config.keyboardBottomInsetDp, flushBottom,
        )
        searchMaxContentHeightDp = when {
            layoutMode == KeyboardLayoutMode.FLOATING -> presentedConfig.effectiveKeyboardHeightDp
            compactLandscape -> (screen.screenHeightDp * 0.62f - presentedConfig.candidateBarHeightDp)
                .coerceAtLeast(presentedConfig.effectiveKeyboardHeightDp)
            else -> minOf(
                420f,
                (screen.screenHeightDp * 0.62f - presentedConfig.candidateBarHeightDp).coerceAtLeast(240f),
            )
        }
        keyboardHost?.updatePresentation(
            normalized.copy(mode = layoutMode),
            config.floating.marginDp,
            normalKeyboardHeightDp(if (layoutMode == KeyboardLayoutMode.FULL) presentedConfig else settingsConfig) + safeBottomInset,
            safeBottomInset.toFloat(),
            presentationIsLandscape,
            theme,
        )
        keyboardView?.candidateStripOnly = candidateStripOnly
        keyboardView?.updateSearchMaxContentHeightDp(searchMaxContentHeightDp)
        keyboardView?.updateLayoutPresentation(
            mode = layoutMode,
            oneHandedSide = normalized.oneHandedSide,
            oneHandedAvailable = !candidateStripOnly && !presentationIsLandscape,
        )
        keyboardView?.updateSettingsConfig(settingsConfig)
        keyboardView?.updateConfig(presentedConfig)
        keyboardView?.updateBottomInsetDp(
            if (layoutMode == KeyboardLayoutMode.FLOATING) 0 else resolveKeyboardBottomInsetDp(
                systemBottomInsetDp, navigationBottomInsetDp, presentedConfig.keyboardBottomInsetDp, flushBottom,
            ),
        )
        if (clipboardConfigLoaded) {
            val previousLimit = clipboardHistory.limit
            clipboardHistory.updateLimit(config.clipboardHistoryLimit)
            if (previousLimit != clipboardHistory.limit) persistClipboardHistory()
        }
        if (config.clipboardHistoryEnabled == false) {
            clearPendingClipboardQueue()
            lastCapturedTextOffer = null
        }
        if (!clipboardRecordingAllowed) cancelClipboardCaptures()
        if (!clipboardSuggestionAllowed && inputViewShown) {
            keyboardView?.clearRecentClipboardSuggestion()
        }
        syncClipboardListener()
        if (inputViewShown) keyboardView?.refreshClipboardItems(clipboardEntries())
        if (!configurationChanging && !creatingInputView) {
            applySearchLifecycleAction(
                KeytaoUnifiedSearchLifecycle.onPresentationReload(
                    searchActive = emojiSearchQuery != null,
                    inputViewShown = inputViewShown,
                    hasInputView = keyboardView != null,
                ),
            )
            syncHandwritingFullScreenState()
        }
    }

    private fun handleKeyboardLayoutStateChanged(next: KeyboardLayoutState, finished: Boolean) {
        if (candidateStripOnly) return
        val normalized = next.normalized(
            allowOneHanded = !presentationIsLandscape,
            isLandscape = presentationIsLandscape,
        )
        val presentationChanged = normalized.mode != keyboardLayoutState.mode ||
            kotlin.math.abs(normalized.activeScale - keyboardLayoutState.activeScale) >= 0.001f
        keyboardLayoutState = normalized
        if (presentationChanged) {
            pendingWordCardQueue.clear()
            dismissQuickAddPopup()
            baseKeyboardConfig?.let { applyKeyboardPresentation(it, normalized) }
        } else {
            keyboardView?.updateLayoutPresentation(
                mode = normalized.mode,
                oneHandedSide = normalized.oneHandedSide,
                oneHandedAvailable = !presentationIsLandscape,
            )
            if (quickAddPopup?.isShowing == true) {
                keyboardHost?.post {
                    quickAddPopup?.updatePlacement(
                        cursorLineTop = cursorLineTopInWindow,
                        cursorLineBottom = cursorLineBottomInWindow,
                        floatingCodeTop = visibleFloatingCodeTop(),
                    )
                }
            }
        }
        if (finished) {
            keyboardLayoutStateStore.save(presentationIsLandscape, normalized)
        }
    }

    private fun toggleFloatingKeyboard() {
        if (candidateStripOnly) return
        val wasFullScreen = handwritingFullScreenActive
        if (wasFullScreen) {
            keyboardLayoutStateStore.handwritingFullScreen = false
            syncHandwritingFullScreenState(reapplyPresentation = false, forceExit = true)
        }
        val config = baseKeyboardConfig ?: loadPresentationConfig()
        val nextMode = if (!wasFullScreen && keyboardLayoutState.mode == KeyboardLayoutMode.FLOATING) {
            KeyboardLayoutMode.FULL
        } else {
            KeyboardLayoutMode.FLOATING
        }
        val next = keyboardLayoutState.copy(mode = nextMode).normalized(
            allowOneHanded = !presentationIsLandscape,
            isLandscape = presentationIsLandscape,
        )
        keyboardLayoutState = next
        keyboardLayoutStateStore.save(presentationIsLandscape, next)
        applyKeyboardPresentation(config, next)
    }

    private fun toggleOneHandedKeyboard() {
        if (candidateStripOnly || presentationIsLandscape) return
        val wasFullScreen = handwritingFullScreenActive
        if (wasFullScreen) {
            keyboardLayoutStateStore.handwritingFullScreen = false
            syncHandwritingFullScreenState(reapplyPresentation = false, forceExit = true)
        }
        val config = baseKeyboardConfig ?: loadPresentationConfig()
        val nextMode = if (!wasFullScreen && keyboardLayoutState.mode == KeyboardLayoutMode.ONE_HANDED) {
            KeyboardLayoutMode.FULL
        } else {
            KeyboardLayoutMode.ONE_HANDED
        }
        val next = keyboardLayoutState.copy(mode = nextMode).normalized()
        keyboardLayoutState = next
        keyboardLayoutStateStore.save(presentationIsLandscape, next)
        applyKeyboardPresentation(config, next)
    }

    private fun normalKeyboardHeightDp(config: KeytaoAndroidImeConfig): Float {
        val contentHeight = if (emojiSearchQuery != null) {
            config.emojiSearchHeightDp(searchMaxContentHeightDp)
        } else {
            config.effectiveKeyboardHeightDp
        }
        return contentHeight + config.candidateBarHeightDp
    }

    override fun onFinishInput() {
        closeAiPanel()
        syncHandwritingFullScreenState(reapplyPresentation = false, forceExit = true)
        handwritingController.onFieldChanged()
        pendingWordCardQueue.clear()
        dismissQuickAddPopup()
        stopCursorAnchorMonitoring()
        consumedKeyUps.clear()
        loggedHardwareDevice = false
        mainHandler.removeCallbacks(readinessRetry)
        releaseHardwareChordKeys()
        keyboardView?.clearActiveKeyTouches()
        resetDeploymentInput()
        val voiceFinishedConnection = leaveVoiceInput()
        applySearchLifecycleAction(KeytaoUnifiedSearchLifecycle.onFinishInput(emojiSearchQuery != null))
        val started = System.nanoTime()
        discardPendingHostBackspace(resetOutstanding = true)
        editorUpdateGeneration++
        pendingModifierTap = null
        rimeOptionsGeneration++
        editorUpdatePending = false
        // finishComposingText() already puts the composing text into the editor,
        // so Rime only needs its own composition discarded — committing here too
        // would duplicate the text.
        cancelBackspaceSelection()
        if (composing && voiceFinishedConnection !== currentInputConnection) {
            currentInputConnection?.commitText("", 1)
        }
        composing = false
        hostComposingTracker.reset()
        inputStarted = false
        privacyMode = InputPrivacyMode()
        lastEditorIdentity = null
        keptFloatingRestart = false
        engine.runInBackground {
            if (engine.nativeReady) engine.clearComposition()
        }
        inputAvailable = false
        currentState = KeytaoImeState.empty(asciiMode = currentState.asciiMode)
        keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
        keyboardView?.updateState(currentState)
        keyboardHost?.floatingCodeView?.updateCode("", null)
        super.onFinishInput()
        updateReloadStampObserver()
        flushSessionHistograms()
        KeytaoRuntimeLog.event("lifecycle", "ime_finish_input", KeytaoRuntimeLog.elapsedMs(started)) {
            put("phase", "input")
        }
    }

    override fun onEvaluateFullscreenMode(): Boolean = false

    override fun onEvaluateInputViewShown(): Boolean {
        val wasStripOnly = candidateStripOnly
        val softKeys = super.onEvaluateInputViewShown()
        val config = resources.configuration
        val decision = decideInputView(softKeys, config.keyboard, config.hardKeyboardHidden)
        candidateStripOnly = decision.stripOnly
        if (wasStripOnly != candidateStripOnly) {
            keyboardView?.candidateStripOnly = candidateStripOnly
        }
        if (!configurationChanging) {
            applySearchLifecycleAction(
                KeytaoUnifiedSearchLifecycle.onEvaluateInputViewShown(
                    searchActive = emojiSearchQuery != null,
                    wasCandidateStripOnly = wasStripOnly,
                    isCandidateStripOnly = candidateStripOnly,
                ),
            )
        }
        return decision.show
    }

    private fun applySearchLifecycleAction(
        action: KeytaoSearchLifecycleAction,
        targetView: KeytaoKeyboardView? = keyboardView,
    ) {
        when (action) {
            KeytaoSearchLifecycleAction.CLOSE -> onEmojiSearchRequested(false)
            KeytaoSearchLifecycleAction.KEEP_AND_SYNC -> {
                targetView?.updateUnifiedSearch(emojiSearchQuery, searchLanguageSession.searchEnglishMode)
            }
            KeytaoSearchLifecycleAction.NO_OP -> Unit
        }
    }

    override fun onShowInputRequested(flags: Int, configChange: Boolean): Boolean =
        super.onShowInputRequested(flags, configChange) || candidateStripOnly

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        memoryReminderController.onKeyPressed()
        if (!runningDeferredDeploymentKey) {
            inputCounts.record("key_down")
            if (!loggedHardwareDevice) logHardwareDevice(event)
            if (!inputAvailable && shouldRetryReadiness()) refreshAvailabilityFromHardware()
        }
        val deferredEvent = KeyEvent(event)
        if (deferDeploymentKey(markPressed = false) {
                if (!onKeyDown(keyCode, deferredEvent)) hostInputGate.sendKeyEvent(currentInputConnection, deferredEvent)
            }) return true
        onUserInteraction()
        discardPendingHostBackspace()
        val modifierKeysym = AndroidKeyMapper.modifierTapKeysym(keyCode)
        val emojiSearchActive = emojiSearchQuery != null && !isSystemLanguageKey(keyCode)
        pendingModifierTap = if (modifierKeysym != null && event.repeatCount == 0 &&
            AndroidKeyMapper.modifierTapKeysym(keyCode, event.metaState) != null &&
            (isShiftKey(keyCode) || (!emojiSearchActive && modifierKeysym in currentState.modifierTapKeys))
        ) deferredEvent else null
        if (keyCode == KeyEvent.KEYCODE_BACK) {
            if (quickAddPopup?.isShowing == true) {
                dismissQuickAddPopup()
                panelBackDownConsumed = true
                return true
            }
            if (keyboardHost?.aiPanel != null) {
                closeAiPanel(animated = true)
                panelBackDownConsumed = true
            }
            if (!panelBackDownConsumed && currentState.isPackageSwitcher) {
                applyState(engine.processKey(AndroidKeyMapper.XK_ESCAPE, 0))
                panelBackDownConsumed = true
            }
            if (panelBackDownConsumed || keyboardView?.closeOverlayPanel() == true) {
                panelBackDownConsumed = true
                return true
            }
            if (handleHandwritingFullScreenBack()) {
                panelBackDownConsumed = true
                return true
            }
            return passKeyDownToHost(keyCode, event)
        }
        if (quickAddPopup?.isShowing == true && !isSystemLanguageKey(keyCode)) {
            if (modifierKeysym == null) {
                when (keyCode) {
                    KeyEvent.KEYCODE_ESCAPE -> dismissQuickAddPopup()
                    KeyEvent.KEYCODE_TAB -> quickAddPopup?.focusField(
                        if (quickAddPopup?.isEditingCode == true) KeytaoQuickAddPopup.Field.WORD else KeytaoQuickAddPopup.Field.CODE,
                    )
                    KeyEvent.KEYCODE_DEL -> handleBackspace()
                    KeyEvent.KEYCODE_SPACE -> handleSpace()
                    KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> handleEnter()
                    else -> if (!event.isCtrlPressed && !event.isMetaPressed && !event.isAltPressed) {
                        if (quickAddPopup?.isEditingCode == true || isKeyPressEnglish()) {
                            if (event.unicodeChar > 0 && Character.isValidCodePoint(event.unicodeChar)) {
                                quickAddPopup?.appendText(String(Character.toChars(event.unicodeChar)))
                            }
                        } else {
                            val key = AndroidKeyMapper.fromAndroidKeyEvent(event)
                            if (key != null && !bypassesComposition() && !engine.shouldBypassKey(key.keyCode, key.modifiers)) {
                                if (deferDeploymentKey { onKeyDown(keyCode, deferredEvent) }) return true
                                val result = engine.processKey(key.keyCode, key.modifiers)
                                inputCounts.record(if (result.accepted) "hw_accepted" else "hw_rejected")
                                hardwareChordKeys.recordPress(keyCode, key, result.accepted, currentState.chordComposer, isKeyPressEnglish())
                                applyState(result)
                                if (!result.accepted && !result.hasComposition && event.unicodeChar > 0 &&
                                    Character.isValidCodePoint(event.unicodeChar)) {
                                    quickAddPopup?.appendText(String(Character.toChars(event.unicodeChar)))
                                }
                            } else if (event.unicodeChar > 0 && Character.isValidCodePoint(event.unicodeChar)) {
                                quickAddPopup?.appendText(String(Character.toChars(event.unicodeChar)))
                            }
                        }
                    }
                }
                consumedKeyUps.recordDown(event.deviceId, keyCode)
            }
            return true
        }
        if (emojiSearchActive) {
            if (modifierKeysym == null) {
                when (keyCode) {
                    KeyEvent.KEYCODE_ESCAPE -> onEmojiSearchRequested(false)
                    KeyEvent.KEYCODE_DEL -> handleBackspace()
                    KeyEvent.KEYCODE_SPACE -> handleSpace()
                    KeyEvent.KEYCODE_ENTER -> handleEnter()
                    else -> if (!event.isCtrlPressed && !event.isMetaPressed && !event.isAltPressed) {
                        if (isKeyPressEnglish()) {
                            if (event.unicodeChar > 0 && Character.isValidCodePoint(event.unicodeChar)) {
                                commitDirect(String(Character.toChars(event.unicodeChar)))
                            }
                        } else {
                            val key = AndroidKeyMapper.fromAndroidKeyEvent(event)
                            if (key != null && !bypassesComposition() && !engine.shouldBypassKey(key.keyCode, key.modifiers)) {
                                if (deferDeploymentKey { onKeyDown(keyCode, deferredEvent) }) return true
                                val result = engine.processKey(key.keyCode, key.modifiers)
                                inputCounts.record(if (result.accepted) "hw_accepted" else "hw_rejected")
                                hardwareChordKeys.recordPress(keyCode, key, result.accepted, currentState.chordComposer, isKeyPressEnglish())
                                applyState(result)
                                if (!result.accepted && !result.hasComposition && event.unicodeChar > 0 &&
                                    Character.isValidCodePoint(event.unicodeChar)) {
                                    commitDirect(String(Character.toChars(event.unicodeChar)))
                                }
                            } else if (event.unicodeChar > 0 && Character.isValidCodePoint(event.unicodeChar)) {
                                commitDirect(String(Character.toChars(event.unicodeChar)))
                            }
                        }
                    }
                }
                consumedKeyUps.recordDown(event.deviceId, keyCode)
            }
            return true
        }
        if (modifierKeysym != null) return super.onKeyDown(keyCode, event)
        if (!event.isCtrlPressed && !event.isAltPressed && !event.isMetaPressed && (
                event.unicodeChar > 0 ||
                keyCode == KeyEvent.KEYCODE_DEL ||
                keyCode == KeyEvent.KEYCODE_FORWARD_DEL ||
                keyCode == KeyEvent.KEYCODE_ENTER ||
                keyCode == KeyEvent.KEYCODE_NUMPAD_ENTER ||
                keyCode == KeyEvent.KEYCODE_SPACE ||
                keyCode == KeyEvent.KEYCODE_TAB
            )
        ) {
            keyboardView?.clearRecentClipboardSuggestion()
            keyboardView?.notifyTypingKeyPressed()
        }
        if (!inputAvailable || event.isMetaPressed) {
            inputCounts.record(if (!inputAvailable) "hw_unavailable" else "hw_bypass")
            if (lastReadiness == Readiness.DEPLOYING) showUnavailableMessage(refresh = false)
            return passKeyDownToHost(keyCode, event)
        }
        val key = AndroidKeyMapper.fromAndroidKeyEvent(event)
        if (key == null) {
            inputCounts.record("hw_unmapped")
            return passKeyDownToHost(keyCode, event)
        }
        if (!privacyMode.allowsComposing || directInputEditor) {
            inputCounts.record("hw_bypass")
            return passKeyDownToHost(keyCode, event)
        }
        if (deferDeploymentKey {
                if (!onKeyDown(keyCode, deferredEvent)) hostInputGate.sendKeyEvent(currentInputConnection, deferredEvent)
            }) return true
        if (!inputViewShown) refreshAvailabilityFromHardware()
        // ascii_mode deliberately plays no part here: English mode still needs
        // librime's ascii_composer to see the key. keytao-core owns the rule.
        if (engine.shouldBypassKey(key.keyCode, key.modifiers)) {
            inputCounts.record("hw_bypass")
            return passKeyDownToHost(keyCode, event)
        }
        pendingKeystrokeStartNs = System.nanoTime()
        try {
            val result = if (key.keyCode == AndroidKeyMapper.XK_RETURN &&
                key.modifiers and AndroidKeyMapper.RIME_MOD_LOCK.inv() == 0
            ) {
                engine.processEnter()
            } else {
                val routedKeyCode = AndroidKeyMapper.candidateArrowKey(
                    key.keyCode,
                    key.modifiers,
                    panelVisible = inputViewShown,
                    hasCandidates = currentState.candidates.isNotEmpty(),
                    isPackageSwitcher = currentState.isPackageSwitcher,
                )
                engine.processKey(routedKeyCode, key.modifiers)
            }
            inputCounts.record(if (result.accepted) "hw_accepted" else "hw_rejected")
            if (key.keyCode == AndroidKeyMapper.XK_CAPS_LOCK) {
                // Android toggles the lock on release, so Rime receives the pre-toggle mask.
                preeditPresentation = KeytaoEditorPolicy.resolvePresentationAfterHardwareKey(
                    current = preeditPresentation,
                    accepted = result.accepted,
                    isModifierTap = true,
                )
                applyState(result)
                return passKeyDownToHost(keyCode, event)
            }
            hardwareChordKeys.recordPress(keyCode, key, result.accepted, currentState.chordComposer, currentState.asciiMode)
            if (!result.accepted) {
                if (key.keyCode != AndroidKeyMapper.OPEN_PACKAGE_MENU) {
                    KeytaoRimeInput.applyRejectedResult(rimeKeySink, result)
                }
                pendingKeystrokeStartNs = 0L
                return passKeyDownToHost(keyCode, event)
            }
            preeditPresentation = KeytaoEditorPolicy.resolvePresentationAfterHardwareKey(
                current = preeditPresentation,
                accepted = true,
            )
            val chordMetaStates = AndroidKeyMapper.consumedChordMetaStates(event.metaState)
            if (chordMetaStates != 0) {
                // The editor never sees this chord and would latch Shift/Alt/Sym on release.
                hostInputGate.clearMetaKeyStates(currentInputConnection, chordMetaStates)
            }
            applyState(result)
            consumedKeyUps.recordDown(event.deviceId, keyCode)
            return true
        } finally {
            pendingKeystrokeStartNs = 0L
        }
    }

    override fun onKeyUp(keyCode: Int, event: KeyEvent): Boolean {
        if (!runningDeferredDeploymentKey) inputCounts.record("key_up")
        val deferredEvent = KeyEvent(event)
        if (deferDeploymentKey(markPressed = false) {
                if (!onKeyUp(keyCode, deferredEvent)) hostInputGate.sendKeyEvent(currentInputConnection, deferredEvent)
            }) return true
        if (keyCode == KeyEvent.KEYCODE_BACK && panelBackDownConsumed) {
            panelBackDownConsumed = false
            return true
        }
        val consumedDown = consumedKeyUps.removeDown(event.deviceId, keyCode)
        hardwareChordKeys.release(keyCode)?.let { release ->
            if (!isKeyPressEnglish()) {
                release.key?.let { key ->
                    val result = engine.processKey(key.keyCode, key.modifiers)
                    preeditPresentation = KeytaoEditorPolicy.resolvePresentationAfterHardwareKey(
                        current = preeditPresentation,
                        accepted = result.accepted,
                    )
                    applyState(result)
                }
            }
            return consumedDown || !release.passToHost || if (!hostInputGate.allowsHostKeyEvent()) true else super.onKeyUp(keyCode, event)
        }
        if (consumedDown) return true
        val shift = isShiftKey(keyCode)
        if (!shift && !hostInputGate.allowsHostKeyEvent() && !isSystemLanguageKey(keyCode)) return true
        val keysym = AndroidKeyMapper.modifierTapKeysym(keyCode) ?: return if (!hostInputGate.allowsHostKeyEvent()) true else super.onKeyUp(keyCode, event)
        val pressed = pendingModifierTap
        val shouldToggle = pressed != null && !event.isCanceled && pressed.keyCode == keyCode &&
            pressed.deviceId == event.deviceId && pressed.downTime == event.downTime &&
            AndroidKeyMapper.modifierTapKeysym(keyCode, event.metaState) != null &&
            (shift || (keysym in currentState.modifierTapKeys &&
                event.eventTime - pressed.eventTime in 0L until 500L))
        if (shouldToggle && !bypassesComposition() &&
            deferDeploymentKey { onKeyUp(keyCode, deferredEvent) }
        ) return true
        pendingModifierTap = null
        if (!shouldToggle) return if (!hostInputGate.allowsHostKeyEvent()) true else super.onKeyUp(keyCode, event)
        if (quickAddPopup?.isShowing == true) {
            if (shift) handleMode(null)
            return true
        }
        if (emojiSearchQuery != null) {
            if (shift) onUnifiedSearchToggleLanguage()
            return true
        }
        if (bypassesComposition()) return super.onKeyUp(keyCode, event)

        val beforeAsciiMode = currentState.asciiMode
        val result = KeytaoRimeInput.processModifierTap(keysym, engine::processKey, ::applyState)
        if (result.accepted || result.asciiMode != beforeAsciiMode) {
            preeditPresentation = KeytaoEditorPolicy.resolvePresentationAfterHardwareKey(
                current = preeditPresentation,
                accepted = result.accepted,
                isModifierTap = true,
            )
            applyState(result)
            val clearMetaStates = AndroidKeyMapper.modifierTapClearMetaStates(keyCode)
            if (clearMetaStates != 0) {
                // Clear editor Shift/Alt press and toggle latches before pairing the release.
                hostInputGate.clearMetaKeyStates(currentInputConnection, clearMetaStates)
            }
            // Keep modifier releases paired with their downs unless emoji search ate the down.
            return if (emojiSearchQuery != null) true else super.onKeyUp(keyCode, event)
        }
        KeytaoRimeInput.applyRejectedResult(rimeKeySink, result)
        return if (emojiSearchQuery != null) true else super.onKeyUp(keyCode, event)
    }

    private fun logHardwareDevice(event: KeyEvent) {
        val device = event.device ?: return
        loggedHardwareDevice = true
        KeytaoRuntimeLog.event("input", "ime_hardware_device") {
            put("sources", device.sources)
            put("keyboard_type", device.keyboardType)
            put("is_virtual", device.isVirtual)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) put("is_external", device.isExternal)
            put("vendor_id", device.vendorId)
            put("product_id", device.productId)
        }
    }

    private fun isKeyPressEnglish(): Boolean = KeytaoKeyPressLanguagePolicy.isKeyPressEnglish(
        searchActive = emojiSearchQuery != null,
        searchEnglishMode = searchLanguageSession.searchEnglishMode,
        keyboardEnglishMode = isEnglishMode(),
    )

    override fun allowsChordInput(): Boolean =
        !bypassesComposition() && !isKeyPressEnglish() && quickAddPopup?.isEditingCode != true

    private fun passKeyDownToHost(keyCode: Int, event: KeyEvent): Boolean {
        if (!hostInputGate.allowsHostKeyEvent()) return true
        consumedKeyUps.removeDown(event.deviceId, keyCode)
        hardwareChordKeys.passToHost(keyCode)
        return super.onKeyDown(keyCode, event)
    }

    private fun releaseHardwareChordKeys() {
        hardwareChordKeys.releaseAll().forEach { key ->
            val result = engine.processKey(key.keyCode, key.modifiers)
            if (!releasingPreviousInput) applyState(result)
        }
    }

    override fun onChordKey(text: String, released: Boolean) {
        if (quickAddPopup?.isEditingCode == true) {
            if (!released) quickAddPopup?.appendText(text)
            return
        }
        if (deferDeploymentKey(markPressed = false) { onChordKey(text, released) }) return
        if (isKeyPressEnglish()) {
            if (!released) commitDirect(text)
            return
        }
        if (!released && !inputAvailable) {
            showUnavailableMessage()
            return
        }
        if (!released && bypassesComposition()) {
            commitDirect(text)
            return
        }
        if (!released && deferDeploymentKey { onChordKey(text, released) }) return
        if (!released) {
            discardPendingHostBackspace()
            keyboardView?.notifyTypingKeyPressed()
        }
        preeditPresentation = defaultPreeditPresentation()
        val modifiers = if (released) AndroidKeyMapper.RIME_RELEASE_MASK else 0
        val result = engine.processKey(text.single().code, modifiers)
        // A restarted editor must drain the old chord without receiving its commit.
        if (releasingPreviousInput) return
        applyState(result)
        if (!released && !result.accepted && !result.hasComposition) commitDirect(text)
    }

    private fun closeAiPanel(animated: Boolean = false) {
        val host = keyboardHost ?: return
        host.aiPanel?.cancel()
        keyboardView?.setAiPanelWorking(false)
        host.showAiPanel(null, animate = animated)
        keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
        syncHandwritingFullScreenState()
        syncFloatingCodeView()
    }

    private fun openAiPanel() {
        memoryReminderController.onCompetingStripAppeared()
        val host = keyboardHost ?: return
        dismissQuickAddPopup()
        if (emojiSearchQuery != null) return
        if (!privacyMode.allowsAi || directInputEditor) {
            Toast.makeText(this, "当前输入框不支持 AI", Toast.LENGTH_SHORT).show()
            return
        }
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return
        fun capture(): AiSource? {
            if (emojiSearchQuery != null || !privacyMode.allowsAi ||
                hostInputGate.hostConnection(currentInputConnection) !== connection ||
                composing || currentState.hasComposition
            ) return null
            val selection = connection.getSelectedText(0)?.toString().orEmpty()
            if (selection.isEmpty() && aiSelectionStart != knownSelectionEnd) return null
            val before = connection.getTextBeforeCursor(200, 0)?.toString().orEmpty()
            val after = connection.getTextAfterCursor(32, 0)?.toString().orEmpty()
            val text = selection.ifEmpty { latestAiSentence(before) }
            if (text.isBlank()) return null
            return AiSource(text, selection.isNotEmpty(), before, after, aiSelectionStart, knownSelectionEnd)
        }
        val anchor = keyboardView?.aiToolbarAnchorCenter()
        dropFloatingCompositionIfOpen()
        closeAiPanel(animated = false)
        val panel = KeytaoAiPanel(this, aiExecutor, ::capture, { source, result, replace ->
            val target = hostInputGate.hostConnection(connection) ?: return@KeytaoAiPanel false
            if (capture() != source) false else {
                target.beginBatchEdit()
                try {
                    val ready = when {
                        source.selected && !replace -> {
                            val end = maxOf(source.selectionStart, source.selectionEnd)
                            end >= 0 && hostInputGate.setSelection(target, end, end)
                        }
                        !source.selected && replace -> hostInputGate.deleteSurroundingText(target, source.text.length, 0)
                        else -> true
                    }
                    if (!ready) false else {
                        val committed = hostInputGate.commitText(target, result, routeToSearch = false)
                        if (!committed && !source.selected && replace) {
                            hostInputGate.commitText(target, source.text, routeToSearch = false)
                        }
                        if (committed) {
                            discardPendingHostBackspace()
                            backspaceRestoreStack.clear()
                            rememberCommit(result)
                            // Suggestions for the old sentence do not fit the rewritten one.
                            discardPredictionAfterHostDelete()
                        }
                        committed
                    }
                } finally {
                    target.endBatchEdit()
                }
            }
        }, {
            host.updateAiAccessibility()
            host.requestLayout()
            syncFloatingCodeView()
        }, { reason -> openAppPage("ai-subscribe", reason) }, { closeAiPanel(animated = true) }, { loading ->
            keyboardView?.setAiPanelWorking(loading)
        })
        panel.updateTheme(resolvePresentationTheme())
        keyboardView?.setCloudSuggestionsAllowed(false)
        host.showAiPanel(panel, anchorInKeyboard = anchor, animate = true)
        syncHandwritingFullScreenState()
        syncFloatingCodeView()
        panel.open()
    }

    override fun onKeyCommand(command: KeyCommand) {
        memoryReminderController.onKeyPressed()
        if (handwritingControllerDelegate.isInitialized()) {
            handwritingController.cancelPendingExpandCandidates()
        }
        if (command.type == KeyCommandTypes.PANEL && command.value == "ai") {
            openAiPanel()
            return
        }
        if (!runningDeferredDeploymentKey) inputCounts.recordCommand(command.type)
        if (command.type == KeyCommandTypes.RIME_MENU) {
            onUserInteraction()
            openRimeMenu()
            return
        }
        if (deferDeploymentKey(markPressed = false) { onKeyCommand(command) }) return
        onUserInteraction()
        if (command.type != KeyCommandTypes.BACKSPACE) discardPendingHostBackspace()
        val softTypingKey = when (command.type) {
            KeyCommandTypes.INPUT, KeyCommandTypes.RIME_INPUT,
            KeyCommandTypes.BACKSPACE, KeyCommandTypes.BACKSPACE_GESTURE,
            KeyCommandTypes.ENTER, KeyCommandTypes.SPACE, KeyCommandTypes.RESET -> true
            else -> false
        }
        if (softTypingKey) {
            preeditPresentation = defaultPreeditPresentation()
            keyboardView?.notifyTypingKeyPressed()
        }
        if (canUseCloudBar()) {
            val acceptsCorrection = when (command.type) {
                KeyCommandTypes.EDIT -> command.value == "tab"
                KeyCommandTypes.INPUT, KeyCommandTypes.RIME_INPUT, KeyCommandTypes.DIRECT_INPUT ->
                    currentState.prediction && command.value == "1"
                else -> false
            }
            val first = currentState.cloudCandidates.firstOrNull()
            if (acceptsCorrection && first?.replace != null) {
                applyState(engine.selectCandidate(first.index))
                return
            }
        }
        val inputKey = when (command.type) {
            KeyCommandTypes.INPUT, KeyCommandTypes.RIME_INPUT,
            KeyCommandTypes.BACKSPACE, KeyCommandTypes.BACKSPACE_GESTURE,
            KeyCommandTypes.ENTER, KeyCommandTypes.SPACE -> true
            else -> false
        }
        if (inputKey && privacyMode.allowsComposing && !directInputEditor &&
            deferDeploymentKey { onKeyCommand(command) }
        ) return
        val directEnter = (lastReadiness == Readiness.ENGINE_DISABLED || keyboardView?.hasHandwritingLayout() == true) &&
            command.type == KeyCommandTypes.ENTER
        val directMode = keyboardView?.hasHandwritingLayout() == true && command.type == KeyCommandTypes.MODE
        if (!inputAvailable && command.requiresInstalledSchema() && !directEnter && !directMode) {
            showUnavailableMessage()
            return
        }
        pendingKeystrokeStartNs = System.nanoTime()
        try {
            when (command.type) {
                KeyCommandTypes.INPUT -> handleTextInput(command.value.orEmpty(), command.fallbackValue)
                KeyCommandTypes.DIRECT_INPUT -> commitDirect(command.value.orEmpty())
                KeyCommandTypes.RIME_INPUT -> handleRimeInput(command.value.orEmpty(), command.fallbackValue)
                KeyCommandTypes.BACKSPACE -> handleBackspace()
                KeyCommandTypes.BACKSPACE_GESTURE -> handleBackspaceGesture(command.value.orEmpty(), command.fallbackValue)
                KeyCommandTypes.ENTER -> handleEnter()
                KeyCommandTypes.SPACE -> handleSpace()
                KeyCommandTypes.SHIFT -> keyboardView?.toggleShift()
                KeyCommandTypes.MODE -> handleMode(command.value)
                KeyCommandTypes.OPEN_PAGE -> openAppPage(command.value)
                KeyCommandTypes.KEYBOARD_PICKER -> showKeyboardPicker()
                KeyCommandTypes.NEXT_INPUT_METHOD -> switchToNextKeyboard()
                KeyCommandTypes.KEYBOARD_MODE -> keyboardView?.setKeyboardLayer(command.value)
                KeyCommandTypes.NEXT_PAGE -> applyState(engine.changePage(backward = false))
                KeyCommandTypes.PREVIOUS_PAGE -> applyState(engine.changePage(backward = true))
                KeyCommandTypes.RESET -> {
                    if (handwritingController.hasSessionActivity) {
                        handwritingController.onResetRequested()
                    }
                    if (inputAvailable) applyState(engine.reset())
                }
                KeyCommandTypes.RIME_SCHEMA -> {
                    val schemaId = command.value.orEmpty()
                    val packageKey = command.fallbackValue
                    val select = {
                        if (packageKey == null) selectRimeSchema(schemaId) else selectRimePackageSchema(packageKey, schemaId)
                    }
                    val view = keyboardView
                    if (view?.rimePanelOpen == true) {
                        val generation = editorUpdateGeneration
                        view.selectRimeSchemaAfterFrame(command) {
                            if (view === keyboardView && generation == editorUpdateGeneration && inputViewShown && inputAvailable) select()
                        }
                    } else select()
                }
                KeyCommandTypes.RIME_OPTION -> if (keyboardView?.rimeSchemaSelectionPending != true) setRimeOption(
                    command.value.orEmpty(),
                    command.fallbackValue,
                )
                KeyCommandTypes.EDIT -> handleEditAction(command.value.orEmpty(), command.fallbackValue)
                KeyCommandTypes.ONE_HANDED -> toggleOneHandedKeyboard()
                KeyCommandTypes.FLOATING -> toggleFloatingKeyboard()
                KeyCommandTypes.DISMISS_KEYBOARD -> {
                    syncHandwritingFullScreenState(reapplyPresentation = false, forceExit = true)
                    requestHideSelf(0)
                }
                KeyCommandTypes.PANEL -> Unit
            }
        } finally {
            pendingKeystrokeStartNs = 0L
        }
    }

    override fun onCandidate(index: Int, global: Boolean) {
        onUserInteraction()
        if (!inputAvailable) {
            showUnavailableMessage()
            return
        }
        applyState(
            if (global) {
                engine.selectCandidateGlobal(index, nativeOnly = true)
            } else {
                engine.selectCandidate(index)
            }
        )
    }

    override fun onCloudCandidate(candidate: KeytaoCandidate) {
        if (canUseCloudBar() && candidate in engine.state().cloudCandidates) {
            onCandidate(candidate.index, global = false)
        }
    }

    override fun onDismissCloudPrediction() {
        dismissPostCommitPrediction()
    }

    override fun onPredictionInUse() {
        if (::engine.isInitialized && engine.nativeReady) {
            engine.markPredictionInUse()
        }
    }

    override fun onForgetHabitSuggestion(text: String) {
        if (text.isEmpty() || editorUpdatePending || !::engine.isInitialized || !engine.nativeReady) return
        val next = engine.forgetHabitSuggestion(text) ?: return
        currentState = next.withoutTransientCommit()
        keyboardView?.updateState(currentState)
    }

    override fun onMemoryReminderLoginTapped() {
        memoryReminderController.onLoginTapped()
    }

    private fun canShowMemoryReminderNow(): Boolean {
        val view = keyboardView
        if (serviceDestroyed || !inputViewShown || view?.isShown == false || editorUpdatePending) return false
        if (!isNormalTextFieldForMemoryReminder(currentEditorInputType, privacyMode)) return false
        val hasComposition = currentState.hasComposition ||
            currentState.candidatePanel.candidates.isNotEmpty() ||
            handwritingController.hasActiveCandidates ||
            handwritingController.hasActiveStrokesOrWait
        val hasCompetingUi = (currentState.cloudCandidates.isNotEmpty() && !isEnglishMode()) ||
            keyboardHost?.aiPanel != null ||
            currentState.hasVisiblePrediction ||
            voiceInput.state != KeytaoVoiceInput.State.IDLE ||
            isWordCardVisible() ||
            view?.hasCompetingBarContentForMemoryReminder() == true
        return !hasComposition && !hasCompetingUi
    }

    private fun scheduleMemoryReminderCheck() {
        if (!::engine.isInitialized || !inputViewShown || serviceDestroyed) return
        val windowVisible = keyboardView?.isShown == true
        val generation = memoryReminderController.beginBackgroundCheck(
            canShow = canShowMemoryReminderNow(),
            windowVisible = windowVisible,
        ) ?: return
        engine.runInBackground {
            engine.syncInputHabits()
            val step = engine.memoryReminderStep()
            mainHandler.post {
                if (serviceDestroyed) return@post
                memoryReminderController.onBackgroundCheckResult(
                    generation = generation,
                    step = step,
                    canShow = canShowMemoryReminderNow(),
                )
            }
        }
    }

    override fun isCloudSuggestionsAllowed(): Boolean = canUseCloudBar()

    override fun refreshCloudPredictionState(): KeytaoImeState? {
        if (serviceDestroyed || editorUpdatePending || !::engine.isInitialized || !engine.nativeReady) {
            return null
        }
        val state = engine.state()
        currentState = state
        return state
    }

    override fun onHandwritingPadVisibilityChanged(visible: Boolean) {
        updateHandwritingControllerSurfaceVisibility()
    }

    override fun onHandwritingFullScreenExpandTapped() {
        onUserInteraction()
        handwritingScreenOff = false
        if (handwritingControllerDelegate.isInitialized() && handwritingController.hasActiveStrokesOrWait) {
            return
        }
        keyboardLayoutStateStore.handwritingFullScreen = true
        syncHandwritingFullScreenState()
    }

    override fun onHandwritingFullScreenBackTapped() {
        onUserInteraction()
        val ctrl = if (handwritingControllerDelegate.isInitialized()) handwritingController else null
        handwritingFullScreenExit.requestExit(ctrl) {
            exitHandwritingFullScreenByUser()
        }
    }

    override fun onHandwritingSurfaceContextChanged() {
        syncHandwritingFullScreenState()
    }

    override fun onHandwritingPadAreaSizeChanged() {
        if (handwritingControllerDelegate.isInitialized()) {
            handwritingController.onFieldChanged()
        }
    }

    private fun exitHandwritingFullScreenByUser() {
        handwritingFullScreenExit.clear()
        keyboardLayoutStateStore.handwritingFullScreen = false
        syncHandwritingFullScreenState(
            reapplyPresentation = inputViewShown && !windowHidden && !handwritingScreenOff && !creatingInputView,
        )
    }

    private fun isHandwritingWritingSurfaceVisible(): Boolean =
        keyboardView?.isHandwritingPadVisible() == true ||
            (handwritingFullScreenActive && keyboardHost?.handwritingOverlayView != null)

    private fun updateHandwritingControllerSurfaceVisibility() {
        if (!handwritingControllerDelegate.isInitialized() && keyboardView?.hasHandwritingLayout() != true) return
        handwritingController.onPadVisibleChanged(isHandwritingWritingSurfaceVisible())
    }

    private fun handleHandwritingFullScreenBack(): Boolean {
        val hasInk = (keyboardHost?.handwritingOverlayView?.hasInk == true) ||
            (handwritingControllerDelegate.isInitialized() && handwritingController.hasActiveStrokesOrWait)
        return when (resolveHandwritingFullScreenBack(handwritingFullScreenActive, hasInk)) {
            HandwritingFullScreenBackOutcome.NOT_HANDLED -> false
            HandwritingFullScreenBackOutcome.CONSUMED_NO_OP_INK_PRESENT -> true
            HandwritingFullScreenBackOutcome.CONSUMED_EXIT_TO_KEYBOARD_AREA -> {
                exitHandwritingFullScreenByUser()
                true
            }
        }
    }

    private fun registerHandwritingFullScreenGuards() {
        if (handwritingScreenOffReceiver == null && !serviceDestroyed) {
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    if (intent?.action == Intent.ACTION_SCREEN_OFF) {
                        handwritingScreenOff = true
                        if (handwritingControllerDelegate.isInitialized()) {
                            handwritingController.onKeyboardHidden()
                        }
                        syncHandwritingFullScreenState(reapplyPresentation = true, forceExit = true)
                    }
                }
            }
            runCatching {
                ContextCompat.registerReceiver(
                    this,
                    receiver,
                    IntentFilter(Intent.ACTION_SCREEN_OFF),
                    ContextCompat.RECEIVER_NOT_EXPORTED,
                )
                handwritingScreenOffReceiver = receiver
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && handwritingBackInvokedCallback == null) {
            val dispatcher = window?.window?.onBackInvokedDispatcher ?: return
            val callback = android.window.OnBackInvokedCallback {
                handleHandwritingFullScreenBack()
            }
            runCatching {
                dispatcher.registerOnBackInvokedCallback(
                    android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT,
                    callback,
                )
                handwritingBackInvokedCallback = callback
            }
        }
    }

    private fun unregisterHandwritingFullScreenGuards() {
        handwritingScreenOffReceiver?.let { receiver ->
            handwritingScreenOffReceiver = null
            runCatching { unregisterReceiver(receiver) }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val callback = handwritingBackInvokedCallback as? android.window.OnBackInvokedCallback
            handwritingBackInvokedCallback = null
            if (callback != null) {
                runCatching {
                    window?.window?.onBackInvokedDispatcher?.unregisterOnBackInvokedCallback(callback)
                }
            }
        }
    }

    private fun syncHandwritingFullScreenState(
        reapplyPresentation: Boolean = true,
        forceExit: Boolean = false,
    ) {
        if (syncingHandwritingFullScreen) return
        val host = keyboardHost
        val view = keyboardView
        if (host == null || view == null) {
            handwritingFullScreenActive = false
            handwritingFullScreenExit.clear()
            if (handwritingControllerDelegate.isInitialized()) {
                handwritingController.cancelPendingExpandCandidates()
            }
            unregisterHandwritingFullScreenGuards()
            return
        }
        if (!handwritingFullScreenActive &&
            host.handwritingOverlayView == null &&
            !handwritingPresentationRestoreNeeded &&
            !view.hasHandwritingLayout()
        ) {
            return
        }
        val desiredActive = if (forceExit || serviceDestroyed) {
            false
        } else {
            val density = resources.displayMetrics.density.coerceAtLeast(0.5f)
            val baseConfig = baseKeyboardConfig ?: loadPresentationConfig()
            val screen = resources.configuration
            val wide = screen.smallestScreenWidthDp >= 600 && screen.screenWidthDp >= 600
            val fullBarConfig = when {
                presentationIsLandscape && !wide && screen.screenHeightDp in 1 until 600 ->
                    baseConfig.fittedToCompactLandscape(screen.screenHeightDp)
                else -> baseConfig.fittedToDefaultHeight(screen.screenHeightDp, wide)
            }
            val fullBottomInsetDp = resolveKeyboardBottomInsetDp(
                systemBottomInsetDp,
                navigationBottomInsetDp,
                fullBarConfig.keyboardBottomInsetDp,
                keyboardLayoutStateStore.flushBottom,
            )
            val bottomBarHeightDp = view.handwritingFullScreenBottomBarHeightDp(
                targetConfig = fullBarConfig,
                targetBottomInsetDp = fullBottomInsetDp,
            )
            val availW: Float
            val availH: Float
            if (host.width > 0 && host.height > 0) {
                availW = host.width / density
                availH = host.height / density - bottomBarHeightDp
            } else {
                availW = resources.configuration.screenWidthDp.toFloat()
                availH = resources.configuration.screenHeightDp.toFloat() - bottomBarHeightDp
            }
            val eligible = shouldActivateHandwritingFullScreen(
                HandwritingFullScreenEligibilityInput(
                    userPreferredFullScreen = keyboardLayoutStateStore.handwritingFullScreen,
                    modelReady = handwritingControllerDelegate.isInitialized() &&
                        handwritingController.uiState.modelState == HandwritingModelState.READY,
                    hasHandwritingLayout = view.hasHandwritingLayout(),
                    isWritingLayer = view.isHandwritingWritingLayerActive(),
                    inputViewShown = inputViewShown,
                    windowHidden = windowHidden,
                    screenOff = handwritingScreenOff,
                    candidateStripOnly = candidateStripOnly,
                    candidatePanelExpanded = view.isHandwritingPanelOrOverlayBlocking(),
                    emojiSearchActive = emojiSearchQuery != null,
                    voiceActive = voiceInput.state != KeytaoVoiceInput.State.IDLE,
                    aiPanelOpen = host.aiPanel != null,
                    wordCardShowing = quickAddPopup?.isShowing == true,
                    packageSwitcherOpen = currentState.isPackageSwitcher,
                    availableLayerWidthDp = availW,
                    availableLayerHeightDp = availH,
                ),
            )
            if (eligible && !handwritingFullScreenActive &&
                handwritingControllerDelegate.isInitialized() &&
                handwritingController.hasActiveStrokesOrWait
            ) {
                false
            } else {
                eligible
            }
        }
        if (desiredActive == handwritingFullScreenActive) {
            if (desiredActive && host.handwritingOverlayView == null) {
                val theme = presentedTheme ?: resolvePresentationTheme()
                host.setHandwritingOverlayVisible(true, theme, view.handwritingStrokeBuffer, handwritingOverlayListener)
                registerHandwritingFullScreenGuards()
            } else if (!desiredActive && handwritingPresentationRestoreNeeded && reapplyPresentation && !serviceDestroyed) {
                val theme = presentedTheme ?: resolvePresentationTheme()
                baseKeyboardConfig?.let { applyKeyboardPresentation(it, keyboardLayoutState, resolvedTheme = theme) }
            }
            updateHandwritingControllerSurfaceVisibility()
            return
        }
        syncingHandwritingFullScreen = true
        try {
            handwritingFullScreenActive = desiredActive
            val theme = presentedTheme ?: resolvePresentationTheme()
            if (desiredActive) {
                handwritingFullScreenExit.clear()
                handwritingPresentationRestoreNeeded = false
                view.setHandwritingFullScreenMode(true)
                host.setHandwritingOverlayVisible(true, theme, view.handwritingStrokeBuffer, handwritingOverlayListener)
                registerHandwritingFullScreenGuards()
                if (reapplyPresentation) {
                    baseKeyboardConfig?.let { applyKeyboardPresentation(it, keyboardLayoutState, resolvedTheme = theme) }
                }
            } else {
                if (handwritingFullScreenExit.consumeExitRequestedOnFullScreenExit()) {
                    keyboardLayoutStateStore.handwritingFullScreen = false
                }
                if (handwritingControllerDelegate.isInitialized()) {
                    handwritingController.cancelPendingExpandCandidates()
                }
                host.setHandwritingOverlayVisible(false, theme, view.handwritingStrokeBuffer, handwritingOverlayListener)
                unregisterHandwritingFullScreenGuards()
                view.setHandwritingFullScreenMode(false)
                if (handwritingControllerDelegate.isInitialized() &&
                    (handwritingController.hasActiveStrokesOrWait || !view.handwritingStrokeBuffer.isEmpty)
                ) {
                    handwritingController.onFieldChanged()
                }
                if (!view.handwritingStrokeBuffer.isEmpty) {
                    view.clearHandwritingStrokes()
                }
                if (reapplyPresentation && !serviceDestroyed) {
                    baseKeyboardConfig?.let { applyKeyboardPresentation(it, keyboardLayoutState, resolvedTheme = theme) }
                } else {
                    handwritingPresentationRestoreNeeded = true
                }
            }
            host.requestInsetsAfterLayout()
            host.requestLayout()
            window?.window?.decorView?.requestLayout()
            updateHandwritingControllerSurfaceVisibility()
        } finally {
            syncingHandwritingFullScreen = false
        }
    }

    override fun onHandwritingStrokeDown(x: Float, y: Float, padWidth: Float, padHeight: Float): Boolean {
        memoryReminderController.onKeyPressed()
        onUserInteraction()
        return handwritingController.onStrokeDown(x, y)
    }

    override fun onHandwritingStrokeUp() {
        handwritingController.onStrokeUp()
    }

    override fun onHandwritingStrokeCancel() {
        handwritingController.onStrokeCancel()
    }

    override fun onHandwritingDownloadButtonTapped() {
        onUserInteraction()
        handwritingController.onDownloadButtonTapped()
    }

    override fun onHandwritingCandidateSelected(index: Int) {
        onUserInteraction()
        handwritingController.onSelectCandidate(index)
    }

    override fun onBeforeHandwritingKeyAction(action: () -> Unit): Boolean {
        return handwritingController.onBeforeKeyCommit(action)
    }

    override fun onBeforeHandwritingExpandCandidates(action: () -> Unit): Boolean {
        if (!handwritingControllerDelegate.isInitialized()) return false
        return prepareHandwritingFullScreenExpandCandidates(
            controller = handwritingController,
            fullScreenActive = handwritingFullScreenActive,
            openPanel = action,
        )
    }

    override fun onKeyboardSizeChanged() {
        pendingWordCardQueue.clear()
        dismissQuickAddPopup()
    }

    override fun onKeyboardPositionChanged() {
        if (quickAddPopup?.isShowing == true) {
            quickAddPopup?.updatePlacement(
                cursorLineTop = cursorLineTopInWindow,
                cursorLineBottom = cursorLineBottomInWindow,
                floatingCodeTop = visibleFloatingCodeTop(),
            )
        }
    }

    private fun canUseCloudBar(): Boolean {
        if (handwritingController.hasActiveCandidates || handwritingController.hasActiveStrokesOrWait) {
            return false
        }
        return canShowAiSuggestions(
            AiRowAvailabilityInput(
                serviceDestroyed = serviceDestroyed,
                inputViewShown = inputViewShown && !windowHidden,
                editorUpdatePending = editorUpdatePending,
                inputAvailable = inputAvailable,
                hasInputConnection = currentInputConnection != null,
                privacyAllowsAi = privacyMode.allowsAi &&
                    (currentState.predictionSource != "habit" || privacyMode.allowsLearning),
                directInputEditor = directInputEditor,
                searchActive = emojiSearchQuery != null,
                aiPanelOpen = keyboardHost?.aiPanel != null,
                wordCardOpen = isWordCardVisible(),
                voiceBarOpen = voiceInput.state != KeytaoVoiceInput.State.IDLE,
                clipboardSuggestionsVisible = keyboardView?.hasRecentClipboardSuggestions() == true,
                englishMode = isEnglishMode(),
            ),
        )
    }

    private fun dismissPostCommitPrediction() {
        if (!currentState.hasVisiblePrediction || editorUpdatePending || !engine.nativeReady) return
        currentState = engine.clearComposition().withoutTransientCommit()
        keyboardView?.updateState(currentState)
    }

    private fun discardPredictionAfterHostDelete() {
        if (editorUpdatePending || composing || currentState.hasComposition) return
        engine.discardPredictionAfterDelete()
        if (currentState.hasVisiblePrediction) {
            currentState = engine.state()
            keyboardView?.updateState(currentState)
        }
    }

    private fun invalidatePredictionBeforeHostEdit() {
        if (editorUpdatePending || composing || currentState.hasComposition) return
        engine.invalidatePredictionContext()
        if (currentState.hasVisiblePrediction) {
            currentState = engine.state()
            keyboardView?.updateState(currentState)
        }
    }

    override fun onBeforeDirectInsertPage() {
        commitCompositionBeforeDirectInput()
    }

    override fun onEmojiSearchRequested(active: Boolean) {
        if (active == (emojiSearchQuery != null)) return
        if (active) {
            dismissQuickAddPopup()
            commitCompositionBeforeDirectInput()
            cancelVoiceInput()
            closeAiPanel(animated = false)
            selectionModeActive = false
            doubleSpacePeriodTracker.reset()
            searchLanguageSession.enter(isEnglishMode())
            searchMutatedEngineMode = false
            searchSavedEngineAsciiMode = currentState.asciiMode
            searchSavedSchemaId = currentState.schemaId.takeIf(String::isNotBlank) ?: currentRimeSchemaId
            emojiSearchQuery = ""
        } else {
            if (searchLanguageSession.active && !searchLanguageSession.searchEnglishMode) {
                releasingPreviousInput = true
                try {
                    keyboardView?.releaseChordTouches()
                    releaseHardwareChordKeys()
                } finally {
                    releasingPreviousInput = false
                }
            }
            val restoreEnglish = searchLanguageSession.exit()
            emojiSearchQuery = null
            currentState = if (!editorUpdatePending && ::engine.isInitialized && engine.nativeReady) {
                engine.clearComposition().withoutTransientCommit()
            } else KeytaoImeState.empty(asciiMode = currentState.asciiMode)
            composing = false
            if (searchMutatedEngineMode) {
                searchMutatedEngineMode = false
                if (!editorUpdatePending && ::engine.isInitialized && engine.nativeReady) {
                    if (usesEnglishSchema() && searchSavedSchemaId == englishSchemaId && restoreEnglish) {
                        applyModeChange("ascii")
                    } else {
                        currentState = engine.setAsciiMode(searchSavedEngineAsciiMode).withoutTransientCommit()
                    }
                }
            }
        }
        keyboardView?.updateUnifiedSearch(emojiSearchQuery, searchLanguageSession.searchEnglishMode)
        keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
        keyboardView?.updateState(currentState)
        syncFloatingCodeView()
        refreshVoiceInput()
        baseKeyboardConfig?.let { applyKeyboardPresentation(it, keyboardLayoutState) }
    }

    override fun onUnifiedSearchClearQuery() {
        if (emojiSearchQuery == null) return
        if (currentState.hasComposition && !editorUpdatePending && ::engine.isInitialized && engine.nativeReady) {
            currentState = engine.clearComposition().withoutTransientCommit()
            composing = false
        }
        emojiSearchQuery = ""
        keyboardView?.updateState(currentState)
        keyboardView?.updateUnifiedSearch(emojiSearchQuery, searchLanguageSession.searchEnglishMode)
    }

    override fun onUnifiedSearchToggleLanguage() {
        if (emojiSearchQuery == null || !searchLanguageSession.active) return
        val toggle = searchLanguageSession.toggleWithChordRelease(
            hasComposition = currentState.hasComposition || composing,
        ) {
            releasingPreviousInput = true
            try {
                keyboardView?.releaseChordTouches()
                releaseHardwareChordKeys()
            } finally {
                releasingPreviousInput = false
            }
        }
        if (toggle.dropComposition && !editorUpdatePending && ::engine.isInitialized && engine.nativeReady) {
            currentState = engine.clearComposition().withoutTransientCommit()
            composing = false
        }
        if (!toggle.searchEnglishMode && !editorUpdatePending && ::engine.isInitialized && engine.nativeReady) {
            val needSchemaSwitch = usesEnglishSchema() && englishSchemaId != null &&
                (currentState.schemaId.takeIf(String::isNotBlank) ?: currentRimeSchemaId) == englishSchemaId
            if (needSchemaSwitch || currentState.asciiMode) {
                if (!searchMutatedEngineMode) {
                    searchMutatedEngineMode = true
                    searchSavedEngineAsciiMode = currentState.asciiMode
                    searchSavedSchemaId = currentState.schemaId.takeIf(String::isNotBlank) ?: currentRimeSchemaId
                }
                if (needSchemaSwitch) {
                    applyModeChange("chinese")
                } else {
                    currentState = engine.setAsciiMode(false).withoutTransientCommit()
                }
            }
        }
        keyboardView?.updateState(currentState)
        keyboardView?.updateUnifiedSearch(emojiSearchQuery, searchLanguageSession.searchEnglishMode)
    }

    override fun onEmojiSearchResult(emoji: String) {
        if (emojiSearchQuery == null || emoji.isBlank()) return
        invalidatePredictionBeforeHostEdit()
        if (hostInputGate.commitSearchResult(currentInputConnection, emoji)) {
            rememberCommit(emoji)
        }
    }

    override fun onCandidateIsUserPhrase(index: Int): Boolean {
        return inputAvailable && privacyMode.allowsCandidateWordActions && engine.candidateIsUserPhrase(index)
    }

    override fun candidateWordTarget(index: Int): CandidateWordTarget? {
        if (!inputAvailable || !privacyMode.allowsCandidateWordActions) return null
        return engine.candidateWordTarget(index)?.takeIf { it.schema == currentState.schemaId }
    }

    override fun onCandidateWordAction(index: Int, target: CandidateWordTarget, action: String) {
        if (target != candidateWordTarget(index)) {
            keyboardView?.showMessage("候选词已变化，请重新选择")
            return
        }
        val request = mapOf(
            "action" to action,
            "packageKey" to target.packageKey,
            "schema" to target.schema,
            "word" to target.word,
            "code" to target.code,
        )
        if (openWordWindow(request)) {
            applyState(engine.clearComposition().withoutTransientCommit())
        }
    }

    override fun onDeleteCandidate(index: Int): Boolean {
        if (!privacyMode.allowsCandidateWordActions) return false
        onUserInteraction()
        if (!inputAvailable) {
            showUnavailableMessage()
            return false
        }
        val (state, deleted) = engine.deleteCandidate(index)
        applyState(state)
        keyboardView?.showMessage(if (deleted) "已删除用户词" else "未能删除用户词")
        return deleted
    }

    override fun onDismissKeyboard() {
        syncHandwritingFullScreenState(reapplyPresentation = false, forceExit = true)
        requestHideSelf(0)
    }

    override fun onRequestExpandCandidates(callback: (List<KeytaoCandidate>) -> Unit) {
        onUserInteraction()
        if (!inputAvailable) {
            showUnavailableMessage()
            callback(emptyList())
            return
        }
        candidateExecutor.execute {
            val candidates = engine.allCandidates(expandedCandidateLimit)
            mainHandler.post {
                callback(candidates)
            }
        }
    }

    override fun onRequestClipboardHistory(callback: (List<ClipboardEntry>) -> Unit) {
        if (!clipboardHistoryVisible) {
            callback(emptyList())
            return
        }
        rememberCurrentClipboard(suggest = false)
        callback(clipboardEntries())
    }

    override fun onDeleteClipboardEntry(key: String, media: Boolean) {
        if (!clipboardHistoryVisible) return
        if (media) {
            val item = clipboardMedia.firstOrNull { "media:${it.id}" == key } ?: return
            clipboardMedia.remove(item)
            item.file.delete()
            clipboardHistory.remove(key, media = true)
            item.sourceFingerprint?.let { fp ->
                deletedClipboardMarks.markDeleted(fp)
                lastSeenClipboardMediaFingerprints.add(fp)
                lastClipboardMediaFingerprint = fp
            }
            persistClipboardHistory()
            logClipboardMedia()
            if (inputViewShown) {
                keyboardView?.clearRecentClipboardSuggestion()
                offerCurrentClipboardSuggestionOnShow()
            }
            return
        }
        // History is de-duplicated on insert, so text identity is stable while
        // the asynchronously rendered panel index may already be stale.
        clipboardHistory.remove(key)
        if (lastCapturedTextOffer?.text == key) lastCapturedTextOffer = null
        // Never call primaryClip on delete: record the content fingerprint directly.
        deletedClipboardMarks.markDeleted(clipboardTextFingerprint(key))
        persistClipboardHistory()
        if (inputViewShown) {
            keyboardView?.clearRecentClipboardSuggestion()
            offerCurrentClipboardSuggestionOnShow()
        }
    }

    override fun onClearClipboardHistory() {
        if (!clipboardHistoryVisible) return
        cancelClipboardCaptures()
        clearPendingClipboardQueue()
        lastCapturedTextOffer = null
        // Record fingerprints of all unpinned entries being cleared without reading primaryClip.
        val unpinnedMarks = mutableListOf<String>()
        clipboardHistory.items.filterNot { it.pinned }.forEach { item ->
            if (item.isMedia) {
                val fp = item.sourceFingerprint
                    ?: clipboardMedia.firstOrNull { "media:${it.id}" == item.key }?.sourceFingerprint
                if (!fp.isNullOrBlank()) unpinnedMarks.add(fp)
            } else {
                item.text?.let { unpinnedMarks.add(clipboardTextFingerprint(it)) }
            }
        }
        deletedClipboardMarks.markDeletedAll(unpinnedMarks)
        val desc = runCatching { clipboardManager?.primaryClipDescription }.getOrNull()
        val descTimestamp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) desc?.timestamp ?: 0L else 0L
        if (descTimestamp > 0L) {
            lastObservedClipTimestamp = descTimestamp
        }
        clipboardHistory.clearUnpinned()
        lastSeenClipboardMediaFingerprints.clear()
        lastSeenClipboardMedia = null
        persistClipboardHistory()
        if (inputViewShown) keyboardView?.clearRecentClipboardSuggestion()
    }

    override fun onIsClipboardEntryPinned(key: String, media: Boolean): Boolean =
        clipboardHistory.isPinned(key, media)

    override fun onToggleClipboardPin(key: String, media: Boolean) {
        if (!clipboardHistoryVisible) return
        if (!clipboardHistory.togglePin(key, media, maxBytes = clipboardHistoryItemsMaxBytes)) {
            Toast.makeText(this, "置顶空间已满，请先取消部分置顶", Toast.LENGTH_SHORT).show()
            return
        }
        persistClipboardHistory()
    }

    override fun onCommitClipboardMedia(key: String) {
        discardPendingHostBackspace()
        if (!clipboardHistoryVisible) return
        if (currentState.hasComposition || composing) return
        val item = clipboardMedia.firstOrNull { "media:${it.id}" == key } ?: return
        val uri = runCatching {
            FileProvider.getUriForFile(this, "$packageName.fileprovider", item.file)
        }.getOrNull() ?: return
        val editor = currentInputEditorInfo
        val connection = hostInputGate.hostConnection(currentInputConnection)
        if (editor != null && connection != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.N_MR1 &&
            mimeAccepted(item.mime, EditorInfoCompat.getContentMimeTypes(editor))
        ) {
            commitCompositionBeforeDirectInput()
            val info = InputContentInfoCompat(uri, ClipDescription(item.name, arrayOf(item.mime)), null)
            val committed = runCatching {
                InputConnectionCompat.commitContent(
                    connection, editor, info,
                    InputConnectionCompat.INPUT_CONTENT_GRANT_READ_URI_PERMISSION, null,
                )
            }.getOrDefault(false)
            if (committed) return
        }
        val copied = runCatching {
            val manager = clipboardManager ?: return@runCatching false
            manager.setPrimaryClip(ClipData.newUri(contentResolver, item.name, uri))
            true
        }.getOrDefault(false)
        keyboardView?.showMessage(
            if (copied) "已复制到系统剪贴板，请在输入框长按粘贴" else "复制到系统剪贴板失败",
        )
    }

    override fun onConsumeClipboardSuggestion(key: String, timestamp: Long) {
        recordConsumedClipboardOffer(key, timestamp)
    }

    override fun onDismissClipboardSuggestions(offers: List<Pair<String, Long>>) {
        offers.forEach { (key, timestamp) -> recordConsumedClipboardOffer(key, timestamp) }
    }

    override fun onSettingPreview(key: String, value: String) {
        val next = applySettingToConfig(baseKeyboardConfig ?: loadPresentationConfig(), key, value)
            ?: return
        baseKeyboardConfig = next
        applyKeyboardPresentation(next, keyboardLayoutState)
    }

    override fun onSettingChanged(key: String, value: String) {
        if (key == "accentColor" || key == "colorScheme") {
            persistThemeSetting(key, value)
            return
        }
        if (key == "theme") {
            engine.runInBackground {
                val themePath = KeytaoAndroidPaths.themeFileOrNull(this)?.absolutePath
                val applied = KeytaoNativeBridge.applyTheme(themePath, value)
                mainHandler.post {
                    if (serviceDestroyed) return@post
                    if (applied) {
                        KeytaoThemeResolver.invalidate()
                        updatePresentedTheme(resolvePresentationTheme())
                        keyboardView?.markCurrentTheme(value)
                    } else {
                        showRimePanelError("切换主题失败")
                    }
                }
            }
            return
        }
        if (key == "keyboardProfile" || key == "keyboardProfileCycle") {
            val keyboardFile = KeytaoAndroidPaths.keyboardFileOrNull(this) ?: run {
                showUnavailableMessage()
                return
            }
            val targetId = if (key == "keyboardProfileCycle") {
                val listJson = KeytaoNativeBridge.listKeyboardsJson(keyboardFile.absolutePath)
                val ids = runCatching {
                    val arr = org.json.JSONArray(listJson ?: "[]")
                    (0 until arr.length()).mapNotNull { arr.optJSONObject(it)?.optString("id")?.takeIf(String::isNotBlank) }
                }.getOrDefault(emptyList())
                if (ids.size <= 1) return
                val idx = ids.indexOf(value)
                ids[(idx + 1) % ids.size]
            } else {
                value
            }
            if (!KeytaoNativeBridge.applyKeyboard(keyboardFile.absolutePath, targetId)) {
                keyboardView?.showMessage("切换键盘方案失败", durationMs = 2500L)
                return
            }
            dropFloatingCompositionIfOpen()
            handwritingController.onKeyboardSwitched()
            KeytaoAndroidImeConfig.invalidateCache()
            val reloaded = loadPresentationConfig()
            baseKeyboardConfig = reloaded
            applyKeyboardPresentation(reloaded, keyboardLayoutState)
            if (keyboardView?.rimePanelOpen == true) {
                keyboardView?.updateKeyboardOptions(loadKeyboardOptions(currentRimeSchemaId))
            }
            keyboardView?.showMessage("已切换：${reloaded.keyboardName}", durationMs = 2000L)
            refreshRimeOptions(inBackground = true)
            return
        }
        if (key == "reset") {
            val themeFile = KeytaoAndroidPaths.themeFileOrNull(this) ?: run {
                showUnavailableMessage()
                return
            }
            val configWritten = KeytaoAndroidImeConfig.persistSettings(this, defaultPanelSettingsPatch())
            if (configWritten) {
                val next = loadPresentationConfig()
                baseKeyboardConfig = next
                applyKeyboardPresentation(next, keyboardLayoutState)
            }
            val themeWritten = KeytaoNativeBridge.writeThemeAppearance(
                themeFile.absolutePath,
                "auto",
                "",
                -1f,
                "",
            )
            KeytaoThemeResolver.invalidate()
            updatePresentedTheme(resolvePresentationTheme())
            if (!configWritten || !themeWritten) {
                keyboardView?.showMessage("键盘内设置恢复失败", durationMs = 2500L)
            }
            return
        }
        val patch = settingPatch(key, value) ?: return
        if (!KeytaoAndroidImeConfig.persistSettings(this, mapOf(key to patch))) {
            keyboardView?.showMessage("设置保存失败", durationMs = 2500L)
        }
    }

    private fun persistThemeSetting(key: String, value: String) {
        val themeFile = KeytaoAndroidPaths.themeFileOrNull(this) ?: run {
            showUnavailableMessage()
            return
        }
        val currentScheme = keyboardView?.currentThemeColorScheme() ?: "auto"
        val colorScheme = if (key == "colorScheme") value else currentScheme
        val accent = if (key == "accentColor") value else null
        if (!KeytaoNativeBridge.writeThemeUi(
                themeFile.absolutePath,
                colorScheme,
                accent,
            )) {
            keyboardView?.showMessage("主题设置保存失败")
            return
        }
        KeytaoThemeResolver.invalidate()
        updatePresentedTheme(resolvePresentationTheme())
    }

    private fun settingPatch(key: String, value: String): Any? = when (key) {
        // The standard height means "not set" in this file, so the slider stores its neighbour.
        "keyboardHeightDp" -> value.toFloatOrNull()?.roundToInt()?.let {
            if (it == KeytaoAndroidImeConfig.defaultKeyAreaHeightDp) it + 1 else it
        }
        "haptics.intensity" -> value.toFloatOrNull()?.roundToInt()?.let {
            if (it == KeytaoAndroidImeConfig.unchosenHapticIntensity) it + 1 else it
        }
        "candidateBarHeightDp", "keySoundVolume" -> value.toFloatOrNull()?.roundToInt()
        "candidateFontScale" -> value.toFloatOrNull()
        "keyHintVisible", "mnemonicHintsEnabled", "numberRowEnabled", "haptics.enabled", "keySoundEnabled", "keyPreviewEnabled" ->
            value.toBooleanStrictOrNull()
        else -> null
    }

    private fun applySettingToConfig(
        current: KeytaoAndroidImeConfig,
        key: String,
        value: String,
    ): KeytaoAndroidImeConfig? {
        return when (key) {
            "keyboardHeightDp" -> current.copy(
                keyboardHeightDp = value.toFloatOrNull()?.roundToInt()?.coerceIn(160, 420) ?: return null,
                hasCustomKeyboardHeight = true,
            )
            "candidateBarHeightDp" -> current.copy(candidateBarHeightDp = value.toFloatOrNull()?.roundToInt()?.coerceIn(36, 96) ?: return null)
            "candidateFontScale" -> current.copy(candidateFontScale = value.toFloatOrNull()?.coerceIn(0.8f, 1.4f) ?: return null)
            "keyHintVisible" -> current.copy(keyHintVisible = value.toBooleanStrictOrNull() ?: return null)
            "mnemonicHintsEnabled" -> current.copy(mnemonicHintsEnabled = value.toBooleanStrictOrNull() ?: return null)
            "numberRowEnabled" -> current.copy(numberRowEnabled = value.toBooleanStrictOrNull() ?: return null)
            "haptics.enabled" -> current.copy(hapticsEnabled = value.toBooleanStrictOrNull() ?: return null)
            "haptics.intensity" -> current.copy(hapticIntensity = value.toFloatOrNull()?.roundToInt()?.coerceIn(1, 100) ?: return null)
            "keySoundEnabled" -> current.copy(keySoundEnabled = value.toBooleanStrictOrNull() ?: return null)
            "keySoundVolume" -> current.copy(keySoundVolume = value.toFloatOrNull()?.roundToInt()?.coerceIn(0, 100) ?: return null)
            "keyPreviewEnabled" -> current.copy(keyPreviewEnabled = value.toBooleanStrictOrNull() ?: return null)
            else -> null
        }
    }

    private fun defaultPanelSettingsPatch(): Map<String, Any> = linkedMapOf(
        "candidateFontScale" to 1.0f,
        "keyHintVisible" to true,
        "mnemonicHintsEnabled" to false,
        "keyboardHeightDp" to JSONObject.NULL,
        "keyboardHeightScale" to JSONObject.NULL,
        "candidateBarHeightDp" to JSONObject.NULL,
        "numberRowEnabled" to false,
        "haptics.enabled" to true,
        "haptics.intensity" to KeytaoAndroidImeConfig.unchosenHapticIntensity,
        "keySoundEnabled" to false,
        "keySoundVolume" to 100,
        "keyPreviewEnabled" to true,
    )

    /** Sensitive or digits-only editors never build a composition. */
    private fun bypassesComposition(): Boolean {
        return !inputAvailable || !privacyMode.allowsComposing || directInputEditor
    }

    private fun handleTextInput(text: String, fallbackValue: String? = null) {
        if (text.isEmpty()) return
        // ascii_mode is not a bypass reason: the keyboard already resolved the
        // English variant of the key, librime's ascii_composer still has to see
        // it, and a rejected key falls back to the editor below.
        val fallbackText = fallbackValue ?: text
        if (quickAddPopup?.isEditingCode == true) {
            quickAddPopup?.appendText(fallbackText)
            return
        }
        if (emojiSearchQuery != null && isKeyPressEnglish()) {
            commitDirect(fallbackText)
            return
        }
        if (bypassesComposition()) {
            commitDirect(fallbackText)
            return
        }
        if (text.codePointCount(0, text.length) != 1) {
            commitDirect(fallbackText)
            return
        }

        val key = AndroidKeyMapper.fromText(text)
        if (key == null) {
            commitDirect(fallbackText)
            return
        }

        val result = engine.processKey(key.keyCode, key.modifiers)
        if (!result.accepted && !result.hasComposition) {
            // The key still has to reach the editor, but whatever Rime flushed
            // on its way to rejecting it goes in first.
            KeytaoRimeInput.applyRejectedResult(rimeKeySink, result)
            commitDirect(fallbackText)
        } else {
            applyState(result)
        }
    }

    private fun handleRimeInput(sequence: String, fallbackValue: String?) {
        if (sequence.isEmpty()) return
        val fallbackText = fallbackValue ?: sequence
        if (quickAddPopup?.isEditingCode == true) {
            quickAddPopup?.appendText(fallbackText)
            return
        }
        if (emojiSearchQuery != null && isKeyPressEnglish()) {
            commitDirect(fallbackText)
            return
        }
        // Same rule as handleTextInput: ascii_mode is not a bypass reason. Rime's
        // ascii_composer rejects the code in English mode and the driver below
        // falls back to the literal text.
        if (bypassesComposition()) {
            commitDirect(fallbackText)
            return
        }
        KeytaoRimeInput.feedSequence(rimeKeySink, sequence, fallbackText)
    }

    private val rimeKeySink = object : KeytaoRimeKeySink {
        override val hostComposing: Boolean get() = composing
        override val hasOpenComposition: Boolean get() = composing || currentState.hasComposition

        override fun canProcessText(text: String): Boolean = AndroidKeyMapper.fromText(text) != null

        override fun processText(text: String): KeytaoImeState? {
            val key = AndroidKeyMapper.fromText(text) ?: return null
            return engine.processKey(key.keyCode, key.modifiers)
        }

        override fun applyState(state: KeytaoImeState) {
            this@KeytaoInputMethodService.applyState(state)
        }

        override fun resetEngine() {
            engine.reset()
        }

        override fun commitDirect(text: String) {
            this@KeytaoInputMethodService.commitDirect(text)
        }
    }

    private fun resolveBackspaceDecision(
        hasComposition: Boolean = composing || currentState.hasComposition,
        hasSelection: Boolean = false,
    ): BackspaceDecision = KeytaoEditorPolicy.resolveBackspaceDecision(
        hasComposition = hasComposition,
        inputType = currentInputEditorInfo?.inputType ?: InputType.TYPE_NULL,
        hasKnownCursor = hasKnownCursor,
        hasSelection = hasSelection,
    )

    private fun sendBackspaceKeyEvents(count: Int): Boolean {
        backspaceRestoreStack.clear()
        backspaceGestureRestoreStart = 0
        restoreAllOnNextDirectionalRestore = false
        backspaceSelectionSession = null
        recentCommittedUnits.clear()
        selectionModeActive = false
        keyboardView?.showBackspaceDeletionPreview("")
        if (hostInputGate.hostConnection(currentInputConnection) == null) return false
        repeat(count.coerceIn(0, maxBackspaceGestureBatchCount)) {
            sendKeyStroke(KeyEvent.KEYCODE_DEL)
        }
        return true
    }

    private fun discardPendingHostBackspace(resetOutstanding: Boolean = false) {
        val hadOutstanding = outstandingHostBackspaces > 0
        if (resetOutstanding) {
            outstandingHostBackspaces = 0
            hostBackspaceGeneration++
        }
        if (pendingHostBackspace == null && !hadOutstanding) return
        pendingHostBackspace = null
        backspaceRestoreStack.clear()
        backspaceGestureRestoreStart = 0
        restoreAllOnNextDirectionalRestore = false
        recentCommittedUnits.clear()
        keyboardView?.showBackspaceDeletionPreview("")
    }

    private fun sendTrackedHostBackspace() {
        if (hostInputGate.hostConnection(currentInputConnection) == null) return
        outstandingHostBackspaces++
        val generation = ++hostBackspaceGeneration
        mainHandler.postDelayed({
            if (generation == hostBackspaceGeneration) {
                discardPendingHostBackspace(resetOutstanding = true)
            }
        }, hostBackspaceTimeoutMs)
        sendKeyStroke(KeyEvent.KEYCODE_DEL)
    }

    private fun reconcilePendingHostBackspace(
        oldSelStart: Int,
        oldSelEnd: Int,
        newSelStart: Int,
        newSelEnd: Int,
        hasComposition: Boolean,
    ) {
        // Overlapping or otherwise unprovable deletes remain outstanding until
        // timeout. Selection callbacks can be coalesced and cannot safely drain
        // a count one by one or identify which injected key they acknowledge.
        if (outstandingHostBackspaces > 1) {
            discardPendingHostBackspace()
            return
        }
        val snapshot = pendingHostBackspace ?: return
        if (hasComposition || newSelStart != newSelEnd ||
            oldSelStart != snapshot.selectionStart || oldSelEnd != snapshot.selectionStart
        ) {
            discardPendingHostBackspace()
            return
        }
        // An unchanged selection is not an acknowledgement of the delete key.
        if (newSelStart == snapshot.selectionStart) return
        if (!privacyMode.allowsTextRecall) {
            discardPendingHostBackspace()
            return
        }
        val connection = currentInputConnection
        val deleted = KeytaoEditorPolicy.reconcileHostBackspace(
            snapshot.beforeCursor, snapshot.selectionStart, newSelStart,
            connection?.getTextBeforeCursor(hostBackspaceContextLimit, 0)?.toString(),
            connection?.getTextAfterCursor(hostBackspaceContextLimit, 0)?.toString(),
            outstandingHostBackspaces,
        )
        if (deleted == null) {
            discardPendingHostBackspace()
            return
        }
        pendingHostBackspace = null
        outstandingHostBackspaces = 0
        hostBackspaceGeneration++
        backspaceRestoreStack.add(deleted)
        discardRecentCommittedSuffix(textUnits(deleted))
    }

    private fun deleteTrailingBracketTokenWithHost(): Boolean {
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return false
        if (selectionModeActive || !connection.getSelectedText(0).isNullOrEmpty()) return false
        val beforeCursor = connection.getTextBeforeCursor(hostBackspaceContextLimit, 0)
            ?.toString() ?: return false
        if (KeytaoEditorPolicy.trailingBracketTokenRange(beforeCursor) == null) return false
        // Read text and caret together: a previous repeat tick may have changed
        // the host between getTextBeforeCursor and this request.
        val extracted = connection.getExtractedText(ExtractedTextRequest().apply {
            hintMaxChars = hostBackspaceContextLimit
            hintMaxLines = 1
        }, 0)
        if (extracted != null && extracted.selectionStart != extracted.selectionEnd) return false
        val snapshotText = extracted?.text?.takeIf {
            extracted.partialStartOffset < 0 && extracted.startOffset >= 0 &&
                extracted.selectionStart in 0..it.length
        }?.subSequence(0, extracted.selectionStart)?.takeLast(hostBackspaceContextLimit)?.toString()
        if (snapshotText != null && KeytaoEditorPolicy.trailingBracketTokenRange(snapshotText) == null) {
            return false
        }
        restoreAllOnNextDirectionalRestore = false
        if (privacyMode.allowsTextRecall && snapshotText != null) {
            pendingHostBackspace = HostBackspaceSnapshot(
                extracted.startOffset + extracted.selectionStart, snapshotText,
            )
        } else {
            backspaceRestoreStack.clear()
            backspaceGestureRestoreStart = 0
            recentCommittedUnits.clear()
        }
        sendTrackedHostBackspace()
        return true
    }

    private fun handleBackspace() {
        if (handwritingController.onBackspace()) {
            return
        }
        if (currentState.isPackageSwitcher) {
            applyState(engine.processKey(AndroidKeyMapper.XK_BACK_SPACE, 0))
            return
        }
        if (quickAddPopup?.isShowing == true) {
            if (quickAddPopup?.isEditingWord == true && currentState.hasComposition && !bypassesComposition()) {
                applyState(engine.processKey(AndroidKeyMapper.XK_BACK_SPACE, 0))
            } else {
                quickAddPopup?.deleteLastUnit { text ->
                    val lastUnit = textUnits(text).lastOrNull().orEmpty()
                    text.dropLast(lastUnit.length)
                }
            }
            return
        }
        emojiSearchQuery?.let { query ->
            if (!isKeyPressEnglish() && currentState.hasComposition && !bypassesComposition()) {
                applyState(engine.processKey(AndroidKeyMapper.XK_BACK_SPACE, 0))
            } else {
                val lastUnit = textUnits(query).lastOrNull().orEmpty()
                emojiSearchQuery = query.dropLast(lastUnit.length)
                keyboardView?.updateUnifiedSearch(emojiSearchQuery, searchLanguageSession.searchEnglishMode)
            }
            return
        }
        if (resolveBackspaceDecision() == BackspaceDecision.ENGINE) {
            val result = engine.processKey(AndroidKeyMapper.XK_BACK_SPACE, 0)
            if (result.accepted || result.hasComposition) {
                applyState(result)
            } else {
                // Engine no longer holds a composition: clear our own open letters
                // (if any) without ever deleting committed user text.
                KeytaoRimeInput.applyRejectedResult(rimeKeySink, result)
                currentState = engine.clearComposition().withoutTransientCommit()
                keyboardView?.updateState(currentState)
                syncFloatingCodeView()
            }
            return
        }
        if (composing) {
            hostInputGate.hostConnection(currentInputConnection)?.commitText("", 1)
            hostComposingTracker.onClearComposing()
            composing = false
            syncFloatingCodeView()
            return
        }
        if (outstandingHostBackspaces > 0) {
            discardPredictionAfterHostDelete()
            discardPendingHostBackspace()
            sendTrackedHostBackspace()
            return
        }
        if (resolveBackspaceDecision() == BackspaceDecision.DELETE_BEFORE_CURSOR &&
            deleteTrailingBracketTokenWithHost()
        ) {
            discardPredictionAfterHostDelete()
            return
        }
        deleteOneBeforeCursorForRestore()
        selectionModeActive = false
    }

    private fun handleBackspaceGesture(action: String, countValue: String?) {
        if (quickAddPopup?.isShowing == true) {
            val count = countValue?.toIntOrNull()?.coerceIn(1, maxBackspaceGestureBatchCount) ?: 1
            if (quickAddPopup?.isEditingWord == true && currentState.hasComposition && !bypassesComposition()) {
                when (action) {
                    "delete" -> repeat(count) { if (currentState.hasComposition) handleBackspace() }
                    "deleteSegment" -> handleBackspace()
                    "deleteAll", "commitSelection" -> applyState(engine.clearComposition())
                }
            } else {
                when (action) {
                    "delete" -> repeat(count) { handleBackspace() }
                    "deleteSegment", "commitSelection" -> handleBackspace()
                    "deleteAll" -> quickAddPopup?.clearActiveField()
                }
            }
            return
        }
        if (emojiSearchQuery != null) {
            if (action in setOf("delete", "deleteSegment", "deleteAll", "commitSelection")) handleBackspace()
            return
        }
        val count = countValue
            ?.toIntOrNull()
            ?.coerceIn(1, maxBackspaceGestureBatchCount)
            ?: 1
        if (handwritingController.hasActiveStrokesOrWait) {
            when (action) {
                "begin" -> backspaceGestureRestoreStart = backspaceRestoreStack.size
                "delete" -> repeat(count) {
                    if (!handwritingController.onBackspace()) {
                        handleBackspace()
                    }
                }
                "deleteSegment" -> {
                    if (!handwritingController.onBackspace()) {
                        handleBackspace()
                    }
                }
                "deleteAll", "commitSelection" -> handwritingController.onResetRequested()
                else -> Unit
            }
            return
        }
        if (currentState.hasComposition || composing) {
            when (action) {
                "begin" -> backspaceGestureRestoreStart = backspaceRestoreStack.size
                "delete" -> repeat(count) {
                    if (currentState.hasComposition || composing) handleBackspace()
                }
                "deleteSegment" -> handleBackspace()
                "deleteAll", "commitSelection" -> applyState(engine.clearComposition())
                else -> Unit
            }
            return
        }
        if (resolveBackspaceDecision(hasComposition = false) == BackspaceDecision.SEND_DEL_KEY) {
            // There is no buffer to preview or restore. Selection gestures carry
            // their final count on release; delete-all is only one gesture step.
            sendBackspaceKeyEvents(0)
            if (action in setOf("delete", "deleteSegment", "deleteAll", "commitSelection")) {
                repeat(count) { handleBackspace() }
            }
            return
        }
        when (action) {
            "begin" -> backspaceGestureRestoreStart = backspaceRestoreStack.size
            "delete" -> deleteBeforeCursorForRestore(count)
            "deleteSegment" -> deleteTrailingSegmentBeforeCursorForRestore()
            "restore" -> restoreBackspaceText(count)
            "deleteAll" -> {
                deleteAllBeforeCursorForRestore()
                backspaceGestureRestoreStart = 0
            }
            "restoreAll" -> {
                restoreAllBackspaceText()
                backspaceGestureRestoreStart = 0
            }
            "restoreGesture" -> {
                val gestureCount = (backspaceRestoreStack.size - backspaceGestureRestoreStart).coerceAtLeast(0)
                if (gestureCount > 0) restoreBackspaceText(gestureCount)
            }
            "select" -> updateBackspaceSelection(count)
            "cancelSelection" -> cancelBackspaceSelection()
            "commitSelection" -> commitBackspaceSelection()
        }
        val preview = if (privacyMode.allowsTextRecall) {
            val start = backspaceGestureRestoreStart.coerceIn(0, backspaceRestoreStack.size)
            backspaceRestoreStack.subList(start, backspaceRestoreStack.size).asReversed().joinToString("")
        } else {
            ""
        }
        if (action !in setOf("select", "cancelSelection", "commitSelection")) {
            keyboardView?.showBackspaceDeletionPreview(preview)
        }
    }

    private fun updateBackspaceSelection(count: Int) {
        if (!privacyMode.allowsTextRecall) return
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return
        val session = backspaceSelectionSession ?: run {
            val extracted = connection.getExtractedText(ExtractedTextRequest(), 0) ?: return
            val anchor = max(extracted.selectionStart, extracted.selectionEnd)
            val before = connection.getTextBeforeCursor(
                backspaceContextLimit,
                InputConnection.GET_TEXT_WITH_STYLES,
            )?.toString().orEmpty()
            BackspaceSelectionSession(anchor = anchor, beforeUnits = textUnits(before)).also {
                backspaceSelectionSession = it
            }
        }
        val selectionLength = trailingDeletionSegmentsLength(
            session.beforeUnits.joinToString(""),
            count.coerceIn(1, maxBackspaceGestureBatchCount),
        )
        val selectedUnits = session.beforeUnits.takeLast(selectionLength)
        val selectedText = selectedUnits.joinToString("")
        val selectionStart = session.anchor - selectedText.length
        session.selectionApplied = selectedText.isNotEmpty() &&
            selectionStart >= 0 && connection.setSelection(selectionStart, session.anchor)
        session.selectedText = selectedText
        selectionModeActive = session.selectionApplied
        keyboardView?.showBackspaceDeletionPreview(selectedText, pendingSelection = true)
    }

    private fun cancelBackspaceSelection() {
        val session = backspaceSelectionSession ?: run {
            keyboardView?.showBackspaceDeletionPreview("")
            return
        }
        if (session.selectionApplied) {
            hostInputGate.setSelection(currentInputConnection, session.anchor, session.anchor)
        }
        backspaceSelectionSession = null
        selectionModeActive = false
        keyboardView?.showBackspaceDeletionPreview("")
    }

    private fun commitBackspaceSelection() {
        val session = backspaceSelectionSession ?: return
        val selectedText = session.selectedText
        backspaceSelectionSession = null
        if (selectedText.isEmpty()) {
            selectionModeActive = false
            keyboardView?.showBackspaceDeletionPreview("")
            return
        }
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return
        prepareHostDelete()
        backspaceRestoreStack.clear()
        backspaceGestureRestoreStart = 0
        if (session.selectionApplied) {
            if (!deleteSelectionForRestore(connection)) {
                connection.setSelection(session.anchor, session.anchor)
                deleteBeforeCursorForRestore(textUnits(selectedText).size)
            }
        } else {
            deleteBeforeCursorForRestore(textUnits(selectedText).size)
        }
        keyboardView?.showBackspaceDeletionPreview(selectedText)
    }

    private fun deleteTrailingSegmentBeforeCursorForRestore() {
        if (resolveBackspaceDecision() == BackspaceDecision.SEND_DEL_KEY) {
            sendBackspaceKeyEvents(1)
            return
        }
        val beforeCursor = currentInputConnection
            ?.getTextBeforeCursor(backspaceContextLimit, InputConnection.GET_TEXT_WITH_STYLES)
            ?.toString()
            .orEmpty()
        deleteBeforeCursorForRestore(trailingDeletionSegmentLength(beforeCursor))
    }

    private fun deleteOneBeforeCursorForRestore(): Boolean = deleteBeforeCursorForRestore(1)

    /**
     * `deleteSurroundingText` deletes around the selection and leaves the selected
     * text in place, so a selection has to be removed with an empty commit first.
     */
    private fun deleteSelectionForRestore(connection: InputConnection): Boolean {
        val selected = runCatching { connection.getSelectedText(0) }.getOrNull()
        if (selected.isNullOrEmpty()) return false
        if (resolveBackspaceDecision(hasComposition = false, hasSelection = true) !=
            BackspaceDecision.DELETE_SELECTION
        ) return false
        backspaceRestoreStack.clear()
        if (privacyMode.allowsTextRecall) {
            backspaceRestoreStack.addAll(textUnits(selected).asReversed())
            recordEditForUndo(EditUndoKind.DELETE_BACKWARD, selected.toString())
        }
        restoreAllOnNextDirectionalRestore = false
        recentCommittedUnits.clear()
        connection.commitText("", 1)
        selectionModeActive = false
        return true
    }

    private fun deleteBeforeCursorForRestore(count: Int): Boolean {
        prepareHostDelete()
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return false
        // This helper is also the fallback after Rime declines Backspace. The
        // engine result has already been flushed, so only the host policy applies.
        if (resolveBackspaceDecision(hasComposition = false) == BackspaceDecision.SEND_DEL_KEY) {
            return sendBackspaceKeyEvents(count)
        }
        if (deleteSelectionForRestore(connection)) return true
        val unitCount = count.coerceAtLeast(1)
        restoreAllOnNextDirectionalRestore = false
        val beforeCursor = connection.getTextBeforeCursor(
            backspaceContextLimit,
            InputConnection.GET_TEXT_WITH_STYLES,
        ) ?: ""
        val deletedUnits = textUnits(beforeCursor).takeLast(unitCount)
        if (deletedUnits.isEmpty()) {
            backspaceRestoreStack.clear()
            deleteSurroundingCodePoints(connection, unitCount)
        } else {
            backspaceRestoreStack.addAll(deletedUnits.asReversed())
            recordEditForUndo(EditUndoKind.DELETE_BACKWARD, deletedUnits.joinToString(""))
            discardRecentCommittedSuffix(deletedUnits)
            connection.deleteSurroundingText(deletedUnits.sumOf(String::length), 0)
        }
        selectionModeActive = false
        return true
    }

    private fun deleteAllBeforeCursorForRestore() {
        prepareHostDelete()
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return
        if (resolveBackspaceDecision(hasComposition = false) == BackspaceDecision.SEND_DEL_KEY) {
            sendBackspaceKeyEvents(1)
            return
        }
        if (deleteSelectionForRestore(connection)) return
        backspaceRestoreStack.clear()
        val beforeCursor = connection.getTextBeforeCursor(
            backspaceContextLimit,
            InputConnection.GET_TEXT_WITH_STYLES,
        ) ?: ""
        val recoverableUnits = textUnits(beforeCursor)
        if (recoverableUnits.isEmpty()) {
            restoreAllOnNextDirectionalRestore = false
            deleteSurroundingCodePoints(connection, backspaceContextLimit)
        } else {
            backspaceRestoreStack.addAll(recoverableUnits.asReversed())
            recordEditForUndo(EditUndoKind.DELETE_BACKWARD, recoverableUnits.joinToString(""))
            recentCommittedUnits.clear()
            connection.deleteSurroundingText(beforeCursor.length, 0)
        }
        restoreAllOnNextDirectionalRestore = backspaceRestoreStack.isNotEmpty()
        selectionModeActive = false
    }

    private fun restoreBackspaceText(count: Int): Boolean {
        if (restoreAllOnNextDirectionalRestore) {
            return restoreAllBackspaceText()
        }
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return false
        if (backspaceRestoreStack.isEmpty()) return false
        val restored = buildString {
            repeat(count.coerceAtLeast(1)) {
                if (backspaceRestoreStack.isEmpty()) return@repeat
                append(backspaceRestoreStack.removeAt(backspaceRestoreStack.lastIndex))
            }
        }
        if (restored.isEmpty()) return false
        connection.commitText(restored, 1)
        rememberCommittedText(restored)
        selectionModeActive = false
        return true
    }

    private fun restoreAllBackspaceText(): Boolean {
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return false
        if (backspaceRestoreStack.isEmpty()) return false
        restoreAllOnNextDirectionalRestore = false
        val restored = buildString {
            while (backspaceRestoreStack.isNotEmpty()) {
                append(backspaceRestoreStack.removeAt(backspaceRestoreStack.lastIndex))
            }
        }
        connection.commitText(restored, 1)
        rememberCommittedText(restored)
        selectionModeActive = false
        return true
    }

    private fun deleteSurroundingCodePoints(connection: android.view.inputmethod.InputConnection, count: Int): Boolean {
        return hostInputGate.deleteSurroundingTextInCodePoints(connection, count.coerceAtLeast(1), 0)
    }

    private fun discardRecentCommittedSuffix(deletedUnits: List<String>) {
        if (deletedUnits.isEmpty() || deletedUnits.size > recentCommittedUnits.size) return
        val fromIndex = recentCommittedUnits.size - deletedUnits.size
        if (recentCommittedUnits.subList(fromIndex, recentCommittedUnits.size) == deletedUnits) {
            recentCommittedUnits.subList(fromIndex, recentCommittedUnits.size).clear()
        }
    }

    /** A commit of the user, whichever way it took; `repeatCommit` types it again. */
    private fun rememberCommit(text: String) {
        if (text.isEmpty()) return
        rememberCommittedText(text)
        lastCommittedText = text.takeIf { privacyMode.allowsTextRecall }
    }

    private fun rememberCommittedText(text: String) {
        if (text.isEmpty()) return
        recordEditForUndo(EditUndoKind.INSERT, text)
        rememberCommittedUnits(textUnits(text))
    }

    private fun recordEditForUndo(kind: EditUndoKind, text: String) {
        if (text.isEmpty() || !privacyMode.allowsTextRecall) return
        editUndoStack.add(EditUndoEntry(kind, text))
        if (editUndoStack.size > 100) {
            editUndoStack.removeAt(0)
        }
        editRedoStack.clear()
    }

    private fun rememberCommittedUnits(units: List<String>) {
        if (units.isEmpty() || !privacyMode.allowsTextRecall) return
        recentCommittedUnits.addAll(units)
        while (recentCommittedUnits.size > recentCommittedUnitLimit) {
            recentCommittedUnits.removeAt(0)
        }
    }

    private fun textUnits(text: CharSequence): List<String> {
        if (text.isEmpty()) return emptyList()
        val plainText = text.toString()
        val iterator = graphemeIterator
        iterator.setText(plainText)
        val graphemeRanges = mutableListOf<TextUnitRange>()
        var start = iterator.first()
        var end = iterator.next()
        while (end != BreakIterator.DONE) {
            graphemeRanges.add(TextUnitRange(start, end))
            start = end
            end = iterator.next()
        }
        val replacementRanges = if (text is Spanned) {
            text.getSpans(0, text.length, ReplacementSpan::class.java)
                .map { span -> TextUnitRange(text.getSpanStart(span), text.getSpanEnd(span)) }
        } else {
            emptyList()
        }
        return KeytaoEditorPolicy.mergeAtomicTextRanges(graphemeRanges, replacementRanges)
            .map { range -> plainText.substring(range.start, range.endExclusive) }
    }

    private fun handleSpace() {
        if (quickAddPopup?.isShowing == true) {
            if (quickAddPopup?.isEditingWord == true && currentState.hasComposition && !bypassesComposition()) {
                applyState(engine.processKey(AndroidKeyMapper.XK_SPACE, 0))
            } else {
                quickAddPopup?.handleEnter()
            }
            return
        }
        if (emojiSearchQuery != null) {
            if (!isKeyPressEnglish() && currentState.hasComposition && !bypassesComposition()) {
                applyState(engine.processKey(AndroidKeyMapper.XK_SPACE, 0))
            } else {
                commitDirect(" ")
            }
            return
        }
        if (currentState.hasComposition) {
            doubleSpacePeriodTracker.reset()
            applyState(engine.processKey(AndroidKeyMapper.XK_SPACE, 0))
        } else {
            if (!editorUpdatePending && inputAvailable && engine.triggerArmedPrediction()) {
                doubleSpacePeriodTracker.reset()
                val next = engine.state()
                if (next.predictionLoading != currentState.predictionLoading || next.cloudCandidates != currentState.cloudCandidates) {
                    currentState = next
                    keyboardView?.updateState(next)
                }
                return
            }
            val config = keyboardView?.currentConfig()
            val contextBefore = currentInputConnection
                ?.getTextBeforeCursor(64, 0)
                ?.toString()
                .orEmpty()
            val replace = doubleSpacePeriodTracker.shouldReplaceSpace(
                nowMs = SystemClock.uptimeMillis(),
                contextBefore = contextBefore,
                enabled = config?.doubleSpacePeriodEnabled ?: true,
                hasComposition = false,
            )
            if (replace) {
                deleteOneBeforeCursorForRestore()
                commitDirect(if (isEnglishMode()) ". " else "。")
            } else {
                commitDirect(" ")
            }
        }
    }

    private fun handleEnter() {
        invalidatePredictionBeforeHostEdit()
        if (quickAddPopup?.isShowing == true) {
            if (quickAddPopup?.isEditingWord == true && currentState.hasComposition && !bypassesComposition()) {
                applyState(engine.processEnter())
            } else {
                quickAddPopup?.handleEnter()
            }
            return
        }
        if (emojiSearchQuery != null) {
            if (!isKeyPressEnglish() && currentState.hasComposition && !bypassesComposition()) {
                applyState(engine.processEnter())
            }
            return
        }
        val behavior = keyboardView?.currentConfig()?.enterKeyBehavior ?: EnterKeyBehaviors.SYSTEM
        val editorInfo = currentInputEditorInfo
        val decision = KeytaoEditorPolicy.resolveEnterDecision(
            hasComposition = composing || currentState.hasComposition,
            forceNewline = behavior == EnterKeyBehaviors.NEWLINE,
            inputType = editorInfo?.inputType ?: InputType.TYPE_NULL,
            imeOptions = editorInfo?.imeOptions ?: EditorInfo.IME_ACTION_NONE,
            actionId = editorInfo?.actionId ?: EditorInfo.IME_ACTION_UNSPECIFIED,
            hasActionLabel = !editorInfo?.actionLabel.isNullOrEmpty(),
        )
        when (decision.type) {
            // keytao-core owns the Enter contract: Return goes to Rime and core
            // falls back to committing the raw input when Rime declines it.
            EnterDecisionType.CONFIRM_COMPOSITION -> applyState(engine.processEnter())
            EnterDecisionType.INSERT_NEWLINE -> commitLineBreak()
            EnterDecisionType.PERFORM_ACTION -> {
                if (!hostInputGate.performEditorAction(currentInputConnection, decision.actionId)) {
                    sendEnterKey()
                }
            }
            EnterDecisionType.SEND_ENTER_KEY -> sendEnterKey()
        }
    }

    private fun commitLineBreak() {
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return
        val hadComposition = composing || currentState.hasComposition
        backspaceRestoreStack.clear()
        restoreAllOnNextDirectionalRestore = false
        connection.beginBatchEdit()
        hostInputGate.commitLineBreak(connection)
        rememberCommittedText("\n")
        composing = false
        selectionModeActive = false
        connection.endBatchEdit()
        currentState = if (editorUpdatePending || !engine.nativeReady) {
            currentState.withoutTransientCommit()
        } else if (hadComposition) {
            engine.reset().withoutTransientCommit()
        } else {
            engine.state().withoutTransientCommit()
        }
        keyboardView?.updateState(currentState)
    }

    private fun sendEnterKey() {
        sendKeyStroke(KeyEvent.KEYCODE_ENTER)
    }

    private fun handleMode(value: String?, englishMode: String = configuredEnglishMode()) {
        if (emojiSearchQuery != null) {
            onUnifiedSearchToggleLanguage()
            return
        }
        if (!inputAvailable) {
            val targetEnglish = when (value) {
                "ascii" -> true
                "chinese" -> false
                else -> !currentState.asciiMode
            }
            currentState = currentState.copy(asciiMode = targetEnglish)
            keyboardView?.updateState(currentState)
            return
        }
        applyModeChange(value, englishMode)
    }

    private fun applyModeChange(value: String?, englishMode: String = configuredEnglishMode()) {
        val currentSchemaId = currentState.schemaId.takeIf(String::isNotBlank) ?: currentRimeSchemaId
        val decision = decideLanguageMode(
            englishMode = englishMode,
            englishSchemaId = englishSchemaId,
            value = value,
            currentSchemaId = currentSchemaId,
            asciiMode = currentState.asciiMode,
        )
        if (!decision.usesEnglishSchema) {
            applyState(engine.setAsciiMode(decision.targetEnglish))
            return
        }

        val englishId = englishSchemaId ?: return
        if ((currentSchemaId == englishId) == decision.targetEnglish) return
        val schemas = engine.listSchemas()
        val targetSchemaId = if (decision.targetEnglish) {
            englishId
        } else {
            lastChineseSchemaId?.takeIf { remembered ->
                schemas.any { it.id == remembered && it.id != englishId }
            } ?: schemas.firstOrNull { it.id != englishId }?.id
        }
        if (targetSchemaId == null) {
            keyboardView?.showMessage("没有可用的中文输入方案")
            refreshRimeOptions()
            return
        }

        if (currentState.hasComposition || composing) {
            applyState(engine.clearComposition())
        }
        if (decision.targetEnglish) {
            engine.currentSchema()?.takeIf { it.id != englishId }?.let { current ->
                lastChineseSchemaId = current.id
                chineseSwitchSnapshot = snapshotChineseSwitchOptions(
                    engine.schemaSwitches().flatMap { it.optionNames } + "ascii_punct",
                    engine::getOption,
                )
            }
        }

        val selectedState = switchEngineSchema(targetSchemaId)
        if (selectedState == null) {
            keyboardView?.showMessage("无法切换输入方案")
            refreshRimeOptions()
            return
        }
        var resultingState: KeytaoImeState = selectedState
        val failedOptions = mutableListOf<String>()
        if (!decision.targetEnglish) {
            for ((optionName, enabled) in chineseSwitchSnapshot) {
                val restoredState = engine.setOption(optionName, enabled)
                if (restoredState == null) {
                    failedOptions += optionName
                    continue
                }
                resultingState = restoredState
            }
        }
        if (resultingState.asciiMode) resultingState = engine.setAsciiMode(false)
        applyState(resultingState)
        if (failedOptions.isNotEmpty()) {
            keyboardView?.showMessage("无法恢复 Rime 选项：${failedOptions.joinToString("、")}")
        }
        refreshRimeOptions()
    }

    private fun openRimeMenu() {
        if (!inputAvailable) {
            keyboardView?.updateRimeOptions(KeytaoRimeOptionsState.EMPTY)
            scheduleAvailabilityRefresh()
            return
        }
        if (currentState.isPackageSwitcher) {
            applyState(engine.processKey(AndroidKeyMapper.XK_ESCAPE, 0))
        }
        refreshRimeOptions(inBackground = true)
        scheduleReadinessRetry() // The open panel shows scheme-operation progress from the retry.
    }

    private fun switchEngineSchema(schemaId: String, packageKey: String? = null): KeytaoImeState? {
        codeSuggestDispatcher.onSchemaSwitch()
        return if (packageKey == null) engine.selectSchema(schemaId) else engine.selectPackageSchema(packageKey, schemaId)
    }

    private fun selectRimePackageSchema(packageKey: String, schemaId: String) {
        if (packageKey.isBlank() || schemaId.isBlank()) return
        val state = switchEngineSchema(schemaId, packageKey)
        if (state?.accepted == true) {
            lastChineseSchemaId = null
            chineseSwitchSnapshot = emptyMap()
        }
        state?.let(::applyState)
        if (state?.accepted != true) {
            showRimePanelError("无法切换输入方案")
        }
        refreshRimeOptions(inBackground = true)
    }

    private fun selectRimeSchema(schemaId: String) {
        if (schemaId.isBlank()) return
        if (schemaId == englishSchemaId) {
            handleMode("ascii", englishMode = "schema")
            return
        }
        if (englishSchemaId != null && currentRimeSchemaId == englishSchemaId) {
            lastChineseSchemaId = schemaId
            handleMode("chinese")
            return
        }
        val state = switchEngineSchema(schemaId)
        if (state == null) {
            showRimePanelError("无法切换输入方案")
            refreshRimeOptions()
            return
        }
        applyState(state)
        refreshRimeOptions()
    }

    private fun setRimeOption(optionName: String, action: String?) {
        if (optionName.isBlank() || action == null) return
        val enabled = action.toBooleanStrictOrNull()
        val state = if (enabled != null) {
            engine.setSwitchOptions(listOf(optionName to enabled))
        } else {
            val groupOptions = KeytaoRimeSwitchPanel.decodeRadioGroupAction(action) ?: return
            val updates = KeytaoRimeSwitchPanel.buildRadioOptionUpdates(optionName, groupOptions)
            if (updates.isEmpty()) return
            engine.setSwitchOptions(updates)
        }
        if (state == null) {
            showRimePanelError("无法更新 Rime 选项")
            return
        }
        applyState(state)
        refreshRimeOptions()
    }

    private fun showRimePanelError(message: String) {
        if (keyboardView?.rimePanelOpen == true) {
            Toast.makeText(this, message, Toast.LENGTH_SHORT).show()
        } else {
            keyboardView?.showMessage(message)
        }
    }

    private fun loadKeyboardOptions(schemaId: String?): List<KeytaoKeyboardOption> {
        val keyboardFile = KeytaoAndroidPaths.keyboardFileOrNull(this) ?: return emptyList()
        val listJson = KeytaoNativeBridge.listKeyboardsJson(keyboardFile.absolutePath) ?: return emptyList()
        return KeytaoRimeSwitchPanel.parseKeyboardOptions(listJson, schemaId)
    }

    private fun loadThemeOptions(): List<KeytaoThemeOption> {
        val themePath = KeytaoAndroidPaths.themeFileOrNull(this)?.absolutePath ?: return emptyList()
        val json = KeytaoNativeBridge.listThemesJson(themePath) ?: return emptyList()
        return runCatching {
            val themes = JSONArray(json)
            buildList {
                for (index in 0 until themes.length()) {
                    val theme = themes.optJSONObject(index) ?: continue
                    val id = theme.optString("id")
                    val name = theme.optString("name")
                    if (id.isBlank() || name.isBlank()) continue
                    val category = normalizeThemeCategory(theme.optString("category"))
                    add(KeytaoThemeOption(id, name, category, theme.optBoolean("current")))
                }
            }
        }.getOrDefault(emptyList())
    }

    private fun refreshRimeOptions(inBackground: Boolean = false) {
        val generation = ++rimeOptionsGeneration
        val panelView = keyboardView?.takeIf { it.rimePanelOpen && inputAvailable }
        val visibleThemes = panelView?.visibleThemeOptions.orEmpty()
        val refreshPackages = inBackground && keyboardView?.rimePanelOpen == true
        val visiblePackages = keyboardView?.visibleRimeSwitcherPackages.orEmpty()
        val refresh = {
            val schemeProgress = if (refreshPackages) engine.schemeOperationProgress() else null
            val schemas = engine.listSchemas()
            val currentSchema = engine.currentSchema()
            val resolvedEnglishSchemaId = resolveEnglishSchemaId(schemas.map { it.id to it.name })
            val switches = engine.schemaSwitches().toMutableList().apply {
                if (none { it.name == "ascii_punct" }) {
                    add(
                        KeytaoRimeSchemaSwitch(
                            name = "ascii_punct",
                            options = emptyList(),
                            states = listOf("中文标点", "英文标点"),
                            reset = null,
                        )
                    )
                }
            }
            val keyboards = if (keyboardView?.rimePanelOpen == true) {
                loadKeyboardOptions(currentSchema?.id)
            } else {
                emptyList()
            }
            val themes = if (panelView != null && inBackground) loadThemeOptions() else visibleThemes
            val options = KeytaoRimeOptionsState(
                schemas = schemas,
                currentSchema = currentSchema,
                englishSchemaId = resolvedEnglishSchemaId,
                switches = switches,
                options = switches
                    .flatMap { it.optionNames }
                    .distinct()
                    .associateWith(engine::getOption),
                packages = if (refreshPackages) engine.listSwitcherPackages() else visiblePackages,
                keyboards = keyboards,
                themes = themes,
            )
            val publish = publish@{
                if (generation != rimeOptionsGeneration) return@publish
                englishSchemaId = resolvedEnglishSchemaId
                currentRimeSchemaId = currentSchema?.id
                if (currentSchema != null && currentSchema.id != englishSchemaId) {
                    lastChineseSchemaId = currentSchema.id
                }
                keyboardView?.updateRimeOptions(options)
                if (!inBackground && panelView != null && themes.isEmpty()) {
                    // A synchronous refresh can supersede the panel's initial theme load.
                    engine.runInBackground {
                        val loadedThemes = loadThemeOptions()
                        mainHandler.post {
                            if (generation == rimeOptionsGeneration && keyboardView === panelView &&
                                panelView.rimePanelOpen && inputAvailable
                            ) {
                                panelView.updateThemeOptions(loadedThemes)
                            }
                        }
                    }
                }
                if (refreshPackages) keyboardView?.let { showSchemeProgress(it, schemeProgress) }
            }
            if (inBackground) mainHandler.post { publish() } else publish()
        }
        // Reuse loaded themes for synchronous mode-switch bookkeeping.
        if (inBackground) engine.runInBackground { refresh() } else refresh()
    }

    private fun handleEditAction(action: String, value: String?) {
        if (quickAddPopup?.isShowing == true) {
            when (action) {
                "paste" -> currentClipboardText()?.let { quickAddPopup?.appendText(it) }
                "pasteText", "pasteSuggestionText" -> value?.takeIf { it.isNotEmpty() }?.let { quickAddPopup?.appendText(it) }
                "tab" -> quickAddPopup?.focusField(
                    if (quickAddPopup?.isEditingCode == true) KeytaoQuickAddPopup.Field.WORD else KeytaoQuickAddPopup.Field.CODE,
                )
            }
            return
        }
        if (emojiSearchQuery != null) {
            when (action) {
                "paste" -> currentClipboardText()?.let { commitDirect(it) }
                "pasteText" -> value?.takeIf { it.isNotEmpty() }?.let { commitDirect(it) }
            }
            return
        }
        if (currentState.hasComposition || composing) {
            handleCompositionEditAction(action)
            return
        }
        when (action) {
            "copy" -> copySelection(cut = false)
            "cut" -> copySelection(cut = true)
            "paste" -> pasteClipboard()
            "tab" -> commitDirect("\t")
            "lineStart" -> moveToLineBoundary(start = true)
            "lineEnd" -> moveToLineBoundary(start = false)
            "cursorLeft" -> moveCursor(KeyEvent.KEYCODE_DPAD_LEFT)
            "cursorRight" -> moveCursor(KeyEvent.KEYCODE_DPAD_RIGHT)
            "cursorUp" -> moveCursor(KeyEvent.KEYCODE_DPAD_UP)
            "cursorDown" -> moveCursor(KeyEvent.KEYCODE_DPAD_DOWN)
            "undo" -> performUndoRedo(redo = false)
            "redo" -> performUndoRedo(redo = true)
            "forwardDelete" -> forwardDelete()
            "clearAll" -> clearAllText()
            "selectAll" -> selectAllText()
            "toggleSelection" -> toggleSelectionMode()
            "cancelSelection" -> exitSelectionMode()
            "selectWord" -> selectAroundCursor(line = false)
            "selectLine" -> selectAroundCursor(line = true)
            "selectLeft" -> extendSelection(left = true)
            "selectRight" -> extendSelection(left = false)
            "repeatCommit" -> lastCommittedText?.let { commitDirect(it) }
            "pasteText" -> value?.takeIf { it.isNotEmpty() }?.let {
                keyboardView?.clearRecentClipboardSuggestion()
                commitDirect(it)
            }
            "pasteSuggestionText" -> value?.takeIf { it.isNotEmpty() }?.let {
                commitDirect(it, clearClipboardSuggestions = false)
            }
        }
    }

    /**
     * While a code is open, edit/selection/undo/clipboard actions operate on the
     * open code or do nothing — never mutating the text or selection of the host app.
     */
    private fun handleCompositionEditAction(action: String) {
        when (action) {
            "cursorLeft" -> applyState(engine.processKey(AndroidKeyMapper.XK_LEFT, 0))
            "cursorRight" -> applyState(engine.processKey(AndroidKeyMapper.XK_RIGHT, 0))
            "cursorUp" -> applyState(engine.processKey(AndroidKeyMapper.XK_UP, 0))
            "cursorDown" -> applyState(engine.processKey(AndroidKeyMapper.XK_DOWN, 0))
            "lineStart" -> applyState(engine.processKey(AndroidKeyMapper.XK_HOME, 0))
            "lineEnd" -> applyState(engine.processKey(AndroidKeyMapper.XK_END, 0))
            "forwardDelete" -> applyState(engine.processKey(AndroidKeyMapper.XK_DELETE, 0))
            "tab" -> applyState(engine.processKey(AndroidKeyMapper.XK_TAB, 0))
            "undo" -> handleBackspace()
            "clearAll" -> applyState(engine.clearComposition())
            "copy" -> copyOpenCodeToClipboard()
            "cut" -> {
                copyOpenCodeToClipboard()
                applyState(engine.clearComposition())
            }
            else -> Unit
        }
    }

    private fun copyOpenCodeToClipboard() {
        val code = currentState.preedit
        if (code.isEmpty() || !clipboardHistoryVisible) return
        runCatching {
            clipboardManager?.setPrimaryClip(ClipData.newPlainText("KeyTao", code))
        }
    }

    private fun copySelection(cut: Boolean) {
        prepareHostEdit()
        val action = if (cut) android.R.id.cut else android.R.id.copy
        performContextAction(action) {
            sendKeyStroke(
                if (cut) KeyEvent.KEYCODE_X else KeyEvent.KEYCODE_C,
                KeyEvent.META_CTRL_ON or KeyEvent.META_CTRL_LEFT_ON,
            )
        }
        if (cut) selectionModeActive = false
    }

    private fun pasteClipboard() {
        prepareHostEdit()
        keyboardView?.clearRecentClipboardSuggestion()
        performContextAction(android.R.id.paste) {
            currentClipboardText()?.let { commitDirect(it) }
        }
    }

    private fun selectAllText() {
        prepareHostEdit()
        performContextAction(android.R.id.selectAll) {
            sendKeyStroke(KeyEvent.KEYCODE_A, KeyEvent.META_CTRL_ON or KeyEvent.META_CTRL_LEFT_ON)
        }
        selectionModeActive = true
    }

    private fun toggleSelectionMode() {
        prepareHostEdit()
        if (selectionModeActive) exitSelectionMode()
        else {
            selectionModeLocked = true
            selectionModeActive = true
        }
    }

    private fun exitSelectionMode() {
        if (!selectionModeActive) return
        selectionModeActive = false
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return
        val extracted = connection.getExtractedText(ExtractedTextRequest(), 0)
        val cursor = extracted?.takeIf { it.startOffset >= 0 && it.selectionEnd >= 0 }
            ?.let { it.startOffset + it.selectionEnd } ?: knownSelectionEnd
        if (cursor >= 0) hostInputGate.setSelection(connection, cursor, cursor)
    }

    private fun selectAroundCursor(line: Boolean) {
        if (!privacyMode.allowsTextRecall) return
        prepareHostEdit()
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return
        val extracted = connection.getExtractedText(ExtractedTextRequest(), 0)
        val cursor = extracted?.takeIf { it.startOffset >= 0 && it.selectionEnd >= 0 }
            ?.let { it.startOffset + it.selectionEnd } ?: knownSelectionEnd
        if (cursor < 0 || !connection.setSelection(cursor, cursor)) return
        val limit = selectionContextLimit
        val before = connection.getTextBeforeCursor(limit, 0)?.toString() ?: return
        val after = connection.getTextAfterCursor(limit, 0)?.toString() ?: return
        val range = selectionRangeAroundCursor(before, after, line) ?: return
        if (cursor + range.first < 0 || (cursor > before.length && range.first == -before.length) ||
            (after.length == limit && range.second == limit)) {
            keyboardView?.showMessage("文本范围过长，无法完整选择")
            return
        }
        if (connection.setSelection(cursor + range.first, cursor + range.second)) {
            knownSelectionEnd = cursor + range.second
            selectionModeLocked = true
            selectionModeActive = true
        }
    }

    private fun extendSelection(left: Boolean) {
        prepareHostEdit()
        sendKeyStroke(
            if (left) KeyEvent.KEYCODE_DPAD_LEFT else KeyEvent.KEYCODE_DPAD_RIGHT,
            KeyEvent.META_SHIFT_ON or KeyEvent.META_SHIFT_LEFT_ON,
        )
        selectionModeActive = true
    }

    private fun moveToLineBoundary(start: Boolean) {
        moveCursor(if (start) KeyEvent.KEYCODE_MOVE_HOME else KeyEvent.KEYCODE_MOVE_END)
    }

    private fun moveCursor(keyCode: Int) {
        prepareHostEdit()
        sendKeyStroke(
            keyCode,
            if (selectionModeActive) KeyEvent.META_SHIFT_ON or KeyEvent.META_SHIFT_LEFT_ON else 0,
        )
    }

    private fun forwardDelete() {
        prepareHostEdit()
        val connection = hostInputGate.hostConnection(currentInputConnection)
        if (connection != null) {
            val selected = runCatching { connection.getSelectedText(0) }.getOrNull()?.toString()
            if (!selected.isNullOrEmpty()) {
                recordEditForUndo(EditUndoKind.DELETE_FORWARD, selected)
                connection.commitText("", 1)
                selectionModeActive = false
                return
            }
            val after = runCatching { connection.getTextAfterCursor(16, 0) }.getOrNull()?.toString()
            if (!after.isNullOrEmpty()) {
                val unit = textUnits(after).firstOrNull()
                    ?: after.substring(0, Character.charCount(after.codePointAt(0)))
                if (unit.isNotEmpty() && hostInputGate.deleteSurroundingText(connection, 0, unit.length)) {
                    recordEditForUndo(EditUndoKind.DELETE_FORWARD, unit)
                    selectionModeActive = false
                    return
                }
            }
        }
        sendKeyStroke(KeyEvent.KEYCODE_FORWARD_DEL)
        selectionModeActive = false
    }

    private fun performUndoRedo(redo: Boolean) {
        if (redo) prepareHostEdit() else prepareHostDelete()
        if (applyLocalEditUndoRedo(redo)) {
            selectionModeActive = false
            return
        }
        performContextAction(if (redo) android.R.id.redo else android.R.id.undo) {
            val metaState = KeyEvent.META_CTRL_ON or KeyEvent.META_CTRL_LEFT_ON or (
                if (redo) KeyEvent.META_SHIFT_ON or KeyEvent.META_SHIFT_LEFT_ON else 0
            )
            sendKeyStroke(KeyEvent.KEYCODE_Z, metaState)
        }
        selectionModeActive = false
    }

    private fun applyLocalEditUndoRedo(redo: Boolean): Boolean {
        if (!privacyMode.allowsTextRecall) return false
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return false
        val source = if (redo) editRedoStack else editUndoStack
        val target = if (redo) editUndoStack else editRedoStack
        val entry = if (source.isNotEmpty()) source.removeAt(source.lastIndex) else return false
        val applied = if (!redo) {
            when (entry.kind) {
                EditUndoKind.INSERT -> {
                    val before = runCatching {
                        connection.getTextBeforeCursor(entry.text.length, 0)
                    }.getOrNull()?.toString()
                    if (before == entry.text) {
                        connection.deleteSurroundingText(entry.text.length, 0)
                    } else {
                        editUndoStack.clear()
                        editRedoStack.clear()
                        false
                    }
                }
                EditUndoKind.DELETE_BACKWARD -> connection.commitText(entry.text, 1)
                EditUndoKind.DELETE_FORWARD -> connection.commitText(entry.text, 0)
            }
        } else {
            when (entry.kind) {
                EditUndoKind.INSERT -> connection.commitText(entry.text, 1)
                EditUndoKind.DELETE_BACKWARD -> {
                    val before = runCatching {
                        connection.getTextBeforeCursor(entry.text.length, 0)
                    }.getOrNull()?.toString()
                    if (before == entry.text) {
                        connection.deleteSurroundingText(entry.text.length, 0)
                    } else {
                        false
                    }
                }
                EditUndoKind.DELETE_FORWARD -> {
                    val after = runCatching {
                        connection.getTextAfterCursor(entry.text.length, 0)
                    }.getOrNull()?.toString()
                    if (after == entry.text) {
                        connection.deleteSurroundingText(0, entry.text.length)
                    } else {
                        false
                    }
                }
            }
        }
        if (applied) {
            target.add(entry)
            if (target.size > 100) target.removeAt(0)
        }
        return applied
    }

    private fun clearAllText() {
        prepareHostEdit()
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return
        performContextAction(android.R.id.selectAll) {
            sendKeyStroke(KeyEvent.KEYCODE_A, KeyEvent.META_CTRL_ON or KeyEvent.META_CTRL_LEFT_ON)
        }
        val selected = runCatching { connection.getSelectedText(0) }.getOrNull()
        if (!selected.isNullOrEmpty()) {
            sendKeyStroke(KeyEvent.KEYCODE_DEL)
        }
        selectionModeActive = false
    }

    /**
     * FLAG_KEEP_TOUCH_MODE matters: ViewRootImpl consumes the first navigation or
     * Enter key that would take the host out of touch mode, so without it the
     * cursor-move and Enter keys we inject can silently do nothing.
     */
    private fun sendKeyStroke(keyCode: Int, metaState: Int = 0) {
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return
        val now = SystemClock.uptimeMillis()
        hostInputGate.sendKeyEvent(connection, softKeyEvent(now, KeyEvent.ACTION_DOWN, keyCode, metaState))
        hostInputGate.sendKeyEvent(connection, softKeyEvent(now, KeyEvent.ACTION_UP, keyCode, metaState))
    }

    private fun softKeyEvent(time: Long, action: Int, keyCode: Int, metaState: Int): KeyEvent {
        return KeyEvent(
            time,
            time,
            action,
            keyCode,
            0,
            metaState,
            KeyCharacterMap.VIRTUAL_KEYBOARD,
            0,
            KeyEvent.FLAG_SOFT_KEYBOARD or KeyEvent.FLAG_KEEP_TOUCH_MODE,
        )
    }

    private fun performContextAction(action: Int, fallback: () -> Unit = {}) {
        if (hostInputGate.hostConnection(currentInputConnection) == null) return
        val performed = hostInputGate.performContextMenuAction(currentInputConnection, action)
        if (!performed) fallback()
    }

    private fun prepareHostDelete() {
        discardPendingHostBackspace()
        discardPredictionAfterHostDelete()
    }

    private fun prepareHostEdit() {
        discardPendingHostBackspace()
        invalidatePredictionBeforeHostEdit()
    }

    private fun canReadClipboardForRecording(source: ClipboardCaptureSource): Boolean =
        shouldReadClipboardForRecording(
            configLoaded = clipboardConfigLoaded,
            historyEnabled = baseKeyboardConfig?.clipboardHistoryEnabled ?: true,
            hideSensitive = baseKeyboardConfig?.clipboardHideSensitive ?: true,
            inputViewShown = inputViewShown,
            hasActiveEditor = inputStarted,
            sensitiveField = !privacyMode.allowsClipboard,
            captureSuppressedFromSensitiveField = clipboardCaptureSuppressed,
            source = source,
        )

    private fun canRecordClipNow(
        clipMarkedSensitive: Boolean,
        clearedOrDeleted: Boolean,
        source: ClipboardCaptureSource,
    ): Boolean = shouldRecordClipboardNow(
        ClipboardRecordDecisionInput(
            configLoaded = clipboardConfigLoaded,
            historyEnabled = baseKeyboardConfig?.clipboardHistoryEnabled ?: true,
            hideSensitive = baseKeyboardConfig?.clipboardHideSensitive ?: true,
            inputViewShown = inputViewShown,
            hasActiveEditor = inputStarted,
            sensitiveField = !privacyMode.allowsClipboard,
            clipMarkedSensitive = clipMarkedSensitive,
            captureSuppressedFromSensitiveField = clipboardCaptureSuppressed,
            clearedOrDeletedCurrentClip = clearedOrDeleted,
            source = source,
        ),
    )

    private fun applyClipboardConfigWhileHidden(config: KeytaoAndroidImeConfig) {
        baseKeyboardConfig = config
        if (clipboardConfigLoaded) {
            val previousLimit = clipboardHistory.limit
            clipboardHistory.updateLimit(config.clipboardHistoryLimit)
            if (previousLimit != clipboardHistory.limit) persistClipboardHistory()
        }
        suppressSensitiveClipboardCapture()
        if (!config.clipboardHistoryEnabled) {
            cancelClipboardCaptures()
            clearPendingClipboardQueue()
            lastCapturedTextOffer = null
        } else if (!clipboardRecordingAllowed) {
            cancelClipboardCaptures()
        }
        syncClipboardListener()
    }

    private fun clearPendingClipboardQueue() {
        pendingClipboardQueue.clear()
        val orphaned = synchronized(pendingClipboardMediaLock) {
            if (pendingClipboardMedia.isEmpty()) emptyList()
            else pendingClipboardMedia.values.toList().also { pendingClipboardMedia.clear() }
        }
        if (orphaned.isNotEmpty()) {
            runCatching { clipboardExecutor.execute { orphaned.forEach { it.file.delete() } } }
        }
    }

    private fun enqueuePendingClipboardItem(item: StoredClipboardItem) {
        val evicted = pendingClipboardQueue.enqueue(item)
        if (evicted != null && evicted.isMedia) {
            val evictedMedia = synchronized(pendingClipboardMediaLock) {
                pendingClipboardMedia.remove(evicted.key)
            }
            if (evictedMedia != null) {
                runCatching { clipboardExecutor.execute { evictedMedia.file.delete() } }
            }
        }
    }

    /** Listener stays active for the service lifetime whenever clipboard history is enabled. */
    private fun syncClipboardListener() {
        val shouldListen = !serviceDestroyed &&
            clipboardConfigLoaded &&
            baseKeyboardConfig?.clipboardHistoryEnabled == true
        if (shouldListen) registerClipboardListener() else unregisterClipboardListener()
    }

    private fun registerClipboardListener() {
        if (clipboardListenerRegistered || serviceDestroyed) return
        val manager = clipboardManager ?: return
        manager.addPrimaryClipChangedListener(clipboardListener)
        clipboardListenerRegistered = true
    }

    private fun unregisterClipboardListener() {
        if (!clipboardListenerRegistered) return
        clipboardManager?.removePrimaryClipChangedListener(clipboardListener)
        clipboardListenerRegistered = false
    }

    private fun currentClipboardText(): String? {
        return currentClipboardSnapshot()?.text
    }

    private fun resolveItemMimeType(clip: ClipData, uri: Uri): String? = runCatching {
        contentResolver.getType(uri) ?: clip.description?.takeIf { it.mimeTypeCount > 0 }?.let { desc ->
            (0 until desc.mimeTypeCount)
                .map { desc.getMimeType(it) }
                .firstOrNull { !it.startsWith("text/") }
                ?: desc.getMimeType(0)
        }
    }.getOrNull()

    private fun extractClipTextSnapshots(clip: ClipData): List<ClipboardSnapshot> {
        if (clip.itemCount <= 0 || isSensitiveClip(clip.description)) return emptyList()
        val timestamp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) clip.description?.timestamp ?: 0L else 0L
        val limit = minOf(clip.itemCount, clipboardMaxItemsPerClip)
        val result = mutableListOf<ClipboardSnapshot>()
        for (index in 0 until limit) {
            val item = clip.getItemAt(index)
            val uri = item.uri
            var mime: String? = null
            if (uri != null) {
                if (uri.authority == "$packageName.fileprovider") continue
                mime = resolveItemMimeType(clip, uri)
                if (mime != null && !mime.startsWith("text/")) continue
            }
            // Reject oversized text and URI coercion before allocating or retaining a history copy.
            val value = item.text ?: continue
            if (value.isEmpty() || value.length > clipboardTextMaxChars) continue
            val text = value.toString()
            if (text.isBlank()) continue
            if (isCoercedUriText(text, uri?.toString(), uri?.scheme, mime)) continue
            result.add(ClipboardSnapshot(text, timestamp))
        }
        return result
    }

    private fun extractClipMediaUris(clip: ClipData): List<Uri> {
        if (clip.itemCount <= 0 || isSensitiveClip(clip.description)) return emptyList()
        val limit = minOf(clip.itemCount, clipboardMaxItemsPerClip)
        val result = mutableListOf<Uri>()
        for (index in 0 until limit) {
            val uri = clip.getItemAt(index).uri ?: continue
            if (uri.authority == "$packageName.fileprovider") continue
            val mime = resolveItemMimeType(clip, uri) ?: continue
            if (!mime.startsWith("text/") && uri.scheme == "content") {
                result.add(uri)
            }
        }
        return result
    }

    private fun currentClipboardSnapshot(): ClipboardSnapshot? {
        if (!clipboardHistoryVisible || !clipboardCaptureAllowed) return null
        val description = runCatching { clipboardManager?.primaryClipDescription }.getOrNull() ?: return null
        if (isSensitiveClip(description)) return null
        inputCounts.record("clipboard_read")
        val clip = runCatching { clipboardManager?.primaryClip }.getOrNull() ?: return null
        if (clip.itemCount <= 0 || isSensitiveClip(clip.description)) return null
        // Preserve media-only clip behavior: do not offer a text snapshot if the clip is media-only.
        val texts = extractClipTextSnapshots(clip)
        if (texts.isEmpty()) return null
        if (extractClipMediaUris(clip).isNotEmpty()) return null
        return texts.first()
    }

    /**
     * `ClipDescription.EXTRA_IS_SENSITIVE` is how password managers ask every
     * clipboard consumer, the system preview included, not to show the content.
     */
    private fun isSensitiveClip(description: ClipDescription?): Boolean {
        if (baseKeyboardConfig?.clipboardHideSensitive == false || description == null) return false
        return description.extras?.getBoolean("android.content.extra.IS_SENSITIVE") == true
    }

    private fun rememberCurrentClipboard(suggest: Boolean) {
        if (!clipboardHistoryLoaded) return
        if (!canReadClipboardForRecording(ClipboardCaptureSource.EXISTING_CLIP)) return
        handleClipData(source = ClipboardCaptureSource.EXISTING_CLIP, suggestIfVisible = suggest && inputViewShown)
    }

    private fun handleClipData(source: ClipboardCaptureSource, suggestIfVisible: Boolean) {
        val description = runCatching { clipboardManager?.primaryClipDescription }.getOrNull()
        val descTimestamp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) description?.timestamp ?: 0L else 0L
        val hideSensitive = baseKeyboardConfig?.clipboardHideSensitive != false
        val descSensitive = description?.extras?.getBoolean("android.content.extra.IS_SENSITIVE") == true
        when (evaluateClipboardDescription(
            hasDescription = description != null,
            markedSensitive = descSensitive,
            hideSensitive = hideSensitive,
            clipTimestamp = descTimestamp,
            lastObservedTimestamp = lastObservedClipTimestamp,
            source = source,
        )) {
            ClipboardDescriptionAction.SKIP_EMPTY,
            ClipboardDescriptionAction.SKIP_UNCHANGED -> return
            ClipboardDescriptionAction.SKIP_SENSITIVE -> {
                if (source == ClipboardCaptureSource.CLIP_CHANGED) {
                    lastCapturedTextOffer = null
                    if (inputViewShown) keyboardView?.clearRecentClipboardSuggestion()
                }
                return
            }
            ClipboardDescriptionAction.READ -> Unit
        }

        inputCounts.record("clipboard_read")
        val clip = runCatching { clipboardManager?.primaryClip }.getOrNull() ?: return
        if (clip.itemCount <= 0) return
        val sensitiveClip = isSensitiveClip(clip.description)
        if (!canRecordClipNow(clipMarkedSensitive = sensitiveClip, clearedOrDeleted = false, source = source)) {
            if (source == ClipboardCaptureSource.CLIP_CHANGED && sensitiveClip) {
                lastCapturedTextOffer = null
                if (inputViewShown) keyboardView?.clearRecentClipboardSuggestion()
            }
            return
        }

        val clipTimestamp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) clip.description?.timestamp ?: 0L else 0L
        val baseTimestamp = clipTimestamp.takeIf { it > 0L } ?: System.currentTimeMillis()
        val itemCount = minOf(clip.itemCount, clipboardMaxItemsPerClip)

        // Classify items once so self-copy (our own fileprovider URI) never mutates history,
        // clears deleted marks, or triggers suggestions.
        val textItems = mutableListOf<Pair<Int, String>>()
        val mediaItems = mutableListOf<Triple<Int, Uri, String>>()
        var sawSelfCopyUri = false
        for (index in 0 until itemCount) {
            val item = clip.getItemAt(index)
            val uri = item.uri
            var mime: String? = null
            if (uri != null) {
                if (uri.authority == "$packageName.fileprovider") {
                    sawSelfCopyUri = true
                    continue
                }
                mime = resolveItemMimeType(clip, uri)
                if (mime != null && !mime.startsWith("text/")) {
                    if (uri.scheme == "content") {
                        mediaItems.add(Triple(index, uri, mime))
                    }
                    continue
                }
            }
            val value = item.text ?: continue
            if (value.isEmpty() || value.length > clipboardTextMaxChars) continue
            val text = value.toString()
            if (text.isBlank()) continue
            if (isCoercedUriText(text, uri?.toString(), uri?.scheme, mime)) continue
            textItems.add(index to text)
        }

        if (textItems.isEmpty() && mediaItems.isEmpty()) {
            if (sawSelfCopyUri && clipTimestamp > 0L) {
                lastObservedClipTimestamp = clipTimestamp
            }
            return
        }

        // Deleted marks stay active while the clipboard still holds the deleted copy.
        val endsDeletedMarks = isNewClipboardCopy(source, clipTimestamp, lastObservedClipTimestamp) ||
            textItems.any { (_, text) ->
                !deletedClipboardMarks.isDeleted(clipboardTextFingerprint(text)) &&
                    (!clipboardHistoryLoaded || clipboardHistory.items.none { !it.isMedia && it.key == text })
            } || mediaItems.any { (_, uri, _) ->
                val fp = clipboardMediaFingerprint(uri.toString())
                !deletedClipboardMarks.isDeleted(fp) &&
                    (!clipboardHistoryLoaded || clipboardMedia.none { it.sourceFingerprint == fp })
            }

        var stateMutated = false
        if (source == ClipboardCaptureSource.CLIP_CHANGED && clipboardCaptureSuppressed) {
            clipboardCaptureSuppressed = false
            stateMutated = true
        }
        if (endsDeletedMarks) {
            if (deletedClipboardMarks.clear()) stateMutated = true
            lastSeenClipboardMedia = null
            lastSeenClipboardMediaFingerprints.clear()
            lastClipboardMediaFingerprint = null
        }
        if (clipTimestamp > 0L && clipTimestamp != lastObservedClipTimestamp) {
            lastObservedClipTimestamp = clipTimestamp
            stateMutated = true
        }

        val recordedTexts = mutableListOf<ClipboardSnapshot>()
        val anyMediaInClip = mediaItems.isNotEmpty()
        var historyMutated = false

        for ((index, uri, mime) in mediaItems) {
            val itemTimestamp = clipboardItemTimestamp(baseTimestamp, index)
            captureClipboardMediaItem(
                uri = uri,
                mime = mime,
                clipTimestamp = clipTimestamp,
                capturedAt = itemTimestamp,
            )
        }

        for ((index, text) in textItems) {
            val itemTimestamp = clipboardItemTimestamp(baseTimestamp, index)
            val textFp = clipboardTextFingerprint(text)
            if (deletedClipboardMarks.isDeleted(textFp)) {
                continue
            }
            val previous = if (clipboardHistoryLoaded) {
                clipboardHistory.items.firstOrNull { !it.isMedia && it.key == text }
            } else null
            val finalTimestamp = when {
                source == ClipboardCaptureSource.CLIP_CHANGED -> itemTimestamp
                clipTimestamp > 0L -> itemTimestamp
                else -> previous?.timestamp ?: itemTimestamp
            }
            val stored = StoredClipboardItem(key = text, text = text, timestamp = finalTimestamp)
            if (!clipboardHistoryLoaded) {
                enqueuePendingClipboardItem(stored)
            } else {
                if (clipboardHistory.remember(stored)) {
                    historyMutated = true
                }
            }
            recordedTexts.add(ClipboardSnapshot(text, finalTimestamp))
        }

        if (recordedTexts.isNotEmpty() && !anyMediaInClip) {
            val newest = recordedTexts.first()
            lastCapturedTextOffer = ClipboardSuggestionOffer(newest.text, newest.timestamp)
        } else if (anyMediaInClip && recordedTexts.isEmpty()) {
            lastCapturedTextOffer = null
        }

        if (clipboardHistoryLoaded && (historyMutated || stateMutated)) {
            persistClipboardHistory()
        }
        if (source == ClipboardCaptureSource.CLIP_CHANGED &&
            (historyMutated || recordedTexts.isNotEmpty() || anyMediaInClip)
        ) {
            dismissPostCommitPrediction()
        }
        if (inputViewShown && !serviceDestroyed) {
            if (clipboardHistoryLoaded && historyMutated) {
                keyboardView?.refreshClipboardItems(clipboardEntries())
            }
            if (suggestIfVisible && (historyMutated || (source == ClipboardCaptureSource.CLIP_CHANGED && recordedTexts.isNotEmpty()))) {
                offerCurrentClipboardSuggestionOnShow()
            } else if (anyMediaInClip && recordedTexts.isEmpty() && !editorAcceptsAnyClipboardImage()) {
                keyboardView?.clearRecentClipboardSuggestion()
            }
        }
    }

    private fun clipboardDirectory(): File = File(filesDir, "clipboard-history")

    private fun clipboardEntries(): List<ClipboardEntry> {
        if (!clipboardHistoryVisible) return emptyList()
        return clipboardHistory.items.mapNotNull { stored ->
            if (baseKeyboardConfig?.clipboardHistoryEnabled == false && !stored.pinned) return@mapNotNull null
            stored.text?.let {
                return@mapNotNull ClipboardEntry(
                    key = stored.key,
                    text = it,
                    timestamp = stored.timestamp,
                    preview = stored.preview,
                )
            }
            val media = clipboardMedia.firstOrNull { "media:${it.id}" == stored.key } ?: return@mapNotNull null
            ClipboardEntry(stored.key, mime = media.mime, name = media.name,
                size = media.size, width = media.width, height = media.height, thumb = media.thumb,
                timestamp = stored.timestamp)
        }
    }

    /** Open the provider stream during the IME's clipboard callback grant window (works while hidden too). */
    private fun captureClipboardMediaItem(
        uri: Uri,
        mime: String,
        clipTimestamp: Long,
        capturedAt: Long,
    ): Boolean {
        val snapshot = ClipboardMediaSnapshot(uri.toString(), clipTimestamp)
        val contentFingerprint = clipboardMediaFingerprint(snapshot.uri)
        val legacyFingerprint = clipboardFingerprint(snapshot.uri, snapshot.timestamp)
        if (snapshot == lastSeenClipboardMedia ||
            contentFingerprint in lastSeenClipboardMediaFingerprints ||
            contentFingerprint == lastClipboardMediaFingerprint ||
            deletedClipboardMarks.isDeleted(contentFingerprint) ||
            deletedClipboardMarks.isDeleted(legacyFingerprint)
        ) {
            return true
        }
        var displayName: String? = null
        var reportedSize = -1L
        runCatching {
            contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (nameIdx >= 0 && !cursor.isNull(nameIdx)) displayName = cursor.getString(nameIdx)
                    val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) reportedSize = cursor.getLong(sizeIdx)
                }
            }
        }
        if (reportedSize > clipboardMediaMaxBytes) return true
        val itemReservation = if (reportedSize in 1..clipboardMediaMaxBytes) reportedSize else clipboardMediaMaxBytes
        val reservedBytes = clipboardMediaReservedBytes.values.sum() + itemReservation
        val pinnedBytes = clipboardMedia.filter { clipboardHistory.isPinned("media:${it.id}", media = true) }.sumOf { it.size }
        if (clipboardMediaStreams.size >= clipboardMediaLimit || pinnedBytes + reservedBytes > clipboardMediaTotalBytes) return true
        val name = displayName?.take(160)?.takeIf { it.isNotBlank() } ?: "剪贴板文件"
        val stream = runCatching { contentResolver.openInputStream(uri) }.getOrNull() ?: return true
        // Reserve budget for every opened stream, including jobs awaiting main completion.
        while (clipboardMedia.sumOf { it.size } + reservedBytes > clipboardMediaTotalBytes) {
            val oldest = clipboardMedia.lastOrNull { !clipboardHistory.isPinned("media:${it.id}", media = true) }
                ?: break
            clipboardMedia.remove(oldest)
            clipboardHistory.remove("media:${oldest.id}", media = true)
            oldest.file.delete()
        }
        if (clipboardHistoryLoaded) {
            persistClipboardHistory()
            if (inputViewShown && !serviceDestroyed) keyboardView?.refreshClipboardItems(clipboardEntries())
        }
        val id = UUID.randomUUID().toString()
        val generation = clipboardMediaGeneration
        val extension = MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)
            ?.takeIf { it.matches(Regex("[a-zA-Z0-9]{1,10}")) } ?: "bin"
        clipboardMediaStreams[id] = stream
        clipboardMediaReservedBytes[id] = itemReservation
        try {
            clipboardExecutor.execute {
                val media = snapshotClipboardStream(stream, id, extension, mime, name, capturedAt, generation)
                    ?.copy(sourceFingerprint = contentFingerprint)
                mainHandler.post {
                    clipboardMediaStreams.remove(id)
                    clipboardMediaReservedBytes.remove(id)
                    if (serviceDestroyed || generation != clipboardMediaGeneration ||
                        baseKeyboardConfig?.clipboardHistoryEnabled != true
                    ) {
                        media?.file?.delete()
                        return@post
                    }
                    if (media != null) {
                        val stored = StoredClipboardItem(
                            key = "media:${media.id}", timestamp = media.ts, fileName = media.file.name,
                            mime = media.mime, name = media.name, size = media.size, width = media.width, height = media.height,
                            sourceFingerprint = contentFingerprint,
                        )
                        if (!clipboardHistoryLoaded) {
                            synchronized(pendingClipboardMediaLock) {
                                pendingClipboardMedia[stored.key] = media
                            }
                            enqueuePendingClipboardItem(stored)
                        } else {
                            clipboardMedia.add(0, media)
                            clipboardMedia.sortByDescending { it.ts }
                            clipboardHistory.remember(stored)
                            enforceClipboardMediaTotalBytes()
                            lastClipboardMediaFingerprint = contentFingerprint
                            persistClipboardHistory()
                            if (inputViewShown) {
                                keyboardView?.refreshClipboardItems(clipboardEntries())
                                if (currentEditorAcceptsMime(media.mime)) {
                                    offerCurrentClipboardSuggestionOnShow()
                                }
                            }
                        }
                    }
                    logClipboardMedia()
                }
            }
            lastSeenClipboardMedia = snapshot
            lastSeenClipboardMediaFingerprints.add(contentFingerprint)
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            clipboardMediaStreams.remove(id)
            clipboardMediaReservedBytes.remove(id)
            runCatching { stream.close() }
            if (lastSeenClipboardMedia == snapshot) lastSeenClipboardMedia = null
        }
        return true
    }

    private fun enforceClipboardMediaTotalBytes() {
        while (clipboardMedia.sumOf { it.size } > clipboardMediaTotalBytes) {
            val oldest = clipboardMedia.lastOrNull { !clipboardHistory.isPinned("media:${it.id}", media = true) }
                ?: break
            clipboardMedia.remove(oldest)
            clipboardHistory.remove("media:${oldest.id}", media = true)
            oldest.file.delete()
        }
    }

    private fun snapshotClipboardStream(
        stream: InputStream, id: String, extension: String, mime: String, name: String,
        timestamp: Long, generation: Long,
    ): ClipboardMedia? {
        val directory = clipboardDirectory()
        val file = File(directory, "$id.$extension")
        var retained = false
        try {
            stream.use { input ->
                // Generation changes cancel captures without deleting persisted history.
                val plain = ClipboardEncryption.readBounded(input, clipboardMediaMaxBytes.toInt())
                val bytes = plain.size.toLong()
                if (bytes == 0L || generation != clipboardMediaGeneration) return null
                val encrypted = ClipboardEncryption.encrypt(plain)
                val output = synchronized(clipboardMediaFileLock) {
                    if (generation != clipboardMediaGeneration) return null
                    file.parentFile?.mkdirs()
                    file.outputStream()
                }
                output.use { it.write(encrypted) }
                var width = 0
                var height = 0
                var thumb: Bitmap? = null
                if (mime.startsWith("image/")) {
                    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    BitmapFactory.decodeByteArray(plain, 0, plain.size, bounds)
                    width = bounds.outWidth.coerceAtLeast(0)
                    height = bounds.outHeight.coerceAtLeast(0)
                    if (width > 0 && height > 0 && width.toLong() * height <= clipboardMaxPixels) {
                        var sample = 1
                        while ((maxOf(width, height) + sample - 1) / sample > clipboardThumbPx) sample *= 2
                        val options = BitmapFactory.Options().apply {
                            inSampleSize = sample
                            inPreferredConfig = Bitmap.Config.RGB_565
                        }
                        thumb = BitmapFactory.decodeByteArray(plain, 0, plain.size, options)?.let { decoded ->
                            if (decoded.config == Bitmap.Config.RGB_565) decoded
                            else decoded.copy(Bitmap.Config.RGB_565, false).also { decoded.recycle() }
                        }
                    }
                }
                if (generation != clipboardMediaGeneration) return null
                retained = true
                return ClipboardMedia(id, file, mime, name, bytes, width, height, timestamp, thumb)
            }
        } catch (_: Exception) {
            return null
        } catch (_: OutOfMemoryError) {
            return null
        } finally {
            if (!retained) file.delete()
        }
    }

    private fun releaseClipboardMediaThumbnails() {
        clipboardMedia.replaceAll { it.copy(thumb = null) }
        if (inputViewShown && !serviceDestroyed) keyboardView?.refreshClipboardItems(clipboardEntries())
    }

    private fun cancelClipboardCaptures() {
        synchronized(clipboardMediaFileLock) {
            clipboardMediaGeneration++
        }
        clipboardMediaStreams.values.forEach { runCatching { it.close() } }
        clipboardMediaStreams.clear()
        clipboardMediaReservedBytes.clear()
        lastSeenClipboardMedia = null
        lastSeenClipboardMediaFingerprints.clear()
    }

    private fun restoreClipboardHistory() {
        clipboardExecutor.execute {
            // Load settings alongside history so background clipboard capture can activate
            // as soon as the service starts, even before the keyboard view is ever opened.
            val loadedConfig = if (KeytaoAndroidPaths.userRootOrNull(this) != null) {
                runCatching { KeytaoAndroidImeConfig.load(this) }.getOrNull()
            } else null
            // Keep up to the supported maximum until the current config is available on the main thread.
            val restored = ClipboardHistoryState(200)
            val media = mutableListOf<ClipboardMedia>()
            val payload = try {
                val prefsFile = File(applicationInfo.dataDir, "shared_prefs/keytao_ime_clipboard.xml")
                if (listOf(prefsFile, File("${prefsFile.path}.bak")).any { it.length() > clipboardPrefsMaxBytes }) {
                    require(deleteSharedPreferences("keytao_ime_clipboard"))
                }
                val encoded = clipboardPreferences.getString("encryptedHistory", null)
                if (encoded == null) null else {
                    require(encoded.length <= clipboardPrefsMaxBytes)
                    val plain = ClipboardEncryption.decrypt(Base64.decode(encoded, Base64.NO_WRAP))
                    require(plain.size <= clipboardHistoryMaxBytes)
                    JSONObject(String(plain, Charsets.UTF_8)).also {
                        restored.restore(it.getJSONArray("history").toString())
                    }
                }
            } catch (_: Exception) {
                null
            }
            if (payload == null) restored.restore("[]")
            restored.items.forEach { stored ->
                if (!stored.isMedia) {
                    if ((stored.text?.length ?: 0) > clipboardTextMaxChars || stored.key.length > clipboardTextMaxChars) {
                        restored.remove(stored.key)
                    }
                    return@forEach
                }
                val file = File(clipboardDirectory(), stored.fileName ?: return@forEach)
                val valid = runCatching {
                    require(stored.size in 1..clipboardMediaMaxBytes)
                    require(file.isFile && file.length() == stored.size + ClipboardEncryption.overheadBytes)
                    require(media.sumOf { it.size } + stored.size <= clipboardMediaTotalBytes)
                    require(stored.mime != null)
                    val plain = file.inputStream().use {
                        ClipboardEncryption.decrypt(ClipboardEncryption.readBounded(
                            it, ClipboardEncryption.mediaMaxBytes + ClipboardEncryption.overheadBytes,
                        ))
                    }
                    require(plain.size.toLong() == stored.size)
                }.isSuccess
                if (!valid) restored.remove(stored.key, media = true)
                else media.add(ClipboardMedia(
                    stored.key.removePrefix("media:"), file, stored.mime ?: return@forEach,
                    stored.name ?: "剪贴板文件", stored.size, stored.width, stored.height, stored.timestamp, null,
                    sourceFingerprint = stored.sourceFingerprint,
                ))
            }
            val retained = media.map { it.file.name }.toSet()
            runCatching {
                val pendingFiles = synchronized(pendingClipboardMediaLock) {
                    pendingClipboardMedia.values.map { it.file.name }.toSet()
                }
                clipboardDirectory().listFiles()?.filter { it.isFile && it.name !in retained && it.name !in pendingFiles }?.forEach { it.delete() }
            }
            // Legacy plaintext history is discarded rather than reintroducing unencrypted records.
            if (payload == null) runCatching { deleteSharedPreferences("keytao_ime_clipboard") }
            mainHandler.post {
                if (serviceDestroyed) return@post
                if (loadedConfig != null && !clipboardConfigLoaded) {
                    clipboardConfigLoaded = true
                    baseKeyboardConfig = loadedConfig
                    updateReloadStampObserver()
                }
                if (clipboardConfigLoaded) baseKeyboardConfig?.let { restored.updateLimit(it.clipboardHistoryLimit) }
                clipboardHistory = restored
                clipboardMedia.addAll(media.sortedByDescending { it.ts })
                clipboardCaptureSuppressed = clipboardCaptureSuppressed || (payload?.optBoolean("captureSuppressed", false) ?: false)
                if (deletedClipboardMarks.isEmpty()) {
                    val persistedMarks = mutableListOf<String>()
                    payload?.optJSONArray("deletedFingerprints")?.let { arr ->
                        for (i in 0 until arr.length()) {
                            (arr.opt(i) as? String)?.takeIf { it.isNotBlank() }?.let(persistedMarks::add)
                        }
                    }
                    (payload?.opt("suppressedFingerprint") as? String)?.takeIf { it.isNotBlank() }?.let(persistedMarks::add)
                    if (persistedMarks.isNotEmpty()) deletedClipboardMarks.restore(persistedMarks)
                }
                if (lastClipboardMediaFingerprint == null) {
                    lastClipboardMediaFingerprint = payload?.opt("lastMediaFingerprint") as? String
                }
                if (lastObservedClipTimestamp == 0L) {
                    lastObservedClipTimestamp = payload?.optLong("lastObservedClipTimestamp", 0L)?.coerceAtLeast(0L) ?: 0L
                }
                clipboardHistoryLoaded = true
                val queued = pendingClipboardQueue.drain()
                if (queued.isNotEmpty() && baseKeyboardConfig?.clipboardHistoryEnabled == true) {
                    for (item in queued) {
                        if (item.isMedia) {
                            val queuedMedia = synchronized(pendingClipboardMediaLock) {
                                pendingClipboardMedia.remove(item.key)
                            } ?: continue
                            clipboardMedia.add(0, queuedMedia)
                            clipboardMedia.sortByDescending { it.ts }
                            clipboardHistory.remember(item)
                            queuedMedia.sourceFingerprint?.let { lastClipboardMediaFingerprint = it }
                        } else {
                            clipboardHistory.remember(item)
                        }
                    }
                    enforceClipboardMediaTotalBytes()
                } else {
                    clearPendingClipboardQueue()
                }
                persistClipboardHistory()
                syncClipboardListener()
                // Capture any copy made during startup before config/history finished loading,
                // even if the keyboard is currently hidden.
                if (shouldCaptureExistingClipboardAfterRestore(
                        configLoaded = clipboardConfigLoaded,
                        historyEnabled = baseKeyboardConfig?.clipboardHistoryEnabled == true,
                        hideSensitive = baseKeyboardConfig?.clipboardHideSensitive != false,
                        inputViewShown = inputViewShown,
                        hasActiveEditor = inputStarted,
                        sensitiveField = !privacyMode.allowsClipboard,
                        captureSuppressedFromSensitiveField = clipboardCaptureSuppressed,
                    )
                ) {
                    rememberCurrentClipboard(suggest = false)
                }
                if (inputViewShown) {
                    offerCurrentClipboardSuggestionOnShow()
                    keyboardView?.refreshClipboardItems(clipboardEntries())
                }
            }
        }
    }

    private fun persistClipboardHistory() {
        if (!clipboardHistoryLoaded || serviceDestroyed) return
        val retained = clipboardHistory.items.filter { it.isMedia }.map { it.key }.toSet()
        val removed = clipboardMedia.filter { "media:${it.id}" !in retained }
        clipboardMedia.removeAll(removed.toSet())
        if (removed.isNotEmpty()) clipboardExecutor.execute { removed.forEach { it.file.delete() } }
        synchronized(clipboardPersistenceLock) {
            pendingClipboardPersistence = ClipboardPersistence(
                clipboardHistory.items, clipboardHistory.limit,
                clipboardCaptureSuppressed,
                deletedClipboardMarks.snapshot(),
                lastClipboardMediaFingerprint,
                lastObservedClipTimestamp,
            )
            if (clipboardPersistenceRunning) return
            clipboardPersistenceRunning = true
        }
        clipboardExecutor.execute {
            while (true) {
                val snapshot = synchronized(clipboardPersistenceLock) {
                    val next = pendingClipboardPersistence
                    pendingClipboardPersistence = null
                    if (next == null) clipboardPersistenceRunning = false
                    next
                } ?: break
                try {
                    val history = ClipboardHistoryState(snapshot.historyLimit)
                    snapshot.items.asReversed().forEach { history.remember(it) }
                    val payload = JSONObject().apply {
                        put("history", JSONArray(history.encode(clipboardHistoryItemsMaxBytes)))
                        put("captureSuppressed", snapshot.captureSuppressed)
                        put("deletedFingerprints", JSONArray(snapshot.deletedFingerprints))
                        put("suppressedFingerprint", snapshot.deletedFingerprints.lastOrNull())
                        put("lastMediaFingerprint", snapshot.lastMediaFingerprint)
                        put("lastObservedClipTimestamp", snapshot.lastObservedClipTimestamp)
                    }.toString().toByteArray(Charsets.UTF_8)
                    require(payload.size <= clipboardHistoryMaxBytes)
                    val encrypted = Base64.encodeToString(ClipboardEncryption.encrypt(payload), Base64.NO_WRAP)
                    clipboardPreferences.edit().clear().putString("encryptedHistory", encrypted).commit()
                } catch (_: Exception) {
                    runCatching { clipboardPreferences.edit().clear().commit() }
                }
            }
        }
    }

    private fun clipboardFingerprint(value: String, timestamp: Long): String =
        MessageDigest.getInstance("SHA-256").digest("$timestamp\u0000$value".toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it.toInt() and 0xff) }

    private fun clipboardTextFingerprint(text: String): String =
        MessageDigest.getInstance("SHA-256").digest("t\u0000$text".toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it.toInt() and 0xff) }

    private fun clipboardMediaFingerprint(uriString: String): String =
        MessageDigest.getInstance("SHA-256").digest("m\u0000$uriString".toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it.toInt() and 0xff) }

    private fun logClipboardMedia() {
        val count = clipboardMedia.size
        val bytes = clipboardMedia.sumOf { it.size }
        KeytaoRuntimeLog.event("ui", "clipboard_media") {
            put("count", count)
            put("bytes", bytes)
        }
    }

    private fun suppressSensitiveClipboardCapture() {
        if (!clipboardActiveSensitiveField || baseKeyboardConfig?.clipboardHideSensitive == false || clipboardCaptureSuppressed) return
        clipboardCaptureSuppressed = true
        persistClipboardHistory()
    }

    private fun recordConsumedClipboardOffer(key: String, timestamp: Long) {
        consumedClipboardOffers.add(key to timestamp)
        while (consumedClipboardOffers.size > 64) {
            consumedClipboardOffers.iterator().apply {
                if (hasNext()) {
                    next()
                    remove()
                }
            }
        }
    }

    private fun currentEditorAcceptsMime(mime: String?): Boolean {
        if (mime.isNullOrBlank() || Build.VERSION.SDK_INT < Build.VERSION_CODES.N_MR1) return false
        val editor = currentInputEditorInfo ?: return false
        if (currentInputConnection == null) return false
        return mimeAccepted(mime, EditorInfoCompat.getContentMimeTypes(editor))
    }

    private fun editorAcceptsAnyClipboardImage(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N_MR1) return false
        val editor = currentInputEditorInfo ?: return false
        if (currentInputConnection == null) return false
        return EditorInfoCompat.getContentMimeTypes(editor).any { it == "*/*" || it.startsWith("image/") }
    }

    private fun offerCurrentClipboardSuggestionOnShow() {
        if (!inputViewShown || serviceDestroyed || !clipboardHistoryLoaded || !clipboardSuggestionAllowed) return
        val now = System.currentTimeMillis()
        val timeoutMs = (baseKeyboardConfig?.clipboardSuggestionTimeoutSec ?: 30).coerceIn(5, 120) * 1_000L
        val selected = selectClipboardSuggestionOffers(
            items = clipboardHistory.items,
            now = now,
            windowMs = timeoutMs,
            consumedKeys = consumedClipboardOffers,
            maxCount = 5,
            mediaCommitAccepted = ::currentEditorAcceptsMime,
        )
        if (selected.isEmpty()) return
        val chips = selected.mapNotNull { item ->
            if (item.isMedia) {
                val media = clipboardMedia.firstOrNull { "media:${it.id}" == item.key } ?: return@mapNotNull null
                ClipboardSuggestionChip(
                    id = "${item.key}@${item.timestamp}",
                    key = item.key,
                    text = null,
                    timestamp = item.timestamp,
                    isMedia = true,
                    thumb = media.thumb,
                    preview = "",
                )
            } else {
                val text = item.text ?: return@mapNotNull null
                ClipboardSuggestionChip(
                    id = "${item.key}@${item.timestamp}",
                    key = item.key,
                    text = text,
                    timestamp = item.timestamp,
                    isMedia = false,
                    preview = item.preview,
                )
            }
        }
        if (chips.isEmpty()) return
        val newest = chips.first()
        newest.text?.let { lastOfferedClip = ClipboardSuggestionOffer(it, newest.timestamp) }
        memoryReminderController.onCompetingStripAppeared()
        keyboardView?.showRecentClipboardSuggestions(chips, timeoutMs)
    }

    /**
     * Push the last known readiness to the keyboard. Probing the data directory
     * and bringing librime up happens in [scheduleAvailabilityRefresh]; the
     * lifecycle callbacks only read this snapshot.
     */
    private fun applyAvailability(): Boolean {
        keyboardView?.updateAvailability(inputAvailable, unavailableMessage)
        keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
        showDeploymentHint()
        return inputAvailable
    }

    private fun showDeploymentHint(hint: String? = engine.deploymentHint) {
        keyboardView?.updateDeploymentHint(hint)
        val appeared = hint != null && pendingDeploymentHint == null
        // ponytail: if core drops 正在部署中 without a result, this polls at 500 ms (as base did) until the next field reset.
        pendingDeploymentHint = AndroidKeyMapper.pendingDeploymentHint(pendingDeploymentHint, hint)
        // READY stops the retry while no hint is shown; restart it so this hint can update and expire.
        if (appeared && lastReadiness == Readiness.READY) scheduleReadinessRetry()
    }

    private fun showSchemeProgress(view: KeytaoKeyboardView, progress: String?): Boolean {
        val finished = view.updateSchemeOperationProgress(progress)
        val appeared = progress != null && !schemeProgressShown
        schemeProgressShown = progress != null
        // An idle open panel polls every 5 s; speed up so progress updates and completion show promptly.
        if (appeared && lastReadiness == Readiness.READY) scheduleReadinessRetry()
        return finished
    }

    private fun shouldRetryReadiness(): Boolean = when (lastReadiness) {
        Readiness.STORAGE_NOT_READY,
        Readiness.PERMISSION_MISSING,
        Readiness.NOT_DEPLOYED,
        Readiness.DEPLOYING,
        Readiness.NATIVE_UNAVAILABLE,
        -> true
        else -> false
    }

    private fun refreshAvailabilityFromHardware() {
        val nowMs = SystemClock.uptimeMillis()
        if (nowMs - lastHardwareStampCheckMs < 1_000L) return
        lastHardwareStampCheckMs = nowMs
        scheduleAvailabilityRefresh()
    }

    private fun scheduleAvailabilityRefresh(pollReloadStamp: Boolean = false) {
        if (serviceDestroyed || !::engine.isInitialized || availabilityRefreshPending) return
        if (pollReloadStamp && !shouldPollReloadStamp()) return
        availabilityRefreshPending = true
        val reloadPresentation = presentationLoadedWithoutRoot
        val resumingAlgorithm = lastReadiness == Readiness.ENGINE_DISABLED
        val retryReadiness = shouldRetryReadiness() &&
            (lastReadiness == Readiness.DEPLOYING || readinessRetryCount < 30)
        if (pollReloadStamp && retryReadiness) readinessRetryCount++
        val optionsView = keyboardView?.takeIf { inputViewShown && it.rimePanelOpen }
        val optionsGeneration = rimeOptionsGeneration
        engine.runInBackground {
            val signature = runCatching { engine.reloadStampSignature() }.getOrNull()
            val stampChanged = signature != lastReloadStampSignature
            lastReloadStampSignature = signature
            engine.refreshDeploymentHint()
            val schemeProgress = if (optionsView != null) engine.schemeOperationProgress() else null
            val readiness = if (!pollReloadStamp || retryReadiness || stampChanged) {
                runCatching { engine.refreshReadiness() }.getOrDefault(Readiness.NATIVE_UNAVAILABLE)
            } else null
            val resumedState = if (resumingAlgorithm && readiness == Readiness.READY) {
                engine.state().withoutTransientCommit()
            } else null
            val rootAvailable = readiness != null && readiness != Readiness.STORAGE_NOT_READY &&
                readiness != Readiness.PERMISSION_MISSING
            val recovered = reloadPresentation && rootAvailable
            val configSignature = if (KeytaoAndroidPaths.isUserRootResolved()) {
                KeytaoAndroidPaths.imeConfigFileOrNull(this)?.let { file ->
                    if (file.isFile) "${file.lastModified()}:${file.length()}" else "missing"
                }
            } else null
            val configChanged = configSignature != null && configSignature != lastImeConfigSignature
            lastImeConfigSignature = configSignature
            val shouldLoadConfig = KeytaoAndroidPaths.isUserRootResolved() && (
                configChanged || (rootAvailable && (!clipboardConfigLoaded || recovered || stampChanged || !pollReloadStamp))
            )
            val config = if (shouldLoadConfig) {
                runCatching { KeytaoAndroidImeConfig.load(this) }.getOrNull()
            } else null
            val themeStale = KeytaoAndroidPaths.isUserRootResolved() &&
                KeytaoThemeResolver.isStale(this, reloadStamp = signature)
            val theme = if (shouldRefreshThemeOnAvailability(recovered, stampChanged, themeStale)) {
                runCatching { KeytaoThemeResolver.resolve(this, reloadStamp = signature) }.getOrNull()
            } else null
            mainHandler.post {
                availabilityRefreshPending = false
                if (reloadStampRefreshPending) {
                    reloadStampRefreshPending = false
                    scheduleAvailabilityRefresh()
                }
                if (serviceDestroyed || (pollReloadStamp && !shouldPollReloadStamp())) return@post
                if (stampChanged) {
                    readinessRetryCount = 0
                    readinessRetryDelayMs = 500L
                }
                config?.let { loaded ->
                    val firstConfigLoad = !clipboardConfigLoaded
                    clipboardConfigLoaded = true
                    if (inputViewShown) {
                        applyKeyboardPresentation(loaded, resolvedTheme = theme)
                        if (firstConfigLoad || recovered) {
                            rememberCurrentClipboard(suggest = false)
                            offerCurrentClipboardSuggestionOnShow()
                        }
                    } else {
                        applyClipboardConfigWhileHidden(loaded)
                    }
                }
                if (rootAvailable) updateReloadStampObserver()
                theme?.let { nextTheme ->
                    if (shouldApplyLiveTheme(recovered, keyboardView?.hasTheme(nextTheme) == true)) {
                        updatePresentedTheme(nextTheme)
                    }
                }
                if (config != null && theme != null) presentationLoadedWithoutRoot = false
                showDeploymentHint()
                val schemeWorkFinished = optionsView != null && optionsView === keyboardView &&
                    optionsGeneration == rimeOptionsGeneration && inputViewShown &&
                    showSchemeProgress(optionsView, schemeProgress)
                if (readiness != null && (!pollReloadStamp || readiness != Readiness.READY ||
                        readiness != lastReadiness || stampChanged)) {
                    if (engine.nativeReady && !editorUpdatePending && resumedState != null) {
                        currentState = resumedState
                        keyboardView?.updateState(currentState)
                    }
                    applyReadiness(readiness)
                } else {
                    if (schemeWorkFinished && inputAvailable) refreshRimeOptions(inBackground = true)
                    scheduleReadinessRetry()
                }
                // The first view may have loaded defaults after this refresh was scheduled.
                if (!reloadPresentation && presentationLoadedWithoutRoot && rootAvailable) {
                    scheduleAvailabilityRefresh()
                }
            }
        }
    }

    private fun applyReadiness(snapshot: Readiness) {
        val readiness = if (snapshot == Readiness.READY && !engine.nativeReady) {
            Readiness.NATIVE_UNAVAILABLE
        } else snapshot
        val previous = lastReadiness
        if (previous != readiness) {
            KeytaoRuntimeLog.event("lifecycle", "ime_readiness_changed") {
                put("from", previous?.name ?: "unknown")
                put("to", readiness.name)
            }
        }
        if (readiness == Readiness.ENGINE_DISABLED && previous != readiness) {
            resetDeploymentInput()
            if (composing) hostInputGate.hostConnection(currentInputConnection)?.commitText("", 1)
            composing = false
            currentState = KeytaoImeState.empty(asciiMode = true)
            rimeOptionsGeneration++
            englishSchemaId = null
            currentRimeSchemaId = null
            lastChineseSchemaId = null
            chineseSwitchSnapshot = emptyMap()
            if (keyboardView?.rimePanelOpen == true) keyboardView?.closeOverlayPanel()
            keyboardView?.updateRimeOptions(KeytaoRimeOptionsState.EMPTY)
            keyboardView?.updateState(currentState)
            syncFloatingCodeView()
        }
        lastReadiness = readiness
        val message = when (readiness) {
            Readiness.STORAGE_NOT_READY -> preparingMessage
            Readiness.PERMISSION_MISSING -> "请在 KeyTao App 中开启文件访问权限"
            Readiness.UNWRITABLE -> "无法写入 KeyTao 数据目录，请重新安装 KeyTao"
            Readiness.NOT_INSTALLED -> defaultUnavailableMessage
            Readiness.NOT_DEPLOYED -> "请先在 KeyTao App 部署方案"
            Readiness.DEPLOYING -> ""
            Readiness.ENGINE_DISABLED -> "算法引擎已关闭"
            Readiness.NATIVE_UNAVAILABLE -> "RIME 运行库未就绪，请重新安装 KeyTao"
            Readiness.READY -> ""
        }
        inputAvailable = readiness == Readiness.READY && !editorUpdatePending && engine.nativeReady
        unavailableMessage = if (readiness == Readiness.DEPLOYING) "" else message.ifEmpty { preparingMessage }
        keyboardView?.updateAvailability(inputAvailable, unavailableMessage)
        keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
        showDeploymentHint()
        if (inputAvailable) refreshRimeOptions(inBackground = true)
        updateReloadStampObserver()
        scheduleReadinessRetry()
    }

    private fun hardwareKeyboardActive(): Boolean =
        !BuildConfig.GOOGLE_PLAY_DISTRIBUTION &&
            Process.is64Bit() &&
            currentInputStarted &&
            resources.configuration.keyboard > Configuration.KEYBOARD_NOKEYS

    private fun shouldObserveReloadStamp(): Boolean =
        !serviceDestroyed && (engine.nativeReady || hardwareKeyboardActive() || KeytaoAndroidPaths.isUserRootResolved())

    private fun updateReloadStampObserver() {
        if (!shouldObserveReloadStamp()) {
            stopReloadStampObserver()
            return
        }
        val dir = KeytaoAndroidPaths.userRootOrNull(this) ?: run {
            stopReloadStampObserver()
            return
        }
        if (reloadStampObservedDir == dir.absolutePath && reloadStampObserver != null) return
        stopReloadStampObserver()
        val mask = FileObserver.CLOSE_WRITE or FileObserver.MOVED_TO or FileObserver.CREATE or FileObserver.DELETE
        val onEvent: (Int, String?) -> Unit = { _, path ->
            if (path == null || path == "keytao-ime.reload" || path == "android_ime.json") {
                mainHandler.post {
                    if (shouldObserveReloadStamp()) {
                        if (availabilityRefreshPending) reloadStampRefreshPending = true
                        else scheduleAvailabilityRefresh()
                    }
                }
            }
        }
        val observer = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            object : FileObserver(dir, mask) {
                override fun onEvent(event: Int, path: String?) = onEvent(event, path)
            }
        } else {
            @Suppress("DEPRECATION")
            object : FileObserver(dir.absolutePath, mask) {
                override fun onEvent(event: Int, path: String?) = onEvent(event, path)
            }
        }
        runCatching {
            observer.startWatching()
            reloadStampObserver = observer
            reloadStampObservedDir = dir.absolutePath
        }
    }

    private fun stopReloadStampObserver() {
        runCatching { reloadStampObserver?.stopWatching() }
        reloadStampObserver = null
        reloadStampObservedDir = null
    }

    private fun scheduleReadinessRetry() {
        mainHandler.removeCallbacks(readinessRetry)
        if (shouldPollReloadStamp()) {
            // Keep polling the stamp after the full readiness probe budget is exhausted.
            val delayMs = if (lastReadiness == Readiness.READY || lastReadiness == Readiness.DEPLOYING) {
                500L
            } else readinessRetryDelayMs
            val statusShown = pendingDeploymentHint != null || schemeProgressShown
            mainHandler.postDelayed(readinessRetry, AndroidKeyMapper.readinessRetryDelayMs(lastReadiness, delayMs, statusShown))
            readinessRetryDelayMs = (delayMs * 2).coerceAtMost(5_000L)
        }
    }

    private fun shouldPollReloadStamp(): Boolean = AndroidKeyMapper.shouldScheduleReloadStampTimer(
        serviceDestroyed = serviceDestroyed,
        inputViewShown = inputViewShown,
        hardwareKeyboardActive = hardwareKeyboardActive(),
        readiness = lastReadiness,
        retryCount = readinessRetryCount,
        deploymentHintShown = pendingDeploymentHint != null,
        rimePanelOpen = keyboardView?.rimePanelOpen == true,
    )

    private fun configuredEnglishMode(): String {
        return baseKeyboardConfig?.englishMode ?: keyboardView?.currentConfig()?.englishMode ?: "schema"
    }

    private fun usesEnglishSchema(): Boolean {
        return configuredEnglishMode() == "schema" && englishSchemaId != null
    }

    private fun isEnglishMode(): Boolean {
        return bypassAsciiActive || currentState.asciiMode || (englishSchemaId != null && currentRimeSchemaId == englishSchemaId)
    }

    private fun showUnavailableMessage(refresh: Boolean = true) {
        engine.deploymentKeyPressed()
        if (refresh) scheduleAvailabilityRefresh()
        showDeploymentHint()
        keyboardView?.showMessage(unavailableMessage)
    }

    private fun resetDeploymentInput() {
        deploymentInputGeneration++
        deferredDeploymentKeys.clear()
        deploymentKeyScheduled = false
        engine.resetDeploymentInput()
        pendingDeploymentHint = null
        showDeploymentHint(null)
    }

    private fun deferDeploymentKey(markPressed: Boolean = true, action: () -> Unit): Boolean {
        if (runningDeferredDeploymentKey || (!markPressed && !deploymentKeyScheduled)) return false
        if (markPressed) engine.deploymentKeyPressed()
        showDeploymentHint()
        if (!deploymentKeyScheduled && !engine.deploymentBlocksInput()) return false
        val view = keyboardView?.takeIf { it.isAttachedToWindow && it.isShown } ?: return false
        deferredDeploymentKeys.addLast(action)
        if (deploymentKeyScheduled) return true
        deploymentKeyScheduled = true
        val generation = deploymentInputGeneration
        // Let the candidate hint paint before the existing synchronous key wait.
        view.postOnAnimation {
            view.post {
                if (generation != deploymentInputGeneration || serviceDestroyed) return@post
                deploymentKeyScheduled = false
                runningDeferredDeploymentKey = true
                try {
                    while (generation == deploymentInputGeneration && deferredDeploymentKeys.isNotEmpty()) {
                        deferredDeploymentKeys.removeFirst().invoke()
                    }
                } finally {
                    runningDeferredDeploymentKey = false
                    if (generation == deploymentInputGeneration) {
                        engine.refreshDeploymentHint()
                        showDeploymentHint()
                    }
                }
            }
        }
        return true
    }

    /**
     * IME windows are not padded for the navigation bar or the gesture handle;
     * the real bottom inset has to come from WindowInsets instead of a constant.
     */
    private fun handleSystemBottomInsetChanged(insetPx: Int, navigationInsetPx: Int) {
        val density = resources.displayMetrics.density
        fun insetDp(px: Int) = if (density > 0f) (px / density).roundToInt().coerceIn(0, 96) else 0
        val systemInset = insetDp(insetPx)
        val navigationInset = insetDp(navigationInsetPx)
        if (systemInset == systemBottomInsetDp && navigationInset == navigationBottomInsetDp) return
        systemBottomInsetDp = systemInset
        navigationBottomInsetDp = navigationInset
        // The callback arrives inside the traversal that is about to measure us,
        // so re-laying out is deferred to the next frame.
        mainHandler.post {
            baseKeyboardConfig?.let { applyKeyboardPresentation(it, keyboardLayoutState) }
        }
    }

    override fun onUserInteraction() {
        if (voiceInput.state != KeytaoVoiceInput.State.IDLE) cancelVoiceInput()
    }

    override fun onKeyboardLeaving() {
        if (voiceInput.state != KeytaoVoiceInput.State.IDLE) leaveVoiceInput()
    }

    private fun refreshVoiceRecognitionAvailability() {
        if (serviceDestroyed) return
        if (voiceAvailabilityRefreshPending) {
            voiceAvailabilityRefreshQueued = true
            return
        }
        voiceAvailabilityRefreshPending = true
        runCatching {
            ioExecutor.execute {
                val available = KeytaoVoiceSupport.isVoiceInputEnabled(this) &&
                    KeytaoVoiceSupport.isRecognitionAvailable(this)
                val denied = KeytaoVoicePermissionActivity.isPermanentlyDenied(this)
                mainHandler.post {
                    voiceAvailabilityRefreshPending = false
                    val changed = voiceRecognitionAvailable != available || cachedVoicePermanentlyDenied != denied
                    voiceRecognitionAvailable = available
                    cachedVoicePermanentlyDenied = denied
                    if (!serviceDestroyed && changed) {
                        refreshVoiceInput()
                    }
                    if (!serviceDestroyed && voiceAvailabilityRefreshQueued) {
                        voiceAvailabilityRefreshQueued = false
                        refreshVoiceRecognitionAvailability()
                    }
                }
            }
        }.onFailure {
            voiceAvailabilityRefreshPending = false
            voiceAvailabilityRefreshQueued = false
        }
    }

    private fun refreshVoiceInput() {
        keyboardView?.updateVoiceInput(
            available = voiceRecognitionAvailable && inputViewShown && !serviceDestroyed,
            privacyAllowed = emojiSearchQuery == null && !directInputEditor && privacyMode.allowsComposing && privacyMode.allowsVoiceInput,
            permanentlyDenied = cachedVoicePermanentlyDenied,
            voiceState = voiceInput.state,
        )
        keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
        syncHandwritingFullScreenState()
        syncFloatingCodeView()
    }

    private fun cancelVoiceNoSpeechTimeout() {
        voiceNoSpeechTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        voiceNoSpeechTimeoutRunnable = null
    }

    private fun scheduleVoiceNoSpeechTimeout(token: Long) {
        cancelVoiceNoSpeechTimeout()
        val runnable = Runnable {
            voiceNoSpeechTimeoutRunnable = null
            if (voiceInput.shouldTimeoutForNoSpeech(token, SystemClock.elapsedRealtime())) {
                cancelVoiceInput()
            }
        }
        voiceNoSpeechTimeoutRunnable = runnable
        mainHandler.postDelayed(runnable, KeytaoVoiceInput.NO_SPEECH_TIMEOUT_MS)
    }

    private fun retryVoiceAfterSilence(recognizer: KeytaoVoiceRecognizer, token: Long): Boolean {
        if (!recognizer.supportsNoSpeechRetry) return false
        val remainingMs = voiceInput.consumePrematureNoSpeechRetry(token, SystemClock.elapsedRealtime()) ?: return false
        refreshVoiceInput()
        return try {
            recognizer.startListening(createVoiceRecognitionIntent(remainingMs))
            true
        } catch (_: RuntimeException) {
            // The engine rejected the immediate restart; the caller ends the session.
            false
        }
    }

    private fun createVoiceRecognitionIntent(
        noSpeechWindowMs: Long = KeytaoVoiceInput.NO_SPEECH_TIMEOUT_MS,
    ): Intent {
        val silenceMs = noSpeechWindowMs
            .coerceIn(KeytaoVoiceInput.MIN_RETRY_REMAINING_MS, KeytaoVoiceInput.NO_SPEECH_TIMEOUT_MS)
            .toInt()
        val completeSilenceMs = KeytaoVoiceInput.NO_SPEECH_TIMEOUT_MS.toInt()
        return Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, if (currentState.asciiMode) "en-US" else "zh-CN")
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_MINIMUM_LENGTH_MILLIS, silenceMs)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, completeSilenceMs)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, completeSilenceMs)
            if (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0) {
                val debugWavRef = File(cacheDir, "speech-test/active-wav.path")
                if (debugWavRef.isFile) {
                    val wavPath = runCatching { debugWavRef.readText().trim() }.getOrNull()
                    if (!wavPath.isNullOrEmpty()) {
                        putExtra(ink.rea.keytao_app.speech.KeytaoSpeechContract.KEY_TEST_AUDIO_PATH, wavPath)
                    }
                }
            }
        }
    }

    private fun registerVoiceScreenOffReceiver() {
        if (voiceScreenOffReceiver != null || serviceDestroyed) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action == Intent.ACTION_SCREEN_OFF && voiceInput.state == KeytaoVoiceInput.State.RECORDING) {
                    leaveVoiceInput()
                }
            }
        }
        runCatching {
            ContextCompat.registerReceiver(
                this,
                receiver,
                IntentFilter(Intent.ACTION_SCREEN_OFF),
                ContextCompat.RECEIVER_NOT_EXPORTED,
            )
            voiceScreenOffReceiver = receiver
        }
    }

    private fun unregisterVoiceScreenOffReceiver() {
        val receiver = voiceScreenOffReceiver ?: return
        voiceScreenOffReceiver = null
        runCatching { unregisterReceiver(receiver) }
    }

    private fun endVoiceInput(mode: KeytaoVoiceInput.EndMode): InputConnection? {
        unregisterVoiceScreenOffReceiver()
        cancelVoiceNoSpeechTimeout()
        // Touch only the captured connection, never a different editor that now has focus.
        val finished = voiceInput.endOnConnection(
            capturedConnection = voiceInputConnection,
            currentConnection = currentInputConnection,
            capturedEditorInfo = voiceEditorInfo,
            currentEditorInfo = currentInputEditorInfo,
            mode = mode,
        )
        voiceInputConnection = null
        voiceEditorInfo = null
        val recognizer = speechRecognizer
        speechRecognizer = null
        runCatching { recognizer?.cancel() }
        runCatching { recognizer?.destroy() }
        refreshVoiceInput()
        return finished
    }

    private fun cancelVoiceInput() {
        endVoiceInput(KeytaoVoiceInput.EndMode.DISCARD)
    }

    private fun leaveVoiceInput(): InputConnection? =
        endVoiceInput(KeytaoVoiceInput.EndMode.KEEP)

    private fun currentVoiceInputConnection(): InputConnection? {
        return voiceInputConnection?.takeIf {
            it === currentInputConnection && voiceEditorInfo === currentInputEditorInfo
        }
    }

    private fun currentVoiceWriteTarget(): InputConnection? {
        if (serviceDestroyed || !inputViewShown || emojiSearchQuery != null) return null
        val connection = currentVoiceInputConnection() ?: return null
        val info = currentInputEditorInfo ?: return null
        val freshPrivacy = KeytaoEditorPolicy.resolvePrivacyMode(info.inputType, info.imeOptions)
        if (!freshPrivacy.allowsComposing || !freshPrivacy.allowsVoiceInput) return null
        if (KeytaoEditorPolicy.isDirectInputEditor(info.inputType)) return null
        return hostInputGate.hostConnection(connection)
    }

    override fun onVoiceInputStopRequested() {
        if (voiceInput.state != KeytaoVoiceInput.State.RECORDING) return
        unregisterVoiceScreenOffReceiver()
        cancelVoiceNoSpeechTimeout()
        voiceInput.transcribe()
        refreshVoiceInput()
        runCatching { speechRecognizer?.stopListening() }
    }

    override fun onVoiceInputRequested(): Boolean {
        memoryReminderController.onCompetingStripAppeared()
        dismissQuickAddPopup()
        if (emojiSearchQuery != null) return false
        if (voiceInput.state != KeytaoVoiceInput.State.IDLE || !inputViewShown || serviceDestroyed || currentInputConnection == null) return false
        refreshVoiceRecognitionAvailability()
        val hasAudioPermission = KeytaoVoicePermissionActivity.hasRecordAudioPermissionOnly(this)
        if (hasAudioPermission && cachedVoicePermanentlyDenied) {
            cachedVoicePermanentlyDenied = false
            runCatching { ioExecutor.execute { KeytaoVoicePermissionActivity.hasPermission(this) } }
        }
        val freshInfo = currentInputEditorInfo
        val freshPrivacy = freshInfo?.let { KeytaoEditorPolicy.resolvePrivacyMode(it.inputType, it.imeOptions) } ?: privacyMode
        val freshDirect = freshInfo?.let { KeytaoEditorPolicy.isDirectInputEditor(it.inputType) } ?: directInputEditor
        if (!KeytaoVoiceInput.isOffered(
                recognitionAvailable = voiceRecognitionAvailable,
                privacyAllowed = !freshDirect && freshPrivacy.allowsComposing && freshPrivacy.allowsVoiceInput,
                hasComposition = composing || currentState.hasComposition,
                hasConfiguredAction = false,
                permanentlyDenied = cachedVoicePermanentlyDenied,
                searchActive = emojiSearchQuery != null,
            )
        ) {
            refreshVoiceInput()
            return false
        }
        if (handwritingControllerDelegate.isInitialized() && handwritingController.hasActiveStrokesOrWait) {
            if (handwritingController.onBeforeKeyCommit { onVoiceInputRequested() }) {
                return true
            }
        }
        if (!hasAudioPermission) {
            runCatching {
                startActivity(Intent(this, KeytaoVoicePermissionActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }
            return true
        }
        val connection = currentInputConnection ?: return false
        voiceInputConnection = connection
        voiceEditorInfo = currentInputEditorInfo
        val token = voiceInput.start(connection)
        registerVoiceScreenOffReceiver()
        refreshVoiceInput()
        try {
            val recognizer = KeytaoVoiceSupport.createRecognizer(this)
            speechRecognizer = recognizer
            recognizer.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) = voiceInput.runIfCurrent(token) {
                    if (voiceInput.markReady(token, SystemClock.elapsedRealtime()) && recognizer.supportsNoSpeechRetry) {
                        scheduleVoiceNoSpeechTimeout(token)
                    }
                }
                override fun onBeginningOfSpeech() = voiceInput.runIfCurrent(token) {
                    if (voiceInput.markSpeechDetected(token)) {
                        cancelVoiceNoSpeechTimeout()
                    }
                }
                override fun onRmsChanged(rmsdB: Float) = voiceInput.runIfCurrent(token) {
                    if (voiceInput.onRmsLevel(token, rmsdB)) {
                        cancelVoiceNoSpeechTimeout()
                    }
                    keyboardHost?.voiceBarView?.updateVoiceLevel(rmsdB)
                }
                override fun onBufferReceived(buffer: ByteArray?) = voiceInput.runIfCurrent(token) { }
                override fun onEndOfSpeech() = voiceInput.runIfCurrent(token) {
                    unregisterVoiceScreenOffReceiver()
                    cancelVoiceNoSpeechTimeout()
                    voiceInput.transcribe()
                    refreshVoiceInput()
                }
                override fun onPartialResults(partialResults: Bundle?) = voiceInput.runIfCurrent(token) {
                    val target = currentVoiceWriteTarget()
                    if (target == null) {
                        leaveVoiceInput()
                    } else {
                        val text = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()
                        val unstableText = partialResults?.getStringArrayList(ink.rea.keytao_app.speech.KeytaoSpeechContract.EXTRA_UNSTABLE_TEXT)?.firstOrNull()
                        voiceInput.partial(token, target, text, unstableText)?.let {
                            cancelVoiceNoSpeechTimeout()
                            keyboardView?.clearRecentClipboardSuggestion()
                            hostInputGate.setVoiceComposingText(target, it)
                        }
                    }
                }
                override fun onEvent(eventType: Int, params: Bundle?) = voiceInput.runIfCurrent(token) { }

                override fun onError(error: Int) = voiceInput.runIfCurrent(token) {
                    val isSilenceOrNoMatch = error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT ||
                        error == SpeechRecognizer.ERROR_NO_MATCH
                    if (isSilenceOrNoMatch && retryVoiceAfterSilence(recognizer, token)) return@runIfCurrent
                    if (error != SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS) {
                        val target = currentVoiceWriteTarget()
                        val partialFinal = voiceInput.finish(token, target, null)
                        if (partialFinal != null && target != null) {
                            leaveVoiceInput()
                            commitVoiceFinal(partialFinal, target)
                            return@runIfCurrent
                        }
                    }
                    leaveVoiceInput()
                    if (error == SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS) {
                        refreshVoiceRecognitionAvailability()
                    }
                    if (!isSilenceOrNoMatch) {
                        Toast.makeText(this@KeytaoInputMethodService, "语音输入失败", Toast.LENGTH_SHORT).show()
                    }
                }

                override fun onResults(results: Bundle?) = voiceInput.runIfCurrent(token) {
                    val text = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()
                    if (text.isNullOrEmpty() && retryVoiceAfterSilence(recognizer, token)) return@runIfCurrent
                    val target = currentVoiceWriteTarget()
                    val finalText = voiceInput.finish(token, target, text)
                    leaveVoiceInput()
                    if (finalText != null && target != null) commitVoiceFinal(finalText, target)
                }
            })
            recognizer.startListening(createVoiceRecognitionIntent())
        } catch (_: RuntimeException) {
            voiceInput.runIfCurrent(token) {
                cancelVoiceInput()
                Toast.makeText(this, "语音输入失败", Toast.LENGTH_SHORT).show()
            }
        }
        return true
    }

    private fun commitCompositionBeforeDirectInput() {
        if (!composing && !currentState.hasComposition) return
        if (currentInputConnection == null) return
        if (currentState.isPackageSwitcher) {
            applyState(engine.processKey(AndroidKeyMapper.XK_ESCAPE, 0))
            if (currentState.isPackageSwitcher || !currentState.hasComposition) return
        }
        var fallbackState = currentState
        if (!editorUpdatePending && engine.nativeReady) {
            val selected = if (currentState.candidates.isNotEmpty()) {
                engine.selectCandidate(0)
            } else {
                engine.processEnter()
            }
            if (selected.committed.isNotEmpty() || selected.hasComposition) applyState(selected)
            if (selected.committed.isNotEmpty() && !selected.hasComposition) return
            if (selected.hasComposition) fallbackState = selected
            val finished = engine.commitComposition()
            if (finished.committed.isNotEmpty()) {
                applyState(finished)
                if (!finished.hasComposition) return
                fallbackState = finished
            }
        }
        val text = fallbackState.candidates.firstOrNull()?.text ?: fallbackState.preedit
        val cleared = if (!editorUpdatePending && engine.nativeReady) {
            engine.clearComposition().withoutTransientCommit()
        } else {
            KeytaoImeState.empty(asciiMode = currentState.asciiMode)
        }
        applyState(cleared.copy(committed = text))
    }

    private fun commitVoiceFinal(text: String, editorConnection: InputConnection) {
        if (text.isEmpty() || hostInputGate.hostConnection(editorConnection) == null) return
        keyboardView?.clearRecentClipboardSuggestion()
        discardPendingHostBackspace()
        invalidatePredictionBeforeHostEdit()
        inputCounts.record("commit_direct")
        commitCompositionBeforeDirectInput()
        engine.invalidatePredictionContext()
        backspaceRestoreStack.clear()
        restoreAllOnNextDirectionalRestore = false
        editorConnection.beginBatchEdit()
        if (hostInputGate.commitVoiceText(editorConnection, text)) {
            rememberCommit(text)
        }
        composing = false
        selectionModeActive = false
        editorConnection.endBatchEdit()
        currentState = if (editorUpdatePending || !engine.nativeReady) {
            currentState.withoutTransientCommit()
        } else {
            engine.state().withoutTransientCommit()
        }
        keyboardView?.updateState(currentState)
        syncFloatingCodeView()
        keyboardView?.onDirectTextCommitted()
    }

    private fun commitHandwritingText(text: String) {
        if (text.isEmpty()) return
        commitDirect(text)
    }

    private fun replaceHandwritingText(
        deleteChars: Int,
        deleteUtf16: Int,
        previousText: String?,
        text: String,
    ) {
        if (text.isEmpty()) return
        keyboardView?.clearRecentClipboardSuggestion()
        discardPendingHostBackspace()
        invalidatePredictionBeforeHostEdit()
        if (quickAddPopup?.isShowing == true) {
            repeat(deleteChars.coerceAtLeast(0)) {
                quickAddPopup?.deleteLastUnit { existing ->
                    val lastUnit = textUnits(existing).lastOrNull().orEmpty()
                    existing.dropLast(lastUnit.length)
                }
            }
            hostInputGate.commitText(null, text, routeToSearch = true)
            return
        }
        if (emojiSearchQuery != null) {
            val current = emojiSearchQuery.orEmpty()
            val trimmed = if (deleteUtf16 in 1..current.length) current.dropLast(deleteUtf16) else current
            emojiSearchQuery = trimmed + text
            keyboardView?.updateUnifiedSearch(emojiSearchQuery, searchLanguageSession.searchEnglishMode)
            return
        }
        val connection = hostInputGate.hostConnection(currentInputConnection) ?: return
        if (selectionModeActive || !connection.getSelectedText(0).isNullOrEmpty()) return
        engine.invalidatePredictionContext()
        backspaceRestoreStack.clear()
        restoreAllOnNextDirectionalRestore = false
        connection.beginBatchEdit()
        try {
            var deletedUtf16 = 0
            var insertText = text
            if (previousText != null && previousText.isNotEmpty()) {
                val actual = connection.getTextBeforeCursor(previousText.length, 0)?.toString()
                if (actual != null && actual != previousText) {
                    return
                }
                val prefixLen = sharedCodePointPrefixLength(previousText, text)
                val toDelete = previousText.length - prefixLen
                insertText = text.substring(prefixLen)
                if (toDelete > 0 && !connection.deleteSurroundingText(toDelete, 0)) {
                    return
                }
                deletedUtf16 = toDelete
            } else if (deleteUtf16 > 0) {
                if (!connection.deleteSurroundingText(deleteUtf16, 0)) {
                    if (deleteChars <= 0 || !connection.deleteSurroundingTextInCodePoints(deleteChars, 0)) {
                        return
                    }
                }
                deletedUtf16 = deleteUtf16
            }
            if (insertText.isNotEmpty()) {
                connection.commitText(insertText, 1)
            }
            hostComposingTracker.onCommit(insertText.length, deletedUtf16)
            rememberCommit(text)
            composing = false
            selectionModeActive = false
        } finally {
            connection.endBatchEdit()
        }
        currentState = if (editorUpdatePending || !engine.nativeReady) {
            currentState.withoutTransientCommit()
        } else {
            engine.state().withoutTransientCommit()
        }
        keyboardView?.updateState(currentState)
        syncFloatingCodeView()
    }

    private fun commitDirect(
        text: String,
        editorConnection: InputConnection? = null,
        clearClipboardSuggestions: Boolean = true,
    ) {
        if (text.isEmpty()) return
        memoryReminderController.onKeyPressed()
        if (clearClipboardSuggestions) {
            keyboardView?.clearRecentClipboardSuggestion()
        }
        discardPendingHostBackspace()
        invalidatePredictionBeforeHostEdit()
        inputCounts.record("commit_direct")
        if (quickAddPopup?.isShowing == true) {
            if (editorConnection == null) {
                commitCompositionBeforeDirectInput()
                hostInputGate.commitText(null, text, routeToSearch = true)
            }
            return
        }
        if (emojiSearchQuery != null) {
            if (editorConnection == null) {
                commitCompositionBeforeDirectInput()
                hostInputGate.commitText(null, text, routeToSearch = true)
                keyboardView?.updateUnifiedSearch(emojiSearchQuery, searchLanguageSession.searchEnglishMode)
            }
            return
        }
        val connection = hostInputGate.hostConnection(editorConnection ?: currentInputConnection) ?: return
        commitCompositionBeforeDirectInput()
        engine.invalidatePredictionContext()
        backspaceRestoreStack.clear()
        restoreAllOnNextDirectionalRestore = false
        connection.beginBatchEdit()
        hostInputGate.commitText(connection, text, routeToSearch = false)
        hostComposingTracker.onCommit(text.length)
        rememberCommit(text)
        composing = false
        selectionModeActive = false
        connection.endBatchEdit()
        currentState = if (editorUpdatePending || !engine.nativeReady) {
            currentState.withoutTransientCommit()
        } else {
            engine.state().withoutTransientCommit()
        }
        keyboardView?.updateState(currentState)
        syncFloatingCodeView()
        if (text.isNotEmpty()) keyboardView?.onDirectTextCommitted()
    }

    private fun sharedCodePointPrefixLength(a: String, b: String): Int {
        var idx = 0
        val limit = minOf(a.length, b.length)
        while (idx < limit) {
            val cpA = Character.codePointAt(a, idx)
            val cpB = Character.codePointAt(b, idx)
            if (cpA != cpB) break
            idx += Character.charCount(cpA)
        }
        return idx
    }

    private data class InlineCorrectionPlan(
        val deleteUtf16: Int,
        val commitText: String,
    )

    /**
     * Verifies the full original span before the cursor, trims any shared
     * code-point prefix so only the differing suffix is deleted/re-inserted,
     * and returns the minimal edit plan inside the active batch edit
     * (or `null` when the correction must be aborted safely).
     */
    private fun prepareInlineCorrection(connection: InputConnection, state: KeytaoImeState): InlineCorrectionPlan? {
        if (composing || currentState.hasComposition || state.committed.isEmpty() ||
            selectionModeActive || !connection.getSelectedText(0).isNullOrEmpty()
        ) return null
        val original = state.replaceOriginal
        if (original != null) {
            val actual = connection.getTextBeforeCursor(original.length, 0)?.toString()
            if (actual != null && actual != original) return null
            val prefixLen = sharedCodePointPrefixLength(original, state.committed)
            val deleteUtf16 = original.length - prefixLen
            val insertSuffix = state.committed.substring(prefixLen)
            if (deleteUtf16 > 0 && !connection.deleteSurroundingText(deleteUtf16, 0)) {
                return null
            }
            return InlineCorrectionPlan(deleteUtf16, insertSuffix)
        }
        val deleted = connection.deleteSurroundingTextInCodePoints(state.deleteBefore, 0)
        return if (deleted) InlineCorrectionPlan(state.deleteBefore, state.committed) else null
    }

    private fun applyState(state: KeytaoImeState) {
        if (!inputViewShown && state.candidates.isNotEmpty()) inputCounts.record("candidates_hidden")
        quickAddPopup?.schemaId?.takeIf(String::isNotBlank)?.let { cardSchema ->
            if (state.schemaId.isNotBlank() && state.schemaId != cardSchema) {
                codeSuggestDispatcher.onSchemaSwitch()
            }
        }
        if (state.hasComposition || state.committed.isNotEmpty()) {
            discardPendingHostBackspace()
            if (quickAddPopup?.isShowing != true && emojiSearchQuery == null) {
                keyboardView?.clearRecentClipboardSuggestion()
            }
        }
        keyboardHost?.aiPanel?.editorChanged()
        val started = applyStateDurations.start()
        try {
            val editorAction = KeytaoEditorPolicy.resolveEditorComposingAction(
                presentation = preeditPresentation,
                hostComposing = composing,
                committed = state.committed,
                preedit = state.preedit,
                isPackageSwitcher = state.isPackageSwitcher,
            )
            if (hostInputGate.applyEngineState(
                    connection = currentInputConnection,
                    deleteBefore = state.deleteBefore,
                    replaceOriginal = state.replaceOriginal,
                    committed = state.committed,
                ) { connection ->
                    val needsEditorWrite = state.deleteBefore > 0 ||
                        editorAction.commitText != null ||
                        editorAction.clearHostComposing ||
                        editorAction.setComposingText != null
                    if (!needsEditorWrite) {
                        if (!editorAction.nextHostComposing) composing = false
                        return@applyEngineState
                    }
                    connection.beginBatchEdit()
                    try {
                        // commitText replaces the composing region, so the next composition
                        // starts where the committed text ends.
                        var regionStart = composingRegionStart
                        val correctionPlan = if (state.deleteBefore > 0) {
                            prepareInlineCorrection(connection, state)
                        } else {
                            InlineCorrectionPlan(0, state.committed)
                        }
                        val correctionReady = correctionPlan != null
                        if (!correctionReady) engine.invalidatePredictionContext()
                        var didCommit = false
                        if (correctionReady && editorAction.commitText != null) {
                            val plan = correctionPlan
                            backspaceRestoreStack.clear()
                            restoreAllOnNextDirectionalRestore = false
                            val inserted = if (plan.commitText.isEmpty()) {
                                true
                            } else {
                                connection.commitText(plan.commitText, 1)
                            }
                            if (state.deleteBefore > 0 && !inserted) {
                                engine.invalidatePredictionContext()
                            } else {
                                rememberCommit(state.committed)
                            }
                            didCommit = true
                            composing = false
                            selectionModeActive = false
                            hostComposingTracker.onCommit(plan.commitText.length, plan.deleteUtf16)
                            if (regionStart >= 0) {
                                regionStart = (regionStart - plan.deleteUtf16 + plan.commitText.length).coerceAtLeast(0)
                            }
                        }

                        if (editorAction.setComposingText != null) {
                            if (connection.setComposingText(editorAction.setComposingText, 1)) {
                                composing = true
                                composingRegionStart = regionStart
                                val caretUtf16 = applyPreeditCaret(connection, state, regionStart)
                                hostComposingTracker.onSetComposing(editorAction.setComposingText.length, caretUtf16)
                            } else {
                                composing = false
                            }
                        } else if (editorAction.clearHostComposing && !didCommit) {
                            connection.commitText("", 1)
                            hostComposingTracker.onClearComposing()
                            composing = false
                        } else if (!editorAction.nextHostComposing) {
                            composing = false
                        }
                    } finally {
                        connection.endBatchEdit()
                    }
                }
            ) {
                if (quickAddPopup?.isShowing == true) {
                    quickAddPopup?.setPreedit(if (quickAddPopup?.isEditingWord == true) state.preedit else "")
                }
                currentState = state.withoutTransientCommit()
                keyboardView?.updateState(currentState)
                if (emojiSearchQuery != null) {
                    keyboardView?.updateUnifiedSearch(emojiSearchQuery, searchLanguageSession.searchEnglishMode)
                }
                syncFloatingCodeView()
                return
            }
            if (currentInputConnection == null && state.deleteBefore > 0) {
                engine.invalidatePredictionContext()
            }

            val luaClearedInput = currentState.hasComposition && !state.hasComposition && state.committed.isEmpty()
            currentState = state.withoutTransientCommit()
            keyboardView?.updateState(currentState)
            syncFloatingCodeView()
            state.switchHint?.let { keyboardView?.showMessage(it, durationMs = 750) }
            if (luaClearedInput && privacyMode.allowsLearning && KeytaoNativeBridge.loaded) {
                val action = runCatching {
                    engine.userDir?.let { KeytaoNativeBridge.nativeClaimLuaAction(it.absolutePath) }?.let(::JSONObject)
                }.getOrNull()
                if (action != null) {
                    openWordWindow(action.keys().asSequence().associateWith(action::get))
                }
            }
        } finally {
            applyStateDurations.finish(started)
            val keyStarted = pendingKeystrokeStartNs
            pendingKeystrokeStartNs = 0L
            if (keyStarted != 0L) {
                runCatching {
                    KeytaoNativeBridge.nativeLogKeystroke(KeytaoRuntimeLog.elapsedMs(keyStarted))
                }
            }
        }
    }

    /**
     * `setComposingText` can only leave the caret before or after the preedit,
     * so a schema that moved it inside needs an explicit setSelection. Rime
     * counts Unicode scalars and `InputConnection` counts UTF-16 units, hence
     * the conversion through keytao-core.
     */
    private fun applyPreeditCaret(connection: InputConnection, state: KeytaoImeState, regionStart: Int): Int {
        val preedit = state.preedit
        if (regionStart < 0) return preedit.length
        val caret = KeytaoEditorPolicy.resolveComposingCaret(
            preeditCharCount = preedit.codePointCount(0, preedit.length),
            cursor = state.cursor,
            selStart = state.selStart,
            selEnd = state.selEnd,
        ) ?: return preedit.length
        val utf16Offset = KeytaoNativeBridge.utf16OffsetFromChars(preedit, caret)
        val offset = regionStart + utf16Offset
        connection.setSelection(offset, offset)
        return utf16Offset
    }

    private fun openAppPage(page: String?, aiReason: String? = null) {
        if (page == "add-word") {
            openWordWindow(mapOf("packageKey" to engine.loadedPackageKey(), "schema" to currentState.schemaId))
            return
        }
        if (composing) {
            hostInputGate.hostConnection(currentInputConnection)?.commitText("", 1)
            hostComposingTracker.onClearComposing()
            composing = false
        }
        if (currentState.hasComposition) {
            currentState = if (::engine.isInitialized && engine.nativeReady && !editorUpdatePending) {
                engine.clearComposition().withoutTransientCommit()
            } else {
                KeytaoImeState.empty(asciiMode = currentState.asciiMode)
            }
            keyboardView?.updateState(currentState)
        }
        syncFloatingCodeView()
        requestHideSelf(0)
        val intent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra("keytao_page", page ?: "home")
            if (aiReason != null) putExtra("keytao_ai_reason", aiReason)
        }
        startActivity(intent)
    }

    override fun onUpdateCursorAnchorInfo(cursorAnchorInfo: CursorAnchorInfo?) {
        super.onUpdateCursorAnchorInfo(cursorAnchorInfo)
        val info = cursorAnchorInfo ?: run {
            cursorLineTopInWindow = null
            cursorLineBottomInWindow = null
            return
        }
        val markerX = info.insertionMarkerHorizontal
        val markerTop = info.insertionMarkerTop
        val markerBottom = info.insertionMarkerBottom
        if (markerTop.isNaN() || markerBottom.isNaN() || markerBottom <= markerTop) {
            cursorLineTopInWindow = null
            cursorLineBottomInWindow = null
            return
        }
        val safeX = if (markerX.isNaN()) 0f else markerX
        cursorAnchorPoints[0] = safeX
        cursorAnchorPoints[1] = markerTop
        cursorAnchorPoints[2] = safeX
        cursorAnchorPoints[3] = markerBottom
        info.matrix.mapPoints(cursorAnchorPoints)
        val host = keyboardHost
        val windowScreenOriginY = if (host != null && host.isAttachedToWindow) {
            val screenLoc = IntArray(2)
            val windowLoc = IntArray(2)
            host.getLocationOnScreen(screenLoc)
            host.getLocationInWindow(windowLoc)
            screenLoc[1] - windowLoc[1]
        } else {
            0
        }
        val padPx = (4f * resources.displayMetrics.density).toInt()
        val topInWindow = cursorAnchorPoints[1].toInt() - windowScreenOriginY - padPx
        val bottomInWindow = cursorAnchorPoints[3].toInt() - windowScreenOriginY + padPx
        cursorLineTopInWindow = topInWindow
        cursorLineBottomInWindow = bottomInWindow
        quickAddPopup?.updatePlacement(
            cursorLineTop = cursorLineTopInWindow,
            cursorLineBottom = cursorLineBottomInWindow,
            floatingCodeTop = visibleFloatingCodeTop(),
        )
    }

    private fun startCursorAnchorMonitoring() {
        val connection = currentInputConnection ?: return
        cursorMonitorActive = true
        runCatching {
            connection.requestCursorUpdates(
                InputConnection.CURSOR_UPDATE_IMMEDIATE or InputConnection.CURSOR_UPDATE_MONITOR,
            )
        }
    }

    private fun stopCursorAnchorMonitoring() {
        if (!cursorMonitorActive) return
        cursorMonitorActive = false
        cursorLineTopInWindow = null
        cursorLineBottomInWindow = null
        runCatching { currentInputConnection?.requestCursorUpdates(0) }
    }

    private fun visibleFloatingCodeTop(): Int? {
        val codeView = keyboardHost?.floatingCodeView ?: return null
        if (codeView.visibility != View.VISIBLE || codeView.height <= 0) return null
        val loc = IntArray(2)
        codeView.getLocationInWindow(loc)
        return loc[1].takeIf { it > 0 }
    }

    private fun isWordCardAnchorVisible(anchor: View? = keyboardView): Boolean {
        val view = anchor ?: return false
        return isInputViewShown && view.windowToken != null && view.isAttachedToWindow && view.isShown
    }

    private fun isWordCardVisible(): Boolean =
        isWordCardReallyVisible(
            popupShowing = quickAddPopup?.isShowing == true,
            isInputViewShown = isInputViewShown,
            anchorAttached = keyboardView?.isAttachedToWindow == true,
            anchorShown = keyboardView?.isShown == true,
            hasWindowToken = keyboardView?.windowToken != null,
        )

    private fun clearCompositionAndFinishQuickAddDismiss(expectedPopup: KeytaoQuickAddPopup? = null) {
        val current = quickAddPopup ?: return
        if (expectedPopup != null && current !== expectedPopup) return
        codeSuggestDispatcher.closeCard()
        quickAddPopup = null
        current.dismiss()
        stopCursorAnchorMonitoring()
        if (::engine.isInitialized && engine.nativeReady && !editorUpdatePending) {
            if (currentState.hasComposition) {
                applyState(engine.clearComposition().withoutTransientCommit())
            }
            engine.setInputPolicy(privacyMode)
        }
        keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
        syncHandwritingFullScreenState()
        syncFloatingCodeView()
    }

    private fun dismissQuickAddPopup() {
        clearCompositionAndFinishQuickAddDismiss()
    }

    private fun drainPendingWordCardPlan() {
        val anchor = keyboardView ?: return
        val field = lastEditorIdentity ?: editorIdentity(currentInputEditorInfo)
        val plan = pendingWordCardQueue.drainIfReady(
            currentField = field,
            windowReallyVisible = isWordCardAnchorVisible(anchor),
        ) ?: return
        executeWordCardPlan(plan)
    }

    private fun openWordWindow(request: Map<String, *>): Boolean {
        memoryReminderController.onCompetingStripAppeared()
        val plan = resolveWordCardAction(
            request = request,
            fallbackPackageKey = engine.loadedPackageKey(),
            fallbackSchemaId = currentState.schemaId,
        )
        return executeWordCardPlan(plan)
    }

    private fun executeWordCardPlan(plan: WordCardActionPlan): Boolean {
        return when (plan) {
            is WordCardActionPlan.OpenAddCard -> showOrQueueWordCard(
                packageKey = plan.packageKey,
                schemaId = plan.schemaId,
                initialWord = plan.initialWord,
                initialCode = plan.initialCode,
                isEditMode = false,
                originalWord = plan.initialWord,
                originalCode = plan.initialCode,
                plan = plan,
            )
            is WordCardActionPlan.OpenEditCard -> showOrQueueWordCard(
                packageKey = plan.packageKey,
                schemaId = plan.schemaId,
                initialWord = plan.originalWord,
                initialCode = plan.originalCode,
                isEditMode = true,
                originalWord = plan.originalWord,
                originalCode = plan.originalCode,
                plan = plan,
            )
            is WordCardActionPlan.ImmediatePin -> {
                runImmediateCandidateWordAction(
                    packageKey = plan.packageKey,
                    schemaId = plan.schemaId,
                    action = "pin_candidate",
                    word = plan.word,
                    code = plan.code,
                )
                true
            }
            is WordCardActionPlan.ImmediateHide -> {
                runImmediateCandidateWordAction(
                    packageKey = plan.packageKey,
                    schemaId = plan.schemaId,
                    action = "hide_candidate",
                    word = plan.word,
                    code = plan.code,
                )
                true
            }
            is WordCardActionPlan.Unsupported -> {
                keyboardView?.showMessage("不支持该词条操作", durationMs = 1800L)
                false
            }
        }
    }

    private fun showOrQueueWordCard(
        packageKey: String?,
        schemaId: String?,
        initialWord: String,
        initialCode: String,
        isEditMode: Boolean,
        originalWord: String,
        originalCode: String,
        plan: WordCardActionPlan,
    ): Boolean {
        val anchor = keyboardView
        val field = lastEditorIdentity ?: editorIdentity(currentInputEditorInfo)
        if (anchor == null || !isWordCardAnchorVisible(anchor)) {
            pendingWordCardQueue.enqueue(plan, field)
            if (anchor != null && !anchor.isAttachedToWindow) {
                anchor.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
                    override fun onViewAttachedToWindow(v: View) {
                        v.removeOnAttachStateChangeListener(this)
                        v.post { drainPendingWordCardPlan() }
                    }

                    override fun onViewDetachedFromWindow(v: View) = Unit
                })
            }
            return true
        }
        return showQuickAddPopup(
            anchor = anchor,
            packageKey = packageKey,
            schemaId = schemaId,
            initialWord = initialWord,
            initialCode = initialCode,
            isEditMode = isEditMode,
            originalWord = originalWord,
            originalCode = originalCode,
        )
    }

    private fun showQuickAddPopup(
        anchor: android.view.View,
        packageKey: String?,
        schemaId: String?,
        initialWord: String,
        initialCode: String,
        isEditMode: Boolean = false,
        originalWord: String = initialWord,
        originalCode: String = initialCode,
    ): Boolean {
        dismissQuickAddPopup()
        dropFloatingCompositionIfOpen()
        cancelVoiceInput()
        closeAiPanel(animated = false)
        onEmojiSearchRequested(false)
        startCursorAnchorMonitoring()
        if (::engine.isInitialized && engine.nativeReady && !editorUpdatePending) {
            engine.setInputPolicy(privacyMode.copy(noLearning = true))
        }
        var popupRef: KeytaoQuickAddPopup? = null
        codeSuggestDispatcher.openCard()
        val currentTheme = resolvePresentationTheme()
        val popup = KeytaoQuickAddPopup(
            context = this,
            packageKey = packageKey,
            schemaId = schemaId,
            initialWord = initialWord,
            initialCode = initialCode,
            isEditMode = isEditMode,
            originalWord = originalWord,
            originalCode = originalCode,
            darkTheme = currentTheme.isDark,
            keyboardTheme = currentTheme,
            onRequestPaste = { currentClipboardText() },
            onSwitchField = { editingCode ->
                if (editingCode && currentState.hasComposition) {
                    applyState(engine.clearComposition().withoutTransientCommit())
                }
            },
            onSubmit = { word, code ->
                val activePopup = popupRef ?: return@KeytaoQuickAddPopup
                if (isEditMode) {
                    submitEditWordCard(activePopup, packageKey, schemaId, originalWord, originalCode, word, code)
                } else {
                    submitQuickAddPopupWord(activePopup, packageKey, schemaId, word, code)
                }
            },
            onCommitComposition = {
                if (currentState.hasComposition && ::engine.isInitialized && engine.nativeReady && !editorUpdatePending) {
                    if (currentState.candidates.isEmpty()) {
                        "" to currentState.preedit
                    } else {
                        val committed = engine.commitComposition()
                        currentState = committed.withoutTransientCommit()
                        keyboardView?.updateState(currentState)
                        syncFloatingCodeView()
                        committed.committed to if (currentState.hasComposition) currentState.preedit else ""
                    }
                } else {
                    null
                }
            },
            onFetchCodeSuggestions = { word, deliver ->
                codeSuggestDispatcher.submit(word) { result ->
                    if (quickAddPopup === popupRef && popupRef?.isShowing == true) deliver(result)
                }
            },
            onCancelCodeSuggestions = { codeSuggestDispatcher.cancelPending() },
            onDismissed = {
                clearCompositionAndFinishQuickAddDismiss(popupRef)
            },
        )
        popupRef = popup
        quickAddPopup = popup
        val shown = popup.show(
            anchor = anchor,
            cursorLineTop = cursorLineTopInWindow,
            cursorLineBottom = cursorLineBottomInWindow,
            floatingCodeTop = visibleFloatingCodeTop(),
        )
        if (!shown) {
            clearCompositionAndFinishQuickAddDismiss(popup)
            keyboardView?.showMessage("无法打开词条卡片", durationMs = 1800L)
        } else {
            keyboardView?.setCloudSuggestionsAllowed(canUseCloudBar())
            syncHandwritingFullScreenState()
            syncFloatingCodeView()
        }
        return shown
    }

    private fun deployAndReloadAfterWordEdit(needsDeploy: Boolean, skipReload: Boolean = false) {
        if (needsDeploy) {
            KeytaoRimeDeployClient.deploy(this) { deployResult ->
                if (deployResult.success) {
                    engine.runInBackground { engine.reloadIfNeeded() }
                }
            }
        } else if (!skipReload) {
            engine.runInBackground { engine.reloadIfNeeded() }
        }
    }

    private fun submitQuickAddPopupWord(
        popup: KeytaoQuickAddPopup,
        packageKey: String?,
        schemaId: String?,
        word: String,
        code: String,
    ) {
        val userDir = engine.userDir?.absolutePath ?: KeytaoAndroidPaths.userRootOrNull(this)?.absolutePath
        if (userDir.isNullOrBlank()) {
            popup.showError("未找到输入法数据目录")
            return
        }
        engine.runInBackground {
            val result = KeytaoNativeBridge.quickAddUserWord(userDir, packageKey, schemaId, word, code)
            mainHandler.post {
                if (quickAddPopup !== popup) return@post
                if (!result.ok) {
                    popup.showError(result.error ?: "添加失败")
                    return@post
                }
                dismissQuickAddPopup()
                keyboardView?.showMessage(result.message ?: "已添加「$word」($code)", durationMs = 1800L)
                deployAndReloadAfterWordEdit(result.needsDeploy, skipReload = result.alreadyExists)
            }
        }
    }

    private fun submitEditWordCard(
        popup: KeytaoQuickAddPopup,
        packageKey: String?,
        schemaId: String?,
        originalWord: String,
        originalCode: String,
        newWord: String,
        newCode: String,
    ) {
        val userDir = engine.userDir?.absolutePath ?: KeytaoAndroidPaths.userRootOrNull(this)?.absolutePath
        if (userDir.isNullOrBlank() || packageKey.isNullOrBlank() || schemaId.isNullOrBlank()) {
            popup.showError("缺少方案或数据目录")
            return
        }
        engine.runInBackground {
            val result = KeytaoNativeBridge.candidateWordAction(
                userDir = userDir,
                packageKey = packageKey,
                schemaId = schemaId,
                action = "replace_candidate",
                word = originalWord,
                code = originalCode,
                newWord = newWord,
                newCode = newCode,
            )
            mainHandler.post {
                if (quickAddPopup !== popup) return@post
                if (!result.ok) {
                    popup.showError(result.error ?: "保存失败")
                    return@post
                }
                dismissQuickAddPopup()
                keyboardView?.showMessage(result.message ?: "已更新「$newWord」($newCode)", durationMs = 1800L)
                deployAndReloadAfterWordEdit(result.needsDeploy)
            }
        }
    }

    private fun runImmediateCandidateWordAction(
        packageKey: String?,
        schemaId: String?,
        action: String,
        word: String,
        code: String,
    ) {
        val userDir = engine.userDir?.absolutePath ?: KeytaoAndroidPaths.userRootOrNull(this)?.absolutePath
        if (userDir.isNullOrBlank() || packageKey.isNullOrBlank() || schemaId.isNullOrBlank()) {
            keyboardView?.showMessage("缺少方案或数据目录", durationMs = 1800L)
            return
        }
        engine.runInBackground {
            val result = KeytaoNativeBridge.candidateWordAction(
                userDir = userDir,
                packageKey = packageKey,
                schemaId = schemaId,
                action = action,
                word = word,
                code = code,
            )
            mainHandler.post {
                if (!result.ok) {
                    keyboardView?.showMessage(result.error ?: "操作失败", durationMs = 2200L)
                    return@post
                }
                val resolvedCode = result.resolvedCode ?: code
                val prevChain = result.previousChain
                val defaultMsg = if (action == "pin_candidate") "已置顶「$word」" else "已隐藏「$word」"
                if (prevChain != null) {
                    keyboardView?.showMessage(
                        message = result.message ?: defaultMsg,
                        durationMs = 4500L,
                        actionLabel = "撤销",
                        onAction = {
                            undoCandidateWordAction(userDir, packageKey, schemaId, resolvedCode, prevChain)
                        },
                    )
                } else {
                    keyboardView?.showMessage(result.message ?: defaultMsg, durationMs = 2200L)
                }
                deployAndReloadAfterWordEdit(result.needsDeploy)
            }
        }
    }

    private fun undoCandidateWordAction(
        userDir: String,
        packageKey: String,
        schemaId: String,
        code: String,
        previousChain: List<String>,
    ) {
        engine.runInBackground {
            val result = KeytaoNativeBridge.candidateWordAction(
                userDir = userDir,
                packageKey = packageKey,
                schemaId = schemaId,
                action = "restore_chain",
                word = "",
                code = code,
                restoreChain = previousChain,
            )
            mainHandler.post {
                keyboardView?.showMessage(
                    if (result.ok) (result.message ?: "已撤销") else (result.error ?: "撤销失败"),
                    durationMs = 1800L,
                )
                if (result.ok) deployAndReloadAfterWordEdit(result.needsDeploy)
            }
        }
    }

    private fun showKeyboardPicker() {
        val manager = getSystemService(InputMethodManager::class.java)
        manager?.showInputMethodPicker()
    }

    /**
     * `supportsSwitchingToNextInputMethod="true"` is a promise to the framework
     * that the keyboard offers a way out; falling back to the picker keeps that
     * promise on devices where no next input method is available.
     */
    private fun switchToNextKeyboard() {
        val switched = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                switchToNextInputMethod(false)
            } else {
                val token = window?.window?.attributes?.token
                val manager = getSystemService(InputMethodManager::class.java)
                @Suppress("DEPRECATION")
                token != null && manager != null && manager.switchToNextInputMethod(token, false)
            }
        }.getOrDefault(false)
        if (!switched) showKeyboardPicker()
    }

    private fun canOfferNextInputMethod(): Boolean {
        return runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                shouldOfferSwitchingToNextInputMethod()
            } else {
                val token = window?.window?.attributes?.token
                val manager = getSystemService(InputMethodManager::class.java)
                @Suppress("DEPRECATION")
                token != null && manager != null &&
                    manager.shouldOfferSwitchingToNextInputMethod(token)
            }
        }.getOrDefault(false)
    }

    private fun isShiftKey(keyCode: Int): Boolean {
        return keyCode == KeyEvent.KEYCODE_SHIFT_LEFT || keyCode == KeyEvent.KEYCODE_SHIFT_RIGHT
    }

    private fun isSystemLanguageKey(keyCode: Int): Boolean =
        keyCode == KeyEvent.KEYCODE_CAPS_LOCK || keyCode == KeyEvent.KEYCODE_LANGUAGE_SWITCH

    companion object {
        // The native recognizer exists once per process, so its queue does too: a service being
        // destroyed and its successor may overlap. Each job checks and loads the model itself,
        // so an unload queued by the old service costs a reload, never a written character.
        private val handwritingRecognizeExecutorDelegate = lazy {
            Executors.newSingleThreadExecutor { runnable ->
                Thread(runnable, "keytao-hw-rec").apply { isDaemon = true }
            }
        }
        private val handwritingRecognizeExecutor by handwritingRecognizeExecutorDelegate

        private const val defaultUnavailableMessage = "请先在 KeyTao App 安装键道方案"
        private const val preparingMessage = "正在准备 KeyTao 输入法"
        private const val clipboardTextMaxChars = 20_000
        private const val clipboardHistoryMaxBytes = 256 * 1024
        private const val clipboardHistoryItemsMaxBytes = clipboardHistoryMaxBytes - 1024
        private const val clipboardPrefsMaxBytes = 512 * 1024L
        private const val clipboardMediaLimit = 50
        private const val clipboardMaxItemsPerClip = 200
        private const val clipboardMediaMaxBytes = 8L * 1024 * 1024
        private const val clipboardMediaTotalBytes = 48L * 1024 * 1024
        private const val clipboardThumbPx = 176
        private const val clipboardMaxPixels = 20_000_000L
        private const val expandedCandidateLimit = 96

        /** `EditorInfo.MEMORY_EFFICIENT_TEXT_LENGTH`: the budget AOSP recommends
         *  for surrounding-text requests, which cross a binder on every call. */
        private const val backspaceContextLimit = 2048
        // shortcut: selection reads 64K UTF-16 units per side; page context for larger words or lines.
        private const val selectionContextLimit = 65_536
        private const val hostBackspaceContextLimit = 64
        private const val hostBackspaceTimeoutMs = 300L
        private const val maxBackspaceGestureBatchCount = 96
        private const val recentCommittedUnitLimit = 2048
    }

    private fun KeyCommand.requiresInstalledSchema(): Boolean {
        return when (type) {
            KeyCommandTypes.OPEN_PAGE,
            KeyCommandTypes.BACKSPACE,
            KeyCommandTypes.BACKSPACE_GESTURE,
            KeyCommandTypes.KEYBOARD_PICKER,
            KeyCommandTypes.NEXT_INPUT_METHOD,
            KeyCommandTypes.KEYBOARD_MODE,
            KeyCommandTypes.SHIFT,
            KeyCommandTypes.DIRECT_INPUT,
            KeyCommandTypes.INPUT,
            KeyCommandTypes.RIME_INPUT,
            KeyCommandTypes.SPACE,
            KeyCommandTypes.EDIT,
            KeyCommandTypes.ONE_HANDED,
            KeyCommandTypes.FLOATING,
            KeyCommandTypes.PANEL -> false
            else -> true
        }
    }
}

internal fun shouldUnloadHandwritingForTrimMemory(level: Int): Boolean =
    level >= ComponentCallbacks2.TRIM_MEMORY_MODERATE ||
        level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL ||
        level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW
