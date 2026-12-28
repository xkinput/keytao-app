package ink.rea.keytao_app.speech

fun interface SpeechUpdateListener {
    fun onUpdate(fixed: String, open: String, level: Float, heard: Boolean, silenceMs: Int)
}

/**
 * JNI bridge for `libkeytao_speech.so`.
 *
 * Loaded strictly inside the isolated `:speech` process — never referenced from
 * the keyboard (`:ime`) or Flutter App process.
 */
object NativeSpeech {
    init {
        System.loadLibrary("keytao_speech")
    }

    external fun checkModel(path: String): String
    external fun open(path: String): Long
    external fun transcribe(handle: Long, samples: ShortArray): String
    external fun start(handle: Long, listener: SpeechUpdateListener?)
    external fun push(handle: Long, samples: ShortArray, length: Int)
    external fun finish(handle: Long): String
    external fun cancel(handle: Long)
    external fun close(handle: Long)
}

internal interface SpeechEngine {
    fun open(path: String): Long
    fun start(handle: Long, listener: SpeechUpdateListener?)
    fun push(handle: Long, samples: ShortArray, length: Int)
    fun finish(handle: Long): String
    fun cancel(handle: Long)
    fun close(handle: Long)
}

internal object NativeSpeechEngine : SpeechEngine {
    override fun open(path: String): Long = NativeSpeech.open(path)
    override fun start(handle: Long, listener: SpeechUpdateListener?) = NativeSpeech.start(handle, listener)
    override fun push(handle: Long, samples: ShortArray, length: Int) = NativeSpeech.push(handle, samples, length)
    override fun finish(handle: Long): String = NativeSpeech.finish(handle)
    override fun cancel(handle: Long) = NativeSpeech.cancel(handle)
    override fun close(handle: Long) = NativeSpeech.close(handle)
}
