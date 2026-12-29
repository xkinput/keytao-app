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
import android.speech.SpeechRecognizer
import java.io.File
import java.util.concurrent.Executors

/**
 * Isolated `:speech` process bound service hosting offline audio recording and inference
 * (SenseVoice and TinyASR).
 *
 * `libkeytao_speech.so` is loaded exclusively in this process. Audio stays inside this process
 * and only text/level/status messages cross the binder. When unbound or destroyed, this process
 * terminates immediately so the model footprint is returned to the OS.
 */
class KeytaoSpeechService : Service() {
    private val callbackExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "KeyTao-Speech-AudioCb").apply { isDaemon = true }
    }

    private lateinit var controller: KeytaoSpeechSessionController
    private lateinit var messenger: Messenger

    private val clientLock = Any()
    private var isBound = false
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
                    AndroidAudioRecordSource(callbackExecutor)
                }
            },
            nowMs = SystemClock::elapsedRealtime,
            onRecordingThreadStart = {
                runCatching { Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO) }
            },
            onEngineThreadStart = {
                // Slightly below UI (0) / RenderThread (-4), strictly below THREAD_PRIORITY_BACKGROUND (10)
                // so Android keeps inference out of the throttled background cgroup.
                runCatching { Process.setThreadPriority(5) }
            },
        )
        messenger = Messenger(IncomingHandler(Looper.getMainLooper()))
    }

    override fun onBind(intent: Intent?): IBinder {
        synchronized(clientLock) {
            isBound = true
        }
        return messenger.binder
    }

    override fun onUnbind(intent: Intent?): Boolean {
        synchronized(clientLock) {
            isBound = false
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

    private fun resolveAllowedModelPath(rawPath: String): String? =
        resolveModelPathInsideRoot(rawPath, File(noBackupFilesDir, SPEECH_MODELS_DIR_NAME))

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

    private fun linkClientDeath(replyTo: Messenger): Boolean {
        val binder = replyTo.binder
        synchronized(clientLock) {
            if (currentClientBinder === binder) {
                if (binder.isBinderAlive) return true
                unlinkClientDeathLocked()
                return false
            }
            unlinkClientDeathLocked()
            val recipient = IBinder.DeathRecipient {
                controller.onClientDied()
                val shouldExit = synchronized(clientLock) { !isBound }
                if (shouldExit) {
                    controller.shutdown()
                    stopSelf()
                    Process.killProcess(Process.myPid())
                }
            }
            return if (tryLinkToDeath(binder, recipient)) {
                currentClientBinder = binder
                currentDeathRecipient = recipient
                true
            } else {
                false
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
            controller.onClientDied(sessionId)
        }
    }

    private inner class IncomingHandler(looper: Looper) : Handler(looper) {
        override fun handleMessage(msg: Message) {
            val data = msg.data
            val sessionId = data.getLong(KeytaoSpeechContract.KEY_SESSION_ID, 0L)
            when (msg.what) {
                KeytaoSpeechContract.MSG_START -> {
                    val replyTo = msg.replyTo ?: return
                    if (!linkClientDeath(replyTo)) return
                    val rawModelPath = data.getString(KeytaoSpeechContract.KEY_MODEL_PATH).orEmpty()
                    val modelVersion = data.getString(KeytaoSpeechContract.KEY_MODEL_VERSION).orEmpty()
                    val testAudioPath = data.getString(KeytaoSpeechContract.KEY_TEST_AUDIO_PATH)
                    val allowedModelPath = resolveAllowedModelPath(rawModelPath)
                    if (allowedModelPath == null) {
                        sendToClient(replyTo, KeytaoSpeechContract.MSG_ERROR, sessionId) {
                            putInt(KeytaoSpeechContract.KEY_ERROR_CODE, SpeechRecognizer.ERROR_CLIENT)
                        }
                        return
                    }
                    controller.start(
                        sessionId = sessionId,
                        model = SpeechModelSpec(path = allowedModelPath, version = modelVersion),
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

    internal companion object {
        const val SPEECH_MODELS_DIR_NAME = "speech-models"

        /**
         * Confines model paths to regular files strictly under the App's `speech-models`
         * directory, rejecting traversal, sibling-prefix paths, and symlinks at or below
         * that root (including symlinks targeting another file inside the root).
         */
        fun resolveModelPathInsideRoot(rawPath: String, modelsRoot: File): String? {
            if (rawPath.isBlank()) return null
            return runCatching {
                val rootPath = modelsRoot.path.trimEnd(File.separatorChar)
                val canonicalRoot = modelsRoot.canonicalFile
                if (!canonicalRoot.isDirectory) return@runCatching null
                val rootParentCanonical = modelsRoot.parentFile?.canonicalFile
                if (rootParentCanonical != null &&
                    File(rootParentCanonical, modelsRoot.name).path != canonicalRoot.path
                ) {
                    return@runCatching null
                }

                val canonicalRootPath = canonicalRoot.path.trimEnd(File.separatorChar)
                val relative = when {
                    rawPath.startsWith(rootPath + File.separator) ->
                        rawPath.substring(rootPath.length + 1)
                    rawPath.startsWith(canonicalRootPath + File.separator) ->
                        rawPath.substring(canonicalRootPath.length + 1)
                    else -> return@runCatching null
                }
                if (relative.isEmpty()) return@runCatching null
                val segments = relative.split(File.separatorChar)
                if (segments.any { it.isEmpty() || it == "." || it == ".." }) {
                    return@runCatching null
                }

                var cursor = canonicalRoot
                for (index in segments.indices) {
                    val segment = segments[index]
                    val next = File(cursor, segment)
                    val canonicalNext = next.canonicalFile
                    if (canonicalNext.path != next.path) return@runCatching null
                    if (index < segments.lastIndex) {
                        if (!next.isDirectory) return@runCatching null
                    } else {
                        if (!next.isFile) return@runCatching null
                    }
                    cursor = next
                }

                cursor.path.takeIf { it.startsWith(canonicalRootPath + File.separator) }
            }.getOrNull()
        }

        /**
         * Links a death recipient to [binder], returning false without starting work if the
         * client binder is already dead.
         */
        fun tryLinkToDeath(binder: IBinder, recipient: IBinder.DeathRecipient): Boolean {
            if (!binder.isBinderAlive) return false
            return try {
                binder.linkToDeath(recipient, 0)
                true
            } catch (_: Throwable) {
                false
            }
        }
    }
}
