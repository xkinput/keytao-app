package ink.rea.keytao_app

import android.content.Context
import android.graphics.Paint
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
    const val ARROW_RIGHT = "\uea1f"
    const val WORLD = "\ueb54"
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
    const val FALLBACK_REFRESH = "↻"
    const val FALLBACK_ARROW_RIGHT = "→"
    const val FALLBACK_CAPS_LOCK = "⇪"

    private val enterSignLabels = setOf("↵", "↩", "⏎")
    private val backspaceSignLabels = setOf("⌫")
    private val shiftSignLabels = setOf("⇧", "⇪")
    private val globeSignLabels = setOf("🌐")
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
        in closeSignLabels -> X
        in refreshSignLabels -> REFRESH
        in chevronDownSignLabels -> CHEVRON_DOWN
        in chevronUpSignLabels -> CHEVRON_UP
        in arrowRightSignLabels -> ARROW_RIGHT
        else -> null
    }

    @Volatile
    private var cachedTypeface: Typeface? = null

    fun typeface(context: Context): Typeface? {
        return cachedTypeface ?: runCatching {
            ResourcesCompat.getFont(context.applicationContext, R.font.keytao_icons)
        }.getOrNull()?.also { cachedTypeface = it }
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
