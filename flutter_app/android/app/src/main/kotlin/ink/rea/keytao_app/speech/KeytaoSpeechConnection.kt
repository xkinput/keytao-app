package ink.rea.keytao_app.speech

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger
import android.os.RemoteException
import android.speech.SpeechRecognizer

internal interface SpeechClientListener {
    fun onReadyForSpeech()
    fun onBeginningOfSpeech()
    fun onRmsChanged(rmsdB: Float)
    fun onEndOfSpeech()
    fun onPartialResults(fixed: String, open: String)
    fun onResults(text: String)
    fun onError(errorCode: Int)
}

internal interface SpeechScheduler {
    fun schedule(delayMs: Long, action: Runnable): Cancellable

    fun interface Cancellable {
        fun cancel()
    }
}

internal interface SpeechServiceTransport {
    interface Callbacks {
        fun onConnected(bindingId: Long)
        fun onDisconnected(bindingId: Long)
        fun onReady(sessionId: Long)
        fun onRms(sessionId: Long, rmsDb: Float)
        fun onBeginningOfSpeech(sessionId: Long)
        fun onPartial(sessionId: Long, fixed: String, open: String)
        fun onEndOfSpeech(sessionId: Long)
        fun onResult(sessionId: Long, text: String)
        fun onError(sessionId: Long, errorCode: Int)
    }

    fun bind(bindingId: Long, callbacks: Callbacks): Boolean
    fun unbind(bindingId: Long)
    fun sendStart(bindingId: Long, sessionId: Long, model: SpeechModelSpec, testAudioPath: String?): Boolean
    fun sendStop(bindingId: Long, sessionId: Long): Boolean
    fun sendCancel(bindingId: Long, sessionId: Long): Boolean
}

/**
 * Manages the single bound connection from `:ime` to the isolated `:speech` service.
 *
 * - Lazily bound on the first SenseVoice dictation.
 * - Kept warm for 60 s after the last dictation, then unbound so `:speech` exits and releases RAM.
 * - Handles start-during-unbinding and process death (delivering partial text or ERROR_NO_MATCH,
 *   then rebinding cleanly on the next dictation).
 * - Drops all messages whose session ID does not match the active dictation.
 */
internal class KeytaoSpeechConnection(
    private val transport: SpeechServiceTransport,
    private val scheduler: SpeechScheduler,
    private val idleUnbindDelayMs: Long = KeytaoSpeechContract.IDLE_UNBIND_DELAY_MS,
) {
    internal enum class BindingState { DISCONNECTED, BINDING, CONNECTED, UNBINDING }

    private class ClientSession(
        val id: Long,
        val model: SpeechModelSpec,
        val testAudioPath: String?,
        val listener: SpeechClientListener,
    ) {
        var lastPartialText: String = ""
        var readyReceived: Boolean = false
        var startDispatched: Boolean = false
        var stopPending: Boolean = false
        var retriedAfterBindRace: Boolean = false
        var finished: Boolean = false
    }

    var bindingState: BindingState = BindingState.DISCONNECTED
        private set

    private var nextBindingId: Long = 0L
    private var currentBindingId: Long = 0L
    private var nextSessionId: Long = 0L
    private var activeSession: ClientSession? = null
    private var idleUnbindHandle: SpeechScheduler.Cancellable? = null

    private val transportCallbacks = object : SpeechServiceTransport.Callbacks {
        override fun onConnected(bindingId: Long) = handleConnected(bindingId)
        override fun onDisconnected(bindingId: Long) = handleDisconnected(bindingId)
        override fun onReady(sessionId: Long) = handleReady(sessionId)
        override fun onRms(sessionId: Long, rmsDb: Float) = handleRms(sessionId, rmsDb)
        override fun onBeginningOfSpeech(sessionId: Long) = handleBeginningOfSpeech(sessionId)
        override fun onPartial(sessionId: Long, fixed: String, open: String) = handlePartial(sessionId, fixed, open)
        override fun onEndOfSpeech(sessionId: Long) = handleEndOfSpeech(sessionId)
        override fun onResult(sessionId: Long, text: String) = handleResult(sessionId, text)
        override fun onError(sessionId: Long, errorCode: Int) = handleError(sessionId, errorCode)
    }

    fun startSession(
        model: SpeechModelSpec,
        listener: SpeechClientListener,
        testAudioPath: String? = null,
    ): Long {
        cancelIdleUnbind()
        val previous = activeSession
        if (previous != null && !previous.finished) {
            previous.finished = true
            if (bindingState == BindingState.CONNECTED && previous.startDispatched && currentBindingId != 0L) {
                transport.sendCancel(currentBindingId, previous.id)
            }
        }
        val sessionId = ++nextSessionId
        val session = ClientSession(sessionId, model, testAudioPath, listener)
        activeSession = session

        when (bindingState) {
            BindingState.CONNECTED -> dispatchStartOrRetry(session)
            BindingState.BINDING -> Unit // Will dispatch onConnected.
            BindingState.DISCONNECTED, BindingState.UNBINDING -> beginBind(session)
        }
        return sessionId
    }

    fun stopSession(sessionId: Long) {
        val session = activeSession?.takeIf { it.id == sessionId && !it.finished } ?: return
        when (bindingState) {
            BindingState.CONNECTED -> {
                if (session.startDispatched) {
                    if (!transport.sendStop(currentBindingId, sessionId)) {
                        handleDisconnected(currentBindingId)
                    }
                } else {
                    session.stopPending = true
                }
            }
            BindingState.BINDING -> {
                // Stopped before the remote process finished binding; end cleanly without audio.
                session.finished = true
                activeSession = null
                scheduleIdleUnbind()
                session.listener.onError(SpeechRecognizer.ERROR_NO_MATCH)
            }
            BindingState.DISCONNECTED, BindingState.UNBINDING -> {
                session.finished = true
                activeSession = null
                session.listener.onError(SpeechRecognizer.ERROR_NO_MATCH)
            }
        }
    }

    fun cancelSession(sessionId: Long) {
        val session = activeSession?.takeIf { it.id == sessionId } ?: return
        session.finished = true
        activeSession = null
        if (bindingState == BindingState.CONNECTED && session.startDispatched && currentBindingId != 0L) {
            transport.sendCancel(currentBindingId, sessionId)
        }
        scheduleIdleUnbind()
    }

    fun unbindImmediately() {
        cancelIdleUnbind()
        val session = activeSession
        if (session != null) {
            session.finished = true
            activeSession = null
            if (bindingState == BindingState.CONNECTED && session.startDispatched && currentBindingId != 0L) {
                transport.sendCancel(currentBindingId, session.id)
            }
        }
        val id = currentBindingId
        if (id != 0L && bindingState != BindingState.DISCONNECTED) {
            bindingState = BindingState.UNBINDING
            currentBindingId = 0L
            try {
                transport.unbind(id)
            } finally {
                if (bindingState == BindingState.UNBINDING) {
                    bindingState = BindingState.DISCONNECTED
                }
            }
        }
    }

    private fun beginBind(session: ClientSession) {
        val bindingId = ++nextBindingId
        currentBindingId = bindingId
        bindingState = BindingState.BINDING
        val bound = try {
            transport.bind(bindingId, transportCallbacks)
        } catch (_: Throwable) {
            false
        }
        if (!bound && currentBindingId == bindingId) {
            currentBindingId = 0L
            bindingState = BindingState.DISCONNECTED
            if (activeSession === session && !session.finished) {
                session.finished = true
                activeSession = null
                session.listener.onError(SpeechRecognizer.ERROR_CLIENT)
            }
        }
    }

    private fun dispatchStartOrRetry(session: ClientSession) {
        val bindingId = currentBindingId
        if (bindingId == 0L || bindingState != BindingState.CONNECTED) {
            beginBind(session)
            return
        }
        val sent = transport.sendStart(bindingId, session.id, session.model, session.testAudioPath)
        if (sent) {
            session.startDispatched = true
            if (session.stopPending) {
                session.stopPending = false
                if (!transport.sendStop(bindingId, session.id)) {
                    handleDisconnected(bindingId)
                }
            }
            return
        }
        // The bound process died before accepting MSG_START (e.g. start-during-unbinding race).
        currentBindingId = 0L
        bindingState = BindingState.DISCONNECTED
        transport.unbind(bindingId)
        if (!session.retriedAfterBindRace) {
            session.retriedAfterBindRace = true
            session.startDispatched = false
            beginBind(session)
        } else {
            finishAfterProcessDeath(session)
        }
    }

    private fun handleConnected(bindingId: Long) {
        if (bindingId != currentBindingId || bindingState != BindingState.BINDING) return
        bindingState = BindingState.CONNECTED
        val session = activeSession
        if (session != null && !session.finished && !session.startDispatched) {
            dispatchStartOrRetry(session)
        } else if (session == null) {
            scheduleIdleUnbind()
        }
    }

    private fun handleDisconnected(bindingId: Long) {
        if (bindingId != currentBindingId) return
        cancelIdleUnbind()
        currentBindingId = 0L
        bindingState = BindingState.DISCONNECTED
        // Explicitly unbind so BIND_AUTO_CREATE does not auto-respawn `:speech` while idle.
        transport.unbind(bindingId)

        val session = activeSession
        if (session != null && !session.finished) {
            if (!session.readyReceived && !session.retriedAfterBindRace) {
                session.retriedAfterBindRace = true
                session.startDispatched = false
                beginBind(session)
            } else {
                finishAfterProcessDeath(session)
            }
        }
    }

    private fun finishAfterProcessDeath(session: ClientSession) {
        if (session.finished) return
        session.finished = true
        if (activeSession === session) {
            activeSession = null
        }
        val text = session.lastPartialText
        if (text.isNotEmpty()) {
            session.listener.onResults(text)
        } else {
            session.listener.onError(SpeechRecognizer.ERROR_NO_MATCH)
        }
    }

    private fun handleReady(sessionId: Long) {
        val session = currentActive(sessionId) ?: return
        session.readyReceived = true
        session.listener.onReadyForSpeech()
    }

    private fun handleRms(sessionId: Long, rmsDb: Float) {
        val session = currentActive(sessionId) ?: return
        session.listener.onRmsChanged(rmsDb)
    }

    private fun handleBeginningOfSpeech(sessionId: Long) {
        val session = currentActive(sessionId) ?: return
        session.listener.onBeginningOfSpeech()
    }

    private fun handlePartial(sessionId: Long, fixed: String, open: String) {
        val session = currentActive(sessionId) ?: return
        val combined = KeytaoSpeechContract.combinePartialText(fixed, open)
        if (combined.isNotEmpty()) {
            session.lastPartialText = combined
        }
        session.listener.onPartialResults(fixed, open)
    }

    private fun handleEndOfSpeech(sessionId: Long) {
        val session = currentActive(sessionId) ?: return
        session.listener.onEndOfSpeech()
    }

    private fun handleResult(sessionId: Long, text: String) {
        val session = currentActive(sessionId) ?: return
        session.finished = true
        activeSession = null
        scheduleIdleUnbind()
        session.listener.onResults(text)
    }

    private fun handleError(sessionId: Long, errorCode: Int) {
        val session = currentActive(sessionId) ?: return
        session.finished = true
        activeSession = null
        scheduleIdleUnbind()
        if (session.lastPartialText.isNotEmpty() && errorCode != SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS) {
            session.listener.onResults(session.lastPartialText)
        } else {
            session.listener.onError(errorCode)
        }
    }

    private fun currentActive(sessionId: Long): ClientSession? =
        activeSession?.takeIf { it.id == sessionId && !it.finished }

    private fun cancelIdleUnbind() {
        idleUnbindHandle?.cancel()
        idleUnbindHandle = null
    }

    private fun scheduleIdleUnbind() {
        cancelIdleUnbind()
        if (activeSession != null) return
        if (bindingState != BindingState.CONNECTED && bindingState != BindingState.BINDING) return
        val targetBindingId = currentBindingId
        if (targetBindingId == 0L) return
        idleUnbindHandle = scheduler.schedule(
            idleUnbindDelayMs,
            Runnable {
                idleUnbindHandle = null
                if (activeSession != null) return@Runnable
                if (currentBindingId != targetBindingId) return@Runnable
                if (bindingState != BindingState.CONNECTED && bindingState != BindingState.BINDING) return@Runnable
                bindingState = BindingState.UNBINDING
                currentBindingId = 0L
                try {
                    transport.unbind(targetBindingId)
                } finally {
                    if (bindingState == BindingState.UNBINDING) {
                        bindingState = BindingState.DISCONNECTED
                    }
                }
            },
        )
    }

    companion object {
        @Volatile
        private var sharedInstance: KeytaoSpeechConnection? = null

        fun shared(context: Context): KeytaoSpeechConnection {
            return sharedInstance ?: synchronized(this) {
                sharedInstance ?: KeytaoSpeechConnection(
                    transport = AndroidSpeechServiceTransport(context.applicationContext),
                    scheduler = MainHandlerSpeechScheduler(Looper.getMainLooper()),
                ).also { sharedInstance = it }
            }
        }

        fun unbindSharedIfCreated() {
            sharedInstance?.unbindImmediately()
        }
    }
}

private class MainHandlerSpeechScheduler(looper: Looper) : SpeechScheduler {
    private val handler = Handler(looper)

    override fun schedule(delayMs: Long, action: Runnable): SpeechScheduler.Cancellable {
        handler.postDelayed(action, delayMs)
        return SpeechScheduler.Cancellable { handler.removeCallbacks(action) }
    }
}

internal class AndroidSpeechServiceTransport(
    private val appContext: Context,
) : SpeechServiceTransport {
    private class ActiveBinding(
        val connection: ServiceConnection,
        var remoteMessenger: Messenger? = null,
    )

    private val bindings = mutableMapOf<Long, ActiveBinding>()
    private var activeCallbacks: SpeechServiceTransport.Callbacks? = null
    private val replyMessenger = Messenger(ReplyHandler(Looper.getMainLooper()))

    override fun bind(bindingId: Long, callbacks: SpeechServiceTransport.Callbacks): Boolean {
        activeCallbacks = callbacks
        val connection = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
                val entry = bindings[bindingId] ?: return
                entry.remoteMessenger = service?.let { Messenger(it) }
                callbacks.onConnected(bindingId)
            }

            override fun onServiceDisconnected(name: ComponentName?) {
                val entry = bindings[bindingId] ?: return
                entry.remoteMessenger = null
                callbacks.onDisconnected(bindingId)
            }

            override fun onBindingDied(name: ComponentName?) {
                val entry = bindings[bindingId] ?: return
                entry.remoteMessenger = null
                callbacks.onDisconnected(bindingId)
            }

            override fun onNullBinding(name: ComponentName?) {
                val entry = bindings[bindingId] ?: return
                entry.remoteMessenger = null
                callbacks.onDisconnected(bindingId)
            }
        }
        val entry = ActiveBinding(connection)
        bindings[bindingId] = entry
        val intent = Intent(appContext, KeytaoSpeechService::class.java)
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            Context.BIND_AUTO_CREATE or Context.BIND_INCLUDE_CAPABILITIES
        } else {
            Context.BIND_AUTO_CREATE
        }
        val bound = runCatching { appContext.bindService(intent, connection, flags) }.getOrDefault(false)
        if (!bound) {
            bindings.remove(bindingId)
            runCatching { appContext.unbindService(connection) }
        }
        return bound
    }

    override fun unbind(bindingId: Long) {
        val entry = bindings.remove(bindingId) ?: return
        entry.remoteMessenger = null
        runCatching { appContext.unbindService(entry.connection) }
    }

    override fun sendStart(
        bindingId: Long,
        sessionId: Long,
        model: SpeechModelSpec,
        testAudioPath: String?,
    ): Boolean {
        val remote = bindings[bindingId]?.remoteMessenger ?: return false
        val msg = Message.obtain(null, KeytaoSpeechContract.MSG_START).apply {
            replyTo = replyMessenger
            data = Bundle().apply {
                putLong(KeytaoSpeechContract.KEY_SESSION_ID, sessionId)
                putString(KeytaoSpeechContract.KEY_MODEL_PATH, model.path)
                putString(KeytaoSpeechContract.KEY_MODEL_VERSION, model.version)
                if (!testAudioPath.isNullOrBlank()) {
                    putString(KeytaoSpeechContract.KEY_TEST_AUDIO_PATH, testAudioPath)
                }
            }
        }
        return try {
            remote.send(msg)
            true
        } catch (_: RemoteException) {
            false
        }
    }

    override fun sendStop(bindingId: Long, sessionId: Long): Boolean {
        val remote = bindings[bindingId]?.remoteMessenger ?: return false
        val msg = Message.obtain(null, KeytaoSpeechContract.MSG_STOP).apply {
            data = Bundle().apply {
                putLong(KeytaoSpeechContract.KEY_SESSION_ID, sessionId)
            }
        }
        return try {
            remote.send(msg)
            true
        } catch (_: RemoteException) {
            false
        }
    }

    override fun sendCancel(bindingId: Long, sessionId: Long): Boolean {
        val remote = bindings[bindingId]?.remoteMessenger ?: return false
        val msg = Message.obtain(null, KeytaoSpeechContract.MSG_CANCEL).apply {
            data = Bundle().apply {
                putLong(KeytaoSpeechContract.KEY_SESSION_ID, sessionId)
            }
        }
        return try {
            remote.send(msg)
            true
        } catch (_: RemoteException) {
            false
        }
    }

    private inner class ReplyHandler(looper: Looper) : Handler(looper) {
        override fun handleMessage(msg: Message) {
            val cb = activeCallbacks ?: return
            val data = msg.data
            val sessionId = data.getLong(KeytaoSpeechContract.KEY_SESSION_ID, 0L)
            if (sessionId <= 0L) return
            when (msg.what) {
                KeytaoSpeechContract.MSG_READY -> cb.onReady(sessionId)
                KeytaoSpeechContract.MSG_RMS -> cb.onRms(sessionId, data.getFloat(KeytaoSpeechContract.KEY_RMS_DB, -2f))
                KeytaoSpeechContract.MSG_BEGINNING_OF_SPEECH -> cb.onBeginningOfSpeech(sessionId)
                KeytaoSpeechContract.MSG_PARTIAL -> cb.onPartial(
                    sessionId,
                    data.getString(KeytaoSpeechContract.KEY_FIXED).orEmpty(),
                    data.getString(KeytaoSpeechContract.KEY_OPEN).orEmpty(),
                )
                KeytaoSpeechContract.MSG_END_OF_SPEECH -> cb.onEndOfSpeech(sessionId)
                KeytaoSpeechContract.MSG_RESULT -> cb.onResult(sessionId, data.getString(KeytaoSpeechContract.KEY_TEXT).orEmpty())
                KeytaoSpeechContract.MSG_ERROR -> cb.onError(
                    sessionId,
                    data.getInt(KeytaoSpeechContract.KEY_ERROR_CODE, SpeechRecognizer.ERROR_CLIENT),
                )
                else -> super.handleMessage(msg)
            }
        }
    }
}
