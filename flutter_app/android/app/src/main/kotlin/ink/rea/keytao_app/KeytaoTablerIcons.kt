package ink.rea.keytao_app

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Typeface
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.TextPaint
import android.text.style.MetricAffectingSpan
import androidx.core.content.res.ResourcesCompat

internal object KeytaoTablerIcons {
    const val X = "\ueb55"
    const val CHEVRON_LEFT = "\uea60"
    const val CHEVRON_RIGHT = "\uea61"
    const val CHEVRON_DOWN = "\uea5f"
    const val CHEVRON_UP = "\uea62"
    const val REFRESH = "\ueb13"
    const val DOWNLOAD = "\uea96"
    const val ARROW_RIGHT = "\uea1f"
    const val WORLD = "\ueb54"
    const val MOOD_SMILE = "\ueaf7"
    const val SEARCH = "\ueb1c"
    const val BACKSPACE = "\uea2d"
    const val BACKSPACE_FILLED = "\uf7dc"
    const val CORNER_DOWN_LEFT = "\uea7c"
    const val ARROW_BIG_UP = "\ueddd"
    const val ARROW_BIG_UP_FILLED = "\uf6cf"
    const val ARROW_BIG_UP_LINES = "\uefef"
    const val ARROW_BIG_UP_LINES_FILLED = "\uf6d1"

    const val FALLBACK_X = "×"
    const val FALLBACK_CHEVRON_LEFT = "‹"
    const val FALLBACK_CHEVRON_RIGHT = "›"
    const val FALLBACK_CHEVRON_DOWN = "▾"
    const val FALLBACK_CHEVRON_UP = "⌃"
    const val FALLBACK_REFRESH = "↻"
    const val FALLBACK_DOWNLOAD = "↓"
    const val FALLBACK_ARROW_RIGHT = "→"
    const val FALLBACK_CAPS_LOCK = "⇪"

    private val enterSignLabels = setOf("↵", "↩", "⏎")
    private val backspaceSignLabels = setOf("⌫")
    private val shiftSignLabels = setOf("⇧", "⇪")
    private val globeSignLabels = setOf("🌐")
    private val emojiSignLabels = setOf("☺")
    private val closeSignLabels = setOf("×")
    private val refreshSignLabels = setOf("↻")
    private val chevronDownSignLabels = setOf("▾", "⌄")
    private val chevronUpSignLabels = setOf("⌃")
    private val arrowRightSignLabels = setOf("→")

    fun isShiftSign(label: String): Boolean = label.trim() in shiftSignLabels

    fun signGlyph(
        cleanedSign: String,
        filled: Boolean = false,
        shiftLocked: Boolean = false,
    ): String? = when (cleanedSign) {
        in backspaceSignLabels -> if (filled) BACKSPACE_FILLED else BACKSPACE
        in enterSignLabels -> CORNER_DOWN_LEFT
        "⇧" -> when {
            shiftLocked -> if (filled) ARROW_BIG_UP_LINES_FILLED else ARROW_BIG_UP_LINES
            else -> if (filled) ARROW_BIG_UP_FILLED else ARROW_BIG_UP
        }
        "⇪" -> if (filled) ARROW_BIG_UP_LINES_FILLED else ARROW_BIG_UP_LINES
        in globeSignLabels -> WORLD
        in emojiSignLabels -> MOOD_SMILE
        in closeSignLabels -> X
        in refreshSignLabels -> REFRESH
        in chevronDownSignLabels -> CHEVRON_DOWN
        in chevronUpSignLabels -> CHEVRON_UP
        in arrowRightSignLabels -> ARROW_RIGHT
        else -> null
    }

    @Volatile
    private var cachedTypeface: Typeface? = null
    @Volatile
    private var typefaceLoaded: Boolean = false

    fun typeface(context: Context): Typeface? {
        if (typefaceLoaded) return cachedTypeface
        val loaded = runCatching {
            ResourcesCompat.getFont(context.applicationContext, R.font.keytao_icons)
        }.getOrNull()
        cachedTypeface = loaded
        typefaceLoaded = true
        return loaded
    }

    fun isPrivateUseGlyph(text: String): Boolean {
        if (text.isEmpty()) return false
        var index = 0
        while (index < text.length) {
            val cp = Character.codePointAt(text, index)
            if (cp in 0xE000..0xF8FF || cp in 0xF0000..0xFFFFD || cp in 0x100000..0x10FFFD) {
                return true
            }
            index += Character.charCount(cp)
        }
        return false
    }

    fun candidateMenuFallback(action: String): String = when (action) {
        "pin_candidate" -> "顶"
        "hide_candidate" -> "隐"
        "delete" -> "删"
        "edit_code_order" -> "编"
        "insert_code_word" -> "加"
        "forget_habit" -> "忘"
        else -> FALLBACK_X
    }

    fun fallbackForGlyph(glyph: String): String? = when (glyph) {
        X -> FALLBACK_X
        CHEVRON_LEFT, "\uea19" -> FALLBACK_CHEVRON_LEFT
        CHEVRON_RIGHT -> FALLBACK_CHEVRON_RIGHT
        CHEVRON_DOWN -> FALLBACK_CHEVRON_DOWN
        CHEVRON_UP -> FALLBACK_CHEVRON_UP
        REFRESH -> FALLBACK_REFRESH
        DOWNLOAD -> FALLBACK_DOWNLOAD
        ARROW_RIGHT -> FALLBACK_ARROW_RIGHT
        WORLD -> "🌐"
        MOOD_SMILE -> "☺"
        SEARCH -> "搜"
        BACKSPACE, BACKSPACE_FILLED -> "⌫"
        CORNER_DOWN_LEFT -> "↵"
        ARROW_BIG_UP, ARROW_BIG_UP_FILLED -> "⇧"
        ARROW_BIG_UP_LINES, ARROW_BIG_UP_LINES_FILLED -> FALLBACK_CAPS_LOCK
        "\uf8c5" -> "中"
        "\uf1e1" -> "En"
        "\uedba" -> "选项"
        "\uee6d" -> "选择"
        "\uea6f" -> "剪贴"
        "\ueaf7" -> "表情"
        "\ueada" -> "单手"
        "\ued35" -> "悬浮"
        "\ueb04" -> "编"
        "\ueb20" -> "设置"
        "\uec9c" -> "顶"
        "\uecf0" -> "隐"
        "\ueb41" -> "删"
        "\ueed0" -> "加"
        KeytaoEditIcons.GLYPH_SELECT_ALL -> "全选"
        KeytaoEditIcons.GLYPH_COPY -> "复制"
        KeytaoEditIcons.GLYPH_CUT -> "剪切"
        KeytaoEditIcons.GLYPH_PASTE_HINT, KeytaoEditIcons.GLYPH_PASTE_TOOLBAR -> "粘贴"
        KeytaoEditIcons.GLYPH_UNDO -> "撤销"
        KeytaoEditIcons.GLYPH_REDO -> "重做"
        else -> glyph.takeUnless(::isPrivateUseGlyph)
    }

    fun iconTextOrFallback(context: Context, glyph: String, fallback: String): String {
        return if (typeface(context) != null) glyph else fallback
    }

    fun appendInlineIcon(
        builder: SpannableStringBuilder,
        context: Context,
        glyph: String,
        fallback: String,
    ) {
        val tf = typeface(context)
        if (tf == null) {
            builder.append(fallback)
            return
        }
        val start = builder.length
        builder.append(glyph)
        builder.setSpan(IconTypefaceSpan(tf), start, builder.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
    }

    fun resolveKeyIconGlyph(
        label: String,
        command: KeyCommand,
        filled: Boolean,
        shiftLocked: Boolean,
        enterIcon: Boolean,
    ): String? {
        val cleaned = label.trim()
        return when (command.type) {
            KeyCommandTypes.SHIFT -> signGlyph(cleaned, filled, shiftLocked).takeIf { cleaned in shiftSignLabels }
            KeyCommandTypes.BACKSPACE -> signGlyph(cleaned, filled, shiftLocked).takeIf { cleaned in backspaceSignLabels }
            KeyCommandTypes.ENTER -> CORNER_DOWN_LEFT.takeIf {
                cleaned in enterSignLabels || (enterIcon && (cleaned == "换行" || cleaned == "Return"))
            }
            KeyCommandTypes.NEXT_INPUT_METHOD, KeyCommandTypes.KEYBOARD_PICKER -> WORLD.takeIf {
                cleaned in globeSignLabels
            }
            else -> null
        }
    }

    // Exact Tabler `arrows-diagonal` and `arrows-diagonal-minimize-2` paths (`viewBox 0 0 24 24`)
    // from the approved design page `handwriting-full-1.html`.
    private val arrowsDiagonalPath: Path by lazy {
        Path().apply {
            // M16 4h4v4
            moveTo(16f, 4f)
            lineTo(20f, 4f)
            lineTo(20f, 8f)
            // M14 10l6 -6
            moveTo(14f, 10f)
            lineTo(20f, 4f)
            // M8 20h-4v-4
            moveTo(8f, 20f)
            lineTo(4f, 20f)
            lineTo(4f, 16f)
            // M4 20l6 -6
            moveTo(4f, 20f)
            lineTo(10f, 14f)
        }
    }

    private val arrowsDiagonalMinimize2Path: Path by lazy {
        Path().apply {
            // M18 10h-4v-4
            moveTo(18f, 10f)
            lineTo(14f, 10f)
            lineTo(14f, 6f)
            // M20 4l-6 6
            moveTo(20f, 4f)
            lineTo(14f, 10f)
            // M6 14h4v4
            moveTo(6f, 14f)
            lineTo(10f, 14f)
            lineTo(10f, 18f)
            // M10 14l-6 6
            moveTo(10f, 14f)
            lineTo(4f, 20f)
        }
    }

    private val vectorStrokePaint: Paint by lazy {
        Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 1.9f
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }
    }

    /**
     * Draws Tabler `arrows-diagonal` ([minimize] == false) or `arrows-diagonal-minimize-2`
     * ([minimize] == true) centered at ([cx], [cy]) in a [sizePx] × [sizePx] box.
     */
    fun drawHandwritingToggleIcon(
        canvas: Canvas,
        minimize: Boolean,
        cx: Float,
        cy: Float,
        sizePx: Float,
        color: Int,
    ) {
        if (sizePx <= 0.5f) return
        val scale = sizePx / 24f
        val save = canvas.save()
        canvas.translate(cx - sizePx * 0.5f, cy - sizePx * 0.5f)
        canvas.scale(scale, scale)
        vectorStrokePaint.color = color
        canvas.drawPath(if (minimize) arrowsDiagonalMinimize2Path else arrowsDiagonalPath, vectorStrokePaint)
        canvas.restoreToCount(save)
    }

    private class IconTypefaceSpan(private val iconTypeface: Typeface) : MetricAffectingSpan() {
        override fun updateDrawState(ds: TextPaint) {
            apply(ds)
        }

        override fun updateMeasureState(paint: TextPaint) {
            apply(paint)
        }

        private fun apply(paint: Paint) {
            paint.typeface = iconTypeface
            paint.flags = paint.flags or Paint.SUBPIXEL_TEXT_FLAG
        }
    }
}
