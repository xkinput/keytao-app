package ink.rea.keytao_app

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class KeytaoSystemIconsAuditTest {
    /**
     * Allowlisted (fileName -> regex matching permitted lines) for non-icon text
     * (dimensions/scale multipliers, default layout key labels, and icon-font fallbacks).
     */
    private val allowedLinesByFile: Map<String, List<Regex>> = mapOf(
        "KeytaoTablerIcons.kt" to listOf(Regex(".*")),
        "KeytaoAndroidImeConfig.kt" to listOf(
            Regex("""label\s*=\s*"[⌫↵]" """.trim()),
        ),
        "KeytaoPagesAndSearch.kt" to listOf(
            Regex("""Triple\("(backspace|enter)",\s*"[⌫↵]""""),
        ),
        "KeytaoEditorPolicy.kt" to listOf(
            Regex("""plainEnterLabel\s*=\s*"↵""""),
        ),
        "KeytaoKeyboardView.kt" to listOf(
            Regex("""\$\{entry\.width\}×\$\{entry\.height\}"""),
            Regex("""%\.1f×"""),
            Regex("""label\s*=\s*"[⌫↵]""""),
        ),
    )

    private val forbiddenPatterns: List<Pair<String, Regex>> = listOf(
        "android.R.drawable" to Regex("""android\.R\.drawable"""),
        "system close ×" to Regex(""""[^"]*×[^"]*""""),
        "system refresh ↻" to Regex(""""[^"]*↻[^"]*""""),
        "system chevron ▾/⌄/⌃/‹" to Regex(""""[^"]*[▾⌄⌃‹][^"]*""""),
        "system arrow →" to Regex(""""[^"]*→[^"]*""""),
        "system globe 🌐" to Regex(""""[^"]*🌐[^"]*""""),
        "system key sign ⌫/↵/↩/⏎/⇧/⇪" to Regex(""""[^"]*[⌫↵↩⏎⇧⇪][^"]*""""),
        "system candidate menu char ✎/⊘" to Regex(""""[^"]*[✎⊘][^"]*""""),
    )

    @Test
    fun androidImeSourcesDoNotUseSystemDrawablesOrRawIconCharacters() {
        val sourceDir = File("src/main/kotlin/ink/rea/keytao_app")
        assertTrue("source dir exists: ${sourceDir.absolutePath}", sourceDir.isDirectory)
        val violations = mutableListOf<String>()
        sourceDir.listFiles { file -> file.isFile && file.extension == "kt" }
            ?.sortedBy { it.name }
            ?.forEach { file ->
                val allowed = allowedLinesByFile[file.name].orEmpty()
                file.readLines().forEachIndexed { idx, line ->
                    val trimmed = line.trim()
                    if (trimmed.startsWith("//") || trimmed.startsWith("*")) return@forEachIndexed
                    if (allowed.any { it.containsMatchIn(line) }) return@forEachIndexed
                    for ((label, regex) in forbiddenPatterns) {
                        if (regex.containsMatchIn(line)) {
                            violations += "${file.name}:${idx + 1} [$label]: $trimmed"
                        }
                    }
                }
            }
        assertTrue(
            "Found forbidden system icons/characters in Android IME sources:\n${violations.joinToString("\n")}",
            violations.isEmpty(),
        )
    }

    @Test
    fun systemKeySignResolutionUsesTablerGlyphs() {
        org.junit.Assert.assertEquals(
            KeytaoTablerIcons.ARROW_BIG_UP,
            KeytaoTablerIcons.resolveKeyIconGlyph("⇧", KeyCommand(KeyCommandTypes.SHIFT), filled = false, shiftLocked = false, enterIcon = false),
        )
        org.junit.Assert.assertEquals(
            KeytaoTablerIcons.ARROW_BIG_UP_FILLED,
            KeytaoTablerIcons.resolveKeyIconGlyph("⇧", KeyCommand(KeyCommandTypes.SHIFT), filled = true, shiftLocked = false, enterIcon = false),
        )
        org.junit.Assert.assertEquals(
            KeytaoTablerIcons.ARROW_BIG_UP_LINES,
            KeytaoTablerIcons.resolveKeyIconGlyph("⇪", KeyCommand(KeyCommandTypes.SHIFT), filled = false, shiftLocked = true, enterIcon = false),
        )
        org.junit.Assert.assertEquals(
            KeytaoTablerIcons.ARROW_BIG_UP_LINES_FILLED,
            KeytaoTablerIcons.resolveKeyIconGlyph("⇪", KeyCommand(KeyCommandTypes.SHIFT), filled = true, shiftLocked = true, enterIcon = false),
        )
        org.junit.Assert.assertEquals(
            KeytaoTablerIcons.BACKSPACE,
            KeytaoTablerIcons.resolveKeyIconGlyph("⌫", KeyCommand(KeyCommandTypes.BACKSPACE), filled = false, shiftLocked = false, enterIcon = false),
        )
        org.junit.Assert.assertEquals(
            KeytaoTablerIcons.CORNER_DOWN_LEFT,
            KeytaoTablerIcons.resolveKeyIconGlyph("⏎", KeyCommand(KeyCommandTypes.ENTER), filled = false, shiftLocked = false, enterIcon = false),
        )
        org.junit.Assert.assertEquals(
            KeytaoTablerIcons.WORLD,
            KeytaoTablerIcons.resolveKeyIconGlyph("🌐", KeyCommand(KeyCommandTypes.NEXT_INPUT_METHOD), filled = false, shiftLocked = false, enterIcon = false),
        )
        // Literal typed globe/arrow on directInput stays text.
        org.junit.Assert.assertNull(
            KeytaoTablerIcons.resolveKeyIconGlyph("🌐", KeyCommand.directInput("🌐"), filled = false, shiftLocked = false, enterIcon = false),
        )
    }
}
