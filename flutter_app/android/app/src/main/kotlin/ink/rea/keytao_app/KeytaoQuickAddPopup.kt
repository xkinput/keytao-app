package ink.rea.keytao_app

import android.content.Context
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.widget.LinearLayout
import android.widget.PopupWindow
import android.widget.TextView
import androidx.core.view.ViewCompat
import kotlin.math.roundToInt

internal sealed class WordCardActionPlan {
    data class OpenAddCard(
        val packageKey: String?,
        val schemaId: String?,
        val initialWord: String,
        val initialCode: String,
    ) : WordCardActionPlan()

    data class OpenEditCard(
        val packageKey: String?,
        val schemaId: String?,
        val originalWord: String,
        val originalCode: String,
    ) : WordCardActionPlan()

    data class ImmediatePin(
        val packageKey: String?,
        val schemaId: String?,
        val word: String,
        val code: String,
    ) : WordCardActionPlan()

    data class ImmediateHide(
        val packageKey: String?,
        val schemaId: String?,
        val word: String,
        val code: String,
    ) : WordCardActionPlan()

    data class Unsupported(val action: String) : WordCardActionPlan()
}

internal fun resolveWordCardAction(
    request: Map<String, *>,
    fallbackPackageKey: String?,
    fallbackSchemaId: String?,
): WordCardActionPlan {
    val action = (request["action"] as? String)?.trim().orEmpty()
    val packageKey = (request["packageKey"] as? String)?.trim()?.takeIf { it.isNotEmpty() } ?: fallbackPackageKey
    val schemaId = (request["schema"] as? String)?.trim()?.takeIf { it.isNotEmpty() } ?: fallbackSchemaId
    val word = (request["word"] as? String).orEmpty().trim()
    val code = (request["code"] as? String).orEmpty().trim().lowercase()
    return when (action) {
        "", "add_user_word" -> WordCardActionPlan.OpenAddCard(
            packageKey = packageKey,
            schemaId = schemaId,
            initialWord = word,
            initialCode = code,
        )
        "insert_code_word" -> WordCardActionPlan.OpenAddCard(
            packageKey = packageKey,
            schemaId = schemaId,
            initialWord = "",
            initialCode = code,
        )
        "edit_code_order" -> WordCardActionPlan.OpenEditCard(
            packageKey = packageKey,
            schemaId = schemaId,
            originalWord = word,
            originalCode = code,
        )
        "pin_candidate" -> WordCardActionPlan.ImmediatePin(
            packageKey = packageKey,
            schemaId = schemaId,
            word = word,
            code = code,
        )
        "hide_candidate" -> WordCardActionPlan.ImmediateHide(
            packageKey = packageKey,
            schemaId = schemaId,
            word = word,
            code = code,
        )
        else -> WordCardActionPlan.Unsupported(action)
    }
}

internal data class QuickAddCardPlacement(
    val yOffsetFromBottom: Int,
    val cardTop: Int,
    val cardBottom: Int,
    val movedAboveCursorLine: Boolean,
    val xOffsetFromCenter: Int = 0,
)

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
 * Places the floating word card above the keyboard (and above any floating code bubble)
 * without changing IME insets. When the cursor line from `CursorAnchorInfo` would be
 * covered by the card, moves the card above that line if there is room below [safeTopInset];
 * otherwise keeps it at the default spot above the keyboard.
 */
internal fun isWordCardReallyVisible(
    popupShowing: Boolean,
    isInputViewShown: Boolean,
    anchorAttached: Boolean,
    anchorShown: Boolean,
    hasWindowToken: Boolean,
): Boolean = popupShowing && isInputViewShown && anchorAttached && anchorShown && hasWindowToken

internal class PendingWordCardQueue<F : Any> {
    private data class Entry<F : Any>(val plan: WordCardActionPlan, val field: F)

    private var pending: Entry<F>? = null

    fun hasPending(): Boolean = pending != null

    fun enqueue(plan: WordCardActionPlan, field: F) {
        pending = Entry(plan, field)
    }

    fun onFieldChanged(nextField: F) {
        val current = pending ?: return
        if (current.field != nextField) {
            pending = null
        }
    }

    fun clear() {
        pending = null
    }

    fun drainIfReady(currentField: F, windowReallyVisible: Boolean): WordCardActionPlan? {
        val current = pending ?: return null
        if (current.field != currentField) {
            pending = null
            return null
        }
        if (!windowReallyVisible) return null
        pending = null
        return current.plan
    }
}

internal fun resolveQuickAddCardPlacement(
    windowHeight: Int,
    safeTopInset: Int,
    anchorTopInWindow: Int,
    anchorHeight: Int,
    cardHeight: Int,
    marginPx: Int,
    cursorLineTop: Int? = null,
    cursorLineBottom: Int? = null,
    floatingCodeTop: Int? = null,
    windowWidth: Int = 0,
    anchorLeftInWindow: Int = 0,
    anchorWidth: Int = 0,
    cardWidth: Int = 0,
): QuickAddCardPlacement {
    val safeMargin = marginPx.coerceAtLeast(0)
    val safeCardHeight = cardHeight.coerceAtLeast(1)
    val safeTop = safeTopInset.coerceAtLeast(0)
    val effectiveWindowHeight = windowHeight.takeIf { it > 0 } ?: (anchorHeight.coerceAtLeast(0) + safeCardHeight + safeMargin * 2)
    val defaultAnchorTop = if (windowHeight > 0 && anchorTopInWindow >= 0) {
        minOf(anchorTopInWindow, (effectiveWindowHeight - anchorHeight).coerceAtLeast(0))
    } else {
        (effectiveWindowHeight - anchorHeight.coerceAtLeast(0)).coerceAtLeast(0)
    }
    val ceilingAboveKeyboard = if (floatingCodeTop != null && floatingCodeTop > 0) {
        minOf(defaultAnchorTop, floatingCodeTop)
    } else {
        defaultAnchorTop
    }
    val defaultBottom = (ceilingAboveKeyboard - safeMargin).coerceAtLeast(safeTop + safeCardHeight)
    val defaultTop = (defaultBottom - safeCardHeight).coerceAtLeast(safeTop)
    val actualDefaultBottom = defaultTop + safeCardHeight

    val overlapsCursor = cursorLineTop != null &&
        cursorLineBottom != null &&
        cursorLineBottom > cursorLineTop &&
        defaultTop < cursorLineBottom &&
        actualDefaultBottom > cursorLineTop

    var chosenTop = defaultTop
    var chosenBottom = actualDefaultBottom
    var moved = false
    if (overlapsCursor) {
        val movedBottom = cursorLineTop - safeMargin
        val movedTop = movedBottom - safeCardHeight
        if (movedTop >= safeTop) {
            chosenTop = movedTop
            chosenBottom = movedBottom
            moved = true
        }
    }
    val yOffsetFromBottom = (effectiveWindowHeight - chosenBottom).coerceAtLeast(0)
    val xOffsetFromCenter = if (windowWidth > 0 && anchorWidth > 0 && cardWidth > 0) {
        val anchorCenterX = anchorLeftInWindow + anchorWidth / 2
        val halfCard = cardWidth / 2
        val minCenter = (halfCard + safeMargin).coerceAtMost(windowWidth / 2)
        val maxCenter = (windowWidth - halfCard - safeMargin).coerceAtLeast(minCenter)
        anchorCenterX.coerceIn(minCenter, maxCenter) - windowWidth / 2
    } else {
        0
    }
    return QuickAddCardPlacement(
        yOffsetFromBottom = yOffsetFromBottom,
        cardTop = chosenTop,
        cardBottom = chosenBottom,
        movedAboveCursorLine = moved,
        xOffsetFromCenter = xOffsetFromCenter,
    )
}

/**
 * Compact single-row IME-attached PopupWindow for `ozz`, toolbar 加词, `add-word`,
 * and candidate `edit_code_order`. Floats above the keyboard with zero inset changes
 * and zero Activity / overlay permission.
 */
class KeytaoQuickAddPopup(
    private val context: Context,
    val packageKey: String?,
    val schemaId: String?,
    initialWord: String = "",
    initialCode: String = "",
    val isEditMode: Boolean = false,
    val originalWord: String = initialWord,
    val originalCode: String = initialCode.lowercase(),
    private var darkTheme: Boolean? = null,
    private val onRequestPaste: () -> String?,
    private val onSwitchField: (editingCode: Boolean) -> Unit,
    private val onSubmit: (word: String, code: String) -> Unit,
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
    private var anchorView: View? = null
    private var contentRoot: LinearLayout? = null
    private var cardWidthPx: Int = 0
    private var dismissNotified: Boolean = false
    private lateinit var wordBox: LinearLayout
    private lateinit var codeBox: LinearLayout
    private lateinit var wordLabelView: TextView
    private lateinit var codeLabelView: TextView
    private lateinit var wordValueView: TextView
    private lateinit var codeValueView: TextView
    private lateinit var pasteButton: TextView
    private lateinit var errorView: TextView
    private lateinit var saveButton: TextView

    val isShowing: Boolean
        get() = popupWindow?.isShowing == true

    val isEditingWord: Boolean
        get() = isShowing && activeField == Field.WORD

    val isEditingCode: Boolean
        get() = isShowing && activeField == Field.CODE

    val currentWord: String get() = wordText
    val currentCode: String get() = codeText
    val currentError: String? get() = errorText
    val currentActiveField: Field get() = activeField

    private val isDark: Boolean
        get() = darkTheme ?: (
            (context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
                Configuration.UI_MODE_NIGHT_YES
            )

    private fun dp(value: Float): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value, context.resources.displayMetrics).roundToInt()

    fun updateThemeDark(dark: Boolean) {
        if (darkTheme == dark) return
        darkTheme = dark
        applyCardColors()
        renderState()
    }

    fun show(
        anchor: View,
        cursorLineTop: Int? = null,
        cursorLineBottom: Int? = null,
        floatingCodeTop: Int? = null,
    ): Boolean {
        if (isShowing || anchor.windowToken == null) return false
        dismissNotified = false
        anchorView = anchor
        val content = buildContentView()
        contentRoot = content
        val width = minOf(dp(420f), (context.resources.displayMetrics.widthPixels * 0.96f).roundToInt())
        cardWidthPx = width
        val popup = PopupWindow(content, width, ViewGroup.LayoutParams.WRAP_CONTENT, false).apply {
            isOutsideTouchable = false
            isTouchable = true
            isClippingEnabled = true
            elevation = dp(10f).toFloat()
            setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
            setOnDismissListener {
                popupWindow = null
                anchorView = null
                notifyDismissedOnce()
            }
        }
        popupWindow = popup
        renderState()
        val placement = computePlacement(anchor, content, width, cursorLineTop, cursorLineBottom, floatingCodeTop)
        return runCatching {
            popup.showAtLocation(
                anchor,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL,
                placement.xOffsetFromCenter,
                placement.yOffsetFromBottom,
            )
            announceFocusedField()
            true
        }.getOrElse {
            popupWindow = null
            anchorView = null
            notifyDismissedOnce()
            false
        }
    }

    fun updatePlacement(
        cursorLineTop: Int? = null,
        cursorLineBottom: Int? = null,
        floatingCodeTop: Int? = null,
    ) {
        val popup = popupWindow ?: return
        val anchor = anchorView ?: return
        val content = contentRoot ?: return
        if (!popup.isShowing || anchor.windowToken == null) return
        val placement = computePlacement(anchor, content, cardWidthPx, cursorLineTop, cursorLineBottom, floatingCodeTop)
        runCatching {
            popup.update(placement.xOffsetFromCenter, placement.yOffsetFromBottom, cardWidthPx, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
    }

    private fun computePlacement(
        anchor: View,
        content: View,
        widthPx: Int,
        cursorLineTop: Int?,
        cursorLineBottom: Int?,
        floatingCodeTop: Int?,
    ): QuickAddCardPlacement {
        content.measure(
            View.MeasureSpec.makeMeasureSpec(widthPx, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
        )
        val measuredH = content.measuredHeight.coerceAtLeast(dp(50f))
        val anchorLocation = IntArray(2)
        anchor.getLocationInWindow(anchorLocation)
        val windowHeight = anchor.rootView?.height?.takeIf { it > 0 }
            ?: context.resources.displayMetrics.heightPixels
        val windowWidth = anchor.rootView?.width?.takeIf { it > 0 }
            ?: context.resources.displayMetrics.widthPixels
        val topSystemInset = anchor.rootWindowInsets?.let { insets ->
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                insets.getInsets(WindowInsets.Type.statusBars() or WindowInsets.Type.displayCutout()).top
            } else {
                @Suppress("DEPRECATION")
                val statusTop = insets.systemWindowInsetTop
                val cutoutTop = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    insets.displayCutout?.safeInsetTop ?: 0
                } else {
                    0
                }
                maxOf(statusTop, cutoutTop)
            }
        } ?: 0
        val safeTop = topSystemInset + dp(8f)
        return resolveQuickAddCardPlacement(
            windowHeight = windowHeight,
            safeTopInset = safeTop,
            anchorTopInWindow = anchorLocation[1],
            anchorHeight = anchor.height,
            cardHeight = measuredH,
            marginPx = dp(6f),
            cursorLineTop = cursorLineTop,
            cursorLineBottom = cursorLineBottom,
            floatingCodeTop = floatingCodeTop,
            windowWidth = windowWidth,
            anchorLeftInWindow = anchorLocation[0],
            anchorWidth = anchor.width,
            cardWidth = widthPx,
        )
    }

    private fun notifyDismissedOnce() {
        if (dismissNotified) return
        dismissNotified = true
        onDismissed()
    }

    fun dismiss() {
        val current = popupWindow ?: return
        popupWindow = null
        anchorView = null
        runCatching { current.dismiss() }
        notifyDismissedOnce()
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

    fun deleteBefore(deleteCodePoints: Int, replaceOriginal: String?) {
        if (busy || deleteCodePoints <= 0) return
        errorText = null
        when (activeField) {
            Field.WORD -> wordText = KeytaoHostInputGate.applyDeleteBeforeToQuery(wordText, deleteCodePoints, replaceOriginal)
            Field.CODE -> codeText = KeytaoHostInputGate.applyDeleteBeforeToQuery(codeText, deleteCodePoints, replaceOriginal)
        }
        renderState()
    }

    fun clearActiveField() {
        if (busy) return
        errorText = null
        when (activeField) {
            Field.WORD -> wordText = ""
            Field.CODE -> codeText = ""
        }
        renderState()
    }

    fun focusField(field: Field) {
        if (activeField == field) return
        activeField = field
        preeditText = ""
        errorText = null
        onSwitchField(field == Field.CODE)
        renderState()
        announceFocusedField()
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

    internal fun submit() {
        if (busy) return
        val w = wordText.trim()
        val c = codeText.trim().lowercase()
        if (w.isEmpty()) {
            errorText = "请输入词条"
            if (activeField != Field.WORD) {
                activeField = Field.WORD
                preeditText = ""
                onSwitchField(false)
                announceFocusedField()
            }
            renderState()
            return
        }
        if (c.isEmpty()) {
            errorText = "请输入编码"
            if (activeField != Field.CODE) {
                activeField = Field.CODE
                preeditText = ""
                onSwitchField(true)
                announceFocusedField()
            }
            renderState()
            return
        }
        busy = true
        errorText = null
        renderState()
        onSubmit(w, c)
    }

    @Suppress("DEPRECATION")
    private fun announceFocusedField() {
        val root = contentRoot ?: return
        val text = if (activeField == Field.WORD) "已聚焦词条" else "已聚焦编码"
        root.announceForAccessibility(text)
    }

    internal fun buildContentView(): LinearLayout {
        val dark = isDark
        val titleInk = if (dark) Color.parseColor("#F3F6FB") else Color.parseColor("#1C1F26")
        val mutedInk = if (dark) Color.parseColor("#9BA6B8") else Color.parseColor("#7B8798")
        val closeInk = if (dark) Color.parseColor("#B6C0D0") else Color.parseColor("#445466")
        val accent = if (dark) Color.parseColor("#6EA8FF") else Color.parseColor("#3F6FD8")
        val saveInk = if (dark) Color.parseColor("#111722") else Color.WHITE

        val root = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(7f), dp(6f), dp(6f), dp(6f))
        }
        contentRoot = root
        applyCardColors()

        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            )
        }

        val (wBox, wVal, wPaste) = buildWordFieldBox(titleInk, mutedInk, dark)
        val (cBox, cVal) = buildCodeFieldBox(titleInk, mutedInk)
        wordBox = wBox
        wordValueView = wVal
        pasteButton = wPaste
        codeBox = cBox
        codeValueView = cVal

        row.addView(
            wordBox,
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.25f).apply {
                marginEnd = dp(5f)
            },
        )
        row.addView(
            codeBox,
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(5f)
            },
        )

        saveButton = KeytaoInkTextView(context).apply {
            text = if (isEditMode) "保存" else "添加"
            contentDescription = if (isEditMode) "保存词条" else "添加词条"
            applyInkFlowing(12.5f, Typeface.create(typeface, Typeface.BOLD), extraLineGapDp = 1f)
            setTextColor(saveInk)
            gravity = Gravity.CENTER
            minHeight = dp(36f)
            setPadding(dp(10f), dp(6f), dp(10f), dp(6f))
            background = GradientDrawable().apply {
                setColor(accent)
                cornerRadius = dp(8.5f).toFloat()
            }
            setOnClickListener { submit() }
        }
        row.addView(
            saveButton,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(2f) },
        )

        val iconTf = KeytaoTablerIcons.typeface(context)
        val closeBtn = KeytaoInkTextView(context).apply {
            text = KeytaoTablerIcons.iconTextOrFallback(context, KeytaoTablerIcons.X, KeytaoTablerIcons.FALLBACK_X)
            contentDescription = "关闭"
            gravity = Gravity.CENTER
            if (iconTf != null) {
                typeface = iconTf
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            } else {
                applyInkFlowing(15f, typeface, extraLineGapDp = 1f)
            }
            setTextColor(closeInk)
            minWidth = dp(30f)
            minHeight = dp(36f)
            setPadding(dp(5f), dp(4f), dp(5f), dp(4f))
            setOnClickListener { if (!busy) dismiss() }
        }
        row.addView(
            closeBtn,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        root.addView(row)

        errorView = KeytaoInkTextView(context).apply {
            applyInkFlowing(11.5f, typeface, extraLineGapDp = 1f)
            setTextColor(if (dark) Color.parseColor("#F87171") else Color.parseColor("#DC2626"))
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(4f)
                marginStart = dp(2f)
                marginEnd = dp(2f)
            }
        }
        root.addView(errorView)
        return root
    }

    private fun applyCardColors() {
        val root = contentRoot ?: return
        val dark = isDark
        val cardBg = if (dark) Color.parseColor("#F51E2430") else Color.parseColor("#FCFDFF")
        val cardBorder = if (dark) Color.parseColor("#3DFFFFFF") else Color.parseColor("#C3CEDE")
        root.background = GradientDrawable().apply {
            setColor(cardBg)
            cornerRadius = dp(13f).toFloat()
            setStroke(dp(1f), cardBorder)
        }
    }

    private fun buildWordFieldBox(
        ink: Int,
        muted: Int,
        dark: Boolean,
    ): Triple<LinearLayout, TextView, TextView> {
        val box = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = dp(36f)
            setPadding(dp(7f), dp(5f), dp(5f), dp(5f))
            setOnClickListener { focusField(Field.WORD) }
        }
        val labelView = KeytaoInkTextView(context).apply {
            text = "词条"
            applyInkFlowing(11.5f, typeface, extraLineGapDp = 1f)
            setTextColor(muted)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(4f) }
        }
        wordLabelView = labelView
        val valueView = KeytaoInkTextView(context).apply {
            applyInkFlowing(14f, typeface, extraLineGapDp = 1f)
            setTextColor(ink)
            isSingleLine = true
            ellipsize = TextUtils.TruncateAt.START
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        val paste = KeytaoInkTextView(context).apply {
            text = "粘贴"
            contentDescription = "粘贴词条"
            applyInkFlowing(11.5f, typeface, extraLineGapDp = 1f)
            setTextColor(muted)
            setPadding(dp(6f), dp(2f), dp(6f), dp(2f))
            background = GradientDrawable().apply {
                setColor(if (dark) Color.parseColor("#1DFFFFFF") else Color.parseColor("#0F000000"))
                cornerRadius = dp(6f).toFloat()
            }
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { marginStart = dp(3f) }
            setOnClickListener {
                focusField(Field.WORD)
                val clip = onRequestPaste()?.trim()
                if (!clip.isNullOrEmpty()) appendText(clip)
            }
        }
        box.addView(labelView)
        box.addView(valueView)
        box.addView(paste)
        return Triple(box, valueView, paste)
    }

    private fun buildCodeFieldBox(
        ink: Int,
        muted: Int,
    ): Pair<LinearLayout, TextView> {
        val box = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = dp(36f)
            setPadding(dp(7f), dp(5f), dp(6f), dp(5f))
            setOnClickListener { focusField(Field.CODE) }
        }
        val labelView = KeytaoInkTextView(context).apply {
            text = "编码"
            applyInkFlowing(11.5f, typeface, extraLineGapDp = 1f)
            setTextColor(muted)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(4f) }
        }
        codeLabelView = labelView
        val valueView = KeytaoInkTextView(context).apply {
            applyInkFlowing(14f, typeface, extraLineGapDp = 1f)
            setTextColor(ink)
            isSingleLine = true
            ellipsize = TextUtils.TruncateAt.START
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        box.addView(labelView)
        box.addView(valueView)
        return box to valueView
    }

    internal fun renderState() {
        if (!::wordBox.isInitialized) return
        val dark = isDark
        val accent = if (dark) Color.parseColor("#6EA8FF") else Color.parseColor("#3F6FD8")
        val idleBg = if (dark) Color.parseColor("#14FFFFFF") else Color.parseColor("#FFFFFF")
        val activeBg = if (dark) Color.parseColor("#1F3B82F6") else Color.parseColor("#FFFFFF")
        val idleBorder = if (dark) Color.parseColor("#2BFFFFFF") else Color.parseColor("#D3DAE5")
        val errColor = if (dark) Color.parseColor("#F87171") else Color.parseColor("#DC2626")

        fun styleBox(box: LinearLayout, active: Boolean) {
            box.background = GradientDrawable().apply {
                setColor(if (active) activeBg else idleBg)
                cornerRadius = dp(8.5f).toFloat()
                setStroke(if (active) dp(1.8f) else dp(1f), if (active) accent else idleBorder)
            }
            box.isSelected = active
            ViewCompat.setStateDescription(box, if (active) "已聚焦" else null)
        }
        styleBox(wordBox, activeField == Field.WORD)
        styleBox(codeBox, activeField == Field.CODE)

        (wordBox.layoutParams as? LinearLayout.LayoutParams)?.let { lp ->
            lp.weight = if (activeField == Field.WORD) 1.3f else 1.0f
            wordBox.layoutParams = lp
        }
        (codeBox.layoutParams as? LinearLayout.LayoutParams)?.let { lp ->
            lp.weight = if (activeField == Field.CODE) 1.15f else 0.9f
            codeBox.layoutParams = lp
        }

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
        val dm = context.resources.displayMetrics
        val widthDp = (if (cardWidthPx > 0) cardWidthPx else dm.widthPixels) / dm.density.coerceAtLeast(1f)
        val fontScale = context.resources.configuration.fontScale.coerceAtLeast(1f)
        val compactLabels = widthDp / fontScale < 210f
        wordLabelView.visibility = if (compactLabels && (wordText.isNotEmpty() || preeditText.isNotEmpty())) View.GONE else View.VISIBLE
        codeLabelView.visibility = if (compactLabels && codeText.isNotEmpty()) View.GONE else View.VISIBLE
        pasteButton.visibility = if (wordText.isEmpty() && preeditText.isEmpty() && !busy) View.VISIBLE else View.GONE

        wordBox.contentDescription = if (wordText.isEmpty()) "词条输入框，空" else "词条输入框，$wordText"
        codeBox.contentDescription = if (codeText.isEmpty()) "编码输入框，空" else "编码输入框，$codeText"

        val err = errorText?.takeIf { it.isNotBlank() }
        if (err != null) {
            errorView.text = err
            errorView.setTextColor(errColor)
            errorView.visibility = View.VISIBLE
        } else {
            errorView.text = ""
            errorView.visibility = View.GONE
        }

        val baseSaveLabel = if (isEditMode) "保存" else "添加"
        saveButton.text = if (busy) "…" else baseSaveLabel
        saveButton.alpha = if (busy) 0.65f else 1f
    }
}
