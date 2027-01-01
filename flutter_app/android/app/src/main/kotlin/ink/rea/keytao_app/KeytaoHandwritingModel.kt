package ink.rea.keytao_app

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.Locale
import kotlin.math.roundToInt

internal const val HANDWRITING_DEFAULT_MODEL_SIZE_BYTES = 5_629_081L
internal const val HANDWRITING_POLL_INTERVAL_MS = 150L
internal const val HANDWRITING_IDLE_UNLOAD_DELAY_MS = 20_000L
internal const val HANDWRITING_MAX_CANDIDATES = 10

internal enum class HandwritingModelState {
    UNKNOWN,
    MISSING,
    DOWNLOADING,
    READY,
    FAILED,
}

internal enum class HandwritingSessionPhase {
    IDLE,
    WRITING,
    COMPOSING,
    REPLACEABLE,
    ;

    companion object {
        fun parse(raw: String?): HandwritingSessionPhase = when (raw) {
            "writing" -> WRITING
            "composing" -> COMPOSING
            "replaceable" -> REPLACEABLE
            else -> IDLE
        }
    }
}

internal enum class HandwritingSessionEffect {
    NONE,
    COMMIT,
    REPLACE,
    WAIT,
    ;

    companion object {
        fun parse(raw: String?): HandwritingSessionEffect = when (raw) {
            "commit" -> COMMIT
            "replace" -> REPLACE
            "wait" -> WAIT
            else -> NONE
        }
    }
}

internal data class HandwritingCandidate(
    val text: String,
    val score: Float,
)

internal data class HandwritingModelStatus(
    val state: HandwritingModelState,
    val id: String = "handwriting-small",
    val fileName: String = "ppocrv6-small.kthw",
    val size: Long = HANDWRITING_DEFAULT_MODEL_SIZE_BYTES,
    val done: Long = 0L,
    val total: Long = HANDWRITING_DEFAULT_MODEL_SIZE_BYTES,
    val path: String? = null,
    val error: String? = null,
) {
    val effectiveTotal: Long
        get() = when {
            total > 0L -> total
            size > 0L -> size
            else -> HANDWRITING_DEFAULT_MODEL_SIZE_BYTES
        }

    val progress: Float
        get() = if (effectiveTotal > 0L) {
            (done.toFloat() / effectiveTotal.toFloat()).coerceIn(0f, 1f)
        } else {
            0f
        }

    companion object {
        fun fromJson(raw: String?): HandwritingModelStatus {
            if (raw.isNullOrBlank()) {
                return HandwritingModelStatus(state = HandwritingModelState.FAILED, error = "手写模型状态异常")
            }
            return runCatching {
                val obj = JSONObject(raw)
                val state = when (obj.optString("state")) {
                    "missing" -> HandwritingModelState.MISSING
                    "downloading" -> HandwritingModelState.DOWNLOADING
                    "ready" -> HandwritingModelState.READY
                    "failed" -> HandwritingModelState.FAILED
                    else -> HandwritingModelState.FAILED
                }
                val size = obj.optLong("size", HANDWRITING_DEFAULT_MODEL_SIZE_BYTES)
                    .takeIf { it > 0L } ?: HANDWRITING_DEFAULT_MODEL_SIZE_BYTES
                val total = obj.optLong("total", size).takeIf { it > 0L } ?: size
                val done = obj.optLong("done", 0L).coerceIn(0L, total)
                val path = obj.optString("path").takeIf { it.isNotBlank() && !obj.isNull("path") }
                val error = obj.optString("error").takeIf { it.isNotBlank() && !obj.isNull("error") }
                HandwritingModelStatus(
                    state = state,
                    id = obj.optString("id").ifBlank { "handwriting-small" },
                    fileName = obj.optString("fileName").ifBlank { "ppocrv6-small.kthw" },
                    size = size,
                    done = done,
                    total = total,
                    path = path,
                    error = error,
                )
            }.getOrElse {
                HandwritingModelStatus(state = HandwritingModelState.FAILED, error = "手写模型状态异常")
            }
        }
    }
}

internal data class HandwritingRecognizeResult(
    val ok: Boolean,
    val generation: Long,
    val cancelled: Boolean,
    val error: String?,
    val candidates: List<HandwritingCandidate>,
    val rawJson: String,
) {
    companion object {
        fun fromJson(raw: String?, fallbackGeneration: Long = 0L): HandwritingRecognizeResult {
            val safeRaw = raw.orEmpty()
            if (safeRaw.isBlank()) {
                return HandwritingRecognizeResult(
                    ok = false,
                    generation = fallbackGeneration,
                    cancelled = false,
                    error = "empty_response",
                    candidates = emptyList(),
                    rawJson = """{"ok":false,"generation":$fallbackGeneration,"cancelled":false,"candidates":[]}""",
                )
            }
            return runCatching {
                val obj = JSONObject(safeRaw)
                val candidates = parseCandidates(obj.optJSONArray("candidates"))
                HandwritingRecognizeResult(
                    ok = obj.optBoolean("ok", false),
                    generation = obj.optLong("generation", fallbackGeneration),
                    cancelled = obj.optBoolean("cancelled", false),
                    error = obj.optString("error").takeIf { it.isNotBlank() && !obj.isNull("error") },
                    candidates = candidates,
                    rawJson = safeRaw,
                )
            }.getOrElse {
                HandwritingRecognizeResult(
                    ok = false,
                    generation = fallbackGeneration,
                    cancelled = false,
                    error = "parse_error",
                    candidates = emptyList(),
                    rawJson = """{"ok":false,"generation":$fallbackGeneration,"cancelled":false,"candidates":[]}""",
                )
            }
        }

        internal fun parseCandidates(arr: JSONArray?): List<HandwritingCandidate> {
            if (arr == null) return emptyList()
            val out = ArrayList<HandwritingCandidate>(arr.length())
            for (i in 0 until arr.length()) {
                val item = arr.optJSONObject(i) ?: continue
                val text = item.optString("text")
                if (text.isEmpty()) continue
                val score = item.optDouble("score", 0.0)
                    .takeIf { it.isFinite() }
                    ?.toFloat()
                    ?.coerceIn(0f, 1f)
                    ?: 0f
                out.add(HandwritingCandidate(text = text, score = score))
            }
            return out
        }
    }
}

internal data class HandwritingSessionState(
    val phase: HandwritingSessionPhase = HandwritingSessionPhase.IDLE,
    val generation: Long = 0L,
    val strokeCount: Int = 0,
    val replaceable: Boolean = false,
    val waitingKeyCommit: Boolean = false,
    val recognitionPending: Boolean = false,
    val selectedIndex: Int = 0,
    val candidates: List<HandwritingCandidate> = emptyList(),
)

internal data class HandwritingSessionResponse(
    val effect: HandwritingSessionEffect = HandwritingSessionEffect.NONE,
    val text: String? = null,
    val previousText: String? = null,
    val deleteChars: Int = 0,
    val deleteUtf16: Int = 0,
    val consumed: Boolean = false,
    val popStroke: Boolean = false,
    val strokesCleared: Boolean = false,
    val needRecognize: Boolean = false,
    val cancelTimer: Boolean = false,
    val autoCommitDelayMs: Long? = null,
    val flushPendingKeys: Boolean = false,
    val stale: Boolean = false,
    val state: HandwritingSessionState = HandwritingSessionState(),
) {
    companion object {
        val IDLE = HandwritingSessionResponse()

        fun fromJson(raw: String?): HandwritingSessionResponse {
            if (raw.isNullOrBlank()) return IDLE
            return runCatching {
                val obj = JSONObject(raw)
                val stateObj = obj.optJSONObject("state")
                val state = if (stateObj != null) {
                    HandwritingSessionState(
                        phase = HandwritingSessionPhase.parse(stateObj.optString("phase")),
                        generation = stateObj.optLong("generation", 0L),
                        strokeCount = stateObj.optInt("strokeCount", 0).coerceAtLeast(0),
                        replaceable = stateObj.optBoolean("replaceable", false),
                        waitingKeyCommit = stateObj.optBoolean("waitingKeyCommit", false),
                        recognitionPending = stateObj.optBoolean("recognitionPending", false),
                        selectedIndex = stateObj.optInt("selectedIndex", 0).coerceAtLeast(0),
                        candidates = HandwritingRecognizeResult.parseCandidates(stateObj.optJSONArray("candidates")),
                    )
                } else {
                    HandwritingSessionState()
                }
                val delay = if (obj.has("autoCommitDelayMs") && !obj.isNull("autoCommitDelayMs")) {
                    obj.optLong("autoCommitDelayMs", -1L).takeIf { it >= 0L }
                } else {
                    null
                }
                HandwritingSessionResponse(
                    effect = HandwritingSessionEffect.parse(obj.optString("effect")),
                    text = obj.optString("text").takeIf { it.isNotEmpty() && !obj.isNull("text") },
                    previousText = obj.optString("previousText").takeIf { it.isNotEmpty() && !obj.isNull("previousText") },
                    deleteChars = obj.optInt("deleteChars", 0).coerceAtLeast(0),
                    deleteUtf16 = obj.optInt("deleteUtf16", 0).coerceAtLeast(0),
                    consumed = obj.optBoolean("consumed", false),
                    popStroke = obj.optBoolean("popStroke", false),
                    strokesCleared = obj.optBoolean("strokesCleared", false),
                    needRecognize = obj.optBoolean("needRecognize", false),
                    cancelTimer = obj.optBoolean("cancelTimer", false),
                    autoCommitDelayMs = delay,
                    flushPendingKeys = obj.optBoolean("flushPendingKeys", false),
                    stale = obj.optBoolean("stale", false),
                    state = state,
                )
            }.getOrDefault(IDLE)
        }
    }
}

internal data class HandwritingUiState(
    val modelState: HandwritingModelState = HandwritingModelState.UNKNOWN,
    val progress: Float = 0f,
    val doneBytes: Long = 0L,
    val totalBytes: Long = HANDWRITING_DEFAULT_MODEL_SIZE_BYTES,
    val retryLabel: String = HANDWRITING_ERROR_GENERIC,
) {
    val showsDownloadBlock: Boolean
        get() = modelState == HandwritingModelState.MISSING ||
            modelState == HandwritingModelState.DOWNLOADING ||
            modelState == HandwritingModelState.FAILED

    val canWrite: Boolean
        get() = modelState == HandwritingModelState.READY ||
            modelState == HandwritingModelState.UNKNOWN

    val sizeLabelMb: String
        get() = formatHandwritingMb(totalBytes)

    val progressLabelMb: String
        get() = formatHandwritingProgressMb(doneBytes, totalBytes)

    val buttonAccessibilityLabel: String
        get() = when (modelState) {
            HandwritingModelState.MISSING -> "下载手写识别，$sizeLabelMb"
            HandwritingModelState.DOWNLOADING -> "取消下载，已下载 ${(progress * 100f).roundToInt().coerceIn(0, 100)}%"
            HandwritingModelState.FAILED -> retryLabel
            else -> ""
        }
}

internal const val HANDWRITING_ERROR_NETWORK = "网断了，重试"
internal const val HANDWRITING_ERROR_GENERIC = "下载失败，重试"

/**
 * Exact network/timeout error messages emitted by `handwriting_model.rs` and `cdn.rs`.
 */
internal val HANDWRITING_CORE_NETWORK_ERROR_TEXTS: Set<String> = setOf(
    "网络异常，请重试",
    "下载超时，请重试",
    "下载中断，请重试",
    "无法连接下载服务器，请检查网络后重试",
    "与下载服务器的连接中断，请重试",
)

internal fun classifyHandwritingDownloadError(rawError: String?): String {
    val trimmed = rawError?.trim().orEmpty()
    if (trimmed.isEmpty()) return HANDWRITING_ERROR_GENERIC
    return if (trimmed in HANDWRITING_CORE_NETWORK_ERROR_TEXTS) {
        HANDWRITING_ERROR_NETWORK
    } else {
        HANDWRITING_ERROR_GENERIC
    }
}

internal fun formatHandwritingMb(bytes: Long): String {
    val mb = bytes.coerceAtLeast(0L).toDouble() / 1_000_000.0
    return String.format(Locale.US, "%.1f MB", mb)
}

internal fun formatHandwritingProgressMb(doneBytes: Long, totalBytes: Long): String {
    val safeTotal = totalBytes.coerceAtLeast(1L)
    val clampedDone = doneBytes.coerceIn(0L, safeTotal)
    val doneMb = clampedDone.toDouble() / 1_000_000.0
    val totalMb = safeTotal.toDouble() / 1_000_000.0
    return String.format(Locale.US, "%.1f / %.1f MB", doneMb, totalMb)
}

internal interface KeytaoHandwritingNative {
    fun loadFile(path: String): Boolean
    fun isLoaded(): Boolean
    fun unload()
    fun recognize(
        pointsXy: FloatArray,
        strokeLengths: IntArray,
        areaWidth: Float,
        areaHeight: Float,
        generation: Long,
        maxCandidates: Int,
        preferSimplified: Boolean,
    ): String

    fun modelStatus(dataDir: String): String
    fun modelDownload(dataDir: String): String
    fun modelCancel()
    fun deleteFile(path: String): Boolean

    fun sessionCreate(): Long
    fun sessionDestroy(session: Long)
    fun sessionStrokeDown(session: Long): String
    fun sessionStrokeUp(session: Long): String
    fun sessionStrokeCancel(session: Long): String
    fun sessionRecognitionResult(session: Long, generation: Long, candidatesJson: String, elapsedMs: Int): String
    fun sessionTimerFired(session: Long, generation: Long): String
    fun sessionSelectCandidate(session: Long, index: Int): String
    fun sessionBackspace(session: Long): String
    fun sessionBeforeKeyCommit(session: Long): String
    fun sessionInvalidateReplace(session: Long): String
    fun sessionReset(session: Long): String
    fun sessionState(session: Long): String
}

internal object KeytaoNativeBridgeHandwriting : KeytaoHandwritingNative {
    override fun loadFile(path: String): Boolean = KeytaoNativeBridge.handwritingLoadFile(path)
    override fun isLoaded(): Boolean = KeytaoNativeBridge.handwritingIsLoaded()
    override fun unload() = KeytaoNativeBridge.handwritingUnload()
    override fun recognize(
        pointsXy: FloatArray,
        strokeLengths: IntArray,
        areaWidth: Float,
        areaHeight: Float,
        generation: Long,
        maxCandidates: Int,
        preferSimplified: Boolean,
    ): String = KeytaoNativeBridge.handwritingRecognize(
        pointsXy = pointsXy,
        strokeLengths = strokeLengths,
        areaWidth = areaWidth,
        areaHeight = areaHeight,
        generation = generation,
        maxCandidates = maxCandidates,
        preferSimplified = preferSimplified,
    )

    override fun modelStatus(dataDir: String): String = KeytaoNativeBridge.handwritingModelStatus(dataDir)
    override fun modelDownload(dataDir: String): String = KeytaoNativeBridge.handwritingModelDownload(dataDir)
    override fun modelCancel() = KeytaoNativeBridge.handwritingModelCancel()
    override fun deleteFile(path: String): Boolean = runCatching { File(path).delete() }.getOrDefault(false)

    override fun sessionCreate(): Long = KeytaoNativeBridge.handwritingSessionCreate()
    override fun sessionDestroy(session: Long) = KeytaoNativeBridge.handwritingSessionDestroy(session)
    override fun sessionStrokeDown(session: Long): String = KeytaoNativeBridge.handwritingSessionStrokeDown(session)
    override fun sessionStrokeUp(session: Long): String = KeytaoNativeBridge.handwritingSessionStrokeUp(session)
    override fun sessionStrokeCancel(session: Long): String = KeytaoNativeBridge.handwritingSessionStrokeCancel(session)
    override fun sessionRecognitionResult(
        session: Long,
        generation: Long,
        candidatesJson: String,
        elapsedMs: Int,
    ): String = KeytaoNativeBridge.handwritingSessionRecognitionResult(session, generation, candidatesJson, elapsedMs)

    override fun sessionTimerFired(session: Long, generation: Long): String =
        KeytaoNativeBridge.handwritingSessionTimerFired(session, generation)

    override fun sessionSelectCandidate(session: Long, index: Int): String =
        KeytaoNativeBridge.handwritingSessionSelectCandidate(session, index)

    override fun sessionBackspace(session: Long): String = KeytaoNativeBridge.handwritingSessionBackspace(session)
    override fun sessionBeforeKeyCommit(session: Long): String = KeytaoNativeBridge.handwritingSessionBeforeKeyCommit(session)
    override fun sessionInvalidateReplace(session: Long): String =
        KeytaoNativeBridge.handwritingSessionInvalidateReplace(session)

    override fun sessionReset(session: Long): String = KeytaoNativeBridge.handwritingSessionReset(session)
    override fun sessionState(session: Long): String = KeytaoNativeBridge.handwritingSessionState(session)
}

internal data class HandwritingStrokeSnapshot(
    val pointsXy: FloatArray,
    val strokeLengths: IntArray,
    val areaWidth: Float,
    val areaHeight: Float,
)

internal interface KeytaoHandwritingHost<K> {
    fun commitText(text: String)
    fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String)
    fun clearStrokes()
    fun popStroke()
    fun startNewStroke(x: Float, y: Float)
    fun finishActiveStrokeForWait()
    fun ignoreActivePointerUntilDown()
    fun snapshotStrokes(): HandwritingStrokeSnapshot?
    fun writingSurfaceToken(): Int = 0
    fun replayPendingKey(key: K)
    fun onPendingKeysDiscarded() {}
    fun scheduleSessionTimer(generation: Long, delayMs: Long)
    fun cancelSessionTimer()
    fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String)
    fun runLoadFileAsync(path: String)
    fun runUnloadAsync()
    fun runCheckModelStatusAsync()
    fun runDownloadModelAsync()
    fun scheduleDownloadPoll(delayMs: Long)
    fun cancelDownloadPoll()
    fun scheduleIdleUnload(delayMs: Long)
    fun cancelIdleUnload()
    fun onUiStateChanged(uiState: HandwritingUiState)
    fun onCandidatesChanged(candidates: List<HandwritingCandidate>, selectedIndex: Int, replaceable: Boolean)
    fun onDownloadCompletedFadeOut()
}

/**
 * Pure main-thread state coordinator for the Android handwriting pad.
 *
 * All recognition, stroke, auto-commit, replace, and key-wait rules come directly
 * from the Rust session (`KeytaoHandwritingNative`); this class enforces the
 * mandatory host execution order, model lifecycle, download polling, and
 * corrupt-file recovery without duplicating the session state machine.
 */
internal class KeytaoHandwritingController<K>(
    private val native: KeytaoHandwritingNative,
    private val host: KeytaoHandwritingHost<K>,
    private val clockMs: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    private data class PendingUnknownRecognize(
        val generation: Long,
        val snapshot: HandwritingStrokeSnapshot,
    )

    private var sessionHandle: Long = 0L
    private var sessionState: HandwritingSessionState = HandwritingSessionState()
    private val pendingKeys = ArrayDeque<K>()
    private var padVisible = false
    private var keyboardHidden = false
    private var modelPath: String? = null
    private var warmedUpPath: String? = null
    private var downloadWorkerRunning = false
    private var downloadCancelRequested = false
    private var statusCheckInFlight = false
    private var pollScheduled = false
    private var lastStrokeLiftTimeMs: Long = 0L
    private var pendingUnknownRecognize: PendingUnknownRecognize? = null
    private var pendingExpandCandidates: (() -> Unit)? = null
    private var destroyed = false

    var uiState: HandwritingUiState = HandwritingUiState()
        private set

    val currentSessionState: HandwritingSessionState
        get() = sessionState

    val hasPendingExpandCandidates: Boolean
        get() = pendingExpandCandidates != null

    val hasActiveCandidates: Boolean
        get() = sessionState.candidates.isNotEmpty()

    val hasActiveStrokesOrWait: Boolean
        get() = sessionState.strokeCount > 0 ||
            sessionState.phase == HandwritingSessionPhase.WRITING ||
            sessionState.waitingKeyCommit

    val hasSessionActivity: Boolean
        get() = hasActiveStrokesOrWait ||
            sessionState.replaceable ||
            sessionState.candidates.isNotEmpty() ||
            pendingKeys.isNotEmpty()

    private fun ensureSession(): Long {
        if (destroyed) return 0L
        if (sessionHandle == 0L) {
            sessionHandle = native.sessionCreate()
        }
        return sessionHandle
    }

    fun onPadVisibleChanged(visible: Boolean) {
        if (destroyed) return
        val wasVisible = padVisible
        padVisible = visible
        if (visible) {
            keyboardHidden = false
            host.cancelIdleUnload()
            if (!wasVisible || uiState.modelState == HandwritingModelState.UNKNOWN) {
                requestModelStatusCheck()
            }
            if (uiState.modelState == HandwritingModelState.DOWNLOADING || downloadWorkerRunning) {
                ensureDownloadPollScheduled()
            }
        } else {
            pendingExpandCandidates = null
            stopDownloadPoll()
        }
    }

    fun onKeyboardShownWithPad(padCurrentlyVisible: Boolean? = null) {
        if (destroyed) return
        keyboardHidden = false
        host.cancelIdleUnload()
        if (padCurrentlyVisible != null) {
            padVisible = padCurrentlyVisible
        }
        if (padVisible) {
            requestModelStatusCheck()
            if (uiState.modelState == HandwritingModelState.DOWNLOADING || downloadWorkerRunning) {
                ensureDownloadPollScheduled()
            }
        }
    }

    fun onViewRecreated(padVisibleOnNewView: Boolean) {
        if (destroyed) return
        stopDownloadPoll()
        // Throw away in-progress strokes, pending keys, and replaceable candidates together
        // with the Rust session (committing nothing), then push current download state onto
        // the new view immediately.
        resetSession(discardPendingKeys = true)
        host.onUiStateChanged(uiState)
        host.onCandidatesChanged(emptyList(), 0, false)
        padVisible = false
        onPadVisibleChanged(padVisibleOnNewView)
    }

    fun onKeyboardHidden() {
        if (destroyed) return
        keyboardHidden = true
        padVisible = false
        stopDownloadPoll()
        resetSession(discardPendingKeys = true)
        host.scheduleIdleUnload(HANDWRITING_IDLE_UNLOAD_DELAY_MS)
    }

    fun onIdleUnloadTimerFired() {
        if (destroyed || !keyboardHidden) return
        warmedUpPath = null
        host.runUnloadAsync()
    }

    fun onMemoryWarning() {
        if (destroyed) return
        host.cancelIdleUnload()
        warmedUpPath = null
        host.runUnloadAsync()
    }

    fun onFieldChanged() {
        if (destroyed) return
        resetSession(discardPendingKeys = true)
    }

    fun onKeyboardSwitched() {
        if (destroyed) return
        resetSession(discardPendingKeys = true)
    }

    fun onExternalSelectionChanged() {
        if (destroyed) return
        if (!sessionState.replaceable && sessionState.phase != HandwritingSessionPhase.WRITING) return
        val handle = sessionHandle
        if (handle == 0L) return
        val resp = HandwritingSessionResponse.fromJson(native.sessionInvalidateReplace(handle))
        applySessionResponse(resp, trigger = Trigger.OTHER)
    }

    fun onStrokeDown(x: Float, y: Float): Boolean {
        if (destroyed || !uiState.canWrite) return false
        pendingExpandCandidates = null
        val handle = ensureSession()
        if (handle == 0L) return false
        if (uiState.modelState == HandwritingModelState.READY) {
            warmUpModel()
        } else if (uiState.modelState == HandwritingModelState.UNKNOWN) {
            requestModelStatusCheck()
        }
        val surfaceToken = host.writingSurfaceToken()
        val resp = HandwritingSessionResponse.fromJson(native.sessionStrokeDown(handle))
        applySessionResponse(resp, trigger = Trigger.STROKE_DOWN(x, y, surfaceToken))
        return padVisible &&
            sessionState.phase == HandwritingSessionPhase.WRITING &&
            host.writingSurfaceToken() == surfaceToken
    }

    fun onStrokeUp() {
        if (destroyed) return
        val handle = sessionHandle
        if (handle == 0L) return
        lastStrokeLiftTimeMs = clockMs()
        val resp = HandwritingSessionResponse.fromJson(native.sessionStrokeUp(handle))
        applySessionResponse(resp, trigger = Trigger.OTHER)
    }

    fun onStrokeCancel() {
        if (destroyed) return
        val handle = sessionHandle
        if (handle == 0L) return
        val resp = HandwritingSessionResponse.fromJson(native.sessionStrokeCancel(handle))
        applySessionResponse(resp, trigger = Trigger.OTHER)
        if (!resp.stale && !destroyed) {
            maybeCompletePendingExpandCandidates()
        }
    }

    fun onSelectCandidate(index: Int): Boolean {
        if (destroyed) return false
        val handle = sessionHandle
        if (handle == 0L || index < 0 || index >= sessionState.candidates.size) return false
        pendingExpandCandidates = null
        val resp = HandwritingSessionResponse.fromJson(native.sessionSelectCandidate(handle, index))
        applySessionResponse(resp, trigger = Trigger.OTHER)
        return true
    }

    /**
     * Returns `true` when handwriting consumed backspace (popped a stroke), or
     * `false` when the host should delete text in the editor.
     */
    fun onBackspace(): Boolean {
        if (destroyed) return false
        pendingExpandCandidates = null
        if (!hasSessionActivity) return false
        val handle = sessionHandle
        if (handle == 0L) return false
        val resp = HandwritingSessionResponse.fromJson(native.sessionBackspace(handle))
        applySessionResponse(resp, trigger = Trigger.OTHER)
        return resp.consumed
    }

    /**
     * Must be called before any key that writes text or leaves the pad.
     *
     * Returns `true` when the key was queued while waiting for recognition
     * (caller must NOT execute the key yet), or `false` when the caller should
     * execute the key immediately (any settled handwriting was already committed).
     */
    fun onBeforeKeyCommit(key: K): Boolean {
        if (destroyed) return false
        pendingExpandCandidates = null
        if (!hasSessionActivity) return false
        val handle = sessionHandle
        if (handle == 0L) return false
        val wasWriting = sessionState.phase == HandwritingSessionPhase.WRITING
        val resp = HandwritingSessionResponse.fromJson(native.sessionBeforeKeyCommit(handle))
        if (wasWriting && !resp.strokesCleared && resp.effect == HandwritingSessionEffect.WAIT) {
            host.finishActiveStrokeForWait()
            host.ignoreActivePointerUntilDown()
            lastStrokeLiftTimeMs = clockMs()
        }
        applySessionResponse(resp, trigger = Trigger.BEFORE_KEY(key))
        return resp.effect == HandwritingSessionEffect.WAIT
    }

    fun cancelPendingExpandCandidates() {
        pendingExpandCandidates = null
    }

    /**
     * Handles tapping `∨` (expand candidates) in full-screen handwriting:
     * "finish this character, then open".
     *
     * Returns `true` when the caller should NOT open the candidate panel yet
     * (either armed to open after the running stroke/recognition finishes,
     * cancelled by a second tap on `∨`, or blocked by another waiting key);
     * returns `false` when the caller may open immediately.
     */
    fun onExpandCandidatesInFullScreen(openPanel: () -> Unit): Boolean {
        if (destroyed) return false
        if (pendingExpandCandidates != null) {
            pendingExpandCandidates = null
            return true
        }
        if (!hasActiveStrokesOrWait) return false
        val state = sessionState
        if (state.waitingKeyCommit) {
            return true
        }
        if (state.phase == HandwritingSessionPhase.WRITING || state.recognitionPending) {
            pendingExpandCandidates = openPanel
            return true
        }
        if (state.phase == HandwritingSessionPhase.COMPOSING &&
            state.strokeCount > 0 &&
            state.candidates.isNotEmpty()
        ) {
            onTimerFired(state.generation)
            return false
        }
        return false
    }

    fun onTimerFired(generation: Long) {
        if (destroyed) return
        val handle = sessionHandle
        if (handle == 0L) return
        val resp = HandwritingSessionResponse.fromJson(native.sessionTimerFired(handle, generation))
        applySessionResponse(resp, trigger = Trigger.OTHER)
        if (!resp.stale) {
            pendingExpandCandidates = null
        }
    }

    fun onRecognitionFinished(result: HandwritingRecognizeResult) {
        if (destroyed) return
        if (result.cancelled) return
        val handle = sessionHandle
        if (handle == 0L) return
        val elapsedMs = (clockMs() - lastStrokeLiftTimeMs).coerceIn(0L, Int.MAX_VALUE.toLong()).toInt()
        val payload = if (result.ok) result.rawJson else "[]"
        val resp = HandwritingSessionResponse.fromJson(
            native.sessionRecognitionResult(handle, result.generation, payload, elapsedMs),
        )
        applySessionResponse(resp, trigger = Trigger.OTHER)
        if (!resp.stale && !destroyed) {
            maybeCompletePendingExpandCandidates()
        }
    }

    private fun maybeCompletePendingExpandCandidates() {
        val openPanel = pendingExpandCandidates ?: return
        if (sessionState.phase == HandwritingSessionPhase.WRITING || sessionState.recognitionPending) {
            return
        }
        pendingExpandCandidates = null
        if (sessionState.phase == HandwritingSessionPhase.COMPOSING &&
            sessionState.strokeCount > 0 &&
            !sessionState.waitingKeyCommit &&
            sessionState.candidates.isNotEmpty()
        ) {
            onTimerFired(sessionState.generation)
            if (!destroyed && sessionState.replaceable && sessionState.candidates.isNotEmpty()) {
                openPanel()
            }
        }
    }

    fun onLoadFileFinished(path: String, loaded: Boolean) {
        if (destroyed || loaded || path != modelPath) return
        // Corrupt-file recovery (Contract §2 & §4): reset session, replay kept keys,
        // delete the corrupt file once, and show `missing` without auto-retrying.
        modelPath = null
        warmedUpPath = null
        pendingUnknownRecognize = null
        pendingExpandCandidates = null
        val handle = sessionHandle
        if (handle != 0L && hasSessionActivity) {
            val resp = HandwritingSessionResponse.fromJson(native.sessionReset(handle))
            applySessionResponse(resp, trigger = Trigger.REPLAY_ON_RESET)
        } else {
            flushPendingKeysQueue()
            host.clearStrokes()
        }
        if (destroyed) return
        native.deleteFile(path)
        updateUiState(
            HandwritingUiState(
                modelState = HandwritingModelState.MISSING,
                progress = 0f,
                doneBytes = 0L,
                totalBytes = uiState.totalBytes,
                retryLabel = HANDWRITING_ERROR_GENERIC,
            ),
        )
    }

    fun onDownloadButtonTapped() {
        if (destroyed) return
        when (uiState.modelState) {
            HandwritingModelState.MISSING, HandwritingModelState.FAILED -> {
                downloadCancelRequested = false
                updateUiState(
                    uiState.copy(
                        modelState = HandwritingModelState.DOWNLOADING,
                        progress = 0f,
                        doneBytes = 0L,
                    ),
                )
                if (!downloadWorkerRunning) {
                    downloadWorkerRunning = true
                    host.runDownloadModelAsync()
                }
                ensureDownloadPollScheduled()
            }
            HandwritingModelState.DOWNLOADING -> {
                downloadCancelRequested = true
                native.modelCancel()
                stopDownloadPoll()
                updateUiState(
                    uiState.copy(
                        modelState = HandwritingModelState.MISSING,
                        progress = 0f,
                        doneBytes = 0L,
                        retryLabel = HANDWRITING_ERROR_GENERIC,
                    ),
                )
            }
            else -> Unit
        }
    }

    fun onDownloadPollTick() {
        pollScheduled = false
        if (destroyed || !padVisible) return
        if (uiState.modelState != HandwritingModelState.DOWNLOADING && !downloadWorkerRunning) return
        requestModelStatusCheck()
    }

    fun onModelStatusChecked(status: HandwritingModelStatus) {
        statusCheckInFlight = false
        if (destroyed) return
        applyModelStatus(status, fromDownloadCompletion = false)
    }

    fun onDownloadFinished(status: HandwritingModelStatus) {
        downloadWorkerRunning = false
        if (destroyed) return
        if (downloadCancelRequested && status.state != HandwritingModelState.READY) {
            downloadCancelRequested = false
            stopDownloadPoll()
            updateUiState(
                uiState.copy(
                    modelState = HandwritingModelState.MISSING,
                    progress = 0f,
                    doneBytes = 0L,
                    totalBytes = status.effectiveTotal,
                    retryLabel = HANDWRITING_ERROR_GENERIC,
                ),
            )
            return
        }
        downloadCancelRequested = false
        applyModelStatus(status, fromDownloadCompletion = true)
    }

    fun onResetRequested() {
        if (destroyed) return
        resetSession(discardPendingKeys = true)
    }

    fun destroy() {
        if (destroyed) return
        destroyed = true
        stopDownloadPoll()
        host.cancelSessionTimer()
        host.cancelIdleUnload()
        pendingKeys.clear()
        pendingUnknownRecognize = null
        pendingExpandCandidates = null
        warmedUpPath = null
        if (sessionHandle != 0L) {
            native.sessionDestroy(sessionHandle)
            sessionHandle = 0L
        }
        host.runUnloadAsync()
    }

    private fun applyModelStatus(status: HandwritingModelStatus, fromDownloadCompletion: Boolean) {
        val prevState = uiState.modelState
        if (downloadCancelRequested && !fromDownloadCompletion && status.state == HandwritingModelState.DOWNLOADING) {
            return
        }
        when (status.state) {
            HandwritingModelState.READY -> {
                stopDownloadPoll()
                val prevPath = modelPath
                val path = status.path
                modelPath = path
                if (prevPath != path) {
                    warmedUpPath = null
                }
                updateUiState(
                    HandwritingUiState(
                        modelState = HandwritingModelState.READY,
                        progress = 1f,
                        doneBytes = status.effectiveTotal,
                        totalBytes = status.effectiveTotal,
                        retryLabel = HANDWRITING_ERROR_GENERIC,
                    ),
                )
                if (prevState == HandwritingModelState.DOWNLOADING) {
                    host.onDownloadCompletedFadeOut()
                }
                val pending = pendingUnknownRecognize
                pendingUnknownRecognize = null
                if (path != null &&
                    pending != null &&
                    pending.generation == sessionState.generation &&
                    sessionState.strokeCount > 0
                ) {
                    warmedUpPath = path
                    host.runRecognizeAsync(pending.generation, pending.snapshot, path)
                } else if (prevState == HandwritingModelState.UNKNOWN && hasActiveStrokesOrWait) {
                    warmUpModel()
                }
            }
            HandwritingModelState.DOWNLOADING -> {
                dropUnknownPreCheckStrokesIfNeeded()
                modelPath = null
                warmedUpPath = null
                updateUiState(
                    HandwritingUiState(
                        modelState = HandwritingModelState.DOWNLOADING,
                        progress = status.progress,
                        doneBytes = status.done,
                        totalBytes = status.effectiveTotal,
                        retryLabel = uiState.retryLabel,
                    ),
                )
                if (padVisible) {
                    ensureDownloadPollScheduled()
                }
            }
            HandwritingModelState.FAILED -> {
                dropUnknownPreCheckStrokesIfNeeded()
                stopDownloadPoll()
                modelPath = null
                warmedUpPath = null
                // Keep the written strokes progress where it stopped when a download fails.
                val preservedProgress = if (prevState == HandwritingModelState.DOWNLOADING || prevState == HandwritingModelState.FAILED) {
                    uiState.progress
                } else {
                    0f
                }
                val preservedDone = if (prevState == HandwritingModelState.DOWNLOADING || prevState == HandwritingModelState.FAILED) {
                    uiState.doneBytes
                } else {
                    0L
                }
                updateUiState(
                    HandwritingUiState(
                        modelState = HandwritingModelState.FAILED,
                        progress = preservedProgress,
                        doneBytes = preservedDone,
                        totalBytes = status.effectiveTotal,
                        retryLabel = classifyHandwritingDownloadError(status.error),
                    ),
                )
            }
            HandwritingModelState.MISSING, HandwritingModelState.UNKNOWN -> {
                dropUnknownPreCheckStrokesIfNeeded()
                stopDownloadPoll()
                modelPath = null
                warmedUpPath = null
                updateUiState(
                    HandwritingUiState(
                        modelState = HandwritingModelState.MISSING,
                        progress = 0f,
                        doneBytes = 0L,
                        totalBytes = status.effectiveTotal,
                        retryLabel = HANDWRITING_ERROR_GENERIC,
                    ),
                )
            }
        }
    }

    private fun dropUnknownPreCheckStrokesIfNeeded() {
        if (hasSessionActivity || pendingUnknownRecognize != null) {
            resetSession(discardPendingKeys = false)
        }
    }

    private fun warmUpModel() {
        val path = modelPath ?: return
        if (warmedUpPath == path) return
        warmedUpPath = path
        host.runLoadFileAsync(path)
    }

    private fun requestModelStatusCheck() {
        if (statusCheckInFlight) return
        statusCheckInFlight = true
        host.runCheckModelStatusAsync()
    }

    private fun ensureDownloadPollScheduled() {
        if (pollScheduled || !padVisible) return
        pollScheduled = true
        host.scheduleDownloadPoll(HANDWRITING_POLL_INTERVAL_MS)
    }

    private fun stopDownloadPoll() {
        if (pollScheduled) {
            pollScheduled = false
            host.cancelDownloadPoll()
        }
    }

    private fun resetSession(discardPendingKeys: Boolean) {
        pendingUnknownRecognize = null
        pendingExpandCandidates = null
        val hadPendingKeys = discardPendingKeys && (pendingKeys.isNotEmpty() || sessionState.waitingKeyCommit)
        if (discardPendingKeys) {
            pendingKeys.clear()
        }
        val handle = sessionHandle
        if (handle == 0L) {
            host.cancelSessionTimer()
            host.clearStrokes()
            if (sessionState.candidates.isNotEmpty() || sessionState.strokeCount > 0 || sessionState.replaceable) {
                sessionState = HandwritingSessionState()
                host.onCandidatesChanged(emptyList(), 0, false)
            }
            if (hadPendingKeys && !destroyed) {
                host.onPendingKeysDiscarded()
            }
            return
        }
        val resp = HandwritingSessionResponse.fromJson(native.sessionReset(handle))
        applySessionResponse(
            resp,
            trigger = if (discardPendingKeys) Trigger.DISCARD_ON_RESET else Trigger.REPLAY_ON_RESET,
        )
        if (hadPendingKeys && !destroyed) {
            host.onPendingKeysDiscarded()
        }
    }

    private sealed interface Trigger<out K> {
        data object OTHER : Trigger<Nothing>
        data class STROKE_DOWN(val x: Float, val y: Float, val surfaceToken: Int) : Trigger<Nothing>
        data class BEFORE_KEY<K>(val key: K) : Trigger<K>
        data object DISCARD_ON_RESET : Trigger<Nothing>
        data object REPLAY_ON_RESET : Trigger<Nothing>
    }

    /**
     * Mandatory 5-step host response order from Contract §4:
     * 1. Commit / replace text in editor
     * 2. Clear strokes or pop last stroke (+ ignore active pointer except for triggering strokeDown)
     * 3. Replay FIFO pending keys if `flushPendingKeys` (except discard-on-reset)
     * 4. Handle triggering event (start new stroke on cleared pad / queue waiting key)
     * 5. Update timer and launch recognition
     */
    private fun applySessionResponse(resp: HandwritingSessionResponse, trigger: Trigger<K>) {
        val wasWriting = sessionState.phase == HandwritingSessionPhase.WRITING
        val prevCandidates = sessionState.candidates
        val prevSelected = sessionState.selectedIndex
        val prevReplaceable = sessionState.replaceable
        sessionState = resp.state

        if (resp.stale) return

        // Step 1: Commit or replace text
        when (resp.effect) {
            HandwritingSessionEffect.COMMIT -> {
                resp.text?.let(host::commitText)
            }
            HandwritingSessionEffect.REPLACE -> {
                resp.text?.let { text ->
                    host.replaceText(
                        deleteChars = resp.deleteChars,
                        deleteUtf16 = resp.deleteUtf16,
                        previousText = resp.previousText,
                        text = text,
                    )
                }
            }
            else -> Unit
        }

        // Step 2: Clear or pop strokes
        if (resp.strokesCleared) {
            pendingUnknownRecognize = null
            host.clearStrokes()
            if (trigger !is Trigger.STROKE_DOWN) {
                host.ignoreActivePointerUntilDown()
            }
        } else if (resp.popStroke) {
            pendingUnknownRecognize = null
            host.popStroke()
            host.ignoreActivePointerUntilDown()
        } else if (wasWriting && resp.state.phase != HandwritingSessionPhase.WRITING && trigger !is Trigger.STROKE_DOWN) {
            host.ignoreActivePointerUntilDown()
        }

        // Step 3: Flush pending keys in FIFO order
        if (trigger is Trigger.DISCARD_ON_RESET) {
            pendingKeys.clear()
        } else if (resp.flushPendingKeys || (trigger is Trigger.REPLAY_ON_RESET && pendingKeys.isNotEmpty())) {
            flushPendingKeysQueue()
        }
        if (destroyed) return

        // Step 4: Handle triggering event
        when (trigger) {
            is Trigger.STROKE_DOWN -> {
                if (!padVisible || !uiState.canWrite || host.writingSurfaceToken() != trigger.surfaceToken) {
                    val handle = sessionHandle
                    if (handle != 0L && sessionState.phase == HandwritingSessionPhase.WRITING) {
                        val resetResp = HandwritingSessionResponse.fromJson(native.sessionReset(handle))
                        sessionState = resetResp.state
                        if (resetResp.strokesCleared) {
                            host.clearStrokes()
                        }
                    }
                    host.ignoreActivePointerUntilDown()
                } else {
                    host.startNewStroke(trigger.x, trigger.y)
                }
            }
            is Trigger.BEFORE_KEY -> {
                if (resp.effect == HandwritingSessionEffect.WAIT) {
                    pendingKeys.addLast(trigger.key)
                }
            }
            else -> Unit
        }

        // Step 5: Update timer and recognition
        if (resp.cancelTimer) {
            host.cancelSessionTimer()
        }
        resp.autoCommitDelayMs?.let { delay ->
            host.scheduleSessionTimer(resp.state.generation, delay)
        }
        if (resp.needRecognize) {
            val snapshot = host.snapshotStrokes()
            if (snapshot != null && snapshot.strokeLengths.isNotEmpty()) {
                val path = modelPath
                if (path != null) {
                    pendingUnknownRecognize = null
                    warmedUpPath = path
                    host.runRecognizeAsync(resp.state.generation, snapshot, path)
                } else if (uiState.modelState == HandwritingModelState.UNKNOWN) {
                    pendingUnknownRecognize = PendingUnknownRecognize(resp.state.generation, snapshot)
                }
            }
        }

        if (prevCandidates != sessionState.candidates ||
            prevSelected != sessionState.selectedIndex ||
            prevReplaceable != sessionState.replaceable
        ) {
            host.onCandidatesChanged(
                candidates = sessionState.candidates,
                selectedIndex = sessionState.selectedIndex,
                replaceable = sessionState.replaceable,
            )
        }
    }

    private fun flushPendingKeysQueue() {
        if (pendingKeys.isEmpty()) return
        val snapshot = ArrayList<K>(pendingKeys.size)
        while (pendingKeys.isNotEmpty()) {
            snapshot.add(pendingKeys.removeFirst())
        }
        for (key in snapshot) {
            if (destroyed) return
            host.replayPendingKey(key)
        }
    }

    private fun updateUiState(next: HandwritingUiState) {
        if (uiState == next) return
        uiState = next
        host.onUiStateChanged(next)
    }
}
