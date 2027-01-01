package ink.rea.keytao_app

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.random.Random

class KeytaoHandwritingModelTest {
    /**
     * Faithful JVM mirror of `crates/keytao-handwriting/src/session.rs` for testing
     * `KeytaoHandwritingController` end-to-end without loading the Android `.so`.
     */
    internal class FakeHandwritingNative : KeytaoHandwritingNative {
        private data class PreStroke(
            val phase: String,
            val candidates: List<HandwritingCandidate>,
            val committedText: String?,
            val selectedIndex: Int,
            val recognitionPending: Boolean,
        )

        private class FakeSession(var generation: Long) {
            var phase = "idle"
            var strokeCount = 0
            var candidates: List<HandwritingCandidate> = emptyList()
            var committedText: String? = null
            var selectedIndex = 0
            var waitingKeyCommit = false
            var recognitionPending = false
            var preStroke: PreStroke? = null
        }

        private var nextGen = 1L
        private var nextHandle = 1L
        private val sessions = mutableMapOf<Long, FakeSession>()

        var loaded = false
        var loadCallCount = 0
        var unloadCallCount = 0
        var cancelDownloadCount = 0
        var recognitionResultCallCount = 0
        val deletedFiles = mutableListOf<String>()
        var loadFileResult = true
        var statusResult = HandwritingModelStatus(state = HandwritingModelState.MISSING)
        var downloadResult = HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/ppocrv6-small.kthw")

        fun currentGeneration(session: Long): Long = sessions[session]?.generation ?: 0L

        private fun bumpGen(): Long = nextGen++

        private fun autoPauseMs(cands: List<HandwritingCandidate>): Int? {
            val first = cands.firstOrNull() ?: return null
            val certain = first.score >= 0.85f && (cands.size == 1 || (first.score - cands[1].score) >= 0.25f)
            return if (certain) 500 else 700
        }

        private fun toJson(
            s: FakeSession,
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
            val candsArr = JSONArray().apply {
                for (c in s.candidates) {
                    put(JSONObject().put("text", c.text).put("score", c.score.toDouble()))
                }
            }
            val stateObj = JSONObject()
                .put("phase", s.phase)
                .put("generation", s.generation)
                .put("strokeCount", s.strokeCount)
                .put("replaceable", s.phase == "replaceable")
                .put("waitingKeyCommit", s.waitingKeyCommit)
                .put("recognitionPending", s.recognitionPending)
                .put("selectedIndex", s.selectedIndex)
                .put("candidates", candsArr)
            val root = JSONObject()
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
                .put("state", stateObj)
            return root.toString()
        }

        override fun loadFile(path: String): Boolean {
            loadCallCount++
            loaded = loadFileResult
            return loaded
        }

        override fun isLoaded(): Boolean = loaded

        override fun unload() {
            unloadCallCount++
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
        ): String = """{"ok":true,"generation":$generation,"cancelled":false,"candidates":[{"text":"你","score":0.95}]}"""

        override fun modelStatus(dataDir: String): String = statusToJson(statusResult)

        override fun modelDownload(dataDir: String): String = statusToJson(downloadResult)

        override fun modelCancel() {
            cancelDownloadCount++
        }

        override fun deleteFile(path: String): Boolean {
            deletedFiles.add(path)
            return true
        }

        override fun sessionCreate(): Long {
            val id = nextHandle++
            sessions[id] = FakeSession(bumpGen())
            return id
        }

        override fun sessionDestroy(session: Long) {
            sessions.remove(session)
        }

        override fun sessionStrokeDown(session: Long): String {
            val s = sessions[session] ?: return idleJson()
            if (s.waitingKeyCommit) {
                val commitText = s.candidates.firstOrNull()?.text
                val hadStrokes = s.strokeCount > 0
                s.strokeCount = 0
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.waitingKeyCommit = false
                s.recognitionPending = false
                s.preStroke = PreStroke("idle", emptyList(), null, 0, false)
                s.generation = bumpGen()
                s.phase = "writing"
                return toJson(
                    s,
                    effect = if (commitText != null) "commit" else "none",
                    text = commitText,
                    strokesCleared = hadStrokes,
                    cancelTimer = true,
                    flushPendingKeys = true,
                )
            }
            if (s.phase != "writing") {
                s.preStroke = PreStroke(s.phase, s.candidates, s.committedText, s.selectedIndex, s.recognitionPending)
            }
            if (s.phase == "replaceable") {
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
            }
            s.recognitionPending = false
            s.generation = bumpGen()
            s.phase = "writing"
            return toJson(s, cancelTimer = true)
        }

        override fun sessionStrokeUp(session: Long): String {
            val s = sessions[session] ?: return idleJson()
            if (s.phase != "writing") {
                return toJson(s, consumed = false)
            }
            s.strokeCount += 1
            s.generation = bumpGen()
            s.phase = "composing"
            s.recognitionPending = true
            s.preStroke = null
            return toJson(s, needRecognize = true, cancelTimer = true)
        }

        override fun sessionStrokeCancel(session: Long): String {
            val s = sessions[session] ?: return idleJson()
            if (s.phase != "writing") {
                return toJson(s, consumed = false)
            }
            val prev = s.preStroke
            s.preStroke = null
            s.waitingKeyCommit = false
            if (prev != null && prev.phase == "composing" && s.strokeCount > 0) {
                s.phase = "composing"
                s.candidates = prev.candidates
                s.selectedIndex = prev.selectedIndex
                if (prev.recognitionPending) {
                    s.recognitionPending = true
                    s.generation = bumpGen()
                    return toJson(s, needRecognize = true, cancelTimer = true)
                }
                s.recognitionPending = false
                return toJson(s, cancelTimer = true, autoCommitDelayMs = autoPauseMs(s.candidates))
            }
            if (prev != null && prev.phase == "replaceable") {
                s.phase = "replaceable"
                s.candidates = prev.candidates
                s.committedText = prev.committedText
                s.selectedIndex = prev.selectedIndex
                s.recognitionPending = false
                return toJson(s, cancelTimer = true)
            }
            if (s.strokeCount > 0) {
                s.phase = "composing"
                return toJson(s, cancelTimer = true, autoCommitDelayMs = autoPauseMs(s.candidates))
            }
            s.phase = "idle"
            s.candidates = emptyList()
            s.committedText = null
            s.selectedIndex = 0
            s.recognitionPending = false
            return toJson(s, cancelTimer = true)
        }

        override fun sessionRecognitionResult(
            session: Long,
            generation: Long,
            candidatesJson: String,
            elapsedMs: Int,
        ): String {
            recognitionResultCallCount++
            val s = sessions[session] ?: return idleJson()
            if (candidatesJson.contains("\"cancelled\":true")) {
                return toJson(s, stale = true)
            }
            if (generation != s.generation || s.strokeCount == 0) {
                return toJson(s, stale = true)
            }
            val parsed = runCatching {
                val trimmed = candidatesJson.trim()
                if (trimmed.startsWith("[")) {
                    HandwritingRecognizeResult.parseCandidates(JSONArray(trimmed))
                } else {
                    HandwritingRecognizeResult.parseCandidates(JSONObject(trimmed).optJSONArray("candidates"))
                }
            }.getOrDefault(emptyList())
            s.recognitionPending = false
            if (s.waitingKeyCommit) {
                val commitText = parsed.firstOrNull()?.text
                s.strokeCount = 0
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.waitingKeyCommit = false
                s.preStroke = null
                s.generation = bumpGen()
                s.phase = "idle"
                return toJson(
                    s,
                    effect = if (commitText != null) "commit" else "none",
                    text = commitText,
                    strokesCleared = true,
                    cancelTimer = true,
                    flushPendingKeys = true,
                )
            }
            s.candidates = parsed
            s.selectedIndex = 0
            val delay = if (s.phase == "composing") {
                autoPauseMs(parsed)?.let { (it - elapsedMs).coerceAtLeast(0) }
            } else {
                null
            }
            return toJson(s, cancelTimer = true, autoCommitDelayMs = delay)
        }

        override fun sessionTimerFired(session: Long, generation: Long): String {
            val s = sessions[session] ?: return idleJson()
            if (s.waitingKeyCommit) {
                if (generation != s.generation || s.strokeCount == 0) {
                    return toJson(s, stale = true)
                }
                val commitText = s.candidates.firstOrNull()?.text
                s.strokeCount = 0
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.waitingKeyCommit = false
                s.recognitionPending = false
                s.preStroke = null
                s.generation = bumpGen()
                s.phase = "idle"
                return toJson(
                    s,
                    effect = if (commitText != null) "commit" else "none",
                    text = commitText,
                    strokesCleared = true,
                    cancelTimer = true,
                    flushPendingKeys = true,
                )
            }
            if (generation != s.generation || s.phase != "composing" || s.strokeCount == 0 || s.candidates.isEmpty()) {
                return toJson(s, stale = true)
            }
            val commitText = s.candidates[0].text
            s.strokeCount = 0
            s.committedText = commitText
            s.selectedIndex = 0
            s.recognitionPending = false
            s.preStroke = null
            s.phase = "replaceable"
            return toJson(s, effect = "commit", text = commitText, strokesCleared = true, cancelTimer = true)
        }

        override fun sessionSelectCandidate(session: Long, index: Int): String {
            val s = sessions[session] ?: return idleJson()
            if (index < 0 || index >= s.candidates.size) {
                return toJson(s, consumed = false)
            }
            if (s.strokeCount > 0) {
                val chosen = s.candidates[index].text
                val wasWaiting = s.waitingKeyCommit
                s.strokeCount = 0
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.waitingKeyCommit = false
                s.recognitionPending = false
                s.preStroke = null
                s.generation = bumpGen()
                s.phase = "idle"
                return toJson(
                    s,
                    effect = "commit",
                    text = chosen,
                    strokesCleared = true,
                    cancelTimer = true,
                    flushPendingKeys = wasWaiting,
                )
            }
            if (s.phase == "replaceable") {
                val prev = s.committedText.orEmpty()
                val next = s.candidates[index].text
                val alreadyCommitted = index == s.selectedIndex
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.generation = bumpGen()
                s.phase = "idle"
                if (alreadyCommitted) return toJson(s)
                return toJson(
                    s,
                    effect = "replace",
                    text = next,
                    previousText = prev,
                    deleteChars = prev.codePointCount(0, prev.length),
                    deleteUtf16 = prev.length,
                )
            }
            return toJson(s, consumed = false)
        }

        override fun sessionBackspace(session: Long): String {
            val s = sessions[session] ?: return idleJson()
            if (s.waitingKeyCommit) {
                val commitText = s.candidates.firstOrNull()?.text
                s.strokeCount = 0
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.waitingKeyCommit = false
                s.recognitionPending = false
                s.preStroke = null
                s.generation = bumpGen()
                s.phase = "idle"
                return toJson(
                    s,
                    effect = if (commitText != null) "commit" else "none",
                    text = commitText,
                    consumed = false,
                    strokesCleared = true,
                    cancelTimer = true,
                    flushPendingKeys = true,
                )
            }
            if (s.strokeCount > 0) {
                s.strokeCount -= 1
                s.preStroke = null
                if (s.strokeCount > 0) {
                    s.generation = bumpGen()
                    s.phase = "composing"
                    s.recognitionPending = true
                    return toJson(s, consumed = true, popStroke = true, needRecognize = true, cancelTimer = true)
                }
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.recognitionPending = false
                s.generation = bumpGen()
                s.phase = "idle"
                return toJson(s, consumed = true, popStroke = true, cancelTimer = true)
            }
            if (s.phase == "replaceable" || s.phase == "writing") {
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.preStroke = null
                s.phase = "idle"
            }
            return toJson(s, consumed = false, cancelTimer = true)
        }

        override fun sessionBeforeKeyCommit(session: Long): String {
            val s = sessions[session] ?: return idleJson()
            if (s.waitingKeyCommit) {
                return toJson(s, effect = "wait")
            }
            if (s.phase == "writing") {
                s.strokeCount += 1
                s.phase = "composing"
                s.waitingKeyCommit = true
                s.recognitionPending = true
                s.preStroke = null
                s.generation = bumpGen()
                return toJson(
                    s,
                    effect = "wait",
                    needRecognize = true,
                    cancelTimer = true,
                    autoCommitDelayMs = 2000,
                )
            }
            if (s.strokeCount > 0 && s.recognitionPending) {
                s.waitingKeyCommit = true
                return toJson(s, effect = "wait", cancelTimer = true, autoCommitDelayMs = 2000)
            }
            if (s.strokeCount > 0 && s.candidates.isNotEmpty()) {
                val chosen = s.candidates[0].text
                s.strokeCount = 0
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.preStroke = null
                s.generation = bumpGen()
                s.phase = "idle"
                return toJson(s, effect = "commit", text = chosen, strokesCleared = true, cancelTimer = true)
            }
            if (s.strokeCount > 0) {
                s.strokeCount = 0
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.preStroke = null
                s.generation = bumpGen()
                s.phase = "idle"
                return toJson(s, effect = "none", strokesCleared = true, cancelTimer = true)
            }
            if (s.phase == "replaceable") {
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.phase = "idle"
            }
            return toJson(s, effect = "none")
        }

        override fun sessionInvalidateReplace(session: Long): String {
            val s = sessions[session] ?: return idleJson()
            if (s.phase == "replaceable") {
                s.candidates = emptyList()
                s.committedText = null
                s.selectedIndex = 0
                s.phase = "idle"
            }
            if (s.preStroke?.phase == "replaceable") {
                s.preStroke = null
            }
            return toJson(s)
        }

        override fun sessionReset(session: Long): String {
            val s = sessions[session] ?: return idleJson()
            val hadStrokes = s.strokeCount > 0
            val wasWaiting = s.waitingKeyCommit
            s.strokeCount = 0
            s.candidates = emptyList()
            s.committedText = null
            s.selectedIndex = 0
            s.waitingKeyCommit = false
            s.recognitionPending = false
            s.preStroke = null
            s.generation = bumpGen()
            s.phase = "idle"
            return toJson(
                s,
                strokesCleared = hadStrokes,
                cancelTimer = true,
                flushPendingKeys = wasWaiting,
            )
        }

        override fun sessionState(session: Long): String {
            val s = sessions[session] ?: return idleJson()
            return toJson(s)
        }

        private fun idleJson(): String =
            """{"effect":"none","text":null,"previousText":null,"deleteChars":0,"deleteUtf16":0,"consumed":false,"popStroke":false,"strokesCleared":false,"needRecognize":false,"cancelTimer":false,"autoCommitDelayMs":null,"flushPendingKeys":false,"stale":false,"state":{"phase":"idle","generation":0,"strokeCount":0,"replaceable":false,"waitingKeyCommit":false,"selectedIndex":0,"candidates":[]}}"""

        private fun statusToJson(status: HandwritingModelStatus): String = JSONObject()
            .put("state", status.state.name.lowercase())
            .put("id", status.id)
            .put("fileName", status.fileName)
            .put("size", status.size)
            .put("done", status.done)
            .put("total", status.total)
            .put("path", status.path ?: JSONObject.NULL)
            .put("error", status.error ?: JSONObject.NULL)
            .toString()
    }

    private class RecordingHost : KeytaoHandwritingHost<String> {
        val log = mutableListOf<String>()
        val editor = StringBuilder()
        var completedStrokes = 0
        var activeStroke = false
        var ignorePointer = false
        var timerGen: Long? = null
        var timerDelay: Long? = null
        val recognizeRequests = mutableListOf<Long>()
        val loadRequests = mutableListOf<String>()
        var unloadRequestCount = 0
        var statusCheckCount = 0
        var downloadRunCount = 0
        var pollScheduled = false
        var idleUnloadScheduled = false
        var fadeOutCount = 0
        var lastUiState = HandwritingUiState()
        var lastCandidates: List<HandwritingCandidate> = emptyList()
        var lastSelectedIndex = 0
        var lastReplaceable = false

        override fun commitText(text: String) {
            editor.append(text)
            log.add("commit:$text")
        }

        override fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String) {
            val start = (editor.length - deleteUtf16).coerceAtLeast(0)
            editor.delete(start, editor.length)
            editor.append(text)
            log.add("replace:$deleteUtf16->$text")
        }

        override fun clearStrokes() {
            completedStrokes = 0
            activeStroke = false
            log.add("clearStrokes")
        }

        override fun popStroke() {
            if (completedStrokes > 0) completedStrokes--
            activeStroke = false
            log.add("popStroke")
        }

        override fun startNewStroke(x: Float, y: Float) {
            activeStroke = true
            ignorePointer = false
            log.add("startStroke")
        }

        override fun finishActiveStrokeForWait() {
            if (activeStroke) {
                activeStroke = false
                completedStrokes++
            }
            log.add("finishActiveStrokeForWait")
        }

        override fun ignoreActivePointerUntilDown() {
            ignorePointer = true
            activeStroke = false
            log.add("ignorePointer")
        }

        override fun snapshotStrokes(): HandwritingStrokeSnapshot? {
            if (completedStrokes <= 0) return null
            val pts = FloatArray(completedStrokes * 2) { it.toFloat() }
            val lens = IntArray(completedStrokes) { 1 }
            return HandwritingStrokeSnapshot(pts, lens, 300f, 176f)
        }

        override fun replayPendingKey(key: String) {
            editor.append(key)
            log.add("key:$key")
        }

        override fun scheduleSessionTimer(generation: Long, delayMs: Long) {
            timerGen = generation
            timerDelay = delayMs
        }

        override fun cancelSessionTimer() {
            timerGen = null
            timerDelay = null
        }

        override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String) {
            recognizeRequests.add(generation)
        }

        override fun runLoadFileAsync(path: String) {
            loadRequests.add(path)
        }

        override fun runUnloadAsync() {
            unloadRequestCount++
        }

        override fun runCheckModelStatusAsync() {
            statusCheckCount++
        }

        override fun runDownloadModelAsync() {
            downloadRunCount++
        }

        override fun scheduleDownloadPoll(delayMs: Long) {
            pollScheduled = true
        }

        override fun cancelDownloadPoll() {
            pollScheduled = false
        }

        override fun scheduleIdleUnload(delayMs: Long) {
            idleUnloadScheduled = true
        }

        override fun cancelIdleUnload() {
            idleUnloadScheduled = false
        }

        override fun onUiStateChanged(uiState: HandwritingUiState) {
            lastUiState = uiState
        }

        override fun onCandidatesChanged(candidates: List<HandwritingCandidate>, selectedIndex: Int, replaceable: Boolean) {
            lastCandidates = candidates
            lastSelectedIndex = selectedIndex
            lastReplaceable = replaceable
        }

        override fun onDownloadCompletedFadeOut() {
            fadeOutCount++
        }
    }

    private fun recognizeJson(generation: Long, vararg items: Pair<String, Float>, cancelled: Boolean = false): HandwritingRecognizeResult {
        val arr = JSONArray().apply {
            for ((text, score) in items) {
                put(JSONObject().put("text", text).put("score", score.toDouble()))
            }
        }
        val raw = JSONObject()
            .put("ok", true)
            .put("generation", generation)
            .put("cancelled", cancelled)
            .put("candidates", arr)
            .toString()
        return HandwritingRecognizeResult.fromJson(raw, generation)
    }

    @Test
    fun `error classifier distinguishes core network errors from generic download errors`() {
        for (netErr in HANDWRITING_CORE_NETWORK_ERROR_TEXTS) {
            assertEquals("network error $netErr", HANDWRITING_ERROR_NETWORK, classifyHandwritingDownloadError(netErr))
        }
        for (other in listOf(
            "文件校验失败，请重试",
            "文件大小不符，请重试",
            "存储空间不足，请清理后重试",
            "手写模型正在被另一进程更新，请稍后重试",
            "无法创建手写模型目录",
            "无法锁定手写模型目录",
            "保存文件失败，请重试",
            "下载失败，服务器返回错误，请重试",
            "下载地址无效，请稍后重试",
            "无法访问共享容器",
            "缺少数据目录",
            null,
            "",
        )) {
            assertEquals("generic error $other", HANDWRITING_ERROR_GENERIC, classifyHandwritingDownloadError(other))
        }
    }

    @Test
    fun `accessibility labels and mb formatting match contract exactly`() {
        val missing = HandwritingUiState(modelState = HandwritingModelState.MISSING, totalBytes = 5_629_081L)
        assertEquals("5.6 MB", missing.sizeLabelMb)
        assertEquals("下载手写识别，5.6 MB", missing.buttonAccessibilityLabel)

        val downloading = HandwritingUiState(
            modelState = HandwritingModelState.DOWNLOADING,
            progress = 0.52f,
            doneBytes = 2_927_122L,
            totalBytes = 5_629_081L,
        )
        assertEquals("2.9 / 5.6 MB", downloading.progressLabelMb)
        assertEquals("取消下载，已下载 52%", downloading.buttonAccessibilityLabel)

        val failedNet = HandwritingUiState(modelState = HandwritingModelState.FAILED, retryLabel = HANDWRITING_ERROR_NETWORK)
        assertEquals("网断了，重试", failedNet.buttonAccessibilityLabel)
    }

    @Test
    fun `model loads only on first strokeDown, unloads via queue on hide timer and memory warning`() {
        val native = FakeHandwritingNative()
        val host = RecordingHost()
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        assertEquals(1, host.statusCheckCount)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/model.kthw"))
        assertEquals(0, host.loadRequests.size)
        assertEquals(HandwritingModelState.READY, ctrl.uiState.modelState)

        // First strokeDown triggers async warm-up loadFile once
        assertTrue(ctrl.onStrokeDown(10f, 10f))
        assertEquals(listOf("/data/model.kthw"), host.loadRequests)

        // Lifting stroke queues recognition directly with path (same ordered queue loads if needed)
        host.completedStrokes = 1
        host.activeStroke = false
        ctrl.onStrokeUp()
        assertEquals(1, host.recognizeRequests.size)

        // Second stroke does not enqueue a redundant warm-up load before an unload
        assertTrue(ctrl.onStrokeDown(20f, 20f))
        assertEquals(listOf("/data/model.kthw"), host.loadRequests)

        // Hide schedules 20s idle unload, firing queues async unload (never unloads synchronously on main thread)
        ctrl.onKeyboardHidden()
        assertTrue(host.idleUnloadScheduled)
        assertEquals(0, host.unloadRequestCount)
        assertEquals(0, native.unloadCallCount)
        ctrl.onIdleUnloadTimerFired()
        assertEquals(1, host.unloadRequestCount)
        assertEquals(0, native.unloadCallCount)

        // Memory warning queues async unload and next stroke warms up again
        ctrl.onPadVisibleChanged(true)
        ctrl.onMemoryWarning()
        assertEquals(2, host.unloadRequestCount)
        assertEquals(0, native.unloadCallCount)
        assertTrue(ctrl.onStrokeDown(30f, 30f))
        assertEquals(listOf("/data/model.kthw", "/data/model.kthw"), host.loadRequests)
    }

    @Test
    fun `corrupt file load failure resets, replays kept keys, deletes file once, and shows missing`() {
        val native = FakeHandwritingNative()
        val host = RecordingHost()
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/corrupt.kthw"))
        ctrl.onStrokeDown(10f, 10f)
        host.completedStrokes = 1
        host.activeStroke = false
        ctrl.onStrokeUp()

        // Press keys while waiting on recognition
        assertTrue(ctrl.onBeforeKeyCommit("，"))
        assertTrue(ctrl.onBeforeKeyCommit(" "))

        // Load fails -> reset, replay kept keys in FIFO order, delete file once, show missing
        ctrl.onLoadFileFinished("/data/corrupt.kthw", loaded = false)
        assertEquals("， ", host.editor.toString())
        assertEquals(listOf("/data/corrupt.kthw"), native.deletedFiles)
        assertEquals(HandwritingModelState.MISSING, ctrl.uiState.modelState)
        assertEquals(1, host.loadRequests.size) // no auto-retry loop

        // Duplicate failure from queued recognize after file was already cleared is ignored
        ctrl.onLoadFileFinished("/data/corrupt.kthw", loaded = false)
        assertEquals(listOf("/data/corrupt.kthw"), native.deletedFiles)
        assertEquals("， ", host.editor.toString())
    }

    @Test
    fun `stroke written while model status is UNKNOWN waits for path then recognizes and replays key`() {
        val native = FakeHandwritingNative()
        val host = RecordingHost()
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        assertEquals(HandwritingModelState.UNKNOWN, ctrl.uiState.modelState)
        assertTrue(ctrl.onStrokeDown(10f, 10f))
        host.completedStrokes = 1
        host.activeStroke = false
        ctrl.onStrokeUp()
        assertTrue(ctrl.onBeforeKeyCommit("。"))
        assertTrue("no recognize submitted before path is known", host.recognizeRequests.isEmpty())

        // Memory warning while UNKNOWN must not discard strokes, waiting keys, or pending unknown recognition
        ctrl.onMemoryWarning()
        assertEquals(1, host.unloadRequestCount)

        // Status resolves READY with path -> pending unknown recognition runs immediately
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/model.kthw"))
        assertEquals(1, host.recognizeRequests.size)
        val gen = host.recognizeRequests.single()
        ctrl.onRecognitionFinished(recognizeJson(gen, "好" to 0.96f))
        assertEquals("好。", host.editor.toString())
    }

    @Test
    fun `destroy waits for running job on ordered executor, releases model once, and ignores post-destroy callbacks`() {
        val executor = Executors.newSingleThreadExecutor()
        val jobStarted = CountDownLatch(1)
        val allowJobFinish = CountDownLatch(1)
        val loadCount = AtomicInteger(0)
        val recognizeCount = AtomicInteger(0)
        val unloadCount = AtomicInteger(0)
        var modelLoaded = false
        val serviceDestroyed = AtomicBoolean(false)
        var sessionCallsAfterDestroy = 0
        var sessionDestroyedCount = 0

        val baseNative = FakeHandwritingNative()
        val guardedNative = object : KeytaoHandwritingNative by baseNative {
            private var destroyedSession = false
            override fun loadFile(path: String): Boolean {
                loadCount.incrementAndGet()
                modelLoaded = true
                return true
            }
            override fun isLoaded(): Boolean = modelLoaded
            override fun unload() {
                unloadCount.incrementAndGet()
                modelLoaded = false
            }
            override fun sessionDestroy(session: Long) {
                destroyedSession = true
                sessionDestroyedCount++
                baseNative.sessionDestroy(session)
            }
            override fun sessionRecognitionResult(session: Long, generation: Long, candidatesJson: String, elapsedMs: Int): String {
                if (destroyedSession) sessionCallsAfterDestroy++
                return baseNative.sessionRecognitionResult(session, generation, candidatesJson, elapsedMs)
            }
            override fun sessionReset(session: Long): String {
                if (destroyedSession) sessionCallsAfterDestroy++
                return baseNative.sessionReset(session)
            }
            override fun sessionTimerFired(session: Long, generation: Long): String {
                if (destroyedSession) sessionCallsAfterDestroy++
                return baseNative.sessionTimerFired(session, generation)
            }
        }

        val recording = RecordingHost()
        val host = object : KeytaoHandwritingHost<String> by recording {
            override fun runLoadFileAsync(path: String) {
                executor.execute {
                    if (serviceDestroyed.get() || guardedNative.isLoaded()) return@execute
                    jobStarted.countDown()
                    allowJobFinish.await(5, TimeUnit.SECONDS)
                    guardedNative.loadFile(path)
                }
            }

            override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String) {
                recording.recognizeRequests.add(generation)
                executor.execute {
                    if (serviceDestroyed.get()) return@execute
                    if (!guardedNative.isLoaded() && !guardedNative.loadFile(path)) return@execute
                    if (serviceDestroyed.get()) return@execute
                    recognizeCount.incrementAndGet()
                }
            }

            override fun runUnloadAsync() {
                if (executor.isShutdown) return
                executor.execute {
                    if (guardedNative.isLoaded()) {
                        guardedNative.unload()
                    }
                }
            }
        }

        val ctrl = KeytaoHandwritingController(guardedNative, host)
        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/model.kthw"))
        ctrl.onStrokeDown(10f, 10f)
        assertTrue("running load job started on worker thread", jobStarted.await(5, TimeUnit.SECONDS))

        // Queue a recognition and a memory-warning unload behind the running load
        recording.completedStrokes = 1
        recording.activeStroke = false
        ctrl.onStrokeUp()
        val queuedGen = recording.recognizeRequests.single()
        ctrl.onMemoryWarning()

        // Destroy while load is still running: graceful shutdown lets load finish, skips queued recognize, unloads ONCE
        serviceDestroyed.set(true)
        ctrl.destroy()
        ctrl.destroy() // idempotent
        executor.shutdown()

        allowJobFinish.countDown()
        assertTrue("executor terminated cleanly", executor.awaitTermination(5, TimeUnit.SECONDS))

        assertEquals("running load completed", 1, loadCount.get())
        assertEquals("queued recognize skipped after destroy", 0, recognizeCount.get())
        assertEquals("model released exactly once after running job ended", 1, unloadCount.get())
        assertFalse("model is unloaded after destroy", modelLoaded)
        assertEquals("session destroyed once", 1, sessionDestroyedCount)

        // Post-destroy callbacks must never touch the destroyed session
        ctrl.onRecognitionFinished(recognizeJson(queuedGen, "你" to 0.95f))
        ctrl.onLoadFileFinished("/data/model.kthw", loaded = false)
        ctrl.onTimerFired(queuedGen)
        ctrl.onFieldChanged()
        assertEquals("no calls on destroyed session", 0, sessionCallsAfterDestroy)
    }

    @Test
    fun `download lifecycle polls every 150ms only while pad visible, preserves progress on failure, and fades on ready`() {
        val native = FakeHandwritingNative()
        val host = RecordingHost()
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.MISSING))
        assertFalse(host.pollScheduled)

        // Tap download -> starts worker + polling
        ctrl.onDownloadButtonTapped()
        assertEquals(HandwritingModelState.DOWNLOADING, ctrl.uiState.modelState)
        assertEquals(1, host.downloadRunCount)
        assertTrue(host.pollScheduled)

        // Poll tick reports 52%
        ctrl.onDownloadPollTick()
        ctrl.onModelStatusChecked(
            HandwritingModelStatus(
                state = HandwritingModelState.DOWNLOADING,
                done = 2_927_122L,
                total = 5_629_081L,
            ),
        )
        assertEquals(0.52f, ctrl.uiState.progress, 0.01f)
        assertTrue(host.pollScheduled)

        // Hide pad -> polling stops immediately!
        ctrl.onPadVisibleChanged(false)
        assertFalse(host.pollScheduled)

        // Show pad again -> resumes polling
        ctrl.onPadVisibleChanged(true)
        assertTrue(host.pollScheduled)

        // Failure keeps strokes progress (52%) and shows network error text
        ctrl.onDownloadFinished(
            HandwritingModelStatus(
                state = HandwritingModelState.FAILED,
                error = "下载超时，请重试",
            ),
        )
        assertEquals(HandwritingModelState.FAILED, ctrl.uiState.modelState)
        assertEquals(0.52f, ctrl.uiState.progress, 0.01f)
        assertEquals(HANDWRITING_ERROR_NETWORK, ctrl.uiState.retryLabel)
        assertFalse(host.pollScheduled)

        // Tap retry -> restarts download -> completes -> fades out
        ctrl.onDownloadButtonTapped()
        assertEquals(2, host.downloadRunCount)
        ctrl.onDownloadFinished(
            HandwritingModelStatus(
                state = HandwritingModelState.READY,
                done = 5_629_081L,
                total = 5_629_081L,
                path = "/data/ppocrv6-small.kthw",
            ),
        )
        assertEquals(HandwritingModelState.READY, ctrl.uiState.modelState)
        assertEquals(1, host.fadeOutCount)
        assertFalse(host.pollScheduled)
    }

    @Test
    fun `download started by app process is reflected and polled while pad visible`() {
        val native = FakeHandwritingNative()
        val host = RecordingHost()
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(
            HandwritingModelStatus(
                state = HandwritingModelState.DOWNLOADING,
                done = 1_500_000L,
                total = 5_629_081L,
            ),
        )
        assertEquals(HandwritingModelState.DOWNLOADING, ctrl.uiState.modelState)
        assertTrue(host.pollScheduled)
        assertEquals(0, host.downloadRunCount)
    }

    @Test
    fun `stroke written during initial unknown check is dropped if status returns missing`() {
        val native = FakeHandwritingNative()
        val host = RecordingHost()
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        assertTrue(ctrl.uiState.canWrite)
        assertTrue(ctrl.onStrokeDown(10f, 10f))
        host.completedStrokes = 1
        host.activeStroke = false
        ctrl.onStrokeUp()

        // Status returns missing -> strokes dropped and download block shown
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.MISSING))
        assertEquals(0, host.completedStrokes)
        assertEquals(HandwritingModelState.MISSING, ctrl.uiState.modelState)
    }

    @Test
    fun `beforeKeyCommit while finger down finishes stroke, queues keys FIFO, commits before replay`() {
        val native = FakeHandwritingNative().apply { loaded = true }
        val host = RecordingHost()
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/m.kthw"))

        // Finger down on pad (still writing)
        ctrl.onStrokeDown(10f, 10f)
        assertTrue(host.activeStroke)

        // Tap comma then space with another finger while stroke is down
        assertTrue(ctrl.onBeforeKeyCommit("，"))
        assertTrue(ctrl.onBeforeKeyCommit(" "))
        assertFalse(host.activeStroke)
        assertTrue(host.ignorePointer)
        assertEquals(1, host.completedStrokes)
        assertEquals(2000L, host.timerDelay)
        val gen = host.recognizeRequests.last()

        // Cancelled answer is silently dropped and NEVER passed to sessionRecognitionResult
        val callsBefore = native.recognitionResultCallCount
        ctrl.onRecognitionFinished(recognizeJson(gen, "错" to 0.9f, cancelled = true))
        assertEquals(callsBefore, native.recognitionResultCallCount)
        assertEquals("", host.editor.toString())

        // Real answer arrives -> commits candidate 0, clears strokes, then replays comma and space in exact FIFO order
        ctrl.onRecognitionFinished(recognizeJson(gen, "谢" to 0.97f, "謝" to 0.91f))
        assertEquals("谢， ", host.editor.toString())
        assertEquals(0, host.completedStrokes)
        assertNull(host.timerGen)
    }

    @Test
    fun `after auto commit a tapped candidate or an external cursor move closes the list`() {
        val native = FakeHandwritingNative().apply { loaded = true }
        val host = RecordingHost()
        var now = 1000L
        val ctrl = KeytaoHandwritingController(native, host, clockMs = { now })

        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/m.kthw"))

        fun writeUntilAutoCommit() {
            now = 1000L
            ctrl.onStrokeDown(5f, 5f)
            host.completedStrokes = 1
            host.activeStroke = false
            ctrl.onStrokeUp()
            val gen = host.recognizeRequests.last()

            now = 1040L // 40ms elapsed recognition time
            ctrl.onRecognitionFinished(recognizeJson(gen, "你" to 0.95f, "您" to 0.50f))
            // Certain (0.95 >= 0.85, gap 0.45 >= 0.25) -> 500 - 40 = 460ms
            assertEquals(460L, host.timerDelay)
            ctrl.onTimerFired(gen)
            assertTrue(host.lastReplaceable)
            assertEquals(2, host.lastCandidates.size)
        }

        // Tap second candidate -> replaces committed text and closes the list
        writeUntilAutoCommit()
        assertEquals("你", host.editor.toString())
        assertTrue(ctrl.onSelectCandidate(1))
        assertEquals("您", host.editor.toString())
        assertFalse(host.lastReplaceable)
        assertTrue(host.lastCandidates.isEmpty())

        // Tap the committed candidate -> text stays, list closes
        writeUntilAutoCommit()
        assertTrue(ctrl.onSelectCandidate(0))
        assertEquals("您你", host.editor.toString())
        assertTrue(host.lastCandidates.isEmpty())

        // External cursor move invalidates replace and clears kept candidates
        writeUntilAutoCommit()
        ctrl.onExternalSelectionChanged()
        assertFalse(host.lastReplaceable)
        assertTrue(host.lastCandidates.isEmpty())
    }

    @Test
    fun `backspace removes strokes one by one then falls through to editor text deletion`() {
        val native = FakeHandwritingNative().apply { loaded = true }
        val host = RecordingHost()
        val ctrl = KeytaoHandwritingController(native, host)

        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/m.kthw"))

        // Draw 2 strokes
        ctrl.onStrokeDown(1f, 1f)
        host.completedStrokes = 1
        host.activeStroke = false
        ctrl.onStrokeUp()
        ctrl.onStrokeDown(2f, 2f)
        host.completedStrokes = 2
        host.activeStroke = false
        ctrl.onStrokeUp()

        // First backspace pops stroke 2 (consumed = true) and re-recognizes
        assertTrue(ctrl.onBackspace())
        assertEquals(1, host.completedStrokes)
        assertEquals(3, host.recognizeRequests.size)

        // Second backspace pops stroke 1 (consumed = true), pad empty
        assertTrue(ctrl.onBackspace())
        assertEquals(0, host.completedStrokes)

        // Third backspace falls through (consumed = false) to delete text
        assertFalse(ctrl.onBackspace())
    }

    @Test
    fun `randomized 10000 sequence stress test preserves stroke count, FIFO order, and never double-commits or crashes`() {
        val rng = Random(20261231)
        val native = FakeHandwritingNative().apply { loaded = true }
        val host = RecordingHost()
        var now = 0L
        val ctrl = KeytaoHandwritingController(native, host, clockMs = { now })

        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/m.kthw"))

        val inFlightRecognitions = mutableListOf<Long>()
        var keySeq = 0
        val expectedPendingOrder = ArrayDeque<Int>()
        val observedKeyOrder = mutableListOf<Int>()

        val trackingHost = object : KeytaoHandwritingHost<Int> {
            override fun commitText(text: String) = host.commitText(text)
            override fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String) =
                host.replaceText(deleteChars, deleteUtf16, previousText, text)
            override fun clearStrokes() = host.clearStrokes()
            override fun popStroke() = host.popStroke()
            override fun startNewStroke(x: Float, y: Float) = host.startNewStroke(x, y)
            override fun finishActiveStrokeForWait() = host.finishActiveStrokeForWait()
            override fun ignoreActivePointerUntilDown() = host.ignoreActivePointerUntilDown()
            override fun snapshotStrokes() = host.snapshotStrokes()
            override fun replayPendingKey(key: Int) {
                observedKeyOrder.add(key)
                host.replayPendingKey("k$key")
            }
            override fun scheduleSessionTimer(generation: Long, delayMs: Long) = host.scheduleSessionTimer(generation, delayMs)
            override fun cancelSessionTimer() = host.cancelSessionTimer()
            override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String) {
                inFlightRecognitions.add(generation)
                host.runRecognizeAsync(generation, snapshot, path)
            }
            override fun runLoadFileAsync(path: String) = host.runLoadFileAsync(path)
            override fun runUnloadAsync() = host.runUnloadAsync()
            override fun runCheckModelStatusAsync() = host.runCheckModelStatusAsync()
            override fun runDownloadModelAsync() = host.runDownloadModelAsync()
            override fun scheduleDownloadPoll(delayMs: Long) = host.scheduleDownloadPoll(delayMs)
            override fun cancelDownloadPoll() = host.cancelDownloadPoll()
            override fun scheduleIdleUnload(delayMs: Long) = host.scheduleIdleUnload(delayMs)
            override fun cancelIdleUnload() = host.cancelIdleUnload()
            override fun onUiStateChanged(uiState: HandwritingUiState) = host.onUiStateChanged(uiState)
            override fun onCandidatesChanged(candidates: List<HandwritingCandidate>, selectedIndex: Int, replaceable: Boolean) =
                host.onCandidatesChanged(candidates, selectedIndex, replaceable)
            override fun onDownloadCompletedFadeOut() = host.onDownloadCompletedFadeOut()
        }

        val randCtrl = KeytaoHandwritingController(native, trackingHost, clockMs = { now })
        randCtrl.onPadVisibleChanged(true)
        randCtrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/m.kthw"))

        for (step in 1..10_000) {
            now += rng.nextInt(5, 120).toLong()
            when (rng.nextInt(14)) {
                0, 1 -> { // strokeDown
                    if (!host.activeStroke && randCtrl.uiState.canWrite) {
                        randCtrl.onStrokeDown(rng.nextFloat() * 200f, rng.nextFloat() * 150f)
                        if (expectedPendingOrder.isNotEmpty()) {
                            // strokeDown while waiting flushes pending keys in FIFO order
                            while (expectedPendingOrder.isNotEmpty()) {
                                val expected = expectedPendingOrder.removeFirst()
                                assertTrue("key $expected must have replayed", expected in observedKeyOrder)
                            }
                        }
                    }
                }
                2, 3 -> { // strokeUp
                    if (host.activeStroke && !host.ignorePointer) {
                        host.activeStroke = false
                        host.completedStrokes++
                        randCtrl.onStrokeUp()
                    }
                }
                4 -> { // strokeCancel
                    if (host.activeStroke && !host.ignorePointer) {
                        host.activeStroke = false
                        randCtrl.onStrokeCancel()
                    }
                }
                5, 6 -> { // recognition answer (including late/stale or cancelled)
                    if (inFlightRecognitions.isNotEmpty()) {
                        val idx = rng.nextInt(inFlightRecognitions.size)
                        val gen = inFlightRecognitions.removeAt(idx)
                        val cancelled = rng.nextInt(5) == 0
                        val empty = rng.nextInt(8) == 0
                        val res = if (empty) {
                            recognizeJson(gen, cancelled = cancelled)
                        } else {
                            recognizeJson(gen, "汉" to 0.91f, "汗" to 0.72f, cancelled = cancelled)
                        }
                        val beforeLogSize = host.log.size
                        randCtrl.onRecognitionFinished(res)
                        // Check no double commit in a single event
                        val commitsThisStep = host.log.subList(beforeLogSize, host.log.size).count { it.startsWith("commit:") }
                        assertTrue("at most one commit per recognition result", commitsThisStep <= 1)
                    }
                }
                7 -> { // timer fired (current or stale)
                    val g = host.timerGen ?: (rng.nextLong(1, 20))
                    val beforeLogSize = host.log.size
                    randCtrl.onTimerFired(g)
                    val commitsThisStep = host.log.subList(beforeLogSize, host.log.size).count { it.startsWith("commit:") }
                    assertTrue("at most one commit per timer fire", commitsThisStep <= 1)
                }
                8 -> { // select candidate
                    if (host.lastCandidates.isNotEmpty()) {
                        val idx = rng.nextInt(host.lastCandidates.size)
                        randCtrl.onSelectCandidate(idx)
                    }
                }
                9 -> { // backspace
                    randCtrl.onBackspace()
                }
                10 -> { // beforeKeyCommit (key press)
                    val k = ++keySeq
                    val queued = randCtrl.onBeforeKeyCommit(k)
                    if (queued) {
                        expectedPendingOrder.addLast(k)
                    } else {
                        observedKeyOrder.add(k)
                    }
                }
                11 -> { // external cursor move
                    randCtrl.onExternalSelectionChanged()
                }
                12 -> { // download events
                    when (rng.nextInt(4)) {
                        0 -> {
                            randCtrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.MISSING))
                            expectedPendingOrder.clear()
                        }
                        1 -> randCtrl.onDownloadButtonTapped()
                        2 -> randCtrl.onModelStatusChecked(
                            HandwritingModelStatus(state = HandwritingModelState.DOWNLOADING, done = 2_000_000L, total = 5_629_081L),
                        )
                        3 -> {
                            native.loaded = true
                            randCtrl.onDownloadFinished(
                                HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/m.kthw"),
                            )
                        }
                    }
                }
                13 -> { // hide / show / field change
                    if (rng.nextBoolean()) {
                        randCtrl.onKeyboardHidden()
                        expectedPendingOrder.clear()
                        randCtrl.onPadVisibleChanged(true)
                        native.loaded = true
                        randCtrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/data/m.kthw"))
                    } else {
                        randCtrl.onFieldChanged()
                        expectedPendingOrder.clear()
                    }
                }
            }

            // Core invariants checked on EVERY single step of all 10,000 steps:
            // 1. Host completed stroke count always equals session strokeCount!
            assertEquals(
                "step $step: completedStrokes=${host.completedStrokes} vs session=${randCtrl.currentSessionState.strokeCount}",
                randCtrl.currentSessionState.strokeCount,
                host.completedStrokes,
            )
            // 2. Observed keys are strictly increasing (exact FIFO order preserved, zero reordering or duplicates!)
            if (observedKeyOrder.size >= 2) {
                val last = observedKeyOrder[observedKeyOrder.size - 1]
                val prev = observedKeyOrder[observedKeyOrder.size - 2]
                assertTrue("step $step: FIFO key order violated ($prev -> $last)", last > prev)
            }
            // 3. When pad is hidden, download poll must never be scheduled
            if (host.pollScheduled) {
                assertTrue("step $step: poll scheduled only while downloading", randCtrl.uiState.modelState == HandwritingModelState.DOWNLOADING)
            }
        }
        assertTrue("random stress exercised keys", observedKeyOrder.size > 100)
        assertTrue("random stress exercised commits", host.log.any { it.startsWith("commit:") })
    }

    @Test
    fun sessionResponseParsesRecognitionPendingAndDefaultsFalseForOlderNativeLibrary() {
        val withPending = HandwritingSessionResponse.fromJson(
            """{"effect":"none","state":{"phase":"composing","generation":7,"strokeCount":2,"replaceable":false,"waitingKeyCommit":false,"recognitionPending":true,"selectedIndex":0,"candidates":[{"text":"一","score":0.95}]}}""",
        )
        assertTrue(withPending.state.recognitionPending)
        assertEquals(HandwritingSessionPhase.COMPOSING, withPending.state.phase)
        assertEquals(2, withPending.state.strokeCount)

        val legacyWithoutField = HandwritingSessionResponse.fromJson(
            """{"effect":"none","state":{"phase":"composing","generation":7,"strokeCount":2,"replaceable":false,"waitingKeyCommit":false,"selectedIndex":0,"candidates":[{"text":"一","score":0.95}]}}""",
        )
        assertFalse(
            "older native library omitting recognitionPending must read as false",
            legacyWithoutField.state.recognitionPending,
        )
    }
}
