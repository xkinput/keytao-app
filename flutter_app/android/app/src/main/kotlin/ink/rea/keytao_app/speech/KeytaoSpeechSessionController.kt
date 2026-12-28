package ink.rea.keytao_app.speech

import android.speech.SpeechRecognizer
import java.util.ArrayDeque
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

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
 * Orchestrates audio capture, pre-load buffering, model lifecycle, and streaming SenseVoice
 * recognition inside the `:speech` process.
 *
 * All public methods return immediately and never run audio or native inference on the caller thread.
 */
internal class KeytaoSpeechSessionController(
    private val engine: SpeechEngine,
    private val audioSourceFactory: (testAudioPath: String?) -> SpeechAudioSource,
    private val nowMs: () -> Long,
    private val onRecordingThreadStart: () -> Unit = {},
    private val engineExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "KeyTao-Speech-Engine").apply { isDaemon = true }
    },
    private val cancelExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "KeyTao-Speech-Cancel").apply { isDaemon = true }
    },
    private val watchdogExecutor: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "KeyTao-Speech-Watchdog").apply { isDaemon = true }
    },
) {
    private enum class AudioFeedState { BUFFERING, DRAINING, STREAMING }
    private enum class EndReason {
        USER_STOP,
        SPEECH_PAUSE,
        NO_SPEECH_TIMEOUT,
        MAX_DURATION,
        AUDIO_ERROR,
        AUDIO_SILENCED,
        AUDIO_STALL,
        AUDIO_EOF,
    }

    private class ActiveSession(
        val id: Long,
        val model: SpeechModelSpec,
        val testAudioPath: String?,
        val callback: SpeechServiceCallback,
    ) {
        val lock = Any()
        var feedState = AudioFeedState.BUFFERING
        val pendingAudio = ArrayDeque<ShortArray>()
        var pendingSamples = 0

        @Volatile
        var nativeHandle: Long = 0L

        @Volatile
        var audioSource: SpeechAudioSource? = null

        @Volatile
        var recordThread: Thread? = null

        @Volatile
        var watchdogFuture: ScheduledFuture<*>? = null

        @Volatile
        var lastAudioAtMs: Long = 0L

        @Volatile
        var lastRmsEmitMs: Long = 0L

        @Volatile
        var heardSent: Boolean = false

        @Volatile
        var lastFixed: String = ""

        @Volatile
        var lastOpen: String = ""

        @Volatile
        var lastRecognizedText: String = ""

        @Volatile
        var endOfSpeechSent: Boolean = false

        val stopRequested = AtomicBoolean(false)
        val finishScheduled = AtomicBoolean(false)
        val cancelled = AtomicBoolean(false)
        val terminalSent = AtomicBoolean(false)
        val audioFinished = AtomicBoolean(false)
    }

    private val stateLock = Any()
    private var activeSession: ActiveSession? = null
    private val shutdownRequested = AtomicBoolean(false)

    // Owned exclusively by engineExecutor (except read for fast cancel).
    private val currentHandle = AtomicLong(0L)
    private var loadedModel: SpeechModelSpec? = null
    private var sessionActiveOnEngine = false

    val isIdle: Boolean
        get() = synchronized(stateLock) { activeSession == null }

    fun start(
        sessionId: Long,
        model: SpeechModelSpec,
        callback: SpeechServiceCallback,
        testAudioPath: String? = null,
    ) {
        if (shutdownRequested.get() || sessionId <= 0L) return
        if (model.path.isBlank()) {
            callback.onError(sessionId, SpeechRecognizer.ERROR_CLIENT)
            return
        }

        val previous: ActiveSession?
        val session = ActiveSession(sessionId, model, testAudioPath, callback)
        synchronized(stateLock) {
            previous = activeSession
            activeSession = session
        }
        previous?.let { abortSessionAsync(it) }

        // Start recording on its own audio-priority thread BEFORE loading the model,
        // buffering up to 30 s so the user's opening words are never lost on cold start.
        val recordThread = Thread(
            {
                onRecordingThreadStart()
                runRecordingLoop(session)
            },
            "KeyTao-Speech-Audio-$sessionId",
        ).apply { isDaemon = true }
        session.recordThread = recordThread
        recordThread.start()

        // Open/reuse the model and attach the streaming session on the engine thread.
        engineExecutor.execute {
            prepareAndStartEngine(session)
        }
    }

    fun stop(sessionId: Long) {
        val session = synchronized(stateLock) {
            activeSession?.takeIf { it.id == sessionId }
        } ?: return
        requestFinish(session, EndReason.USER_STOP)
    }

    fun cancel(sessionId: Long) {
        val session = synchronized(stateLock) {
            activeSession?.takeIf { it.id == sessionId }?.also { activeSession = null }
        } ?: return
        abortSessionAsync(session)
    }

    fun cancelActive() {
        val session = synchronized(stateLock) {
            activeSession?.also { activeSession = null }
        } ?: return
        abortSessionAsync(session)
    }

    fun shutdown() {
        if (!shutdownRequested.compareAndSet(false, true)) return
        val session = synchronized(stateLock) {
            activeSession?.also { activeSession = null }
        }
        if (session != null) {
            session.cancelled.set(true)
            session.stopRequested.set(true)
            stopAudioAndWatchdog(session)
        }
        val handle = currentHandle.get()
        if (handle != 0L) {
            runCatching { engine.cancel(handle) }
        }
        engineExecutor.execute {
            val h = currentHandle.getAndSet(0L)
            loadedModel = null
            sessionActiveOnEngine = false
            if (h != 0L) {
                runCatching { engine.close(h) }
            }
        }
        watchdogExecutor.shutdownNow()
        cancelExecutor.shutdown()
        engineExecutor.shutdown()
    }

    private fun abortSessionAsync(session: ActiveSession) {
        session.cancelled.set(true)
        session.stopRequested.set(true)
        session.terminalSent.set(true)
        stopAudioAndWatchdog(session)
        val handle = session.nativeHandle.takeIf { it != 0L } ?: currentHandle.get()
        if (handle != 0L) {
            cancelExecutor.execute {
                runCatching { engine.cancel(handle) }
            }
        }
    }

    private fun stopAudioAndWatchdog(session: ActiveSession) {
        session.watchdogFuture?.cancel(false)
        session.watchdogFuture = null
        session.audioSource?.stopAndRelease()
        session.recordThread?.interrupt()
    }

    private fun runRecordingLoop(session: ActiveSession) {
        val source = try {
            audioSourceFactory(session.testAudioPath)
        } catch (_: Throwable) {
            if (!session.cancelled.get()) {
                failOrDeliverFromAudioStartError(session)
            }
            return
        }
        session.audioSource = source

        if (session.cancelled.get() || shutdownRequested.get()) {
            source.stopAndRelease()
            return
        }

        try {
            source.start(onSilenced = {
                if (!session.cancelled.get()) {
                    requestFinish(session, EndReason.AUDIO_SILENCED)
                }
            })
        } catch (t: Throwable) {
            source.stopAndRelease()
            if (!session.cancelled.get()) {
                val code = if (t is SecurityException) {
                    SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS
                } else {
                    SpeechRecognizer.ERROR_AUDIO
                }
                deliverTerminalError(session, code)
            }
            return
        }

        if (session.cancelled.get() || shutdownRequested.get()) {
            source.stopAndRelease()
            return
        }

        session.lastAudioAtMs = nowMs()
        session.callback.onReady(session.id)

        // Watchdog catches stalled/blocked AudioRecord reads (no data for 1 s).
        session.watchdogFuture = watchdogExecutor.scheduleAtFixedRate(
            {
                if (session.cancelled.get() || session.stopRequested.get() || session.audioFinished.get()) {
                    return@scheduleAtFixedRate
                }
                if (nowMs() - session.lastAudioAtMs >= KeytaoSpeechContract.AUDIO_STALL_TIMEOUT_MS) {
                    requestFinish(session, EndReason.AUDIO_STALL)
                }
            },
            KeytaoSpeechContract.AUDIO_STALL_CHECK_INTERVAL_MS,
            KeytaoSpeechContract.AUDIO_STALL_CHECK_INTERVAL_MS,
            TimeUnit.MILLISECONDS,
        )

        val buffer = ShortArray(KeytaoSpeechContract.CHUNK_SAMPLES)
        var totalSamples = 0L
        var endReason: EndReason? = null

        try {
            while (!session.cancelled.get() && !session.stopRequested.get() && !shutdownRequested.get()) {
                val readCount = source.read(buffer)
                if (session.cancelled.get() || session.stopRequested.get() || shutdownRequested.get()) {
                    break
                }
                when {
                    readCount > 0 -> {
                        val now = nowMs()
                        session.lastAudioAtMs = now
                        val remaining = KeytaoSpeechContract.MAX_SESSION_SAMPLES.toLong() - totalSamples
                        val acceptCount = minOf(readCount.toLong(), remaining).toInt()
                        if (acceptCount > 0) {
                            totalSamples += acceptCount
                            handleAudioChunk(session, buffer, acceptCount, now)
                        }
                        if (totalSamples >= KeytaoSpeechContract.MAX_SESSION_SAMPLES.toLong()) {
                            endReason = EndReason.MAX_DURATION
                            break
                        }
                    }
                    readCount == 0 -> {
                        if (nowMs() - session.lastAudioAtMs >= KeytaoSpeechContract.AUDIO_STALL_TIMEOUT_MS) {
                            endReason = EndReason.AUDIO_STALL
                            break
                        }
                    }
                    readCount == SpeechAudioSource.EOF -> {
                        endReason = EndReason.AUDIO_EOF
                        break
                    }
                    else -> {
                        endReason = EndReason.AUDIO_ERROR
                        break
                    }
                }
            }
        } catch (_: Throwable) {
            if (!session.cancelled.get() && !session.stopRequested.get()) {
                endReason = EndReason.AUDIO_ERROR
            }
        } finally {
            session.audioFinished.set(true)
            session.watchdogFuture?.cancel(false)
            session.watchdogFuture = null
            source.stopAndRelease()
        }

        if (endReason != null && !session.cancelled.get()) {
            requestFinish(session, endReason)
        }
    }

    private fun handleAudioChunk(session: ActiveSession, buffer: ShortArray, count: Int, now: Long) {
        val directHandle: Long = synchronized(session.lock) {
            if (session.feedState == AudioFeedState.STREAMING) {
                session.nativeHandle
            } else {
                val copy = buffer.copyOf(count)
                session.pendingAudio.addLast(copy)
                session.pendingSamples += count
                while (session.pendingSamples > KeytaoSpeechContract.MAX_PRELOAD_BUFFER_SAMPLES &&
                    session.pendingAudio.isNotEmpty()
                ) {
                    session.pendingSamples -= session.pendingAudio.removeFirst().size
                }
                0L
            }
        }
        if (directHandle != 0L) {
            if (!session.cancelled.get()) {
                engine.push(directHandle, buffer, count)
            }
        } else {
            // While the model is loading, emit live RMS so the waveform animates immediately.
            if (now - session.lastRmsEmitMs >= KeytaoSpeechContract.RMS_EMIT_MIN_INTERVAL_MS) {
                session.lastRmsEmitMs = now
                val rms = SpeechAudioSource.computeRms(buffer, count)
                if (!session.cancelled.get() && !session.terminalSent.get()) {
                    session.callback.onRms(session.id, KeytaoSpeechContract.levelToRmsDb(rms))
                }
            }
        }
    }

    private fun prepareAndStartEngine(session: ActiveSession) {
        if (session.cancelled.get() || shutdownRequested.get()) return

        // If a previous session left the handle busy, cancel it cleanly before reusing or reopening.
        val existingHandle = currentHandle.get()
        if (existingHandle != 0L && sessionActiveOnEngine) {
            runCatching { engine.cancel(existingHandle) }
            sessionActiveOnEngine = false
        }

        val handle = try {
            ensureModelOpen(session.model)
        } catch (_: Throwable) {
            stopAudioAndWatchdog(session)
            if (!session.cancelled.get()) {
                deliverTerminalError(session, SpeechRecognizer.ERROR_CLIENT)
            }
            return
        }

        if (session.cancelled.get() || shutdownRequested.get()) return

        val listener = SpeechUpdateListener { fixed, open, level, heard, silenceMs ->
            onEngineUpdate(session, fixed, open, level, heard, silenceMs)
        }

        try {
            engine.start(handle, listener)
            sessionActiveOnEngine = true
            session.nativeHandle = handle
        } catch (_: Throwable) {
            stopAudioAndWatchdog(session)
            if (!session.cancelled.get()) {
                deliverTerminalError(session, SpeechRecognizer.ERROR_CLIENT)
            }
            return
        }

        // Transition BUFFERING -> DRAINING -> STREAMING without losing or reordering chunks.
        drainBufferedAudio(session, handle, transitionToStreaming = true)
    }

    private fun ensureModelOpen(model: SpeechModelSpec): Long {
        val existing = currentHandle.get()
        if (existing != 0L && loadedModel == model) {
            return existing
        }
        if (existing != 0L) {
            currentHandle.set(0L)
            loadedModel = null
            runCatching { engine.close(existing) }
        }
        val opened = engine.open(model.path)
        check(opened != 0L) { "NativeSpeech.open returned null handle" }
        currentHandle.set(opened)
        loadedModel = model
        return opened
    }

    private fun drainBufferedAudio(session: ActiveSession, handle: Long, transitionToStreaming: Boolean) {
        synchronized(session.lock) {
            if (session.feedState == AudioFeedState.BUFFERING) {
                session.feedState = AudioFeedState.DRAINING
            }
        }
        while (!session.cancelled.get() && !shutdownRequested.get()) {
            val nextChunk: ShortArray? = synchronized(session.lock) {
                val chunk = session.pendingAudio.pollFirst()
                if (chunk != null) {
                    session.pendingSamples = (session.pendingSamples - chunk.size).coerceAtLeast(0)
                    chunk
                } else {
                    if (transitionToStreaming) {
                        session.feedState = AudioFeedState.STREAMING
                    }
                    null
                }
            }
            if (nextChunk == null) break
            engine.push(handle, nextChunk, nextChunk.size)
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
        if (session.cancelled.get() || session.terminalSent.get() || session.endOfSpeechSent || shutdownRequested.get()) return
        if (!isCurrentSession(session)) return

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
        if (combined.isNotEmpty()) {
            session.lastRecognizedText = combined
        }
        if ((fixed != session.lastFixed || open != session.lastOpen) && combined.isNotEmpty()) {
            session.lastFixed = fixed
            session.lastOpen = open
            session.callback.onPartial(session.id, fixed, open)
        }

        if (heard && silenceMs >= KeytaoSpeechContract.SPEECH_PAUSE_END_MS) {
            requestFinish(session, EndReason.SPEECH_PAUSE)
        } else if (!heard && silenceMs >= KeytaoSpeechContract.NO_SPEECH_END_MS) {
            requestFinish(session, EndReason.NO_SPEECH_TIMEOUT)
        }
    }

    private fun requestFinish(session: ActiveSession, reason: EndReason) {
        if (session.cancelled.get() || shutdownRequested.get()) return
        if (!session.finishScheduled.compareAndSet(false, true)) return
        session.stopRequested.set(true)
        stopAudioAndWatchdog(session)

        engineExecutor.execute {
            completeSessionOnEngine(session, reason)
        }
    }

    private fun completeSessionOnEngine(session: ActiveSession, reason: EndReason) {
        if (session.cancelled.get() || session.terminalSent.get() || shutdownRequested.get()) {
            clearIfActive(session)
            return
        }

        val handle = session.nativeHandle
        if (reason == EndReason.NO_SPEECH_TIMEOUT) {
            if (handle != 0L && sessionActiveOnEngine) {
                runCatching { engine.cancel(handle) }
                sessionActiveOnEngine = false
            }
            deliverTerminalError(session, SpeechRecognizer.ERROR_SPEECH_TIMEOUT)
            return
        }

        if (!session.terminalSent.get()) {
            session.endOfSpeechSent = true
            session.callback.onEndOfSpeech(session.id)
        }

        var finalText: String? = null
        if (handle != 0L && sessionActiveOnEngine) {
            drainBufferedAudio(session, handle, transitionToStreaming = false)
            if (!session.cancelled.get() && !shutdownRequested.get()) {
                finalText = runCatching { engine.finish(handle) }.getOrNull()
                sessionActiveOnEngine = false
            }
        }

        if (session.cancelled.get() || shutdownRequested.get()) {
            clearIfActive(session)
            return
        }

        val delivered = finalText?.takeIf { it.isNotEmpty() }
            ?: session.lastRecognizedText.takeIf { it.isNotEmpty() }

        if (delivered != null) {
            deliverTerminalResult(session, delivered)
        } else {
            val errorCode = when (reason) {
                EndReason.AUDIO_ERROR,
                EndReason.AUDIO_SILENCED,
                EndReason.AUDIO_STALL,
                -> SpeechRecognizer.ERROR_AUDIO
                else -> SpeechRecognizer.ERROR_NO_MATCH
            }
            deliverTerminalError(session, errorCode)
        }
    }

    private fun failOrDeliverFromAudioStartError(session: ActiveSession) {
        deliverTerminalError(session, SpeechRecognizer.ERROR_AUDIO)
    }

    private fun deliverTerminalResult(session: ActiveSession, text: String) {
        if (!session.terminalSent.compareAndSet(false, true)) return
        clearIfActive(session)
        if (!session.cancelled.get()) {
            session.callback.onResult(session.id, text)
        }
    }

    private fun deliverTerminalError(session: ActiveSession, errorCode: Int) {
        if (!session.terminalSent.compareAndSet(false, true)) return
        clearIfActive(session)
        if (!session.cancelled.get()) {
            val fallback = session.lastRecognizedText.takeIf {
                it.isNotEmpty() && errorCode != SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS
            }
            if (fallback != null) {
                session.callback.onResult(session.id, fallback)
            } else {
                session.callback.onError(session.id, errorCode)
            }
        }
    }

    private fun isCurrentSession(session: ActiveSession): Boolean = synchronized(stateLock) {
        activeSession === session
    }

    private fun clearIfActive(session: ActiveSession) {
        synchronized(stateLock) {
            if (activeSession === session) {
                activeSession = null
            }
        }
    }
}
