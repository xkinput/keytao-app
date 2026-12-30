package ink.rea.keytao_app

import android.view.MotionEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoImeInteractionPolicyTest {
    @Test
    fun candidateWordMenuUsesHideForStockAndDeleteForLearnedWords() {
        assertEquals(
            listOf("pin_candidate", "hide_candidate", "edit_code_order", "insert_code_word"),
            candidateWordActions(hasTarget = true, hasPackage = true, canDelete = false),
        )
        assertEquals(
            listOf("pin_candidate", "delete", "edit_code_order", "insert_code_word"),
            candidateWordActions(hasTarget = true, hasPackage = true, canDelete = true),
        )
    }

    @Test
    fun candidateWordMenuOpensOnlyWhenAnActionIsAvailable() {
        assertTrue(candidateWordActions(hasTarget = false, hasPackage = false, canDelete = false).isEmpty())
        assertEquals(
            listOf("delete"),
            candidateWordActions(hasTarget = false, hasPackage = false, canDelete = true),
        )
        assertEquals(
            listOf("edit_code_order", "insert_code_word"),
            candidateWordActions(hasTarget = true, hasPackage = false, canDelete = false),
        )
    }
    @Test
    fun `next page follows the final candidate within the scrolling viewport`() {
        for (width in listOf(90f, 160f, 360f, 820f)) {
            for (previous in listOf(false, true)) {
                for (next in listOf(false, true)) {
                    val layout = CandidateStripLayout(width, 6f, 48f, KeytaoPanelNavigation(previous, next))
                    assertEquals(previous, layout.previousLeft != null)
                    assertTrue(layout.viewportRight - layout.viewportLeft >= layout.buttonWidth - 0.001f)
                    assertEquals(width - 6f, layout.expandLeft + layout.buttonWidth, 0.001f)
                    assertEquals(layout.expandLeft, layout.viewportRight, 0.001f)
                    layout.previousLeft?.let {
                        assertEquals(6f, it, 0.001f)
                        assertEquals(layout.viewportLeft, it + layout.buttonWidth, 0.001f)
                    }
                    val content = width * 2 + layout.trailingSpace(4f)
                    assertNull(layout.nextLeft(content, 0f))
                    val end = content - (layout.viewportRight - layout.viewportLeft)
                    if (next) {
                        assertEquals(layout.viewportRight - layout.buttonWidth, layout.nextLeft(content, end)!!, 0.001f)
                    } else {
                        assertNull(layout.nextLeft(content, end))
                        assertEquals(0f, layout.trailingSpace(4f), 0f)
                    }
                }
            }
        }
        val short = CandidateStripLayout(360f, 6f, 48f, KeytaoPanelNavigation(false, true))
        val content = 36f + short.trailingSpace(4f)
        assertEquals(short.viewportLeft + 36f + 4f, short.nextLeft(content, 0f)!!, 0.001f)
    }

    @Test
    fun `mouse secondary events never commit the row or swallow the next primary click`() {
        val pointer = CandidateSecondaryClick()
        var menus = 0
        val open = { menus++; true }
        for (time in listOf(10L, 20L)) {
            assertTrue(pointer.button(MotionEvent.ACTION_BUTTON_PRESS, time, open))
            assertTrue(pointer.button(MotionEvent.ACTION_BUTTON_RELEASE, time, open))
        }
        assertTrue(pointer.touch(MotionEvent.ACTION_DOWN, 30, true, open))
        assertTrue(pointer.button(MotionEvent.ACTION_BUTTON_PRESS, 30, open))
        assertTrue(pointer.button(MotionEvent.ACTION_BUTTON_RELEASE, 30, open))
        assertTrue(pointer.touch(MotionEvent.ACTION_UP, 30, false, open))
        assertFalse(pointer.touch(MotionEvent.ACTION_DOWN, 40, false, open))
        assertFalse(pointer.touch(MotionEvent.ACTION_UP, 40, false, open))
        assertEquals(3, menus)
    }

    @Test
    fun `expanded rows preserve the raw code and package even for identical words`() {
        val source = CandidateWordTarget("package-a", "keytao", "fy", "first")
        assertTrue(source.copy(word = "second").hasSameSource(source))
        assertFalse(source.copy(code = "fyv").hasSameSource(source))
        assertFalse(source.copy(schema = "keytao-yjl").hasSameSource(source))
        assertFalse(source.copy(packageKey = "package-b").hasSameSource(source))
        assertFalse(source.hasSameSource(null))
    }

    @Test
    fun `clipboard recording and history visibility honor every privacy setting combination`() {
        val cases = listOf(
            Triple(false, false, false) to (false to true),
            Triple(false, false, true) to (false to true),
            Triple(false, true, false) to (false to true),
            Triple(false, true, true) to (false to false),
            Triple(true, false, false) to (true to true),
            Triple(true, false, true) to (true to true),
            Triple(true, true, false) to (true to true),
            Triple(true, true, true) to (false to false),
        )

        for ((settings, expected) in cases) {
            val (historyEnabled, hideSensitive, sensitiveField) = settings
            val message = "historyEnabled=$historyEnabled hideSensitive=$hideSensitive sensitiveField=$sensitiveField"
            assertEquals(
                message,
                expected.first,
                shouldRecordClipboard(historyEnabled, hideSensitive, sensitiveField),
            )
            assertEquals(message, expected.second, shouldShowClipboardHistory(hideSensitive, sensitiveField))
        }
    }

    @Test
    fun `clipboard suggestions require recording and hints while pinned history keeps its privacy rule`() {
        for (historyEnabled in listOf(false, true)) {
            for (suggestionEnabled in listOf(false, true)) {
                for (hideSensitive in listOf(false, true)) {
                    for (sensitiveField in listOf(false, true)) {
                        val visible = !hideSensitive || !sensitiveField
                        val message = "history=$historyEnabled suggestion=$suggestionEnabled hideSensitive=$hideSensitive sensitiveField=$sensitiveField"
                        assertEquals(
                            message,
                            historyEnabled && suggestionEnabled && visible,
                            shouldSuggestClipboard(historyEnabled, suggestionEnabled, hideSensitive, sensitiveField),
                        )
                        assertEquals(message, visible, shouldShowClipboardHistory(hideSensitive, sensitiveField))
                    }
                }
            }
        }
    }

    @Test
    fun `clipboard suggestion accepts the exact configured timeout and rejects stale or future clips`() {
        val now = 1_000_000L
        for (timeoutSec in listOf(5, 30, 120)) {
            val windowMs = timeoutSec * 1_000L

            assertTrue(shouldOfferClipboardSuggestion("recent", now, now, null, windowMs))
            assertTrue(shouldOfferClipboardSuggestion("boundary", now - windowMs, now, null, windowMs))
            assertFalse(shouldOfferClipboardSuggestion("expired", now - windowMs - 1L, now, null, windowMs))
            assertFalse(shouldOfferClipboardSuggestion("future", now + 1L, now, null, windowMs))
        }
    }

    @Test
    fun `clipboard suggestion is offered only for a recent unoffered clip`() {
        val now = 1_000_000L
        val windowMs = 300_000L
        val lastOffered = ClipboardSuggestionOffer(text = "same", timestamp = 900_000L)

        assertTrue(shouldOfferClipboardSuggestion("recent", 900_000L, now, null, windowMs))
        assertFalse(shouldOfferClipboardSuggestion("old", 699_999L, now, null, windowMs))
        assertFalse(shouldOfferClipboardSuggestion("same", 900_000L, now, lastOffered, windowMs))
        assertTrue(shouldOfferClipboardSuggestion("new", 0L, now, lastOffered, windowMs))
        assertFalse(shouldOfferClipboardSuggestion("same", 0L, now, lastOffered, windowMs))
    }

    @Test
    fun `shouldRecordClipboardNow covers hidden, shown, sensitive field, sensitive clip, history off, and cleared states`() {
        fun decision(
            configLoaded: Boolean = true,
            historyEnabled: Boolean = true,
            hideSensitive: Boolean = true,
            inputViewShown: Boolean = false,
            hasActiveEditor: Boolean = false,
            sensitiveField: Boolean = false,
            clipMarkedSensitive: Boolean = false,
            captureSuppressedFromSensitiveField: Boolean = false,
            clearedOrDeletedCurrentClip: Boolean = false,
            source: ClipboardCaptureSource = ClipboardCaptureSource.CLIP_CHANGED,
        ): Boolean = shouldRecordClipboardNow(
            ClipboardRecordDecisionInput(
                configLoaded = configLoaded,
                historyEnabled = historyEnabled,
                hideSensitive = hideSensitive,
                inputViewShown = inputViewShown,
                hasActiveEditor = hasActiveEditor,
                sensitiveField = sensitiveField,
                clipMarkedSensitive = clipMarkedSensitive,
                captureSuppressedFromSensitiveField = captureSuppressedFromSensitiveField,
                clearedOrDeletedCurrentClip = clearedOrDeletedCurrentClip,
                source = source,
            ),
        )

        // History off or config not loaded: never record (shown or hidden).
        assertFalse(decision(configLoaded = false))
        assertFalse(decision(historyEnabled = false, inputViewShown = false))
        assertFalse(decision(historyEnabled = false, inputViewShown = true))

        // Hidden with no active editor: records normal copies; stale last-field sensitive flag must NOT block.
        assertTrue(decision(inputViewShown = false, hasActiveEditor = false, sensitiveField = false))
        assertTrue(decision(inputViewShown = false, hasActiveEditor = false, sensitiveField = true))

        // Hidden while a password/sensitive field is STILL focused (active editor): stricter rule blocks it.
        assertFalse(decision(inputViewShown = false, hasActiveEditor = true, sensitiveField = true, hideSensitive = true))
        assertTrue(decision(inputViewShown = false, hasActiveEditor = true, sensitiveField = true, hideSensitive = false))

        // Shown in normal vs sensitive field.
        assertTrue(decision(inputViewShown = true, hasActiveEditor = true, sensitiveField = false))
        assertFalse(decision(inputViewShown = true, hasActiveEditor = true, sensitiveField = true, hideSensitive = true))
        assertTrue(decision(inputViewShown = true, hasActiveEditor = true, sensitiveField = true, hideSensitive = false))

        // Clip marked EXTRA_IS_SENSITIVE: blocked when hideSensitive is on, allowed when off.
        assertFalse(decision(clipMarkedSensitive = true, hideSensitive = true))
        assertTrue(decision(clipMarkedSensitive = true, hideSensitive = false))

        // Suppression from a prior sensitive field blocks EXISTING_CLIP on reopen,
        // but a brand-new CLIP_CHANGED outside a sensitive field is recorded.
        assertFalse(decision(captureSuppressedFromSensitiveField = true, source = ClipboardCaptureSource.EXISTING_CLIP))
        assertTrue(decision(captureSuppressedFromSensitiveField = true, source = ClipboardCaptureSource.CLIP_CHANGED))

        // Cleared or deleted current clip stays suppressed on EXISTING_CLIP,
        // while a new copy of the same text (CLIP_CHANGED) is recorded.
        assertFalse(decision(clearedOrDeletedCurrentClip = true, source = ClipboardCaptureSource.EXISTING_CLIP))
        assertTrue(decision(clearedOrDeletedCurrentClip = true, source = ClipboardCaptureSource.CLIP_CHANGED))
    }

    @Test
    fun `isCoercedUriText filters media URIs and content URI coercions while keeping plain text and web URLs`() {
        assertFalse(isCoercedUriText("hello", null, null, null))
        assertFalse(isCoercedUriText("https://example.com", null, null, null))
        assertFalse(isCoercedUriText("https://example.com", "https://example.com", "https", "text/uri-list"))
        assertFalse(isCoercedUriText("http://example.com/path", "http://example.com/path", "http", "text/plain"))
        assertTrue(isCoercedUriText("caption", "content://media/1", "content", "image/jpeg"))
        assertTrue(isCoercedUriText("content://provider/doc/1", "content://provider/doc/1", "content", "text/plain"))
        assertFalse(isCoercedUriText("real copied text", "content://provider/doc/1", "content", "text/plain"))
    }

    @Test
    fun `PendingClipboardQueue preserves arrival order, bounds capacity, and merges into history newest-first`() {
        val queue = PendingClipboardQueue<StoredClipboardItem>(capacity = 3)
        assertTrue(queue.isEmpty())
        queue.enqueue(StoredClipboardItem("A", 100L, text = "A"))
        queue.enqueue(StoredClipboardItem("B", 200L, text = "B"))
        queue.enqueue(StoredClipboardItem("C", 300L, text = "C"))
        queue.enqueue(StoredClipboardItem("D", 400L, text = "D"))

        assertEquals(3, queue.size)
        val drained = queue.drain()
        assertEquals(listOf("B", "C", "D"), drained.map { it.key })
        assertTrue(queue.isEmpty())

        val history = ClipboardHistoryState(historyLimit = 50)
        history.remember(StoredClipboardItem("OLD", 50L, text = "OLD"))
        drained.forEach { history.remember(it) }
        assertEquals(listOf("D", "C", "B", "OLD"), history.items.map { it.key })

        // Same-timestamp copies still preserve arrival order (newest first) when drained into history.
        val sameTsQueue = PendingClipboardQueue<StoredClipboardItem>(capacity = 10)
        sameTsQueue.enqueue(StoredClipboardItem("X", 500L, text = "X"))
        sameTsQueue.enqueue(StoredClipboardItem("Y", 500L, text = "Y"))
        sameTsQueue.enqueue(StoredClipboardItem("Z", 500L, text = "Z"))
        val sameTsHistory = ClipboardHistoryState(historyLimit = 50)
        sameTsQueue.drain().forEach { sameTsHistory.remember(it) }
        assertEquals(listOf("Z", "Y", "X"), sameTsHistory.items.map { it.key })

        // Multi-item clip timestamps keep items in clip order even if completed out of order.
        val multiHistory = ClipboardHistoryState(historyLimit = 50)
        val base = 1_000L
        multiHistory.remember(StoredClipboardItem("third", clipboardItemTimestamp(base, 2), text = "third"))
        multiHistory.remember(StoredClipboardItem("first", clipboardItemTimestamp(base, 0), text = "first"))
        multiHistory.remember(StoredClipboardItem("second", clipboardItemTimestamp(base, 1), text = "second"))
        assertEquals(listOf("first", "second", "third"), multiHistory.items.map { it.key })
    }

    @Test
    fun `selectClipboardSuggestionOffers returns up to 5 recent unconsumed items newest first`() {
        val now = 1_000_000L
        val windowMs = 30_000L
        val items = listOf(
            StoredClipboardItem("old-pin", now - 60_000L, pinned = true, text = "old-pin"),
            StoredClipboardItem("c1", now - 25_000L, text = "c1"),
            StoredClipboardItem("c2", now - 20_000L, text = "c2"),
            StoredClipboardItem("c3", now - 15_000L, text = "c3"),
            StoredClipboardItem("c4", now - 10_000L, text = "c4"),
            StoredClipboardItem("c5", now - 5_000L, text = "c5"),
            StoredClipboardItem("c6", now - 1_000L, text = "c6"),
            StoredClipboardItem("media:img", now - 2_000L, fileName = "a.png", mime = "image/png", size = 100),
            StoredClipboardItem("media:pdf", now - 1_500L, fileName = "a.pdf", mime = "application/pdf", size = 100),
        )

        val textOnly = selectClipboardSuggestionOffers(
            items = items,
            now = now,
            windowMs = windowMs,
            consumedKeys = setOf("c5" to (now - 5_000L)),
            maxCount = 5,
            mediaCommitAccepted = { false },
        )
        assertEquals(listOf("c6", "c4", "c3", "c2", "c1"), textOnly.map { it.key })

        val withImage = selectClipboardSuggestionOffers(
            items = items,
            now = now,
            windowMs = windowMs,
            consumedKeys = emptySet(),
            maxCount = 5,
            mediaCommitAccepted = { it == "image/png" },
        )
        assertEquals(listOf("c6", "media:img", "c5", "c4", "c3"), withImage.map { it.key })
    }

    @Test
    fun `formatClipboardRelativeTime renders Chinese relative timestamps`() {
        val tz = java.util.TimeZone.getTimeZone("Asia/Shanghai")
        val nowCal = java.util.Calendar.getInstance(tz).apply {
            set(2026, java.util.Calendar.DECEMBER, 30, 14, 30, 0)
            set(java.util.Calendar.MILLISECOND, 0)
        }
        val now = nowCal.timeInMillis

        assertEquals("", formatClipboardRelativeTime(0L, now, tz))
        assertEquals("刚刚", formatClipboardRelativeTime(now - 10_000L, now, tz))
        assertEquals("1 分钟前", formatClipboardRelativeTime(now - 60_000L, now, tz))
        assertEquals("2 分钟前", formatClipboardRelativeTime(now - 150_000L, now, tz))
        assertEquals("3 小时前", formatClipboardRelativeTime(now - 3 * 3_600_000L, now, tz))
        assertEquals("昨天", formatClipboardRelativeTime(now - 24 * 3_600_000L, now, tz))
        assertEquals("12月20日", formatClipboardRelativeTime(now - 10L * 24 * 3_600_000L, now, tz))
    }

    @Test
    fun `ClipboardSuggestionTouchGuard prevents tapping a chip that just moved under the finger`() {
        val guard = ClipboardSuggestionTouchGuard(shiftLockoutMs = 240L)

        // Normal stationary tap succeeds.
        assertTrue(guard.beginPress("chip-a", 100f, nowMs = 1_000L))
        assertTrue(guard.canActivate("chip-a", 100f))

        // Chip shifted between down and up: tap is rejected.
        assertTrue(guard.beginPress("chip-b", 120f, nowMs = 1_500L))
        assertFalse(guard.canActivate("chip-b", 40f))

        // Different chip slid into the spot: tap is rejected.
        assertTrue(guard.beginPress("chip-b", 120f, nowMs = 2_000L))
        assertFalse(guard.canActivate("chip-c", 120f))

        // Immediately after a removal shift, rapid tap during lockout is rejected; after lockout succeeds.
        guard.recordShift(nowMs = 3_000L)
        assertFalse(guard.beginPress("chip-c", 120f, nowMs = 3_100L))
        assertFalse(guard.canActivate("chip-c", 120f))
        assertTrue(guard.beginPress("chip-c", 120f, nowMs = 3_250L))
        assertTrue(guard.canActivate("chip-c", 120f))

        // Touch cancel invalidates press and signals pending expiry prune to run immediately.
        assertTrue(guard.beginPress("chip-d", 120f, nowMs = 4_000L))
        assertTrue(guard.onTouchCancelled(prunePending = true))
        assertFalse(guard.canActivate("chip-d", 120f))
        assertFalse(guard.onTouchCancelled(prunePending = false))
    }

    @Test
    fun `evaluateClipboardDescription skips empty, sensitive, and unchanged clips before reading primaryClip`() {
        assertEquals(
            ClipboardDescriptionAction.SKIP_EMPTY,
            evaluateClipboardDescription(
                hasDescription = false,
                markedSensitive = false,
                hideSensitive = true,
                clipTimestamp = 0L,
                lastObservedTimestamp = 0L,
                source = ClipboardCaptureSource.EXISTING_CLIP,
            ),
        )
        assertEquals(
            ClipboardDescriptionAction.SKIP_SENSITIVE,
            evaluateClipboardDescription(
                hasDescription = true,
                markedSensitive = true,
                hideSensitive = true,
                clipTimestamp = 100L,
                lastObservedTimestamp = 50L,
                source = ClipboardCaptureSource.CLIP_CHANGED,
            ),
        )
        assertEquals(
            ClipboardDescriptionAction.READ,
            evaluateClipboardDescription(
                hasDescription = true,
                markedSensitive = true,
                hideSensitive = false,
                clipTimestamp = 100L,
                lastObservedTimestamp = 50L,
                source = ClipboardCaptureSource.CLIP_CHANGED,
            ),
        )
        assertEquals(
            ClipboardDescriptionAction.SKIP_UNCHANGED,
            evaluateClipboardDescription(
                hasDescription = true,
                markedSensitive = false,
                hideSensitive = true,
                clipTimestamp = 100L,
                lastObservedTimestamp = 100L,
                source = ClipboardCaptureSource.EXISTING_CLIP,
            ),
        )
        assertEquals(
            ClipboardDescriptionAction.READ,
            evaluateClipboardDescription(
                hasDescription = true,
                markedSensitive = false,
                hideSensitive = true,
                clipTimestamp = 101L,
                lastObservedTimestamp = 100L,
                source = ClipboardCaptureSource.EXISTING_CLIP,
            ),
        )
        assertEquals(
            ClipboardDescriptionAction.READ,
            evaluateClipboardDescription(
                hasDescription = true,
                markedSensitive = false,
                hideSensitive = true,
                clipTimestamp = 100L,
                lastObservedTimestamp = 100L,
                source = ClipboardCaptureSource.CLIP_CHANGED,
            ),
        )
    }

    @Test
    fun `buildClipboardPreview bounds to 120 code points, joins whitespace, and preserves surrogate pairs`() {
        assertEquals("a b c", buildClipboardPreview("  a \n\t  b   c \r\n "))
        val huge = "x".repeat(20_000)
        val preview = buildClipboardPreview(huge)
        assertEquals(120, preview.codePointCount(0, preview.length))

        // Supplementary emoji (2 UTF-16 chars each = 1 code point) must never be split.
        val emojis = "\uD83D\uDE00".repeat(150)
        val emojiPreview = buildClipboardPreview(emojis)
        assertEquals(120, emojiPreview.codePointCount(0, emojiPreview.length))
        assertEquals(240, emojiPreview.length)

        // StoredClipboardItem, ClipboardEntry, and ClipboardSuggestionChip precompute bounded preview.
        val longMultiline = "  第一行\n\n第二行\t" + "测".repeat(500)
        val stored = StoredClipboardItem("k", 100L, text = longMultiline)
        assertEquals(120, stored.preview.codePointCount(0, stored.preview.length))
        assertTrue(stored.preview.startsWith("第一行 第二行 测"))
        val entry = ClipboardEntry("k", text = longMultiline, timestamp = 100L)
        assertEquals(stored.preview, entry.preview)
        val chip = ClipboardSuggestionChip("id", "k", text = longMultiline, timestamp = 100L)
        assertEquals(stored.preview, chip.preview)
    }

    @Test
    fun `resolveClipboardChipSurface always yields a visible surface across opaque, key-surface, and frameless themes`() {
        val transparent = KeytaoRgba(0, 0, 0, 0)
        val white = KeytaoRgba(255, 255, 255, 255)
        val darkInk = KeytaoRgba(28, 28, 26, 255)
        val lightBar = KeytaoRgba(245, 245, 242, 255)
        val keyBorder = KeytaoRgba(0, 0, 0, 24)
        val spaceBg = KeytaoRgba(236, 235, 230, 255)
        val spaceBorder = KeytaoRgba(28, 28, 26, 26)
        val opaqueToolbarBg = KeytaoRgba(255, 244, 241, 140)
        val opaqueToolbarBorder = KeytaoRgba(120, 80, 70, 40)

        // 1. Theme with opaque toolbar button surface uses it directly.
        val opaque = resolveClipboardChipSurface(
            toolbarButtonBg = opaqueToolbarBg,
            toolbarButtonBorder = opaqueToolbarBorder,
            toolbarButtonBorderWidthDp = 1f,
            toolbarPressedBg = KeytaoRgba(240, 220, 210, 200),
            toolbarActiveBorder = opaqueToolbarBorder,
            toolbarCornerRadiusDp = 10f,
            toolbarForeground = darkInk,
            toolbarSelectedForeground = darkInk,
            keyBg = white,
            keyPressedBg = white,
            keyBorder = keyBorder,
            keyBorderWidthDp = 1f,
            keyCornerRadiusDp = 8f,
            keyForeground = darkInk,
            spaceKeyBg = spaceBg,
            spaceKeyPressedBg = spaceBg,
            spaceKeyBorder = spaceBorder,
            spaceKeyBorderWidthDp = 1f,
            barBackground = lightBar,
            pressed = false,
        )
        assertEquals(opaqueToolbarBg, opaque.fill)
        assertEquals(opaqueToolbarBorder, opaque.borderColor)

        // 2. Transparent toolbar (macos/windows/gnome) falls back to key surface + key border.
        val keyFallback = resolveClipboardChipSurface(
            toolbarButtonBg = transparent,
            toolbarButtonBorder = transparent,
            toolbarButtonBorderWidthDp = 0f,
            toolbarPressedBg = KeytaoRgba(220, 220, 220, 255),
            toolbarActiveBorder = transparent,
            toolbarCornerRadiusDp = 8f,
            toolbarForeground = darkInk,
            toolbarSelectedForeground = darkInk,
            keyBg = white,
            keyPressedBg = KeytaoRgba(230, 230, 230, 255),
            keyBorder = keyBorder,
            keyBorderWidthDp = 1f,
            keyCornerRadiusDp = 6f,
            keyForeground = darkInk,
            spaceKeyBg = spaceBg,
            spaceKeyPressedBg = spaceBg,
            spaceKeyBorder = spaceBorder,
            spaceKeyBorderWidthDp = 1f,
            barBackground = lightBar,
            pressed = false,
        )
        assertEquals(white, keyFallback.fill)
        assertEquals(keyBorder, keyFallback.borderColor)
        assertEquals(1f, keyFallback.borderWidthDp)

        // 3. Transparent toolbar + transparent keys (blank theme) falls back to space key surface + border.
        val blankFallback = resolveClipboardChipSurface(
            toolbarButtonBg = transparent,
            toolbarButtonBorder = transparent,
            toolbarButtonBorderWidthDp = 0f,
            toolbarPressedBg = KeytaoRgba(224, 223, 216, 255),
            toolbarActiveBorder = transparent,
            toolbarCornerRadiusDp = 16f,
            toolbarForeground = darkInk,
            toolbarSelectedForeground = darkInk,
            keyBg = transparent,
            keyPressedBg = KeytaoRgba(224, 223, 216, 255),
            keyBorder = transparent,
            keyBorderWidthDp = 0f,
            keyCornerRadiusDp = 16f,
            keyForeground = darkInk,
            spaceKeyBg = spaceBg,
            spaceKeyPressedBg = KeytaoRgba(224, 223, 216, 255),
            spaceKeyBorder = spaceBorder,
            spaceKeyBorderWidthDp = 1f,
            barBackground = lightBar,
            pressed = false,
        )
        assertEquals(spaceBg, blankFallback.fill)
        assertEquals(spaceBorder, blankFallback.borderColor)
        assertEquals(1f, blankFallback.borderWidthDp)
        assertTrue(blankFallback.fill.alpha > 0)

        // 4. Transparent accent candidates (#00000000) must never turn into solid black over dark chips (e.g. gnome dark #5D5D5D).
        val gnomeDarkKeyBg = KeytaoRgba(93, 93, 93, 255)
        val accentOnGnomeDark = KeytaoColorMath.readableAccent(
            candidates = listOf(KeytaoRgba(53, 132, 228, 255), transparent),
            over = gnomeDarkKeyBg,
            fallbackForeground = white,
            minRatio = 3.0,
        )
        assertEquals(white, accentOnGnomeDark)
    }

    @Test
    fun `clipRectToViewport omits offscreen suggestion chips and nextClipboardSuggestionScrollOffset steps safely`() {
        // Offscreen chip to the right (covering fixed buttons) is omitted.
        assertNull(clipRectToViewport(320f, 4f, 420f, 40f, 10f, 4f, 300f, 40f))
        // Partially visible chip is strictly clipped to viewport right edge so it cannot overlap fixed buttons.
        val partial = clipRectToViewport(250f, 4f, 360f, 40f, 10f, 4f, 300f, 40f)
        assertEquals(ClippedRectBounds(250f, 4f, 300f, 40f), partial)
        // Forward/backward accessibility scrolling clamps within [0, maxScrollX].
        assertEquals(290f, nextClipboardSuggestionScrollOffset(0f, 450f, 290f, 44f, forward = true))
        assertEquals(450f, nextClipboardSuggestionScrollOffset(290f, 450f, 290f, 44f, forward = true))
        assertEquals(160f, nextClipboardSuggestionScrollOffset(450f, 450f, 290f, 44f, forward = false))
        assertEquals(0f, nextClipboardSuggestionScrollOffset(160f, 450f, 290f, 44f, forward = false))
    }

    @Test
    fun `ClipboardDeletedMarks and StoredClipboardItem sourceFingerprint keep deleted media and multi-item entries deleted across restart`() {
        val marks = ClipboardDeletedMarks(capacity = 3)
        assertTrue(marks.markDeleted("fp-a"))
        assertTrue(marks.markDeleted("fp-b"))
        assertTrue(marks.markDeleted("fp-c"))
        assertTrue(marks.markDeleted("fp-d"))
        // Bounded to capacity 3: oldest evicted, newest 3 retained.
        assertEquals(listOf("fp-b", "fp-c", "fp-d"), marks.snapshot())
        assertFalse(marks.isDeleted("fp-a"))
        assertTrue(marks.isDeleted("fp-b"))

        // Round-trip via restore (simulating process restart).
        val restoredMarks = ClipboardDeletedMarks(capacity = 3)
        restoredMarks.restore(marks.snapshot())
        assertTrue(restoredMarks.isDeleted("fp-b"))
        assertTrue(restoredMarks.isDeleted("fp-d"))
        // Ends when clipboard changes to other content.
        assertTrue(restoredMarks.clear())
        assertTrue(restoredMarks.isEmpty())

        // Media sourceFingerprint survives ClipboardHistoryState JSON round-trip.
        val history = ClipboardHistoryState(historyLimit = 50)
        val mediaItem = StoredClipboardItem(
            key = "media:123",
            timestamp = 1_000L,
            fileName = "123.png",
            mime = "image/png",
            name = "photo.png",
            size = 4096L,
            width = 100,
            height = 100,
            sourceFingerprint = "fp-media-uri",
        )
        assertTrue(history.remember(mediaItem))
        // Re-remembering identical item at top returns false (no-op, no redundant persist).
        assertFalse(history.remember(mediaItem))

        val encoded = history.encode()
        val reloaded = ClipboardHistoryState(historyLimit = 50)
        reloaded.restore(encoded)
        assertEquals("fp-media-uri", reloaded.items.single().sourceFingerprint)
    }

    @Test
    fun `a new copy of deleted content is recorded again`() {
        val changed = ClipboardCaptureSource.CLIP_CHANGED
        val existing = ClipboardCaptureSource.EXISTING_CLIP
        assertTrue(isNewClipboardCopy(changed, clipTimestamp = 200L, lastObservedTimestamp = 100L))
        assertTrue(isNewClipboardCopy(existing, clipTimestamp = 200L, lastObservedTimestamp = 100L))
        // The same copy reported twice, or read again, keeps the deleted marks.
        assertFalse(isNewClipboardCopy(changed, clipTimestamp = 100L, lastObservedTimestamp = 100L))
        assertFalse(isNewClipboardCopy(existing, clipTimestamp = 100L, lastObservedTimestamp = 0L))
        // Android before 8 has no timestamp: only the change callback tells.
        assertTrue(isNewClipboardCopy(changed, clipTimestamp = 0L, lastObservedTimestamp = 0L))
        assertFalse(isNewClipboardCopy(existing, clipTimestamp = 0L, lastObservedTimestamp = 0L))
    }

    @Test
    fun `shouldCaptureExistingClipboardAfterRestore captures startup copies while hidden`() {
        assertTrue(
            shouldCaptureExistingClipboardAfterRestore(
                configLoaded = true,
                historyEnabled = true,
                hideSensitive = true,
                inputViewShown = false,
                hasActiveEditor = false,
                sensitiveField = false,
                captureSuppressedFromSensitiveField = false,
            ),
        )
        assertFalse(
            shouldCaptureExistingClipboardAfterRestore(
                configLoaded = true,
                historyEnabled = true,
                hideSensitive = true,
                inputViewShown = false,
                hasActiveEditor = true,
                sensitiveField = true,
                captureSuppressedFromSensitiveField = false,
            ),
        )
    }

    @Test
    fun `shouldShowClipboardSuggestionBar hides suggestions during composition and PendingClipboardQueue returns evicted items`() {
        assertFalse(
            shouldShowClipboardSuggestionBar(
                hasCandidates = false,
                hasComposition = true,
                hasBackspacePreview = false,
                expanded = false,
                hasSuggestions = true,
            ),
        )
        assertTrue(
            shouldShowClipboardSuggestionBar(
                hasCandidates = false,
                hasComposition = false,
                hasBackspacePreview = false,
                expanded = false,
                hasSuggestions = true,
            ),
        )

        val queue = PendingClipboardQueue<String>(capacity = 2)
        assertNull(queue.enqueue("first"))
        assertNull(queue.enqueue("second"))
        assertEquals("first", queue.enqueue("third"))
    }

    @Test
    fun `standard backspace cadence matches the mobile UX contract`() {
        val profile = KeytaoImeInteractionTuning.backspaceProfile(DeleteSpeed.STANDARD)
        val policy = BackspaceRepeatPolicy(profile)

        assertEquals(400L, profile.initialDelayMs)
        assertEquals(50L, profile.intervalMs)
        assertEquals(1_500L, profile.segmentThresholdMs)
        assertEquals(0, policy.repeatCountAt(399L))
        assertEquals(13, policy.repeatCountAt(1_000L))
        assertEquals(BackspaceDeletionGranularity.CHARACTER, policy.granularityAt(1_499L))
        assertEquals(BackspaceDeletionGranularity.SEGMENT, policy.granularityAt(1_500L))
    }

    @Test
    fun `segment deletion stops at punctuation and Chinese Latin boundaries`() {
        assertEquals(2, trailingDeletionSegmentLength("前文，测试"))
        assertEquals(5, trailingDeletionSegmentLength("测试hello"))
        assertEquals(2, trailingDeletionSegmentLength("hello中文"))
        assertEquals(1, trailingDeletionSegmentLength("hello！"))
        assertEquals(5, trailingDeletionSegmentsLength("中文 hello", 1))
        assertEquals(6, trailingDeletionSegmentsLength("中文 hello", 2))
        assertEquals(8, trailingDeletionSegmentsLength("中文 hello", 3))
    }

    @Test
    fun `backspace gesture modes share one transition policy`() {
        assertEquals(BackspaceGestureMode.IMMEDIATE, BackspaceGestureMode.fromSetting(null))
        assertEquals(BackspaceGestureMode.SELECT_THEN_DELETE, BackspaceGestureMode.fromSetting("selectThenDelete"))
        assertEquals(
            BackspaceGestureCommand("delete", 2),
            BackspaceGesturePolicy.dragCommand(BackspaceGestureMode.IMMEDIATE, 1, 3, 96),
        )
        assertEquals(
            BackspaceGestureCommand("restore", 2),
            BackspaceGesturePolicy.dragCommand(BackspaceGestureMode.IMMEDIATE, 3, 1, 96),
        )
        assertEquals(
            BackspaceGestureCommand("select", 3),
            BackspaceGesturePolicy.dragCommand(BackspaceGestureMode.SELECT_THEN_DELETE, 1, 3, 96),
        )
        assertEquals(
            BackspaceGestureCommand("cancelSelection", 0),
            BackspaceGesturePolicy.dragCommand(BackspaceGestureMode.SELECT_THEN_DELETE, 3, -2, 96),
        )
        assertEquals(
            BackspaceGestureCommand("commitSelection", 3),
            BackspaceGesturePolicy.releaseCommand(BackspaceGestureMode.SELECT_THEN_DELETE, 3),
        )
    }

    @Test
    fun `English schema resolution prefers easy en and accepts documented fallbacks`() {
        assertEquals(
            "easy_en",
            resolveEnglishSchemaId(listOf("english" to "English", "easy_en" to "Easy English")),
        )
        assertEquals("english", resolveEnglishSchemaId(listOf("english" to "English")))
        assertEquals("custom_easy", resolveEnglishSchemaId(listOf("custom_easy" to "Easy English")))
        assertEquals("custom_english", resolveEnglishSchemaId(listOf("custom_english" to "eNgLiSh")))
        assertNull(resolveEnglishSchemaId(listOf("keytao" to "键道")))
    }

    @Test
    fun `language mode decision uses English schema when available and ASCII mode otherwise`() {
        val legacyAscii = decideLanguageMode(
            englishMode = "schema",
            englishSchemaId = null,
            value = "ascii",
            currentSchemaId = "keytao",
            asciiMode = false,
        )
        val legacyChinese = decideLanguageMode(
            englishMode = "schema",
            englishSchemaId = null,
            value = "chinese",
            currentSchemaId = "keytao",
            asciiMode = true,
        )
        val legacyToggle = decideLanguageMode(
            englishMode = "schema",
            englishSchemaId = null,
            value = null,
            currentSchemaId = "keytao",
            asciiMode = false,
        )
        val configuredAscii = decideLanguageMode(
            englishMode = "ascii",
            englishSchemaId = "easy_en",
            value = null,
            currentSchemaId = "keytao",
            asciiMode = false,
        )
        val schemaEnglish = decideLanguageMode(
            englishMode = "schema",
            englishSchemaId = "easy_en",
            value = "ascii",
            currentSchemaId = "keytao",
            asciiMode = false,
        )
        val schemaChinese = decideLanguageMode(
            englishMode = "schema",
            englishSchemaId = "easy_en",
            value = "chinese",
            currentSchemaId = "easy_en",
            asciiMode = true,
        )
        val chineseSchemaInAscii = decideLanguageMode(
            englishMode = "schema",
            englishSchemaId = "easy_en",
            value = null,
            currentSchemaId = "keytao",
            asciiMode = true,
        )
        val schemaToggleToChinese = decideLanguageMode(
            englishMode = "schema",
            englishSchemaId = "easy_en",
            value = null,
            currentSchemaId = "easy_en",
            asciiMode = false,
        )

        assertEquals(false, legacyAscii.usesEnglishSchema)
        assertEquals(true, legacyAscii.targetEnglish)
        assertEquals(false, legacyChinese.targetEnglish)
        assertEquals(true, legacyToggle.targetEnglish)
        assertEquals(false, configuredAscii.usesEnglishSchema)
        assertEquals(true, configuredAscii.targetEnglish)
        assertEquals(true, schemaEnglish.usesEnglishSchema)
        assertEquals(true, schemaEnglish.targetEnglish)
        assertEquals(false, schemaChinese.targetEnglish)
        assertEquals(false, chineseSchemaInAscii.targetEnglish)
        assertEquals(false, chineseSchemaInAscii.usesEnglishSchema)
        val explicitChinese = decideLanguageMode("schema", "easy_en", "chinese", "keytao", asciiMode = true)
        assertEquals(chineseSchemaInAscii, explicitChinese)
        val explicitEnglish = decideLanguageMode("schema", "easy_en", "english", "keytao", asciiMode = true)
        assertEquals(LanguageModeDecision(usesEnglishSchema = true, targetEnglish = true), explicitEnglish)
        val manuallySelected = decideLanguageMode("ascii", "easy_en", "toggle", "easy_en", asciiMode = false)
        assertEquals(LanguageModeDecision(usesEnglishSchema = true, targetEnglish = false), manuallySelected)
        assertEquals(false, schemaToggleToChinese.targetEnglish)
    }

    @Test
    fun `Chinese switch snapshot and restore exclude ascii mode`() {
        val values = mapOf(
            "ascii_mode" to true,
            "simplification" to false,
            "emoji_cn" to true,
            "danzi_mode" to false,
            "ascii_punct" to true,
        )

        val snapshot = snapshotChineseSwitchOptions(values.keys.toList()) { values.getValue(it) }

        assertEquals(
            mapOf(
                "simplification" to false,
                "emoji_cn" to true,
                "danzi_mode" to false,
                "ascii_punct" to true,
            ),
            snapshot,
        )
        assertFalse(snapshot.containsKey("ascii_mode"))
    }

    @Test
    fun `space cursor gesture activates after touch noise and emits fixed steps`() {
        val tracker = CursorGestureTracker(startX = 100f)

        assertEquals(CursorGestureUpdate(active = false, stepDelta = 0), tracker.update(112.5f))
        assertEquals(CursorGestureUpdate(active = true, stepDelta = 1), tracker.update(112.6f))
        assertEquals(CursorGestureUpdate(active = true, stepDelta = 1), tracker.update(120f))
        assertEquals(CursorGestureUpdate(active = true, stepDelta = -3), tracker.update(90f))
    }

    @Test
    fun `same-key fast double tap commits both clean 25ms taps`() {
        val tracker = PerPointerBounceTracker<Int>()
        var commitCount = 0

        if (!tracker.isBounceDown(0, eventTimeMs = 0, xDp = 10f, yDp = 10f)) commitCount++
        tracker.recordUp(0, eventTimeMs = 25, xDp = 10f, yDp = 10f)
        if (!tracker.isBounceDown(0, eventTimeMs = 85, xDp = 10f, yDp = 10f)) commitCount++
        tracker.recordUp(0, eventTimeMs = 110, xDp = 10f, yDp = 10f)

        assertEquals(2, commitCount)
    }

    @Test
    fun `different-key fast typing commits both clean 25ms taps`() {
        val tracker = PerPointerBounceTracker<Int>()
        var commitCount = 0

        if (!tracker.isBounceDown(0, eventTimeMs = 0, xDp = 10f, yDp = 10f)) commitCount++
        tracker.recordUp(0, eventTimeMs = 25, xDp = 10f, yDp = 10f)
        if (!tracker.isBounceDown(0, eventTimeMs = 55, xDp = 30f, yDp = 10f)) commitCount++
        tracker.recordUp(0, eventTimeMs = 80, xDp = 30f, yDp = 10f)

        assertEquals(2, commitCount)
    }

    @Test
    fun `same-position down 20ms after up is rejected as bounce`() {
        val tracker = PerPointerBounceTracker<Int>()

        assertEquals(false, tracker.isBounceDown(0, eventTimeMs = 0, xDp = 10f, yDp = 10f))
        tracker.recordUp(0, eventTimeMs = 25, xDp = 10f, yDp = 10f)
        assertEquals(true, tracker.isBounceDown(0, eventTimeMs = 45, xDp = 10f, yDp = 10f))
        assertEquals(false, tracker.isBounceDown(1, eventTimeMs = 45, xDp = 10f, yDp = 10f))
    }

    @Test
    fun `bounce down requires both dimensions to remain below the boundary`() {
        assertEquals(true, KeytaoImeInteractionTuning.isBounceDown(39, 12.59f))
        assertEquals(false, KeytaoImeInteractionTuning.isBounceDown(40, 12.59f))
        assertEquals(false, KeytaoImeInteractionTuning.isBounceDown(39, 12.6f))
        assertEquals(false, KeytaoImeInteractionTuning.isBounceDown(-1, 1f))
    }

    @Test
    fun `alternate selection keeps the first item until the finger moves`() {
        val tracker = AlternateSelectionTracker(startX = 100f, movementThreshold = 8f)

        assertEquals(0, tracker.selectedIndex(100f, true, 20f, 40f, 4))
        assertEquals(0, tracker.selectedIndex(106f, true, 20f, 40f, 4))
        assertEquals(1, tracker.selectedIndex(61f, true, 20f, 40f, 4))
        assertEquals(null, tracker.selectedIndex(61f, false, 20f, 40f, 4))
    }

    @Test
    fun `double space period requires an eligible character and the exact window`() {
        val tracker = DoubleSpacePeriodTracker()

        assertEquals(false, tracker.shouldReplaceSpace(1_000, "字", enabled = true, hasComposition = false))
        assertEquals(true, tracker.shouldReplaceSpace(2_100, "字 ", enabled = true, hasComposition = false))
        assertEquals(false, tracker.shouldReplaceSpace(3_000, "字。", enabled = true, hasComposition = false))
        assertEquals(false, tracker.shouldReplaceSpace(3_100, "字。 ", enabled = true, hasComposition = false))
        assertEquals(false, tracker.shouldReplaceSpace(5_000, "word", enabled = true, hasComposition = false))
        assertEquals(false, tracker.shouldReplaceSpace(6_101, "word ", enabled = true, hasComposition = false))
        assertEquals(false, tracker.shouldReplaceSpace(7_000, "word", enabled = false, hasComposition = false))
        assertEquals(false, tracker.shouldReplaceSpace(7_100, "word ", enabled = true, hasComposition = true))
    }

    private val modeAction = KeyCommand.input("MODE")
    private fun swipeKey(
        swipes: Boolean,
        left: Boolean = swipes,
        right: Boolean = swipes,
        longPress: String? = "P",
        asciiLongPress: String? = "E",
        hint: String? = "h",
    ) = KeySpec(
        label = "a",
        value = "a",
        hint = hint,
        swipeUp = KeyCommand.input("U").takeIf { swipes },
        swipeDown = KeyCommand.input("D").takeIf { swipes },
        swipeLeft = KeyCommand.input("L").takeIf { left },
        swipeRight = KeyCommand.input("R").takeIf { right },
        longPress = longPress?.let { KeyCommand.input(it) },
        asciiLongPress = asciiLongPress?.let { KeyCommand.input(it) },
    )

    private fun resolve(key: KeySpec, dx: Float, dy: Float, english: Boolean, flick: Boolean = true): KeyCommand? {
        val horizontal = key.swipeLeft != null || key.swipeRight != null
        return resolveKeyCommand(key, swipeDirection(dx, dy, 34f, horizontal), english, flick, modeAction)
    }

    @Test
    fun `swipe direction and command resolution cover four directions in both languages`() {
        val motions = listOf("up" to (0f to -50f), "down" to (0f to 50f), "left" to (-50f to 0f), "right" to (50f to 0f), "below" to (20f to -20f))
        // expected[set][english][motion]
        val expected = mapOf(
            true to mapOf(
                false to mapOf("up" to "U", "down" to "D", "left" to "L", "right" to "R", "below" to "MODE"),
                true to mapOf("up" to "U", "down" to "D", "left" to "L", "right" to "R", "below" to "MODE"),
            ),
            false to mapOf(
                false to mapOf("up" to "P", "down" to "P", "left" to "MODE", "right" to "MODE", "below" to "MODE"),
                true to mapOf("up" to "E", "down" to "E", "left" to "MODE", "right" to "MODE", "below" to "MODE"),
            ),
        )
        for (set in listOf(true, false)) for (english in listOf(false, true)) for ((name, motion) in motions) {
            val command = resolve(swipeKey(set), motion.first, motion.second, english)
            assertEquals("set=$set english=$english $name", expected[set]!![english]!![name], command?.value)
        }
    }

    @Test
    fun `swipe direction classifies by threshold and the dominant axis`() {
        assertEquals(SwipeDirection.TAP, swipeDirection(33f, -33f, 34f, true))
        assertEquals(SwipeDirection.UP, swipeDirection(0f, -34f, 34f, false))
        assertEquals(SwipeDirection.DOWN, swipeDirection(0f, 34f, 34f, false))
        assertEquals(SwipeDirection.LEFT, swipeDirection(-34f, 0f, 34f, true))
        assertEquals(SwipeDirection.RIGHT, swipeDirection(50f, -40f, 34f, true))
        assertEquals(SwipeDirection.UP, swipeDirection(50f, -40f, 34f, false))
        assertEquals(SwipeDirection.TAP, swipeDirection(80f, 10f, 34f, false))
        assertEquals(SwipeDirection.DOWN, swipeDirection(50f, 50f, 34f, true))
    }

    @Test
    fun `vertical swipe release accepts natural diagonal flicks and rejects wide sideways cancel`() {
        val keyWidth = 32f
        val minLimit = 16f
        // Natural diagonal flick (~29° off vertical) that previously exceeded 0.65 * keyWidth (20.8dp).
        assertTrue(acceptsVerticalSwipeRelease(25f, -45f, keyWidth, minLimit))
        // Up to a 45° vertical cone scales with |dy|, eliminating dead zones on 4-way keys and higher thresholds.
        assertTrue(acceptsVerticalSwipeRelease(50f, -50f, keyWidth, minLimit))
        assertTrue(acceptsVerticalSwipeRelease(-60f, 65f, keyWidth, minLimit))
        // Short flicks near lowered thresholds still tolerate up to one full key width of horizontal drift.
        assertTrue(acceptsVerticalSwipeRelease(30f, -20f, keyWidth, minLimit))
        // Wide sideways slide-off beyond both key width and |dy| still cancels.
        assertFalse(acceptsVerticalSwipeRelease(90f, -35f, keyWidth, minLimit))
        assertFalse(acceptsVerticalSwipeRelease(44f, 13f, keyWidth, minLimit))
    }

    @Test
    fun `left and right swipes never fall back`() {
        val leftOnly = swipeKey(swipes = false, left = true, right = false)
        assertEquals("L", resolve(leftOnly, -50f, 0f, english = true)?.value)
        assertNull(resolve(leftOnly, 50f, 0f, english = true))
        assertNull(resolve(leftOnly, 50f, 0f, english = false))
    }

    @Test
    fun `fallback chain tail is the mode action and a one character hint precedes it`() {
        val bare = swipeKey(swipes = false, longPress = null, asciiLongPress = null, hint = null)
        for (english in listOf(true, false)) {
            assertEquals(modeAction, resolve(bare, 0f, -50f, english))
            assertEquals(modeAction, resolve(bare, 0f, 50f, english))
            assertEquals(modeAction, longPressCommand(bare, english, modeAction))
        }
        val hinted = swipeKey(swipes = false, longPress = null, asciiLongPress = null, hint = "h")
        assertEquals("h", resolve(hinted, 0f, -50f, english = true)?.value)
        assertEquals(modeAction, resolve(swipeKey(swipes = false, longPress = null, asciiLongPress = null, hint = "hh"), 0f, -50f, true))
    }

    @Test
    fun `flick keys disabled sends swipe down to the mode action unless swipe down is set`() {
        for (english in listOf(true, false)) {
            assertEquals(modeAction, resolve(swipeKey(swipes = false), 0f, 50f, english, flick = false))
            assertEquals("D", resolve(swipeKey(swipes = true), 0f, 50f, english, flick = false)?.value)
            assertEquals(if (english) "E" else "P", resolve(swipeKey(swipes = false), 0f, -50f, english, flick = false)?.value)
        }
    }

    @Test
    fun `unified non-linear motion curve is monotonic clamped and emphasized ease-out`() {
        assertEquals(0f, KeytaoMotion.easeOut(-0.5f))
        assertEquals(0f, KeytaoMotion.easeOut(0f))
        assertEquals(1f, KeytaoMotion.easeOut(1f))
        assertEquals(1f, KeytaoMotion.easeOut(1.5f))

        var previous = 0f
        for (step in 1..20) {
            val t = step / 20f
            val value = KeytaoMotion.easeOut(t)
            assertTrue("easeOut($t)=$value should be >= $previous", value >= previous)
            assertTrue("easeOut($t)=$value should be in [0, 1]", value in 0f..1f)
            previous = value
        }
        // Emphasized ease-out cubic-bezier(0.22, 1.0, 0.36, 1.0) accelerates quickly early and decelerates gently
        assertTrue("easeOut(0.25) should be well ahead of linear", KeytaoMotion.easeOut(0.25f) > 0.55f)
        assertTrue("easeOut(0.50) should be strongly eased out", KeytaoMotion.easeOut(0.50f) > 0.85f)
    }

    @Test
    fun `unified symbol search ranks exact then prefix then contains with tab labels and recents`() {
        val keywordMap = mapOf(
            "→" to listOf("右箭头", "箭头", "arrow", "right"),
            "↔" to listOf("双向箭头", "左右箭头", "箭头", "arrow"),
            "¥" to listOf("人民币", "货币", "rmb"),
            "【" to listOf("中括号", "括号", "bracket"),
        )
        val entries = KeytaoUnifiedSearch.buildSymbolSearchEntries(
            tabs = listOf(
                "符号" to listOf("→", "↔"),
                "中文" to listOf("¥", "→", "【"),
            ),
            keywordMap = keywordMap,
        )
        assertEquals(listOf("¥", "→"), KeytaoUnifiedSearch.rank(entries, "", listOf("¥", "→"), limit = 10))
        assertEquals(listOf("→", "↔"), KeytaoUnifiedSearch.rank(entries, "箭头", emptyList(), limit = 10))
        assertEquals(listOf("↔", "→"), KeytaoUnifiedSearch.rank(entries, "ARROW", listOf("↔"), limit = 10))
        assertEquals(listOf("→"), KeytaoUnifiedSearch.rank(entries, "→", emptyList(), limit = 10))
        assertEquals(listOf("¥"), KeytaoUnifiedSearch.rank(entries, "人民", emptyList(), limit = 10))
        assertEquals(listOf("【"), KeytaoUnifiedSearch.rank(entries, "括号", emptyList(), limit = 10))
        assertEquals(listOf("→", "↔"), KeytaoUnifiedSearch.rank(entries, "符号", emptyList(), limit = 10))
        assertEquals(listOf("→"), KeytaoUnifiedSearch.rank(entries, "中文 arrow", emptyList(), limit = 10))
        assertEquals(emptyList<String>(), KeytaoUnifiedSearch.rank(entries, "完全不匹配", emptyList(), limit = 10))
    }

    @Test
    fun `second finger on open alternate panel picks item across key rows and candidate bar area`() {
        // Panel over candidate bar (row 0 key あ: y=4..48, candidate bar height=50)
        assertEquals(0, alternatePanelItemIndex(20f, 20f, 10f, 4f, 260f, 48f, 5))
        assertEquals(2, alternatePanelItemIndex(135f, 25f, 10f, 4f, 260f, 48f, 5))
        assertEquals(4, alternatePanelItemIndex(255f, 47f, 10f, 4f, 260f, 48f, 5))
        assertNull(alternatePanelItemIndex(9f, 20f, 10f, 4f, 260f, 48f, 5))
        assertNull(alternatePanelItemIndex(260f, 20f, 10f, 4f, 260f, 48f, 5))
        assertNull(alternatePanelItemIndex(100f, 48f, 10f, 4f, 260f, 48f, 5))

        // Panel over row 0 (row 1 key た: y=60..108) with two-finger tracking
        val tracker = AlternatePanelTapTracker()
        val dispatcher = PerPointerLongPressDispatcher<Boolean>(
            postDelayed = { _, _ -> },
            removeCallbacks = {},
        )
        dispatcher.begin(pointerId = 1, state = true)
        assertEquals(1, dispatcher.firstKeyOrNull { it })

        tracker.begin(tapPointerId = 2, ownerPointerId = 1)
        assertEquals(1, tracker.ownerForTap(2))
        assertNull(tracker.ownerForTap(1))
        assertTrue(tracker.isOwnerControlled(1))
        assertFalse(tracker.isOwnerControlled(2))

        // Second finger finishes tap -> returns owner pointer and releases control.
        assertEquals(1, tracker.finishTap(2))
        assertNull(tracker.ownerForTap(2))
        assertFalse(tracker.isOwnerControlled(1))

        // Owner lifting while second finger still down clears tracker safely.
        tracker.begin(tapPointerId = 3, ownerPointerId = 1)
        tracker.clearForPointer(1)
        assertNull(tracker.ownerForTap(3))
        assertFalse(tracker.isOwnerControlled(1))
    }
}
