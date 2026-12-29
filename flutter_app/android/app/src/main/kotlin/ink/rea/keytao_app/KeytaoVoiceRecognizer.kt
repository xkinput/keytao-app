package ink.rea.keytao_app

import android.content.Intent
import android.os.Bundle
import android.speech.RecognitionListener
import android.speech.SpeechRecognizer
import ink.rea.keytao_app.speech.KeytaoSpeechConnection
import ink.rea.keytao_app.speech.KeytaoSpeechContract
import ink.rea.keytao_app.speech.SpeechClientListener
import ink.rea.keytao_app.speech.SpeechModelSpec

internal interface KeytaoVoiceRecognizer {
    /** Whether premature silence/no-match errors may trigger a restart round. */
    val supportsNoSpeechRetry: Boolean
    fun setRecognitionListener(listener: RecognitionListener)
    fun startListening(intent: Intent)
    fun stopListening()
    fun cancel()
    fun destroy()
}

internal class SystemVoiceRecognizer(
    private val delegate: SpeechRecognizer,
) : KeytaoVoiceRecognizer {
    override val supportsNoSpeechRetry: Boolean = true
    override fun setRecognitionListener(listener: RecognitionListener) = delegate.setRecognitionListener(listener)
    override fun startListening(intent: Intent) = delegate.startListening(intent)
    override fun stopListening() = delegate.stopListening()
    override fun cancel() = delegate.cancel()
    override fun destroy() = delegate.destroy()
}

internal class OfflineSpeechRecognizerClient(
    private val connection: KeytaoSpeechConnection,
    private val engineName: String = OfflineVoiceEngine.SENSEVOICE.displayName,
    private val modelProvider: () -> SpeechModelSpec?,
) : KeytaoVoiceRecognizer {
    override val supportsNoSpeechRetry: Boolean = false

    private var listener: RecognitionListener? = null
    private var sessionId: Long = 0L
    private var destroyed: Boolean = false

    override fun setRecognitionListener(listener: RecognitionListener) {
        this.listener = listener
    }

    override fun startListening(intent: Intent) {
        if (destroyed) return
        val activeListener = listener ?: return
        val model = modelProvider()
            ?: throw IllegalStateException("$engineName 离线模型未安装")
        val testAudioPath = intent.getStringExtra(KeytaoSpeechContract.KEY_TEST_AUDIO_PATH)
        sessionId = connection.startSession(
            model = model,
            listener = RecognitionListenerAdapter(activeListener),
            testAudioPath = testAudioPath,
        )
    }

    override fun stopListening() {
        val id = sessionId
        if (!destroyed && id != 0L) {
            connection.stopSession(id)
        }
    }

    override fun cancel() {
        val id = sessionId
        if (id != 0L) {
            sessionId = 0L
            connection.cancelSession(id)
        }
    }

    override fun destroy() {
        if (destroyed) return
        destroyed = true
        val id = sessionId
        sessionId = 0L
        if (id != 0L) {
            connection.cancelSession(id)
        }
        listener = null
    }
}

private class RecognitionListenerAdapter(
    private val delegate: RecognitionListener,
) : SpeechClientListener {
    override fun onReadyForSpeech() {
        delegate.onReadyForSpeech(Bundle.EMPTY)
    }

    override fun onBeginningOfSpeech() {
        delegate.onBeginningOfSpeech()
    }

    override fun onRmsChanged(rmsdB: Float) {
        delegate.onRmsChanged(rmsdB)
    }

    override fun onEndOfSpeech() {
        delegate.onEndOfSpeech()
    }

    override fun onPartialResults(fixed: String, open: String) {
        val bundle = Bundle().apply {
            putStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION, arrayListOf(fixed))
            putStringArrayList(KeytaoSpeechContract.EXTRA_UNSTABLE_TEXT, arrayListOf(open))
        }
        delegate.onPartialResults(bundle)
    }

    override fun onResults(text: String) {
        val bundle = Bundle().apply {
            putStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION, arrayListOf(text))
        }
        delegate.onResults(bundle)
    }

    override fun onError(errorCode: Int) {
        delegate.onError(errorCode)
    }
}
