package ink.rea.keytao_app

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Debug
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.speech.RecognitionListener
import android.speech.SpeechRecognizer
import android.util.Log
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import ink.rea.keytao_app.speech.KeytaoSpeechContract
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * End-to-end instrumentation test exercising the isolated `:speech` process with the real
 * SenseVoiceSmall GGUF model and `zh.wav` via the debug-only audio-source seam.
 */
@RunWith(AndroidJUnit4::class)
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
        val model = KeytaoVoiceSupport.resolveSenseVoiceModel(context)
        assumeTrue("SenseVoice model must be installed in no_backup/speech-models before running", model != null)
        assumeTrue("Test WAV file must exist at $wavPath", wavFile.isFile)

        assertTrue(
            "libkeytao_speech.so must be packaged for this ABI",
            KeytaoVoiceSupport.isSenseVoiceNativeAvailable(context),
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
