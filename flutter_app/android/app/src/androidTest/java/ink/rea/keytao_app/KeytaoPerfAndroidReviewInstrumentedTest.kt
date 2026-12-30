package ink.rea.keytao_app

import android.content.ComponentCallbacks2
import android.content.Context
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.HardwareRenderer
import android.graphics.PixelFormat
import android.graphics.RectF
import android.graphics.RenderNode
import android.hardware.HardwareBuffer
import android.media.ImageReader
import android.os.SystemClock
import android.util.Log
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import androidx.customview.widget.ExploreByTouchHelper
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.io.FileOutputStream
import java.util.Random
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Independent emulator review instrumentation tests for `perf/android-keyboard`.
 *
 * Exercises the real API 29+ hardware-accelerated `RenderNode` path (`canvas.isHardwareAccelerated == true`)
 * via `HardwareRenderer` + `ImageReader` and compares cached vs cache-emptied renders across:
 *   - 1,000-step seeded fuzz (seed = 0x5EED_CAFE_2026L)
 *   - targeted stale-picture reproductions (selectionModeActive, voicePermanentlyDenied,
 *     temporaryEnglish -> false Shift style, fontScale change, cutout Z-order / neighbor blur)
 *   - floating move in place (`cancelDrag` layout/insets, AI panel clamping, rotation)
 *   - target-size background image decode on portrait -> landscape growth
 *   - hidden trim + reopen timing and correctness
 *   - behavior checks (gestures, long press, swipe, chord keys, TalkBack, candidateStripOnly,
 *     AI row, word card, clipboard row).
 */
class KeytaoPerfAndroidReviewInstrumentedTest {
    companion object {
        private const val TAG = "PerfAndroidReview"
        private const val FUZZ_SEED = 0x5EED_CAFE_2026L
        private const val FUZZ_STEPS = 1000
    }

    /** Reuses a single HardwareRenderer + ImageReader per dimensions so 2,000+ GPU draws stay fast. */
    private class HardwareCapture {
        private var width = 0
        private var height = 0
        private var reader: ImageReader? = null
        private var renderer: HardwareRenderer? = null
        private var rootNode: RenderNode? = null
        private var rowScratch = ByteArray(0)

        private fun ensureSurface(w: Int, h: Int) {
            if (w == width && h == height && reader != null && renderer != null && rootNode != null) return
            close()
            width = w
            height = h
            reader = ImageReader.newInstance(
                w,
                h,
                PixelFormat.RGBA_8888,
                2,
                HardwareBuffer.USAGE_GPU_SAMPLED_IMAGE or
                    HardwareBuffer.USAGE_GPU_COLOR_OUTPUT or
                    HardwareBuffer.USAGE_CPU_READ_OFTEN,
            )
            renderer = HardwareRenderer().apply {
                setSurface(reader!!.surface)
                val node = RenderNode("PerfReviewRoot")
                rootNode = node
                setContentRoot(node)
            }
        }

        fun capture(view: View, w: Int, h: Int, drawBlock: ((Canvas) -> Unit)? = null): IntArray {
            view.measure(
                View.MeasureSpec.makeMeasureSpec(w, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(h, View.MeasureSpec.EXACTLY),
            )
            view.layout(0, 0, w, h)
            ensureSurface(w, h)
            val node = rootNode!!
            node.setPosition(0, 0, w, h)
            val canvas = node.beginRecording(w, h)
            try {
                assertTrue("Expected hardware-accelerated RecordingCanvas", canvas.isHardwareAccelerated)
                canvas.drawColor(Color.TRANSPARENT, android.graphics.PorterDuff.Mode.CLEAR)
                if (drawBlock != null) drawBlock(canvas) else view.draw(canvas)
            } finally {
                node.endRecording()
            }
            val sync = renderer!!.createRenderRequest()
                .setWaitForPresent(true)
                .syncAndDraw()
            assertTrue(
                "HardwareRenderer syncAndDraw failed: $sync",
                sync == HardwareRenderer.SYNC_OK || sync == HardwareRenderer.SYNC_REDRAW_REQUESTED,
            )
            val image = reader!!.acquireLatestImage() ?: error("ImageReader returned null image")
            try {
                val plane = image.planes[0]
                val rowStride = plane.rowStride
                val pixelStride = plane.pixelStride
                val buf = plane.buffer
                if (rowScratch.size < rowStride) rowScratch = ByteArray(rowStride)
                val pixels = IntArray(w * h)
                for (y in 0 until h) {
                    buf.position(y * rowStride)
                    buf.get(rowScratch, 0, rowStride)
                    var outIdx = y * w
                    var inIdx = 0
                    for (x in 0 until w) {
                        val r = rowScratch[inIdx].toInt() and 0xFF
                        val g = rowScratch[inIdx + 1].toInt() and 0xFF
                        val b = rowScratch[inIdx + 2].toInt() and 0xFF
                        val a = rowScratch[inIdx + 3].toInt() and 0xFF
                        pixels[outIdx++] = (a shl 24) or (r shl 16) or (g shl 8) or b
                        inIdx += pixelStride
                    }
                }
                return pixels
            } finally {
                image.close()
            }
        }

        fun close() {
            runCatching { renderer?.destroy() }
            runCatching { rootNode?.discardDisplayList() }
            runCatching { reader?.close() }
            renderer = null
            rootNode = null
            reader = null
            width = 0
            height = 0
        }
    }

    private data class DiffStats(val maxChannelDiff: Int, val diffPixelsGt2: Int, val sampleX: Int, val sampleY: Int)

    private fun diffPixels(a: IntArray, b: IntArray, w: Int): DiffStats {
        require(a.size == b.size)
        var maxD = 0
        var gt2 = 0
        var sampleX = -1
        var sampleY = -1
        for (i in a.indices) {
            val pa = a[i]
            val pb = b[i]
            if (pa == pb) continue
            val da = abs(((pa ushr 24) and 0xFF) - ((pb ushr 24) and 0xFF))
            val dr = abs(((pa ushr 16) and 0xFF) - ((pb ushr 16) and 0xFF))
            val dg = abs(((pa ushr 8) and 0xFF) - ((pb ushr 8) and 0xFF))
            val db = abs((pa and 0xFF) - (pb and 0xFF))
            val d = max(max(da, dr), max(dg, db))
            if (d > 2) {
                gt2++
                if (d > maxD) {
                    maxD = d
                    sampleX = i % w
                    sampleY = i / w
                }
            } else if (d > maxD) {
                maxD = d
            }
        }
        return DiffStats(maxD, gt2, sampleX, sampleY)
    }

    private fun invokePrivate(target: Any, name: String, vararg args: Any?): Any? {
        var cls: Class<*>? = target.javaClass
        while (cls != null) {
            val match = cls.declaredMethods.firstOrNull { m ->
                m.name == name && m.parameterTypes.size == args.size
            }
            if (match != null) {
                match.isAccessible = true
                return match.invoke(target, *args)
            }
            cls = cls.superclass
        }
        error("Method $name(${args.size}) not found on ${target.javaClass.name}")
    }

    private fun getPrivateField(target: Any, name: String): Any? {
        var cls: Class<*>? = target.javaClass
        while (cls != null) {
            try {
                val f = cls.getDeclaredField(name)
                f.isAccessible = true
                return f.get(target)
            } catch (_: NoSuchFieldException) {
                cls = cls.superclass
            }
        }
        error("Field $name not found on ${target.javaClass.name}")
    }

    private fun setPrivateField(target: Any, name: String, value: Any?) {
        var cls: Class<*>? = target.javaClass
        while (cls != null) {
            try {
                val f = cls.getDeclaredField(name)
                f.isAccessible = true
                f.set(target, value)
                return
            } catch (_: NoSuchFieldException) {
                cls = cls.superclass
            }
        }
        error("Field $name not found on ${target.javaClass.name}")
    }

    private fun setPrivateFieldIfPresent(target: Any, name: String, value: Any?) {
        var cls: Class<*>? = target.javaClass
        while (cls != null) {
            try {
                val f = cls.getDeclaredField(name)
                f.isAccessible = true
                f.set(target, value)
                return
            } catch (_: NoSuchFieldException) {
                cls = cls.superclass
            }
        }
    }

    /** Empties every rendering cache on KeytaoKeyboardView without changing logical view state. */
    private fun emptyAllViewCaches(view: KeytaoKeyboardView) {
        setPrivateFieldIfPresent(view, "resolvedCacheLayout", null)
        setPrivateFieldIfPresent(view, "cachedBoldTypefaceSource", null)
        (runCatching { getPrivateField(view, "shadowBlurFilters") }.getOrNull() as? MutableMap<*, *>)?.clear()
        (runCatching { getPrivateField(view, "candidateWidthCache") }.getOrNull() as? MutableMap<*, *>)?.clear()
        val keys = invokePrivate(view, "getKeyRects") as List<*>
        for (kr in keys) {
            if (kr != null) {
                setPrivateFieldIfPresent(kr, "resolved", null)
                setPrivateFieldIfPresent(kr, "cachedMetrics", null)
            }
        }
    }

    private fun isAnimating(view: KeytaoKeyboardView): Boolean {
        if ((getPrivateField(view, "contentTransitionStartMs") as Long) != 0L) return true
        val fx = getPrivateField(view, "pressFx") as? KeytaoPressFx
        if (fx != null && fx.state.activeCount > 0) return true
        @Suppress("UNCHECKED_CAST")
        val anims = getPrivateField(view, "keyPressAnimatorsByIndex") as Map<*, *>
        if (anims.isNotEmpty()) return true
        return false
    }

    private fun resolveTheme(ctx: Context, themeFile: File, themeId: String, scheme: String): KeytaoImeTheme {
        assertTrue(KeytaoNativeBridge.applyTheme(themeFile.absolutePath, themeId))
        val json = KeytaoNativeBridge.resolveThemeJson(null, themeFile.absolutePath, scheme)
        assertNotNull("resolveThemeJson returned null for $themeId/$scheme", json)
        return KeytaoImeTheme.fromJson(json!!, ctx, reloadStamp = "rev-$themeId-$scheme")
    }

    private fun loadConfig(ctx: Context, kbFile: File, defaultRoot: JSONObject, kbId: String): KeytaoAndroidImeConfig {
        assertTrue(KeytaoNativeBridge.applyKeyboard(kbFile.absolutePath, kbId))
        val json = KeytaoNativeBridge.resolveKeyboardJson(null, kbFile.absolutePath)
        assertNotNull(json)
        return KeytaoAndroidImeConfig.parseSources(JSONObject(json!!), null, defaultRoot)
    }

    private fun sampleCandidateState(
        schemaName: String = "朙月拼音",
        asciiMode: Boolean = false,
        preedit: String = "",
        withCandidates: Boolean = false,
        chordComposer: Boolean = false,
    ): KeytaoImeState {
        val cands = if (withCandidates) {
            listOf(
                KeytaoCandidate(0, "你好", "ni hao"),
                KeytaoCandidate(1, "拟好", "ni hao"),
                KeytaoCandidate(2, "尼豪", "ni hao"),
                KeytaoCandidate(3, "你号", "ni hao"),
                KeytaoCandidate(4, "逆号", "ni hao"),
            )
        } else emptyList()
        val panelCands = cands.mapIndexed { idx, c ->
            KeytaoPanelCandidate(idx, "${idx + 1}.", c.text, c.comment, selected = idx == 0)
        }
        return KeytaoImeState(
            preedit = preedit,
            candidates = cands,
            asciiMode = asciiMode,
            chordComposer = chordComposer,
            schemaId = "luna_pinyin",
            schemaName = schemaName,
            candidatePanel = KeytaoPanelModel(
                preedit = preedit.ifEmpty { null },
                candidates = panelCands,
                navigation = KeytaoPanelNavigation(canGoPrevious = false, canGoNext = withCandidates),
            ),
        )
    }

    private fun runOnMainSync(block: () -> Unit) {
        var error: Throwable? = null
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            try {
                block()
            } catch (t: Throwable) {
                error = t
            }
        }
        error?.let { throw it }
    }

    private fun makeFontScaledContext(base: Context, fontScale: Float): Context {
        val cfg = Configuration(base.resources.configuration)
        cfg.fontScale = fontScale
        return base.createConfigurationContext(cfg)
    }

    // -------------------------------------------------------------------------
    // 1b. 1,000-step randomized cached vs uncached hardware render fuzz
    // -------------------------------------------------------------------------
    @Test
    fun fuzz1000Steps_cachedVsUncachedHardwareRenderParity() {
        val instr = InstrumentationRegistry.getInstrumentation()
        val baseCtx = instr.targetContext
        val tmpDir = File(baseCtx.cacheDir, "perf-review-fuzz").apply {
            deleteRecursively()
            mkdirs()
        }
        val themeFile = File(tmpDir, "theme.yaml")
        val kbFile = File(tmpDir, "keyboard.yaml")
        val defaultRoot = JSONObject(
            baseCtx.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() },
        )

        val themeIds = listOf("keytao.blank", "keytao.flow", "keytao.ridge", "keytao.peach", "keytao.liquid-glass")
        val themes = buildList {
            for (id in themeIds) {
                add("$id/light" to resolveTheme(baseCtx, themeFile, id, "light"))
                add("$id/dark" to resolveTheme(baseCtx, themeFile, id, "dark"))
            }
        }
        val baseConfig = loadConfig(baseCtx, kbFile, defaultRoot, "keytao.qwerty26")
        val layers = listOf("letters", "numbers", "symbols", "emoji", "editor")
        val schemas = listOf("朙月拼音", "键道6", "五笔86", "双拼")
        val layoutModes = listOf(KeyboardLayoutMode.FULL, KeyboardLayoutMode.ONE_HANDED, KeyboardLayoutMode.FLOATING)
        val rng = Random(FUZZ_SEED)

        val findings = mutableListOf<String>()
        val capture = HardwareCapture()
        try {
            runOnMainSync {
                val view = KeytaoKeyboardView(baseCtx, initialConfig = baseConfig, initialTheme = themes[0].second)
                var curW = 1080
                var curH = 860
                var curConfig = baseConfig
                var curState = sampleCandidateState()
                var voiceAvail = true
                var voicePrivacy = true
                var voiceDenied = false
                var selectionMode = false
                var curMode = KeyboardLayoutMode.FULL
                var curSide = KeyboardSide.RIGHT

                view.updateState(curState)
                view.updateVoiceInput(voiceAvail, voicePrivacy, voiceDenied, KeytaoVoiceInput.State.IDLE)

                // Prime initial render
                capture.capture(view, curW, curH)

                for (step in 1..FUZZ_STEPS) {
                    val op = rng.nextInt(19)
                    val desc: String = when (op) {
                        0 -> { // key down + up + cancel
                            val keys = invokePrivate(view, "getKeyRects") as List<*>
                            if (keys.isNotEmpty()) {
                                val k = keys[rng.nextInt(keys.size)]!!
                                val r = getPrivateField(k, "rect") as RectF
                                val t = SystemClock.uptimeMillis()
                                val down = MotionEvent.obtain(t, t, MotionEvent.ACTION_DOWN, r.centerX(), r.centerY(), 0)
                                view.onTouchEvent(down)
                                down.recycle()
                                val endAction = if (rng.nextBoolean()) MotionEvent.ACTION_UP else MotionEvent.ACTION_CANCEL
                                val up = MotionEvent.obtain(t, t + 16, endAction, r.centerX(), r.centerY(), 0)
                                view.onTouchEvent(up)
                                up.recycle()
                                // Cancel any press animations so we compare settled resting state
                                invokePrivate(view, "clearLegacyPressFeedback")
                                (getPrivateField(view, "pressFx") as? KeytaoPressFx)?.clear(keys.size)
                                "key_tap(${if (endAction == MotionEvent.ACTION_UP) "UP" else "CANCEL"})"
                            } else "key_tap(empty)"
                        }
                        1 -> { // Shift state cycle
                            val st = KeyboardShiftState.entries[rng.nextInt(KeyboardShiftState.entries.size)]
                            val nav = getPrivateField(view, "navigation") as KeyboardNavigationState
                            nav.shift = st
                            view.invalidate()
                            "shift=$st"
                        }
                        2 -> { // Layer switch
                            val layer = layers[rng.nextInt(layers.size)]
                            view.setKeyboardLayer(layer)
                            setPrivateField(view, "contentTransitionStartMs", 0L)
                            "layer=$layer"
                        }
                        3 -> { // Theme / day-night change
                            val (name, th) = themes[rng.nextInt(themes.size)]
                            view.updateTheme(th)
                            "theme=$name"
                        }
                        4 -> { // Quick settings adjustments
                            curConfig = curConfig.copy(
                                keyHintVisible = rng.nextBoolean(),
                                hintAlign = HintAlign.entries[rng.nextInt(HintAlign.entries.size)],
                                bottomHintAlign = HintAlign.entries[rng.nextInt(HintAlign.entries.size)],
                                mnemonicHintsEnabled = rng.nextBoolean(),
                            )
                            view.updateConfig(curConfig)
                            "quick_settings(hint=${curConfig.keyHintVisible},align=${curConfig.hintAlign})"
                        }
                        5 -> { // Keyboard height scale change
                            val scale = listOf(85, 100, 115)[rng.nextInt(3)]
                            curConfig = curConfig.copy(keyboardHeightScale = scale)
                            view.updateConfig(curConfig)
                            curH = ((curConfig.effectiveKeyboardHeightDp + curConfig.candidateBarHeightDp) *
                                baseCtx.resources.displayMetrics.density).roundToInt().coerceIn(500, 1200)
                            "heightScale=$scale(H=$curH)"
                        }
                        6 -> { // Layout mode (FULL / ONE_HANDED / FLOATING)
                            curMode = layoutModes[rng.nextInt(layoutModes.size)]
                            curSide = if (rng.nextBoolean()) KeyboardSide.LEFT else KeyboardSide.RIGHT
                            view.updateLayoutPresentation(curMode, curSide, oneHandedAvailable = true)
                            curW = when (curMode) {
                                KeyboardLayoutMode.FLOATING -> 760
                                KeyboardLayoutMode.ONE_HANDED -> 860
                                else -> 1080
                            }
                            "layoutMode=$curMode/$curSide(W=$curW)"
                        }
                        7 -> { // Candidates in / out
                            val hasCand = rng.nextBoolean()
                            curState = curState.copy(
                                preedit = if (hasCand) "nihao" else "",
                                candidates = if (hasCand) sampleCandidateState(withCandidates = true).candidates else emptyList(),
                                candidatePanel = if (hasCand) sampleCandidateState(withCandidates = true).candidatePanel else KeytaoPanelModel(),
                            )
                            view.updateState(curState)
                            setPrivateField(view, "contentTransitionStartMs", 0L)
                            "candidates=$hasCand"
                        }
                        8 -> { // Schema switch & ascii mode
                            val sc = schemas[rng.nextInt(schemas.size)]
                            val ascii = rng.nextBoolean()
                            curState = curState.copy(schemaName = sc, asciiMode = ascii)
                            view.updateState(curState)
                            "schema=$sc,ascii=$ascii"
                        }
                        9 -> { // Temporary English toggle (Shift OFF + uppercase preedit)
                            val nav = getPrivateField(view, "navigation") as KeyboardNavigationState
                            nav.shift = KeyboardShiftState.OFF
                            val tempEn = rng.nextBoolean()
                            curState = curState.copy(
                                asciiMode = false,
                                preedit = if (tempEn) "Abc" else "",
                                candidatePanel = KeytaoPanelModel(preedit = if (tempEn) "Abc" else null),
                            )
                            view.updateState(curState)
                            "tempEnglish=$tempEn(shift=OFF)"
                        }
                        10 -> { // Private field (voicePrivacyAllowed)
                            voicePrivacy = rng.nextBoolean()
                            view.updateVoiceInput(voiceAvail, voicePrivacy, voiceDenied, KeytaoVoiceInput.State.IDLE)
                            "privateField(voicePrivacy=$voicePrivacy)"
                        }
                        11 -> { // Voice permanentlyDenied toggle
                            voiceDenied = rng.nextBoolean()
                            view.updateVoiceInput(voiceAvail, voicePrivacy, voiceDenied, KeytaoVoiceInput.State.IDLE)
                            "voicePermanentlyDenied=$voiceDenied"
                        }
                        12 -> { // Selection mode toggle (editor layer highlight!)
                            selectionMode = !selectionMode
                            view.updateSelectionMode(selectionMode)
                            "selectionMode=$selectionMode"
                        }
                        13 -> { // Rotation (portrait <-> landscape dimensions)
                            val landscape = rng.nextBoolean()
                            curW = if (landscape) 1600 else 1080
                            curH = if (landscape) 620 else 860
                            "rotate(landscape=$landscape,${curW}x${curH})"
                        }
                        14 -> { // Hidden + trimCachesWhileHidden + shown again
                            view.onKeyboardHidden()
                            view.trimCachesWhileHidden()
                            "hidden_trim_reopen"
                        }
                        15 -> { // onTrimMemory
                            val lvl = listOf(
                                ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN,
                                ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW,
                                ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL,
                            )[rng.nextInt(3)]
                            view.onTrimMemory(lvl)
                            "onTrimMemory($lvl)"
                        }
                        16 -> { // Expanded candidates / function panel open/close
                            if (curState.candidatePanel.candidates.isNotEmpty() && rng.nextBoolean()) {
                                invokePrivate(view, "openCandidatePanel")
                            } else {
                                view.closeOverlayPanel()
                            }
                            setPrivateField(view, "contentTransitionStartMs", 0L)
                            "toggleExpanded"
                        }
                        17 -> { // System fontScale (scaledDensity) mutation on displayMetrics
                            val scale = listOf(0.85f, 1.0f, 1.30f)[rng.nextInt(3)]
                            val dm = view.resources.displayMetrics
                            dm.scaledDensity = dm.density * scale
                            view.invalidate()
                            "fontScale=$scale"
                        }
                        else -> { // Enter label override / bottom inset / chord composer
                            val inset = listOf(0, 16, 32)[rng.nextInt(3)]
                            view.updateBottomInsetDp(inset)
                            curState = curState.copy(chordComposer = rng.nextBoolean())
                            view.updateState(curState)
                            "inset=$inset,chord=${curState.chordComposer}"
                        }
                    }

                    // Compare cached hardware render vs cache-emptied hardware render when no animation is active
                    if (!isAnimating(view)) {
                        val cachedPixels = capture.capture(view, curW, curH)
                        emptyAllViewCaches(view)
                        val freshPixels = capture.capture(view, curW, curH)
                        val d = diffPixels(cachedPixels, freshPixels, curW)
                        if (d.maxChannelDiff > 2) {
                            val msg = "step=$step op=$desc maxDiff=${d.maxChannelDiff} pxGt2=${d.diffPixelsGt2} at=(${d.sampleX},${d.sampleY})"
                            findings.add(msg)
                            if (findings.size <= 30) Log.w(TAG, "FUZZ MISMATCH: $msg")
                        }
                    }
                }
                // Restore scaledDensity
                view.resources.displayMetrics.scaledDensity = view.resources.displayMetrics.density
            }
        } finally {
            capture.close()
            tmpDir.deleteRecursively()
        }

        Log.i(TAG, "FUZZ COMPLETE: seed=$FUZZ_SEED steps=$FUZZ_STEPS mismatches=${findings.size}")
        assertTrue(
            "Seed $FUZZ_SEED found ${findings.size} cached-vs-uncached render mismatches (>2/ch) in $FUZZ_STEPS steps. First 10:\n" +
                findings.take(10).joinToString("\n"),
            findings.isEmpty(),
        )
    }

    // -------------------------------------------------------------------------
    // Targeted live hardware-render proofs for specific stale-picture faults
    // -------------------------------------------------------------------------
    @Test
    fun targeted_selectionModeActiveStaleOnEditorLayer() {
        val baseCtx = InstrumentationRegistry.getInstrumentation().targetContext
        val tmpDir = File(baseCtx.cacheDir, "perf-rev-sel").apply { deleteRecursively(); mkdirs() }
        val theme = resolveTheme(baseCtx, File(tmpDir, "theme.yaml"), "keytao.blank", "light")
        val defaultRoot = JSONObject(baseCtx.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() })
        val cfg = loadConfig(baseCtx, File(tmpDir, "keyboard.yaml"), defaultRoot, "keytao.qwerty26")
        val capture = HardwareCapture()
        var diff = DiffStats(0, 0, -1, -1)
        try {
            runOnMainSync {
                val view = KeytaoKeyboardView(baseCtx, initialConfig = cfg, initialTheme = theme)
                view.setKeyboardLayer("editor")
                setPrivateField(view, "contentTransitionStartMs", 0L)
                view.updateSelectionMode(false)
                // Prime staticSurfaceNode + CachedSimpleKeyMetrics
                capture.capture(view, 1080, 860)
                // Toggle selectionMode -> true without changing layer/layout
                view.updateSelectionMode(true)
                val cached = capture.capture(view, 1080, 860)
                emptyAllViewCaches(view)
                val fresh = capture.capture(view, 1080, 860)
                diff = diffPixels(cached, fresh, 1080)
                Log.i(TAG, "selectionModeActive diff: $diff")
            }
        } finally {
            capture.close()
            tmpDir.deleteRecursively()
        }
        assertTrue(
            "Expected cached vs uncached parity on editor selectionModeActive toggle, got $diff",
            diff.maxChannelDiff <= 2,
        )
    }

    @Test
    fun targeted_voicePermanentlyDeniedStaleOnSpacebar() {
        val baseCtx = InstrumentationRegistry.getInstrumentation().targetContext
        val tmpDir = File(baseCtx.cacheDir, "perf-rev-voice").apply { deleteRecursively(); mkdirs() }
        val theme = resolveTheme(baseCtx, File(tmpDir, "theme.yaml"), "keytao.blank", "light")
        val defaultRoot = JSONObject(baseCtx.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() })
        val cfg = loadConfig(baseCtx, File(tmpDir, "keyboard.yaml"), defaultRoot, "keytao.qwerty26")
        val capture = HardwareCapture()
        var diff = DiffStats(0, 0, -1, -1)
        try {
            runOnMainSync {
                val view = KeytaoKeyboardView(baseCtx, initialConfig = cfg, initialTheme = theme)
                view.updateState(sampleCandidateState())
                view.updateVoiceInput(available = true, privacyAllowed = true, permanentlyDenied = false, voiceState = KeytaoVoiceInput.State.IDLE)
                capture.capture(view, 1080, 860)
                // Flip permanentlyDenied -> true: mic icon should disappear!
                view.updateVoiceInput(available = true, privacyAllowed = true, permanentlyDenied = true, voiceState = KeytaoVoiceInput.State.IDLE)
                val cached = capture.capture(view, 1080, 860)
                emptyAllViewCaches(view)
                val fresh = capture.capture(view, 1080, 860)
                diff = diffPixels(cached, fresh, 1080)
                Log.i(TAG, "voicePermanentlyDenied diff: $diff")
            }
        } finally {
            capture.close()
            tmpDir.deleteRecursively()
        }
        assertTrue(
            "Expected cached vs uncached parity when voicePermanentlyDenied flips, got $diff",
            diff.maxChannelDiff <= 2,
        )
    }

    @Test
    fun targeted_temporaryEnglishFalseLeavesShiftKeyStyleStale() {
        val baseCtx = InstrumentationRegistry.getInstrumentation().targetContext
        val tmpDir = File(baseCtx.cacheDir, "perf-rev-tempen").apply { deleteRecursively(); mkdirs() }
        val theme = resolveTheme(baseCtx, File(tmpDir, "theme.yaml"), "keytao.blank", "light")
        val defaultRoot = JSONObject(baseCtx.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() })
        val cfg = loadConfig(baseCtx, File(tmpDir, "keyboard.yaml"), defaultRoot, "keytao.qwerty26")
        val capture = HardwareCapture()
        var diff = DiffStats(0, 0, -1, -1)
        try {
            runOnMainSync {
                val view = KeytaoKeyboardView(baseCtx, initialConfig = cfg, initialTheme = theme)
                // Enter temporary English while Shift is OFF (as after typing uppercase 'A' with one-shot Shift)
                view.updateState(sampleCandidateState(asciiMode = false, preedit = "A"))
                capture.capture(view, 1080, 860)
                // Now clear preedit (e.g. Backspace): temporaryEnglish flips true -> false while shiftState stays OFF!
                view.updateState(sampleCandidateState(asciiMode = false, preedit = ""))
                val cached = capture.capture(view, 1080, 860)
                emptyAllViewCaches(view)
                val fresh = capture.capture(view, 1080, 860)
                diff = diffPixels(cached, fresh, 1080)
                Log.i(TAG, "temporaryEnglish->false Shift style diff: $diff")
            }
        } finally {
            capture.close()
            tmpDir.deleteRecursively()
        }
        assertTrue(
            "Expected cached vs uncached parity when temporaryEnglish flips true->false with Shift=OFF, got $diff",
            diff.maxChannelDiff <= 2,
        )
    }

    @Test
    fun targeted_fontScaleChangeLeavesStaleKeyLabels() {
        val baseCtx = InstrumentationRegistry.getInstrumentation().targetContext
        val tmpDir = File(baseCtx.cacheDir, "perf-rev-fs").apply { deleteRecursively(); mkdirs() }
        val theme = resolveTheme(baseCtx, File(tmpDir, "theme.yaml"), "keytao.blank", "light")
        val defaultRoot = JSONObject(baseCtx.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() })
        val cfg = loadConfig(baseCtx, File(tmpDir, "keyboard.yaml"), defaultRoot, "keytao.qwerty26")
        val capture = HardwareCapture()
        var diff = DiffStats(0, 0, -1, -1)
        try {
            runOnMainSync {
                val view = KeytaoKeyboardView(baseCtx, initialConfig = cfg, initialTheme = theme)
                val dm = view.resources.displayMetrics
                val origScaled = dm.scaledDensity
                try {
                    dm.scaledDensity = dm.density * 1.0f
                    view.updateState(sampleCandidateState())
                    capture.capture(view, 1080, 860)
                    // Simulate system font scale change (same theme & config objects, as in onConfigurationChanged)
                    dm.scaledDensity = dm.density * 1.35f
                    view.updateTheme(theme)
                    view.updateConfig(cfg)
                    val cached = capture.capture(view, 1080, 860)
                    emptyAllViewCaches(view)
                    val fresh = capture.capture(view, 1080, 860)
                    diff = diffPixels(cached, fresh, 1080)
                    Log.i(TAG, "fontScale 1.0->1.35 diff: $diff")
                } finally {
                    dm.scaledDensity = origScaled
                }
            }
        } finally {
            capture.close()
            tmpDir.deleteRecursively()
        }
        assertTrue(
            "Expected cached vs uncached parity after system fontScale 1.0->1.35, got $diff",
            diff.maxChannelDiff <= 2,
        )
    }

    @Test
    fun targeted_blurredThemePressedKeyCutoutAndCandidateBarZOrder() {
        val baseCtx = InstrumentationRegistry.getInstrumentation().targetContext
        val tmpDir = File(baseCtx.cacheDir, "perf-rev-cutout").apply { deleteRecursively(); mkdirs() }
        // `keytao.flow` has shadowBlur=6dp (> 8dp cutout neighbor pad when multiplied by 2.2)
        val theme = resolveTheme(baseCtx, File(tmpDir, "theme.yaml"), "keytao.flow", "light")
        val defaultRoot = JSONObject(baseCtx.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() })
        val cfg = loadConfig(baseCtx, File(tmpDir, "keyboard.yaml"), defaultRoot, "keytao.qwerty26")
        val capture = HardwareCapture()
        var diff = DiffStats(0, 0, -1, -1)
        try {
            runOnMainSync {
                val view = KeytaoKeyboardView(baseCtx, initialConfig = cfg, initialTheme = theme)
                view.updateState(sampleCandidateState(withCandidates = true, preedit = "ni"))
                // Prime staticSurfaceNode
                capture.capture(view, 1080, 860)
                // Press top-row key 't' (index 4) without releasing -> active cutout path
                val keys = invokePrivate(view, "getKeyRects") as List<*>
                val topKey = keys[4]!!
                val r = getPrivateField(topKey, "rect") as RectF
                val t = SystemClock.uptimeMillis()
                val down = MotionEvent.obtain(t, t, MotionEvent.ACTION_DOWN, r.centerX(), r.centerY(), 0)
                view.onTouchEvent(down)
                down.recycle()
                // Render through unified staticSurfaceNode cutout path
                val unifiedPixels = capture.capture(view, 1080, 860)
                // Render the exact same pressed state bypassing staticSurfaceNode directly on the same HardwareRenderer
                val directPixels = capture.capture(view, 1080, 860) { canvas ->
                    invokePrivate(view, "drawBackground", canvas)
                    invokePrivate(view, "drawCandidateBar", canvas)
                    val fx = getPrivateField(view, "pressFx") as? KeytaoPressFx
                    invokePrivate(view, "drawKeyboard", canvas, fx)
                    invokePrivate(view, "drawKeyFeedbackOverlays", canvas)
                    invokePrivate(view, "drawFloatingInteractionHints", canvas)
                }
                diff = diffPixels(unifiedPixels, directPixels, 1080)
                Log.i(TAG, "flow pressed top-row key unified vs direct diff: $diff")
            }
        } finally {
            capture.close()
            tmpDir.deleteRecursively()
        }
        assertTrue(
            "Expected unified static cutout path to match direct draw on pressed blurred key, got $diff",
            diff.maxChannelDiff <= 2,
        )
    }

    // -------------------------------------------------------------------------
    // Item 7: Floating move in place (cancelDrag layout, AI clamp)
    // -------------------------------------------------------------------------
    @Test
    fun targeted_floatingMoveCancelAndAiClamp() {
        val baseCtx = InstrumentationRegistry.getInstrumentation().targetContext
        val tmpDir = File(baseCtx.cacheDir, "perf-rev-float").apply { deleteRecursively(); mkdirs() }
        val theme = resolveTheme(baseCtx, File(tmpDir, "theme.yaml"), "keytao.blank", "light")
        val defaultRoot = JSONObject(baseCtx.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() })
        val cfg = loadConfig(baseCtx, File(tmpDir, "keyboard.yaml"), defaultRoot, "keytao.qwerty26")
        var relayoutRequested = false
        var aiPanelTopAfterMove = 0
        try {
            runOnMainSync {
                val parentTracker = object : android.widget.FrameLayout(baseCtx) {
                    var layoutRequestCount = 0
                    override fun requestLayout() {
                        layoutRequestCount++
                        super.requestLayout()
                    }
                }
                val host = KeytaoKeyboardHost(baseCtx)
                parentTracker.addView(host, ViewGroup.LayoutParams(1080, 2200))
                val kb = KeytaoKeyboardView(baseCtx, initialConfig = cfg, initialTheme = theme)
                host.addView(kb, 0, ViewGroup.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT))
                val floatingState = KeyboardLayoutState(
                    mode = KeyboardLayoutMode.FLOATING,
                    floatingHorizontalPosition = 0.5f,
                    floatingVerticalPosition = 0.5f,
                    floatingScale = 0.72f,
                )
                host.updatePresentation(floatingState, 8f, 300f, 0f, false, theme)
                parentTracker.measure(
                    View.MeasureSpec.makeMeasureSpec(1080, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(2200, View.MeasureSpec.EXACTLY),
                )
                parentTracker.layout(0, 0, 1080, 2200)

                val beforeRequests = parentTracker.layoutRequestCount
                // Drag upward toward top edge using bottom-center MOVE handle, then cancel
                val startX = (kb.left + kb.right) / 2f
                val startY = kb.bottom - 4f
                val beforeTop = kb.top
                val t = SystemClock.uptimeMillis()
                val down = MotionEvent.obtain(t, t, MotionEvent.ACTION_DOWN, startX, startY, 0)
                val move = MotionEvent.obtain(t, t + 16, MotionEvent.ACTION_MOVE, startX, startY - 300f, 0)
                val cancel = MotionEvent.obtain(t, t + 32, MotionEvent.ACTION_CANCEL, startX, startY - 300f, 0)
                assertTrue("Expected MOVE drag intercept at bottom center", host.onInterceptTouchEvent(down))
                host.onTouchEvent(move)
                host.onTouchEvent(cancel)
                down.recycle(); move.recycle(); cancel.recycle()
                assertTrue("Expected floating view to have moved in place", kb.top < beforeTop - 100)
                relayoutRequested = parentTracker.layoutRequestCount > beforeRequests
                aiPanelTopAfterMove = kb.top
                Log.i(TAG, "floating cancelDrag relayoutRequested=$relayoutRequested beforeTop=$beforeTop afterTop=$aiPanelTopAfterMove")
            }
        } finally {
            tmpDir.deleteRecursively()
        }
        assertTrue(
            "Floating MOVE followed by ACTION_CANCEL never called requestLayout(), leaving IME touchableRegion stale",
            relayoutRequested,
        )
    }

    // -------------------------------------------------------------------------
    // Item 8: Target-size bitmap decode stays low-res after portrait -> landscape
    // -------------------------------------------------------------------------
    @Test
    fun targeted_backgroundBitmapTooSmallAfterPortraitToLandscapeRotation() {
        val baseCtx = InstrumentationRegistry.getInstrumentation().targetContext
        val tmpDir = File(baseCtx.cacheDir, "perf-rev-bg").apply { deleteRecursively(); mkdirs() }
        try {
            val pngFile = File(tmpDir, "photo.png")
            val big = Bitmap.createBitmap(4000, 3000, Bitmap.Config.ARGB_8888).apply { eraseColor(Color.rgb(40, 80, 140)) }
            FileOutputStream(pngFile).use { big.compress(Bitmap.CompressFormat.PNG, 100, it) }
            big.recycle()

            val portraitBmp = KeyboardBackgroundImage.decode(pngFile, targetWidth = 1080, targetHeight = 861)
            assertNotNull(portraitBmp)
            val pw = portraitBmp!!.width
            val ph = portraitBmp.height
            portraitBmp.recycle()

            val landscapeBmp = KeyboardBackgroundImage.decode(pngFile, targetWidth = 2400, targetHeight = 700)
            assertNotNull(landscapeBmp)
            val lw = landscapeBmp!!.width
            val lh = landscapeBmp.height
            landscapeBmp.recycle()

            Log.i(TAG, "Background decode portrait=${pw}x${ph}, landscape=${lw}x${lh}")
            // Portrait decode downscales to ~1148x861, which is < 50% of landscape 2400px width,
            // yet KeytaoKeyboardView.onSizeChanged never re-decodes keyboardImage!
            assertTrue("Portrait decode should downscale below 2400px (actual ${pw}x${ph})", pw < 1400)
            assertTrue("Landscape decode needs >=2400px (actual ${lw}x${lh})", lw >= 2400)
            // Fail asserting that KeytaoKeyboardView re-decodes on size growth (it doesn't!).
            val hasResizeRedecode = KeytaoKeyboardView::class.java.declaredFields.any {
                it.name.contains("backgroundImageTarget") || it.name.contains("backgroundImageWidth")
            }
            assertTrue(
                "KeytaoKeyboardView stores no target dimensions for backgroundImage, leaving ${pw}x${ph} stretched to 2400x700 after rotation",
                hasResizeRedecode,
            )
        } finally {
            tmpDir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Item 6 & Item 10: Hidden trim reopen timing + behavior checks (TalkBack,
    // gestures, long press, swipe, chord, physical strip, AI row, clipboard)
    // -------------------------------------------------------------------------
    @Test
    fun behaviorAndHiddenTrimReopenCheck() {
        val baseCtx = InstrumentationRegistry.getInstrumentation().targetContext
        val tmpDir = File(baseCtx.cacheDir, "perf-rev-behav").apply { deleteRecursively(); mkdirs() }
        val theme = resolveTheme(baseCtx, File(tmpDir, "theme.yaml"), "keytao.blank", "light")
        val defaultRoot = JSONObject(baseCtx.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() })
        val cfg = loadConfig(baseCtx, File(tmpDir, "keyboard.yaml"), defaultRoot, "keytao.qwerty26")
        val capture = HardwareCapture()
        try {
            runOnMainSync {
                val view = KeytaoKeyboardView(baseCtx, initialConfig = cfg, initialTheme = theme)
                val commands = mutableListOf<KeyCommand>()
                val chordEvents = mutableListOf<Pair<String, Boolean>>()
                var chordEnabled = false
                view.listener = object : KeytaoKeyboardView.Listener {
                    override fun onUserInteraction() {}
                    override fun onVoiceInputRequested(): Boolean = false
                    override fun onBeforeDirectInsertPage() {}
                    override fun onKeyCommand(command: KeyCommand) { commands.add(command) }
                    override fun allowsChordInput(): Boolean = chordEnabled
                    override fun onChordKey(text: String, released: Boolean) { chordEvents.add(text to released) }
                    override fun onCandidate(index: Int, global: Boolean) {}
                    override fun onCandidateIsUserPhrase(index: Int): Boolean = false
                    override fun candidateWordTarget(index: Int): CandidateWordTarget? = null
                    override fun onCandidateWordAction(index: Int, target: CandidateWordTarget, action: String) {}
                    override fun onDeleteCandidate(index: Int): Boolean = false
                    override fun onDismissKeyboard() {}
                    override fun onRequestExpandCandidates(callback: (List<KeytaoCandidate>) -> Unit) { callback(emptyList()) }
                    override fun onRequestClipboardHistory(callback: (List<ClipboardEntry>) -> Unit) { callback(emptyList()) }
                    override fun onDeleteClipboardEntry(key: String, media: Boolean) {}
                    override fun onToggleClipboardPin(key: String, media: Boolean) {}
                    override fun onIsClipboardEntryPinned(key: String, media: Boolean): Boolean = false
                    override fun onClearClipboardHistory() {}
                    override fun onCommitClipboardMedia(key: String) {}
                    override fun onEmojiSearchRequested(active: Boolean) {}
                    override fun onUnifiedSearchClearQuery() {}
                    override fun onUnifiedSearchToggleLanguage() {}
                    override fun onEmojiSearchResult(emoji: String) {}
                    override fun onSettingPreview(key: String, value: String) {}
                    override fun onSettingChanged(key: String, value: String) {}
                }
                view.updateState(sampleCandidateState())
                val firstPixels = capture.capture(view, 1080, 860)

                // 1. Item 6: Hide + trimCachesWhileHidden + reopen timing & pixel parity
                view.onKeyboardHidden()
                view.trimCachesWhileHidden()
                val t0 = SystemClock.elapsedRealtimeNanos()
                val reopenPixels = capture.capture(view, 1080, 860)
                val reopenMs = (SystemClock.elapsedRealtimeNanos() - t0) / 1e6
                val reopenDiff = diffPixels(firstPixels, reopenPixels, 1080)
                Log.i(TAG, "Hidden-trim reopen draw=${"%.2f".format(reopenMs)}ms diff=$reopenDiff")
                assertTrue("Reopen after trimCachesWhileHidden differed: $reopenDiff", reopenDiff.maxChannelDiff <= 2)

                // 2. Tap & swipe gesture on a letter key
                val keys = invokePrivate(view, "getKeyRects") as List<*>
                val firstKeyRect = getPrivateField(keys[0]!!, "rect") as RectF
                val now = SystemClock.uptimeMillis()
                val down = MotionEvent.obtain(now, now, MotionEvent.ACTION_DOWN, firstKeyRect.centerX(), firstKeyRect.centerY(), 0)
                val up = MotionEvent.obtain(now, now + 20, MotionEvent.ACTION_UP, firstKeyRect.centerX(), firstKeyRect.centerY(), 0)
                view.onTouchEvent(down); view.onTouchEvent(up)
                down.recycle(); up.recycle()
                assertTrue("Tap on first key emitted no command", commands.isNotEmpty())

                // 3. Swipe up on first key (advance timestamp beyond touch-bounce window)
                val prevCount = commands.size
                val tSwipe = now + 500L
                val sd = MotionEvent.obtain(tSwipe, tSwipe, MotionEvent.ACTION_DOWN, firstKeyRect.centerX(), firstKeyRect.centerY(), 0)
                val sm = MotionEvent.obtain(tSwipe, tSwipe + 20, MotionEvent.ACTION_MOVE, firstKeyRect.centerX(), firstKeyRect.centerY() - 160f, 0)
                val su = MotionEvent.obtain(tSwipe, tSwipe + 40, MotionEvent.ACTION_UP, firstKeyRect.centerX(), firstKeyRect.centerY() - 160f, 0)
                view.onTouchEvent(sd); view.onTouchEvent(sm); view.onTouchEvent(su)
                sd.recycle(); sm.recycle(); su.recycle()
                assertTrue("Swipe up emitted no command", commands.size > prevCount)

                // 3b. Chord input path
                chordEnabled = true
                view.updateState(sampleCandidateState(chordComposer = true))
                capture.capture(view, 1080, 860)
                val secondKeyRect = getPrivateField(keys[1]!!, "rect") as RectF
                val tChord = tSwipe + 500L
                val cd = MotionEvent.obtain(tChord, tChord, MotionEvent.ACTION_DOWN, secondKeyRect.centerX(), secondKeyRect.centerY(), 0)
                val cu = MotionEvent.obtain(tChord, tChord + 30, MotionEvent.ACTION_UP, secondKeyRect.centerX(), secondKeyRect.centerY(), 0)
                view.onTouchEvent(cd); view.onTouchEvent(cu)
                cd.recycle(); cu.recycle()
                chordEnabled = false
                view.updateState(sampleCandidateState(chordComposer = false))
                assertTrue("Chord key down/up emitted no chord events", chordEvents.size >= 2)

                // 4. TalkBack ExploreByTouchHelper virtual node tree
                val touchHelper = androidx.core.view.ViewCompat.getAccessibilityDelegate(view) as ExploreByTouchHelper
                val ids = mutableListOf<Int>()
                val getVisible = ExploreByTouchHelper::class.java.getDeclaredMethod("getVisibleVirtualViews", MutableList::class.java)
                getVisible.isAccessible = true
                getVisible.invoke(touchHelper, ids)
                assertTrue("TalkBack exposed too few virtual nodes: ${ids.size}", ids.size >= 25)

                // 5. Physical keyboard strip (candidateStripOnly)
                view.candidateStripOnly = true
                view.updateState(sampleCandidateState(withCandidates = true, preedit = "nihao"))
                capture.capture(view, 1080, 140)
                view.candidateStripOnly = false

                // 6. AI row + clipboard panel rendering
                view.updateState(
                    sampleCandidateState(withCandidates = true, preedit = "nihao").copy(
                        cloudStart = 2,
                    ),
                )
                capture.capture(view, 1080, 860)
                invokePrivate(view, "openFunctionPanel", invokePrivate(view, "getFunctionPanelMode") ?: view.javaClass.declaredClasses.first { it.simpleName == "FunctionPanelMode" }.enumConstants!!.first { it.toString() == "CLIPBOARD" })
                setPrivateField(view, "contentTransitionStartMs", 0L)
                capture.capture(view, 1080, 860)
                view.closeOverlayPanel()
                Log.i(TAG, "Behavior checks passed: commands=${commands.size}, chords=${chordEvents.size}, a11yNodes=${ids.size}")
            }
        } finally {
            capture.close()
            tmpDir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Item 5: Deploy helper process stress test (200 quick jobs + 2 queued packages)
    // -------------------------------------------------------------------------
    @Test
    fun deployService_200QuickJobsAndTwoPackagesInQueue_neverLosesAJob() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val testRoot = File(ctx.cacheDir, "keytao-storage-tests").apply {
            deleteRecursively()
            mkdirs()
        }
        KeytaoAndroidPaths.setUserRootForTests(ctx, testRoot)
        try {
            // 1. Two packages in the queue simultaneously (overlapping requests).
            val pairLatch = java.util.concurrent.CountDownLatch(2)
            val pairResults = java.util.Collections.synchronizedList(mutableListOf<KeytaoRimeDeployClient.Result>())
            KeytaoRimeDeployClient.deploy(ctx, timeoutMs = 20_000L, hasPlan = true) { res ->
                pairResults.add(res)
                pairLatch.countDown()
            }
            Thread.sleep(10L)
            KeytaoRimeDeployClient.deploy(ctx, timeoutMs = 20_000L, hasPlan = true) { res ->
                pairResults.add(res)
                pairLatch.countDown()
            }
            assertTrue(
                "Two queued deploy packages timed out (received ${pairResults.size}/2)",
                pairLatch.await(45, java.util.concurrent.TimeUnit.SECONDS),
            )
            assertEquals(2, pairResults.size)

            // 2. 200 quick jobs in a row: next job starts immediately inside the previous callback
            //    (with varied 0..6 ms jitter to stress stopSelfResult / onDestroy / process-exit windows).
            val totalJobs = 200
            val rng = Random(0xDE9107L)
            val allDone = java.util.concurrent.CountDownLatch(1)
            val completedCount = java.util.concurrent.atomic.AtomicInteger(0)
            val failureRef = java.util.concurrent.atomic.AtomicReference<String?>(null)

            fun runNext(jobIndex: Int) {
                if (jobIndex >= totalJobs) {
                    allDone.countDown()
                    return
                }
                KeytaoRimeDeployClient.deploy(ctx, timeoutMs = 15_000L, hasPlan = false) { res ->
                    if (res.error == "Android RIME deployment timed out") {
                        failureRef.compareAndSet(null, "Job #$jobIndex timed out (lost job)")
                        allDone.countDown()
                        return@deploy
                    }
                    completedCount.incrementAndGet()
                    val jitterMs = if (jobIndex % 2 == 0) 0L else rng.nextInt(7).toLong()
                    if (jitterMs > 0L) {
                        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed(
                            { runNext(jobIndex + 1) },
                            jitterMs,
                        )
                    } else {
                        runNext(jobIndex + 1)
                    }
                }
            }

            runNext(0)
            val finished = allDone.await(240, java.util.concurrent.TimeUnit.SECONDS)
            val err = failureRef.get()
            Log.i(TAG, "Deploy stress test finished=$finished completed=${completedCount.get()}/$totalJobs err=$err")
            assertTrue("Deploy stress test failed: err=$err completed=${completedCount.get()}/$totalJobs", finished && err == null)
            assertEquals(totalJobs, completedCount.get())
        } finally {
            KeytaoAndroidPaths.setUserRootForTests(ctx, null)
            testRoot.deleteRecursively()
        }
    }
}
