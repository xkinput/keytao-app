package ink.rea.keytao_app

import android.speech.SpeechRecognizer
import ink.rea.keytao_app.speech.KeytaoSpeechConnection
import ink.rea.keytao_app.speech.KeytaoSpeechContract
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
import org.junit.Assert.fail
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

class KeytaoSenseVoiceTest {

    // -------------------------------------------------------------------------
    // Fakes: virtual scheduler, fake service transport, fake engine, fake sound
    // -------------------------------------------------------------------------

    private class VirtualScheduler : SpeechScheduler {
        data class Entry(val fireAtMs: Long, val action: Runnable, var cancelled: Boolean = false)

        var nowMs: Long = 0L
            private set
        private val entries = mutableListOf<Entry>()

        override fun schedule(delayMs: Long, action: Runnable): SpeechScheduler.Cancellable {
            val entry = Entry(nowMs + delayMs, action)
            entries.add(entry)
            return SpeechScheduler.Cancellable { entry.cancelled = true }
        }

        fun advanceBy(deltaMs: Long) {
            nowMs += deltaMs
            while (true) {
                val due = entries
                    .filter { !it.cancelled && it.fireAtMs <= nowMs }
                    .minByOrNull { it.fireAtMs } ?: break
                entries.remove(due)
                due.action.run()
            }
        }
    }

    private class FakeTransport(
        var autoConnect: Boolean = true,
        var failBind: Boolean = false,
        var onUnbindHook: ((bindingId: Long) -> Unit)? = null,
    ) : SpeechServiceTransport {
        data class SentStart(val bindingId: Long, val sessionId: Long, val model: SpeechModelSpec)

        val bindCalls = mutableListOf<Long>()
        val unbindCalls = mutableListOf<Long>()
        val starts = mutableListOf<SentStart>()
        val stops = mutableListOf<Pair<Long, Long>>()
        val cancels = mutableListOf<Pair<Long, Long>>()
        val failStartOnBindings = mutableSetOf<Long>()
        var callbacks: SpeechServiceTransport.Callbacks? = null
        var activeBindingId: Long = 0L

        override fun bind(bindingId: Long, callbacks: SpeechServiceTransport.Callbacks): Boolean {
            bindCalls.add(bindingId)
            if (failBind) return false
            this.callbacks = callbacks
            activeBindingId = bindingId
            if (autoConnect) {
                callbacks.onConnected(bindingId)
            }
            return true
        }

        override fun unbind(bindingId: Long) {
            unbindCalls.add(bindingId)
            if (activeBindingId == bindingId) activeBindingId = 0L
            onUnbindHook?.invoke(bindingId)
        }

        override fun sendStart(
            bindingId: Long,
            sessionId: Long,
            model: SpeechModelSpec,
            testAudioPath: String?,
        ): Boolean {
            if (bindingId in failStartOnBindings) return false
            starts.add(SentStart(bindingId, sessionId, model))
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

        fun simulateProcessDeath(bindingId: Long = activeBindingId) {
            callbacks?.onDisconnected(bindingId)
        }
    }

    private class RecordingClientListener : SpeechClientListener {
        val events = CopyOnWriteArrayList<String>()
        val partials = CopyOnWriteArrayList<Pair<String, String>>()
        val results = CopyOnWriteArrayList<String>()
        val errors = CopyOnWriteArrayList<Int>()
        val rmsValues = CopyOnWriteArrayList<Float>()

        override fun onReadyForSpeech() {
            events.add("ready")
        }

        override fun onBeginningOfSpeech() {
            events.add("begin")
        }

        override fun onRmsChanged(rmsdB: Float) {
            rmsValues.add(rmsdB)
            events.add("rms")
        }

        override fun onEndOfSpeech() {
            events.add("end")
        }

        override fun onPartialResults(fixed: String, open: String) {
            partials.add(fixed to open)
            events.add("partial:$fixed|$open")
        }

        override fun onResults(text: String) {
            results.add(text)
            events.add("result:$text")
        }

        override fun onError(errorCode: Int) {
            errors.add(errorCode)
            events.add("error:$errorCode")
        }
    }

    private class FakeAudioSource(
        private val onStartHook: (() -> Unit)? = null,
    ) : SpeechAudioSource {
        sealed class Item {
            data class Chunk(val samples: ShortArray) : Item()
            data class Code(val rc: Int) : Item()
        }

        private val queue = LinkedBlockingQueue<Item>()
        private var silencedCallback: (() -> Unit)? = null
        val started = AtomicBoolean(false)
        val releaseCount = AtomicInteger(0)
        val released = CountDownLatch(1)

        fun enqueueChunk(samples: ShortArray) {
            queue.put(Item.Chunk(samples))
        }

        fun enqueueError(code: Int = -3) {
            queue.put(Item.Code(code))
        }

        fun enqueueEof() {
            queue.put(Item.Code(SpeechAudioSource.EOF))
        }

        fun triggerSilenced() {
            silencedCallback?.invoke()
        }

        override fun start(onSilenced: () -> Unit) {
            silencedCallback = onSilenced
            started.set(true)
            onStartHook?.invoke()
        }

        override fun read(buffer: ShortArray): Int {
            if (releaseCount.get() > 0) return -1
            val item = queue.poll() ?: return 0
            return when (item) {
                is Item.Code -> item.rc
                is Item.Chunk -> {
                    val n = minOf(buffer.size, item.samples.size)
                    System.arraycopy(item.samples, 0, buffer, 0, n)
                    n
                }
            }
        }

        override fun stopAndRelease() {
            releaseCount.incrementAndGet()
            released.countDown()
            queue.offer(Item.Code(-1))
        }
    }

    private class FakeSpeechEngine(
        private val recordSamples: Boolean = true,
    ) : SpeechEngine {
        private val nextHandle = AtomicLong(10L)
        val openedPaths = CopyOnWriteArrayList<String>()
        val closedHandles = CopyOnWriteArrayList<Long>()
        private val pushedLock = Any()
        private val pushedList = ArrayList<Short>()
        val pushedSampleCount = AtomicLong(0L)
        val startCount = AtomicInteger(0)
        val cancelCount = AtomicInteger(0)
        val finishCount = AtomicInteger(0)

        fun pushedSamplesSnapshot(): List<Short> = synchronized(pushedLock) { pushedList.toList() }

        @Volatile
        var activeListener: SpeechUpdateListener? = null

        @Volatile
        var finishResult: String = "最终文本"

        @Volatile
        var openGate: CountDownLatch? = null

        @Volatile
        var openStartedLatch: CountDownLatch? = null

        @Volatile
        var sessionStartedLatch: CountDownLatch = CountDownLatch(1)

        @Volatile
        var emitLateUpdateOnCancel: Boolean = false

        @Volatile
        var pushGate: CountDownLatch? = null

        @Volatile
        var pushEnteredLatch: CountDownLatch? = null

        override fun open(path: String): Long {
            openedPaths.add(path)
            openStartedLatch?.countDown()
            openGate?.await(5, TimeUnit.SECONDS)
            return nextHandle.getAndIncrement()
        }

        override fun start(handle: Long, listener: SpeechUpdateListener?) {
            activeListener = listener
            startCount.incrementAndGet()
            sessionStartedLatch.countDown()
        }

        override fun push(handle: Long, samples: ShortArray, length: Int) {
            pushEnteredLatch?.countDown()
            pushGate?.await(5, TimeUnit.SECONDS)
            pushedSampleCount.addAndGet(length.toLong())
            if (recordSamples) {
                synchronized(pushedLock) {
                    for (i in 0 until length) {
                        pushedList.add(samples[i])
                    }
                }
            }
        }

        override fun finish(handle: Long): String {
            finishCount.incrementAndGet()
            return finishResult
        }

        override fun cancel(handle: Long) {
            cancelCount.incrementAndGet()
            if (emitLateUpdateOnCancel) {
                // Native cancel can deliver one late update while unwinding.
                activeListener?.onUpdate("迟到固定", "迟到开放", 0.4f, true, 0)
            }
        }

        override fun close(handle: Long) {
            closedHandles.add(handle)
        }
    }

    private class RecordingServiceCallback : SpeechServiceCallback {
        val events = CopyOnWriteArrayList<String>()
        val rmsValues = CopyOnWriteArrayList<Float>()
        val readyLatch = CountDownLatch(1)
        val partialLatch = CountDownLatch(1)
        val terminalLatch = CountDownLatch(1)
        var lastResult: String? = null
        var lastError: Int? = null

        override fun onReady(sessionId: Long) {
            events.add("ready:$sessionId")
            readyLatch.countDown()
        }

        override fun onRms(sessionId: Long, rmsDb: Float) {
            rmsValues.add(rmsDb)
            events.add("rms:$sessionId")
        }

        override fun onBeginningOfSpeech(sessionId: Long) {
            events.add("begin:$sessionId")
        }

        override fun onPartial(sessionId: Long, fixed: String, open: String) {
            events.add("partial:$sessionId:$fixed|$open")
            partialLatch.countDown()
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

    private val modelV1 = SpeechModelSpec("/models/v1/sensevoice-small-q8.gguf", "v1")
    private val modelV2 = SpeechModelSpec("/models/v2/sensevoice-small-q8.gguf", "v2")

    // -------------------------------------------------------------------------
    // 1. Order of callbacks & fixed + open composing replaced once by final
    // -------------------------------------------------------------------------

    @Test
    fun `callback order delivers ready, rms, partial fixed plus open, endOfSpeech, and final once`() {
        val transport = FakeTransport()
        val scheduler = VirtualScheduler()
        val conn = KeytaoSpeechConnection(transport, scheduler)
        val voice = KeytaoVoiceInput()
        val editor = Any()
        val token = voice.start(editor)
        val listener = RecordingClientListener()

        val sid = conn.startSession(modelV1, listener)
        assertEquals(1, transport.starts.size)
        val cb = requireNotNull(transport.callbacks)

        cb.onReady(sid)
        cb.onRms(sid, 4.5f)
        cb.onBeginningOfSpeech(sid)
        cb.onPartial(sid, "开饭时间", "早上9点")
        cb.onEndOfSpeech(sid)
        cb.onResult(sid, "开饭时间早上9点至下午5点。")
        // Duplicate/stale result after finish must be dropped.
        cb.onResult(sid, "重复文本")

        assertEquals(
            listOf(
                "ready",
                "rms",
                "begin",
                "partial:开饭时间|早上9点",
                "end",
                "result:开饭时间早上9点至下午5点。",
            ),
            listener.events,
        )

        // Feed into KeytaoVoiceInput: composing is fixed+open, final replaces it once.
        val composing = voice.partial(token, editor, listener.partials[0].first, listener.partials[0].second)
        assertEquals("开饭时间早上9点", composing)
        voice.transcribe()
        assertEquals(KeytaoVoiceInput.State.TRANSCRIBING, voice.state)
        assertEquals("开饭时间早上9点至下午5点。", voice.finish(token, editor, listener.results.single()))
        assertNull(voice.finish(token, editor, "second commit"))
    }

    // -------------------------------------------------------------------------
    // 2. Late update after cancel (both native callback and binder message)
    // -------------------------------------------------------------------------

    @Test
    fun `late update after cancel is dropped by session number in service and client`() {
        // Service side: NativeSpeech.cancel triggers a late SpeechUpdateListener.onUpdate.
        val engine = FakeSpeechEngine().apply { emitLateUpdateOnCancel = true }
        val audio = FakeAudioSource()
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = clock::get,
        )
        val serviceCb = RecordingServiceCallback()
        try {
            controller.start(1L, modelV1, serviceCb)
            assertTrue(serviceCb.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))

            controller.cancel(1L)
            // Also fire another late update manually after cancel.
            engine.activeListener?.onUpdate("晚到", "文本", 0.5f, true, 100)
            Thread.sleep(60)

            assertFalse(serviceCb.events.any { it.startsWith("partial:") || it.startsWith("result:") || it.startsWith("error:") })
            assertTrue(audio.released.await(3, TimeUnit.SECONDS))
        } finally {
            controller.shutdown()
        }

        // Client side: stale binder messages for cancelled session 1 must never reach session 2.
        val transport = FakeTransport()
        val conn = KeytaoSpeechConnection(transport, VirtualScheduler())
        val l1 = RecordingClientListener()
        val l2 = RecordingClientListener()

        val sid1 = conn.startSession(modelV1, l1)
        transport.callbacks!!.onReady(sid1)
        conn.cancelSession(sid1)

        // Late partial and result for cancelled session 1.
        transport.callbacks!!.onPartial(sid1, "旧的", "内容")
        transport.callbacks!!.onResult(sid1, "旧的最终结果")
        assertTrue(l1.partials.isEmpty())
        assertTrue(l1.results.isEmpty())

        val sid2 = conn.startSession(modelV1, l2)
        transport.callbacks!!.onPartial(sid1, "串台", "文本")
        transport.callbacks!!.onResult(sid1, "串台结果")
        transport.callbacks!!.onPartial(sid2, "新的", "内容")
        transport.callbacks!!.onResult(sid2, "新的最终结果")

        assertEquals(listOf("新的" to "内容"), l2.partials)
        assertEquals(listOf("新的最终结果"), l2.results)
    }

    // -------------------------------------------------------------------------
    // 3. Process death with and without text; next start binds again
    // -------------------------------------------------------------------------

    @Test
    fun `process death with recognized text delivers words so far and next start rebinds`() {
        val transport = FakeTransport()
        val conn = KeytaoSpeechConnection(transport, VirtualScheduler())
        val l1 = RecordingClientListener()

        val sid1 = conn.startSession(modelV1, l1)
        transport.callbacks!!.onReady(sid1)
        transport.callbacks!!.onPartial(sid1, "你好", "世界")

        // :speech killed by LMK mid-dictation.
        transport.simulateProcessDeath()

        assertEquals(listOf("你好世界"), l1.results)
        assertTrue(l1.errors.isEmpty())
        assertEquals(KeytaoSpeechConnection.BindingState.DISCONNECTED, conn.bindingState)

        // Next start binds a fresh connection cleanly.
        val l2 = RecordingClientListener()
        val sid2 = conn.startSession(modelV1, l2)
        assertEquals(2, transport.bindCalls.size)
        transport.callbacks!!.onReady(sid2)
        transport.callbacks!!.onResult(sid2, "重连成功")
        assertEquals(listOf("重连成功"), l2.results)
    }

    @Test
    fun `process death without text ends as no result and next start rebinds`() {
        val transport = FakeTransport()
        val conn = KeytaoSpeechConnection(transport, VirtualScheduler())
        val l1 = RecordingClientListener()

        val sid1 = conn.startSession(modelV1, l1)
        transport.callbacks!!.onReady(sid1)
        transport.simulateProcessDeath()

        assertTrue(l1.results.isEmpty())
        assertEquals(listOf(SpeechRecognizer.ERROR_NO_MATCH), l1.errors)
        assertEquals(KeytaoSpeechConnection.BindingState.DISCONNECTED, conn.bindingState)

        val l2 = RecordingClientListener()
        val sid2 = conn.startSession(modelV1, l2)
        assertEquals(2, transport.bindCalls.size)
        transport.callbacks!!.onReady(sid2)
        transport.callbacks!!.onResult(sid2, "恢复正常")
        assertEquals(listOf("恢复正常"), l2.results)
    }

    // -------------------------------------------------------------------------
    // 4. Field change cancels dictation and writes nothing into the other field
    // -------------------------------------------------------------------------

    @Test
    fun `field change cancels active session and writes nothing into new field`() {
        val transport = FakeTransport()
        val conn = KeytaoSpeechConnection(transport, VirtualScheduler())
        val voice = KeytaoVoiceInput()
        val fieldA = Any()
        val fieldB = Any()
        val writtenToFieldA = mutableListOf<String>()
        val writtenToFieldB = mutableListOf<String>()

        val token = voice.start(fieldA)
        var currentField = fieldA
        val listener = object : SpeechClientListener {
            override fun onReadyForSpeech() {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onEndOfSpeech() {}
            override fun onPartialResults(fixed: String, open: String) {
                voice.partial(token, currentField, fixed, open)?.let {
                    if (currentField === fieldA) writtenToFieldA.add("composing:$it") else writtenToFieldB.add("composing:$it")
                }
            }
            override fun onResults(text: String) {
                voice.finish(token, currentField, text)?.let {
                    if (currentField === fieldA) writtenToFieldA.add("commit:$it") else writtenToFieldB.add("commit:$it")
                }
            }
            override fun onError(errorCode: Int) {}
        }

        val sid = conn.startSession(modelV1, listener)
        transport.callbacks!!.onReady(sid)
        transport.callbacks!!.onPartial(sid, "旧字段", "内容")
        assertEquals(listOf("composing:旧字段内容"), writtenToFieldA)

        // Focus moves to field B -> IME cancels voice input and clears nothing in field B.
        currentField = fieldB
        assertFalse(voice.cancel(fieldB))
        conn.cancelSession(sid)
        assertEquals(listOf(transport.bindCalls.single() to sid), transport.cancels)

        // Any late partial/final cannot touch field B.
        transport.callbacks!!.onPartial(sid, "串台", "")
        transport.callbacks!!.onResult(sid, "串台最终")
        assertTrue(writtenToFieldB.isEmpty())
    }

    // -------------------------------------------------------------------------
    // 5. Second press stops recording and finishes with final text
    // -------------------------------------------------------------------------

    @Test
    fun `second press stops recording, emits endOfSpeech, and delivers final text`() {
        val engine = FakeSpeechEngine().apply { finishResult = "按键结束文本" }
        val audio = FakeAudioSource()
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = clock::get,
        )
        val cb = RecordingServiceCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))
            audio.enqueueChunk(ShortArray(640) { 2000 })
            engine.activeListener?.onUpdate("按键", "结束", 0.3f, true, 0)
            assertTrue(cb.partialLatch.await(3, TimeUnit.SECONDS))

            // Second press sends stop.
            controller.stop(1L)
            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))

            assertEquals("按键结束文本", cb.lastResult)
            assertNull(cb.lastError)
            val endIdx = cb.events.indexOf("end:1")
            val resIdx = cb.events.indexOf("result:1:按键结束文本")
            assertTrue("endOfSpeech must precede result: ${cb.events}", endIdx in 0 until resIdx)
            assertTrue(audio.released.await(3, TimeUnit.SECONDS))
        } finally {
            controller.shutdown()
        }
    }

    // -------------------------------------------------------------------------
    // 6. No-speech end at 6 s (sample counted) without triggering a second round
    // -------------------------------------------------------------------------

    @Test
    fun `no speech after 6 s ends with speech timeout and never starts a second round`() {
        val engine = FakeSpeechEngine()
        val audio = FakeAudioSource()
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = clock::get,
        )
        val cb = RecordingServiceCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))

            // 5.8 s without speech -> still listening.
            engine.activeListener?.onUpdate("", "", 0.001f, false, 5_800)
            assertFalse(cb.terminalLatch.await(50, TimeUnit.MILLISECONDS))

            // 6.0 s without speech -> ends with ERROR_SPEECH_TIMEOUT.
            engine.activeListener?.onUpdate("", "", 0.001f, false, 6_000)
            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals(SpeechRecognizer.ERROR_SPEECH_TIMEOUT, cb.lastError)
            assertNull(cb.lastResult)
            assertEquals(1, engine.startCount.get())
            assertEquals(0, engine.finishCount.get())
            assertTrue(audio.released.await(3, TimeUnit.SECONDS))
        } finally {
            controller.shutdown()
        }

        // Verify OfflineSpeechRecognizerClient explicitly disables the system no-speech retry loop.
        val client = OfflineSpeechRecognizerClient(
            connection = KeytaoSpeechConnection(FakeTransport(), VirtualScheduler()),
            modelProvider = { modelV1 },
        )
        assertFalse(client.supportsNoSpeechRetry)
    }

    // -------------------------------------------------------------------------
    // 7. Unbind after 60 s idle, cancelled if a new dictation starts before 60 s
    // -------------------------------------------------------------------------

    @Test
    fun `service stays bound for 60 s after last dictation then unbinds`() {
        val transport = FakeTransport()
        val scheduler = VirtualScheduler()
        val conn = KeytaoSpeechConnection(transport, scheduler, idleUnbindDelayMs = 60_000L)

        // Not bound before first dictation.
        assertEquals(KeytaoSpeechConnection.BindingState.DISCONNECTED, conn.bindingState)
        assertTrue(transport.bindCalls.isEmpty())

        val l1 = RecordingClientListener()
        val sid1 = conn.startSession(modelV1, l1)
        assertEquals(1, transport.bindCalls.size)
        transport.callbacks!!.onReady(sid1)
        transport.callbacks!!.onResult(sid1, "第一句")

        // 59 s later: still bound!
        scheduler.advanceBy(59_000L)
        assertEquals(KeytaoSpeechConnection.BindingState.CONNECTED, conn.bindingState)
        assertTrue(transport.unbindCalls.isEmpty())

        // Start a second dictation before 60 s -> resets idle timer, reuses existing binding.
        val l2 = RecordingClientListener()
        val sid2 = conn.startSession(modelV1, l2)
        assertEquals(1, transport.bindCalls.size)
        transport.callbacks!!.onReady(sid2)
        transport.callbacks!!.onResult(sid2, "第二句")

        scheduler.advanceBy(59_999L)
        assertEquals(KeytaoSpeechConnection.BindingState.CONNECTED, conn.bindingState)
        assertTrue(transport.unbindCalls.isEmpty())

        // At exactly 60 s idle -> unbinds!
        scheduler.advanceBy(1L)
        assertEquals(KeytaoSpeechConnection.BindingState.DISCONNECTED, conn.bindingState)
        assertEquals(listOf(1L), transport.unbindCalls)
    }

    // -------------------------------------------------------------------------
    // 8. Start during unbinding (both re-entrant unbind and dying-process race)
    // -------------------------------------------------------------------------

    @Test
    fun `start during unbinding rebinds cleanly and completes dictation`() {
        val scheduler = VirtualScheduler()
        lateinit var conn: KeytaoSpeechConnection
        val l2 = RecordingClientListener()
        var startedDuringUnbind = false

        val transport = FakeTransport(
            onUnbindHook = {
                if (!startedDuringUnbind) {
                    startedDuringUnbind = true
                    // Trigger a brand-new dictation right inside the UNBINDING transition.
                    conn.startSession(modelV1, l2)
                }
            },
        )
        conn = KeytaoSpeechConnection(transport, scheduler, idleUnbindDelayMs = 60_000L)

        val l1 = RecordingClientListener()
        val sid1 = conn.startSession(modelV1, l1)
        transport.callbacks!!.onReady(sid1)
        transport.callbacks!!.onResult(sid1, "第一次")

        // Trigger idle unbind; onUnbindHook immediately starts session 2.
        scheduler.advanceBy(60_000L)
        assertTrue(startedDuringUnbind)
        assertEquals(2, transport.bindCalls.size)
        assertEquals(KeytaoSpeechConnection.BindingState.CONNECTED, conn.bindingState)

        val sid2 = transport.starts.last().sessionId
        transport.callbacks!!.onReady(sid2)
        transport.callbacks!!.onResult(sid2, "解绑时启动成功")
        assertEquals(listOf("解绑时启动成功"), l2.results)
    }

    @Test
    fun `start racing with dying remote service retries bind once automatically`() {
        val transport = FakeTransport()
        val conn = KeytaoSpeechConnection(transport, VirtualScheduler())

        val l1 = RecordingClientListener()
        val sid1 = conn.startSession(modelV1, l1)
        transport.callbacks!!.onReady(sid1)
        transport.callbacks!!.onResult(sid1, "暖机")

        // Simulate binding 1 dying just as session 2 sends MSG_START.
        transport.failStartOnBindings.add(1L)
        val l2 = RecordingClientListener()
        val sid2 = conn.startSession(modelV1, l2)

        assertEquals(listOf(1L, 2L), transport.bindCalls)
        assertEquals(listOf(1L), transport.unbindCalls)
        assertEquals(2L, transport.starts.last().bindingId)
        assertEquals(sid2, transport.starts.last().sessionId)

        transport.callbacks!!.onReady(sid2)
        transport.callbacks!!.onResult(sid2, "重试成功")
        assertEquals(listOf("重试成功"), l2.results)
        assertTrue(l2.errors.isEmpty())
    }

    // -------------------------------------------------------------------------
    // 9. Engine changed between two dictations
    // -------------------------------------------------------------------------

    @Test
    fun `engine selection is read fresh at each start between dictations`() {
        var preferred: String? = null
        assertEquals(
            KeytaoVoiceSupport.SelectedRecognizerKind.SystemDefault,
            KeytaoVoiceSupport.selectRecognizerKind(preferred, offlineSupported = true) { true },
        )

        // User switches to SenseVoice in the App -> next dictation picks SenseVoice immediately.
        preferred = KeytaoVoiceSupport.senseVoiceEngineId
        assertEquals(
            KeytaoVoiceSupport.SelectedRecognizerKind.Offline(OfflineVoiceEngine.SENSEVOICE),
            KeytaoVoiceSupport.selectRecognizerKind(preferred, offlineSupported = true) { it == OfflineVoiceEngine.SENSEVOICE },
        )

        // User switches to TinyASR in the App -> next dictation picks TinyASR immediately.
        preferred = KeytaoVoiceSupport.tinyAsrEngineId
        assertEquals(
            KeytaoVoiceSupport.SelectedRecognizerKind.Offline(OfflineVoiceEngine.TINYASR),
            KeytaoVoiceSupport.selectRecognizerKind(preferred, offlineSupported = true) { it == OfflineVoiceEngine.TINYASR },
        )

        // Unknown keytao:* or named system recognizer stays a system component.
        for (component in listOf("com.google.android.tts/.Recognizer", "keytao:other")) {
            assertEquals(
                KeytaoVoiceSupport.SelectedRecognizerKind.SystemComponent,
                KeytaoVoiceSupport.selectRecognizerKind(component, offlineSupported = true) { true },
            )
        }
    }

    // -------------------------------------------------------------------------
    // 10. Model missing (and ABI library missing): refuses without silent fallback
    // -------------------------------------------------------------------------

    @Test
    fun `missing model or missing ABI library is not offered and never falls back to system`() {
        val google = VoiceEngineInfo("Google", "com.google.android.tts", "com.google.android.tts/.Svc")

        val missingModel = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = true,
            engines = listOf(google),
            configuredComponent = google.component,
            preferredComponent = KeytaoVoiceSupport.senseVoiceEngineId,
            permissionGranted = true,
            permissionPermanentlyDenied = false,
            senseVoiceSupported = true,
            senseVoiceInstalled = false,
            tinyAsrInstalled = true,
        )
        assertTrue(missingModel.usesSenseVoice)
        assertFalse(missingModel.usesTinyAsr)
        assertFalse(missingModel.recognitionAvailable)
        assertFalse(missingModel.ready)
        assertFalse(missingModel.usesSystemDefault)
        assertEquals(KeytaoVoiceSupport.senseVoiceEngineId, missingModel.preferredEngineComponent)
        // Voice key on keyboard behaves identically to a missing chosen system engine: not offered.
        assertFalse(
            KeytaoVoiceInput.isOffered(
                recognitionAvailable = missingModel.recognitionAvailable,
                privacyAllowed = true,
                hasComposition = false,
                hasConfiguredAction = false,
                permanentlyDenied = false,
            ),
        )

        try {
            KeytaoVoiceSupport.selectRecognizerKind(
                preferred = KeytaoVoiceSupport.senseVoiceEngineId,
                offlineSupported = true,
                isOfflineInstalled = { it == OfflineVoiceEngine.TINYASR },
            )
            fail("Expected IllegalStateException when SenseVoice model is missing")
        } catch (e: IllegalStateException) {
            assertTrue("Message must name SenseVoice: ${e.message}", e.message?.contains("SenseVoice") == true)
        }

        try {
            KeytaoVoiceSupport.selectRecognizerKind(
                preferred = KeytaoVoiceSupport.tinyAsrEngineId,
                offlineSupported = true,
                isOfflineInstalled = { it == OfflineVoiceEngine.SENSEVOICE },
            )
            fail("Expected IllegalStateException when TinyASR model is missing")
        } catch (e: IllegalStateException) {
            assertTrue("Message must name TinyASR: ${e.message}", e.message?.contains("TinyASR") == true)
        }

        // Missing native .so for ABI: not offered even if a model file exists on disk.
        val missingAbi = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = true,
            engines = listOf(google),
            configuredComponent = google.component,
            preferredComponent = KeytaoVoiceSupport.senseVoiceEngineId,
            permissionGranted = true,
            permissionPermanentlyDenied = false,
            senseVoiceSupported = false,
            senseVoiceInstalled = true,
        )
        assertFalse(missingAbi.senseVoiceSupported)
        assertFalse(missingAbi.senseVoiceInstalled)
        assertFalse(missingAbi.recognitionAvailable)
        assertFalse(missingAbi.ready)
        for (engine in OfflineVoiceEngine.entries) {
            try {
                KeytaoVoiceSupport.selectRecognizerKind(
                    preferred = engine.engineId,
                    offlineSupported = false,
                    isOfflineInstalled = { true },
                )
                fail("Expected IllegalStateException when native ABI library is missing for ${engine.displayName}")
            } catch (e: IllegalStateException) {
                assertTrue(
                    "Message must name ${engine.displayName}: ${e.message}",
                    e.message?.contains(engine.displayName) == true,
                )
            }
        }
    }

    // -------------------------------------------------------------------------
    // 11. Pre-load recording starts before model open and buffers up to 30 s
    // -------------------------------------------------------------------------

    @Test
    fun `recording starts before model loads and delivers buffered opening words in order`() {
        val openGate = CountDownLatch(1)
        val openStarted = CountDownLatch(1)
        val engine = FakeSpeechEngine().apply {
            this.openGate = openGate
            this.openStartedLatch = openStarted
            this.finishResult = "开头不错"
        }
        val audio = FakeAudioSource()
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = clock::get,
        )
        val cb = RecordingServiceCallback()
        try {
            controller.start(1L, modelV1, cb)
            // Audio starts and reports ready while model open is still blocked!
            assertTrue(cb.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(audio.started.get())
            assertTrue(openStarted.await(3, TimeUnit.SECONDS))
            assertEquals(0, engine.startCount.get())

            // Speak while model is loading (distinct markers to verify chronological order).
            audio.enqueueChunk(ShortArray(640) { 101 })
            audio.enqueueChunk(ShortArray(640) { 202 })
            Thread.sleep(60)

            // Now model finishes loading -> buffered chunks drain into NativeSpeech.push in order!
            openGate.countDown()
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))
            audio.enqueueChunk(ShortArray(640) { 303 })
            Thread.sleep(80)

            controller.stop(1L)
            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals("开头不错", cb.lastResult)

            val pushed = engine.pushedSamplesSnapshot()
            assertEquals(640 * 3, pushed.size)
            assertEquals(101.toShort(), pushed[0])
            assertEquals(202.toShort(), pushed[640])
            assertEquals(303.toShort(), pushed[1280])
        } finally {
            openGate.countDown()
            controller.shutdown()
        }
    }

    // -------------------------------------------------------------------------
    // 12. 2 s silence after speech, audio error / stall / silenced, model change
    // -------------------------------------------------------------------------

    @Test
    fun `2 s silence after speech ends automatically and delivers final text`() {
        val engine = FakeSpeechEngine().apply { finishResult = "停顿两秒结束" }
        val audio = FakeAudioSource()
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = clock::get,
        )
        val cb = RecordingServiceCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))

            engine.activeListener?.onUpdate("停顿两秒", "", 0.01f, true, 1_800)
            assertFalse(cb.terminalLatch.await(50, TimeUnit.MILLISECONDS))

            engine.activeListener?.onUpdate("停顿两秒", "", 0.001f, true, 2_000)
            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals("停顿两秒结束", cb.lastResult)
            assertTrue(audio.released.await(3, TimeUnit.SECONDS))
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun `audio silenced or read error ends with words so far and releases microphone`() {
        val engine = FakeSpeechEngine().apply { finishResult = "" }
        val audio = FakeAudioSource()
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = clock::get,
        )
        val cb = RecordingServiceCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))

            engine.activeListener?.onUpdate("来电前", "说的话", 0.2f, true, 0)
            assertTrue(cb.partialLatch.await(3, TimeUnit.SECONDS))

            // Another app or phone call silences the microphone.
            audio.triggerSilenced()
            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals("来电前说的话", cb.lastResult)
            assertNull(cb.lastError)
            assertTrue(audio.released.await(3, TimeUnit.SECONDS))
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun `audio stall for 1 s ends with words so far or audio error and releases microphone`() {
        val engine = FakeSpeechEngine().apply { finishResult = "" }
        val audio = FakeAudioSource()
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = clock::get,
        )
        val cb = RecordingServiceCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))

            // Advance clock by 1.2 s with no audio chunks arriving -> watchdog fires stall!
            clock.addAndGet(1_200L)
            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals(SpeechRecognizer.ERROR_AUDIO, cb.lastError)
            assertTrue(audio.released.await(3, TimeUnit.SECONDS))
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun `model path or version change reopens model on next dictation while keeping active one`() {
        val engine = FakeSpeechEngine()
        var currentAudio = FakeAudioSource()
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { currentAudio },
            nowMs = clock::get,
        )
        try {
            // Dictation 1 opens v1.
            val cb1 = RecordingServiceCallback()
            engine.finishResult = "第一版"
            controller.start(1L, modelV1, cb1)
            assertTrue(cb1.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))
            controller.stop(1L)
            assertTrue(cb1.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals(listOf(modelV1.path), engine.openedPaths)
            assertTrue(engine.closedHandles.isEmpty())

            // Dictation 2 with same model path+version reuses handle (no reopen).
            currentAudio = FakeAudioSource()
            engine.sessionStartedLatch = CountDownLatch(1)
            val cb2 = RecordingServiceCallback()
            controller.start(2L, modelV1, cb2)
            assertTrue(cb2.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))
            controller.stop(2L)
            assertTrue(cb2.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals(listOf(modelV1.path), engine.openedPaths)

            // Dictation 3 with updated model path+version closes v1 handle and opens v2.
            currentAudio = FakeAudioSource()
            engine.sessionStartedLatch = CountDownLatch(1)
            val cb3 = RecordingServiceCallback()
            engine.finishResult = "第二版"
            controller.start(3L, modelV2, cb3)
            assertTrue(cb3.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))
            controller.stop(3L)
            assertTrue(cb3.terminalLatch.await(3, TimeUnit.SECONDS))

            assertEquals(listOf(modelV1.path, modelV2.path), engine.openedPaths)
            assertEquals(listOf(10L), engine.closedHandles)
            assertEquals("第二版", cb3.lastResult)
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun `preload buffer caps retained audio at 30 s while model is loading`() {
        val openGate = CountDownLatch(1)
        val engine = FakeSpeechEngine().apply {
            this.openGate = openGate
            this.finishResult = "超长缓存"
        }
        val audio = FakeAudioSource()
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = clock::get,
        )
        val cb = RecordingServiceCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.readyLatch.await(3, TimeUnit.SECONDS))

            // Feed 32 s (800 chunks of 640 samples = 512_000 samples) while model is still opening.
            val totalChunks = 800
            for (i in 0 until totalChunks) {
                audio.enqueueChunk(ShortArray(640) { (i + 1).toShort() })
            }
            // Wait until the recording thread drains the queue into pendingAudio.
            Thread.sleep(150)
            openGate.countDown()
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))
            Thread.sleep(120)

            controller.stop(1L)
            assertTrue(cb.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals("超长缓存", cb.lastResult)
            val pushed = engine.pushedSamplesSnapshot()
            assertTrue(
                "Buffered samples must be capped at 30 s (480_000), got ${pushed.size}",
                pushed.size <= KeytaoSpeechContract.MAX_PRELOAD_BUFFER_SAMPLES,
            )
            // The newest chunk (800) must be retained while the oldest chunks were dropped.
            assertEquals(totalChunks.toShort(), pushed.last())
            assertTrue(pushed.first() > 1)
        } finally {
            openGate.countDown()
            controller.shutdown()
        }
    }

    @Test
    fun `dictation stops automatically at 5 minutes total audio`() {
        val engine = FakeSpeechEngine(recordSamples = false).apply { finishResult = "五分钟上限结束" }
        val chunkCount = AtomicInteger(0)
        val maxChunks = KeytaoSpeechContract.MAX_SESSION_SAMPLES / KeytaoSpeechContract.CHUNK_SAMPLES + 5
        val released = AtomicInteger(0)
        val fastAudio = object : SpeechAudioSource {
            override fun start(onSilenced: () -> Unit) {}
            override fun read(buffer: ShortArray): Int {
                if (released.get() > 0) return -1
                if (chunkCount.incrementAndGet() > maxChunks) return SpeechAudioSource.EOF
                buffer.fill(100)
                return buffer.size
            }
            override fun stopAndRelease() {
                released.incrementAndGet()
            }
        }
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { fastAudio },
            nowMs = clock::get,
        )
        val cb = RecordingServiceCallback()
        try {
            controller.start(1L, modelV1, cb)
            assertTrue(cb.terminalLatch.await(5, TimeUnit.SECONDS))
            assertEquals("五分钟上限结束", cb.lastResult)
            assertTrue(released.get() >= 1)
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun `levelToRmsDb maps quiet to -2 dB and loud speech up to 10 dB`() {
        assertEquals(-2f, KeytaoSpeechContract.levelToRmsDb(0f), 0.01f)
        assertEquals(-2f, KeytaoSpeechContract.levelToRmsDb(Float.NaN), 0.01f)
        assertTrue(KeytaoSpeechContract.levelToRmsDb(0.05f) > 3f)
        assertEquals(10f, KeytaoSpeechContract.levelToRmsDb(1.0f), 0.01f)
    }

    @Test
    fun `tinyasr warm start reuses handle and language change opens new version once`() {
        val tinyV1 = SpeechModelSpec("/data/no_backup/speech-models/tinyasr/1111222233334444/tinyasr.json", "1111222233334444")
        val tinyV2 = SpeechModelSpec("/data/no_backup/speech-models/tinyasr/5555666677778888/tinyasr.json", "5555666677778888")
        val svV1 = SpeechModelSpec("/data/no_backup/speech-models/sensevoice-small/v1/sensevoice-small-q8.gguf", "v1")

        val engine = FakeSpeechEngine(recordSamples = false)
        val clock = AtomicLong(1_000L)
        val audios = mutableListOf<FakeAudioSource>()
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = {
                FakeAudioSource().also {
                    audios.add(it)
                    it.enqueueChunk(ShortArray(640) { 200 })
                    it.enqueueEof()
                }
            },
            nowMs = clock::get,
        )

        try {
            // 1. Cold start on TinyASR v1 -> opens once.
            engine.finishResult = "第一句"
            val cb1 = RecordingServiceCallback()
            controller.start(1L, tinyV1, cb1)
            assertTrue(cb1.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals("第一句", cb1.lastResult)
            assertEquals(listOf(tinyV1.path), engine.openedPaths.toList())
            assertEquals(1, engine.startCount.get())
            assertTrue(engine.closedHandles.isEmpty())

            // 2. Warm start on same TinyASR v1 -> reuses handle (0 additional opens).
            engine.finishResult = "第二句"
            val cb2 = RecordingServiceCallback()
            controller.start(2L, tinyV1, cb2)
            assertTrue(cb2.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals("第二句", cb2.lastResult)
            assertEquals(listOf(tinyV1.path), engine.openedPaths.toList())
            assertEquals(2, engine.startCount.get())
            assertTrue(engine.closedHandles.isEmpty())

            // 3. First dictation after language change (TinyASR v2) -> closes v1 once, opens v2 ONCE (never twice).
            engine.finishResult = "第三句"
            val cb3 = RecordingServiceCallback()
            controller.start(3L, tinyV2, cb3)
            assertTrue(cb3.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals("第三句", cb3.lastResult)
            assertEquals(listOf(tinyV1.path, tinyV2.path), engine.openedPaths.toList())
            assertEquals(3, engine.startCount.get())
            assertEquals(listOf(10L), engine.closedHandles.toList())

            // 4. Switch engine on warm service from TinyASR v2 to SenseVoice -> closes v2, opens SenseVoice ONCE.
            engine.finishResult = "第四句"
            val cb4 = RecordingServiceCallback()
            controller.start(4L, svV1, cb4)
            assertTrue(cb4.terminalLatch.await(3, TimeUnit.SECONDS))
            assertEquals("第四句", cb4.lastResult)
            assertEquals(listOf(tinyV1.path, tinyV2.path, svV1.path), engine.openedPaths.toList())
            assertEquals(4, engine.startCount.get())
            assertEquals(listOf(10L, 11L), engine.closedHandles.toList())
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun `validateVoiceEngineSelection accepts both offline engines and names chosen engine on error`() {
        val sys = setOf("com.example/.Sys")
        assertEquals("", KeytaoVoiceSupport.validateVoiceEngineSelection(null, offlineSupported = false) { null })
        assertEquals("", KeytaoVoiceSupport.validateVoiceEngineSelection("  ", offlineSupported = false) { null })
        assertEquals(
            KeytaoVoiceSupport.senseVoiceEngineId,
            KeytaoVoiceSupport.validateVoiceEngineSelection(KeytaoVoiceSupport.senseVoiceEngineId, offlineSupported = true) { null },
        )
        assertEquals(
            KeytaoVoiceSupport.tinyAsrEngineId,
            KeytaoVoiceSupport.validateVoiceEngineSelection(KeytaoVoiceSupport.tinyAsrEngineId, offlineSupported = true) { null },
        )
        assertEquals(
            "com.example/.Sys",
            KeytaoVoiceSupport.validateVoiceEngineSelection("com.example/.Sys", offlineSupported = false) { it.takeIf { s -> s in sys } },
        )

        for (engine in OfflineVoiceEngine.entries) {
            try {
                KeytaoVoiceSupport.validateVoiceEngineSelection(engine.engineId, offlineSupported = false) { null }
                fail("Expected IllegalArgumentException for unsupported ${engine.displayName}")
            } catch (e: IllegalArgumentException) {
                assertTrue(
                    "Unsupported error must name ${engine.displayName}: ${e.message}",
                    e.message?.contains(engine.displayName) == true,
                )
            }
        }

        // Unknown keytao:* value is treated as a system component and rejected when not installed.
        try {
            KeytaoVoiceSupport.validateVoiceEngineSelection("keytao:unknown", offlineSupported = true) { null }
            fail("Expected IllegalArgumentException for unknown keytao engine")
        } catch (e: IllegalArgumentException) {
            assertEquals("语音引擎已不可用，请重新选择", e.message)
        }
    }

    @Test
    fun `offline recognizer client error message names chosen engine when model disappears`() {
        val client = OfflineSpeechRecognizerClient(
            connection = KeytaoSpeechConnection(FakeTransport(), VirtualScheduler()),
            engineName = OfflineVoiceEngine.TINYASR.displayName,
            modelProvider = { null },
        )
        client.setRecognitionListener(object : android.speech.RecognitionListener {
            override fun onReadyForSpeech(params: android.os.Bundle?) {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() {}
            override fun onError(error: Int) {}
            override fun onResults(results: android.os.Bundle?) {}
            override fun onPartialResults(partialResults: android.os.Bundle?) {}
            override fun onEvent(eventType: Int, params: android.os.Bundle?) {}
        })
        try {
            client.startListening(android.content.Intent())
            fail("Expected IllegalStateException when TinyASR model disappears")
        } catch (e: IllegalStateException) {
            assertTrue("Message must name TinyASR: ${e.message}", e.message?.contains("TinyASR") == true)
        }
    }

    @Test
    fun `level updates keep coming while decode blocks and never come from recognizer`() {
        val pushGate = CountDownLatch(1)
        val pushEntered = CountDownLatch(1)
        val engine = FakeSpeechEngine().apply {
            this.pushGate = pushGate
            this.pushEnteredLatch = pushEntered
        }
        val audio = FakeAudioSource()
        val clock = AtomicLong(1_000L)
        val controller = KeytaoSpeechSessionController(
            engine = engine,
            audioSourceFactory = { audio },
            nowMs = clock::get,
            pollPauseMs = 5L,
        )
        val serviceCb = RecordingServiceCallback()
        try {
            controller.start(1L, modelV1, serviceCb)
            assertTrue(serviceCb.readyLatch.await(3, TimeUnit.SECONDS))
            assertTrue(engine.sessionStartedLatch.await(3, TimeUnit.SECONDS))

            // Trigger engine.push() which blocks on pushGate (simulating a long SenseVoice decode).
            audio.enqueueChunk(ShortArray(KeytaoSpeechContract.CHUNK_SAMPLES) { 4_000 })
            assertTrue(pushEntered.await(3, TimeUnit.SECONDS))

            val rmsBefore = serviceCb.rmsValues.size
            // While engine.push() is blocked, feed 12 audio chunks advancing the clock by 30 ms each.
            repeat(12) { idx ->
                clock.addAndGet(30L)
                val amp = if (idx % 2 == 0) 10_000.toShort() else 1_500.toShort()
                audio.enqueueChunk(ShortArray(KeytaoSpeechContract.CHUNK_SAMPLES) { amp })
                Thread.sleep(10)
            }
            // Wait briefly for the audio thread to drain the queued chunks.
            val deadline = System.currentTimeMillis() + 1_500L
            while (serviceCb.rmsValues.size < rmsBefore + 10 && System.currentTimeMillis() < deadline) {
                Thread.sleep(10)
            }
            val emittedWhileBlocked = serviceCb.rmsValues.size - rmsBefore
            assertTrue(
                "Expected >=10 audio-driven RMS updates while engine decode is blocked, got $emittedWhileBlocked",
                emittedWhileBlocked >= 10,
            )

            // Recognizer onUpdate must NOT emit onRms at all.
            val rmsBeforeEngineUpdate = serviceCb.rmsValues.size
            clock.addAndGet(200L)
            engine.activeListener?.onUpdate("测试", "", 0.95f, true, 0)
            assertEquals(
                "Recognizer onUpdate must never emit onRms",
                rmsBeforeEngineUpdate,
                serviceCb.rmsValues.size,
            )
        } finally {
            pushGate.countDown()
            controller.shutdown()
        }
    }
}
