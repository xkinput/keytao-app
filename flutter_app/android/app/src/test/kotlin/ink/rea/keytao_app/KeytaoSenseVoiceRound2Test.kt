package ink.rea.keytao_app

import android.content.BroadcastReceiver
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
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Random
import java.util.concurrent.AbstractExecutorService
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.CyclicBarrier
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * Round-2 regression and proof tests for:
 * 1. Last-syllable 150 ms tail on USER_STOP and no-drop of read chunks.
 * 2. Single-owner screen-off rule (keyboard only, no receiver in KeytaoSpeechService)
 *    and pause-vs-cancel crossing race.
 * 3. Serialized single-thread audio executor (never two recorders open at once).
 * 4. Refused executor test (start/cancel racing against shutdown from other threads).
 */
class KeytaoSenseVoiceRound2Test {

    private val modelV1 = SpeechModelSpec("/models/v1/sensevoice-small-q8.gguf", "v1")

    private class RecordingCallback : SpeechServiceCallback {
        val events = CopyOnWriteArrayList<String>()
        val readyLatch = CountDownLatch(1)
        val endOfSpeechLatch = CountDownLatch(1)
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
            endOfSpeechLatch.countDown()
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

    /**
     * Real-time numbered-sample recorder producing 16 kHz PCM in 20 ms hardware frames (320 samples)
     * with unique 1-based sample numbers `1, 2, 3, ...`.
     */
    private class RealTimeNumberedAudioSource(
        private val readDelayMs: Long = 0L,
        private val releaseDelayMs: Long = 0L,
    ) : SpeechAudioSource {
        private var startNs = 0L
        private var readPosition = 0
        val releaseCount = AtomicInteger(0)
        val readAfterRelease = AtomicBoolean(false)
        @Volatile var releaseStartNs = 0L
        @Volatile var releaseEndNs = 0L

        fun capturedSamplesAt(nowNs: Long): Int {
            val started = startNs
            if (started == 0L || nowNs <= started) return 0
            val elapsedMs = TimeUnit.NANOSECONDS.toMillis(nowNs - started)
            val frames = (elapsedMs / 20L).toInt()
            return frames * 320
        }

        override fun start(onSilenced: () -> Unit) {
            startNs = System.nanoTime()
            readPosition = 0
        }

        override fun read(buffer: ShortArray): Int {
            if (releaseCount.get() > 0) {
                readAfterRelease.set(true)
                return -1
            }
            if (readDelayMs > 0L) Thread.sleep(readDelayMs)
            val available = capturedSamplesAt(System.nanoTime()) - readPosition
            if (available <= 0) return 0
            val count = minOf(buffer.size, available)
            for (i in 0 until count) {
                val sampleNumber = readPosition + i + 1
                buffer[i] = ((sampleNumber - 1) % 30_000 + 1).toShort()
            }
            readPosition += count
            return count
        }

        override fun stopAndRelease() {
            releaseStartNs = System.nanoTime()
            if (releaseDelayMs > 0L) Thread.sleep(releaseDelayMs)
            releaseCount.incrementAndGet()
            releaseEndNs = System.nanoTime()
        }
    }

    private class OrderedTrackingEngine(
        private val finishResult: String = "尾音完整",
    ) : SpeechEngine {
        private val nextHandle = AtomicLong(10L)
        private val lock = Any()
        private val samples = ArrayList<Short>()
        val openedPaths = CopyOnWriteArrayList<String>()
        val pushedAfterFinish = AtomicBoolean(false)
        @Volatile var finished = false
        @Volatile var sessionStartedLatch = CountDownLatch(1)
        @Volatile var activeListener: SpeechUpdateListener? = null
        @Volatile var finishGate: CountDownLatch? = null
        @Volatile var finishEnteredLatch: CountDownLatch? = null

        fun snapshot(): List<Short> = synchronized(lock) { samples.toList() }

        override fun open(path: String): Long {
            openedPaths.add(path)
            return nextHandle.getAndIncrement()
        }

        override fun start(handle: Long, listener: SpeechUpdateListener?) {
            activeListener = listener
            finished = false
            sessionStartedLatch.countDown()
        }

        override fun push(handle: Long, samples: ShortArray, length: Int) {
            synchronized(lock) {
                if (finished) pushedAfterFinish.set(true)
                for (i in 0 until length) {
                    this.samples.add(samples[i])
                }
            }
        }

        override fun finish(handle: Long): String {
            finished = true
            finishEnteredLatch?.countDown()
            finishGate?.await(3, TimeUnit.SECONDS)
            return finishResult
        }

        override fun cancel(handle: Long) {}
        override fun close(handle: Long) {}
    }

    private fun awaitUntil(timeoutMs: Long = 2_000L, predicate: () -> Boolean): Boolean {
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs)
        while (System.nanoTime() < deadline) {
            if (predicate()) return true
            Thread.sleep(2L)
        }
        return predicate()
    }

    // -------------------------------------------------------------------------
    // Item 1: 50-run random-press-time proof of 150 ms tail & zero sample loss
    // -------------------------------------------------------------------------

    @Test
    fun `item 1 - 50 random stop presses lose no sample before press, keep order, push none after finish, release within 200ms`() {
        val rng = Random(2026122901L)
        for (run in 0 until 50) {
            val readDelayMs = rng.nextInt(3).toLong()
            val releaseDelayMs = rng.nextInt(12).toLong()
            val audio = RealTimeNumberedAudioSource(
                readDelayMs = readDelayMs,
                releaseDelayMs = releaseDelayMs,
            )
            val engine = OrderedTrackingEngine(finishResult = "run-$run")
            val controller = KeytaoSpeechSessionController(
                engine = engine,
                audioSourceFactory = { audio },
                nowMs = { TimeUnit.NANOSECONDS.toMillis(System.nanoTime()) },
            )
            val cb = RecordingCallback()
            try {
                controller.start(run + 1L, modelV1, cb)
                assertTrue("run=$run ready", cb.readyLatch.await(3, TimeUnit.SECONDS))
                assertTrue("run=$run engine started", engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))

                val pressDelayMs = 25L + rng.nextInt(95).toLong()
                Thread.sleep(pressDelayMs)

                val pressNs = System.nanoTime()
                val expectedBeforePress = audio.capturedSamplesAt(pressNs)
                controller.stop(run + 1L)

                assertTrue("run=$run terminal", cb.terminalLatch.await(3, TimeUnit.SECONDS))
                assertTrue(
                    "run=$run released & idle",
                    awaitUntil(1_000L) { audio.releaseCount.get() == 1 && controller.isIdle },
                )

                val pushed = engine.snapshot()
                assertFalse("run=$run push called after finish", engine.pushedAfterFinish.get())
                assertFalse("run=$run read called after stopAndRelease", audio.readAfterRelease.get())
                assertTrue(
                    "run=$run missing samples before press: pushed=${pushed.size} expected>=$expectedBeforePress (pressDelayMs=$pressDelayMs)",
                    pushed.size >= expectedBeforePress,
                )
                for (i in pushed.indices) {
                    val expected = ((i % 30_000) + 1).toShort()
                    assertEquals("run=$run sample order mismatch at index $i", expected, pushed[i])
                }

                val releaseStartDelayMs = TimeUnit.NANOSECONDS.toMillis(audio.releaseStartNs - pressNs)
                val releaseEndDelayMs = TimeUnit.NANOSECONDS.toMillis(audio.releaseEndNs - pressNs)
                assertTrue(
                    "run=$run release started too early for 150ms tail: ${releaseStartDelayMs}ms",
                    releaseStartDelayMs >= 135L,
                )
                assertTrue(
                    "run=$run release exceeded 200ms + releaseDelayMs($releaseDelayMs): start=${releaseStartDelayMs}ms end=${releaseEndDelayMs}ms",
                    releaseStartDelayMs <= 200L && releaseEndDelayMs <= 200L + releaseDelayMs + 15L,
                )
                assertEquals("run-$run", cb.lastResult)
            } finally {
                controller.shutdown()
            }
        }
    }

    @Test
    fun `item 1 - cancel, shutdown, client death, and new session end the stop tail immediately`() {
        val modes = listOf("cancel", "shutdown", "client_died", "new_session")
        for (mode in modes) {
            val audio1 = RealTimeNumberedAudioSource()
            val audio2 = RealTimeNumberedAudioSource()
            val idx = AtomicInteger(0)
            val engine = OrderedTrackingEngine()
            val controller = KeytaoSpeechSessionController(
                engine = engine,
                audioSourceFactory = { if (idx.getAndIncrement() == 0) audio1 else audio2 },
                nowMs = { TimeUnit.NANOSECONDS.toMillis(System.nanoTime()) },
            )
            val cb1 = RecordingCallback()
            try {
                controller.start(1L, modelV1, cb1)
                assertTrue("$mode ready", cb1.readyLatch.await(3, TimeUnit.SECONDS))
                assertTrue("$mode engine started", engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))
                Thread.sleep(45L)

                controller.stop(1L)
                Thread.sleep(10L)
                val abortNs = System.nanoTime()
                when (mode) {
                    "cancel" -> controller.cancel(1L)
                    "shutdown" -> controller.shutdown()
                    "client_died" -> controller.onClientDied(1L)
                    "new_session" -> controller.start(2L, modelV1, RecordingCallback())
                }

                assertTrue(
                    "$mode must release recorder promptly",
                    awaitUntil(1_000L) { audio1.releaseCount.get() == 1 },
                )
                val elapsedAfterAbortMs = TimeUnit.NANOSECONDS.toMillis(audio1.releaseEndNs - abortNs)
                assertTrue(
                    "$mode must end tail immediately, took ${elapsedAfterAbortMs}ms",
                    elapsedAfterAbortMs < 80L,
                )
                assertNull("$mode aborted session must not deliver result", cb1.lastResult)
                assertNull("$mode aborted session must not deliver error", cb1.lastError)
            } finally {
                controller.shutdown()
            }
        }
    }

    @Test
    fun `item 1 - automatic pause end needs no tail but still pushes an already-read chunk before finish`() {
        val readEntered = CountDownLatch(1)
        val allowReadReturn = CountDownLatch(1)
        val readCount = AtomicInteger(0)
        val releaseCount = AtomicInteger(0)
        val releaseNs = AtomicLong(0L)

        val audio = object : SpeechAudioSource {
            override fun start(onSilenced: () -> Unit) {}
            override fun read(buffer: ShortArray): Int {
                return when (readCount.getAndIncrement()) {
                    0 -> {
                        buffer.fill(101)
                        buffer.size
                    }
                    1 -> {
                        readEntered.countDown()
                        allowReadReturn.await(3, TimeUnit.SECONDS)
                        buffer.fill(202)
                        buffer.size
                    }
                    else -> 0
                }
            }

            override fun stopAndRelease() {
                releaseNs.set(System.nanoTime())
                releaseCount.incrementAndGet()
            }
        }

        val engine = OrderedTrackingEngine(finishResult = "停顿保留已读块")
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = { TimeUnit.NANOSECONDS.toMillis(System.nanoTime()) },
        )
        val cb = RecordingCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))
            assertTrue("second read should be in flight", readEntered.await(3, TimeUnit.SECONDS))

            // 2 s speech pause fires while the second read() is in flight.
            val pauseNs = System.nanoTime()
            engine.activeListener?.onUpdate("已识别", "", 0.01f, true, KeytaoSpeechContract.SPEECH_PAUSE_END_MS)
            // Let the in-flight read() return its already-captured chunk (202).
            allowReadReturn.countDown()

            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertTrue(awaitUntil(1_000L) { releaseCount.get() == 1 && controller.isIdle })

            val pushed = engine.snapshot()
            assertFalse(engine.pushedAfterFinish.get())
            assertTrue("first chunk must be pushed", pushed.contains(101.toShort()))
            assertTrue("already-read second chunk must not be discarded on SPEECH_PAUSE (size=${pushed.size})", pushed.contains(202.toShort()))
            val releaseAfterPauseMs = TimeUnit.NANOSECONDS.toMillis(releaseNs.get() - pauseNs)
            assertTrue("SPEECH_PAUSE must not wait a 150ms tail, took ${releaseAfterPauseMs}ms", releaseAfterPauseMs < 80L)
            assertEquals("停顿保留已读块", cb.lastResult)
        } finally {
            allowReadReturn.countDown()
            controller.shutdown()
        }
    }

    // -------------------------------------------------------------------------
    // Item 2: Screen off owned only by keyboard; crossing pause-vs-cancel yields no text
    // -------------------------------------------------------------------------

    @Test
    fun `item 2 - KeytaoSpeechService has no screen-off BroadcastReceiver so two processes cannot disagree`() {
        val receiverFields = KeytaoSpeechService::class.java.declaredFields.filter { field ->
            BroadcastReceiver::class.java.isAssignableFrom(field.type) ||
                field.name.contains("screenOff", ignoreCase = true)
        }
        assertTrue(
            "KeytaoSpeechService must not listen for screen-off broadcasts: $receiverFields",
            receiverFields.isEmpty(),
        )
        val screenOffMethods = KeytaoSpeechService::class.java.declaredMethods.filter { method ->
            method.name.contains("ScreenOff", ignoreCase = true)
        }
        assertTrue(
            "KeytaoSpeechService must not keep screen-off helper methods: $screenOffMethods",
            screenOffMethods.isEmpty(),
        )
        val stopActiveMethods = KeytaoSpeechSessionController::class.java.declaredMethods.filter { method ->
            method.name == "stopActive"
        }
        assertTrue(
            "KeytaoSpeechSessionController.stopActive only served service screen-off and must be removed: $stopActiveMethods",
            stopActiveMethods.isEmpty(),
        )
    }

    @Test
    fun `item 2 - screen off cancels while recording, leaves transcribing alone, and crossing pause with cancel commits nothing`() {
        val cancels = mutableListOf<Pair<Long, Long>>()
        var transportCallbacks: SpeechServiceTransport.Callbacks? = null
        val transport = object : SpeechServiceTransport {
            override fun bind(bindingId: Long, callbacks: SpeechServiceTransport.Callbacks): Boolean {
                transportCallbacks = callbacks
                callbacks.onConnected(bindingId)
                return true
            }

            override fun unbind(bindingId: Long) {}
            override fun sendStart(bindingId: Long, sessionId: Long, model: SpeechModelSpec, testAudioPath: String?): Boolean = true
            override fun sendStop(bindingId: Long, sessionId: Long): Boolean = true
            override fun sendCancel(bindingId: Long, sessionId: Long): Boolean {
                cancels.add(bindingId to sessionId)
                return true
            }
        }
        val scheduler = object : SpeechScheduler {
            override fun schedule(delayMs: Long, action: Runnable) = SpeechScheduler.Cancellable {}
        }

        // Case A: service ends by pause and MSG_END_OF_SPEECH + MSG_RESULT cross keyboard screen-off cancel.
        val connA = KeytaoSpeechConnection(transport, scheduler)
        val voiceA = KeytaoVoiceInput()
        val fieldA = Any()
        val tokenA = voiceA.start(fieldA)
        val committedA = mutableListOf<String>()
        val sidA = connA.startSession(modelV1, object : SpeechClientListener {
            override fun onReadyForSpeech() {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onEndOfSpeech() {
                voiceA.runIfCurrent(tokenA) { voiceA.transcribe() }
            }
            override fun onPartialResults(fixed: String, open: String) {
                voiceA.partial(tokenA, fieldA, fixed, open)
            }
            override fun onResults(text: String) {
                voiceA.finish(tokenA, fieldA, text)?.let { committedA.add(it) }
            }
            override fun onError(errorCode: Int) {}
        })
        val cb = requireNotNull(transportCallbacks)
        cb.onReady(sidA)
        cb.onPartial(sidA, "半句话", "")
        assertEquals(KeytaoVoiceInput.State.RECORDING, voiceA.state)

        // Screen off while RECORDING -> keyboard cancels BEFORE in-flight pause end arrives.
        assertTrue(voiceA.cancel(fieldA))
        connA.cancelSession(sidA)
        assertEquals(KeytaoVoiceInput.State.IDLE, voiceA.state)
        assertEquals(listOf(1L to sidA), cancels)

        // In-flight MSG_END_OF_SPEECH and MSG_RESULT from service pause arrive after cancel.
        cb.onEndOfSpeech(sidA)
        cb.onResult(sidA, "息屏后绝不能写入")
        assertTrue("No text may be committed after crossing pause + cancel: $committedA", committedA.isEmpty())
        assertEquals(KeytaoVoiceInput.State.IDLE, voiceA.state)

        // Case B: screen off while TRANSCRIBING (after second press or pause) leaves dictation alone;
        // text goes into the same field if still active, otherwise dropped.
        val connB = KeytaoSpeechConnection(transport, scheduler)
        val voiceB = KeytaoVoiceInput()
        val fieldB = Any()
        var activeField: Any? = fieldB
        val tokenB = voiceB.start(fieldB)
        val committedB = mutableListOf<String>()
        val sidB = connB.startSession(modelV1, object : SpeechClientListener {
            override fun onReadyForSpeech() {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onEndOfSpeech() {
                voiceB.runIfCurrent(tokenB) { voiceB.transcribe() }
            }
            override fun onPartialResults(fixed: String, open: String) {}
            override fun onResults(text: String) {
                voiceB.finish(tokenB, activeField, text)?.let { committedB.add(it) }
            }
            override fun onError(errorCode: Int) {}
        })
        val cbB = requireNotNull(transportCallbacks)
        cbB.onReady(sidB)
        // Second press -> enters TRANSCRIBING.
        voiceB.transcribe()
        connB.stopSession(sidB)
        // Screen off now does NOT cancel because state == TRANSCRIBING.
        assertEquals(KeytaoVoiceInput.State.TRANSCRIBING, voiceB.state)
        cbB.onResult(sidB, "同一字段保留")
        assertEquals(listOf("同一字段保留"), committedB)

        // Same while TRANSCRIBING after pause, but field is no longer active -> dropped.
        val tokenC = voiceB.start(fieldB)
        val sidC = connB.startSession(modelV1, object : SpeechClientListener {
            override fun onReadyForSpeech() {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onEndOfSpeech() {
                voiceB.runIfCurrent(tokenC) { voiceB.transcribe() }
            }
            override fun onPartialResults(fixed: String, open: String) {}
            override fun onResults(text: String) {
                voiceB.finish(tokenC, activeField, text)?.let { committedB.add(it) }
            }
            override fun onError(errorCode: Int) {}
        })
        cbB.onReady(sidC)
        cbB.onEndOfSpeech(sidC)
        assertEquals(KeytaoVoiceInput.State.TRANSCRIBING, voiceB.state)
        activeField = Any() // Field changed / closed while screen off.
        cbB.onResult(sidC, "切换字段后丢弃")
        assertEquals(listOf("同一字段保留"), committedB)
    }

    @Test
    fun `item 2 - service controller drops pause result when cancel crosses engine finish`() {
        val audio = RealTimeNumberedAudioSource()
        val finishEntered = CountDownLatch(1)
        val finishGate = CountDownLatch(1)
        val engine = OrderedTrackingEngine(finishResult = "不应发出").apply {
            finishEnteredLatch = finishEntered
            this.finishGate = finishGate
        }
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = { TimeUnit.NANOSECONDS.toMillis(System.nanoTime()) },
        )
        val cb = RecordingCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))
            Thread.sleep(30L)

            // Service ends by 2 s pause and enters finish().
            engine.activeListener?.onUpdate("停顿", "", 0.01f, true, KeytaoSpeechContract.SPEECH_PAUSE_END_MS)
            assertTrue(finishEntered.await(3, TimeUnit.SECONDS))

            // Keyboard's screen-off cancel crosses while finish() is in flight.
            controller.cancel(1L)
            finishGate.countDown()
            Thread.sleep(50L)

            assertNull("No result may be emitted after cancel crosses pause finish", cb.lastResult)
            assertNull("No error may be emitted after cancel crosses pause finish", cb.lastError)
            assertTrue(awaitUntil(1_000L) { audio.releaseCount.get() == 1 && controller.isIdle })
        } finally {
            finishGate.countDown()
            controller.shutdown()
        }
    }

    // -------------------------------------------------------------------------
    // Item 3: Single-thread audio executor serializes recorders
    // -------------------------------------------------------------------------

    @Test
    fun `item 3 - new session waits for hung predecessor recorder to release and never opens two recorders at once`() {
        val openNow = AtomicInteger(0)
        val maxConcurrent = AtomicInteger(0)
        val s1FactoryEntered = CountDownLatch(1)
        val s1FactoryGate = CountDownLatch(1)
        val s1Released = AtomicBoolean(false)
        val s2OpenedAfterS1Released = AtomicBoolean(false)
        val created = AtomicInteger(0)

        val engine = OrderedTrackingEngine(finishResult = "二号会话")
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = {
                val n = created.incrementAndGet()
                val cur = openNow.incrementAndGet()
                maxConcurrent.accumulateAndGet(cur, ::maxOf)
                if (n == 1) {
                    s1FactoryEntered.countDown()
                    s1FactoryGate.await(3, TimeUnit.SECONDS)
                } else if (n == 2) {
                    s2OpenedAfterS1Released.set(s1Released.get())
                }
                object : SpeechAudioSource {
                    override fun start(onSilenced: () -> Unit) {}
                    override fun read(buffer: ShortArray): Int {
                        buffer.fill(n.toShort())
                        return buffer.size
                    }

                    override fun stopAndRelease() {
                        if (n == 1) s1Released.set(true)
                        openNow.decrementAndGet()
                    }
                }
            },
            nowMs = { TimeUnit.NANOSECONDS.toMillis(System.nanoTime()) },
        )
        try {
            val cb1 = RecordingCallback()
            controller.start(1L, modelV1, cb1)
            assertTrue(s1FactoryEntered.await(3, TimeUnit.SECONDS))

            // Start session 2 while session 1 is still hung in build()/startRecording().
            val cb2 = RecordingCallback()
            controller.start(2L, modelV1, cb2)
            Thread.sleep(60L)
            assertEquals("Recorder 2 must wait while recorder 1 is hung", 1, created.get())
            assertFalse("Controller cannot be idle while recorder 1 is hung", controller.isIdle)

            // Unblock session 1 -> releases recorder 1 -> only then opens recorder 2.
            s1FactoryGate.countDown()
            assertTrue(cb2.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue("Recorder 2 must open only after recorder 1 released", s2OpenedAfterS1Released.get())
            assertEquals("At most 1 recorder may exist at once", 1, maxConcurrent.get())

            controller.cancel(2L)
            assertTrue(awaitUntil(1_000L) { openNow.get() == 0 && controller.isIdle })
        } finally {
            s1FactoryGate.countDown()
            controller.shutdown()
        }
    }

    @Test
    fun `item 3 - session cancelled or stopped while waiting behind hung predecessor never opens microphone and keeps isIdle right`() {
        for (action in listOf("cancel", "stop")) {
            val s1FactoryEntered = CountDownLatch(1)
            val s1FactoryGate = CountDownLatch(1)
            val created = AtomicInteger(0)
            val s1Released = AtomicInteger(0)

            val engine = OrderedTrackingEngine()
            val controller = KeytaoSpeechSessionController(
                engine = engine,
                audioSourceFactory = {
                    val n = created.incrementAndGet()
                    if (n == 1) {
                        s1FactoryEntered.countDown()
                        s1FactoryGate.await(3, TimeUnit.SECONDS)
                    }
                    object : SpeechAudioSource {
                        override fun start(onSilenced: () -> Unit) {}
                        override fun read(buffer: ShortArray): Int = 0
                        override fun stopAndRelease() {
                            if (n == 1) s1Released.incrementAndGet()
                        }
                    }
                },
                nowMs = { TimeUnit.NANOSECONDS.toMillis(System.nanoTime()) },
            )
            try {
                controller.start(1L, modelV1, RecordingCallback())
                assertTrue("$action s1 hung", s1FactoryEntered.await(3, TimeUnit.SECONDS))

                val cb2 = RecordingCallback()
                controller.start(2L, modelV1, cb2)
                if (action == "cancel") {
                    controller.cancel(2L)
                } else {
                    controller.stop(2L)
                    assertTrue("$action stopped waiting session reports ERROR_NO_MATCH", cb2.terminalLatch.await(3, TimeUnit.SECONDS))
                    assertEquals(SpeechRecognizer.ERROR_NO_MATCH, cb2.lastError)
                    assertTrue("$action no model load", engine.openedPaths.isEmpty())
                }
                assertFalse("$action isIdle must stay false while s1 still holds mic", controller.isIdle)

                s1FactoryGate.countDown()
                assertTrue("$action settles to idle after s1 releases", awaitUntil(2_000L) { s1Released.get() == 1 && controller.isIdle })
                assertEquals("$action session 2 must never open microphone", 1, created.get())
            } finally {
                s1FactoryGate.countDown()
                controller.shutdown()
            }
        }
    }

    @Test
    fun `item 1 - 5-minute automatic end needs no tail and pushes the final read chunk before finish`() {
        val totalChunks = KeytaoSpeechContract.MAX_SESSION_SAMPLES / KeytaoSpeechContract.CHUNK_SAMPLES
        val sent = AtomicInteger(0)
        val releaseCount = AtomicInteger(0)
        val finalReadNs = AtomicLong(0L)
        val releaseNs = AtomicLong(0L)
        val pushedSamples = AtomicLong(0L)
        val lastMarkerPushed = AtomicBoolean(false)
        val pushedAfterFinish = AtomicBoolean(false)
        val finished = AtomicBoolean(false)

        val audio = object : SpeechAudioSource {
            override fun start(onSilenced: () -> Unit) {}
            override fun read(buffer: ShortArray): Int {
                val n = sent.incrementAndGet()
                if (n > totalChunks) return 0
                buffer.fill(if (n == totalChunks) 7777 else 1)
                if (n == totalChunks) finalReadNs.set(System.nanoTime())
                return buffer.size
            }

            override fun stopAndRelease() {
                releaseNs.set(System.nanoTime())
                releaseCount.incrementAndGet()
            }
        }

        val engine = object : SpeechEngine {
            override fun open(path: String): Long = 10L
            override fun start(handle: Long, listener: SpeechUpdateListener?) { finished.set(false) }
            override fun push(handle: Long, samples: ShortArray, length: Int) {
                if (finished.get()) pushedAfterFinish.set(true)
                pushedSamples.addAndGet(length.toLong())
                if (length > 0 && samples[0] == 7777.toShort()) lastMarkerPushed.set(true)
            }

            override fun finish(handle: Long): String {
                finished.set(true)
                return "五分钟完整"
            }

            override fun cancel(handle: Long) {}
            override fun close(handle: Long) {}
        }

        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = { TimeUnit.NANOSECONDS.toMillis(System.nanoTime()) },
        )
        val cb = RecordingCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.terminalLatch.await(5, TimeUnit.SECONDS))
            assertTrue(awaitUntil(1_000L) { releaseCount.get() == 1 && controller.isIdle })

            assertFalse(pushedAfterFinish.get())
            assertTrue("final chunk reaching 5 min must be pushed before finish", lastMarkerPushed.get())
            assertTrue(
                "pushed samples must stay within 5-min cap: ${pushedSamples.get()}",
                pushedSamples.get() in 1L..KeytaoSpeechContract.MAX_SESSION_SAMPLES.toLong(),
            )
            val releaseAfterFinalMs = TimeUnit.NANOSECONDS.toMillis(releaseNs.get() - finalReadNs.get())
            assertTrue("5-min auto end must not wait a 150ms tail, took ${releaseAfterFinalMs}ms", releaseAfterFinalMs < 80L)
            assertEquals("五分钟完整", cb.lastResult)
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun `item 1 - stop pressed before any sound arrives skips model load and returns ERROR_NO_MATCH`() {
        val engineBlockGate = CountDownLatch(1)
        val engineExec = Executors.newSingleThreadExecutor { r -> Thread(r, "BlockedEngine").apply { isDaemon = true } }
        // Hold engineExecutor briefly so USER_STOP happens after audioReady while zero samples ever arrive.
        engineExec.execute { engineBlockGate.await(3, TimeUnit.SECONDS) }

        val silentSource = object : SpeechAudioSource {
            val released = AtomicInteger(0)
            override fun start(onSilenced: () -> Unit) {}
            override fun read(buffer: ShortArray): Int = 0
            override fun stopAndRelease() { released.incrementAndGet() }
        }
        val engine = OrderedTrackingEngine()
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { silentSource },
            nowMs = { TimeUnit.NANOSECONDS.toMillis(System.nanoTime()) },
            engineExecutor = engineExec,
        )
        val cb = RecordingCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.readyLatch.await(3, TimeUnit.SECONDS))
            controller.stop(1L)
            engineBlockGate.countDown()

            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertTrue(awaitUntil(1_000L) { silentSource.released.get() == 1 && controller.isIdle })
            assertTrue("No model load when stopped with zero audio: ${engine.openedPaths}", engine.openedPaths.isEmpty())
            assertEquals(SpeechRecognizer.ERROR_NO_MATCH, cb.lastError)
            assertNull(cb.lastResult)
        } finally {
            engineBlockGate.countDown()
            controller.shutdown()
        }
    }

    // -------------------------------------------------------------------------
    // Item 4: Refused executor test — fails if catch (RejectedExecutionException) is removed from safeExecute
    // -------------------------------------------------------------------------

    @Test
    fun `item 4 - start and cancel racing against shutdown from other threads handle RejectedExecutionException cleanly`() {
        // Part A: deterministic cross-thread race right before audioExecutor.execute() on start()
        // and right before cancelExecutor.execute() on cancel(). Removing catch(RejectedExecutionException)
        // in safeExecute() causes an immediate uncaught RejectedExecutionException here.
        run {
            lateinit var controller: KeytaoSpeechSessionController
            val realEngine = Executors.newSingleThreadExecutor { r -> Thread(r, "Refused-Engine").apply { isDaemon = true } }
            val realAudio = Executors.newSingleThreadExecutor { r -> Thread(r, "Refused-Audio").apply { isDaemon = true } }
            val realCancel = Executors.newSingleThreadExecutor { r -> Thread(r, "Refused-Cancel").apply { isDaemon = true } }
            val firstEngineExec = AtomicBoolean(true)

            val racingEngineExec = object : AbstractExecutorService() {
                override fun execute(command: Runnable) {
                    if (firstEngineExec.compareAndSet(true, false)) {
                        // Another thread shuts down all executors right between stateLock and audioExecutor.execute.
                        val t = Thread { controller.shutdown() }
                        t.start()
                        t.join(2_000L)
                    }
                    realEngine.execute(command)
                }

                override fun shutdown() = realEngine.shutdown()
                override fun shutdownNow() = realEngine.shutdownNow()
                override fun isShutdown() = realEngine.isShutdown
                override fun isTerminated() = realEngine.isTerminated
                override fun awaitTermination(timeout: Long, unit: TimeUnit) = realEngine.awaitTermination(timeout, unit)
            }

            controller = KeytaoSpeechSessionController(
                engine = OrderedTrackingEngine(),
                audioSourceFactory = { RealTimeNumberedAudioSource() },
                nowMs = { TimeUnit.NANOSECONDS.toMillis(System.nanoTime()) },
                audioExecutor = realAudio,
                engineExecutor = racingEngineExec,
                cancelExecutor = realCancel,
            )
            // Must NOT throw RejectedExecutionException even though shutdown() closed all executors mid-start().
            controller.start(1L, modelV1, RecordingCallback())
            assertTrue(realAudio.awaitTermination(3, TimeUnit.SECONDS))
            assertTrue(realEngine.awaitTermination(3, TimeUnit.SECONDS))
            assertTrue(realCancel.awaitTermination(3, TimeUnit.SECONDS))
            assertTrue("Controller must settle to idle after refused start", controller.isIdle)
        }

        // Part B: deterministic cross-thread shutdown right before cancelExecutor.execute() inside cancel().
        run {
            lateinit var controller: KeytaoSpeechSessionController
            val realCancel = Executors.newSingleThreadExecutor { r -> Thread(r, "Refused-Cancel2").apply { isDaemon = true } }
            val firstCancelExec = AtomicBoolean(true)

            val racingCancelExec = object : AbstractExecutorService() {
                override fun execute(command: Runnable) {
                    if (firstCancelExec.compareAndSet(true, false)) {
                        val t = Thread { controller.shutdown() }
                        t.start()
                        t.join(2_000L)
                    }
                    realCancel.execute(command)
                }

                override fun shutdown() = realCancel.shutdown()
                override fun shutdownNow() = realCancel.shutdownNow()
                override fun isShutdown() = realCancel.isShutdown
                override fun isTerminated() = realCancel.isTerminated
                override fun awaitTermination(timeout: Long, unit: TimeUnit) = realCancel.awaitTermination(timeout, unit)
            }

            val audio = RealTimeNumberedAudioSource()
            controller = KeytaoSpeechSessionController(
                engine = OrderedTrackingEngine(),
                audioSourceFactory = { audio },
                nowMs = { TimeUnit.NANOSECONDS.toMillis(System.nanoTime()) },
                cancelExecutor = racingCancelExec,
            )
            val cb = RecordingCallback()
            controller.start(1L, modelV1, cb)
            assertTrue(cb.readyLatch.await(3, TimeUnit.SECONDS))
            // Must NOT throw RejectedExecutionException when shutdown() closes cancelExecutor concurrently.
            controller.cancel(1L)
            assertTrue(awaitUntil(2_000L) { audio.releaseCount.get() == 1 && controller.isIdle })
        }

        // Part C: free multi-threaded race of start/cancel against shutdown across 60 rounds.
        for (round in 0 until 60) {
            val uncaught = AtomicReference<Throwable?>(null)
            val openNow = AtomicInteger(0)
            val controller = KeytaoSpeechSessionController(
                engine = OrderedTrackingEngine(),
                audioSourceFactory = {
                    openNow.incrementAndGet()
                    object : SpeechAudioSource {
                        override fun start(onSilenced: () -> Unit) {}
                        override fun read(buffer: ShortArray): Int = 0
                        override fun stopAndRelease() { openNow.decrementAndGet() }
                    }
                },
                nowMs = { TimeUnit.NANOSECONDS.toMillis(System.nanoTime()) },
                pollPauseMs = 1L,
                stopTailMs = 5L,
            )
            val barrier = CyclicBarrier(3)
            val tStart = Thread {
                try {
                    barrier.await(2, TimeUnit.SECONDS)
                    for (id in 1L..8L) {
                        controller.start(id, modelV1, RecordingCallback())
                    }
                } catch (t: Throwable) {
                    uncaught.compareAndSet(null, t)
                }
            }
            val tCancel = Thread {
                try {
                    barrier.await(2, TimeUnit.SECONDS)
                    for (id in 1L..8L) {
                        controller.cancel(id)
                        controller.stop(id)
                    }
                } catch (t: Throwable) {
                    uncaught.compareAndSet(null, t)
                }
            }
            val tShutdown = Thread {
                try {
                    barrier.await(2, TimeUnit.SECONDS)
                    controller.shutdown()
                } catch (t: Throwable) {
                    uncaught.compareAndSet(null, t)
                }
            }
            tStart.start()
            tCancel.start()
            tShutdown.start()
            tStart.join(3_000L)
            tCancel.join(3_000L)
            tShutdown.join(3_000L)
            assertNull("round=$round unexpected throwable: ${uncaught.get()}", uncaught.get())
            assertTrue(
                "round=$round leaked mic or non-idle (openNow=${openNow.get()}, idle=${controller.isIdle})",
                awaitUntil(2_000L) { openNow.get() == 0 && controller.isIdle },
            )
        }
    }
}
