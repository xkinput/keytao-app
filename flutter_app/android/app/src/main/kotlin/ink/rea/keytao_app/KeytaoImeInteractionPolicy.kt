package ink.rea.keytao_app

import android.view.MotionEvent
import org.json.JSONArray
import org.json.JSONObject
import java.text.BreakIterator
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone
import kotlin.math.abs

internal fun candidateWordActions(hasTarget: Boolean, hasPackage: Boolean, canDelete: Boolean): List<String> =
    buildList {
        val canManageStock = hasTarget && hasPackage
        if (canManageStock) add("pin_candidate")
        if (canDelete) add("delete") else if (canManageStock) add("hide_candidate")
        if (hasTarget) {
            add("edit_code_order")
            add("insert_code_word")
        }
    }

internal class CandidateStripLayout(width: Float, inset: Float, preferredButtonWidth: Float, private val navigation: KeytaoPanelNavigation) {
    private val space = (width - 2 * inset).coerceAtLeast(0f)
    private val cells = if (navigation.canGoPrevious) 3 else 2
    val buttonWidth = minOf(preferredButtonWidth, space / cells)
    val expandLeft = inset + space - buttonWidth
    val previousLeft = inset.takeIf { navigation.canGoPrevious }
    val viewportLeft = previousLeft?.plus(buttonWidth) ?: inset
    val viewportRight = expandLeft

    fun trailingSpace(gap: Float) = if (navigation.canGoNext) gap + buttonWidth else 0f

    fun nextLeft(contentWidth: Float, scroll: Float): Float? {
        val left = viewportLeft + contentWidth - buttonWidth - scroll
        return left.takeIf { navigation.canGoNext && it < viewportRight && it + buttonWidth > viewportLeft }
    }
}

internal class CandidateSecondaryClick {
    private var handledPress = false
    private var releasedDownTime = -1L

    fun button(action: Int, downTime: Long, showMenu: () -> Boolean): Boolean {
        return when (action) {
            MotionEvent.ACTION_BUTTON_PRESS -> {
                handledPress = handledPress || showMenu()
                handledPress
            }
            MotionEvent.ACTION_BUTTON_RELEASE -> {
                if (!handledPress) return false
                handledPress = false
                releasedDownTime = downTime
                true
            }
            else -> false
        }
    }

    fun touch(action: Int, downTime: Long, secondary: Boolean, showMenu: () -> Boolean): Boolean {
        if (action == MotionEvent.ACTION_DOWN) {
            releasedDownTime = -1L
            handledPress = secondary && (handledPress || showMenu())
        }
        if (!handledPress && downTime != releasedDownTime) return false
        if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
            handledPress = false
            releasedDownTime = -1L
        }
        return true
    }
}

internal enum class DeleteSpeed {
    SLOW,
    STANDARD,
    FAST;

    companion object {
        fun fromSetting(value: String?): DeleteSpeed = when (value?.trim()?.lowercase()) {
            "slow" -> SLOW
            "fast" -> FAST
            else -> STANDARD
        }
    }
}

internal data class BackspaceRepeatProfile(
    val initialDelayMs: Long,
    val intervalMs: Long,
    val segmentThresholdMs: Long,
)

internal enum class BackspaceDeletionGranularity { CHARACTER, SEGMENT }

internal enum class BackspaceGestureMode {
    IMMEDIATE,
    SELECT_THEN_DELETE;

    companion object {
        fun fromSetting(value: String?): BackspaceGestureMode = when (value?.trim()?.lowercase()) {
            "selectthendelete" -> SELECT_THEN_DELETE
            else -> IMMEDIATE
        }
    }
}

internal data class BackspaceGestureCommand(
    val action: String,
    val count: Int,
)

internal object BackspaceGesturePolicy {
    fun dragCommand(
        mode: BackspaceGestureMode,
        currentUnits: Int,
        requestedUnits: Int,
        maximumUnits: Int,
    ): BackspaceGestureCommand? {
        return when (mode) {
            BackspaceGestureMode.IMMEDIATE -> {
                val target = requestedUnits.coerceIn(-maximumUnits, maximumUnits)
                val delta = target - currentUnits
                if (delta == 0) null else BackspaceGestureCommand(
                    action = if (delta > 0) "delete" else "restore",
                    count = kotlin.math.abs(delta),
                )
            }
            BackspaceGestureMode.SELECT_THEN_DELETE -> {
                val target = requestedUnits.coerceIn(0, maximumUnits)
                if (target == currentUnits) null else BackspaceGestureCommand(
                    action = if (target == 0) "cancelSelection" else "select",
                    count = target,
                )
            }
        }
    }

    fun releaseCommand(mode: BackspaceGestureMode, selectedUnits: Int): BackspaceGestureCommand? {
        if (mode != BackspaceGestureMode.SELECT_THEN_DELETE) return null
        return BackspaceGestureCommand(
            action = if (selectedUnits > 0) "commitSelection" else "cancelSelection",
            count = selectedUnits.coerceAtLeast(0),
        )
    }
}

internal object KeytaoImeInteractionTuning {
    const val LONG_PRESS_DELAY_MIN_MS = 100L
    const val LONG_PRESS_DELAY_DEFAULT_MS = 300L
    const val LONG_PRESS_DELAY_MAX_MS = 700L
    const val SLIDE_RETARGET_HYSTERESIS_DP = 8f
    const val BOUNCE_INTERVAL_MS = 40L
    const val BOUNCE_DISTANCE_DP = 12.6f
    const val KEYBOARD_DISMISS_VELOCITY_DP_PER_SECOND = 600f
    const val BACKSPACE_HOLD_TOLERANCE_DP = 8f
    const val CURSOR_GESTURE_ACTIVATION_DP = 12.6f
    const val CURSOR_GESTURE_STEP_DP = 10f
    const val DOUBLE_SPACE_PERIOD_TIMEOUT_MS = 1_100L
    const val REPEATABLE_EDIT_INTERVAL_MS = 72L
    const val BACKSPACE_PREVIEW_MINIMUM_HORIZONTAL_INSET_DP = 4f
    const val BACKSPACE_PREVIEW_VERTICAL_INSET_DP = 6f
    const val BACKSPACE_PREVIEW_TEXT_HORIZONTAL_PADDING_DP = 8f
    const val BACKSPACE_PREVIEW_MAX_TAIL_GRAPHEMES = 18
    const val COLOR_PREVIEW_THROTTLE_MS = 50L

    private val slowBackspace = BackspaceRepeatProfile(
        initialDelayMs = 500L,
        intervalMs = 70L,
        segmentThresholdMs = 1_800L,
    )
    private val standardBackspace = BackspaceRepeatProfile(
        initialDelayMs = 400L,
        intervalMs = 50L,
        segmentThresholdMs = 1_500L,
    )
    private val fastBackspace = BackspaceRepeatProfile(
        initialDelayMs = 300L,
        intervalMs = 35L,
        segmentThresholdMs = 1_200L,
    )

    fun backspaceProfile(speed: DeleteSpeed): BackspaceRepeatProfile = when (speed) {
        DeleteSpeed.SLOW -> slowBackspace
        DeleteSpeed.STANDARD -> standardBackspace
        DeleteSpeed.FAST -> fastBackspace
    }

    fun isBounceDown(sinceLastUpMs: Long, distanceFromLastUpDp: Float): Boolean {
        return sinceLastUpMs >= 0L &&
            sinceLastUpMs < BOUNCE_INTERVAL_MS &&
            distanceFromLastUpDp < BOUNCE_DISTANCE_DP
    }
}

internal enum class SwipeDirection { TAP, UP, DOWN, LEFT, RIGHT }

// horizontalEnabled: the key has swipeLeft or swipeRight; otherwise only dy counts, as before.
internal fun swipeDirection(dx: Float, dy: Float, thresholdPx: Float, horizontalEnabled: Boolean): SwipeDirection {
    val ax = kotlin.math.abs(dx)
    val ay = kotlin.math.abs(dy)
    return when {
        horizontalEnabled && ax >= thresholdPx && ax > ay -> if (dx < 0f) SwipeDirection.LEFT else SwipeDirection.RIGHT
        ay >= thresholdPx -> if (dy < 0f) SwipeDirection.UP else SwipeDirection.DOWN
        else -> SwipeDirection.TAP
    }
}

// Allow natural diagonal up/down flicks within a 45-degree vertical cone (|dx| <= |dy|)
// as well as at least one full key width for short flicks, while still rejecting wide
// horizontal slide-offs meant to cancel or retarget.
internal fun verticalSwipeHorizontalLimit(
    keyWidthPx: Float,
    absDyPx: Float,
    minHorizontalLimitPx: Float,
): Float = maxOf(minHorizontalLimitPx, keyWidthPx, absDyPx)

internal fun acceptsVerticalSwipeRelease(
    dxPx: Float,
    dyPx: Float,
    keyWidthPx: Float,
    minHorizontalLimitPx: Float,
): Boolean = kotlin.math.abs(dxPx) <= verticalSwipeHorizontalLimit(
    keyWidthPx = keyWidthPx,
    absDyPx = kotlin.math.abs(dyPx),
    minHorizontalLimitPx = minHorizontalLimitPx,
)

internal fun isTextCommandType(type: String): Boolean =
    type == KeyCommandTypes.INPUT ||
        type == KeyCommandTypes.DIRECT_INPUT ||
        type == KeyCommandTypes.RIME_INPUT

/**
 * R2 partner table: equal strings, full-width block U+FF01..FF5E against ASCII,
 * and the Chinese punctuation pairs shipped in built-in layouts.
 */
internal fun isAsciiPartner(value: String, ascii: String): Boolean {
    if (value == ascii) return true
    if (value.length == 1 && ascii.length == 1) {
        val vc = value[0].code
        if (vc in 0xFF01..0xFF5E && vc - 0xFEE0 == ascii[0].code) return true
    }
    return when (value) {
        "。" -> ascii == "."
        "、" -> ascii == "/" || ascii == "\\" || ascii == ","
        "…" -> ascii == "..." || ascii == "^"
        "……" -> ascii == "^" || ascii == "..."
        "—", "——" -> ascii == "_" || ascii == "-"
        "·" -> ascii == "`" || ascii == "."
        "￥", "¥" -> ascii == "$"
        "“", "”" -> ascii == "\""
        "‘", "’" -> ascii == "'"
        "《", "〈" -> ascii == "<"
        "》", "〉" -> ascii == ">"
        "「", "『", "【" -> ascii == "[" || ascii == "{"
        "」", "』", "】" -> ascii == "]" || ascii == "}"
        else -> false
    }
}

internal fun areTextPartners(a: String, b: String): Boolean =
    a == b || isAsciiPartner(a, b) || isAsciiPartner(b, a)

internal fun isExplicitKeyAction(action: KeyCommand?, keyValue: String, hasExplicitAction: Boolean): Boolean {
    if (!hasExplicitAction || action == null) return false
    if (!isTextCommandType(action.type)) return true
    val v = action.value
    return !v.isNullOrEmpty() && v != keyValue
}

internal fun isSingleAsciiLetter(text: String?): Boolean {
    if (text == null || text.length != 1) return false
    val c = text[0]
    return c in 'A'..'Z' || c in 'a'..'z'
}

internal fun isSingleHintScalar(hint: String?): Boolean {
    if (hint == null || hint.isBlank()) return false
    var count = 0
    var i = 0
    while (i < hint.length) {
        val cp = Character.codePointAt(hint, i)
        if (cp != 0xFE0E && cp != 0xFE0F) {
            count++
            if (count > 1) return false
        }
        i += Character.charCount(cp)
    }
    return count == 1
}

internal fun normalizeDispatchedKeyCommand(command: KeyCommand, isBackspaceKey: Boolean): KeyCommand {
    if (isBackspaceKey && command.type == KeyCommandTypes.EDIT && command.value == "clearAll") {
        return KeyCommand(KeyCommandTypes.BACKSPACE_GESTURE, "deleteAll", "1")
    }
    return command
}

internal fun resolveTapCommand(key: KeySpec, english: Boolean, isSymbolLayer: Boolean): KeyCommand {
    if (english) {
        key.asciiAction?.let { return it }
        key.asciiValue?.takeIf { it.isNotEmpty() }?.let {
            return if (isSymbolLayer) KeyCommand.directInput(it) else KeyCommand.input(it)
        }
        if (isSymbolLayer) {
            if (key.hasExplicitAction) {
                if (!isTextCommandType(key.action.type) || isExplicitKeyAction(key.action, key.value, true)) {
                    return key.action
                }
            }
            return KeyCommand.directInput(key.value)
        }
        return key.action
    }
    val isTextKey = !key.hasExplicitAction || isTextCommandType(key.action.type)
    if (isSymbolLayer && isTextKey) {
        if (isExplicitKeyAction(key.action, key.value, key.hasExplicitAction)) {
            return key.action
        }
        return KeyCommand.directInput(key.value)
    }
    if (isExplicitKeyAction(key.action, key.value, key.hasExplicitAction)) {
        return key.action
    }
    key.rimeValue?.takeIf { it.isNotEmpty() }?.let { return KeyCommand.rimeInput(it, key.value) }
    key.asciiValue?.takeIf { it.isNotEmpty() && it != key.value && isAsciiPartner(key.value, it) }?.let {
        return KeyCommand.rimeInput(it, key.value)
    }
    if (key.hasExplicitAction && !key.action.value.isNullOrEmpty()) {
        return key.action
    }
    return KeyCommand.input(key.value)
}

internal fun resolveStackItemCommand(item: KeyStackItem, english: Boolean, isSymbolLayer: Boolean): KeyCommand {
    val itemValue = item.value ?: item.label
    if (english) {
        item.asciiAction?.let { return it }
        item.asciiValue?.takeIf { it.isNotEmpty() }?.let {
            return if (isSymbolLayer) KeyCommand.directInput(it) else KeyCommand.input(it)
        }
        if (isSymbolLayer) {
            val action = item.action
            if (action != null && (!isTextCommandType(action.type) || isExplicitKeyAction(action, itemValue, true))) {
                return action
            }
            return KeyCommand.directInput(itemValue)
        }
        item.action?.let { return it }
        return KeyCommand.input(itemValue)
    }
    val isTextItem = item.action == null || isTextCommandType(item.action.type)
    if (isSymbolLayer && isTextItem) {
        if (isExplicitKeyAction(item.action, itemValue, item.action != null)) {
            return item.action!!
        }
        return KeyCommand.directInput(itemValue)
    }
    if (isExplicitKeyAction(item.action, itemValue, item.action != null)) {
        return item.action!!
    }
    item.rimeValue?.takeIf { it.isNotEmpty() }?.let { return KeyCommand.rimeInput(it, itemValue) }
    item.asciiValue?.takeIf { it.isNotEmpty() && it != itemValue && isAsciiPartner(itemValue, it) }?.let {
        return KeyCommand.rimeInput(it, itemValue)
    }
    if (item.action != null && !item.action.value.isNullOrEmpty()) {
        return item.action
    }
    return KeyCommand.input(itemValue)
}

internal fun commandsMatchForAlternate(a: KeyCommand, b: KeyCommand): Boolean {
    if (isTextCommandType(a.type) && isTextCommandType(b.type)) {
        return areTextPartners(a.value.orEmpty(), b.value.orEmpty())
    }
    return a.type == b.type && a.value == b.value
}

internal fun editAlternateDisplayLabel(command: KeyCommand): String? {
    if (command.type != KeyCommandTypes.EDIT) return null
    return when (command.value) {
        "selectAll" -> "全选"
        "toggleSelection" -> "切换选区"
        "copy" -> "复制"
        "cut" -> "剪切"
        "paste" -> "粘贴"
        "lineStart" -> "移至行首"
        "lineEnd" -> "移至行尾"
        "cursorLeft" -> "光标左移"
        "cursorRight" -> "光标右移"
        "cursorUp" -> "光标上移"
        "cursorDown" -> "光标下移"
        "clearAll" -> "清空内容"
        "tab" -> "制表符"
        else -> null
    }
}

internal fun resolveExplicitAlternates(
    key: KeySpec,
    english: Boolean,
    isSymbolLayer: Boolean,
    shiftActive: Boolean = false,
    chordComposer: Boolean = false,
    fallbackLabel: String = key.label,
): List<Pair<String, KeyCommand>> {
    val source = if (english && key.asciiAlternates.isNotEmpty()) {
        key.asciiAlternates
    } else {
        key.alternates
    }
    val configuredLp = (if (english) key.asciiLongPress else null) ?: key.longPress
    val modeAction = resolveTapCommand(key, english, isSymbolLayer)
    if (source.isEmpty()) {
        val isBackspace = modeAction.type == KeyCommandTypes.BACKSPACE
        val hasLegacyLongPress = configuredLp != null || (!isBackspace && !key.hint.isNullOrBlank())
        if (!hasLegacyLongPress) return emptyList()
        val command = longPressCommand(key, english, modeAction).applyingShift(shiftActive, chordComposer)
        val label = editAlternateDisplayLabel(command)
            ?: command.value?.takeIf { it.isNotEmpty() }
            ?: key.hint
            ?: fallbackLabel
        return listOf(label to command)
    }
    val options = source.map { alternate ->
        val text = alternate.value ?: alternate.rimeValue ?: alternate.label
        val command = when {
            alternate.hasExplicitAction -> alternate.action
            !english && alternate.rimeValue != null -> alternate.action
            isSymbolLayer -> KeyCommand.directInput(text)
            else -> KeyCommand.input(text)
        }
        alternate.label to command.applyingShift(shiftActive, chordComposer)
    }.toMutableList()
    if (configuredLp != null) {
        val lpCommand = configuredLp.applyingShift(shiftActive, chordComposer)
        if (options.none { (_, cmd) -> commandsMatchForAlternate(cmd, lpCommand) }) {
            val label = editAlternateDisplayLabel(lpCommand)
                ?: lpCommand.value?.takeIf { it.isNotEmpty() }
                ?: key.hint
                ?: fallbackLabel
            options.add(0, label to lpCommand)
        }
    }
    return options
}

internal fun hasConfiguredBackspaceLongPress(key: KeySpec, english: Boolean): Boolean =
    (english && key.asciiLongPress != null) ||
        key.longPress != null ||
        key.alternates.isNotEmpty() ||
        (english && key.asciiAlternates.isNotEmpty())

internal fun hasConfiguredKeyLongPress(key: KeySpec, english: Boolean): Boolean =
    key.longPress != null ||
        (english && key.asciiLongPress != null) ||
        !key.hint.isNullOrBlank() ||
        key.alternates.isNotEmpty() ||
        (english && key.asciiAlternates.isNotEmpty())

internal fun isDefaultSpaceLabel(label: String, weight: Float): Boolean {
    val trimmed = label.trim()
    if (trimmed.isEmpty() || trimmed == "空格" || trimmed == "スペース" || trimmed.equals("space", ignoreCase = true)) {
        return true
    }
    return trimmed == "空白" && weight >= 1.5f
}

private val defaultEnterLabelSet = setOf("\u21B5", "\u21A9", "\u23CE", "换行", "回车", "确认", "发送")
private val defaultModeLabelSet = setOf("中", "英", "En", "en", "EN", "中/英", "中/En")

internal fun isDefaultEnterLabel(label: String): Boolean {
    val cleaned = KeytaoEditIcons.stripVariationSelectors(label)
    return cleaned.isEmpty() ||
        cleaned in defaultEnterLabelSet ||
        cleaned.equals("return", ignoreCase = true) ||
        cleaned.equals("enter", ignoreCase = true)
}

internal fun isDefaultModeLabel(label: String): Boolean {
    val cleaned = KeytaoEditIcons.stripVariationSelectors(label)
    return cleaned.isEmpty() || cleaned in defaultModeLabelSet
}

internal fun isDefaultFunctionKeyLabel(actionType: String, label: String): Boolean {
    val cleaned = KeytaoEditIcons.stripVariationSelectors(label)
    return when (actionType) {
        KeyCommandTypes.ENTER -> isDefaultEnterLabel(label)
        KeyCommandTypes.MODE -> cleaned.isEmpty() || cleaned in defaultModeLabelSet
        KeyCommandTypes.SHIFT -> cleaned.isEmpty() || KeytaoTablerIcons.isShiftSign(cleaned)
        KeyCommandTypes.BACKSPACE -> cleaned.isEmpty() || cleaned == "\u232B"
        KeyCommandTypes.KEYBOARD_PICKER -> cleaned.isEmpty() || cleaned == "\uD83C\uDF10"
        KeyCommandTypes.DISMISS_KEYBOARD -> cleaned.isEmpty() || cleaned == "\u25BE" || cleaned == "\u2304"
        else -> false
    }
}

internal fun showsCustomFunctionKeyText(key: KeySpec, actionType: String, rawLabel: String): Boolean {
    if (key.icon == "label") return true
    if (key.icon == "outline" || key.icon == "filled") return false
    return !isDefaultFunctionKeyLabel(actionType, rawLabel)
}

internal fun shouldUseShiftIcon(key: KeySpec, label: String): Boolean =
    !showsCustomFunctionKeyText(key, KeyCommandTypes.SHIFT, label)

internal fun shouldUseBackspaceIcon(key: KeySpec, label: String): Boolean =
    !showsCustomFunctionKeyText(key, KeyCommandTypes.BACKSPACE, label)

internal fun labelForKeyMode(key: KeySpec, english: Boolean): String =
    if (english) key.asciiLabel ?: key.label else key.label

internal fun resolveKeyDisplayLabel(
    key: KeySpec,
    command: KeyCommand,
    english: Boolean,
    shiftState: KeyboardShiftState,
    schemaName: String,
    enterLabelOverride: String?,
    usesCategorizedSymbolKeyboard: Boolean,
    emojiSearchEnglish: Boolean,
    modeHintEnglishText: String,
    modeHintChineseText: String,
    defaultModeLabels: Set<String> = defaultModeLabelSet,
    chordComposer: Boolean = false,
): String {
    val rawLabel = labelForKeyMode(key, english)
    if (command.type == KeyCommandTypes.SHIFT) {
        if (!showsCustomFunctionKeyText(key, KeyCommandTypes.SHIFT, rawLabel) && KeytaoTablerIcons.isShiftSign(rawLabel)) {
            return if (shiftState == KeyboardShiftState.LOCKED) KeytaoTablerIcons.FALLBACK_CAPS_LOCK else rawLabel
        }
        return rawLabel
    }
    if (command.type == KeyCommandTypes.ENTER) {
        if (enterLabelOverride != null && !showsCustomFunctionKeyText(key, KeyCommandTypes.ENTER, rawLabel)) {
            return enterLabelOverride
        }
        return rawLabel
    }
    if (command.type == KeyCommandTypes.SPACE) {
        if (usesCategorizedSymbolKeyboard) return rawLabel
        if (emojiSearchEnglish) return "English"
        if (isDefaultSpaceLabel(rawLabel, key.weight)) {
            return schemaName.ifBlank { rawLabel }
        }
        return rawLabel
    }
    if (command.type == KeyCommandTypes.MODE) {
        val customText = key.icon == "label" ||
            (key.icon != "outline" && key.icon != "filled" &&
                rawLabel.trim().isNotEmpty() && rawLabel.trim() !in defaultModeLabels)
        if (customText && rawLabel.isNotEmpty()) {
            return rawLabel
        }
        val targetEnglish = when (command.value?.lowercase()) {
            "chinese" -> false
            "ascii", "english" -> true
            else -> english
        }
        val modeText = if (targetEnglish) modeHintEnglishText else modeHintChineseText
        return modeText.ifBlank { if (targetEnglish) "英" else "中" }
    }
    val canCaseFold = command.type == KeyCommandTypes.INPUT ||
        (chordComposer && command.type == KeyCommandTypes.RIME_INPUT)
    return if (shiftState != KeyboardShiftState.OFF && canCaseFold && isSingleAsciiLetter(command.value)) {
        rawLabel.uppercase()
    } else {
        rawLabel
    }
}

internal fun resolveKeyAccessibilityLabel(
    key: KeySpec,
    command: KeyCommand,
    displayLabel: String,
    english: Boolean,
    shiftState: KeyboardShiftState,
    temporaryEnglishActive: Boolean,
    enterLabelOverride: String?,
    voiceInputOffered: Boolean,
    modeIconActive: Boolean,
): String {
    val declared = key.accessibilityLabel?.takeIf(String::isNotBlank)
    val rawLabel = labelForKeyMode(key, english)
    val customFnText = showsCustomFunctionKeyText(key, command.type, rawLabel) && rawLabel.isNotBlank()
    return when (command.type) {
        KeyCommandTypes.BACKSPACE -> if (customFnText) declared ?: rawLabel else declared ?: "退格"
        KeyCommandTypes.ENTER -> if (customFnText) declared ?: rawLabel else enterLabelOverride ?: declared ?: "回车"
        KeyCommandTypes.SHIFT -> when {
            customFnText -> declared ?: rawLabel
            shiftState == KeyboardShiftState.LOCKED -> "大写锁定"
            shiftState == KeyboardShiftState.ONCE -> "大写，输入一次后关闭"
            temporaryEnglishActive -> "临时英文输入中"
            else -> declared ?: "切换大小写"
        }
        KeyCommandTypes.SPACE -> {
            val base = declared ?: if (!isDefaultSpaceLabel(rawLabel, key.weight) && rawLabel.isNotBlank()) {
                rawLabel
            } else {
                "空格"
            }
            if (voiceInputOffered) "$base，长按语音输入" else base
        }
        KeyCommandTypes.MODE -> if (customFnText) {
            declared ?: rawLabel
        } else {
            declared ?: if (modeIconActive) {
                val targetEnglish = when (command.value?.lowercase()) {
                    "chinese" -> false
                    "ascii", "english" -> true
                    else -> english
                }
                if (targetEnglish) "英文" else "中文"
            } else {
                displayLabel.ifBlank { rawLabel }.ifBlank { if (english) "英文" else "中文" }
            }
        }
        KeyCommandTypes.KEYBOARD_PICKER -> if (customFnText) declared ?: rawLabel else declared ?: "切换键盘"
        KeyCommandTypes.DISMISS_KEYBOARD -> if (customFnText) declared ?: rawLabel else declared ?: "收起键盘"
        else -> declared ?: displayLabel.ifBlank { key.label }.ifBlank { "按键" }
    }
}

internal data class ResolvedKeyDrawState(
    val tapCommand: KeyCommand,
    val displayLabel: String,
    val signDraw: KeytaoResolvedSign,
    val isBackspaceKey: Boolean,
    val isSpaceKey: Boolean,
    val hasConfiguredLongPress: Boolean,
    val hasTopHint: Boolean,
    val hasBottomHint: Boolean,
)

internal fun longPressCommand(key: KeySpec, english: Boolean, modeAction: KeyCommand): KeyCommand =
    (if (english) key.asciiLongPress else null)
        ?: key.longPress
        ?: (if (modeAction.type == KeyCommandTypes.BACKSPACE) null else key.hint?.takeIf(::isSingleHintScalar)?.let { KeyCommand.input(it) })
        ?: modeAction

// Left/right have no fallback: the unset side of a half-set key resolves to null (nothing is sent).
internal fun resolveKeyCommand(
    key: KeySpec,
    direction: SwipeDirection,
    english: Boolean,
    flickKeysEnabled: Boolean,
    modeAction: KeyCommand,
): KeyCommand? = when (direction) {
    SwipeDirection.TAP -> modeAction
    SwipeDirection.UP -> key.swipeUp ?: if (modeAction.type == KeyCommandTypes.BACKSPACE) modeAction else longPressCommand(key, english, modeAction)
    SwipeDirection.DOWN -> key.swipeDown ?: if (modeAction.type != KeyCommandTypes.BACKSPACE && flickKeysEnabled) {
        longPressCommand(key, english, modeAction)
    } else {
        modeAction
    }
    SwipeDirection.LEFT -> key.swipeLeft
    SwipeDirection.RIGHT -> key.swipeRight
}

internal fun previewLabelForDirection(
    key: KeySpec,
    direction: SwipeDirection,
    command: KeyCommand,
    displayLabel: String,
    english: Boolean,
): String {
    val slots = key.slots
    val hasFourWaySlots = !english && slots != null &&
        (!slots.centerLeft.isNullOrBlank() || !slots.centerRight.isNullOrBlank())
    return when (direction) {
        SwipeDirection.TAP -> {
            if (!english && command.type == KeyCommandTypes.RIME_INPUT) {
                displayLabel.ifBlank { command.value.orEmpty() }
            } else {
                command.value?.takeIf { it.isNotEmpty() } ?: displayLabel
            }
        }
        SwipeDirection.LEFT -> {
            slots?.centerLeft?.takeIf { !english && it.isNotBlank() }
                ?: matchingAlternateLabel(key, command, english)
                ?: command.value?.takeIf { it.isNotEmpty() }
                ?: displayLabel
        }
        SwipeDirection.RIGHT -> {
            slots?.centerRight?.takeIf { !english && it.isNotBlank() }
                ?: matchingAlternateLabel(key, command, english)
                ?: command.value?.takeIf { it.isNotEmpty() }
                ?: displayLabel
        }
        SwipeDirection.UP -> {
            (if (hasFourWaySlots) slots.topCenter?.takeIf { it.isNotBlank() } else null)
                ?: (if (!english && command.type == KeyCommandTypes.RIME_INPUT) matchingAlternateLabel(key, command, english) else null)
                ?: command.value?.takeIf { it.isNotEmpty() }
                ?: displayLabel
        }
        SwipeDirection.DOWN -> {
            (if (hasFourWaySlots) slots.bottomCenter?.takeIf { it.isNotBlank() } else null)
                ?: (if (!english && command.type == KeyCommandTypes.RIME_INPUT) matchingAlternateLabel(key, command, english) else null)
                ?: command.value?.takeIf { it.isNotEmpty() }
                ?: displayLabel
        }
    }
}

private fun matchingAlternateLabel(key: KeySpec, command: KeyCommand, english: Boolean): String? {
    val source = if (english && key.asciiAlternates.isNotEmpty()) key.asciiAlternates else key.alternates
    return source.firstOrNull { alt ->
        alt.action == command ||
            (command.type == KeyCommandTypes.RIME_INPUT && alt.rimeValue != null && alt.rimeValue == command.value) ||
            (command.value != null && alt.value == command.value)
    }?.label
}

internal data class ClipboardSuggestionOffer(
    val text: String,
    val timestamp: Long,
)

internal enum class ClipboardCaptureSource {
    CLIP_CHANGED,
    EXISTING_CLIP,
}

internal data class ClipboardRecordDecisionInput(
    val configLoaded: Boolean,
    val historyEnabled: Boolean,
    val hideSensitive: Boolean,
    val inputViewShown: Boolean,
    val hasActiveEditor: Boolean,
    val sensitiveField: Boolean,
    val clipMarkedSensitive: Boolean,
    val captureSuppressedFromSensitiveField: Boolean,
    val clearedOrDeletedCurrentClip: Boolean,
    val source: ClipboardCaptureSource,
)

internal fun shouldRecordClipboardNow(input: ClipboardRecordDecisionInput): Boolean {
    if (!input.configLoaded || !input.historyEnabled) return false
    if (input.hideSensitive) {
        // While hidden with no active editor, the last field must not decide.
        // If the service knows a sensitive field is still focused (even without a keyboard),
        // take the stricter choice and do not record.
        val activeSensitiveField = (input.inputViewShown || input.hasActiveEditor) && input.sensitiveField
        if (activeSensitiveField) return false
        if (input.clipMarkedSensitive) return false
        if (input.source == ClipboardCaptureSource.EXISTING_CLIP && input.captureSuppressedFromSensitiveField) {
            return false
        }
    }
    if (input.source == ClipboardCaptureSource.EXISTING_CLIP && input.clearedOrDeletedCurrentClip) {
        return false
    }
    return true
}

internal fun shouldReadClipboardForRecording(
    configLoaded: Boolean,
    historyEnabled: Boolean,
    hideSensitive: Boolean,
    inputViewShown: Boolean,
    hasActiveEditor: Boolean,
    sensitiveField: Boolean,
    captureSuppressedFromSensitiveField: Boolean,
    source: ClipboardCaptureSource,
): Boolean = shouldRecordClipboardNow(
    ClipboardRecordDecisionInput(
        configLoaded = configLoaded,
        historyEnabled = historyEnabled,
        hideSensitive = hideSensitive,
        inputViewShown = inputViewShown,
        hasActiveEditor = hasActiveEditor,
        sensitiveField = sensitiveField,
        clipMarkedSensitive = false,
        captureSuppressedFromSensitiveField = captureSuppressedFromSensitiveField,
        clearedOrDeletedCurrentClip = false,
        source = source,
    ),
)

internal enum class ClipboardDescriptionAction {
    READ,
    SKIP_SENSITIVE,
    SKIP_UNCHANGED,
    SKIP_EMPTY,
}

internal fun evaluateClipboardDescription(
    hasDescription: Boolean,
    markedSensitive: Boolean,
    hideSensitive: Boolean,
    clipTimestamp: Long,
    lastObservedTimestamp: Long,
    source: ClipboardCaptureSource,
): ClipboardDescriptionAction {
    if (!hasDescription) return ClipboardDescriptionAction.SKIP_EMPTY
    if (hideSensitive && markedSensitive) return ClipboardDescriptionAction.SKIP_SENSITIVE
    if (source == ClipboardCaptureSource.EXISTING_CLIP &&
        clipTimestamp > 0L &&
        lastObservedTimestamp > 0L &&
        clipTimestamp == lastObservedTimestamp
    ) {
        return ClipboardDescriptionAction.SKIP_UNCHANGED
    }
    return ClipboardDescriptionAction.READ
}

/** A new copy ends the marks of deleted entries, also when it brings the same content again. */
internal fun isNewClipboardCopy(
    source: ClipboardCaptureSource,
    clipTimestamp: Long,
    lastObservedTimestamp: Long,
): Boolean =
    if (clipTimestamp > 0L && lastObservedTimestamp > 0L) clipTimestamp != lastObservedTimestamp
    else source == ClipboardCaptureSource.CLIP_CHANGED

internal fun shouldCaptureExistingClipboardAfterRestore(
    configLoaded: Boolean,
    historyEnabled: Boolean,
    hideSensitive: Boolean,
    inputViewShown: Boolean,
    hasActiveEditor: Boolean,
    sensitiveField: Boolean,
    captureSuppressedFromSensitiveField: Boolean,
): Boolean = shouldReadClipboardForRecording(
    configLoaded = configLoaded,
    historyEnabled = historyEnabled,
    hideSensitive = hideSensitive,
    inputViewShown = inputViewShown,
    hasActiveEditor = hasActiveEditor,
    sensitiveField = sensitiveField,
    captureSuppressedFromSensitiveField = captureSuppressedFromSensitiveField,
    source = ClipboardCaptureSource.EXISTING_CLIP,
)

internal fun isCoercedUriText(
    text: String,
    uriString: String?,
    uriScheme: String?,
    mimeType: String?,
): Boolean {
    if (uriString == null) return false
    if (mimeType != null && !mimeType.startsWith("text/")) return true
    val trimmedText = text.trim()
    val trimmedUri = uriString.trim()
    val isContentScheme = uriScheme?.equals("content", ignoreCase = true) == true ||
        trimmedUri.startsWith("content:", ignoreCase = true)
    return isContentScheme && trimmedText == trimmedUri
}

internal const val CLIPBOARD_PREVIEW_MAX_CODE_POINTS = 120

/**
 * Builds a single-line bounded preview (up to [maxCodePoints] Unicode code points,
 * runs of whitespace collapsed into a single space, trimmed) without scanning past
 * the cap on huge clipboard strings.
 */
internal fun buildClipboardPreview(
    text: String,
    maxCodePoints: Int = CLIPBOARD_PREVIEW_MAX_CODE_POINTS,
): String {
    if (text.isEmpty() || maxCodePoints <= 0) return ""
    val sb = StringBuilder(minOf(text.length, maxCodePoints))
    var count = 0
    var pendingSpace = false
    var i = 0
    val len = text.length
    while (i < len) {
        val cp = text.codePointAt(i)
        i += Character.charCount(cp)
        if (Character.isWhitespace(cp)) {
            if (count > 0) pendingSpace = true
            continue
        }
        if (pendingSpace) {
            if (count >= maxCodePoints) break
            sb.append(' ')
            count++
            pendingSpace = false
        }
        if (count >= maxCodePoints) break
        sb.appendCodePoint(cp)
        count++
    }
    return sb.toString()
}

/**
 * Bounded persistent set of deleted/cleared content fingerprints.
 * Deleted items stay deleted until the clipboard changes to other content.
 */
internal class ClipboardDeletedMarks(
    val capacity: Int = 64,
) {
    private val marks = LinkedHashSet<String>()

    val size: Int get() = marks.size

    fun isEmpty(): Boolean = marks.isEmpty()

    fun isDeleted(fingerprint: String): Boolean = fingerprint in marks

    fun markDeleted(fingerprint: String): Boolean {
        if (fingerprint.isBlank() || capacity <= 0) return false
        val removed = marks.remove(fingerprint)
        marks.add(fingerprint)
        trimToCapacity()
        return !removed
    }

    fun markDeletedAll(fingerprints: Iterable<String>): Boolean {
        var changed = false
        for (fp in fingerprints) {
            if (markDeleted(fp)) changed = true
        }
        return changed
    }

    fun clear(): Boolean {
        if (marks.isEmpty()) return false
        marks.clear()
        return true
    }

    fun snapshot(): List<String> = marks.toList()

    fun restore(values: Iterable<String>) {
        marks.clear()
        for (fp in values) {
            if (fp.isNotBlank()) marks.add(fp)
        }
        trimToCapacity()
    }

    private fun trimToCapacity() {
        while (marks.size > capacity) {
            val it = marks.iterator()
            if (it.hasNext()) {
                it.next()
                it.remove()
            } else {
                break
            }
        }
    }
}

internal fun clipboardItemTimestamp(baseTimestamp: Long, index: Int): Long =
    if (index <= 0) baseTimestamp else (baseTimestamp - index).coerceAtLeast(1L)

internal class PendingClipboardQueue<T>(
    val capacity: Int = 50,
) {
    private val queue = ArrayDeque<T>()

    val size: Int get() = queue.size

    fun isEmpty(): Boolean = queue.isEmpty()

    /** Enqueues [item], returning the oldest evicted item if the queue was at capacity. */
    fun enqueue(item: T): T? {
        if (capacity <= 0) return item
        var evicted: T? = null
        while (queue.size >= capacity) {
            evicted = queue.removeFirst()
        }
        queue.addLast(item)
        return evicted
    }

    fun drain(): List<T> {
        if (queue.isEmpty()) return emptyList()
        val drained = queue.toList()
        queue.clear()
        return drained
    }

    fun clear() {
        queue.clear()
    }
}

internal fun shouldShowClipboardHistory(hideSensitive: Boolean, sensitiveField: Boolean): Boolean =
    !hideSensitive || !sensitiveField

internal fun shouldRecordClipboard(historyEnabled: Boolean, hideSensitive: Boolean, sensitiveField: Boolean): Boolean =
    historyEnabled && shouldShowClipboardHistory(hideSensitive, sensitiveField)

internal fun shouldSuggestClipboard(
    historyEnabled: Boolean,
    suggestionEnabled: Boolean,
    hideSensitive: Boolean,
    sensitiveField: Boolean,
): Boolean = suggestionEnabled && shouldRecordClipboard(historyEnabled, hideSensitive, sensitiveField)

internal fun shouldOfferClipboardSuggestion(
    text: String,
    timestamp: Long,
    now: Long,
    lastOffered: ClipboardSuggestionOffer?,
    windowMs: Long,
): Boolean {
    if (text.isBlank()) return false
    if (lastOffered?.text == text && (timestamp <= 0L || lastOffered.timestamp == timestamp)) {
        return false
    }
    if (timestamp <= 0L) return lastOffered?.text != text
    return now - timestamp in 0L..windowMs
}

internal fun selectClipboardSuggestionOffers(
    items: List<StoredClipboardItem>,
    now: Long,
    windowMs: Long,
    consumedKeys: Set<Pair<String, Long>>,
    maxCount: Int = 5,
    mediaCommitAccepted: (String?) -> Boolean = { false },
): List<StoredClipboardItem> {
    if (maxCount <= 0 || windowMs <= 0L) return emptyList()
    return items
        .asSequence()
        .filter { item ->
            item.timestamp > 0L &&
                (now - item.timestamp) in 0L..windowMs &&
                (item.key to item.timestamp) !in consumedKeys &&
                if (item.isMedia) {
                    item.mime?.startsWith("image/") == true && mediaCommitAccepted(item.mime)
                } else {
                    !item.text.isNullOrBlank()
                }
        }
        .sortedByDescending { it.timestamp }
        .take(maxCount)
        .toList()
}

internal fun formatClipboardRelativeTime(
    timestampMs: Long,
    nowMs: Long,
    timeZone: TimeZone = TimeZone.getDefault(),
): String {
    if (timestampMs <= 0L) return ""
    val diffMs = nowMs - timestampMs
    if (diffMs < -5_000L) return ""
    if (diffMs < 60_000L) return "刚刚"
    if (diffMs < 3_600_000L) return "${diffMs / 60_000L} 分钟前"
    val cal = Calendar.getInstance(timeZone)
    cal.timeInMillis = nowMs
    val nowYear = cal.get(Calendar.YEAR)
    val nowDayOfYear = cal.get(Calendar.DAY_OF_YEAR)
    cal.add(Calendar.DAY_OF_YEAR, -1)
    val yesterdayYear = cal.get(Calendar.YEAR)
    val yesterdayDayOfYear = cal.get(Calendar.DAY_OF_YEAR)
    cal.timeInMillis = timestampMs
    val tsYear = cal.get(Calendar.YEAR)
    val tsDayOfYear = cal.get(Calendar.DAY_OF_YEAR)
    if (nowYear == tsYear && nowDayOfYear == tsDayOfYear) {
        return "${(diffMs / 3_600_000L).coerceAtLeast(1L)} 小时前"
    }
    if (yesterdayYear == tsYear && yesterdayDayOfYear == tsDayOfYear) {
        return "昨天"
    }
    val month = cal.get(Calendar.MONTH) + 1
    val day = cal.get(Calendar.DAY_OF_MONTH)
    return if (nowYear == tsYear) "${month}月${day}日" else "$tsYear/$month/$day"
}

internal fun shouldShowClipboardSuggestionBar(
    hasCandidates: Boolean,
    hasComposition: Boolean,
    hasBackspacePreview: Boolean,
    expanded: Boolean,
    hasSuggestions: Boolean,
): Boolean = !hasCandidates && !hasComposition && !hasBackspacePreview && !expanded && hasSuggestions

internal data class ClipboardChipSurface(
    val fill: KeytaoRgba,
    val borderColor: KeytaoRgba,
    val borderWidthDp: Float,
    val cornerRadiusDp: Float,
    val foreground: KeytaoRgba,
    val compositedFill: KeytaoRgba,
)

/**
 * Resolves a guaranteed-visible chip surface for clipboard suggestion chips.
 * When the theme's toolbar button surface is transparent, falls back to the
 * theme's key surface (with its border), then space-key surface (for frameless
 * themes such as `blank`), and finally a readable translucent scrim.
 */
internal fun resolveClipboardChipSurface(
    toolbarButtonBg: KeytaoRgba,
    toolbarButtonBorder: KeytaoRgba,
    toolbarButtonBorderWidthDp: Float,
    toolbarPressedBg: KeytaoRgba,
    toolbarActiveBorder: KeytaoRgba,
    toolbarCornerRadiusDp: Float,
    toolbarForeground: KeytaoRgba,
    toolbarSelectedForeground: KeytaoRgba,
    keyBg: KeytaoRgba,
    keyPressedBg: KeytaoRgba,
    keyBorder: KeytaoRgba,
    keyBorderWidthDp: Float,
    keyCornerRadiusDp: Float,
    keyForeground: KeytaoRgba,
    spaceKeyBg: KeytaoRgba,
    spaceKeyPressedBg: KeytaoRgba,
    spaceKeyBorder: KeytaoRgba,
    spaceKeyBorderWidthDp: Float,
    barBackground: KeytaoRgba,
    pressed: Boolean,
): ClipboardChipSurface {
    val idleBg: KeytaoRgba
    val activeBg: KeytaoRgba
    val border: KeytaoRgba
    val borderWidth: Float
    val cornerRadius: Float
    when {
        toolbarButtonBg.alpha > 0 -> {
            idleBg = toolbarButtonBg
            activeBg = if (toolbarPressedBg.alpha > 0) darkenRgba(toolbarPressedBg, 0.14f) else darkenRgba(toolbarButtonBg, 0.14f)
            border = if (pressed && toolbarActiveBorder.alpha > 0) toolbarActiveBorder else toolbarButtonBorder
            borderWidth = toolbarButtonBorderWidthDp
            cornerRadius = toolbarCornerRadiusDp
        }
        keyBg.alpha > 0 -> {
            idleBg = keyBg
            activeBg = when {
                keyPressedBg.alpha > 0 -> darkenRgba(keyPressedBg, 0.08f)
                toolbarPressedBg.alpha > 0 -> darkenRgba(toolbarPressedBg, 0.14f)
                else -> darkenRgba(keyBg, 0.12f)
            }
            border = keyBorder
            borderWidth = keyBorderWidthDp
            cornerRadius = if (toolbarCornerRadiusDp > 0f) toolbarCornerRadiusDp else keyCornerRadiusDp
        }
        spaceKeyBg.alpha > 0 -> {
            idleBg = spaceKeyBg
            activeBg = when {
                spaceKeyPressedBg.alpha > 0 -> darkenRgba(spaceKeyPressedBg, 0.08f)
                toolbarPressedBg.alpha > 0 -> darkenRgba(toolbarPressedBg, 0.14f)
                else -> darkenRgba(spaceKeyBg, 0.12f)
            }
            border = spaceKeyBorder
            borderWidth = spaceKeyBorderWidthDp
            cornerRadius = if (toolbarCornerRadiusDp > 0f) toolbarCornerRadiusDp else keyCornerRadiusDp
        }
        else -> {
            idleBg = if (toolbarPressedBg.alpha > 0) toolbarPressedBg else toolbarForeground.copy(alpha = 28)
            activeBg = darkenRgba(idleBg, 0.14f)
            border = toolbarForeground.copy(alpha = 36)
            borderWidth = 1f
            cornerRadius = if (toolbarCornerRadiusDp > 0f) toolbarCornerRadiusDp else keyCornerRadiusDp
        }
    }
    val fill = if (pressed) activeBg else idleBg
    val composited = KeytaoColorMath.compositeOver(fill, barBackground)
    val fg = KeytaoColorMath.readableForeground(
        preferred = toolbarForeground,
        over = composited,
        fallbacks = listOf(keyForeground, toolbarSelectedForeground),
        minRatio = 4.5,
    )
    return ClipboardChipSurface(
        fill = fill,
        borderColor = border,
        borderWidthDp = borderWidth,
        cornerRadiusDp = cornerRadius,
        foreground = fg,
        compositedFill = composited,
    )
}

internal data class ClippedRectBounds(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
)

internal fun clipRectToViewport(
    left: Float,
    top: Float,
    right: Float,
    bottom: Float,
    viewportLeft: Float,
    viewportTop: Float,
    viewportRight: Float,
    viewportBottom: Float,
    minVisiblePx: Float = 1f,
): ClippedRectBounds? {
    val l = maxOf(left, viewportLeft)
    val t = maxOf(top, viewportTop)
    val r = minOf(right, viewportRight)
    val b = minOf(bottom, viewportBottom)
    if (r - l <= minVisiblePx || b - t <= minVisiblePx) return null
    return ClippedRectBounds(l, t, r, b)
}

internal fun nextClipboardSuggestionScrollOffset(
    currentScrollX: Float,
    maxScrollX: Float,
    viewportWidth: Float,
    minStepPx: Float,
    forward: Boolean,
): Float {
    if (maxScrollX <= 0f) return 0f
    val step = maxOf(minStepPx, viewportWidth)
    val delta = if (forward) step else -step
    return (currentScrollX + delta).coerceIn(0f, maxScrollX)
}

/**
 * Ensures a tap on the clipboard suggestion strip never hits a chip that has
 * just slid under the finger due to expiry, live insertion, or removal.
 */
internal class ClipboardSuggestionTouchGuard(
    private val shiftLockoutMs: Long = 240L,
) {
    private var pressedChipId: String? = null
    private var pressedChipLeftPx: Float = 0f
    private var lastShiftMs: Long = -10_000L

    fun recordShift(nowMs: Long) {
        lastShiftMs = nowMs
        pressedChipId = null
    }

    fun invalidatePress() {
        pressedChipId = null
    }

    /**
     * Handles OS touch cancellation (`ACTION_CANCEL`). Invalidates any active press
     * and returns `true` if a deferred expiry prune must run immediately.
     */
    fun onTouchCancelled(prunePending: Boolean): Boolean {
        invalidatePress()
        return prunePending
    }

    fun beginPress(chipId: String, chipLeftPx: Float, nowMs: Long): Boolean {
        if (nowMs - lastShiftMs in 0L until shiftLockoutMs) {
            pressedChipId = null
            return false
        }
        pressedChipId = chipId
        pressedChipLeftPx = chipLeftPx
        return true
    }

    fun canActivate(chipId: String, currentChipLeftPx: Float, positionTolerancePx: Float = 2f): Boolean {
        val active = pressedChipId == chipId && abs(currentChipLeftPx - pressedChipLeftPx) <= positionTolerancePx
        pressedChipId = null
        return active
    }
}

/**
 * Atomically replaces the geometry consumed by touch hit-testing. Views rebuild
 * this store during layout/state changes, so a touch never observes a partially
 * rebuilt or previous-frame list.
 */
internal class ImmediateHitLayout<Element> {
    private var snapshot: List<Element> = emptyList()

    val items: List<Element>
        get() = snapshot

    fun rebuild(next: List<Element>) {
        snapshot = next
    }

    fun firstOrNull(predicate: (Element) -> Boolean): Element? = snapshot.firstOrNull(predicate)

    fun firstIndexOrNull(predicate: (Element) -> Boolean): Int? {
        return snapshot.indexOfFirst(predicate).takeIf { it >= 0 }
    }
}

internal class PerPointerBounceTracker<PointerId> {
    private data class PreviousUp(
        val eventTimeMs: Long,
        val xDp: Float,
        val yDp: Float,
    )

    private val previousUps = mutableMapOf<PointerId, PreviousUp>()
    private val bouncedPointers = mutableSetOf<PointerId>()

    fun isBounceDown(pointerId: PointerId, eventTimeMs: Long, xDp: Float, yDp: Float): Boolean {
        val previousUp = previousUps[pointerId]
        val isBounce = previousUp != null && KeytaoImeInteractionTuning.isBounceDown(
            sinceLastUpMs = eventTimeMs - previousUp.eventTimeMs,
            distanceFromLastUpDp = kotlin.math.hypot(xDp - previousUp.xDp, yDp - previousUp.yDp),
        )
        if (isBounce) {
            bouncedPointers.add(pointerId)
        } else {
            bouncedPointers.remove(pointerId)
        }
        return isBounce
    }

    fun recordUp(pointerId: PointerId, eventTimeMs: Long, xDp: Float, yDp: Float): Boolean {
        previousUps[pointerId] = PreviousUp(eventTimeMs, xDp, yDp)
        return bouncedPointers.remove(pointerId)
    }

    fun cancel(pointerId: PointerId) {
        bouncedPointers.remove(pointerId)
    }

    fun reset() {
        previousUps.clear()
        bouncedPointers.clear()
    }
}

internal class DoubleSpacePeriodTracker(
    private val timeoutMs: Long = KeytaoImeInteractionTuning.DOUBLE_SPACE_PERIOD_TIMEOUT_MS,
) {
    private var lastEligibleSpaceTimeMs: Long? = null

    fun shouldReplaceSpace(
        nowMs: Long,
        contextBefore: String,
        enabled: Boolean,
        hasComposition: Boolean,
    ): Boolean {
        if (!enabled || hasComposition) {
            reset()
            return false
        }
        val previousTime = lastEligibleSpaceTimeMs
        val canReplace = previousTime != null &&
            nowMs - previousTime in 0..timeoutMs &&
            contextBefore.endsWith(" ") &&
            hasDoubleSpaceEligibleSuffix(contextBefore.dropLast(1))
        if (canReplace) {
            reset()
            return true
        }
        lastEligibleSpaceTimeMs = nowMs.takeIf { hasDoubleSpaceEligibleSuffix(contextBefore) }
        return false
    }

    fun reset() {
        lastEligibleSpaceTimeMs = null
    }
}

private fun hasDoubleSpaceEligibleSuffix(text: String): Boolean {
    if (text.isEmpty()) return false
    val codePoint = text.codePointBefore(text.length)
    if (Character.isWhitespace(codePoint) || Character.isSpaceChar(codePoint)) return false
    return Character.getType(codePoint) !in punctuationTypes
}

internal data class CursorGestureUpdate(
    val active: Boolean,
    val stepDelta: Int,
)

internal class AlternateSelectionTracker(
    private val startX: Float,
    private val movementThreshold: Float,
) {
    private var hasMoved = false

    fun selectedIndex(
        x: Float,
        insideSelection: Boolean,
        panelLeft: Float,
        itemWidth: Float,
        itemCount: Int,
    ): Int? {
        if (!insideSelection || itemWidth <= 0f || itemCount <= 0) return null
        if (!hasMoved && kotlin.math.abs(x - startX) <= movementThreshold) return 0
        hasMoved = true
        return ((x - panelLeft) / itemWidth).toInt().coerceIn(0, itemCount - 1)
    }
}

internal fun alternatePanelItemIndex(
    x: Float,
    y: Float,
    panelLeft: Float,
    panelTop: Float,
    panelRight: Float,
    panelBottom: Float,
    itemCount: Int,
): Int? {
    if (itemCount <= 0 || x < panelLeft || x >= panelRight || y < panelTop || y >= panelBottom) {
        return null
    }
    val itemWidth = (panelRight - panelLeft) / itemCount
    if (itemWidth <= 0f) return null
    return ((x - panelLeft) / itemWidth).toInt().coerceIn(0, itemCount - 1)
}

internal class AlternatePanelTapTracker {
    private var tapPointerId: Int? = null
    private var ownerPointerId: Int? = null

    fun begin(tapPointerId: Int, ownerPointerId: Int) {
        this.tapPointerId = tapPointerId
        this.ownerPointerId = ownerPointerId
    }

    fun ownerForTap(pointerId: Int): Int? =
        ownerPointerId.takeIf { tapPointerId == pointerId }

    fun isOwnerControlled(ownerPointerId: Int): Boolean =
        this.ownerPointerId == ownerPointerId && tapPointerId != null

    fun finishTap(pointerId: Int): Int? {
        if (tapPointerId != pointerId) return null
        val owner = ownerPointerId
        clear()
        return owner
    }

    fun clearForPointer(pointerId: Int) {
        if (tapPointerId == pointerId || ownerPointerId == pointerId) {
            clear()
        }
    }

    fun clear() {
        tapPointerId = null
        ownerPointerId = null
    }
}

internal class CursorGestureTracker(
    private val startX: Float,
    private val activationDistance: Float = KeytaoImeInteractionTuning.CURSOR_GESTURE_ACTIVATION_DP,
    private val stepDistance: Float = KeytaoImeInteractionTuning.CURSOR_GESTURE_STEP_DP,
) {
    var active: Boolean = false
        private set

    private var dispatchedSteps = 0

    fun update(x: Float): CursorGestureUpdate {
        val displacement = x - startX
        if (!active && kotlin.math.abs(displacement) + FLOAT_COMPARISON_EPSILON < activationDistance) {
            return CursorGestureUpdate(active = false, stepDelta = 0)
        }
        active = true
        val targetSteps = (displacement / stepDistance).toInt()
        val delta = targetSteps - dispatchedSteps
        dispatchedSteps = targetSteps
        return CursorGestureUpdate(active = true, stepDelta = delta)
    }

    private companion object {
        const val FLOAT_COMPARISON_EPSILON = 0.0001f
    }
}

internal class BackspaceRepeatPolicy(
    private val profile: BackspaceRepeatProfile,
) {
    fun repeatCountAt(holdDurationMs: Long): Int {
        if (holdDurationMs < profile.initialDelayMs) return 0
        return 1 + ((holdDurationMs - profile.initialDelayMs) / profile.intervalMs).toInt()
    }

    fun granularityAt(holdDurationMs: Long): BackspaceDeletionGranularity {
        return if (holdDurationMs >= profile.segmentThresholdMs) {
            BackspaceDeletionGranularity.SEGMENT
        } else {
            BackspaceDeletionGranularity.CHARACTER
        }
    }
}

private enum class DeletionSegmentClass { WHITESPACE, CJK, LATIN, PUNCTUATION, OTHER }

internal fun trailingDeletionSegmentLength(text: String): Int {
    return trailingDeletionSegmentsLength(text, 1).coerceAtLeast(1)
}

internal fun trailingDeletionSegmentsLength(text: String, segmentCount: Int): Int {
    val units = graphemeUnits(text)
    if (units.isEmpty()) return 0
    val limit = segmentCount.coerceAtLeast(1)
    var selectedUnits = 0
    var selectedSegments = 0
    var previousClass: DeletionSegmentClass? = null
    for (unit in units.asReversed()) {
        val currentClass = deletionSegmentClass(unit)
        if (currentClass != previousClass) {
            if (selectedSegments == limit) break
            selectedSegments += 1
            previousClass = currentClass
        }
        selectedUnits += 1
    }
    return selectedUnits
}

internal data class LanguageModeDecision(
    val usesEnglishSchema: Boolean,
    val targetEnglish: Boolean,
)

internal fun resolveEnglishSchemaId(schemas: List<Pair<String, String>>): String? {
    return schemas.firstOrNull { it.first == "easy_en" }?.first
        ?: schemas.firstOrNull { it.first == "english" }?.first
        ?: schemas.firstOrNull {
            it.second.equals("Easy English", ignoreCase = true) ||
                it.second.equals("English", ignoreCase = true)
        }?.first
}

internal fun decideLanguageMode(
    englishMode: String,
    englishSchemaId: String?,
    value: String?,
    currentSchemaId: String?,
    asciiMode: Boolean,
): LanguageModeDecision {
    val usesEnglishSchema = englishMode.trim().equals("schema", ignoreCase = true) && englishSchemaId != null
    val onEnglishSchema = englishSchemaId != null && currentSchemaId == englishSchemaId
    val targetEnglish = when (value?.trim()?.lowercase(Locale.ROOT)) {
        "ascii", "english", "en" -> true
        "chinese", "zh", "cn" -> false
        else -> !(onEnglishSchema || asciiMode)
    }
    return LanguageModeDecision(onEnglishSchema || (usesEnglishSchema && targetEnglish), targetEnglish)
}

internal fun snapshotChineseSwitchOptions(
    switchNames: List<String>,
    optionValue: (String) -> Boolean,
): Map<String, Boolean> = switchNames
    .asSequence()
    .filter { it != "ascii_mode" }
    .distinct()
    .associateWith(optionValue)

private fun graphemeUnits(text: String): List<String> {
    if (text.isEmpty()) return emptyList()
    val iterator = BreakIterator.getCharacterInstance(Locale.ROOT)
    iterator.setText(text)
    return buildList {
        var start = iterator.first()
        var end = iterator.next()
        while (end != BreakIterator.DONE) {
            add(text.substring(start, end))
            start = end
            end = iterator.next()
        }
    }
}

private fun deletionSegmentClass(unit: String): DeletionSegmentClass {
    if (unit.all(Char::isWhitespace)) return DeletionSegmentClass.WHITESPACE
    val codePoint = unit.codePointAt(0)
    return when {
        Character.UnicodeScript.of(codePoint) == Character.UnicodeScript.HAN -> DeletionSegmentClass.CJK
        Character.UnicodeScript.of(codePoint) == Character.UnicodeScript.LATIN || Character.isDigit(codePoint) -> {
            DeletionSegmentClass.LATIN
        }
        Character.getType(codePoint) in punctuationTypes -> DeletionSegmentClass.PUNCTUATION
        else -> DeletionSegmentClass.OTHER
    }
}

private val punctuationTypes = setOf(
    Character.CONNECTOR_PUNCTUATION.toInt(),
    Character.DASH_PUNCTUATION.toInt(),
    Character.START_PUNCTUATION.toInt(),
    Character.END_PUNCTUATION.toInt(),
    Character.INITIAL_QUOTE_PUNCTUATION.toInt(),
    Character.FINAL_QUOTE_PUNCTUATION.toInt(),
    Character.OTHER_PUNCTUATION.toInt(),
)

internal data class KeytaoHsv(val hue: Float, val saturation: Float, val value: Float)

/** The only colour maths the in-keyboard 主题色 picker uses: HSV ⇄ sRGB plus `#RRGGBB` text. */
internal object KeytaoColorMath {
    fun normalizeHue(hue: Float): Float {
        if (!hue.isFinite()) return 0f
        val wrapped = hue % 360f
        return if (wrapped < 0f) wrapped + 360f else wrapped
    }

    fun hsvToRgb(hue: Float, saturation: Float, value: Float): Triple<Int, Int, Int> {
        val h = normalizeHue(hue)
        val s = saturation.coerceIn(0f, 1f)
        val v = value.coerceIn(0f, 1f)
        val chroma = v * s
        val sector = h / 60f
        val x = chroma * (1f - kotlin.math.abs(sector % 2f - 1f))
        val (r, g, b) = when (sector.toInt()) {
            0 -> Triple(chroma, x, 0f)
            1 -> Triple(x, chroma, 0f)
            2 -> Triple(0f, chroma, x)
            3 -> Triple(0f, x, chroma)
            4 -> Triple(x, 0f, chroma)
            else -> Triple(chroma, 0f, x)
        }
        val m = v - chroma
        return Triple(channel(r + m), channel(g + m), channel(b + m))
    }

    fun rgbToHsv(red: Int, green: Int, blue: Int): KeytaoHsv {
        val r = red.coerceIn(0, 255) / 255f
        val g = green.coerceIn(0, 255) / 255f
        val b = blue.coerceIn(0, 255) / 255f
        val maxChannel = maxOf(r, g, b)
        val minChannel = minOf(r, g, b)
        val delta = maxChannel - minChannel
        val hue = when {
            delta == 0f -> 0f
            maxChannel == r -> 60f * (((g - b) / delta) % 6f)
            maxChannel == g -> 60f * ((b - r) / delta + 2f)
            else -> 60f * ((r - g) / delta + 4f)
        }
        val saturation = if (maxChannel == 0f) 0f else delta / maxChannel
        return KeytaoHsv(normalizeHue(hue), saturation, maxChannel)
    }

    fun hsvToHex(hue: Float, saturation: Float, value: Float): String {
        val (r, g, b) = hsvToRgb(hue, saturation, value)
        return "#%02X%02X%02X".format(Locale.ROOT, r, g, b)
    }

    fun hexToHsv(value: String): KeytaoHsv? {
        val hex = value.trim().removePrefix("#")
        if (hex.length != 6 || hex.any { it.digitToIntOrNull(16) == null }) return null
        return rgbToHsv(
            hex.substring(0, 2).toInt(16),
            hex.substring(2, 4).toInt(16),
            hex.substring(4, 6).toInt(16),
        )
    }

    private fun channel(value: Float): Int = kotlin.math.round(value * 255f).toInt().coerceIn(0, 255)

    fun compositeOver(fg: KeytaoRgba, bg: KeytaoRgba): KeytaoRgba {
        val alpha = fg.alpha.coerceIn(0, 255) / 255.0
        val inv = 1.0 - alpha
        return KeytaoRgba(
            red = kotlin.math.round(fg.red * alpha + bg.red * inv).toInt().coerceIn(0, 255),
            green = kotlin.math.round(fg.green * alpha + bg.green * inv).toInt().coerceIn(0, 255),
            blue = kotlin.math.round(fg.blue * alpha + bg.blue * inv).toInt().coerceIn(0, 255),
            alpha = 255,
        )
    }

    fun relativeLuminance(color: KeytaoRgba): Double {
        fun linearize(c: Int): Double {
            val s = c.coerceIn(0, 255) / 255.0
            return if (s <= 0.03928) s / 12.92 else Math.pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(color.red) +
            0.7152 * linearize(color.green) +
            0.0722 * linearize(color.blue)
    }

    fun contrastRatio(a: KeytaoRgba, b: KeytaoRgba): Double {
        val l1 = relativeLuminance(a)
        val l2 = relativeLuminance(b)
        return (kotlin.math.max(l1, l2) + 0.05) / (kotlin.math.min(l1, l2) + 0.05)
    }

    /**
     * Returns true when the keyboard bottom surface behind the system navigation bar is light,
     * meaning the IME window should request dark navigation bar icons (APPEARANCE_LIGHT_NAVIGATION_BARS).
     */
    fun isLightNavigationBarBackground(
        panelBackground: KeytaoRgba,
        bottomGradientStop: KeytaoRgba?,
        isDark: Boolean,
    ): Boolean {
        val backdrop = if (isDark) KeytaoRgba(17, 18, 20, 255) else KeytaoRgba(255, 255, 255, 255)
        val surface = bottomGradientStop ?: panelBackground
        val composited = compositeOver(surface, backdrop)
        return relativeLuminance(composited) >= 0.18
    }

    fun readableForeground(
        preferred: KeytaoRgba,
        over: KeytaoRgba,
        fallbacks: List<KeytaoRgba> = emptyList(),
        minRatio: Double = 4.5,
    ): KeytaoRgba {
        val opaqueBg = over.copy(alpha = 255)
        if (contrastRatio(compositeOver(preferred, opaqueBg), opaqueBg) >= minRatio) {
            return preferred
        }
        for (candidate in fallbacks) {
            if (contrastRatio(compositeOver(candidate, opaqueBg), opaqueBg) >= minRatio) {
                return candidate
            }
        }
        val light = KeytaoRgba(255, 255, 255, 255)
        val dark = KeytaoRgba(17, 24, 39, 255)
        return if (contrastRatio(light, opaqueBg) >= contrastRatio(dark, opaqueBg)) light else dark
    }

    /**
     * Same limit as `MIN_ACCENT_CONTRAST` on PC (`voice_bar.rs`): above it the AI mark
     * keeps the theme colour instead of falling back to the text colour.
     */
    const val AI_MARK_MIN_CONTRAST = 2.2

    fun readableAccent(
        candidates: List<KeytaoRgba>,
        over: KeytaoRgba,
        fallbackForeground: KeytaoRgba,
        minRatio: Double = 3.0,
    ): KeytaoRgba {
        val opaqueBg = over.copy(alpha = 255)
        for (candidate in candidates) {
            if (candidate.alpha <= 0) continue
            val opaque = candidate.copy(alpha = 255)
            if (contrastRatio(opaque, opaqueBg) >= minRatio) {
                return opaque
            }
        }
        return readableForeground(fallbackForeground, opaqueBg, minRatio = 4.5)
    }
}

internal data class KeytaoRgba(val red: Int, val green: Int, val blue: Int, val alpha: Int = 255)

internal data class KeyHintInset(val x: Float, val y: Float)

internal fun keyHintInsetDp(cornerRadiusDp: Float, keyWidthDp: Float): KeyHintInset {
    val extra = maxOf(0f, minOf(cornerRadiusDp, keyWidthDp / 2f) - 8f)
    return KeyHintInset(x = 5f + extra * 0.45f, y = 3f + extra * 0.18f)
}

internal fun clampedCornerRadius(cornerRadiusPx: Float, widthPx: Float, heightPx: Float): Float {
    val limit = minOf(widthPx, heightPx).coerceAtLeast(0f) / 2f
    return cornerRadiusPx.coerceIn(0f, limit)
}

internal fun functionPanelHeaderBackground(
    toolbarBackground: KeytaoRgba,
    pageBackground: KeytaoRgba,
): KeytaoRgba = if (toolbarBackground.alpha == 0) pageBackground else toolbarBackground

internal fun liquidGlassHighlightColors(isDark: Boolean): IntArray = if (isDark) {
    intArrayOf(0x18ffffff, 0x00ffffff)
} else {
    intArrayOf(0x38ffffff, 0x00ffffff)
}

internal fun fallbackBubbleFillColor(
    pressedBackground: KeytaoRgba,
    backdrop: KeytaoRgba,
): KeytaoRgba = if (pressedBackground.alpha < 255) {
    KeytaoColorMath.compositeOver(pressedBackground, backdrop)
} else {
    pressedBackground
}

internal fun shouldDrawCandidateSeparator(
    nextLeft: Float,
    viewportRight: Float,
    minVisibleWidth: Float,
): Boolean = nextLeft < viewportRight - minVisibleWidth

internal fun darkenRgba(color: KeytaoRgba, factor: Float): KeytaoRgba {
    val scale = (1f - factor).coerceIn(0f, 1f)
    return KeytaoRgba(
        red = kotlin.math.round(color.red * scale).toInt().coerceIn(0, 255),
        green = kotlin.math.round(color.green * scale).toInt().coerceIn(0, 255),
        blue = kotlin.math.round(color.blue * scale).toInt().coerceIn(0, 255),
        alpha = color.alpha,
    )
}

internal fun toolbarButtonForeground(
    foreground: KeytaoRgba,
    selectedForeground: KeytaoRgba,
    buttonBackground: KeytaoRgba,
    activeBackground: KeytaoRgba,
    selectedBackground: KeytaoRgba,
    pressedBackground: KeytaoRgba,
    barBackground: KeytaoRgba,
    pressed: Boolean,
    active: Boolean = true,
    selected: Boolean = false,
): KeytaoRgba {
    if (selected && !pressed) {
        val surface = KeytaoColorMath.compositeOver(darkenRgba(selectedBackground, 0.11f), barBackground)
        return KeytaoColorMath.readableForeground(
            preferred = selectedForeground,
            over = surface,
            fallbacks = listOf(foreground),
            minRatio = 4.5,
        )
    }
    if (!pressed) return foreground
    val idleBackground = if (active) activeBackground else buttonBackground
    if (pressedBackground == idleBackground && !selected) {
        return foreground
    }
    val surface = KeytaoColorMath.compositeOver(darkenRgba(pressedBackground, 0.14f), barBackground)
    val prefersSelected = selected || pressedBackground == selectedBackground
    val preferred = if (prefersSelected) selectedForeground else foreground
    val fallback = if (prefersSelected) foreground else selectedForeground
    return KeytaoColorMath.readableForeground(
        preferred = preferred,
        over = surface,
        fallbacks = listOf(fallback),
        minRatio = 4.5,
    )
}

/** Unified, bounded typography hierarchy shared by Clipboard, Rime Options, Phrases, and Settings panels. */
internal object KeytaoPanelTypography {
    fun scale(candidateFontScale: Float, themeFontScale: Float): Float {
        val product = candidateFontScale * themeFontScale
        val raw = if (product.isFinite()) product.coerceIn(0.75f, 1.5f) else 1f
        return (1f + (raw - 1f) * 0.45f).coerceIn(0.90f, 1.15f)
    }

    fun primarySizeSp(candidateFontScale: Float, themeFontScale: Float): Float =
        (14f * scale(candidateFontScale, themeFontScale)).coerceIn(12.5f, 16f)

    fun secondarySizeSp(candidateFontScale: Float, themeFontScale: Float): Float =
        (12f * scale(candidateFontScale, themeFontScale)).coerceIn(11f, 13.5f)

    fun sectionSizeSp(candidateFontScale: Float, themeFontScale: Float): Float =
        secondarySizeSp(candidateFontScale, themeFontScale)

    fun footerSizeSp(candidateFontScale: Float, themeFontScale: Float): Float =
        (13f * scale(candidateFontScale, themeFontScale)).coerceIn(11.5f, 14.5f)

    fun badgeSizeSp(candidateFontScale: Float, themeFontScale: Float): Float =
        (10.5f * scale(candidateFontScale, themeFontScale)).coerceIn(9.5f, 12f)
}

internal enum class KeyboardShiftState { OFF, ONCE, LOCKED }

internal enum class KeyboardPanel { RIME, CLIPBOARD, SETTINGS, PHRASES, EXPANDED_CANDIDATES }

internal class KeyboardNavigationState {
    var layer: String = "letters"
        private set
    var panel: KeyboardPanel? = null
        private set
    var returnLayer: String = "letters"
        private set
    var lastSymbolCategory: String = "symbols"
        private set
    var lastEmojiCategory: String = "symbols_emoji_face"
        private set
    var shift: KeyboardShiftState = KeyboardShiftState.OFF

    fun resolveLayer(value: String?): String = when (value) {
        "back" -> returnLayer
        "symbols:last" -> lastSymbolCategory
        "emoji:last" -> KeytaoPageLayout.normalizePageLayer(lastEmojiCategory)
        KeytaoPageLayout.LEGACY_EMOJI_RECENT_LAYER -> KeytaoPageLayout.DEFAULT_FIRST_EMOJI_LAYER
        else -> value?.takeIf(String::isNotBlank) ?: "letters"
    }

    fun useLanguageSymbols(symbolLayer: String) {
        if (layer == "symbols" || layer == "symbols_en") layer = symbolLayer
        if (returnLayer == "symbols" || returnLayer == "symbols_en") returnLayer = symbolLayer
        lastSymbolCategory = symbolLayer
    }

    fun shouldCommitBeforeNavigation(layer: String, panel: KeyboardPanel?, reset: Boolean = false): Boolean {
        return !reset && (
            (layer != this.layer && layer.isDirectInputPage()) ||
                (panel != this.panel && panel in setOf(KeyboardPanel.CLIPBOARD, KeyboardPanel.PHRASES))
            )
    }

    fun navigate(layer: String = this.layer, panel: KeyboardPanel? = null, reset: Boolean = false) {
        if (reset) {
            this.layer = layer
            this.panel = null
            returnLayer = "letters"
            shift = KeyboardShiftState.OFF
            return
        }
        if (layer != this.layer) {
            returnLayer = when {
                layer == "letters" || layer == returnLayer -> "letters"
                this.layer.isDirectInputPage() && layer.isDirectInputPage() -> returnLayer
                else -> this.layer
            }
            if (shift == KeyboardShiftState.ONCE) shift = KeyboardShiftState.OFF
            this.layer = layer
        }
        this.panel = panel
        when {
            layer == KeytaoPageLayout.LEGACY_EMOJI_RECENT_LAYER -> lastEmojiCategory = KeytaoPageLayout.DEFAULT_FIRST_EMOJI_LAYER
            layer.startsWith("symbols_emoji_") -> lastEmojiCategory = layer
            layer == "symbols" || layer.startsWith("symbols_") -> lastSymbolCategory = layer
        }
    }

    fun layerAfterDirectCommit(symbolAutoReturn: Boolean): String? {
        return "letters".takeIf {
            symbolAutoReturn && panel == null &&
                (layer == "symbols" || layer.startsWith("symbols_")) &&
                !layer.startsWith("symbols_emoji_")
        }
    }

    fun restoreFrom(previous: KeyboardNavigationState) {
        layer = previous.layer
        panel = previous.panel
        returnLayer = previous.returnLayer
        lastSymbolCategory = previous.lastSymbolCategory
        lastEmojiCategory = KeytaoPageLayout.normalizePageLayer(previous.lastEmojiCategory)
        shift = previous.shift
    }

    private fun String.isDirectInputPage(): Boolean {
        return this == "numbers" || this == "symbols" || startsWith("symbols_")
    }
}

internal data class StoredClipboardItem(
    val key: String,
    val timestamp: Long,
    val pinned: Boolean = false,
    val text: String? = null,
    val fileName: String? = null,
    val mime: String? = null,
    val name: String? = null,
    val size: Long = 0,
    val width: Int = 0,
    val height: Int = 0,
    val sourceFingerprint: String? = null,
    val preview: String = text?.let(::buildClipboardPreview).orEmpty(),
) {
    val isMedia: Boolean get() = fileName != null

    fun isValid(): Boolean {
        if (key.isBlank()) return false
        return if (text != null) {
            text.isNotBlank() && fileName == null
        } else {
            fileName != null && fileName.isNotBlank() && fileName !in setOf(".", "..") &&
                '/' !in fileName && '\\' !in fileName && '\u0000' !in fileName
        }
    }
}

internal class ClipboardHistoryState(historyLimit: Int = 50) {
    var limit: Int = historyLimit.coerceIn(10, 200)
        private set
    var items: List<StoredClipboardItem> = emptyList()
        private set

    fun updateLimit(historyLimit: Int) {
        limit = historyLimit.coerceIn(10, 200)
        replace(items)
    }

    fun remember(item: StoredClipboardItem): Boolean {
        if (!item.isValid()) return false
        val previousItems = items
        val previous = items.firstOrNull { it.key == item.key && it.isMedia == item.isMedia }
        replace(listOf(item.copy(pinned = previous?.pinned ?: item.pinned)) + items.filterNot {
            it.key == item.key && it.isMedia == item.isMedia
        })
        return items != previousItems
    }

    fun isPinned(key: String, media: Boolean = false): Boolean {
        return items.any { it.key == key && it.isMedia == media && it.pinned }
    }

    fun togglePin(key: String, media: Boolean = false, maxBytes: Int = Int.MAX_VALUE): Boolean {
        val item = items.firstOrNull { it.key == key && it.isMedia == media } ?: return true
        if (!item.pinned) {
            val pinned = items.filter { it.pinned } + item.copy(pinned = true)
            val bytes = 2L + pinned.sumOf { encodeItem(it).toByteArray(Charsets.UTF_8).size.toLong() } + (pinned.size - 1)
            if (bytes > maxBytes) return false
        }
        replace(items.map { if (it.key == key && it.isMedia == media) it.copy(pinned = !it.pinned) else it })
        return true
    }

    fun remove(key: String, media: Boolean = false) {
        items = items.filterNot { it.key == key && it.isMedia == media }
    }

    fun clearUnpinned() {
        items = items.filter { it.pinned }
    }

    fun encode(maxBytes: Int = Int.MAX_VALUE): String {
        require(maxBytes >= 2)
        val encoded = StringBuilder("[")
        var bytes = 2
        for (item in items) {
            val value = encodeItem(item)
            val extra = value.toByteArray(Charsets.UTF_8).size + if (encoded.length > 1) 1 else 0
            if (extra > maxBytes - bytes) continue
            if (encoded.length > 1) encoded.append(',')
            encoded.append(value)
            bytes += extra
        }
        return encoded.append(']').toString()
    }

    private fun encodeItem(item: StoredClipboardItem): String = JSONObject().apply {
        put("key", item.key)
        put("timestamp", item.timestamp)
        put("pinned", item.pinned)
        if (item.text != item.key) put("text", item.text)
        put("fileName", item.fileName)
        put("mime", item.mime)
        put("name", item.name)
        put("size", item.size)
        put("width", item.width)
        put("height", item.height)
        if (!item.sourceFingerprint.isNullOrBlank()) put("sourceFingerprint", item.sourceFingerprint)
    }.toString()

    fun restore(encoded: String) {
        val restored = runCatching {
            val array = JSONArray(encoded)
            (0 until array.length()).mapNotNull { index ->
                val item = array.optJSONObject(index) ?: return@mapNotNull null
                val key = item.opt("key") as? String ?: return@mapNotNull null
                val fileName = item.opt("fileName") as? String
                val text = item.opt("text") as? String ?: key.takeIf { fileName == null }
                StoredClipboardItem(
                    key = key,
                    timestamp = item.optLong("timestamp", 0L).coerceAtLeast(0L),
                    pinned = item.optBoolean("pinned", false),
                    text = text,
                    fileName = fileName,
                    mime = item.opt("mime") as? String,
                    name = item.opt("name") as? String,
                    size = item.optLong("size", 0L).coerceAtLeast(0L),
                    width = item.optInt("width", 0).coerceAtLeast(0),
                    height = item.optInt("height", 0).coerceAtLeast(0),
                    sourceFingerprint = (item.opt("sourceFingerprint") as? String)?.takeIf { it.isNotBlank() },
                ).takeIf { it.isValid() }
            }
        }.getOrDefault(emptyList())
        replace(restored)
    }

    private fun replace(next: List<StoredClipboardItem>) {
        val sorted = next.distinctBy { it.isMedia to it.key }.sortedByDescending { it.timestamp }
        items = sorted.filter { it.pinned } + sorted.filterNot { it.pinned }.take(limit)
    }
}

internal fun selectionRangeAroundCursor(
    before: String,
    after: String,
    line: Boolean = false,
): Pair<Int, Int>? {
    if (line) {
        val left = before.length - before.lastIndexOf('\n') - 1
        val right = after.indexOf('\n').takeIf { it >= 0 } ?: after.length
        return (-left to right).takeIf { left + right > 0 }
    }
    val rightClass = after.takeIf { it.isNotEmpty() }?.codePointAt(0)?.let(::selectionWordClass) ?: 0
    val leftClass = before.takeIf { it.isNotEmpty() }?.codePointBefore(before.length)?.let(::selectionWordClass) ?: 0
    val wordClass = if (rightClass != 0) rightClass else leftClass
    if (wordClass == 0) return null
    val cap = if (wordClass == 1) 32 else Int.MAX_VALUE
    var leftUnits = 0
    var leftCount = 0
    while (leftUnits < before.length && leftCount < cap) {
        val codePoint = before.codePointBefore(before.length - leftUnits)
        if (selectionWordClass(codePoint) != wordClass) break
        leftUnits += Character.charCount(codePoint)
        leftCount++
    }
    var rightUnits = 0
    var rightCount = 0
    while (rightUnits < after.length && rightCount < cap) {
        val codePoint = after.codePointAt(rightUnits)
        if (selectionWordClass(codePoint) != wordClass) break
        rightUnits += Character.charCount(codePoint)
        rightCount++
    }
    if (wordClass == 1 && leftCount + rightCount > cap) {
        rightCount = minOf(rightCount, maxOf(cap / 2, cap - leftCount))
        leftCount = minOf(leftCount, cap - rightCount)
        leftUnits = before.length - before.offsetByCodePoints(before.length, -leftCount)
        rightUnits = after.offsetByCodePoints(0, rightCount)
    }
    return -leftUnits to rightUnits
}

private fun selectionWordClass(codePoint: Int): Int = when (Character.UnicodeScript.of(codePoint)) {
    Character.UnicodeScript.HAN,
    Character.UnicodeScript.HIRAGANA,
    Character.UnicodeScript.KATAKANA,
    Character.UnicodeScript.HANGUL,
    Character.UnicodeScript.BOPOMOFO -> 1
    Character.UnicodeScript.LATIN -> if (Character.isLetter(codePoint)) 2 else 0
    else -> if (Character.isDigit(codePoint) || codePoint == '_'.code) 2 else 0
}

/**
 * Global unified non-linear motion curve and timing constants for the mobile keyboard.
 * Uses emphasized ease-out cubic-bezier(0.22, 1.0, 0.36, 1.0): snappy immediate response
 * followed by a long silky deceleration without abrupt stops.
 */
internal object KeytaoMotion {
    const val PANEL_TRANSITION_MS = 220L
    const val TAB_SWITCH_MS = 180L
    const val POPUP_ENTER_MS = 140L
    const val KEY_PRESS_MS = 95L
    const val SCROLL_INDICATOR_FADE_MS = 220L

    private const val X1 = 0.22
    private const val Y1 = 1.0
    private const val X2 = 0.36
    private const val Y2 = 1.0

    fun easeOut(progress: Float): Float {
        if (progress <= 0f) return 0f
        if (progress >= 1f) return 1f
        val x = progress.toDouble()
        var u = x
        for (i in 0 until 6) {
            val inv = 1.0 - u
            val bx = 3.0 * inv * inv * u * X1 + 3.0 * inv * u * u * X2 + u * u * u
            val dx = 3.0 * inv * inv * X1 + 6.0 * inv * u * (X2 - X1) + 3.0 * u * u * (1.0 - X2)
            if (kotlin.math.abs(dx) < 1e-6) break
            u = (u - (bx - x) / dx).coerceIn(0.0, 1.0)
        }
        val inv = 1.0 - u
        val by = 3.0 * inv * inv * u * Y1 + 3.0 * inv * u * u * Y2 + u * u * u
        return by.toFloat().coerceIn(0f, 1f)
    }
}
