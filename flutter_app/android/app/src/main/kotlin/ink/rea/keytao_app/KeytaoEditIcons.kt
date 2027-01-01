package ink.rea.keytao_app

internal data class KeytaoResolvedSign(
    val text: String,
    val useIconFont: Boolean,
)

internal enum class KeytaoEditDrawPath {
    KEY_HINT,
    KEY_SLOT,
    KEY_LABEL,
    PRESS_BUBBLE,
    ALTERNATE_POPUP,
    PRESS_FX,
}

/** Icon and name of what a toolbar button does. */
internal data class KeytaoToolbarAction(val glyph: String, val name: String)

/** What a toolbar button shows: an icon from the icon font, or words without [glyph]. */
internal data class KeytaoToolbarFace(val glyph: String?, val text: String)

internal object KeytaoEditIcons {
    const val GLYPH_SELECT_ALL = "\u2611"
    const val GLYPH_COPY = "\u2750"
    const val GLYPH_CUT = "\u2702"
    const val GLYPH_PASTE_HINT = "\u25a3"
    const val GLYPH_PASTE_TOOLBAR = "\uf089"
    const val GLYPH_UNDO = "\ueb77"
    const val GLYPH_REDO = "\ueb78"

    private const val VARIATION_TEXT = '\ufe0e'
    private const val VARIATION_EMOJI = '\ufe0f'

    private val editSignCanonicalMap = mapOf(
        "\u2611" to GLYPH_SELECT_ALL,
        "\u2750" to GLYPH_COPY,
        "\u2702" to GLYPH_CUT,
        "\u2701" to GLYPH_CUT,
        "\u2704" to GLYPH_CUT,
        "\u25a3" to GLYPH_PASTE_HINT,
    )

    fun stripVariationSelectors(text: String): String {
        if (VARIATION_TEXT !in text && VARIATION_EMOJI !in text) return text.trim()
        val sb = StringBuilder(text.length)
        for (ch in text) {
            if (ch != VARIATION_TEXT && ch != VARIATION_EMOJI) sb.append(ch)
        }
        return sb.toString().trim()
    }

    private val textTypingCommandTypes = setOf(
        KeyCommandTypes.INPUT,
        KeyCommandTypes.DIRECT_INPUT,
        KeyCommandTypes.RIME_INPUT,
    )

    private inline fun anyCommandOf(key: KeySpec, predicate: (KeyCommand) -> Boolean): Boolean {
        if (predicate(key.action)) return true
        key.asciiAction?.let { if (predicate(it)) return true }
        key.longPress?.let { if (predicate(it)) return true }
        key.asciiLongPress?.let { if (predicate(it)) return true }
        key.swipeUp?.let { if (predicate(it)) return true }
        key.swipeDown?.let { if (predicate(it)) return true }
        key.swipeLeft?.let { if (predicate(it)) return true }
        key.swipeRight?.let { if (predicate(it)) return true }
        for (i in key.alternates.indices) {
            if (predicate(key.alternates[i].action)) return true
        }
        for (i in key.asciiAlternates.indices) {
            if (predicate(key.asciiAlternates[i].action)) return true
        }
        return false
    }

    private fun commandTypesText(command: KeyCommand, cleanedTarget: String): Boolean {
        if (command.type !in textTypingCommandTypes) return false
        val value = command.value
        if (!value.isNullOrEmpty() && stripVariationSelectors(value) == cleanedTarget) return true
        val fallback = command.fallbackValue
        if (!fallback.isNullOrEmpty() && stripVariationSelectors(fallback) == cleanedTarget) return true
        return false
    }

    fun keyHasEditAction(key: KeySpec): Boolean {
        return anyCommandOf(key) { it.type == KeyCommandTypes.EDIT }
    }

    /**
     * Amendment 10 canonical decision function for ALL key drawing paths (main label,
     * hints, slots, stack items, press bubble, long-press popup, press FX):
     * - A sign from section G or H stays TEXT if ANY command of [key] (or [command])
     *   types exactly that text (comparing without U+FE0E / U+FE0F).
     * - Otherwise it becomes an icon only when [key] (or [command]) has a command
     *   that types nothing.
     * - Function keys follow the unified `icon: "label"` / default-label rule.
     */
    fun resolveKeySignGlyph(
        text: String?,
        key: KeySpec,
        command: KeyCommand? = null,
        filled: Boolean = false,
        shiftLocked: Boolean = false,
        enterIcon: Boolean = false,
    ): String? {
        if (command?.type == KeyCommandTypes.SHIFT) {
            if (!shouldUseShiftIcon(key, text.orEmpty())) return null
            return when {
                shiftLocked -> if (filled) KeytaoTablerIcons.ARROW_BIG_UP_LINES_FILLED else KeytaoTablerIcons.ARROW_BIG_UP_LINES
                else -> if (filled) KeytaoTablerIcons.ARROW_BIG_UP_FILLED else KeytaoTablerIcons.ARROW_BIG_UP
            }
        }
        if (command?.type == KeyCommandTypes.BACKSPACE) {
            if (!shouldUseBackspaceIcon(key, text.orEmpty())) return null
            return if (filled) KeytaoTablerIcons.BACKSPACE_FILLED else KeytaoTablerIcons.BACKSPACE
        }
        if (command?.type == KeyCommandTypes.KEYBOARD_PICKER) {
            return if (showsCustomFunctionKeyText(key, KeyCommandTypes.KEYBOARD_PICKER, text.orEmpty())) null else KeytaoTablerIcons.WORLD
        }
        if (command?.type == KeyCommandTypes.DISMISS_KEYBOARD) {
            return if (showsCustomFunctionKeyText(key, KeyCommandTypes.DISMISS_KEYBOARD, text.orEmpty())) null else KeytaoTablerIcons.CHEVRON_DOWN
        }
        if (key.icon == "label") return null
        if (text.isNullOrBlank()) return null
        val cleaned = stripVariationSelectors(text)
        if (cleaned.isEmpty()) return null
        if (command?.type == KeyCommandTypes.ENTER && enterIcon && (cleaned == "换行" || cleaned == "Return")) {
            return KeytaoTablerIcons.CORNER_DOWN_LEFT
        }
        val candidateGlyph = editSignCanonicalMap[cleaned]
            ?: KeytaoTablerIcons.signGlyph(cleaned, filled = filled, shiftLocked = shiftLocked)
            ?: return null
        if (anyCommandOf(key) { commandTypesText(it, cleaned) }) return null
        if (command != null && commandTypesText(command, cleaned)) return null
        val hasNonTypingCommand = anyCommandOf(key) { it.type !in textTypingCommandTypes } ||
            (command != null && command.type !in textTypingCommandTypes)
        return if (hasNonTypingCommand) candidateGlyph else null
    }

    /**
     * Single canonical drawing decision for every key sign path (main text, hints,
     * slots, stack items, preview bubble, alternatives popup, press FX):
     * - Returns `(glyph, useIconFont = true)` when [hasIconFont] and [allowIcon] are true
     *   and [text] resolves to a Tabler icon under Amendment 10.
     * - Otherwise returns `(text, useIconFont = false)` so the caller draws the original
     *   readable text with the text font — never a PUA glyph on a text paint.
     */
    fun resolveKeySignDraw(
        text: String,
        key: KeySpec,
        hasIconFont: Boolean,
        command: KeyCommand? = null,
        filled: Boolean = false,
        shiftLocked: Boolean = false,
        enterIcon: Boolean = false,
        allowIcon: Boolean = true,
        englishMode: Boolean? = null,
    ): KeytaoResolvedSign {
        if (allowIcon && hasIconFont) {
            val glyph = if (command?.type == KeyCommandTypes.MODE && englishMode != null) {
                KeytaoKeyboardView.modeKeyIconGlyph(key, command, englishMode)
            } else {
                resolveKeySignGlyph(
                    text = text,
                    key = key,
                    command = command,
                    filled = filled,
                    shiftLocked = shiftLocked,
                    enterIcon = enterIcon,
                )
            }
            if (glyph != null) {
                return KeytaoResolvedSign(text = glyph, useIconFont = true)
            }
        }
        return KeytaoResolvedSign(text = text, useIconFont = false)
    }

    /**
     * Keeps the original sign for an EDIT key preview so drawing resolves it once via
     * [resolveKeySignDraw], avoiding double-resolution into a PUA tofu box.
     */
    fun previewEditSignText(
        candidate: String?,
        key: KeySpec,
        command: KeyCommand,
    ): String? {
        if (candidate.isNullOrBlank()) return null
        return if (resolveKeySignGlyph(candidate, key, command) != null) candidate else null
    }

    fun resolveToolbarSignDraw(
        iconGlyph: String?,
        fallbackLabel: String,
        hasIconFont: Boolean,
    ): KeytaoResolvedSign {
        if (hasIconFont && !iconGlyph.isNullOrEmpty()) {
            return KeytaoResolvedSign(text = iconGlyph, useIconFont = true)
        }
        return KeytaoResolvedSign(text = fallbackLabel, useIconFont = false)
    }

    /**
     * Single canonical decision function: returns the icon-font glyph to draw
     * when [text] is an edit sign in an edit context, or null when the text
     * must stay in the system font.
     */
    fun resolveGlyph(
        text: String?,
        isEditContext: Boolean,
        path: KeytaoEditDrawPath = KeytaoEditDrawPath.KEY_HINT,
    ): String? {
        if (!isEditContext || text.isNullOrBlank()) return null
        val cleaned = stripVariationSelectors(text)
        return editSignCanonicalMap[cleaned]
    }

    fun resolveHintGlyph(hint: String?, key: KeySpec): String? {
        return resolveKeySignGlyph(hint, key)
    }

    fun resolveSlotGlyph(slotText: String?, key: KeySpec): String? {
        return resolveKeySignGlyph(slotText, key)
    }

    fun resolveLabelGlyph(label: String?, command: KeyCommand): String? {
        return resolveGlyph(label, isEditContext = command.type == KeyCommandTypes.EDIT, path = KeytaoEditDrawPath.KEY_LABEL)
    }

    fun resolvePreviewGlyph(text: String?, command: KeyCommand): String? {
        return resolveGlyph(text, isEditContext = command.type == KeyCommandTypes.EDIT, path = KeytaoEditDrawPath.PRESS_BUBBLE)
    }

    fun resolveAlternateGlyph(label: String?, command: KeyCommand): String? {
        return resolveGlyph(label, isEditContext = command.type == KeyCommandTypes.EDIT, path = KeytaoEditDrawPath.ALTERNATE_POPUP)
    }

    fun resolvePressFxGlyph(glyph: String?, command: KeyCommand): String? {
        return resolveGlyph(glyph, isEditContext = command.type == KeyCommandTypes.EDIT, path = KeytaoEditDrawPath.PRESS_FX)
    }

    /**
     * The same on every platform (`crates/keytao-theme/fixtures/toolbar_icons.json`). Null for
     * actions that type text, and for the language switch, whose icon follows the current mode.
     */
    fun toolbarAction(command: KeyCommand): KeytaoToolbarAction? {
        val (glyph, name) = when (command.type) {
            in textTypingCommandTypes, KeyCommandTypes.MODE -> return null
            KeyCommandTypes.EDIT -> when (command.value) {
                "undo" -> GLYPH_UNDO to "撤销"
                "redo" -> GLYPH_REDO to "重做"
                "forwardDelete" -> "\uf8c8" to "向后删"
                "paste" -> GLYPH_PASTE_TOOLBAR to "粘贴"
                "copy" -> GLYPH_COPY to "复制"
                "cut" -> GLYPH_CUT to "剪切"
                "selectAll" -> GLYPH_SELECT_ALL to "全选"
                "lineStart", "home" -> "\uec89" to "行首"
                "lineEnd", "end" -> "\uec8a" to "行尾"
                "cursorLeft", "left" -> "\uea19" to "左移"
                "cursorRight", "right" -> "\uea1f" to "右移"
                "cursorUp" -> "\uea25" to "上移"
                "cursorDown" -> "\uea16" to "下移"
                "selectLeft" -> "\uf8c6" to "向左选"
                "selectRight" -> "\uf8c7" to "向右选"
                "toggleSelection" -> "\ueeae" to "选区"
                "clearAll" -> "\ueb41" to "清空"
                "tab" -> "\ueb92" to "制表符"
                "repeatCommit" -> "\ueb72" to "重复上次"
                else -> "\uee6d" to "编辑"
            }
            KeyCommandTypes.PANEL -> when (command.value) {
                "clipboard" -> "\uea6f" to "剪贴板"
                "phrases" -> "\ueaef" to "短语"
                "settings" -> "\ueb20" to "设置"
                "close" -> "\ueb55" to "关闭"
                "ai" -> "\uf6d7" to "AI"
                "rime" -> "\uedba" to "Rime"
                else -> "\uebd6" to "面板"
            }
            KeyCommandTypes.OPEN_PAGE -> when (command.value) {
                "add-word" -> "\uf2a5" to "加词"
                "settings" -> "\ueb20" to "设置"
                else -> "\uea99" to "应用页面"
            }
            KeyCommandTypes.KEYBOARD_MODE -> when (command.value) {
                "editor" -> "\uee6d" to "选择"
                "emoji", "emoji:last" -> "\ueaf7" to "Emoji"
                "numbers" -> "\uf554" to "123"
                "symbols", "symbols:last" -> "\ueabc" to "符号"
                "letters" -> "\uf567" to "ABC"
                "back" -> "\uea60" to "返回"
                else -> "\uebd6" to "键盘"
            }
            KeyCommandTypes.RIME_MENU, KeyCommandTypes.RIME_SCHEMA, KeyCommandTypes.RIME_OPTION -> "\uedba" to "Rime"
            KeyCommandTypes.ONE_HANDED -> "\ueada" to "单手"
            KeyCommandTypes.FLOATING -> "\ued35" to "悬浮"
            KeyCommandTypes.DISMISS_KEYBOARD -> "\uec7f" to "收起"
            KeyCommandTypes.BACKSPACE, KeyCommandTypes.BACKSPACE_GESTURE -> "\uea2d" to "退格"
            KeyCommandTypes.ENTER -> "\uea7c" to "回车"
            KeyCommandTypes.SPACE -> "\uec0c" to "空格"
            KeyCommandTypes.RESET -> "\ueb13" to "清空编码"
            KeyCommandTypes.NEXT_INPUT_METHOD, KeyCommandTypes.KEYBOARD_PICKER -> "\ueb54" to "切换输入法"
            KeyCommandTypes.NEXT_PAGE -> "\uea61" to "下一页"
            KeyCommandTypes.PREVIOUS_PAGE -> "\uea60" to "上一页"
            KeyCommandTypes.SHIFT -> "\ueddd" to "大写"
            KeyCommandTypes.SETTING -> "\ueb20" to "设置"
            else -> "\uebd6" to "键盘"
        }
        return KeytaoToolbarAction(glyph, name)
    }

    private val generatedToolbarLabel = Regex("快捷[0-9]+")

    /**
     * The words the user gave a toolbar button. Null when there are none: an empty label, or a
     * name KeyTao itself saved as the label ("行首", "快捷1").
     */
    fun toolbarWords(label: String, name: String? = null): String? =
        label.trim().takeUnless { it.isEmpty() || it == name || generatedToolbarLabel.matches(it) }

    /** What a toolbar button with an action shows: its icon, or the user's own words. */
    fun toolbarFace(label: String, command: KeyCommand): KeytaoToolbarFace {
        val action = toolbarAction(command)
        val words = toolbarWords(label, action?.name)
            ?: return if (action != null) {
                KeytaoToolbarFace(action.glyph, action.name)
            } else {
                KeytaoToolbarFace(null, command.value.orEmpty().take(4).ifEmpty { "输入" })
            }
        val sign = stripVariationSelectors(words)
        val signGlyph = if (action == null) null else editSignCanonicalMap[sign] ?: KeytaoTablerIcons.signGlyph(sign)
        return if (signGlyph != null) KeytaoToolbarFace(signGlyph, action!!.name) else KeytaoToolbarFace(null, words)
    }
}
