package ink.rea.keytao_app

import android.view.inputmethod.InputConnection
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.lang.reflect.Proxy

class KeytaoPagesAndSearchTest {
    @Test
    fun `grid columns scale cleanly for standard and wide entries`() {
        assertEquals(8, KeytaoPageLayout.gridColumns(360f, wide = false, density = 1f))
        assertEquals(8, KeytaoPageLayout.gridColumns(440f, wide = false, density = 1f))
        assertEquals(10, KeytaoPageLayout.gridColumns(560f, wide = false, density = 1f))
        assertEquals(14, KeytaoPageLayout.gridColumns(800f, wide = false, density = 1f))

        assertEquals(4, KeytaoPageLayout.gridColumns(360f, wide = true, density = 1f))
        assertEquals(4, KeytaoPageLayout.gridColumns(440f, wide = true, density = 1f))
        assertEquals(5, KeytaoPageLayout.gridColumns(560f, wide = true, density = 1f))
        assertEquals(7, KeytaoPageLayout.gridColumns(800f, wide = true, density = 1f))
    }

    @Test
    fun `grid keeps reading order skips empty fillers and widens long non emoji entries`() {
        val rows = listOf(
            listOf(KeySpec(label = "中文", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "symbols"))),
            listOf(
                KeySpec(label = "【", value = "【"),
                KeySpec(label = "", value = ""),
                KeySpec(label = "】", value = "】"),
                KeySpec(label = "   ", value = " "),
            ),
            listOf(
                KeySpec(label = "《", value = "《"),
                KeySpec(label = "》", value = "》"),
            ),
            listOf(KeySpec(label = "ABC", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "letters"))),
        )
        val extracted = KeytaoPageLayout.extractTabEntries(rows)
        assertEquals(listOf("【", "】", "《", "》"), extracted.map { KeytaoPageLayout.entryText(it) })

        val layout = KeytaoPageLayout.layoutBody(
            bodyLeft = 6f,
            bodyWidth = 400f,
            isEmojiPage = false,
            isKaomojiLayer = false,
            recents = emptyList(),
            entries = extracted,
            density = 1f,
        )
        assertNull(layout.recentLabelTop)
        assertNull(layout.dividerY)
        assertEquals(8, layout.mainColumns)
        assertFalse(layout.mainWide)
        assertEquals(listOf("【", "】", "《", "》"), layout.mainCells.map { it.text })
        assertEquals(listOf(0, 1, 2, 3), layout.mainCells.map { it.column })
        assertEquals(listOf(0, 0, 0, 0), layout.mainCells.map { it.row })
        assertEquals(42f, layout.cellHeight, 0.01f)

        val longEntries = listOf("(^_^)", "(T_T)", "ʕ•ᴥ•ʔ", "(•̀ᴗ•́)", "(°ロ°)").map {
            KeySpec(label = it, value = it)
        }
        val wideLayout = KeytaoPageLayout.layoutBody(
            bodyLeft = 6f,
            bodyWidth = 400f,
            isEmojiPage = false,
            isKaomojiLayer = false,
            recents = emptyList(),
            entries = longEntries,
            density = 1f,
        )
        assertTrue(wideLayout.mainWide)
        assertEquals(4, wideLayout.mainColumns)
        assertEquals(0, wideLayout.mainCells[3].row)
        assertEquals(1, wideLayout.mainCells[4].row)
        assertEquals(0, wideLayout.mainCells[4].column)

        // ZWJ emoji has many code points, yet stays in standard 8-column emoji grid.
        val zwjEmoji = KeySpec(label = "👨‍👩‍👧‍👦", value = "👨‍👩‍👧‍👦")
        assertFalse(KeytaoPageLayout.isLongEntry(zwjEmoji.value, isEmojiPage = true))
        val emojiLayout = KeytaoPageLayout.layoutBody(
            bodyLeft = 6f,
            bodyWidth = 400f,
            isEmojiPage = true,
            isKaomojiLayer = false,
            recents = listOf(zwjEmoji),
            entries = listOf(zwjEmoji),
            density = 1f,
        )
        assertEquals(8, emojiLayout.mainColumns)
        assertFalse(emojiLayout.mainWide)
        assertNotNull(emojiLayout.recentLabelTop)
        assertNotNull(emojiLayout.dividerY)
    }

    @Test
    fun `recent section caps at two rows and hides label and divider when empty`() {
        val twentyEmojis = (1..20).map { KeySpec(label = "E$it", value = "E$it") }
        val withRecents = KeytaoPageLayout.layoutBody(
            bodyLeft = 0f,
            bodyWidth = 400f,
            isEmojiPage = true,
            isKaomojiLayer = false,
            recents = twentyEmojis,
            entries = twentyEmojis.take(4),
            density = 1f,
        )
        assertEquals(8, withRecents.recentColumns)
        assertEquals(16, withRecents.recentCells.size)
        assertEquals(0f, withRecents.recentLabelTop!!, 0.01f)
        assertEquals(20f, withRecents.recentLabelBottom!!, 0.01f)
        assertNotNull(withRecents.dividerY)
        assertTrue(withRecents.mainCells.first().top > withRecents.dividerY!!)
    }

    @Test
    fun `footer weights match contract with and without the page segment`() {
        val withSegment = KeytaoPageLayout.layoutFooter(
            viewWidth = 400f,
            outerInset = 6f,
            horizontalGap = 4f,
            hasPageSegment = true,
        )
        assertEquals(listOf("abc", "numbers", "segment", "space", "backspace", "enter"), withSegment.map { it.id })
        assertEquals(listOf(1.15f, 1.15f, 2.3f, 3.2f, 1.15f, 1.25f), withSegment.map { it.weight })
        assertEquals(6f, withSegment.first().left, 0.01f)
        assertEquals(394f, withSegment.last().right, 0.01f)
        for (i in 0 until withSegment.lastIndex) {
            assertEquals(4f, withSegment[i + 1].left - withSegment[i].right, 0.01f)
        }

        val withoutSegment = KeytaoPageLayout.layoutFooter(
            viewWidth = 400f,
            outerInset = 6f,
            horizontalGap = 4f,
            hasPageSegment = false,
        )
        assertEquals(listOf("abc", "numbers", "space", "backspace", "enter"), withoutSegment.map { it.id })
        assertEquals(listOf(1.15f, 1.15f, 5.5f, 1.15f, 1.25f), withoutSegment.map { it.weight })
        assertEquals(6f, withoutSegment.first().left, 0.01f)
        assertEquals(394f, withoutSegment.last().right, 0.01f)
        for (i in 0 until withoutSegment.lastIndex) {
            assertEquals(4f, withoutSegment[i + 1].left - withoutSegment[i].right, 0.01f)
        }
    }

    @Test
    fun `little room keeps page header at least 30 and footer at least 36`() {
        val normal = KeytaoPageLayout.computeVerticalMetrics(
            totalHeight = 288f,
            barHeight = 50f,
            verticalGap = 6f,
            density = 1f,
        )
        assertEquals(38f, normal.headerHeight, 0.01f)
        assertEquals(44f, normal.footerHeight, 0.01f)
        assertTrue(normal.bodyBottom > normal.bodyTop + 100f)

        val tight = KeytaoPageLayout.computeVerticalMetrics(
            totalHeight = 148f,
            barHeight = 36f,
            verticalGap = 4f,
            density = 1f,
        )
        assertTrue(tight.headerHeight >= 30f)
        assertTrue(tight.footerHeight >= 36f)
        assertTrue(tight.bodyBottom >= tight.bodyTop)
    }

    @Test
    fun `tabs filter out legacy recent tab and cross page switches and redirect saved recent layer`() {
        val emojiHeader = listOf(
            listOf(
                KeySpec(label = "最近", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "symbols_emoji_recent")),
                KeySpec(label = "表情", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "symbols_emoji_face")),
                KeySpec(label = "手势", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "symbols_emoji_hand")),
                KeySpec(label = "符号", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "symbols:last")),
            ),
            listOf(KeySpec(label = "😂", value = "😂")),
            listOf(KeySpec(label = "ABC", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "letters"))),
        )
        assertEquals(
            listOf("symbols_emoji_face", "symbols_emoji_hand"),
            KeytaoPageLayout.extractPageTabs(emojiHeader, isEmojiPage = true).map { it.targetLayer },
        )

        val symbolHeader = listOf(
            listOf(
                KeySpec(label = "中文", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "symbols")),
                KeySpec(label = "数学", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "symbols_math")),
                KeySpec(label = "Emoji", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "emoji:last")),
            ),
            listOf(KeySpec(label = "【", value = "【")),
            listOf(KeySpec(label = "ABC", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "letters"))),
        )
        assertEquals(
            listOf("symbols", "symbols_math"),
            KeytaoPageLayout.extractPageTabs(symbolHeader, isEmojiPage = false).map { it.targetLayer },
        )

        val nav = KeyboardNavigationState()
        assertEquals("symbols_emoji_face", nav.resolveLayer("symbols_emoji_recent"))
        nav.navigate("symbols_emoji_recent")
        assertEquals("symbols_emoji_face", nav.resolveLayer("emoji:last"))
    }

    @Test
    fun `origin snapshot restores page tab and both scroll positions`() {
        val nav = KeyboardNavigationState()
        nav.navigate("symbols_math")
        val origin = KeytaoSearchOrigin(
            navigation = KeyboardNavigationState().also { it.restoreFrom(nav) },
            bodyScrollY = 184f,
            tabScrollX = 96f,
        )
        nav.navigate("letters")
        nav.navigate("numbers")

        nav.restoreFrom(origin.navigation)
        assertEquals("symbols_math", nav.layer)
        assertEquals("letters", nav.returnLayer)
        assertEquals(184f, origin.bodyScrollY, 0.01f)
        assertEquals(96f, origin.tabScrollX, 0.01f)
    }

    @Test
    fun `search language starts in keyboard mode toggles independently and restores prior mode`() {
        val session = KeytaoSearchLanguageSession()

        // Start from Chinese keyboard -> toggle to English mid-composition -> exit restores Chinese.
        session.enter(keyboardEnglishMode = false)
        assertFalse(session.searchEnglishMode)
        val toEnglish = session.toggle(hasComposition = true)
        assertTrue(toEnglish.searchEnglishMode)
        assertTrue(toEnglish.dropComposition)
        assertTrue(toEnglish.keepQuery)
        assertFalse(session.exit())

        // Start from English keyboard -> toggle to Chinese -> exit restores English.
        session.enter(keyboardEnglishMode = true)
        assertTrue(session.searchEnglishMode)
        val toChinese = session.toggle(hasComposition = false)
        assertFalse(toChinese.searchEnglishMode)
        assertFalse(toChinese.dropComposition)
        assertTrue(session.exit())
    }

    @Test
    fun `recent symbols respect private fields and disabled learning`() {
        val initial = listOf("，", "。")
        // Private field / learning disabled: do not record and do not expose stored recents.
        assertEquals(
            initial,
            KeytaoRecentEntriesPolicy.record(initial, "→", allowsLearning = false),
        )
        assertEquals(
            emptyList<String>(),
            KeytaoRecentEntriesPolicy.visible(initial, allowsLearning = false),
        )

        // Normal field: prepend new item, move existing to front, cap size.
        val afterFirst = KeytaoRecentEntriesPolicy.record(initial, "→", allowsLearning = true, maxCount = 3)
        assertEquals(listOf("→", "，", "。"), afterFirst)
        val afterPromote = KeytaoRecentEntriesPolicy.record(afterFirst, "。", allowsLearning = true, maxCount = 3)
        assertEquals(listOf("。", "→", "，"), afterPromote)
        val afterCap = KeytaoRecentEntriesPolicy.record(afterPromote, "★", allowsLearning = true, maxCount = 3)
        assertEquals(listOf("★", "。", "→"), afterCap)
        assertEquals(listOf("★", "。", "→"), KeytaoRecentEntriesPolicy.visible(afterCap, allowsLearning = true))
    }

    @Test
    fun `search layout preserves letter height when room fits and shrinks via contract A when tight`() {
        // Normal default: bar=50, content grows from 238 to 238+44+6=288 -> keyboardBottom=338.
        val normal = KeytaoPageLayout.computeSearchStripAndRows(
            barHeight = 50f,
            keyboardBottom = 338f,
            rowCount = 4,
            verticalGap = 6f,
            density = 1f,
        )
        assertEquals(50f, normal.stripTop, 0.01f)
        assertEquals(94f, normal.stripBottom, 0.01f)
        assertEquals(100f, normal.letterStartY, 0.01f)
        assertEquals(6f, normal.letterRowGap, 0.01f)
        assertEquals(53.5f, normal.letterRowHeight, 0.01f)
        val lastBottom = normal.letterStartY + 3f * (normal.letterRowHeight + normal.letterRowGap) + normal.letterRowHeight
        assertEquals(338f - 6f, lastBottom, 0.01f)

        // Tight landscape: total height capped at 210 (bar=38, bottom=210, 5 rows with number row).
        val tight = KeytaoPageLayout.computeSearchStripAndRows(
            barHeight = 38f,
            keyboardBottom = 210f,
            rowCount = 5,
            verticalGap = 6f,
            density = 1f,
        )
        assertTrue(tight.letterRowGap >= 2f)
        val tightLastBottom = tight.letterStartY + 4f * (tight.letterRowHeight + tight.letterRowGap) + tight.letterRowHeight
        assertEquals(210f - tight.letterRowGap, tightLastBottom, 0.05f)
    }

    @Test
    fun `english search never routes chord keys through state asciiMode or Chinese Rime path`() {
        // Chord-composer scheme active with engine.asciiMode=false, unified search toggled to English.
        assertTrue(
            KeytaoKeyPressLanguagePolicy.isKeyPressEnglish(
                searchActive = true,
                searchEnglishMode = true,
                keyboardEnglishMode = false,
            ),
        )
        assertFalse(
            KeytaoKeyPressLanguagePolicy.allowsChordComposer(
                chordComposer = true,
                searchActive = true,
                searchEnglishMode = true,
                keyboardEnglishMode = false,
                allowsChordInput = true,
            ),
        )
        val chordTouches = KeytaoChordTouches()
        val keyPressEnglish = KeytaoKeyPressLanguagePolicy.isKeyPressEnglish(
            searchActive = true,
            searchEnglishMode = true,
            keyboardEnglishMode = false,
        )
        val chordInput = KeytaoKeyPressLanguagePolicy.allowsChordComposer(
            chordComposer = true,
            searchActive = true,
            searchEnglishMode = true,
            keyboardEnglishMode = false,
            allowsChordInput = true,
        )
        assertNull(chordTouches.begin(1, KeyCommand.input("s"), chordInput, keyPressEnglish))

        // Chinese search on a chord-composer scheme keeps chord composition enabled.
        assertFalse(
            KeytaoKeyPressLanguagePolicy.isKeyPressEnglish(
                searchActive = true,
                searchEnglishMode = false,
                keyboardEnglishMode = true,
            ),
        )
        assertTrue(
            KeytaoKeyPressLanguagePolicy.allowsChordComposer(
                chordComposer = true,
                searchActive = true,
                searchEnglishMode = false,
                keyboardEnglishMode = true,
                allowsChordInput = true,
            ),
        )

        val viewSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        val beginKeyTouchBody = viewSource.substringAfter("private fun beginKeyTouch(")
            .substringBefore("private fun registerLongPress(")
        assertFalse(
            "beginKeyTouch must use unified isEnglishMode instead of raw state.asciiMode",
            beginKeyTouchBody.contains("state.asciiMode"),
        )
        val serviceSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        val onChordKeyBody = serviceSource.substringAfter("override fun onChordKey(")
            .substringBefore("private fun closeAiPanel(")
        assertTrue(
            "onChordKey must check unified English key-press state before invoking engine.processKey",
            onChordKeyBody.contains("isKeyPressEnglish()"),
        )
    }

    @Test
    fun `unified search suppresses voice input on space bar and gates all host input writes`() {
        assertFalse(
            KeytaoVoiceInput.isOffered(
                recognitionAvailable = true,
                privacyAllowed = true,
                hasComposition = false,
                hasConfiguredAction = false,
                permanentlyDenied = false,
                searchActive = true,
            ),
        )
        assertTrue(
            KeytaoVoiceInput.isOffered(
                recognitionAvailable = true,
                privacyAllowed = true,
                hasComposition = false,
                hasConfiguredAction = false,
                permanentlyDenied = false,
                searchActive = false,
            ),
        )

        val calls = mutableListOf<String>()
        val fakeConnection = Proxy.newProxyInstance(
            InputConnection::class.java.classLoader,
            arrayOf(InputConnection::class.java),
        ) { _, method, args ->
            calls.add("${method.name}(${args?.joinToString(",") ?: ""})")
            when (method.returnType) {
                java.lang.Boolean.TYPE -> true
                java.lang.Integer.TYPE -> 0
                else -> null
            }
        } as InputConnection

        var searchQuery: String? = ""
        val gate = KeytaoHostInputGate(
            isSearchActive = { searchQuery != null },
            onSearchAppend = { text -> searchQuery = searchQuery.orEmpty() + text },
            onSearchDeleteBefore = { count, replaceOriginal ->
                searchQuery = KeytaoHostInputGate.applyDeleteBeforeToQuery(
                    query = searchQuery.orEmpty(),
                    deleteCodePoints = count,
                    replaceOriginal = replaceOriginal,
                )
            },
        )

        // 1. Voice dictation partial + final while search is open -> dropped, host untouched.
        assertFalse(gate.setVoiceComposingText(fakeConnection, "测试语音"))
        assertFalse(gate.commitVoiceText(fakeConnection, "测试语音"))

        // 2. Direct commit / clipboard paste -> routed to query, host untouched.
        assertTrue(gate.commitText(fakeConnection, "开心"))
        assertEquals("开心", searchQuery)

        // 3. Inline correction with deleteBefore + replaceOriginal -> updates query, host untouched.
        assertTrue(
            gate.applyEngineState(
                connection = fakeConnection,
                deleteBefore = 1,
                replaceOriginal = "心",
                committed = "星",
            ) { conn ->
                conn.deleteSurroundingText(1, 0)
                conn.commitText("星", 1)
            },
        )
        assertEquals("开星", searchQuery)

        // 4. Ding-gong (顶功): commit previous word while starting new preedit -> query updated, host untouched.
        assertTrue(
            gate.applyEngineState(
                connection = fakeConnection,
                deleteBefore = 0,
                replaceOriginal = null,
                committed = "球",
            ) { conn ->
                conn.commitText("球", 1)
                conn.setComposingText("ab", 1)
            },
        )
        assertEquals("开星球", searchQuery)

        // 5. Edit actions, line break, cursor selection, delete, context actions, AI hostConnection -> all blocked.
        assertNull(gate.hostConnection(fakeConnection))
        assertFalse(gate.commitLineBreak(fakeConnection))
        assertFalse(gate.deleteSurroundingText(fakeConnection, 1, 0))
        assertFalse(gate.deleteSurroundingTextInCodePoints(fakeConnection, 1, 0))
        assertFalse(gate.setSelection(fakeConnection, 0, 0))
        assertFalse(gate.finishComposingText(fakeConnection))
        assertFalse(gate.performEditorAction(fakeConnection, 6))
        assertFalse(gate.performContextMenuAction(fakeConnection, android.R.id.copy))
        assertFalse(gate.performContextMenuAction(fakeConnection, android.R.id.cut))
        assertFalse(gate.performContextMenuAction(fakeConnection, android.R.id.selectAll))
        assertFalse(gate.clearMetaKeyStates(fakeConnection, 1))
        assertTrue("Host InputConnection must remain completely untouched while search is open, saw: $calls", calls.isEmpty())

        // 6. Contract exception: tapping a search result DOES commit to the host App.
        assertTrue(gate.commitSearchResult(fakeConnection, "⭐"))
        assertEquals(listOf("commitText(⭐,1)"), calls)

        val viewSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        val voiceOfferedBody = viewSource.substringAfter("private fun isVoiceInputOffered(")
            .substringBefore("private var config:")
        assertTrue(
            "isVoiceInputOffered must return false while unified search is open",
            voiceOfferedBody.contains("emojiSearchQuery == null"),
        )

        val serviceSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        val voiceReqBody = serviceSource.substringAfter("override fun onVoiceInputRequested(")
            .substringBefore("private fun commitCompositionBeforeDirectInput(")
        assertTrue(
            "onVoiceInputRequested must refuse voice input while unified search is open",
            voiceReqBody.contains("emojiSearchQuery != null"),
        )
        assertTrue(
            "KeytaoInputMethodService must route host InputConnection mutations through hostInputGate",
            serviceSource.contains("hostInputGate"),
        )
    }

    @Test
    fun `hardware shift while unified search is open toggles search language instead of mutating Rime directly`() {
        val serviceSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        val onKeyUpBody = serviceSource.substringAfter("override fun onKeyUp(")
            .substringBefore("private fun logHardwareDevice(")
        val searchShiftBranch = onKeyUpBody.substringBefore("KeytaoRimeInput.processModifierTap")
        assertTrue(
            "onKeyUp must route hardware Shift tap during unified search to onUnifiedSearchToggleLanguage() before Rime processModifierTap",
            searchShiftBranch.contains("onUnifiedSearchToggleLanguage()"),
        )

        // Session roundtrip: Chinese -> hardware Shift -> English -> close restores Chinese;
        // English -> hardware Shift -> Chinese -> close restores English.
        val session = KeytaoSearchLanguageSession()
        session.enter(keyboardEnglishMode = false)
        assertTrue(session.toggle(hasComposition = true).searchEnglishMode)
        assertFalse(session.exit())

        session.enter(keyboardEnglishMode = true)
        assertFalse(session.toggle(hasComposition = false).searchEnglishMode)
        assertTrue(session.exit())
    }

    @Test
    fun `symbol page recent row and search strip optically center full-width punctuation horizontally`() {
        val cellWidth = 90f
        val advance = 60f
        // Opening full-width signs (ink on right half: 30..54, center 42 vs advance/2=30 -> shift -12)
        for (sign in listOf("【", "《", "「", "（")) {
            val offset = KeytaoSymbolOpticalCenter.horizontalOffsetPx(
                text = sign, isEmoji = false, isWide = false,
                advanceWidthPx = advance, inkLeftPx = 30f, inkRightPx = 54f, cellWidthPx = cellWidth,
            )
            assertEquals("opening sign $sign", -12f, offset, 0.01f)
            // Verify resulting ink center lands at cellCenter:
            val cellCenter = 150f
            val leftOrigin = (cellCenter + offset) - advance * 0.5f
            assertEquals(cellCenter, leftOrigin + (30f + 54f) * 0.5f, 0.01f)
        }
        // Closing full-width signs and left-leaning punctuation (ink on left half: 6..30 -> shift +12)
        for (sign in listOf("】", "》", "」", "）", "：", "；", "！", "？")) {
            val offset = KeytaoSymbolOpticalCenter.horizontalOffsetPx(
                text = sign, isEmoji = false, isWide = false,
                advanceWidthPx = advance, inkLeftPx = 6f, inkRightPx = 30f, cellWidthPx = cellWidth,
            )
            assertEquals("closing/punct sign $sign", 12f, offset, 0.01f)
        }
        // Symmetric sign: zero shift.
        assertEquals(
            0f,
            KeytaoSymbolOpticalCenter.horizontalOffsetPx("¥", false, false, 60f, 6f, 54f, cellWidth),
            0.01f,
        )
        // Kaomoji / wide cell and emoji stay untouched.
        assertEquals(
            0f,
            KeytaoSymbolOpticalCenter.horizontalOffsetPx("(^_^)", isEmoji = false, isWide = true, 80f, 10f, 78f, 160f),
            0.01f,
        )
        assertEquals(
            0f,
            KeytaoSymbolOpticalCenter.horizontalOffsetPx("😀", isEmoji = true, isWide = false, 70f, 8f, 68f, cellWidth),
            0.01f,
        )
        // Entry wider than cell stays untouched.
        assertEquals(
            0f,
            KeytaoSymbolOpticalCenter.horizontalOffsetPx("......", isEmoji = false, isWide = false, 95f, 5f, 92f, cellWidth),
            0.01f,
        )

        val viewSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        val bodyDraw = viewSource.substringAfter("private fun drawCategorizedBodyKeys(")
            .substringBefore("private fun drawStickyFooterKeys(")
        assertTrue(
            "drawCategorizedBodyKeys must optically center symbol cells horizontally",
            bodyDraw.contains("symbolOpticalOffsetX("),
        )
        val stripDraw = viewSource.substringAfter("private fun drawSearchResultStrip(")
            .substringBefore("private fun symbolOpticalOffsetX(")
        assertTrue(
            "drawSearchResultStrip must optically center symbol entries horizontally",
            stripDraw.contains("symbolOpticalOffsetX("),
        )
        val helperBody = viewSource.substringAfter("private fun symbolOpticalOffsetX(")
            .substringBefore("private fun drawSearchMagnifier(")
        assertTrue(
            "symbolOpticalOffsetX must delegate to KeytaoSymbolOpticalCenter.horizontalOffsetPx",
            helperBody.contains("KeytaoSymbolOpticalCenter.horizontalOffsetPx"),
        )
    }

    @Test
    fun `learning-off flag is propagated on view creation and preserved across view recreation`() {
        val noLearning = KeytaoEditorPolicy.resolvePrivacyMode(
            inputType = android.text.InputType.TYPE_CLASS_TEXT,
            imeOptions = 0x1000000, // IME_FLAG_NO_PERSONALIZED_LEARNING
        )
        assertFalse(noLearning.allowsLearning)
        val noSuggestions = KeytaoEditorPolicy.resolvePrivacyMode(
            inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS,
            imeOptions = 0,
        )
        assertFalse(noSuggestions.allowsLearning)
        val password = KeytaoEditorPolicy.resolvePrivacyMode(
            inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD,
            imeOptions = 0,
        )
        assertFalse(password.allowsLearning)
        for (mode in listOf(noLearning, noSuggestions, password)) {
            assertEquals(listOf("😀"), KeytaoRecentEntriesPolicy.record(listOf("😀"), "⭐", allowsLearning = mode.allowsLearning))
            assertEquals(listOf("，"), KeytaoRecentEntriesPolicy.record(listOf("，"), "→", allowsLearning = mode.allowsLearning))
            assertEquals(emptyList<String>(), KeytaoRecentEntriesPolicy.visible(listOf("😀"), allowsLearning = mode.allowsLearning))
        }

        val serviceSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        val createInputViewBody = serviceSource.substringAfter("override fun onCreateInputView(): View {")
            .substringBefore("override fun setInputView(")
        assertTrue(
            "onCreateInputView must propagate privacyMode.allowsLearning to the new KeytaoKeyboardView",
            createInputViewBody.contains("updateEmojiHistoryLearningAllowed(privacyMode.allowsLearning)"),
        )
        val viewSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        val restoreBody = viewSource.substringAfter("fun restoreNavigationFrom(")
            .substringBefore("fun toggleShift(")
        assertTrue(
            "restoreNavigationFrom must preserve emojiHistoryLearningAllowed across configuration changes",
            restoreBody.contains("emojiHistoryLearningAllowed = previous.emojiHistoryLearningAllowed"),
        )
    }

    @Test
    fun `search strip one result and two results leave empty space empty while honoring outer edge`() {
        val viewWidth = 400f
        val outer = 6f
        val stripTop = 50f
        val stripBottom = 94f
        val viewportWidth = viewWidth - outer * 2f
        val cellWidth = viewportWidth / KeytaoPageLayout.gridColumns(viewportWidth, wide = false, density = 1f)

        // One result (☕ for 咖啡): only the first cell and its left outer keyboard margin belong to ☕.
        val oneBox = listOf(KeyHitBox(outer, stripTop, outer + cellWidth, stripBottom))
        assertEquals(
            0,
            KeytaoPageLayout.findBoundedCellIndex(outer + cellWidth * 0.5f, 72f, oneBox, outer, viewWidth - outer, 0f, viewWidth),
        )
        assertEquals(
            0,
            KeytaoPageLayout.findBoundedCellIndex(1f, 72f, oneBox, outer, viewWidth - outer, 0f, viewWidth),
        )
        assertNull(
            KeytaoPageLayout.findBoundedCellIndex(outer + cellWidth + 1f, 72f, oneBox, outer, viewWidth - outer, 0f, viewWidth),
        )
        assertNull(
            KeytaoPageLayout.findBoundedCellIndex(viewWidth - 20f, 72f, oneBox, outer, viewWidth - outer, 0f, viewWidth),
        )
        assertNull(
            KeytaoPageLayout.findBoundedCellIndex(viewWidth - 1f, 72f, oneBox, outer, viewWidth - outer, 0f, viewWidth),
        )

        // Two results (☕, 🧋): both cells hit, boundary between them has no dead point, beyond cell 1 is empty.
        val twoBoxes = listOf(
            KeyHitBox(outer, stripTop, outer + cellWidth, stripBottom),
            KeyHitBox(outer + cellWidth, stripTop, outer + cellWidth * 2f, stripBottom),
        )
        assertEquals(
            0,
            KeytaoPageLayout.findBoundedCellIndex(2f, 72f, twoBoxes, outer, viewWidth - outer, 0f, viewWidth),
        )
        assertEquals(
            0,
            KeytaoPageLayout.findBoundedCellIndex(outer + cellWidth * 0.5f, 72f, twoBoxes, outer, viewWidth - outer, 0f, viewWidth),
        )
        assertNotNull(
            KeytaoPageLayout.findBoundedCellIndex(outer + cellWidth, 72f, twoBoxes, outer, viewWidth - outer, 0f, viewWidth),
        )
        assertEquals(
            1,
            KeytaoPageLayout.findBoundedCellIndex(outer + cellWidth * 1.5f, 72f, twoBoxes, outer, viewWidth - outer, 0f, viewWidth),
        )
        assertNull(
            KeytaoPageLayout.findBoundedCellIndex(outer + cellWidth * 2f + 1f, 72f, twoBoxes, outer, viewWidth - outer, 0f, viewWidth),
        )
        assertNull(
            KeytaoPageLayout.findBoundedCellIndex(viewWidth - 1f, 72f, twoBoxes, outer, viewWidth - outer, 0f, viewWidth),
        )

        // Full row reaching right outer edge: right outer keyboard margin belongs to the rightmost cell.
        val fullRow = (0 until 8).map { col ->
            KeyHitBox(outer + col * cellWidth, stripTop, outer + (col + 1) * cellWidth, stripBottom)
        }
        assertEquals(
            7,
            KeytaoPageLayout.findBoundedCellIndex(viewWidth - 1f, 72f, fullRow, outer, viewWidth - outer, 0f, viewWidth),
        )
    }

    @Test
    fun `page body last incomplete row, recents blanks, and landscape leave empty places empty`() {
        // Portrait (400dp wide -> 8 columns): 2 recents + 10 main items (row 0 full, row 1 has cols 0..1).
        val viewWidth = 400f
        val outer = 6f
        val bodyWidth = viewWidth - outer * 2f
        val recents = listOf("😀", "😎").map { KeySpec(label = it, value = it) }
        val tenItems = (1..10).map { KeySpec(label = "S$it", value = "S$it") }
        val portraitBody = KeytaoPageLayout.layoutBody(
            bodyLeft = outer,
            bodyWidth = bodyWidth,
            isEmojiPage = false,
            isKaomojiLayer = false,
            recents = recents,
            entries = tenItems,
            density = 1f,
        )
        val viewportTop = 50f
        val viewportBottom = 300f
        val colWidth = bodyWidth / 8f
        val recentRowY = viewportTop + portraitBody.recentCells.first().top + 21f
        val mainRow0Y = viewportTop + portraitBody.mainCells.first().top + 21f
        val mainRow1Y = viewportTop + portraitBody.mainCells.last().top + 21f

        // "最近" label header and divider slot are empty.
        assertNull(
            KeytaoPageLayout.findNearestCellIndex(
                x = outer + 10f, y = viewportTop + 10f, cells = portraitBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + bodyWidth, outerLeft = 0f, outerRight = viewWidth,
            ),
        )
        assertNull(
            KeytaoPageLayout.findNearestCellIndex(
                x = outer + 10f, y = viewportTop + portraitBody.dividerY!!, cells = portraitBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + bodyWidth, outerLeft = 0f, outerRight = viewWidth,
            ),
        )
        // Incomplete recent row (only cols 0..1): col 4 is empty.
        assertNull(
            KeytaoPageLayout.findNearestCellIndex(
                x = outer + colWidth * 4.5f, y = recentRowY, cells = portraitBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + bodyWidth, outerLeft = 0f, outerRight = viewWidth,
            ),
        )
        // Full main row 0: left and right outer keyboard edges hit col 0 and col 7.
        assertEquals(
            recents.size + 0,
            KeytaoPageLayout.findNearestCellIndex(
                x = 1f, y = mainRow0Y, cells = portraitBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + bodyWidth, outerLeft = 0f, outerRight = viewWidth,
            ),
        )
        assertEquals(
            recents.size + 7,
            KeytaoPageLayout.findNearestCellIndex(
                x = viewWidth - 1f, y = mainRow0Y, cells = portraitBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + bodyWidth, outerLeft = 0f, outerRight = viewWidth,
            ),
        )
        // Incomplete last row (main row 1, cols 0..1): left edge hits S9, empty right and right outer edge are empty.
        assertEquals(
            recents.size + 8,
            KeytaoPageLayout.findNearestCellIndex(
                x = 1f, y = mainRow1Y, cells = portraitBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + bodyWidth, outerLeft = 0f, outerRight = viewWidth,
            ),
        )
        assertNull(
            KeytaoPageLayout.findNearestCellIndex(
                x = outer + colWidth * 5.5f, y = mainRow1Y, cells = portraitBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + bodyWidth, outerLeft = 0f, outerRight = viewWidth,
            ),
        )
        assertNull(
            KeytaoPageLayout.findNearestCellIndex(
                x = viewWidth - 1f, y = mainRow1Y, cells = portraitBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + bodyWidth, outerLeft = 0f, outerRight = viewWidth,
            ),
        )
        // Space below last row (even at left keyboard edge) is empty.
        val belowLastRowY = viewportTop + portraitBody.mainCells.last().bottom + 20f
        assertNull(
            KeytaoPageLayout.findNearestCellIndex(
                x = 1f, y = belowLastRowY, cells = portraitBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + bodyWidth, outerLeft = 0f, outerRight = viewWidth,
            ),
        )

        // Landscape (800dp wide -> 14 standard columns): 5 entries occupy only cols 0..4 of row 0.
        val landWidth = 800f
        val landBodyWidth = landWidth - outer * 2f
        val fiveItems = (1..5).map { KeySpec(label = "L$it", value = "L$it") }
        val landscapeBody = KeytaoPageLayout.layoutBody(
            bodyLeft = outer,
            bodyWidth = landBodyWidth,
            isEmojiPage = false,
            isKaomojiLayer = false,
            recents = emptyList(),
            entries = fiveItems,
            density = 1f,
        )
        assertEquals(14, landscapeBody.mainColumns)
        val landColWidth = landBodyWidth / 14f
        assertEquals(
            4,
            KeytaoPageLayout.findNearestCellIndex(
                x = outer + landColWidth * 4.5f, y = viewportTop + 21f, cells = landscapeBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + landBodyWidth, outerLeft = 0f, outerRight = landWidth,
            ),
        )
        assertNull(
            KeytaoPageLayout.findNearestCellIndex(
                x = outer + landColWidth * 10.5f, y = viewportTop + 21f, cells = landscapeBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + landBodyWidth, outerLeft = 0f, outerRight = landWidth,
            ),
        )
        assertNull(
            KeytaoPageLayout.findNearestCellIndex(
                x = landWidth - 1f, y = viewportTop + 21f, cells = landscapeBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + landBodyWidth, outerLeft = 0f, outerRight = landWidth,
            ),
        )
        assertNull(
            KeytaoPageLayout.findNearestCellIndex(
                x = outer + landColWidth * 2f, y = viewportTop + 60f, cells = landscapeBody.allCells, scrollY = 0f,
                viewportTop = viewportTop, viewportBottom = viewportBottom,
                contentLeft = outer, contentRight = outer + landBodyWidth, outerLeft = 0f, outerRight = landWidth,
            ),
        )
    }

    @Test
    fun `tap just above p routes to p within half row gap and stays empty higher up`() {
        val viewWidth = 400f
        val outer = 6f
        val stripLayout = KeytaoPageLayout.computeSearchStripAndRows(
            barHeight = 50f,
            keyboardBottom = 338f,
            rowCount = 4,
            verticalGap = 6f,
            density = 1f,
        )
        val viewportWidth = viewWidth - outer * 2f
        val cellWidth = viewportWidth / KeytaoPageLayout.gridColumns(viewportWidth, wide = false, density = 1f)
        val coffeeBox = listOf(KeyHitBox(outer, stripLayout.stripTop, outer + cellWidth, stripLayout.stripBottom))

        // Row 0 letters q..p at y = letterStartY .. letterStartY + letterRowHeight.
        val keyWidth = (viewportWidth - 9f * 4f) / 10f
        val row0Boxes = (0 until 10).map { col ->
            val left = outer + col * (keyWidth + 4f)
            KeyHitBox(left, stripLayout.letterStartY, left + keyWidth, stripLayout.letterStartY + stripLayout.letterRowHeight)
        }
        val pCenterX = (row0Boxes[9].left + row0Boxes[9].right) * 0.5f
        val qCenterX = (row0Boxes[0].left + row0Boxes[0].right) * 0.5f

        // Tap inside the empty part of the result row above p (outside half row gap of p) -> EMPTY, never ☕.
        val abovePInStrip = KeytaoPageLayout.resolveSearchStripTouch(
            x = pCenterX,
            y = stripLayout.stripBottom - 1f,
            stripBoxes = coffeeBox,
            stripViewportLeft = outer,
            stripViewportTop = stripLayout.stripTop,
            stripViewportRight = viewWidth - outer,
            stripViewportBottom = stripLayout.stripBottom,
            outerLeft = 0f,
            outerRight = viewWidth,
            letterStartY = stripLayout.letterStartY,
            letterRowGap = stripLayout.letterRowGap,
            keyBoxes = row0Boxes,
        )
        assertEquals(KeytaoSearchStripHitKind.EMPTY, abovePInStrip.kind)
        assertNull(abovePInStrip.index)

        // Tap within half the row gap directly above p -> belongs to p (index 9).
        val withinHalfGapAboveP = KeytaoPageLayout.resolveSearchStripTouch(
            x = pCenterX,
            y = stripLayout.letterStartY - stripLayout.letterRowGap * 0.5f + 0.5f,
            stripBoxes = coffeeBox,
            stripViewportLeft = outer,
            stripViewportTop = stripLayout.stripTop,
            stripViewportRight = viewWidth - outer,
            stripViewportBottom = stripLayout.stripBottom,
            outerLeft = 0f,
            outerRight = viewWidth,
            letterStartY = stripLayout.letterStartY,
            letterRowGap = stripLayout.letterRowGap,
            keyBoxes = row0Boxes,
        )
        assertEquals(KeytaoSearchStripHitKind.LETTER, withinHalfGapAboveP.kind)
        assertEquals(9, withinHalfGapAboveP.index)

        // Even if the result row extends all the way down to letterStartY, an empty point within
        // half the row gap of p belongs to p, while a point inside ☕ still belongs to ☕.
        val flushEmptyAboveP = KeytaoPageLayout.resolveSearchStripTouch(
            x = pCenterX,
            y = stripLayout.letterStartY - stripLayout.letterRowGap * 0.5f + 0.5f,
            stripBoxes = coffeeBox,
            stripViewportLeft = outer,
            stripViewportTop = stripLayout.stripTop,
            stripViewportRight = viewWidth - outer,
            stripViewportBottom = stripLayout.letterStartY,
            outerLeft = 0f,
            outerRight = viewWidth,
            letterStartY = stripLayout.letterStartY,
            letterRowGap = stripLayout.letterRowGap,
            keyBoxes = row0Boxes,
        )
        assertEquals(KeytaoSearchStripHitKind.LETTER, flushEmptyAboveP.kind)
        assertEquals(9, flushEmptyAboveP.index)

        val aboveQInCoffee = KeytaoPageLayout.resolveSearchStripTouch(
            x = qCenterX,
            y = stripLayout.stripBottom - 1f,
            stripBoxes = coffeeBox,
            stripViewportLeft = outer,
            stripViewportTop = stripLayout.stripTop,
            stripViewportRight = viewWidth - outer,
            stripViewportBottom = stripLayout.stripBottom,
            outerLeft = 0f,
            outerRight = viewWidth,
            letterStartY = stripLayout.letterStartY,
            letterRowGap = stripLayout.letterRowGap,
            keyBoxes = row0Boxes,
        )
        assertEquals(KeytaoSearchStripHitKind.CELL, aboveQInCoffee.kind)
        assertEquals(0, aboveQInCoffee.index)

        // Tight landscape (shrunk letterRowGap = 2dp): empty strip above p is EMPTY, within 1dp of p hits p.
        val tightLandscape = KeytaoPageLayout.computeSearchStripAndRows(
            barHeight = 38f,
            keyboardBottom = 210f,
            rowCount = 5,
            verticalGap = 6f,
            density = 1f,
        )
        val landWidth = 800f
        val landCellW = (landWidth - outer * 2f) / KeytaoPageLayout.gridColumns(landWidth - outer * 2f, wide = false, density = 1f)
        val landCoffee = listOf(KeyHitBox(outer, tightLandscape.stripTop, outer + landCellW, tightLandscape.stripBottom))
        val landKeyW = (landWidth - outer * 2f - 9f * 4f) / 10f
        val landRow0 = (0 until 10).map { col ->
            val left = outer + col * (landKeyW + 4f)
            KeyHitBox(left, tightLandscape.letterStartY, left + landKeyW, tightLandscape.letterStartY + tightLandscape.letterRowHeight)
        }
        val landPCenterX = (landRow0[9].left + landRow0[9].right) * 0.5f
        assertEquals(
            KeytaoSearchStripHitKind.EMPTY,
            KeytaoPageLayout.resolveSearchStripTouch(
                x = landPCenterX, y = tightLandscape.stripBottom - 1f, stripBoxes = landCoffee,
                stripViewportLeft = outer, stripViewportTop = tightLandscape.stripTop,
                stripViewportRight = landWidth - outer, stripViewportBottom = tightLandscape.stripBottom,
                outerLeft = 0f, outerRight = landWidth,
                letterStartY = tightLandscape.letterStartY, letterRowGap = tightLandscape.letterRowGap,
                keyBoxes = landRow0,
            ).kind,
        )
        val landNearP = KeytaoPageLayout.resolveSearchStripTouch(
            x = landPCenterX, y = tightLandscape.letterStartY - tightLandscape.letterRowGap * 0.5f + 0.25f,
            stripBoxes = landCoffee,
            stripViewportLeft = outer, stripViewportTop = tightLandscape.stripTop,
            stripViewportRight = landWidth - outer, stripViewportBottom = tightLandscape.stripBottom,
            outerLeft = 0f, outerRight = landWidth,
            letterStartY = tightLandscape.letterStartY, letterRowGap = tightLandscape.letterRowGap,
            keyBoxes = landRow0,
        )
        assertEquals(KeytaoSearchStripHitKind.LETTER, landNearP.kind)
        assertEquals(9, landNearP.index)
    }

    @Test
    fun `between two neighbouring cells leaves no dead point for contiguous and gapped grids`() {
        // Contiguous cells including float-rounding ULP gap between adjacent edges.
        val contiguous = listOf(
            KeyHitBox(6f, 50f, 152.99998f, 92f),
            KeyHitBox(153f, 50f, 300f, 92f),
            KeyHitBox(6f, 92f, 153f, 134f),
            KeyHitBox(153f, 92f, 300f, 134f),
        )
        assertNotNull(KeytaoPageLayout.findBoundedCellIndex(152.99999f, 70f, contiguous, 6f, 394f, 0f, 400f, cellGap = 0f))
        assertNotNull(KeytaoPageLayout.findBoundedCellIndex(153f, 70f, contiguous, 6f, 394f, 0f, 400f, cellGap = 0f))
        assertNotNull(KeytaoPageLayout.findBoundedCellIndex(70f, 92f, contiguous, 6f, 394f, 0f, 400f, cellGap = 0f))
        assertNotNull(KeytaoPageLayout.findBoundedCellIndex(153f, 92f, contiguous, 6f, 394f, 0f, 400f, cellGap = 0f))

        // Explicit cellGap = 4f (halfGap = 2f): midpoints and 4-way corner hit a cell, beyond halfGap is empty.
        val gapped = listOf(
            KeyHitBox(6f, 50f, 46f, 90f),
            KeyHitBox(50f, 50f, 90f, 90f),
            KeyHitBox(6f, 94f, 46f, 134f),
            KeyHitBox(50f, 94f, 90f, 134f),
        )
        assertEquals(0, KeytaoPageLayout.findBoundedCellIndex(47f, 70f, gapped, 6f, 394f, 0f, 400f, cellGap = 4f))
        assertNotNull(KeytaoPageLayout.findBoundedCellIndex(48f, 70f, gapped, 6f, 394f, 0f, 400f, cellGap = 4f))
        assertEquals(1, KeytaoPageLayout.findBoundedCellIndex(49f, 70f, gapped, 6f, 394f, 0f, 400f, cellGap = 4f))
        assertNotNull(KeytaoPageLayout.findBoundedCellIndex(26f, 92f, gapped, 6f, 394f, 0f, 400f, cellGap = 4f))
        assertNotNull(KeytaoPageLayout.findBoundedCellIndex(48f, 92f, gapped, 6f, 394f, 0f, 400f, cellGap = 4f))
        // Same halfGap distance (2f) applies on open sides; 2.5f outside is empty.
        assertEquals(1, KeytaoPageLayout.findBoundedCellIndex(92f, 70f, gapped, 6f, 394f, 0f, 400f, cellGap = 4f))
        assertNull(KeytaoPageLayout.findBoundedCellIndex(92.5f, 70f, gapped, 6f, 394f, 0f, 400f, cellGap = 4f))
        assertEquals(2, KeytaoPageLayout.findBoundedCellIndex(26f, 136f, gapped, 6f, 394f, 0f, 400f, cellGap = 4f))
        assertNull(KeytaoPageLayout.findBoundedCellIndex(26f, 136.5f, gapped, 6f, 394f, 0f, 400f, cellGap = 4f))
    }

    @Test
    fun `keyboard view keeps empty places silent while preserving drag scroll, tabs, and footer hit rules`() {
        val viewSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()

        // Search strip hit-test uses bounded cell lookup, never unbounded minByOrNull.
        val findStripBody = viewSource.substringAfter("private fun findSearchStripItem(")
            .substringBefore("private fun findKeyIndex(")
        assertFalse(
            "findSearchStripItem must not assign far-away empty strip points via minByOrNull",
            findStripBody.contains("minByOrNull"),
        )
        assertTrue(
            "findSearchStripItem must delegate to KeytaoPageLayout.findBoundedCellIndex",
            findStripBody.contains("KeytaoPageLayout.findBoundedCellIndex("),
        )

        // Page body uses bounded cell lookup while tabs, bottom row, and letters keep nearest-key lookup.
        val findKeyBody = viewSource.substringAfter("private fun findKeyIndex(")
            .substringBefore("private fun isInKeyTouchArea(")
        assertTrue(
            "findKeyIndex PAGE_CELL branch must delegate to KeytaoPageLayout.findBoundedCellIndex",
            findKeyBody.contains("KeytaoPageLayout.findBoundedCellIndex("),
        )
        assertTrue(
            "findKeyIndex must keep KeytaoRowLayout.findNearestKeyIndex for letters, tabs, and footer",
            findKeyBody.contains("KeytaoRowLayout.findNearestKeyIndex("),
        )

        // ACTION_DOWN in search strip routes empty letter-reach points to letter keys and keeps
        // empty strip touches armed for horizontal drag scrolling with pressedSearchStripItem == null.
        val downStripBranch = viewSource.substringAfter("if (emojiSearchQuery != null && !searchStripViewport.isEmpty &&")
            .substringBefore("val hasRimeCandidates")
        assertTrue(
            "ACTION_DOWN in search strip must check isInEmptySearchStripLetterReach",
            downStripBranch.contains("isInEmptySearchStripLetterReach("),
        )
        assertTrue(
            "ACTION_DOWN in empty search strip must arm searchStripTouchActive for scrolling",
            downStripBranch.contains("searchStripTouchActive = true"),
        )

        // Dragging from an empty search strip scrolls without pressing/activating any item;
        // lifting without dragging on an empty place never activates an item.
        val moveStripBranch = viewSource.substringAfter("searchStripTouchActive -> {")
            .substringBefore("pageTabTouchActive -> {")
        assertTrue(
            "MOVE in search strip must track pressed state via findSearchStripItem so outer-edge presses hold",
            moveStripBranch.contains("findSearchStripItem(x, y) !== pressedSearchStripItem"),
        )
        val finishStripBranch = viewSource.substringAfter("if (searchStripTouchActive) {")
            .substringBefore("if (pageTabTouchActive) {")
        assertFalse(
            "finishPanelGesture must not activate a search strip item when DOWN landed on an empty place",
            finishStripBranch.contains("?: findSearchStripItem("),
        )
        assertTrue(
            "finishPanelGesture must require pressed != null and matching hit on UP",
            finishStripBranch.contains("pressed != null && findSearchStripItem(x, y) === pressed"),
        )

        // Dragging from an empty page body place still scrolls (keyboardScrollTouchActive is true when
        // findKey returns null) while beginKeyTouch is skipped (no press look, sound, vibration, or text).
        val scrollDownSection = viewSource.substringAfter("keyboardScrollTouchActive = !candidateTouchActive &&")
            .substringBefore("stopLongPressAndRepeat()")
        assertTrue(
            "keyboardScrollTouchActive must stay enabled when findKey returns null on an empty page body place",
            scrollDownSection.contains("findKey(event.x, event.y)?.spec?.stack.isNullOrEmpty()"),
        )
        val beginKeySection = viewSource.substringAfter("beginSettingControl(event.x, event.y)")
            .substringBefore("if (candidateTouchActive || toolbarTouchActive")
        assertTrue(
            "ACTION_DOWN must only call beginKeyTouch when findKey returns non-null",
            beginKeySection.contains("findKey(event.x, event.y)?.let { key ->"),
        )
    }
}
