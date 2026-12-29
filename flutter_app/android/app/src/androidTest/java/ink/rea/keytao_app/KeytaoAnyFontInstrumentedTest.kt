package ink.rea.keytao_app

import android.content.Context
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.text.MeasuredText
import android.graphics.text.PositionedGlyphs
import android.os.Build
import android.view.View
import android.view.ViewGroup
import android.widget.LinearLayout
import android.widget.TextView
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONObject
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.Executors
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Measures real Android ink bounds and renders before/after contact sheets across
 * all 13 built-in themes (light & dark), all 6 extreme-metric test fonts, font scales
 * (0.85, 1.0, 1.5), system font scales (1.0, 2.0), and keyboard heights/modes.
 *
 * Run with:
 *   adb -s <serial> shell am instrument -w \
 *     -e class ink.rea.keytao_app.KeytaoAnyFontInstrumentedTest \
 *     -e phase before|after \
 *     ink.rea.keytao_app.test/ink.rea.keytao_app.KeytaoAndroidTestRunner
 */
class KeytaoAnyFontInstrumentedTest {

    private data class DrawRecord(
        val text: String,
        val baselineY: Float,
        val textSize: Float,
        val isIcon: Boolean,
        val clipTop: Float,
        val clipBottom: Float,
        val actualInkTop: Float,
        val actualInkBottom: Float,
        val hanCenterY: Float,
        val fullInkTop: Float,
        val fullInkBottom: Float,
        val x: Float,
    )

    private class MeasuringCanvas(
        bitmap: Bitmap,
        private val iconTypeface: Typeface?,
        private val rootHeight: Float,
    ) : Canvas(bitmap) {
        val records = mutableListOf<DrawRecord>()
        private val scratchClip = Rect()
        private val scratchBounds = Rect()
        private val scratchHan = Rect()
        private val scratchFull = Rect()
        private val scratchMatrix = Matrix()
        private val pt = FloatArray(2)

        private fun recordText(text: String, x: Float, y: Float, paint: Paint) {
            val trimmed = text.trim()
            if (trimmed.isEmpty()) return
            @Suppress("DEPRECATION")
            getMatrix(scratchMatrix)
            pt[0] = x
            pt[1] = y
            scratchMatrix.mapPoints(pt)
            val mappedX = pt[0]
            val mappedY = pt[1]

            // Estimate vertical scale from matrix (handles PressFx canvas.scale).
            val values = FloatArray(9)
            scratchMatrix.getValues(values)
            val scaleY = kotlin.math.hypot(values[Matrix.MSKEW_Y].toDouble(), values[Matrix.MSCALE_Y].toDouble())
                .toFloat().coerceAtLeast(0.01f)

            val clip = if (getClipBounds(scratchClip)) {
                val tl = floatArrayOf(scratchClip.left.toFloat(), scratchClip.top.toFloat())
                val br = floatArrayOf(scratchClip.right.toFloat(), scratchClip.bottom.toFloat())
                scratchMatrix.mapPoints(tl)
                scratchMatrix.mapPoints(br)
                min(tl[1], br[1]).coerceAtLeast(0f) to max(tl[1], br[1]).coerceAtMost(rootHeight)
            } else {
                0f to rootHeight
            }

            val isIcon = (iconTypeface != null && paint.typeface === iconTypeface) ||
                KeytaoTablerIcons.isPrivateUseGlyph(trimmed)
            paint.getTextBounds(text, 0, text.length, scratchBounds)
            paint.getTextBounds("国", 0, 1, scratchHan)
            paint.getTextBounds("国永HgypÉ", 0, 7, scratchFull)

            val actualTop = mappedY + scratchBounds.top * scaleY
            val actualBottom = mappedY + scratchBounds.bottom * scaleY
            val hanCenter = mappedY + ((scratchHan.top + scratchHan.bottom) * 0.5f) * scaleY
            val fullTop = mappedY + scratchFull.top * scaleY
            val fullBottom = mappedY + scratchFull.bottom * scaleY

            records.add(
                DrawRecord(
                    text = trimmed,
                    baselineY = mappedY,
                    textSize = paint.textSize * scaleY,
                    isIcon = isIcon,
                    clipTop = clip.first,
                    clipBottom = clip.second,
                    actualInkTop = actualTop,
                    actualInkBottom = actualBottom,
                    hanCenterY = hanCenter,
                    fullInkTop = fullTop,
                    fullInkBottom = fullBottom,
                    x = mappedX,
                ),
            )
        }

        override fun drawText(text: String, x: Float, y: Float, paint: Paint) {
            recordText(text, x, y, paint)
            super.drawText(text, x, y, paint)
        }

        override fun drawText(text: String, start: Int, end: Int, x: Float, y: Float, paint: Paint) {
            recordText(text.substring(start, end), x, y, paint)
            super.drawText(text, start, end, x, y, paint)
        }

        override fun drawText(text: CharSequence, start: Int, end: Int, x: Float, y: Float, paint: Paint) {
            recordText(text.subSequence(start, end).toString(), x, y, paint)
            super.drawText(text, start, end, x, y, paint)
        }

        override fun drawText(text: CharArray, index: Int, count: Int, x: Float, y: Float, paint: Paint) {
            recordText(String(text, index, count), x, y, paint)
            super.drawText(text, index, count, x, y, paint)
        }

        override fun drawTextRun(
            text: CharSequence,
            start: Int,
            end: Int,
            contextStart: Int,
            contextEnd: Int,
            x: Float,
            y: Float,
            isRtl: Boolean,
            paint: Paint,
        ) {
            recordText(text.subSequence(start, end).toString(), x, y, paint)
            super.drawTextRun(text, start, end, contextStart, contextEnd, x, y, isRtl, paint)
        }

        override fun drawTextRun(
            text: CharArray,
            index: Int,
            count: Int,
            contextIndex: Int,
            contextCount: Int,
            x: Float,
            y: Float,
            isRtl: Boolean,
            paint: Paint,
        ) {
            recordText(String(text, index, count), x, y, paint)
            super.drawTextRun(text, index, count, contextIndex, contextCount, x, y, isRtl, paint)
        }

        override fun drawTextRun(
            text: MeasuredText,
            start: Int,
            end: Int,
            contextStart: Int,
            contextEnd: Int,
            x: Float,
            y: Float,
            isRtl: Boolean,
            paint: Paint,
        ) {
            super.drawTextRun(text, start, end, contextStart, contextEnd, x, y, isRtl, paint)
        }
    }

    private data class Failure(
        val surface: String,
        val variant: String,
        val sample: String,
        val cutTopPx: Float,
        val cutBottomPx: Float,
        val centerOffsetPct: Float,
        val detail: String,
    )

    private data class BaselineSample(
        val key: String,
        val baselineY: Float,
        val textSize: Float,
        val isIcon: Boolean,
        val passed: Boolean,
    )

    private data class ThemeBundle(
        val id: String,
        val label: String,
        val scheme: String,
        val json: String,
        val theme: KeytaoImeTheme,
    )

    private val builtInThemes = listOf(
        "keytao.blank" to "留白",
        "keytao.peach" to "蜜桃",
        "keytao.phosphor" to "荧光",
        "keytao.flow" to "流光",
        "keytao.keycap" to "键帽",
        "keytao.ridge" to "远山",
        "keytao.sky" to "晴空",
        "keytao.leaves" to "叶影",
        "keytao.liquid-glass" to "液态玻璃",
        "keytao.material-you" to "Material You",
        "keytao.macos" to "macOS",
        "keytao.windows" to "Windows 11",
        "keytao.gnome" to "GNOME",
    )

    private val testFontFiles = listOf(
        "tall" to "tall.ttf",
        "flat" to "flat.ttf",
        "high" to "high.ttf",
        "low" to "low.ttf",
        "gap" to "gap.ttf",
        "latin" to "latin.ttf",
    )

    private fun scaledContext(base: Context, systemFontScale: Float): Context {
        val cfg = Configuration(base.resources.configuration).apply {
            fontScale = systemFontScale
        }
        return base.createConfigurationContext(cfg)
    }

    private fun resolveBuiltInTheme(
        context: Context,
        tempThemeFile: File,
        id: String,
        label: String,
        scheme: String,
    ): ThemeBundle {
        tempThemeFile.parentFile?.mkdirs()
        if (tempThemeFile.exists()) tempThemeFile.delete()
        KeytaoNativeBridge.applyTheme(tempThemeFile.absolutePath, id)
        val json = KeytaoNativeBridge.resolveThemeJson(null, tempThemeFile.absolutePath, scheme)
            ?: context.assets.open("keytao-default-theme.json").bufferedReader().use { it.readText() }
        val theme = KeytaoImeTheme.fromJson(json, context, reloadStamp = "builtin-$id-$scheme")
        return ThemeBundle(id, label, scheme, json, theme)
    }

    private fun patchThemeWithFont(
        context: Context,
        baseJson: String,
        fontName: String,
        fontFile: File,
    ): KeytaoImeTheme {
        val root = JSONObject(baseJson)
        val font = root.getJSONObject("font")
        val family = "KeyTaoTest${fontName.replaceFirstChar { it.uppercase() }}"
        font.put("family", family)
        font.put("effectiveFamily", family)
        font.put("effectiveFile", fontFile.absolutePath)
        font.put("effectiveIndex", 0)
        return KeytaoImeTheme.fromJson(root.toString(), context, reloadStamp = "font-$fontName")
    }

    private fun patchThemeCommentBelow(
        context: Context,
        baseJson: String,
        below: Boolean,
        labelSuffix: String = ".",
    ): KeytaoImeTheme {
        val root = JSONObject(baseJson)
        val cb = root.getJSONObject("mobile").getJSONObject("candidateBar")
        cb.put("commentPosition", if (below) "below" else "inline")
        cb.put("showComment", true)
        cb.put("labelSuffix", labelSuffix)
        return KeytaoImeTheme.fromJson(root.toString(), context, reloadStamp = "below-$below-$labelSuffix")
    }

    private fun renderView(
        view: View,
        widthPx: Int,
        heightPx: Int,
        iconTf: Typeface?,
        exactHeight: Boolean = true,
    ): Pair<Bitmap, List<DrawRecord>> {
        val wSpec = View.MeasureSpec.makeMeasureSpec(widthPx, View.MeasureSpec.EXACTLY)
        val hSpec = if (exactHeight) {
            View.MeasureSpec.makeMeasureSpec(heightPx, View.MeasureSpec.EXACTLY)
        } else {
            View.MeasureSpec.makeMeasureSpec(heightPx, View.MeasureSpec.AT_MOST)
        }
        view.measure(wSpec, hSpec)
        val finalW = view.measuredWidth.coerceAtLeast(1)
        val finalH = view.measuredHeight.coerceAtLeast(1)
        view.layout(0, 0, finalW, finalH)
        val bitmap = Bitmap.createBitmap(finalW, finalH, Bitmap.Config.ARGB_8888)
        val canvas = MeasuringCanvas(bitmap, iconTf, finalH.toFloat())
        view.draw(canvas)
        return bitmap to canvas.records
    }

    private fun sampleCandidateState(withComments: Boolean = true): KeytaoImeState {
        val items = listOf(
            KeytaoCandidate(0, "国永gypÉ", if (withComments) "g·pÉ" else null),
            KeytaoCandidate(1, "键道输入", if (withComments) "jd" else null),
            KeytaoCandidate(2, "远山青黛", if (withComments) "ys" else null),
            KeytaoCandidate(3, "Testing", if (withComments) "gyp" else null),
            KeytaoCandidate(4, "拼音词条", if (withComments) "py" else null),
            KeytaoCandidate(5, "繁简切换", if (withComments) "fj" else null),
        )
        val panelItems = items.mapIndexed { idx, c ->
            KeytaoPanelCandidate(
                index = idx,
                label = "${idx + 1}.",
                text = c.text,
                comment = c.comment,
                selected = idx == 0,
            )
        }
        return KeytaoImeState(
            preedit = "guo'yong·gypÉ",
            cursor = 8,
            candidates = items,
            highlightedCandidateIndex = 0,
            pageSize = items.size,
            page = 0,
            isLastPage = false,
            schemaId = "keytao",
            schemaName = "键道6",
            candidatePanel = KeytaoPanelModel(
                preedit = "guo'yong·gypÉ",
                candidates = panelItems,
                navigation = KeytaoPanelNavigation(canGoPrevious = false, canGoNext = true),
            ),
        )
    }

    private fun sampleCloudState(): KeytaoImeState {
        val cloud = listOf(
            KeytaoCandidate(0, "国永gypÉ", replace = "原词"),
            KeytaoCandidate(1, "云端联想", null),
            KeytaoCandidate(2, "Typing Ég", null),
            KeytaoCandidate(3, "简体中文", null),
        )
        return KeytaoImeState(
            candidates = cloud,
            highlightedCandidateIndex = 0,
            prediction = true,
            cloudFocused = true,
        )
    }

    private fun sampleRimeOptions(): KeytaoRimeOptionsState {
        val schemas = listOf(
            KeytaoRimeSchema("keytao", "键道6"),
            KeytaoRimeSchema("wanxiang", "万象拼音·基础版"),
        )
        val switches = listOf(
            KeytaoRimeSchemaSwitch(
                name = null,
                options = listOf("s2s", "s2t", "s2hk"),
                states = listOf("简体", "繁體", "香港"),
                reset = 0,
                title = "简繁",
                toggle = false,
            ),
            KeytaoRimeSchemaSwitch(
                name = null,
                options = listOf("hint_off", "hint_code", "hint_pinyin", "hint_all"),
                states = listOf("关闭", "编码", "拼音", "全部显示"),
                reset = 1,
                title = "辅助提示",
                toggle = false,
            ),
            KeytaoRimeSchemaSwitch(
                name = "full_shape",
                options = emptyList(),
                states = listOf("半角", "全角"),
                reset = 0,
                title = "全角标点",
                toggle = true,
            ),
            KeytaoRimeSchemaSwitch(
                name = "emoji",
                options = emptyList(),
                states = listOf("关", "开"),
                reset = 1,
                title = "表情候选",
                toggle = true,
            ),
        )
        val keyboards = listOf(
            KeytaoKeyboardOption("keytao.qwerty26", "标准 26 键", current = false, recommended = false),
            KeytaoKeyboardOption(
                id = "keytao.keytao26",
                name = "键道6",
                current = true,
                recommended = true,
                variants = listOf(
                    KeytaoKeyboardVariantOption("keytao.keytao26#main", "26 键", current = false, recommended = true),
                    KeytaoKeyboardVariantOption("keytao.keytao26#semicolon", "分号键盘", current = true, recommended = true),
                ),
                lastVariantId = "semicolon",
            ),
            KeytaoKeyboardOption("keytao.bopomofo", "注音", current = false, recommended = false),
            KeytaoKeyboardOption("keytao.stroke", "笔画", current = false, recommended = false),
            KeytaoKeyboardOption(
                id = "keytao.japanese",
                name = "日语",
                current = false,
                recommended = false,
                variants = listOf(
                    KeytaoKeyboardVariantOption("keytao.japanese#main", "12 键", current = false, recommended = false),
                    KeytaoKeyboardVariantOption("keytao.japanese#romaji", "26 键", current = false, recommended = false),
                ),
                lastVariantId = "main",
            ),
        )
        return KeytaoRimeOptionsState(
            schemas = schemas,
            currentSchema = schemas[0],
            englishSchemaId = null,
            switches = switches,
            options = mapOf("s2s" to true, "hint_code" to true, "full_shape" to false, "emoji" to true),
            keyboards = keyboards,
        )
    }

    private fun sampleClipboard(): List<ClipboardEntry> = listOf(
        ClipboardEntry("k1", text = "国永 gyp É 剪贴板测试条目一"),
        ClipboardEntry("k2", text = "KeyTao Android keyboard test"),
        ClipboardEntry("m1", text = "screenshot_gypÉ.png", mime = "image/png"),
    )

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

    private fun invokePrivateMethod(target: Any, name: String, vararg args: Any?): Any? {
        var cls: Class<*>? = target.javaClass
        while (cls != null) {
            val match = cls.declaredMethods.firstOrNull { it.name == name && it.parameterTypes.size == args.size }
            if (match != null) {
                match.isAccessible = true
                return match.invoke(target, *args)
            }
            cls = cls.superclass
        }
        error("Method $name(${args.size}) not found on ${target.javaClass.name}")
    }

    private fun openKeyboardPanel(view: KeytaoKeyboardView, panel: KeyboardPanel) {
        val navField = KeytaoKeyboardView::class.java.getDeclaredField("navigation").apply { isAccessible = true }
        val nav = navField.get(view) as KeyboardNavigationState
        nav.navigate(panel = panel)
        setPrivateField(view, "interactiveRectsDirty", true)
    }

    private fun checkTextViewsInTree(
        root: View,
        surface: String,
        variant: String,
        iconTf: Typeface?,
        failures: MutableList<Failure>,
        baselines: MutableList<BaselineSample>,
        allowWrapContent: Boolean = false,
    ) {
        val stack = ArrayDeque<Pair<View, Float>>()
        stack.add(root to 0f)
        val bounds = Rect()
        val hanBounds = Rect()
        val fullBounds = Rect()
        var idx = 0
        while (stack.isNotEmpty()) {
            val (v, offsetY) = stack.removeFirst()
            if (v.visibility != View.VISIBLE) continue
            if (v is TextView) {
                val txt = v.text?.toString().orEmpty().trim()
                if (txt.isNotEmpty()) {
                    val isIcon = (iconTf != null && v.typeface === iconTf) ||
                        KeytaoTablerIcons.isPrivateUseGlyph(txt)
                    val layout = v.layout
                    if (layout != null && layout.lineCount > 0) {
                        val lineCount = min(layout.lineCount, v.maxLines.takeIf { it > 0 } ?: layout.lineCount)
                        val contentH = (v.height - v.compoundPaddingTop - v.compoundPaddingBottom).coerceAtLeast(1)
                        val visibleLayoutH = if (lineCount < layout.lineCount) {
                            layout.getLineBottom(lineCount - 1) - layout.getLineTop(0)
                        } else {
                            layout.height
                        }
                        val gravityV = v.gravity and android.view.Gravity.VERTICAL_GRAVITY_MASK
                        val vOffset = when (gravityV) {
                            android.view.Gravity.CENTER_VERTICAL -> ((contentH - visibleLayoutH) * 0.5f).coerceAtLeast(0f)
                            android.view.Gravity.BOTTOM -> (contentH - visibleLayoutH).toFloat().coerceAtLeast(0f)
                            else -> 0f
                        }
                        val firstBaseline = v.compoundPaddingTop + vOffset + layout.getLineBaseline(0)
                        val lastBaseline = v.compoundPaddingTop + vOffset + layout.getLineBaseline(lineCount - 1)
                        val paint = v.paint
                        paint.getTextBounds(txt, 0, txt.length, bounds)
                        paint.getTextBounds("国", 0, 1, hanBounds)
                        paint.getTextBounds("国永HgypÉ", 0, 7, fullBounds)

                        val boxTop = 0f
                        val boxBottom = v.height.toFloat()
                        val inkTop = firstBaseline + min(bounds.top, fullBounds.top)
                        val inkBottom = lastBaseline + max(bounds.bottom, fullBounds.bottom)
                        val cutTop = max(0f, boxTop - inkTop)
                        val cutBottom = max(0f, inkBottom - boxBottom)

                        val hanCenterY = firstBaseline + (hanBounds.top + hanBounds.bottom) * 0.5f
                        val boxCenterY = (v.paddingTop + (v.height - v.paddingBottom)) * 0.5f
                        val centerPct = if (lineCount == 1 && !allowWrapContent && !isIcon && paint.textSize > 0f) {
                            abs(hanCenterY - boxCenterY) / paint.textSize * 100f
                        } else {
                            0f
                        }
                        val passed = if (isIcon) true else (cutTop <= 0.5f && cutBottom <= 0.5f && centerPct <= 6.0f)
                        baselines.add(
                            BaselineSample(
                                key = "$surface|$variant|tv#$idx|$txt",
                                baselineY = offsetY + firstBaseline,
                                textSize = paint.textSize,
                                isIcon = isIcon,
                                passed = passed,
                            ),
                        )
                        if (!isIcon && !passed) {
                            failures.add(
                                Failure(
                                    surface = "$surface/TextView",
                                    variant = variant,
                                    sample = txt.take(16),
                                    cutTopPx = cutTop,
                                    cutBottomPx = cutBottom,
                                    centerOffsetPct = centerPct,
                                    detail = "h=${v.height} ts=${"%.1f".format(paint.textSize)} base=${"%.1f".format(firstBaseline)} ink=[${"%.1f".format(inkTop)},${"%.1f".format(inkBottom)}]",
                                ),
                            )
                        }
                        idx++
                    }
                }
            } else if (v is ViewGroup) {
                for (i in 0 until v.childCount) {
                    val child = v.getChildAt(i)
                    stack.add(child to (offsetY + child.top))
                }
            }
        }
    }

    private fun checkCanvasRecords(
        records: List<DrawRecord>,
        surface: String,
        variant: String,
        boxHeightForCentered: (DrawRecord) -> Pair<Float, Float>?,
        failures: MutableList<Failure>,
        baselines: MutableList<BaselineSample>,
        checkCenter: Boolean = true,
        skipOffscreenScroll: Boolean = false,
    ) {
        records.forEachIndexed { i, r ->
            if (skipOffscreenScroll && (r.actualInkTop >= r.clipBottom - 1f || r.actualInkBottom <= r.clipTop + 1f)) {
                return@forEachIndexed
            }
            val box = boxHeightForCentered(r) ?: (r.clipTop to r.clipBottom)
            val boxTop = box.first
            val boxBottom = box.second
            val cutTop = max(0f, boxTop - min(r.actualInkTop, r.fullInkTop))
            val cutBottom = max(0f, max(r.actualInkBottom, r.fullInkBottom) - boxBottom)
            val boxCenter = (boxTop + boxBottom) * 0.5f
            val centerPct = if (checkCenter && !r.isIcon && r.textSize > 0f) {
                abs(r.hanCenterY - boxCenter) / r.textSize * 100f
            } else {
                0f
            }
            val passed = if (r.isIcon) true else (cutTop <= 0.5f && cutBottom <= 0.5f && centerPct <= 6.0f)
            baselines.add(
                BaselineSample(
                    key = "$surface|$variant|c#$i|${r.text.take(12)}",
                    baselineY = r.baselineY,
                    textSize = r.textSize,
                    isIcon = r.isIcon,
                    passed = passed,
                ),
            )
            if (!r.isIcon && !passed) {
                failures.add(
                    Failure(
                        surface = surface,
                        variant = variant,
                        sample = r.text.take(16),
                        cutTopPx = cutTop,
                        cutBottomPx = cutBottom,
                        centerOffsetPct = centerPct,
                        detail = "box=[${"%.1f".format(boxTop)},${"%.1f".format(boxBottom)}] ts=${"%.1f".format(r.textSize)} base=${"%.1f".format(r.baselineY)} full=[${"%.1f".format(r.fullInkTop)},${"%.1f".format(r.fullInkBottom)}]",
                    ),
                )
            }
        }
    }

    private fun composeContactSheet(
        title: String,
        tiles: List<Pair<String, Bitmap>>,
        columns: Int,
        outFile: File,
        tileScale: Float = 1f,
    ) {
        if (tiles.isEmpty()) return
        val scaledTiles = if (tileScale < 0.99f) {
            tiles.map { (label, bmp) ->
                val sw = (bmp.width * tileScale).roundToInt().coerceAtLeast(1)
                val sh = (bmp.height * tileScale).roundToInt().coerceAtLeast(1)
                label to Bitmap.createScaledBitmap(bmp, sw, sh, true)
            }
        } else {
            tiles
        }
        val pad = 16
        val labelH = 34
        val titleH = 48
        val colWidths = IntArray(columns)
        val rows = ceil(scaledTiles.size / columns.toDouble()).toInt()
        val rowHeights = IntArray(rows)
        scaledTiles.forEachIndexed { idx, (_, bmp) ->
            val c = idx % columns
            val r = idx / columns
            colWidths[c] = max(colWidths[c], bmp.width)
            rowHeights[r] = max(rowHeights[r], bmp.height + labelH)
        }
        val totalW = pad + colWidths.sum() + pad * columns
        val totalH = titleH + pad + rowHeights.sum() + pad * rows
        val sheet = Bitmap.createBitmap(totalW.coerceAtLeast(1), totalH.coerceAtLeast(1), Bitmap.Config.ARGB_8888)
        val canvas = Canvas(sheet)
        canvas.drawColor(Color.rgb(242, 244, 248))

        val titlePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.rgb(24, 30, 42)
            textSize = 26f
            typeface = Typeface.DEFAULT_BOLD
        }
        canvas.drawText(title, pad.toFloat(), 34f, titlePaint)

        val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.rgb(40, 48, 62)
            textSize = 20f
            typeface = Typeface.DEFAULT_BOLD
        }
        val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 2f
            color = Color.argb(70, 0, 0, 0)
        }

        var y = titleH + pad
        for (r in 0 until rows) {
            var x = pad
            for (c in 0 until columns) {
                val idx = r * columns + c
                if (idx < scaledTiles.size) {
                    val (label, bmp) = scaledTiles[idx]
                    canvas.drawText(label, x.toFloat(), (y + 24).toFloat(), labelPaint)
                    val top = y + labelH
                    canvas.drawBitmap(bmp, x.toFloat(), top.toFloat(), null)
                    canvas.drawRect(
                        x.toFloat(),
                        top.toFloat(),
                        (x + bmp.width).toFloat(),
                        (top + bmp.height).toFloat(),
                        borderPaint,
                    )
                }
                x += colWidths[c] + pad
            }
            y += rowHeights[r] + pad
        }
        outFile.parentFile?.mkdirs()
        FileOutputStream(outFile).use { sheet.compress(Bitmap.CompressFormat.PNG, 90, it) }
        sheet.recycle()
        if (tileScale < 0.99f) {
            scaledTiles.forEach { it.second.recycle() }
        }
    }

    private fun stackVertically(bitmaps: List<Bitmap>, gap: Int = 8): Bitmap {
        val w = bitmaps.maxOf { it.width }.coerceAtLeast(1)
        val h = bitmaps.sumOf { it.height } + gap * (bitmaps.size - 1).coerceAtLeast(0)
        val out = Bitmap.createBitmap(w, h.coerceAtLeast(1), Bitmap.Config.ARGB_8888)
        val c = Canvas(out)
        c.drawColor(Color.rgb(228, 232, 238))
        var y = 0
        for (b in bitmaps) {
            c.drawBitmap(b, 0f, y.toFloat(), null)
            y += b.height + gap
        }
        return out
    }

    @Test
    fun auditAllSurfacesThemesFontsScalesAndHeights() {
        var thrown: Throwable? = null
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            try {
                runAuditOnMain()
            } catch (t: Throwable) {
                thrown = t
            }
        }
        thrown?.let { throw it }
    }

    private fun runAuditOnMain() {
        val args = InstrumentationRegistry.getArguments()
        val phase = args.getString("phase") ?: "before"
        val baseContext = InstrumentationRegistry.getInstrumentation().targetContext
        val outDir = File(baseContext.getExternalFilesDir("any-font") ?: baseContext.cacheDir, "out").apply {
            mkdirs()
        }
        val fontDir = File(
            args.getString("fontDir")
                ?: File(baseContext.getExternalFilesDir("any-font") ?: baseContext.cacheDir, "fonts").absolutePath,
        )
        val iconTf = KeytaoTablerIcons.typeface(baseContext)
        val density = baseContext.resources.displayMetrics.density
        val portraitWidthPx = (412f * density).roundToInt()
        val landscapeWidthPx = (915f * density).roundToInt()
        val tempThemeFile = File(baseContext.cacheDir, "any-font-theme-resolve.yaml")

        // 1. Resolve all 13 built-in themes (light + dark).
        assertTrue("KeytaoNativeBridge must be loaded to resolve all 13 built-in themes", KeytaoNativeBridge.loaded)
        tempThemeFile.parentFile?.mkdirs()
        val sampleSystemPalette = """{"accent1_0":"#FFFFFF","accent1_100":"#D8E2FF","accent1_200":"#B0C6FF","accent1_300":"#86A8FF","accent1_600":"#335CA8","accent1_700":"#14448E","accent1_800":"#002D6F","accent2_100":"#DCE2F9","accent2_700":"#3E4759","neutral1_10":"#FEFBFF","neutral1_50":"#F2F0F4","neutral1_100":"#E3E2E6","neutral1_700":"#46464F","neutral1_800":"#2F3036","neutral1_900":"#1B1B1F","neutral2_200":"#C5C6D0","neutral2_700":"#44464F"}"""
        KeytaoNativeBridge.syncSystemPalette(tempThemeFile.absolutePath, sampleSystemPalette)
        val builtInLight = builtInThemes.map { (id, label) ->
            resolveBuiltInTheme(baseContext, tempThemeFile, id, label, "light")
        }
        val builtInDark = builtInThemes.map { (id, label) ->
            resolveBuiltInTheme(baseContext, tempThemeFile, id, label, "dark")
        }
        val distinctCount = builtInLight.map { it.json }.distinct().size
        assertTrue(
            "All 13 built-in themes must resolve distinctly (got $distinctCount)",
            distinctCount == 13,
        )
        val flowBaseJson = builtInLight.first { it.id == "keytao.flow" }.json

        // 2. Load the 6 extreme-metric test fonts.
        val testFonts = testFontFiles.mapNotNull { (name, fileName) ->
            val file = File(fontDir, fileName)
            if (!file.isFile) return@mapNotNull null
            name to patchThemeWithFont(baseContext, flowBaseJson, name, file)
        }
        assertTrue(
            "Expected 6 test fonts in ${fontDir.absolutePath}, found ${testFonts.map { it.first }}",
            testFonts.size == 6,
        )

        val failures = mutableListOf<Failure>()
        val baselines = mutableListOf<BaselineSample>()
        val baseConfig = KeytaoAndroidImeConfig.load(baseContext)
        val defaultRootJson = JSONObject(
            baseContext.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() },
        )
        val tempKeyboardFile = File(baseContext.cacheDir, "any-font-keyboard-resolve.yaml")
        val newKeyboardLayouts = listOf(
            "keytao.bopomofo" to "注音",
            "keytao.stroke" to "笔画",
            "keytao.japanese#main" to "日语 12 键",
            "keytao.japanese#romaji" to "日语 26 键",
        ).map { (refId, label) ->
            assertTrue("Failed to apply built-in keyboard $refId", KeytaoNativeBridge.applyKeyboard(tempKeyboardFile.absolutePath, refId))
            val resolvedJson = KeytaoNativeBridge.resolveKeyboardJson(null, tempKeyboardFile.absolutePath)
            assertTrue("Failed to resolve built-in keyboard $refId", !resolvedJson.isNullOrBlank())
            Triple(refId, label, KeytaoAndroidImeConfig.parseSources(JSONObject(resolvedJson!!), null, defaultRootJson))
        }
        tempKeyboardFile.delete()

        // Helper to measure & render the full keyboard + floating code + key bubble + PressFx
        fun renderKeyboardScene(
            ctx: Context,
            theme: KeytaoImeTheme,
            cfg: KeytaoAndroidImeConfig,
            widthPx: Int,
            variant: String,
            commentBelow: Boolean = false,
            withFloatingCode: Boolean = true,
            withBubble: Boolean = true,
            recordMetrics: Boolean = true,
        ): Bitmap {
            val d = ctx.resources.displayMetrics.density
            val kbH = ((cfg.effectiveKeyboardHeightDp + cfg.candidateBarHeightDp) * d).roundToInt()
            val view = KeytaoKeyboardView(ctx)
            view.updateTheme(theme)
            view.updateConfig(cfg)
            view.updateState(sampleCandidateState(withComments = true))
            val (kbBmp, kbRecords) = renderView(view, widthPx, kbH, iconTf)
            if (recordMetrics) {
                val barH = cfg.candidateBarHeightDp * d
                val barRecords = kbRecords.filter { it.baselineY < barH }
                val keyRecords = kbRecords.filter { it.baselineY >= barH }
                // Candidate bar records: check within candidate bar [0, barH]
                checkCanvasRecords(
                    barRecords,
                    surface = if (commentBelow) "candidate_bar_below" else "candidate_bar_inline",
                    variant = variant,
                    boxHeightForCentered = { r ->
                        if (r.clipBottom - r.clipTop > 1f && r.clipBottom <= barH + 1f) {
                            r.clipTop to r.clipBottom
                        } else {
                            0f to barH
                        }
                    },
                    failures = failures,
                    baselines = baselines,
                    checkCenter = !commentBelow,
                )
                // Per-key bounding boxes read directly from KeytaoKeyboardView.getKeyRects()!
                val rawKeyItems = invokePrivateMethod(view, "getKeyRects") as List<*>
                val rawKeyRects = rawKeyItems.mapNotNull { item ->
                    if (item == null) null else {
                        val rf = item.javaClass.getDeclaredField("rect").apply { isAccessible = true }
                        rf.get(item) as? RectF
                    }
                }
                checkCanvasRecords(
                    keyRecords,
                    surface = "keyboard_keys",
                    variant = variant,
                    boxHeightForCentered = { r ->
                        val hit = rawKeyRects.firstOrNull { rect ->
                            r.x >= rect.left - 2f && r.x <= rect.right + 2f &&
                                r.baselineY >= rect.top - 4f && r.baselineY <= rect.bottom + 4f
                        }
                        if (hit != null) hit.top to hit.bottom else barH to kbH.toFloat()
                    },
                    failures = failures,
                    baselines = baselines,
                    checkCenter = false,
                )
                // Also explicitly check centered main key labels (single-letter & space bar) for <= 6% center error!
                val mainKeyRecs = keyRecords.filter { r ->
                    !r.isIcon && (r.text == "键道6" || r.text == "空格" || r.text == "a" || r.text == "g" || r.text == "中" || r.text == "符")
                }
                checkCanvasRecords(
                    mainKeyRecs,
                    surface = "keyboard_key_center",
                    variant = variant,
                    boxHeightForCentered = { r ->
                        val hit = rawKeyRects.firstOrNull { rect ->
                            r.x >= rect.left - 2f && r.x <= rect.right + 2f &&
                                r.baselineY >= rect.top - 4f && r.baselineY <= rect.bottom + 4f
                        }
                        hit?.let { it.top to it.bottom }
                    },
                    failures = failures,
                    baselines = baselines,
                    checkCenter = true,
                )
            }

            // Key bubble check via drawKeyPreview on a real key!
            if (withBubble && recordMetrics) {
                val rawKeyRects = invokePrivateMethod(view, "getKeyRects") as List<*>
                val sampleKey = rawKeyRects.getOrNull(5)
                if (sampleKey != null) {
                    val bubbleBmp = Bitmap.createBitmap(widthPx, kbH, Bitmap.Config.ARGB_8888)
                    val bubbleCanvas = MeasuringCanvas(bubbleBmp, iconTf, kbH.toFloat())
                    runCatching {
                        invokePrivateMethod(view, "drawKeyPreview", bubbleCanvas, sampleKey, "国", KeyCommand.input("国"))
                    }
                    // Verify bubble text is centered within bubble height
                    val look = theme.bubble
                    val keyRectF = sampleKey.javaClass.getDeclaredField("rect").apply { isAccessible = true }.get(sampleKey) as RectF
                    val bHeight = look?.height?.takeIf { it > 0f }?.let { it * d }
                        ?: (keyRectF.height() * 1.12f).coerceIn(48f * d, 64f * d)
                    val margin = 4f * d
                    val keyTop = keyRectF.top + theme.keyInsetYDp * d
                    val bTop = (keyTop - bHeight - ((look?.gap ?: -6f) * d)).coerceAtLeast(margin)
                    checkCanvasRecords(
                        bubbleCanvas.records,
                        surface = "key_bubble",
                        variant = variant,
                        boxHeightForCentered = { bTop to (bTop + bHeight) },
                        failures = failures,
                        baselines = baselines,
                        checkCenter = true,
                    )
                    bubbleBmp.recycle()
                }
            }

            if (!withFloatingCode) return kbBmp

            val codeView = KeytaoFloatingCodeView(ctx)
            codeView.updateTheme(theme)
            codeView.updateCode("guo'yong·gypÉ", 8)
            val codeH = (KeytaoFloatingCodeView.HEIGHT_DP * d).roundToInt()
            val (codeBmp, codeRecs) = renderView(codeView, widthPx, codeH, iconTf, exactHeight = true)
            if (recordMetrics) {
                checkCanvasRecords(
                    codeRecs,
                    surface = "floating_code",
                    variant = variant,
                    boxHeightForCentered = { 0f to codeH.toFloat() },
                    failures = failures,
                    baselines = baselines,
                    checkCenter = true,
                )
            }
            val combined = stackVertically(listOf(codeBmp, kbBmp), gap = 2)
            codeBmp.recycle()
            kbBmp.recycle()
            return combined
        }

        // Helper to measure & render AI bar + AI live bar + AI panel
        fun renderAiScene(
            ctx: Context,
            theme: KeytaoImeTheme,
            widthPx: Int,
            variant: String,
            recordMetrics: Boolean = true,
        ): Bitmap {
            val d = ctx.resources.displayMetrics.density
            // 1. AI Cloud Bar
            val cloudBar = KeytaoCloudBar(ctx)
            cloudBar.updateTheme(theme)
            cloudBar.updateState(sampleCloudState())
            cloudBar.animate().cancel()
            cloudBar.alpha = 1f
            cloudBar.translationY = 0f
            val barH = (36f * d).roundToInt()
            val (barBmp, _) = renderView(cloudBar, widthPx - (18f * d).roundToInt(), barH, iconTf)
            if (recordMetrics) {
                checkTextViewsInTree(cloudBar, "ai_cloud_bar", variant, iconTf, failures, baselines)
            }

            // 2. AI Panel (full panel with source + result + actions)
            val exec = Executors.newSingleThreadExecutor()
            val panel = KeytaoAiPanel(
                context = ctx,
                executor = exec,
                capture = { null },
                write = { _, _, _ -> false },
                onModeChanged = {},
                openSubscription = {},
                close = {},
            )
            panel.updateTheme(theme)
            setPrivateField(panel, "source", AiSource("国永 gyp É 原文测试句子。", false, "", "", 0, 0))
            setPrivateField(panel, "result", "润色后的句子：国永 gyp É 测试结果，验证多行排版与基线居中。")
            setPrivateField(panel, "detected", "zh")
            setPrivateField(panel, "translate", false)
            invokePrivateMethod(panel, "render")
            val panelH = (260f * d).roundToInt()
            val (panelBmp, _) = renderView(panel, widthPx, panelH, iconTf)
            if (recordMetrics) {
                checkTextViewsInTree(panel, "ai_panel", variant, iconTf, failures, baselines, allowWrapContent = true)
            }

            // 3. AI Live Bar
            setPrivateField(panel, "live", true)
            setPrivateField(panel, "translate", true)
            setPrivateField(panel, "result", "Live translate: 国永 gyp É")
            invokePrivateMethod(panel, "render")
            val liveH = (40f * d).roundToInt()
            val (liveBmp, _) = renderView(panel, widthPx, liveH, iconTf)
            if (recordMetrics) {
                checkTextViewsInTree(panel, "ai_live_bar", variant, iconTf, failures, baselines)
            }
            exec.shutdownNow()

            val combined = stackVertically(listOf(barBmp, liveBmp, panelBmp), gap = 6)
            barBmp.recycle()
            liveBmp.recycle()
            panelBmp.recycle()
            return combined
        }

        // Helper to measure & render Panels (Rime switches, Clipboard, Emoji/Symbols, Search, Expanded, QuickAdd)
        fun renderPanelsScene(
            ctx: Context,
            theme: KeytaoImeTheme,
            cfg: KeytaoAndroidImeConfig,
            widthPx: Int,
            variant: String,
            recordMetrics: Boolean = true,
        ): Bitmap {
            val d = ctx.resources.displayMetrics.density
            val totalH = ((cfg.effectiveKeyboardHeightDp + cfg.candidateBarHeightDp) * d).roundToInt()

            // A. Rime switch panel
            val rimeView = KeytaoKeyboardView(ctx)
            rimeView.updateTheme(theme)
            rimeView.updateConfig(cfg)
            rimeView.updateRimeOptions(sampleRimeOptions())
            openKeyboardPanel(rimeView, KeyboardPanel.RIME)
            val (rimeBmp, rimeRecs) = renderView(rimeView, widthPx, totalH, iconTf)
            if (recordMetrics) {
                checkCanvasRecords(rimeRecs, "rime_panel", variant, { null }, failures, baselines, checkCenter = false, skipOffscreenScroll = true)
            }

            // B. Clipboard panel
            val clipView = KeytaoKeyboardView(ctx)
            clipView.updateTheme(theme)
            clipView.updateConfig(cfg)
            openKeyboardPanel(clipView, KeyboardPanel.CLIPBOARD)
            clipView.refreshClipboardItems(sampleClipboard())
            val (clipBmp, clipRecs) = renderView(clipView, widthPx, totalH, iconTf)
            if (recordMetrics) {
                checkCanvasRecords(clipRecs, "clipboard_panel", variant, { null }, failures, baselines, checkCenter = false, skipOffscreenScroll = true)
            }

            // C. Unified Search + Emoji/Symbol results
            val searchView = KeytaoKeyboardView(ctx)
            searchView.updateTheme(theme)
            searchView.updateConfig(cfg)
            searchView.updateUnifiedSearch("guo·gypÉ", false)
            val (searchBmp, searchRecs) = renderView(searchView, widthPx, totalH, iconTf)
            if (recordMetrics) {
                checkCanvasRecords(searchRecs, "unified_search", variant, { null }, failures, baselines, checkCenter = false, skipOffscreenScroll = true)
            }

            // D. Symbol page
            val symView = KeytaoKeyboardView(ctx)
            symView.updateTheme(theme)
            symView.updateConfig(cfg)
            symView.setKeyboardLayer("symbols", reset = false)
            setPrivateField(symView, "contentTransitionStartMs", 0L)
            val (symBmp, symRecs) = renderView(symView, widthPx, totalH, iconTf)
            if (recordMetrics) {
                val symKeyRects = (invokePrivateMethod(symView, "getKeyRects") as List<*>).mapNotNull { item ->
                    if (item == null) null else {
                        val rf = item.javaClass.getDeclaredField("rect").apply { isAccessible = true }
                        rf.get(item) as? RectF
                    }
                }
                checkCanvasRecords(
                    symRecs,
                    "symbol_page",
                    variant,
                    boxHeightForCentered = { r ->
                        val hit = symKeyRects.firstOrNull { rect ->
                            r.x >= rect.left - 2f && r.x <= rect.right + 2f &&
                                r.baselineY >= rect.top - 4f && r.baselineY <= rect.bottom + 4f
                        }
                        hit?.let { it.top to it.bottom }
                    },
                    failures,
                    baselines,
                    checkCenter = false,
                    skipOffscreenScroll = true,
                )
            }

            // E. Settings panel (includes slider, toggle, segmented control, footer chip)
            val settingsView = KeytaoKeyboardView(ctx)
            settingsView.updateTheme(theme)
            settingsView.updateConfig(cfg)
            openKeyboardPanel(settingsView, KeyboardPanel.SETTINGS)
            val (settingsBmp, settingsRecs) = renderView(settingsView, widthPx, totalH, iconTf)
            if (recordMetrics) {
                checkCanvasRecords(settingsRecs, "settings_panel", variant, { null }, failures, baselines, checkCenter = false, skipOffscreenScroll = true)
            }

            val combined = stackVertically(listOf(rimeBmp, clipBmp, searchBmp, symBmp, settingsBmp), gap = 6)
            rimeBmp.recycle()
            clipBmp.recycle()
            searchBmp.recycle()
            symBmp.recycle()
            settingsBmp.recycle()
            return combined
        }

        // === Sheet 1 & 2 & 3: All 13 built-in themes (light) ===
        val kb13Tiles = mutableListOf<Pair<String, Bitmap>>()
        val ai13Tiles = mutableListOf<Pair<String, Bitmap>>()
        val panel13Tiles = mutableListOf<Pair<String, Bitmap>>()
        for (bundle in builtInLight) {
            val tag = "${bundle.id}-light"
            kb13Tiles += "${bundle.label} (${bundle.id})" to renderKeyboardScene(baseContext, bundle.theme, baseConfig, portraitWidthPx, tag)
            ai13Tiles += "${bundle.label} (${bundle.id})" to renderAiScene(baseContext, bundle.theme, portraitWidthPx, tag)
            panel13Tiles += "${bundle.label} (${bundle.id})" to renderPanelsScene(baseContext, bundle.theme, baseConfig, portraitWidthPx, tag)
        }
        // Also measure dark variants for all 13 themes!
        for (bundle in builtInDark) {
            val tag = "${bundle.id}-dark"
            renderKeyboardScene(baseContext, bundle.theme, baseConfig, portraitWidthPx, tag).recycle()
            renderAiScene(baseContext, bundle.theme, portraitWidthPx, tag).recycle()
        }

        composeContactSheet("Android Keyboard — 13 Built-in Themes ($phase)", kb13Tiles, 4, File(outDir, "keyboard-13-themes-$phase.png"))
        kb13Tiles.forEach { it.second.recycle() }
        composeContactSheet("Android AI Bar & Panel — 13 Built-in Themes ($phase)", ai13Tiles, 4, File(outDir, "aibar-13-themes-$phase.png"))
        ai13Tiles.forEach { it.second.recycle() }
        composeContactSheet("Android Panels — 13 Built-in Themes ($phase)", panel13Tiles, 4, File(outDir, "panels-13-themes-$phase.png"), tileScale = 0.5f)
        panel13Tiles.forEach { it.second.recycle() }

        // === Sheet 4 & 5 & 6: All 6 test fonts (tall, flat, high, low, gap, latin) ===
        val kbFontTiles = mutableListOf<Pair<String, Bitmap>>()
        val aiFontTiles = mutableListOf<Pair<String, Bitmap>>()
        val panelFontTiles = mutableListOf<Pair<String, Bitmap>>()
        for ((fontName, fontTheme) in testFonts) {
            val tag = "font-$fontName"
            kbFontTiles += "font=$fontName (1.0x)" to renderKeyboardScene(baseContext, fontTheme, baseConfig, portraitWidthPx, tag)
            aiFontTiles += "font=$fontName (1.0x)" to renderAiScene(baseContext, fontTheme, portraitWidthPx, tag)
            panelFontTiles += "font=$fontName (1.0x)" to renderPanelsScene(baseContext, fontTheme, baseConfig, portraitWidthPx, tag)

            // Also test comment-below stacked candidate bar + font scales 0.85 / 1.5 + system scale 2.0!
            val belowTheme = patchThemeCommentBelow(
                baseContext,
                JSONObject(flowBaseJson).apply {
                    getJSONObject("font").put("effectiveFamily", "KeyTaoTest${fontName.replaceFirstChar { it.uppercase() }}")
                    getJSONObject("font").put("effectiveFile", File(fontDir, "$fontName.ttf").absolutePath)
                    getJSONObject("font").put("effectiveIndex", 0)
                }.toString(),
                below = true,
            )
            for (cScale in listOf(0.85f, 1.0f, 1.5f)) {
                val cfgScaled = baseConfig.copy(candidateFontScale = cScale)
                renderKeyboardScene(baseContext, belowTheme, cfgScaled, portraitWidthPx, "$tag-below-cs$cScale", commentBelow = true).recycle()
            }
            val sys2Ctx = scaledContext(baseContext, 2.0f)
            renderKeyboardScene(sys2Ctx, fontTheme, baseConfig, portraitWidthPx, "$tag-sys2.0").recycle()
            renderAiScene(sys2Ctx, fontTheme, portraitWidthPx, "$tag-sys2.0").recycle()
        }

        composeContactSheet("Android Keyboard — 6 Test Fonts ($phase)", kbFontTiles, 3, File(outDir, "keyboard-test-fonts-$phase.png"))
        kbFontTiles.forEach { it.second.recycle() }
        composeContactSheet("Android AI Bar & Panel — 6 Test Fonts ($phase)", aiFontTiles, 3, File(outDir, "aibar-test-fonts-$phase.png"))
        aiFontTiles.forEach { it.second.recycle() }
        composeContactSheet("Android Panels — 6 Test Fonts ($phase)", panelFontTiles, 3, File(outDir, "panels-test-fonts-$phase.png"))
        panelFontTiles.forEach { it.second.recycle() }

        // === Sheet 7: Heights (smallest/default/largest), portrait/landscape, one-handed, floating, hardware strip, sys 2.0 ===
        val heightsTiles = mutableListOf<Pair<String, Bitmap>>()
        val tallTheme = testFonts.first { it.first == "tall" }.second
        val flatTheme = testFonts.first { it.first == "flat" }.second
        val ridgeTheme = builtInLight.first { it.id == "keytao.ridge" }.theme
        val sys2Ctx = scaledContext(baseContext, 2.0f)

        val heightSpecs = listOf(
            Triple("smallest portrait (160dp, tall, sys2.0)", sys2Ctx, baseConfig.copy(keyboardHeightDp = 160, candidateBarHeightDp = 36)),
            Triple("default portrait (238dp, flat, sys2.0)", sys2Ctx, baseConfig.copy(keyboardHeightDp = 238, candidateBarHeightDp = 50)),
            Triple("largest portrait (420dp, ridge, 1.5x)", baseContext, baseConfig.copy(keyboardHeightDp = 420, candidateBarHeightDp = 50, candidateFontScale = 1.5f)),
            Triple("landscape compact (tall, sys2.0)", sys2Ctx, baseConfig.fittedToCompactLandscape(412)),
            Triple("one-handed (0.78x, tall, sys2.0)", sys2Ctx, baseConfig.scaledForOneHanded(0.78f)),
            Triple("floating (0.75x, flat, sys2.0)", sys2Ctx, baseConfig.scaledForFloating(FloatingKeyboardProfile(enabled = true, scale = 0.75f), false)),
        )
        heightSpecs.forEachIndexed { idx, (label, ctx, cfg) ->
            val t = when (idx) {
                0, 3, 4 -> tallTheme
                1, 5 -> flatTheme
                else -> ridgeTheme
            }
            val w = if (idx == 3) landscapeWidthPx else if (idx >= 4) (portraitWidthPx * 0.78f).roundToInt() else portraitWidthPx
            heightsTiles += label to renderKeyboardScene(ctx, t, cfg, w, "height-$idx")
        }
        // Hardware keyboard strip (candidateStripOnly = true)
        val stripView = KeytaoKeyboardView(sys2Ctx).apply {
            candidateStripOnly = true
            updateTheme(tallTheme)
            updateConfig(baseConfig.copy(candidateBarHeightDp = 36))
            updateState(sampleCandidateState(withComments = true))
        }
        val stripH = (36f * density).roundToInt()
        val (stripBmp, stripRecs) = renderView(stripView, portraitWidthPx, stripH, iconTf)
        checkCanvasRecords(stripRecs, "hardware_strip", "tall-sys2.0-36dp", { 0f to stripH.toFloat() }, failures, baselines)
        heightsTiles += "hardware strip (36dp, tall, sys2.0)" to stripBmp

        // Quick-add popup
        val quickAdd = KeytaoQuickAddPopup(
            context = sys2Ctx,
            packageKey = "keytao",
            schemaId = "keytao",
            initialWord = "国永gypÉ",
            initialCode = "gye",
            onRequestPaste = { null },
            onSwitchField = {},
            onSubmit = { _, _ -> },
            onOpenAdvanced = { _, _ -> },
            onDismissed = {},
        )
        val qaContent = invokePrivateMethod(quickAdd, "buildContentView") as View
        invokePrivateMethod(quickAdd, "renderState")
        val (qaBmp, _) = renderView(qaContent, (380f * density).roundToInt(), (260f * density).roundToInt(), iconTf, exactHeight = false)
        checkTextViewsInTree(qaContent, "quick_add_popup", "sys2.0", iconTf, failures, baselines, allowWrapContent = true)
        heightsTiles += "quick-add popup (sys2.0)" to qaBmp

        // Expanded candidates + Toolbar + Backspace preview + Voice bar + PressFx letter burst
        val expandedView = KeytaoKeyboardView(baseContext).apply {
            updateTheme(tallTheme)
            updateConfig(baseConfig)
            updateState(sampleCandidateState(withComments = true))
        }
        openKeyboardPanel(expandedView, KeyboardPanel.EXPANDED_CANDIDATES)
        val totalDefH = ((baseConfig.effectiveKeyboardHeightDp + baseConfig.candidateBarHeightDp) * density).roundToInt()
        val (expBmp, expRecs) = renderView(expandedView, portraitWidthPx, totalDefH, iconTf)
        checkCanvasRecords(expRecs, "expanded_candidates", "font-tall", { null }, failures, baselines, checkCenter = false)
        heightsTiles += "expanded candidates (tall)" to expBmp

        val voiceView = KeytaoKeyboardView(baseContext).apply {
            updateTheme(tallTheme)
            updateConfig(baseConfig)
            updateVoiceInput(
                available = true,
                privacyAllowed = true,
                permanentlyDenied = false,
                voiceState = KeytaoVoiceInput.State.RECORDING,
            )
            voiceBarView?.updateVoiceLevel(6f)
        }
        val (voiceBmp, voiceRecs) = renderView(voiceView, portraitWidthPx, totalDefH, iconTf)
        val voiceBarH = baseConfig.candidateBarHeightDp * density
        checkCanvasRecords(
            voiceRecs.filter { it.baselineY < voiceBarH },
            "voice_bar",
            "font-tall",
            { 0f to voiceBarH },
            failures,
            baselines,
        )
        heightsTiles += "voice bar (tall)" to voiceBmp

        // PressFx letter burst centering check across test fonts
        for ((fontName, fontTheme) in testFonts) {
            val fxHost = KeytaoKeyboardView(baseContext).apply {
                updateTheme(fontTheme)
                updateConfig(baseConfig)
            }
            renderView(fxHost, portraitWidthPx, totalDefH, iconTf).first.recycle()
            val fx = KeytaoPressFx(fxHost)
            val fxBmp = Bitmap.createBitmap(200, 200, Bitmap.Config.ARGB_8888)
            val fxCanvas = MeasuringCanvas(fxBmp, iconTf, 200f)
            val burst = KeytaoPressBursts.Burst().apply {
                overlay = KeytaoPressOverlay.BUBBLE
                originX = 100f
                originY = 100f
                centerX = 100f
                centerY = 100f
                width = 60f
                height = 60f
                radius = 10f
                barHeight = 50f
                color = Color.BLACK
                glyph = "国"
                useIconFont = false
                started = 0L
                duration = 120f
                seed = 0
            }
            val paintField = KeytaoPressFx::class.java.getDeclaredField("fxTextPaint").apply { isAccessible = true }
            val fxTextPaint = paintField.get(fx) as Paint
            fxTextPaint.typeface = fontTheme.typeface
            fxTextPaint.textSize = 18f * density
            invokePrivateMethod(fx, "drawBurstText", fxCanvas, burst, 100f, 100f, 1f)
            checkCanvasRecords(
                fxCanvas.records,
                surface = "press_fx_letter",
                variant = "font-$fontName",
                boxHeightForCentered = { 60f to 140f },
                failures = failures,
                baselines = baselines,
                checkCenter = true,
            )
            fxBmp.recycle()
        }

        composeContactSheet("Android Heights, Modes & System Scale 2.0 ($phase)", heightsTiles, 2, File(outDir, "heights-modes-test-fonts-$phase.png"))
        heightsTiles.forEach { it.second.recycle() }

        // === Sheet 8: New keyboards (注音, 笔画, 日语 12 键, 日语 26 键) across 13 themes (light+dark), 6 test fonts, scales & modes ===
        val newKbTiles = mutableListOf<Pair<String, Bitmap>>()
        val tabletWidthPx = (800f * density).roundToInt()
        for ((refId, kbLabel, kbCfg) in newKeyboardLayouts) {
            for (bundle in builtInLight) {
                val bmp = renderKeyboardScene(
                    baseContext,
                    bundle.theme,
                    kbCfg,
                    portraitWidthPx,
                    "$refId-${bundle.id}-light",
                    withFloatingCode = false,
                    withBubble = false,
                )
                if (bundle.id == "keytao.flow") {
                    newKbTiles += "$kbLabel (flow light)" to bmp
                } else {
                    bmp.recycle()
                }
            }
            for (bundle in builtInDark) {
                val bmp = renderKeyboardScene(
                    baseContext,
                    bundle.theme,
                    kbCfg,
                    portraitWidthPx,
                    "$refId-${bundle.id}-dark",
                    withFloatingCode = false,
                    withBubble = false,
                )
                if (bundle.id == "keytao.flow") {
                    newKbTiles += "$kbLabel (flow dark)" to bmp
                } else {
                    bmp.recycle()
                }
            }
            for ((fontName, fontTheme) in testFonts) {
                renderKeyboardScene(
                    baseContext,
                    fontTheme,
                    kbCfg,
                    portraitWidthPx,
                    "$refId-font-$fontName",
                    withFloatingCode = false,
                    withBubble = false,
                ).recycle()
                renderKeyboardScene(
                    sys2Ctx,
                    fontTheme,
                    kbCfg,
                    portraitWidthPx,
                    "$refId-font-$fontName-sys2.0",
                    withFloatingCode = false,
                    withBubble = false,
                ).recycle()
            }
            // Number row on, compact landscape, one-handed, floating, and tablet width.
            renderKeyboardScene(
                sys2Ctx,
                tallTheme,
                kbCfg.copy(numberRowEnabled = true),
                portraitWidthPx,
                "$refId-numrow-tall-sys2.0",
                withFloatingCode = false,
                withBubble = false,
            ).recycle()
            renderKeyboardScene(
                sys2Ctx,
                tallTheme,
                kbCfg.fittedToCompactLandscape(412),
                landscapeWidthPx,
                "$refId-landscape-tall-sys2.0",
                withFloatingCode = false,
                withBubble = false,
            ).recycle()
            renderKeyboardScene(
                sys2Ctx,
                tallTheme,
                kbCfg.scaledForOneHanded(0.78f),
                (portraitWidthPx * 0.78f).roundToInt(),
                "$refId-onehanded-tall-sys2.0",
                withFloatingCode = false,
                withBubble = false,
            ).recycle()
            renderKeyboardScene(
                sys2Ctx,
                flatTheme,
                kbCfg.scaledForFloating(FloatingKeyboardProfile(enabled = true, scale = 0.75f), false),
                (portraitWidthPx * 0.75f).roundToInt(),
                "$refId-floating-flat-sys2.0",
                withFloatingCode = false,
                withBubble = false,
            ).recycle()
            renderKeyboardScene(
                baseContext,
                ridgeTheme,
                kbCfg.fittedToDefaultHeight(screenHeightDp = 1194, wide = true),
                tabletWidthPx,
                "$refId-tablet-ridge",
                withFloatingCode = false,
                withBubble = false,
            ).recycle()
        }
        composeContactSheet("Android New Keyboards (注音 / 笔画 / 日语) ($phase)", newKbTiles, 2, File(outDir, "new-keyboards-any-font-$phase.png"))
        newKbTiles.forEach { it.second.recycle() }

        // Write failure report & baseline dump
        val failureFile = File(outDir, "failures-$phase.txt")
        failureFile.writeText(
            buildString {
                appendLine("Phase: $phase")
                appendLine("Total measured samples: ${baselines.size}")
                appendLine("Total failures: ${failures.size}")
                appendLine("surface\tvariant\tsample\tcutTopPx\tcutBottomPx\tcenterOffsetPct\tdetail")
                for (f in failures) {
                    appendLine(
                        "${f.surface}\t${f.variant}\t${f.sample}\t" +
                            "${"%.2f".format(f.cutTopPx)}\t${"%.2f".format(f.cutBottomPx)}\t" +
                            "${"%.2f".format(f.centerOffsetPct)}\t${f.detail}",
                    )
                }
            },
        )
        val baselineFile = File(outDir, "baselines-$phase.tsv")
        baselineFile.writeText(
            baselines.joinToString("\n") { b ->
                "${b.key}\t${b.baselineY}\t${b.textSize}\t${b.isIcon}\t${b.passed}"
            },
        )

        // Measure exact legacy-vs-ink baseline delta on all 13 built-in themes (light + dark) at standard sizes.
        val builtInDriftReport = StringBuilder()
        builtInDriftReport.appendLine("theme\tscheme\tsizeSp\tlegacyOffsetPx\tinkOffsetPx\tdeltaPx\thanErrBeforePct\thanErrAfterPct")
        val checkPaint = Paint(Paint.ANTI_ALIAS_FLAG)
        val hanRect = Rect()
        val maxSansDriftErrors = mutableListOf<String>()
        for (bundle in builtInLight + builtInDark) {
            checkPaint.typeface = bundle.theme.typeface
            for (spVal in listOf(12f, 14f, 15f, 20f)) {
                val sz = spVal * density
                checkPaint.textSize = sz
                val legacyOffset = -(checkPaint.ascent() + checkPaint.descent()) * 0.5f
                val inkOffset = KeytaoInkText.centeredBaselineOffset(checkPaint)
                checkPaint.getTextBounds("国", 0, 1, hanRect)
                val hanCenter = (hanRect.top + hanRect.bottom) * 0.5f
                val errBefore = abs(legacyOffset + hanCenter) / sz * 100f
                val errAfter = abs(inkOffset + hanCenter) / sz * 100f
                val delta = abs(inkOffset - legacyOffset)
                builtInDriftReport.appendLine(
                    "${bundle.id}\t${bundle.scheme}\t$spVal\t${"%.2f".format(legacyOffset)}\t${"%.2f".format(inkOffset)}\t" +
                        "${"%.2f".format(delta)}\t${"%.2f".format(errBefore)}\t${"%.2f".format(errAfter)}",
                )
                // Built-in themes whose font metrics were already right must stay within <= 1 px.
                // (keytao.ridge uses Noto Serif CJK whose broken font metrics were off by 6.1%-8.3%.)
                if (bundle.id != "keytao.ridge" && errBefore <= 6.0f && delta > 1.0f) {
                    maxSansDriftErrors += "${bundle.id}-${bundle.scheme}@${spVal}sp: delta=${"%.2f".format(delta)}px (legacy=${"%.2f".format(legacyOffset)}, ink=${"%.2f".format(inkOffset)}, errBefore=${"%.2f".format(errBefore)}%)"
                }
            }
        }
        File(outDir, "builtin-drift-$phase.tsv").writeText(builtInDriftReport.toString())

        if (phase == "after") {
            assertTrue(
                "Expected 0 clipping/centering failures and <=1px built-in drift after fix, found ${failures.size} failures and ${maxSansDriftErrors.size} drifts:\n" +
                    failures.take(15).joinToString("\n") {
                        "${it.surface} [${it.variant}] '${it.sample}' cut=(${it.cutTopPx}, ${it.cutBottomPx}) ctr=${it.centerOffsetPct}% ${it.detail}"
                    } + "\n" + maxSansDriftErrors.take(15).joinToString("\n"),
                failures.isEmpty() && maxSansDriftErrors.isEmpty(),
            )
        }
    }
}
