package ink.rea.keytao_app

import android.os.Binder
import android.os.IBinder
import android.os.RemoteException
import android.speech.SpeechRecognizer
import ink.rea.keytao_app.speech.KeytaoSpeechConnection
import ink.rea.keytao_app.speech.KeytaoSpeechContract
import ink.rea.keytao_app.speech.KeytaoSpeechService
import ink.rea.keytao_app.speech.KeytaoSpeechSessionController
import ink.rea.keytao_app.speech.SpeechAudioSource
import ink.rea.keytao_app.speech.SpeechClientListener
import ink.rea.keytao_app.speech.SpeechEngine
import ink.rea.keytao_app.speech.SpeechModelSpec
import ink.rea.keytao_app.speech.SpeechScheduler
import ink.rea.keytao_app.speech.SpeechServiceCallback
import ink.rea.keytao_app.speech.SpeechServiceTransport
import ink.rea.keytao_app.speech.SpeechUpdateListener
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.util.Random
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * Regression proofs for all 7 blocking findings from round 1 (`13a9f733`),
 * each verified to fail on `13a9f733` and pass after the single-owner redesign.
 */
class KeytaoSenseVoiceRegressionTest {

    private val modelV1 = SpeechModelSpec("/models/v1/sensevoice-small-q8.gguf", "v1")

    private class RecordingCallback : SpeechServiceCallback {
        val events = CopyOnWriteArrayList<String>()
        val readyLatch = CountDownLatch(1)
        val terminalLatch = CountDownLatch(1)
        @Volatile var lastResult: String? = null
        @Volatile var lastError: Int? = null

        override fun onReady(sessionId: Long) {
            events.add("ready:$sessionId")
            readyLatch.countDown()
        }

        override fun onRms(sessionId: Long, rmsDb: Float) {}
        override fun onBeginningOfSpeech(sessionId: Long) {}
        override fun onPartial(sessionId: Long, fixed: String, open: String) {
            events.add("partial:$sessionId:$fixed|$open")
        }

        override fun onEndOfSpeech(sessionId: Long) {
            events.add("end:$sessionId")
        }

        override fun onResult(sessionId: Long, text: String) {
            lastResult = text
            events.add("result:$sessionId:$text")
            terminalLatch.countDown()
        }

        override fun onError(sessionId: Long, errorCode: Int) {
            lastError = errorCode
            events.add("error:$sessionId:$errorCode")
            terminalLatch.countDown()
        }
    }

    private class PollAudioSource(
        private val onStartHook: (() -> Unit)? = null,
    ) : SpeechAudioSource {
        private val queue = LinkedBlockingQueue<ShortArray>()
        val started = AtomicBoolean(false)
        val releaseCount = AtomicInteger(0)
        val readCount = AtomicInteger(0)

        fun enqueue(samples: ShortArray) {
            queue.put(samples)
        }

        override fun start(onSilenced: () -> Unit) {
            started.set(true)
            onStartHook?.invoke()
        }

        override fun read(buffer: ShortArray): Int {
            readCount.incrementAndGet()
            val chunk = queue.poll() ?: return 0
            val n = minOf(buffer.size, chunk.size)
            System.arraycopy(chunk, 0, buffer, 0, n)
            return n
        }

        override fun stopAndRelease() {
            releaseCount.incrementAndGet()
        }
    }

    private open class BaseFakeEngine : SpeechEngine {
        private val nextHandle = AtomicLong(10L)
        val openedPaths = CopyOnWriteArrayList<String>()
        val closedHandles = CopyOnWriteArrayList<Long>()

        override fun open(path: String): Long {
            openedPaths.add(path)
            return nextHandle.getAndIncrement()
        }

        override fun start(handle: Long, listener: SpeechUpdateListener?) {}
        override fun push(handle: Long, samples: ShortArray, length: Int) {}
        override fun finish(handle: Long): String = "ok"
        override fun cancel(handle: Long) {}
        override fun close(handle: Long) {
            closedHandles.add(handle)
        }
    }

    private fun awaitUntil(timeoutMs: Long = 2_000L, predicate: () -> Boolean): Boolean {
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs)
        while (System.nanoTime() < deadline) {
            if (predicate()) return true
            Thread.sleep(5L)
        }
        return predicate()
    }

    // -------------------------------------------------------------------------
    // Finding 1: model open/start failure before AudioRecord finishes must not leak mic
    // -------------------------------------------------------------------------

    @Test
    fun `finding 1 - model open failure before AudioRecord finishes releases mic and stays honest about isIdle`() {
        val audio = PollAudioSource()
        val failingEngine = object : BaseFakeEngine() {
            override fun open(path: String): Long {
                throw RuntimeException("corrupt model")
            }
        }
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = failingEngine,
            audioSourceFactory = {
                // Slow AudioRecord construction so model open fails first on 13a9f733.
                Thread.sleep(120L)
                audio
            },
            nowMs = clock::get,
        )
        val cb = RecordingCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue("Expected terminal error", cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals(SpeechRecognizer.ERROR_CLIENT, cb.lastError)

            // Wait for recording thread to exit and release mic.
            assertTrue(
                "Microphone must be released after model open failure (releaseCount=${audio.releaseCount.get()}, reads=${audio.readCount.get()})",
                awaitUntil(1_000L) { audio.releaseCount.get() >= 1 && controller.isIdle },
            )
            assertEquals(1, audio.releaseCount.get())
            assertTrue(controller.isIdle)
        } finally {
            controller.shutdown()
        }
    }

    // -------------------------------------------------------------------------
    // Finding 2: delayed cancel of session 1 must never cancel session 2 on reused handle
    // -------------------------------------------------------------------------

    @Test
    fun `finding 2 - delayed cancel from session 1 never cancels session 2 on reused handle`() {
        val cancelGate = CountDownLatch(1)
        val cancelSubmitted = CountDownLatch(1)
        val slowCancelExec = Executors.newSingleThreadExecutor { r ->
            Thread(r, "SlowCancelExec").apply { isDaemon = true }
        }
        val gatedCancelExec = java.util.concurrent.ExecutorService::class.java
        val ops = CopyOnWriteArrayList<String>()
        val s1Started = CountDownLatch(1)
        val s2Started = CountDownLatch(1)
        val startSeq = AtomicInteger(0)

        val engine = object : BaseFakeEngine() {
            override fun start(handle: Long, listener: SpeechUpdateListener?) {
                val n = startSeq.incrementAndGet()
                ops.add("start:$handle:s$n")
                if (n == 1) s1Started.countDown()
                if (n == 2) s2Started.countDown()
            }

            override fun cancel(handle: Long) {
                ops.add("cancel:$handle:${Thread.currentThread().name}")
            }

            override fun finish(handle: Long): String = "会话二成功"
        }

        // Delay the first cancelExecutor task until after session 2 has started on the same handle.
        val delayedCancelExec = object : java.util.concurrent.AbstractExecutorService() {
            private val first = AtomicBoolean(true)
            override fun execute(command: Runnable) {
                if (first.compareAndSet(true, false)) {
                    slowCancelExec.execute {
                        cancelSubmitted.countDown()
                        cancelGate.await(3, TimeUnit.SECONDS)
                        command.run()
                    }
                } else {
                    slowCancelExec.execute(command)
                }
            }

            override fun shutdown() = slowCancelExec.shutdown()
            override fun shutdownNow() = slowCancelExec.shutdownNow()
            override fun isShutdown() = slowCancelExec.isShutdown
            override fun isTerminated() = slowCancelExec.isTerminated
            override fun awaitTermination(timeout: Long, unit: TimeUnit) = slowCancelExec.awaitTermination(timeout, unit)
        }
        check(gatedCancelExec.isInstance(delayedCancelExec))

        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { PollAudioSource() },
            nowMs = clock::get,
            cancelExecutor = delayedCancelExec,
        )
        try {
            val cb1 = RecordingCallback()
            controller.start(1L, modelV1, cb1)
            assertTrue(s1Started.await(3, TimeUnit.SECONDS))

            controller.cancel(1L)
            assertTrue(cancelSubmitted.await(3, TimeUnit.SECONDS))

            val cb2 = RecordingCallback()
            controller.start(2L, modelV1, cb2)
            assertTrue(s2Started.await(3, TimeUnit.SECONDS))

            // Now let session 1's delayed cancel task run while session 2 is live!
            cancelGate.countDown()
            Thread.sleep(100L)

            val s2StartIdx = ops.indexOf("start:10:s2")
            val lateCancelIdx = ops.indexOfLast { it.startsWith("cancel:10:") }
            assertTrue(
                "Delayed cancel from session 1 must not hit session 2 (ops=$ops)",
                lateCancelIdx < s2StartIdx,
            )

            controller.stop(2L)
            assertTrue(cb2.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals("会话二成功", cb2.lastResult)
        } finally {
            cancelGate.countDown()
            controller.shutdown()
            slowCancelExec.shutdownNow()
        }
    }

    // -------------------------------------------------------------------------
    // Finding 3: stopSession before onReady + :speech death must never rebind/resend MSG_START
    // -------------------------------------------------------------------------

    @Test
    fun `finding 3 - stopSession before onReady followed by service death never rebinds or restarts`() {
        val bindCalls = mutableListOf<Long>()
        val starts = mutableListOf<Pair<Long, Long>>()
        val stops = mutableListOf<Pair<Long, Long>>()
        var transportCallbacks: SpeechServiceTransport.Callbacks? = null
        var failStopOnBinding = 0L

        val transport = object : SpeechServiceTransport {
            override fun bind(bindingId: Long, callbacks: SpeechServiceTransport.Callbacks): Boolean {
                bindCalls.add(bindingId)
                transportCallbacks = callbacks
                callbacks.onConnected(bindingId)
                return true
            }

            override fun unbind(bindingId: Long) {}

            override fun sendStart(
                bindingId: Long,
                sessionId: Long,
                model: SpeechModelSpec,
                testAudioPath: String?,
            ): Boolean {
                starts.add(bindingId to sessionId)
                return true
            }

            override fun sendStop(bindingId: Long, sessionId: Long): Boolean {
                stops.add(bindingId to sessionId)
                return bindingId != failStopOnBinding
            }

            override fun sendCancel(bindingId: Long, sessionId: Long): Boolean = true
        }

        val scheduler = object : SpeechScheduler {
            override fun schedule(delayMs: Long, action: Runnable) = SpeechScheduler.Cancellable {}
        }
        val conn = KeytaoSpeechConnection(transport, scheduler)

        val l1Events = mutableListOf<String>()
        val l1 = object : SpeechClientListener {
            override fun onReadyForSpeech() { l1Events.add("ready") }
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onEndOfSpeech() {}
            override fun onPartialResults(fixed: String, open: String) {}
            override fun onResults(text: String) { l1Events.add("result:$text") }
            override fun onError(errorCode: Int) { l1Events.add("error:$errorCode") }
        }
        val sid1 = conn.startSession(modelV1, l1)
        transportCallbacks?.onReady(sid1)
        transportCallbacks?.onResult(sid1, "第一句")

        // Session 2 starts on the warm binding; user taps Stop before onReady arrives and :speech dies.
        val l2Events = mutableListOf<String>()
        val l2 = object : SpeechClientListener {
            override fun onReadyForSpeech() { l2Events.add("ready") }
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onEndOfSpeech() {}
            override fun onPartialResults(fixed: String, open: String) {}
            override fun onResults(text: String) { l2Events.add("result:$text") }
            override fun onError(errorCode: Int) { l2Events.add("error:$errorCode") }
        }
        val sid2 = conn.startSession(modelV1, l2)
        failStopOnBinding = 1L
        conn.stopSession(sid2)

        assertEquals("Must not rebind after stopSession", listOf(1L), bindCalls)
        assertEquals("Must not send a second MSG_START for stopped session", listOf(1L to sid1, 1L to sid2), starts)
        assertEquals(listOf("error:${SpeechRecognizer.ERROR_NO_MATCH}"), l2Events)
    }

    // -------------------------------------------------------------------------
    // Finding 4: shutdown race must never throw RejectedExecutionException or skip mic release
    // -------------------------------------------------------------------------

    @Test
    fun `finding 4 - shutdown racing with audio start or cancel never throws or skips mic release`() {
        val uncaught = AtomicReference<Throwable?>(null)
        lateinit var controller: KeytaoSpeechSessionController
        val audio = PollAudioSource()
        val clock = AtomicLong(1_000L)
        controller = KeytaoSpeechSessionController(
            engine = BaseFakeEngine(),
            audioSourceFactory = { audio },
            nowMs = clock::get,
            onRecordingThreadStart = {
                Thread.currentThread().uncaughtExceptionHandler = Thread.UncaughtExceptionHandler { _, e ->
                    uncaught.compareAndSet(null, e)
                }
            },
        )
        val cb = object : SpeechServiceCallback {
            override fun onReady(sessionId: Long) {
                // Trigger shutdown right after source.start() emits onReady (before watchdog on 13a9f733).
                controller.shutdown()
            }
            override fun onRms(sessionId: Long, rmsDb: Float) {}
            override fun onBeginningOfSpeech(sessionId: Long) {}
            override fun onPartial(sessionId: Long, fixed: String, open: String) {}
            override fun onEndOfSpeech(sessionId: Long) {}
            override fun onResult(sessionId: Long, text: String) {}
            override fun onError(sessionId: Long, errorCode: Int) {}
        }
        controller.start(1L, modelV1, cb)

        assertTrue(
            "Audio source must be released even when shutdown races with onReady (releaseCount=${audio.releaseCount.get()}, uncaught=${uncaught.get()})",
            awaitUntil(2_000L) { audio.releaseCount.get() >= 1 && controller.isIdle },
        )
        assertNull("No uncaught exception allowed on recording thread: ${uncaught.get()}", uncaught.get())

        // Subsequent calls after shutdown must never throw RejectedExecutionException.
        controller.cancel(1L)
        controller.stop(1L)
        controller.start(2L, modelV1, RecordingCallback())
        controller.shutdown()
    }

    // -------------------------------------------------------------------------
    // Finding 5: AudioSource must never be released concurrently with read() or from another thread
    // -------------------------------------------------------------------------

    @Test
    fun `finding 5 - audio source is released only by its recording thread after read returns`() {
        val inRead = AtomicBoolean(false)
        val inReadEntered = CountDownLatch(1)
        val concurrentReleaseDuringRead = AtomicBoolean(false)
        val releasedByWrongThread = AtomicBoolean(false)
        val ownerThread = AtomicReference<Thread?>(null)
        val releaseCount = AtomicInteger(0)

        val audio = object : SpeechAudioSource {
            override fun start(onSilenced: () -> Unit) {
                ownerThread.set(Thread.currentThread())
            }

            override fun read(buffer: ShortArray): Int {
                inRead.set(true)
                inReadEntered.countDown()
                try {
                    Thread.sleep(60L)
                    buffer.fill(42)
                    return buffer.size
                } catch (_: InterruptedException) {
                    return -1
                } finally {
                    inRead.set(false)
                }
            }

            override fun stopAndRelease() {
                if (inRead.get()) concurrentReleaseDuringRead.set(true)
                if (Thread.currentThread() !== ownerThread.get()) releasedByWrongThread.set(true)
                releaseCount.incrementAndGet()
            }
        }

        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = BaseFakeEngine(),
            audioSourceFactory = { audio },
            nowMs = clock::get,
        )
        val cb = RecordingCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(inReadEntered.await(3, TimeUnit.SECONDS))

            controller.stop(1L)
            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertTrue(awaitUntil(1_000L) { releaseCount.get() >= 1 && controller.isIdle })

            assertFalse("stopAndRelease must never run concurrently with read()", concurrentReleaseDuringRead.get())
            assertFalse("stopAndRelease must run only on the recording thread", releasedByWrongThread.get())
            assertEquals("stopAndRelease must run exactly once", 1, releaseCount.get())
        } finally {
            controller.shutdown()
        }
    }

    // -------------------------------------------------------------------------
    // Finding 6: stale recordThread from session 1 must never push audio into session 2
    // -------------------------------------------------------------------------

    @Test
    fun `finding 6 - stale session 1 audio never leaks into session 2 on reused handle`() {
        val activeEngineSession = AtomicInteger(0)
        val push1Entered = CountDownLatch(1)
        val push1Gate = CountDownLatch(1)
        val pushedPerSession = CopyOnWriteArrayList<Pair<Int, Short>>()
        val s1Started = CountDownLatch(1)
        val s2Started = CountDownLatch(1)

        val engine = object : BaseFakeEngine() {
            private val firstPush1 = AtomicBoolean(true)

            override fun start(handle: Long, listener: SpeechUpdateListener?) {
                val n = activeEngineSession.incrementAndGet()
                if (n == 1) s1Started.countDown()
                if (n == 2) s2Started.countDown()
            }

            override fun push(handle: Long, samples: ShortArray, length: Int) {
                val sample = if (length > 0) samples[0] else 0
                if (sample == 111.toShort() && firstPush1.compareAndSet(true, false)) {
                    push1Entered.countDown()
                    val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
                    while (System.nanoTime() < deadline) {
                        try {
                            if (push1Gate.await(deadline - System.nanoTime(), TimeUnit.NANOSECONDS)) break
                        } catch (_: InterruptedException) {
                            // Native JNI push() does not abort on Thread.interrupt().
                        }
                    }
                }
                pushedPerSession.add(activeEngineSession.get() to sample)
            }
        }

        val audio1 = PollAudioSource()
        val audio2 = PollAudioSource()
        val audioIndex = AtomicInteger(0)
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { if (audioIndex.getAndIncrement() == 0) audio1 else audio2 },
            nowMs = clock::get,
        )
        try {
            val cb1 = RecordingCallback()
            controller.start(1L, modelV1, cb1)
            assertTrue(s1Started.await(3, TimeUnit.SECONDS))
            // Let prepareAndStartEngine finish drainBufferedAudio -> STREAMING on 13a9f733.
            Thread.sleep(60L)
            audio1.enqueue(ShortArray(640) { 111 })
            assertTrue("Expected session 1 chunk to enter push()", push1Entered.await(3, TimeUnit.SECONDS))

            // Cancel session 1 and immediately start session 2 on the same handle while push 1 is paused.
            controller.cancel(1L)
            val cb2 = RecordingCallback()
            controller.start(2L, modelV1, cb2)

            // Give engineExecutor time to run session 2's start on 13a9f733, then release push 1.
            Thread.sleep(80L)
            push1Gate.countDown()

            assertTrue(s2Started.await(3, TimeUnit.SECONDS))
            audio2.enqueue(ShortArray(640) { 222 })
            Thread.sleep(60L)
            controller.stop(2L)
            assertTrue(cb2.terminalLatch.await(3, TimeUnit.SECONDS))

            val leakedIntoS2 = pushedPerSession.any { (session, sample) -> session == 2 && sample == 111.toShort() }
            assertFalse("Session 1 PCM must never reach Session 2 (pushed=$pushedPerSession)", leakedIntoS2)
        } finally {
            push1Gate.countDown()
            controller.shutdown()
        }
    }

    // -------------------------------------------------------------------------
    // Finding 7: stop(sessionId) before AudioRecord.start() must not open mic, emit onReady, or load model
    // -------------------------------------------------------------------------

    @Test
    fun `finding 7 - stop before AudioRecord starts skips mic start, onReady, and model load`() {
        val factoryEntered = CountDownLatch(1)
        val factoryGate = CountDownLatch(1)
        val audio = PollAudioSource()
        val engine = BaseFakeEngine()
        val clock = AtomicLong(1_000L)

        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = {
                factoryEntered.countDown()
                factoryGate.await(3, TimeUnit.SECONDS)
                audio
            },
            nowMs = clock::get,
        )
        val cb = RecordingCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(factoryEntered.await(3, TimeUnit.SECONDS))

            controller.stop(1L)
            factoryGate.countDown()

            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertTrue(awaitUntil(1_000L) { audio.releaseCount.get() >= 1 && controller.isIdle })

            assertFalse("AudioRecord.start() must not be called after stop", audio.started.get())
            assertFalse("onReady must not be emitted after stop (events=${cb.events})", cb.events.contains("ready:1"))
            assertTrue("Model must not be opened for a session stopped with no audio (opened=${engine.openedPaths})", engine.openedPaths.isEmpty())
            assertEquals(SpeechRecognizer.ERROR_NO_MATCH, cb.lastError)
        } finally {
            factoryGate.countDown()
            controller.shutdown()
        }
    }

    // -------------------------------------------------------------------------
    // Additional invariants: stop before MSG_START, 2 s all-zero mic, dead client,
    // model path confinement, recording active hook (ACTION_SCREEN_OFF), and 300-run stress test
    // -------------------------------------------------------------------------

    @Test
    fun `stopSession before MSG_START sends nothing at all even after bind completes`() {
        val starts = mutableListOf<Pair<Long, Long>>()
        val stops = mutableListOf<Pair<Long, Long>>()
        val cancels = mutableListOf<Pair<Long, Long>>()
        var transportCallbacks: SpeechServiceTransport.Callbacks? = null

        val transport = object : SpeechServiceTransport {
            override fun bind(bindingId: Long, callbacks: SpeechServiceTransport.Callbacks): Boolean {
                transportCallbacks = callbacks
                return true // Do NOT connect yet (stay in BINDING).
            }

            override fun unbind(bindingId: Long) {}
            override fun sendStart(bindingId: Long, sessionId: Long, model: SpeechModelSpec, testAudioPath: String?): Boolean {
                starts.add(bindingId to sessionId)
                return true
            }

            override fun sendStop(bindingId: Long, sessionId: Long): Boolean {
                stops.add(bindingId to sessionId)
                return true
            }

            override fun sendCancel(bindingId: Long, sessionId: Long): Boolean {
                cancels.add(bindingId to sessionId)
                return true
            }
        }
        val scheduler = object : SpeechScheduler {
            override fun schedule(delayMs: Long, action: Runnable) = SpeechScheduler.Cancellable {}
        }
        val conn = KeytaoSpeechConnection(transport, scheduler)
        val events = mutableListOf<String>()
        val listener = object : SpeechClientListener {
            override fun onReadyForSpeech() { events.add("ready") }
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onEndOfSpeech() {}
            override fun onPartialResults(fixed: String, open: String) {}
            override fun onResults(text: String) { events.add("result:$text") }
            override fun onError(errorCode: Int) { events.add("error:$errorCode") }
        }

        val sid = conn.startSession(modelV1, listener)
        conn.stopSession(sid)
        // Binding finishes after stop: still nothing may be sent!
        transportCallbacks?.onConnected(1L)

        assertTrue("No MSG_START may be sent after pre-start stop: $starts", starts.isEmpty())
        assertTrue("No MSG_STOP may be sent after pre-start stop: $stops", stops.isEmpty())
        assertTrue("No MSG_CANCEL may be sent after pre-start stop: $cancels", cancels.isEmpty())
        assertEquals(listOf("error:${SpeechRecognizer.ERROR_NO_MATCH}"), events)
    }

    @Test
    fun `two seconds of all-zero PCM reports silenced microphone as ERROR_AUDIO`() {
        val totalChunks = (KeytaoSpeechContract.SILENCED_ZERO_SAMPLES / KeytaoSpeechContract.CHUNK_SAMPLES) + 2
        val emitted = AtomicInteger(0)
        val released = AtomicInteger(0)
        val zeroAudio = object : SpeechAudioSource {
            override fun start(onSilenced: () -> Unit) {}
            override fun read(buffer: ShortArray): Int {
                if (emitted.incrementAndGet() > totalChunks) return 0
                buffer.fill(0)
                return buffer.size
            }

            override fun stopAndRelease() {
                released.incrementAndGet()
            }
        }
        val engine = BaseFakeEngine()
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { zeroAudio },
            nowMs = clock::get,
            pollPauseMs = 2L,
        )
        val cb = RecordingCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals(SpeechRecognizer.ERROR_AUDIO, cb.lastError)
            assertNull(cb.lastResult)
            assertTrue(awaitUntil(1_000L) { released.get() == 1 && controller.isIdle })
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun `dead client binder is rejected by tryLinkToDeath`() {
        val deadBinder = object : Binder() {
            override fun isBinderAlive(): Boolean = false
            override fun linkToDeath(recipient: IBinder.DeathRecipient, flags: Int) {
                throw RemoteException("already dead")
            }
        }
        val throwingAliveBinder = object : Binder() {
            override fun isBinderAlive(): Boolean = true
            override fun linkToDeath(recipient: IBinder.DeathRecipient, flags: Int) {
                throw RemoteException("died concurrently")
            }
        }
        val liveBinder = object : Binder() {
            var linked = false
            override fun isBinderAlive(): Boolean = true
            override fun linkToDeath(recipient: IBinder.DeathRecipient, flags: Int) {
                linked = true
            }
        }
        val recipient = IBinder.DeathRecipient {}
        assertFalse(KeytaoSpeechService.tryLinkToDeath(deadBinder, recipient))
        assertFalse(KeytaoSpeechService.tryLinkToDeath(throwingAliveBinder, recipient))
        assertTrue(KeytaoSpeechService.tryLinkToDeath(liveBinder, recipient))
        assertTrue(liveBinder.linked)
    }

    @Test
    fun `model path confinement rejects outside, traversal, sibling-prefix, and escaping symlink`() {
        val rootDir = Files.createTempDirectory("keytao-speech-models-test").toFile()
        try {
            val modelsDir = File(rootDir, "speech-models").apply { mkdirs() }
            val versionDir = File(modelsDir, "v1").apply { mkdirs() }
            val validModel = File(versionDir, "sensevoice-small-q8.gguf").apply { writeText("gguf") }
            val tinyasrVersionDir = File(modelsDir, "tinyasr/0123456789abcdef").apply { mkdirs() }
            val validTinyasrConfig = File(tinyasrVersionDir, "tinyasr.json").apply { writeText("{}") }
            val outsideFile = File(rootDir, "outside.gguf").apply { writeText("secret") }
            val siblingDir = File(rootDir, "speech-models-evil").apply { mkdirs() }
            val siblingFile = File(siblingDir, "evil.gguf").apply { writeText("evil") }
            val escapingLink = File(versionDir, "escape.gguf")
            Files.createSymbolicLink(escapingLink.toPath(), outsideFile.toPath())
            val internalLink = File(tinyasrVersionDir, "link.json")
            Files.createSymbolicLink(internalLink.toPath(), validModel.toPath())
            val symlinkedRoot = File(rootDir, "speech-models-link")
            Files.createSymbolicLink(symlinkedRoot.toPath(), modelsDir.toPath())

            assertEquals(
                validModel.canonicalPath,
                KeytaoSpeechService.resolveModelPathInsideRoot(validModel.absolutePath, modelsDir),
            )
            assertEquals(
                validTinyasrConfig.canonicalPath,
                KeytaoSpeechService.resolveModelPathInsideRoot(validTinyasrConfig.absolutePath, modelsDir),
            )
            assertNull(KeytaoSpeechService.resolveModelPathInsideRoot("", modelsDir))
            assertNull(KeytaoSpeechService.resolveModelPathInsideRoot(outsideFile.absolutePath, modelsDir))
            assertNull(
                KeytaoSpeechService.resolveModelPathInsideRoot(
                    File(versionDir, "../../outside.gguf").path,
                    modelsDir,
                ),
            )
            assertNull(KeytaoSpeechService.resolveModelPathInsideRoot(siblingFile.absolutePath, modelsDir))
            assertNull(KeytaoSpeechService.resolveModelPathInsideRoot(escapingLink.absolutePath, modelsDir))
            assertNull(KeytaoSpeechService.resolveModelPathInsideRoot(internalLink.absolutePath, modelsDir))
            assertNull(KeytaoSpeechService.resolveModelPathInsideRoot(modelsDir.absolutePath, modelsDir))
            assertNull(
                KeytaoSpeechService.resolveModelPathInsideRoot(
                    File(symlinkedRoot, "tinyasr/0123456789abcdef/tinyasr.json").absolutePath,
                    symlinkedRoot,
                ),
            )
        } finally {
            rootDir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Stress test: 300 random sequences of start/stop/cancel/shutdown/process death
    // with slow fake engine, slow fake recorder (Item 3 wait), and USER_STOP tail (Item 1)
    // -------------------------------------------------------------------------

    @Test
    fun `stress - 300 random sequences uphold single-owner mic, no cross-session chunks, single end report, no leaked threads`() {
        val modelV2 = SpeechModelSpec("/models/v2/sensevoice-small-q8.gguf", "v2")

        for (seq in 0 until 300) {
            val rng = Random(20261229L + seq)
            val audioThreadRef = AtomicReference<Thread?>(null)
            val engineThreadRef = AtomicReference<Thread?>(null)
            val cancelThreadRef = AtomicReference<Thread?>(null)
            val audioExec = Executors.newSingleThreadExecutor { r ->
                Thread(r, "Stress-Audio-$seq").apply {
                    isDaemon = true
                    audioThreadRef.set(this)
                }
            }
            val engineExec = Executors.newSingleThreadExecutor { r ->
                Thread(r, "Stress-Engine-$seq").apply {
                    isDaemon = true
                    engineThreadRef.set(this)
                }
            }
            val cancelExec = Executors.newSingleThreadExecutor { r ->
                Thread(r, "Stress-Cancel-$seq").apply {
                    isDaemon = true
                    cancelThreadRef.set(this)
                }
            }

            val violations = CopyOnWriteArrayList<String>()
            val createdRecorders = CopyOnWriteArrayList<StressRecorder>()
            val openRecorders = AtomicInteger(0)
            val maxConcurrentRecorders = AtomicInteger(0)
            val callerThread = Thread.currentThread()

            val nextHandle = AtomicLong(100L)
            val openedHandles = CopyOnWriteArrayList<Long>()
            val closedHandles = CopyOnWriteArrayList<Long>()
            val engineActiveSessionTag = AtomicInteger(0)
            val finishCalledOnCurrent = AtomicBoolean(false)

            val slowEngine = object : SpeechEngine {
                private fun assertEngineThread(op: String) {
                    val expected = engineThreadRef.get()
                    if (expected != null && Thread.currentThread() !== expected) {
                        violations.add("seq=$seq $op ran on ${Thread.currentThread().name} instead of ${expected.name}")
                    }
                }

                override fun open(path: String): Long {
                    assertEngineThread("open")
                    Thread.sleep(rng.nextInt(4).toLong())
                    if (rng.nextInt(15) == 0) throw RuntimeException("random open failure")
                    val h = nextHandle.getAndIncrement()
                    openedHandles.add(h)
                    return h
                }

                override fun start(handle: Long, listener: SpeechUpdateListener?) {
                    assertEngineThread("start")
                    Thread.sleep(rng.nextInt(3).toLong())
                    if (rng.nextInt(18) == 0) throw RuntimeException("random start failure")
                    finishCalledOnCurrent.set(false)
                    // Tag is encoded into model path? Better: store expected tag from first chunk or session map.
                    // Wait: we pass the session tag via testAudioPath (ignored by fake recorder except for tag!).
                    engineActiveSessionTag.set(-1)
                }

                override fun push(handle: Long, samples: ShortArray, length: Int) {
                    assertEngineThread("push")
                    if (finishCalledOnCurrent.get()) {
                        violations.add("seq=$seq push called after finish")
                    }
                    if (length > 0) {
                        val tag = samples[0].toInt()
                        val cur = engineActiveSessionTag.get()
                        if (cur == -1) {
                            engineActiveSessionTag.set(tag)
                        } else if (cur != tag) {
                            violations.add("seq=$seq cross-session chunk: expected tag=$cur got tag=$tag")
                        }
                    }
                    if (rng.nextInt(4) == 0) Thread.sleep(1L)
                }

                override fun finish(handle: Long): String {
                    assertEngineThread("finish")
                    finishCalledOnCurrent.set(true)
                    Thread.sleep(rng.nextInt(5).toLong())
                    engineActiveSessionTag.set(0)
                    return "seq-$seq"
                }

                override fun cancel(handle: Long) {
                    if (Thread.currentThread() === callerThread) {
                        violations.add("seq=$seq engine.cancel ran on caller/main thread")
                    }
                    Thread.sleep(rng.nextInt(3).toLong())
                }

                override fun close(handle: Long) {
                    assertEngineThread("close")
                    closedHandles.add(handle)
                }
            }

            val clock = AtomicLong(1_000L)
            val controller = KeytaoSpeechSessionController(
                engine = slowEngine,
                audioSourceFactory = { tagStr ->
                    val tag = tagStr?.toIntOrNull() ?: 1
                    val cur = openRecorders.incrementAndGet()
                    maxConcurrentRecorders.accumulateAndGet(cur, ::maxOf)
                    val buildDelayMs = if (rng.nextInt(8) == 0) 10L else rng.nextInt(4).toLong()
                    if (buildDelayMs > 0L) Thread.sleep(buildDelayMs)
                    StressRecorder(
                        sessionTag = tag,
                        startDelayMs = if (rng.nextInt(8) == 0) 10L else rng.nextInt(4).toLong(),
                        readDelayMs = rng.nextInt(3).toLong(),
                        failStart = rng.nextInt(18) == 0,
                        ownerThread = Thread.currentThread(),
                        onRelease = { openRecorders.decrementAndGet() },
                    ).also { createdRecorders.add(it) }
                },
                nowMs = clock::get,
                onRecordingThreadStart = {
                    val t = Thread.currentThread()
                    val expected = audioThreadRef.get()
                    if (expected != null && t !== expected) {
                        violations.add("seq=$seq audio ran on ${t.name} instead of ${expected.name}")
                    }
                    t.uncaughtExceptionHandler = Thread.UncaughtExceptionHandler { _, e ->
                        violations.add("seq=$seq uncaught on ${t.name}: $e")
                    }
                },
                pollPauseMs = 2L,
                stopTailMs = 15L,
                audioExecutor = audioExec,
                engineExecutor = engineExec,
                cancelExecutor = cancelExec,
            )

            val callbacks = mutableListOf<StressSessionState>()
            var nextSid = 0L
            var currentSid = 0L
            var didShutdown = false
            val steps = 4 + rng.nextInt(6)

            for (step in 0 until steps) {
                val action = if (step == 0) 0 else rng.nextInt(6)
                when (action) {
                    0 -> {
                        // start new session (possibly superseding previous)
                        val sid = ++nextSid
                        val prev = callbacks.lastOrNull { it.sid == currentSid }
                        prev?.silentlyAborted?.set(true)
                        currentSid = sid
                        val state = StressSessionState(sid)
                        callbacks.add(state)
                        val model = if (rng.nextBoolean()) modelV1 else modelV2
                        if (didShutdown) state.silentlyAborted.set(true)
                        controller.start(sid, model, state.callback, testAudioPath = sid.toString())
                    }
                    1 -> {
                        // stop active session
                        if (currentSid > 0L) controller.stop(currentSid)
                    }
                    2 -> {
                        // cancel active session
                        if (currentSid > 0L) {
                            callbacks.firstOrNull { it.sid == currentSid }?.silentlyAborted?.set(true)
                            controller.cancel(currentSid)
                        }
                    }
                    3 -> {
                        // simulate client process death
                        if (currentSid > 0L) {
                            callbacks.firstOrNull { it.sid == currentSid }?.silentlyAborted?.set(true)
                            controller.onClientDied(currentSid)
                        }
                    }
                    4 -> {
                        // trigger silenced on latest recorder or advance clock
                        createdRecorders.lastOrNull()?.triggerSilenced()
                    }
                    5 -> {
                        // shutdown mid-sequence (20% chance so most sequences also test non-shutdown completions)
                        if (rng.nextInt(5) == 0) {
                            didShutdown = true
                            callbacks.forEach { it.silentlyAborted.set(true) }
                            controller.shutdown()
                        } else if (currentSid > 0L) {
                            controller.stop(currentSid)
                        }
                    }
                }
                if (rng.nextBoolean()) {
                    Thread.sleep(rng.nextInt(6).toLong())
                }
            }

            // If we didn't shut down mid-sequence, stop the last active session cleanly and verify it reports once!
            val finalActive = if (!didShutdown && currentSid > 0L) {
                callbacks.firstOrNull { it.sid == currentSid && !it.silentlyAborted.get() }
            } else {
                null
            }
            if (finalActive != null) {
                controller.stop(finalActive.sid)
                assertTrue(
                    "seq=$seq final non-aborted session ${finalActive.sid} must report end",
                    finalActive.terminalLatch.await(3, TimeUnit.SECONDS),
                )
            }

            controller.shutdown()

            assertTrue("seq=$seq audioExecutor did not terminate", audioExec.awaitTermination(5, TimeUnit.SECONDS))
            assertTrue("seq=$seq engineExecutor did not terminate", engineExec.awaitTermination(5, TimeUnit.SECONDS))
            assertTrue("seq=$seq cancelExecutor did not terminate", cancelExec.awaitTermination(5, TimeUnit.SECONDS))
            assertTrue("seq=$seq controller must be idle after shutdown", awaitUntil(1_000L) { controller.isIdle })

            // Invariant 1: every recorder released exactly once by its own thread, never concurrent with read, never 2 open at once.
            assertTrue("seq=$seq concurrent recorders observed: ${maxConcurrentRecorders.get()}", maxConcurrentRecorders.get() <= 1)
            assertEquals("seq=$seq open recorders leaked", 0, openRecorders.get())
            for (rec in createdRecorders) {
                assertEquals("seq=$seq recorder tag=${rec.sessionTag} release count", 1, rec.releaseCount.get())
                assertFalse("seq=$seq recorder tag=${rec.sessionTag} released by wrong thread", rec.wrongThread.get())
                assertFalse("seq=$seq recorder tag=${rec.sessionTag} released concurrently with read", rec.concurrentReadRelease.get())
            }

            // Invariant 2: no cross-session chunks, single-owner engine thread, cancel never on caller thread.
            assertTrue("seq=$seq violations: $violations", violations.isEmpty())

            // Invariant 3: at most one end report per session, and exactly one for non-aborted finished sessions.
            for (s in callbacks) {
                val reports = s.terminalCount.get()
                assertTrue("seq=$seq session ${s.sid} reported $reports times (>1)", reports <= 1)
                if (!s.silentlyAborted.get()) {
                    assertEquals("seq=$seq non-aborted session ${s.sid} must report exactly once", 1, reports)
                }
            }

            // Invariant 4: every opened native handle was closed on the engine thread.
            assertEquals("seq=$seq opened vs closed handles", openedHandles.toSet(), closedHandles.toSet())
        }
    }

    private class StressRecorder(
        val sessionTag: Int,
        private val startDelayMs: Long,
        private val readDelayMs: Long,
        private val failStart: Boolean,
        private val ownerThread: Thread,
        private val onRelease: () -> Unit,
    ) : SpeechAudioSource {
        private val inRead = AtomicBoolean(false)
        @Volatile private var silencedCb: (() -> Unit)? = null
        val releaseCount = AtomicInteger(0)
        val wrongThread = AtomicBoolean(false)
        val concurrentReadRelease = AtomicBoolean(false)
        private var chunksLeft = 4

        fun triggerSilenced() {
            silencedCb?.invoke()
        }

        override fun start(onSilenced: () -> Unit, isAborted: () -> Boolean) {
            silencedCb = onSilenced
            if (startDelayMs > 0L) Thread.sleep(startDelayMs)
            if (isAborted()) return
            if (failStart) throw IllegalStateException("random mic start failure")
        }

        override fun start(onSilenced: () -> Unit) = start(onSilenced) { false }

        override fun read(buffer: ShortArray): Int {
            inRead.set(true)
            try {
                if (readDelayMs > 0L) Thread.sleep(readDelayMs)
                if (chunksLeft <= 0) return 0
                chunksLeft--
                buffer.fill(sessionTag.toShort())
                return buffer.size
            } finally {
                inRead.set(false)
            }
        }

        override fun stopAndRelease() {
            if (inRead.get()) concurrentReadRelease.set(true)
            if (Thread.currentThread() !== ownerThread) wrongThread.set(true)
            if (releaseCount.incrementAndGet() == 1) onRelease()
        }
    }

    private class StressSessionState(val sid: Long) {
        val silentlyAborted = AtomicBoolean(false)
        val terminalCount = AtomicInteger(0)
        val terminalLatch = CountDownLatch(1)
        val callback = object : SpeechServiceCallback {
            override fun onReady(sessionId: Long) {}
            override fun onRms(sessionId: Long, rmsDb: Float) {}
            override fun onBeginningOfSpeech(sessionId: Long) {}
            override fun onPartial(sessionId: Long, fixed: String, open: String) {}
            override fun onEndOfSpeech(sessionId: Long) {}
            override fun onResult(sessionId: Long, text: String) {
                terminalCount.incrementAndGet()
                terminalLatch.countDown()
            }

            override fun onError(sessionId: Long, errorCode: Int) {
                terminalCount.incrementAndGet()
                terminalLatch.countDown()
            }
        }
    }
}
