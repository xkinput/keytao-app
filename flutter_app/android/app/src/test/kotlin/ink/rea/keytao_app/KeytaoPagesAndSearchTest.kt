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
}
