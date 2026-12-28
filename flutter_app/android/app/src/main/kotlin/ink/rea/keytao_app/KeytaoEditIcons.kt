package ink.rea.keytao_app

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

    fun keyHasEditAction(key: KeySpec): Boolean {
        if (key.action.type == KeyCommandTypes.EDIT) return true
        if (key.asciiAction?.type == KeyCommandTypes.EDIT) return true
        if (key.longPress?.type == KeyCommandTypes.EDIT) return true
        if (key.asciiLongPress?.type == KeyCommandTypes.EDIT) return true
        if (key.swipeUp?.type == KeyCommandTypes.EDIT) return true
        if (key.swipeDown?.type == KeyCommandTypes.EDIT) return true
        if (key.alternates.any { it.action.type == KeyCommandTypes.EDIT }) return true
        if (key.asciiAlternates.any { it.action.type == KeyCommandTypes.EDIT }) return true
        return false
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
        return resolveGlyph(hint, isEditContext = keyHasEditAction(key), path = KeytaoEditDrawPath.KEY_HINT)
    }

    fun resolveSlotGlyph(slotText: String?, key: KeySpec): String? {
        return resolveGlyph(slotText, isEditContext = keyHasEditAction(key), path = KeytaoEditDrawPath.KEY_SLOT)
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
