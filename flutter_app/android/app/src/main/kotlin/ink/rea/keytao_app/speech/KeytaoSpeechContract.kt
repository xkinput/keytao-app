package ink.rea.keytao_app.speech

import android.content.ComponentCallbacks2
import kotlin.math.log10

internal data class SpeechModelSpec(
    val path: String,
    val version: String,
)

internal object KeytaoSpeechContract {
    // Client (:ime) -> Service (:speech)
    const val MSG_START = 1
    const val MSG_STOP = 2
    const val MSG_CANCEL = 3

    // Service (:speech) -> Client (:ime)
    const val MSG_READY = 101
    const val MSG_RMS = 102
    const val MSG_BEGINNING_OF_SPEECH = 103
    const val MSG_PARTIAL = 104
    const val MSG_END_OF_SPEECH = 105
    const val MSG_RESULT = 106
    const val MSG_ERROR = 107

    const val KEY_SESSION_ID = "session_id"
    const val KEY_MODEL_PATH = "model_path"
    const val KEY_MODEL_VERSION = "model_version"
    const val KEY_FIXED = "fixed"
    const val KEY_OPEN = "open"
    const val KEY_TEXT = "text"
    const val KEY_RMS_DB = "rms_db"
    const val KEY_ERROR_CODE = "error_code"

    // Debug-only instrumentation seam for replacing the microphone with a local WAV file.
    // Strictly ignored unless ApplicationInfo.FLAG_DEBUGGABLE is set.
    const val KEY_TEST_AUDIO_PATH = "test_audio_path"
    const val EXTRA_UNSTABLE_TEXT = "android.speech.extra.UNSTABLE_TEXT"

    const val IDLE_UNBIND_DELAY_MS = 60_000L
    const val SAMPLE_RATE_HZ = 16_000
    const val CHUNK_SAMPLES = 640 // 40 ms max read at 16 kHz
    const val MAX_PRELOAD_BUFFER_SAMPLES = SAMPLE_RATE_HZ * 30 // 30 s
    const val MAX_SESSION_SAMPLES = SAMPLE_RATE_HZ * 300 // 5 minutes
    const val SPEECH_PAUSE_END_MS = 2_000
    const val NO_SPEECH_END_MS = 6_000
    const val AUDIO_STALL_TIMEOUT_MS = 1_000L
    const val AUDIO_POLL_PAUSE_MS = 10L
    const val STOP_TAIL_MS = 150L
    const val SILENCED_ZERO_SAMPLES = SAMPLE_RATE_HZ * 2 // 2 s of all-zero PCM
    const val RMS_EMIT_MIN_INTERVAL_MS = 25L

    fun levelToRmsDb(level: Float): Float {
        if (!level.isFinite() || level <= 0f) return -2f
        val db = 20f * log10(level.coerceAtLeast(1e-4f))
        val normalized = ((db + 50f) / 40f).coerceIn(0f, 1f)
        return normalized * 12f - 2f
    }

    fun combinePartialText(fixed: String, open: String): String = fixed + open

    @Suppress("DEPRECATION")
    fun isCriticalTrimLevel(level: Int): Boolean {
        return level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL ||
            level >= ComponentCallbacks2.TRIM_MEMORY_COMPLETE
    }
}
