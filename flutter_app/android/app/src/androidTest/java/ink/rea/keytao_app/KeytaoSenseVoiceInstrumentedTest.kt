package ink.rea.keytao_app

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Debug
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.graphics.RectF
import android.speech.RecognitionListener
import android.speech.SpeechRecognizer
import android.util.Log
import android.view.MotionEvent
import android.view.View
import android.view.accessibility.AccessibilityEvent
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import ink.rea.keytao_app.speech.KeytaoSpeechContract
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * End-to-end instrumentation test exercising the isolated `:speech` process with the real
 * SenseVoiceSmall GGUF model and `zh.wav` via the debug-only audio-source seam.
 */
class KeytaoSenseVoiceInstrumentedTest {

    private data class DictationRun(
        val readyAtMs: Long,
        val firstPartialAtMs: Long,
        val endOfSpeechAtMs: Long,
        val resultAtMs: Long,
        val partials: List<String>,
        val finalText: String?,
        val errorCode: Int?,
    )

    @Test
    fun senseVoiceRunsInIsolatedSpeechProcessWithPartialsAndExitsAfter60s() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val args = InstrumentationRegistry.getArguments()
        val wavPath = args.getString("speechWavPath")
            ?: File(context.cacheDir, "speech-test/zh.wav").absolutePath
        val wavFile = File(wavPath)
        val model = KeytaoVoiceSupport.resolveOfflineModel(context, OfflineVoiceEngine.SENSEVOICE)
        assumeTrue("SenseVoice model must be installed in no_backup/speech-models before running", model != null)
        assumeTrue("Test WAV file must exist at $wavPath", wavFile.isFile)

        assertTrue(
            "libkeytao_speech.so must be packaged for this ABI",
            KeytaoVoiceSupport.isOfflineSpeechNativeAvailable(context),
        )
        assertFalse(
            "libkeytao_speech.so must never be loaded in client/IME process before start",
            isLibraryMappedInSelf("libkeytao_speech.so"),
        )

        KeytaoVoiceSupport.setVoiceEngine(context, KeytaoVoiceSupport.senseVoiceEngineId)
        val clientRssBeforeKb = readSelfVmRssKb()

        // 1) Cold start (binds :speech and opens GGUF model).
        val cold = runDictation(context, wavFile.absolutePath)
        assertTrue(
            "Cold start must succeed without error (err=${cold.errorCode})",
            cold.errorCode == null,
        )
        assertTrue(
            "Cold start must emit partial results before final result",
            cold.partials.isNotEmpty() && cold.firstPartialAtMs in 1..cold.resultAtMs,
        )
        assertTrue(
            "Unexpected cold transcription: ${cold.finalText}",
            cold.finalText in expectedZhTexts,
        )
        assertFalse(
            "libkeytao_speech.so must stay out of client process maps after cold run",
            isLibraryMappedInSelf("libkeytao_speech.so"),
        )
        val speechPidCold = findSpeechProcessPid(context)
        assertNotNull(":speech process must be alive right after cold dictation", speechPidCold)
        val speechPssKb = readProcessPssKb(context, speechPidCold!!)

        // 2) Warm start (reuses bound :speech process and already-mapped model).
        val warm = runDictation(context, wavFile.absolutePath)
        assertTrue(
            "Warm start must succeed without error (err=${warm.errorCode})",
            warm.errorCode == null,
        )
        assertTrue(
            "Warm start must emit partial results before final result",
            warm.partials.isNotEmpty() && warm.firstPartialAtMs in 1..warm.resultAtMs,
        )
        assertTrue(
            "Unexpected warm transcription: ${warm.finalText}",
            warm.finalText in expectedZhTexts,
        )
        val speechPidWarm = findSpeechProcessPid(context)
        assertTrue(
            "Warm start must reuse the same :speech process (cold=$speechPidCold warm=$speechPidWarm)",
            speechPidCold == speechPidWarm,
        )

        val clientRssAfterKb = readSelfVmRssKb()
        val clientDeltaKb = clientRssAfterKb - clientRssBeforeKb
        assertTrue(
            "Client process RSS must stay free of the ~295 MB model (before=${clientRssBeforeKb}KB after=${clientRssAfterKb}KB delta=${clientDeltaKb}KB)",
            clientDeltaKb < 32_768L,
        )

        Log.i(
            tag,
            "BENCH cold_first_partial_ms=${cold.firstPartialAtMs - cold.readyAtMs} " +
                "cold_final_after_end_ms=${cold.resultAtMs - cold.endOfSpeechAtMs} " +
                "warm_first_partial_ms=${warm.firstPartialAtMs - warm.readyAtMs} " +
                "warm_final_after_end_ms=${warm.resultAtMs - warm.endOfSpeechAtMs} " +
                "client_rss_before_kb=$clientRssBeforeKb client_rss_after_kb=$clientRssAfterKb " +
                "speech_pss_kb=$speechPssKb cold_partials=${cold.partials.size} warm_partials=${warm.partials.size} " +
                "text=${warm.finalText}",
        )

        // 3) Wait for 60 s idle unbind -> :speech process must exit and free its RAM.
        val waitDeadline = SystemClock.elapsedRealtime() + 72_000L
        var speechGone = false
        while (SystemClock.elapsedRealtime() < waitDeadline) {
            if (findSpeechProcessPid(context) == null) {
                speechGone = true
                break
            }
            Thread.sleep(1_000L)
        }
        assertTrue(":speech process must exit after 60 s idle unbind", speechGone)
        Log.i(tag, "BENCH speech_exited_after_60s=true")
    }

    @Test
    fun senseVoiceTwentyDictationsSmoothLevelAndIsolatedKeyboardRedraw() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = ApplicationProvider.getApplicationContext<Context>()
        val args = InstrumentationRegistry.getArguments()
        val wavPath = args.getString("speechWavPath")
            ?: File(context.cacheDir, "speech-test/zh.wav").absolutePath
        val wavFile = File(wavPath)
        val dictationCount = (args.getString("dictationCount")?.toIntOrNull() ?: 20).coerceAtLeast(1)
        val holdAfterMs = (args.getString("holdAfterMs")?.toLongOrNull() ?: 0L).coerceAtLeast(0L)
        val model = KeytaoVoiceSupport.resolveOfflineModel(context, OfflineVoiceEngine.SENSEVOICE)
        assumeTrue("SenseVoice model must be installed in no_backup/speech-models before running", model != null)
        assumeTrue("Test WAV file must exist at $wavPath", wavFile.isFile)

        KeytaoVoiceSupport.setVoiceEngine(context, KeytaoVoiceSupport.senseVoiceEngineId)
        val intent = Intent(context, KeytaoVoiceBenchActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val activity = instrumentation.startActivitySync(intent) as KeytaoVoiceBenchActivity
        try {
            val layoutReady = CountDownLatch(1)
            val mainHandler = Handler(Looper.getMainLooper())
            mainHandler.post {
                val v = activity.keyboardView
                if (v.width > 0 && v.height > 0) {
                    layoutReady.countDown()
                } else {
                    v.viewTreeObserver.addOnGlobalLayoutListener(
                        object : android.view.ViewTreeObserver.OnGlobalLayoutListener {
                            override fun onGlobalLayout() {
                                if (v.width > 0 && v.height > 0) {
                                    v.viewTreeObserver.removeOnGlobalLayoutListener(this)
                                    layoutReady.countDown()
                                }
                            }
                        },
                    )
                }
            }
            assertTrue("Keyboard bench activity must lay out", layoutReady.await(10, TimeUnit.SECONDS))
            // Let initial frames settle before resetting gfxinfo on the host.
            Thread.sleep(300L)
            Log.i(tag, "BENCH20_READY pid=${android.os.Process.myPid()}")
            Thread.sleep(300L)

            val allGapsMs = mutableListOf<Long>()
            var totalRmsUpdates = 0
            var totalKeyboardDirtyOnRms = 0
            var speechPidFirst: Int? = null
            val firstPartialLatencies = mutableListOf<Long>()
            val finalAfterEndLatencies = mutableListOf<Long>()
            val totalDurations = mutableListOf<Long>()

            for (runIndex in 1..dictationCount) {
                val run = runDictationWithKeyboard(
                    context = context,
                    wavPath = wavFile.absolutePath,
                    keyboardView = activity.keyboardView,
                    voiceBar = activity.keyboardHost.voiceBarView,
                )
                assertTrue(
                    "Run #$runIndex must succeed without error (err=${run.errorCode})",
                    run.errorCode == null,
                )
                assertTrue(
                    "Run #$runIndex must emit partials (count=${run.partials.size})",
                    run.partials.isNotEmpty() && run.firstPartialAtMs in 1..run.resultAtMs,
                )
                assertTrue(
                    "Run #$runIndex unexpected transcription: ${run.finalText}",
                    run.finalText in expectedZhTexts,
                )

                val gaps = mutableListOf<Long>()
                for (i in 1 until run.rmsTimestampsMs.size) {
                    gaps.add(run.rmsTimestampsMs[i] - run.rmsTimestampsMs[i - 1])
                }
                allGapsMs.addAll(gaps)
                totalRmsUpdates += run.rmsTimestampsMs.size
                totalKeyboardDirtyOnRms += run.keyboardDirtyOnRms

                val firstPartialMs = run.firstPartialAtMs - run.readyAtMs
                val finalAfterEndMs = run.resultAtMs - run.endOfSpeechAtMs
                val totalMs = run.resultAtMs - run.readyAtMs
                firstPartialLatencies.add(firstPartialMs)
                finalAfterEndLatencies.add(finalAfterEndMs)
                totalDurations.add(totalMs)

                val speechPid = findSpeechProcessPid(context)
                assertNotNull("Run #$runIndex :speech process must stay alive", speechPid)
                if (speechPidFirst == null) speechPidFirst = speechPid
                assertTrue(
                    "Run #$runIndex must reuse the same :speech process (first=$speechPidFirst now=$speechPid)",
                    speechPid == speechPidFirst,
                )

                val clientRssKb = readSelfVmRssKb()
                val clientThreads = readSelfThreads()
                val clientFds = readSelfFdCount()
                val speechPssKb = readProcessPssKb(context, speechPid!!)
                val runMaxGap = gaps.maxOrNull() ?: -1L
                val runMedGap = percentile(gaps, 0.50)

                Log.i(
                    tag,
                    "BENCH20_RUN run=$runIndex rms_n=${run.rmsTimestampsMs.size} " +
                        "gap_med_ms=$runMedGap gap_max_ms=$runMaxGap " +
                        "kb_dirty_on_rms=${run.keyboardDirtyOnRms} " +
                        "first_partial_ms=$firstPartialMs final_after_end_ms=$finalAfterEndMs total_ms=$totalMs " +
                        "client_rss_kb=$clientRssKb client_threads=$clientThreads client_fds=$clientFds " +
                        "speech_pid=$speechPid speech_pss_kb=$speechPssKb",
                )
            }

            val allMedGap = percentile(allGapsMs, 0.50)
            val allP95Gap = percentile(allGapsMs, 0.95)
            val allMaxGap = allGapsMs.maxOrNull() ?: -1L
            Log.i(
                tag,
                "BENCH20_SUMMARY runs=$dictationCount total_rms=$totalRmsUpdates " +
                    "gap_med_ms=$allMedGap gap_p95_ms=$allP95Gap gap_max_ms=$allMaxGap " +
                    "kb_dirty_on_rms=$totalKeyboardDirtyOnRms " +
                    "run1_first_ms=${firstPartialLatencies.first()} runN_first_ms=${firstPartialLatencies.last()} " +
                    "run1_final_ms=${finalAfterEndLatencies.first()} runN_final_ms=${finalAfterEndLatencies.last()} " +
                    "run1_total_ms=${totalDurations.first()} runN_total_ms=${totalDurations.last()}",
            )

            if (holdAfterMs > 0L) {
                Log.i(tag, "BENCH20_HOLD_START hold_ms=$holdAfterMs")
                Thread.sleep(holdAfterMs)
            }

            assertTrue(
                "Level updates must never dirty KeytaoKeyboardView (dirty=$totalKeyboardDirtyOnRms)",
                totalKeyboardDirtyOnRms == 0,
            )
            assertTrue(
                "Median level gap must be <= 45 ms (got ${allMedGap}ms across ${allGapsMs.size} gaps)",
                allGapsMs.isNotEmpty() && allMedGap <= 45L,
            )
            assertTrue(
                "p95 level gap must stay smooth during decoding (got ${allP95Gap}ms, max ${allMaxGap}ms)",
                allP95Gap <= 100L && allMaxGap <= 250L,
            )
        } finally {
            instrumentation.runOnMainSync {
                activity.finish()
            }
        }
    }

    @Test
    fun voiceBarTalkBackTwoFingerHeightAndFloatingCloseCircle() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = ApplicationProvider.getApplicationContext<Context>()
        val launchIntent = Intent(context, KeytaoVoiceBenchActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }
        val activity = instrumentation.startActivitySync(launchIntent) as KeytaoVoiceBenchActivity
        try {
            instrumentation.waitForIdleSync()
            val host = activity.keyboardHost
            val keyboardView = activity.keyboardView
            val voiceBar = host.voiceBarView

            // 1. Finding 5 (TalkBack): during voice input, keyboard + one-handed switch are hidden
            //    from TalkBack and ONLY voiceBar ("停止语音输入") is exposed; ending returns focus.
            val restoredFocus = AtomicBoolean(false)
            instrumentation.runOnMainSync {
                host.updatePresentation(
                    nextState = KeyboardLayoutState(
                        mode = KeyboardLayoutMode.ONE_HANDED,
                        floatingScale = 1f,
                        oneHandedSide = KeyboardSide.RIGHT,
                    ),
                    marginDp = 8f,
                    normalHeightDp = 300f,
                    safeBottomInsetDp = 0f,
                    isLandscape = false,
                    theme = KeytaoImeTheme.fallback(context),
                )
                keyboardView.updateVoiceInput(
                    available = true,
                    privacyAllowed = true,
                    permanentlyDenied = false,
                    voiceState = KeytaoVoiceInput.State.RECORDING,
                )
                host.measure(
                    View.MeasureSpec.makeMeasureSpec(host.width.coerceAtLeast(1080), View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(host.height.coerceAtLeast(900), View.MeasureSpec.EXACTLY),
                )
                host.layout(0, 0, host.measuredWidth, host.measuredHeight)

                assertEquals(View.VISIBLE, voiceBar.visibility)
                assertEquals("停止语音输入", voiceBar.contentDescription)
                assertEquals(
                    View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS,
                    keyboardView.importantForAccessibility,
                )
                var accessibleVisibleChildren = 0
                for (i in 0 until host.childCount) {
                    val c = host.getChildAt(i)
                    if (c.visibility == View.VISIBLE &&
                        c.importantForAccessibility != View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS &&
                        c.importantForAccessibility != View.IMPORTANT_FOR_ACCESSIBILITY_NO
                    ) {
                        accessibleVisibleChildren += 1
                    }
                }
                assertEquals("Only voiceBarView may be accessible during voice", 1, accessibleVisibleChildren)

                keyboardView.accessibilityDelegate = object : View.AccessibilityDelegate() {
                    override fun sendAccessibilityEvent(hostView: View, eventType: Int) {
                        if (eventType == AccessibilityEvent.TYPE_VIEW_FOCUSED ||
                            eventType == AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUSED
                        ) {
                            restoredFocus.set(true)
                        }
                        super.sendAccessibilityEvent(hostView, eventType)
                    }
                }

                keyboardView.updateVoiceInput(
                    available = true,
                    privacyAllowed = true,
                    permanentlyDenied = false,
                    voiceState = KeytaoVoiceInput.State.IDLE,
                )
                assertEquals(View.GONE, voiceBar.visibility)
                assertEquals(View.IMPORTANT_FOR_ACCESSIBILITY_AUTO, keyboardView.importantForAccessibility)
            }
            assertTrue("TalkBack focus must return to KeytaoKeyboardView after voice ends", restoredFocus.get())

            // 2. Finding 7a: two-finger ACTION_POINTER_DOWN on X cancels.
            val cancelCount = AtomicInteger(0)
            val stopCount = AtomicInteger(0)
            instrumentation.runOnMainSync {
                voiceBar.listener = object : KeytaoVoiceBarView.Listener {
                    override fun onCancelRequested() { cancelCount.incrementAndGet() }
                    override fun onStopRequested() { stopCount.incrementAndGet() }
                }
                keyboardView.updateVoiceInput(
                    available = true,
                    privacyAllowed = true,
                    permanentlyDenied = false,
                    voiceState = KeytaoVoiceInput.State.RECORDING,
                )
                host.measure(
                    View.MeasureSpec.makeMeasureSpec(host.width.coerceAtLeast(1080), View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(host.height.coerceAtLeast(900), View.MeasureSpec.EXACTLY),
                )
                host.layout(0, 0, host.measuredWidth, host.measuredHeight)

                val closeRect = RectF()
                voiceBar.copyCloseRect(closeRect)
                val now = SystemClock.uptimeMillis()
                val down = MotionEvent.obtain(now, now, MotionEvent.ACTION_DOWN, closeRect.left * 0.4f, closeRect.centerY(), 0)
                voiceBar.onTouchEvent(down)
                down.recycle()
                assertEquals(1, stopCount.get())

                keyboardView.updateVoiceInput(
                    available = true,
                    privacyAllowed = true,
                    permanentlyDenied = false,
                    voiceState = KeytaoVoiceInput.State.TRANSCRIBING,
                )
                val props = arrayOf(
                    MotionEvent.PointerProperties().apply { id = 0; toolType = MotionEvent.TOOL_TYPE_FINGER },
                    MotionEvent.PointerProperties().apply { id = 1; toolType = MotionEvent.TOOL_TYPE_FINGER },
                )
                val coords = arrayOf(
                    MotionEvent.PointerCoords().apply { x = closeRect.left * 0.4f; y = closeRect.centerY() },
                    MotionEvent.PointerCoords().apply { x = closeRect.centerX(); y = closeRect.centerY() },
                )
                val ptrDown = MotionEvent.obtain(
                    now,
                    now + 10L,
                    MotionEvent.ACTION_POINTER_DOWN or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT),
                    2,
                    props,
                    coords,
                    0,
                    0,
                    1f,
                    1f,
                    0,
                    0,
                    0,
                    0,
                )
                voiceBar.onTouchEvent(ptrDown)
                ptrDown.recycle()
                assertEquals("Second finger on X must cancel", 1, cancelCount.get())
            }

            // 3. Finding 7b: config change updates bar height while recording.
            instrumentation.runOnMainSync {
                keyboardView.updateVoiceInput(
                    available = true,
                    privacyAllowed = true,
                    permanentlyDenied = false,
                    voiceState = KeytaoVoiceInput.State.RECORDING,
                )
                val initialHeight = voiceBar.height
                val nextConfig = keyboardView.currentConfig().copy(candidateBarHeightDp = 64)
                keyboardView.updateConfig(nextConfig)
                host.measure(
                    View.MeasureSpec.makeMeasureSpec(host.width.coerceAtLeast(1080), View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(host.height.coerceAtLeast(900), View.MeasureSpec.EXACTLY),
                )
                host.layout(0, 0, host.measuredWidth, host.measuredHeight)
                assertEquals(64f, voiceBar.currentBarHeightDp(), 0.01f)
                assertTrue("Voice bar pixel height must grow after updateConfig ($initialHeight -> ${voiceBar.height})", voiceBar.height > initialHeight)
            }

            // 4. Finding 7c: floating 18 dp resize edge yields to X inside its drawn circle.
            instrumentation.runOnMainSync {
                val baseConfig = keyboardView.currentConfig().copy(candidateBarHeightDp = 38)
                keyboardView.updateConfig(baseConfig)
                host.updatePresentation(
                    nextState = KeyboardLayoutState(mode = KeyboardLayoutMode.FLOATING, floatingScale = 0.78f),
                    marginDp = 8f,
                    normalHeightDp = 300f,
                    safeBottomInsetDp = 0f,
                    isLandscape = false,
                    theme = KeytaoImeTheme.fallback(context),
                )
                host.measure(
                    View.MeasureSpec.makeMeasureSpec(host.width.coerceAtLeast(1080), View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(host.height.coerceAtLeast(900), View.MeasureSpec.EXACTLY),
                )
                host.layout(0, 0, host.measuredWidth, host.measuredHeight)

                val closeRect = RectF()
                voiceBar.copyCloseRect(closeRect)
                val now = SystemClock.uptimeMillis()
                // Inside X's drawn circle AND inside the 18 dp top edge band -> X must win (not intercepted).
                val insideCircleX = voiceBar.x + closeRect.centerX()
                val insideCircleTopY = voiceBar.y + closeRect.top + closeRect.height() * 0.25f
                val downInCircle = MotionEvent.obtain(now, now, MotionEvent.ACTION_DOWN, insideCircleX, insideCircleTopY, 0)
                val interceptedInCircle = host.onInterceptTouchEvent(downInCircle)
                downInCircle.recycle()
                assertFalse("Floating resize must not intercept inside X's drawn circle", interceptedInCircle)

                // Outer top-right corner outside X's circle -> floating resize still intercepts.
                val cornerX = keyboardView.right - 2f
                val cornerY = keyboardView.top + 2f
                val downCorner = MotionEvent.obtain(now + 20L, now + 20L, MotionEvent.ACTION_DOWN, cornerX, cornerY, 0)
                val interceptedCorner = host.onInterceptTouchEvent(downCorner)
                downCorner.recycle()
                assertTrue("Floating resize must still win at outer corner outside X's circle", interceptedCorner)
            }
        } finally {
            instrumentation.runOnMainSync {
                activity.finish()
            }
        }
    }

    private data class BenchDictationRun(
        val readyAtMs: Long,
        val firstPartialAtMs: Long,
        val endOfSpeechAtMs: Long,
        val resultAtMs: Long,
        val partials: List<String>,
        val finalText: String?,
        val errorCode: Int?,
        val rmsTimestampsMs: List<Long>,
        val keyboardDirtyOnRms: Int,
    )

    private fun runDictationWithKeyboard(
        context: Context,
        wavPath: String,
        keyboardView: KeytaoKeyboardView,
        voiceBar: KeytaoVoiceBarView,
    ): BenchDictationRun {
        val mainHandler = Handler(Looper.getMainLooper())
        val done = CountDownLatch(1)
        val readyAt = AtomicLong(0L)
        val firstPartialAt = AtomicLong(0L)
        val endAt = AtomicLong(0L)
        val resultAt = AtomicLong(0L)
        val partials = CopyOnWriteArrayList<String>()
        val rmsTimestamps = CopyOnWriteArrayList<Long>()
        val dirtyCount = java.util.concurrent.atomic.AtomicInteger(0)
        val finalText = AtomicReference<String?>(null)
        val errorCode = AtomicReference<Int?>(null)
        val recognizerRef = AtomicReference<KeytaoVoiceRecognizer?>(null)

        mainHandler.post {
            keyboardView.updateVoiceInput(
                available = true,
                privacyAllowed = true,
                permanentlyDenied = false,
                voiceState = KeytaoVoiceInput.State.RECORDING,
            )
            val recognizer = KeytaoVoiceSupport.createRecognizer(context)
            recognizerRef.set(recognizer)
            recognizer.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {
                    readyAt.compareAndSet(0L, SystemClock.elapsedRealtime())
                }

                override fun onBeginningOfSpeech() {}

                override fun onRmsChanged(rmsdB: Float) {
                    rmsTimestamps.add(SystemClock.elapsedRealtime())
                    val wasDirty = keyboardView.isDirty
                    voiceBar.updateVoiceLevel(rmsdB)
                    if (!wasDirty && keyboardView.isDirty) {
                        dirtyCount.incrementAndGet()
                    }
                }

                override fun onBufferReceived(buffer: ByteArray?) {}

                override fun onEndOfSpeech() {
                    endAt.compareAndSet(0L, SystemClock.elapsedRealtime())
                    keyboardView.updateVoiceInput(
                        available = true,
                        privacyAllowed = true,
                        permanentlyDenied = false,
                        voiceState = KeytaoVoiceInput.State.TRANSCRIBING,
                    )
                }

                override fun onPartialResults(partialResults: Bundle?) {
                    val fixed = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull().orEmpty()
                    val open = partialResults?.getStringArrayList(KeytaoSpeechContract.EXTRA_UNSTABLE_TEXT)?.firstOrNull().orEmpty()
                    val combined = fixed + open
                    if (combined.isNotEmpty()) {
                        firstPartialAt.compareAndSet(0L, SystemClock.elapsedRealtime())
                        partials.add(combined)
                    }
                }

                override fun onResults(results: Bundle?) {
                    resultAt.set(SystemClock.elapsedRealtime())
                    finalText.set(results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull())
                    keyboardView.updateVoiceInput(
                        available = true,
                        privacyAllowed = true,
                        permanentlyDenied = false,
                        voiceState = KeytaoVoiceInput.State.IDLE,
                    )
                    done.countDown()
                }

                override fun onError(error: Int) {
                    resultAt.set(SystemClock.elapsedRealtime())
                    errorCode.set(error)
                    keyboardView.updateVoiceInput(
                        available = true,
                        privacyAllowed = true,
                        permanentlyDenied = false,
                        voiceState = KeytaoVoiceInput.State.IDLE,
                    )
                    done.countDown()
                }

                override fun onEvent(eventType: Int, params: Bundle?) {}
            })
            val intent = Intent().apply {
                putExtra(KeytaoSpeechContract.KEY_TEST_AUDIO_PATH, wavPath)
            }
            recognizer.startListening(intent)
        }

        val completed = done.await(45, TimeUnit.SECONDS)
        val destroyLatch = CountDownLatch(1)
        mainHandler.post {
            runCatching { recognizerRef.get()?.destroy() }
            destroyLatch.countDown()
        }
        destroyLatch.await(5, TimeUnit.SECONDS)
        assertTrue("Dictation timed out waiting for result", completed)
        return BenchDictationRun(
            readyAtMs = readyAt.get(),
            firstPartialAtMs = firstPartialAt.get(),
            endOfSpeechAtMs = endAt.get(),
            resultAtMs = resultAt.get(),
            partials = partials.toList(),
            finalText = finalText.get(),
            errorCode = errorCode.get(),
            rmsTimestampsMs = rmsTimestamps.toList(),
            keyboardDirtyOnRms = dirtyCount.get(),
        )
    }

    private fun percentile(values: List<Long>, p: Double): Long {
        if (values.isEmpty()) return -1L
        val sorted = values.sorted()
        val idx = ((sorted.size - 1) * p).toInt().coerceIn(0, sorted.lastIndex)
        return sorted[idx]
    }

    private fun readSelfThreads(): Int {
        return runCatching {
            File("/proc/self/status").useLines { lines ->
                lines.firstOrNull { it.startsWith("Threads:") }
                    ?.removePrefix("Threads:")
                    ?.trim()
                    ?.toIntOrNull() ?: -1
            }
        }.getOrDefault(-1)
    }

    private fun readSelfFdCount(): Int {
        return runCatching { File("/proc/self/fd").list()?.size ?: -1 }.getOrDefault(-1)
    }

    private fun runDictation(context: Context, wavPath: String): DictationRun {
        val mainHandler = Handler(Looper.getMainLooper())
        val done = CountDownLatch(1)
        val readyAt = AtomicLong(0L)
        val firstPartialAt = AtomicLong(0L)
        val endAt = AtomicLong(0L)
        val resultAt = AtomicLong(0L)
        val partials = CopyOnWriteArrayList<String>()
        val finalText = AtomicReference<String?>(null)
        val errorCode = AtomicReference<Int?>(null)
        val recognizerRef = AtomicReference<KeytaoVoiceRecognizer?>(null)

        mainHandler.post {
            val recognizer = KeytaoVoiceSupport.createRecognizer(context)
            recognizerRef.set(recognizer)
            recognizer.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {
                    readyAt.compareAndSet(0L, SystemClock.elapsedRealtime())
                }

                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {}
                override fun onBufferReceived(buffer: ByteArray?) {}

                override fun onEndOfSpeech() {
                    endAt.compareAndSet(0L, SystemClock.elapsedRealtime())
                }

                override fun onPartialResults(partialResults: Bundle?) {
                    val fixed = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull().orEmpty()
                    val open = partialResults?.getStringArrayList(KeytaoSpeechContract.EXTRA_UNSTABLE_TEXT)?.firstOrNull().orEmpty()
                    val combined = fixed + open
                    if (combined.isNotEmpty()) {
                        firstPartialAt.compareAndSet(0L, SystemClock.elapsedRealtime())
                        partials.add(combined)
                    }
                }

                override fun onResults(results: Bundle?) {
                    resultAt.set(SystemClock.elapsedRealtime())
                    finalText.set(results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull())
                    done.countDown()
                }

                override fun onError(error: Int) {
                    resultAt.set(SystemClock.elapsedRealtime())
                    errorCode.set(error)
                    done.countDown()
                }

                override fun onEvent(eventType: Int, params: Bundle?) {}
            })
            val intent = Intent().apply {
                putExtra(KeytaoSpeechContract.KEY_TEST_AUDIO_PATH, wavPath)
            }
            recognizer.startListening(intent)
        }

        val completed = done.await(45, TimeUnit.SECONDS)
        val destroyLatch = CountDownLatch(1)
        mainHandler.post {
            runCatching { recognizerRef.get()?.destroy() }
            destroyLatch.countDown()
        }
        destroyLatch.await(5, TimeUnit.SECONDS)
        assertTrue("Dictation timed out waiting for result", completed)
        return DictationRun(
            readyAtMs = readyAt.get(),
            firstPartialAtMs = firstPartialAt.get(),
            endOfSpeechAtMs = endAt.get(),
            resultAtMs = resultAt.get(),
            partials = partials.toList(),
            finalText = finalText.get(),
            errorCode = errorCode.get(),
        )
    }

    private fun isLibraryMappedInSelf(libName: String): Boolean {
        return runCatching {
            File("/proc/self/maps").useLines { lines ->
                lines.any { it.contains(libName) }
            }
        }.getOrDefault(false)
    }

    private fun readSelfVmRssKb(): Long {
        return runCatching {
            File("/proc/self/status").useLines { lines ->
                lines.firstOrNull { it.startsWith("VmRSS:") }
                    ?.removePrefix("VmRSS:")
                    ?.trim()
                    ?.split(Regex("\\s+"))
                    ?.firstOrNull()
                    ?.toLongOrNull() ?: 0L
            }
        }.getOrDefault(0L)
    }

    private fun findSpeechProcessPid(context: Context): Int? {
        val am = context.getSystemService(ActivityManager::class.java) ?: return null
        val targetName = "${context.packageName}:speech"
        return am.runningAppProcesses?.firstOrNull { it.processName == targetName }?.pid
    }

    private fun readProcessPssKb(context: Context, pid: Int): Int {
        val am = context.getSystemService(ActivityManager::class.java) ?: return -1
        return runCatching {
            val info: Array<Debug.MemoryInfo> = am.getProcessMemoryInfo(intArrayOf(pid))
            info.firstOrNull()?.totalPss ?: -1
        }.getOrDefault(-1)
    }

    companion object {
        private const val tag = "KeytaoSenseVoiceTest"
        private val expectedZhTexts = setOf(
            "开饭时间早上9点至下午5点。",
            "开放时间早上9点至下午5点。",
        )
    }
}
