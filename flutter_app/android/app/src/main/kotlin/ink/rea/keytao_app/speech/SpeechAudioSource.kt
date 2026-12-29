package ink.rea.keytao_app.speech

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioRecordingConfiguration
import android.media.MediaRecorder
import android.os.Build
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executor
import kotlin.math.sqrt

internal interface SpeechAudioSource {
    /**
     * Starts capturing 16 kHz mono 16-bit PCM. Called exclusively by the recording thread.
     * Implementations may check [isAborted] between setup steps to bail out before starting capture.
     */
    fun start(onSilenced: () -> Unit, isAborted: () -> Boolean) {
        start(onSilenced)
    }

    /** Starts capturing 16 kHz mono 16-bit PCM. Throws if audio capture cannot start. */
    fun start(onSilenced: () -> Unit)

    /**
     * Non-blocking read of up to [buffer.size] PCM16 samples into [buffer].
     * Called exclusively by the recording thread.
     * Returns >0 sample count, 0 if no samples are ready yet, [EOF] for clean stream end,
     * or a negative error code on audio capture failure.
     */
    fun read(buffer: ShortArray): Int

    /**
     * Stops recording and releases all native audio resources.
     * Called exclusively by the recording thread after [read] returns.
     */
    fun stopAndRelease()

    companion object {
        const val EOF = Int.MIN_VALUE

        fun computeRms(samples: ShortArray, length: Int): Float {
            if (length <= 0) return 0f
            var sumSq = 0.0
            for (i in 0 until length) {
                val s = samples[i] / 32768.0
                sumSq += s * s
            }
            return sqrt(sumSq / length).toFloat()
        }
    }
}

/**
 * Live microphone source backed by [AudioRecord].
 * Owned exclusively by the session's recording thread: [start], [read] (non-blocking),
 * and [stopAndRelease] all run sequentially on that single thread.
 */
internal class AndroidAudioRecordSource(
    private val callbackExecutor: Executor,
) : SpeechAudioSource {
    private var audioRecord: AudioRecord? = null
    private var recordingCallback: AudioManager.AudioRecordingCallback? = null

    override fun start(onSilenced: () -> Unit) {
        start(onSilenced) { false }
    }

    @SuppressLint("MissingPermission")
    override fun start(onSilenced: () -> Unit, isAborted: () -> Boolean) {
        if (isAborted()) return

        val sampleRate = KeytaoSpeechContract.SAMPLE_RATE_HZ
        val channelConfig = AudioFormat.CHANNEL_IN_MONO
        val encoding = AudioFormat.ENCODING_PCM_16BIT
        val minBytes = AudioRecord.getMinBufferSize(sampleRate, channelConfig, encoding)
        if (minBytes <= 0) {
            throw IllegalStateException("AudioRecord.getMinBufferSize failed: $minBytes")
        }
        val bufferBytes = maxOf(minBytes * 2, sampleRate * 2 / 5) // >= 200 ms PCM16
        val record = AudioRecord.Builder()
            .setAudioSource(MediaRecorder.AudioSource.VOICE_RECOGNITION)
            .setAudioFormat(
                AudioFormat.Builder()
                    .setSampleRate(sampleRate)
                    .setChannelMask(channelConfig)
                    .setEncoding(encoding)
                    .build(),
            )
            .setBufferSizeInBytes(bufferBytes)
            .build()

        if (record.state != AudioRecord.STATE_INITIALIZED) {
            runCatching { record.release() }
            throw IllegalStateException("AudioRecord failed to initialize")
        }
        audioRecord = record
        if (isAborted()) return

        val sessionId = record.audioSessionId
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val cb = object : AudioManager.AudioRecordingCallback() {
                override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) {
                    val mine = configs.firstOrNull { it.clientAudioSessionId == sessionId }
                    if (mine != null && mine.isClientSilenced) {
                        onSilenced()
                    }
                }
            }
            runCatching {
                record.registerAudioRecordingCallback(callbackExecutor, cb)
                recordingCallback = cb
            }
        }

        record.startRecording()
        if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
            throw IllegalStateException("AudioRecord did not enter RECORDSTATE_RECORDING")
        }
        if (isAborted()) return

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val silencedAtStart = runCatching {
                record.activeRecordingConfiguration?.isClientSilenced == true
            }.getOrDefault(false)
            if (silencedAtStart) {
                onSilenced()
            }
        }
    }

    override fun read(buffer: ShortArray): Int {
        val record = audioRecord ?: return AudioRecord.ERROR_INVALID_OPERATION
        return try {
            record.read(buffer, 0, buffer.size, AudioRecord.READ_NON_BLOCKING)
        } catch (_: Throwable) {
            AudioRecord.ERROR_INVALID_OPERATION
        }
    }

    override fun stopAndRelease() {
        val record = audioRecord ?: return
        val cb = recordingCallback
        audioRecord = null
        recordingCallback = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && cb != null) {
            runCatching { record.unregisterAudioRecordingCallback(cb) }
        }
        runCatching {
            if (record.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
                record.stop()
            }
        }
        runCatching { record.release() }
    }
}

/**
 * Debug-only audio source backed by a 16 kHz mono 16-bit PCM WAV file.
 * Streams chunks at real-time cadence and appends trailing silence so live partial updates
 * and the 2-second post-speech auto-stop behave identically to a live microphone.
 */
internal class WavSpeechAudioSource(
    private val wavFile: File,
    private val trailingSilenceMs: Int = 2_500,
    private val realTimePacing: Boolean = true,
) : SpeechAudioSource {
    private var samples: ShortArray = ShortArray(0)
    private var totalSamples: Int = 0
    private var position: Int = 0
    private var nextEmitAtNs: Long = 0L

    override fun start(onSilenced: () -> Unit) {
        samples = readPcm16Mono16kWav(wavFile)
        val silenceSamples = (trailingSilenceMs.coerceAtLeast(0).toLong() * KeytaoSpeechContract.SAMPLE_RATE_HZ / 1000L).toInt()
        totalSamples = samples.size + silenceSamples
        position = 0
        nextEmitAtNs = System.nanoTime()
    }

    override fun read(buffer: ShortArray): Int {
        if (position >= totalSamples) return SpeechAudioSource.EOF
        if (realTimePacing && System.nanoTime() < nextEmitAtNs) return 0
        val maxStep = if (realTimePacing) minOf(buffer.size, REAL_TIME_PACING_SAMPLES) else buffer.size
        val count = minOf(maxStep, totalSamples - position)
        for (i in 0 until count) {
            val idx = position + i
            buffer[i] = if (idx < samples.size) samples[idx] else 0
        }
        position += count
        if (realTimePacing) {
            val chunkNs = count.toLong() * 1_000_000_000L / KeytaoSpeechContract.SAMPLE_RATE_HZ
            nextEmitAtNs += chunkNs
        }
        return count
    }

    override fun stopAndRelease() {
        samples = ShortArray(0)
        totalSamples = 0
        position = 0
    }

    companion object {
        // ~30 ms chunks (~33 Hz) when pacing real-time WAV playback, matching live mic cadence.
        private const val REAL_TIME_PACING_SAMPLES = KeytaoSpeechContract.SAMPLE_RATE_HZ / 33

        fun readPcm16Mono16kWav(file: File): ShortArray {
            val bytes = file.readBytes()
            if (bytes.size < 44) throw IOException("WAV file too small: ${file.name}")
            val bb = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            if (String(bytes, 0, 4, Charsets.US_ASCII) != "RIFF" ||
                String(bytes, 8, 4, Charsets.US_ASCII) != "WAVE"
            ) {
                throw IOException("Not a RIFF/WAVE file: ${file.name}")
            }
            var offset = 12
            var channels = 0
            var sampleRate = 0
            var bitsPerSample = 0
            var audioFormat = 0
            var dataOffset = -1
            var dataLength = 0
            while (offset + 8 <= bytes.size) {
                val chunkId = String(bytes, offset, 4, Charsets.US_ASCII)
                val chunkSize = bb.getInt(offset + 4)
                val payloadStart = offset + 8
                if (chunkSize < 0 || payloadStart + chunkSize > bytes.size) break
                when (chunkId) {
                    "fmt " -> if (chunkSize >= 16) {
                        audioFormat = bb.getShort(payloadStart).toInt() and 0xFFFF
                        channels = bb.getShort(payloadStart + 2).toInt() and 0xFFFF
                        sampleRate = bb.getInt(payloadStart + 4)
                        bitsPerSample = bb.getShort(payloadStart + 14).toInt() and 0xFFFF
                    }
                    "data" -> {
                        dataOffset = payloadStart
                        dataLength = chunkSize
                        break
                    }
                }
                offset = payloadStart + chunkSize + (chunkSize and 1)
            }
            if (audioFormat != 1 || channels != 1 || sampleRate != KeytaoSpeechContract.SAMPLE_RATE_HZ || bitsPerSample != 16) {
                throw IOException(
                    "Expected 16 kHz mono PCM16 WAV (got fmt=$audioFormat ch=$channels rate=$sampleRate bits=$bitsPerSample)",
                )
            }
            if (dataOffset < 0 || dataLength <= 0) {
                throw IOException("WAV file missing PCM data chunk")
            }
            val sampleCount = dataLength / 2
            val pcm = ShortArray(sampleCount)
            for (i in 0 until sampleCount) {
                pcm[i] = bb.getShort(dataOffset + i * 2)
            }
            return pcm
        }
    }
}
