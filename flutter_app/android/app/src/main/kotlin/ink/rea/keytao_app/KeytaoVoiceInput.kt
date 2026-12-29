package ink.rea.keytao_app

import android.view.inputmethod.InputConnection

internal class KeytaoVoiceInput {
    enum class State { IDLE, RECORDING, TRANSCRIBING }
    enum class EndMode { DISCARD, KEEP }

    private var generation = 0L
    private var editor: Any? = null
    private var partialText = ""
    private var readyAtMs: Long? = null
    private var speechDetected = false
    private var noSpeechRetries = 0
    private var rmsBaselineSamples = 0
    private var rmsBaselineSum = 0f
    private var rmsConsecutiveSpeechSamples = 0
    var state = State.IDLE
        private set

    fun start(editor: Any? = null): Long {
        this.editor = editor
        partialText = ""
        resetSessionTracking()
        state = State.RECORDING
        return ++generation
    }

    fun markReady(token: Long, nowMs: Long): Boolean {
        var firstReady = false
        runIfCurrent(token) {
            if (readyAtMs == null) {
                readyAtMs = nowMs
                firstReady = true
            }
        }
        return firstReady
    }

    fun markSpeechDetected(token: Long): Boolean {
        var transitioned = false
        runIfCurrent(token) {
            if (!speechDetected) {
                speechDetected = true
                transitioned = true
            }
        }
        return transitioned
    }

    fun onRmsLevel(token: Long, rmsdB: Float): Boolean {
        if (!rmsdB.isFinite()) return false
        var detected = false
        runIfCurrent(token) {
            if (speechDetected || readyAtMs == null) return@runIfCurrent
            if (rmsBaselineSamples < RMS_BASELINE_SAMPLE_COUNT) {
                rmsBaselineSum += rmsdB
                rmsBaselineSamples++
                return@runIfCurrent
            }
            val baseline = rmsBaselineSum / rmsBaselineSamples
            val threshold = maxOf(RMS_SPEECH_MIN_DB, baseline + RMS_SPEECH_MARGIN_DB)
            if (rmsdB >= threshold) {
                rmsConsecutiveSpeechSamples++
                if (rmsConsecutiveSpeechSamples >= RMS_CONSECUTIVE_SPEECH_SAMPLES) {
                    speechDetected = true
                    detected = true
                }
            } else {
                rmsConsecutiveSpeechSamples = 0
            }
        }
        return detected
    }

    fun consumePrematureNoSpeechRetry(token: Long, nowMs: Long): Long? {
        var remaining: Long? = null
        runIfCurrent(token) {
            val started = readyAtMs ?: return@runIfCurrent
            if (speechDetected || partialText.isNotEmpty() || noSpeechRetries >= MAX_NO_SPEECH_RETRIES) {
                return@runIfCurrent
            }
            val left = NO_SPEECH_TIMEOUT_MS - (nowMs - started)
            if (left >= MIN_RETRY_REMAINING_MS) {
                noSpeechRetries++
                state = State.RECORDING
                rmsConsecutiveSpeechSamples = 0
                remaining = left
            }
        }
        return remaining
    }

    fun shouldTimeoutForNoSpeech(token: Long, nowMs: Long): Boolean {
        var expired = false
        runIfCurrent(token) {
            val started = readyAtMs ?: return@runIfCurrent
            expired = state == State.RECORDING &&
                !speechDetected &&
                partialText.isEmpty() &&
                nowMs - started >= NO_SPEECH_TIMEOUT_MS
        }
        return expired
    }

    fun transcribe() {
        if (state == State.RECORDING) state = State.TRANSCRIBING
    }

    fun partial(token: Long, editor: Any?, text: String?, unstableText: String? = null): String? {
        var shown: String? = null
        runIfCurrent(token) {
            val combined = text.orEmpty() + unstableText.orEmpty()
            if (this.editor === editor && combined.isNotEmpty()) {
                speechDetected = true
                partialText = combined
                shown = combined
            }
        }
        return shown
    }

    fun finish(token: Long, editor: Any?, text: String?): String? {
        var committed: String? = null
        runIfCurrent(token) {
            if (this.editor === editor) {
                committed = text?.takeIf { it.isNotEmpty() } ?: partialText.takeIf { it.isNotEmpty() }
                cancel()
            }
        }
        return committed
    }

    fun resolveEndTarget(
        capturedConnection: InputConnection?,
        currentConnection: InputConnection?,
        capturedEditorInfo: Any?,
        currentEditorInfo: Any?,
    ): InputConnection? = capturedConnection?.takeIf {
        it !== currentConnection || capturedEditorInfo === currentEditorInfo
    }

    fun endOnConnection(
        capturedConnection: InputConnection?,
        currentConnection: InputConnection?,
        capturedEditorInfo: Any?,
        currentEditorInfo: Any?,
        mode: EndMode,
    ): InputConnection? {
        val target = resolveEndTarget(
            capturedConnection = capturedConnection,
            currentConnection = currentConnection,
            capturedEditorInfo = capturedEditorInfo,
            currentEditorInfo = currentEditorInfo,
        )
        if (!cancel(target)) return null
        if (mode == EndMode.DISCARD) {
            target?.setComposingText("", 1)
        }
        target?.finishComposingText()
        return target
    }

    fun cancel(editor: Any? = null): Boolean {
        val clear = partialText.isNotEmpty() && this.editor === editor
        generation++
        state = State.IDLE
        this.editor = null
        partialText = ""
        resetSessionTracking()
        return clear
    }

    private fun resetSessionTracking() {
        readyAtMs = null
        speechDetected = false
        noSpeechRetries = 0
        rmsBaselineSamples = 0
        rmsBaselineSum = 0f
        rmsConsecutiveSpeechSamples = 0
    }

    fun runIfCurrent(token: Long, action: () -> Unit) {
        if (state != State.IDLE && token == generation) action()
    }

    companion object {
        const val NO_SPEECH_TIMEOUT_MS = 3_000L
        const val MIN_RETRY_REMAINING_MS = 300L
        const val MAX_NO_SPEECH_RETRIES = 2
        private const val RMS_BASELINE_SAMPLE_COUNT = 4
        private const val RMS_SPEECH_MIN_DB = 4.5f
        private const val RMS_SPEECH_MARGIN_DB = 4.0f
        private const val RMS_CONSECUTIVE_SPEECH_SAMPLES = 3
        fun shouldMarkPermissionPermanentlyDenied(
            denied: Boolean,
            rationaleBeforeRequest: Boolean?,
            rationaleAfterRequest: Boolean,
        ): Boolean {
            return denied && rationaleBeforeRequest == true && !rationaleAfterRequest
        }

        fun isOffered(
            recognitionAvailable: Boolean,
            privacyAllowed: Boolean,
            hasComposition: Boolean,
            hasConfiguredAction: Boolean,
            permanentlyDenied: Boolean,
            searchActive: Boolean = false,
        ): Boolean {
            return !searchActive && recognitionAvailable && privacyAllowed && !hasComposition &&
                !hasConfiguredAction && !permanentlyDenied
        }
    }
}
