package ink.rea.keytao_app.speech

import android.speech.SpeechRecognizer
import java.util.ArrayDeque
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

internal interface SpeechServiceCallback {
    fun onReady(sessionId: Long)
    fun onRms(sessionId: Long, rmsDb: Float)
    fun onBeginningOfSpeech(sessionId: Long)
    fun onPartial(sessionId: Long, fixed: String, open: String)
    fun onEndOfSpeech(sessionId: Long)
    fun onResult(sessionId: Long, text: String)
    fun onError(sessionId: Long, errorCode: Int)
}

/**
 * Single-owner SenseVoice session controller for the `:speech` process:
 * - Single-thread audio executor exclusively creates, starts, reads (non-blocking), stops, and releases each audio source in order.
 * - Single-thread engine executor exclusively calls `open`, `start`, `push`, `finish`, and `close`.
 * - External `cancel` is fenced under [engineSessionLock] and never runs on the caller/main thread.
 */
internal class KeytaoSpeechSessionController(
    private val engine: SpeechEngine,
    private val audioSourceFactory: (testAudioPath: String?) -> SpeechAudioSource,
    private val nowMs: () -> Long,
    private val onRecordingThreadStart: () -> Unit = {},
    private val pollPauseMs: Long = KeytaoSpeechContract.AUDIO_POLL_PAUSE_MS,
    private val stopTailMs: Long = KeytaoSpeechContract.STOP_TAIL_MS,
    private val audioExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "KeyTao-Speech-Audio").apply { isDaemon = true }
    },
    private val engineExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "KeyTao-Speech-Engine").apply { isDaemon = true }
    },
    private val cancelExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "KeyTao-Speech-Cancel").apply { isDaemon = true }
    },
) {
    private enum class EndReason {
        USER_STOP, SPEECH_PAUSE, NO_SPEECH_TIMEOUT, MAX_DURATION,
        AUDIO_ERROR, AUDIO_PERMISSION_ERROR, AUDIO_SILENCED, AUDIO_SILENCED_ZEROS, AUDIO_STALL, AUDIO_EOF,
        MODEL_ERROR, ENGINE_ERROR, CANCELLED, SHUTDOWN, CLIENT_DIED;

        val isSilentAbort get() = this == CANCELLED || this == SHUTDOWN || this == CLIENT_DIED
        val skipsFinish get() = this == NO_SPEECH_TIMEOUT || this == AUDIO_SILENCED_ZEROS || this == ENGINE_ERROR
    }

    private class ActiveSession(
        val id: Long,
        val model: SpeechModelSpec,
        val testAudioPath: String?,
        val callback: SpeechServiceCallback,
    ) {
        val queueLock = ReentrantLock()
        val queueChanged = queueLock.newCondition()
        val audioQueue = ArrayDeque<ShortArray>()
        var queuedSamples = 0
        var totalSamplesQueued = 0L
        var audioReady = false
        var audioClosed = false
        var endReason: EndReason? = null
        var terminalSent = false
        @Volatile var stopFlag = false
        @Volatile var tailDeadlineNs = 0L
        @Volatile var silentAbort = false
        @Volatile var engineStarted = false
        @Volatile var lastAudioAtMs = 0L
        @Volatile var lastRmsEmitMs = 0L
        @Volatile var heardSent = false
        @Volatile var endOfSpeechSent = false
        @Volatile var lastFixed = ""
        @Volatile var lastOpen = ""
        @Volatile var lastRecognizedText = ""

        fun hasQueuedAudioLocked(): Boolean = totalSamplesQueued > 0L
        fun hasQueuedAudio(): Boolean = queueLock.withLock { hasQueuedAudioLocked() }
    }

    private val stateLock = Any()
    private var activeSession: ActiveSession? = null
    private var activeAudioCount = 0
    @Volatile private var shutdownRequested = false

    // Owned exclusively by engineExecutor.
    private var openHandle = 0L
    private var loadedModel: SpeechModelSpec? = null

    // Fences which session the engine currently works for and external engine.cancel() calls.
    private val engineSessionLock = Any()
    private var engineActiveSession: ActiveSession? = null
    private var engineActiveHandle = 0L
    private var engineSessionCancelled = false

    val isIdle: Boolean
        get() = synchronized(stateLock) { activeSession == null && activeAudioCount == 0 }

    fun start(
        sessionId: Long,
        model: SpeechModelSpec,
        callback: SpeechServiceCallback,
        testAudioPath: String? = null,
    ) {
        if (sessionId <= 0L) return
        if (model.path.isBlank()) {
            if (!shutdownRequested) callback.onError(sessionId, SpeechRecognizer.ERROR_CLIENT)
            return
        }
        val session = ActiveSession(sessionId, model, testAudioPath, callback)
        val previous: ActiveSession?
        synchronized(stateLock) {
            if (shutdownRequested) return
            previous = activeSession
            activeSession = session
            activeAudioCount++
        }
        previous?.let { endSession(it, EndReason.CANCELLED) }

        if (!safeExecute(engineExecutor) { runSessionOnEngine(session) }) {
            abortSubmittedAudio(session)
            return
        }
        if (!safeExecute(audioExecutor) { onRecordingThreadStart(); runRecordingLoop(session) }) {
            abortSubmittedAudio(session)
        }
    }

    fun stop(sessionId: Long) { findActive(sessionId)?.let { endSession(it, EndReason.USER_STOP) } }
    fun cancel(sessionId: Long) { findActive(sessionId)?.let { endSession(it, EndReason.CANCELLED) } }
    fun cancelActive() { synchronized(stateLock) { activeSession }?.let { endSession(it, EndReason.CANCELLED) } }
    fun onClientDied(sessionId: Long? = null) {
        val s = synchronized(stateLock) { if (sessionId == null) activeSession else activeSession?.takeIf { it.id == sessionId } }
        s?.let { endSession(it, EndReason.CLIENT_DIED) }
    }

    fun shutdown() {
        val active = synchronized(stateLock) {
            if (shutdownRequested) return
            shutdownRequested = true
            activeSession.also { activeSession = null }
        }
        active?.let { endSession(it, EndReason.SHUTDOWN) }
        safeExecute(cancelExecutor) { releaseEngineSession(session = null, cancel = true, clear = false) }
        safeExecute(engineExecutor) { closeOpenHandleOnEngine() }
        runCatching { audioExecutor.shutdown() }
        runCatching { cancelExecutor.shutdown() }
        runCatching { engineExecutor.shutdown() }
    }

    /** Single exit path for every stop, error, cancel, timeout, client death, and shutdown reason. */
    private fun endSession(session: ActiveSession, reason: EndReason) {
        val needExternalCancel: Boolean
        session.queueLock.withLock {
            if (session.endReason == null) {
                session.endReason = reason
                if (reason == EndReason.USER_STOP) {
                    session.tailDeadlineNs = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(stopTailMs)
                }
            } else if (reason != EndReason.USER_STOP) {
                session.tailDeadlineNs = 0L
            }
            if (reason.isSilentAbort) {
                session.silentAbort = true
                session.terminalSent = true
                session.tailDeadlineNs = 0L
            }
            session.stopFlag = true
            needExternalCancel = reason.isSilentAbort || session.endReason == EndReason.NO_SPEECH_TIMEOUT
            session.queueChanged.signalAll()
        }
        if (reason.isSilentAbort) clearIfActive(session)
        if (needExternalCancel) {
            safeExecute(cancelExecutor) { releaseEngineSession(session, cancel = true, clear = false) }
        }
    }

    private fun runRecordingLoop(session: ActiveSession) {
        try {
            if (isStopped(session)) return
            val source = try {
                audioSourceFactory(session.testAudioPath)
            } catch (_: Throwable) {
                endSession(session, EndReason.AUDIO_ERROR)
                return
            }
            try {
                if (isStopped(session)) return
                try {
                    source.start(
                        onSilenced = { endSession(session, EndReason.AUDIO_SILENCED) },
                        isAborted = { isStopped(session) },
                    )
                } catch (t: Throwable) {
                    endSession(session, if (t is SecurityException) EndReason.AUDIO_PERMISSION_ERROR else EndReason.AUDIO_ERROR)
                    return
                }
                val becameReady = session.queueLock.withLock {
                    if (isStopped(session)) {
                        false
                    } else {
                        session.lastAudioAtMs = nowMs()
                        session.audioReady = true
                        session.queueChanged.signalAll()
                        true
                    }
                }
                if (!becameReady) return
                if (!isStopped(session)) session.callback.onReady(session.id)

                val buffer = ShortArray(KeytaoSpeechContract.CHUNK_SAMPLES)
                var totalSamples = 0L
                var sawNonZero = false
                while (shouldKeepReading(session)) {
                    val readCount = source.read(buffer)
                    if (isAborted(session)) break
                    when {
                        readCount > 0 -> {
                            val now = nowMs()
                            session.lastAudioAtMs = now
                            val accept = minOf(readCount.toLong(), KeytaoSpeechContract.MAX_SESSION_SAMPLES.toLong() - totalSamples).toInt()
                            if (accept > 0) {
                                if (!sawNonZero) {
                                    for (i in 0 until accept) if (buffer[i].toInt() != 0) { sawNonZero = true; break }
                                }
                                totalSamples += accept
                                enqueueAudioChunk(session, buffer, accept, now)
                                if (!sawNonZero && totalSamples >= KeytaoSpeechContract.SILENCED_ZERO_SAMPLES) {
                                    endSession(session, EndReason.AUDIO_SILENCED_ZEROS); break
                                }
                            }
                            if (totalSamples >= KeytaoSpeechContract.MAX_SESSION_SAMPLES.toLong()) {
                                endSession(session, EndReason.MAX_DURATION); break
                            }
                        }
                        readCount == 0 -> {
                            if (!session.stopFlag && nowMs() - session.lastAudioAtMs >= KeytaoSpeechContract.AUDIO_STALL_TIMEOUT_MS) {
                                endSession(session, EndReason.AUDIO_STALL); break
                            }
                            session.queueLock.withLock {
                                val waitNs = nextPollWaitNs(session)
                                if (waitNs > 0L) runCatching { session.queueChanged.awaitNanos(waitNs) }
                            }
                        }
                        readCount == SpeechAudioSource.EOF -> { endSession(session, EndReason.AUDIO_EOF); break }
                        else -> { endSession(session, EndReason.AUDIO_ERROR); break }
                    }
                }
            } catch (_: Throwable) {
                endSession(session, EndReason.AUDIO_ERROR)
            } finally {
                runCatching { source.stopAndRelease() }
            }
        } finally {
            session.queueLock.withLock {
                session.audioClosed = true
                session.queueChanged.signalAll()
            }
            releaseAudioSlot()
        }
    }

    private fun enqueueAudioChunk(session: ActiveSession, buffer: ShortArray, count: Int, now: Long) {
        val copy = buffer.copyOf(count)
        session.queueLock.withLock {
            if (isAborted(session)) return
            session.audioQueue.addLast(copy)
            session.queuedSamples += count
            session.totalSamplesQueued += count
            while (session.queuedSamples > KeytaoSpeechContract.MAX_PRELOAD_BUFFER_SAMPLES && session.audioQueue.isNotEmpty()) {
                session.queuedSamples -= session.audioQueue.removeFirst().size
            }
            session.queueChanged.signalAll()
        }
        if (!session.engineStarted && now - session.lastRmsEmitMs >= KeytaoSpeechContract.RMS_EMIT_MIN_INTERVAL_MS) {
            session.lastRmsEmitMs = now
            val rms = SpeechAudioSource.computeRms(copy, count)
            if (!isStopped(session) && !session.silentAbort) {
                session.callback.onRms(session.id, KeytaoSpeechContract.levelToRmsDb(rms))
            }
        }
    }

    private fun runSessionOnEngine(session: ActiveSession) {
        session.queueLock.withLock {
            while (!session.audioReady && !session.stopFlag && !session.audioClosed && !shutdownRequested) {
                runCatching { session.queueChanged.await() }
            }
            awaitTailAudioOrClosedLocked(session)
        }
        if (isAborted(session)) return
        if (session.stopFlag && !session.hasQueuedAudio()) { reportOnce(session, null); return }

        val handle = try {
            ensureModelOpenOnEngine(session.model)
        } catch (_: Throwable) {
            endSession(session, EndReason.MODEL_ERROR)
            reportOnce(session, null)
            return
        }
        session.queueLock.withLock { awaitTailAudioOrClosedLocked(session) }
        if (isAborted(session)) return
        if (session.stopFlag && !session.hasQueuedAudio()) { reportOnce(session, null); return }

        val listener = SpeechUpdateListener { fixed, open, level, heard, silenceMs ->
            onEngineUpdate(session, fixed, open, level, heard, silenceMs)
        }
        val started = synchronized(engineSessionLock) {
            if (isAborted(session)) false else runCatching {
                engine.start(handle, listener)
                engineActiveSession = session
                engineActiveHandle = handle
                engineSessionCancelled = false
                session.engineStarted = true
            }.isSuccess
        }
        if (!started) {
            if (!isAborted(session)) {
                endSession(session, EndReason.ENGINE_ERROR)
                reportOnce(session, null)
            }
            return
        }

        try {
            while (!isAborted(session)) {
                val chunk = session.queueLock.withLock {
                    while (session.audioQueue.isEmpty() && !session.audioClosed && !isAborted(session) && session.endReason?.skipsFinish != true) {
                        runCatching { session.queueChanged.await() }
                    }
                    if (isAborted(session) || session.endReason?.skipsFinish == true) null
                    else session.audioQueue.pollFirst()?.also { session.queuedSamples = (session.queuedSamples - it.size).coerceAtLeast(0) }
                } ?: break
                try {
                    engine.push(handle, chunk, chunk.size)
                } catch (_: Throwable) {
                    endSession(session, EndReason.ENGINE_ERROR)
                    break
                }
            }
            if (isAborted(session)) return

            val reason = session.queueLock.withLock { session.endReason ?: EndReason.AUDIO_EOF }
            if (reason.skipsFinish) {
                releaseEngineSession(session, cancel = true, clear = true)
                reportOnce(session, null)
                return
            }

            if (!isAborted(session)) {
                session.endOfSpeechSent = true
                session.callback.onEndOfSpeech(session.id)
            }
            val finalText = if (!isAborted(session)) runCatching { engine.finish(handle) }.getOrNull() else null
            releaseEngineSession(session, cancel = false, clear = true)
            if (!isAborted(session)) reportOnce(session, finalText)
        } finally {
            releaseEngineSession(session, cancel = true, clear = true)
        }
    }

    private fun ensureModelOpenOnEngine(model: SpeechModelSpec): Long {
        if (openHandle != 0L && loadedModel == model) return openHandle
        closeOpenHandleOnEngine()
        val opened = engine.open(model.path)
        check(opened != 0L) { "NativeSpeech.open returned null handle" }
        openHandle = opened
        loadedModel = model
        return opened
    }

    private fun closeOpenHandleOnEngine() {
        val h = openHandle
        openHandle = 0L
        loadedModel = null
        if (h != 0L) runCatching { engine.close(h) }
    }

    private fun releaseEngineSession(session: ActiveSession?, cancel: Boolean, clear: Boolean) {
        synchronized(engineSessionLock) {
            if (session != null && engineActiveSession !== session) return
            if (cancel && engineActiveHandle != 0L && !engineSessionCancelled) {
                engineSessionCancelled = true
                runCatching { engine.cancel(engineActiveHandle) }
            }
            if (clear) {
                engineActiveSession = null
                engineActiveHandle = 0L
                engineSessionCancelled = false
            }
        }
    }

    private fun onEngineUpdate(
        session: ActiveSession,
        fixed: String,
        open: String,
        level: Float,
        heard: Boolean,
        silenceMs: Int,
    ) {
        if (isAborted(session) || session.endOfSpeechSent || !isCurrentSession(session)) return
        val now = nowMs()
        if (now - session.lastRmsEmitMs >= KeytaoSpeechContract.RMS_EMIT_MIN_INTERVAL_MS) {
            session.lastRmsEmitMs = now
            session.callback.onRms(session.id, KeytaoSpeechContract.levelToRmsDb(level))
        }
        if (heard && !session.heardSent) {
            session.heardSent = true
            session.callback.onBeginningOfSpeech(session.id)
        }
        val combined = KeytaoSpeechContract.combinePartialText(fixed, open)
        if (combined.isNotEmpty()) session.lastRecognizedText = combined
        if ((fixed != session.lastFixed || open != session.lastOpen) && combined.isNotEmpty()) {
            session.lastFixed = fixed
            session.lastOpen = open
            session.callback.onPartial(session.id, fixed, open)
        }
        if (heard && silenceMs >= KeytaoSpeechContract.SPEECH_PAUSE_END_MS) {
            endSession(session, EndReason.SPEECH_PAUSE)
        } else if (!heard && silenceMs >= KeytaoSpeechContract.NO_SPEECH_END_MS) {
            endSession(session, EndReason.NO_SPEECH_TIMEOUT)
        }
    }

    private fun reportOnce(session: ActiveSession, finalText: String?) {
        val reason = session.queueLock.withLock {
            if (session.terminalSent || isAborted(session)) return
            session.terminalSent = true
            session.endReason ?: EndReason.AUDIO_EOF
        }
        clearIfActive(session)
        when (reason) {
            EndReason.AUDIO_PERMISSION_ERROR -> {
                session.callback.onError(session.id, SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS); return
            }
            EndReason.NO_SPEECH_TIMEOUT -> {
                session.callback.onError(session.id, SpeechRecognizer.ERROR_SPEECH_TIMEOUT); return
            }
            EndReason.AUDIO_SILENCED_ZEROS -> {
                session.callback.onError(session.id, SpeechRecognizer.ERROR_AUDIO); return
            }
            else -> Unit
        }
        val delivered = finalText?.takeIf { it.isNotEmpty() } ?: session.lastRecognizedText.takeIf { it.isNotEmpty() }
        if (delivered != null) {
            session.callback.onResult(session.id, delivered)
        } else {
            val code = when (reason) {
                EndReason.AUDIO_ERROR, EndReason.AUDIO_SILENCED, EndReason.AUDIO_STALL -> SpeechRecognizer.ERROR_AUDIO
                EndReason.MODEL_ERROR, EndReason.ENGINE_ERROR -> SpeechRecognizer.ERROR_CLIENT
                else -> SpeechRecognizer.ERROR_NO_MATCH
            }
            session.callback.onError(session.id, code)
        }
    }

    private fun awaitTailAudioOrClosedLocked(session: ActiveSession) {
        while (session.audioReady && session.stopFlag && !session.audioClosed && !session.hasQueuedAudioLocked() && !isAborted(session)) {
            runCatching { session.queueChanged.await() }
        }
    }

    private fun shouldKeepReading(session: ActiveSession): Boolean {
        if (isAborted(session)) return false
        if (!session.stopFlag) return true
        val deadline = session.tailDeadlineNs
        return deadline != 0L && System.nanoTime() < deadline
    }

    private fun nextPollWaitNs(session: ActiveSession): Long {
        if (isAborted(session)) return 0L
        val pollNs = TimeUnit.MILLISECONDS.toNanos(pollPauseMs)
        if (!session.stopFlag) return pollNs
        val deadline = session.tailDeadlineNs
        return if (deadline == 0L) 0L else minOf(pollNs, (deadline - System.nanoTime()).coerceAtLeast(0L))
    }

    private fun abortSubmittedAudio(session: ActiveSession) {
        endSession(session, EndReason.CANCELLED)
        session.queueLock.withLock {
            session.audioClosed = true
            session.queueChanged.signalAll()
        }
        releaseAudioSlot()
    }

    private fun isAborted(session: ActiveSession): Boolean = session.silentAbort || shutdownRequested
    private fun isStopped(session: ActiveSession): Boolean = session.stopFlag || shutdownRequested
    private fun safeExecute(executor: ExecutorService, task: () -> Unit): Boolean =
        try { executor.execute(task); true } catch (_: RejectedExecutionException) { false }
    private fun findActive(sessionId: Long): ActiveSession? = synchronized(stateLock) { activeSession?.takeIf { it.id == sessionId } }
    private fun isCurrentSession(session: ActiveSession): Boolean = synchronized(stateLock) { activeSession === session }
    private fun clearIfActive(session: ActiveSession) = synchronized(stateLock) { if (activeSession === session) activeSession = null }
    private fun releaseAudioSlot() = synchronized(stateLock) { activeAudioCount = (activeAudioCount - 1).coerceAtLeast(0) }
}
