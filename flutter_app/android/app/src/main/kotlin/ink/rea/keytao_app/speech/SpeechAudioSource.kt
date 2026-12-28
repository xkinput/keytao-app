package ink.rea.keytao_app.speech

import android.annotation.SuppressLint
import android.content.Context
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
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.sqrt

internal interface SpeechAudioSource {
    /** Starts capturing 16 kHz mono 16-bit PCM. Throws if audio capture cannot start. */
    fun start(onSilenced: () -> Unit)

    /**
     * Reads up to [buffer.size] PCM16 samples into [buffer].
     * Returns >0 sample count, 0 if no samples ready yet, [EOF] for clean stream end,
     * or a negative error code on audio capture failure.
     */
    fun read(buffer: ShortArray): Int

    /** Stops recording and releases all native audio resources. Safe to call from any thread and repeatedly. */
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

internal class AndroidAudioRecordSource(
    private val context: Context,
    private val callbackExecutor: Executor,
) : SpeechAudioSource {
    private val lock = Any()
    private val released = AtomicBoolean(false)
    private var audioRecord: AudioRecord? = null
    private var recordingCallback: AudioManager.AudioRecordingCallback? = null

    @SuppressLint("MissingPermission")
    override fun start(onSilenced: () -> Unit) {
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

        val sessionId = record.audioSessionId
        var registeredCallback: AudioManager.AudioRecordingCallback? = null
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
                registeredCallback = cb
            }
        }

        synchronized(lock) {
            if (released.get()) {
                val cb = registeredCallback
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && cb != null) {
                    runCatching { record.unregisterAudioRecordingCallback(cb) }
                }
                runCatching { record.release() }
                throw IllegalStateException("Audio source stopped before start completed")
            }
            audioRecord = record
            recordingCallback = registeredCallback
        }

        try {
            record.startRecording()
            if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                throw IllegalStateException("AudioRecord did not enter RECORDSTATE_RECORDING")
            }
        } catch (t: Throwable) {
            stopAndRelease()
            throw t
        }
    }

    override fun read(buffer: ShortArray): Int {
        val record = synchronized(lock) { audioRecord } ?: return AudioRecord.ERROR_INVALID_OPERATION
        if (released.get()) return AudioRecord.ERROR_INVALID_OPERATION
        return try {
            record.read(buffer, 0, buffer.size, AudioRecord.READ_BLOCKING)
        } catch (_: Throwable) {
            AudioRecord.ERROR_INVALID_OPERATION
        }
    }

    override fun stopAndRelease() {
        if (!released.compareAndSet(false, true)) return
        val record: AudioRecord?
        val cb: AudioManager.AudioRecordingCallback?
        synchronized(lock) {
            record = audioRecord
            cb = recordingCallback
            audioRecord = null
            recordingCallback = null
        }
        if (record != null) {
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
    private val stopped = AtomicBoolean(false)
    private var samples: ShortArray = ShortArray(0)
    private var totalSamples: Int = 0
    private var position: Int = 0

    override fun start(onSilenced: () -> Unit) {
        if (stopped.get()) throw IllegalStateException("WAV source already stopped")
        samples = readPcm16Mono16kWav(wavFile)
        val silenceSamples = (trailingSilenceMs.coerceAtLeast(0).toLong() * KeytaoSpeechContract.SAMPLE_RATE_HZ / 1000L).toInt()
        totalSamples = samples.size + silenceSamples
        position = 0
    }

    override fun read(buffer: ShortArray): Int {
        if (stopped.get()) return -1
        if (position >= totalSamples) return SpeechAudioSource.EOF
        val count = minOf(buffer.size, totalSamples - position)
        for (i in 0 until count) {
            val idx = position + i
            buffer[i] = if (idx < samples.size) samples[idx] else 0
        }
        position += count
        if (realTimePacing) {
            val sleepMs = (count.toLong() * 1000L / KeytaoSpeechContract.SAMPLE_RATE_HZ).coerceAtLeast(1L)
            try {
                Thread.sleep(sleepMs)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                return -1
            }
        }
        return if (stopped.get()) -1 else count
    }

    override fun stopAndRelease() {
        stopped.set(true)
    }

    companion object {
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
