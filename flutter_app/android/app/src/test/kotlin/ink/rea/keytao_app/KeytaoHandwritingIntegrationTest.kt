package ink.rea.keytao_app

import android.content.ComponentCallbacks2
import android.text.InputType
import android.view.inputmethod.EditorInfo
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.random.Random
import java.io.File

/**
 * Behavioral integration tests for the Android handwriting keyboard covering
 * Rules 1–10 and all review repairs (MF-1 through MF-9 and Small 1–8) without
 * any source-text grep checks.
 */
class KeytaoHandwritingIntegrationTest {

    // ── Shared pure test doubles (Contract §4 reference session + host) ──────

    private class RefSession(private val nextGen: () -> Long) {
        var phase = "idle"
        var generation = nextGen()
        var strokeCount = 0
        var candidates = emptyList<Pair<String, Float>>()
        var committedText: String? = null
        var selectedIndex = 0
        var waitingKeyCommit = false
        var recognitionPending = false

        private fun json(
            effect: String = "none",
            text: String? = null,
            previousText: String? = null,
            deleteChars: Int = 0,
            deleteUtf16: Int = 0,
            consumed: Boolean = true,
            popStroke: Boolean = false,
            strokesCleared: Boolean = false,
            needRecognize: Boolean = false,
            cancelTimer: Boolean = false,
            autoCommitDelayMs: Int? = null,
            flushPendingKeys: Boolean = false,
            stale: Boolean = false,
        ): String {
            val arr = JSONArray()
            for ((t, s) in candidates) {
                arr.put(JSONObject().put("text", t).put("score", s.toDouble()))
            }
            val state = JSONObject()
                .put("phase", phase)
                .put("generation", generation)
                .put("strokeCount", strokeCount)
                .put("replaceable", phase == "replaceable")
                .put("waitingKeyCommit", waitingKeyCommit)
                .put("recognitionPending", recognitionPending)
                .put("selectedIndex", selectedIndex)
                .put("candidates", arr)
            return JSONObject()
                .put("effect", effect)
                .put("text", text ?: JSONObject.NULL)
                .put("previousText", previousText ?: JSONObject.NULL)
                .put("deleteChars", deleteChars)
                .put("deleteUtf16", deleteUtf16)
                .put("consumed", consumed)
                .put("popStroke", popStroke)
                .put("strokesCleared", strokesCleared)
                .put("needRecognize", needRecognize)
                .put("cancelTimer", cancelTimer)
                .put("autoCommitDelayMs", autoCommitDelayMs ?: JSONObject.NULL)
                .put("flushPendingKeys", flushPendingKeys)
                .put("stale", stale)
                .put("state", state)
                .toString()
        }

        private fun toIdle() {
            strokeCount = 0
            candidates = emptyList()
            committedText = null
            selectedIndex = 0
            waitingKeyCommit = false
            recognitionPending = false
            generation = nextGen()
            phase = "idle"
        }

        fun strokeDown(): String {
            if (waitingKeyCommit) {
                val first = candidates.firstOrNull()?.first
                val had = strokeCount > 0
                strokeCount = 0
                candidates = emptyList()
                committedText = null
                selectedIndex = 0
                waitingKeyCommit = false
                recognitionPending = false
                generation = nextGen()
                phase = "writing"
                return json(
                    effect = if (first != null) "commit" else "none",
                    text = first,
                    strokesCleared = had,
                    cancelTimer = true,
                    flushPendingKeys = true,
                )
            }
            if (phase == "replaceable") {
                candidates = emptyList()
                committedText = null
                selectedIndex = 0
            }
            recognitionPending = false
            generation = nextGen()
            phase = "writing"
            return json(cancelTimer = true)
        }

        fun strokeUp(): String {
            strokeCount += 1
            recognitionPending = true
            generation = nextGen()
            phase = "composing"
            return json(needRecognize = true, cancelTimer = true)
        }

        fun strokeCancel(): String {
            if (phase != "writing") return json(consumed = false)
            phase = if (strokeCount > 0) "composing" else "idle"
            return json(cancelTimer = true)
        }

        fun recognitionResult(gen: Long, raw: String): String {
            if (gen != generation || strokeCount == 0) return json(stale = true)
            val arr = runCatching {
                val t = raw.trim()
                if (t.startsWith("[")) JSONArray(t) else JSONObject(t).optJSONArray("candidates")
            }.getOrNull()
            val parsed = mutableListOf<Pair<String, Float>>()
            if (arr != null) {
                for (i in 0 until arr.length()) {
                    val o = arr.optJSONObject(i) ?: continue
                    val txt = o.optString("text")
                    if (txt.isNotEmpty()) parsed.add(txt to o.optDouble("score", 0.0).toFloat())
                }
            }
            recognitionPending = false
            if (waitingKeyCommit) {
                val first = parsed.firstOrNull()?.first
                toIdle()
                return json(
                    effect = if (first != null) "commit" else "none",
                    text = first,
                    strokesCleared = true,
                    cancelTimer = true,
                    flushPendingKeys = true,
                )
            }
            candidates = parsed
            selectedIndex = 0
            return json(autoCommitDelayMs = if (candidates.isNotEmpty()) 500 else null)
        }

        fun timerFired(gen: Long): String {
            if (gen != generation || strokeCount == 0) return json(stale = true)
            if (waitingKeyCommit) {
                val first = candidates.firstOrNull()?.first
                toIdle()
                return json(
                    effect = if (first != null) "commit" else "none",
                    text = first,
                    strokesCleared = true,
                    cancelTimer = true,
                    flushPendingKeys = true,
                )
            }
            val first = candidates.firstOrNull()?.first ?: return json(stale = true)
            strokeCount = 0
            committedText = first
            selectedIndex = 0
            phase = "replaceable"
            return json(effect = "commit", text = first, strokesCleared = true, cancelTimer = true)
        }

        fun selectCandidate(index: Int): String {
            if (index !in candidates.indices) return json(consumed = false)
            if (phase == "replaceable") {
                val prev = committedText.orEmpty()
                val next = candidates[index].first
                val alreadyCommitted = index == selectedIndex
                toIdle()
                if (alreadyCommitted) return json()
                return json(
                    effect = "replace",
                    text = next,
                    previousText = prev,
                    deleteChars = prev.codePointCount(0, prev.length),
                    deleteUtf16 = prev.length,
                )
            }
            val next = candidates[index].first
            val had = strokeCount > 0
            val wasWaiting = waitingKeyCommit
            toIdle()
            return json(
                effect = "commit",
                text = next,
                strokesCleared = had,
                cancelTimer = true,
                flushPendingKeys = wasWaiting,
            )
        }

        fun backspace(): String {
            if (waitingKeyCommit) {
                val first = candidates.firstOrNull()?.first
                val had = strokeCount > 0
                toIdle()
                return json(
                    effect = if (first != null) "commit" else "none",
                    text = first,
                    consumed = false,
                    strokesCleared = had,
                    cancelTimer = true,
                    flushPendingKeys = true,
                )
            }
            if (strokeCount > 0) {
                strokeCount -= 1
                generation = nextGen()
                return if (strokeCount == 0) {
                    candidates = emptyList()
                    phase = "idle"
                    json(consumed = true, strokesCleared = true, cancelTimer = true)
                } else {
                    recognitionPending = true
                    phase = "composing"
                    json(consumed = true, popStroke = true, needRecognize = true, cancelTimer = true)
                }
            }
            if (phase == "replaceable") toIdle()
            return json(consumed = false, cancelTimer = true)
        }

        fun beforeKeyCommit(): String {
            if (waitingKeyCommit) return json(effect = "wait")
            if (phase == "writing") {
                strokeCount += 1
                recognitionPending = true
                waitingKeyCommit = true
                generation = nextGen()
                phase = "composing"
                return json(effect = "wait", needRecognize = true, cancelTimer = true, autoCommitDelayMs = 2000)
            }
            if (strokeCount > 0) {
                if (recognitionPending) {
                    waitingKeyCommit = true
                    return json(effect = "wait", cancelTimer = true, autoCommitDelayMs = 2000)
                }
                val first = candidates.firstOrNull()?.first
                toIdle()
                return json(
                    effect = if (first != null) "commit" else "none",
                    text = first,
                    strokesCleared = true,
                    cancelTimer = true,
                )
            }
            if (phase == "replaceable") toIdle()
            return json()
        }

        fun invalidateReplace(): String {
            if (phase == "replaceable") toIdle()
            return json()
        }

        fun reset(): String {
            val had = strokeCount > 0
            val wasWaiting = waitingKeyCommit
            toIdle()
            return json(strokesCleared = had, cancelTimer = true, flushPendingKeys = wasWaiting)
        }
    }

    private sealed interface ModelQueueJob {
        data class Load(val path: String) : ModelQueueJob
        data class Recognize(val generation: Long, val snapshot: HandwritingStrokeSnapshot, val path: String) : ModelQueueJob
        data object Unload : ModelQueueJob
    }

    private class FakeNative : KeytaoHandwritingNative {
        private var gen = 0L
        private var nextId = 1L
        val sessions = mutableMapOf<Long, RefSession>()
        var loaded = false
        var loadFileResult = true
        var loadCount = 0
        var unloadCount = 0
        var recognizeWhileUnloadedCount = 0
        var nextRecognizeCandidatesJson: String = """[{"text":"你","score":0.95}]"""
        val deletedFiles = mutableListOf<String>()

        override fun loadFile(path: String): Boolean {
            loadCount++
            loaded = loadFileResult
            return loaded
        }
        override fun isLoaded(): Boolean = loaded
        override fun unload() {
            unloadCount++
            loaded = false
        }
        override fun recognize(
            pointsXy: FloatArray,
            strokeLengths: IntArray,
            areaWidth: Float,
            areaHeight: Float,
            generation: Long,
            maxCandidates: Int,
            preferSimplified: Boolean,
        ): String {
            if (!loaded) {
                recognizeWhileUnloadedCount++
                return """{"ok":false,"generation":$generation,"cancelled":false,"error":"model not loaded","candidates":[]}"""
            }
            return """{"ok":true,"generation":$generation,"cancelled":false,"candidates":$nextRecognizeCandidatesJson}"""
        }
        override fun modelStatus(dataDir: String): String = """{"state":"missing"}"""
        override fun modelDownload(dataDir: String): String = """{"state":"missing"}"""
        override fun modelCancel() {}
        override fun deleteFile(path: String): Boolean {
            deletedFiles.add(path)
            return true
        }
        override fun sessionCreate(): Long {
            val id = nextId++
            sessions[id] = RefSession { ++gen }
            return id
        }
        override fun sessionDestroy(session: Long) { sessions.remove(session) }
        override fun sessionStrokeDown(session: Long) = sessions[session]!!.strokeDown()
        override fun sessionStrokeUp(session: Long) = sessions[session]!!.strokeUp()
        override fun sessionStrokeCancel(session: Long) = sessions[session]!!.strokeCancel()
        override fun sessionRecognitionResult(session: Long, generation: Long, candidatesJson: String, elapsedMs: Int) =
            sessions[session]!!.recognitionResult(generation, candidatesJson)
        override fun sessionTimerFired(session: Long, generation: Long) = sessions[session]!!.timerFired(generation)
        override fun sessionSelectCandidate(session: Long, index: Int) = sessions[session]!!.selectCandidate(index)
        override fun sessionBackspace(session: Long) = sessions[session]!!.backspace()
        override fun sessionBeforeKeyCommit(session: Long) = sessions[session]!!.beforeKeyCommit()
        override fun sessionInvalidateReplace(session: Long) = sessions[session]!!.invalidateReplace()
        override fun sessionReset(session: Long) = sessions[session]!!.reset()
        override fun sessionState(session: Long) = sessions[session]!!.reset()
    }

    private class FakeHost(
        private val native: FakeNative? = null,
        private val onReplay: (String) -> Unit = {},
    ) : KeytaoHandwritingHost<String> {
        val editor = StringBuilder()
        val commits = mutableListOf<String>()
        val replayedKeys = mutableListOf<String>()
        val modelQueue = ArrayDeque<ModelQueueJob>()
        val mainCallbacks = ArrayDeque<() -> Unit>()
        var padStrokes = 0
        var activeStroke = false
        var padVisible = true
        var timerGeneration: Long? = null
        var statusChecks = 0
        var pollScheduled = false
        var uiStateUpdates = mutableListOf<HandwritingUiState>()
        var lastCandidates: List<HandwritingCandidate> = emptyList()
        var clearStrokesCount = 0

        override fun commitText(text: String) {
            editor.append(text)
            commits.add(text)
        }
        override fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String) {
            editor.delete(editor.length - deleteUtf16, editor.length)
            editor.append(text)
            commits.add("replace:$deleteUtf16:$text")
        }
        override fun clearStrokes() {
            padStrokes = 0
            activeStroke = false
            clearStrokesCount++
        }
        override fun popStroke() {
            activeStroke = false
            if (padStrokes > 0) padStrokes -= 1
        }
        override fun startNewStroke(x: Float, y: Float) {
            if (padVisible) activeStroke = true
        }
        override fun finishActiveStrokeForWait() {
            if (activeStroke) {
                activeStroke = false
                padStrokes += 1
            }
        }
        override fun ignoreActivePointerUntilDown() {
            activeStroke = false
        }
        override fun snapshotStrokes(): HandwritingStrokeSnapshot? {
            if (!padVisible || padStrokes <= 0) return null
            return HandwritingStrokeSnapshot(FloatArray(padStrokes * 4) { 10f }, IntArray(padStrokes) { 2 }, 300f, 176f)
        }
        override fun replayPendingKey(key: String) {
            replayedKeys.add(key)
            onReplay(key)
        }
        override fun scheduleSessionTimer(generation: Long, delayMs: Long) { timerGeneration = generation }
        override fun cancelSessionTimer() { timerGeneration = null }
        override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String) {
            modelQueue.addLast(ModelQueueJob.Recognize(generation, snapshot, path))
        }
        override fun runLoadFileAsync(path: String) {
            modelQueue.addLast(ModelQueueJob.Load(path))
        }
        override fun runUnloadAsync() {
            modelQueue.addLast(ModelQueueJob.Unload)
        }
        override fun runCheckModelStatusAsync() { statusChecks++ }
        override fun runDownloadModelAsync() {}
        override fun scheduleDownloadPoll(delayMs: Long) { pollScheduled = true }
        override fun cancelDownloadPoll() { pollScheduled = false }
        override fun scheduleIdleUnload(delayMs: Long) {}
        override fun cancelIdleUnload() {}
        override fun onUiStateChanged(uiState: HandwritingUiState) { uiStateUpdates.add(uiState) }
        override fun onCandidatesChanged(candidates: List<HandwritingCandidate>, selectedIndex: Int, replaceable: Boolean) {
            lastCandidates = candidates
        }
        override fun onDownloadCompletedFadeOut() {}

        fun stepOneModelJob(ctrl: KeytaoHandwritingController<String>, deliverMainImmediately: Boolean = false): Boolean {
            val n = native ?: error("FakeNative required to step model queue")
            val job = modelQueue.removeFirstOrNull() ?: return false
            when (job) {
                is ModelQueueJob.Load -> {
                    if (!n.isLoaded() && !n.loadFile(job.path)) {
                        mainCallbacks.addLast { ctrl.onLoadFileFinished(job.path, false) }
                    }
                }
                is ModelQueueJob.Recognize -> {
                    if (!n.isLoaded() && !n.loadFile(job.path)) {
                        mainCallbacks.addLast { ctrl.onLoadFileFinished(job.path, false) }
                    } else {
                        val raw = n.recognize(
                            job.snapshot.pointsXy,
                            job.snapshot.strokeLengths,
                            job.snapshot.areaWidth,
                            job.snapshot.areaHeight,
                            job.generation,
                            HANDWRITING_MAX_CANDIDATES,
                            true,
                        )
                        val res = HandwritingRecognizeResult.fromJson(raw, job.generation)
                        mainCallbacks.addLast { ctrl.onRecognitionFinished(res) }
                    }
                }
                ModelQueueJob.Unload -> {
                    if (n.isLoaded()) n.unload()
                }
            }
            if (deliverMainImmediately) {
                drainMainCallbacks()
            }
            return true
        }

        fun drainMainCallbacks() {
            while (mainCallbacks.isNotEmpty()) {
                mainCallbacks.removeFirst().invoke()
            }
        }

        fun drainAll(ctrl: KeytaoHandwritingController<String>) {
            while (modelQueue.isNotEmpty() || mainCallbacks.isNotEmpty()) {
                if (modelQueue.isNotEmpty()) stepOneModelJob(ctrl)
                drainMainCallbacks()
            }
        }
    }

    private fun loadBuiltInConfig(id: String): KeytaoAndroidImeConfig {
        val golden = File("../../../crates/keytao-theme/tests/fixtures/keyboard-layouts-golden.txt")
        val target = "$id ime\t"
        val line = golden.useLines { lines -> lines.first { it.startsWith(target) } }
        return KeytaoAndroidImeConfig.parse(line.substringAfter('\t'))
    }

    // ── Rule 1: Built-in handwriting layout geometry & other keyboards unaffected ──

    @Test
    fun `rule 1 handwriting layout places single rowSpan 3 pad and other layouts contain none`() {
        val hw = loadBuiltInConfig("keytao.handwriting")
        val letters = hw.rowsForLayer("letters", english = false)
        val pads = letters.flatten().filter { it.action.type == KeyCommandTypes.HANDWRITING }
        assertEquals(1, pads.size)
        assertEquals(3, pads[0].rowSpan)
        assertEquals("手写区", pads[0].accessibilityLabel)

        val qwerty = loadBuiltInConfig("keytao.qwerty26")
        assertTrue(
            "non-handwriting keyboard has no handwriting pad",
            qwerty.rowsForLayer("letters", english = false).flatten().none { it.action.type == KeyCommandTypes.HANDWRITING },
        )
    }

    // ── Rule 7 / MF-3 (coordinator decision): password keeps English, private keeps pad ──

    @Test
    fun `rule 7 password fields force English keyboard while private fields keep handwriting pad without learning`() {
        val hw = loadBuiltInConfig("keytao.handwriting")

        val passwordTypes = listOf(
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD,
        )
        for (inputType in passwordTypes) {
            val privacy = KeytaoEditorPolicy.resolvePrivacyMode(inputType, 0)
            val forceEnglish = !privacy.allowsComposing || KeytaoEditorPolicy.isDirectInputEditor(inputType)
            assertFalse("password field disables learning", privacy.allowsLearning)
            assertTrue("password field forces English letters", forceEnglish)
            val rows = hw.rowsForLayer("letters", english = forceEnglish)
            assertTrue(
                "password field renders English QWERTY instead of handwriting pad",
                rows.flatten().none { it.action.type == KeyCommandTypes.HANDWRITING },
            )
            assertTrue(
                "password field exposes Latin letter keys",
                rows.flatten().any { it.label.equals("q", ignoreCase = true) },
            )
        }

        val privatePrivacy = KeytaoEditorPolicy.resolvePrivacyMode(
            InputType.TYPE_CLASS_TEXT,
            EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING,
        )
        val privateForceEnglish = !privatePrivacy.allowsComposing
        assertFalse("private field disables learning", privatePrivacy.allowsLearning)
        assertFalse("private field does not force English over handwriting pad", privateForceEnglish)
        val privateRows = hw.rowsForLayer("letters", english = privateForceEnglish)
        assertEquals(
            "private field keeps the handwriting pad",
            1,
            privateRows.flatten().count { it.action.type == KeyCommandTypes.HANDWRITING },
        )
    }

    // ── MF-1: Hide -> Show restores padVisible, triggers status check, resumes download poll ──

    @Test
    fun `mf1 hide then show resumes download polling and requests model status check`() {
        val native = FakeNative()
        val host = FakeHost()
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.MISSING))
        ctrl.onDownloadButtonTapped()
        assertTrue(host.pollScheduled)

        ctrl.onKeyboardHidden()
        assertFalse("poll stops while hidden", host.pollScheduled)

        val checksBefore = host.statusChecks
        ctrl.onKeyboardShownWithPad(padCurrentlyVisible = true)
        assertTrue("status check runs on reopen", host.statusChecks > checksBefore)
        assertTrue("download poll resumes on reopen", host.pollScheduled)
    }

    // ── MF-2: View recreation throws away strokes & session without committing, shows download state immediately ──

    @Test
    fun `mf2 view recreation drops strokes and replaceable candidates without committing and pushes download state at once`() {
        val native = FakeNative().apply { loaded = true }
        val host = FakeHost()
        val ctrl = KeytaoHandwritingController(native, host)

        // 1. Active strokes + queued key on old view -> view recreated -> nothing committed, both cleared
        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/m.kthw"))
        assertTrue(ctrl.onStrokeDown(20f, 20f))
        host.activeStroke = false
        host.padStrokes = 1
        ctrl.onStrokeUp()
        assertTrue(ctrl.onBeforeKeyCommit("，"))

        host.uiStateUpdates.clear()
        ctrl.onViewRecreated(padVisibleOnNewView = true)

        assertTrue("rotation/recreation commits nothing", host.commits.isEmpty())
        assertTrue("rotation/recreation discards pending keys", host.replayedKeys.isEmpty())
        assertEquals(0, host.padStrokes)
        assertEquals(HandwritingSessionPhase.IDLE, ctrl.currentSessionState.phase)
        assertEquals(0, ctrl.currentSessionState.strokeCount)
        assertEquals(HandwritingModelState.READY, host.uiStateUpdates.last().modelState)

        // 2. Download state (MISSING / FAILED / DOWNLOADING) is pushed onto new view at once even if uiState unchanged
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.MISSING))
        ctrl.onDownloadButtonTapped()
        ctrl.onModelStatusChecked(
            HandwritingModelStatus(state = HandwritingModelState.DOWNLOADING, done = 2_900_000L, total = HANDWRITING_DEFAULT_MODEL_SIZE_BYTES),
        )
        host.uiStateUpdates.clear()
        host.pollScheduled = false

        ctrl.onViewRecreated(padVisibleOnNewView = true)
        assertEquals(1, host.uiStateUpdates.size)
        assertEquals(HandwritingModelState.DOWNLOADING, host.uiStateUpdates.single().modelState)
        assertTrue("download polling resumes on new view", host.pollScheduled)
    }

    // ── MF-5: strokeDown replaying pending layer-switch key cancels Rust writing phase ──

    @Test
    fun `mf5 strokeDown replaying pending layer switch cancels writing so target layer keys are not blocked`() {
        val native = FakeNative().apply { loaded = true }
        lateinit var host: FakeHost
        lateinit var ctrl: KeytaoHandwritingController<String>
        host = FakeHost(
            onReplay = { key ->
                if (key == "123") {
                    host.padVisible = false
                    ctrl.onPadVisibleChanged(false)
                }
            },
        )
        ctrl = KeytaoHandwritingController(native, host)
        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/m.kthw"))

        assertTrue(ctrl.onStrokeDown(40f, 40f))
        host.activeStroke = false
        host.padStrokes = 1
        ctrl.onStrokeUp()
        assertTrue("123 waits for recognition", ctrl.onBeforeKeyCommit("123"))

        // Touch down on pad before recognition returns -> replays "123", hiding pad
        val accepted = ctrl.onStrokeDown(50f, 50f)
        assertFalse("strokeDown returns false once replayed key hid the pad", accepted)
        assertEquals(listOf("123"), host.replayedKeys)
        assertEquals(HandwritingSessionPhase.IDLE, ctrl.currentSessionState.phase)
        assertFalse("next key on numbers layer executes immediately", ctrl.onBeforeKeyCommit("1"))
    }

    // ── MF-6: Initial status check returning MISSING replays pending user keys ──

    @Test
    fun `mf6 unknown status resolving to missing drops pre-check strokes without losing pending keys`() {
        val native = FakeNative()
        val host = FakeHost()
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        assertEquals(HandwritingModelState.UNKNOWN, ctrl.uiState.modelState)
        assertTrue(ctrl.onStrokeDown(30f, 30f))
        assertTrue(ctrl.onBeforeKeyCommit("，"))

        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.MISSING))
        assertEquals(HandwritingModelState.MISSING, ctrl.uiState.modelState)
        assertEquals(0, host.padStrokes)
        assertEquals(listOf("，"), host.replayedKeys)
    }

    // ── MF-9 & Second-Review Repairs (MF2-1, MF2-2): one ordered FIFO model queue ──

    @Test
    fun `mf9 trimMemory skips UI_HIDDEN and idle unload after stroke leaves model unloaded`() {
        @Suppress("DEPRECATION")
        run {
            assertFalse(shouldUnloadHandwritingForTrimMemory(ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN))
            assertFalse(shouldUnloadHandwritingForTrimMemory(ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE))
            assertFalse(shouldUnloadHandwritingForTrimMemory(ComponentCallbacks2.TRIM_MEMORY_BACKGROUND))
            assertTrue(shouldUnloadHandwritingForTrimMemory(ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW))
            assertTrue(shouldUnloadHandwritingForTrimMemory(ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL))
            assertTrue(shouldUnloadHandwritingForTrimMemory(ComponentCallbacks2.TRIM_MEMORY_MODERATE))
            assertTrue(shouldUnloadHandwritingForTrimMemory(ComponentCallbacks2.TRIM_MEMORY_COMPLETE))
        }

        // Hide + idle unload queued after warm-up load -> FIFO [load, unload] leaves model unloaded
        val native = FakeNative()
        val host = FakeHost(native)
        val ctrl = KeytaoHandwritingController(native, host)
        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/m.kthw"))
        ctrl.onStrokeDown(20f, 20f)
        ctrl.onKeyboardHidden()
        ctrl.onIdleUnloadTimerFired()
        host.drainAll(ctrl)
        assertFalse("model is unloaded after idle unload runs in FIFO order", native.isLoaded())
        assertEquals(1, native.unloadCount)
    }

    @Test
    fun `mf2_1 memory warning between two strokes keeps model loaded for the active second stroke`() {
        val native = FakeNative()
        val host = FakeHost(native)
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/m.kthw"))

        // Stroke 1 queues load #1, cancels, memory warning queues unload, stroke 2 queues load #2
        assertTrue(ctrl.onStrokeDown(10f, 10f))
        ctrl.onStrokeCancel()
        ctrl.onMemoryWarning()
        assertTrue(ctrl.onStrokeDown(20f, 20f))

        // FIFO queue: [load#1, unload, load#2] -> model remains loaded for the active user
        host.drainAll(ctrl)
        assertTrue("model stays loaded while user is actively writing", native.isLoaded())
        assertEquals(1, native.unloadCount)
        assertEquals(0, native.recognizeWhileUnloadedCount)
    }

    @Test
    fun `mf2_2a memory warning around model load keeps written character and replays waiting key`() {
        // Case A: load -> recognize -> memory warning (unload queued behind recognize)
        run {
            val native = FakeNative()
            lateinit var host: FakeHost
            host = FakeHost(native) { key -> host.editor.append(key) }
            val ctrl = KeytaoHandwritingController(native, host)

            ctrl.onPadVisibleChanged(true)
            ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/m.kthw"))
            assertTrue(ctrl.onStrokeDown(10f, 10f))
            host.activeStroke = false
            host.padStrokes = 1
            ctrl.onStrokeUp()
            assertTrue(ctrl.onBeforeKeyCommit("。"))

            // Worker completes warm-up load, then memory warning arrives before recognize executes
            assertTrue(host.stepOneModelJob(ctrl))
            assertTrue(native.isLoaded())
            ctrl.onMemoryWarning()

            // FIFO executes recognize (model loaded) then unload -> character kept, unload honored
            host.drainAll(ctrl)
            assertEquals("你。", host.editor.toString())
            assertEquals(0, native.recognizeWhileUnloadedCount)
            assertFalse("memory warning unload still ran after recognition", native.isLoaded())
        }

        // Case B: load -> memory warning (unload) -> strokeUp + key (recognize queued behind unload)
        run {
            val native = FakeNative()
            lateinit var host: FakeHost
            host = FakeHost(native) { key -> host.editor.append(key) }
            val ctrl = KeytaoHandwritingController(native, host)

            ctrl.onPadVisibleChanged(true)
            ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/m.kthw"))
            assertTrue(ctrl.onStrokeDown(10f, 10f))
            assertTrue(host.stepOneModelJob(ctrl))
            ctrl.onMemoryWarning()
            host.activeStroke = false
            host.padStrokes = 1
            ctrl.onStrokeUp()
            assertTrue(ctrl.onBeforeKeyCommit("。"))

            // FIFO runs unload, then recognize sees !isLoaded() and reloads before recognizing
            host.drainAll(ctrl)
            assertEquals("你。", host.editor.toString())
            assertEquals(0, native.recognizeWhileUnloadedCount)
            assertTrue(native.isLoaded())
        }
    }

    @Test
    fun `mf2_2b memory warning while recognition is queued keeps written character and honors unload`() {
        val native = FakeNative().apply { loaded = true }
        lateinit var host: FakeHost
        host = FakeHost(native) { key -> host.editor.append(key) }
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/m.kthw"))

        assertTrue(ctrl.onStrokeDown(10f, 10f))
        host.activeStroke = false
        host.padStrokes = 1
        ctrl.onStrokeUp()
        assertTrue(ctrl.onBeforeKeyCommit("，"))

        // Memory warning arrives while recognition is still queued
        ctrl.onMemoryWarning()
        host.drainAll(ctrl)

        assertEquals("你，", host.editor.toString())
        assertEquals(0, native.recognizeWhileUnloadedCount)
        assertFalse("queued unload still ran after queued recognition", native.isLoaded())
    }

    @Test
    fun `mf2_1b stale load failure for non-current path does not delete file or reset active session`() {
        val native = FakeNative()
        val host = FakeHost(native)
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/old.kthw"))
        ctrl.onStrokeDown(10f, 10f)

        // Hide, idle unload, reopen with a different current model file, start writing
        ctrl.onKeyboardHidden()
        ctrl.onIdleUnloadTimerFired()
        ctrl.onKeyboardShownWithPad(padCurrentlyVisible = true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/new.kthw"))
        assertTrue(ctrl.onStrokeDown(20f, 20f))

        // Stale failure for /old.kthw must be ignored
        ctrl.onLoadFileFinished("/old.kthw", loaded = false)
        assertTrue("stale failure must not delete any file", native.deletedFiles.isEmpty())
        assertEquals(HandwritingModelState.READY, ctrl.uiState.modelState)
        assertEquals(HandwritingSessionPhase.WRITING, ctrl.currentSessionState.phase)

        // Failure arriving while DOWNLOADING (modelPath == null) must also be ignored
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.MISSING))
        ctrl.onDownloadButtonTapped()
        ctrl.onLoadFileFinished("/new.kthw", loaded = false)
        assertTrue("failure during download must not delete file", native.deletedFiles.isEmpty())
        assertEquals(HandwritingModelState.DOWNLOADING, ctrl.uiState.modelState)
    }

    @Test
    fun `fifo model queue randomized 400-sequence fuzz preserves exact text, loaded model, and unloads`() {
        val rng = Random(2026123103L)
        val candPools = listOf(
            listOf("你" to 0.94f, "您" to 0.60f),
            listOf("谢" to 0.91f, "謝" to 0.86f),
            listOf("\uD840\uDC00" to 0.92f, "一" to 0.20f),
            emptyList(),
        )
        val textKeys = listOf("，", "。", " ", "！")
        var totalCommits = 0
        var totalUnloadsExecuted = 0

        for (seq in 0 until 400) {
            val native = FakeNative()
            val expectedText = StringBuilder()
            val expectedPendingKeys = ArrayDeque<String>()
            var unloadsQueued = 0
            lateinit var host: FakeHost
            lateinit var ctrl: KeytaoHandwritingController<String>

            fun executeKeyNow(key: String) {
                if (key == "123") {
                    host.padVisible = false
                    ctrl.onPadVisibleChanged(false)
                } else {
                    host.editor.append(key)
                    expectedText.append(key)
                }
            }

            host = FakeHost(native) { key ->
                assertTrue(
                    "seq=$seq FIFO replay mismatch for '$key' (expected=$expectedPendingKeys)",
                    expectedPendingKeys.isNotEmpty() && expectedPendingKeys.removeFirst() == key,
                )
                executeKeyNow(key)
            }
            ctrl = KeytaoHandwritingController(native, host)

            fun stepWorkerJob() {
                val job = host.modelQueue.removeFirstOrNull() ?: return
                when (job) {
                    is ModelQueueJob.Load -> {
                        if (!native.isLoaded() && !native.loadFile(job.path)) {
                            host.mainCallbacks.addLast { ctrl.onLoadFileFinished(job.path, false) }
                        }
                    }
                    is ModelQueueJob.Recognize -> {
                        if (!native.isLoaded() && !native.loadFile(job.path)) {
                            host.mainCallbacks.addLast { ctrl.onLoadFileFinished(job.path, false) }
                        } else {
                            assertTrue("seq=$seq recognize must never see unloaded model", native.isLoaded())
                            val mode = rng.nextInt(10)
                            val raw = when (mode) {
                                0 -> """{"ok":true,"generation":${job.generation},"cancelled":true,"candidates":[{"text":"X","score":1.0}]}"""
                                1 -> """{"ok":false,"generation":${job.generation},"cancelled":false,"error":"err","candidates":[]}"""
                                else -> {
                                    val pool = candPools[rng.nextInt(candPools.size)]
                                    val arr = JSONArray()
                                    for ((t, sc) in pool) arr.put(JSONObject().put("text", t).put("score", sc.toDouble()))
                                    JSONObject()
                                        .put("ok", true)
                                        .put("generation", job.generation)
                                        .put("cancelled", false)
                                        .put("candidates", arr)
                                        .toString()
                                }
                            }
                            val res = HandwritingRecognizeResult.fromJson(raw, job.generation)
                            host.mainCallbacks.addLast {
                                val st = ctrl.currentSessionState
                                val willCommit = !res.cancelled && res.ok &&
                                    res.generation == st.generation && st.strokeCount > 0 &&
                                    st.waitingKeyCommit && res.candidates.isNotEmpty()
                                if (willCommit) {
                                    expectedText.append(res.candidates[0].text)
                                    totalCommits++
                                }
                                ctrl.onRecognitionFinished(res)
                            }
                        }
                    }
                    ModelQueueJob.Unload -> {
                        native.unload()
                        totalUnloadsExecuted++
                    }
                }
            }

            ctrl.onPadVisibleChanged(true)
            if (rng.nextInt(4) != 0) {
                ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/m.kthw"))
                if (rng.nextBoolean()) native.loaded = true
            }

            for (step in 0 until 28) {
                val mirror = native.sessions.values.firstOrNull()
                val action = when {
                    ctrl.currentSessionState.replaceable && rng.nextInt(3) == 0 -> 11
                    host.mainCallbacks.isNotEmpty() && rng.nextInt(3) == 0 -> 8
                    host.modelQueue.isNotEmpty() && rng.nextInt(3) == 0 -> 5
                    else -> rng.nextInt(18)
                }
                when (action) {
                    0, 1, 2 -> {
                        if (!host.padVisible) {
                            host.padVisible = true
                            ctrl.onPadVisibleChanged(true)
                        }
                        if (!ctrl.uiState.canWrite) {
                            ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/m.kthw"))
                        }
                        val wasWaiting = ctrl.currentSessionState.waitingKeyCommit
                        val topCand = ctrl.currentSessionState.candidates.firstOrNull()?.text
                        if (wasWaiting && topCand != null) {
                            expectedText.append(topCand)
                            totalCommits++
                        }
                        if (ctrl.onStrokeDown(10f + step, 20f + step)) {
                            when (rng.nextInt(4)) {
                                0 -> ctrl.onStrokeCancel()
                                1 -> Unit
                                else -> if (host.activeStroke) {
                                    host.activeStroke = false
                                    host.padStrokes += 1
                                    ctrl.onStrokeUp()
                                }
                            }
                        }
                    }
                    3, 4 -> {
                        val key = if (rng.nextInt(4) == 0) "123" else textKeys[rng.nextInt(textKeys.size)]
                        val state = ctrl.currentSessionState
                        if (!state.waitingKeyCommit && state.phase != HandwritingSessionPhase.WRITING &&
                            state.strokeCount > 0 && mirror != null && !mirror.recognitionPending &&
                            state.candidates.isNotEmpty()
                        ) {
                            expectedText.append(state.candidates[0].text)
                            totalCommits++
                        }
                        if (ctrl.onBeforeKeyCommit(key)) expectedPendingKeys.addLast(key) else executeKeyNow(key)
                    }
                    5, 6, 7 -> stepWorkerJob()
                    8, 9 -> if (host.mainCallbacks.isNotEmpty()) host.mainCallbacks.removeFirst().invoke()
                    10 -> {
                        val gen = host.timerGeneration ?: (ctrl.currentSessionState.generation - 1).coerceAtLeast(1L)
                        val st = ctrl.currentSessionState
                        if (gen == st.generation && st.strokeCount > 0 && st.candidates.isNotEmpty() &&
                            (st.waitingKeyCommit || st.phase == HandwritingSessionPhase.COMPOSING)
                        ) {
                            expectedText.append(st.candidates[0].text)
                            totalCommits++
                        }
                        ctrl.onTimerFired(gen)
                    }
                    11 -> {
                        val st = ctrl.currentSessionState
                        if (st.candidates.isNotEmpty()) {
                            val idx = rng.nextInt(st.candidates.size)
                            if (st.phase == HandwritingSessionPhase.REPLACEABLE) {
                                if (idx != st.selectedIndex) {
                                    val prev = mirror?.committedText.orEmpty()
                                    expectedText.delete(expectedText.length - prev.length, expectedText.length)
                                    expectedText.append(st.candidates[idx].text)
                                }
                            } else if (st.phase == HandwritingSessionPhase.WRITING || st.phase == HandwritingSessionPhase.COMPOSING) {
                                expectedText.append(st.candidates[idx].text)
                                totalCommits++
                            }
                            ctrl.onSelectCandidate(idx)
                        }
                    }
                    12 -> {
                        val st = ctrl.currentSessionState
                        if (st.waitingKeyCommit && st.candidates.isNotEmpty()) {
                            expectedText.append(st.candidates[0].text)
                            totalCommits++
                        }
                        if (!ctrl.onBackspace() && host.editor.isNotEmpty()) {
                            val del = if (host.editor.length >= 2 && Character.isLowSurrogate(host.editor[host.editor.length - 1])) 2 else 1
                            host.editor.delete(host.editor.length - del, host.editor.length)
                            expectedText.delete(expectedText.length - del, expectedText.length)
                        }
                    }
                    13 -> {
                        ctrl.onMemoryWarning()
                        unloadsQueued++
                    }
                    14 -> {
                        expectedPendingKeys.clear()
                        val vis = rng.nextBoolean()
                        host.padVisible = vis
                        ctrl.onViewRecreated(vis)
                    }
                    15 -> {
                        expectedPendingKeys.clear()
                        ctrl.onFieldChanged()
                    }
                    16 -> {
                        expectedPendingKeys.clear()
                        ctrl.onKeyboardHidden()
                        host.padVisible = false
                        if (rng.nextBoolean()) {
                            ctrl.onIdleUnloadTimerFired()
                            unloadsQueued++
                        }
                        if (rng.nextBoolean()) {
                            host.padVisible = true
                            ctrl.onKeyboardShownWithPad(padCurrentlyVisible = true)
                        }
                    }
                    17 -> {
                        if (ctrl.uiState.modelState == HandwritingModelState.UNKNOWN) {
                            ctrl.onModelStatusChecked(
                                if (rng.nextBoolean()) HandwritingModelStatus(HandwritingModelState.READY, path = "/m.kthw")
                                else HandwritingModelStatus(HandwritingModelState.MISSING),
                            )
                        }
                    }
                }
                assertEquals("seq=$seq step=$step exact text mismatch", expectedText.toString(), host.editor.toString())
            }

            // Destroy queues final unload; draining FIFO executes every unload and leaves model unloaded
            ctrl.destroy()
            unloadsQueued++
            while (host.modelQueue.isNotEmpty()) stepWorkerJob()
            while (host.mainCallbacks.isNotEmpty()) host.mainCallbacks.removeFirst().invoke()
            assertEquals("seq=$seq zero recognitions on unloaded model", 0, native.recognizeWhileUnloadedCount)
            assertEquals("seq=$seq zero lost unloads", unloadsQueued, native.unloadCount)
            assertFalse("seq=$seq model unloaded after destroy drain", native.isLoaded())
        }

        assertTrue("expected commits > 30, got $totalCommits", totalCommits > 30)
        assertTrue("expected unloads > 400, got $totalUnloadsExecuted", totalUnloadsExecuted > 400)
    }

    // ── Rule 6 & Small 4: HostComposingTracker own commit, replace, merged unknown-cursor, external move ──

    @Test
    fun `rule 6 and small 4 hostComposingTracker recognizes own commit, replace, merged unknown cursor, and external move`() {
        val tracker = KeytaoHostComposingTracker()
        tracker.reset(10, 10)
        tracker.onCommit(textLength = 1, deleteBefore = 0)
        assertEquals(
            HostSelectionUpdateOutcome.OWN_CURRENT,
            tracker.onUpdateSelection(10, 10, 11, 11, -1, -1, hostComposing = false),
        )
        tracker.onCommit(textLength = 2, deleteBefore = 1)
        assertEquals(
            HostSelectionUpdateOutcome.OWN_CURRENT,
            tracker.onUpdateSelection(11, 11, 12, 12, -1, -1, hostComposing = false),
        )
        assertEquals(
            HostSelectionUpdateOutcome.EXTERNAL,
            tracker.onUpdateSelection(12, 12, 3, 3, -1, -1, hostComposing = false),
        )

        // Small 4: unknown initial cursor (-1) + merged commit (+2) and replace (+1) => delta +3
        val unknown = KeytaoHostComposingTracker()
        unknown.reset(-1, -1)
        unknown.onCommit(textLength = 2, deleteBefore = 0)
        unknown.onCommit(textLength = 3, deleteBefore = 2)
        assertEquals(
            HostSelectionUpdateOutcome.OWN_CURRENT,
            unknown.onUpdateSelection(5, 5, 8, 8, -1, -1, hostComposing = false),
        )
    }

    // ── Rule 10 & JNI reflection contract check ──

    @Test
    fun `rule 10 accessibility labels and KeytaoNativeBridge JNI surface match frozen contract`() {
        assertEquals("下载手写识别，5.6 MB", HandwritingUiState(HandwritingModelState.MISSING).buttonAccessibilityLabel)
        assertEquals(
            "取消下载，已下载 52%",
            HandwritingUiState(HandwritingModelState.DOWNLOADING, progress = 0.52f).buttonAccessibilityLabel,
        )
        assertEquals(
            "网断了，重试",
            HandwritingUiState(HandwritingModelState.FAILED, retryLabel = HANDWRITING_ERROR_NETWORK).buttonAccessibilityLabel,
        )

        val declared = KeytaoNativeBridge::class.java.declaredMethods.map { it.name }.toSet()
        val expected = listOf(
            "nativeHandwritingLoadFile",
            "nativeHandwritingLoadBytes",
            "nativeHandwritingIsLoaded",
            "nativeHandwritingUnload",
            "nativeHandwritingRecognize",
            "nativeHandwritingModelStatus",
            "nativeHandwritingModelDownload",
            "nativeHandwritingModelCancel",
            "nativeHandwritingSessionCreate",
            "nativeHandwritingSessionDestroy",
            "nativeHandwritingSessionStrokeDown",
            "nativeHandwritingSessionStrokeUp",
            "nativeHandwritingSessionStrokeCancel",
            "nativeHandwritingSessionRecognitionResult",
            "nativeHandwritingSessionTimerFired",
            "nativeHandwritingSessionSelectCandidate",
            "nativeHandwritingSessionBackspace",
            "nativeHandwritingSessionBeforeKeyCommit",
            "nativeHandwritingSessionInvalidateReplace",
            "nativeHandwritingSessionReset",
            "nativeHandwritingSessionState",
        )
        for (name in expected) {
            assertNotNull("missing JNI method on KeytaoNativeBridge: $name", declared.find { it == name })
        }
    }
}
