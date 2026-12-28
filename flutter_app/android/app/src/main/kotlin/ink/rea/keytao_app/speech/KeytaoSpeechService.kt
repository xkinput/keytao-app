package ink.rea.keytao_app.speech

import android.app.Service
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger
import android.os.Process
import android.os.RemoteException
import android.os.SystemClock
import java.io.File
import java.util.concurrent.Executors

/**
 * Isolated `:speech` process bound service hosting SenseVoice audio recording and inference.
 *
 * `libkeytao_speech.so` is loaded exclusively in this process. Audio stays inside this process
 * and only text/level/status messages cross the binder. When unbound or destroyed, this process
 * terminates immediately so the ~295 MB model footprint is returned to the OS.
 */
class KeytaoSpeechService : Service() {
    private val callbackExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "KeyTao-Speech-AudioCb").apply { isDaemon = true }
    }

    private lateinit var controller: KeytaoSpeechSessionController
    private lateinit var messenger: Messenger

    private val clientLock = Any()
    private var boundClientCount = 0
    private var currentClientBinder: IBinder? = null
    private var currentDeathRecipient: IBinder.DeathRecipient? = null

    override fun onCreate() {
        super.onCreate()
        controller = KeytaoSpeechSessionController(
            engine = NativeSpeechEngine,
            audioSourceFactory = { testAudioPath ->
                val debugFile = resolveDebugTestAudioFile(testAudioPath)
                if (debugFile != null) {
                    WavSpeechAudioSource(debugFile)
                } else {
                    AndroidAudioRecordSource(applicationContext, callbackExecutor)
                }
            },
            nowMs = SystemClock::elapsedRealtime,
            onRecordingThreadStart = {
                runCatching { Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO) }
            },
        )
        messenger = Messenger(IncomingHandler(Looper.getMainLooper()))
    }

    override fun onBind(intent: Intent?): IBinder {
        synchronized(clientLock) {
            boundClientCount++
        }
        return messenger.binder
    }

    override fun onUnbind(intent: Intent?): Boolean {
        synchronized(clientLock) {
            boundClientCount = (boundClientCount - 1).coerceAtLeast(0)
        }
        unlinkClientDeathLocked()
        controller.cancelActive()
        return false
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (KeytaoSpeechContract.isCriticalTrimLevel(level) && controller.isIdle) {
            controller.shutdown()
            stopSelf()
            Process.killProcess(Process.myPid())
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        unlinkClientDeathLocked()
        controller.shutdown()
        callbackExecutor.shutdownNow()
        // End the isolated `:speech` process immediately so mapped weights and scratch buffers are freed.
        Process.killProcess(Process.myPid())
    }

    private fun resolveDebugTestAudioFile(rawPath: String?): File? {
        if (rawPath.isNullOrBlank()) return null
        if (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) return null
        val file = runCatching { File(rawPath).canonicalFile }.getOrNull() ?: return null
        val allowedRoots = listOf(cacheDir, noBackupFilesDir, filesDir)
            .mapNotNull { runCatching { it.canonicalFile }.getOrNull() }
        val insideAllowed = allowedRoots.any { root ->
            file.path == root.path || file.path.startsWith(root.path + File.separator)
        }
        return file.takeIf { insideAllowed && it.isFile }
    }

    private fun linkClientDeath(replyTo: Messenger) {
        val binder = replyTo.binder
        synchronized(clientLock) {
            if (currentClientBinder === binder) return
            unlinkClientDeathLocked()
            val recipient = IBinder.DeathRecipient {
                controller.cancelActive()
                val shouldExit = synchronized(clientLock) { boundClientCount == 0 }
                if (shouldExit) {
                    controller.shutdown()
                    stopSelf()
                    Process.killProcess(Process.myPid())
                }
            }
            runCatching {
                binder.linkToDeath(recipient, 0)
                currentClientBinder = binder
                currentDeathRecipient = recipient
            }
        }
    }

    private fun unlinkClientDeathLocked() {
        synchronized(clientLock) {
            val binder = currentClientBinder
            val recipient = currentDeathRecipient
            currentClientBinder = null
            currentDeathRecipient = null
            if (binder != null && recipient != null) {
                runCatching { binder.unlinkToDeath(recipient, 0) }
            }
        }
    }

    private fun sendToClient(replyTo: Messenger, what: Int, sessionId: Long, populate: Bundle.() -> Unit = {}) {
        val msg = Message.obtain(null, what).apply {
            data = Bundle().apply {
                putLong(KeytaoSpeechContract.KEY_SESSION_ID, sessionId)
                populate()
            }
        }
        try {
            replyTo.send(msg)
        } catch (_: RemoteException) {
            // Client process (:ime) died; stop capturing audio immediately.
            controller.cancel(sessionId)
        }
    }

    private inner class IncomingHandler(looper: Looper) : Handler(looper) {
        override fun handleMessage(msg: Message) {
            val data = msg.data
            val sessionId = data.getLong(KeytaoSpeechContract.KEY_SESSION_ID, 0L)
            when (msg.what) {
                KeytaoSpeechContract.MSG_START -> {
                    val replyTo = msg.replyTo ?: return
                    val modelPath = data.getString(KeytaoSpeechContract.KEY_MODEL_PATH).orEmpty()
                    val modelVersion = data.getString(KeytaoSpeechContract.KEY_MODEL_VERSION).orEmpty()
                    val testAudioPath = data.getString(KeytaoSpeechContract.KEY_TEST_AUDIO_PATH)
                    linkClientDeath(replyTo)
                    controller.start(
                        sessionId = sessionId,
                        model = SpeechModelSpec(path = modelPath, version = modelVersion),
                        testAudioPath = testAudioPath,
                        callback = object : SpeechServiceCallback {
                            override fun onReady(sessionId: Long) {
                                sendToClient(replyTo, KeytaoSpeechContract.MSG_READY, sessionId)
                            }

                            override fun onRms(sessionId: Long, rmsDb: Float) {
                                sendToClient(replyTo, KeytaoSpeechContract.MSG_RMS, sessionId) {
                                    putFloat(KeytaoSpeechContract.KEY_RMS_DB, rmsDb)
                                }
                            }

                            override fun onBeginningOfSpeech(sessionId: Long) {
                                sendToClient(replyTo, KeytaoSpeechContract.MSG_BEGINNING_OF_SPEECH, sessionId)
                            }

                            override fun onPartial(sessionId: Long, fixed: String, open: String) {
                                sendToClient(replyTo, KeytaoSpeechContract.MSG_PARTIAL, sessionId) {
                                    putString(KeytaoSpeechContract.KEY_FIXED, fixed)
                                    putString(KeytaoSpeechContract.KEY_OPEN, open)
                                }
                            }

                            override fun onEndOfSpeech(sessionId: Long) {
                                sendToClient(replyTo, KeytaoSpeechContract.MSG_END_OF_SPEECH, sessionId)
                            }

                            override fun onResult(sessionId: Long, text: String) {
                                sendToClient(replyTo, KeytaoSpeechContract.MSG_RESULT, sessionId) {
                                    putString(KeytaoSpeechContract.KEY_TEXT, text)
                                }
                            }

                            override fun onError(sessionId: Long, errorCode: Int) {
                                sendToClient(replyTo, KeytaoSpeechContract.MSG_ERROR, sessionId) {
                                    putInt(KeytaoSpeechContract.KEY_ERROR_CODE, errorCode)
                                }
                            }
                        },
                    )
                }

                KeytaoSpeechContract.MSG_STOP -> controller.stop(sessionId)
                KeytaoSpeechContract.MSG_CANCEL -> controller.cancel(sessionId)
                else -> super.handleMessage(msg)
            }
        }
    }
}
