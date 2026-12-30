package ink.rea.keytao_app

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.SoundPool
import android.os.SystemClock
import java.io.File
import java.util.concurrent.ConcurrentHashMap

/**
 * Low-latency SoundPool player for KeyTao built-in sound packs and user-uploaded
 * custom keypress audio clips under `<userRoot>/key-sounds/`.
 *
 * Supports independent per-key assignments (standard / delete / space / return):
 * - empty / null -> follow main `keySoundProfile`
 * - `"system"` -> explicitly fall back to Android's system key click
 * - `"builtin:<profile>"` or `"builtin:<profile>:<sourceSlot>"` -> synthesized WAV clip
 * - `<filename>` -> custom audio file from the user's audio library
 *
 * Uses `USAGE_GAME` + `CONTENT_TYPE_SONIFICATION` (routed to `STREAM_MUSIC` and
 * eligible for Android AudioFlinger FastMixer instead of Deep Buffer) without
 * requesting audio focus, keeping keypress sounds low-latency and synchronized
 * with haptic feedback while staying audible on OEM ROMs even when system
 * "Touch sounds" is disabled and never interrupting music playback.
 */
internal class KeytaoKeySoundPlayer(private val context: Context) {
    private data class PendingPlay(val volume: Float, val timestampMs: Long)

    private var soundPool: SoundPool? = null
    private var loadedSignature: String? = null
    private var loadedConfigKey: String? = null
    private val slotSoundIds = ConcurrentHashMap<String, Int>()
    private val slotUsesSystem = ConcurrentHashMap.newKeySet<String>()
    private val readySoundIds = ConcurrentHashMap.newKeySet<Int>()
    private val pendingPlays = ConcurrentHashMap<Int, PendingPlay>()
    @Volatile private var keyboardVisible: Boolean = false
    @Volatile private var lastAudioPrimeMs: Long = 0L

    @Synchronized
    fun warmUp(config: KeytaoAndroidImeConfig) {
        keyboardVisible = true
        updateConfig(config)
        if (!config.keySoundEnabled) return
        primeAudioHardwareIfNeeded()
    }

    fun onKeyboardHidden() {
        keyboardVisible = false
        lastAudioPrimeMs = 0L
        pendingPlays.clear()
    }

    private fun primeAudioHardwareIfNeeded(explicitPool: SoundPool? = null, explicitSampleId: Int? = null) {
        if (!keyboardVisible) return
        val now = SystemClock.elapsedRealtime()
        if (now - lastAudioPrimeMs < AUDIO_PRIME_COOLDOWN_MS) return
        val pool = explicitPool ?: soundPool ?: return
        val sampleId = explicitSampleId
            ?: slotSoundIds["standard"]?.takeIf { readySoundIds.contains(it) }
            ?: readySoundIds.firstOrNull()
            ?: return
        // Zero-volume prime wakes Android's AudioFlinger FastMixer out of hardware standby
        // before the user's first keystroke so the very first audible keypress has no lag.
        if (runCatching { pool.play(sampleId, 0f, 0f, 0, 0, 1f) != 0 }.getOrDefault(false)) {
            lastAudioPrimeMs = now
        }
    }

    @Synchronized
    fun invalidateFileCache() {
        loadedConfigKey = null
    }

    @Synchronized
    fun updateConfig(config: KeytaoAndroidImeConfig) {
        if (!config.keySoundEnabled) {
            loadedConfigKey = null
            if (soundPool != null) release()
            return
        }
        val root = KeytaoAndroidPaths.userRootOrNull(context)
        val configKey = buildString {
            append(root?.absolutePath ?: "<cache>").append('|')
            append(config.keySoundProfile).append('|')
            append(config.keySoundCustomStandard.orEmpty()).append('|')
            append(config.keySoundCustomDelete.orEmpty()).append('|')
            append(config.keySoundCustomSpace.orEmpty()).append('|')
            append(config.keySoundCustomReturn.orEmpty())
        }
        if (configKey == loadedConfigKey && (soundPool != null || loadedSignature != null)) {
            return
        }
        val soundsDir = root?.let { File(it, "key-sounds") }
        val resolved = resolveAllSlots(config, soundsDir)

        val signature = buildString {
            append(soundsDir?.absolutePath ?: "<cache>")
            for (slot in SLOTS) {
                val entry = resolved[slot]
                append('|').append(slot).append('=')
                when (entry) {
                    is ResolvedSlot.AudioFile -> {
                        append(entry.file.absolutePath)
                            .append(':')
                            .append(entry.file.lastModified())
                            .append(':')
                            .append(entry.file.length())
                    }
                    ResolvedSlot.System, null -> append("system")
                }
            }
        }
        val anyAudio = resolved.values.any { it is ResolvedSlot.AudioFile }
        if (!anyAudio) {
            if (soundPool != null) release()
            loadedSignature = signature
            loadedConfigKey = configKey
            slotUsesSystem.clear()
            slotUsesSystem.addAll(SLOTS)
            return
        }
        if (signature == loadedSignature && soundPool != null) {
            loadedConfigKey = configKey
            return
        }
        release()
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_GAME)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        val pool = SoundPool.Builder()
            .setMaxStreams(6)
            .setAudioAttributes(attributes)
            .build()
        pool.setOnLoadCompleteListener { sp, sampleId, status ->
            if (status == 0 && sampleId != 0) {
                readySoundIds.add(sampleId)
                val pending = pendingPlays.remove(sampleId)
                val now = SystemClock.elapsedRealtime()
                if (pending != null && pending.volume > 0f && now - pending.timestampMs <= MAX_PENDING_PLAY_AGE_MS) {
                    if (runCatching { sp.play(sampleId, pending.volume, pending.volume, 1, 0, 1f) != 0 }.getOrDefault(false)) {
                        lastAudioPrimeMs = now
                    }
                } else {
                    primeAudioHardwareIfNeeded(explicitPool = sp, explicitSampleId = sampleId)
                }
            } else if (sampleId != 0) {
                pendingPlays.remove(sampleId)
            }
        }
        soundPool = pool
        loadedSignature = signature
        loadedConfigKey = configKey
        val pathToId = HashMap<String, Int>()
        for (slot in SLOTS) {
            when (val entry = resolved[slot]) {
                is ResolvedSlot.AudioFile -> {
                    val path = entry.file.absolutePath
                    val existing = pathToId[path]
                    if (existing != null) {
                        slotSoundIds[slot] = existing
                    } else {
                        val soundId = runCatching { pool.load(path, 1) }.getOrDefault(0)
                        if (soundId != 0) {
                            pathToId[path] = soundId
                            slotSoundIds[slot] = soundId
                        } else {
                            slotUsesSystem.add(slot)
                        }
                    }
                }
                ResolvedSlot.System, null -> slotUsesSystem.add(slot)
            }
        }
    }

    fun play(soundEffect: Int, volume: Float, config: KeytaoAndroidImeConfig? = null): Boolean {
        if (config != null && loadedSignature == null && config.keySoundEnabled) {
            updateConfig(config)
        }
        val slot = when (soundEffect) {
            AudioManager.FX_KEYPRESS_DELETE -> "delete"
            AudioManager.FX_KEYPRESS_SPACEBAR -> "space"
            AudioManager.FX_KEYPRESS_RETURN -> "return"
            else -> "standard"
        }
        if (slotUsesSystem.contains(slot)) {
            return false
        }
        val pool = soundPool ?: return false
        val soundId = slotSoundIds[slot] ?: slotSoundIds["standard"] ?: return false
        val clamped = volume.coerceIn(0f, 1f)
        if (clamped <= 0f) return true
        if (!readySoundIds.contains(soundId)) {
            pendingPlays[soundId] = PendingPlay(clamped, SystemClock.elapsedRealtime())
            return true
        }
        val played = runCatching { pool.play(soundId, clamped, clamped, 1, 0, 1f) != 0 }.getOrDefault(false)
        if (played) {
            lastAudioPrimeMs = SystemClock.elapsedRealtime()
        }
        return played
    }

    @Synchronized
    fun release() {
        slotSoundIds.clear()
        slotUsesSystem.clear()
        readySoundIds.clear()
        pendingPlays.clear()
        loadedSignature = null
        loadedConfigKey = null
        lastAudioPrimeMs = 0L
        runCatching { soundPool?.release() }
        soundPool = null
    }

    private sealed interface ResolvedSlot {
        data object System : ResolvedSlot
        data class AudioFile(val file: File) : ResolvedSlot
    }

    private fun resolveAllSlots(
        config: KeytaoAndroidImeConfig,
        soundsDir: File?,
    ): Map<String, ResolvedSlot> {
        val rawOverrides = mapOf(
            "standard" to sanitizeSelection(config.keySoundCustomStandard),
            "delete" to sanitizeSelection(config.keySoundCustomDelete),
            "space" to sanitizeSelection(config.keySoundCustomSpace),
            "return" to sanitizeSelection(config.keySoundCustomReturn),
        )
        val out = HashMap<String, ResolvedSlot>(4)
        for (slot in SLOTS) {
            val overrideVal = rawOverrides[slot]
            val resolved = when {
                overrideVal != null -> resolveSelection(overrideVal, slot, soundsDir)
                config.keySoundProfile == "custom" -> {
                    val fallback = rawOverrides["standard"]
                    if (fallback != null) {
                        resolveSelection(fallback, slot, soundsDir)
                    } else {
                        resolveSystemSlot(slot, soundsDir)
                    }
                }
                config.keySoundProfile in BUILTIN_PROFILES -> {
                    resolveBuiltinFile(config.keySoundProfile, slot, soundsDir)
                        ?: resolveSystemSlot(slot, soundsDir)
                }
                else -> resolveSystemSlot(slot, soundsDir)
            }
            out[slot] = resolved
        }
        return out
    }

    private fun resolveSelection(selection: String, targetSlot: String, soundsDir: File?): ResolvedSlot {
        if (selection == "system") return resolveSystemSlot(targetSlot, soundsDir)
        if (selection.startsWith("builtin:")) {
            val parts = selection.removePrefix("builtin:").split(':')
            val prof = parts.firstOrNull()?.takeIf { it in BUILTIN_PROFILES || it == "system" }
                ?: return resolveSystemSlot(targetSlot, soundsDir)
            val srcSlot = parts.getOrNull(1)?.takeIf { it in SLOTS } ?: targetSlot
            return resolveBuiltinFile(prof, srcSlot, soundsDir)
                ?: resolveSystemSlot(targetSlot, soundsDir)
        }
        val file = soundsDir?.let { File(it, selection) }
            ?.takeIf { it.isFile && it.length() in 12..MAX_AUDIO_BYTES }
        return if (file != null) ResolvedSlot.AudioFile(file) else resolveSystemSlot(targetSlot, soundsDir)
    }

    private fun resolveBuiltinFile(profile: String, slot: String, soundsDir: File?): ResolvedSlot.AudioFile? {
        val file = soundsDir?.let { File(it, "builtin-$profile-$slot.wav") }
            ?.takeIf { it.isFile && it.length() in 12..MAX_AUDIO_BYTES }
        return file?.let { ResolvedSlot.AudioFile(it) }
    }

    private fun resolveSystemSlot(slot: String, soundsDir: File?): ResolvedSlot {
        resolveBuiltinFile("system", slot, soundsDir)?.let { return it }
        ensureFallbackSystemClickWav(context, slot)?.let { return ResolvedSlot.AudioFile(it) }
        return ResolvedSlot.System
    }

    companion object {
        private const val MAX_AUDIO_BYTES = 2L * 1024L * 1024L
        private const val MAX_PENDING_PLAY_AGE_MS = 120L
        private const val AUDIO_PRIME_COOLDOWN_MS = 2_000L
        private const val FALLBACK_SYNTH_VERSION = "v3"
        private val SLOTS = listOf("standard", "delete", "space", "return")
        private val BUILTIN_PROFILES = setOf(
            "mechanical_blue",
            "mechanical_brown",
            "mahjong_thock",
            "typewriter",
            "waterdrop",
        )

        /**
         * Pure-Kotlin fallback WAV synthesizer for the default `"system"` click at native
         * 48 kHz so Android FastMixer (`USAGE_GAME` + `CONTENT_TYPE_SONIFICATION`) plays
         * without resampling and stays reliably audible even when OEM "Touch sounds" is off.
         */
        internal fun ensureFallbackSystemClickWav(context: Context, slot: String): File? {
            val normSlot = if (slot in SLOTS) slot else "standard"
            return runCatching {
                val dir = File(context.cacheDir, "keytao-system-sounds-$FALLBACK_SYNTH_VERSION")
                if (!dir.isDirectory) dir.mkdirs()
                val outFile = File(dir, "builtin-system-$normSlot.wav")
                if (outFile.isFile && outFile.length() >= 4000L) return@runCatching outFile
                val sr = 48000
                val durationMs = if (normSlot == "return") 84 else 72
                val activeSamples = (sr * durationMs) / 1000
                val tailSamples = (sr * 30) / 1000
                val totalSamples = activeSamples + tailSamples
                val pitch = when (normSlot) {
                    "space" -> 0.74
                    "return" -> 0.88
                    "delete" -> 1.18
                    else -> 1.0
                }
                val raw = DoubleArray(activeSamples)
                var phase = 0.0
                var rng = 0x3A917E4D xor (normSlot.length * 0x01010101)
                var lp = 0.0
                var peak = 0.0
                for (i in 0 until activeSamples) {
                    val t = i.toDouble() / sr
                    rng = rng xor (rng shl 13)
                    rng = rng xor (rng ushr 17)
                    rng = rng xor (rng shl 5)
                    val noise = (rng.toLong() and 0xFFFFFFFFL).toDouble() / 0xFFFFFFFFL.toDouble() * 2.0 - 1.0
                    lp += 0.24 * (noise - lp)
                    val freq = (1180.0 * kotlin.math.exp(-t * 90.0) + 520.0) * pitch
                    phase += 2.0 * kotlin.math.PI * freq / sr
                    var v = kotlin.math.sin(phase) * kotlin.math.exp(-t * 68.0) * 0.78 +
                        kotlin.math.sin(2.0 * kotlin.math.PI * 1950.0 * pitch * t) * kotlin.math.exp(-t * 140.0) * 0.38 +
                        lp * kotlin.math.exp(-t * 150.0) * 0.36
                    if (normSlot == "return" && t >= 0.012) {
                        val rt = t - 0.012
                        v += kotlin.math.sin(2.0 * kotlin.math.PI * 1340.0 * rt) * kotlin.math.exp(-rt * 78.0) * 0.42
                    }
                    val fadeIn = (i / 24.0).coerceAtMost(1.0)
                    val fadeOut = ((activeSamples - 1 - i) / 192.0).coerceAtMost(1.0)
                    val shaped = kotlin.math.tanh(v * fadeIn * fadeOut * 1.15)
                    raw[i] = shaped
                    val absVal = kotlin.math.abs(shaped)
                    if (absVal > peak) peak = absVal
                }
                val norm = if (peak > 1e-4) 0.94 / peak else 1.0
                val dataBytes = totalSamples * 2
                val buf = java.nio.ByteBuffer.allocate(44 + dataBytes)
                    .order(java.nio.ByteOrder.LITTLE_ENDIAN)
                buf.put("RIFF".toByteArray(Charsets.US_ASCII))
                buf.putInt(36 + dataBytes)
                buf.put("WAVE".toByteArray(Charsets.US_ASCII))
                buf.put("fmt ".toByteArray(Charsets.US_ASCII))
                buf.putInt(16)
                buf.putShort(1)
                buf.putShort(1)
                buf.putInt(sr)
                buf.putInt(sr * 2)
                buf.putShort(2)
                buf.putShort(16)
                buf.put("data".toByteArray(Charsets.US_ASCII))
                buf.putInt(dataBytes)
                for (i in 0 until activeSamples) {
                    val pcm = (raw[i] * norm).coerceIn(-1.0, 1.0) * 32000.0
                    buf.putShort(pcm.toInt().toShort())
                }
                for (i in 0 until tailSamples) {
                    buf.putShort(0)
                }
                val tmp = File(dir, ".${outFile.name}.tmp")
                tmp.writeBytes(buf.array())
                if (!tmp.renameTo(outFile)) {
                    outFile.writeBytes(buf.array())
                    tmp.delete()
                }
                outFile
            }.getOrNull()
        }

        internal fun sanitizeFilename(raw: String?): String? = sanitizeSelection(raw)

        internal fun sanitizeSelection(raw: String?): String? {
            val trimmed = raw?.trim().orEmpty()
            if (trimmed.isEmpty() ||
                trimmed.length > 128 ||
                trimmed.contains('/') ||
                trimmed.contains('\\') ||
                trimmed.contains("..") ||
                trimmed.startsWith('.')
            ) {
                return null
            }
            if (trimmed == "system") return "system"
            if (trimmed.startsWith("builtin:")) {
                val parts = trimmed.removePrefix("builtin:").split(':')
                val prof = parts.firstOrNull() ?: return null
                if (prof !in BUILTIN_PROFILES && prof != "system") return null
                return when (parts.size) {
                    1 -> "builtin:$prof"
                    2 -> if (parts[1] in SLOTS) "builtin:$prof:${parts[1]}" else null
                    else -> null
                }
            }
            return trimmed
        }
    }
}
