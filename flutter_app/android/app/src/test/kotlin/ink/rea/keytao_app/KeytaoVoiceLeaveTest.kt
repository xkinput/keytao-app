package ink.rea.keytao_app

import android.content.Intent
import android.os.Bundle
import android.speech.RecognitionListener
import android.speech.SpeechRecognizer
import android.view.inputmethod.InputConnection
import ink.rea.keytao_app.speech.KeytaoSpeechConnection
import ink.rea.keytao_app.speech.SpeechModelSpec
import ink.rea.keytao_app.speech.SpeechScheduler
import ink.rea.keytao_app.speech.SpeechServiceTransport
import java.io.File
import java.lang.reflect.Proxy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoVoiceLeaveTest {
    private class RecordingEditor {
        private val buffer = StringBuilder()
        private var composingStart = -1
        private var composingEnd = -1

        val setComposingCalls = mutableListOf<String>()
        var finishComposingCount = 0
            private set
        val commitCalls = mutableListOf<String>()

        val currentText: String
            get() = buffer.toString()

        val isComposing: Boolean
            get() = composingStart >= 0 && composingEnd >= composingStart

        val totalMutationCalls: Int
            get() = setComposingCalls.size + finishComposingCount + commitCalls.size

        val connection: InputConnection = Proxy.newProxyInstance(
            InputConnection::class.java.classLoader,
            arrayOf(InputConnection::class.java),
        ) { _, method, args ->
            when (method.name) {
                "setComposingText" -> {
                    val text = (args?.getOrNull(0) as? CharSequence)?.toString().orEmpty()
                    setComposingCalls.add(text)
                    val start = if (isComposing) composingStart else buffer.length
                    val end = if (isComposing) composingEnd else buffer.length
                    buffer.replace(start, end, text)
                    if (text.isEmpty()) {
                        composingStart = -1
                        composingEnd = -1
                    } else {
                        composingStart = start
                        composingEnd = start + text.length
                    }
                    true
                }
                "finishComposingText" -> {
                    finishComposingCount++
                    composingStart = -1
                    composingEnd = -1
                    true
                }
                "commitText" -> {
                    val text = (args?.getOrNull(0) as? CharSequence)?.toString().orEmpty()
                    commitCalls.add(text)
                    val start = if (isComposing) composingStart else buffer.length
                    val end = if (isComposing) composingEnd else buffer.length
                    buffer.replace(start, end, text)
                    composingStart = -1
                    composingEnd = -1
                    true
                }
                "beginBatchEdit", "endBatchEdit" -> true
                "equals" -> args?.getOrNull(0) === this.connection
                "hashCode" -> System.identityHashCode(this)
                "toString" -> "RecordingEditor(${System.identityHashCode(this)})"
                else -> when (method.returnType) {
                    java.lang.Boolean.TYPE -> false
                    java.lang.Integer.TYPE -> 0
                    else -> null
                }
            }
        } as InputConnection
    }

    private class FakeSystemRecognizer : KeytaoVoiceRecognizer {
        override val supportsNoSpeechRetry: Boolean = true
        var listener: RecognitionListener? = null
        var startCount = 0
        var stopCount = 0
        var cancelCount = 0
        var destroyCount = 0

        override fun setRecognitionListener(listener: RecognitionListener) {
            this.listener = listener
        }

        override fun startListening(intent: Intent) {
            startCount++
        }

        override fun stopListening() {
            stopCount++
        }

        override fun cancel() {
            cancelCount++
        }

        override fun destroy() {
            destroyCount++
        }
    }

    private enum class ConnectionCase {
        SAME_CONNECTION,
        CHANGED_CONNECTION,
        REUSED_CONNECTION_NEW_EDITOR,
    }

    private data class VoiceWay(
        val name: String,
        val mode: KeytaoVoiceInput.EndMode,
        val checkWiring: (service: String, view: String) -> Unit,
    )

    private class VoiceSessionHarness(
        val oldEditor: RecordingEditor,
        val oldEditorInfo: Any,
        val recognizer: KeytaoVoiceRecognizer,
    ) {
        val voiceInput = KeytaoVoiceInput()
        var currentConnection: InputConnection? = oldEditor.connection
        var currentEditorInfo: Any? = oldEditorInfo
        var voiceConnection: InputConnection? = null
        var voiceEditorInfo: Any? = null
        var activeRecognizer: KeytaoVoiceRecognizer? = null
        var token: Long = 0L

        fun start(): Long {
            voiceConnection = oldEditor.connection
            voiceEditorInfo = oldEditorInfo
            activeRecognizer = recognizer
            token = voiceInput.start(oldEditor.connection)
            return token
        }

        fun showPartial(text: String, unstable: String = "") {
            voiceInput.runIfCurrent(token) {
                val target = voiceConnection?.takeIf {
                    it === currentConnection && voiceEditorInfo === currentEditorInfo
                } ?: return@runIfCurrent
                voiceInput.partial(token, target, text, unstable)?.let { shown ->
                    target.setComposingText(shown, 1)
                }
            }
        }

        fun end(mode: KeytaoVoiceInput.EndMode): InputConnection? {
            val finished = voiceInput.endOnConnection(
                capturedConnection = voiceConnection,
                currentConnection = currentConnection,
                capturedEditorInfo = voiceEditorInfo,
                currentEditorInfo = currentEditorInfo,
                mode = mode,
            )
            voiceConnection = null
            voiceEditorInfo = null
            val rec = activeRecognizer
            activeRecognizer = null
            rec?.cancel()
            rec?.destroy()
            return finished
        }

        fun deliverLatePartial(text: String) {
            voiceInput.runIfCurrent(token) {
                val target = voiceConnection?.takeIf {
                    it === currentConnection && voiceEditorInfo === currentEditorInfo
                }
                if (target == null) {
                    end(KeytaoVoiceInput.EndMode.KEEP)
                } else {
                    voiceInput.partial(token, target, text)?.let { target.setComposingText(it, 1) }
                }
            }
        }

        fun deliverLateResult(text: String) {
            voiceInput.runIfCurrent(token) {
                val target = voiceConnection?.takeIf {
                    it === currentConnection && voiceEditorInfo === currentEditorInfo
                }
                val finalText = voiceInput.finish(token, target, text)
                end(KeytaoVoiceInput.EndMode.KEEP)
                if (finalText != null && target != null) {
                    target.commitText(finalText, 1)
                }
            }
        }
    }

    private fun serviceSource(): String =
        File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()

    private fun viewSource(): String =
        File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()

    private fun methodBody(source: String, signature: String, nextMarker: String): String {
        val after = source.substringAfter(signature, missingDelimiterValue = "")
        assertTrue("Missing $signature", after.isNotEmpty())
        val body = after.substringBefore(nextMarker, missingDelimiterValue = "")
        assertTrue("Missing end marker $nextMarker after $signature", body.isNotEmpty())
        return body
    }

    private fun assertLeaveBeforeSuper(service: String, signature: String, nextMarker: String, superCall: String) {
        val body = methodBody(service, signature, nextMarker)
        assertFalse("$signature must not call cancelVoiceInput()", body.contains("cancelVoiceInput()"))
        assertTrue("$signature must call leaveVoiceInput()", body.contains("leaveVoiceInput()"))
        assertTrue(
            "$signature must call leaveVoiceInput() before $superCall",
            body.indexOf("leaveVoiceInput()") < body.indexOf(superCall),
        )
    }

    private val allWays: List<VoiceWay> = listOf(
        VoiceWay("ACTION_SCREEN_OFF", KeytaoVoiceInput.EndMode.KEEP) { service, _ ->
            val body = methodBody(service, "private fun registerVoiceScreenOffReceiver()", "private fun unregisterVoiceScreenOffReceiver()")
            assertFalse("ACTION_SCREEN_OFF must not discard words", body.contains("cancelVoiceInput()"))
            assertTrue("ACTION_SCREEN_OFF must call leaveVoiceInput()", body.contains("leaveVoiceInput()"))
        },
        VoiceWay("KeytaoKeyboardView.onWindowFocusChanged(false)", KeytaoVoiceInput.EndMode.KEEP) { service, view ->
            val body = methodBody(view, "override fun onWindowFocusChanged(", "override fun onWindowVisibilityChanged(")
            assertFalse("onWindowFocusChanged must not call onUserInteraction()", body.contains("onUserInteraction()"))
            assertTrue("onWindowFocusChanged must call onKeyboardLeaving()", body.contains("onKeyboardLeaving()"))
            val leaveBody = methodBody(service, "override fun onKeyboardLeaving()", "private fun refreshVoiceRecognitionAvailability()")
            assertTrue("onKeyboardLeaving must call leaveVoiceInput()", leaveBody.contains("leaveVoiceInput()"))
        },
        VoiceWay("KeytaoKeyboardView.onWindowVisibilityChanged(!VISIBLE)", KeytaoVoiceInput.EndMode.KEEP) { service, view ->
            val body = methodBody(view, "override fun onWindowVisibilityChanged(", "private fun showPointerCandidateMenu(")
            assertFalse("onWindowVisibilityChanged must not call onUserInteraction()", body.contains("onUserInteraction()"))
            assertTrue("onWindowVisibilityChanged must call onKeyboardLeaving()", body.contains("onKeyboardLeaving()"))
            val leaveBody = methodBody(service, "override fun onKeyboardLeaving()", "private fun refreshVoiceRecognitionAvailability()")
            assertTrue("onKeyboardLeaving must call leaveVoiceInput()", leaveBody.contains("leaveVoiceInput()"))
        },
        VoiceWay("KeytaoKeyboardView.onDetachedFromWindow", KeytaoVoiceInput.EndMode.KEEP) { service, view ->
            val body = methodBody(view, "override fun onDetachedFromWindow()", "override fun onWindowFocusChanged(")
            assertFalse("onDetachedFromWindow must not call onUserInteraction()", body.contains("onUserInteraction()"))
            assertTrue("onDetachedFromWindow must call onKeyboardLeaving()", body.contains("onKeyboardLeaving()"))
            val leaveBody = methodBody(service, "override fun onKeyboardLeaving()", "private fun refreshVoiceRecognitionAvailability()")
            assertTrue("onKeyboardLeaving must call leaveVoiceInput()", leaveBody.contains("leaveVoiceInput()"))
        },
        VoiceWay("onFinishInputView", KeytaoVoiceInput.EndMode.KEEP) { service, _ ->
            assertLeaveBeforeSuper(service, "override fun onFinishInputView(", "override fun onWindowShown()", "super.onFinishInputView(")
        },
        VoiceWay("onWindowHidden", KeytaoVoiceInput.EndMode.KEEP) { service, _ ->
            assertLeaveBeforeSuper(service, "override fun onWindowHidden()", "override fun onTrimMemory(", "super.onWindowHidden()")
        },
        VoiceWay("onFinishInput", KeytaoVoiceInput.EndMode.KEEP) { service, _ ->
            assertLeaveBeforeSuper(service, "override fun onFinishInput()", "override fun onEvaluateFullscreenMode()", "super.onFinishInput()")
            val body = methodBody(service, "override fun onFinishInput()", "override fun onEvaluateFullscreenMode()")
            assertTrue(
                "onFinishInput must avoid calling finishComposingText() twice when voice already finished currentInputConnection",
                body.contains("voiceFinishedConnection !== currentInputConnection"),
            )
        },
        VoiceWay("onDestroy", KeytaoVoiceInput.EndMode.KEEP) { service, _ ->
            assertLeaveBeforeSuper(service, "override fun onDestroy()", "override fun onCreateInputView()", "super.onDestroy()")
        },
        VoiceWay("onStartInput", KeytaoVoiceInput.EndMode.KEEP) { service, _ ->
            assertLeaveBeforeSuper(service, "override fun onStartInput(", "override fun onStartInputView(", "super.onStartInput(")
            val body = methodBody(service, "override fun onStartInput(", "override fun onStartInputView(")
            assertTrue(
                "onStartInput(restarting=true) must avoid calling finishComposingText() twice when voice already finished currentInputConnection",
                body.contains("restarting && voiceFinishedConnection !== currentInputConnection"),
            )
        },
        VoiceWay("onStartInputView", KeytaoVoiceInput.EndMode.KEEP) { service, _ ->
            assertLeaveBeforeSuper(service, "override fun onStartInputView(", "override fun onFinishInputView(", "super.onStartInputView(")
        },
        VoiceWay("applyEditorInfo(privacy/password)", KeytaoVoiceInput.EndMode.KEEP) { service, _ ->
            val body = methodBody(service, "private fun applyEditorInfo(", "private fun scheduleEditorUpdate(")
            assertFalse("applyEditorInfo must not discard old field words", body.contains("cancelVoiceInput()"))
            assertTrue("applyEditorInfo must call leaveVoiceInput()", body.contains("leaveVoiceInput()"))
        },
        VoiceWay("user cancel button (onUserInteraction)", KeytaoVoiceInput.EndMode.DISCARD) { service, view ->
            val touchBody = methodBody(view, "override fun onTouchEvent(", "private fun trackVerticalVelocity(")
            val closeBranch = touchBody.substringAfter("voiceCloseRect().contains(x, y)").substringBefore("else if")
            assertTrue("Cancel button must call onUserInteraction()", closeBranch.contains("listener?.onUserInteraction()"))
            val interactBody = methodBody(service, "override fun onUserInteraction()", "override fun onKeyboardLeaving()")
            assertTrue("onUserInteraction must call cancelVoiceInput()", interactBody.contains("cancelVoiceInput()"))
        },
        VoiceWay("key pressed while recording (onUserInteraction)", KeytaoVoiceInput.EndMode.DISCARD) { service, view ->
            val touchBody = methodBody(view, "override fun onTouchEvent(", "private fun trackVerticalVelocity(")
            assertTrue("Touch outside voice bar must call onUserInteraction()", touchBody.contains("listener?.onUserInteraction()"))
            val interactBody = methodBody(service, "override fun onUserInteraction()", "override fun onKeyboardLeaving()")
            assertTrue("onUserInteraction must call cancelVoiceInput()", interactBody.contains("cancelVoiceInput()"))
        },
        VoiceWay("emoji search opened", KeytaoVoiceInput.EndMode.DISCARD) { service, _ ->
            val body = methodBody(service, "override fun onEmojiSearchRequested(", "override fun onUnifiedSearchClearQuery()")
            assertTrue("Emoji search must call cancelVoiceInput()", body.contains("cancelVoiceInput()"))
        },
        VoiceWay("no-speech timeout", KeytaoVoiceInput.EndMode.DISCARD) { service, _ ->
            val body = methodBody(service, "private fun scheduleVoiceNoSpeechTimeout(", "private fun retryVoiceAfterSilence(")
            assertTrue("No-speech timeout must call cancelVoiceInput()", body.contains("cancelVoiceInput()"))
        },
    )

    @Test
    fun `table of way x wordsShown x connection state counts exact connection calls and ignores late results`() {
        val service = serviceSource()
        val view = viewSource()

        for (way in allWays) {
            way.checkWiring(service, view)

            for (wordsShown in listOf(true, false)) {
                // No-speech timeout only fires when no words were shown.
                if (way.name == "no-speech timeout" && wordsShown) continue

                for (connCase in ConnectionCase.entries) {
                    val label = "${way.name} | wordsShown=$wordsShown | $connCase"
                    val oldEditor = RecordingEditor()
                    val newEditor = RecordingEditor()
                    val oldInfo = Any()
                    val newInfo = Any()
                    val recognizer = FakeSystemRecognizer()
                    val harness = VoiceSessionHarness(oldEditor, oldInfo, recognizer)
                    harness.start()

                    if (wordsShown) {
                        harness.showPartial("已经看到的话")
                        assertEquals("$label setup partial", listOf("已经看到的话"), oldEditor.setComposingCalls)
                        assertTrue("$label setup composing", oldEditor.isComposing)
                    }

                    when (connCase) {
                        ConnectionCase.SAME_CONNECTION -> Unit
                        ConnectionCase.CHANGED_CONNECTION -> {
                            harness.currentConnection = newEditor.connection
                            harness.currentEditorInfo = newInfo
                        }
                        ConnectionCase.REUSED_CONNECTION_NEW_EDITOR -> {
                            harness.currentConnection = oldEditor.connection
                            harness.currentEditorInfo = newInfo
                        }
                    }

                    val finished = harness.end(way.mode)

                    // Recognizer is always stopped and session becomes idle.
                    assertEquals("$label state idle", KeytaoVoiceInput.State.IDLE, harness.voiceInput.state)
                    assertEquals("$label recognizer cancel", 1, recognizer.cancelCount)
                    assertEquals("$label recognizer destroy", 1, recognizer.destroyCount)

                    // New editor connection NEVER receives any call.
                    assertEquals("$label new editor untouched", 0, newEditor.totalMutationCalls)
                    assertEquals("$label new editor empty", "", newEditor.currentText)

                    val expectsTouchOld = wordsShown && connCase != ConnectionCase.REUSED_CONNECTION_NEW_EDITOR
                    if (!expectsTouchOld) {
                        assertNull("$label returned target", finished)
                        assertEquals("$label finishComposing count", 0, oldEditor.finishComposingCount)
                        assertEquals("$label commit count", emptyList<String>(), oldEditor.commitCalls)
                        val expectedSetCalls = if (wordsShown) listOf("已经看到的话") else emptyList()
                        assertEquals("$label setComposing calls", expectedSetCalls, oldEditor.setComposingCalls)
                    } else if (way.mode == KeytaoVoiceInput.EndMode.KEEP) {
                        assertSame("$label returned old connection", oldEditor.connection, finished)
                        assertEquals("$label no empty clear", listOf("已经看到的话"), oldEditor.setComposingCalls)
                        assertEquals("$label finishComposing once", 1, oldEditor.finishComposingCount)
                        assertEquals("$label no commitText", emptyList<String>(), oldEditor.commitCalls)
                        assertEquals("$label words kept", "已经看到的话", oldEditor.currentText)
                        assertFalse("$label underline removed", oldEditor.isComposing)
                    } else {
                        assertSame("$label returned old connection", oldEditor.connection, finished)
                        assertEquals("$label cleared composing", listOf("已经看到的话", ""), oldEditor.setComposingCalls)
                        assertEquals("$label finishComposing once", 1, oldEditor.finishComposingCount)
                        assertEquals("$label no commitText", emptyList<String>(), oldEditor.commitCalls)
                        assertEquals("$label words discarded", "", oldEditor.currentText)
                        assertFalse("$label underline removed", oldEditor.isComposing)
                    }

                    // Late results after ending must be ignored completely.
                    val oldMutationsAfterEnd = oldEditor.totalMutationCalls
                    val oldTextAfterEnd = oldEditor.currentText
                    harness.deliverLatePartial("迟到的增量")
                    harness.deliverLateResult("迟到的最终结果")
                    assertEquals("$label late results ignored on old", oldMutationsAfterEnd, oldEditor.totalMutationCalls)
                    assertEquals("$label late text unchanged", oldTextAfterEnd, oldEditor.currentText)
                    assertEquals("$label late results ignored on new", 0, newEditor.totalMutationCalls)
                }
            }
        }
    }

    @Test
    fun `chained leaving ways in real order produce no double text and finish composing once`() {
        val sequences = listOf(
            "view hooks before window/input finish" to listOf(
                "onWindowFocusChanged(false)",
                "onWindowVisibilityChanged(GONE)",
                "ACTION_SCREEN_OFF",
                "onFinishInputView",
                "onWindowHidden",
                "onFinishInput",
                "onDetachedFromWindow",
            ),
            "screen off followed by input finish" to listOf(
                "ACTION_SCREEN_OFF",
                "onFinishInputView",
                "onWindowHidden",
                "onFinishInput",
            ),
            "dialog popup focus loss while keyboard stays on screen" to listOf(
                "onWindowFocusChanged(false)",
            ),
        )

        for ((name, steps) in sequences) {
            val editor = RecordingEditor()
            val editorInfo = Any()
            val recognizer = FakeSystemRecognizer()
            val harness = VoiceSessionHarness(editor, editorInfo, recognizer)
            harness.start()
            harness.showPartial("锁屏前说的话")

            var firstFinished: InputConnection? = null
            steps.forEachIndexed { idx, step ->
                val result = harness.end(KeytaoVoiceInput.EndMode.KEEP)
                if (idx == 0) {
                    firstFinished = result
                    assertSame("$name first step ($step) finishes captured connection", editor.connection, result)
                } else {
                    assertNull("$name follow-up step ($step) is a no-op", result)
                }
            }

            assertSame(editor.connection, firstFinished)
            assertEquals("$name text preserved without duplication", "锁屏前说的话", editor.currentText)
            assertFalse("$name composing cleared", editor.isComposing)
            assertEquals("$name setComposing never cleared", listOf("锁屏前说的话"), editor.setComposingCalls)
            assertEquals("$name finishComposing called once", 1, editor.finishComposingCount)
            assertEquals("$name commitText never called", emptyList<String>(), editor.commitCalls)
            assertEquals("$name recognizer cancelled once", 1, recognizer.cancelCount)
            assertEquals("$name recognizer destroyed once", 1, recognizer.destroyCount)

            harness.deliverLatePartial("迟到")
            harness.deliverLateResult("锁屏后绝不重复写入")
            assertEquals("$name late results ignored", "锁屏前说的话", editor.currentText)
            assertEquals("$name finishComposing still once", 1, editor.finishComposingCount)
        }
    }

    @Test
    fun `privacy or password field keeps old field words and writes nothing to password field`() {
        val oldEditor = RecordingEditor()
        val passwordEditor = RecordingEditor()
        val oldInfo = Any()
        val passwordInfo = Any()
        val recognizer = FakeSystemRecognizer()
        val harness = VoiceSessionHarness(oldEditor, oldInfo, recognizer)
        harness.start()
        harness.showPartial("普通输入框内容")

        // Switch focus directly to password editor (new connection + password EditorInfo).
        harness.currentConnection = passwordEditor.connection
        harness.currentEditorInfo = passwordInfo
        val finished = harness.end(KeytaoVoiceInput.EndMode.KEEP)

        assertSame(oldEditor.connection, finished)
        assertEquals("普通输入框内容", oldEditor.currentText)
        assertFalse(oldEditor.isComposing)
        assertEquals(listOf("普通输入框内容"), oldEditor.setComposingCalls)
        assertEquals(1, oldEditor.finishComposingCount)
        assertEquals(0, passwordEditor.totalMutationCalls)
        assertEquals("", passwordEditor.currentText)
        assertFalse(
            KeytaoVoiceInput.isOffered(
                recognitionAvailable = true,
                privacyAllowed = false,
                hasComposition = false,
                hasConfiguredAction = false,
                permanentlyDenied = false,
            ),
        )

        // Late results after switching to password field touch neither field.
        harness.deliverLatePartial("泄密")
        harness.deliverLateResult("绝不能写入密码框")
        assertEquals("普通输入框内容", oldEditor.currentText)
        assertEquals(0, passwordEditor.totalMutationCalls)
    }

    @Test
    fun `holds for SenseVoice client during recording and transcribing with late results ignored`() {
        val cancels = mutableListOf<Pair<Long, Long>>()
        var transportCallbacks: SpeechServiceTransport.Callbacks? = null
        val transport = object : SpeechServiceTransport {
            override fun bind(bindingId: Long, callbacks: SpeechServiceTransport.Callbacks): Boolean {
                transportCallbacks = callbacks
                callbacks.onConnected(bindingId)
                return true
            }

            override fun unbind(bindingId: Long) {}
            override fun sendStart(bindingId: Long, sessionId: Long, model: SpeechModelSpec, testAudioPath: String?): Boolean = true
            override fun sendStop(bindingId: Long, sessionId: Long): Boolean = true
            override fun sendCancel(bindingId: Long, sessionId: Long): Boolean {
                cancels.add(bindingId to sessionId)
                return true
            }
        }
        val scheduler = object : SpeechScheduler {
            override fun schedule(delayMs: Long, action: Runnable) = SpeechScheduler.Cancellable {}
        }
        val model = SpeechModelSpec(version = "1", path = "/tmp/model.gguf")

        // Case 1: SenseVoice while RECORDING, screen off / window focus lost.
        run {
            cancels.clear()
            val conn = KeytaoSpeechConnection(transport, scheduler)
            val client = OfflineSpeechRecognizerClient(conn) { model }
            val editor = RecordingEditor()
            val editorInfo = Any()
            val voice = KeytaoVoiceInput()
            val token = voice.start(editor.connection)
            val capturedConn = editor.connection
            val capturedInfo = editorInfo

            var activeClient: KeytaoVoiceRecognizer? = client
            val sid = conn.startSession(model, object : ink.rea.keytao_app.speech.SpeechClientListener {
                override fun onReadyForSpeech() {}
                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {}
                override fun onEndOfSpeech() {
                    voice.runIfCurrent(token) { voice.transcribe() }
                }

                override fun onPartialResults(fixed: String, open: String) {
                    voice.runIfCurrent(token) {
                        voice.partial(token, capturedConn, fixed, open)?.let {
                            capturedConn.setComposingText(it, 1)
                        }
                    }
                }

                override fun onResults(text: String) {
                    voice.runIfCurrent(token) {
                        val finalText = voice.finish(token, capturedConn, text)
                        activeClient?.cancel()
                        activeClient?.destroy()
                        activeClient = null
                        if (finalText != null) capturedConn.commitText(finalText, 1)
                    }
                }

                override fun onError(errorCode: Int) {}
            })

            val cb = requireNotNull(transportCallbacks)
            cb.onReady(sid)
            cb.onPartial(sid, "离线语音", "识别中")
            assertEquals("离线语音识别中", editor.currentText)
            assertTrue(editor.isComposing)

            // Leave keyboard (e.g. onWindowFocusChanged(false) -> ACTION_SCREEN_OFF -> onWindowHidden).
            val finished = voice.endOnConnection(capturedConn, capturedConn, capturedInfo, capturedInfo, KeytaoVoiceInput.EndMode.KEEP)
            conn.cancelSession(sid)
            client.destroy()
            activeClient = null

            assertSame(capturedConn, finished)
            assertEquals(KeytaoVoiceInput.State.IDLE, voice.state)
            assertEquals("离线语音识别中", editor.currentText)
            assertFalse(editor.isComposing)
            assertEquals(1, editor.finishComposingCount)
            assertEquals(listOf("离线语音识别中"), editor.setComposingCalls)
            assertEquals(listOf(1L to sid), cancels)

            // Late callbacks from :speech process are ignored.
            cb.onPartial(sid, "离线语音识别中", "后续")
            cb.onEndOfSpeech(sid)
            cb.onResult(sid, "离线语音识别中后续")
            cb.onError(sid, SpeechRecognizer.ERROR_AUDIO)
            assertEquals("离线语音识别中", editor.currentText)
            assertEquals(emptyList<String>(), editor.commitCalls)
            assertEquals(1, editor.finishComposingCount)
        }

        // Case 2: SenseVoice while TRANSCRIBING (after onEndOfSpeech), keyboard hides before result arrives.
        run {
            cancels.clear()
            val conn = KeytaoSpeechConnection(transport, scheduler)
            val editor = RecordingEditor()
            val editorInfo = Any()
            val voice = KeytaoVoiceInput()
            val token = voice.start(editor.connection)
            val capturedConn = editor.connection
            val capturedInfo = editorInfo

            val sid = conn.startSession(model, object : ink.rea.keytao_app.speech.SpeechClientListener {
                override fun onReadyForSpeech() {}
                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {}
                override fun onEndOfSpeech() {
                    voice.runIfCurrent(token) { voice.transcribe() }
                }

                override fun onPartialResults(fixed: String, open: String) {
                    voice.runIfCurrent(token) {
                        voice.partial(token, capturedConn, fixed, open)?.let {
                            capturedConn.setComposingText(it, 1)
                        }
                    }
                }

                override fun onResults(text: String) {
                    voice.runIfCurrent(token) {
                        val finalText = voice.finish(token, capturedConn, text)
                        if (finalText != null) capturedConn.commitText(finalText, 1)
                    }
                }

                override fun onError(errorCode: Int) {}
            })

            val cb = requireNotNull(transportCallbacks)
            cb.onReady(sid)
            cb.onPartial(sid, "转写前的话", "")
            cb.onEndOfSpeech(sid)
            assertEquals(KeytaoVoiceInput.State.TRANSCRIBING, voice.state)

            val finished = voice.endOnConnection(capturedConn, capturedConn, capturedInfo, capturedInfo, KeytaoVoiceInput.EndMode.KEEP)
            conn.cancelSession(sid)
            assertSame(capturedConn, finished)
            assertEquals("转写前的话", editor.currentText)
            assertFalse(editor.isComposing)
            assertEquals(1, editor.finishComposingCount)
            assertEquals(listOf(1L to sid), cancels)

            cb.onResult(sid, "迟到的最终文本")
            assertEquals("转写前的话", editor.currentText)
            assertEquals(emptyList<String>(), editor.commitCalls)
        }
    }

    @Test
    fun `voice listener callbacks never discard old field words when write target is lost`() {
        val service = serviceSource()
        val voiceReqBody = methodBody(
            service,
            "override fun onVoiceInputRequested(): Boolean",
            "private fun commitCompositionBeforeDirectInput()",
        )
        val listenerBody = voiceReqBody.substringAfter("recognizer.setRecognitionListener(")
            .substringBefore("recognizer.startListening(")
        assertFalse(
            "RecognitionListener callbacks must not call cancelVoiceInput() and wipe old field's shown words",
            listenerBody.contains("cancelVoiceInput()"),
        )
        assertTrue(
            "RecognitionListener callbacks must use leaveVoiceInput() when target is lost or ending",
            listenerBody.contains("leaveVoiceInput()"),
        )
    }
}
