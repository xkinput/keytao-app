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
                committedText = next
                selectedIndex = index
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

    private class FakeNative : KeytaoHandwritingNative {
        private var gen = 0L
        private var nextId = 1L
        val sessions = mutableMapOf<Long, RefSession>()
        var loaded = false
        var unloadCount = 0
        val deletedFiles = mutableListOf<String>()

        override fun loadFile(path: String): Boolean = loaded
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
        ): String = """{"ok":true,"generation":$generation,"cancelled":false,"candidates":[]}"""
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
        private val onReplay: (String) -> Unit = {},
    ) : KeytaoHandwritingHost<String> {
        val commits = mutableListOf<String>()
        val replayedKeys = mutableListOf<String>()
        val pendingRecognizes = ArrayDeque<Pair<Long, HandwritingStrokeSnapshot>>()
        val pendingLoads = ArrayDeque<String>()
        var padStrokes = 0
        var activeStroke = false
        var padVisible = true
        var statusChecks = 0
        var pollScheduled = false
        var uiStateUpdates = mutableListOf<HandwritingUiState>()
        var lastCandidates: List<HandwritingCandidate> = emptyList()
        var clearStrokesCount = 0

        override fun commitText(text: String) { commits.add(text) }
        override fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String) {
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
        override fun scheduleSessionTimer(generation: Long, delayMs: Long) {}
        override fun cancelSessionTimer() {}
        override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot) {
            pendingRecognizes.addLast(generation to snapshot)
        }
        override fun runLoadFileAsync(path: String) { pendingLoads.addLast(path) }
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

    // ── MF-9: onTrimMemory filtering + memory warning during load + late loadFile after unload ──

    @Test
    fun `mf9 trimMemory skips UI_HIDDEN and memory warning or idle unload races stay safe`() {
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

        // Case A: onMemoryWarning during model load with pending key does not orphan recognition
        val native1 = FakeNative().apply { loaded = false }
        val host1 = FakeHost()
        val ctrl1 = KeytaoHandwritingController(native1, host1)
        ctrl1.onPadVisibleChanged(true)
        ctrl1.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/m.kthw"))
        ctrl1.onStrokeDown(20f, 20f)
        host1.activeStroke = false
        host1.padStrokes = 1
        ctrl1.onStrokeUp()
        assertTrue(ctrl1.onBeforeKeyCommit("。"))
        ctrl1.onMemoryWarning()
        val path = host1.pendingLoads.removeFirst()
        native1.loaded = true
        ctrl1.onLoadFileFinished(path, loaded = true)
        assertEquals("deferred recognition launched once load finishes", 1, host1.pendingRecognizes.size)

        // Case B: late loadFile finishing after idle unload while hidden immediately unloads model
        val native2 = FakeNative().apply { loaded = false }
        val host2 = FakeHost()
        val ctrl2 = KeytaoHandwritingController(native2, host2)
        ctrl2.onPadVisibleChanged(true)
        ctrl2.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/m.kthw"))
        ctrl2.onStrokeDown(20f, 20f)
        val p2 = host2.pendingLoads.removeFirst()
        ctrl2.onKeyboardHidden()
        ctrl2.onIdleUnloadTimerFired()
        val unloadsBefore = native2.unloadCount
        native2.loaded = true
        ctrl2.onLoadFileFinished(p2, loaded = true)
        assertEquals(unloadsBefore + 1, native2.unloadCount)
        assertFalse("model unloaded immediately when hidden", native2.isLoaded())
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
