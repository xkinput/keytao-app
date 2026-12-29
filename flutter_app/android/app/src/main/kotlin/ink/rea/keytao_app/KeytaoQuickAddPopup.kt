package ink.rea.keytao_app

import android.content.Context
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.GradientDrawable
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.LinearLayout
import android.widget.PopupWindow
import android.widget.TextView
import kotlin.math.roundToInt

internal fun resolveQuickAddPopupYOffset(
    windowHeight: Int,
    anchorTopInWindow: Int,
    anchorHeight: Int,
    marginPx: Int,
): Int {
    val fromWindowBottom = (windowHeight - anchorTopInWindow).coerceAtLeast(0)
    return maxOf(fromWindowBottom, anchorHeight.coerceAtLeast(0)) + marginPx.coerceAtLeast(0)
}

/**
 * Lightweight native IME-attached PopupWindow for instant `ozz` / quick-add word entry.
 * Anchored directly to the IME keyboard window so zero SYSTEM_ALERT_WINDOW permission
 * is required and no secondary Activity or FlutterEngine startup latency occurs.
 */
class KeytaoQuickAddPopup(
    private val context: Context,
    val packageKey: String?,
    val schemaId: String?,
    initialWord: String = "",
    initialCode: String = "",
    private val onRequestPaste: () -> String?,
    private val onSwitchField: (editingCode: Boolean) -> Unit,
    private val onSubmit: (word: String, code: String) -> Unit,
    private val onOpenAdvanced: (word: String, code: String) -> Unit,
    private val onDismissed: () -> Unit,
) {
    enum class Field { WORD, CODE }

    private var activeField: Field = if (initialWord.isNotEmpty() && initialCode.isEmpty()) Field.CODE else Field.WORD
    private var wordText: String = initialWord
    private var codeText: String = initialCode.lowercase()
    private var preeditText: String = ""
    private var busy: Boolean = false
    private var errorText: String? = null

    private var popupWindow: PopupWindow? = null
    private lateinit var wordBox: LinearLayout
    private lateinit var codeBox: LinearLayout
    private lateinit var wordValueView: TextView
    private lateinit var codeValueView: TextView
    private lateinit var statusView: TextView
    private lateinit var saveButton: TextView

    val isShowing: Boolean
        get() = popupWindow?.isShowing == true

    val isEditingWord: Boolean
        get() = isShowing && activeField == Field.WORD

    val isEditingCode: Boolean
        get() = isShowing && activeField == Field.CODE

    private val isDark: Boolean
        get() = (context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES

    private fun dp(value: Float): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value, context.resources.displayMetrics).roundToInt()

    fun show(anchor: View) {
        if (isShowing || anchor.windowToken == null) return
        val content = buildContentView()
        val width = minOf(dp(420f), (context.resources.displayMetrics.widthPixels * 0.94f).roundToInt())
        val popup = PopupWindow(content, width, ViewGroup.LayoutParams.WRAP_CONTENT, false).apply {
            isOutsideTouchable = false
            isTouchable = true
            isClippingEnabled = true
            elevation = dp(12f).toFloat()
            setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
            setOnDismissListener {
                popupWindow = null
                onDismissed()
            }
        }
        popupWindow = popup
        renderState()
        val anchorLocation = IntArray(2)
        anchor.getLocationInWindow(anchorLocation)
        val windowHeight = anchor.rootView?.height?.takeIf { it > 0 }
            ?: context.resources.displayMetrics.heightPixels
        val yOffset = resolveQuickAddPopupYOffset(
            windowHeight = windowHeight,
            anchorTopInWindow = anchorLocation[1],
            anchorHeight = anchor.height,
            marginPx = dp(8f),
        )
        runCatching {
            popup.showAtLocation(anchor, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL, 0, yOffset)
        }.onFailure {
            popupWindow = null
            onDismissed()
        }
    }

    fun dismiss() {
        val current = popupWindow ?: return
        popupWindow = null
        runCatching { current.dismiss() }
    }

    fun setPreedit(preedit: String) {
        if (preeditText == preedit) return
        preeditText = preedit
        renderState()
    }

    fun appendText(text: String) {
        if (busy || text.isEmpty()) return
        errorText = null
        when (activeField) {
            Field.WORD -> wordText += text.replace("\n", "").replace("\t", "")
            Field.CODE -> {
                val filtered = text.lowercase().filter { !it.isWhitespace() }
                if (filtered.isNotEmpty()) codeText += filtered
            }
        }
        renderState()
    }

    fun deleteLastUnit(dropUnit: (String) -> String) {
        if (busy) return
        errorText = null
        when (activeField) {
            Field.WORD -> if (wordText.isNotEmpty()) wordText = dropUnit(wordText)
            Field.CODE -> if (codeText.isNotEmpty()) codeText = dropUnit(codeText)
        }
        renderState()
    }

    fun focusField(field: Field) {
        if (activeField == field) return
        activeField = field
        preeditText = ""
        onSwitchField(field == Field.CODE)
        renderState()
    }

    fun handleEnter() {
        if (busy) return
        if (activeField == Field.WORD && codeText.isBlank()) {
            focusField(Field.CODE)
            return
        }
        submit()
    }

    fun showError(message: String) {
        busy = false
        errorText = message
        renderState()
    }

    private fun submit() {
        val w = wordText.trim()
        val c = codeText.trim().lowercase()
        if (w.isEmpty()) {
            errorText = "请输入词条"
            focusField(Field.WORD)
            return
        }
        if (c.isEmpty()) {
            errorText = "请输入编码"
            focusField(Field.CODE)
            return
        }
        busy = true
        errorText = null
        renderState()
        onSubmit(w, c)
    }

    private fun buildContentView(): View {
        val dark = isDark
        val cardBg = if (dark) Color.parseColor("#F51E2430") else Color.parseColor("#FAFFFFFF")
        val cardBorder = if (dark) Color.parseColor("#3DFFFFFF") else Color.parseColor("#24000000")
        val titleInk = if (dark) Color.parseColor("#F3F6FB") else Color.parseColor("#18202C")
        val mutedInk = if (dark) Color.parseColor("#9BA6B8") else Color.parseColor("#616E80")
        val accent = if (dark) Color.parseColor("#6EA8FF") else Color.parseColor("#2563EB")

        val root = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(14f), dp(11f), dp(14f), dp(11f))
            background = GradientDrawable().apply {
                setColor(cardBg)
                cornerRadius = dp(16f).toFloat()
                setStroke(dp(1f), cardBorder)
            }
        }

        val header = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val title = KeytaoInkTextView(context).apply {
            text = "快速加词"
            applyInkFlowing(14f, Typeface.create(typeface, Typeface.BOLD), extraLineGapDp = 2f)
            setTextColor(titleInk)
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        val pasteBtn = buildChipButton("粘贴", mutedInk, dark) {
            val clip = onRequestPaste()?.trim()
            if (!clip.isNullOrEmpty()) appendText(clip)
        }
        val moreBtn = buildChipButton("完整窗口", mutedInk, dark) {
            val w = wordText.trim()
            val c = codeText.trim()
            dismiss()
            onOpenAdvanced(w, c)
        }
        val iconTf = KeytaoTablerIcons.typeface(context)
        val closeBtn = buildChipButton(
            KeytaoTablerIcons.iconTextOrFallback(context, KeytaoTablerIcons.X, KeytaoTablerIcons.FALLBACK_X),
            mutedInk,
            dark,
            iconTypeface = iconTf,
        ) { dismiss() }.apply {
            contentDescription = "关闭"
        }
        header.addView(title)
        header.addView(pasteBtn)
        header.addView(moreBtn)
        header.addView(closeBtn)
        root.addView(header)

        val fieldsRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(8f) }
        }
        val (wBox, wVal) = buildFieldBox("词条", "输入或粘贴词条", titleInk, mutedInk) {
            focusField(Field.WORD)
        }
        val (cBox, cVal) = buildFieldBox("编码", "输入按键编码", titleInk, mutedInk) {
            focusField(Field.CODE)
        }
        wordBox = wBox
        wordValueView = wVal
        codeBox = cBox
        codeValueView = cVal
        fieldsRow.addView(
            wordBox,
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.15f).apply {
                marginEnd = dp(8f)
            },
        )
        fieldsRow.addView(
            codeBox,
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f),
        )
        root.addView(fieldsRow)

        val footer = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(9f) }
        }
        statusView = KeytaoInkTextView(context).apply {
            applyInkFlowing(11.5f, typeface, extraLineGapDp = 1f)
            setTextColor(mutedInk)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        val cancelBtn = KeytaoInkTextView(context).apply {
            text = "取消"
            applyInkFlowing(12.5f, typeface, extraLineGapDp = 1f)
            setTextColor(mutedInk)
            setPadding(dp(12f), dp(6f), dp(12f), dp(6f))
            setOnClickListener { if (!busy) dismiss() }
        }
        saveButton = KeytaoInkTextView(context).apply {
            text = "添加"
            applyInkFlowing(12.5f, Typeface.create(typeface, Typeface.BOLD), extraLineGapDp = 1f)
            setTextColor(Color.WHITE)
            setPadding(dp(16f), dp(6f), dp(16f), dp(6f))
            background = GradientDrawable().apply {
                setColor(accent)
                cornerRadius = dp(9f).toFloat()
            }
            setOnClickListener { submit() }
        }
        footer.addView(statusView)
        footer.addView(cancelBtn)
        footer.addView(saveButton)
        root.addView(footer)
        return root
    }

    private fun buildChipButton(
        label: String,
        textColor: Int,
        dark: Boolean,
        iconTypeface: Typeface? = null,
        onClick: () -> Unit,
    ): TextView =
        KeytaoInkTextView(context).apply {
            text = label
            if (iconTypeface != null) {
                typeface = iconTypeface
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            } else {
                applyInkFlowing(11.5f, typeface, extraLineGapDp = 1f)
            }
            setTextColor(textColor)
            setPadding(dp(8f), dp(3f), dp(8f), dp(3f))
            background = GradientDrawable().apply {
                setColor(if (dark) Color.parseColor("#18FFFFFF") else Color.parseColor("#0D000000"))
                cornerRadius = dp(7f).toFloat()
            }
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { marginStart = dp(6f) }
            setOnClickListener { onClick() }
        }

    private fun buildFieldBox(
        label: String,
        hint: String,
        ink: Int,
        muted: Int,
        onTap: () -> Unit,
    ): Pair<LinearLayout, TextView> {
        val box = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(10f), dp(6f), dp(10f), dp(7f))
            setOnClickListener { onTap() }
        }
        val labelView = KeytaoInkTextView(context).apply {
            text = label
            applyInkFlowing(10.5f, typeface, extraLineGapDp = 1f)
            setTextColor(muted)
        }
        val valueView = KeytaoInkTextView(context).apply {
            this.hint = hint
            setHintTextColor(Color.argb(120, Color.red(muted), Color.green(muted), Color.blue(muted)))
            applyInkFlowing(14f, typeface, extraLineGapDp = 2f)
            setTextColor(ink)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.START
            setPadding(0, dp(2f), 0, 0)
        }
        box.addView(labelView)
        box.addView(valueView)
        return box to valueView
    }

    private fun renderState() {
        if (!::wordBox.isInitialized) return
        val dark = isDark
        val accent = if (dark) Color.parseColor("#6EA8FF") else Color.parseColor("#2563EB")
        val idleBg = if (dark) Color.parseColor("#17FFFFFF") else Color.parseColor("#0A000000")
        val activeBg = if (dark) Color.parseColor("#263B82F6") else Color.parseColor("#142563EB")
        val idleBorder = if (dark) Color.parseColor("#22FFFFFF") else Color.parseColor("#1C000000")
        val errColor = if (dark) Color.parseColor("#F87171") else Color.parseColor("#DC2626")
        val mutedInk = if (dark) Color.parseColor("#9BA6B8") else Color.parseColor("#616E80")

        fun styleBox(box: LinearLayout, active: Boolean) {
            box.background = GradientDrawable().apply {
                setColor(if (active) activeBg else idleBg)
                cornerRadius = dp(10f).toFloat()
                setStroke(if (active) dp(1.5f) else dp(1f), if (active) accent else idleBorder)
            }
        }
        styleBox(wordBox, activeField == Field.WORD)
        styleBox(codeBox, activeField == Field.CODE)

        val shownWord = buildString {
            append(wordText)
            if (activeField == Field.WORD && preeditText.isNotEmpty()) {
                append(preeditText)
            }
            if (activeField == Field.WORD && !busy) {
                append("│")
            }
        }
        val shownCode = buildString {
            append(codeText)
            if (activeField == Field.CODE && !busy) {
                append("│")
            }
        }
        wordValueView.text = if (wordText.isEmpty() && preeditText.isEmpty() && activeField != Field.WORD) "" else shownWord
        codeValueView.text = if (codeText.isEmpty() && activeField != Field.CODE) "" else shownCode

        statusView.text = when {
            busy -> "正在保存…"
            errorText != null -> errorText
            activeField == Field.WORD -> "使用下方键盘输入词条，点右侧填编码"
            else -> "直接敲击按键输入编码，回车添加"
        }
        statusView.setTextColor(if (errorText != null && !busy) errColor else mutedInk)
        saveButton.text = if (busy) "保存中" else "添加"
        saveButton.alpha = if (busy) 0.6f else 1f
    }
}
