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

internal enum class KeytaoToolbarEditIcon(val glyph: String, val defaultLabel: String) {
    SELECT_ALL("\u2611", "全选"),
    COPY("\u2750", "复制"),
    CUT("\u2702", "剪切"),
    PASTE("\uf089", "粘贴"),
    UNDO("\ueb77", "撤销"),
    REDO("\ueb78", "重做"),
}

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

    private val defaultToolbarLabelsByAction = mapOf(
        "selectAll" to setOf("", "全选", "\u2611"),
        "copy" to setOf("", "复制", "\u2750"),
        "cut" to setOf("", "剪切", "\u2702", "\u2701", "\u2704"),
        "paste" to setOf("", "粘贴", "\u25a3"),
        "undo" to setOf("", "撤销"),
        "redo" to setOf("", "重做"),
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

    fun resolveToolbarEditDraw(
        command: KeyCommand,
        customLabel: String,
        hasIconFont: Boolean,
    ): KeytaoResolvedSign? {
        val icon = toolbarIconForEditCommand(command, customLabel) ?: return null
        return if (hasIconFont) {
            KeytaoResolvedSign(text = icon.glyph, useIconFont = true)
        } else {
            KeytaoResolvedSign(text = customLabel.ifBlank { icon.defaultLabel }, useIconFont = false)
        }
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

    fun toolbarIconForEditCommand(command: KeyCommand, customLabel: String): KeytaoToolbarEditIcon? {
        if (command.type != KeyCommandTypes.EDIT) return null
        val value = command.value ?: return null
        val icon = when (value) {
            "selectAll" -> KeytaoToolbarEditIcon.SELECT_ALL
            "copy" -> KeytaoToolbarEditIcon.COPY
            "cut" -> KeytaoToolbarEditIcon.CUT
            "paste" -> KeytaoToolbarEditIcon.PASTE
            "undo" -> KeytaoToolbarEditIcon.UNDO
            "redo" -> KeytaoToolbarEditIcon.REDO
            else -> return null
        }
        val cleanedLabel = stripVariationSelectors(customLabel)
        val allowedDefaults = defaultToolbarLabelsByAction[value].orEmpty()
        return if (cleanedLabel in allowedDefaults) icon else null
    }
}
