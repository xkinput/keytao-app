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

    @Test
    fun iconFontLoadsOnlyThroughRunCatchingHelperAndEveryDrawPathHasTextFallback() {
        val sourceDir = File("src/main/kotlin/ink/rea/keytao_app")
        val directFontLoads = mutableListOf<String>()
        sourceDir.listFiles { file -> file.isFile && file.extension == "kt" }
            ?.sortedBy { it.name }
            ?.forEach { file ->
                if (file.name == "KeytaoTablerIcons.kt") return@forEach
                file.readLines().forEachIndexed { idx, line ->
                    if (line.contains("R.font.keytao_icons") || line.contains("ResourcesCompat.getFont")) {
                        directFontLoads += "${file.name}:${idx + 1}: ${line.trim()}"
                    }
                }
            }
        assertTrue(
            "Only KeytaoTablerIcons.typeface() may load R.font.keytao_icons:\n${directFontLoads.joinToString("\n")}",
            directFontLoads.isEmpty(),
        )

        val viewSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        val drawIconBody = viewSource.substringAfter("private fun drawIcon(")
            .substringBefore("private fun aiSparkleAccentColor(")
        assertTrue("drawIcon must guard iconPaint.typeface != null", drawIconBody.contains("iconPaint.typeface != null"))

        val drawToolbarChipBody = viewSource.substringAfter("private fun drawToolbarChip(")
            .substringBefore("private fun darkenToolbarColor(")
        assertTrue("drawToolbarChip must fall back to item.label when icon font is missing", drawToolbarChipBody.contains("iconPaint.typeface != null"))

        val drawSearchBarBody = viewSource.substringAfter("private fun drawUnifiedSearchBar(")
            .substringBefore("private fun drawUnifiedSearchComposingStrip(")
        assertTrue("search bar language button must pass fallback label", drawSearchBarBody.contains("fallbackLabel"))

        val drawExpandBody = viewSource.substringAfter("private fun drawCandidateExpandButton(")
            .substringBefore("private fun drawExpandedCandidatePanel(")
        assertTrue("expand button must pass fallback text", drawExpandBody.contains("FALLBACK_CHEVRON_UP") && drawExpandBody.contains("FALLBACK_CHEVRON_DOWN"))

        val drawMenuBody = viewSource.substringAfter("private fun drawCandidateMenu(")
            .substringBefore("private fun candidateMenuActionLabel(")
        assertTrue("candidate menu must pass fallback text", drawMenuBody.contains("candidateMenuFallback"))

        val drawVoiceBody = viewSource.substringAfter("private fun drawVoiceInputBar(")
            .substringBefore("private fun previewContent(")
        assertTrue("voice bar close button must pass fallback text", drawVoiceBody.contains("FALLBACK_X"))

        // Every PUA icon glyph used across toolbar, search bar, expand, candidate menu, and voice bar has a non-PUA fallback.
        val glyphs = listOf(
            KeytaoTablerIcons.X,
            KeytaoTablerIcons.CHEVRON_LEFT,
            KeytaoTablerIcons.CHEVRON_DOWN,
            KeytaoTablerIcons.CHEVRON_UP,
            KeytaoTablerIcons.SEARCH,
            "\uf8c5",
            "\uf1e1",
            "\uedba",
            "\uee6d",
            "\uea6f",
            "\ueaf7",
            "\ueada",
            "\ued35",
            "\ueb04",
            "\ueb20",
            "\uec9c",
            "\uecf0",
            "\ueb41",
            "\ueed0",
        )
        for (glyph in glyphs) {
            val fallback = KeytaoTablerIcons.fallbackForGlyph(glyph)
            assertTrue("fallback for U+${glyph.codePointAt(0).toString(16)} must be non-blank", !fallback.isNullOrBlank())
            assertTrue("fallback for U+${glyph.codePointAt(0).toString(16)} must not be PUA", !KeytaoTablerIcons.isPrivateUseGlyph(fallback!!))
        }
        // Unknown PUA glyph returns null instead of drawing tofu.
        org.junit.Assert.assertNull(KeytaoTablerIcons.fallbackForGlyph("\ueaf0"))
    }
}
