package ink.rea.keytao_app

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.TimeInterpolator
import android.animation.ValueAnimator
import android.content.ComponentCallbacks2
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapShader
import android.graphics.BlurMaskFilter
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ComposeShader
import android.graphics.LinearGradient
import android.graphics.Matrix
import android.graphics.Outline
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Region
import android.graphics.Shader
import android.graphics.Typeface
import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.text.TextUtils
import android.text.TextPaint
import android.util.AttributeSet
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.VelocityTracker
import android.view.ViewOutlineProvider
import android.view.accessibility.AccessibilityManager
import android.widget.Button
import android.widget.OverScroller
import androidx.core.view.ViewCompat
import androidx.core.view.accessibility.AccessibilityNodeInfoCompat
import androidx.customview.widget.ExploreByTouchHelper
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executors
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin
import android.icu.text.BreakIterator
import java.util.Locale

class KeytaoKeyboardView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
    initialConfig: KeytaoAndroidImeConfig? = null,
    initialTheme: KeytaoImeTheme? = null,
) : View(context, attrs) {
    interface Listener {
        fun onUserInteraction()
        fun onKeyboardLeaving() {}
        fun onVoiceInputRequested(): Boolean
        fun onVoiceInputStopRequested() {}
        fun onBeforeDirectInsertPage()
        fun onKeyCommand(command: KeyCommand)
        fun allowsChordInput(): Boolean
        fun onChordKey(text: String, released: Boolean)
        fun onCandidate(index: Int, global: Boolean)
        fun onCloudCandidate(candidate: KeytaoCandidate) {}
        fun onDismissCloudPrediction() {}
        fun onPredictionInUse() {}
        fun onForgetHabitSuggestion(text: String) {}
        fun onMemoryReminderLoginTapped() {}
        fun isCloudSuggestionsAllowed(): Boolean = true
        fun refreshCloudPredictionState(): KeytaoImeState? = null
        fun onKeyboardSizeChanged() {}
        fun onKeyboardPositionChanged() {}
        fun onCandidateIsUserPhrase(index: Int): Boolean
        fun candidateWordTarget(index: Int): CandidateWordTarget?
        fun onCandidateWordAction(index: Int, target: CandidateWordTarget, action: String)
        fun onDeleteCandidate(index: Int): Boolean
        fun onDismissKeyboard()
        fun onRequestExpandCandidates(callback: (List<KeytaoCandidate>) -> Unit)
        fun onRequestClipboardHistory(callback: (List<ClipboardEntry>) -> Unit)
        fun onDeleteClipboardEntry(key: String, media: Boolean = false)
        fun onToggleClipboardPin(key: String, media: Boolean)
        fun onIsClipboardEntryPinned(key: String, media: Boolean): Boolean
        fun onClearClipboardHistory()
        fun onCommitClipboardMedia(key: String)
        fun onConsumeClipboardSuggestion(key: String, timestamp: Long) {}
        fun onDismissClipboardSuggestions(offers: List<Pair<String, Long>>) {}
        fun onEmojiSearchRequested(active: Boolean)
        fun onUnifiedSearchClearQuery()
        fun onUnifiedSearchToggleLanguage()
        fun onEmojiSearchResult(emoji: String)
        fun onSettingPreview(key: String, value: String)
        fun onSettingChanged(key: String, value: String)
        fun onHandwritingPadVisibilityChanged(visible: Boolean) {}
        fun onHandwritingStrokeDown(x: Float, y: Float, padWidth: Float, padHeight: Float): Boolean = false
        fun onHandwritingStrokeUp() {}
        fun onHandwritingStrokeCancel() {}
        fun onHandwritingDownloadButtonTapped() {}
        fun onHandwritingCandidateSelected(index: Int) {}
        fun onBeforeHandwritingKeyAction(action: () -> Unit): Boolean = false
        fun onBeforeHandwritingExpandCandidates(action: () -> Unit): Boolean = false
        fun onHandwritingFullScreenExpandTapped() {}
        fun onHandwritingFullScreenBackTapped() {}
        fun onHandwritingSurfaceContextChanged() {}
        fun onHandwritingPadAreaSizeChanged() {}
    }

    private enum class KeyVisualRole {
        KEY,
        TAB_ITEM,
        TAB_ACTION,
        PAGE_CELL,
        PAGE_SEGMENT_EMOJI,
        PAGE_SEGMENT_SYMBOL,
    }
    private enum class SearchBarPart { BACK, CLEAR, LANG }
    private enum class ContentTransitionMode { PANEL, TAB_BODY }
    private data class KeyRect(
        val spec: KeySpec,
        val rect: RectF,
        val sticky: Boolean = false,
        val role: KeyVisualRole = KeyVisualRole.KEY,
        val isWideCell: Boolean = false,
        val hitBox: KeyHitBox = KeyHitBox(
            left = rect.left,
            top = rect.top,
            right = rect.right,
            bottom = rect.bottom,
            isRowSpan = spec.rowSpan.coerceIn(1, 8) > 1,
        ),
        var resolved: ResolvedKeyDrawState? = null,
    )
    private data class SearchStripItem(
        val text: String,
        val isEmoji: Boolean,
        val isWide: Boolean,
        val rect: RectF,
        val drawingRect: RectF,
    )
    private data class KeyTouch(
        var key: KeyRect,
        var keyIndex: Int,
        val originKey: KeyRect,
        val originKeyIndex: Int,
        val downX: Float,
        val downY: Float,
        val downTimeMs: Long = SystemClock.uptimeMillis(),
        var currentX: Float = downX,
        var currentY: Float = downY,
        var longPressConsumed: Boolean = false,
        var backspaceGestureUnits: Int = 0,
        var backspaceGestureConsumed: Boolean = false,
        var alternatePanel: AlternatePanel? = null,
        var cursorGesture: CursorGestureTracker? = null,
        var chordCommand: KeyCommand? = null,
        var stackStartOffset: Float = 0f,
        var stackDragged: Boolean = false,
        var pressFxOwner: KeytaoPressFx? = null,
        var pressFxGeneration: Long = 0L,
        var pressFxLifecycleGeneration: Long = 0L,
        var pressFxStyle: KeytaoKeyStyle? = null,
        var pressFxSeed: Int = 0,
        var pressFxWidth: Int = 0,
        var pressFxHeight: Int = 0,
    )
    private data class AlternateOption(val label: String, val command: KeyCommand)
    private data class AlternatePanel(
        val options: List<AlternateOption>,
        val rect: RectF,
        val selectionRect: RectF,
        val selectionTracker: AlternateSelectionTracker,
        var selectedIndex: Int?,
        val openedAtMs: Long = SystemClock.uptimeMillis(),
    )
    private data class CandidateRect(
        val index: Int,
        val rect: RectF,
        val global: Boolean = false,
        val command: KeyCommand? = null,
        val label: String = "",
        val pageIndex: Int = index,
        val comment: String? = null,
        val clipboardKey: String? = null,
        val drawingRect: RectF = rect,
        val selected: Boolean = false,
        val checked: Boolean? = null,
    )
    private data class ChoiceGroupSurface(
        val title: String,
        val titleRect: RectF,
        val trackRect: RectF?,
    )
    private data class CandidateMenuState(
        val globalIndex: Int,
        val pageIndex: Int,
        val text: String,
        val code: String,
        val target: CandidateWordTarget?,
        val deletionUnavailable: Boolean = false,
        val habitSuggestionOnly: Boolean = false,
    ) {
        val label: String get() = if (habitSuggestionOnly) text else "$text · 编码 $code"

        val actions: List<String>
            get() = if (habitSuggestionOnly) {
                listOf("forget_habit")
            } else {
                candidateWordActions(target != null, !target?.packageKey.isNullOrBlank(), !deletionUnavailable)
            }
    }
    private data class CandidateMenuActionRect(val action: String, val rect: RectF)
    private data class ClipboardDeleteRect(
        val clipboardKey: String, val rect: RectF, val media: Boolean = false, val pin: Boolean = false,
    )
    private data class CandidateDrawItem(
        val index: Int,
        val label: String,
        val text: String,
        val comment: String? = null,
        val selected: Boolean = false,
        val global: Boolean = false,
        val command: KeyCommand? = null,
        val clipboardKey: String? = null,
        val clipboardEntry: ClipboardEntry? = null,
        val style: PanelItemStyle = PanelItemStyle.DEFAULT,
        val statusLabel: String? = null,
        val minimumValue: Float? = null,
        val maximumValue: Float? = null,
        val value: Float? = null,
        val step: Float? = null,
        val swatches: List<String> = emptyList(),
        val radioGroupId: Int = 0,
        val radioGroupTitle: String = "",
    )
    private data class ToolbarAction(
        val label: String,
        val command: KeyCommand,
        val selected: Boolean = false,
        val icon: ToolbarIcon? = null,
        val longPressCommand: KeyCommand? = null,
        val id: String? = null,
        val accessibilityLabel: String? = null,
        val accessibilityHint: String? = null,
    )
    private data class ToolbarRect(
        val label: String,
        val command: KeyCommand,
        val rect: RectF,
        val selected: Boolean = false,
        val secondaryLabel: String? = null,
        val icon: ToolbarIcon? = null,
        val longPressCommand: KeyCommand? = null,
        val drawingRect: RectF = rect,
        val accessibilityLabel: String? = null,
        val accessibilityHint: String? = null,
        val suggestionChip: ClipboardSuggestionChip? = null,
        val fixedButton: Boolean = false,
    ) {
        val isPageButton: Boolean
            get() = command.type == KeyCommandTypes.PREVIOUS_PAGE || command.type == KeyCommandTypes.NEXT_PAGE
    }
    private data class KeyboardLayoutCache(
        val signature: String,
        val rows: List<List<KeySpec>>,
        val keys: List<KeyRect>,
        val hitBoxes: List<KeyHitBox>,
        val categorizedSymbols: Boolean,
        val barInset: Float,
        val pageVerticalMetrics: KeytaoPageVerticalMetrics? = null,
        val pageBodyLayout: KeytaoPageBodyLayout? = null,
        val pageTabsViewport: RectF? = null,
        val pageTabsContentWidth: Float = 0f,
        val pageSegmentTrackRect: RectF? = null,
        val searchStripLayout: KeytaoSearchStripAndRowsLayout? = null,
    )
    private enum class ToolbarIcon(val glyph: String) {
        FUNCTION("\uedba"), SELECTION("\uee6d"), CLIPBOARD("\uea6f"), EMOJI("\ueaf7"),
        GLOBE("\ueb54"), ONE_HANDED("\ueada"), FLOATING("\ued35"), BACK("\uea19"),
        FORWARD("\uea1f"), CLOSE(""), EDIT("\ueb04"), SETTINGS("\ueb20"), AI(""),
        CHINESE("\uf8c5"), ENGLISH("\uf1e1"),
        SELECT_ALL(KeytaoEditIcons.GLYPH_SELECT_ALL),
        COPY(KeytaoEditIcons.GLYPH_COPY),
        CUT(KeytaoEditIcons.GLYPH_CUT),
        PASTE(KeytaoEditIcons.GLYPH_PASTE_TOOLBAR),
        UNDO(KeytaoEditIcons.GLYPH_UNDO),
        REDO(KeytaoEditIcons.GLYPH_REDO),
    }
    private enum class PanelItemStyle {
        DEFAULT, SECTION, SCHEMA, OPTION, RADIO_OPTION, SLIDER, SWATCHES, EMPTY, MEDIA,
        COLOR_HUE, COLOR_SQUARE, COLOR_PREVIEW,
    }
    private enum class FunctionPanelMode { RIME, CLIPBOARD, SETTINGS, PHRASES }
    private object SettingsPanelLayout {
        const val horizontalPaddingDp = 16f
        const val sectionHeightDp = 28f
        const val sectionTopSpacingDp = 12f
        const val rowHeightDp = 52f
        const val sliderRowHeightDp = 64f
        const val labelTextSizeSp = 14f
        const val secondaryTextSizeSp = 12f
        const val sectionTextSizeSp = 12f
        const val labelMaxWidthFraction = 0.60f
        const val controlGapDp = 8f
        const val controlHeightDp = 28f
        const val toggleWidthDp = 52f
        const val segmentWidthDp = 56f
        const val sliderTextBaselineDp = 20f
        const val sliderTrackCenterYDp = 40f
        const val sliderTrackHeightDp = 4f
        const val sliderThumbDiameterDp = 16f
        const val sliderThumbBorderWidthDp = 1f
        const val swatchDiameterDp = 24f
        const val swatchGapDp = 12f
        const val swatchRingWidthDp = 2f
        const val footerChipHeightDp = 36f
        const val footerTextSizeSp = 13f
        const val footerGapDp = 8f
        const val footerHorizontalPaddingDp = 12f
        const val dividerHeightDp = 1f
        const val dividerAlpha = 0.40f
        // 自定义颜色子页：色相条 / 明度饱和度方块 / 预览行，行间距 12。
        const val pickerRowGapDp = 12f
        const val pickerCornerRadiusDp = 8f
        const val hueStripHeightDp = 28f
        const val hueMarkerWidthDp = 4f
        const val colorSquareHeightDp = 140f
        const val colorMarkerDiameterDp = 14f
        const val colorMarkerBorderWidthDp = 1f
        const val colorMarkerBorderAlpha = 0.60f
        const val previewSwatchWidthDp = 44f
        const val previewSwatchHeightDp = 28f
        const val customSwatchSegments = 24
        const val chipAccentLightValue = 0.60f
    }
    private enum class CandidateBarContent {
        UNIFIED_SEARCH,
        CANDIDATE_MENU,
        STATUS_MESSAGE,
        FUNCTION_PANEL,
        FULL_HEIGHT_SYMBOL_KEYBOARD,
        CANDIDATES,
        BACKSPACE_HINT,
        CLIPBOARD_SUGGESTION,
        POST_COMMIT_AI,
        MEMORY_REMINDER,
        TOOLBAR,
    }
    private enum class VerticalScrollSurface { EXPANDED_PANEL, SYMBOL_KEYBOARD }

    var listener: Listener? = null
    internal var voiceBarView: KeytaoVoiceBarView? = null
    private var voiceRecognitionAvailable = false
    private var voicePrivacyAllowed = false
    private var voicePermanentlyDenied = false
    private var voiceState = KeytaoVoiceInput.State.IDLE
    private var voiceLongPressSuppressed = false
    private var voiceStopTouchActive = false

    internal fun updateVoiceInput(
        available: Boolean,
        privacyAllowed: Boolean,
        permanentlyDenied: Boolean,
        voiceState: KeytaoVoiceInput.State,
    ) {
        val changed = voiceRecognitionAvailable != available ||
            voicePrivacyAllowed != privacyAllowed ||
            voicePermanentlyDenied != permanentlyDenied ||
            this.voiceState != voiceState
        voiceRecognitionAvailable = available
        voicePrivacyAllowed = privacyAllowed
        voicePermanentlyDenied = permanentlyDenied
        this.voiceState = voiceState
        if (changed) {
            accessibilityTargetCache = null
            refreshAccessibilityNodes()
        }
        voiceBarView?.updateState(voiceState, config.candidateBarHeightDp.toFloat())
        if (!changed) return
        syncAiSparkleAnimator()
        invalidate()
    }

    private fun isVoiceTriggerKeyAt(x: Float, y: Float): Boolean {
        if (interactiveRectsDirty) rebuildInteractiveRects()
        val hit = findKey(x, y) ?: return false
        return isSpaceKey(hit.spec)
    }

    private fun isVoiceInputOffered(key: KeySpec): Boolean {
        return isVoiceInputOfferedFor(isSpaceKey(key), hasConfiguredKeyLongPress(key, isEnglishMode))
    }

    private fun isVoiceInputOfferedFor(isSpace: Boolean, hasConfiguredAction: Boolean): Boolean {
        return emojiSearchQuery == null && !usesCategorizedSymbolKeyboard() && isSpace && KeytaoVoiceInput.isOffered(
            recognitionAvailable = voiceRecognitionAvailable,
            privacyAllowed = voicePrivacyAllowed,
            hasComposition = hasActiveComposition(),
            hasConfiguredAction = hasConfiguredAction,
            permanentlyDenied = voicePermanentlyDenied,
            searchActive = emojiSearchQuery != null,
        )
    }

    private var resolvedCacheLayout: List<KeyRect>? = null
    private var resolvedCacheEnglish: Boolean = false
    private var resolvedCacheShift: KeyboardShiftState = KeyboardShiftState.OFF
    private var resolvedCacheSchema: String = ""
    private var resolvedCacheEnterOverride: String? = null
    private var resolvedCacheCategorized: Boolean = false
    private var resolvedCacheEmojiSearchEnglish: Boolean = false
    private var resolvedCacheModeEn: String = ""
    private var resolvedCacheModeZh: String = ""
    private var resolvedCacheEnterIcon: Boolean = false
    private var resolvedCacheHasIconFont: Boolean = false
    private var resolvedCacheChordComposer: Boolean = false
    private var resolvedCacheKeyHintVisible: Boolean = true
    private var resolvedCacheIsSymbolLayer: Boolean = false
    private var resolvedCacheSelectionMode: Boolean = false
    private var resolvedCacheTemporaryEnglish: Boolean = false
    private var resolvedCacheDensity: Float = -1f
    private var resolvedCacheScaledDensity: Float = -1f

    private fun ensureResolvedKeyStates(layout: List<KeyRect>) {
        val english = isEnglishMode
        val shift = shiftState
        val schema = spaceSchemaName
        val enterOverride = enterLabelOverride
        val categorized = usesCategorizedSymbolKeyboard()
        val emojiEn = emojiSearchQuery != null && unifiedSearchEnglishMode
        val modeEn = theme.modeHintEnglishText
        val modeZh = theme.modeHintChineseText
        val enterIcon = theme.enterIcon
        val hasIconFont = iconPaint.typeface != null
        val chordComposer = state.chordComposer
        val hintVisible = config.keyHintVisible
        val isSymLayer = keyboardLayer.isSymbolLayer()
        val selectionMode = selectionModeActive
        val temporaryEnglish = isTemporaryEnglishActive()
        val dm = resources.displayMetrics
        val density = dm.density
        val scaledDensity = dm.scaledDensity
        if (resolvedCacheLayout === layout &&
            resolvedCacheEnglish == english &&
            resolvedCacheShift == shift &&
            resolvedCacheSchema == schema &&
            resolvedCacheEnterOverride == enterOverride &&
            resolvedCacheCategorized == categorized &&
            resolvedCacheEmojiSearchEnglish == emojiEn &&
            resolvedCacheModeEn == modeEn &&
            resolvedCacheModeZh == modeZh &&
            resolvedCacheEnterIcon == enterIcon &&
            resolvedCacheHasIconFont == hasIconFont &&
            resolvedCacheChordComposer == chordComposer &&
            resolvedCacheKeyHintVisible == hintVisible &&
            resolvedCacheIsSymbolLayer == isSymLayer &&
            resolvedCacheSelectionMode == selectionMode &&
            resolvedCacheTemporaryEnglish == temporaryEnglish &&
            resolvedCacheDensity == density &&
            resolvedCacheScaledDensity == scaledDensity
        ) {
            return
        }
        resolvedCacheLayout = layout
        resolvedCacheEnglish = english
        resolvedCacheShift = shift
        resolvedCacheSchema = schema
        resolvedCacheEnterOverride = enterOverride
        resolvedCacheCategorized = categorized
        resolvedCacheEmojiSearchEnglish = emojiEn
        resolvedCacheModeEn = modeEn
        resolvedCacheModeZh = modeZh
        resolvedCacheEnterIcon = enterIcon
        resolvedCacheHasIconFont = hasIconFont
        resolvedCacheChordComposer = chordComposer
        resolvedCacheKeyHintVisible = hintVisible
        resolvedCacheIsSymbolLayer = isSymLayer
        resolvedCacheSelectionMode = selectionMode
        resolvedCacheTemporaryEnglish = temporaryEnglish
        resolvedCacheDensity = density
        resolvedCacheScaledDensity = scaledDensity
        val shiftActive = shift != KeyboardShiftState.OFF
        val shiftLocked = shift == KeyboardShiftState.LOCKED
        for (i in layout.indices) {
            val kr = layout[i]
            kr.resolved = buildResolvedKeyDrawState(
                key = kr.spec,
                english = english,
                isSymbolLayer = isSymLayer,
                shiftState = shift,
                shiftActive = shiftActive,
                shiftLocked = shiftLocked,
                schemaName = schema,
                enterLabelOverride = enterOverride,
                categorized = categorized,
                emojiSearchEnglish = emojiEn,
                modeHintEnglishText = modeEn,
                modeHintChineseText = modeZh,
                enterIcon = enterIcon,
                hasIconFont = hasIconFont,
                chordComposer = chordComposer,
                keyHintVisible = hintVisible,
            )
        }
    }

    private fun buildResolvedKeyDrawState(
        key: KeySpec,
        english: Boolean,
        isSymbolLayer: Boolean,
        shiftState: KeyboardShiftState,
        shiftActive: Boolean,
        shiftLocked: Boolean,
        schemaName: String,
        enterLabelOverride: String?,
        categorized: Boolean,
        emojiSearchEnglish: Boolean,
        modeHintEnglishText: String,
        modeHintChineseText: String,
        enterIcon: Boolean,
        hasIconFont: Boolean,
        chordComposer: Boolean,
        keyHintVisible: Boolean,
    ): ResolvedKeyDrawState {
        val command = resolveTapCommand(key, english, isSymbolLayer)
        val label = resolveKeyDisplayLabel(
            key = key,
            command = command,
            english = english,
            shiftState = shiftState,
            schemaName = schemaName,
            enterLabelOverride = enterLabelOverride,
            usesCategorizedSymbolKeyboard = categorized,
            emojiSearchEnglish = emojiSearchEnglish,
            modeHintEnglishText = modeHintEnglishText,
            modeHintChineseText = modeHintChineseText,
            defaultModeLabels = defaultModeLabels,
            chordComposer = chordComposer,
        )
        val filled = key.icon == "filled" || (command.type == KeyCommandTypes.SHIFT && shiftActive)
        val signDraw = KeytaoEditIcons.resolveKeySignDraw(
            text = label,
            key = key,
            hasIconFont = hasIconFont,
            command = command,
            filled = filled,
            shiftLocked = shiftLocked,
            enterIcon = enterIcon,
            allowIcon = key.icon != "label",
            englishMode = english,
        )
        return ResolvedKeyDrawState(
            tapCommand = command,
            displayLabel = label,
            signDraw = signDraw,
            isBackspaceKey = command.type == KeyCommandTypes.BACKSPACE,
            isSpaceKey = command.type == KeyCommandTypes.SPACE,
            hasConfiguredLongPress = hasConfiguredKeyLongPress(key, english),
            hasTopHint = keyHintVisible && !(key.slots?.topRight ?: key.hint).isNullOrBlank(),
            hasBottomHint = keyHintVisible && !key.bottomHint.isNullOrBlank(),
        )
    }

    private var config: KeytaoAndroidImeConfig = initialConfig ?: KeytaoAndroidImeConfig.load(context)
    private var settingsConfig: KeytaoAndroidImeConfig = config
    private var theme: KeytaoImeTheme = initialTheme ?: KeytaoThemeResolver.resolve(context)
    private var accentPreviewColor: KeytaoColor? = null
    private var keyboardLayoutMode = KeyboardLayoutMode.FULL
    private var oneHandedSide = KeyboardSide.RIGHT
    private var oneHandedAvailable = true
    private var state: KeytaoImeState = KeytaoImeState.empty()
    private val navigation = KeyboardNavigationState()
    private var shiftState: KeyboardShiftState
        get() = navigation.shift
        set(value) {
            if (navigation.shift == value) return
            navigation.shift = value
            accessibilityTargetCache = null
        }
    private val keyboardLayer: String get() = navigation.layer
    private var selectionModeActive = false
    private var schemaReady = true
    private var statusMessage: String? = null
    private var statusMessageActionLabel: String? = null
    private var statusMessageActionCallback: (() -> Unit)? = null
    private var statusMessageActionRect: RectF? = null
    private var statusMessageActionPressed = false
    private var statusMessageDismissRect: RectF? = null
    private var statusMessageDismissPressed = false
    private var memoryReminderStep: Int? = null
    private var memoryReminderActionRect: RectF? = null
    private var memoryReminderActionPressed = false
    private val memoryHistoryIconPath = Path()
    private val hideStatusMessage = Runnable {
        statusMessage = null
        statusMessageActionLabel = null
        statusMessageActionCallback = null
        statusMessageActionRect = null
        statusMessageActionPressed = false
        statusMessageDismissRect = null
        statusMessageDismissPressed = false
        rebuildInteractiveRects()
        invalidate()
    }
    private var deploymentHint: String? = null
    private val visibleDeploymentHint: String?
        get() = deploymentHint?.takeIf { it == "正在部署中" || state.candidatePanel.candidates.isEmpty() }
    private var bottomInsetDp = 0
    private var enterLabelOverride: String? = null
    private var editorRequestedLayer: String? = null
    private var inputMethodSwitchingAvailable = false
    private val keyHitLayout = ImmediateHitLayout<KeyRect>()
    private var keyRects: List<KeyRect>
        get() = keyHitLayout.items
        set(value) {
            if (pressFx != null && value !== keyHitLayout.items) clearPressFx(value.size, keyLayoutChanged = true)
            keyHitLayout.rebuild(value)
        }
    private var candidateRects: List<CandidateRect> = emptyList()
    private var expandedCandidateRects: List<CandidateRect> = emptyList()
    private var expandedCandidateDrawingRects: Map<Int, RectF> = emptyMap()
    private var expandedChoiceGroupSurfaces: List<ChoiceGroupSurface> = emptyList()
    private var expandedSegmentedOptionIndexes: Set<Int> = emptySet()
    private var clipboardDeleteRects: List<ClipboardDeleteRect> = emptyList()
    private var expandedCandidates: List<KeytaoCandidate> = emptyList()
    private var expandedCandidateSource: CandidateWordTarget? = null
    private var visibleCandidateGlobalIndexes: Set<Int> = emptySet()
    private var toolbarRects: List<ToolbarRect> = emptyList()
    private var candidateExpandRect: RectF? = null
    private val candidateViewport = RectF()
    private var candidateScrollX = 0f
    private var candidateContentWidth = 0f
    private var candidateViewportWidth = 0f
    private var candidateTouchActive = false
    private var candidateDragging = false
    private var pressedInlineCandidate: CandidateRect? = null
    private var candidateMenu: CandidateMenuState? = null
    private var candidateMenuActionRects: List<CandidateMenuActionRect> = emptyList()
    private var pressedCandidateMenuAction: CandidateMenuActionRect? = null
    private var candidateLongPressConsumed = false
    private var pendingLongPressTarget: CandidateWordTarget? = null
    private val secondaryCandidateClick = CandidateSecondaryClick()
    private val candidatePanelExpanded: Boolean get() = navigation.panel != null
    internal var candidateStripOnly = false
        set(value) {
            if (field == value) return
            field = value
            if (value) clearActiveKeyTouches()
            invalidateKeyboardLayoutCache()
            requestLayout()
            invalidate()
        }
    private val showCandidateStrip: Boolean
        get() = candidateStripOnly && !candidatePanelExpanded && emojiSearchQuery == null &&
            keyboardLayer != "editor" && !keyboardLayer.isSymbolLayer() &&
            (keyboardLayer != "numbers" || editorRequestedLayer == "numbers")
    private val functionPanelActive: Boolean
        get() = navigation.panel != null && navigation.panel != KeyboardPanel.EXPANDED_CANDIDATES
    private val functionPanelMode: FunctionPanelMode
        get() = when (navigation.panel) {
            KeyboardPanel.CLIPBOARD -> FunctionPanelMode.CLIPBOARD
            KeyboardPanel.SETTINGS -> FunctionPanelMode.SETTINGS
            KeyboardPanel.PHRASES -> FunctionPanelMode.PHRASES
            else -> FunctionPanelMode.RIME
        }
    private var rimeOptionsState = KeytaoRimeOptionsState.EMPTY
    private var currentRimeSchemaId: String? = null
    private var englishSchemaId: String? = null
    private var editorForcesEnglish = false
    private val isEnglishMode: Boolean
        get() = KeytaoKeyPressLanguagePolicy.isKeyPressEnglish(
            searchActive = emojiSearchQuery != null,
            searchEnglishMode = unifiedSearchEnglishMode,
            keyboardEnglishMode = editorForcesEnglish || state.asciiMode || (englishSchemaId != null &&
                englishSchemaId == (state.schemaId.takeIf(String::isNotBlank) ?: currentRimeSchemaId)),
        )
    private var rimeOptionsLoading = false
    private var schemeOperationProgress: String? = null
    private var rimeSchemaSelection: Pair<KeyCommand, String>? = null
    private var candidateExpandPressed = false
    private var expandedTouchActive = false
    private var expandedDragging = false
    private var expandedCandidatesLoading = false
    private var clipboardItemsLoading = false
    private var clipboardItems: List<ClipboardEntry> = emptyList()
    private var clipboardClearConfirmationPending = false
    private var clipboardOrigin: KeyboardNavigationState? = null
    private var recentClipboardSuggestions: List<ClipboardSuggestionChip> = emptyList()
    private var clipboardSuggestionTimeoutMs: Long = 30_000L
    private var clipboardSuggestionScrollX = 0f
    private var clipboardSuggestionContentWidth = 0f
    private var clipboardSuggestionViewport = RectF()
    private var clipboardSuggestionDownScrollX = 0f
    private val clipboardSuggestionTouchGuard = ClipboardSuggestionTouchGuard()
    private var clipboardSuggestionPrunePending = false
    private val hideClipboardSuggestionRunnable = Runnable { pruneExpiredClipboardSuggestions() }
    private val clipboardSuggestionFadePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        xfermode = PorterDuffXfermode(PorterDuff.Mode.DST_IN)
    }
    private var clipboardSuggestionFadeStart = Float.NaN
    private var clipboardSuggestionFadeEnd = Float.NaN
    private var cachedBoldTypefaceSource: Typeface? = null
    private var cachedBoldTypefaceValue: Typeface = Typeface.DEFAULT_BOLD
    private var relativeTimeCacheMinute: Long = Long.MIN_VALUE
    private val relativeTimeCache = HashMap<Long, String>()
    private var expandedCandidateScrollY = 0f
    private var expandedCandidateOverscrollY = 0f
    private var expandedCandidateContentHeight = 0f
    private var keyboardScrollY = 0f
    private var keyboardOverscrollY = 0f
    private var keyboardDownY = 0f
    private var keyboardDownScrollY = 0f
    private var keyboardDragging = false
    private var keyboardScrollTouchActive = false
    private val stackOffsets = mutableMapOf<Int, Float>()
    private var keyboardScrollContentHeight = 0f
    private var keyboardScrollViewportHeight = 0f
    private var keyboardScrollViewportTop = 0f
    private var keyboardScrollViewportBottom = 0f
    private var pendingExpandedCandidateLoad: Runnable? = null
    private val candidateWidthCache = mutableMapOf<String, Float>()
    private var cachedCandidateWidthMeasureKey: CandidateRowMeasureKey? = null
    private var expandedCandidateItemsCacheSignature = ""
    private var expandedCandidateItemsCache: List<CandidateDrawItem> = emptyList()
    private var keyboardLayoutCache: KeyboardLayoutCache? = null
    private var interactiveRectsDirty = true
    private var candidateDownX = 0f
    private var candidateDownY = 0f
    private var candidateDownScrollX = 0f
    private var expandedDownY = 0f
    private var expandedDownScrollY = 0f
    private var candidateSignature = ""
    // Handwriting pad state: zero per-frame work on layouts without a handwriting pad (`activeHandwritingPadIndex < 0`).
    private var activeHandwritingPadIndex: Int = -1
    private val configHasHandwritingLayout: Boolean
        get() = config.hasHandwritingLayout
    private val handwritingPadDrawRect = RectF()
    private var handwritingRenderer: KeytaoHandwritingPadRenderer? = null
    internal val handwritingStrokeBuffer = HandwritingStrokeBuffer(buildPaths = true)
    private var handwritingUiState: HandwritingUiState = HandwritingUiState()
    private var handwritingCandidates: List<HandwritingCandidate> = emptyList()
    private var handwritingSelectedIndex: Int = 0
    private var handwritingReplaceable: Boolean = false
    private var handwritingStrokePointerId: Int? = null
    private var handwritingIgnorePointer: Boolean = false
    private var handwritingDownloadPointerId: Int? = null
    private var handwritingDownloadButtonPressed: Boolean = false
    private var handwritingDisplayProgress: Float = 0f
    private var handwritingProgressAnimator: ValueAnimator? = null
    private var handwritingFadeAlpha: Float = 0f
    private var handwritingFadeAnimator: ValueAnimator? = null
    private var handwritingPadColorsCacheTheme: KeytaoImeTheme? = null
    private var handwritingPadColorsCache: HandwritingPadColors? = null
    private var handwritingBlockLayoutCache: HandwritingDownloadBlockLayout? = null
    private var lastHandwritingPadVisible: Boolean = false
    private var handwritingFullScreenMode: Boolean = false
    private var handwritingToggleButtonRect: RectF? = null
    private var handwritingPendingTogglePointerId: Int? = null
    private var handwritingPendingToggleDownX: Float = 0f
    private var handwritingPendingToggleDownY: Float = 0f
    private var handwritingPendingTogglePoints = FloatArray(32)
    private var handwritingPendingTogglePointCount: Int = 0
    private var handwritingBackRect: RectF? = null
    private var handwritingBackPressed: Boolean = false
    private var lastHandwritingPadWidthPx: Int = 0
    private var lastHandwritingPadHeightPx: Int = 0
    private var lastHandwritingSurfaceSignature: String = ""
    private var lastGestureExclusionRect: android.graphics.Rect? = null
    private var contentTransitionStartMs = 0L
    private var contentTransitionMode = ContentTransitionMode.PANEL
    private var tabTransitionDirection = 0f
    private var tabIndicatorStartMs = 0L
    private var tabIndicatorFromRect: RectF? = null
    private var tabIndicatorToRect: RectF? = null
    private val motionInterpolator = TimeInterpolator { KeytaoMotion.easeOut(it) }
    private var emptyFrameRecoveryAttempted = false
    private val drawDurations = KeytaoDurationHistogram()
    private val touchDownRebuildDurations = KeytaoDurationHistogram()
    private val expandedPanelScroller = OverScroller(context)
    private val symbolKeyboardScroller = OverScroller(context)
    private var verticalScrollBrakeSurfaceAtDown: VerticalScrollSurface? = null
    private var verticalVelocityTracker: VelocityTracker? = null
    private var scrollIndicatorSurface: VerticalScrollSurface? = null
    private var scrollGesturePointerId: Int? = null
    private var scrollIndicatorAlpha = 0f
    private var scrollIndicatorFadeAnimator: ValueAnimator? = null
    private val hideScrollIndicatorRunnable = Runnable { fadeScrollIndicator() }
    private val keyPressProgressByIndex = mutableMapOf<Int, Float>()
    private val keyPressAnimatorsByIndex = mutableMapOf<Int, ValueAnimator>()
    private var pressFx = if (theme.hasPressFx) KeytaoPressFx(this) else null
    private var expandRequestToken = 0
    private val vibrator: Vibrator? = runCatching {
        @Suppress("DEPRECATION")
        context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
    }.getOrNull()
    private val audioManager: AudioManager? = runCatching {
        context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
    }.getOrNull()
    private val customKeySoundPlayer = KeytaoKeySoundPlayer(context)
    @Volatile private var cachedRingerMode: Int = AudioManager.RINGER_MODE_NORMAL
    @Volatile private var cachedSystemHapticsEnabled: Boolean = true
    @Volatile private var lastFeedbackSystemRefreshMs: Long = 0L
    private val longPressHandler = Handler(Looper.getMainLooper())
    private val activeKeyTouches = PerPointerLongPressDispatcher<KeyTouch>(
        postDelayed = { runnable, delayMs -> longPressHandler.postDelayed(runnable, delayMs) },
        removeCallbacks = { runnable -> longPressHandler.removeCallbacks(runnable) },
    )
    private val alternatePanelTapTracker = AlternatePanelTapTracker()
    private val touchBounceTracker = PerPointerBounceTracker<Int>()
    private val chordTouches = KeytaoChordTouches()
    private var panelGesturePointerId: Int? = null
    private val repeatRunnablesByPointerId = mutableMapOf<Int, Runnable>()
    private var pressedExpandedCandidate: CandidateRect? = null
    private var activeSettingItem: CandidateDrawItem? = null
    private var settingControlDragging = false
    private var activeSettingOriginalValue: String? = null
    private var activeSettingValue: String? = null
    private var activeSettingRect: RectF? = null
    private var settingsColorPickerOpen = false
    private var colorPickerHsv = KeytaoHsv(0f, 0f, 0f)
    private var colorPickerEntryAccent: String? = null
    private var accentPreviewPending: String? = null
    private var accentPreviewLastAppliedMs = 0L
    private val accentPreviewRunnable = Runnable { flushAccentPreview() }
    private var pressedClipboardDelete: ClipboardDeleteRect? = null
    private var pressedToolbar: ToolbarRect? = null
    private var toolbarTouchActive = false
    private var toolbarDragging = false
    private var toolbarDownScrollX = 0f
    private var toolbarScrollX = 0f
    private var toolbarContentWidth = 0f
    private var toolbarViewportWidth = 0f
    private var toolbarLogoSize = 0f
    private var toolbarLongPressConsumed = false
    private val configuredToolbarActionOrder: List<String>
        get() = if (keyboardLayer == "symbols") config.toolbarSymbolActionOrder else config.toolbarActionOrder
    private var downX = 0f
    private var downY = 0f
    private var keyboardDismissTouchActive = false
    private var keyboardDismissConsumed = false
    private var keyboardDismissDownTimeMs = 0L
    private var backspacePreviewText: String? = null
    private var backspacePreviewRect: RectF? = null
    private var backspacePreviewPressed = false
    private var backspacePreviewDismissRect: RectF? = null
    private var backspacePreviewDismissPressed = false
    private var backspacePreviewSettled = false
    private var backspacePreviewPendingSelection = false
    private var textRecallAllowed = true
    private var lastShiftTapTimeMs = 0L
    private val toolbarLongPressRunnable = Runnable {
        val toolbar = pressedToolbar ?: return@Runnable
        val command = toolbar.longPressCommand ?: return@Runnable
        toolbarLongPressConsumed = true
        performConfiguredHaptic(strong = true, playSound = false)
        handleToolbarCommand(command)
        invalidate()
    }
    private val candidateLongPressRunnable = Runnable {
        if (candidateDragging || expandedDragging) return@Runnable
        val candidate = pressedInlineCandidate ?: pressedExpandedCandidate ?: return@Runnable
        val target = pendingLongPressTarget?.takeIf { it == listener?.candidateWordTarget(candidate.index) }
        candidateLongPressConsumed = showCandidateMenu(candidate, target)
    }

    private fun showCandidateMenu(candidate: CandidateRect, pressedTarget: CandidateWordTarget?): Boolean {
        if (candidateMenu != null || candidate.command != null || !candidate.global || functionPanelActive) return false
        val pageIndex = candidate.index - panelCandidateGlobalIndex(0)
        val currentPageWord = state.candidates.getOrNull(pageIndex)?.text == candidate.label
        val fromExpandedList = expandedCandidates.isNotEmpty() && candidate in expandedCandidateRects
        val target = pressedTarget?.takeIf {
            it.word == candidate.label && it.schema == state.schemaId &&
                (!fromExpandedList || it.hasSameSource(expandedCandidateSource))
        }
        val menu = CandidateMenuState(
            globalIndex = candidate.index,
            pageIndex = pageIndex,
            text = candidate.label,
            target = target,
            code = target?.code ?: state.candidatePanel.preedit?.takeIf(String::isNotBlank)
                ?: state.preedit.ifBlank { candidate.comment?.takeIf(String::isNotBlank) ?: "暂无编码" },
            deletionUnavailable = !currentPageWord || listener?.onCandidateIsUserPhrase(pageIndex) != true,
        )
        if (menu.actions.isEmpty()) return false
        candidateMenu = menu
        performConfiguredHaptic(strong = true, playSound = false)
        rebuildInteractiveRects()
        invalidate()
        return true
    }
    private val hideBackspacePreviewRunnable = Runnable {
        backspacePreviewText = null
        backspacePreviewRect = null
        backspacePreviewPressed = false
        backspacePreviewDismissRect = null
        backspacePreviewDismissPressed = false
        backspacePreviewSettled = false
        backspacePreviewPendingSelection = false
        // The hint owns the whole bar while visible, so the toolbar/candidate
        // rects must be rebuilt when it goes away or the bar stays empty.
        rebuildInteractiveRects()
        invalidate()
    }
    private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
    private val emojiPreferences = context.getSharedPreferences(emojiPreferencesName, Context.MODE_PRIVATE)
    private var recentEmojis: List<String> = loadRecentEntries(recentEmojiPreferenceKey)
    private var visibleRecentEmojis: List<String> = recentEmojis
    private var recentSymbols: List<String> = loadRecentEntries(recentSymbolPreferenceKey)
    private var visibleRecentSymbols: List<String> = recentSymbols
    private var emojiHistoryLearningAllowed = true
    private var cachedSymbolSearchSignature: String? = null
    private var cachedSymbolSearchIndex: KeytaoPreparedSearchIndex = KeytaoPreparedSearchIndex.EMPTY
    private var emojiSearchQuery: String? = null
    private var unifiedSearchEnglishMode: Boolean = false
    private var searchEmojiResults: List<String> = emptyList()
    private var searchSymbolResults: List<String> = emptyList()
    private var searchOrigin: KeytaoSearchOrigin? = null
    private var searchMaxContentHeightDp: Float = 420f
    private var emojiTabScrollX: Float = 0f
    private var symbolTabScrollX: Float = 0f
    private var pageTabTouchActive: Boolean = false
    private var pageTabDragging: Boolean = false
    private var pageTabDownX: Float = 0f
    private var pageTabDownScrollX: Float = 0f
    private var searchStripScrollX: Float = 0f
    private var searchStripContentWidth: Float = 0f
    private var searchStripViewport: RectF = RectF()
    private var searchStripItems: List<SearchStripItem> = emptyList()
    private var searchStripDividerX: Float? = null
    private var searchStripTouchActive: Boolean = false
    private var searchStripDragging: Boolean = false
    private var searchStripDownX: Float = 0f
    private var searchStripDownScrollX: Float = 0f
    private var pressedSearchStripItem: SearchStripItem? = null
    private var searchBackRect: RectF? = null
    private var searchFieldRect: RectF? = null
    private var searchClearRect: RectF? = null
    private var searchLangRect: RectF? = null
    private var searchBarPressedPart: SearchBarPart? = null
    private var lastSearchAnnouncement: String? = null
    private val shiftDoubleTapTimeoutMs = ViewConfiguration.getDoubleTapTimeout().toLong()
    private val logoBitmap: Bitmap? by lazy {
        runCatching {
            BitmapFactory.decodeResource(resources, R.drawable.ic_keytao_brand_logo)
                ?: BitmapFactory.decodeResource(resources, R.mipmap.ic_launcher_foreground)
        }.getOrNull()
    }
    private var schemaLogoBitmap: Bitmap? = null

    fun updateSchemaLogo(bitmap: Bitmap?) {
        if (schemaLogoBitmap === bitmap) return
        schemaLogoBitmap = bitmap
        invalidate()
    }

    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val keyGlassHighlightLight = LinearGradient(
        0f, 0f, 0f, 1f,
        liquidGlassHighlightColors(isDark = false),
        floatArrayOf(0f, 0.52f), Shader.TileMode.CLAMP,
    )
    private val keyGlassHighlightDark = LinearGradient(
        0f, 0f, 0f, 1f,
        liquidGlassHighlightColors(isDark = true),
        floatArrayOf(0f, 0.52f), Shader.TileMode.CLAMP,
    )
    private val keyHighlightMatrix = Matrix()
    private var backgroundImageSignature: String? = null
    private var backgroundImageTargetW: Int = 0
    private var backgroundImageTargetH: Int = 0
    private var backgroundImageGeneration: Long = 0L
    private var pendingBackgroundSignature: String? = null
    private var pendingBackgroundTargetW: Int = 0
    private var pendingBackgroundTargetH: Int = 0
    private var deferredKeySoundWarmUpRunnable: Runnable? = null
    private var keyboardImage: Bitmap? = null
    private val keyboardImagePaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private val keyboardImageMatrix = Matrix()
    private val keyboardGradientPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { alpha = 255 }
    private val keyGradientMatrix = Matrix()
    // Tiles stay crisp: device-pixel cells, never bilinear-filtered.
    private val keyboardTexturePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { isFilterBitmap = false }
    private var keyboardTextureTheme: KeytaoImeTheme? = null
    private var keyboardTextureDensity = 0f
    private val keyboardOutline = Path()
    private val shadowCutout = Path()
    private val shadowRect = RectF()
    private val keyShadow = ShadowLayer(Color.TRANSPARENT, 0f, 0f)
    private val keyHighlight = ShadowLayer(Color.TRANSPARENT, 0f, 0f)
    private val shadowLayers = listOf(keyShadow)
    private val highlightLayers = listOf(keyHighlight)
    private val highlightShadowLayers = listOf(keyHighlight, keyShadow)
    private val shadowBlurFilters = HashMap<Float, BlurMaskFilter>()
    private var bubbleShadows = emptyList<ShadowLayer>()
    private var bubbleShadowsOf: KeytaoBubble? = null
    private val textPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
        textAlign = Paint.Align.CENTER
    }
    private val symbolInkBounds = android.graphics.Rect()

    fun updateConfig(next: KeytaoAndroidImeConfig) {
        if (config == next) return
        if (config.layoutChangedFrom(next) ||
            activeKeyTouches.values.any { it.key.spec.stack.isNotEmpty() }) {
            clearActiveKeyTouches()
            keyRects = emptyList()
        }
        if (!next.clipboardSuggestionEnabled || config.clipboardSuggestionTimeoutSec != next.clipboardSuggestionTimeoutSec) {
            clearRecentClipboardSuggestion()
        }
        val symbolsChanged = !config.symbolLayersEqual(next)
        if (!next.clipboardHistoryEnabled && pressedToolbar?.command == KeyCommand.panel("clipboard")) {
            longPressHandler.removeCallbacks(toolbarLongPressRunnable)
            pressedToolbar = null
            toolbarTouchActive = false
        }
        config = next
        voiceBarView?.updateState(voiceState, next.candidateBarHeightDp.toFloat())
        if (symbolsChanged) {
            cachedSymbolSearchSignature = null
            cachedSymbolSearchIndex = KeytaoPreparedSearchIndex.EMPTY
            ensureKeywordAssetsLoadedAsync()
        }
        backgroundImageExecutor.execute { customKeySoundPlayer.updateConfig(next) }
        refreshFeedbackSystemStateAsync(force = true)
        invalidateCandidateRowMeasureCaches()
        invalidateExpandedCandidateItemsCache()
        resetCandidateTouch()
        resetCandidateScroll()
        toolbarScrollX = 0f
        resetKeyboardScroll()
        invalidateKeyboardLayoutCache()
        requestLayout()
        invalidate()
    }

    fun currentConfig(): KeytaoAndroidImeConfig = config

    internal fun beginRenderSession() {
        if (BuildConfig.DEBUG) check(Looper.myLooper() == Looper.getMainLooper())
        stackOffsets.clear()
        emptyFrameRecoveryAttempted = false
    }

    internal fun renderDiagnostics(): Map<String, Any> {
        if (BuildConfig.DEBUG) check(Looper.myLooper() == Looper.getMainLooper())
        return mapOf(
            "view_w" to width,
            "view_h" to height,
            "key_rects" to keyRects.size,
            "toolbar_rects" to toolbarRects.size,
            "layer" to keyboardLayer,
            "schema_ready" to schemaReady,
            "panel_expanded" to candidatePanelExpanded,
        )
    }

    fun updateSettingsConfig(next: KeytaoAndroidImeConfig) {
        if (settingsConfig == next) return
        settingsConfig = next
        invalidateExpandedCandidateItemsCache()
        rebuildInteractiveRects()
        invalidate()
    }

    fun currentThemeColorScheme(): String = theme.uiColorScheme

    fun previewAccent(value: String) {
        accentPreviewColor = KeytaoColor.fromHex(value)
        invalidate()
    }

    fun updateTextRecallAllowed(allowed: Boolean) {
        if (textRecallAllowed == allowed) return
        val cancelSelection = !allowed && usesSelectionBackspaceGesture()
        if (cancelSelection) {
            activeKeyTouches.values
                .filter { it.backspaceGestureConsumed }
                .forEach { listener?.onKeyCommand(backspaceGestureCommand("cancelSelection")) }
        }
        textRecallAllowed = allowed
    }

    fun updateBottomInsetDp(value: Int) {
        if (value == bottomInsetDp) return
        bottomInsetDp = value
        invalidateKeyboardLayoutCache()
        requestLayout()
        invalidate()
    }

    fun updateInputMethodSwitching(available: Boolean) {
        if (available == inputMethodSwitchingAvailable) return
        inputMethodSwitchingAvailable = available
        invalidateExpandedCandidateItemsCache()
        rebuildInteractiveRects()
        invalidate()
    }

    fun updateRimeOptions(next: KeytaoRimeOptionsState) {
        val wasEnglish = isEnglishMode
        rimeOptionsState = next
        currentRimeSchemaId = next.currentSchema?.id
        englishSchemaId = next.englishSchemaId
        updateLanguageLayout(wasEnglish)
        rimeOptionsLoading = false
        invalidateExpandedCandidateItemsCache()
        if (navigation.panel != KeyboardPanel.SETTINGS && navigation.panel != KeyboardPanel.RIME) {
            resetExpandedCandidateScroll()
        }
        rebuildInteractiveRects()
        invalidate()
    }

    internal fun markCurrentTheme(id: String) {
        updateThemeOptions(rimeOptionsState.themes.map { it.copy(current = it.id == id) })
    }

    internal fun updateThemeOptions(themes: List<KeytaoThemeOption>) {
        rimeOptionsState = rimeOptionsState.copy(themes = themes)
        invalidateExpandedCandidateItemsCache()
        rebuildInteractiveRects()
        invalidate()
    }

    internal fun updateKeyboardOptions(keyboards: List<KeytaoKeyboardOption>) {
        rimeOptionsState = rimeOptionsState.copy(keyboards = keyboards)
        invalidateExpandedCandidateItemsCache()
        rebuildInteractiveRects()
        invalidate()
    }

    internal val visibleThemeOptions: List<KeytaoThemeOption>
        get() = rimeOptionsState.themes

    internal val rimePanelOpen: Boolean
        get() = navigation.panel == KeyboardPanel.RIME

    internal val visibleRimeSwitcherPackages: List<KeytaoRimeSwitcherPackage>
        get() = rimeOptionsState.packages

    internal val rimeSchemaSelectionPending: Boolean get() = rimeSchemaSelection != null

    private val rimeProgress: String?
        get() = if (rimePanelOpen) schemeOperationProgress ?: rimeSchemaSelection?.second else null

    internal fun updateSchemeOperationProgress(message: String?): Boolean {
        if (!rimePanelOpen || schemeOperationProgress == message) return false
        schemeOperationProgress = message
        refreshRimeProgress()
        return message == null
    }

    internal fun selectRimeSchemaAfterFrame(command: KeyCommand, select: () -> Unit) {
        if (rimeSchemaSelectionPending) return
        val schemas = command.fallbackValue?.let { key ->
            rimeOptionsState.packages.firstOrNull { it.key == key }?.schemas
        } ?: rimeOptionsState.schemas
        val name = schemas.firstOrNull { it.id == command.value }?.name
            ?: rimeOptionsState.currentSchema?.takeIf { it.id == command.value }?.name
            ?: command.value.orEmpty()
        rimeSchemaSelection = command to "$name 切换中"
        refreshRimeProgress()
        postOnAnimation {
            post {
                if (!rimePanelOpen || rimeSchemaSelection?.first !== command) return@post
                try {
                    select()
                } finally {
                    rimeSchemaSelection = null
                    refreshRimeProgress()
                }
            }
        }
    }

    private fun refreshRimeProgress() {
        ViewCompat.setStateDescription(this, rimeProgress ?: visibleDeploymentHint)
        invalidateExpandedCandidateItemsCache()
        if (rimeProgress != null) resetExpandedCandidateScroll()
        rebuildInteractiveRects()
        invalidate()
    }

    /**
     * What the current editor asked for: the Enter key caption it declared through
     * `imeOptions`/`actionLabel`, and the layer its `inputType` implies.
     */
    fun updateEditorPresentation(enterLabel: String?, requestedLayer: String?, forceEnglish: Boolean) {
        val wasEnglish = isEnglishMode
        val labelChanged = enterLabel != enterLabelOverride
        enterLabelOverride = enterLabel
        editorRequestedLayer = requestedLayer
        editorForcesEnglish = forceEnglish
        updateLanguageLayout(wasEnglish)
        if (labelChanged || wasEnglish != isEnglishMode) {
            invalidateKeyboardLayoutCache()
            invalidate()
        }
    }

    fun updateEmojiHistoryLearningAllowed(allowed: Boolean) {
        if (emojiHistoryLearningAllowed == allowed) return
        emojiHistoryLearningAllowed = allowed
        visibleRecentEmojis = KeytaoRecentEntriesPolicy.visible(recentEmojis, emojiHistoryLearningAllowed, maxRecentEmojiCount)
        visibleRecentSymbols = KeytaoRecentEntriesPolicy.visible(recentSymbols, emojiHistoryLearningAllowed, maxRecentEmojiCount)
        if (emojiSearchQuery != null) refreshUnifiedSearchResults()
        invalidateKeyboardLayoutCache()
        invalidate()
    }

    fun updateSearchMaxContentHeightDp(maxContentHeightDp: Float) {
        if (abs(searchMaxContentHeightDp - maxContentHeightDp) < 0.5f) return
        searchMaxContentHeightDp = maxContentHeightDp
        if (emojiSearchQuery != null) {
            invalidateKeyboardLayoutCache()
            requestLayout()
            invalidate()
        }
    }

    internal fun hasTheme(candidate: KeytaoImeTheme): Boolean = theme === candidate

    fun updateTheme(next: KeytaoImeTheme) {
        val themeChanged = theme !== next
        if (!themeChanged) {
            updateBackgroundImage()
            return
        }
        if (pressFx != null || next.hasPressFx) {
            clearLegacyPressFeedback()
            val fx = pressFx ?: KeytaoPressFx(this)
            fx.updateTheme(keyRects.size)
            pressFx = fx.takeIf { next.hasPressFx }
        }
        theme = next
        textPaint.typeface = next.typeface
        updateBackgroundGradient()
        updateKeyboardTexture()
        updateBackgroundImage()
        accentPreviewColor = null
        invalidateCandidateRowMeasureCaches()
        invalidateExpandedCandidateItemsCache()
        handwritingPadColorsCacheTheme = null
        handwritingPadColorsCache = null
        invalidateKeyboardLayoutCache()
        updateKeyboardOutline()
        invalidateOutline()
        invalidate()
    }

    private fun updateBackgroundImage() {
        val id = theme.keyboard.optString("backgroundImage").takeIf(String::isNotEmpty)
        val file = id?.let { KeyboardBackgroundImage.file(KeytaoAndroidPaths.userRootOrNull(context), it) }
            ?.takeIf { it.isFile }
        val signature = file?.let(::fileSignature)
        if (file == null || signature == null) {
            val hadImage = keyboardImage != null || backgroundImageSignature != null || pendingBackgroundSignature != null
            backgroundImageGeneration++
            backgroundImageSignature = null
            backgroundImageTargetW = 0
            backgroundImageTargetH = 0
            pendingBackgroundSignature = null
            pendingBackgroundTargetW = 0
            pendingBackgroundTargetH = 0
            keyboardImage = null
            keyboardImagePaint.shader = null
            if (hadImage) invalidate()
            return
        }
        val dm = resources.displayMetrics
        val displayLong = max(dm.widthPixels, dm.heightPixels)
        val displayShort = min(dm.widthPixels, dm.heightPixels)
        val maxKeyboardHeight = min(displayLong, max(displayShort, (displayShort * 1.35f).roundToInt()))
        val targetW = max(width, displayLong)
        val targetH = max(height, maxKeyboardHeight)
        if (backgroundImageSignature == signature &&
            keyboardImage != null &&
            targetW <= backgroundImageTargetW &&
            targetH <= backgroundImageTargetH
        ) {
            pendingBackgroundSignature = null
            pendingBackgroundTargetW = 0
            pendingBackgroundTargetH = 0
            return
        }
        if (pendingBackgroundSignature == signature &&
            pendingBackgroundTargetW == targetW &&
            pendingBackgroundTargetH == targetH
        ) {
            return
        }
        val generation = ++backgroundImageGeneration
        pendingBackgroundSignature = signature
        pendingBackgroundTargetW = targetW
        pendingBackgroundTargetH = targetH
        backgroundImageExecutor.execute {
            val image = runCatching { KeyboardBackgroundImage.decode(file, targetW, targetH) }.getOrNull()
            longPressHandler.post {
                if (backgroundImageGeneration != generation || pendingBackgroundSignature != signature) {
                    return@post
                }
                pendingBackgroundSignature = null
                pendingBackgroundTargetW = 0
                pendingBackgroundTargetH = 0
                if (image != null) {
                    keyboardImage = image
                    backgroundImageSignature = signature
                    backgroundImageTargetW = targetW
                    backgroundImageTargetH = targetH
                    keyboardImagePaint.shader = BitmapShader(image, Shader.TileMode.CLAMP, Shader.TileMode.CLAMP)
                    invalidate()
                } else if (keyboardImage != null) {
                    keyboardImage = null
                    keyboardImagePaint.shader = null
                    backgroundImageSignature = null
                    backgroundImageTargetW = 0
                    backgroundImageTargetH = 0
                    invalidate()
                }
            }
        }
    }

    private fun updateBackgroundGradient() {
        val colors = theme.backgroundGradient
        if (colors == null || width <= 0 || height <= 0) {
            keyboardGradientPaint.shader = null
            return
        }
        val rect = RectF(0f, 0f, width.toFloat(), height.toFloat())
        val endpoints = floatArrayOf(0f, -1f, 0f, 1f)
        gradientMatrix(theme.backgroundGradientAngle, rect).mapPoints(endpoints)
        keyboardGradientPaint.shader = LinearGradient(
            endpoints[0], endpoints[1], endpoints[2], endpoints[3],
            colors, null, Shader.TileMode.CLAMP,
        )
    }

    private fun updateKeyboardTexture() {
        val density = resources.displayMetrics.density
        if (keyboardTextureTheme === theme && keyboardTextureDensity == density) return
        keyboardTextureTheme = theme
        keyboardTextureDensity = density
        keyboardTexturePaint.shader = null
        val keyboard = theme.keyboard
        val pattern = keyboard.optString("backgroundTexture")
        val rgba = keyboard.optJSONObject("backgroundTextureColor")
        if (pattern !in KeytaoTexture.patterns || rgba == null) return
        fun channel(name: String) = (rgba.opt(name) as? Int)?.takeIf { it in 0..255 }
        val alpha = min(channel("alpha") ?: return, 0x80)
        val red = channel("red") ?: return
        val green = channel("green") ?: return
        val blue = channel("blue") ?: return
        if (alpha == 0) return
        val scale = keyboard.optDouble("backgroundTextureScale", 1.0).let { if (it.isNaN()) 1.0 else it.coerceIn(0.5, 2.0) }
        val cell = KeytaoTexture.cellSize(scale, density.toDouble())
        val size = KeytaoTexture.tileSize(pattern, cell)
        // Unpremultiplied ARGB; createBitmap premultiplies exactly once.
        val tile = Bitmap.createBitmap(KeytaoTexture.tile(pattern, cell, alpha, red, green, blue), size, size, Bitmap.Config.ARGB_8888)
        keyboardTexturePaint.shader = BitmapShader(tile, Shader.TileMode.REPEAT, Shader.TileMode.REPEAT)
    }

    private fun gradientMatrix(angle: Double, rect: RectF): Matrix {
        val radians = Math.toRadians(angle)
        val dx = sin(radians).toFloat()
        val dy = -cos(radians).toFloat()
        val halfLength = abs(rect.width() / 2f * dx) + abs(rect.height() / 2f * dy)
        val x = dx * halfLength
        val y = dy * halfLength
        // Map the centered unit gradient from (0, -1) to (0, 1).
        return Matrix().apply {
            setValues(floatArrayOf(
                y, x, rect.centerX(),
                -x, y, rect.centerY(),
                0f, 0f, 1f,
            ))
        }
    }

    fun updateLayoutPresentation(
        mode: KeyboardLayoutMode,
        oneHandedSide: KeyboardSide,
        oneHandedAvailable: Boolean,
    ) {
        if (
            keyboardLayoutMode == mode &&
            this.oneHandedSide == oneHandedSide &&
            this.oneHandedAvailable == oneHandedAvailable
        ) {
            return
        }
        keyboardLayoutMode = mode
        this.oneHandedSide = oneHandedSide
        this.oneHandedAvailable = oneHandedAvailable
        cancelAiWidthAnimator()
        val compact = mode != KeyboardLayoutMode.FULL
        clipToOutline = false
        elevation = 0f
        outlineProvider = if (compact) floatingOutlineProvider else ViewOutlineProvider.BACKGROUND
        updateKeyboardOutline()
        invalidateOutline()
        rebuildInteractiveRects()
        invalidate()
    }

    internal val aiRowModel = AiCandidateRowModel()
    private class AiChipRect(
        var candidate: KeytaoCandidate,
        var position: Int,
        val rect: RectF = RectF(),
        val drawingRect: RectF = RectF(),
        var selected: Boolean = false,
        var isFirstAccent: Boolean = false,
    )
    private var aiGeometry: AiRowGeometry = aiRowModel.computeGeometry(0f, 0f, 0f, 0f, 0f, 0f)
    private val aiChipRectPool = ArrayList<AiChipRect>()
    private var aiChipRects: List<AiChipRect> = emptyList()
    private val aiActiveChipRects = ArrayList<AiChipRect>()
    private var aiContentWidth = 0f
    private var aiBaseCandidateContentWidth = 0f
    private var aiBaseTrailingSpace = 0f
    private var aiAnimatedWidthPx: Float? = null
    private var aiWidthAnimator: ValueAnimator? = null
    private var aiTouchOwner: AiTouchOwner = AiTouchOwner.NONE
    private var aiDownX = 0f
    private var aiDownY = 0f
    private var aiDownScrollX = 0f
    private var aiDragging = false
    private var aiLongPressConsumed = false
    private var pressedAiChip: AiChipRect? = null
    private var pressedAiHandle = false
    private var pressedAiClose = false
    private val aiChipLongPressRunnable = Runnable {
        val chip = pressedAiChip ?: return@Runnable
        if (aiTouchOwner != AiTouchOwner.AI_CHIPS || aiDragging || !aiRowModel.canForgetSuggestion) return@Runnable
        aiLongPressConsumed = true
        aiTouchOwner = AiTouchOwner.NONE
        pressedAiChip = null
        aiRowModel.endAiTouch(
            nowMs = SystemClock.uptimeMillis(),
            rowWidth = candidateViewport.width(),
            candidatesContentWidth = aiBaseCandidateContentWidth,
        )
        candidateMenu = CandidateMenuState(
            globalIndex = -1,
            pageIndex = -1,
            text = chip.candidate.text,
            code = "",
            target = null,
            deletionUnavailable = true,
            habitSuggestionOnly = true,
        )
        performConfiguredHaptic(strong = true, playSound = false)
        rebuildInteractiveRects()
        invalidate()
    }
    private var aiLastMoveX = 0f
    private var aiLastMoveTimeMs = 0L
    private var aiVelocityXPxPerSec = 0f
    private var cachedAiColors: AiRowColors? = null
    private var cachedAiColorsTheme: KeytaoImeTheme? = null
    private var lastFullImeState: KeytaoImeState? = null
    private var cachedAiMeasureSuggestions: List<KeytaoCandidate>? = null
    private var cachedAiMeasureKey: CandidateRowMeasureKey? = null
    private var cachedAiMeasureChipH: Float = -1f
    private var cachedAiMeasureFittedSize: Float = 0f
    private var cachedAiMeasureBaselineOffset: Float = 0f
    private var cachedAiMeasureWidths: FloatArray = FloatArray(0)
    private var cachedAiMeasureWrongWidths: FloatArray = FloatArray(0)
    private var cachedAiMeasureContentWidth: Float = 0f
    private var cachedInlineCandItems: List<CandidateDrawItem>? = null
    private var cachedInlineCandSignature: String? = null
    private var cachedInlineCandMeasureKey: CandidateRowMeasureKey? = null
    private var cachedInlineCandStacked: Boolean = false
    private var cachedInlineCandWidths: FloatArray = FloatArray(0)
    private var cachedInlineCandBaseWidthNoTrailing: Float = 0f
    private val inlineCandidateRectPool = ArrayList<CandidateRect>()
    private val inlineActiveCandidateRects = ArrayList<CandidateRect>()
    private val inlineVisibleGlobalIndexes = HashSet<Int>()
    private val aiBackdropRadii = FloatArray(8)
    private val aiBackdropPath = Path()
    private val aiSparklePath = Path()
    private val aiTempRect = RectF()
    private val aiTempRect2 = RectF()
    private val aiFadeXfermode = PorterDuffXfermode(PorterDuff.Mode.DST_OUT)
    private var aiBackdropLeft = Float.NaN
    private var aiBackdropTop = Float.NaN
    private var aiBackdropRight = Float.NaN
    private var aiBackdropBottom = Float.NaN
    private var aiBackdropLeftR = Float.NaN
    private var aiBackdropRightR = Float.NaN
    private var aiShadowShader: LinearGradient? = null
    private var aiShadowShaderWidth = Float.NaN
    private var aiShadowShaderLeft = Float.NaN
    private var aiShadowShaderColor = 0
    private val aiShadowMatrix = Matrix()
    private var aiFadeShader: LinearGradient? = null
    private var aiFadeShaderLeft = Float.NaN
    private var aiFadeShaderRight = Float.NaN
    private var aiFadeShaderColor = 0
    private var lastLayoutLeft = Int.MIN_VALUE
    private var lastLayoutTop = Int.MIN_VALUE
    private var lastLayoutWidth = -1
    private var lastLayoutHeight = -1
    private var predictionLoadingActive = false
    private var aiPanelWorkingActive = false
    private val aiWorkingActive: Boolean
        get() = aiPanelWorkingActive || (predictionLoadingActive && aiRowModel.aiAllowed)
    private var aiSparkleAnimator: ValueAnimator? = null
    private var aiSparklePhase = AI_SPARKLE_REST_PHASE

    private fun applyCloudSuggestionsAllowed(allowed: Boolean): Boolean {
        val wasAllowed = aiRowModel.aiAllowed
        aiRowModel.setAiAllowed(allowed)
        if (!allowed) {
            cancelAiWidthAnimator()
            resetAiTouch(cancelled = true)
        } else if (!wasAllowed) {
            // What AI did while a panel, card or strip hid the row is only in the engine.
            (listener?.refreshCloudPredictionState() ?: lastFullImeState)?.let { fresh ->
                lastFullImeState = fresh
                predictionLoadingActive = fresh.predictionLoading
                syncAiModelForCurrentLayout(fresh, SystemClock.uptimeMillis())
            }
        }
        return wasAllowed != allowed
    }

    internal fun setCloudSuggestionsAllowed(allowed: Boolean) {
        applyCloudSuggestionsAllowed(allowed)
        rebuildInteractiveRects()
        invalidate()
    }

    internal fun notifyTypingKeyPressed() {
        val hadVisible = aiRowModel.hasVisibleSuggestions || aiGeometry.visible
        val hadTouch = aiTouchOwner != AiTouchOwner.NONE || aiRowModel.pointerActive
        val clearedStatus = schemaReady && statusMessage != null
        if (clearedStatus) clearStatusMessageState()
        aiRowModel.onKey(SystemClock.uptimeMillis(), hasComposition = state.hasComposition)
        if (hadTouch) {
            resetAiTouch(cancelled = true)
        }
        if (hadVisible || hadTouch || clearedStatus) {
            cancelAiWidthAnimator()
            rebuildInteractiveRects()
            invalidate()
        }
    }

    internal fun setAiPanelWorking(working: Boolean) {
        if (aiPanelWorkingActive == working) return
        aiPanelWorkingActive = working
        syncAiSparkleAnimator()
        invalidate()
    }

    internal fun aiToolbarAnchorCenter(): android.graphics.PointF? {
        val item = toolbarRects.firstOrNull {
            it.icon == ToolbarIcon.AI || (it.command.type == KeyCommandTypes.PANEL && it.command.value == "ai")
        }
        if (item != null) {
            val r = item.drawingRect
            return android.graphics.PointF(r.centerX(), r.centerY())
        }
        if (width <= 0) return null
        return android.graphics.PointF(width * 0.35f, dp(config.candidateBarHeightDp) * 0.5f)
    }

    private fun isAiSparkleOnScreen(): Boolean {
        if (!isAttachedToWindow || windowVisibility != VISIBLE || voiceState != KeytaoVoiceInput.State.IDLE) return false
        return when (candidateBarContent()) {
            CandidateBarContent.CANDIDATES, CandidateBarContent.POST_COMMIT_AI ->
                aiRowModel.shouldPulseSparkle(aiGeometry.mode)
            CandidateBarContent.TOOLBAR -> aiWorkingActive && toolbarRects.any { it.icon == ToolbarIcon.AI }
            else -> false
        }
    }

    /** Runs only while a moving mark is really on screen; otherwise the mark rests in its middle form. */
    private fun syncAiSparkleAnimator() {
        if (!isAiSparkleOnScreen() || !systemKeyAnimationsEnabled()) {
            aiSparkleAnimator?.cancel()
            aiSparkleAnimator = null
            aiSparklePhase = AI_SPARKLE_REST_PHASE
        } else if (aiSparkleAnimator == null) {
            aiSparkleAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
                duration = 1300L
                repeatCount = ValueAnimator.INFINITE
                interpolator = android.view.animation.LinearInterpolator()
                addUpdateListener { anim ->
                    aiSparklePhase = anim.animatedValue as Float
                    postInvalidateOnAnimation()
                }
                start()
            }
        }
    }

    fun updateState(fullState: KeytaoImeState, isAsyncPredictionUpdate: Boolean = false) {
        val next = if (fullState.prediction || fullState.cloudStart != null) {
            fullState.copy(
                candidates = fullState.nativeCandidates,
                candidatePanel = fullState.nativeCandidatePanel,
            )
        } else fullState
        val wasEnglish = isEnglishMode
        if (next.isPackageSwitcher && functionPanelActive) closeCandidatePanel()
        val started = if (candidatePanelExpanded) System.nanoTime() else 0L
        val nextSignature = candidateSignature(next)
        if (nextSignature != candidateSignature) {
            candidateSignature = nextSignature
            if (pressedToolbar?.isPageButton == true) pressedToolbar = null
            candidateMenu = null
            candidateMenuActionRects = emptyList()
            resetCandidateTouch()
            if (!functionPanelActive) resetExpandedCandidateTouch()
            cancelExpandedCandidateRequest()
            expandedCandidates = emptyList()
            invalidateExpandedCandidateItemsCache()
            resetCandidateScroll()
            if (navigation.panel != KeyboardPanel.SETTINGS && navigation.panel != KeyboardPanel.RIME) {
                resetExpandedCandidateScroll()
            }
        }
        val activeHabitMenu = candidateMenu
        if (activeHabitMenu?.habitSuggestionOnly == true &&
            (!fullState.prediction || fullState.cloudCandidates.none { it.text == activeHabitMenu.text })
        ) {
            candidateMenu = null
            candidateMenuActionRects = emptyList()
        }
        val wasExpanded = candidatePanelExpanded
        if (next.candidatePanel.candidates.isEmpty() && handwritingCandidates.isEmpty() && !functionPanelActive) {
            navigate(expanded = false)
            expandedCandidates = emptyList()
            expandedCandidatesLoading = false
            invalidateExpandedCandidateItemsCache()
            resetExpandedCandidateScroll()
        }
        state = next
        lastFullImeState = fullState
        if (next.hasComposition || next.candidatePanel.candidates.isNotEmpty()) {
            if (schemaReady) clearStatusMessageState()
            clearRecentClipboardSuggestion()
        }
        val prevAiMode = aiGeometry.mode
        val prevAiWidth = aiGeometry.width
        val prevSuggestions = aiRowModel.suggestions
        val prevSource = aiRowModel.predictionSource
        val prevPostCommit = aiRowModel.isPostCommit
        val prevLoading = aiRowModel.loading
        val prevPredictionLoading = predictionLoadingActive
        listener?.let {
            val allowed = it.isCloudSuggestionsAllowed()
            aiRowModel.setAiAllowed(allowed)
            if (!allowed) {
                cancelAiWidthAnimator()
                resetAiTouch(cancelled = true)
            }
        }
        syncAiModelForCurrentLayout(fullState, SystemClock.uptimeMillis(), isAsyncPredictionUpdate)
        predictionLoadingActive = fullState.predictionLoading
        if (isAsyncPredictionUpdate &&
            aiRowModel.suggestions == prevSuggestions &&
            aiRowModel.predictionSource == prevSource &&
            aiRowModel.isPostCommit == prevPostCommit &&
            aiRowModel.loading == prevLoading &&
            predictionLoadingActive == prevPredictionLoading &&
            wasEnglish == isEnglishMode &&
            wasExpanded == candidatePanelExpanded
        ) {
            return
        }
        updateLanguageLayout(wasEnglish)
        interactiveRectsDirty = true
        ViewCompat.setStateDescription(this, rimeProgress ?: visibleDeploymentHint)
        rebuildInteractiveRects()
        if (prevAiMode != aiGeometry.mode &&
            (aiGeometry.mode == AiRowMode.OVERLAY_EXPANDED || aiGeometry.mode == AiRowMode.OVERLAY_SHRUNK) &&
            (prevAiMode == AiRowMode.OVERLAY_EXPANDED || prevAiMode == AiRowMode.OVERLAY_SHRUNK)
        ) {
            animateAiOverlayWidth(prevAiWidth, aiGeometry.width)
        }
        if (wasExpanded != candidatePanelExpanded) {
            startContentTransition()
            KeytaoRuntimeLog.event("ui", "panel_close", KeytaoRuntimeLog.elapsedMs(started))
        }
        invalidate()
    }

    private fun syncAiModelForCurrentLayout(
        fullState: KeytaoImeState,
        nowMs: Long,
        isAsyncPredictionUpdate: Boolean = false,
    ) {
        if (width <= 0 || height <= 0) {
            aiRowModel.syncFromEngineState(
                nowMs = nowMs,
                state = fullState,
                rowWidth = 0f,
                candidatesContentWidth = 0f,
                isAsyncPredictionUpdate = isAsyncPredictionUpdate,
            )
            return
        }
        val barHeight = dp(config.candidateBarHeightDp)
        val gap = dp(panelGapDp)
        val leftPadding = gap * 1.5f
        if (state.candidatePanel.candidates.isNotEmpty()) {
            val layout = CandidateStripLayout(width.toFloat(), leftPadding, dp(48f), state.candidatePanel.navigation)
            val hasExpand = state.candidatePanel.candidates.isNotEmpty()
            val viewportRight = if (hasExpand) layout.viewportRight else (width - leftPadding).coerceAtLeast(layout.viewportLeft)
            val viewportWidth = (viewportRight - layout.viewportLeft).coerceAtLeast(0f)
            val baseTrailing = layout.trailingSpace(gap)
            val baseContentWidth = ensureInlineCandidateMeasurements(barHeight) + baseTrailing
            aiBaseCandidateContentWidth = baseContentWidth
            aiRowModel.syncFromEngineState(
                nowMs = nowMs,
                state = fullState,
                rowWidth = viewportWidth,
                candidatesContentWidth = baseContentWidth,
                isAsyncPredictionUpdate = isAsyncPredictionUpdate,
            )
        } else {
            aiBaseCandidateContentWidth = 0f
            val rowWidth = (width - leftPadding).coerceAtLeast(0f)
            aiRowModel.syncFromEngineState(
                nowMs = nowMs,
                state = fullState,
                rowWidth = rowWidth,
                candidatesContentWidth = 0f,
                isAsyncPredictionUpdate = isAsyncPredictionUpdate,
            )
        }
    }

    private fun updateLanguageLayout(wasEnglish: Boolean) {
        if (wasEnglish == isEnglishMode) return
        clearActiveKeyTouches()
        val symbols = if (isEnglishMode && config.hasLayer("symbols_en")) "symbols_en" else "symbols"
        navigation.useLanguageSymbols(symbols)
        resetKeyboardScroll()
        requestLayout()
    }

    fun updateAvailability(ready: Boolean, message: String) {
        val wasReady = schemaReady
        val previousStatus = statusMessage
        val previousAllowed = aiRowModel.aiAllowed
        val nextAllowed = listener?.isCloudSuggestionsAllowed() ?: previousAllowed
        schemaReady = ready
        if (!ready) {
            clearStatusMessageState()
            statusMessage = message
            statusMessageActionLabel = null
        } else if (!wasReady) {
            clearStatusMessageState()
            statusMessageActionLabel = null
        }
        listener?.let {
            applyCloudSuggestionsAllowed(nextAllowed)
        }
        if (wasReady == ready && previousStatus == statusMessage && previousAllowed == nextAllowed && !rimePanelOpen) {
            return
        }
        if (rimePanelOpen) invalidateExpandedCandidateItemsCache()
        rebuildInteractiveRects()
        invalidate()
    }

    fun updateDeploymentHint(message: String?) {
        if (deploymentHint == message) return
        deploymentHint = message
        ViewCompat.setStateDescription(this, rimeProgress ?: visibleDeploymentHint)
        if (rimePanelOpen) invalidateExpandedCandidateItemsCache()
        rebuildInteractiveRects()
        invalidate()
    }

    fun showMessage(
        message: String,
        durationMs: Long? = null,
        actionLabel: String? = null,
        onAction: (() -> Unit)? = null,
    ) {
        clearStatusMessageState()
        statusMessage = message
        statusMessageActionLabel = actionLabel?.takeIf { it.isNotBlank() && onAction != null }
        statusMessageActionCallback = onAction.takeIf { statusMessageActionLabel != null }
        durationMs?.let { postDelayed(hideStatusMessage, it) }
        rebuildInteractiveRects()
        invalidate()
    }

    private fun clearStatusMessageState() {
        removeCallbacks(hideStatusMessage)
        statusMessage = null
        statusMessageActionLabel = null
        statusMessageActionCallback = null
        statusMessageActionRect = null
        statusMessageActionPressed = false
        statusMessageDismissRect = null
        statusMessageDismissPressed = false
    }

    fun updateMemoryReminder(step: Int?) {
        val next = step?.takeIf { it > 0 }
        if (memoryReminderStep == next) return
        memoryReminderStep = next
        if (next == null) {
            memoryReminderActionRect = null
            memoryReminderActionPressed = false
        }
        rebuildInteractiveRects()
        invalidate()
    }

    internal fun currentMemoryReminderStep(): Int? = memoryReminderStep

    internal fun isShowingMemoryReminder(): Boolean =
        candidateBarContent() == CandidateBarContent.MEMORY_REMINDER

    internal fun hasCompetingBarContentForMemoryReminder(): Boolean =
        emojiSearchQuery != null ||
            rimePanelOpen ||
            (!state.isPackageSwitcher && usesFullHeightSymbolKeyboard()) ||
            visibleDeploymentHint != null ||
            candidateMenu != null ||
            (handwritingCandidates.isNotEmpty() && !functionPanelActive) ||
            !statusMessage.isNullOrBlank() ||
            functionPanelActive ||
            candidatePanelExpanded ||
            hasActiveComposition() ||
            state.candidatePanel.candidates.isNotEmpty() ||
            aiRowModel.isTypingVisible() ||
            (!isEnglishMode && aiRowModel.isPostCommitVisible()) ||
            !backspacePreviewText.isNullOrEmpty() ||
            recentClipboardSuggestions.isNotEmpty() ||
            voiceState != KeytaoVoiceInput.State.IDLE

    private fun dismissStatusMessage() {
        clearStatusMessageState()
        rebuildInteractiveRects()
        invalidate()
    }

    fun showBackspaceDeletionPreview(text: String, pendingSelection: Boolean = false) {
        longPressHandler.removeCallbacks(hideBackspacePreviewRunnable)
        backspacePreviewText = text.takeIf { it.isNotEmpty() }
        backspacePreviewSettled = false
        backspacePreviewPendingSelection = pendingSelection && text.isNotEmpty()
        rebuildInteractiveRects()
        invalidate()
    }

    fun showRecentClipboardSuggestion(text: String, remainingMs: Long) {
        if (!config.clipboardSuggestionEnabled || text.isBlank() || remainingMs <= 0L) return
        val now = System.currentTimeMillis()
        val timeoutMs = config.clipboardSuggestionTimeoutSec.coerceIn(5, 120) * 1_000L
        val copiedAt = (now - (timeoutMs - remainingMs)).coerceAtMost(now)
        showRecentClipboardSuggestions(
            listOf(ClipboardSuggestionChip(id = "$text@$copiedAt", key = text, text = text, timestamp = copiedAt)),
            timeoutMs,
        )
    }

    fun hasRecentClipboardSuggestions(): Boolean = recentClipboardSuggestions.isNotEmpty()

    fun showRecentClipboardSuggestions(chips: List<ClipboardSuggestionChip>, timeoutMs: Long = config.clipboardSuggestionTimeoutSec.coerceIn(5, 120) * 1_000L) {
        if (!config.clipboardSuggestionEnabled || timeoutMs <= 0L) return
        val now = System.currentTimeMillis()
        val valid = chips.filter { chip ->
            (now - chip.timestamp) in 0L..timeoutMs && (chip.isMedia || chip.preview.isNotEmpty())
        }.take(5)
        if (valid.isEmpty()) {
            clearRecentClipboardSuggestion()
            return
        }
        if (aiRowModel.isPostCommitVisible() ||
            lastFullImeState?.prediction == true ||
            (!state.hasComposition && predictionLoadingActive)
        ) {
            aiRowModel.onDismissPostCommit()
            listener?.onDismissCloudPrediction()
        }
        val idsChanged = valid.map { it.id } != recentClipboardSuggestions.map { it.id }
        val thumbsChanged = !idsChanged && valid.zip(recentClipboardSuggestions).any { (a, b) -> a.thumb !== b.thumb }
        val timeoutChanged = clipboardSuggestionTimeoutMs != timeoutMs
        clipboardSuggestionTimeoutMs = timeoutMs
        if (!idsChanged && !thumbsChanged) {
            recentClipboardSuggestions = valid
            val allowedChanged = listener?.let { applyCloudSuggestionsAllowed(it.isCloudSuggestionsAllowed()) } == true
            if (timeoutChanged) scheduleClipboardSuggestionExpiry()
            if (allowedChanged) {
                rebuildInteractiveRects()
                invalidate()
            }
            return
        }
        if (idsChanged) {
            if (recentClipboardSuggestions.isNotEmpty()) {
                clipboardSuggestionTouchGuard.recordShift(SystemClock.uptimeMillis())
            } else {
                clipboardSuggestionTouchGuard.invalidatePress()
            }
            if (pressedToolbar?.suggestionChip != null) {
                pressedToolbar = null
            }
            recentClipboardSuggestions = valid
            clipboardSuggestionScrollX = 0f
        } else {
            recentClipboardSuggestions = valid
        }
        listener?.let { applyCloudSuggestionsAllowed(it.isCloudSuggestionsAllowed()) }
        scheduleClipboardSuggestionExpiry()
        rebuildInteractiveRects()
        invalidate()
    }

    fun clearRecentClipboardSuggestion(consume: Boolean = false) {
        longPressHandler.removeCallbacks(hideClipboardSuggestionRunnable)
        clipboardSuggestionPrunePending = false
        val previous = recentClipboardSuggestions
        if (previous.isEmpty()) return
        if (consume) {
            listener?.onDismissClipboardSuggestions(previous.map { it.key to it.timestamp })
        }
        recentClipboardSuggestions = emptyList()
        clipboardSuggestionScrollX = 0f
        clipboardSuggestionContentWidth = 0f
        clipboardSuggestionTouchGuard.recordShift(SystemClock.uptimeMillis())
        if (pressedToolbar?.suggestionChip != null) {
            pressedToolbar = null
        }
        listener?.let { applyCloudSuggestionsAllowed(it.isCloudSuggestionsAllowed()) }
        rebuildInteractiveRects()
        invalidate()
    }

    private fun removeClipboardSuggestionChip(chip: ClipboardSuggestionChip) {
        val next = recentClipboardSuggestions.filterNot { it.id == chip.id }
        clipboardSuggestionTouchGuard.recordShift(SystemClock.uptimeMillis())
        if (next.isEmpty()) {
            recentClipboardSuggestions = emptyList()
            clipboardSuggestionScrollX = 0f
            clipboardSuggestionContentWidth = 0f
            longPressHandler.removeCallbacks(hideClipboardSuggestionRunnable)
        } else {
            recentClipboardSuggestions = next
            scheduleClipboardSuggestionExpiry()
        }
        listener?.let { applyCloudSuggestionsAllowed(it.isCloudSuggestionsAllowed()) }
        rebuildInteractiveRects()
        invalidate()
    }

    private fun pruneExpiredClipboardSuggestions() {
        if (toolbarTouchActive && candidateBarContent() == CandidateBarContent.CLIPBOARD_SUGGESTION) {
            clipboardSuggestionPrunePending = true
            return
        }
        clipboardSuggestionPrunePending = false
        if (recentClipboardSuggestions.isEmpty()) return
        val now = System.currentTimeMillis()
        val remaining = recentClipboardSuggestions.filter { (now - it.timestamp) in 0L..clipboardSuggestionTimeoutMs }
        if (remaining.size != recentClipboardSuggestions.size) {
            clipboardSuggestionTouchGuard.recordShift(SystemClock.uptimeMillis())
            if (pressedToolbar?.suggestionChip != null) {
                pressedToolbar = null
            }
            recentClipboardSuggestions = remaining
            if (remaining.isEmpty()) {
                clipboardSuggestionScrollX = 0f
                clipboardSuggestionContentWidth = 0f
            }
            listener?.let { applyCloudSuggestionsAllowed(it.isCloudSuggestionsAllowed()) }
            rebuildInteractiveRects()
            invalidate()
        }
        scheduleClipboardSuggestionExpiry()
    }

    private fun scheduleClipboardSuggestionExpiry() {
        longPressHandler.removeCallbacks(hideClipboardSuggestionRunnable)
        if (recentClipboardSuggestions.isEmpty()) return
        val now = System.currentTimeMillis()
        val nextExpiryDelay = recentClipboardSuggestions.minOfOrNull { chip ->
            (chip.timestamp + clipboardSuggestionTimeoutMs - now).coerceAtLeast(1L)
        } ?: return
        longPressHandler.postDelayed(hideClipboardSuggestionRunnable, nextExpiryDelay)
    }

    private fun maxClipboardSuggestionScroll(): Float =
        (clipboardSuggestionContentWidth - clipboardSuggestionViewport.width()).coerceAtLeast(0f)

    fun resetClipboardClearConfirmation() {
        if (!clipboardClearConfirmationPending) return
        clipboardClearConfirmationPending = false
        rebuildInteractiveRects()
        invalidate()
    }

    fun refreshClipboardItems(items: List<ClipboardEntry>) {
        clipboardItems = if (functionPanelActive && functionPanelMode == FunctionPanelMode.CLIPBOARD) items else emptyList()
        invalidateExpandedCandidateItemsCache()
        if (clipboardItems.isEmpty()) clipboardClearConfirmationPending = false
        rebuildInteractiveRects()
        invalidate()
    }

    fun setKeyboardLayer(value: String?, reset: Boolean = false) {
        if (emojiSearchQuery != null) {
            if (!reset && (value == "numbers" || value == "letters")) {
                val nextLayer = config.normalizedLayer(value)
                navigate(layer = nextLayer, expanded = false, panel = null)
                clearActiveKeyTouches()
                invalidateKeyboardLayoutCache()
                invalidate()
                return
            }
            listener?.onEmojiSearchRequested(false)
            if (value == "back" && !reset) return
        }
        if (keyboardLayer == "editor" && value != "editor") {
            listener?.onKeyCommand(KeyCommand(KeyCommandTypes.EDIT, "cancelSelection"))
        }
        val started = System.nanoTime()
        val previousLayer = keyboardLayer
        val panelWasOpen = candidatePanelExpanded || functionPanelActive
        val nextLayer = config.normalizedLayer(navigation.resolveLayer(value))
        val changed = nextLayer != previousLayer || candidatePanelExpanded
        val sameEmojiTabs = previousLayer.isEmojiLayer() && nextLayer.isEmojiLayer() && !panelWasOpen && !reset
        val sameSymbolTabs = previousLayer.isSymbolLayer() && !previousLayer.isEmojiLayer() &&
            nextLayer.isSymbolLayer() && !nextLayer.isEmojiLayer() && !panelWasOpen && !reset
        val isCategoryTabSwitch = changed && (sameEmojiTabs || sameSymbolTabs)
        val previousTabIndex = if (isCategoryTabSwitch) activeTabItemIndex(keyRects) else -1
        navigate(layer = nextLayer, expanded = false, panel = null, reset = reset)
        rimeOptionsState = KeytaoRimeOptionsState.EMPTY
        rimeOptionsLoading = false
        clipboardClearConfirmationPending = false
        expandedCandidates = emptyList()
        cancelExpandedCandidateRequest()
        clipboardItemsLoading = false
        clipboardItems = emptyList()
        settingsColorPickerOpen = false
        colorPickerEntryAccent = null
        cancelPendingAccentPreview()
        clearActiveKeyTouches()
        pressedToolbar = null
        toolbarTouchActive = false
        resetExpandedCandidateScroll()
        resetKeyboardScroll()
        invalidateKeyboardLayoutCache()
        if (usesFullHeightSymbolKeyboard()) {
            ensureActivePageTabVisible()
        }
        if (isCategoryTabSwitch) {
            val nextLayout = keyboardLayout()
            val nextTabIndex = activeTabItemIndex(nextLayout)
            tabTransitionDirection = if (nextTabIndex >= previousTabIndex) 1f else -1f
            tabIndicatorStartMs = 0L
            tabIndicatorFromRect = null
            tabIndicatorToRect = null
            startContentTransition(ContentTransitionMode.TAB_BODY)
        } else if (changed) {
            tabIndicatorStartMs = 0L
            tabIndicatorFromRect = null
            tabIndicatorToRect = null
            startContentTransition(ContentTransitionMode.PANEL)
        }
        invalidate()
        if (panelWasOpen) KeytaoRuntimeLog.event("ui", "panel_close", KeytaoRuntimeLog.elapsedMs(started))
        if (changed) KeytaoRuntimeLog.event("ui", "layer_switch", KeytaoRuntimeLog.elapsedMs(started))
    }

    private fun navigate(
        layer: String = keyboardLayer,
        expanded: Boolean = candidatePanelExpanded,
        panel: FunctionPanelMode? = functionPanelMode.takeIf { functionPanelActive },
        reset: Boolean = false,
        restore: KeyboardNavigationState? = null,
    ) {
        val nextLayer = config.normalizedLayer(navigation.resolveLayer(layer))
        val nextPanel = when {
            !expanded -> null
            panel != null -> KeyboardPanel.valueOf(panel.name)
            else -> KeyboardPanel.EXPANDED_CANDIDATES
        }
        if (navigation.shouldCommitBeforeNavigation(nextLayer, nextPanel, reset)) {
            listener?.onBeforeDirectInsertPage()
        }
        if (nextLayer.isEmojiLayer()) {
            visibleRecentEmojis = KeytaoRecentEntriesPolicy.visible(recentEmojis, emojiHistoryLearningAllowed, maxRecentEmojiCount)
        } else if (nextLayer.isSymbolLayer()) {
            visibleRecentSymbols = KeytaoRecentEntriesPolicy.visible(recentSymbols, emojiHistoryLearningAllowed, maxRecentEmojiCount)
        }
        val wasOnSymbols = keyboardLayer == "symbols"
        val wasShowingCandidateStrip = showCandidateStrip
        navigation.navigate(nextLayer, nextPanel, reset)
        if (restore != null) navigation.restoreFrom(restore)
        if (pressFx != null && candidatePanelExpanded) clearPressFx(keyRects.size)
        if (wasShowingCandidateStrip != showCandidateStrip) requestLayout()
        interactiveRectsDirty = true
        if (shiftState != KeyboardShiftState.ONCE) lastShiftTapTimeMs = 0L
        if (reset || wasOnSymbols != (keyboardLayer == "symbols")) toolbarScrollX = 0f
        if (reset) {
            selectionModeActive = false
        }
    }

    fun resetNavigation() {
        setKeyboardLayer(editorRequestedLayer ?: "letters", reset = true)
    }

    fun closeOverlayPanel(): Boolean {
        if (emojiSearchQuery != null) {
            listener?.onEmojiSearchRequested(false)
            return true
        }
        if (selectionModeActive) {
            listener?.onKeyCommand(KeyCommand(KeyCommandTypes.EDIT, "cancelSelection"))
            return true
        }
        if (!candidatePanelExpanded) return false
        closeCandidatePanel()
        return true
    }

    fun updateSelectionMode(active: Boolean) {
        if (selectionModeActive == active) return
        selectionModeActive = active
        rebuildInteractiveRects()
        invalidate()
    }

    fun onDirectTextCommitted() {
        navigation.layerAfterDirectCommit(config.symbolAutoReturn)?.let { setKeyboardLayer(it) }
    }

    fun updateUnifiedSearch(query: String?, searchEnglish: Boolean) {
        val modeChanged = (query != null) != (emojiSearchQuery != null)
        val queryChanged = query != emojiSearchQuery
        val langChanged = unifiedSearchEnglishMode != searchEnglish
        if (!modeChanged && !queryChanged && !langChanged) return
        if (query != null && emojiSearchQuery == null) {
            val savedNav = KeyboardNavigationState().also { it.restoreFrom(navigation) }
            searchOrigin = KeytaoSearchOrigin(
                navigation = savedNav,
                bodyScrollY = keyboardScrollY,
                tabScrollX = currentPageTabScrollX(),
            )
            navigate(layer = "letters", expanded = false, panel = null)
            resetKeyboardScroll()
            searchStripScrollX = 0f
            lastSearchAnnouncement = null
            ensureKeywordAssetsLoadedAsync()
        } else if (query == null && emojiSearchQuery != null) {
            val origin = searchOrigin
            searchOrigin = null
            searchStripScrollX = 0f
            lastSearchAnnouncement = null
            if (origin != null) {
                navigate(layer = origin.navigation.layer, expanded = false, panel = null, restore = origin.navigation)
                setCurrentPageTabScrollX(origin.tabScrollX)
                keyboardScrollY = origin.bodyScrollY.coerceAtLeast(0f)
                keyboardOverscrollY = 0f
            }
        }
        emojiSearchQuery = query
        unifiedSearchEnglishMode = if (query != null) searchEnglish else false
        if (queryChanged || modeChanged) {
            searchStripScrollX = 0f
        }
        if (query != null) {
            refreshUnifiedSearchResults()
        } else {
            searchEmojiResults = emptyList()
            searchSymbolResults = emptyList()
        }
        invalidateKeyboardLayoutCache()
        if (modeChanged || langChanged) {
            if (modeChanged) startContentTransition(ContentTransitionMode.PANEL)
            requestLayout()
        }
        invalidate()
    }

    private fun effectiveSearchQuery(): String {
        val base = emojiSearchQuery ?: return ""
        if (unifiedSearchEnglishMode) return base
        val composingPreview = state.candidatePanel.candidates.firstOrNull()?.text.orEmpty()
        return base + composingPreview
    }

    private fun refreshUnifiedSearchResults() {
        val query = emojiSearchQuery
        if (query == null) {
            searchEmojiResults = emptyList()
            searchSymbolResults = emptyList()
            return
        }
        val effective = effectiveSearchQuery()
        val emojiRecents = KeytaoRecentEntriesPolicy.visible(recentEmojis, emojiHistoryLearningAllowed, maxRecentEmojiCount)
        val symbolRecents = KeytaoRecentEntriesPolicy.visible(recentSymbols, emojiHistoryLearningAllowed, maxRecentEmojiCount)
        searchEmojiResults = KeytaoUnifiedSearch.rankPrepared(
            index = cachedEmojiSearchIndex ?: KeytaoPreparedSearchIndex.EMPTY,
            query = effective,
            recents = emojiRecents,
            limit = KeytaoUnifiedSearch.DEFAULT_RESULT_LIMIT,
        )
        searchSymbolResults = KeytaoUnifiedSearch.rankPrepared(
            index = currentSymbolSearchIndex(),
            query = effective,
            recents = symbolRecents,
            limit = KeytaoUnifiedSearch.DEFAULT_RESULT_LIMIT,
        )
        announceSearchResultsIfNeeded(effective)
    }

    private fun announceSearchResultsIfNeeded(effectiveQuery: String) {
        if (accessibilityManager?.isEnabled != true || emojiSearchQuery == null) return
        val total = searchEmojiResults.size + searchSymbolResults.size
        val message = when {
            effectiveQuery.isBlank() -> null
            total == 0 -> "没有找到"
            else -> "找到 $total 个结果"
        } ?: return
        if (message != lastSearchAnnouncement) {
            lastSearchAnnouncement = message
            announceForAccessibility(message)
        }
    }

    private fun ensureKeywordAssetsLoadedAsync() {
        val appContext = context.applicationContext
        val configSnapshot = config
        if (cachedEmojiSearchIndex != null && cachedSymbolKeywordMap != null && cachedSymbolSearchSignature == configSnapshot.keyboardId) {
            return
        }
        keywordExecutor.execute {
            if (cachedEmojiSearchIndex == null) {
                val emojiMap = runCatching {
                    appContext.assets.open("emoji-keywords-zh.json").bufferedReader().use {
                        KeytaoUnifiedSearch.parseKeywordJson(it.readText())
                    }
                }.getOrDefault(LinkedHashMap())
                cachedEmojiKeywordIndex = emojiMap
                cachedEmojiSearchIndex = KeytaoPreparedSearchIndex.build(
                    emojiMap.entries.map { (k, v) -> KeytaoSearchIndexEntry(k, v) },
                )
            }
            if (cachedSymbolKeywordMap == null) {
                val symbolMap = runCatching {
                    appContext.assets.open("symbol-keywords.json").bufferedReader().use {
                        KeytaoUnifiedSearch.parseKeywordJson(it.readText())
                    }
                }.getOrDefault(LinkedHashMap())
                cachedSymbolKeywordMap = symbolMap
            }
            val builtSymbolIndex = KeytaoPreparedSearchIndex.build(
                buildSymbolSearchEntriesForConfig(configSnapshot, cachedSymbolKeywordMap.orEmpty()),
            )
            post {
                cachedSymbolSearchSignature = configSnapshot.keyboardId
                cachedSymbolSearchIndex = builtSymbolIndex
                if (emojiSearchQuery != null) {
                    refreshUnifiedSearchResults()
                    invalidateKeyboardLayoutCache()
                    invalidate()
                }
            }
        }
    }

    private fun currentSymbolSearchIndex(): KeytaoPreparedSearchIndex {
        if (cachedSymbolSearchSignature == config.keyboardId && cachedSymbolSearchIndex.entries.isNotEmpty()) {
            return cachedSymbolSearchIndex
        }
        val keywordMap = cachedSymbolKeywordMap ?: return cachedSymbolSearchIndex
        return KeytaoPreparedSearchIndex.build(buildSymbolSearchEntriesForConfig(config, keywordMap)).also {
            cachedSymbolSearchSignature = config.keyboardId
            cachedSymbolSearchIndex = it
        }
    }

    private fun buildSymbolSearchEntriesForConfig(
        targetConfig: KeytaoAndroidImeConfig,
        keywordMap: Map<String, List<String>>,
    ): List<KeytaoSearchIndexEntry> {
        val tabs = ArrayList<Pair<String, List<String>>>()
        val visitedLayers = LinkedHashSet<String>()
        val symbolRootRows = targetConfig.rowsForLayer("symbols", false)
        val headerTabs = KeytaoPageLayout.extractPageTabs(symbolRootRows, isEmojiPage = false)
        if (headerTabs.isNotEmpty()) {
            for (tab in headerTabs) {
                if (!visitedLayers.add(tab.targetLayer)) continue
                val rows = targetConfig.rowsForLayer(tab.targetLayer, false)
                val entries = KeytaoPageLayout.extractTabEntries(rows).map(KeytaoPageLayout::entryText)
                tabs.add(tab.label to entries)
            }
        } else if (symbolRootRows.isNotEmpty()) {
            visitedLayers.add("symbols")
            tabs.add("符号" to KeytaoPageLayout.extractTabEntries(symbolRootRows).map(KeytaoPageLayout::entryText))
        }
        for ((layerId, layerRows) in targetConfig.customRows) {
            if (!KeytaoPageLayout.isSymbolFamilyLayer(layerId) || KeytaoPageLayout.isEmojiLayer(layerId)) continue
            if (!visitedLayers.add(layerId)) continue
            val entries = KeytaoPageLayout.extractTabEntries(layerRows).map(KeytaoPageLayout::entryText)
            tabs.add("" to entries)
        }
        return KeytaoUnifiedSearch.buildSymbolSearchEntries(tabs, keywordMap)
    }

    private fun currentPageTabScrollX(): Float = if (keyboardLayer.isEmojiLayer()) emojiTabScrollX else symbolTabScrollX

    private fun setCurrentPageTabScrollX(value: Float) {
        if (keyboardLayer.isEmojiLayer()) emojiTabScrollX = value else symbolTabScrollX = value
    }

    private fun ensureActivePageTabVisible() {
        val cache = keyboardLayoutCache ?: run {
            keyboardLayout()
            keyboardLayoutCache
        } ?: return
        val viewport = cache.pageTabsViewport ?: return
        val activeTab = cache.keys.firstOrNull {
            it.role == KeyVisualRole.TAB_ITEM && isActiveKey(actionForMode(it.spec))
        } ?: return
        val scrollX = currentPageTabScrollX()
        val tabLeftInContent = activeTab.rect.left - viewport.left + scrollX
        val tabRightInContent = activeTab.rect.right - viewport.left + scrollX
        val nextScroll = KeytaoPageLayout.scrollTabIntoView(
            currentScrollX = scrollX,
            tabLeftInContent = tabLeftInContent,
            tabRightInContent = tabRightInContent,
            viewportWidth = viewport.width(),
            contentWidth = cache.pageTabsContentWidth,
        )
        if (abs(nextScroll - scrollX) > 0.5f) {
            setCurrentPageTabScrollX(nextScroll)
            invalidateKeyboardLayoutCache()
        }
    }

    fun restoreNavigationFrom(previous: KeytaoKeyboardView) {
        val wasShowingCandidateStrip = showCandidateStrip
        navigation.restoreFrom(previous.navigation)
        emojiHistoryLearningAllowed = previous.emojiHistoryLearningAllowed
        textRecallAllowed = previous.textRecallAllowed
        visibleRecentEmojis = previous.visibleRecentEmojis
        recentEmojis = previous.recentEmojis
        visibleRecentSymbols = previous.visibleRecentSymbols
        recentSymbols = previous.recentSymbols
        emojiSearchQuery = previous.emojiSearchQuery
        unifiedSearchEnglishMode = previous.unifiedSearchEnglishMode
        if (wasShowingCandidateStrip != showCandidateStrip) requestLayout()
        searchEmojiResults = previous.searchEmojiResults
        searchSymbolResults = previous.searchSymbolResults
        searchOrigin = previous.searchOrigin
        searchMaxContentHeightDp = previous.searchMaxContentHeightDp
        emojiTabScrollX = previous.emojiTabScrollX
        symbolTabScrollX = previous.symbolTabScrollX
        keyboardScrollY = previous.keyboardScrollY
        selectionModeActive = previous.selectionModeActive
        toolbarScrollX = previous.toolbarScrollX
        expandedCandidates = previous.expandedCandidates
        expandedCandidateSource = previous.expandedCandidateSource
        rimeOptionsState = previous.rimeOptionsState
        currentRimeSchemaId = previous.currentRimeSchemaId
        englishSchemaId = previous.englishSchemaId
        editorForcesEnglish = previous.editorForcesEnglish
        clipboardItems = previous.clipboardItems
        clipboardClearConfirmationPending = previous.clipboardClearConfirmationPending
        clipboardOrigin = previous.clipboardOrigin
        settingsColorPickerOpen = previous.settingsColorPickerOpen
        colorPickerHsv = previous.colorPickerHsv
        colorPickerEntryAccent = previous.colorPickerEntryAccent
        invalidateKeyboardLayoutCache()
        invalidateExpandedCandidateItemsCache()
        if (functionPanelActive && functionPanelMode == FunctionPanelMode.CLIPBOARD) requestClipboardItemsAsync()
        else if (navigation.panel == KeyboardPanel.EXPANDED_CANDIDATES) requestExpandedCandidatesAsync()
        invalidate()
    }

    fun toggleShift() {
        val now = SystemClock.uptimeMillis()
        shiftState = when (shiftState) {
            KeyboardShiftState.OFF -> {
                lastShiftTapTimeMs = now
                KeyboardShiftState.ONCE
            }
            KeyboardShiftState.ONCE -> {
                val doubleTap = now - lastShiftTapTimeMs <= shiftDoubleTapTimeoutMs
                lastShiftTapTimeMs = 0L
                if (doubleTap) KeyboardShiftState.LOCKED else KeyboardShiftState.OFF
            }
            KeyboardShiftState.LOCKED -> {
                lastShiftTapTimeMs = 0L
                KeyboardShiftState.OFF
            }
        }
        invalidate()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val width = MeasureSpec.getSize(widthMeasureSpec)
        val contentHeight = when {
            showCandidateStrip -> 0f
            emojiSearchQuery != null -> config.emojiSearchHeightDp(searchMaxContentHeightDp)
            handwritingFullScreenMode && !candidatePanelExpanded -> handwritingFullScreenRowContentHeightDp(config)
            else -> config.effectiveKeyboardHeightDp
        }
        val desiredHeight = dp(contentHeight + config.candidateBarHeightDp + bottomInsetDp).toInt()
        val resolvedHeight = resolveSize(desiredHeight, heightMeasureSpec)
        setMeasuredDimension(width, resolvedHeight)
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        cancelAiWidthAnimator()
        updateBackgroundGradient()
        updateKeyboardTexture()
        updateBackgroundImage()
        updateKeyboardOutline()
        invalidateKeyboardLayoutCache()
        coerceCandidateScroll()
        coerceToolbarScroll()
        coerceExpandedCandidateScroll()
        rebuildInteractiveRects()
        if (oldw > 0 && oldh > 0 && (w != oldw || h != oldh)) {
            listener?.onKeyboardSizeChanged()
        }
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        super.onLayout(changed, left, top, right, bottom)
        val w = right - left
        val h = bottom - top
        val movedSameSize = lastLayoutWidth == w && lastLayoutHeight == h &&
            lastLayoutLeft != Int.MIN_VALUE && (left != lastLayoutLeft || top != lastLayoutTop)
        lastLayoutLeft = left
        lastLayoutTop = top
        lastLayoutWidth = w
        lastLayoutHeight = h
        if (movedSameSize) {
            listener?.onKeyboardPositionChanged()
        }
    }

    private fun updateKeyboardOutline() {
        val radius = dp(theme.panelCornerRadiusDp)
        keyboardOutline.rewind()
        keyboardOutline.addRoundRect(0f, 0f, width.toFloat(), height.toFloat(), radius, radius, Path.Direction.CW)
    }

    override fun onDraw(canvas: Canvas) {
        val started = drawDurations.start()
        try {
            super.onDraw(canvas)
            textPaint.typeface = theme.typeface
            drawBackground(canvas)
            val contentClip = canvas.save()
            if (keyboardLayoutMode != KeyboardLayoutMode.FULL) {
                canvas.clipPath(keyboardOutline)
            }
            val fx = pressFx?.takeUnless { candidatePanelExpanded || showCandidateStrip || functionPanelActive }
            if (fx != null) {
                fx.onDraw()
                val shakeX = fx.shakeX()
                if (shakeX != 0f) canvas.translate(shakeX, 0f)
            }
            drawCandidateBar(canvas)
            if (candidatePanelExpanded) {
                drawExpandedCandidatePanel(canvas)
            } else if (!showCandidateStrip) {
                drawKeyboard(canvas, fx)
                textPaint.typeface = theme.typeface
                drawKeyFeedbackOverlays(canvas)
            }
            textPaint.typeface = theme.typeface
            drawFloatingInteractionHints(canvas)
            fx?.drawPressFx(canvas, theme.typeface, iconPaint.typeface)
            canvas.restoreToCount(contentClip)
            refreshAccessibilityNodes()
            if (
                !emptyFrameRecoveryAttempted && width > 0 && height > 0 &&
                !candidatePanelExpanded && !showCandidateStrip && keyRects.isEmpty() && toolbarRects.isEmpty()
            ) {
                emptyFrameRecoveryAttempted = true
                val emptyLayer = keyboardLayer
                val emptyRows = activeRows().size
                val panelExpanded = candidatePanelExpanded
                val ready = schemaReady
                rebuildInteractiveRects()
                postInvalidateOnAnimation()
                // Runtime logging may cross JNI; only enqueue it while drawing.
                post {
                    KeytaoRuntimeLog.event("render", "empty_frame") {
                        put("layer", emptyLayer)
                        put("rows", emptyRows)
                        put("panel", panelExpanded)
                        put("schema_ready", ready)
                    }
                }
            }
        } finally {
            drawDurations.finish(started)
        }
    }

    fun flushRuntimeHistograms() {
        drawDurations.drain("render", "draw", frames = true)
        touchDownRebuildDurations.drain("render", "touch_down_rebuild")
    }

    private fun rebuildInteractiveRects() {
        if (width <= 0 || height <= 0) return
        textPaint.typeface = theme.typeface
        if (usesFullHeightSymbolKeyboard() && config.rowsForLayer(keyboardLayer).isEmpty()) {
            val emptyLayer = keyboardLayer
            navigate(layer = "letters")
            keyboardLayoutCache = null
            post {
                KeytaoRuntimeLog.event("error", "config_rows_empty") {
                    put("layer", emptyLayer)
                }
            }
        }
        keyRects = if (!candidatePanelExpanded && !showCandidateStrip) keyboardLayout() else emptyList()
        candidateRects = emptyList()
        expandedCandidateRects = emptyList()
        expandedCandidateDrawingRects = emptyMap()
        expandedChoiceGroupSurfaces = emptyList()
        expandedSegmentedOptionIndexes = emptySet()
        clipboardDeleteRects = emptyList()
        toolbarRects = emptyList()
        candidateExpandRect = null
        handwritingBackRect = null
        candidateViewport.setEmpty()
        aiChipRects = emptyList()
        aiContentWidth = 0f
        aiBaseCandidateContentWidth = 0f
        aiGeometry = aiRowModel.computeGeometry(0f, 0f, 0f, 0f, 0f, 0f)
        visibleCandidateGlobalIndexes = emptySet()
        toolbarLogoSize = 0f
        backspacePreviewRect = null
        backspacePreviewDismissRect = null
        statusMessageActionRect = null
        statusMessageDismissRect = null
        memoryReminderActionRect = null
        searchBackRect = null
        searchFieldRect = null
        searchClearRect = null
        searchLangRect = null
        if (emojiSearchQuery == null) {
            searchStripViewport.setEmpty()
            searchStripItems = emptyList()
            searchStripDividerX = null
            searchStripContentWidth = 0f
        }
        val barHeight = dp(config.candidateBarHeightDp)
        val gap = dp(panelGapDp)
        val leftPadding = gap * 1.5f
        val barEffectiveWidth = if (handwritingFullScreenMode) {
            val backSlotWidth = minOf(dp(44f), ((width - leftPadding * 2f) / 3f).coerceAtLeast(0f))
            val backLeft = (width - leftPadding - backSlotWidth).coerceAtLeast(leftPadding)
            handwritingBackRect = RectF(backLeft, 0f, width - leftPadding, barHeight)
            (backLeft + leftPadding).coerceAtLeast(leftPadding * 2f)
        } else {
            width.toFloat()
        }
        when (candidateBarContent()) {
            CandidateBarContent.UNIFIED_SEARCH -> {
                rebuildUnifiedSearchBarLayout(barHeight)
                rebuildSearchStripItems()
            }
            CandidateBarContent.CANDIDATE_MENU -> {
                resetCandidateScroll()
                rebuildCandidateMenuLayout(barHeight, leftPadding, barEffectiveWidth)
            }
            CandidateBarContent.STATUS_MESSAGE -> {
                resetCandidateScroll()
                if (visibleDeploymentHint == null && schemaReady && !statusMessage.isNullOrBlank()) {
                    val inset = barVerticalInset(barHeight)
                    val dismissHeight = (barHeight - 2f * inset).coerceAtLeast(0f)
                    val dismissWidth = dp(40f).coerceAtMost((barEffectiveWidth - leftPadding * 2f).coerceAtLeast(0f))
                    val dismissTop = inset
                    val dismissLeft = (barEffectiveWidth - leftPadding - dismissWidth).coerceAtLeast(leftPadding)
                    statusMessageDismissRect = RectF(
                        dismissLeft,
                        dismissTop,
                        dismissLeft + dismissWidth,
                        dismissTop + dismissHeight,
                    )
                    val actionLabel = statusMessageActionLabel
                    if (!actionLabel.isNullOrBlank()) {
                        textPaint.typeface = theme.typeface
                        fitTextSize(sp(labelSizeSp), dismissHeight)
                        val actionWidth = (kotlin.math.ceil(textPaint.measureText(actionLabel)) + dp(20f))
                            .coerceAtLeast(dp(44f))
                            .coerceAtMost((dismissLeft - gap - leftPadding).coerceAtLeast(0f))
                        if (actionWidth > dp(24f)) {
                            val actionRight = (dismissLeft - gap).coerceAtLeast(leftPadding)
                            statusMessageActionRect = RectF(
                                (actionRight - actionWidth).coerceAtLeast(leftPadding),
                                dismissTop,
                                actionRight,
                                dismissTop + dismissHeight,
                            )
                        }
                    }
                }
            }
            CandidateBarContent.FUNCTION_PANEL -> {
                resetCandidateScroll()
                toolbarRects = functionPanelToolbarLayout(barHeight, leftPadding)
            }
            CandidateBarContent.FULL_HEIGHT_SYMBOL_KEYBOARD -> {
                resetCandidateScroll()
            }
            CandidateBarContent.CANDIDATES -> {
                val hasHwCandidates = handwritingCandidates.isNotEmpty()
                val nav = if (hasHwCandidates) KeytaoPanelNavigation() else state.candidatePanel.navigation
                val layout = CandidateStripLayout(barEffectiveWidth, leftPadding, dp(48f), nav)
                fun slot(left: Float) = RectF(left, 0f, left + layout.buttonWidth, barHeight)
                candidateExpandRect = slot(layout.expandLeft).takeIf { hasHwCandidates || state.candidatePanel.candidates.isNotEmpty() }
                val viewportRight = if (candidateExpandRect != null) layout.viewportRight else (barEffectiveWidth - leftPadding).coerceAtLeast(layout.viewportLeft)
                candidateViewport.set(layout.viewportLeft, 0f, viewportRight, barHeight)
                val baseTrailing = layout.trailingSpace(gap)
                aiBaseTrailingSpace = baseTrailing
                val baseContentWidth = ensureInlineCandidateMeasurements(barHeight) + baseTrailing
                aiBaseCandidateContentWidth = baseContentWidth
                if (hasHwCandidates) {
                    aiChipRects = emptyList()
                    candidateRects = inlineCandidateLayout(barHeight, baseTrailing)
                    toolbarRects = emptyList()
                } else {
                    val handleW = dp(AiCandidateRowModel.MIN_HANDLE_WIDTH_DP)
                    val firstCandExtent = aiFirstCandidateExtentPx()
                    val answersNeededW = aiAnswersNeededWidthPx(barHeight, handleW)
                    aiRowModel.onLayoutMeasured(SystemClock.uptimeMillis(), candidateViewport.width(), baseContentWidth)
                    aiGeometry = aiRowModel.computeGeometry(
                        viewportLeft = candidateViewport.left,
                        viewportRight = candidateViewport.right,
                        candidatesContentWidth = baseContentWidth,
                        handleWidthPx = handleW,
                        closeWidthPx = dp(40f),
                        freeGapPx = dp(4f),
                        animatedOverlayWidthPx = aiAnimatedWidthPx,
                        firstCandidateExtentPx = firstCandExtent,
                        answersNeededWidthPx = answersNeededW,
                    )
                    candidateRects = inlineCandidateLayout(barHeight, baseTrailing + aiGeometry.extraCandidateTrailingSpace)
                    aiChipRects = buildAiChipRects(barHeight, aiGeometry)
                    toolbarRects = candidatePageToolbarRects(layout, barHeight, baseContentWidth)
                }
            }
            CandidateBarContent.POST_COMMIT_AI -> {
                resetCandidateScroll()
                val sideInset = leftPadding * 0.5f
                aiGeometry = aiRowModel.computeGeometry(
                    viewportLeft = sideInset,
                    viewportRight = (barEffectiveWidth - sideInset).coerceAtLeast(sideInset),
                    candidatesContentWidth = 0f,
                    handleWidthPx = dp(AiCandidateRowModel.MIN_HANDLE_WIDTH_DP),
                    closeWidthPx = dp(40f),
                    freeGapPx = 0f,
                )
                aiChipRects = buildAiChipRects(barHeight, aiGeometry)
            }
            CandidateBarContent.BACKSPACE_HINT -> {
                resetCandidateScroll()
                val previewGap = dp(panelGapDp).coerceAtLeast(
                    dp(KeytaoImeInteractionTuning.BACKSPACE_PREVIEW_MINIMUM_HORIZONTAL_INSET_DP),
                )
                val verticalInset = barVerticalInset(barHeight)
                if (!backspacePreviewPendingSelection) {
                    val dismissWidth = dp(40f)
                    val dismissLeft = (barEffectiveWidth - previewGap - dismissWidth).coerceAtLeast(previewGap)
                    val previewRight = (dismissLeft - gap).coerceAtLeast(previewGap)
                    backspacePreviewRect = RectF(previewGap, verticalInset, previewRight, barHeight - verticalInset)
                    backspacePreviewDismissRect = RectF(
                        dismissLeft,
                        verticalInset,
                        barEffectiveWidth - previewGap,
                        barHeight - verticalInset,
                    )
                } else {
                    backspacePreviewRect = RectF(previewGap, verticalInset, barEffectiveWidth - previewGap, barHeight - verticalInset)
                }
            }
            CandidateBarContent.CLIPBOARD_SUGGESTION -> {
                resetCandidateScroll()
                toolbarRects = clipboardSuggestionToolbarLayout(barHeight, leftPadding, barEffectiveWidth)
            }
            CandidateBarContent.MEMORY_REMINDER -> {
                resetCandidateScroll()
                memoryReminderActionRect = memoryReminderActionRectLayout(barHeight, leftPadding, barEffectiveWidth)
            }
            CandidateBarContent.TOOLBAR -> {
                resetCandidateScroll()
                toolbarRects = toolbarLayout(barHeight, leftPadding, barEffectiveWidth, omitLogo = handwritingFullScreenMode)
            }
        }
        if (!aiGeometry.visible) {
            aiRowModel.onRowHidden()
        }
        if (candidatePanelExpanded) {
            rebuildExpandedCandidateLayout()
        }
        syncHandwritingPadSurface()
        interactiveRectsDirty = false
        accessibilityTargetCache = null
        syncAiSparkleAnimator()
    }

    private fun candidateBarContent(): CandidateBarContent {
        val panelModel = state.candidatePanel
        val message = statusMessage?.takeIf(String::isNotBlank)
        return when {
            emojiSearchQuery != null -> CandidateBarContent.UNIFIED_SEARCH
            rimePanelOpen -> CandidateBarContent.FUNCTION_PANEL
            // The page draws its own tabs in the bar; a message would lie on top of them.
            !state.isPackageSwitcher && usesFullHeightSymbolKeyboard() -> CandidateBarContent.FULL_HEIGHT_SYMBOL_KEYBOARD
            visibleDeploymentHint != null -> CandidateBarContent.STATUS_MESSAGE
            candidateMenu != null -> CandidateBarContent.CANDIDATE_MENU
            handwritingCandidates.isNotEmpty() && !functionPanelActive -> CandidateBarContent.CANDIDATES
            message != null -> CandidateBarContent.STATUS_MESSAGE
            functionPanelActive -> CandidateBarContent.FUNCTION_PANEL
            panelModel.candidates.isNotEmpty() || aiRowModel.isTypingVisible() -> CandidateBarContent.CANDIDATES
            !backspacePreviewText.isNullOrEmpty() -> CandidateBarContent.BACKSPACE_HINT
            shouldShowClipboardSuggestionBar(
                hasCandidates = false,
                hasComposition = hasActiveComposition(),
                hasBackspacePreview = false,
                expanded = candidatePanelExpanded,
                hasSuggestions = recentClipboardSuggestions.isNotEmpty(),
            ) -> CandidateBarContent.CLIPBOARD_SUGGESTION
            !isEnglishMode && aiRowModel.isPostCommitVisible() -> CandidateBarContent.POST_COMMIT_AI
            memoryReminderStep != null &&
                voiceState == KeytaoVoiceInput.State.IDLE &&
                !candidatePanelExpanded &&
                !hasActiveComposition() -> CandidateBarContent.MEMORY_REMINDER
            else -> CandidateBarContent.TOOLBAR
        }
    }

    private fun isSearchComposingChinese(): Boolean {
        return emojiSearchQuery != null &&
            !unifiedSearchEnglishMode &&
            (state.preedit.isNotEmpty() || state.candidatePanel.candidates.isNotEmpty())
    }

    private fun rebuildUnifiedSearchBarLayout(barHeight: Float) {
        val inset = barVerticalInset(barHeight)
        val controlHeight = (barHeight - 2f * inset).coerceAtLeast(dp(KeytaoPageLayout.MIN_HEADER_HEIGHT_DP))
        val top = inset
        val outer = keyboardOuterInset()
        val backWidth = controlHeight
        val langWidth = dp(46f)
        searchBackRect = RectF(outer, top, outer + backWidth, top + controlHeight)
        searchLangRect = RectF(width - outer - langWidth, top, width - outer, top + controlHeight)
        val midLeft = outer + backWidth + dp(KeytaoPageLayout.HEADER_SIDE_GAP_DP)
        val midRight = (width - outer - langWidth - dp(6f)).coerceAtLeast(midLeft + dp(24f))
        val fieldRect = RectF(midLeft, top, midRight, top + controlHeight)
        searchFieldRect = fieldRect
        if (isSearchComposingChinese()) {
            searchClearRect = null
            candidateViewport.set(fieldRect)
            candidateViewportWidth = fieldRect.width()
            val preeditText = emojiSearchQuery.orEmpty() + state.preedit
            textPaint.typeface = theme.typeface
            fitTextSize(sp(13f), controlHeight)
            val preeditWidth = if (preeditText.isNotEmpty()) {
                dp(2f) + textPaint.measureText(preeditText) + dp(6f)
            } else {
                0f
            }
            val items = state.candidatePanel.candidates
            val pillGap = dp(2f)
            textPaint.typeface = Typeface.create(theme.typeface, Typeface.BOLD)
            fitTextSize(sp(18f), controlHeight)
            val pillWidths = items.map { cand ->
                (textPaint.measureText(cand.text) + dp(24f)).coerceAtLeast(dp(34f))
            }
            textPaint.typeface = theme.typeface
            candidateContentWidth = preeditWidth + pillWidths.sum() + pillGap * (pillWidths.size - 1).coerceAtLeast(0)
            coerceCandidateScroll()
            var contentX = fieldRect.left + preeditWidth - candidateScrollX
            candidateRects = items.mapIndexedNotNull { index, cand ->
                val pillW = pillWidths[index]
                val drawingRect = RectF(contentX, top, contentX + pillW, top + controlHeight)
                contentX = drawingRect.right + pillGap
                val hitRect = RectF(
                    max(drawingRect.left, fieldRect.left),
                    drawingRect.top,
                    min(drawingRect.right, fieldRect.right),
                    drawingRect.bottom,
                )
                if (hitRect.right <= hitRect.left) return@mapIndexedNotNull null
                CandidateRect(
                    index = cand.index,
                    rect = hitRect,
                    global = false,
                    label = cand.text,
                    pageIndex = index,
                    drawingRect = drawingRect,
                    selected = index == 0,
                )
            }
        } else {
            resetCandidateScroll()
            val hasQuery = !emojiSearchQuery.isNullOrEmpty()
            searchClearRect = if (hasQuery) {
                val clearWidth = min(controlHeight, dp(34f))
                RectF(fieldRect.right - clearWidth, fieldRect.top, fieldRect.right, fieldRect.bottom)
            } else {
                null
            }
        }
    }

    private fun rebuildSearchStripItems() {
        val stripLayout = keyboardLayoutCache?.searchStripLayout ?: run {
            keyboardLayout()
            keyboardLayoutCache?.searchStripLayout
        } ?: return
        val outer = keyboardOuterInset()
        val viewport = RectF(outer, stripLayout.stripTop, (width - outer).coerceAtLeast(outer + 1f), stripLayout.stripBottom)
        searchStripViewport.set(viewport)
        val density = resources.displayMetrics.density
        val columns = KeytaoPageLayout.gridColumns(viewport.width(), wide = false, density = density)
        val baseCellWidth = viewport.width() / columns
        val hasBoth = searchEmojiResults.isNotEmpty() && searchSymbolResults.isNotEmpty()
        val dividerSlotWidth = dp(13f)

        val rawItems = ArrayList<Triple<String, Boolean, Float>>(searchEmojiResults.size + searchSymbolResults.size)
        for (emoji in searchEmojiResults) {
            rawItems.add(Triple(emoji, true, baseCellWidth))
        }
        var totalWidth = searchEmojiResults.size * baseCellWidth
        val dividerContentX = if (hasBoth) {
            val x = totalWidth + dividerSlotWidth * 0.5f
            totalWidth += dividerSlotWidth
            x
        } else {
            null
        }
        textPaint.typeface = theme.typeface
        fitTextSize(sp(14f), viewport.height())
        for (symbol in searchSymbolResults) {
            val wide = KeytaoPageLayout.isLongEntry(symbol, isEmojiPage = false)
            val w = if (wide) {
                min(viewport.width() * 0.45f, max(baseCellWidth, textPaint.measureText(symbol) + dp(16f)))
            } else {
                baseCellWidth
            }
            rawItems.add(Triple(symbol, false, w))
            totalWidth += w
        }
        searchStripContentWidth = totalWidth
        val maxScroll = (searchStripContentWidth - viewport.width()).coerceAtLeast(0f)
        searchStripScrollX = searchStripScrollX.coerceIn(0f, maxScroll)

        searchStripDividerX = dividerContentX?.let { viewport.left + it - searchStripScrollX }
        var x = viewport.left - searchStripScrollX
        val nextItems = ArrayList<SearchStripItem>(rawItems.size)
        var insertedDivider = false
        for ((text, isEmoji, cellW) in rawItems) {
            if (!isEmoji && hasBoth && !insertedDivider) {
                x += dividerSlotWidth
                insertedDivider = true
            }
            val drawingRect = RectF(x, viewport.top, x + cellW, viewport.bottom)
            x = drawingRect.right
            val hitRect = RectF(
                max(drawingRect.left, viewport.left),
                drawingRect.top,
                min(drawingRect.right, viewport.right),
                drawingRect.bottom,
            )
            if (hitRect.right <= hitRect.left) continue
            val isWide = !isEmoji && KeytaoPageLayout.isLongEntry(text, isEmojiPage = false)
            nextItems.add(SearchStripItem(text = text, isEmoji = isEmoji, isWide = isWide, rect = hitRect, drawingRect = drawingRect))
        }
        searchStripItems = nextItems
    }

    private fun barVerticalInset(barHeight: Float): Float {
        if (!showCandidateStrip && !candidatePanelExpanded && !usesFullHeightSymbolKeyboard()) {
            keyboardLayoutCache?.let { return it.barInset }
        }
        return KeytaoRowLayout.barInset(
            barHeight = barHeight,
            verticalGap = keyboardVerticalGap(),
            minInset = dp(KeytaoRowLayout.MIN_BAR_INSET_DP),
            minControlHeight = dp(KeytaoRowLayout.MIN_BAR_CONTROL_HEIGHT_DP),
            keyInsetY = dp(theme.keyInsetYDp),
        )
    }

    private fun barControlHeight(barHeight: Float): Float =
        (barHeight - 2f * barVerticalInset(barHeight)).coerceAtLeast(0f)

    private fun candidateControlSurface(hitRect: RectF): RectF {
        val controlHeight = barControlHeight(hitRect.height())
        val controlWidth = minOf(controlHeight, hitRect.width() * 0.9f)
        val halfWidth = controlWidth / 2f
        val halfHeight = controlHeight / 2f
        return RectF(
            hitRect.centerX() - halfWidth,
            hitRect.centerY() - halfHeight,
            hitRect.centerX() + halfWidth,
            hitRect.centerY() + halfHeight,
        )
    }

    private fun invalidateCandidateRowMeasureCaches() {
        candidateWidthCache.clear()
        cachedCandidateWidthMeasureKey = null
        cachedInlineCandSignature = null
        cachedInlineCandItems = null
        cachedInlineCandMeasureKey = null
        cachedAiMeasureSuggestions = null
        cachedAiMeasureKey = null
    }

    private fun candidateRowMeasureKey(
        barHeight: Float,
        candidateFontScale: Float = config.candidateFontScale,
        scaledDensity: Float = resources.displayMetrics.scaledDensity,
        density: Float = resources.displayMetrics.density,
    ): CandidateRowMeasureKey = CandidateRowMeasureKey(
        density = density,
        scaledDensity = scaledDensity,
        configCandidateFontScale = candidateFontScale,
        barHeightPx = barHeight,
        controlHeightPx = barControlHeight(barHeight),
        typefaceIdentity = System.identityHashCode(theme.typeface),
        themeCandidateFontScale = theme.candidateFontScale,
        candidateLabelFontSize = theme.candidateLabelFontSize,
        candidateCommentFontSize = theme.candidateCommentFontSize,
        showComment = theme.showComment,
        commentBelow = theme.commentBelow,
        candidatePaddingXDp = theme.candidatePaddingXDp,
        candidateInlineGapDp = theme.candidateInlineGapDp,
        candidateLabelFormat = theme.candidateLabel("1."),
    )

    private fun ensureInlineCandidateMeasurements(barHeight: Float): Float {
        val measureKey = candidateRowMeasureKey(
            barHeight = barHeight,
            candidateFontScale = config.candidateFontScale,
            scaledDensity = resources.displayMetrics.scaledDensity,
            density = resources.displayMetrics.density,
        )
        if (cachedInlineCandSignature == effectiveInlineCandidateSignature() &&
            cachedInlineCandMeasureKey == measureKey &&
            cachedInlineCandItems != null
        ) {
            return cachedInlineCandBaseWidthNoTrailing
        }
        val gap = dp(panelGapDp)
        val items = inlineCandidateItems()
        val stacked = items.any { belowComment(it) != null }
        val widths = if (cachedInlineCandWidths.size == items.size) {
            cachedInlineCandWidths
        } else {
            FloatArray(items.size)
        }
        var sum = 0f
        for (i in items.indices) {
            val w = candidateWidth(items[i], stacked, measureKey)
            widths[i] = w
            sum += w
        }
        val total = if (items.isEmpty()) 0f else sum + gap * (items.size - 1).coerceAtLeast(0)
        cachedInlineCandItems = items
        cachedInlineCandSignature = effectiveInlineCandidateSignature()
        cachedInlineCandMeasureKey = measureKey
        cachedInlineCandStacked = stacked
        cachedInlineCandWidths = widths
        cachedInlineCandBaseWidthNoTrailing = total
        return total
    }

    private fun inlineCandidateLayout(barHeight: Float, trailingSpace: Float): List<CandidateRect> {
        val gap = dp(panelGapDp)
        candidateViewportWidth = candidateViewport.width()
        val baseNoTrailing = ensureInlineCandidateMeasurements(barHeight)
        val items = cachedInlineCandItems.orEmpty()
        val stacked = cachedInlineCandStacked
        val itemWidths = cachedInlineCandWidths
        candidateContentWidth = baseNoTrailing + trailingSpace
        coerceCandidateScroll()
        val candidateHeight = inlineCandidateHeight(barHeight, stacked)
        val candidateTop = (barHeight - candidateHeight) / 2f
        val nextVisibleGlobalIndexes = mutableSetOf<Int>()
        inlineActiveCandidateRects.clear()
        var contentX = candidateViewport.left - candidateScrollX
        var activeIdx = 0
        for (i in items.indices) {
            val item = items[i]
            val requestedWidth = itemWidths[i]
            val drawLeft = contentX
            val drawRight = contentX + requestedWidth
            contentX = drawRight + gap
            val hitLeft = max(drawLeft, candidateViewport.left)
            val hitRight = min(drawRight, candidateViewport.right)
            if (hitRight <= hitLeft) continue
            val globalIndex = panelCandidateGlobalIndex(item.index)
            nextVisibleGlobalIndexes.add(globalIndex)
            val pooled = if (activeIdx < inlineCandidateRectPool.size) {
                inlineCandidateRectPool[activeIdx]
            } else {
                CandidateRect(
                    index = globalIndex,
                    rect = RectF(),
                    global = true,
                    label = item.text,
                    pageIndex = item.index,
                    comment = item.comment,
                    command = item.command,
                    drawingRect = RectF(),
                ).also { inlineCandidateRectPool.add(it) }
            }
            val entry = if (pooled.index == globalIndex && pooled.label == item.text && pooled.pageIndex == item.index && pooled.comment == item.comment && pooled.command == item.command) {
                pooled.rect.set(hitLeft, candidateTop, hitRight, candidateTop + candidateHeight)
                pooled.drawingRect.set(drawLeft, candidateTop, drawRight, candidateTop + candidateHeight)
                pooled
            } else {
                CandidateRect(
                    index = globalIndex,
                    rect = RectF(hitLeft, candidateTop, hitRight, candidateTop + candidateHeight),
                    global = true,
                    label = item.text,
                    pageIndex = item.index,
                    comment = item.comment,
                    command = item.command,
                    drawingRect = RectF(drawLeft, candidateTop, drawRight, candidateTop + candidateHeight),
                ).also { inlineCandidateRectPool[activeIdx] = it }
            }
            inlineActiveCandidateRects.add(entry)
            activeIdx++
        }
        visibleCandidateGlobalIndexes = nextVisibleGlobalIndexes
        return inlineActiveCandidateRects
    }

    private fun candidatePageToolbarRects(
        layout: CandidateStripLayout,
        barHeight: Float,
        baseContentWidth: Float,
    ): List<ToolbarRect> {
        fun pageButton(left: Float, previous: Boolean): ToolbarRect {
            val slot = RectF(left, 0f, left + layout.buttonWidth, barHeight)
            val hitRect = RectF(slot)
            if (!previous) hitRect.intersect(candidateViewport)
            return ToolbarRect(
                label = if (previous) "上一页" else "下一页",
                command = KeyCommand(if (previous) KeyCommandTypes.PREVIOUS_PAGE else KeyCommandTypes.NEXT_PAGE),
                rect = hitRect,
                drawingRect = candidateControlSurface(slot),
                icon = if (previous) ToolbarIcon.BACK else ToolbarIcon.FORWARD,
            )
        }
        return listOfNotNull(
            layout.previousLeft?.let { pageButton(it, previous = true) },
            layout.nextLeft(baseContentWidth, candidateScrollX)?.let { pageButton(it, previous = false) },
        )
    }

    /** Zero-allocation in-place refresh for candidate horizontal scroll frames. */
    private fun refreshCandidateScrollFrame() {
        val barHeight = dp(config.candidateBarHeightDp)
        val gap = dp(panelGapDp)
        val items = cachedInlineCandItems ?: return
        val itemWidths = cachedInlineCandWidths
        if (itemWidths.size < items.size) return
        candidateViewportWidth = candidateViewport.width()
        candidateContentWidth = cachedInlineCandBaseWidthNoTrailing + aiBaseTrailingSpace + aiGeometry.extraCandidateTrailingSpace
        coerceCandidateScroll()
        val candidateHeight = inlineCandidateHeight(barHeight, cachedInlineCandStacked)
        val candidateTop = (barHeight - candidateHeight) / 2f
        val drawBottom = candidateTop + candidateHeight
        inlineActiveCandidateRects.clear()
        inlineVisibleGlobalIndexes.clear()
        var contentX = candidateViewport.left - candidateScrollX
        var activeIdx = 0
        for (i in items.indices) {
            val item = items[i]
            val requestedWidth = itemWidths[i]
            val drawLeft = contentX
            val drawRight = contentX + requestedWidth
            contentX = drawRight + gap
            val hitLeft = max(drawLeft, candidateViewport.left)
            val hitRight = min(drawRight, candidateViewport.right)
            if (hitRight <= hitLeft) continue
            val globalIndex = panelCandidateGlobalIndex(item.index)
            inlineVisibleGlobalIndexes.add(globalIndex)
            if (activeIdx < inlineCandidateRectPool.size) {
                val pooled = inlineCandidateRectPool[activeIdx]
                if (pooled.index == globalIndex &&
                    pooled.pageIndex == item.index &&
                    pooled.label == item.text &&
                    pooled.comment == item.comment &&
                    pooled.command == item.command
                ) {
                    pooled.rect.set(hitLeft, candidateTop, hitRight, drawBottom)
                    pooled.drawingRect.set(drawLeft, candidateTop, drawRight, drawBottom)
                    inlineActiveCandidateRects.add(pooled)
                    activeIdx++
                    continue
                }
            }
            val entry = CandidateRect(
                index = globalIndex,
                rect = RectF(hitLeft, candidateTop, hitRight, drawBottom),
                global = true,
                label = item.text,
                pageIndex = item.index,
                comment = item.comment,
                command = item.command,
                drawingRect = RectF(drawLeft, candidateTop, drawRight, drawBottom),
            )
            if (activeIdx < inlineCandidateRectPool.size) {
                inlineCandidateRectPool[activeIdx] = entry
            } else {
                inlineCandidateRectPool.add(entry)
            }
            inlineActiveCandidateRects.add(entry)
            activeIdx++
        }
        visibleCandidateGlobalIndexes = inlineVisibleGlobalIndexes
        candidateRects = inlineActiveCandidateRects
        if (state.candidatePanel.navigation.canGoNext ||
            toolbarRects.any { it.command.type == KeyCommandTypes.NEXT_PAGE }
        ) {
            val barEffectiveWidth = handwritingBackRect?.let { it.left + gap * 1.5f } ?: width.toFloat()
            val layout = CandidateStripLayout(barEffectiveWidth, gap * 1.5f, dp(48f), state.candidatePanel.navigation)
            toolbarRects = candidatePageToolbarRects(layout, barHeight, aiBaseCandidateContentWidth)
        }
        accessibilityTargetCache = null
    }

    private fun aiFirstCandidateExtentPx(): Float {
        if (cachedInlineCandItems.isNullOrEmpty() || cachedInlineCandWidths.isEmpty()) return 0f
        return cachedInlineCandWidths[0] + dp(panelGapDp)
    }

    private fun aiAnswersNeededWidthPx(barHeight: Float, handleWidthPx: Float): Float {
        val suggestions = aiRowModel.suggestions
        if (suggestions.isEmpty()) return 0f
        ensureAiChipMeasurements(suggestions, barHeight)
        return handleWidthPx + cachedAiMeasureContentWidth
    }

    /** Zero-allocation in-place refresh for AI handle drag and width-animation frames. */
    private fun refreshAiOverlayGeometryFrame() {
        val barHeight = dp(config.candidateBarHeightDp)
        val handleW = dp(AiCandidateRowModel.MIN_HANDLE_WIDTH_DP)
        val answersNeededW = aiAnswersNeededWidthPx(barHeight, handleW)
        aiRowModel.computeGeometryInto(
            out = aiGeometry,
            viewportLeft = candidateViewport.left,
            viewportRight = candidateViewport.right,
            candidatesContentWidth = aiBaseCandidateContentWidth,
            handleWidthPx = handleW,
            closeWidthPx = dp(40f),
            freeGapPx = dp(4f),
            animatedOverlayWidthPx = aiAnimatedWidthPx,
            firstCandidateExtentPx = aiFirstCandidateExtentPx(),
            answersNeededWidthPx = answersNeededW,
        )
        refreshCandidateScrollFrame()
        aiChipRects = buildAiChipRects(barHeight, aiGeometry, chipsMeasured = true)
        accessibilityTargetCache = null
    }

    /** Zero-allocation in-place refresh for AI area swipe frames (candidates do not move). */
    private fun refreshAiAreaDragFrame(
        barHeight: Float,
        handleW: Float,
        firstCandidateExtentPx: Float,
        answersNeededWidthPx: Float,
    ) {
        aiRowModel.computeGeometryInto(
            out = aiGeometry,
            viewportLeft = candidateViewport.left,
            viewportRight = candidateViewport.right,
            candidatesContentWidth = aiBaseCandidateContentWidth,
            handleWidthPx = handleW,
            closeWidthPx = dp(40f),
            freeGapPx = dp(4f),
            animatedOverlayWidthPx = null,
            firstCandidateExtentPx = firstCandidateExtentPx,
            answersNeededWidthPx = answersNeededWidthPx,
        )
        aiChipRects = buildAiChipRects(barHeight, aiGeometry, chipsMeasured = true)
        accessibilityTargetCache = null
    }

    /** Zero-allocation in-place refresh for AI chip horizontal scroll frames. */
    private fun refreshAiChipScrollFrame() {
        val barHeight = dp(config.candidateBarHeightDp)
        aiChipRects = buildAiChipRects(barHeight, aiGeometry)
        accessibilityTargetCache = null
    }

    // The keyboard is one self-drawn View, so a screen reader can only reach the
    // keys through virtual nodes; they are backed by the very rectangles
    // onTouchEvent hit-tests, and activating one runs the same command path.

    private data class AccessibilityCustomAction(
        val id: Int,
        val label: String,
        val perform: () -> Unit,
    )

    private data class AccessibilityTarget(
        val id: Int,
        val label: String,
        val rect: RectF,
        val selected: Boolean = false,
        val checked: Boolean? = null,
        val hint: String? = null,
        val className: String = Button::class.java.name,
        val scroll: ((Boolean) -> Boolean)? = null,
        val customActions: List<AccessibilityCustomAction> = emptyList(),
        val touchRect: RectF = rect,
        val zOrder: Int = 0,
        val clickable: Boolean = true,
        val activate: () -> Unit,
    )

    private val accessibilityHelper = KeyboardAccessibilityHelper()
    private val accessibilityManager: AccessibilityManager? = runCatching {
        context.getSystemService(Context.ACCESSIBILITY_SERVICE) as? AccessibilityManager
    }.getOrNull()
    private var accessibilityNodeSignature: String? = null
    private var accessibilityTargetCache: Map<Int, AccessibilityTarget>? = null

    init {
        ViewCompat.setAccessibilityDelegate(this, accessibilityHelper)
        contentDescription = context.getString(R.string.keytao_keyboard_description)
    }

    override fun dispatchHoverEvent(event: MotionEvent): Boolean {
        return accessibilityHelper.dispatchHoverEvent(event) || super.dispatchHoverEvent(event)
    }

    private fun refreshAccessibilityNodes() {
        if (accessibilityManager?.isEnabled != true) return
        val signature = buildString {
            append(config.keyboardId).append('|')
            append(config.keyboardVariant).append('|')
            append(keyboardLayer).append('|')
            append(shiftState).append('|')
            append(isTemporaryEnglishActive()).append('|')
            append(isEnglishMode).append('|')
            append(selectionModeActive).append('|')
            append(navigation.panel).append('|')
            append(enterLabelOverride).append('|')
            append(hasActiveComposition()).append('|')
            append(voiceRecognitionAvailable).append('|')
            append(voicePrivacyAllowed).append('|')
            append(voicePermanentlyDenied).append('|')
            append(voiceState).append('|')
            append(candidateMenu?.text).append('|')
            append(candidateMenu?.actions).append('|')
            append(width).append('x').append(height).append('|')
            append(config.keyboardHeightScale).append('|')
            append(keyRects.size).append('|')
            append(stackOffsets).append('|')
            append(candidateRects.size).append('|')
            append(aiGeometry.mode).append('|')
            append(aiGeometry.width.roundToInt()).append('|')
            append(aiChipRects.size).append('|')
            append(aiRowModel.aiScrollX.roundToInt()).append('|')
            append(statusMessageActionLabel).append('|')
            append(statusMessageActionRect != null).append('|')
            append(expandedCandidateRects.size).append('|')
            append(clipboardDeleteRects.size).append('|')
            append(toolbarRects.size).append('|')
            if (emojiSearchQuery != null) {
                append(emojiSearchQuery).append('|')
                append(unifiedSearchEnglishMode).append('|')
                append(state.preedit).append('|')
                append(searchEmojiResults.size).append(',').append(searchSymbolResults.size).append('|')
                append(searchStripScrollX.roundToInt()).append('|')
            }
            append(candidateScrollX.roundToInt()).append('|')
            append(clipboardSuggestionScrollX.roundToInt()).append('|')
            recentClipboardSuggestions.forEach { append(it.id).append(',') }
            append('|')
            append(
                KeytaoRimeSwitchPanel.expandedPanelAccessibilitySignature(
                    expandedScrollY = expandedCandidateScrollY.roundToInt(),
                    items = expandedCandidateRects.map { it.label to (it.checked ?: it.selected) },
                    rimeSchemaId = rimeOptionsState.currentSchema?.id,
                    rimeOptions = rimeOptionsState.options,
                ),
            ).append('|')
            toolbarRects.forEach { append(if (it.selected) '1' else '0') }
            append('|')
            append(clipboardClearConfirmationPending).append('|')
            append(candidateExpandRect != null).append('|')
            append(candidateSignature).append('|')
            append(activeHandwritingPadIndex).append('|')
            append(handwritingUiState.modelState).append(':')
            append((handwritingUiState.progress * 100f).roundToInt()).append(':')
            append(handwritingUiState.retryLabel).append('|')
            append(handwritingCandidateSignature())
        }
        if (signature == accessibilityNodeSignature) return
        accessibilityNodeSignature = signature
        accessibilityTargetCache = null
        accessibilityHelper.invalidateRoot()
    }

    private fun accessibilityTargets(): Map<Int, AccessibilityTarget> =
        accessibilityTargetCache ?: buildAccessibilityTargets().associateBy(AccessibilityTarget::id).also {
            accessibilityTargetCache = it
        }

    private fun buildAccessibilityTargets(): List<AccessibilityTarget> {
        if (voiceState != KeytaoVoiceInput.State.IDLE) {
            return emptyList()
        }
        candidateMenu?.let { menu ->
            return candidateMenuActionRects.mapIndexed { index, button ->
                AccessibilityTarget(
                    accessibilityCandidateMenuBase + index,
                    if (button.action == "close") "${menu.text}，关闭候选操作" else candidateMenuActionLabel(button.action),
                    button.rect,
                ) { activateCandidateMenuAction(button.action) }
            }
        }
        val targets = mutableListOf<AccessibilityTarget>()
        if (emojiSearchQuery != null) {
            searchBackRect?.let { rect ->
                targets.add(
                    AccessibilityTarget(accessibilitySearchBackNodeId, "返回", rect) {
                        listener?.onEmojiSearchRequested(false)
                    },
                )
            }
            if (!isSearchComposingChinese()) {
                searchFieldRect?.let { rect ->
                    val query = emojiSearchQuery.orEmpty()
                    val fieldLabel = if (query.isEmpty()) "搜索表情和符号" else "搜索表情和符号：$query"
                    targets.add(
                        AccessibilityTarget(
                            accessibilitySearchFieldNodeId,
                            fieldLabel,
                            rect,
                            className = android.widget.EditText::class.java.name,
                        ) {},
                    )
                }
                searchClearRect?.let { rect ->
                    targets.add(
                        AccessibilityTarget(accessibilitySearchClearNodeId, "清除搜索", rect) {
                            listener?.onUnifiedSearchClearQuery()
                        },
                    )
                }
            }
            searchLangRect?.let { rect ->
                targets.add(
                    AccessibilityTarget(
                        accessibilitySearchLangNodeId,
                        languageModeAccessibilityLabel(unifiedSearchEnglishMode),
                        rect,
                        hint = languageModeAccessibilityHint(unifiedSearchEnglishMode),
                    ) {
                        listener?.onUnifiedSearchToggleLanguage()
                    },
                )
            }
            searchStripItems.forEachIndexed { index, item ->
                val map = if (item.isEmoji) cachedEmojiKeywordIndex.orEmpty() else cachedSymbolKeywordMap.orEmpty()
                targets.add(
                    AccessibilityTarget(
                        accessibilitySearchResultNodeBase + index,
                        KeytaoUnifiedSearch.characterAccessibilityName(item.text, map),
                        item.rect,
                    ) { activateSearchStripItem(item) },
                )
            }
        }
        candidateExpandRect?.let { rect ->
            targets.add(
                AccessibilityTarget(accessibilityExpandNodeId, if (candidatePanelExpanded) "收起候选" else "展开候选", rect) { toggleCandidatePanel() }
            )
        }
        handwritingBackRect?.let { rect ->
            targets.add(
                AccessibilityTarget(
                    id = accessibilityHandwritingBackNodeId,
                    label = "回到键盘区",
                    rect = rect,
                    zOrder = 1,
                ) {
                    performConfiguredSelectionFeedback(playSound = false)
                    listener?.onHandwritingFullScreenBackTapped()
                }
            )
        }
        toolbarRects.forEachIndexed { index, toolbar ->
            val targetRect = if (toolbar.suggestionChip != null) {
                val clipped = clipRectToViewport(
                    left = toolbar.rect.left,
                    top = toolbar.rect.top,
                    right = toolbar.rect.right,
                    bottom = toolbar.rect.bottom,
                    viewportLeft = clipboardSuggestionViewport.left,
                    viewportTop = clipboardSuggestionViewport.top,
                    viewportRight = clipboardSuggestionViewport.right,
                    viewportBottom = clipboardSuggestionViewport.bottom,
                ) ?: return@forEachIndexed
                RectF(clipped.left, clipped.top, clipped.right, clipped.bottom)
            } else {
                toolbar.rect
            }
            val nodeId = if (candidateBarContent() == CandidateBarContent.CANDIDATES && toolbar.isPageButton) {
                if (toolbar.command.type == KeyCommandTypes.NEXT_PAGE) accessibilityNextPageNodeId else accessibilityPreviousPageNodeId
            } else {
                accessibilityToolbarNodeBase + index
            }
            targets.add(
                AccessibilityTarget(
                    nodeId,
                    toolbar.accessibilityLabel?.takeIf(String::isNotBlank)
                        ?: toolbar.label.ifBlank { toolbar.secondaryLabel.orEmpty() }.ifBlank { "工具栏按钮" },
                    targetRect,
                    selected = toolbar.selected,
                    hint = toolbar.accessibilityHint,
                ) { handleToolbarCommand(toolbar.command) }
            )
        }
        if (candidateBarContent() == CandidateBarContent.STATUS_MESSAGE) {
            statusMessageActionRect?.let { rect ->
                val actionLabel = statusMessageActionLabel?.takeIf(String::isNotBlank)
                if (actionLabel != null) {
                    targets.add(
                        AccessibilityTarget(
                            accessibilityStatusActionNodeId,
                            actionLabel,
                            rect,
                            zOrder = 1,
                        ) {
                            val cb = statusMessageActionCallback
                            dismissStatusMessage()
                            cb?.invoke()
                        }
                    )
                }
            }
            statusMessageDismissRect?.let { rect ->
                targets.add(
                    AccessibilityTarget(
                        accessibilityStatusDismissNodeId,
                        "关闭提示",
                        rect,
                        zOrder = 1,
                    ) { dismissStatusMessage() }
                )
            }
        }
        if (candidateBarContent() == CandidateBarContent.MEMORY_REMINDER) {
            val step = memoryReminderStep
            val actionRect = memoryReminderActionRect
            if (step != null && actionRect != null) {
                val barHeight = dp(config.candidateBarHeightDp)
                val textRect = RectF(0f, 0f, actionRect.left, barHeight)
                if (textRect.width() > 0f) {
                    targets.add(
                        AccessibilityTarget(
                            accessibilityMemoryReminderTextNodeId,
                            KeytaoMemoryReminder.message(step),
                            textRect,
                            clickable = false,
                            zOrder = 1,
                        ) {}
                    )
                }
                targets.add(
                    AccessibilityTarget(
                        accessibilityMemoryReminderActionNodeId,
                        KeytaoMemoryReminder.ACTION_LABEL,
                        actionRect,
                        zOrder = 1,
                    ) { listener?.onMemoryReminderLoginTapped() }
                )
            }
        }
        val clipCandidateTouchForAi = aiRowModel.clipsCandidateAccessibilityTouch(aiGeometry)
        candidateRects.forEachIndexed { index, candidate ->
            val touchRect = if (clipCandidateTouchForAi) {
                val visibleRight = min(candidate.rect.right, aiGeometry.areaLeft)
                if (visibleRight > candidate.rect.left) {
                    RectF(candidate.rect.left, candidate.rect.top, visibleRight, candidate.rect.bottom)
                } else {
                    RectF()
                }
            } else {
                candidate.rect
            }
            targets.add(
                AccessibilityTarget(
                    accessibilityCandidateNodeBase + index,
                    candidate.label.ifBlank { "候选 ${candidate.index + 1}" },
                    candidate.rect,
                    touchRect = touchRect,
                    zOrder = 0,
                ) { activateInlineCandidate(candidate) }
            )
        }
        if (aiGeometry.visible && aiRowModel.hasVisibleSuggestions) {
            val barHeight = dp(config.candidateBarHeightDp)
            val handleRect = RectF(aiGeometry.handleLeft, 0f, aiGeometry.handleRight, barHeight)
            val isWidenedFreeRoom = aiGeometry.mode == AiRowMode.FREE_ROOM && aiGeometry.opaqueBackdrop
            val handleLabel = when {
                aiGeometry.mode == AiRowMode.OVERLAY_EXPANDED ||
                    aiGeometry.mode == AiRowMode.OVERLAY_DRAGGING ||
                    isWidenedFreeRoom -> "AI 联想，已展开"
                aiGeometry.mode == AiRowMode.OVERLAY_SHRUNK -> "AI 联想，已收起"
                else -> "AI 联想"
            }
            val handleHint = when {
                aiGeometry.mode == AiRowMode.OVERLAY_EXPANDED ||
                    aiGeometry.mode == AiRowMode.OVERLAY_DRAGGING ||
                    isWidenedFreeRoom -> "收起"
                aiGeometry.mode == AiRowMode.OVERLAY_SHRUNK -> "展开"
                else -> null
            }
            val handleInteractive = aiGeometry.mode == AiRowMode.OVERLAY_EXPANDED ||
                aiGeometry.mode == AiRowMode.OVERLAY_SHRUNK ||
                aiGeometry.mode == AiRowMode.OVERLAY_DRAGGING ||
                isWidenedFreeRoom
            if (handleRect.width() > 0f) {
                targets.add(
                    AccessibilityTarget(
                        accessibilityAiHandleNodeId,
                        handleLabel,
                        handleRect,
                        hint = handleHint,
                        className = if (handleInteractive) Button::class.java.name else View::class.java.name,
                        zOrder = 1,
                        clickable = handleInteractive,
                    ) {
                        val prevW = aiGeometry.width
                        if (aiRowModel.toggleHandle(candidateViewport.width(), aiBaseCandidateContentWidth)) {
                            val handleW = dp(AiCandidateRowModel.MIN_HANDLE_WIDTH_DP)
                            val nextW = aiRowModel.targetTypingWidth(
                                rowWidth = candidateViewport.width(),
                                candidatesContentWidth = aiBaseCandidateContentWidth,
                                handleWidthPx = handleW,
                                freeGapPx = dp(4f),
                                firstCandidateExtentPx = aiFirstCandidateExtentPx(),
                                answersNeededWidthPx = aiAnswersNeededWidthPx(barHeight, handleW),
                            )
                            animateAiOverlayWidth(prevW, nextW)
                        }
                    }
                )
            }
            aiChipRects.forEachIndexed { index, chip ->
                targets.add(
                    AccessibilityTarget(
                        accessibilityAiChipNodeBase + index,
                        chip.candidate.text,
                        RectF(chip.rect),
                        selected = chip.selected,
                        zOrder = 1,
                    ) {
                        performConfiguredSelectionFeedback()
                        listener?.onCloudCandidate(chip.candidate)
                    }
                )
            }
            if (aiGeometry.mode == AiRowMode.POST_COMMIT) {
                val closeRect = RectF(aiGeometry.closeLeft, 0f, aiGeometry.closeRight, barHeight)
                if (closeRect.width() > 0f) {
                    targets.add(
                        AccessibilityTarget(
                            accessibilityAiCloseNodeId,
                            "关闭 AI 联想",
                            closeRect,
                            zOrder = 1,
                        ) {
                            performConfiguredSelectionFeedback(playSound = false)
                            aiRowModel.onDismissPostCommit()
                            listener?.onDismissCloudPrediction()
                            rebuildInteractiveRects()
                            invalidate()
                        }
                    )
                }
            }
        }
        clipboardDeleteRects.forEachIndexed { index, delete ->
            targets.add(
                AccessibilityTarget(
                    accessibilityClipboardDeleteNodeBase + index,
                    if (delete.pin) clipboardPinLabel(delete.clipboardKey, delete.media)
                    else if (delete.media) "删除剪贴板项目 ${index + 1}" else "删除剪贴板历史：${buildClipboardPreview(delete.clipboardKey)}",
                    delete.rect,
                ) { activateClipboardAction(delete) }
            )
        }
        expandedCandidateRects.forEachIndexed { index, candidate ->
            targets.add(
                AccessibilityTarget(
                    accessibilityExpandedNodeBase + index,
                    candidate.label.ifBlank { "候选 ${candidate.index + 1}" },
                    candidate.rect,
                    selected = candidate.selected,
                    checked = candidate.checked,
                ) { activateExpandedCandidate(candidate) }
            )
        }
        var stackNodeId = accessibilityStackNodeBase
        keyRects.forEachIndexed { index, key ->
            if (key.spec.stack.isNotEmpty()) {
                val stack = stackViewport(index, key)
                for (itemIndex in stack.visible) {
                    val item = key.spec.stack[itemIndex]
                    val top = key.rect.top + stack.top(itemIndex)
                    val rect = RectF(key.rect.left, max(key.rect.top, top), key.rect.right, min(key.rect.bottom, top + stack.itemHeight))
                    if (rect.isEmpty) continue
                    targets.add(AccessibilityTarget(
                        stackNodeId + itemIndex, stackLabelForMode(item), rect,
                        scroll = if (stack.maxScroll > 0f) { forward ->
                            val delta = if (forward) key.rect.height() else -key.rect.height()
                            val offset = (stack.offset + delta).coerceIn(0f, stack.maxScroll)
                            stackOffsets[index] = offset
                            refreshAccessibilityNodes()
                            invalidate()
                            offset != stack.offset
                        } else null,
                    ) { dispatchKeyCommand(applyShift(actionForMode(item))) })
                }
                stackNodeId += key.spec.stack.size
                return@forEachIndexed
            }
            val command = actionForMode(key.spec)
            if (command.type == KeyCommandTypes.HANDWRITING) {
                if (index == activeHandwritingPadIndex && !handwritingPadDrawRect.isEmpty) {
                    val block = handwritingBlockLayoutCache
                    if (handwritingUiState.showsDownloadBlock && block != null) {
                        val btnLabel = handwritingUiState.buttonAccessibilityLabel
                        if (btnLabel.isNotBlank()) {
                            targets.add(
                                AccessibilityTarget(
                                    id = accessibilityHandwritingDownloadNodeId,
                                    label = btnLabel,
                                    rect = RectF(block.buttonLeft, block.buttonTop, block.buttonRight, block.buttonBottom),
                                    zOrder = 1,
                                    clickable = true,
                                ) {
                                    performConfiguredSelectionFeedback(playSound = false)
                                    listener?.onHandwritingDownloadButtonTapped()
                                },
                            )
                        }
                    }
                    val toggleRect = handwritingToggleButtonRect
                    if (handwritingUiState.modelState == HandwritingModelState.READY &&
                        toggleRect != null &&
                        handwritingStrokeBuffer.isEmpty
                    ) {
                        targets.add(
                            AccessibilityTarget(
                                id = accessibilityHandwritingToggleNodeId,
                                label = "全屏手写",
                                rect = RectF(toggleRect),
                                zOrder = 1,
                                clickable = true,
                            ) {
                                performConfiguredSelectionFeedback(playSound = false)
                                listener?.onHandwritingFullScreenExpandTapped()
                            },
                        )
                    }
                    targets.add(
                        AccessibilityTarget(
                            id = accessibilityKeyNodeBase + index,
                            label = key.spec.accessibilityLabel?.takeIf(String::isNotBlank) ?: "手写区",
                            rect = RectF(handwritingPadDrawRect),
                            className = View::class.java.name,
                            zOrder = 0,
                            clickable = false,
                        ) {},
                    )
                }
                return@forEachIndexed
            }
            if (command.isTextInputCommand() && command.value.isNullOrEmpty()) return@forEachIndexed
            val label = when (key.role) {
                KeyVisualRole.PAGE_CELL -> {
                    val text = KeytaoPageLayout.entryText(key.spec)
                    val map = if (keyboardLayer.isEmojiLayer()) cachedEmojiKeywordIndex.orEmpty() else cachedSymbolKeywordMap.orEmpty()
                    KeytaoUnifiedSearch.characterAccessibilityName(text, map)
                }
                KeyVisualRole.PAGE_SEGMENT_EMOJI -> "表情"
                KeyVisualRole.PAGE_SEGMENT_SYMBOL -> "符号"
                KeyVisualRole.TAB_ITEM -> displayLabel(key.spec).ifBlank { key.spec.label }
                KeyVisualRole.TAB_ACTION -> if (command.type == KeyCommandTypes.KEYBOARD_MODE && command.value == "back") "返回" else "搜索表情和符号"
                KeyVisualRole.KEY -> resolveKeyAccessibilityLabel(
                    key = key.spec,
                    command = command,
                    displayLabel = displayLabel(key.spec),
                    english = isEnglishMode,
                    shiftState = shiftState,
                    temporaryEnglishActive = isTemporaryEnglishActive(),
                    enterLabelOverride = enterLabelOverride,
                    voiceInputOffered = isVoiceInputOffered(key.spec),
                    modeIconActive = modeKeyIconGlyph(key.spec, command, isEnglishMode) != null,
                )
            }
            val keySelected = when (key.role) {
                KeyVisualRole.PAGE_SEGMENT_EMOJI -> keyboardLayer.isEmojiLayer()
                KeyVisualRole.PAGE_SEGMENT_SYMBOL -> !keyboardLayer.isEmojiLayer()
                else -> isActiveKey(command)
            }
            val keyHint = if (command.type == KeyCommandTypes.MODE && command.value !in setOf("chinese", "ascii")) {
                languageModeAccessibilityHint(isEnglishMode)
            } else {
                null
            }
            val flickActions = if (key.role == KeyVisualRole.KEY && hasHorizontalSwipe(key.spec)) {
                flickAccessibilityActions(key)
            } else {
                emptyList()
            }
            targets.add(
                AccessibilityTarget(
                    accessibilityKeyNodeBase + index,
                    label,
                    key.rect,
                    selected = keySelected,
                    checked = if (command.type == KeyCommandTypes.SHIFT) shiftState == KeyboardShiftState.LOCKED else null,
                    hint = keyHint,
                    customActions = flickActions,
                ) { activateKey(key) }
            )
        }
        return targets
    }

    private fun flickAccessibilityActions(key: KeyRect): List<AccessibilityCustomAction> {
        val directions = listOf(
            Triple(R.id.keytao_accessibility_action_flick_left, SwipeDirection.LEFT, key.spec.swipeLeft),
            Triple(R.id.keytao_accessibility_action_flick_up, SwipeDirection.UP, key.spec.swipeUp),
            Triple(R.id.keytao_accessibility_action_flick_right, SwipeDirection.RIGHT, key.spec.swipeRight),
            Triple(R.id.keytao_accessibility_action_flick_down, SwipeDirection.DOWN, key.spec.swipeDown),
        )
        return directions.mapNotNull { (actionId, direction, declared) ->
            if (declared == null) return@mapNotNull null
            val command = resolveCommandForDirection(key.spec, direction) ?: return@mapNotNull null
            val label = previewLabelForDirection(
                key = key.spec,
                direction = direction,
                command = command,
                displayLabel = displayLabel(key.spec),
                english = isEnglishMode,
            ).takeIf(String::isNotBlank) ?: return@mapNotNull null
            AccessibilityCustomAction(actionId, label) {
                activateKeyForDirection(key, direction)
            }
        }
    }

    private inner class KeyboardAccessibilityHelper : ExploreByTouchHelper(this@KeytaoKeyboardView) {
        override fun onPopulateNodeForHost(node: AccessibilityNodeInfoCompat) {
            super.onPopulateNodeForHost(node)
            when (candidateBarContent()) {
                CandidateBarContent.CANDIDATES -> {
                    val maxScroll = maxCandidateScroll()
                    if (maxScroll <= 0f) return
                    node.isScrollable = true
                    if (candidateScrollX > 0f) node.addAction(AccessibilityNodeInfoCompat.ACTION_SCROLL_BACKWARD)
                    if (candidateScrollX < maxScroll) node.addAction(AccessibilityNodeInfoCompat.ACTION_SCROLL_FORWARD)
                }
                CandidateBarContent.POST_COMMIT_AI -> {
                    val maxAi = maxAiScroll()
                    if (maxAi <= 0f) return
                    node.isScrollable = true
                    if (aiRowModel.aiScrollX > 0f) node.addAction(AccessibilityNodeInfoCompat.ACTION_SCROLL_BACKWARD)
                    if (aiRowModel.aiScrollX < maxAi) node.addAction(AccessibilityNodeInfoCompat.ACTION_SCROLL_FORWARD)
                }
                CandidateBarContent.CLIPBOARD_SUGGESTION -> {
                    val maxScroll = maxClipboardSuggestionScroll()
                    if (maxScroll <= 0f) return
                    node.isScrollable = true
                    if (clipboardSuggestionScrollX > 0f) node.addAction(AccessibilityNodeInfoCompat.ACTION_SCROLL_BACKWARD)
                    if (clipboardSuggestionScrollX < maxScroll) node.addAction(AccessibilityNodeInfoCompat.ACTION_SCROLL_FORWARD)
                }
                else -> Unit
            }
        }

        override fun performAccessibilityAction(host: View, action: Int, args: Bundle?): Boolean {
            when (candidateBarContent()) {
                CandidateBarContent.CANDIDATES -> if (maxCandidateScroll() > 0f) {
                    val distance = when (action) {
                        AccessibilityNodeInfoCompat.ACTION_SCROLL_FORWARD -> candidateViewportWidth
                        AccessibilityNodeInfoCompat.ACTION_SCROLL_BACKWARD -> -candidateViewportWidth
                        else -> 0f
                    }
                    val offset = (candidateScrollX + distance).coerceIn(0f, maxCandidateScroll())
                    if (offset != candidateScrollX) {
                        aiRowModel.onCandidateScrollStarted(candidateViewport.width(), aiBaseCandidateContentWidth)
                        aiAnimatedWidthPx = null
                        candidateScrollX = offset
                        rebuildInteractiveRects()
                        invalidate()
                        return true
                    }
                }
                CandidateBarContent.POST_COMMIT_AI -> {
                    val maxAi = maxAiScroll()
                    if (maxAi > 0f) {
                        val pageW = (aiGeometry.chipsRight - aiGeometry.chipsLeft).coerceAtLeast(1f)
                        val distance = when (action) {
                            AccessibilityNodeInfoCompat.ACTION_SCROLL_FORWARD -> pageW
                            AccessibilityNodeInfoCompat.ACTION_SCROLL_BACKWARD -> -pageW
                            else -> 0f
                        }
                        val offset = (aiRowModel.aiScrollX + distance).coerceIn(0f, maxAi)
                        if (offset != aiRowModel.aiScrollX) {
                            aiRowModel.aiScrollX = offset
                            refreshAiChipScrollFrame()
                            invalidate()
                            return true
                        }
                    }
                }
                else -> Unit
            }
            if (candidateBarContent() == CandidateBarContent.CLIPBOARD_SUGGESTION && maxClipboardSuggestionScroll() > 0f &&
                (action == AccessibilityNodeInfoCompat.ACTION_SCROLL_FORWARD ||
                    action == AccessibilityNodeInfoCompat.ACTION_SCROLL_BACKWARD)
            ) {
                val offset = nextClipboardSuggestionScrollOffset(
                    currentScrollX = clipboardSuggestionScrollX,
                    maxScrollX = maxClipboardSuggestionScroll(),
                    viewportWidth = clipboardSuggestionViewport.width(),
                    minStepPx = dp(44f),
                    forward = action == AccessibilityNodeInfoCompat.ACTION_SCROLL_FORWARD,
                )
                if (offset != clipboardSuggestionScrollX) {
                    clipboardSuggestionScrollX = offset
                    rebuildInteractiveRects()
                    invalidate()
                    return true
                }
            }
            return super.performAccessibilityAction(host, action, args)
        }

        override fun getVirtualViewAt(x: Float, y: Float): Int {
            var best: AccessibilityTarget? = null
            for (target in accessibilityTargets().values) {
                if (!target.touchRect.isEmpty && target.touchRect.contains(x, y)) {
                    if (best == null || target.zOrder > best.zOrder) {
                        best = target
                    }
                }
            }
            return best?.id ?: HOST_ID
        }

        override fun getVisibleVirtualViews(virtualViewIds: MutableList<Int>) {
            virtualViewIds.addAll(accessibilityTargets().keys)
        }

        @Suppress("DEPRECATION")
        override fun onPopulateNodeForVirtualView(
            virtualViewId: Int,
            node: AccessibilityNodeInfoCompat,
        ) {
            val target = accessibilityTargets()[virtualViewId]
            if (target == null) {
                node.contentDescription = ""
                node.setBoundsInParent(Rect(0, 0, 1, 1))
                return
            }
            node.className = target.className
            node.contentDescription = target.label
            node.isEnabled = true
            node.isClickable = target.clickable
            node.isSelected = target.selected
            target.checked?.let {
                node.isCheckable = true
                node.isChecked = it
            }
            if (target.clickable) {
                if (!target.hint.isNullOrBlank()) {
                    node.hintText = target.hint
                    node.addAction(
                        AccessibilityNodeInfoCompat.AccessibilityActionCompat(
                            AccessibilityNodeInfoCompat.ACTION_CLICK,
                            target.hint,
                        )
                    )
                } else {
                    node.addAction(AccessibilityNodeInfoCompat.ACTION_CLICK)
                }
            }
            if (target.scroll != null) {
                node.isScrollable = true
                node.addAction(AccessibilityNodeInfoCompat.ACTION_SCROLL_FORWARD)
                node.addAction(AccessibilityNodeInfoCompat.ACTION_SCROLL_BACKWARD)
            }
            for (customAction in target.customActions) {
                node.addAction(
                    AccessibilityNodeInfoCompat.AccessibilityActionCompat(
                        customAction.id,
                        customAction.label,
                    ),
                )
            }
            node.setBoundsInParent(
                Rect(
                    target.rect.left.roundToInt(),
                    target.rect.top.roundToInt(),
                    target.rect.right.roundToInt(),
                    target.rect.bottom.roundToInt(),
                )
            )
        }

        override fun onPerformActionForVirtualView(
            virtualViewId: Int,
            action: Int,
            arguments: Bundle?,
        ): Boolean {
            val target = accessibilityTargets()[virtualViewId] ?: return false
            when (action) {
                AccessibilityNodeInfoCompat.ACTION_SCROLL_FORWARD -> return target.scroll?.invoke(true) ?: false
                AccessibilityNodeInfoCompat.ACTION_SCROLL_BACKWARD -> return target.scroll?.invoke(false) ?: false
                AccessibilityNodeInfoCompat.ACTION_CLICK -> {
                    if (!target.clickable) return false
                    listener?.onUserInteraction()
                    target.activate()
                    return true
                }
                else -> {
                    val customAction = target.customActions.firstOrNull { it.id == action } ?: return false
                    listener?.onUserInteraction()
                    customAction.perform()
                    return true
                }
            }
        }
    }

    override fun onConfigurationChanged(newConfig: android.content.res.Configuration?) {
        super.onConfigurationChanged(newConfig)
        resolvedCacheLayout = null
        invalidateCandidateRowMeasureCaches()
        invalidateExpandedCandidateItemsCache()
        handwritingPadColorsCacheTheme = null
        handwritingPadColorsCache = null
        invalidateKeyboardLayoutCache()
        updateBackgroundImage()
        invalidate()
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        syncAiSparkleAnimator()
        customKeySoundPlayer.reopen()
        val currentConfig = config
        backgroundImageExecutor.execute { customKeySoundPlayer.updateConfig(currentConfig) }
        refreshFeedbackSystemStateAsync(force = true)
        ensureKeywordAssetsLoadedAsync()
        if (keyboardImage == null) updateBackgroundImage()
    }

    override fun onDetachedFromWindow() {
        listener?.onKeyboardLeaving()
        clearActiveKeyTouches()
        touchBounceTracker.reset()
        stopVerticalScrollAnimations()
        verticalVelocityTracker?.recycle()
        verticalVelocityTracker = null
        backgroundImageGeneration++
        longPressHandler.removeCallbacksAndMessages(null)
        removeCallbacks(hideStatusMessage)
        clearRecentClipboardSuggestion()
        scrollIndicatorFadeAnimator?.cancel()
        cancelAiWidthAnimator()
        resetAiTouch(cancelled = true)
        aiRowModel.onRowHidden()
        aiSparkleAnimator?.cancel()
        aiSparkleAnimator = null
        predictionLoadingActive = false
        aiPanelWorkingActive = false
        pressFx?.clear(keyRects.size)
        clearLegacyPressFeedback()
        cancelHandwritingAnimationsAndTouches()
        cancelDeferredKeySoundWarmUp()
        trimCachesWhileHidden()
        customKeySoundPlayer.release()
        super.onDetachedFromWindow()
    }

    override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
        if (!hasWindowFocus) listener?.onKeyboardLeaving()
        super.onWindowFocusChanged(hasWindowFocus)
    }

    override fun onWindowVisibilityChanged(visibility: Int) {
        if (visibility != VISIBLE) {
            listener?.onKeyboardLeaving()
            stackOffsets.clear()
            clearActiveKeyTouches()
            cancelHandwritingAnimationsAndTouches()
            cancelAiWidthAnimator()
            resetAiTouch(cancelled = true)
            aiRowModel.onRowHidden()
            if (pressFx != null) clearPressFx(keyRects.size)
            touchBounceTracker.reset()
        } else {
            pressFx?.readDurationScale()
            refreshFeedbackSystemStateAsync(force = true)
            if (activeHandwritingPadIndex >= 0 && !handwritingPadDrawRect.isEmpty) {
                updateHandwritingGestureExclusion(
                    android.graphics.Rect(
                        handwritingPadDrawRect.left.toDirtyFloor(),
                        handwritingPadDrawRect.top.toDirtyFloor(),
                        handwritingPadDrawRect.right.toDirtyCeil(),
                        handwritingPadDrawRect.bottom.toDirtyCeil(),
                    ),
                )
            }
        }
        super.onWindowVisibilityChanged(visibility)
        syncAiSparkleAnimator()
    }

    private fun showPointerCandidateMenu(x: Float, y: Float): Boolean {
        if (functionPanelActive || voiceState != KeytaoVoiceInput.State.IDLE) return false
        if (interactiveRectsDirty) rebuildInteractiveRects()
        val candidate = when {
            isInCandidateBar(y) -> findCandidate(x, y)
            isInExpandedCandidatePanel(y) -> findExpandedCandidate(x, y)
            else -> null
        } ?: return false
        return showCandidateMenu(candidate, listener?.candidateWordTarget(candidate.index))
    }

    override fun onGenericMotionEvent(event: MotionEvent): Boolean {
        if (event.actionButton == MotionEvent.BUTTON_SECONDARY &&
            secondaryCandidateClick.button(event.actionMasked, event.downTime) {
                showPointerCandidateMenu(event.x, event.y)
            }
        ) return true
        return super.onGenericMotionEvent(event)
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        val secondary = event.buttonState and MotionEvent.BUTTON_SECONDARY != 0
        if (secondaryCandidateClick.touch(event.actionMasked, event.downTime, secondary) {
                showPointerCandidateMenu(event.x, event.y)
            }) return true
        if (event.actionMasked == MotionEvent.ACTION_DOWN) voiceStopTouchActive = false
        if (
            !voiceStopTouchActive && voiceState == KeytaoVoiceInput.State.RECORDING &&
            (event.actionMasked == MotionEvent.ACTION_DOWN || event.actionMasked == MotionEvent.ACTION_POINTER_DOWN)
        ) {
            val index = event.actionIndex
            if (isVoiceTriggerKeyAt(event.getX(index), event.getY(index))) {
                voiceStopTouchActive = true
                clearActiveKeyTouches()
                listener?.onVoiceInputStopRequested()
            }
        }
        if (voiceStopTouchActive) {
            if (event.actionMasked == MotionEvent.ACTION_UP || event.actionMasked == MotionEvent.ACTION_CANCEL) {
                voiceStopTouchActive = false
            }
            return true
        }
        if (event.actionMasked == MotionEvent.ACTION_DOWN || event.actionMasked == MotionEvent.ACTION_POINTER_DOWN) {
            voiceLongPressSuppressed = voiceState != KeytaoVoiceInput.State.IDLE ||
                (event.actionMasked == MotionEvent.ACTION_POINTER_DOWN && voiceLongPressSuppressed)
            listener?.onUserInteraction()
        }
        if (event.actionMasked == MotionEvent.ACTION_DOWN && interactiveRectsDirty) {
            val started = touchDownRebuildDurations.start()
            try {
                rebuildInteractiveRects()
            } finally {
                touchDownRebuildDurations.finish(started)
            }
        }
        trackVerticalVelocity(event)
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                clearActiveKeyTouches()
                panelGesturePointerId = null
                handwritingStrokePointerId = null
                handwritingIgnorePointer = false
                handwritingDownloadPointerId = null
                handwritingDownloadButtonPressed = false
                handwritingPendingTogglePointerId = null
                handwritingPendingTogglePointCount = 0
                handwritingBackPressed = false
                val pointerId = event.getPointerId(event.actionIndex)
                if (handleHandwritingPadPointerDown(pointerId, event.x, event.y)) {
                    return true
                }
                if (handwritingBackRect?.contains(event.x, event.y) == true) {
                    handwritingBackPressed = true
                    panelGesturePointerId = pointerId
                    downX = event.x
                    downY = event.y
                    invalidate()
                    return true
                }
                if (isBounceDown(pointerId, event.eventTime, event.x, event.y)) {
                    invalidate()
                    return true
                }
                backspacePreviewDismissPressed = !backspacePreviewPendingSelection &&
                    backspacePreviewDismissRect?.contains(event.x, event.y) == true
                backspacePreviewPressed = !backspacePreviewDismissPressed &&
                    !backspacePreviewPendingSelection &&
                    backspacePreviewRect?.contains(event.x, event.y) == true
                statusMessageActionPressed = statusMessageActionRect?.contains(event.x, event.y) == true
                statusMessageDismissPressed = !statusMessageActionPressed &&
                    statusMessageDismissRect?.contains(event.x, event.y) == true
                memoryReminderActionPressed = !statusMessageActionPressed &&
                    !statusMessageDismissPressed &&
                    memoryReminderActionRect?.contains(event.x, event.y) == true
                if (backspacePreviewPressed || backspacePreviewDismissPressed ||
                    statusMessageActionPressed || statusMessageDismissPressed ||
                    memoryReminderActionPressed
                ) {
                    panelGesturePointerId = pointerId
                    downX = event.x
                    downY = event.y
                    invalidate()
                    return true
                }
                candidateMenu?.takeIf { isInCandidateBar(event.y) }?.let {
                    pressedCandidateMenuAction = candidateMenuActionRects.firstOrNull { action ->
                        action.rect.contains(event.x, event.y)
                    }
                    panelGesturePointerId = pointerId
                    downX = event.x
                    downY = event.y
                    invalidate()
                    return true
                }
                downX = event.x
                downY = event.y
                candidateDownX = event.x
                candidateDownY = event.y
                candidateDownScrollX = candidateScrollX
                expandedDownY = event.y
                expandedDownScrollY = expandedCandidateScrollY
                searchBarPressedPart = null
                searchStripTouchActive = false
                searchStripDragging = false
                pressedSearchStripItem = null
                pageTabTouchActive = false
                pageTabDragging = false

                if (emojiSearchQuery != null && isInCandidateBar(event.y)) {
                    val part = when {
                        searchBackRect?.contains(event.x, event.y) == true -> SearchBarPart.BACK
                        searchLangRect?.contains(event.x, event.y) == true -> SearchBarPart.LANG
                        !isSearchComposingChinese() && searchClearRect?.contains(event.x, event.y) == true -> SearchBarPart.CLEAR
                        else -> null
                    }
                    if (part != null) {
                        searchBarPressedPart = part
                        panelGesturePointerId = pointerId
                        invalidate()
                        return true
                    }
                    if (isSearchComposingChinese() && candidateViewport.contains(event.x, event.y)) {
                        candidateTouchActive = true
                        candidateDragging = false
                        pressedInlineCandidate = findCandidate(event.x, event.y)
                        panelGesturePointerId = pointerId
                        invalidate()
                        return true
                    }
                    return true
                }
                if (emojiSearchQuery != null && !searchStripViewport.isEmpty &&
                    event.x >= 0f && event.x < width.toFloat() &&
                    event.y >= keyboardTop() && event.y < searchStripViewport.bottom
                ) {
                    val hit = resolveSearchStripTouchAt(event.x, event.y)
                    if (hit.kind != KeytaoSearchStripHitKind.LETTER) {
                        searchStripTouchActive = true
                        searchStripDragging = false
                        searchStripDownX = event.x
                        searchStripDownScrollX = searchStripScrollX
                        pressedSearchStripItem = hit.index
                            ?.takeIf { hit.kind == KeytaoSearchStripHitKind.CELL }
                            ?.let(searchStripItems::getOrNull)
                        panelGesturePointerId = pointerId
                        invalidate()
                        return true
                    }
                }

                val barContent = candidateBarContent()
                if (isInCandidateBar(event.y) && barContent == CandidateBarContent.POST_COMMIT_AI && aiGeometry.visible) {
                    val nowMs = SystemClock.uptimeMillis()
                    val owner = aiRowModel.touchOwnerAt(event.x, aiGeometry, nowMs, null)
                    aiTouchOwner = owner
                    aiDownX = event.x
                    aiDownY = event.y
                    aiDownScrollX = aiRowModel.aiScrollX
                    aiDragging = false
                    aiLongPressConsumed = false
                    aiLastMoveX = event.x
                    aiLastMoveTimeMs = nowMs
                    aiVelocityXPxPerSec = 0f
                    pressedAiClose = owner == AiTouchOwner.POST_COMMIT_CLOSE
                    pressedAiHandle = false
                    pressedAiChip = if (owner == AiTouchOwner.AI_CHIPS) findAiChip(event.x, event.y) else null
                    if (owner != AiTouchOwner.POST_COMMIT_CLOSE && aiRowModel.markPredictionInUse()) {
                        listener?.onPredictionInUse()
                    }
                    if (owner != AiTouchOwner.NONE) {
                        aiRowModel.beginAiTouch()
                    }
                    longPressHandler.removeCallbacks(aiChipLongPressRunnable)
                    if (owner == AiTouchOwner.AI_CHIPS && pressedAiChip != null && aiRowModel.canForgetSuggestion) {
                        longPressHandler.postDelayed(aiChipLongPressRunnable, config.longPressDelayMs)
                    }
                    panelGesturePointerId = pointerId
                    invalidate()
                    return true
                }
                val hasHandwritingCands = handwritingCandidates.isNotEmpty()
                val hasRimeCandidates = state.candidatePanel.candidates.isNotEmpty()
                val hasCandidates = (hasHandwritingCands || hasRimeCandidates || aiRowModel.isTypingVisible()) && emojiSearchQuery == null
                candidateExpandPressed = !functionPanelActive && (hasHandwritingCands || hasRimeCandidates) && isInCandidateBar(event.y) &&
                    candidateExpandRect?.contains(event.x, event.y) == true
                if (!functionPanelActive && !candidateExpandPressed && isInCandidateBar(event.y) &&
                    barContent == CandidateBarContent.CANDIDATES && aiGeometry.visible &&
                    candidateViewport.contains(event.x, event.y)
                ) {
                    val nowMs = SystemClock.uptimeMillis()
                    val underCandidate = findCandidate(event.x, event.y)
                    val owner = aiRowModel.touchOwnerAt(event.x, aiGeometry, nowMs, underCandidate?.pageIndex)
                    if (owner == AiTouchOwner.AI_HANDLE || owner == AiTouchOwner.AI_CHIPS) {
                        aiTouchOwner = owner
                        aiDownX = event.x
                        aiDownY = event.y
                        aiDownScrollX = aiRowModel.aiScrollX
                        aiDragging = false
                        aiLastMoveX = event.x
                        aiLastMoveTimeMs = nowMs
                        aiVelocityXPxPerSec = 0f
                        pressedAiHandle = owner == AiTouchOwner.AI_HANDLE
                        pressedAiClose = false
                        pressedAiChip = if (owner == AiTouchOwner.AI_CHIPS) findAiChip(event.x, event.y) else null
                        val wasAnimating = aiWidthAnimator != null
                        val currentW = aiAnimatedWidthPx ?: aiGeometry.width
                        cancelAiWidthAnimator(clearAnimatedWidth = false)
                        if (wasAnimating) {
                            aiAnimatedWidthPx = currentW
                        }
                        if (owner == AiTouchOwner.AI_CHIPS && !aiRowModel.isPostCommit) {
                            val barHeight = dp(config.candidateBarHeightDp)
                            val handleW = dp(AiCandidateRowModel.MIN_HANDLE_WIDTH_DP)
                            aiRowModel.beginAreaDrag(
                                fingerX = event.x,
                                currentDisplayedWidth = currentW,
                                rowWidth = candidateViewport.width(),
                                candidatesContentWidth = aiBaseCandidateContentWidth,
                                handleWidthPx = handleW,
                                freeGapPx = dp(4f),
                                firstCandidateExtentPx = aiFirstCandidateExtentPx(),
                                answersNeededWidthPx = aiAnswersNeededWidthPx(barHeight, handleW),
                            )
                        }
                        aiRowModel.beginAiTouch()
                        panelGesturePointerId = pointerId
                        invalidate()
                        return true
                    }
                }
                val toolbar = if (isInCandidateBar(event.y) && emojiSearchQuery == null) {
                    findToolbar(event.x, event.y)
                } else {
                    null
                }
                val acceptedToolbar = if (toolbar?.suggestionChip != null) {
                    if (clipboardSuggestionTouchGuard.beginPress(
                            chipId = toolbar.suggestionChip.id,
                            chipLeftPx = toolbar.rect.left,
                            nowMs = SystemClock.uptimeMillis(),
                        )
                    ) {
                        toolbar
                    } else {
                        null
                    }
                } else {
                    toolbar
                }
                val inlineCandidate = if (isInCandidateBar(event.y) && hasCandidates) {
                    findCandidate(event.x, event.y)
                } else {
                    null
                }
                keyboardDismissTouchActive = keyboardLayoutMode != KeyboardLayoutMode.FLOATING &&
                    !functionPanelActive &&
                    emojiSearchQuery == null &&
                    !usesFullHeightSymbolKeyboard() &&
                    isInCandidateBar(event.y) &&
                    acceptedToolbar == null &&
                    inlineCandidate == null &&
                    !candidateExpandPressed
                keyboardDismissConsumed = false
                keyboardDismissDownTimeMs = SystemClock.uptimeMillis()
                pressedToolbar = acceptedToolbar
                toolbarTouchActive = acceptedToolbar != null || (
                    !functionPanelActive &&
                        !hasCandidates &&
                        emojiSearchQuery == null &&
                        !usesFullHeightSymbolKeyboard() &&
                        isInCandidateBar(event.y)
                    )
                toolbarDragging = false
                toolbarDownScrollX = toolbarScrollX
                clipboardSuggestionDownScrollX = clipboardSuggestionScrollX
                candidateTouchActive = !functionPanelActive && !candidateExpandPressed && !toolbarTouchActive &&
                    hasCandidates && candidateViewport.contains(event.x, event.y)
                pressedInlineCandidate = inlineCandidate.takeIf { candidateTouchActive }
                candidateLongPressConsumed = false
                longPressHandler.removeCallbacks(candidateLongPressRunnable)
                expandedTouchActive = !candidateTouchActive && !candidateExpandPressed && isInExpandedCandidatePanel(event.y)
                candidateDragging = false
                expandedDragging = false
                val tabsViewport = keyboardLayoutCache?.pageTabsViewport
                pageTabTouchActive = usesCategorizedSymbolKeyboard() &&
                    tabsViewport != null &&
                    tabsViewport.contains(event.x, event.y) &&
                    (keyboardLayoutCache?.pageTabsContentWidth ?: 0f) > tabsViewport.width() + 1f
                if (pageTabTouchActive) {
                    pageTabDownX = event.x
                    pageTabDownScrollX = currentPageTabScrollX()
                }
                keyboardDownY = event.y
                keyboardDownScrollY = keyboardScrollY
                keyboardDragging = false
                keyboardScrollTouchActive = !candidateTouchActive &&
                    !toolbarTouchActive &&
                    !candidateExpandPressed &&
                    !expandedTouchActive &&
                    !pageTabTouchActive &&
                    usesCategorizedSymbolKeyboard() &&
                    maxKeyboardScroll() > 0f && findKey(event.x, event.y)?.spec?.stack.isNullOrEmpty() &&
                    event.x >= 0f &&
                    event.x < width.toFloat() &&
                    event.y >= keyboardScrollViewportTop &&
                    event.y < keyboardScrollViewportBottom
                stopLongPressAndRepeat()
                toolbarLongPressConsumed = false
                if (toolbar?.longPressCommand != null) {
                    longPressHandler.postDelayed(toolbarLongPressRunnable, config.longPressDelayMs)
                }
                pressedClipboardDelete = if (expandedTouchActive) findClipboardDelete(event.x, event.y) else null
                pressedExpandedCandidate = if (expandedTouchActive && pressedClipboardDelete == null) {
                    findExpandedCandidate(event.x, event.y)
                } else {
                    null
                }
                val longPressCandidate = pressedInlineCandidate ?: pressedExpandedCandidate?.takeIf {
                    it.global && !functionPanelActive && verticalScrollBrakeSurfaceAtDown != VerticalScrollSurface.EXPANDED_PANEL
                }
                if (!hasHandwritingCands && longPressCandidate?.global == true && longPressCandidate.command == null) {
                    pendingLongPressTarget = listener?.candidateWordTarget(longPressCandidate.index)
                    longPressHandler.postDelayed(candidateLongPressRunnable, config.longPressDelayMs)
                }
                beginSettingControl(event.x, event.y)
                if (!candidateTouchActive && !toolbarTouchActive && !candidateExpandPressed && !expandedTouchActive) {
                    findKey(event.x, event.y)?.let { key ->
                        beginKeyTouch(
                            pointerId,
                            key,
                            event.x,
                            event.y,
                            event.eventTime,
                        )
                    }
                }
                if (candidateTouchActive || toolbarTouchActive || candidateExpandPressed || expandedTouchActive || keyboardScrollTouchActive || pageTabTouchActive || keyboardDismissTouchActive) {
                    panelGesturePointerId = pointerId
                }
                invalidate()
                return true
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                val pointerIndex = event.actionIndex
                val pointerId = event.getPointerId(pointerIndex)
                val x = event.getX(pointerIndex)
                val y = event.getY(pointerIndex)
                if (handleHandwritingPadPointerDown(pointerId, x, y)) {
                    return true
                }
                if (isBounceDown(pointerId, event.eventTime, x, y)) {
                    return true
                }
                if (aiTouchOwner != AiTouchOwner.NONE) {
                    resetAiTouch(cancelled = true)
                    panelGesturePointerId = null
                    rebuildInteractiveRects()
                    invalidate()
                }
                openAlternatePanelOwner(x, y)?.let { ownerPointerId ->
                    alternatePanelTapTracker.begin(pointerId, ownerPointerId)
                    updateAlternatePanelTapSelection(ownerPointerId, x, y)
                    invalidate()
                    return true
                }
                if (
                    keyboardScrollTouchActive &&
                    keyboardDragging &&
                    y >= keyboardScrollViewportTop &&
                    y < keyboardScrollViewportBottom
                ) {
                    return true
                }
                if (isInCandidateBar(y) || isInExpandedCandidatePanel(y)) {
                    return true
                }
                if (emojiSearchQuery != null && !searchStripViewport.isEmpty && y < searchStripViewport.bottom) {
                    val hit = resolveSearchStripTouchAt(x, y)
                    if (hit.kind != KeytaoSearchStripHitKind.LETTER) {
                        return true
                    }
                }
                findKey(x, y)?.let { key ->
                    beginKeyTouch(
                        pointerId,
                        key,
                        x,
                        y,
                        event.eventTime,
                    )
                    invalidate()
                }
                return true
            }
            MotionEvent.ACTION_MOVE -> {
                handleHandwritingPadMove(event)
                updatePanelGestureMove(event)
                for (pointerIndex in 0 until event.pointerCount) {
                    val pointerId = event.getPointerId(pointerIndex)
                    val ownerPointerId = alternatePanelTapTracker.ownerForTap(pointerId) ?: continue
                    updateAlternatePanelTapSelection(ownerPointerId, event.getX(pointerIndex), event.getY(pointerIndex))
                    invalidate()
                }
                if (activeKeyTouches.isNotEmpty()) {
                    updateKeyTouchMove(event)
                }
                return true
            }
            MotionEvent.ACTION_POINTER_UP -> {
                val pointerIndex = event.actionIndex
                val pointerId = event.getPointerId(pointerIndex)
                val x = event.getX(pointerIndex)
                val y = event.getY(pointerIndex)
                if (handleHandwritingPadPointerUp(pointerId, x, y)) {
                    return true
                }
                if (recordPointerUp(pointerId, event.eventTime, x, y)) {
                    alternatePanelTapTracker.clearForPointer(pointerId)
                    if (pointerId == panelGesturePointerId) panelGesturePointerId = null
                    invalidate()
                    return true
                }
                alternatePanelTapTracker.finishTap(pointerId)?.let { ownerPointerId ->
                    finishAlternatePanelTap(ownerPointerId, x, y)
                    invalidate()
                    return true
                }
                val handled = if (pointerId == panelGesturePointerId) {
                    panelGesturePointerId = null
                    finishPanelGesture(x, y) || finishKeyTouch(pointerId, x, y, event.eventTime)
                } else {
                    finishKeyTouch(pointerId, x, y, event.eventTime)
                }
                if (handled) {
                    invalidate()
                }
                return true
            }
            MotionEvent.ACTION_UP -> {
                val pointerId = event.getPointerId(event.actionIndex)
                if (handleHandwritingPadPointerUp(pointerId, event.x, event.y)) {
                    return true
                }
                if (recordPointerUp(pointerId, event.eventTime, event.x, event.y)) {
                    alternatePanelTapTracker.clearForPointer(pointerId)
                    panelGesturePointerId = null
                    invalidate()
                    return true
                }
                alternatePanelTapTracker.finishTap(pointerId)?.let { ownerPointerId ->
                    finishAlternatePanelTap(ownerPointerId, event.x, event.y)
                    panelGesturePointerId = null
                    invalidate()
                    return true
                }
                if (pointerId == panelGesturePointerId && finishPanelGesture(event.x, event.y)) {
                    panelGesturePointerId = null
                    invalidate()
                    return true
                }
                if (finishKeyTouch(pointerId, event.x, event.y, event.eventTime)) {
                    panelGesturePointerId = null
                    invalidate()
                    return true
                }
                stopLongPressAndRepeat()
                panelGesturePointerId = null
                invalidate()
                return true
            }
            MotionEvent.ACTION_CANCEL -> {
                handleHandwritingPadCancel()
                finishSettingControl(event.x, event.y, cancelled = true)
                for (pointerIndex in 0 until event.pointerCount) {
                    touchBounceTracker.cancel(event.getPointerId(pointerIndex))
                }
                stopLongPressAndRepeat()
                clearActiveKeyTouches()
                resetCandidateTouch()
                resetAiTouch(cancelled = true)
                candidateMenu = null
                candidateMenuActionRects = emptyList()
                rebuildInteractiveRects()
                pressedCandidateMenuAction = null
                keyboardDismissTouchActive = false
                keyboardDismissConsumed = false
                backspacePreviewPressed = false
                backspacePreviewDismissPressed = false
                statusMessageActionPressed = false
                statusMessageDismissPressed = false
                memoryReminderActionPressed = false
                resetExpandedCandidateTouch()
                keyboardScrollTouchActive = false
                keyboardDragging = false
                searchStripTouchActive = false
                searchStripDragging = false
                pressedSearchStripItem = null
                panelGesturePointerId = null
                pressedToolbar = null
                toolbarTouchActive = false
                toolbarDragging = false
                toolbarLongPressConsumed = false
                if (clipboardSuggestionTouchGuard.onTouchCancelled(clipboardSuggestionPrunePending)) {
                    pruneExpiredClipboardSuggestions()
                }
                candidateExpandPressed = false
                handwritingBackPressed = false
                verticalScrollBrakeSurfaceAtDown = null
                settleVerticalScrollAfterCancellation()
                invalidate()
                return true
            }
        }
        return true
    }

    private fun drawBackground(canvas: Canvas) {
        fun basePaint(): Paint {
            val image = keyboardImage
            if (image == null) {
                if (!candidatePanelExpanded && keyboardGradientPaint.shader != null) return keyboardGradientPaint
                paint.style = Paint.Style.FILL
                paint.color = panelBackgroundColor()
                return paint
            }
            val scale = max(width.toFloat() / image.width, height.toFloat() / image.height)
            keyboardImageMatrix.setScale(scale, scale)
            keyboardImageMatrix.postTranslate((width - image.width * scale) / 2f, (height - image.height * scale) / 2f)
            keyboardImagePaint.shader.setLocalMatrix(keyboardImageMatrix)
            keyboardImagePaint.alpha = theme.panelBackground.alpha
            return keyboardImagePaint
        }
        if (keyboardLayoutMode != KeyboardLayoutMode.FULL) {
            val strokeWidth = max(1f, dp(1f))
            val halfStroke = strokeWidth / 2f
            val panelRect = RectF(
                halfStroke,
                halfStroke,
                width.toFloat() - halfStroke,
                height.toFloat() - halfStroke,
            )
            val radius = dp(theme.panelCornerRadiusDp)
            paint.style = Paint.Style.FILL
            paint.color = theme.floating.themeColor("shadowColor").toArgb()
            val shadow = RectF(panelRect).apply { offset(0f, dp(theme.key.shadowOffsetY)) }
            canvas.save()
            @Suppress("DEPRECATION")
            canvas.clipPath(keyboardOutline, Region.Op.DIFFERENCE)
            canvas.drawRoundRect(shadow, radius, radius, paint)
            canvas.restore()
            canvas.drawRoundRect(panelRect, radius, radius, basePaint())
            if (!candidatePanelExpanded && keyboardTexturePaint.shader != null) {
                canvas.drawRoundRect(panelRect, radius, radius, keyboardTexturePaint)
            }
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = strokeWidth
            paint.color = theme.floating.themeColor("borderColor").toArgb()
            canvas.drawRoundRect(panelRect, radius, radius, paint)
            return
        }
        canvas.drawRect(0f, 0f, width.toFloat(), height.toFloat(), basePaint())
        // candidatePanelExpanded also covers the function pages.
        if (!candidatePanelExpanded && keyboardTexturePaint.shader != null) {
            canvas.drawRect(0f, 0f, width.toFloat(), height.toFloat(), keyboardTexturePaint)
        }
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = max(1f, dp(1f))
        paint.color = theme.panelBorder.toArgb()
        canvas.drawLine(0f, 0f, width.toFloat(), 0f, paint)
        val bottomInset = bottomReservedInset()
        if (bottomInset > 0f) {
            val bottomTop = height.toFloat() - bottomInset
            paint.color = theme.panelBorder.toArgb()
            canvas.drawLine(0f, bottomTop, width.toFloat(), bottomTop, paint)
        }
    }

    private fun drawCandidateBar(canvas: Canvas) {
        if (voiceState != KeytaoVoiceInput.State.IDLE) {
            return
        }
        val barHeight = dp(config.candidateBarHeightDp)
        val content = candidateBarContent()
        paint.style = Paint.Style.FILL
        paint.color = when (content) {
            CandidateBarContent.FUNCTION_PANEL -> functionPanelHeaderBackground(
                theme.toolbar.themeColor("background").toRgba(),
                theme.keyboard.themeColor("pageBackground").toRgba(),
            ).toArgb()
            CandidateBarContent.TOOLBAR,
            CandidateBarContent.CLIPBOARD_SUGGESTION,
            CandidateBarContent.MEMORY_REMINDER,
            -> {
                theme.toolbar.themeColor("background").toArgb()
            }
            else -> theme.candidateBar.themeColor("background").toArgb()
        }
        canvas.drawRect(0f, 0f, width.toFloat(), barHeight, paint)
        val gap = dp(panelGapDp)
        val leftPadding = gap * 1.5f
        val barEffectiveWidth = handwritingBackRect?.let { it.left + leftPadding } ?: width.toFloat()
        try {
            drawCandidateBarBody(canvas, content, barHeight, leftPadding, gap, barEffectiveWidth)
        } finally {
            handwritingBackRect?.let { drawHandwritingBackButton(canvas, candidateControlSurface(it)) }
        }
    }

    private fun drawCandidateBarBody(
        canvas: Canvas,
        content: CandidateBarContent,
        barHeight: Float,
        leftPadding: Float,
        gap: Float,
        barEffectiveWidth: Float,
    ) {
        val centerY = barHeight / 2f
        val message = visibleDeploymentHint ?: statusMessage?.takeIf { it.isNotBlank() }
        when (content) {
            CandidateBarContent.UNIFIED_SEARCH -> {
                drawUnifiedSearchBar(canvas)
                return
            }
            CandidateBarContent.CANDIDATE_MENU -> {
                candidateMenu?.let { drawCandidateMenu(canvas, it) }
                return
            }
            CandidateBarContent.STATUS_MESSAGE -> {
                val actionRect = statusMessageActionRect
                val dismissRect = statusMessageDismissRect
                val rightBound = actionRect?.left ?: dismissRect?.left
                val textRight = (rightBound?.minus(gap) ?: (barEffectiveWidth - leftPadding)).coerceAtLeast(leftPadding)
                fitTextSize(sp(preeditSizeSp), barControlHeight(barHeight))
                textPaint.color = statusMessageColor()
                textPaint.textAlign = Paint.Align.LEFT
                canvas.save()
                canvas.clipRect(leftPadding, 0f, textRight, barHeight)
                canvas.drawText(
                    message ?: "请先在 KeyTao App 安装键道方案",
                    leftPadding,
                    centerY + textBaselineOffset(textPaint),
                    textPaint,
                )
                canvas.restore()
                if (actionRect != null && !statusMessageActionLabel.isNullOrBlank()) {
                    drawToolbarSurface(canvas, actionRect, pressed = statusMessageActionPressed, active = true)
                    val fitted = fitTextSize(sp(labelSizeSp), actionRect.height())
                    textPaint.color = toolbarForegroundColor(pressed = statusMessageActionPressed, active = true)
                    textPaint.textAlign = Paint.Align.CENTER
                    canvas.drawText(
                        statusMessageActionLabel!!,
                        actionRect.centerX(),
                        actionRect.centerY() + fitted.baselineOffsetPx,
                        textPaint,
                    )
                }
                if (dismissRect != null) {
                    drawBannerBackButton(canvas, dismissRect, statusMessageDismissPressed)
                }
                return
            }
            CandidateBarContent.FUNCTION_PANEL -> {
                drawFunctionPanelBar(canvas, barHeight, leftPadding)
                return
            }
            CandidateBarContent.FULL_HEIGHT_SYMBOL_KEYBOARD -> return
            CandidateBarContent.BACKSPACE_HINT -> {
                drawBackspaceDeletionPreview(canvas)
                return
            }
            CandidateBarContent.CLIPBOARD_SUGGESTION -> {
                drawClipboardSuggestionBar(canvas, barHeight, leftPadding)
                return
            }
            CandidateBarContent.POST_COMMIT_AI -> {
                drawAiRow(canvas, barHeight)
                return
            }
            CandidateBarContent.MEMORY_REMINDER -> {
                drawMemoryReminderStrip(canvas, barHeight, leftPadding, barEffectiveWidth)
                return
            }
            CandidateBarContent.TOOLBAR -> {
                drawToolbar(canvas, barHeight, leftPadding, drawLogo = !handwritingFullScreenMode)
                return
            }
            CandidateBarContent.CANDIDATES -> Unit
        }

        candidateExpandRect?.let { drawCandidateExpandButton(canvas, candidateControlSurface(it)) }
        toolbarRects.forEach {
            canvas.save()
            canvas.clipRect(it.rect)
            drawToolbarChip(canvas, it.copy(rect = it.drawingRect))
            canvas.restore()
        }
        val items = inlineCandidateItems()
        val stacked = items.any { belowComment(it) != null }
        canvas.save()
        canvas.clipRect(
            candidateViewport.left,
            candidateViewport.top,
            candidateViewport.right,
            candidateViewport.bottom,
        )
        val separator = theme.candidateSeparatorColor
        val visibleRight = candidateViewport.right
        var plainEnd = Float.NaN
        for (item in items) {
            val layout = candidateRects.firstOrNull { it.pageIndex == item.index } ?: continue
            val pressed = pressedInlineCandidate?.pageIndex == item.index &&
                candidateTouchActive && !candidateDragging && !candidateLongPressConsumed
            val rect = layout.drawingRect
            // A line in the middle of the gap, but not beside a candidate that is filled.
            val plain = !item.selected && !pressed
            if (separator != null && plain && !plainEnd.isNaN() &&
                shouldDrawCandidateSeparator(rect.left, visibleRight, dp(6f))
            ) {
                paint.style = Paint.Style.FILL
                paint.color = separator.toArgb()
                val x = (plainEnd + rect.left) / 2f
                canvas.drawRect(x - dp(0.5f), rect.centerY() - dp(11f), x + dp(0.5f), rect.centerY() + dp(11f), paint)
            }
            plainEnd = if (plain) rect.right else Float.NaN
            drawCandidateOption(canvas, item, rect, pressed, stacked)
        }
        canvas.restore()
        if (aiGeometry.visible) {
            canvas.save()
            canvas.clipRect(
                candidateViewport.left,
                candidateViewport.top,
                candidateViewport.right,
                candidateViewport.bottom,
            )
            drawAiRow(canvas, barHeight)
            canvas.restore()
        }
    }

    private fun aiRowColors(): AiRowColors {
        val current = theme
        if (cachedAiColorsTheme === current && cachedAiColors != null) {
            return cachedAiColors!!
        }
        fun optColor(json: JSONObject, key: String): KeytaoRgba? =
            json.optJSONObject(key)?.let { obj ->
                runCatching {
                    KeytaoRgba(obj.getInt("red"), obj.getInt("green"), obj.getInt("blue"), obj.optInt("alpha", 255))
                }.getOrNull()
            }
        val resolved = resolveAiRowColors(
            isDark = current.isDark,
            panelBackground = current.panelBackground.toRgba(),
            candidateBarBackground = optColor(current.candidateBar, "background"),
            toolbarBackground = optColor(current.toolbar, "background"),
            candidateBackground = current.candidateBackground.toRgba(),
            candidateForeground = current.candidateForeground.toRgba(),
            candidateBorder = current.candidateBorderColor.toRgba(),
            candidateSelectedBackground = current.candidateSelectedBackground.toRgba(),
            candidateSelectedForeground = current.candidateSelectedForeground.toRgba(),
            candidateSelectedBorder = current.candidateSelectedBorderColor.toRgba(),
            keyBackground = current.keyBackground.toRgba(),
            keyForeground = current.keyForeground.toRgba(),
            accentColor = current.accentColor.toRgba(),
            selectedLabelColor = current.selectedLabelColor.toRgba(),
            toolbarForeground = optColor(current.toolbar, "foreground"),
            toolbarSelectedBackground = optColor(current.toolbar, "selectedBackground"),
            toolbarSelectedForeground = optColor(current.toolbar, "selectedForeground"),
            toolbarActiveBackground = optColor(current.toolbar, "activeBackground"),
            toolbarActiveBorder = optColor(current.toolbar, "activeBorderColor"),
            toolbarButtonBackground = optColor(current.toolbar, "buttonBackground"),
            toolbarButtonBorder = optColor(current.toolbar, "buttonBorderColor"),
        )
        cachedAiColorsTheme = current
        cachedAiColors = resolved
        return resolved
    }

    private fun aiChipHeight(barHeight: Float): Float {
        val inset = barVerticalInset(barHeight)
        return (barHeight - 2f * inset).coerceAtLeast(dp(24f)).coerceAtMost(barHeight - dp(4f))
    }

    private fun maxAiScroll(): Float {
        val viewportW = (aiGeometry.chipsRight - aiGeometry.chipsLeft).coerceAtLeast(0f)
        return max(0f, aiContentWidth - viewportW)
    }

    private fun ensureAiChipMeasurements(suggestions: List<KeytaoCandidate>, barHeight: Float) {
        val chipH = aiChipHeight(barHeight)
        val measureKey = candidateRowMeasureKey(
            barHeight = barHeight,
            candidateFontScale = config.candidateFontScale,
            scaledDensity = resources.displayMetrics.scaledDensity,
            density = resources.displayMetrics.density,
        )
        if (cachedAiMeasureSuggestions == suggestions &&
            cachedAiMeasureKey == measureKey &&
            cachedAiMeasureChipH == chipH
        ) {
            return
        }
        val chipPadX = dp(9f)
        val chipGap = dp(6f)
        val trailingPad = dp(8f)
        val minChipW = dp(34f)
        val desiredPx = sp(20f * 0.86f * config.candidateFontScale * theme.candidateFontScale)
        textPaint.typeface = theme.typeface
        val fitted = KeytaoInkText.fitInBox(textPaint, desiredPx, chipH, maxFillRatio = 0.84f)
        textPaint.textSize = fitted.textSizePx
        val spaceW = textPaint.measureText(" ")
        val n = suggestions.size
        val widths = if (cachedAiMeasureWidths.size == n) cachedAiMeasureWidths else FloatArray(n)
        val wrongWidths = if (cachedAiMeasureWrongWidths.size == n) cachedAiMeasureWrongWidths else FloatArray(n)
        var sum = 0f
        for (i in 0 until n) {
            val candidate = suggestions[i]
            val wrong = candidate.replace
            val wrongPrefixW = if (wrong != null) textPaint.measureText(wrong) + spaceW else 0f
            wrongWidths[i] = wrongPrefixW
            val textW = wrongPrefixW + textPaint.measureText(candidate.text)
            val w = (kotlin.math.ceil(textW) + chipPadX * 2f).coerceAtLeast(minChipW)
            widths[i] = w
            sum += w
        }
        cachedAiMeasureSuggestions = suggestions
        cachedAiMeasureKey = measureKey
        cachedAiMeasureChipH = chipH
        cachedAiMeasureFittedSize = fitted.textSizePx
        cachedAiMeasureBaselineOffset = fitted.baselineOffsetPx
        cachedAiMeasureWidths = widths
        cachedAiMeasureWrongWidths = wrongWidths
        cachedAiMeasureContentWidth = sum + chipGap * (n - 1).coerceAtLeast(0) + trailingPad
    }

    private fun buildAiChipRects(
        barHeight: Float,
        geometry: AiRowGeometry,
        chipsMeasured: Boolean = false,
    ): List<AiChipRect> {
        val suggestions = aiRowModel.suggestions
        if (!geometry.visible || suggestions.isEmpty() || geometry.chipsRight <= geometry.chipsLeft + dp(2f)) {
            aiContentWidth = 0f
            aiActiveChipRects.clear()
            return aiActiveChipRects
        }
        if (!chipsMeasured) {
            ensureAiChipMeasurements(suggestions, barHeight)
        }
        val chipH = cachedAiMeasureChipH
        val chipTop = (barHeight - chipH) * 0.5f
        val chipBottom = chipTop + chipH
        val chipGap = dp(6f)
        val widths = cachedAiMeasureWidths
        aiContentWidth = cachedAiMeasureContentWidth
        val viewportW = (geometry.chipsRight - geometry.chipsLeft).coerceAtLeast(0f)
        aiRowModel.aiScrollX = aiRowModel.aiScrollX.coerceIn(0f, max(0f, aiContentWidth - viewportW))

        val selectedIdx = aiRowModel.highlightedIndex
        aiActiveChipRects.clear()
        var x = geometry.chipsLeft - aiRowModel.aiScrollX
        var poolIdx = 0
        for (position in suggestions.indices) {
            val candidate = suggestions[position]
            val w = widths[position]
            val drawLeft = x
            val drawRight = x + w
            x = drawRight + chipGap
            val hitLeft = max(drawLeft, geometry.chipsLeft)
            val hitRight = min(drawRight, geometry.chipsRight)
            if (hitRight <= hitLeft) continue
            val selected = candidate.index == selectedIdx
            val firstAccent = !selected && selectedIdx == null && position == 0
            val chip = if (poolIdx < aiChipRectPool.size) {
                aiChipRectPool[poolIdx].also {
                    it.candidate = candidate
                    it.position = position
                    it.selected = selected
                    it.isFirstAccent = firstAccent
                }
            } else {
                AiChipRect(
                    candidate = candidate,
                    position = position,
                    selected = selected,
                    isFirstAccent = firstAccent,
                ).also { aiChipRectPool.add(it) }
            }
            chip.drawingRect.set(drawLeft, chipTop, drawRight, chipBottom)
            chip.rect.set(hitLeft, chipTop, hitRight, chipBottom)
            aiActiveChipRects.add(chip)
            poolIdx++
        }
        return aiActiveChipRects
    }

    private fun findAiChip(x: Float, y: Float): AiChipRect? {
        for (i in aiChipRects.indices) {
            val chip = aiChipRects[i]
            if (chip.rect.contains(x, y)) return chip
        }
        return null
    }

    private fun barHasDynamicBackdrop(): Boolean =
        keyboardImage != null ||
            theme.keyboard.optString("backgroundImage").isNotEmpty() ||
            theme.backgroundGradient != null ||
            theme.keyboard.optString("backgroundTexture").isNotEmpty()

    private fun drawAiRow(canvas: Canvas, barHeight: Float) {
        val geometry = aiGeometry
        if (!geometry.visible) return
        val colors = aiRowColors()
        val centerY = barHeight * 0.5f

        if (geometry.showShadow) {
            val shadowW = dp(14f)
            val shadowLeft = geometry.areaLeft - shadowW
            val shadowColor = colors.shadowStart.toArgb()
            var shader = aiShadowShader
            if (shader == null ||
                aiShadowShaderWidth != shadowW ||
                aiShadowShaderColor != shadowColor
            ) {
                shader = LinearGradient(
                    0f,
                    0f,
                    shadowW,
                    0f,
                    Color.TRANSPARENT,
                    shadowColor,
                    Shader.TileMode.CLAMP,
                )
                aiShadowShader = shader
                aiShadowShaderWidth = shadowW
                aiShadowShaderColor = shadowColor
                aiShadowShaderLeft = Float.NaN
            }
            if (aiShadowShaderLeft != shadowLeft) {
                aiShadowMatrix.setTranslate(shadowLeft, 0f)
                shader.setLocalMatrix(aiShadowMatrix)
                aiShadowShaderLeft = shadowLeft
            }
            paint.style = Paint.Style.FILL
            paint.shader = shader
            canvas.drawRect(shadowLeft, 0f, geometry.areaLeft, barHeight, paint)
            paint.shader = null
        }

        if (geometry.opaqueBackdrop) {
            val topInset = if (candidateExpandRect != null) dp(2f) else 0f
            val bottom = barHeight - topInset
            val leftR = dp(10f).coerceAtMost((barHeight - topInset * 2f) * 0.45f)
            val rightR = if (candidateExpandRect != null) dp(8f).coerceAtMost(leftR) else 0f
            if (aiBackdropLeft != geometry.areaLeft ||
                aiBackdropTop != topInset ||
                aiBackdropRight != geometry.areaRight ||
                aiBackdropBottom != bottom ||
                aiBackdropLeftR != leftR ||
                aiBackdropRightR != rightR
            ) {
                aiBackdropRadii[0] = leftR
                aiBackdropRadii[1] = leftR
                aiBackdropRadii[2] = rightR
                aiBackdropRadii[3] = rightR
                aiBackdropRadii[4] = rightR
                aiBackdropRadii[5] = rightR
                aiBackdropRadii[6] = leftR
                aiBackdropRadii[7] = leftR
                aiTempRect.set(geometry.areaLeft, topInset, geometry.areaRight, bottom)
                aiBackdropPath.rewind()
                aiBackdropPath.addRoundRect(aiTempRect, aiBackdropRadii, Path.Direction.CW)
                aiBackdropLeft = geometry.areaLeft
                aiBackdropTop = topInset
                aiBackdropRight = geometry.areaRight
                aiBackdropBottom = bottom
                aiBackdropLeftR = leftR
                aiBackdropRightR = rightR
            }
            paint.style = Paint.Style.FILL
            paint.color = colors.overlayBackground.toArgb()
            canvas.drawPath(aiBackdropPath, paint)
        }

        // Sparkle handle (✦)
        if (geometry.handleRight > geometry.handleLeft) {
            val handleCenterX = (geometry.handleLeft + geometry.handleRight) * 0.5f
            if (pressedAiHandle) {
                paint.style = Paint.Style.FILL
                paint.color = Color.argb(26, colors.accent.red, colors.accent.green, colors.accent.blue)
                val vInset = barVerticalInset(barHeight)
                val hInset = dp(4f)
                aiTempRect.set(geometry.handleLeft + hInset, vInset, geometry.handleRight - hInset, barHeight - vInset)
                canvas.drawRoundRect(aiTempRect, dp(8f), dp(8f), paint)
            }
            val badgeSize = dp(18f).coerceAtMost(barHeight - dp(10f))
            val sparkleColor = if (aiRowModel.usesHabitSparkleColor) {
                AiCandidateRowModel.HABIT_SPARKLE_COLOR_ARGB
            } else {
                colors.accent.toArgb()
            }
            val phase = if (aiRowModel.shouldPulseSparkle(geometry.mode)) aiSparklePhase else null
            drawAiSparkle(canvas, handleCenterX, centerY, badgeSize, sparkleColor, phase)
        }

        // Suggestion chips
        if (geometry.chipsRight > geometry.chipsLeft + dp(2f) && aiChipRects.isNotEmpty()) {
            ensureAiChipMeasurements(aiRowModel.suggestions, barHeight)
            val chipH = cachedAiMeasureChipH
            val chipPadX = dp(9f)
            val chipRadius = clampedCornerRadius(dp(theme.candidateCornerRadiusDp.coerceIn(6f, 12f)), chipH * 2f, chipH)
            if (textPaint.typeface !== theme.typeface) textPaint.typeface = theme.typeface
            if (textPaint.textSize != cachedAiMeasureFittedSize) textPaint.textSize = cachedAiMeasureFittedSize
            if (textPaint.textAlign != Paint.Align.LEFT) textPaint.textAlign = Paint.Align.LEFT
            val baselineOffset = cachedAiMeasureBaselineOffset
            val wrongWidths = cachedAiMeasureWrongWidths

            val needsRightFade = (geometry.mode == AiRowMode.FREE_ROOM ||
                geometry.mode == AiRowMode.OVERLAY_EXPANDED ||
                geometry.mode == AiRowMode.OVERLAY_DRAGGING ||
                geometry.mode == AiRowMode.POST_COMMIT) &&
                maxAiScroll() > 1f &&
                aiRowModel.aiScrollX < maxAiScroll() - 1f
            val useAlphaLayerFade = needsRightFade && !geometry.opaqueBackdrop && barHasDynamicBackdrop()
            val layerSave = if (useAlphaLayerFade) {
                canvas.saveLayer(geometry.chipsLeft, 0f, geometry.chipsRight, barHeight, null)
            } else {
                canvas.save()
            }
            canvas.clipRect(geometry.chipsLeft, 0f, geometry.chipsRight, barHeight)
            for (i in aiChipRects.indices) {
                val chip = aiChipRects[i]
                val pressed = pressedAiChip?.candidate == chip.candidate && !aiDragging
                val strongSelected = chip.selected || pressed
                val bg = when {
                    strongSelected -> colors.selectedChipBackground
                    chip.isFirstAccent -> colors.firstChipBackground
                    else -> colors.chipBackground
                }
                val fg = when {
                    strongSelected -> colors.selectedChipForeground
                    chip.isFirstAccent -> colors.firstChipForeground
                    else -> colors.chipForeground
                }
                val border = when {
                    strongSelected -> colors.selectedChipBorder
                    chip.isFirstAccent -> colors.firstChipBorder
                    else -> colors.chipBorder
                }

                paint.style = Paint.Style.FILL
                paint.color = bg.toArgb()
                canvas.drawRoundRect(chip.drawingRect, chipRadius, chipRadius, paint)
                if (border != null && border.alpha >= 16) {
                    val strokeW = max(
                        1f,
                        dp(
                            when {
                                strongSelected -> theme.candidateSelectedBorderWidthDp
                                chip.isFirstAccent -> 1f
                                else -> theme.candidateBorderWidthDp
                            },
                        ),
                    )
                    paint.style = Paint.Style.STROKE
                    paint.strokeWidth = strokeW
                    paint.color = border.toArgb()
                    val halfStroke = strokeW * 0.5f
                    aiTempRect.set(
                        chip.drawingRect.left + halfStroke,
                        chip.drawingRect.top + halfStroke,
                        chip.drawingRect.right - halfStroke,
                        chip.drawingRect.bottom - halfStroke,
                    )
                    canvas.drawRoundRect(aiTempRect, chipRadius, chipRadius, paint)
                }

                val baselineY = chip.drawingRect.centerY() + baselineOffset
                var textX = chip.drawingRect.left + chipPadX
                val wrong = chip.candidate.replace
                if (wrong != null) {
                    textPaint.color = Color.argb(150, fg.red, fg.green, fg.blue)
                    textPaint.isStrikeThruText = true
                    canvas.drawText(wrong, textX, baselineY, textPaint)
                    textPaint.isStrikeThruText = false
                    textX += if (chip.position < wrongWidths.size) wrongWidths[chip.position] else 0f
                }
                textPaint.color = fg.toArgb()
                canvas.drawText(chip.candidate.text, textX, baselineY, textPaint)
            }

            if (needsRightFade) {
                val fadeW = min(dp(18f), (geometry.chipsRight - geometry.chipsLeft) * 0.25f)
                val fadeLeft = geometry.chipsRight - fadeW
                val fadeEndColor = when {
                    useAlphaLayerFade -> Color.BLACK
                    geometry.opaqueBackdrop -> colors.overlayBackground.toArgb()
                    else -> colors.postCommitBackground.toArgb()
                }
                var shader = aiFadeShader
                if (shader == null ||
                    aiFadeShaderLeft != fadeLeft ||
                    aiFadeShaderRight != geometry.chipsRight ||
                    aiFadeShaderColor != fadeEndColor
                ) {
                    shader = LinearGradient(
                        fadeLeft,
                        0f,
                        geometry.chipsRight,
                        0f,
                        Color.TRANSPARENT,
                        fadeEndColor,
                        Shader.TileMode.CLAMP,
                    )
                    aiFadeShader = shader
                    aiFadeShaderLeft = fadeLeft
                    aiFadeShaderRight = geometry.chipsRight
                    aiFadeShaderColor = fadeEndColor
                }
                paint.style = Paint.Style.FILL
                if (useAlphaLayerFade) paint.xfermode = aiFadeXfermode
                paint.shader = shader
                canvas.drawRect(fadeLeft, 0f, geometry.chipsRight, barHeight, paint)
                paint.shader = null
                if (useAlphaLayerFade) paint.xfermode = null
            }
            canvas.restoreToCount(layerSave)
        }

        // Post-commit close button (×)
        if (geometry.mode == AiRowMode.POST_COMMIT && geometry.closeRight > geometry.closeLeft) {
            val closeW = geometry.closeRight - geometry.closeLeft
            val closeCenterX = (geometry.closeLeft + geometry.closeRight) * 0.5f
            if (pressedAiClose) {
                val hInset = dp(4f)
                val vInset = barVerticalInset(barHeight)
                aiTempRect2.set(geometry.closeLeft + hInset, vInset, geometry.closeRight - hInset, barHeight - vInset)
                drawToolbarSurface(canvas, aiTempRect2, pressed = true)
            }
            val iconSize = minOf(dp(18f), closeW * 0.55f, barControlHeight(barHeight) * 0.65f)
            drawIcon(
                canvas = canvas,
                glyph = KeytaoTablerIcons.X,
                x = closeCenterX,
                y = centerY,
                size = iconSize,
                color = colors.closeForeground.toArgb(),
                fallback = KeytaoTablerIcons.FALLBACK_X,
            )
        }
    }

    private fun cancelAiWidthAnimator(clearAnimatedWidth: Boolean = true) {
        val anim = aiWidthAnimator
        aiWidthAnimator = null
        if (clearAnimatedWidth) {
            aiAnimatedWidthPx = null
        }
        anim?.cancel()
    }

    private fun animateAiOverlayWidth(fromWidth: Float, toWidth: Float) {
        cancelAiWidthAnimator(clearAnimatedWidth = false)
        val animEnabled = if (Build.VERSION.SDK_INT >= 26) {
            ValueAnimator.areAnimatorsEnabled()
        } else {
            android.provider.Settings.Global.getFloat(
                context.contentResolver,
                android.provider.Settings.Global.ANIMATOR_DURATION_SCALE,
                1f,
            ) != 0f
        }
        if (!animEnabled || abs(toWidth - fromWidth) < 1f) {
            aiAnimatedWidthPx = null
            rebuildInteractiveRects()
            invalidate()
            return
        }
        aiAnimatedWidthPx = fromWidth
        aiWidthAnimator = ValueAnimator.ofFloat(fromWidth, toWidth).apply {
            duration = AiCandidateRowModel.ANIMATION_DURATION_MS
            interpolator = android.view.animation.DecelerateInterpolator()
            addUpdateListener { anim ->
                aiAnimatedWidthPx = anim.animatedValue as Float
                refreshAiOverlayGeometryFrame()
                postInvalidateOnAnimation()
            }
            addListener(object : android.animation.AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: android.animation.Animator) {
                    if (aiWidthAnimator === animation) {
                        aiWidthAnimator = null
                        aiAnimatedWidthPx = null
                        rebuildInteractiveRects()
                        invalidate()
                    }
                }
            })
            start()
        }
    }

    private fun resetAiTouch(cancelled: Boolean) {
        longPressHandler.removeCallbacks(aiChipLongPressRunnable)
        aiLongPressConsumed = false
        if (cancelled) {
            cancelAiWidthAnimator()
        }
        if (aiTouchOwner == AiTouchOwner.NONE && !aiRowModel.pointerActive) return
        aiTouchOwner = AiTouchOwner.NONE
        aiDragging = false
        pressedAiChip = null
        pressedAiHandle = false
        pressedAiClose = false
        if (cancelled) {
            aiRowModel.cancelHandleDrag()
            aiRowModel.cancelAreaDrag()
        }
        aiRowModel.endAiTouch(
            nowMs = SystemClock.uptimeMillis(),
            rowWidth = candidateViewport.width(),
            candidatesContentWidth = aiBaseCandidateContentWidth,
        )
    }

    private fun drawCandidateMenu(
        canvas: Canvas,
        menu: CandidateMenuState,
    ) {
        val codeRect = candidateMenuActionRects.firstOrNull { it.action == "close" }?.rect ?: return
        paint.style = Paint.Style.FILL
        paint.color = theme.keyBackground.toArgb()
        canvas.drawRoundRect(codeRect, dp(candidateCornerRadiusDp()), dp(candidateCornerRadiusDp()), paint)
        val padding = dp(7f)
        textPaint.textAlign = Paint.Align.LEFT
        fitTextSize(sp(candidateLabelSizeSp()), codeRect.height())
        textPaint.color = theme.keyForeground.toArgb()
        canvas.save()
        canvas.clipRect(codeRect)
        canvas.drawText(
            TextUtils.ellipsize(menu.label, textPaint, (codeRect.width() - 2 * padding).coerceAtLeast(0f), TextUtils.TruncateAt.END).toString(),
            codeRect.left + padding,
            codeRect.centerY() + textBaselineOffset(textPaint),
            textPaint,
        )
        canvas.restore()
        for ((action, rect) in candidateMenuActionRects.drop(1)) {
            val pressed = pressedCandidateMenuAction?.action == action
            paint.style = Paint.Style.FILL
            if (pressed) {
                paint.color = theme.keySelectedBackground.toArgb()
                canvas.drawRoundRect(rect, dp(candidateCornerRadiusDp()), dp(candidateCornerRadiusDp()), paint)
            } else if (action == "forget_habit") {
                paint.color = theme.keyBackground.toArgb()
                canvas.drawRoundRect(rect, dp(candidateCornerRadiusDp()), dp(candidateCornerRadiusDp()), paint)
            }
            val color = if (pressed) theme.keySelectedForeground else theme.keyForeground
            if (action == "forget_habit") {
                textPaint.typeface = theme.typeface
                textPaint.textAlign = Paint.Align.CENTER
                fitTextSize(sp(candidateLabelSizeSp()), rect.height())
                textPaint.color = color.toArgb()
                canvas.drawText(
                    "忘记",
                    rect.centerX(),
                    rect.centerY() + textBaselineOffset(textPaint),
                    textPaint,
                )
                continue
            }
            val glyph = when (action) {
                "pin_candidate" -> "\uec9c"
                "hide_candidate" -> "\uecf0"
                "delete" -> "\ueb41"
                "edit_code_order" -> "\ueb04"
                "insert_code_word" -> "\ueed0"
                else -> continue
            }
            drawIcon(
                canvas, glyph, rect.centerX(), rect.centerY(),
                minOf(dp(20f), rect.width(), rect.height()), color.toArgb(),
                fallback = KeytaoTablerIcons.candidateMenuFallback(action),
            )
        }
    }

    private fun candidateMenuActionLabel(action: String): String = when (action) {
        "pin_candidate" -> "置顶候选词"
        "hide_candidate" -> "隐藏候选词"
        "delete" -> "删除用户词"
        "edit_code_order" -> "编辑词条"
        "insert_code_word" -> "插入词条"
        "forget_habit" -> "忘记"
        else -> "关闭候选操作"
    }

    private fun rebuildCandidateMenuLayout(
        barHeight: Float,
        leftPadding: Float,
        barEffectiveWidth: Float = width.toFloat(),
    ) {
        val menu = candidateMenu ?: run {
            candidateMenuActionRects = emptyList()
            return
        }
        val gap = dp(panelGapDp).coerceAtLeast(dp(4f))
        val inset = barVerticalInset(barHeight)
        val top = inset
        val bottom = barHeight - inset
        val buttons = menu.actions
        textPaint.typeface = theme.typeface
        fitTextSize(sp(candidateLabelSizeSp()), (bottom - top).coerceAtLeast(1f))
        val buttonWidth = if (buttons == listOf("forget_habit")) {
            val minLabelW = max(dp(56f), kotlin.math.ceil(textPaint.measureText("忘记")) + dp(24f))
            min(minLabelW, ((barEffectiveWidth - 2 * leftPadding) * 0.45f).coerceAtLeast(0f))
        } else {
            min(dp(48f), ((barEffectiveWidth - 2 * leftPadding) / (buttons.size + 2)).coerceAtLeast(0f))
        }
        val maxCodeWidth = barEffectiveWidth - 2 * leftPadding - buttons.size * buttonWidth - gap / 2f
        val codeWidth = min(maxCodeWidth, kotlin.math.ceil(textPaint.measureText(menu.label)) + dp(14f)).coerceAtLeast(0f)
        val codeRight = leftPadding + codeWidth + gap / 2f
        val actions = mutableListOf(
            CandidateMenuActionRect(
                "close",
                RectF(leftPadding, top, leftPadding + codeWidth, bottom),
            )
        )
        buttons.forEachIndexed { index, action ->
            val left = codeRight + index * buttonWidth
            actions += CandidateMenuActionRect(
                action,
                RectF(left + gap / 2f, top, left + buttonWidth, bottom),
            )
        }
        candidateMenuActionRects = actions
    }

    private fun activateCandidateMenuAction(action: String) {
        val menu = candidateMenu ?: return
        candidateMenu = null
        when (action) {
            "pin_candidate", "hide_candidate", "edit_code_order", "insert_code_word" -> menu.target?.let {
                listener?.onCandidateWordAction(menu.globalIndex, it, action)
            }
            "forget_habit" -> {
                performConfiguredSelectionFeedback(playSound = false)
                listener?.onForgetHabitSuggestion(menu.text)
            }
            "delete" -> {
                val sameRow = panelCandidateGlobalIndex(menu.pageIndex) == menu.globalIndex &&
                    state.candidates.getOrNull(menu.pageIndex)?.text == menu.text &&
                    (menu.target == null || menu.target == listener?.candidateWordTarget(menu.globalIndex))
                if (!sameRow || listener?.onDeleteCandidate(menu.pageIndex) != true) {
                    candidateMenu = menu.copy(deletionUnavailable = true).takeIf { it.actions.isNotEmpty() }
                }
                performConfiguredSelectionFeedback(playSound = false)
            }
        }
        rebuildInteractiveRects()
        invalidate()
    }

    private fun drawBackspaceDeletionPreview(canvas: Canvas) {
        val deleted = backspacePreviewText?.takeIf(String::isNotEmpty) ?: return
        val rect = backspacePreviewRect ?: return
        drawSurfaceShadow(canvas, rect, backspacePreviewPressed, candidateCornerRadiusDp())
        paint.style = Paint.Style.FILL
        paint.color = if (backspacePreviewPressed) {
            theme.candidateSelectedBackground.toArgb()
        } else {
            keyBackgroundColor()
        }
        canvas.drawRoundRect(rect, dp(candidateCornerRadiusDp()), dp(candidateCornerRadiusDp()), paint)
        textPaint.textAlign = Paint.Align.CENTER
        fitTextSize(sp(candidateLabelSizeSp()), rect.height())
        textPaint.color = if (backspacePreviewPressed) {
            theme.candidateSelectedForeground.toArgb()
        } else {
            theme.keyForeground.toArgb()
        }
        val text = fittedBackspacePreviewText(
            deleted,
            (rect.width() - 2f * dp(KeytaoImeInteractionTuning.BACKSPACE_PREVIEW_TEXT_HORIZONTAL_PADDING_DP))
                .coerceAtLeast(0f),
        )
        canvas.drawText(
            text,
            rect.centerX(),
            rect.centerY() + textBaselineOffset(textPaint),
            textPaint,
        )
        backspacePreviewDismissRect?.let { dismissRect ->
            drawBannerBackButton(canvas, dismissRect, backspacePreviewDismissPressed)
        }
    }

    private fun drawBannerBackButton(canvas: Canvas, rect: RectF, pressed: Boolean) {
        drawToolbarSurface(canvas, rect, pressed)
        val color = toolbarForegroundColor(pressed = pressed, active = false)
        drawToolbarIcon(canvas, ToolbarIcon.BACK, rect, color, fallbackLabel = KeytaoTablerIcons.FALLBACK_CHEVRON_LEFT)
    }

    private fun fittedBackspacePreviewText(deleted: String, availableWidth: Float): String {
        val iterator = BreakIterator.getCharacterInstance(Locale.ROOT).apply { setText(deleted) }
        val graphemes = buildList {
            var start = iterator.first()
            var end = iterator.next()
            while (end != BreakIterator.DONE) {
                add(deleted.substring(start, end))
                start = end
                end = iterator.next()
            }
        }
        val prefix = if (backspacePreviewPendingSelection) "将删除 ${graphemes.size} 字：" else "已删除 ${graphemes.size} 字："
        val suffix = if (backspacePreviewPendingSelection) " · 抬手删除" else " · 点按恢复"
        var tailCount = min(graphemes.size, KeytaoImeInteractionTuning.BACKSPACE_PREVIEW_MAX_TAIL_GRAPHEMES)
        while (tailCount >= 0) {
            val tail = graphemes.takeLast(tailCount).joinToString("")
            val text = "$prefix${if (tailCount < graphemes.size) "…" else ""}$tail$suffix"
            if (textPaint.measureText(text) <= availableWidth) return text
            tailCount -= 1
        }
        return "…".takeIf { textPaint.measureText(it) <= availableWidth }.orEmpty()
    }

    private fun drawCandidateExpandButton(canvas: Canvas, rect: RectF) {
        drawToolbarSurface(canvas, rect, candidateExpandPressed)
        val color = toolbarForegroundColor(pressed = candidateExpandPressed, active = false)
        val glyph = if (candidatePanelExpanded) KeytaoTablerIcons.CHEVRON_UP else KeytaoTablerIcons.CHEVRON_DOWN
        val fallback = if (candidatePanelExpanded) KeytaoTablerIcons.FALLBACK_CHEVRON_UP else KeytaoTablerIcons.FALLBACK_CHEVRON_DOWN
        drawIcon(canvas, glyph, rect.centerX(), rect.centerY(), minOf(dp(20f), rect.width(), rect.height()), color, fallback)
    }

    private fun drawHandwritingBackButton(canvas: Canvas, rect: RectF) {
        drawToolbarSurface(canvas, rect, handwritingBackPressed)
        val surfaceBg = KeytaoColorMath.compositeOver(
            theme.toolbar.themeColor(if (handwritingBackPressed) "pressedBackground" else "buttonBackground").toRgba(),
            effectiveCandidateBarBackgroundRgba(),
        )
        val color = readableAccentArgb(surfaceBg)
        val iconSize = minOf(dp(HANDWRITING_TOGGLE_ICON_SIZE_DP), rect.width() - dp(8f), rect.height() - dp(6f))
            .coerceAtLeast(dp(14f))
        KeytaoTablerIcons.drawHandwritingToggleIcon(
            canvas = canvas,
            minimize = true,
            cx = rect.centerX(),
            cy = rect.centerY(),
            sizePx = iconSize,
            color = color,
        )
    }

    private fun drawExpandedCandidatePanel(canvas: Canvas) {
        val panelHeight = expandedCandidatePanelHeight()
        if (panelHeight <= 0f) return

        val top = dp(config.candidateBarHeightDp)
        val bottom = keyboardBottom()
        val visibleRect = RectF(0f, top, width.toFloat(), bottom)
        val fillRect = RectF(0f, top, width.toFloat(), height.toFloat())
        val items = expandedCandidateItems()

        drawContentLayer(canvas, top) {
            paint.style = Paint.Style.FILL
            paint.color = if (functionPanelActive) theme.keyboard.themeColor("pageBackground").toArgb()
                else theme.candidateBar.themeColor("expandedBackground").toArgb()
            canvas.drawRect(fillRect, paint)
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = max(1f, dp(1f))
            paint.color = theme.panelBorder.toArgb()
            canvas.drawLine(0f, top, width.toFloat(), top, paint)

            canvas.save()
            canvas.clipRect(visibleRect)
            if (items.isEmpty()) {
                textPaint.textAlign = Paint.Align.CENTER
                fitTextSize(sp(labelSizeSp), panelHeight)
                textPaint.color = theme.commentColor.toArgb()
                val message = when {
                    clipboardItemsLoading -> "正在读取剪贴板"
                    rimeOptionsLoading && rimePanelOpen -> "正在加载输入方案和选项"
                    expandedCandidatesLoading && functionPanelActive -> "正在加载功能"
                    expandedCandidatesLoading -> "正在加载候选"
                    functionPanelActive && functionPanelMode == FunctionPanelMode.CLIPBOARD -> "剪贴板为空"
                    functionPanelActive -> "暂无功能项"
                    else -> "没有更多候选"
                }
                canvas.drawText(message, width / 2f, top + panelHeight / 2f + textBaselineOffset(textPaint), textPaint)
            }
            for (surface in expandedChoiceGroupSurfaces) {
                drawRimeChoiceGroupSurface(canvas, surface)
            }
            val stacked = items.any { belowComment(it) != null }
            for (item in items) {
                expandedCandidateDrawingRects[item.index]?.let { rect ->
                    val pressed = pressedExpandedCandidate?.index == item.index && expandedTouchActive && !expandedDragging
                    drawCandidateOption(canvas, item, rect, pressed = pressed, stacked = stacked)
                }
            }
            canvas.restore()
        }
        drawVerticalScrollIndicator(
            canvas,
            top,
            bottom,
            expandedCandidateContentHeight,
            expandedCandidateScrollY,
            VerticalScrollSurface.EXPANDED_PANEL,
        )
    }

    private fun rebuildExpandedCandidateLayout() {
        val panelHeight = expandedCandidatePanelHeight()
        if (panelHeight <= 0f) return
        val top = dp(config.candidateBarHeightDp)
        val bottom = keyboardBottom()
        val items = expandedCandidateItems()
        val visualScrollY = expandedCandidateVisualScrollY()
        if (functionPanelActive && functionPanelMode == FunctionPanelMode.SETTINGS) {
            rebuildSettingsPanelLayout(panelHeight, top, bottom, visualScrollY, items)
            return
        }
        val gap = dp(7f)
        val left = gap * 1.5f
        val right = width - left
        val columns = panelColumns(if (functionPanelActive) functionPanelMode else FunctionPanelMode.RIME)
        val stacked = columns == null && items.any { belowComment(it) != null }
        val defaultRowHeight = dp(
            when (columns) {
                4 -> 52f
                1 -> config.clipboardRowHeightDp
                else -> if (stacked) stackedCandidateHeightDp else 36f
            }
        )
        val cellWidth = columns?.let { columnCount ->
            (right - left - gap * (columnCount - 1)) / columnCount
        }
        val structuredRime = functionPanelActive && functionPanelMode == FunctionPanelMode.RIME
        var x = left
        var y = top + gap - visualScrollY
        var contentBottom = top + gap
        val nextRects = mutableListOf<CandidateRect>()
        val nextClipboardDeleteRects = mutableListOf<ClipboardDeleteRect>()
        val drawingRects = mutableMapOf<Int, RectF>()
        val nextChoiceGroupSurfaces = mutableListOf<ChoiceGroupSurface>()
        val nextSegmentedOptionIndexes = mutableSetOf<Int>()
        val choiceTitleColumnWidth = if (structuredRime) {
            val choiceTitles = buildList {
                var seenGroup = 0
                for (entry in items) {
                    if (entry.style == PanelItemStyle.RADIO_OPTION && entry.radioGroupId > 0 && entry.radioGroupId != seenGroup) {
                        seenGroup = entry.radioGroupId
                        if (entry.radioGroupTitle.isNotBlank()) add(entry.radioGroupTitle)
                    }
                }
            }
            fitTextSize(sp(panelSecondaryTextSizeSp()), dp(KeytaoRimeSwitchPanel.CHOICE_WRAPPED_TITLE_HEIGHT_DP))
            KeytaoRimeSwitchPanel.choiceTitleColumnWidth(
                titles = choiceTitles,
                availableWidth = (right - left).coerceAtLeast(0f),
                measureTitle = { title -> textPaint.measureText(title) },
            )
        } else {
            0f
        }
        var pendingRowHeight = 0f
        var index = 0
        while (index < items.size) {
            val item = items[index]
            if (structuredRime && item.style == PanelItemStyle.RADIO_OPTION) {
                val groupId = item.radioGroupId
                val groupTitle = item.radioGroupTitle
                val groupStart = index
                while (index < items.size &&
                    items[index].style == PanelItemStyle.RADIO_OPTION &&
                    items[index].radioGroupId == groupId
                ) {
                    index++
                }
                val groupItems = items.subList(groupStart, index)
                if (x > left) {
                    x = left
                    y += (if (pendingRowHeight > 0f) pendingRowHeight else dp(KeytaoRimeSwitchPanel.TOGGLE_ROW_HEIGHT_DP)) + gap
                    pendingRowHeight = 0f
                }
                val availableChoiceWidth = (right - left).coerceAtLeast(0f)
                val resolvedTitleColumnWidth = if (groupId < 0) {
                    fitTextSize(sp(panelSecondaryTextSizeSp()), dp(KeytaoRimeSwitchPanel.CHOICE_WRAPPED_TITLE_HEIGHT_DP))
                    KeytaoRimeSwitchPanel.choiceTitleColumnWidth(
                        titles = listOfNotNull(groupTitle.takeIf(String::isNotBlank)),
                        availableWidth = availableChoiceWidth,
                        measureTitle = { title -> textPaint.measureText(title) },
                    )
                } else {
                    choiceTitleColumnWidth
                }
                fitTextSize(sp(panelSecondaryTextSizeSp()), dp(KeytaoRimeSwitchPanel.RADIO_ROW_HEIGHT_DP))
                val groupLayout = KeytaoRimeSwitchPanel.layoutChoiceGroup(
                    title = groupTitle,
                    labels = groupItems.map { it.text },
                    availableWidth = availableChoiceWidth,
                    titleColumnWidth = resolvedTitleColumnWidth,
                    titleGap = dp(KeytaoRimeSwitchPanel.CHOICE_TITLE_GAP_DP),
                    rowHeight = dp(KeytaoRimeSwitchPanel.RADIO_ROW_HEIGHT_DP),
                    trackPadding = dp(KeytaoRimeSwitchPanel.CHOICE_TRACK_PADDING_DP),
                    segmentGap = dp(KeytaoRimeSwitchPanel.CHOICE_SEGMENT_GAP_DP),
                    segmentHorizontalPadding = dp(KeytaoRimeSwitchPanel.CHOICE_SEGMENT_HORIZONTAL_PADDING_DP),
                    wrappedTitleHeight = dp(KeytaoRimeSwitchPanel.CHOICE_WRAPPED_TITLE_HEIGHT_DP),
                    wrappedTitleGap = dp(KeytaoRimeSwitchPanel.CHOICE_WRAPPED_TITLE_GAP_DP),
                    wrappedCellGap = gap,
                    wrappedHorizontalChrome = dp(KeytaoRimeSwitchPanel.RADIO_HORIZONTAL_CHROME_DP),
                    wrappedMinCellWidth = dp(KeytaoRimeSwitchPanel.RADIO_MIN_CELL_WIDTH_DP),
                    measureChoice = { label -> textPaint.measureText(label) },
                )
                val groupBottom = y + groupLayout.totalHeight
                if (groupBottom >= top && y <= bottom) {
                    val titleRect = RectF(
                        left + groupLayout.titleLeft,
                        y + groupLayout.titleTop,
                        left + groupLayout.titleLeft + groupLayout.titleWidth,
                        y + groupLayout.titleTop + groupLayout.titleHeight,
                    )
                    val trackRect = if (groupLayout.inlineTitle && groupLayout.trackWidth > 0f) {
                        RectF(
                            left + groupLayout.trackLeft,
                            y + groupLayout.trackTop,
                            left + groupLayout.trackLeft + groupLayout.trackWidth,
                            y + groupLayout.trackTop + groupLayout.trackHeight,
                        )
                    } else {
                        null
                    }
                    if (groupTitle.isNotBlank() || trackRect != null) {
                        nextChoiceGroupSurfaces += ChoiceGroupSurface(
                            title = groupTitle,
                            titleRect = titleRect,
                            trackRect = trackRect,
                        )
                    }
                }
                for (placement in groupLayout.cells) {
                    val groupItem = groupItems[placement.index]
                    val rect = RectF(
                        left + placement.left,
                        y + placement.top,
                        left + placement.left + placement.width,
                        y + placement.top + placement.height,
                    )
                    if (rect.bottom >= top && rect.top <= bottom) {
                        drawingRects[groupItem.index] = rect
                        if (groupLayout.inlineTitle) {
                            nextSegmentedOptionIndexes += groupItem.index
                        }
                        val clippedRect = clipToExpandedPanel(rect, top, bottom)
                        if (groupItem.command != null && clippedRect != null) {
                            nextRects += CandidateRect(
                                index = groupItem.index,
                                rect = clippedRect,
                                global = false,
                                command = groupItem.command,
                                label = KeytaoRimeSwitchPanel.choiceAccessibilityLabel(groupTitle, groupItem.text),
                                comment = groupItem.comment,
                                drawingRect = rect,
                                selected = groupItem.selected,
                                checked = groupItem.selected,
                            )
                        }
                    }
                }
                contentBottom = max(contentBottom, groupBottom + visualScrollY)
                x = left
                y = groupBottom + gap
                continue
            }
            val chipWidth: Float
            val itemRowHeight: Float
            if (structuredRime) {
                when (item.style) {
                    PanelItemStyle.SECTION -> {
                        if (x > left) {
                            x = left
                            y += dp(44f) + gap
                        }
                        chipWidth = right - left
                        itemRowHeight = dp(28f)
                    }
                    PanelItemStyle.SCHEMA, PanelItemStyle.OPTION -> {
                        chipWidth = (right - left - gap) / 2f
                        itemRowHeight = dp(
                            if (item.style == PanelItemStyle.OPTION) KeytaoRimeSwitchPanel.TOGGLE_ROW_HEIGHT_DP else 44f,
                        )
                    }
                    PanelItemStyle.SLIDER -> {
                        if (x > left) {
                            x = left
                            y += dp(44f) + gap
                        }
                        chipWidth = right - left
                        itemRowHeight = dp(56f)
                    }
                    PanelItemStyle.SWATCHES -> {
                        if (x > left) {
                            x = left
                            y += dp(44f) + gap
                        }
                        chipWidth = right - left
                        itemRowHeight = dp(44f)
                    }
                    else -> {
                        chipWidth = right - left
                        itemRowHeight = defaultRowHeight
                    }
                }
            } else if (columns == 1 && cellWidth != null) {
                chipWidth = cellWidth
                itemRowHeight = if (item.style == PanelItemStyle.MEDIA) defaultRowHeight * 2 else defaultRowHeight
            } else if (columns != null && cellWidth != null) {
                val column = index % columns
                val row = index / columns
                x = left + column * (cellWidth + gap)
                y = top + gap + row * (defaultRowHeight + gap) - visualScrollY
                chipWidth = cellWidth
                itemRowHeight = defaultRowHeight
            } else {
                chipWidth = candidateWidth(item, stacked).coerceAtLeast(dp(56f)).coerceAtMost(right - left)
                if (x + chipWidth > right && x > left) {
                    x = left
                    y += defaultRowHeight + gap
                }
                itemRowHeight = defaultRowHeight
            }
            val rect = RectF(x, y, x + chipWidth, y + itemRowHeight)
            if (rect.bottom >= top && rect.top <= bottom) {
                drawingRects[item.index] = rect
                val hitRect = clipToExpandedPanel(
                    if (item.clipboardKey != null) {
                        RectF(rect.left, rect.top, rect.right - dp(config.clipboardDeleteHitWidthDp + 64f), rect.bottom)
                    } else {
                        rect
                    },
                    top,
                    bottom,
                )
                if (hitRect != null && item.style != PanelItemStyle.SECTION && item.style != PanelItemStyle.EMPTY &&
                    (!structuredRime || item.command != null)
                ) {
                    val isRimeToggle = structuredRime && item.style == PanelItemStyle.OPTION
                    nextRects += CandidateRect(
                        index = item.index,
                        rect = hitRect,
                        global = item.global,
                        command = item.command,
                        label = when {
                            item.global -> item.text
                            isRimeToggle -> item.label
                            else -> listOf(item.label, item.text).filter(String::isNotBlank).joinToString(" ")
                        },
                        comment = item.comment,
                        clipboardKey = item.clipboardKey,
                        drawingRect = rect,
                        selected = if (isRimeToggle) false else item.selected,
                        checked = if (isRimeToggle) item.selected else null,
                    )
                }
                item.clipboardKey?.let { clipboardKey ->
                    clipToExpandedPanel(
                        RectF(rect.right - dp(config.clipboardDeleteHitWidthDp), rect.top, rect.right, rect.bottom),
                        top,
                        bottom,
                    )?.let { deleteRect ->
                        nextClipboardDeleteRects += ClipboardDeleteRect(
                            clipboardKey,
                            deleteRect,
                            item.style == PanelItemStyle.MEDIA,
                        )
                    }
                    if (hitRect != null) {
                        clipToExpandedPanel(
                            RectF(hitRect.right, rect.top, rect.right - dp(config.clipboardDeleteHitWidthDp), rect.bottom),
                            top,
                            bottom,
                        )?.let { pinRect ->
                            nextClipboardDeleteRects += ClipboardDeleteRect(
                                clipboardKey,
                                pinRect,
                                item.style == PanelItemStyle.MEDIA,
                                pin = true,
                            )
                        }
                    }
                }
            }
            contentBottom = max(contentBottom, rect.bottom + visualScrollY)
            if (structuredRime) {
                when (item.style) {
                    PanelItemStyle.SCHEMA, PanelItemStyle.OPTION -> {
                        if (x > left) {
                            x = left
                            y = rect.bottom + gap
                            pendingRowHeight = 0f
                        } else {
                            x = rect.right + gap
                            pendingRowHeight = itemRowHeight
                        }
                    }
                    else -> {
                        x = left
                        y = rect.bottom + gap
                        pendingRowHeight = 0f
                    }
                }
            } else if (columns == 1) {
                x = left
                y = rect.bottom + gap
            } else if (columns == null) {
                x = rect.right + gap
            }
            index++
        }
        expandedCandidateContentHeight = (contentBottom - top + gap).coerceAtLeast(panelHeight)
        expandedCandidateRects = nextRects
        clipboardDeleteRects = nextClipboardDeleteRects
        expandedCandidateDrawingRects = drawingRects
        expandedChoiceGroupSurfaces = nextChoiceGroupSurfaces
        expandedSegmentedOptionIndexes = nextSegmentedOptionIndexes
        val previousScrollY = expandedCandidateScrollY
        coerceExpandedCandidateScroll()
        if (expandedCandidateScrollY != previousScrollY) {
            rebuildExpandedCandidateLayout()
        }
    }

    private fun rebuildSettingsPanelLayout(
        panelHeight: Float,
        top: Float,
        bottom: Float,
        visualScrollY: Float,
        items: List<CandidateDrawItem>,
    ) {
        val left = dp(SettingsPanelLayout.horizontalPaddingDp)
        val right = width - left
        var y = top - visualScrollY
        var contentBottom = top
        val nextRects = mutableListOf<CandidateRect>()
        val drawingRects = mutableMapOf<Int, RectF>()
        val footerItems = items.filter(::isSettingsFooterItem)
        val footerGap = dp(SettingsPanelLayout.footerGapDp)
        val availableFooterWidth = (right - left).coerceAtLeast(0f)
        val naturalFooterWidths = footerItems.map(::settingsFooterChipWidth)
        val naturalFooterTotal = naturalFooterWidths.sum() + footerGap * (footerItems.size - 1).coerceAtLeast(0)
        val footerWidths = if (naturalFooterTotal <= availableFooterWidth) {
            naturalFooterWidths
        } else {
            val splitWidth = ((availableFooterWidth - footerGap * (footerItems.size - 1).coerceAtLeast(0)) /
                footerItems.size.coerceAtLeast(1)).coerceAtLeast(0f)
            footerItems.map { splitWidth }
        }
        val footerStartX = if (naturalFooterTotal <= availableFooterWidth) {
            right - naturalFooterTotal
        } else {
            left
        }
        var footerRowTop = 0f

        items.forEachIndexed { index, item ->
            val isFooter = isSettingsFooterItem(item)
            val rowTop: Float
            val rowBottom: Float
            val drawingRect: RectF
            if (item.style == PanelItemStyle.SECTION) {
                if (index > 0) y += dp(SettingsPanelLayout.sectionTopSpacingDp)
                rowTop = y
                rowBottom = rowTop + dp(SettingsPanelLayout.sectionHeightDp)
                drawingRect = RectF(left, rowTop, right, rowBottom)
                y = rowBottom
            } else if (isFooter) {
                val footerIndex = footerItems.indexOfFirst { it.index == item.index }.coerceAtLeast(0)
                if (footerIndex == 0) footerRowTop = y
                rowTop = footerRowTop
                rowBottom = rowTop + dp(SettingsPanelLayout.rowHeightDp)
                val chipTop = rowTop + (dp(SettingsPanelLayout.rowHeightDp) - dp(SettingsPanelLayout.footerChipHeightDp)) / 2f
                val chipLeft = footerStartX + footerWidths.take(footerIndex).sum() + footerGap * footerIndex
                drawingRect = RectF(
                    chipLeft,
                    chipTop,
                    chipLeft + footerWidths.getOrElse(footerIndex) { 0f },
                    chipTop + dp(SettingsPanelLayout.footerChipHeightDp),
                )
                if (footerIndex == footerItems.lastIndex) y = rowBottom
            } else if (item.style == PanelItemStyle.COLOR_PREVIEW) {
                // Pinned to the panel bottom: 取消 / 确定 can never scroll out of reach.
                rowBottom = bottom
                rowTop = bottom - dp(SettingsPanelLayout.rowHeightDp)
                drawingRect = RectF(left, rowTop, right, rowBottom)
            } else {
                if (isColorPickerStyle(item.style)) y += dp(SettingsPanelLayout.pickerRowGapDp)
                rowTop = y
                val rowHeight = when (item.style) {
                    PanelItemStyle.SLIDER -> dp(SettingsPanelLayout.sliderRowHeightDp)
                    PanelItemStyle.COLOR_HUE -> dp(SettingsPanelLayout.hueStripHeightDp)
                    PanelItemStyle.COLOR_SQUARE -> colorSquareHeight(panelHeight)
                    else -> dp(SettingsPanelLayout.rowHeightDp)
                }
                rowBottom = rowTop + rowHeight
                drawingRect = RectF(left, rowTop, right, rowBottom)
                y = rowBottom
            }

            if (drawingRect.bottom >= top && drawingRect.top <= bottom) {
                drawingRects[item.index] = drawingRect
                if (item.style == PanelItemStyle.COLOR_PREVIEW) {
                    // The preview row draws as one item but exposes 取消 / 确定 as separate targets.
                    val (cancelRect, confirmRect) = colorPickerChipRects(drawingRect)
                    clipToExpandedPanel(cancelRect, top, bottom)?.let { clipped ->
                        nextRects += CandidateRect(
                            index = colorPickerCancelRectIndex,
                            rect = clipped,
                            command = KeyCommand.panel("colorPickerCancel"),
                            label = "取消",
                            drawingRect = cancelRect,
                        )
                    }
                    clipToExpandedPanel(confirmRect, top, bottom)?.let { clipped ->
                        nextRects += CandidateRect(
                            index = colorPickerConfirmRectIndex,
                            rect = clipped,
                            command = KeyCommand.panel("colorPickerConfirm"),
                            label = "确定",
                            drawingRect = confirmRect,
                        )
                    }
                } else if (item.style != PanelItemStyle.SECTION && item.style != PanelItemStyle.EMPTY) {
                    clipToExpandedPanel(settingsHitRect(item, drawingRect), top, bottom)?.let { clipped ->
                        nextRects += CandidateRect(
                            index = item.index,
                            rect = clipped,
                            global = item.global,
                            command = item.command,
                            label = listOf(item.label, item.text).filter(String::isNotBlank).joinToString(" "),
                            clipboardKey = item.clipboardKey,
                            drawingRect = drawingRect,
                        )
                    }
                }
            }
            if (item.style != PanelItemStyle.COLOR_PREVIEW) {
                contentBottom = max(contentBottom, rowBottom + visualScrollY)
            }
        }

        expandedCandidateContentHeight = (contentBottom - top).coerceAtLeast(panelHeight)
        expandedCandidateRects = nextRects
        clipboardDeleteRects = emptyList()
        expandedCandidateDrawingRects = drawingRects
        expandedChoiceGroupSurfaces = emptyList()
        expandedSegmentedOptionIndexes = emptySet()
        val previousScrollY = expandedCandidateScrollY
        coerceExpandedCandidateScroll()
        if (expandedCandidateScrollY != previousScrollY) {
            rebuildExpandedCandidateLayout()
        }
    }

    private fun clipToExpandedPanel(rect: RectF, top: Float, bottom: Float): RectF? {
        val range = KeytaoRimeSwitchPanel.clipVerticalRange(rect.top, rect.bottom, top, bottom) ?: return null
        return RectF(rect.left, range.first, rect.right, range.second)
    }

    /** Shrinks the SV square so hue strip + square + the pinned preview row always fit the panel. */
    private fun colorSquareHeight(panelHeight: Float): Float {
        val fixed = dp(SettingsPanelLayout.pickerRowGapDp) * 3f +
            dp(SettingsPanelLayout.hueStripHeightDp) +
            dp(SettingsPanelLayout.rowHeightDp)
        return (panelHeight - fixed).coerceIn(0f, dp(SettingsPanelLayout.colorSquareHeightDp))
    }

    private fun panelColumns(mode: FunctionPanelMode): Int? {
        return when (mode) {
            FunctionPanelMode.CLIPBOARD -> 1
            FunctionPanelMode.SETTINGS -> 1
            FunctionPanelMode.PHRASES -> 1
            FunctionPanelMode.RIME -> null
        }
    }

    private fun expandedCandidateItems(): List<CandidateDrawItem> {
        val signature = expandedCandidateItemsSignature()
        if (signature == expandedCandidateItemsCacheSignature) {
            return expandedCandidateItemsCache
        }
        val items = if (functionPanelActive) {
            when (functionPanelMode) {
                FunctionPanelMode.CLIPBOARD -> clipboardPanelItems()
                FunctionPanelMode.SETTINGS -> settingsPanelItems()
                FunctionPanelMode.PHRASES -> config.phrases.mapIndexed { index, phrase ->
                    CandidateDrawItem(index = -2000 - index, label = "短语 ${index + 1}",
                        text = phrase, command = KeyCommand.directInput(phrase))
                }
                FunctionPanelMode.RIME -> rimePanelItems()
            }
        } else {
            rimePanelItems()
        }
        expandedCandidateItemsCacheSignature = signature
        expandedCandidateItemsCache = items
        return items
    }

    private fun rimePanelItems(): List<CandidateDrawItem> {
        if (rimePanelOpen) {
            if (rimeOptionsLoading && rimeProgress == null) {
                return emptyList()
            }
            val current = rimeOptionsState.currentSchema
            val items = mutableListOf(
                CandidateDrawItem(
                    index = -2000,
                    label = "输入方案",
                    text = "",
                    style = PanelItemStyle.SECTION,
                )
            )
            rimeProgress?.let { message ->
                items.add(CandidateDrawItem(index = -2001, label = message, text = "", style = PanelItemStyle.EMPTY))
            }
            if (rimeOptionsLoading) return items
            val standaloneEnglish = rimeOptionsState.packages.any { pkg ->
                !pkg.active && pkg.ready && pkg.key == "easy_en" && pkg.schemas.any { it.id == "easy_en" }
            }
            fun addSchema(schema: KeytaoRimeSchema, packageKey: String? = null) {
                if (packageKey == null && schema.id == "easy_en" && standaloneEnglish) return
                items.add(
                    CandidateDrawItem(
                        index = Int.MIN_VALUE + items.size,
                        label = schema.name,
                        text = "",
                        selected = schema.id == current?.id && (packageKey == null || packageKey == "easy_en"),
                        command = KeyCommand(KeyCommandTypes.RIME_SCHEMA, schema.id, packageKey),
                        style = PanelItemStyle.SCHEMA,
                    )
                )
            }
            rimeOptionsState.schemas.forEach { addSchema(it) }
            if (current != null && rimeOptionsState.schemas.none { it.id == current.id }) {
                addSchema(current)
            }
            for (pkg in rimeOptionsState.packages) {
                if (!pkg.active && pkg.ready) {
                    pkg.schemas.forEach { addSchema(it, pkg.key) }
                }
            }
            if (items.size == 1) {
                items.add(CandidateDrawItem(
                    index = -2100,
                    label = visibleDeploymentHint ?: statusMessage?.takeIf(String::isNotBlank) ?: "当前没有可用输入方案",
                    text = "",
                    style = PanelItemStyle.EMPTY,
                ))
            }
            items.add(
                CandidateDrawItem(
                    index = -3000,
                    label = "选项",
                    text = "",
                    style = PanelItemStyle.SECTION,
                )
            )
            val switchEntries = KeytaoRimeSwitchPanel.resolveEntries(
                switches = rimeOptionsState.switches,
                options = rimeOptionsState.options,
                hideAsciiMode = config.englishMode == "schema" && rimeOptionsState.englishSchemaId != null,
            )
            if (switchEntries.isEmpty()) {
                items.add(
                    CandidateDrawItem(
                        index = -3100,
                        label = "当前方案没有可用选项",
                        text = "",
                        style = PanelItemStyle.EMPTY,
                    )
                )
            } else {
                var nextSwitchItemIndex = -3100
                var nextRadioGroupId = 1
                fun allocItemIndex(): Int {
                    val idx = if (nextSwitchItemIndex > -3999) nextSwitchItemIndex-- else Int.MIN_VALUE + items.size
                    return idx
                }
                for (entry in switchEntries) {
                    when (entry) {
                        is KeytaoRimeSwitchPanelEntry.Toggle -> {
                            items.add(
                                CandidateDrawItem(
                                    index = allocItemIndex(),
                                    label = entry.title,
                                    text = "",
                                    selected = entry.enabled,
                                    command = KeyCommand(
                                        KeyCommandTypes.RIME_OPTION,
                                        entry.commandOptionName,
                                        entry.commandAction,
                                    ),
                                    style = PanelItemStyle.OPTION,
                                )
                            )
                        }
                        is KeytaoRimeSwitchPanelEntry.RadioGroup -> {
                            val groupId = nextRadioGroupId++
                            for (option in entry.options) {
                                items.add(
                                    CandidateDrawItem(
                                        index = allocItemIndex(),
                                        label = "",
                                        text = option.label,
                                        selected = option.selected,
                                        command = KeyCommand(
                                            KeyCommandTypes.RIME_OPTION,
                                            option.optionName,
                                            option.action,
                                        ),
                                        style = PanelItemStyle.RADIO_OPTION,
                                        radioGroupId = groupId,
                                        radioGroupTitle = entry.title,
                                    )
                                )
                            }
                        }
                    }
                }
            }
            if (rimeOptionsState.keyboards.isNotEmpty()) {
                items.add(
                    CandidateDrawItem(
                        index = -4000,
                        label = "键盘切换",
                        text = "",
                        style = PanelItemStyle.SECTION,
                    )
                )
                var nextKeyboardItemIndex = -4100
                var nextVariantGroupId = -1
                fun allocKeyboardItemIndex(): Int {
                    return if (nextKeyboardItemIndex > -4999) nextKeyboardItemIndex-- else Int.MIN_VALUE + items.size
                }
                for (entry in KeytaoRimeSwitchPanel.buildKeyboardPanelEntries(rimeOptionsState.keyboards, columns = 2)) {
                    when (entry) {
                        is KeytaoKeyboardPanelEntry.Tile -> {
                            items.add(
                                CandidateDrawItem(
                                    index = allocKeyboardItemIndex(),
                                    label = entry.option.name,
                                    text = "",
                                    selected = entry.option.current,
                                    command = KeyCommand(KeyCommandTypes.SETTING, "keyboardProfile", entry.targetId),
                                    style = PanelItemStyle.SCHEMA,
                                    statusLabel = if (entry.option.recommended) "推荐" else null,
                                )
                            )
                        }
                        is KeytaoKeyboardPanelEntry.VariantRow -> {
                            val groupId = nextVariantGroupId--
                            for (variant in entry.variants) {
                                items.add(
                                    CandidateDrawItem(
                                        index = allocKeyboardItemIndex(),
                                        label = "",
                                        text = variant.name,
                                        selected = variant.current,
                                        command = KeyCommand(KeyCommandTypes.SETTING, "keyboardProfile", variant.id),
                                        style = PanelItemStyle.RADIO_OPTION,
                                        radioGroupId = groupId,
                                        radioGroupTitle = entry.title,
                                    )
                                )
                            }
                        }
                    }
                }
            }
            val availableThemes = if (schemaReady) rimeOptionsState.themes else emptyList()
            var themeIndex = -5100
            groupThemeOptionsBySection(availableThemes).forEachIndexed { index, (title, themes) ->
                items.add(
                    CandidateDrawItem(
                        index = -5000 - index,
                        label = "主题 · $title",
                        text = "",
                        style = PanelItemStyle.SECTION,
                    )
                )
                themes.forEach { theme ->
                    items.add(
                        CandidateDrawItem(
                            index = themeIndex--,
                            label = theme.name,
                            text = "",
                            selected = theme.current,
                            command = KeyCommand(KeyCommandTypes.SETTING, "theme", theme.id),
                            style = PanelItemStyle.SCHEMA,
                        )
                    )
                }
            }
            return items
        }
        if (handwritingCandidates.isNotEmpty()) {
            return handwritingCandidates.mapIndexed { idx, cand ->
                CandidateDrawItem(
                    index = idx,
                    label = theme.candidateLabel(idx),
                    text = cand.text,
                    comment = null,
                    selected = idx == handwritingSelectedIndex,
                    global = false,
                )
            }
        }
        val all = expandedCandidates
            .takeIf { it.isNotEmpty() }
            ?: state.candidates.map { candidate ->
                candidate.copy(index = panelCandidateGlobalIndex(candidate.index))
            }
        val selectedGlobalIndex = selectedGlobalCandidateIndex()
        return all.map { candidate ->
            CandidateDrawItem(
                index = candidate.index,
                label = theme.candidateLabel(candidate.index),
                text = candidate.text,
                comment = candidate.comment,
                selected = candidate.index == selectedGlobalIndex,
                global = true,
            )
        }.filterNot { item -> !functionPanelActive && item.index in visibleCandidateGlobalIndexes }
    }

    private fun expandedCandidateItemsSignature(): String {
        return buildString {
            append(functionPanelActive)
            append('|')
            append(functionPanelMode)
            append('|')
            append(panelColumns(if (functionPanelActive) functionPanelMode else FunctionPanelMode.RIME) ?: "flow")
            append('|')
            append(candidateSignature)
            append('|')
            append(handwritingCandidateSignature())
            append('|')
            append(theme.candidateLabel(0))
            append('|')
            append(theme.showComment)
            append(':')
            append(theme.commentBelow)
            append('|')
            append(selectedGlobalCandidateIndex())
            append('|')
            if (!functionPanelActive) {
                visibleCandidateGlobalIndexes.sorted().forEach { index ->
                    append(index)
                    append(',')
                }
            }
            append('|')
            val source = expandedCandidates
                .takeIf { it.isNotEmpty() }
                ?: state.candidates
            appendCandidateListSignature(source)
            if (functionPanelActive && functionPanelMode == FunctionPanelMode.RIME) {
                append('|')
                append(rimeOptionsLoading)
                append('|')
                append(rimeOptionsState.currentSchema?.id.orEmpty())
                rimeOptionsState.schemas.forEach { schema ->
                    append('|')
                    append(schema.id)
                    append(':')
                    append(schema.name)
                }
                rimeOptionsState.switches.forEach { schemaSwitch ->
                    append('|')
                    append(schemaSwitch.name.orEmpty())
                    append(':')
                    append(schemaSwitch.options.joinToString(","))
                    append(':')
                    append(schemaSwitch.states.joinToString(","))
                    append(':')
                    append(schemaSwitch.reset ?: "")
                    append(':')
                    append(schemaSwitch.title.orEmpty())
                    append(':')
                    append(schemaSwitch.toggle?.toString().orEmpty())
                }
                rimeOptionsState.options.toSortedMap().forEach { (name, enabled) ->
                    append('|')
                    append(name)
                    append(':')
                    append(enabled)
                }
                rimeOptionsState.keyboards.forEach { kb ->
                    append('|')
                    append(kb.id)
                    append(':')
                    append(kb.name)
                    append(':')
                    append(kb.current)
                    append(':')
                    append(kb.recommended)
                    append(':')
                    append(kb.lastVariantId.orEmpty())
                    kb.variants.forEach { v ->
                        append(',')
                        append(v.id)
                        append('=')
                        append(v.name)
                        append('=')
                        append(v.current)
                        append('=')
                        append(v.recommended)
                    }
                }
            }
            if (functionPanelActive && functionPanelMode == FunctionPanelMode.CLIPBOARD) {
                append('|')
                clipboardItems.forEach { item ->
                    append(item.key.length)
                    append(':')
                    append(item.key)
                    append('\u0001')
                }
            }
        }
    }

    private fun StringBuilder.appendCandidateListSignature(candidates: List<KeytaoCandidate>) {
        candidates.forEach { candidate ->
            append(candidate.index)
            append(':')
            append(candidate.text)
            append(':')
            append(candidate.comment.orEmpty())
            append('\u0001')
        }
    }

    private fun invalidateExpandedCandidateItemsCache() {
        expandedCandidateItemsCacheSignature = ""
        expandedCandidateItemsCache = emptyList()
    }

    private fun clipboardPanelItems(): List<CandidateDrawItem> {
        return clipboardItems.mapIndexed { index, entry ->
            val text = entry.text
            if (text != null) {
                CandidateDrawItem(
                    index = -1000 - index,
                    label = if (listener?.onIsClipboardEntryPinned(entry.key, false) == true) "置顶" else "剪贴 ${index + 1}",
                    text = entry.preview,
                    command = KeyCommand.directInput(text),
                    clipboardKey = entry.key,
                    clipboardEntry = entry,
                )
            } else {
                val sizeLabel = if (entry.size >= 1024 * 1024) {
                    String.format(Locale.ROOT, "%.1f MB", entry.size / (1024.0 * 1024))
                } else String.format(Locale.ROOT, "%.1f KB", entry.size / 1024.0)
                val description = if (entry.mime?.startsWith("image/") == true) {
                    if (entry.width > 0 && entry.height > 0) "图片 ${entry.width}×${entry.height}" else "图片"
                } else entry.name ?: "文件"
                CandidateDrawItem(
                    index = -1000 - index,
                    label = if (listener?.onIsClipboardEntryPinned(entry.key, true) == true) "置顶" else "剪贴 ${index + 1}",
                    text = "$description · $sizeLabel",
                    command = KeyCommand.panel("pasteMedia:${entry.key}"),
                    clipboardKey = entry.key,
                    clipboardEntry = entry,
                    style = PanelItemStyle.MEDIA,
                )
            }
        }
    }

    private fun colorPickerPanelItems(): List<CandidateDrawItem> {
        return listOf(
            CandidateDrawItem(
                index = -4900,
                label = "色相",
                text = "",
                command = KeyCommand.panel("colorPickerDrag"),
                style = PanelItemStyle.COLOR_HUE,
            ),
            CandidateDrawItem(
                index = -4901,
                label = "饱和度与亮度",
                text = "",
                command = KeyCommand.panel("colorPickerDrag"),
                style = PanelItemStyle.COLOR_SQUARE,
            ),
            CandidateDrawItem(
                index = -4902,
                label = "当前颜色",
                text = "",
                style = PanelItemStyle.COLOR_PREVIEW,
            ),
        )
    }

    private fun settingsPanelItems(): List<CandidateDrawItem> {
        if (settingsColorPickerOpen) return colorPickerPanelItems()
        val scheme = theme.uiColorScheme.takeIf { it in setOf("auto", "light", "dark") } ?: "auto"
        val nextScheme = when (scheme) {
            "auto" -> "light"
            "light" -> "dark"
            else -> "auto"
        }
        val currentAccent = theme.accentColor.toHex()
        val swatches = accentPresets + CUSTOM_SWATCH
        var index = -4000
        fun nextIndex(): Int = index--
        fun section(label: String) = CandidateDrawItem(
            index = nextIndex(), label = label, text = "", style = PanelItemStyle.SECTION,
        )
        fun toggle(label: String, key: String, enabled: Boolean) = CandidateDrawItem(
            index = nextIndex(),
            label = label,
            text = if (enabled) "开" else "关",
            selected = enabled,
            command = KeyCommand(KeyCommandTypes.SETTING, key, (!enabled).toString()),
            style = PanelItemStyle.OPTION,
        )
        fun slider(label: String, key: String, value: Float, min: Float, max: Float, step: Float, text: String) =
            CandidateDrawItem(
                index = nextIndex(),
                label = label,
                text = text,
                command = KeyCommand(KeyCommandTypes.SETTING, key, value.toString()),
                style = PanelItemStyle.SLIDER,
                minimumValue = min,
                maximumValue = max,
                value = value,
                step = step,
            )
        return buildList {
            add(section("外观"))
            add(
                CandidateDrawItem(
                    index = nextIndex(),
                    label = "主题色",
                    text = currentAccent,
                    selected = true,
                    command = KeyCommand(KeyCommandTypes.SETTING, "accentColor", currentAccent),
                    style = PanelItemStyle.SWATCHES,
                    swatches = swatches,
                )
            )
            add(
                CandidateDrawItem(
                    index = nextIndex(),
                    label = "配色",
                    text = schemeLabel(scheme),
                    selected = scheme != "auto",
                    command = KeyCommand(KeyCommandTypes.SETTING, "colorScheme", nextScheme),
                    style = PanelItemStyle.OPTION,
                    statusLabel = "切换",
                    swatches = listOf("auto", "light", "dark"),
                )
            )
            add(slider("候选字号", "candidateFontScale", settingsConfig.candidateFontScale, 0.8f, 1.4f, 0.1f, "%.1f×".format(settingsConfig.candidateFontScale)))
            add(toggle("键角提示", "keyHintVisible", settingsConfig.keyHintVisible))
            if (settingsConfig.hasMnemonics) {
                add(toggle("键位助记", "mnemonicHintsEnabled", settingsConfig.mnemonicHintsEnabled))
            }
            add(section("布局"))
            add(slider("键盘高度", "keyboardHeightDp", settingsConfig.keyboardHeightDp.toFloat(), 160f, 420f, 2f, "${settingsConfig.keyboardHeightDp} dp"))
            add(slider("候选栏高度", "candidateBarHeightDp", settingsConfig.candidateBarHeightDp.toFloat(), 36f, 96f, 1f, "${settingsConfig.candidateBarHeightDp} dp"))
            if (settingsConfig.supportsNumberRow(isEnglishMode)) {
                add(toggle("常驻数字行", "numberRowEnabled", settingsConfig.numberRowEnabled))
            }
            add(section("反馈"))
            add(toggle("震动", "haptics.enabled", settingsConfig.hapticsEnabled))
            add(slider("强度", "haptics.intensity", settingsConfig.hapticIntensity.toFloat(), 1f, 100f, 1f, "${settingsConfig.hapticIntensity}"))
            add(toggle("按键音", "keySoundEnabled", settingsConfig.keySoundEnabled))
            add(slider("按键音量", "keySoundVolume", settingsConfig.keySoundVolume.toFloat(), 0f, 100f, 1f, "${settingsConfig.keySoundVolume}"))
            add(toggle("按键预览气泡", "keyPreviewEnabled", settingsConfig.keyPreviewEnabled))
            add(
                CandidateDrawItem(
                    index = nextIndex(),
                    label = "快捷加词",
                    text = "",
                    command = KeyCommand(KeyCommandTypes.OPEN_PAGE, "add-word"),
                    style = PanelItemStyle.OPTION,
                )
            )
            add(
                CandidateDrawItem(
                    index = nextIndex(),
                    label = "更多设置 App",
                    text = "",
                    command = KeyCommand(KeyCommandTypes.OPEN_PAGE, "settings"),
                    style = PanelItemStyle.OPTION,
                )
            )
            add(
                CandidateDrawItem(
                    index = nextIndex(),
                    label = "恢复默认",
                    text = "",
                    command = KeyCommand(KeyCommandTypes.SETTING, "reset", "true"),
                    style = PanelItemStyle.OPTION,
                )
            )
        }
    }

    private fun schemeLabel(value: String): String = when (value) {
        "light" -> "白天"
        "dark" -> "夜间"
        else -> "自动"
    }

    private fun candidateWidth(
        item: CandidateDrawItem,
        stacked: Boolean,
        measureKey: CandidateRowMeasureKey = candidateRowMeasureKey(dp(config.candidateBarHeightDp)),
    ): Float {
        if (cachedCandidateWidthMeasureKey != measureKey) {
            candidateWidthCache.clear()
            cachedCandidateWidthMeasureKey = measureKey
        }
        textPaint.typeface = theme.typeface
        val cacheKey = candidateWidthCacheKey(item, stacked)
        candidateWidthCache[cacheKey]?.let { return it }
        val barH = inlineCandidateHeight(dp(config.candidateBarHeightDp), stacked)
        val scale = if (stacked) stackedCandidateTextScale() else 1f
        if (stacked) {
            textPaint.textSize = sp(candidateLabelSizeSp() * scale)
        } else {
            fitTextSize(sp(candidateLabelSizeSp()), barH)
        }
        val labelWidth = item.label.takeIf { it.isNotBlank() }?.let { textPaint.measureText(it) } ?: 0f
        if (stacked) {
            textPaint.textSize = sp(candidateTextSizeSp() * scale)
        } else {
            fitTextSize(sp(candidateTextSizeSp()), barH)
        }
        val textWidth = textPaint.measureText(item.text)
        if (stacked) {
            textPaint.textSize = sp(candidateCommentSizeSp() * scale)
        } else {
            fitTextSize(sp(candidateCommentSizeSp()), barH)
        }
        val commentWidth = item.comment?.takeIf { theme.showComment && it.isNotBlank() }?.let { textPaint.measureText(it) } ?: 0f
        val inlineGap = dp(candidateInlineGapDp())
        val bodyWidth = if (stacked) max(textWidth, commentWidth) else textWidth + commentWidth
        var segmentCount = 0
        if (labelWidth > 0f) segmentCount++
        if (bodyWidth > 0f) segmentCount++
        if (!stacked && textWidth > 0f && commentWidth > 0f) segmentCount++
        val textGaps = segmentCount.minus(1).coerceAtLeast(0).toFloat() * inlineGap
        val measuredWidth = labelWidth + bodyWidth + textGaps + dp(candidatePaddingXDp() * 2)
        val width = if (stacked) ceil(measuredWidth) else measuredWidth
        candidateWidthCache[cacheKey] = width
        return width
    }

    private fun candidateWidthCacheKey(item: CandidateDrawItem, stacked: Boolean): String {
        return buildString {
            append(item.label)
            append('\u0000')
            append(item.text)
            append('\u0000')
            append(item.comment.orEmpty())
            append('\u0000')
            append(item.selected)
            append(stacked)
        }
    }

    private fun belowComment(item: CandidateDrawItem): String? =
        item.comment?.takeIf { theme.commentBelow && theme.showComment && item.command == null && it.isNotBlank() }

    private fun inlineCandidateHeight(barHeight: Float, stacked: Boolean): Float =
        barControlHeight(barHeight)

    private fun stackedCandidateTextScale(): Float {
        val boxHeight = inlineCandidateHeight(dp(config.candidateBarHeightDp), true)
        return KeytaoInkText.fitStackedTwoLines(
            typeface = theme.typeface,
            topDesiredPx = sp(candidateTextSizeSp()),
            bottomDesiredPx = sp(candidateCommentSizeSp()),
            gapPx = dp(1.5f),
            boxHeightPx = boxHeight,
            maxFillRatio = 0.88f,
        ).scale
    }

    private fun candidateTextSizeSp(): Float {
        val desired = 20f * config.candidateFontScale * theme.candidateFontScale
        return min(desired, candidateFontHeightLimitSp()).coerceAtLeast(10f)
    }

    private fun candidateLabelSizeSp(): Float {
        val desired = theme.candidateLabelFontSize * config.candidateFontScale * theme.candidateFontScale
        return min(desired, candidateFontHeightLimitSp() * 0.76f).coerceAtLeast(9f)
    }

    private fun candidateCommentSizeSp(): Float {
        val size = theme.candidateCommentFontSize ?: return candidateSecondarySizeSp()
        return min(size, candidateFontHeightLimitSp())
    }

    private fun candidateSecondarySizeSp(): Float {
        val desired = 12f * config.candidateFontScale * theme.candidateFontScale
        return min(desired, candidateFontHeightLimitSp() * 0.68f).coerceAtLeast(9f)
    }

    private fun panelPrimaryTextSizeSp(): Float =
        KeytaoPanelTypography.primarySizeSp(config.candidateFontScale, theme.candidateFontScale)

    private fun panelSecondaryTextSizeSp(): Float =
        KeytaoPanelTypography.secondarySizeSp(config.candidateFontScale, theme.candidateFontScale)

    private fun panelSectionTextSizeSp(): Float =
        KeytaoPanelTypography.sectionSizeSp(config.candidateFontScale, theme.candidateFontScale)

    private fun panelFooterTextSizeSp(): Float =
        KeytaoPanelTypography.footerSizeSp(config.candidateFontScale, theme.candidateFontScale)

    private fun panelBadgeTextSizeSp(): Float =
        KeytaoPanelTypography.badgeSizeSp(config.candidateFontScale, theme.candidateFontScale)

    private fun KeytaoColor.toRgba(): KeytaoRgba = KeytaoRgba(red, green, blue, alpha)
    private fun KeytaoRgba.toArgb(): Int = Color.argb(alpha, red, green, blue)

    private fun effectiveBackdropRgba(): KeytaoRgba =
        if (theme.isDark) KeytaoRgba(17, 18, 20, 255) else KeytaoRgba(255, 255, 255, 255)

    private fun effectiveKeyboardBackgroundRgba(): KeytaoRgba =
        KeytaoColorMath.compositeOver(theme.panelBackground.toRgba(), effectiveBackdropRgba())

    private fun effectiveCandidateBarBackgroundRgba(): KeytaoRgba =
        KeytaoColorMath.compositeOver(
            theme.candidateBar.themeColor("background").toRgba(),
            effectiveKeyboardBackgroundRgba(),
        )

    private fun effectiveExpandedBackgroundRgba(): KeytaoRgba =
        KeytaoColorMath.compositeOver(
            theme.candidateBar.themeColor("expandedBackground").toRgba(),
            effectiveBackdropRgba(),
        )

    private fun readableAccentArgb(over: KeytaoRgba): Int {
        val candidates = listOf(
            theme.accentColor.toRgba(),
            theme.candidateSelectedBackground.toRgba(),
            theme.toolbar.themeColor("selectedBackground").toRgba(),
            theme.toolbar.themeColor("activeBorderColor").toRgba(),
            theme.selectedLabelColor.toRgba(),
        )
        return KeytaoColorMath.readableAccent(
            candidates = candidates,
            over = over,
            fallbackForeground = theme.candidateForeground.toRgba(),
            minRatio = 3.0,
        ).toArgb()
    }

    private fun candidateFontHeightLimitSp(): Float {
        val inlineHeightPx = barControlHeight(dp(config.candidateBarHeightDp))
            .coerceAtLeast(dp(24f))
        return inlineHeightPx / resources.displayMetrics.scaledDensity * 0.72f
    }

    private fun keyLabelSizeSp(label: String): Float {
        if (keyboardLayer.isSymbolLayer() &&
            !containsCjk(label) &&
            label.codePointCount(0, label.length) <= 2
        ) {
            return max(fontSizeSp, 22f)
        }
        if (label.length > 2 || containsCjk(label)) {
            return min(min(labelSizeSp, fontSizeSp - 4f), 16f).coerceAtLeast(12f)
        }
        return fontSizeSp
    }

    private fun keyHintSizeSp(keyHeightPx: Float): Float {
        val base = min(min(commentSizeSp - 1f, keyLabelSizeSp("中") - 2f), 13f).coerceAtLeast(10f)
        val referenceHeight = dp(54f).coerceAtLeast(1f)
        return (base * (keyHeightPx / referenceHeight).coerceIn(0.9f, 1.2f)).coerceIn(10f, 14f)
    }

    private fun containsCjk(text: String): Boolean {
        return text.any { char ->
            val block = Character.UnicodeBlock.of(char)
            block == Character.UnicodeBlock.CJK_UNIFIED_IDEOGRAPHS ||
                block == Character.UnicodeBlock.CJK_UNIFIED_IDEOGRAPHS_EXTENSION_A ||
                block == Character.UnicodeBlock.CJK_UNIFIED_IDEOGRAPHS_EXTENSION_B ||
                block == Character.UnicodeBlock.CJK_COMPATIBILITY_IDEOGRAPHS
        }
    }

    private fun candidatePaddingXDp(): Float = theme.candidatePaddingXDp

    private fun candidateInlineGapDp(): Float = theme.candidateInlineGapDp

    private fun candidateCornerRadiusDp(): Float = theme.candidateCornerRadiusDp

    private fun keyCornerRadiusDp(): Float = theme.key.cornerRadius

    private fun drawCandidateOption(
        canvas: Canvas,
        item: CandidateDrawItem,
        rect: RectF,
        pressed: Boolean = false,
        stacked: Boolean = false,
    ) {
        if (functionPanelActive && functionPanelMode == FunctionPanelMode.SETTINGS) {
            drawSettingsPanelItem(canvas, item, rect, pressed)
            return
        }
        if (item.style == PanelItemStyle.SECTION) {
            drawRimeSectionHeader(canvas, item, rect)
            return
        }
        if (item.style == PanelItemStyle.EMPTY) {
            drawRimeEmptyState(canvas, item, rect)
            return
        }
        if (functionPanelActive && functionPanelMode == FunctionPanelMode.RIME) {
            if (item.style == PanelItemStyle.OPTION) {
                drawRimeOptionPill(canvas, item, rect, pressed)
                return
            }
            if (item.style == PanelItemStyle.RADIO_OPTION && item.index in expandedSegmentedOptionIndexes) {
                drawRimeSegmentedChoiceCell(canvas, item, rect, pressed)
                return
            }
        }
        val selected = item.selected || pressed
        val cornerRadiusDp = candidateCornerRadiusDp()
        val radius = clampedCornerRadius(dp(cornerRadiusDp), rect.width(), rect.height())
        if (item.command != null || selected) drawSurfaceShadow(canvas, rect, pressed, cornerRadiusDp)
        paint.style = Paint.Style.FILL
        paint.color = (if (selected) theme.candidateSelectedBackground else theme.candidateBackground).toArgb()
        val gradient = theme.candidateSelectedGradient.takeIf { selected }
        if (gradient != null) {
            drawGradient(canvas, rect, radius, gradient.shader, gradient.angle)
        } else {
            canvas.drawRoundRect(rect, radius, radius, paint)
        }
        val borderWidth = dp(if (selected) theme.candidateSelectedBorderWidthDp else theme.candidateBorderWidthDp)
        if (borderWidth > 0f) {
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = borderWidth
            paint.color = (if (selected) theme.candidateSelectedBorderColor else theme.candidateBorderColor).toArgb()
            val borderRect = RectF(rect).apply { inset(borderWidth / 2f, borderWidth / 2f) }
            canvas.drawRoundRect(borderRect, radius, radius, paint)
        }

        val displayItem = if (pressed && !item.selected) item.copy(selected = true) else item
        when (item.style) {
            PanelItemStyle.SCHEMA -> drawRimeSchemaRow(canvas, displayItem, rect)
            PanelItemStyle.OPTION -> drawRimeOptionPill(canvas, displayItem, rect)
            PanelItemStyle.RADIO_OPTION -> drawRimeRadioOptionCell(canvas, displayItem, rect)
            PanelItemStyle.SLIDER -> drawSettingsSlider(canvas, displayItem, rect)
            PanelItemStyle.SWATCHES -> drawSettingsSwatches(canvas, displayItem, rect)
            PanelItemStyle.MEDIA -> drawClipboardMediaRow(canvas, displayItem, rect)
            else -> when (panelColumns(if (functionPanelActive) functionPanelMode else FunctionPanelMode.RIME)) {
                4 -> drawCandidateGridCell(canvas, displayItem, rect)
                1 -> drawClipboardCandidateRow(canvas, displayItem, rect)
                else -> {
                    val indicator = theme.candidateSelectedIndicatorColor
                    if (item.selected && item.command == null && indicator != null && indicator.alpha > 0) {
                        val indicatorWidth = minOf(dp(3f), dp(candidatePaddingXDp()) / 3f, rect.width() / 3f)
                        val indicatorHeight = minOf(dp(20f), rect.height() * 0.55f)
                        if (indicatorWidth > 0f && indicatorHeight > 0f) {
                            val left = rect.left + indicatorWidth
                            val radius = indicatorWidth / 2f
                            paint.style = Paint.Style.FILL
                            paint.color = indicator.toArgb()
                            canvas.drawRoundRect(
                                left, rect.centerY() - indicatorHeight / 2f,
                                left + indicatorWidth, rect.centerY() + indicatorHeight / 2f,
                                radius, radius, paint,
                            )
                        }
                    }
                    drawInlineCandidateOption(canvas, displayItem, rect, stacked)
                }
            }
        }
    }

    private fun drawSettingsPanelItem(canvas: Canvas, item: CandidateDrawItem, rect: RectF, pressed: Boolean) {
        when (item.style) {
            PanelItemStyle.SECTION -> drawSettingsSectionHeader(canvas, item, rect)
            PanelItemStyle.SLIDER -> drawSettingsSlider(canvas, item, rect)
            PanelItemStyle.SWATCHES -> drawSettingsSwatches(canvas, item, rect)
            PanelItemStyle.OPTION -> when {
                isSettingsFooterItem(item) -> drawSettingsFooterChip(canvas, item, rect, pressed)
                isSettingsSegmentedItem(item) -> drawSettingsSegmentedControl(canvas, item, rect)
                else -> drawSettingsToggle(canvas, item, rect)
            }
            PanelItemStyle.EMPTY -> drawRimeEmptyState(canvas, item, rect)
            PanelItemStyle.COLOR_HUE -> drawColorHueStrip(canvas, rect)
            PanelItemStyle.COLOR_SQUARE -> drawColorSquare(canvas, rect)
            PanelItemStyle.COLOR_PREVIEW -> drawColorPreviewRow(canvas, rect)
            else -> drawInlineCandidateOption(canvas, item, rect)
        }
        if (shouldDrawSettingsDivider(item)) {
            drawSettingsDivider(canvas, rect)
        }
    }

    private fun drawSettingsSectionHeader(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        textPaint.textAlign = Paint.Align.LEFT
        fitTextSize(sp(panelSectionTextSizeSp()), rect.height())
        textPaint.color = theme.commentColor.toArgb()
        val label = TextUtils.ellipsize(item.label, textPaint, rect.width(), TextUtils.TruncateAt.END).toString()
        canvas.drawText(label, rect.left, rect.centerY() + textBaselineOffset(textPaint), textPaint)
    }

    private fun drawSettingsToggle(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        val controlWidth = dp(SettingsPanelLayout.toggleWidthDp)
        val controlHeight = dp(SettingsPanelLayout.controlHeightDp)
        val controlRect = RectF(
            rect.right - controlWidth,
            rect.centerY() - controlHeight / 2f,
            rect.right,
            rect.centerY() + controlHeight / 2f,
        )
        drawSettingsLabel(canvas, item.label, rect, controlRect.left)
        drawToolbarSurface(canvas, controlRect, pressed = false, active = false, selected = item.selected)
        textPaint.textAlign = Paint.Align.CENTER
        fitTextSize(sp(panelSecondaryTextSizeSp()), controlRect.height())
        textPaint.color = theme.toolbar.themeColor(if (item.selected) "selectedForeground" else "foreground").toArgb()
        val state = TextUtils.ellipsize(item.text, textPaint, controlWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(state, controlRect.centerX(), controlRect.centerY() + textBaselineOffset(textPaint), textPaint)
    }

    private fun drawSettingsSegmentedControl(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        val segmentWidth = dp(SettingsPanelLayout.segmentWidthDp)
        val controlHeight = dp(SettingsPanelLayout.controlHeightDp)
        val controlWidth = segmentWidth * item.swatches.size
        val controlRect = RectF(
            rect.right - controlWidth,
            rect.centerY() - controlHeight / 2f,
            rect.right,
            rect.centerY() + controlHeight / 2f,
        )
        val radius = min(dp(theme.toolbar.getDouble("buttonCornerRadius").toFloat()), controlHeight / 2f)
        drawSettingsLabel(canvas, item.label, rect, controlRect.left)
        drawToolbarSurface(canvas, controlRect, pressed = false, active = false, selected = false)
        item.swatches.forEachIndexed { index, value ->
            val segmentRect = RectF(
                controlRect.left + segmentWidth * index,
                controlRect.top,
                controlRect.left + segmentWidth * (index + 1),
                controlRect.bottom,
            )
            val selected = schemeLabel(value) == item.text
            if (selected) {
                paint.style = Paint.Style.FILL
                paint.color = theme.toolbar.themeColor("selectedBackground").toArgb()
                canvas.drawRoundRect(segmentRect, radius, radius, paint)
            }
            textPaint.textAlign = Paint.Align.CENTER
            fitTextSize(sp(panelSecondaryTextSizeSp()), segmentRect.height())
            textPaint.color = theme.toolbar.themeColor(if (selected) "selectedForeground" else "foreground").toArgb()
            canvas.drawText(
                schemeLabel(value),
                segmentRect.centerX(),
                segmentRect.centerY() + textBaselineOffset(textPaint),
                textPaint,
            )
        }
    }

    private fun drawSettingsSlider(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        val minimum = item.minimumValue ?: return
        val maximum = item.maximumValue ?: return
        val value = item.value ?: return
        val trackLeft = rect.left
        val trackRight = rect.right
        val trackY = rect.top + dp(SettingsPanelLayout.sliderTrackCenterYDp)
        val ratio = ((value - minimum) / (maximum - minimum)).coerceIn(0f, 1f)
        val labelBandHeight = dp(24.5f)
        val labelCenterY = rect.top + dp(15.25f)
        val fittedValue = fitTextSize(sp(panelSecondaryTextSizeSp()), labelBandHeight)
        val valueMaxWidth = rect.width() * (1f - SettingsPanelLayout.labelMaxWidthFraction) -
            dp(SettingsPanelLayout.controlGapDp)
        val valueText = TextUtils.ellipsize(item.text, textPaint, valueMaxWidth.coerceAtLeast(0f), TextUtils.TruncateAt.END).toString()
        val valueWidth = textPaint.measureText(valueText)
        val labelMaxWidth = min(
            rect.width() * SettingsPanelLayout.labelMaxWidthFraction,
            rect.width() - valueWidth - dp(SettingsPanelLayout.controlGapDp),
        ).coerceAtLeast(0f)
        val fittedLabel = fitTextSize(sp(panelPrimaryTextSizeSp()), labelBandHeight)
        textPaint.textAlign = Paint.Align.LEFT
        textPaint.color = theme.candidateForeground.toArgb()
        val label = TextUtils.ellipsize(item.label, textPaint, labelMaxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(label, trackLeft, labelCenterY + fittedLabel.baselineOffsetPx, textPaint)
        textPaint.textAlign = Paint.Align.RIGHT
        textPaint.textSize = fittedValue.textSizePx
        textPaint.color = theme.commentColor.toArgb()
        canvas.drawText(valueText, trackRight, labelCenterY + fittedValue.baselineOffsetPx, textPaint)
        val trackHeight = dp(SettingsPanelLayout.sliderTrackHeightDp)
        paint.style = Paint.Style.FILL
        paint.color = theme.panelBorder.toArgb()
        canvas.drawRoundRect(
            RectF(trackLeft, trackY - trackHeight / 2f, trackRight, trackY + trackHeight / 2f),
            trackHeight / 2f,
            trackHeight / 2f,
            paint,
        )
        val filledRight = trackLeft + (trackRight - trackLeft) * ratio
        paint.color = readableAccentArgb(effectiveExpandedBackgroundRgba())
        if (filledRight > trackLeft) {
            canvas.drawRoundRect(
                RectF(trackLeft, trackY - trackHeight / 2f, filledRight, trackY + trackHeight / 2f),
                trackHeight / 2f,
                trackHeight / 2f,
                paint,
            )
        }
        val thumbRadius = dp(SettingsPanelLayout.sliderThumbDiameterDp) / 2f
        canvas.drawCircle(filledRight, trackY, thumbRadius, paint)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(SettingsPanelLayout.sliderThumbBorderWidthDp)
        paint.color = theme.candidateSelectedBorderColor.toArgb()
        canvas.drawCircle(filledRight, trackY, thumbRadius - paint.strokeWidth / 2f, paint)
    }

    private fun drawSettingsSwatches(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        val swatchDiameter = dp(SettingsPanelLayout.swatchDiameterDp)
        val swatchRadius = swatchDiameter / 2f
        val swatchGap = dp(SettingsPanelLayout.swatchGapDp)
        val startX = settingsSwatchStartX(rect, item.swatches.size)
        drawSettingsLabel(canvas, item.label, rect, startX)
        val accent = (accentPreviewColor ?: theme.accentColor).toHex()
        val accentIsPreset = accentPresets.any { it.equals(accent, ignoreCase = true) }
        item.swatches.forEachIndexed { index, value ->
            val centerX = startX + swatchRadius + (swatchDiameter + swatchGap) * index
            val custom = value == CUSTOM_SWATCH
            val color = if (custom) {
                KeytaoColor.fromHex(accent).takeIf { !accentIsPreset }
            } else {
                KeytaoColor.fromHex(value)
            }
            if (custom && color == null) {
                drawRainbowSwatch(canvas, centerX, rect.centerY(), swatchRadius)
            } else {
                paint.style = Paint.Style.FILL
                paint.color = (color ?: return@forEachIndexed).toArgb()
                canvas.drawCircle(centerX, rect.centerY(), swatchRadius, paint)
            }
            val selected = if (custom) !accentIsPreset else value.equals(accent, ignoreCase = true)
            if (selected) {
                paint.style = Paint.Style.STROKE
                paint.strokeWidth = dp(SettingsPanelLayout.swatchRingWidthDp)
                val ringBase = color?.toRgba() ?: effectiveExpandedBackgroundRgba()
                paint.color = KeytaoColorMath.readableForeground(
                    preferred = theme.selectedLabelColor.toRgba(),
                    over = ringBase,
                    minRatio = 4.5,
                ).toArgb()
                canvas.drawCircle(centerX, rect.centerY(), swatchRadius - paint.strokeWidth / 2f, paint)
            }
        }
    }

    /** The 自定义 swatch: a 24-wedge rainbow disc standing in for a conic gradient. */
    private fun drawRainbowSwatch(canvas: Canvas, centerX: Float, centerY: Float, radius: Float) {
        val segments = SettingsPanelLayout.customSwatchSegments
        val sweep = 360f / segments
        val bounds = RectF(centerX - radius, centerY - radius, centerX + radius, centerY + radius)
        paint.style = Paint.Style.FILL
        for (segment in 0 until segments) {
            val (r, g, b) = KeytaoColorMath.hsvToRgb(segment * sweep, 1f, 1f)
            paint.color = Color.rgb(r, g, b)
            // Overlap by 1° so anti-aliasing does not leave hairlines between wedges.
            canvas.drawArc(bounds, segment * sweep, sweep + 1f, true, paint)
        }
    }

    private fun drawColorHueStrip(canvas: Canvas, rect: RectF) {
        val radius = dp(SettingsPanelLayout.pickerCornerRadiusDp)
        paint.style = Paint.Style.FILL
        paint.shader = LinearGradient(
            rect.left, rect.top, rect.right, rect.top,
            hueGradientColors(), null, Shader.TileMode.CLAMP,
        )
        canvas.drawRoundRect(rect, radius, radius, paint)
        paint.shader = null
        val markerX = rect.left + rect.width() * (colorPickerHsv.hue / 360f)
        val half = dp(SettingsPanelLayout.hueMarkerWidthDp) / 2f
        val marker = RectF(
            (markerX - half).coerceIn(rect.left, rect.right - half * 2f),
            rect.top,
            (markerX + half).coerceIn(rect.left + half * 2f, rect.right),
            rect.bottom,
        )
        drawColorMarkerFill(canvas, marker, half)
    }

    private fun drawColorSquare(canvas: Canvas, rect: RectF) {
        val radius = dp(SettingsPanelLayout.pickerCornerRadiusDp)
        val (hr, hg, hb) = KeytaoColorMath.hsvToRgb(colorPickerHsv.hue, 1f, 1f)
        paint.style = Paint.Style.FILL
        paint.shader = ComposeShader(
            LinearGradient(
                rect.left, rect.top, rect.right, rect.top,
                Color.WHITE, Color.rgb(hr, hg, hb), Shader.TileMode.CLAMP,
            ),
            LinearGradient(
                rect.left, rect.top, rect.left, rect.bottom,
                Color.TRANSPARENT, Color.BLACK, Shader.TileMode.CLAMP,
            ),
            PorterDuff.Mode.SRC_OVER,
        )
        canvas.drawRoundRect(rect, radius, radius, paint)
        paint.shader = null
        val markerRadius = dp(SettingsPanelLayout.colorMarkerDiameterDp) / 2f
        val centerX = (rect.left + rect.width() * colorPickerHsv.saturation)
            .coerceIn(rect.left + markerRadius, rect.right - markerRadius)
        val centerY = (rect.top + rect.height() * (1f - colorPickerHsv.value))
            .coerceIn(rect.top + markerRadius, rect.bottom - markerRadius)
        paint.style = Paint.Style.FILL
        paint.color = Color.WHITE
        canvas.drawCircle(centerX, centerY, markerRadius, paint)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(SettingsPanelLayout.colorMarkerBorderWidthDp)
        paint.color = Color.argb((255f * SettingsPanelLayout.colorMarkerBorderAlpha).roundToInt(), 0, 0, 0)
        canvas.drawCircle(centerX, centerY, markerRadius - paint.strokeWidth / 2f, paint)
    }

    private fun drawColorMarkerFill(canvas: Canvas, marker: RectF, radius: Float) {
        paint.style = Paint.Style.FILL
        paint.color = Color.WHITE
        canvas.drawRoundRect(marker, radius, radius, paint)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(SettingsPanelLayout.colorMarkerBorderWidthDp)
        paint.color = Color.argb((255f * SettingsPanelLayout.colorMarkerBorderAlpha).roundToInt(), 0, 0, 0)
        val inset = paint.strokeWidth / 2f
        canvas.drawRoundRect(
            RectF(marker.left + inset, marker.top + inset, marker.right - inset, marker.bottom - inset),
            radius, radius, paint,
        )
    }

    private fun drawColorPreviewRow(canvas: Canvas, rect: RectF) {
        val hex = colorPickerHex()
        val radius = dp(SettingsPanelLayout.pickerCornerRadiusDp)
        val swatch = RectF(
            rect.left,
            rect.centerY() - dp(SettingsPanelLayout.previewSwatchHeightDp) / 2f,
            rect.left + dp(SettingsPanelLayout.previewSwatchWidthDp),
            rect.centerY() + dp(SettingsPanelLayout.previewSwatchHeightDp) / 2f,
        )
        val (r, g, b) = KeytaoColorMath.hsvToRgb(colorPickerHsv.hue, colorPickerHsv.saturation, colorPickerHsv.value)
        paint.style = Paint.Style.FILL
        paint.color = Color.rgb(r, g, b)
        canvas.drawRoundRect(swatch, radius, radius, paint)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(SettingsPanelLayout.colorMarkerBorderWidthDp)
        paint.color = theme.key.borderColor.toArgb()
        canvas.drawRoundRect(swatch, radius, radius, paint)

        val previousTypeface = textPaint.typeface
        textPaint.typeface = Typeface.MONOSPACE
        textPaint.textAlign = Paint.Align.LEFT
        fitTextSize(sp(panelSecondaryTextSizeSp()), rect.height())
        textPaint.color = theme.commentColor.toArgb()
        canvas.drawText(
            hex,
            swatch.right + dp(SettingsPanelLayout.controlGapDp),
            rect.centerY() + textBaselineOffset(textPaint),
            textPaint,
        )
        textPaint.typeface = previousTypeface

        val (cancelRect, confirmRect) = colorPickerChipRects(rect)
        drawColorPickerChip(canvas, cancelRect, "取消", accentFilled = false)
        drawColorPickerChip(canvas, confirmRect, "确定", accentFilled = true)
    }

    private fun drawColorPickerChip(canvas: Canvas, rect: RectF, label: String, accentFilled: Boolean) {
        val pressed = pressedExpandedCandidate?.rect == rect
        drawToolbarSurface(canvas, rect, pressed = pressed, active = false, selected = accentFilled)
        textPaint.textAlign = Paint.Align.CENTER
        fitTextSize(sp(panelFooterTextSizeSp()), rect.height())
        textPaint.color = toolbarForegroundColor(pressed = pressed, active = false, selected = accentFilled)
        canvas.drawText(label, rect.centerX(), rect.centerY() + textBaselineOffset(textPaint), textPaint)
    }

    private fun colorPickerChipRects(rect: RectF): Pair<RectF, RectF> {
        val height = dp(SettingsPanelLayout.footerChipHeightDp)
        fitTextSize(sp(panelFooterTextSizeSp()), height)
        val padding = dp(SettingsPanelLayout.footerHorizontalPaddingDp) * 2f
        val cancelWidth = textPaint.measureText("取消") + padding
        val confirmWidth = textPaint.measureText("确定") + padding
        val gap = dp(SettingsPanelLayout.footerGapDp)
        val top = rect.centerY() - height / 2f
        val confirmLeft = rect.right - confirmWidth
        val cancelLeft = confirmLeft - gap - cancelWidth
        return RectF(cancelLeft, top, cancelLeft + cancelWidth, top + height) to
            RectF(confirmLeft, top, rect.right, top + height)
    }

    private fun hueGradientColors(): IntArray {
        return IntArray(7) { stop ->
            val (r, g, b) = KeytaoColorMath.hsvToRgb(stop * 60f, 1f, 1f)
            Color.rgb(r, g, b)
        }
    }

    private fun colorPickerHex(): String =
        KeytaoColorMath.hsvToHex(colorPickerHsv.hue, colorPickerHsv.saturation, colorPickerHsv.value)

    private fun isColorPickerStyle(style: PanelItemStyle): Boolean {
        return style == PanelItemStyle.COLOR_HUE ||
            style == PanelItemStyle.COLOR_SQUARE ||
            style == PanelItemStyle.COLOR_PREVIEW
    }

    private fun drawSettingsLabel(canvas: Canvas, label: String, rect: RectF, controlLeft: Float) {
        textPaint.textAlign = Paint.Align.LEFT
        fitTextSize(sp(panelPrimaryTextSizeSp()), rect.height())
        textPaint.color = theme.candidateForeground.toArgb()
        val maxWidth = min(
            rect.width() * SettingsPanelLayout.labelMaxWidthFraction,
            controlLeft - dp(SettingsPanelLayout.controlGapDp) - rect.left,
        ).coerceAtLeast(0f)
        val ellipsized = TextUtils.ellipsize(label, textPaint, maxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(ellipsized, rect.left, rect.centerY() + textBaselineOffset(textPaint), textPaint)
    }

    private fun drawSettingsFooterChip(canvas: Canvas, item: CandidateDrawItem, rect: RectF, pressed: Boolean) {
        drawToolbarSurface(canvas, rect, pressed = pressed, active = false, selected = false)
        val fgColor = toolbarForegroundColor(pressed = pressed, active = false)
        val fitted = fitTextSize(sp(panelFooterTextSizeSp()), rect.height())
        textPaint.color = fgColor
        if (item.command?.type == KeyCommandTypes.OPEN_PAGE && item.command.value == "settings" && iconPaint.typeface != null) {
            val leftPart = "更多设置 "
            val rightPart = " App"
            val leftW = textPaint.measureText(leftPart)
            val rightW = textPaint.measureText(rightPart)
            val iconSize = fitted.textSizePx * 1.05f
            iconPaint.textSize = iconSize
            val iconW = iconPaint.measureText(KeytaoTablerIcons.ARROW_RIGHT)
            val totalW = leftW + iconW + rightW
            val startX = rect.centerX() - totalW / 2f
            textPaint.textAlign = Paint.Align.LEFT
            val textY = rect.centerY() + fitted.baselineOffsetPx
            canvas.drawText(leftPart, startX, textY, textPaint)
            drawIcon(canvas, KeytaoTablerIcons.ARROW_RIGHT, startX + leftW + iconW / 2f, rect.centerY(), iconSize, fgColor)
            canvas.drawText(rightPart, startX + leftW + iconW, textY, textPaint)
            return
        }
        textPaint.textAlign = Paint.Align.CENTER
        val maxWidth = (rect.width() - dp(SettingsPanelLayout.footerHorizontalPaddingDp) * 2f).coerceAtLeast(0f)
        val label = TextUtils.ellipsize(item.label, textPaint, maxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(label, rect.centerX(), rect.centerY() + fitted.baselineOffsetPx, textPaint)
    }

    private fun drawSettingsDivider(canvas: Canvas, rect: RectF) {
        val height = dp(SettingsPanelLayout.dividerHeightDp)
        paint.style = Paint.Style.FILL
        paint.color = theme.panelBorder.toArgb()
        canvas.drawRect(rect.left, rect.bottom - height, rect.right, rect.bottom, paint)
    }

    private fun shouldDrawSettingsDivider(item: CandidateDrawItem): Boolean {
        if (item.style == PanelItemStyle.SECTION || isSettingsFooterItem(item)) return false
        if (isColorPickerStyle(item.style)) return false
        val items = expandedCandidateItems()
        val index = items.indexOfFirst { it.index == item.index }
        val next = items.getOrNull(index + 1) ?: return false
        return next.style != PanelItemStyle.SECTION && !isSettingsFooterItem(next)
    }

    private fun isSettingsSegmentedItem(item: CandidateDrawItem): Boolean {
        return item.command?.type == KeyCommandTypes.SETTING && item.command.value == "colorScheme"
    }

    private fun settingsHitRect(item: CandidateDrawItem, rect: RectF): RectF = when {
        isSettingsFooterItem(item) -> rect
        isSettingsSegmentedItem(item) -> RectF(
            max(rect.left, rect.right - dp(SettingsPanelLayout.segmentWidthDp) * item.swatches.size),
            rect.top, rect.right, rect.bottom,
        )
        item.style == PanelItemStyle.OPTION -> RectF(
            max(rect.left, rect.right - dp(SettingsPanelLayout.toggleWidthDp)),
            rect.top, rect.right, rect.bottom,
        )
        item.style == PanelItemStyle.SWATCHES -> RectF(
            max(rect.left, settingsSwatchStartX(rect, item.swatches.size)),
            rect.top, rect.right, rect.bottom,
        )
        item.style == PanelItemStyle.SLIDER -> RectF(
            rect.left, rect.top + dp(SettingsPanelLayout.sliderTrackCenterYDp - 16f),
            rect.right, rect.top + dp(SettingsPanelLayout.sliderTrackCenterYDp + 16f),
        )
        else -> rect
    }

    private fun isSettingsFooterItem(item: CandidateDrawItem): Boolean {
        val command = item.command ?: return false
        return command.type == KeyCommandTypes.OPEN_PAGE ||
            (command.type == KeyCommandTypes.SETTING && command.value == "reset")
    }

    private fun settingsSwatchStartX(rect: RectF, count: Int): Float {
        val totalWidth = dp(SettingsPanelLayout.swatchDiameterDp) * count +
            dp(SettingsPanelLayout.swatchGapDp) * (count - 1).coerceAtLeast(0)
        return rect.right - totalWidth
    }

    private fun settingsFooterChipWidth(item: CandidateDrawItem): Float {
        fitTextSize(sp(panelFooterTextSizeSp()), dp(SettingsPanelLayout.footerChipHeightDp))
        return textPaint.measureText(item.label) + dp(SettingsPanelLayout.footerHorizontalPaddingDp) * 2f
    }

    private fun drawRimeEmptyState(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        textPaint.textAlign = Paint.Align.CENTER
        fitTextSize(sp(panelSecondaryTextSizeSp()), rect.height())
        textPaint.color = theme.commentColor.toArgb()
        val label = TextUtils.ellipsize(item.label, textPaint, rect.width(), TextUtils.TruncateAt.MIDDLE).toString()
        canvas.drawText(label, rect.centerX(), rect.centerY() + textBaselineOffset(textPaint), textPaint)
    }

    private fun drawRimeSectionHeader(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        val labelX = rect.left + dp(4f)
        textPaint.textAlign = Paint.Align.LEFT
        fitTextSize(sp(panelSectionTextSizeSp()), rect.height())
        textPaint.color = theme.commentColor.toArgb()
        canvas.drawText(item.label, labelX, rect.centerY() + textBaselineOffset(textPaint), textPaint)
        val lineLeft = labelX + textPaint.measureText(item.label) + dp(10f)
        if (lineLeft < rect.right) {
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = max(1f, dp(theme.candidateBorderWidthDp))
            paint.color = theme.panelBorder.toArgb()
            canvas.drawLine(lineLeft, rect.centerY(), rect.right, rect.centerY(), paint)
        }
    }

    private fun drawRimeSchemaRow(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        val radioCenterX = rect.left + dp(18f)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(if (item.selected) 2f else 1.4f)
        paint.color = if (item.selected) {
            theme.candidateSelectedForeground.toArgb()
        } else {
            theme.commentColor.toArgb()
        }
        canvas.drawCircle(radioCenterX, rect.centerY(), dp(7f), paint)
        if (item.selected) {
            paint.style = Paint.Style.FILL
            canvas.drawCircle(radioCenterX, rect.centerY(), dp(3.5f), paint)
        }

        val textLeft = rect.left + dp(36f)
        val badgeText = item.statusLabel?.takeIf(String::isNotBlank)
        var textRight = rect.right - dp(10f)
        if (badgeText != null) {
            val badgeWidth = dp(34f)
            val badgeHeight = dp(18f)
            val badgeRect = RectF(
                rect.right - dp(10f) - badgeWidth,
                rect.centerY() - badgeHeight / 2f,
                rect.right - dp(10f),
                rect.centerY() + badgeHeight / 2f,
            )
            textRight = badgeRect.left - dp(6f)
            paint.style = Paint.Style.FILL
            val badgeInk = (if (item.selected) theme.candidateSelectedForeground else theme.candidateForeground).toArgb()
            paint.color = (badgeInk and 0x00FFFFFF) or (0x24 shl 24)
            canvas.drawRoundRect(badgeRect, dp(5f), dp(5f), paint)
            textPaint.textAlign = Paint.Align.CENTER
            fitTextSize(sp(panelBadgeTextSizeSp()), badgeRect.height())
            textPaint.color = badgeInk
            canvas.drawText(badgeText, badgeRect.centerX(), badgeRect.centerY() + textBaselineOffset(textPaint), textPaint)
        }
        val maxWidth = (textRight - textLeft).coerceAtLeast(0f)
        textPaint.textAlign = Paint.Align.LEFT
        fitTextSize(sp(panelPrimaryTextSizeSp()), rect.height())
        textPaint.color = if (item.selected) theme.candidateSelectedForeground.toArgb() else theme.candidateForeground.toArgb()
        val name = TextUtils.ellipsize(item.label, textPaint, maxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(name, textLeft, rect.centerY() + textBaselineOffset(textPaint), textPaint)
    }

    private fun switchTrackRgba(): KeytaoRgba {
        val pageBg = effectiveExpandedBackgroundRgba()
        val rawChip = theme.toolbar.themeColor("buttonBackground").toRgba()
        val compositedChip = KeytaoColorMath.compositeOver(rawChip, pageBg)
        if (KeytaoColorMath.contrastRatio(compositedChip, pageBg) >= 1.14) {
            return compositedChip
        }
        val fallback = if (theme.isDark) KeytaoRgba(255, 255, 255, 38) else KeytaoRgba(90, 110, 160, 44)
        return KeytaoColorMath.compositeOver(fallback, pageBg)
    }

    private fun segmentedActiveSurfaceRgba(trackBg: KeytaoRgba): KeytaoRgba {
        val pageBg = effectiveExpandedBackgroundRgba()
        val candidates = if (theme.isDark) {
            listOf(
                KeytaoColorMath.compositeOver(theme.candidateSelectedBackground.toRgba(), pageBg),
                KeytaoColorMath.compositeOver(theme.toolbar.themeColor("selectedBackground").toRgba(), pageBg),
                KeytaoColorMath.compositeOver(theme.keyBackground.toRgba(), pageBg),
                KeytaoRgba(90, 91, 120, 255),
            )
        } else {
            listOf(
                KeytaoColorMath.compositeOver(theme.keyBackground.toRgba(), pageBg),
                KeytaoColorMath.compositeOver(theme.candidateSelectedBackground.toRgba(), pageBg),
                KeytaoRgba(255, 255, 255, 255),
            )
        }
        return candidates.firstOrNull { KeytaoColorMath.contrastRatio(it, trackBg) >= 1.18 }
            ?: candidates.maxByOrNull { KeytaoColorMath.contrastRatio(it, trackBg) }
            ?: candidates.last()
    }

    private fun drawRimeChoiceGroupSurface(canvas: Canvas, surface: ChoiceGroupSurface) {
        if (surface.title.isNotBlank() && surface.titleRect.width() > 0f) {
            textPaint.textAlign = Paint.Align.LEFT
            fitTextSize(sp(panelSecondaryTextSizeSp()), surface.titleRect.height())
            textPaint.color = theme.commentColor.toArgb()
            val label = TextUtils.ellipsize(
                surface.title,
                textPaint,
                surface.titleRect.width(),
                TextUtils.TruncateAt.END,
            ).toString()
            canvas.drawText(
                label,
                surface.titleRect.left,
                surface.titleRect.centerY() + textBaselineOffset(textPaint),
                textPaint,
            )
        }
        surface.trackRect?.let { trackRect ->
            paint.style = Paint.Style.FILL
            paint.color = switchTrackRgba().toArgb()
            canvas.drawRoundRect(trackRect, dp(10f), dp(10f), paint)
        }
    }

    private fun drawRimeSegmentedChoiceCell(
        canvas: Canvas,
        item: CandidateDrawItem,
        rect: RectF,
        pressed: Boolean,
    ) {
        val active = item.selected || pressed
        val trackBg = switchTrackRgba()
        val textBg = if (active) {
            val fill = segmentedActiveSurfaceRgba(trackBg)
            val radius = dp(7.5f)
            if (item.selected && !theme.isDark) {
                drawSurfaceShadow(canvas, rect, pressed = false, cornerRadiusDp = 7.5f)
            }
            paint.style = Paint.Style.FILL
            paint.color = fill.toArgb()
            canvas.drawRoundRect(rect, radius, radius, paint)
            fill
        } else {
            trackBg
        }
        val preferredFg = if (active) theme.candidateForeground.toRgba() else theme.commentColor.toRgba()
        val textColor = KeytaoColorMath.readableForeground(
            preferred = preferredFg,
            over = textBg,
            minRatio = if (active) 4.5 else 3.5,
        ).toArgb()
        val previousTypeface = textPaint.typeface
        if (item.selected) {
            textPaint.typeface = Typeface.create(theme.typeface, Typeface.BOLD)
        }
        textPaint.textAlign = Paint.Align.CENTER
        fitTextSize(sp(panelSecondaryTextSizeSp()), rect.height())
        textPaint.color = textColor
        val maxWidth = (rect.width() - dp(6f)).coerceAtLeast(0f)
        val label = TextUtils.ellipsize(item.text, textPaint, maxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(label, rect.centerX(), rect.centerY() + textBaselineOffset(textPaint), textPaint)
        textPaint.typeface = previousTypeface
    }

    private fun drawRimeRadioOptionCell(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        val radioCenterX = rect.left + dp(15f)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(if (item.selected) 2f else 1.4f)
        paint.color = if (item.selected) {
            theme.candidateSelectedForeground.toArgb()
        } else {
            theme.commentColor.toArgb()
        }
        canvas.drawCircle(radioCenterX, rect.centerY(), dp(5f), paint)
        if (item.selected) {
            paint.style = Paint.Style.FILL
            canvas.drawCircle(radioCenterX, rect.centerY(), dp(2.5f), paint)
        }
        val textLeft = rect.left + dp(26f)
        val maxWidth = (rect.right - dp(10f) - textLeft).coerceAtLeast(0f)
        textPaint.textAlign = Paint.Align.LEFT
        fitTextSize(sp(panelPrimaryTextSizeSp()), rect.height())
        textPaint.color = if (item.selected) {
            theme.candidateSelectedForeground.toArgb()
        } else {
            theme.candidateForeground.toArgb()
        }
        val label = TextUtils.ellipsize(item.text, textPaint, maxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(label, textLeft, rect.centerY() + textBaselineOffset(textPaint), textPaint)
    }

    private fun drawRimeOptionPill(
        canvas: Canvas,
        item: CandidateDrawItem,
        rect: RectF,
        pressed: Boolean = false,
    ) {
        if (pressed) {
            paint.style = Paint.Style.FILL
            paint.color = switchTrackRgba().toArgb()
            canvas.drawRoundRect(rect, dp(8f), dp(8f), paint)
        }
        val switchWidth = dp(42f)
        val switchHeight = dp(25f)
        val switchRight = rect.right - dp(6f)
        val switchLeft = (switchRight - switchWidth).coerceAtLeast(rect.left)
        val switchTop = rect.centerY() - switchHeight / 2f
        val switchRect = RectF(switchLeft, switchTop, switchRight, switchTop + switchHeight)

        val textLeft = rect.left + dp(6f)
        val maxWidth = (switchLeft - dp(8f) - textLeft).coerceAtLeast(0f)
        textPaint.textAlign = Paint.Align.LEFT
        fitTextSize(sp(panelPrimaryTextSizeSp()), rect.height())
        textPaint.color = theme.candidateForeground.toArgb()
        val label = TextUtils.ellipsize(item.label, textPaint, maxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(label, textLeft, rect.centerY() + textBaselineOffset(textPaint), textPaint)

        paint.style = Paint.Style.FILL
        paint.color = if (item.selected) {
            readableAccentArgb(effectiveExpandedBackgroundRgba())
        } else {
            switchTrackRgba().toArgb()
        }
        canvas.drawRoundRect(switchRect, switchHeight / 2f, switchHeight / 2f, paint)

        val thumbDiameter = dp(19f)
        val thumbRadius = thumbDiameter / 2f
        val thumbInset = (switchHeight - thumbDiameter) / 2f
        val thumbCenterX = if (item.selected) {
            switchRect.right - thumbInset - thumbRadius
        } else {
            switchRect.left + thumbInset + thumbRadius
        }
        val thumbCenterY = switchRect.centerY()
        paint.color = Color.argb(56, 0, 0, 0)
        canvas.drawCircle(thumbCenterX, thumbCenterY + dp(1f), thumbRadius, paint)
        paint.color = Color.WHITE
        canvas.drawCircle(thumbCenterX, thumbCenterY, thumbRadius, paint)
    }

    private fun drawCandidateGridCell(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        val maxWidth = (rect.width() - dp(12f)).coerceAtLeast(0f)
        val stacked = KeytaoInkText.fitStackedTwoLines(
            typeface = textPaint.typeface,
            topDesiredPx = sp(candidateTextSizeSp()),
            bottomDesiredPx = sp(candidateCommentSizeSp()),
            gapPx = dp(2f),
            boxHeightPx = rect.height(),
            maxFillRatio = 0.86f,
        )
        textPaint.textAlign = Paint.Align.CENTER
        textPaint.textSize = stacked.topSizePx
        textPaint.color = if (item.selected) theme.candidateSelectedForeground.toArgb() else theme.candidateForeground.toArgb()
        val label = TextUtils.ellipsize(item.label, textPaint, maxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(label, rect.centerX(), rect.centerY() + stacked.topBaselineOffsetPx, textPaint)

        val caption = listOfNotNull(item.text.takeIf { it.isNotBlank() }, item.comment?.takeIf { theme.showComment && it.isNotBlank() })
            .joinToString(" ")
        textPaint.textSize = stacked.bottomSizePx
        textPaint.color = if (item.selected) theme.selectedCommentColor.toArgb() else theme.commentColor.toArgb()
        val ellipsizedCaption = TextUtils.ellipsize(caption, textPaint, maxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(ellipsizedCaption, rect.centerX(), rect.centerY() + stacked.bottomBaselineOffsetPx, textPaint)
    }

    private fun drawClipboardCandidateRow(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        val padding = dp(candidatePaddingXDp())
        val inlineGap = dp(candidateInlineGapDp())
        val deleteWidth = dp(config.clipboardDeleteHitWidthDp)
        val deleteLeft = rect.right - deleteWidth - dp(64f)
        val centerY = rect.centerY()
        var textX = rect.left + padding
        textPaint.textAlign = Paint.Align.LEFT
        if (item.label.isNotBlank()) {
            fitTextSize(sp(panelSecondaryTextSizeSp()), rect.height())
            textPaint.color = if (item.selected) theme.selectedLabelColor.toArgb() else theme.labelColor.toArgb()
            canvas.drawText(item.label, textX, centerY + textBaselineOffset(textPaint), textPaint)
            textX += textPaint.measureText(item.label) + inlineGap
        }
        val relativeTime = item.clipboardEntry?.timestamp?.let(::cachedClipboardRelativeTime).orEmpty()
        var rightLimit = deleteLeft - padding
        if (relativeTime.isNotEmpty()) {
            fitTextSize(sp(panelSecondaryTextSizeSp()), rect.height())
            val timeWidth = textPaint.measureText(relativeTime)
            if (rightLimit - textX > timeWidth + dp(36f)) {
                textPaint.textAlign = Paint.Align.RIGHT
                textPaint.color = if (item.selected) theme.selectedCommentColor.toArgb() else theme.commentColor.toArgb()
                canvas.drawText(relativeTime, rightLimit, centerY + textBaselineOffset(textPaint), textPaint)
                rightLimit -= timeWidth + dp(8f)
            }
        }
        textPaint.textAlign = Paint.Align.LEFT
        fitTextSize(sp(panelPrimaryTextSizeSp()), rect.height())
        textPaint.color = if (item.selected) theme.candidateSelectedForeground.toArgb() else theme.candidateForeground.toArgb()
        val maxWidth = (rightLimit - textX).coerceAtLeast(0f)
        val preview = TextUtils.ellipsize(item.text, textPaint, maxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(preview, textX, centerY + textBaselineOffset(textPaint), textPaint)

        drawClipboardDelete(canvas, item, rect)
    }

    private fun drawClipboardMediaRow(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        val entry = item.clipboardEntry ?: return
        val inset = dp(8f)
        val side = (rect.height() - 2 * inset).coerceAtLeast(0f)
        val thumbnailRect = RectF(rect.left + inset, rect.top + inset, rect.left + inset + side, rect.bottom - inset)
        val thumb = entry.thumb
        if (thumb != null) {
            val scale = minOf(side / thumb.width, side / thumb.height)
            val halfWidth = thumb.width * scale / 2f
            val halfHeight = thumb.height * scale / 2f
            val target = RectF(thumbnailRect.centerX() - halfWidth, thumbnailRect.centerY() - halfHeight,
                thumbnailRect.centerX() + halfWidth, thumbnailRect.centerY() + halfHeight)
            paint.style = Paint.Style.FILL
            paint.alpha = 255
            canvas.drawBitmap(thumb, null, target, paint)
        } else {
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = max(1f, dp(0.7f))
            paint.color = theme.candidateBorderColor.toArgb()
            canvas.drawRoundRect(thumbnailRect, dp(5f), dp(5f), paint)
            textPaint.textAlign = Paint.Align.CENTER
            fitTextSize(sp(panelSecondaryTextSizeSp()), thumbnailRect.height())
            textPaint.color = if (item.selected) theme.selectedCommentColor.toArgb() else theme.commentColor.toArgb()
            val kind = when {
                entry.mime?.startsWith("image/") == true -> "IMG"
                entry.mime?.startsWith("video/") == true -> "VID"
                else -> "DOC"
            }
            canvas.drawText(kind, thumbnailRect.centerX(), thumbnailRect.centerY() + textBaselineOffset(textPaint), textPaint)
        }
        val textX = thumbnailRect.right + inset
        var rightLimit = rect.right - dp(config.clipboardDeleteHitWidthDp + 64f) - inset
        val relativeTime = cachedClipboardRelativeTime(entry.timestamp)
        if (relativeTime.isNotEmpty()) {
            fitTextSize(sp(panelSecondaryTextSizeSp()), rect.height())
            val timeWidth = textPaint.measureText(relativeTime)
            if (rightLimit - textX > timeWidth + dp(36f)) {
                textPaint.textAlign = Paint.Align.RIGHT
                textPaint.color = if (item.selected) theme.selectedCommentColor.toArgb() else theme.commentColor.toArgb()
                canvas.drawText(relativeTime, rightLimit, rect.centerY() + textBaselineOffset(textPaint), textPaint)
                rightLimit -= timeWidth + dp(8f)
            }
        }
        textPaint.textAlign = Paint.Align.LEFT
        fitTextSize(sp(panelPrimaryTextSizeSp()), rect.height())
        textPaint.color = if (item.selected) theme.candidateSelectedForeground.toArgb() else theme.candidateForeground.toArgb()
        val maxWidth = (rightLimit - textX).coerceAtLeast(0f)
        val preview = TextUtils.ellipsize(item.text, textPaint, maxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(preview, textX, rect.centerY() + textBaselineOffset(textPaint), textPaint)
        drawClipboardDelete(canvas, item, rect)
    }

    private fun drawClipboardDelete(canvas: Canvas, item: CandidateDrawItem, rect: RectF) {
        val deleteWidth = dp(config.clipboardDeleteHitWidthDp)
        val deleteLeft = rect.right - deleteWidth
        val centerY = rect.centerY()
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = max(1f, dp(0.7f))
        paint.color = theme.candidateBorderColor.toArgb()
        canvas.drawLine(deleteLeft, rect.top + dp(7f), deleteLeft, rect.bottom - dp(7f), paint)
        textPaint.textAlign = Paint.Align.CENTER
        fitTextSize(sp(panelSecondaryTextSizeSp()), rect.height())
        textPaint.color = if (item.selected) theme.selectedCommentColor.toArgb() else theme.commentColor.toArgb()
        canvas.drawText("删除", deleteLeft + deleteWidth / 2f, centerY + textBaselineOffset(textPaint), textPaint)
        canvas.drawText(
            clipboardPinLabel(item.clipboardKey.orEmpty(), item.style == PanelItemStyle.MEDIA),
            deleteLeft - dp(32f), centerY + textBaselineOffset(textPaint), textPaint,
        )
    }

    private fun drawInlineCandidateOption(canvas: Canvas, item: CandidateDrawItem, rect: RectF, stacked: Boolean = false) {
        val stackedComment = belowComment(item)
        if (stacked || stackedComment != null) {
            drawStackedCandidateOption(canvas, item, stackedComment, rect)
            return
        }
        textPaint.textAlign = Paint.Align.LEFT
        var textX = rect.left + dp(candidatePaddingXDp())
        val inlineGap = dp(candidateInlineGapDp())
        canvas.save()
        canvas.clipRect(rect.left + dp(4f), rect.top, rect.right - dp(4f), rect.bottom)
        if (item.label.isNotBlank()) {
            fitTextSize(sp(candidateLabelSizeSp()), rect.height())
            textPaint.color = if (item.selected) theme.selectedLabelColor.toArgb() else theme.labelColor.toArgb()
            canvas.drawText(item.label, textX, rect.centerY() + textBaselineOffset(textPaint), textPaint)
            textX += textPaint.measureText(item.label) + inlineGap
        }
        fitTextSize(sp(candidateTextSizeSp()), rect.height())
        textPaint.color = if (item.selected) theme.candidateSelectedForeground.toArgb() else theme.candidateForeground.toArgb()
        canvas.drawText(item.text, textX, rect.centerY() + textBaselineOffset(textPaint), textPaint)
        textX += textPaint.measureText(item.text) + inlineGap
        item.comment?.takeIf { theme.showComment && it.isNotBlank() }?.let { comment ->
            fitTextSize(sp(candidateCommentSizeSp()), rect.height())
            textPaint.color = if (item.selected) theme.selectedCommentColor.toArgb() else theme.commentColor.toArgb()
            canvas.drawText(comment, textX, rect.centerY() + textBaselineOffset(textPaint), textPaint)
        }
        canvas.restore()
    }

    private fun drawStackedCandidateOption(canvas: Canvas, item: CandidateDrawItem, comment: String?, rect: RectF) {
        canvas.save()
        canvas.clipRect(rect)
        textPaint.textAlign = Paint.Align.LEFT
        val stacked = KeytaoInkText.fitStackedTwoLines(
            typeface = textPaint.typeface,
            topDesiredPx = sp(candidateTextSizeSp()),
            bottomDesiredPx = sp(candidateCommentSizeSp()),
            gapPx = dp(1.5f),
            boxHeightPx = rect.height(),
            maxFillRatio = 0.88f,
        )
        val padding = dp(candidatePaddingXDp())
        var x = rect.left + padding
        if (item.label.isNotBlank()) {
            textPaint.textSize = sp(candidateLabelSizeSp() * stacked.scale)
            textPaint.color = if (item.selected) theme.selectedLabelColor.toArgb() else theme.labelColor.toArgb()
            canvas.drawText(item.label, x, rect.centerY() + stacked.topBaselineOffsetPx, textPaint)
            x += textPaint.measureText(item.label) + dp(candidateInlineGapDp())
        }
        val bodyWidth = (rect.right - padding - x).coerceAtLeast(0f)
        textPaint.textSize = stacked.topSizePx
        textPaint.color = if (item.selected) theme.candidateSelectedForeground.toArgb() else theme.candidateForeground.toArgb()
        val word = TextUtils.ellipsize(item.text, textPaint, bodyWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(word, x, rect.centerY() + stacked.topBaselineOffsetPx, textPaint)
        if (comment != null) {
            textPaint.textSize = stacked.bottomSizePx
            textPaint.color = if (item.selected) theme.selectedCommentColor.toArgb() else theme.commentColor.toArgb()
            val annotation = TextUtils.ellipsize(comment, textPaint, bodyWidth, TextUtils.TruncateAt.END).toString()
            canvas.drawText(annotation, x, rect.centerY() + stacked.bottomBaselineOffsetPx, textPaint)
        }
        canvas.restore()
    }

    private fun drawToolbar(
        canvas: Canvas,
        barHeight: Float,
        leftPadding: Float,
        drawLogo: Boolean = true,
    ) {
        val viewport = RectF(leftPadding, 0f, leftPadding + toolbarViewportWidth, barHeight)
        canvas.save()
        canvas.clipRect(viewport)
        toolbarRects.forEach { toolbar -> drawToolbarChip(canvas, toolbar.copy(rect = toolbar.drawingRect)) }
        canvas.restore()
        if (drawLogo) {
            drawKeytaoLogo(canvas, barHeight, leftPadding, toolbarLogoSize)
        }
    }

    private fun resolveCurrentMemoryStripColors(): KeytaoMemoryStripColors =
        resolveMemoryStripColors(
            isDark = theme.isDark,
            panelBackground = theme.panelBackground.toRgba(),
            toolbarBackground = theme.toolbar.themeColor("background").toRgba(),
            toolbarForeground = theme.toolbar.themeColor("foreground").toRgba(),
            candidateForeground = theme.candidateForeground.toRgba(),
            keyForeground = theme.keyForeground.toRgba(),
            accentColor = theme.accentColor.toRgba(),
            selectedLabelColor = theme.selectedLabelColor.toRgba(),
            activeBorderColor = theme.toolbar.themeColor("activeBorderColor").toRgba(),
            selectedBackground = theme.candidateSelectedBackground.toRgba(),
        )

    private fun memoryReminderActionRectLayout(
        barHeight: Float,
        leftPadding: Float,
        barEffectiveWidth: Float = width.toFloat(),
    ): RectF? {
        if (memoryReminderStep == null || width <= 0) return null
        val controlHeight = barControlHeight(barHeight)
        fitTextSize(sp(13.5f), controlHeight)
        textPaint.isFakeBoldText = true
        val actionWidth = textPaint.measureText(KeytaoMemoryReminder.ACTION_LABEL)
        textPaint.isFakeBoldText = false
        val layout = computeMemoryStripLayout(
            width = barEffectiveWidth,
            barHeight = barHeight,
            density = resources.displayMetrics.density,
            actionTextWidth = actionWidth,
            leftPadding = leftPadding,
        )
        return RectF(layout.actionLeft, layout.actionTop, layout.actionRight, layout.actionBottom)
    }

    private fun drawMemoryReminderStrip(
        canvas: Canvas,
        barHeight: Float,
        leftPadding: Float,
        barEffectiveWidth: Float = width.toFloat(),
    ) {
        val step = memoryReminderStep ?: return
        val colors = resolveCurrentMemoryStripColors()
        val controlHeight = barControlHeight(barHeight)
        val fitted = fitTextSize(sp(13.5f), controlHeight)
        textPaint.isFakeBoldText = true
        val actionWidth = textPaint.measureText(KeytaoMemoryReminder.ACTION_LABEL)
        textPaint.isFakeBoldText = false
        val layout = computeMemoryStripLayout(
            width = barEffectiveWidth,
            barHeight = barHeight,
            density = resources.displayMetrics.density,
            actionTextWidth = actionWidth,
            leftPadding = leftPadding,
        )

        drawMemoryHistoryIcon(canvas, layout.iconLeft, layout.iconTop, layout.iconSize, colors.iconColor.toArgb())

        val availableTextWidth = (layout.textRight - layout.textLeft).coerceAtLeast(0f)
        if (availableTextWidth > 0f) {
            val message = KeytaoMemoryReminder.message(step)
            val displayText = TextUtils.ellipsize(
                message,
                textPaint,
                availableTextWidth,
                TextUtils.TruncateAt.END,
            ).toString()
            textPaint.color = colors.textColor.toArgb()
            textPaint.textAlign = Paint.Align.LEFT
            canvas.save()
            canvas.clipRect(layout.textLeft, 0f, layout.textRight, barHeight)
            canvas.drawText(displayText, layout.textLeft, layout.centerY + fitted.baselineOffsetPx, textPaint)
            canvas.restore()
        }

        val actionRect = RectF(layout.actionLeft, layout.actionTop, layout.actionRight, layout.actionBottom)
        if (memoryReminderActionPressed) {
            paint.style = Paint.Style.FILL
            paint.color = colors.actionPressedBackground.toArgb()
            canvas.drawRoundRect(actionRect, dp(8f), dp(8f), paint)
        }
        textPaint.isFakeBoldText = true
        textPaint.color = (if (memoryReminderActionPressed) colors.actionPressedTextColor else colors.actionTextColor).toArgb()
        textPaint.textAlign = Paint.Align.CENTER
        canvas.drawText(
            KeytaoMemoryReminder.ACTION_LABEL,
            layout.actionTextCenterX,
            layout.centerY + fitted.baselineOffsetPx,
            textPaint,
        )
        textPaint.isFakeBoldText = false
    }

    private fun drawMemoryHistoryIcon(canvas: Canvas, left: Float, top: Float, size: Float, color: Int) {
        val scale = size / 24f
        val prevStyle = paint.style
        val prevCap = paint.strokeCap
        val prevJoin = paint.strokeJoin
        val prevWidth = paint.strokeWidth
        paint.style = Paint.Style.STROKE
        paint.color = color
        paint.strokeWidth = max(1.3f, 1.9f * scale)
        paint.strokeCap = Paint.Cap.ROUND
        paint.strokeJoin = Paint.Join.ROUND

        val oval = RectF(
            left + 3f * scale,
            top + 3f * scale,
            left + 21f * scale,
            top + 21f * scale,
        )
        memoryHistoryIconPath.reset()
        // Outer open circle from ~9:15 clockwise to ~8:15 (Tabler history icon)
        memoryHistoryIconPath.arcTo(oval, 186f, 328f, true)
        // Counter-clockwise arrow head at lower-left
        memoryHistoryIconPath.moveTo(left + 3.05f * scale, top + 19.6f * scale)
        memoryHistoryIconPath.lineTo(left + 3.05f * scale, top + 15f * scale)
        memoryHistoryIconPath.lineTo(left + 7.65f * scale, top + 15f * scale)
        // Clock hands: 12 o'clock -> center -> 4:30
        memoryHistoryIconPath.moveTo(left + 12f * scale, top + 8f * scale)
        memoryHistoryIconPath.lineTo(left + 12f * scale, top + 12f * scale)
        memoryHistoryIconPath.lineTo(left + 14.5f * scale, top + 14f * scale)
        canvas.drawPath(memoryHistoryIconPath, paint)

        paint.style = prevStyle
        paint.strokeCap = prevCap
        paint.strokeJoin = prevJoin
        paint.strokeWidth = prevWidth
    }

    private fun drawUnifiedSearchBar(canvas: Canvas) {
        val effectiveBg = effectiveKeyboardBackgroundRgba()
        val toolbarFg = KeytaoColorMath.readableForeground(
            preferred = theme.toolbar.themeColor("foreground").toRgba(),
            over = effectiveBg,
            fallbacks = listOf(theme.keyForeground.toRgba(), theme.candidateForeground.toRgba()),
            minRatio = 4.5,
        ).toArgb()
        val pressedBg = theme.toolbar.themeColor("pressedBackground").toArgb()

        // Left: back button (transparent idle, pressed radius 9dp)
        searchBackRect?.let { backRect ->
            if (searchBarPressedPart == SearchBarPart.BACK) {
                paint.style = Paint.Style.FILL
                paint.color = pressedBg
                canvas.drawRoundRect(backRect, dp(9f), dp(9f), paint)
            }
            drawCompactBackChevron(canvas, backRect, toolbarFg)
        }

        // Right: language icon key (exact same chip style & icon as toolbar)
        searchLangRect?.let { langRect ->
            val langPressed = searchBarPressedPart == SearchBarPart.LANG
            drawToolbarSurface(canvas, langRect, pressed = langPressed, active = true, selected = false)
            val icon = if (unifiedSearchEnglishMode) ToolbarIcon.ENGLISH else ToolbarIcon.CHINESE
            val iconColor = toolbarForegroundColor(pressed = langPressed, active = true)
            drawToolbarIcon(canvas, icon, langRect, iconColor, fallbackLabel = languageModeLabel(unifiedSearchEnglishMode))
        }

        // Middle: either Chinese composing preedit + candidates strip, or search field
        val fieldRect = searchFieldRect ?: return
        if (isSearchComposingChinese()) {
            drawUnifiedSearchComposingStrip(canvas, fieldRect)
            return
        }

        val radius = dp(9f)
        paint.style = Paint.Style.FILL
        paint.color = theme.keyBackground.toArgb()
        canvas.drawRoundRect(fieldRect, radius, radius, paint)
        val borderColor = theme.panelBorder.toArgb()
        if (Color.alpha(borderColor) > 0) {
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = max(1f, dp(0.75f))
            paint.color = Color.argb((Color.alpha(borderColor) * 0.55f).roundToInt(), Color.red(borderColor), Color.green(borderColor), Color.blue(borderColor))
            canvas.drawRoundRect(fieldRect, radius, radius, paint)
        }

        val fieldBg = KeytaoColorMath.compositeOver(theme.keyBackground.toRgba(), effectiveBg)
        val mutedColor = KeytaoColorMath.readableForeground(
            preferred = theme.commentColor.toRgba(),
            over = fieldBg,
            fallbacks = listOf(theme.keyForeground.toRgba()),
            minRatio = 3.0,
        ).toArgb()
        val textColor = KeytaoColorMath.readableForeground(
            preferred = theme.keyForeground.toRgba(),
            over = fieldBg,
            fallbacks = listOf(theme.candidateForeground.toRgba()),
            minRatio = 4.5,
        ).toArgb()
        val iconSize = dp(17f)
        val iconLeft = fieldRect.left + dp(9f)
        val iconRect = RectF(iconLeft, fieldRect.centerY() - iconSize / 2f, iconLeft + iconSize, fieldRect.centerY() + iconSize / 2f)
        drawSearchMagnifier(canvas, iconRect, mutedColor)

        val clearRect = searchClearRect
        if (clearRect != null) {
            if (searchBarPressedPart == SearchBarPart.CLEAR) {
                paint.style = Paint.Style.FILL
                paint.color = pressedBg
                canvas.drawRoundRect(
                    RectF(clearRect.left + dp(3f), clearRect.top + dp(3f), clearRect.right - dp(3f), clearRect.bottom - dp(3f)),
                    dp(7f),
                    dp(7f),
                    paint,
                )
            }
            drawCompactCloseCross(canvas, clearRect, mutedColor)
        }

        val textLeft = iconRect.right + dp(7f)
        val textRight = (clearRect?.left ?: (fieldRect.right - dp(9f))).coerceAtLeast(textLeft)
        val caretW = dp(1.5f)
        val caretH = dp(17f)
        val caretColor = readableAccentArgb(fieldBg)
        val query = emojiSearchQuery.orEmpty()

        canvas.save()
        canvas.clipRect(textLeft, fieldRect.top, textRight, fieldRect.bottom)
        textPaint.typeface = theme.typeface
        textPaint.textAlign = Paint.Align.LEFT
        val fittedSearch = fitTextSize(sp(15f), fieldRect.height())
        val baselineY = fieldRect.centerY() + fittedSearch.baselineOffsetPx
        val effectiveCaretH = minOf(caretH, (fieldRect.height() - dp(6f)).coerceAtLeast(dp(8f)))
        val caretTop = fieldRect.centerY() - effectiveCaretH / 2f

        if (query.isEmpty()) {
            paint.style = Paint.Style.FILL
            paint.color = caretColor
            canvas.drawRect(textLeft, caretTop, textLeft + caretW, caretTop + effectiveCaretH, paint)
            textPaint.color = mutedColor
            canvas.drawText("搜索表情和符号", textLeft + caretW + dp(4f), baselineY, textPaint)
        } else {
            val measured = textPaint.measureText(query)
            val available = (textRight - textLeft - caretW - dp(3f)).coerceAtLeast(0f)
            val drawX = if (measured > available) textLeft - (measured - available) else textLeft
            textPaint.color = textColor
            canvas.drawText(query, drawX, baselineY, textPaint)
            val caretX = drawX + measured + dp(1.5f)
            paint.style = Paint.Style.FILL
            paint.color = caretColor
            canvas.drawRect(caretX, caretTop, caretX + caretW, caretTop + effectiveCaretH, paint)
        }
        canvas.restore()
    }

    private fun drawUnifiedSearchComposingStrip(canvas: Canvas, fieldRect: RectF) {
        val effectiveBg = effectiveKeyboardBackgroundRgba()
        val mutedColor = KeytaoColorMath.readableForeground(
            preferred = theme.commentColor.toRgba(),
            over = effectiveBg,
            fallbacks = listOf(theme.keyForeground.toRgba()),
            minRatio = 3.0,
        ).toArgb()
        val primaryFg = KeytaoColorMath.readableForeground(
            preferred = theme.candidateForeground.toRgba(),
            over = effectiveBg,
            fallbacks = listOf(theme.keyForeground.toRgba()),
            minRatio = 4.5,
        ).toArgb()
        val selBgRaw = theme.toolbar.themeColor("selectedBackground").toRgba()
        val selPill = selBgRaw.copy(alpha = max(selBgRaw.alpha, 218))
        val effectiveSelBg = KeytaoColorMath.compositeOver(selPill, effectiveBg)
        val selFg = KeytaoColorMath.readableForeground(
            preferred = theme.toolbar.themeColor("selectedForeground").toRgba(),
            over = effectiveSelBg,
            fallbacks = listOf(theme.candidateSelectedForeground.toRgba(), theme.keyForeground.toRgba()),
            minRatio = 4.5,
        ).toArgb()

        canvas.save()
        canvas.clipRect(fieldRect)
        val preeditText = emojiSearchQuery.orEmpty() + state.preedit
        if (preeditText.isNotEmpty()) {
            textPaint.typeface = theme.typeface
            textPaint.textAlign = Paint.Align.LEFT
            fitTextSize(sp(13f), fieldRect.height())
            textPaint.color = mutedColor
            canvas.drawText(
                preeditText,
                fieldRect.left + dp(2f) - candidateScrollX,
                fieldRect.centerY() + textBaselineOffset(textPaint),
                textPaint,
            )
        }
        for (cand in candidateRects) {
            val rect = cand.drawingRect
            val pressed = pressedInlineCandidate?.pageIndex == cand.pageIndex
            if (cand.selected || pressed) {
                paint.style = Paint.Style.FILL
                paint.color = if (cand.selected) selPill.toArgb() else theme.toolbar.themeColor("pressedBackground").toArgb()
                canvas.drawRoundRect(rect, dp(9f), dp(9f), paint)
            }
            textPaint.typeface = if (cand.selected) Typeface.create(theme.typeface, Typeface.BOLD) else theme.typeface
            textPaint.textAlign = Paint.Align.CENTER
            fitTextSize(sp(18f), rect.height())
            textPaint.color = if (cand.selected) selFg else primaryFg
            canvas.drawText(cand.label, rect.centerX(), rect.centerY() + textBaselineOffset(textPaint), textPaint)
        }
        textPaint.typeface = theme.typeface
        canvas.restore()
    }

    private fun drawSearchResultStrip(canvas: Canvas) {
        val viewport = searchStripViewport
        if (viewport.isEmpty) return
        val effectiveBg = effectiveKeyboardBackgroundRgba()
        val mutedColor = KeytaoColorMath.readableForeground(
            preferred = theme.commentColor.toRgba(),
            over = effectiveBg,
            fallbacks = listOf(theme.keyForeground.toRgba()),
            minRatio = 3.0,
        ).toArgb()
        val primaryFg = KeytaoColorMath.readableForeground(
            preferred = theme.keyForeground.toRgba(),
            over = effectiveBg,
            fallbacks = listOf(theme.candidateForeground.toRgba()),
            minRatio = 4.5,
        ).toArgb()
        val pressedBg = theme.toolbar.themeColor("pressedBackground").toArgb()

        canvas.save()
        canvas.clipRect(viewport)
        if (searchStripItems.isEmpty()) {
            if (effectiveSearchQuery().isNotBlank()) {
                textPaint.typeface = theme.typeface
                textPaint.textAlign = Paint.Align.CENTER
                fitTextSize(sp(14f), viewport.height())
                textPaint.color = mutedColor
                canvas.drawText("没有找到", viewport.centerX(), viewport.centerY() + textBaselineOffset(textPaint), textPaint)
            }
            canvas.restore()
            return
        }

        searchStripDividerX?.let { divX ->
            if (divX >= viewport.left && divX <= viewport.right) {
                val lineHalfH = dp(11f)
                val sep = theme.panelBorder.toArgb()
                paint.style = Paint.Style.STROKE
                paint.strokeWidth = max(1f, dp(1f))
                paint.color = Color.argb(max(Color.alpha(sep), 90), Color.red(sep), Color.green(sep), Color.blue(sep))
                canvas.drawLine(divX, viewport.centerY() - lineHalfH, divX, viewport.centerY() + lineHalfH, paint)
            }
        }

        textPaint.typeface = theme.typeface
        textPaint.textAlign = Paint.Align.CENTER
        for (item in searchStripItems) {
            val rect = item.drawingRect
            if (pressedSearchStripItem === item) {
                paint.style = Paint.Style.FILL
                paint.color = pressedBg
                canvas.drawRoundRect(
                    RectF(rect.left + dp(1f), rect.top + dp(1f), rect.right - dp(1f), rect.bottom - dp(1f)),
                    dp(8f),
                    dp(8f),
                    paint,
                )
            }
            fitTextSize(
                sp(when {
                    item.isEmoji -> 26f
                    item.isWide -> 14f
                    else -> 21f
                }),
                rect.height(),
            )
            textPaint.color = primaryFg
            val text = if (item.isWide) {
                TextUtils.ellipsize(item.text, textPaint, (rect.width() - dp(8f)).coerceAtLeast(dp(12f)), TextUtils.TruncateAt.END).toString()
            } else {
                item.text
            }
            val drawX = rect.centerX() + symbolOpticalOffsetX(
                text = text,
                isEmoji = item.isEmoji,
                isWide = item.isWide,
                cellWidth = rect.width(),
            )
            canvas.drawText(text, drawX, rect.centerY() + textBaselineOffset(textPaint), textPaint)
        }
        canvas.restore()
    }

    private fun symbolOpticalOffsetX(
        text: String,
        isEmoji: Boolean,
        isWide: Boolean,
        cellWidth: Float,
    ): Float {
        if (isEmoji || isWide || text.isEmpty()) return 0f
        val advance = textPaint.measureText(text)
        textPaint.getTextBounds(text, 0, text.length, symbolInkBounds)
        return KeytaoSymbolOpticalCenter.horizontalOffsetPx(
            text = text,
            isEmoji = isEmoji,
            isWide = isWide,
            advanceWidthPx = advance,
            inkLeftPx = symbolInkBounds.left.toFloat(),
            inkRightPx = symbolInkBounds.right.toFloat(),
            cellWidthPx = cellWidth,
        )
    }

    private fun drawSearchMagnifier(canvas: Canvas, rect: RectF, color: Int) {
        val size = min(rect.width(), rect.height())
        if (iconPaint.typeface != null) {
            drawIcon(canvas, KeytaoTablerIcons.SEARCH, rect.centerX(), rect.centerY(), size, color)
            return
        }
        val cx = rect.centerX() - size * 0.08f
        val cy = rect.centerY() - size * 0.08f
        val radius = size * 0.28f
        val prevCap = paint.strokeCap
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(1.7f)
        paint.strokeCap = Paint.Cap.ROUND
        paint.color = color
        canvas.drawCircle(cx, cy, radius, paint)
        canvas.drawLine(cx + radius * 0.72f, cy + radius * 0.72f, cx + radius * 1.45f, cy + radius * 1.45f, paint)
        paint.strokeCap = prevCap
    }

    private fun drawCompactCloseCross(canvas: Canvas, rect: RectF, color: Int) {
        if (iconPaint.typeface != null) {
            val size = minOf(dp(17f), rect.width() * 0.56f, rect.height() * 0.56f)
            drawIcon(canvas, KeytaoTablerIcons.X, rect.centerX(), rect.centerY(), size, color)
            return
        }
        val half = min(rect.width(), rect.height()) * 0.17f
        val cx = rect.centerX()
        val cy = rect.centerY()
        val prevCap = paint.strokeCap
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(1.8f)
        paint.strokeCap = Paint.Cap.ROUND
        paint.color = color
        canvas.drawLine(cx - half, cy - half, cx + half, cy + half, paint)
        canvas.drawLine(cx + half, cy - half, cx - half, cy + half, paint)
        paint.strokeCap = prevCap
    }

    private fun toolbarLayout(
        barHeight: Float,
        leftPadding: Float,
        barEffectiveWidth: Float = width.toFloat(),
        omitLogo: Boolean = false,
    ): List<ToolbarRect> {
        val actions = toolbarActions()
        val preferredWidths = actions.map { toolbarChipWidth(it) }
        val availableWidth = (barEffectiveWidth - leftPadding * 2f).coerceAtLeast(0f)
        val gapCount = (actions.size - 1).coerceAtLeast(0)
        val preferredChips = preferredWidths.sum() + dp(6f) * gapCount
        val logoReserve = if (omitLogo) 0f else dp(8f) + dp(30f)
        val preferredTotal = preferredChips + logoReserve
        val compression = (availableWidth / preferredTotal.coerceAtLeast(1f)).coerceIn(0.85f, 1f)
        val logoSize = if (omitLogo) 0f else max(dp(18f), dp(30f) * compression)
        toolbarLogoSize = logoSize
        val logoGap = if (omitLogo) 0f else max(dp(2f), dp(8f) * compression)
        val gap = max(dp(2f), dp(6f) * compression)
        val maxRight = (barEffectiveWidth - leftPadding - logoSize - logoGap).coerceAtLeast(leftPadding)
        val rects = mutableListOf<ToolbarRect>()
        val inset = barVerticalInset(barHeight)
        val chipHeight = (barHeight - 2f * inset).coerceAtLeast(0f)
        val chipWidths = preferredWidths.map { it * compression }
        toolbarViewportWidth = maxRight - leftPadding
        toolbarContentWidth = chipWidths.sum() + gap * gapCount
        coerceToolbarScroll()
        var x = leftPadding - toolbarScrollX
        val top = inset
        val viewport = RectF(leftPadding, 0f, maxRight, barHeight)

        for ((index, action) in actions.withIndex()) {
            val chipWidth = chipWidths[index]
            val rect = RectF(x, top, x + chipWidth, top + chipHeight)
            val toolbarRect = ToolbarRect(
                label = action.label,
                command = action.command,
                rect = rect,
                selected = action.selected,
                icon = action.icon,
                longPressCommand = action.longPressCommand,
                drawingRect = rect,
                accessibilityLabel = action.accessibilityLabel,
                accessibilityHint = action.accessibilityHint,
            )
            val hitRect = RectF(rect)
            if (hitRect.intersect(viewport) && hitRect.width() > 0f) {
                rects.add(toolbarRect.copy(rect = hitRect))
            }
            x = rect.right + gap
        }
        return rects
    }

    private fun cachedClipboardRelativeTime(timestampMs: Long): String {
        if (timestampMs <= 0L) return ""
        val nowMs = System.currentTimeMillis()
        val minuteBucket = nowMs / 60_000L
        if (minuteBucket != relativeTimeCacheMinute) {
            relativeTimeCacheMinute = minuteBucket
            relativeTimeCache.clear()
        }
        return relativeTimeCache.getOrPut(timestampMs) {
            formatClipboardRelativeTime(timestampMs, nowMs)
        }
    }

    private fun boldThemeTypeface(): Typeface {
        val base = theme.typeface
        if (base !== cachedBoldTypefaceSource) {
            cachedBoldTypefaceSource = base
            cachedBoldTypefaceValue = Typeface.create(base, Typeface.BOLD)
        }
        return cachedBoldTypefaceValue
    }

    private fun drawClipboardSuggestionBar(canvas: Canvas, barHeight: Float, leftPadding: Float) {
        if (recentClipboardSuggestions.isEmpty()) return
        val chips = toolbarRects.filter { it.suggestionChip != null }
        val fixedButtons = toolbarRects.filter { it.fixedButton }
        val viewport = clipboardSuggestionViewport
        if (chips.isNotEmpty() && viewport.width() > 1f) {
            val hasRightOverflow = maxClipboardSuggestionScroll() - clipboardSuggestionScrollX > dp(1f)
            if (hasRightOverflow) {
                val saveId = canvas.saveLayer(viewport, null)
                canvas.clipRect(viewport)
                chips.forEachIndexed { index, item ->
                    if (item.rect.right > viewport.left && item.rect.left < viewport.right) {
                        drawClipboardPasteChip(canvas, item, isFirst = index == 0)
                    }
                }
                val fadeWidth = dp(24f).coerceAtMost(viewport.width() * 0.25f)
                val fadeStart = viewport.right - fadeWidth
                val fadeEnd = viewport.right
                if (fadeStart != clipboardSuggestionFadeStart || fadeEnd != clipboardSuggestionFadeEnd) {
                    clipboardSuggestionFadeStart = fadeStart
                    clipboardSuggestionFadeEnd = fadeEnd
                    clipboardSuggestionFadePaint.shader = LinearGradient(
                        fadeStart,
                        0f,
                        fadeEnd,
                        0f,
                        Color.BLACK,
                        Color.TRANSPARENT,
                        Shader.TileMode.CLAMP,
                    )
                }
                canvas.drawRect(fadeStart, viewport.top, fadeEnd, viewport.bottom, clipboardSuggestionFadePaint)
                canvas.restoreToCount(saveId)
            } else {
                canvas.save()
                canvas.clipRect(viewport)
                chips.forEachIndexed { index, item ->
                    if (item.rect.right > viewport.left && item.rect.left < viewport.right) {
                        drawClipboardPasteChip(canvas, item, isFirst = index == 0)
                    }
                }
                canvas.restore()
            }
        }
        fixedButtons.forEach { button ->
            drawClipboardSuggestionFixedButton(canvas, button)
        }
    }

    private fun drawClipboardSuggestionFixedButton(canvas: Canvas, item: ToolbarRect) {
        val pressed = isToolbarPressed(item)
        if (pressed) {
            drawToolbarSurface(canvas, item.rect, pressed = true, active = false)
        }
        val color = toolbarForegroundColor(pressed = pressed, active = false)
        item.icon?.let { icon ->
            drawToolbarIcon(canvas, icon, item.rect, color, fallbackLabel = item.label)
        }
    }

    private fun clipboardSuggestionToolbarLayout(
        barHeight: Float,
        leftPadding: Float,
        barEffectiveWidth: Float = width.toFloat(),
    ): List<ToolbarRect> {
        val offers = recentClipboardSuggestions
        if (offers.isEmpty()) {
            clipboardSuggestionContentWidth = 0f
            clipboardSuggestionViewport = RectF()
            return emptyList()
        }
        val inset = barVerticalInset(barHeight)
        val chipHeight = (barHeight - 2f * inset).coerceAtLeast(0f)
        val top = inset
        val gap = dp(6f)
        val buttonWidth = dp(36f).coerceAtMost(((barEffectiveWidth - leftPadding * 2f) / 3f).coerceAtLeast(0f))
        val closeLeft = (barEffectiveWidth - leftPadding - buttonWidth).coerceAtLeast(leftPadding)
        val clipboardLeft = (closeLeft - gap - buttonWidth).coerceAtLeast(leftPadding)
        val viewportRight = (clipboardLeft - gap).coerceAtLeast(leftPadding)
        clipboardSuggestionViewport = RectF(leftPadding, top, viewportRight, top + chipHeight)

        val single = offers.size == 1
        val maxChipWidth = if (single) {
            clipboardSuggestionViewport.width().coerceAtLeast(0f)
        } else {
            (width * 0.40f).coerceAtLeast(dp(96f)).coerceAtMost(clipboardSuggestionViewport.width().coerceAtLeast(dp(96f)))
        }
        val minChipWidth = dp(56f).coerceAtMost(maxChipWidth)
        val paddingX = dp(11f)
        val inlineGap = dp(6f)

        val chipWidths = offers.mapIndexed { index, chip ->
            if (single) {
                clipboardSuggestionViewport.width().coerceAtLeast(0f)
            } else {
                var contentW = 0f
                if (index == 0) {
                    val prevTypeface = textPaint.typeface
                    textPaint.typeface = boldThemeTypeface()
                    fitTextSize(sp(labelSizeSp), chipHeight)
                    contentW += textPaint.measureText("粘贴") + inlineGap
                    textPaint.typeface = prevTypeface
                }
                if (chip.isMedia) {
                    val thumbSide = (chipHeight - dp(8f)).coerceAtLeast(dp(18f))
                    contentW += thumbSide
                } else {
                    fitTextSize(sp(commentSizeSp), chipHeight)
                    contentW += textPaint.measureText(chip.preview)
                }
                (contentW + paddingX * 2f).coerceIn(minChipWidth, maxChipWidth)
            }
        }
        clipboardSuggestionContentWidth = if (chipWidths.isEmpty()) 0f else {
            chipWidths.sum() + gap * (chipWidths.size - 1)
        }
        clipboardSuggestionScrollX = clipboardSuggestionScrollX.coerceIn(0f, maxClipboardSuggestionScroll())

        val rects = mutableListOf<ToolbarRect>()
        var x = leftPadding - clipboardSuggestionScrollX
        offers.forEachIndexed { index, chip ->
            val w = chipWidths[index]
            val preview = chip.preview
            val command = if (chip.isMedia) {
                KeyCommand.panel("pasteSuggestionMedia:${chip.id}")
            } else {
                KeyCommand.panel("pasteSuggestion:${chip.id}")
            }
            rects.add(
                ToolbarRect(
                    label = if (index == 0) "粘贴" else preview.ifEmpty { "图片" },
                    command = command,
                    rect = RectF(x, top, x + w, top + chipHeight),
                    secondaryLabel = preview,
                    accessibilityLabel = if (chip.isMedia) "粘贴图片" else "粘贴 $preview",
                    suggestionChip = chip,
                ),
            )
            x += w + gap
        }
        rects.add(
            ToolbarRect(
                label = "剪贴板",
                command = KeyCommand.panel("clipboard"),
                rect = RectF(clipboardLeft, top, clipboardLeft + buttonWidth, top + chipHeight),
                icon = ToolbarIcon.CLIPBOARD,
                accessibilityLabel = "打开剪贴板",
                fixedButton = true,
            ),
        )
        rects.add(
            ToolbarRect(
                label = "关闭",
                command = KeyCommand.panel("dismissClipboard"),
                rect = RectF(closeLeft, top, closeLeft + buttonWidth, top + chipHeight),
                icon = ToolbarIcon.CLOSE,
                accessibilityLabel = "关闭粘贴提示",
                fixedButton = true,
            ),
        )
        return rects
    }

    private fun drawClipboardPasteChip(canvas: Canvas, item: ToolbarRect, isFirst: Boolean) {
        val chip = item.suggestionChip ?: return
        val pressed = isToolbarPressed(item)
        val spaceKey = theme.keyStyle("space", accent = false, selected = false, shiftOn = false)
        val chipSurface = resolveClipboardChipSurface(
            toolbarButtonBg = theme.toolbar.themeColor("buttonBackground").toRgba(),
            toolbarButtonBorder = theme.toolbar.themeColor("buttonBorderColor").toRgba(),
            toolbarButtonBorderWidthDp = theme.toolbar.getDouble("buttonBorderWidth").toFloat(),
            toolbarPressedBg = theme.toolbar.themeColor("pressedBackground").toRgba(),
            toolbarActiveBorder = theme.toolbar.themeColor("activeBorderColor").toRgba(),
            toolbarCornerRadiusDp = theme.toolbar.getDouble("buttonCornerRadius").toFloat(),
            toolbarForeground = theme.toolbar.themeColor("foreground").toRgba(),
            toolbarSelectedForeground = theme.toolbar.themeColor("selectedForeground").toRgba(),
            keyBg = theme.key.background.toRgba(),
            keyPressedBg = theme.key.pressedBackground.toRgba(),
            keyBorder = theme.key.borderColor.toRgba(),
            keyBorderWidthDp = theme.key.borderWidth,
            keyCornerRadiusDp = theme.key.cornerRadius,
            keyForeground = theme.keyForeground.toRgba(),
            spaceKeyBg = spaceKey.background.toRgba(),
            spaceKeyPressedBg = spaceKey.pressedBackground.toRgba(),
            spaceKeyBorder = spaceKey.borderColor.toRgba(),
            spaceKeyBorderWidthDp = spaceKey.borderWidth,
            barBackground = effectiveCandidateBarBackgroundRgba(),
            pressed = pressed,
        )
        drawSurfaceShadow(canvas, item.rect, pressed, chipSurface.cornerRadiusDp)
        val radius = clampedCornerRadius(dp(chipSurface.cornerRadiusDp), item.rect.width(), item.rect.height())
        paint.style = Paint.Style.FILL
        paint.color = chipSurface.fill.toArgb()
        canvas.drawRoundRect(item.rect, radius, radius, paint)
        val borderWidth = dp(chipSurface.borderWidthDp)
        if (borderWidth > 0f && chipSurface.borderColor.alpha > 0) {
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = borderWidth
            paint.color = chipSurface.borderColor.toArgb()
            val borderRect = RectF(item.rect).apply { inset(borderWidth / 2f, borderWidth / 2f) }
            canvas.drawRoundRect(borderRect, radius, radius, paint)
        }

        val padding = dp(11f)
        val inlineGap = dp(6f)
        var cursorX = item.rect.left + padding
        val maxRight = (item.rect.right - padding).coerceAtLeast(cursorX)

        canvas.save()
        canvas.clipRect(item.rect.left + dp(4f), item.rect.top, item.rect.right - dp(4f), item.rect.bottom)

        if (isFirst) {
            val previousTypeface = textPaint.typeface
            textPaint.typeface = boldThemeTypeface()
            textPaint.textAlign = Paint.Align.LEFT
            val fittedLabel = fitTextSize(sp(labelSizeSp), item.rect.height())
            val labelWidth = textPaint.measureText("粘贴")
            textPaint.color = readableAccentArgb(chipSurface.compositedFill)
            canvas.drawText("粘贴", cursorX, item.rect.centerY() + fittedLabel.baselineOffsetPx, textPaint)
            textPaint.typeface = previousTypeface
            cursorX += labelWidth + inlineGap
        }

        if (chip.isMedia) {
            val side = (item.rect.height() - dp(8f)).coerceAtLeast(dp(16f)).coerceAtMost((maxRight - cursorX).coerceAtLeast(0f))
            if (side > dp(8f)) {
                val top = item.rect.centerY() - side / 2f
                val target = RectF(cursorX, top, cursorX + side, top + side)
                val thumb = chip.thumb
                if (thumb != null) {
                    paint.style = Paint.Style.FILL
                    paint.alpha = 255
                    canvas.drawBitmap(thumb, null, target, paint)
                } else {
                    paint.style = Paint.Style.STROKE
                    paint.strokeWidth = max(1f, dp(0.8f))
                    paint.color = theme.candidateBorderColor.toArgb()
                    canvas.drawRoundRect(target, dp(4f), dp(4f), paint)
                }
            }
        } else {
            val preview = item.secondaryLabel ?: chip.preview
            val available = (maxRight - cursorX).coerceAtLeast(0f)
            if (available > dp(4f) && preview.isNotEmpty()) {
                textPaint.textAlign = Paint.Align.LEFT
                val fittedPreview = fitTextSize(sp(commentSizeSp), item.rect.height())
                textPaint.color = chipSurface.foreground.toArgb()
                val ellipsized = TextUtils.ellipsize(preview, textPaint, available, TextUtils.TruncateAt.END).toString()
                canvas.drawText(ellipsized, cursorX, item.rect.centerY() + fittedPreview.baselineOffsetPx, textPaint)
            }
        }
        canvas.restore()
    }

    private fun toolbarChipWidth(action: ToolbarAction): Float {
        if (action.icon != null) {
            return dp(46f)
        }
        fitTextSize(sp(labelSizeSp), barControlHeight(dp(config.candidateBarHeightDp)))
        val labelWidth = textPaint.measureText(action.label)
        return (labelWidth + dp(22f)).coerceAtLeast(dp(48f))
    }

    private fun drawFunctionPanelBar(canvas: Canvas, barHeight: Float, leftPadding: Float) {
        toolbarRects.forEach { drawToolbarChip(canvas, it) }
        val showsClear = functionPanelMode == FunctionPanelMode.CLIPBOARD && clipboardItems.isNotEmpty()
        if (!showsClear) {
            textPaint.textAlign = Paint.Align.CENTER
            fitTextSize(sp(labelSizeSp), barControlHeight(barHeight))
            textPaint.color = theme.commentColor.toArgb()
            canvas.drawText(functionPanelTitle(), width / 2f, barHeight / 2f + textBaselineOffset(textPaint), textPaint)
        }

        if (expandedCandidatesLoading || clipboardItemsLoading || (rimePanelOpen && (rimeOptionsLoading || rimeProgress != null))) {
            paint.style = Paint.Style.FILL
            paint.color = readableAccentArgb(effectiveCandidateBarBackgroundRgba())
            val indicatorWidth = dp(44f)
            val indicatorLeft = (width - indicatorWidth) / 2f
            canvas.drawRoundRect(
                RectF(indicatorLeft, barHeight - dp(3f), indicatorLeft + indicatorWidth, barHeight - dp(1f)),
                dp(1f),
                dp(1f),
                paint,
            )
        }
    }

    private fun functionPanelToolbarLayout(barHeight: Float, leftPadding: Float): List<ToolbarRect> {
        val inset = barVerticalInset(barHeight)
        val chipHeight = (barHeight - 2f * inset).coerceAtLeast(0f)
        val top = inset
        val backAction = ToolbarAction(
            "返回",
            KeyCommand.panel(
                when {
                    settingsColorPickerOpen -> "colorPickerCancel"
                    functionPanelMode == FunctionPanelMode.SETTINGS -> "rime"
                    else -> "close"
                }
            ),
            icon = ToolbarIcon.BACK,
        )
        val pasteAction = ToolbarAction("粘贴", KeyCommand.edit("paste"))
        val clearAction = ToolbarAction(
            if (clipboardClearConfirmationPending) "确认清空未置顶" else "清空未置顶",
            KeyCommand.panel("clearClipboardHistory"),
        )
        val editAction = ToolbarAction("编辑键盘设置", KeyCommand.panel("settings"), icon = ToolbarIcon.EDIT)
        val settingsAction = ToolbarAction("设置", KeyCommand(KeyCommandTypes.OPEN_PAGE, "settings"), icon = ToolbarIcon.SETTINGS)
        val backWidth = toolbarChipWidth(backAction)
        val pasteWidth = toolbarChipWidth(pasteAction)
        val clearWidth = toolbarChipWidth(clearAction)
        val editWidth = toolbarChipWidth(editAction)
        val settingsWidth = toolbarChipWidth(settingsAction)
        val back = ToolbarRect(
            backAction.label,
            backAction.command,
            RectF(leftPadding, top, leftPadding + backWidth, top + chipHeight),
            icon = backAction.icon,
        )
        val settings = ToolbarRect(
            settingsAction.label,
            settingsAction.command,
            RectF(width - leftPadding - settingsWidth, top, width - leftPadding, top + chipHeight),
            icon = settingsAction.icon,
        )
        val edit = ToolbarRect(
            editAction.label,
            editAction.command,
            RectF(
                settings.rect.left - dp(6f) - editWidth,
                top,
                settings.rect.left - dp(6f),
                top + chipHeight,
            ),
            icon = editAction.icon,
        )
        val paste = ToolbarRect(
            pasteAction.label,
            pasteAction.command,
            RectF(back.rect.right + dp(6f), top, back.rect.right + dp(6f) + pasteWidth, top + chipHeight),
        )
        val clear = ToolbarRect(
            clearAction.label,
            clearAction.command,
            RectF(paste.rect.right + dp(6f), top, paste.rect.right + dp(6f) + clearWidth, top + chipHeight),
        )
        val showsClear = functionPanelMode == FunctionPanelMode.CLIPBOARD && clipboardItems.isNotEmpty()
        return when {
            showsClear -> listOf(back, paste, clear, settings)
            functionPanelMode == FunctionPanelMode.CLIPBOARD -> listOf(back, paste, settings)
            functionPanelMode == FunctionPanelMode.RIME -> listOf(back, edit, settings)
            else -> listOf(back, settings)
        }
    }

    private fun drawToolbarChip(canvas: Canvas, item: ToolbarRect) {
        val pressed = isToolbarPressed(item)
        val aiActive = item.icon == ToolbarIcon.AI && aiWorkingActive
        val active = isSoftAccentToolbar(item) || aiActive
        drawToolbarSurface(canvas, item.rect, pressed, active, item.selected)

        textPaint.textAlign = Paint.Align.CENTER
        val color = toolbarForegroundColor(pressed = pressed, active = active, selected = item.selected)
        val hasIconFont = iconPaint.typeface != null
        if (item.icon == ToolbarIcon.AI) {
            drawToolbarIcon(canvas, item.icon, item.rect, color, fallbackLabel = item.label)
        } else {
            val resolved = KeytaoEditIcons.resolveToolbarSignDraw(
                iconGlyph = item.icon?.glyph,
                fallbackLabel = item.label,
                hasIconFont = hasIconFont,
            )
            if (resolved.useIconFont && item.icon != null) {
                drawToolbarIcon(canvas, item.icon, item.rect, color, fallbackLabel = item.label)
            } else {
                textPaint.typeface = theme.typeface
                fitTextSize(sp(labelSizeSp), item.rect.height())
                textPaint.color = color
                canvas.drawText(resolved.text, item.rect.centerX(), item.rect.centerY() + textBaselineOffset(textPaint), textPaint)
            }
        }
    }

    private fun toolbarForegroundColor(
        pressed: Boolean,
        active: Boolean = true,
        selected: Boolean = false,
    ): Int {
        val barBg = KeytaoColorMath.compositeOver(
            theme.toolbar.themeColor("background").toRgba(),
            effectiveKeyboardBackgroundRgba(),
        )
        return toolbarButtonForeground(
            foreground = theme.toolbar.themeColor("foreground").toRgba(),
            selectedForeground = theme.toolbar.themeColor("selectedForeground").toRgba(),
            buttonBackground = theme.toolbar.themeColor("buttonBackground").toRgba(),
            activeBackground = theme.toolbar.themeColor("activeBackground").toRgba(),
            selectedBackground = theme.toolbar.themeColor("selectedBackground").toRgba(),
            pressedBackground = theme.toolbar.themeColor("pressedBackground").toRgba(),
            barBackground = barBg,
            pressed = pressed,
            active = active,
            selected = selected,
        ).toArgb()
    }

    private fun darkenToolbarColor(argb: Int, factor: Float): Int {
        val scale = (1f - factor).coerceIn(0f, 1f)
        return Color.argb(
            Color.alpha(argb),
            (Color.red(argb) * scale).roundToInt(),
            (Color.green(argb) * scale).roundToInt(),
            (Color.blue(argb) * scale).roundToInt(),
        )
    }

    private fun drawToolbarSurface(
        canvas: Canvas,
        rect: RectF,
        pressed: Boolean,
        active: Boolean = false,
        selected: Boolean = false,
    ) {
        val cornerRadiusDp = theme.toolbar.getDouble("buttonCornerRadius").toFloat()
        drawSurfaceShadow(canvas, rect, pressed, cornerRadiusDp)
        val accented = active || selected || pressed
        val baseColor = when {
            pressed -> darkenToolbarColor(theme.toolbar.themeColor("pressedBackground").toArgb(), 0.14f)
            selected -> darkenToolbarColor(theme.toolbar.themeColor("selectedBackground").toArgb(), 0.11f)
            active -> theme.toolbar.themeColor("activeBackground").toArgb()
            else -> theme.toolbar.themeColor("buttonBackground").toArgb()
        }
        val radius = clampedCornerRadius(dp(cornerRadiusDp), rect.width(), rect.height())
        paint.style = Paint.Style.FILL
        paint.color = baseColor
        canvas.drawRoundRect(rect, radius, radius, paint)
        val borderWidth = dp(theme.toolbar.getDouble("buttonBorderWidth").toFloat())
        if (borderWidth > 0f) {
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = borderWidth
            paint.color = theme.toolbar.themeColor(if (accented) "activeBorderColor" else "buttonBorderColor").toArgb()
            val borderRect = RectF(rect).apply { inset(borderWidth / 2f, borderWidth / 2f) }
            canvas.drawRoundRect(borderRect, radius, radius, paint)
        }
    }

    private fun isSoftAccentToolbar(item: ToolbarRect): Boolean = true

    private val iconPaint by lazy {
        Paint(Paint.ANTI_ALIAS_FLAG).apply {
            typeface = KeytaoTablerIcons.typeface(context)
            textAlign = Paint.Align.CENTER
        }
    }

    private fun drawIcon(
        canvas: Canvas,
        glyph: String,
        x: Float,
        y: Float,
        size: Float,
        color: Int,
        fallback: String? = null,
    ) {
        if (iconPaint.typeface != null) {
            iconPaint.color = color
            iconPaint.textSize = size
            val baseline = y - (iconPaint.ascent() + iconPaint.descent()) / 2f
            canvas.drawText(glyph, x, baseline, iconPaint)
        } else {
            val text = fallback ?: KeytaoTablerIcons.fallbackForGlyph(glyph) ?: return
            val prevAlign = textPaint.textAlign
            textPaint.typeface = theme.typeface
            textPaint.textAlign = Paint.Align.CENTER
            fitTextSize(minOf(size * 0.78f, sp(labelSizeSp)), size)
            textPaint.color = color
            canvas.drawText(text, x, y + textBaselineOffset(textPaint), textPaint)
            textPaint.textAlign = prevAlign
        }
    }

    private fun aiSparkleAccentColor(): Int {
        val pick = when {
            theme.accentColor.alpha >= 120 -> theme.accentColor
            theme.candidateSelectedBorderColor.alpha >= 120 -> theme.candidateSelectedBorderColor
            theme.selectedLabelColor.alpha >= 120 -> theme.selectedLabelColor
            else -> theme.toolbar.themeColor("foreground")
        }
        return Color.rgb(pick.red, pick.green, pick.blue)
    }

    private fun sparkleWave(p: Float): Float =
        (0.5 - 0.5 * kotlin.math.cos(p * 2.0 * kotlin.math.PI)).toFloat()

    private fun drawAiSparkleStar(
        canvas: Canvas,
        left: Float,
        top: Float,
        unit: Float,
        color: Int,
        sx: Float,
        sy: Float,
        baseR: Float,
        insetRatio: Float,
        scale: Float,
        opacity: Float,
    ) {
        val r = baseR * unit * scale
        if (r <= 0.1f) return
        val inset = r * insetRatio
        val x = left + sx * unit
        val y = top + sy * unit
        aiSparklePath.rewind()
        aiSparklePath.moveTo(x, y - r)
        aiSparklePath.lineTo(x + inset, y - inset)
        aiSparklePath.lineTo(x + r, y)
        aiSparklePath.lineTo(x + inset, y + inset)
        aiSparklePath.lineTo(x, y + r)
        aiSparklePath.lineTo(x - inset, y + inset)
        aiSparklePath.lineTo(x - r, y)
        aiSparklePath.lineTo(x - inset, y - inset)
        aiSparklePath.close()
        val a = (Color.alpha(color) * opacity).roundToInt().coerceIn(0, 255)
        paint.color = (color and 0x00FFFFFF) or (a shl 24)
        canvas.drawPath(aiSparklePath, paint)
    }

    private fun drawAiSparkle(
        canvas: Canvas,
        cx: Float,
        cy: Float,
        size: Float,
        color: Int,
        loadingPhase: Float?,
    ) {
        val unit = size / 24f
        val left = cx - size * 0.5f
        val top = cy - size * 0.5f

        val glowAlpha: Float
        val mainScale: Float
        val mainAlpha: Float
        val sub1Scale: Float
        val sub1Alpha: Float
        val sub2Scale: Float
        val sub2Alpha: Float
        if (loadingPhase != null) {
            val mainW = sparkleWave(loadingPhase)
            val sub1W = sparkleWave((loadingPhase * 1.18f) % 1f)
            val sub2W = sparkleWave((loadingPhase * 1.18f + 0.5f) % 1f)
            glowAlpha = 0.08f + 0.18f * mainW
            mainScale = 0.90f + 0.16f * mainW
            mainAlpha = 0.55f + 0.45f * mainW
            sub1Scale = 0.45f + 0.77f * sub1W
            sub1Alpha = 0.14f + 0.86f * sub1W
            sub2Scale = 0.45f + 0.77f * sub2W
            sub2Alpha = 0.14f + 0.86f * sub2W
        } else {
            glowAlpha = 0f
            mainScale = 1f
            mainAlpha = 1f
            sub1Scale = 1f
            sub1Alpha = 0.65f
            sub2Scale = 1f
            sub2Alpha = 0.45f
        }

        paint.style = Paint.Style.FILL
        if (glowAlpha > 0.005f) {
            val a = (Color.alpha(color) * glowAlpha).roundToInt().coerceIn(0, 255)
            paint.color = (color and 0x00FFFFFF) or (a shl 24)
            canvas.drawCircle(cx, cy, size * (0.48f + 0.08f * sparkleWave(loadingPhase ?: 0f)), paint)
        }

        drawAiSparkleStar(canvas, left, top, unit, color, 10.5f, 11.5f, 8.0f, 0.28f, mainScale, mainAlpha)
        drawAiSparkleStar(canvas, left, top, unit, color, 18.5f, 5.5f, 3.2f, 0.30f, sub1Scale, sub1Alpha)
        drawAiSparkleStar(canvas, left, top, unit, color, 18.0f, 18.0f, 2.7f, 0.30f, sub2Scale, sub2Alpha)
    }

    private fun drawToolbarIcon(
        canvas: Canvas,
        icon: ToolbarIcon,
        rect: RectF,
        color: Int,
        fallbackLabel: String? = null,
    ) {
        val size = minOf(dp(21f), rect.width() - dp(16f), rect.height() - dp(11f)).coerceAtLeast(dp(14f))
        if (icon == ToolbarIcon.AI) {
            val activeColor = if (aiWorkingActive) aiSparkleAccentColor() else color
            val phase = if (aiWorkingActive) aiSparklePhase else null
            drawAiSparkle(canvas, rect.centerX(), rect.centerY(), size, activeColor, phase)
        } else if (icon == ToolbarIcon.CLOSE) {
            val half = (size * 0.34f).coerceAtLeast(dp(5f))
            val prevCap = paint.strokeCap
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = max(dp(1.8f), 2f)
            paint.strokeCap = Paint.Cap.ROUND
            paint.color = color
            canvas.drawLine(rect.centerX() - half, rect.centerY() - half, rect.centerX() + half, rect.centerY() + half, paint)
            canvas.drawLine(rect.centerX() + half, rect.centerY() - half, rect.centerX() - half, rect.centerY() + half, paint)
            paint.strokeCap = prevCap
        } else {
            drawIcon(canvas, icon.glyph, rect.centerX(), rect.centerY(), size, color, fallback = fallbackLabel)
        }
    }

    private fun drawKeytaoLogo(canvas: Canvas, barHeight: Float, leftPadding: Float, size: Float = dp(30f)) {
        val left = width - leftPadding - size
        val top = (barHeight - size) / 2f
        val rect = RectF(left, top, left + size, top + size)
        val bitmap = schemaLogoBitmap ?: logoBitmap
        if (bitmap != null) {
            paint.alpha = 215
            canvas.drawBitmap(bitmap, null, rect, paint)
            paint.alpha = 255
        } else {
            paint.style = Paint.Style.FILL
            paint.color = theme.candidateSelectedBackground.toArgb()
            canvas.drawOval(rect, paint)
            textPaint.textAlign = Paint.Align.CENTER
            fitTextSize(sp(commentSizeSp), rect.height())
            textPaint.color = theme.candidateSelectedForeground.toArgb()
            canvas.drawText("K", rect.centerX(), rect.centerY() + textBaselineOffset(textPaint), textPaint)
        }
    }

    private fun drawKeyboard(canvas: Canvas, fx: KeytaoPressFx?) {
        val layout = keyRects
        ensureResolvedKeyStates(layout)
        val top = keyboardTop()
        val categorized = usesCategorizedSymbolKeyboard()
        if (emojiSearchQuery != null) {
            drawSearchResultStrip(canvas)
        }
        if (categorized && contentTransitionMode == ContentTransitionMode.TAB_BODY) {
            drawTabBodyLayer(canvas) {
                drawCategorizedBodyKeys(canvas, layout, fx)
            }
            drawCategoryTabBar(canvas, layout)
            drawStickyFooterKeys(canvas, layout, fx)
        } else {
            drawContentLayer(canvas, top) {
                if (categorized) {
                    canvas.save()
                    canvas.clipRect(0f, keyboardScrollViewportTop, width.toFloat(), keyboardScrollViewportBottom)
                    drawCategorizedBodyKeys(canvas, layout, fx)
                    canvas.restore()
                    drawCategoryTabBar(canvas, layout)
                    drawStickyFooterKeys(canvas, layout, fx)
                } else if (fx != null) {
                    drawPressFxKeys(canvas, layout, fx)
                } else {
                    for ((index, keyRect) in layout.withIndex()) {
                        val pressed = activeKeyTouches.values.any { it.keyIndex == index }
                        drawKey(canvas, index, keyRect, keyPressProgress(index, pressed))
                    }
                }
            }
        }
        drawVerticalScrollIndicator(
            canvas,
            keyboardScrollViewportTop,
            keyboardScrollViewportBottom,
            keyboardScrollContentHeight,
            keyboardScrollY,
            VerticalScrollSurface.SYMBOL_KEYBOARD,
        )
    }

    private fun drawCategorizedBodyKeys(canvas: Canvas, layout: List<KeyRect>, fx: KeytaoPressFx?) {
        val bodyLayout = keyboardLayoutCache?.pageBodyLayout
        val scrollY = keyboardVisualScrollY()
        val effectiveBg = effectiveKeyboardBackgroundRgba()
        val mutedColor = KeytaoColorMath.readableForeground(
            preferred = theme.commentColor.toRgba(),
            over = effectiveBg,
            fallbacks = listOf(theme.keyForeground.toRgba()),
            minRatio = 3.0,
        ).toArgb()
        val primaryFg = KeytaoColorMath.readableForeground(
            preferred = theme.keyForeground.toRgba(),
            over = effectiveBg,
            fallbacks = listOf(theme.candidateForeground.toRgba()),
            minRatio = 4.5,
        ).toArgb()
        val pressedFill = theme.toolbar.themeColor("pressedBackground").toArgb()
        val outer = keyboardOuterInset()

        if (bodyLayout != null) {
            bodyLayout.recentLabelTop?.let { labelTop ->
                val screenTop = keyboardScrollViewportTop + labelTop - scrollY
                textPaint.typeface = theme.typeface
                textPaint.textAlign = Paint.Align.LEFT
                val fitted = KeytaoInkText.fitTopAligned(textPaint, sp(12f), dp(20f), dp(2f))
                textPaint.color = mutedColor
                canvas.drawText("最近", outer + dp(4f), screenTop + fitted.baselineOffsetPx, textPaint)
            }
            bodyLayout.dividerY?.let { divY ->
                val screenY = keyboardScrollViewportTop + divY - scrollY
                val sep = theme.panelBorder.toArgb()
                paint.style = Paint.Style.STROKE
                paint.strokeWidth = max(1f, dp(1f))
                paint.color = Color.argb(max(Color.alpha(sep), 75), Color.red(sep), Color.green(sep), Color.blue(sep))
                canvas.drawLine(outer + dp(4f), screenY, width - outer - dp(4f), screenY, paint)
            }
        }

        val isEmojiPage = keyboardLayer.isEmojiLayer()
        textPaint.typeface = theme.typeface
        textPaint.textAlign = Paint.Align.CENTER
        for ((index, keyRect) in layout.withIndex()) {
            if (keyRect.sticky) continue
            if (keyRect.rect.bottom <= keyboardScrollViewportTop || keyRect.rect.top >= keyboardScrollViewportBottom) continue
            if (keyRect.role == KeyVisualRole.PAGE_CELL) {
                val pressed = activeKeyTouches.values.any { it.keyIndex == index }
                if (pressed) {
                    paint.style = Paint.Style.FILL
                    paint.color = pressedFill
                    canvas.drawRoundRect(
                        RectF(keyRect.rect.left + dp(1f), keyRect.rect.top + dp(1f), keyRect.rect.right - dp(1f), keyRect.rect.bottom - dp(1f)),
                        dp(8f),
                        dp(8f),
                        paint,
                    )
                }
                val label = displayLabel(keyRect.spec)
                fitTextSize(
                    sp(when {
                        isEmojiPage -> 26f
                        keyRect.isWideCell -> 14f
                        else -> 21f
                    }),
                    keyRect.rect.height(),
                )
                textPaint.color = primaryFg
                val fitted = if (keyRect.isWideCell) {
                    TextUtils.ellipsize(label, textPaint, (keyRect.rect.width() - dp(8f)).coerceAtLeast(dp(12f)), TextUtils.TruncateAt.END).toString()
                } else {
                    label
                }
                val drawX = keyRect.rect.centerX() + symbolOpticalOffsetX(
                    text = fitted,
                    isEmoji = isEmojiPage,
                    isWide = keyRect.isWideCell,
                    cellWidth = keyRect.rect.width(),
                )
                canvas.drawText(fitted, drawX, keyRect.rect.centerY() + textBaselineOffset(textPaint), textPaint)
            } else {
                val pressed = activeKeyTouches.values.any { it.keyIndex == index }
                drawKey(canvas, index, keyRect, keyPressProgress(index, pressed), fx)
            }
        }
    }

    private fun drawStickyFooterKeys(canvas: Canvas, layout: List<KeyRect>, fx: KeytaoPressFx?) {
        val segmentTrack = keyboardLayoutCache?.pageSegmentTrackRect
        if (segmentTrack != null) {
            drawPageFooterSegment(canvas, segmentTrack, layout)
        }
        if (fx != null) {
            drawPressFxKeys(canvas, layout, fx, sticky = true, roleFilter = KeyVisualRole.KEY)
        } else {
            for ((index, keyRect) in layout.withIndex()) {
                if (!keyRect.sticky || keyRect.role != KeyVisualRole.KEY) continue
                val pressed = activeKeyTouches.values.any { it.keyIndex == index }
                drawKey(canvas, index, keyRect, keyPressProgress(index, pressed))
            }
        }
    }

    private fun drawPageFooterSegment(canvas: Canvas, trackRect: RectF, layout: List<KeyRect>) {
        val effectiveKbBg = effectiveKeyboardBackgroundRgba()
        val trackRgba = switchTrackRgba()
        val effectiveTrackBg = KeytaoColorMath.compositeOver(trackRgba, effectiveKbBg)
        paint.style = Paint.Style.FILL
        paint.color = trackRgba.toArgb()
        canvas.drawRoundRect(trackRect, dp(9f), dp(9f), paint)

        val selectedPillRgba = if (theme.isDark) {
            val sel = theme.toolbar.themeColor("selectedBackground").toRgba()
            sel.copy(alpha = max(sel.alpha, 225))
        } else {
            theme.keyBackground.toRgba()
        }
        val effectiveSelBg = KeytaoColorMath.compositeOver(selectedPillRgba, effectiveTrackBg)
        val activeTextColor = KeytaoColorMath.readableForeground(
            preferred = if (theme.isDark) theme.toolbar.themeColor("selectedForeground").toRgba() else theme.keyForeground.toRgba(),
            over = effectiveSelBg,
            fallbacks = listOf(theme.keyForeground.toRgba(), theme.candidateSelectedForeground.toRgba()),
            minRatio = 4.5,
        ).toArgb()
        val inactiveTextColor = KeytaoColorMath.readableForeground(
            preferred = theme.commentColor.toRgba(),
            over = effectiveTrackBg,
            fallbacks = listOf(theme.keyForeground.toRgba()),
            minRatio = 3.0,
        ).toArgb()
        val pressedFill = theme.toolbar.themeColor("pressedBackground").toArgb()

        for ((index, keyRect) in layout.withIndex()) {
            if (keyRect.role != KeyVisualRole.PAGE_SEGMENT_EMOJI && keyRect.role != KeyVisualRole.PAGE_SEGMENT_SYMBOL) continue
            val isEmojiBtn = keyRect.role == KeyVisualRole.PAGE_SEGMENT_EMOJI
            val selected = if (isEmojiBtn) keyboardLayer.isEmojiLayer() else !keyboardLayer.isEmojiLayer()
            val pressed = activeKeyTouches.values.any { it.keyIndex == index }
            if (selected) {
                if (!theme.isDark) {
                    paint.style = Paint.Style.FILL
                    paint.color = Color.argb(36, 40, 60, 110)
                    canvas.drawRoundRect(
                        RectF(keyRect.rect.left, keyRect.rect.top + dp(0.8f), keyRect.rect.right, keyRect.rect.bottom + dp(0.8f)),
                        dp(7f),
                        dp(7f),
                        paint,
                    )
                }
                paint.style = Paint.Style.FILL
                paint.color = selectedPillRgba.toArgb()
                canvas.drawRoundRect(keyRect.rect, dp(7f), dp(7f), paint)
            } else if (pressed) {
                paint.style = Paint.Style.FILL
                paint.color = pressedFill
                canvas.drawRoundRect(keyRect.rect, dp(7f), dp(7f), paint)
            }
            textPaint.typeface = if (selected) boldThemeTypeface() else theme.typeface
            textPaint.textAlign = Paint.Align.CENTER
            fitTextSize(sp(13f), keyRect.rect.height())
            textPaint.color = if (selected) activeTextColor else inactiveTextColor
            val label = if (isEmojiBtn) "表情" else "符号"
            canvas.drawText(label, keyRect.rect.centerX(), keyRect.rect.centerY() + textBaselineOffset(textPaint), textPaint)
        }
        textPaint.typeface = theme.typeface
    }

    private fun activeTabItemRect(layout: List<KeyRect>): RectF? {
        return layout.firstOrNull { it.role == KeyVisualRole.TAB_ITEM && isActiveKey(actionForMode(it.spec)) }?.rect?.let(::RectF)
    }

    private fun activeTabItemIndex(layout: List<KeyRect>): Int {
        var tabIdx = 0
        for (key in layout) {
            if (key.role != KeyVisualRole.TAB_ITEM) continue
            if (isActiveKey(actionForMode(key.spec))) return tabIdx
            tabIdx++
        }
        return -1
    }

    private fun drawCategoryTabBar(canvas: Canvas, layout: List<KeyRect>) {
        val tabItems = mutableListOf<Pair<Int, KeyRect>>()
        val tabActions = mutableListOf<Pair<Int, KeyRect>>()
        for ((index, keyRect) in layout.withIndex()) {
            when (keyRect.role) {
                KeyVisualRole.TAB_ITEM -> tabItems.add(index to keyRect)
                KeyVisualRole.TAB_ACTION -> tabActions.add(index to keyRect)
                else -> Unit
            }
        }
        if (tabItems.isEmpty() && tabActions.isEmpty()) return

        val effectiveKbBg = effectiveKeyboardBackgroundRgba()
        val toolbarSelBgRaw = theme.toolbar.themeColor("selectedBackground").toRgba()
        val toolbarSelFgRaw = theme.toolbar.themeColor("selectedForeground").toRgba()
        val toolbarFgRaw = theme.toolbar.themeColor("foreground").toRgba()
        val toolbarPrsBgRaw = theme.toolbar.themeColor("pressedBackground").toRgba()
        val keyFgRaw = theme.keyForeground.toRgba()

        val activePillRgba = toolbarSelBgRaw.copy(alpha = max(toolbarSelBgRaw.alpha, 218))
        val effectivePillBg = KeytaoColorMath.compositeOver(activePillRgba, effectiveKbBg)
        val activeColor = KeytaoColorMath.readableForeground(
            preferred = toolbarSelFgRaw,
            over = effectivePillBg,
            fallbacks = listOf(theme.candidateSelectedForeground.toRgba(), toolbarFgRaw, keyFgRaw),
            minRatio = 4.5,
        ).toArgb()
        val mutedColor = KeytaoColorMath.readableForeground(
            preferred = theme.commentColor.toRgba(),
            over = effectiveKbBg,
            fallbacks = listOf(toolbarFgRaw, keyFgRaw),
            minRatio = 3.2,
        ).toArgb()
        val actionIconColor = KeytaoColorMath.readableForeground(
            preferred = toolbarFgRaw,
            over = effectiveKbBg,
            fallbacks = listOf(keyFgRaw, theme.candidateForeground.toRgba()),
            minRatio = 4.5,
        ).toArgb()

        val tabsViewport = keyboardLayoutCache?.pageTabsViewport
        if (tabItems.isNotEmpty()) {
            if (tabsViewport != null) {
                canvas.save()
                canvas.clipRect(tabsViewport)
            }
            for ((index, keyRect) in tabItems) {
                val rect = keyRect.rect
                if (tabsViewport != null && (rect.right <= tabsViewport.left || rect.left >= tabsViewport.right)) continue
                val active = isActiveKey(actionForMode(keyRect.spec))
                val pressed = activeKeyTouches.values.any { it.keyIndex == index }
                if (active) {
                    paint.style = Paint.Style.FILL
                    paint.color = activePillRgba.toArgb()
                    canvas.drawRoundRect(rect, dp(9f), dp(9f), paint)
                } else if (pressed) {
                    paint.style = Paint.Style.FILL
                    paint.color = toolbarPrsBgRaw.toArgb()
                    canvas.drawRoundRect(rect, dp(9f), dp(9f), paint)
                }
                val label = displayLabel(keyRect.spec)
                textPaint.typeface = if (active) Typeface.create(theme.key.typeface, Typeface.BOLD) else theme.key.typeface
                textPaint.textAlign = Paint.Align.CENTER
                fitTextSize(sp(14f), rect.height())
                textPaint.color = if (active) activeColor else mutedColor
                canvas.drawText(label, rect.centerX(), rect.centerY() + textBaselineOffset(textPaint), textPaint)
            }
            if (tabsViewport != null) {
                canvas.restore()
            }
        }
        textPaint.typeface = theme.key.typeface

        for ((index, keyRect) in tabActions) {
            val rect = keyRect.rect
            val pressed = activeKeyTouches.values.any { it.keyIndex == index }
            if (pressed) {
                paint.style = Paint.Style.FILL
                paint.color = toolbarPrsBgRaw.toArgb()
                canvas.drawRoundRect(rect, dp(9f), dp(9f), paint)
            }
            val command = actionForMode(keyRect.spec)
            if (command.type == KeyCommandTypes.KEYBOARD_MODE && command.value == "back") {
                drawCompactBackChevron(canvas, rect, actionIconColor)
            } else {
                drawCompactSearchIcon(canvas, rect, actionIconColor)
            }
        }
    }

    private fun computeTabIndicatorRect(target: RectF?): RectF? {
        if (target == null) return null
        val from = tabIndicatorFromRect
        val to = tabIndicatorToRect
        if (from == null || to == null || tabIndicatorStartMs == 0L) return target
        val durationMs = theme.motionTabSwitchMs
        val elapsed = SystemClock.uptimeMillis() - tabIndicatorStartMs
        if (durationMs <= 0L || elapsed >= durationMs) {
            tabIndicatorStartMs = 0L
            tabIndicatorFromRect = null
            tabIndicatorToRect = null
            return target
        }
        val t = (elapsed.toFloat() / durationMs).coerceIn(0f, 1f)
        val p = KeytaoMotion.easeOut(t)
        postInvalidateOnAnimation()
        return RectF(
            from.left + (to.left - from.left) * p,
            from.top + (to.top - from.top) * p,
            from.right + (to.right - from.right) * p,
            from.bottom + (to.bottom - from.bottom) * p,
        )
    }

    private fun drawCompactBackChevron(canvas: Canvas, rect: RectF, color: Int) {
        if (iconPaint.typeface != null) {
            val size = minOf(dp(20f), rect.width() * 0.62f, rect.height() * 0.62f)
            drawIcon(canvas, KeytaoTablerIcons.CHEVRON_LEFT, rect.centerX(), rect.centerY(), size, color)
            return
        }
        val cx = rect.centerX()
        val cy = rect.centerY()
        val halfH = min(rect.width(), rect.height()) * 0.22f
        val halfW = halfH * 0.62f
        val prevCap = paint.strokeCap
        val prevJoin = paint.strokeJoin
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(2f)
        paint.strokeCap = Paint.Cap.ROUND
        paint.strokeJoin = Paint.Join.ROUND
        paint.color = color
        val path = Path().apply {
            moveTo(cx + halfW * 0.55f, cy - halfH)
            lineTo(cx - halfW * 0.65f, cy)
            lineTo(cx + halfW * 0.55f, cy + halfH)
        }
        canvas.drawPath(path, paint)
        paint.strokeCap = prevCap
        paint.strokeJoin = prevJoin
    }

    private fun drawCompactSearchIcon(canvas: Canvas, rect: RectF, color: Int) {
        if (iconPaint.typeface != null) {
            val size = minOf(dp(20f), rect.width() * 0.62f, rect.height() * 0.62f)
            drawIcon(canvas, KeytaoTablerIcons.SEARCH, rect.centerX(), rect.centerY(), size, color)
            return
        }
        val cx = rect.centerX() - dp(1.2f)
        val cy = rect.centerY() - dp(1.2f)
        val radius = min(rect.width(), rect.height()) * 0.19f
        val prevCap = paint.strokeCap
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(1.85f)
        paint.strokeCap = Paint.Cap.ROUND
        paint.color = color
        canvas.drawCircle(cx, cy, radius, paint)
        val handleStart = radius * 0.72f
        val handleEnd = radius * 1.48f
        canvas.drawLine(cx + handleStart, cy + handleStart, cx + handleEnd, cy + handleEnd, paint)
        paint.strokeCap = prevCap
    }

    private fun drawPressFxKeys(
        canvas: Canvas,
        layout: List<KeyRect>,
        fx: KeytaoPressFx,
        sticky: Boolean? = null,
        roleFilter: KeyVisualRole? = null,
    ) {
        for (index in layout.indices) {
            val key = layout[index]
            if (sticky != null && key.sticky != sticky) continue
            if (roleFilter != null && key.role != roleFilter) continue
            val slot = fx.state.slotFor(index)
            if (slot?.drawOnTop == true) continue
            val held = slot == null && fx.state.isHeld(index)
            val progress = if (slot == null) keyPressProgress(index, held) else 0f
            val matrix = if (slot == null && !held && sticky == null) fx.neighborMatrix(index, key.rect) else null
            if (matrix == null) {
                drawKey(canvas, index, key, progress, fx, slot?.takeIf { it.visible })
            } else {
                val checkpoint = canvas.save()
                try {
                    canvas.concat(matrix)
                    drawKey(canvas, index, key, progress, fx)
                } finally {
                    canvas.restoreToCount(checkpoint)
                }
            }
        }
        for (slot in fx.state.slots) {
            if (slot.keyIndex < 0 || !slot.drawOnTop) continue
            val key = layout[slot.keyIndex]
            if (sticky != null && key.sticky != sticky) continue
            if (roleFilter != null && key.role != roleFilter) continue
            val rect = key.rect
            val scaleX = slot.scale(horizontal = true).coerceAtMost(1f + dp(12f) / rect.width())
            val scaleY = slot.scale(horizontal = false).coerceAtMost(1f + dp(12f) / rect.height())
            val checkpoint = canvas.save()
            try {
                if (scaleX != 1f || scaleY != 1f) canvas.scale(scaleX, scaleY, rect.centerX(), rect.centerY())
                drawKey(canvas, slot.keyIndex, key, 0f, fx, slot)
            } finally {
                canvas.restoreToCount(checkpoint)
            }
        }
    }

    private fun drawKey(
        canvas: Canvas,
        index: Int,
        bounds: KeyRect,
        pressProgress: Float,
        fx: KeytaoPressFx? = null,
        slot: KeytaoPressSlots.Slot? = null,
    ) {
        val key = bounds.spec
        if (activeHandwritingPadIndex >= 0 && key.action.type == KeyCommandTypes.HANDWRITING) {
            drawHandwritingPad(canvas, index, bounds.rect)
            return
        }
        val rect = bounds.rect
        if (key.stack.isNotEmpty()) {
            drawStackKey(canvas, index, bounds, pressProgress)
            return
        }

        val keyRect = fx?.rect?.apply { set(rect) } ?: RectF(rect)
        keyRect.inset(dp(theme.keyInsetXDp), dp(theme.keyInsetYDp))
        val drawState = bounds.resolved ?: buildResolvedKeyDrawState(
            key = key,
            english = isEnglishMode,
            isSymbolLayer = keyboardLayer.isSymbolLayer(),
            shiftState = shiftState,
            shiftActive = isShiftActive(),
            shiftLocked = shiftState == KeyboardShiftState.LOCKED,
            schemaName = spaceSchemaName,
            enterLabelOverride = enterLabelOverride,
            categorized = usesCategorizedSymbolKeyboard(),
            emojiSearchEnglish = emojiSearchQuery != null && unifiedSearchEnglishMode,
            modeHintEnglishText = theme.modeHintEnglishText,
            modeHintChineseText = theme.modeHintChineseText,
            enterIcon = theme.enterIcon,
            hasIconFont = iconPaint.typeface != null,
            chordComposer = state.chordComposer,
            keyHintVisible = config.keyHintVisible,
        )
        val label = drawState.displayLabel
        val command = drawState.tapCommand
        val mnemonicActive = config.mnemonicHintsEnabled &&
            config.hasMnemonics &&
            keyboardLayer == "letters" &&
            !isEnglishMode
        val activeMnemonic = if (mnemonicActive) KeytaoMnemonicHints.forKey(key) else null
        val groupName = activeMnemonic?.group ?: key.group
        val groupStyle = groupName?.let { config.keyGroups[it]?.resolve(theme.isDark) }
        val style = if (fx == null) {
            resolvedKeyStyle(key, command, groupName = groupName).withGroupStyle(groupStyle, theme.backgroundOpacity)
        } else {
            resolvedKeyStyle(key, command, groupStyle, groupName = groupName)
        }
        if (slot != null) {
            keyRect.offset(0f, dp(slot.offsetY(style.shadowBlur, style.shadowOffsetY)))
        } else if (pressProgress > 0f) {
            keyRect.offset(0f, dp(hardShadowSinkDepth(style.shadowBlur, style.shadowOffsetY) * pressProgress))
        }
        textPaint.typeface = style.typeface
        drawKeySurface(canvas, keyRect, style, pressProgress, fx, slot)
        if (command.type == KeyCommandTypes.SHIFT) drawShiftStateDecoration(canvas, keyRect, style, fx?.detailRect)

        val foregroundProgress = if (slot?.swapForeground == true) 1f else pressProgress
        if (slot?.body == KeytaoPressBody.LABEL_POP) {
            val envelope = pressLabelEnvelope(slot.run)
            val scale = 1f + envelope * minOf(0.45f, dp(12f) / keyRect.width())
            val checkpoint = canvas.save()
            try {
                canvas.translate(0f, dp(-3f * envelope))
                canvas.scale(scale, scale, keyRect.centerX(), keyRect.centerY())
                drawKeyContent(canvas, key, keyRect, label, command, drawState, activeMnemonic, style, foregroundProgress)
            } finally {
                canvas.restoreToCount(checkpoint)
            }
        } else {
            drawKeyContent(canvas, key, keyRect, label, command, drawState, activeMnemonic, style, foregroundProgress)
        }
        if (fx != null && slot != null) fx.drawCoating(canvas, keyRect, dp(style.cornerRadius), slot)
    }

    private fun drawKeyContent(
        canvas: Canvas,
        key: KeySpec,
        keyRect: RectF,
        label: String,
        command: KeyCommand,
        drawState: ResolvedKeyDrawState,
        activeMnemonic: KeyMnemonic?,
        style: KeytaoKeyStyle,
        pressProgress: Float,
    ) {
        if (activeMnemonic != null && (activeMnemonic.topText != null || activeMnemonic.bottomLines.isNotEmpty())) {
            drawMnemonicKeyContent(canvas, keyRect, label, activeMnemonic, style, pressProgress)
            return
        }
        val slots = key.slots
        val voiceHint = isVoiceInputOfferedFor(drawState.isSpaceKey, drawState.hasConfiguredLongPress)
        if (slots != null && slots.hasContent() && !isEnglishMode) {
            drawSlottedKeyContent(canvas, key, command, keyRect, label, slots, style, pressProgress)
            if (voiceHint && slots.topRight.isNullOrBlank()) {
                drawVoiceHintIcon(canvas, keyRect, style)
            }
            return
        }
        val resolved = drawState.signDraw
        val foreground = keyForegroundColor(style, pressProgress)
        if (resolved.useIconFont) {
            val size = minOf(dp(24f) * style.fontScale, keyRect.width() * 0.63f, keyRect.height() * 0.5f)
            drawIcon(canvas, resolved.text, keyRect.centerX(), keyRect.centerY(), size, foreground)
        } else {
            val maxRatio = if (drawState.hasTopHint || drawState.hasBottomHint) 0.68f else 0.80f
            textPaint.textAlign = Paint.Align.CENTER
            val nominalSp = keyLabelSizeSp(resolved.text)
            val verticalFitted = fitTextSize(sp(nominalSp * style.fontScale), keyRect.height(), maxFillRatio = maxRatio)
            var labelSize = verticalFitted.textSizePx
            val minHorizontalSize = min(sp(12f), labelSize * 0.65f).coerceAtLeast(dp(8f))
            val maxLabelWidth = (keyRect.width() - dp(if (voiceHint) 32f else 10f)).coerceAtLeast(0f)
            while (labelSize > minHorizontalSize && textPaint.measureText(resolved.text) > maxLabelWidth) {
                labelSize -= dp(1f)
                textPaint.textSize = labelSize
            }
            textPaint.color = foreground
            val fittedLabel = if (voiceHint) TextUtils.ellipsize(resolved.text, textPaint, maxLabelWidth, TextUtils.TruncateAt.END).toString() else resolved.text
            canvas.drawText(fittedLabel, keyRect.centerX(), keyRect.centerY() + textBaselineOffset(textPaint), textPaint)
        }
        if (voiceHint) {
            drawVoiceHintIcon(canvas, keyRect, style)
            return
        }
        val topAlign = if (key.slots?.topRight.isNullOrBlank()) config.hintAlign else HintAlign.RIGHT
        drawKeyHint(canvas, key, key.slots?.topRight ?: key.hint, topAlign, keyRect, style, top = true)
        drawKeyHint(canvas, key, key.bottomHint, config.bottomHintAlign, keyRect, style, top = false)
    }

    private fun drawKeyHint(canvas: Canvas, key: KeySpec, hint: String?, align: HintAlign, keyRect: RectF, style: KeytaoKeyStyle, top: Boolean) {
        if (hint == null || !config.keyHintVisible) return
        val resolved = KeytaoEditIcons.resolveKeySignDraw(
            text = hint,
            key = key,
            hasIconFont = iconPaint.typeface != null,
        )
        val stripped = KeytaoEditIcons.stripVariationSelectors(hint)
        val swipeHint = resolved.useIconFont || stripped.codePointCount(0, stripped.length) == 1
        if (swipeHint && !style.swipeHintVisible) return
        val paint = if (resolved.useIconFont) iconPaint else textPaint
        val desiredHintPx = sp(keyHintSizeSp(keyRect.height()) * style.hintFontScale)
        paint.color = (if (swipeHint) style.swipeHintForeground else style.hintForeground).toArgb()
        val inset = keyHintInsetDp(style.cornerRadius, keyRect.width() / resources.displayMetrics.density)
        val hintX = dp(inset.x)
        val hintY = dp(inset.y)
        val x = when (align) {
            HintAlign.LEFT -> keyRect.left + hintX
            HintAlign.CENTER -> keyRect.centerX()
            HintAlign.RIGHT -> keyRect.right - hintX
        }
        val previousAlign = paint.textAlign
        paint.textAlign = when (align) {
            HintAlign.LEFT -> Paint.Align.LEFT
            HintAlign.CENTER -> Paint.Align.CENTER
            HintAlign.RIGHT -> Paint.Align.RIGHT
        }
        val y = if (resolved.useIconFont) {
            paint.textSize = min(desiredHintPx, (keyRect.height() * 0.30f).coerceAtLeast(dp(10f)))
            if (top) keyRect.top + hintY - paint.ascent() else keyRect.bottom - hintY - paint.descent()
        } else {
            val bandHeight = (keyRect.height() * 0.30f).coerceAtLeast(dp(10f))
            if (top) {
                val fitted = KeytaoInkText.fitTopAligned(paint, desiredHintPx, bandHeight, hintY)
                keyRect.top + fitted.baselineOffsetPx
            } else {
                val fitted = KeytaoInkText.fitBottomAligned(paint, desiredHintPx, bandHeight, hintY)
                keyRect.bottom + fitted.baselineOffsetPx
            }
        }
        canvas.drawText(resolved.text, x, y, paint)
        paint.textAlign = previousAlign
    }

    private fun drawVoiceHintIcon(canvas: Canvas, keyRect: RectF, style: KeytaoKeyStyle) {
        if (iconPaint.typeface == null) return
        val size = min(dp(13f) * style.hintFontScale.coerceIn(0.8f, 1.35f), keyRect.height() * 0.34f)
        drawIcon(canvas, "\ueaf0", keyRect.right - dp(10.5f), keyRect.centerY(), size, style.hintForeground.toArgb())
    }

    private fun drawSlottedKeyContent(
        canvas: Canvas,
        key: KeySpec,
        command: KeyCommand,
        rect: RectF,
        label: String,
        slots: KeySlots,
        style: KeytaoKeyStyle,
        pressProgress: Float,
    ) {
        val inset = min(dp(3f), min(rect.width(), rect.height()) * 0.1f)
        val content = RectF(rect).apply { inset(inset, inset) }
        val hasTop = !slots.topLeft.isNullOrBlank() || !slots.topCenter.isNullOrBlank() || !slots.topRight.isNullOrBlank()
        val hasSide = !slots.centerLeft.isNullOrBlank() || !slots.centerRight.isNullOrBlank()
        val bottomLines = slots.resolvedBottomLines
        val hasBottom = bottomLines.isNotEmpty() || !slots.bottomLeft.isNullOrBlank() || !slots.bottomRight.isNullOrBlank()
        val topBand = if (hasTop) content.height() * (if (hasSide) 0.24f else 0.25f) else 0f
        val bottomBand = if (hasBottom) content.height() * (if (hasSide) 0.24f else 0.27f) else 0f
        val centerTop = content.top + topBand
        val centerBottom = content.bottom - bottomBand
        val centerHeight = (centerBottom - centerTop).coerceAtLeast(1f)
        val sideWidth = if (hasSide) content.width() * 0.26f else 0f
        val mainMaxWidth = if (hasSide) {
            (content.width() - sideWidth * 2f).coerceAtLeast(dp(8f))
        } else {
            (content.width() - dp(2f)).coerceAtLeast(1f)
        }

        val mainText = if (!slots.labelSub.isNullOrBlank()) "$label ${slots.labelSub}" else label
        val mainResolved = KeytaoEditIcons.resolveKeySignDraw(
            text = mainText,
            key = key,
            hasIconFont = iconPaint.typeface != null,
            command = command,
            allowIcon = key.icon != "label",
            englishMode = isEnglishMode,
        )
        if (mainResolved.useIconFont) {
            val size = minOf(dp(22f) * style.fontScale, mainMaxWidth * 0.65f, centerHeight * 0.8f)
            drawIcon(canvas, mainResolved.text, rect.centerX(), (centerTop + centerBottom) / 2f, size, keyForegroundColor(style, pressProgress))
        } else {
            textPaint.textAlign = Paint.Align.CENTER
            val nominalSp = if (isCharacterKey(key) && mainResolved.text.codePointCount(0, mainResolved.text.length) == 1) {
                fontSizeSp
            } else {
                keyLabelSizeSp(mainResolved.text)
            }
            val fitted = fitTextSize(sp(nominalSp * style.fontScale), centerHeight, maxFillRatio = 0.88f)
            val widthScale = min(1f, mainMaxWidth / textPaint.measureText(mainResolved.text).coerceAtLeast(1f))
            if (widthScale < 1f) textPaint.textSize = fitted.textSizePx * widthScale
            textPaint.color = keyForegroundColor(style, pressProgress)
            canvas.drawText(
                mainResolved.text,
                rect.centerX(),
                (centerTop + centerBottom) * 0.5f + textBaselineOffset(textPaint),
                textPaint,
            )
        }

        fun drawSlotText(raw: String, x: Float, centerY: Float, align: Paint.Align, textSizePx: Float, bandHeight: Float, maxWidth: Float = Float.POSITIVE_INFINITY) {
            val resolved = KeytaoEditIcons.resolveKeySignDraw(
                text = raw,
                key = key,
                hasIconFont = iconPaint.typeface != null,
            )
            val paint = if (resolved.useIconFont) iconPaint else textPaint
            val previousAlign = paint.textAlign
            paint.color = style.hintForeground.toArgb()
            paint.textAlign = align
            val baselineY = if (resolved.useIconFont) {
                paint.textSize = min(textSizePx, bandHeight * 0.9f)
                val pm = paint.fontMetrics
                centerY - (pm.top + pm.bottom) / 2f
            } else {
                val fitted = fitTextSize(textSizePx, bandHeight, paint = paint, maxFillRatio = 0.90f)
                if (maxWidth.isFinite()) {
                    val widthScale = min(1f, maxWidth / paint.measureText(resolved.text).coerceAtLeast(1f))
                    if (widthScale < 1f) paint.textSize = fitted.textSizePx * widthScale
                }
                centerY + textBaselineOffset(paint)
            }
            canvas.drawText(resolved.text, x, baselineY, paint)
            paint.textAlign = previousAlign
        }

        if (hasSide) {
            val sidePad = min(dp(4f), sideWidth * 0.2f)
            val sideMaxWidth = (sideWidth - sidePad).coerceAtLeast(dp(6f))
            val bandHeight = min(
                if (hasTop) topBand else centerHeight * 0.45f,
                if (hasBottom) bottomBand else centerHeight * 0.45f,
            ).coerceAtLeast(1f)
            val desiredFlickPx = sp(min(keyHintSizeSp(rect.height()), 10f) * style.hintFontScale)
            val flickFitted = fitTextSize(desiredFlickPx, bandHeight, maxFillRatio = 0.90f)
            var flickSizePx = flickFitted.textSizePx
            listOfNotNull(slots.centerLeft, slots.centerRight).forEach { sideText ->
                val widthScale = min(1f, sideMaxWidth / textPaint.measureText(sideText).coerceAtLeast(1f))
                if (widthScale < 1f) {
                    flickSizePx = min(flickSizePx, flickFitted.textSizePx * widthScale)
                }
            }
            slots.topCenter?.takeIf { it.isNotBlank() }?.let {
                drawSlotText(it, rect.centerX(), content.top + topBand * 0.5f, Paint.Align.CENTER, flickSizePx, topBand, content.width())
            }
            slots.centerLeft?.takeIf { it.isNotBlank() }?.let {
                drawSlotText(it, content.left + sidePad, rect.centerY(), Paint.Align.LEFT, flickSizePx, centerHeight, sideMaxWidth)
            }
            slots.centerRight?.takeIf { it.isNotBlank() }?.let {
                drawSlotText(it, content.right - sidePad, rect.centerY(), Paint.Align.RIGHT, flickSizePx, centerHeight, sideMaxWidth)
            }
            slots.bottomCenter?.takeIf { it.isNotBlank() }?.let {
                drawSlotText(it, rect.centerX(), centerBottom + bottomBand * 0.5f, Paint.Align.CENTER, flickSizePx, bottomBand, content.width())
            }
            return
        }

        if (hasTop && config.keyHintVisible) {
            val topSize = sp(min(keyHintSizeSp(rect.height()), 9.5f) * style.hintFontScale)
            val topCenterY = content.top + topBand / 2f
            slots.topLeft?.takeIf { it.isNotBlank() }?.let {
                drawSlotText(it, content.left + dp(1f), topCenterY, Paint.Align.LEFT, topSize, topBand)
            }
            slots.topCenter?.takeIf { it.isNotBlank() }?.let {
                drawSlotText(it, rect.centerX(), topCenterY, Paint.Align.CENTER, topSize, topBand)
            }
            slots.topRight?.takeIf { it.isNotBlank() }?.let {
                drawSlotText(it, content.right - dp(1f), topCenterY, Paint.Align.RIGHT, topSize, topBand)
            }
        }

        if (bottomLines.isNotEmpty()) {
            val lineHeight = (bottomBand / bottomLines.size).coerceAtLeast(1f)
            textPaint.textAlign = Paint.Align.CENTER
            val vFitted = fitTextSize(sp(min(keyHintSizeSp(rect.height()), 9f) * style.hintFontScale), lineHeight, maxFillRatio = 0.90f)
            textPaint.color = style.hintForeground.toArgb()
            val widthScale = min(1f, content.width() / bottomLines.maxOf { textPaint.measureText(it) }.coerceAtLeast(1f))
            val fittedSize = vFitted.textSizePx * widthScale
            bottomLines.forEachIndexed { idx, line ->
                val cy = centerBottom + lineHeight * (idx + 0.5f)
                drawSlotText(line, rect.centerX(), cy, Paint.Align.CENTER, fittedSize, lineHeight)
            }
        }
    }

    private fun drawMnemonicKeyContent(
        canvas: Canvas,
        rect: RectF,
        label: String,
        mnemonic: KeyMnemonic,
        style: KeytaoKeyStyle,
        pressProgress: Float,
    ) {
        val inset = min(dp(3f), min(rect.width(), rect.height()) * 0.1f)
        val content = RectF(rect).apply { inset(inset, inset) }
        val labelBottom = content.top + content.height() * 0.54f
        val labelHeight = labelBottom - content.top
        textPaint.textAlign = Paint.Align.CENTER
        val vLabel = fitTextSize(sp(keyLabelSizeSp(label) * style.fontScale), labelHeight, maxFillRatio = 0.88f)
        val labelWidthScale = min(1f, content.width() / textPaint.measureText(label).coerceAtLeast(1f))
        if (labelWidthScale < 1f) textPaint.textSize = vLabel.textSizePx * labelWidthScale
        textPaint.color = keyForegroundColor(style, pressProgress)
        canvas.drawText(
            label,
            rect.centerX(),
            (content.top + labelBottom) * 0.5f + textBaselineOffset(textPaint),
            textPaint,
        )

        // Keep the main label fixed and fit the top slot beside its right edge.
        val topSlotLeft = rect.centerX() + textPaint.measureText(label) / 2f + dp(1f)
        mnemonic.topText?.let { topText ->
            val topBandH = labelHeight * 0.55f
            val vTop = fitTextSize(sp(min(keyHintSizeSp(rect.height()), 9f) * style.hintFontScale), topBandH, maxFillRatio = 0.90f)
            textPaint.color = style.hintForeground.toArgb()
            val topWidth = (content.right - topSlotLeft).coerceAtLeast(0f)
            val topWidthScale = min(1f, topWidth / textPaint.measureText(topText).coerceAtLeast(1f))
            if (topWidthScale < 1f) textPaint.textSize = vTop.textSizePx * topWidthScale
            canvas.drawText(
                topText,
                (topSlotLeft + content.right) / 2f,
                content.top + topBandH * 0.5f + textBaselineOffset(textPaint),
                textPaint,
            )
        }

        val bottomLines = mnemonic.bottomLines
        if (bottomLines.isEmpty()) return
        val hintsTop = labelBottom + dp(1f)
        val lineHeight = ((content.bottom - hintsTop) / bottomLines.size).coerceAtLeast(1f)
        val vHint = fitTextSize(sp(min(keyHintSizeSp(rect.height()), 9f) * style.hintFontScale), lineHeight, maxFillRatio = 0.90f)
        textPaint.color = style.hintForeground.toArgb()
        val hintWidthScale = min(1f, content.width() / bottomLines.maxOf { textPaint.measureText(it) }.coerceAtLeast(1f))
        if (hintWidthScale < 1f) textPaint.textSize = vHint.textSizePx * hintWidthScale
        val baselineOffset = textBaselineOffset(textPaint)
        bottomLines.forEachIndexed { index, line ->
            val centerY = hintsTop + lineHeight * (index + 0.5f)
            canvas.drawText(
                line,
                rect.centerX(),
                centerY + baselineOffset,
                textPaint,
            )
        }
    }

    private fun drawStackKey(
        canvas: Canvas,
        keyIndex: Int,
        bounds: KeyRect,
        pressProgress: Float,
    ) {
        val key = bounds.spec
        val rect = bounds.rect
        val style = resolvedKeyStyle(key)
        textPaint.typeface = style.typeface
        val stack = stackViewport(keyIndex, bounds)
        val touch = activeKeyTouches.values.lastOrNull { it.keyIndex == keyIndex && !it.stackDragged }
        val pressedIndex = touch?.takeIf { rect.contains(it.currentX, it.currentY) }
            ?.let { stack.indexAt(it.currentY - rect.top) }
        canvas.save()
        canvas.clipRect(rect)
        for (index in stack.visible) {
            val item = key.stack[index]
            val itemPressProgress = if (pressedIndex == index) pressProgress else 0f
            val top = rect.top + stack.top(index)
            val keyRect = RectF(rect.left, top, rect.right, top + stack.itemHeight)
            keyRect.inset(dp(theme.keyInsetXDp), dp(theme.keyInsetYDp))
            if (itemPressProgress > 0f) {
                keyRect.offset(0f, dp(hardShadowSinkDepth(style.shadowBlur, style.shadowOffsetY) * itemPressProgress))
            }
            drawKeySurface(canvas, keyRect, style, itemPressProgress)

            val label = stackLabelForMode(item)
            val itemCommand = actionForMode(item)
            val itemSpec = KeySpec(
                label = item.label,
                value = item.value.orEmpty(),
                action = itemCommand,
                asciiAction = item.asciiAction,
            )
            val resolved = KeytaoEditIcons.resolveKeySignDraw(
                text = label,
                key = itemSpec,
                hasIconFont = iconPaint.typeface != null,
                command = itemCommand,
            )
            val fgColor = keyForegroundColor(style, itemPressProgress)
            if (resolved.useIconFont) {
                val size = minOf(dp(22f) * style.fontScale, keyRect.width() * 0.6f, keyRect.height() * 0.55f)
                drawIcon(canvas, resolved.text, keyRect.centerX(), keyRect.centerY(), size, fgColor)
            } else {
                val maxLabelWidth = keyRect.width() - dp(10f)
                textPaint.textAlign = Paint.Align.CENTER
                textPaint.color = fgColor
                val vStack = fitTextSize(sp(keyLabelSizeSp(resolved.text) * style.fontScale), keyRect.height(), maxFillRatio = 0.78f)
                var labelSize = vStack.textSizePx
                val minHorizontalSize = min(sp(12f), labelSize * 0.65f).coerceAtLeast(dp(8f))
                while (labelSize > minHorizontalSize && textPaint.measureText(resolved.text) > maxLabelWidth) {
                    labelSize -= dp(1f)
                    textPaint.textSize = labelSize
                }
                canvas.drawText(resolved.text, keyRect.centerX(), keyRect.centerY() + textBaselineOffset(textPaint), textPaint)
            }
        }
        canvas.restore()
    }

    private fun drawKeySurface(
        canvas: Canvas,
        rect: RectF,
        style: KeytaoKeyStyle,
        pressProgress: Float,
        fx: KeytaoPressFx? = null,
        slot: KeytaoPressSlots.Slot? = null,
    ) {
        val swap = slot?.swapFill ?: (pressProgress > 0f)
        val radius = clampedCornerRadius(dp(style.cornerRadius), rect.width(), rect.height())
        if (fx != null && slot != null) {
            drawShadowLayers(canvas, rect, radius, keyShadowLayers(style, if (swap) 1f else 0f, fx, slot))
            if (slot.body == KeytaoPressBody.GLOW && Build.VERSION.SDK_INT < 28) fx.drawHalo(canvas, rect, radius, slot)
        } else {
            drawKeyShadow(canvas, rect, style, pressAmount = pressProgress, sinkAmount = pressProgress)
        }
        val tint = if (slot?.body == KeytaoPressBody.COLOR_CYCLE) slot.color else null
        paint.style = Paint.Style.FILL
        val fill = (if (swap) style.pressedBackground else style.background).toArgb()
        paint.color = if (slot != null && tint != null) pressColorMix(tint, fill, slot.decay) else fill
        val gradient = style.backgroundGradientShader
        if (gradient != null && !swap && tint == null && !theme.hasLiquidMaterial) {
            drawGradient(canvas, rect, radius, gradient, style.backgroundGradientAngle)
        } else {
            canvas.drawRoundRect(rect, radius, radius, paint)
        }
        if (theme.hasLiquidMaterial && rect.height() > 0f && (slot == null || (!swap && tint == null))) {
            keyHighlightMatrix.setScale(rect.width(), rect.height())
            keyHighlightMatrix.postTranslate(rect.left, rect.top)
            val glassShader = if (theme.isDark) keyGlassHighlightDark else keyGlassHighlightLight
            drawKeyShader(canvas, rect, radius, glassShader, keyHighlightMatrix)
        }
        if (fx != null && slot?.body == KeytaoPressBody.RIPPLE) {
            val rippleRadius = slot.rippleRadius(rect)
            if (rippleRadius > 0f) {
                fx.rippleMatrix.setScale(rippleRadius, rippleRadius)
                fx.rippleMatrix.postTranslate(slot.originX, slot.originY)
                drawKeyShader(
                    canvas, rect, radius, fx.rippleShader(slot.rippleColor), fx.rippleMatrix,
                    fx.paint, pressFade(Color.WHITE, 1f - slot.decay),
                )
            }
        }
        drawKeyOutline(canvas, rect, style, fx?.detailRect)
    }

    /** CSS angle: stretch the unit vertical shader to 2L, then turn it from "to bottom" (180°). */
    private fun drawGradient(canvas: Canvas, rect: RectF, radius: Float, shader: Shader, angle: Float) {
        val radians = Math.toRadians(angle.toDouble())
        val half = (abs(rect.width() / 2f * sin(radians)) + abs(rect.height() / 2f * cos(radians))).toFloat()
        keyGradientMatrix.setScale(2f * half, 2f * half)
        keyGradientMatrix.postRotate(angle - 180f)
        keyGradientMatrix.postTranslate(rect.centerX(), rect.centerY())
        drawKeyShader(canvas, rect, radius, shader, keyGradientMatrix)
    }

    private fun drawKeyShader(
        canvas: Canvas,
        rect: RectF,
        radius: Float,
        shader: Shader,
        matrix: Matrix,
        shaderPaint: Paint = paint,
        color: Int = Color.WHITE,
    ) {
        if (rect.width() <= 0f || rect.height() <= 0f) return
        shader.setLocalMatrix(matrix)
        shaderPaint.style = Paint.Style.FILL
        shaderPaint.color = color
        shaderPaint.shader = shader
        canvas.drawRoundRect(rect, radius, radius, shaderPaint)
        shaderPaint.shader = null
    }
    private fun drawShiftStateDecoration(canvas: Canvas, rect: RectF, style: KeytaoKeyStyle, scratch: RectF? = null) {
        val temporaryEnglish = isTemporaryEnglishActive()
        if (shiftState == KeyboardShiftState.OFF && !temporaryEnglish) return
        // A theme without borders still has to show the lock.
        paint.color = (if (style.borderColor.alpha > 0) style.borderColor else style.foreground).toArgb()
        if (shiftState == KeyboardShiftState.ONCE || (shiftState == KeyboardShiftState.OFF && temporaryEnglish)) {
            if (style.borderWidth > 0f) {
                paint.style = Paint.Style.STROKE
                paint.strokeWidth = dp(style.borderWidth)
                val inset = dp(1.5f)
                val outline = scratch ?: RectF()
                outline.set(rect.left + inset, rect.top + inset, rect.right - inset, rect.bottom - inset)
                canvas.drawRoundRect(
                    outline,
                    dp(style.cornerRadius),
                    dp(style.cornerRadius),
                    paint,
                )
            }
        }
        if (shiftState == KeyboardShiftState.LOCKED || temporaryEnglish) {
            paint.style = Paint.Style.FILL
            val barWidth = rect.width() * 0.36f
            val barHeight = dp(2.5f)
            canvas.drawRoundRect(
                RectF(
                    rect.centerX() - barWidth / 2f,
                    rect.bottom - dp(7f),
                    rect.centerX() + barWidth / 2f,
                    rect.bottom - dp(7f) + barHeight,
                ),
                barHeight / 2f,
                barHeight / 2f,
                paint,
            )
        }
    }

    private fun keyPressProgress(keyIndex: Int, pressed: Boolean): Float {
        return keyPressProgressByIndex[keyIndex] ?: if (pressed) 1f else 0f
    }

    private fun pressKeyFeedback(
        touch: KeyTouch,
        x: Float,
        y: Float,
        eventTime: Long,
        command: KeyCommand = actionForMode(touch.key.spec),
        touchDown: Boolean = true,
    ) {
        val fx = pressFx
        val index = touch.keyIndex
        if (fx == null || candidatePanelExpanded || functionPanelActive || touch.key.role != KeyVisualRole.KEY) {
            touch.pressFxOwner = null
            animateKeyPress(index, pressed = true)
            return
        }
        if (keyRects.getOrNull(index) !== touch.key) return
        val spec = touch.key.spec
        val style = if (spec.stack.isEmpty()) resolvedKeyStyle(spec, command) else null
        val optedIn = style?.hasPressFx == true
        touch.pressFxOwner = fx
        touch.pressFxGeneration = fx.state.generation
        touch.pressFxStyle = style
        if (optedIn && style != null) {
            touch.pressFxLifecycleGeneration = fx.lifecycleGeneration
            touch.pressFxWidth = width
            touch.pressFxHeight = height
            touch.pressFxSeed = fx.nextBurstSeed()
            val overlay = KeytaoPressOverlay.parse(style.pressOverlay)
            val spawned = overlay != null && fx.spawnOverlay(overlay, style, touch.key.rect, x, y, eventTime, touch.pressFxSeed)
            val wave = overlay == KeytaoPressOverlay.WAVE && spawned
            if ((style.pressNeighbors != "none" || wave) && !usesCategorizedSymbolKeyboard()) {
                fx.startNeighbors(style, touch.key.rect, x, y, eventTime, wave, touchDown, keyboardHorizontalGap(), keyRects.size) { targetIndex ->
                    val target = keyRects[targetIndex]
                    target.rect.takeIf { targetIndex != index && target.spec.stack.isEmpty() && !fx.state.isHeld(targetIndex) }
                }
            }
        }
        if (!fx.state.hold(index, legacy = !optedIn)) return
        if (optedIn && style != null) {
            fx.press(index, style, x, y, eventTime)
        } else {
            animateKeyPress(index, pressed = true)
        }
    }

    private fun releaseKeyFeedback(touch: KeyTouch, releasedAt: Long = -1L) {
        val fx = touch.pressFxOwner
        val keyIndex = touch.keyIndex
        if (fx == null) {
            if (activeKeyTouches.values.none { it !== touch && it.keyIndex == keyIndex }) {
                animateKeyPress(keyIndex, pressed = false)
            }
        } else if (fx === pressFx && touch.pressFxGeneration == fx.state.generation) {
            val now = if (releasedAt >= 0L) releasedAt else SystemClock.uptimeMillis()
            if (fx.state.release(keyIndex, now)) animateKeyPress(keyIndex, pressed = false)
        }
    }

    private fun clearPressFx(keyCount: Int, keyLayoutChanged: Boolean = false) {
        pressFx?.clear(keyCount, keyLayoutChanged)
        clearLegacyPressFeedback()
    }

    private fun clearLegacyPressFeedback() {
        keyPressAnimatorsByIndex.values.toList().forEach(ValueAnimator::cancel)
        keyPressAnimatorsByIndex.clear()
        keyPressProgressByIndex.clear()
    }

    private fun animateKeyPress(keyIndex: Int, pressed: Boolean) {
        val keyRect = keyRects.getOrNull(keyIndex)?.rect
        if (keyRect == null) {
            keyPressAnimatorsByIndex.remove(keyIndex)?.cancel()
            keyPressProgressByIndex.remove(keyIndex)
            return
        }
        val target = if (pressed) 1f else 0f
        val current = keyPressProgressByIndex[keyIndex] ?: (1f - target)
        keyPressAnimatorsByIndex.remove(keyIndex)?.cancel()
        val keyPressMs = theme.motionKeyPressMs
        if (!systemKeyAnimationsEnabled() || keyPressMs <= 0L || abs(current - target) < 0.001f) {
            if (target == 0f) keyPressProgressByIndex.remove(keyIndex)
            else keyPressProgressByIndex[keyIndex] = target
            invalidateKeyFeedbackRect(keyRect)
            return
        }
        ValueAnimator.ofFloat(current, target).apply {
            duration = keyPressMs
            interpolator = motionInterpolator
            addUpdateListener { animator ->
                keyPressProgressByIndex[keyIndex] = animator.animatedValue as Float
                invalidateKeyFeedbackRect(keyRect)
            }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    if (keyPressAnimatorsByIndex[keyIndex] !== animation) return
                    keyPressAnimatorsByIndex.remove(keyIndex)
                    if (target == 0f) keyPressProgressByIndex.remove(keyIndex)
                    else keyPressProgressByIndex[keyIndex] = target
                    invalidateKeyFeedbackRect(keyRect)
                }
            })
            keyPressAnimatorsByIndex[keyIndex] = this
            start()
        }
    }

    private fun invalidateKeyFeedbackRect(rect: RectF) {
        val padding = dp(4f).roundToInt()
        postInvalidateOnAnimation(
            rect.left.roundToInt() - padding,
            rect.top.roundToInt() - padding,
            rect.right.roundToInt() + padding,
            rect.bottom.roundToInt() + padding,
        )
    }

    private fun systemKeyAnimationsEnabled(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            return runCatching { ValueAnimator.areAnimatorsEnabled() }.getOrDefault(true)
        }
        return runCatching {
            Settings.Global.getFloat(
                context.contentResolver,
                Settings.Global.ANIMATOR_DURATION_SCALE,
                1f,
            ) > 0f
        }.getOrDefault(true)
    }

    private fun drawKeyFeedbackOverlays(canvas: Canvas) {
        for (touch in activeKeyTouches.values) {
            touch.alternatePanel?.let { drawAlternatePanel(canvas, it, touch.key.spec) }
                ?: previewContent(touch)?.let { (text, command) -> drawKeyPreview(canvas, touch.key, text, command) }
        }
    }

    private fun previewContent(touch: KeyTouch): Pair<String, KeyCommand>? {
        if (!config.keyPreviewEnabled || touch.longPressConsumed || keyboardDragging || functionPanelActive) return null
        val deltaX = touchDeltaX(touch, touch.currentX)
        val deltaY = touch.currentY - touch.downY
        val direction = touchSwipeDirection(touch, touch.currentX, touch.currentY)
        val swiping = direction != SwipeDirection.TAP
        val key = if (swiping) touch.originKey else touch.key
        if (!isCharacterKey(key.spec)) return null
        if (!swiping) {
            if (!hasHorizontalSwipe(key.spec)) {
                val hysteresis = dp(KeytaoImeInteractionTuning.SLIDE_RETARGET_HYSTERESIS_DP)
                if (!isInKeyTouchArea(touch.keyIndex, key, touch.currentX, touch.currentY, hysteresis)) return null
            }
        } else if (
            (direction == SwipeDirection.UP || direction == SwipeDirection.DOWN) &&
            !key.rect.contains(touch.currentX, touch.currentY) &&
            !acceptsVerticalSwipeRelease(touch.currentX - touch.downX, deltaY, key.rect.width(), touchSlop * 2f)
        ) {
            return null
        }
        val command = resolveCommand(key.spec, deltaX, deltaY) ?: return null
        if (command.type !in setOf(KeyCommandTypes.INPUT, KeyCommandTypes.DIRECT_INPUT, KeyCommandTypes.RIME_INPUT, KeyCommandTypes.EDIT)) {
            return null
        }
        val text = if (command.type == KeyCommandTypes.EDIT) {
            val candidate = if (direction == SwipeDirection.UP) {
                key.spec.slots?.topRight ?: key.spec.hint
            } else {
                displayLabel(key.spec)
            }
            KeytaoEditIcons.previewEditSignText(candidate, key.spec, command) ?: return null
        } else {
            previewLabelForDirection(
                key = key.spec,
                direction = direction,
                command = command,
                displayLabel = displayLabel(key.spec),
                english = isEnglishMode,
            )
        }
        return text to command
    }

    private fun drawKeyPreview(canvas: Canvas, key: KeyRect, text: String, command: KeyCommand) {
        val style = resolvedKeyStyle(key.spec)
        val look = theme.bubble
        val margin = dp(keyPreviewMarginDp)
        val wantedWidth = look?.width?.takeIf { it > 0f }?.let(::dp)
            ?: max(dp(keyPreviewMinimumWidthDp), key.rect.width() * 1.08f)
        val bubbleWidth = wantedWidth.coerceAtMost((width.toFloat() - margin * 2f).coerceAtLeast(1f))
        val bubbleHeight = look?.height?.takeIf { it > 0f }?.let(::dp)
            ?: (key.rect.height() * 1.12f).coerceIn(dp(keyPreviewMinimumHeightDp), dp(keyPreviewMaximumHeightDp))
        val left = (key.rect.centerX() - bubbleWidth / 2f)
            .coerceIn(margin, width.toFloat() - margin - bubbleWidth)
        val keyTop = key.rect.top + dp(theme.keyInsetYDp)
        val top = (keyTop - bubbleHeight - dp(look?.gap ?: -keyPreviewKeyOverlapDp)).coerceAtLeast(margin)
        val bubble = RectF(left, top, left + bubbleWidth, top + bubbleHeight)
        if (look == null) {
            val bubbleRadius = clampedCornerRadius(dp(style.cornerRadius), bubble.width(), bubble.height())
            drawKeyShadow(canvas, bubble, style, pressAmount = 1f)
            paint.style = Paint.Style.FILL
            paint.color = fallbackBubbleFillColor(
                style.pressedBackground.toRgba(),
                effectiveKeyboardBackgroundRgba(),
            ).toArgb()
            canvas.drawRoundRect(bubble, bubbleRadius, bubbleRadius, paint)
            drawKeyOutline(canvas, bubble, style)
        } else {
            drawBubbleSurface(canvas, bubble, look)
        }
        val fgColor = (look?.foreground ?: style.pressedForeground).toArgb()
        val fontSizePx = sp(look?.fontSize ?: (keyPreviewTextSizeSp * style.fontScale))
        val resolved = KeytaoEditIcons.resolveKeySignDraw(
            text = text,
            key = key.spec,
            hasIconFont = iconPaint.typeface != null,
            command = command,
        )
        if (resolved.useIconFont) {
            drawIcon(canvas, resolved.text, bubble.centerX(), bubble.centerY(), fontSizePx, fgColor)
        } else {
            textPaint.textAlign = Paint.Align.CENTER
            textPaint.typeface = style.typeface
            val fitted = fitTextSize(fontSizePx, bubble.height(), maxFillRatio = 0.80f)
            val maxBubbleW = (bubble.width() - dp(8f)).coerceAtLeast(1f)
            val widthScale = min(1f, maxBubbleW / textPaint.measureText(resolved.text).coerceAtLeast(1f))
            if (widthScale < 1f) textPaint.textSize = fitted.textSizePx * widthScale
            textPaint.color = fgColor
            canvas.drawText(resolved.text, bubble.centerX(), bubble.centerY() + textBaselineOffset(textPaint), textPaint)
        }
    }

    private fun drawBubbleSurface(canvas: Canvas, rect: RectF, look: KeytaoBubble) {
        val radius = min(dp(look.cornerRadius), min(rect.width(), rect.height()) / 2f)
        if (bubbleShadowsOf !== look) {
            bubbleShadowsOf = look
            // The first layer is on top, as in CSS. Older systems cannot blur them.
            bubbleShadows = look.shadows.takeIf { Build.VERSION.SDK_INT >= 28 }.orEmpty().asReversed()
                .map { (color, offsetY, blur) -> ShadowLayer(color.toArgb(), dp(offsetY), dp(blur)) }
        }
        drawShadowLayers(canvas, rect, radius, bubbleShadows)
        paint.style = Paint.Style.FILL
        paint.color = look.background.toArgb()
        val gradient = look.gradient
        if (gradient != null) {
            drawGradient(canvas, rect, radius, gradient.shader, gradient.angle)
        } else {
            canvas.drawRoundRect(rect, radius, radius, paint)
        }
        if (look.borderColor.alpha == 0) return
        val line = dp(1f)
        shadowRect.set(rect)
        shadowRect.inset(line / 2f, line / 2f)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = line
        paint.color = look.borderColor.toArgb()
        canvas.drawRoundRect(shadowRect, radius, radius, paint)
    }

    private fun drawAlternatePanel(canvas: Canvas, panel: AlternatePanel, key: KeySpec) {
        val elapsed = (SystemClock.uptimeMillis() - panel.openedAtMs).coerceAtLeast(0L)
        val popupMs = theme.motionPopupEnterMs
        val rawT = if (systemKeyAnimationsEnabled() && popupMs > 0L) {
            (elapsed.toFloat() / popupMs).coerceIn(0f, 1f)
        } else 1f
        val p = KeytaoMotion.easeOut(rawT)
        if (rawT < 1f) postInvalidateOnAnimation()

        val layerAlpha = ((0.15f + 0.85f * p) * 255f).roundToInt().coerceIn(0, 255)
        val scale = 0.90f + 0.10f * p
        val offsetY = dp(6f) * (1f - p)
        val boundsPad = dp(12f)
        val checkpoint = if (rawT < 1f) {
            canvas.saveLayerAlpha(
                panel.rect.left - boundsPad,
                panel.rect.top - boundsPad,
                panel.rect.right + boundsPad,
                panel.rect.bottom + boundsPad,
                layerAlpha,
            )
        } else {
            canvas.save()
        }
        try {
            if (rawT < 1f) {
                canvas.translate(0f, offsetY)
                canvas.scale(scale, scale, panel.rect.centerX(), panel.rect.bottom)
            }
            drawSurfaceShadow(canvas, panel.rect)
            paint.style = Paint.Style.FILL
            paint.color = panelBackgroundColor() or (0xff shl 24)
            canvas.drawRoundRect(panel.rect, dp(keyCornerRadiusDp()), dp(keyCornerRadiusDp()), paint)
            val itemWidth = panel.rect.width() / panel.options.size
            textPaint.typeface = theme.key.typeface
            for ((index, option) in panel.options.withIndex()) {
                val item = RectF(
                    panel.rect.left + itemWidth * index,
                    panel.rect.top,
                    panel.rect.left + itemWidth * (index + 1),
                    panel.rect.bottom,
                )
                if (panel.selectedIndex == index) {
                    paint.style = Paint.Style.FILL
                    paint.color = theme.keyPressedBackground.toArgb()
                    val inset = dp(2.5f)
                    val hiRect = RectF(item.left + inset, item.top + inset, item.right - inset, item.bottom - inset)
                    val hiRadius = max(dp(4f), dp(keyCornerRadiusDp()) - inset * 0.5f)
                    canvas.drawRoundRect(hiRect, hiRadius, hiRadius, paint)
                }
                val fgColor = if (panel.selectedIndex == index) {
                    theme.keySelectedForeground.toArgb()
                } else {
                    theme.keyForeground.toArgb()
                }
                val resolved = KeytaoEditIcons.resolveKeySignDraw(
                    text = option.label,
                    key = key,
                    hasIconFont = iconPaint.typeface != null,
                    command = option.command,
                )
                if (resolved.useIconFont) {
                    val iconSize = minOf(sp(alternatePanelTextSizeSp), itemWidth * 0.65f, item.height() * 0.6f)
                    drawIcon(canvas, resolved.text, item.centerX(), item.centerY(), iconSize, fgColor)
                } else {
                    textPaint.textAlign = Paint.Align.CENTER
                    fitTextSize(sp(alternatePanelTextSizeSp), item.height(), maxFillRatio = 0.80f)
                    val labelWidth = textPaint.measureText(resolved.text).coerceAtLeast(1f)
                    val textWidth = itemWidth - min(dp(12f), itemWidth / 2f)
                    textPaint.textSize *= min(1f, textWidth / labelWidth)
                    textPaint.color = fgColor
                    canvas.drawText(resolved.text, item.centerX(), item.centerY() + textBaselineOffset(textPaint), textPaint)
                }
            }
            drawKeyOutline(canvas, panel.rect, theme.key)
        } finally {
            canvas.restoreToCount(checkpoint)
        }
    }

    // Null only for the unset side of a key with one of swipeLeft/swipeRight: nothing is sent.
    private fun resolveCommand(key: KeySpec, deltaX: Float, deltaY: Float): KeyCommand? {
        val direction = swipeDirection(deltaX, deltaY, dp(config.swipeThresholdDp), hasHorizontalSwipe(key))
        return resolveCommandForDirection(key, direction)
    }

    private fun resolveCommandForDirection(key: KeySpec, direction: SwipeDirection): KeyCommand? =
        resolveKeyCommand(key, direction, isEnglishMode, config.flickKeysEnabled, actionForMode(key))
            ?.let(::applyShift)

    // Space and backspace keep their built-in horizontal drags, so their swipeLeft/Right never fire.
    private fun hasHorizontalSwipe(key: KeySpec): Boolean =
        (key.swipeLeft != null || key.swipeRight != null) && !isSpaceKey(key) && !isBackspaceKey(key)

    // dx counts only while the touch is on its origin key; a slide-retargeted touch stays a tap.
    private fun touchDeltaX(touch: KeyTouch, x: Float): Float =
        if (touch.keyIndex == touch.originKeyIndex) x - touch.downX else 0f

    private fun touchSwipeDirection(touch: KeyTouch, x: Float, y: Float): SwipeDirection = swipeDirection(
        touchDeltaX(touch, x),
        y - touch.downY,
        dp(config.swipeThresholdDp),
        hasHorizontalSwipe(touch.originKey.spec),
    )

    private fun resolveLongPressCommand(key: KeySpec): KeyCommand =
        applyShift(longPressCommand(key, isEnglishMode, actionForMode(key)))

    private fun explicitAlternates(key: KeySpec): List<AlternateOption> =
        resolveExplicitAlternates(
            key = key,
            english = isEnglishMode,
            isSymbolLayer = keyboardLayer.isSymbolLayer(),
            shiftActive = isShiftActive(),
            chordComposer = state.chordComposer,
            fallbackLabel = displayLabel(key),
        ).map { (label, command) -> AlternateOption(label, command) }

    private fun editAlternateLabel(command: KeyCommand): String? {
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

    private fun createAlternatePanel(
        key: KeyRect,
        options: List<AlternateOption>,
        currentX: Float,
    ): AlternatePanel {
        val margin = dp(alternatePanelMarginDp)
        val availableWidth = (width.toFloat() - margin * 2f).coerceAtLeast(1f)
        val panelHeight = key.rect.height()
            .coerceIn(dp(alternatePanelMinimumHeightDp), dp(alternatePanelMaximumHeightDp))
        textPaint.typeface = theme.key.typeface
        fitTextSize(sp(alternatePanelTextSizeSp), panelHeight, maxFillRatio = 0.80f)
        val labelWidth = options.maxOf { textPaint.measureText(it.label) }
        val desiredItemWidth = maxOf(dp(alternatePanelMinimumItemWidthDp), key.rect.width(), labelWidth + dp(12f))
        val panelWidth = min(availableWidth, desiredItemWidth * options.size)
        val itemWidth = panelWidth / options.size
        val left = (key.rect.centerX() - itemWidth / 2f).coerceIn(margin, width.toFloat() - margin - panelWidth)
        val top = (key.rect.top - panelHeight - dp(alternatePanelGapDp)).coerceAtLeast(margin)
        val rect = RectF(left, top, left + panelWidth, top + panelHeight)
        // Generous horizontal + below-key selection band inside the drawn keyboard so sliding
        // left/right along or underneath the popup selects cleanly and sliding outside cancels.
        val bounds = KeytaoRowLayout.alternateSelectionBounds(
            panelTop = rect.top,
            panelBottom = rect.bottom,
            keyBottom = key.rect.bottom,
            viewWidth = width.toFloat(),
            keyboardBottom = keyboardBottom(),
            topPadPx = dp(56f),
            bottomPadPx = dp(88f),
        )
        val selectionRect = RectF(bounds.left, bounds.top, bounds.right, bounds.bottom)
        return AlternatePanel(
            options = options,
            rect = rect,
            selectionRect = selectionRect,
            selectionTracker = AlternateSelectionTracker(currentX, touchSlop.toFloat()),
            selectedIndex = 0,
            openedAtMs = SystemClock.uptimeMillis(),
        )
    }

    private fun updateAlternateSelection(touch: KeyTouch, x: Float, y: Float) {
        val panel = touch.alternatePanel ?: return
        val previous = panel.selectedIndex
        val itemWidth = panel.rect.width() / panel.options.size
        val next = panel.selectionTracker.selectedIndex(
            x = x,
            insideSelection = panel.selectionRect.contains(x, y),
            panelLeft = panel.rect.left,
            itemWidth = itemWidth,
            itemCount = panel.options.size,
        )
        panel.selectedIndex = next
        if (next != previous && next != null) {
            performConfiguredVibration(strong = false, hapticConstant = HapticFeedbackConstants.CLOCK_TICK)
        }
    }

    private fun openAlternatePanelOwner(x: Float, y: Float): Int? {
        if (candidatePanelExpanded || functionPanelActive) return null
        return activeKeyTouches.firstKeyOrNull { touch ->
            touch.alternatePanel?.rect?.contains(x, y) == true
        }
    }

    private fun updateAlternatePanelTapSelection(ownerPointerId: Int, x: Float, y: Float) {
        val touch = activeKeyTouches[ownerPointerId] ?: return
        val panel = touch.alternatePanel ?: return
        val previous = panel.selectedIndex
        val next = alternatePanelItemIndex(
            x = x,
            y = y,
            panelLeft = panel.rect.left,
            panelTop = panel.rect.top,
            panelRight = panel.rect.right,
            panelBottom = panel.rect.bottom,
            itemCount = panel.options.size,
        )
        panel.selectedIndex = next
        if (next != previous && next != null) {
            performConfiguredVibration(strong = false, hapticConstant = HapticFeedbackConstants.CLOCK_TICK)
        }
    }

    private fun finishAlternatePanelTap(ownerPointerId: Int, x: Float, y: Float) {
        val touch = activeKeyTouches[ownerPointerId] ?: return
        val panel = touch.alternatePanel ?: return
        val index = alternatePanelItemIndex(
            x = x,
            y = y,
            panelLeft = panel.rect.left,
            panelTop = panel.rect.top,
            panelRight = panel.rect.right,
            panelBottom = panel.rect.bottom,
            itemCount = panel.options.size,
        ) ?: return
        val option = panel.options[index]
        touch.alternatePanel = null
        touch.longPressConsumed = true
        performConfiguredSelectionFeedback(playSound = false)
        dispatchKeyCommand(normalizeDispatchedKeyCommand(option.command, isBackspaceKey(touch.key.spec)))
    }

    private fun applyShift(command: KeyCommand): KeyCommand {
        return command.applyingShift(isShiftActive(), state.chordComposer)
    }

    private fun displayLabel(key: KeySpec): String =
        resolveKeyDisplayLabel(
            key = key,
            command = actionForMode(key),
            english = isEnglishMode,
            shiftState = shiftState,
            schemaName = spaceSchemaName,
            enterLabelOverride = enterLabelOverride,
            usesCategorizedSymbolKeyboard = usesCategorizedSymbolKeyboard(),
            emojiSearchEnglish = emojiSearchQuery != null && unifiedSearchEnglishMode,
            modeHintEnglishText = theme.modeHintEnglishText,
            modeHintChineseText = theme.modeHintChineseText,
            defaultModeLabels = defaultModeLabels,
            chordComposer = state.chordComposer,
        )

    private fun isTemporaryEnglishActive(): Boolean {
        if (isEnglishMode || state.isPackageSwitcher) return false
        val preedit = state.candidatePanel.preedit?.takeIf { it.isNotEmpty() } ?: state.preedit
        if (preedit.isEmpty()) return false
        val first = preedit[0]
        if (first !in 'A'..'Z') return false
        return preedit.all { ch -> ch.code in 0x20..0x7E }
    }

    private fun isShiftActive(): Boolean {
        return shiftState != KeyboardShiftState.OFF
    }

    private fun isShiftKeyHighlighted(): Boolean {
        return isShiftActive() || isTemporaryEnglishActive()
    }

    private fun isActiveKey(command: KeyCommand): Boolean {
        return when (command.type) {
            KeyCommandTypes.SHIFT -> isShiftKeyHighlighted()
            KeyCommandTypes.KEYBOARD_MODE -> command.value != "back" &&
                config.normalizedLayer(navigation.resolveLayer(command.value)) == keyboardLayer
            KeyCommandTypes.EDIT -> command.value == "toggleSelection" && selectionModeActive
            else -> false
        }
    }

    private fun clearOneShotShiftAfter(command: KeyCommand) {
        if (shiftState != KeyboardShiftState.ONCE) return
        if (!command.consumesOneShotShift(state.chordComposer)) return
        shiftState = KeyboardShiftState.OFF
        lastShiftTapTimeMs = 0L
    }

    private fun activeRows(): List<List<KeySpec>> {
        var rows = config.rowsForLayer(keyboardLayer, isEnglishMode)
        if (keyboardLayer == "editor") {
            val actions = listOf(
                KeySpec(label = "选词", value = "", action = KeyCommand(KeyCommandTypes.EDIT, "selectWord")),
                KeySpec(label = "选行", value = "", action = KeyCommand(KeyCommandTypes.EDIT, "selectLine")),
            )
            rows = if (rows.firstOrNull()?.drop(2)?.take(2)?.all {
                    it.action.type == KeyCommandTypes.KEYBOARD_MODE && it.action.value == "symbols:last"
                } == true && rows.first().size >= 4) {
                listOf(rows.first().take(2) + actions + rows.first().drop(4)) + rows.drop(1)
            } else listOf(actions) + rows
        }
        if (keyboardLayer != "letters") {
            return rows
        }
        if (handwritingFullScreenMode && !isEnglishMode) {
            val viewWidthDp = if (width > 0) {
                width / resources.displayMetrics.density
            } else {
                resources.configuration.screenWidthDp.toFloat()
            }
            val availableRowWidthDp = (viewWidthDp - config.outerInsetDp * 2f).coerceAtLeast(120f)
            val minKeyWidthDp = HANDWRITING_BOTTOM_ROW_MIN_KEY_WIDTH_DP + 2f * theme.keyInsetXDp
            val compactRow = buildHandwritingFullScreenBottomRow(
                rows = rows,
                availableRowWidthDp = availableRowWidthDp,
                horizontalGapDp = config.horizontalGapDp,
                minKeyWidthDp = minKeyWidthDp,
            )
            return if (compactRow.isNotEmpty()) listOf(compactRow) else emptyList()
        }
        if (config.numberRowEnabled && config.supportsNumberRow(isEnglishMode) && rows.isNotEmpty()) {
            rows = listOf(persistentNumberRow()) + rows
        }
        return rows
    }

    private fun persistentNumberRow(): List<KeySpec> {
        val digits = "1234567890"
        val symbols = "!@#$%^&*()"
        return digits.mapIndexed { index, ch ->
            val digit = ch.toString()
            val symbol = symbols[index].toString()
            KeySpec(
                label = digit,
                value = digit,
                asciiLabel = digit,
                asciiValue = digit,
                hint = symbol,
                action = KeyCommand.input(digit),
                asciiAction = KeyCommand.input(digit),
                longPress = KeyCommand.input(symbol),
                asciiLongPress = KeyCommand.input(symbol),
                alternates = listOf(KeyAlternate(label = symbol, value = symbol)),
                asciiAlternates = listOf(KeyAlternate(label = symbol, value = symbol)),
            )
        }
    }

    private fun keyboardLayout(): List<KeyRect> {
        val signature = keyboardLayoutSignature()
        val rows = activeRows()
        val cached = keyboardLayoutCache
        if (cached != null && signature == cached.signature && rows == cached.rows) {
            return cached.keys
        }

        val top = keyboardTop()
        val bottom = keyboardBottom()
        val horizontalGap = keyboardHorizontalGap()
        val verticalGapFloor = keyboardVerticalGap()
        val rowCount = rows.size.coerceAtLeast(1)
        val availableHeight = (bottom - top).coerceAtLeast(0f)
        val nextRects = mutableListOf<KeyRect>()
        val maximumRowWidth = (width - keyboardOuterInset() * 2f).coerceAtLeast(1f)
        val categorizedSymbols = usesFullHeightSymbolKeyboard() && KeytaoPageLayout.isTabbedPageRows(rows)
        val referenceUnitWidth = KeytaoRowLayout.referenceUnitWidth(
            rows = rows,
            viewWidth = width.toFloat(),
            outerInset = keyboardOuterInset(),
            horizontalGap = horizontalGap,
            minUnitWidth = dp(24f),
            defaultUnitWidth = dp(32f),
            ignoreGaps = categorizedSymbols,
        )

        fun appendRows(
            layoutRows: List<List<KeySpec>>,
            rowIndexOffset: Int,
            startY: Float,
            rowHeight: Float,
            verticalGap: Float,
            sticky: Boolean,
        ): Float {
            val (placements, endY) = KeytaoRowLayout.layoutRows(
                rows = layoutRows,
                rowIndexOffset = rowIndexOffset,
                startY = startY,
                rowHeight = rowHeight,
                verticalGap = verticalGap,
                viewWidth = width.toFloat(),
                maximumRowWidth = maximumRowWidth,
                referenceUnitWidth = referenceUnitWidth,
                horizontalGap = horizontalGap,
                ignoreGaps = categorizedSymbols,
            ) { row, rowIndex, hasActiveSpans ->
                keyboardRowShouldFillWidth(row, rowIndex, rows, hasActiveSpans)
            }
            for (placement in placements) {
                val rect = RectF(placement.left, placement.top, placement.right, placement.bottom)
                nextRects.add(
                    KeyRect(
                        spec = placement.key,
                        rect = rect,
                        sticky = sticky,
                        hitBox = KeyHitBox(
                            left = placement.left,
                            top = placement.top,
                            right = placement.right,
                            bottom = placement.bottom,
                            isRowSpan = placement.spanRows > 1,
                        ),
                    ),
                )
            }
            return endY
        }

        val density = resources.displayMetrics.density
        val resolvedBarInset: Float
        var pageVerticalMetrics: KeytaoPageVerticalMetrics? = null
        var pageBodyLayout: KeytaoPageBodyLayout? = null
        var pageTabsViewport: RectF? = null
        var pageTabsContentWidth = 0f
        var pageSegmentTrackRect: RectF? = null
        var searchStripLayout: KeytaoSearchStripAndRowsLayout? = null

        if (categorizedSymbols) {
            val isEmojiPage = keyboardLayer.isEmojiLayer()
            val verticalMetrics = KeytaoPageLayout.computeVerticalMetrics(
                totalHeight = availableHeight,
                barHeight = dp(config.candidateBarHeightDp),
                verticalGap = verticalGapFloor,
                density = density,
            )
            pageVerticalMetrics = verticalMetrics
            resolvedBarInset = verticalMetrics.headerTop
            val outer = keyboardOuterInset()
            val actionSize = verticalMetrics.headerHeight
            val headerTop = top + verticalMetrics.headerTop
            val headerBottom = headerTop + verticalMetrics.headerHeight
            val actionGap = dp(KeytaoPageLayout.HEADER_SIDE_GAP_DP)
            val backRect = RectF(outer, headerTop, outer + actionSize, headerBottom)
            val searchRect = RectF(width - outer - actionSize, headerTop, width - outer, headerBottom)
            nextRects.add(
                KeyRect(
                    spec = KeySpec(label = "返回", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "back")),
                    rect = backRect,
                    sticky = true,
                    role = KeyVisualRole.TAB_ACTION,
                ),
            )

            val tabsLeft = backRect.right + actionGap
            val tabsRight = (searchRect.left - actionGap).coerceAtLeast(tabsLeft + dp(16f))
            val tabsVp = RectF(tabsLeft, headerTop, tabsRight, headerBottom)
            pageTabsViewport = tabsVp

            val pageTabs = KeytaoPageLayout.extractPageTabs(rows, isEmojiPage = isEmojiPage)
            val tabGap = dp(KeytaoPageLayout.TAB_GAP_DP)
            val tabPadX = dp(KeytaoPageLayout.TAB_HORIZONTAL_PADDING_DP)
            textPaint.typeface = Typeface.create(theme.key.typeface, Typeface.BOLD)
            fitTextSize(sp(14f), headerBottom - headerTop)
            val tabWidths = pageTabs.map { tab -> textPaint.measureText(tab.label) + tabPadX * 2f }
            textPaint.typeface = theme.key.typeface
            pageTabsContentWidth = tabWidths.sum() + tabGap * (pageTabs.size - 1).coerceAtLeast(0)
            val maxTabScroll = (pageTabsContentWidth - tabsVp.width()).coerceAtLeast(0f)
            val clampedTabScroll = currentPageTabScrollX().coerceIn(0f, maxTabScroll)
            setCurrentPageTabScrollX(clampedTabScroll)
            var tabX = tabsVp.left - clampedTabScroll
            pageTabs.forEachIndexed { index, tab ->
                val w = tabWidths[index]
                val rect = RectF(tabX, headerTop, tabX + w, headerBottom)
                nextRects.add(KeyRect(tab.spec, rect, sticky = true, role = KeyVisualRole.TAB_ITEM))
                tabX = rect.right + tabGap
            }

            nextRects.add(
                KeyRect(
                    spec = KeySpec(label = "搜索", value = "", action = KeyCommand.panel("emojiSearch")),
                    rect = searchRect,
                    sticky = true,
                    role = KeyVisualRole.TAB_ACTION,
                ),
            )

            val entries = KeytaoPageLayout.extractTabEntries(rows)
            val activeRecents = if (isEmojiPage) visibleRecentEmojis else visibleRecentSymbols
            val recentSpecs = if (emojiHistoryLearningAllowed && activeRecents.isNotEmpty()) {
                val entryByText = entries.associateBy { KeytaoPageLayout.entryText(it) }
                activeRecents.map { text ->
                    entryByText[text] ?: KeySpec(label = text, value = text, action = KeyCommand.directInput(text))
                }
            } else {
                emptyList()
            }
            val bodyLayout = KeytaoPageLayout.layoutBody(
                bodyLeft = outer,
                bodyWidth = maximumRowWidth,
                isEmojiPage = isEmojiPage,
                isKaomojiLayer = keyboardLayer == "symbols_kaomoji",
                recents = recentSpecs,
                entries = entries,
                density = density,
            )
            pageBodyLayout = bodyLayout
            keyboardScrollViewportTop = top + verticalMetrics.bodyTop
            keyboardScrollViewportBottom = top + verticalMetrics.bodyBottom
            keyboardScrollViewportHeight = (keyboardScrollViewportBottom - keyboardScrollViewportTop).coerceAtLeast(0f)
            keyboardScrollContentHeight = bodyLayout.contentHeight.coerceAtLeast(0f)
            keyboardScrollY = keyboardScrollY.coerceIn(0f, maxKeyboardScroll())
            val visualScrollY = keyboardVisualScrollY()

            for (cell in bodyLayout.allCells) {
                val screenTop = keyboardScrollViewportTop + cell.top - visualScrollY
                val screenBottom = keyboardScrollViewportTop + cell.bottom - visualScrollY
                nextRects.add(
                    KeyRect(
                        spec = cell.spec,
                        rect = RectF(cell.left, screenTop, cell.right, screenBottom),
                        sticky = false,
                        role = KeyVisualRole.PAGE_CELL,
                        isWideCell = cell.isWide,
                    ),
                )
            }

            val footerTop = top + verticalMetrics.footerTop
            val footerBottom = footerTop + verticalMetrics.footerHeight
            val hasSegment = config.hasEmojiPage() && config.hasSymbolPage()
            val footerItems = KeytaoPageLayout.layoutFooter(
                viewWidth = width.toFloat(),
                outerInset = outer,
                horizontalGap = horizontalGap,
                hasPageSegment = hasSegment,
            )
            for (item in footerItems) {
                val rect = RectF(item.left, footerTop, item.right, footerBottom)
                when (item.id) {
                    "abc" -> nextRects.add(
                        KeyRect(
                            spec = KeySpec(label = "ABC", value = "", weight = item.weight, action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "letters")),
                            rect = rect,
                            sticky = true,
                            role = KeyVisualRole.KEY,
                        ),
                    )
                    "numbers" -> nextRects.add(
                        KeyRect(
                            spec = KeySpec(
                                label = "123",
                                value = "",
                                weight = item.weight,
                                action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "numbers"),
                                longPress = KeyCommand(KeyCommandTypes.NEXT_INPUT_METHOD),
                            ),
                            rect = rect,
                            sticky = true,
                            role = KeyVisualRole.KEY,
                        ),
                    )
                    "segment" -> {
                        pageSegmentTrackRect = rect
                        val pad = dp(3f)
                        val innerGap = dp(2f)
                        val halfW = ((rect.width() - pad * 2f - innerGap) / 2f).coerceAtLeast(1f)
                        val emojiRect = RectF(rect.left + pad, rect.top + pad, rect.left + pad + halfW, rect.bottom - pad)
                        val symbolRect = RectF(emojiRect.right + innerGap, rect.top + pad, rect.right - pad, rect.bottom - pad)
                        nextRects.add(
                            KeyRect(
                                spec = KeySpec(label = "表情", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "emoji:last")),
                                rect = emojiRect,
                                sticky = true,
                                role = KeyVisualRole.PAGE_SEGMENT_EMOJI,
                            ),
                        )
                        nextRects.add(
                            KeyRect(
                                spec = KeySpec(label = "符号", value = "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "symbols:last")),
                                rect = symbolRect,
                                sticky = true,
                                role = KeyVisualRole.PAGE_SEGMENT_SYMBOL,
                            ),
                        )
                    }
                    "space" -> nextRects.add(
                        KeyRect(
                            spec = KeySpec(label = "空格", value = "", weight = item.weight, action = KeyCommand(KeyCommandTypes.SPACE)),
                            rect = rect,
                            sticky = true,
                            role = KeyVisualRole.KEY,
                        ),
                    )
                    "backspace" -> nextRects.add(
                        KeyRect(
                            spec = KeySpec(label = "⌫", value = "", weight = item.weight, action = KeyCommand(KeyCommandTypes.BACKSPACE)),
                            rect = rect,
                            sticky = true,
                            role = KeyVisualRole.KEY,
                        ),
                    )
                    "enter" -> nextRects.add(
                        KeyRect(
                            spec = KeySpec(
                                label = "↵",
                                value = "",
                                weight = item.weight,
                                action = KeyCommand(KeyCommandTypes.ENTER),
                                alternates = listOf(
                                    KeyAlternate(label = "↵", action = KeyCommand(KeyCommandTypes.ENTER)),
                                    KeyAlternate(label = "悬浮", action = KeyCommand(KeyCommandTypes.FLOATING)),
                                ),
                            ),
                            rect = rect,
                            sticky = true,
                            role = KeyVisualRole.KEY,
                        ),
                    )
                }
            }
        } else if (emojiSearchQuery != null) {
            val stripMetrics = KeytaoPageLayout.computeSearchStripAndRows(
                barHeight = dp(config.candidateBarHeightDp),
                keyboardBottom = bottom,
                rowCount = rowCount,
                verticalGap = verticalGapFloor,
                density = density,
            )
            searchStripLayout = stripMetrics
            resolvedBarInset = stripMetrics.barInset
            keyboardScrollY = 0f
            keyboardScrollContentHeight = availableHeight
            keyboardScrollViewportHeight = availableHeight
            keyboardScrollViewportTop = top
            keyboardScrollViewportBottom = bottom
            appendRows(rows, 0, stripMetrics.letterStartY, stripMetrics.letterRowHeight, stripMetrics.letterRowGap, sticky = false)
        } else {
            val metrics = KeytaoRowLayout.computeRowStack(
                availableHeight = availableHeight,
                rowCount = rowCount,
                barHeight = dp(config.candidateBarHeightDp),
                verticalGap = verticalGapFloor,
                minKeyHeight = dp(KeytaoRowLayout.MIN_KEY_HEIGHT_DP),
                minShrunkGap = dp(KeytaoRowLayout.MIN_SHRUNK_GAP_DP),
                minBarInset = dp(KeytaoRowLayout.MIN_BAR_INSET_DP),
                minBarControlHeight = dp(KeytaoRowLayout.MIN_BAR_CONTROL_HEIGHT_DP),
                keyInsetY = dp(theme.keyInsetYDp),
            )
            resolvedBarInset = metrics.barInset
            val startY = top + metrics.startOffset
            keyboardScrollY = 0f
            keyboardScrollContentHeight = availableHeight
            keyboardScrollViewportHeight = availableHeight
            keyboardScrollViewportTop = top
            keyboardScrollViewportBottom = bottom
            appendRows(rows, 0, startY, metrics.rowHeight, metrics.rowGap, sticky = false)
        }

        keyboardLayoutCache = KeyboardLayoutCache(
            signature = signature,
            rows = rows,
            keys = nextRects,
            hitBoxes = nextRects.map { it.hitBox },
            categorizedSymbols = categorizedSymbols,
            barInset = resolvedBarInset,
            pageVerticalMetrics = pageVerticalMetrics,
            pageBodyLayout = pageBodyLayout,
            pageTabsViewport = pageTabsViewport,
            pageTabsContentWidth = pageTabsContentWidth,
            pageSegmentTrackRect = pageSegmentTrackRect,
            searchStripLayout = searchStripLayout,
        )
        return nextRects
    }

    private fun keyboardLayoutSignature(): String {
        return buildString {
            append(width)
            append('x')
            append(height)
            append('|')
            append(keyboardLayer)
            append('|')
            append(handwritingFullScreenMode).append(':')
            append(candidatePanelExpanded).append(':')
            append(functionPanelActive).append(':')
            append(isEnglishMode).append(':')
            append(emojiSearchQuery != null).append(':')
            append(unifiedSearchEnglishMode).append(':')
            append(emojiHistoryLearningAllowed).append(':')
            append(visibleRecentEmojis.size).append(',').append(visibleRecentSymbols.size).append(':')
            append(currentPageTabScrollX().roundToInt()).append(':')
            append(resources.displayMetrics.density).append(':')
            append(resources.displayMetrics.scaledDensity).append('|')
            append(config.keyboardId)
            append('#')
            append(config.keyboardVariant.orEmpty())
            append('|')
            append(config.keyboardHeightDp)
            append(':')
            append(config.keyboardHeightScale)
            append(':')
            append(config.candidateBarHeightDp)
            append(':')
            append(bottomInsetDp)
            append(':')
            append(config.horizontalGapDp)
            append(':')
            append(config.verticalGapDp)
            append(':')
            append(config.outerInsetDp)
            append(':')
            append(config.maxKeyHeightDp)
            append(':')
            append(config.swipeThresholdDp)
            append('|')
            append(panelGapDp)
            append(':')
            append(fontSizeSp)
            append(':')
            append(labelSizeSp)
            append(':')
            append(commentSizeSp)
            append('|')
            append(keyboardVisualScrollY().roundToInt())
        }
    }

    private fun invalidateKeyboardLayoutCache() {
        keyboardLayoutCache = null
        interactiveRectsDirty = true
        rebuildInteractiveRects()
    }

    private fun actionForMode(key: KeySpec): KeyCommand =
        resolveTapCommand(key, isEnglishMode, keyboardLayer.isSymbolLayer())

    private fun stackViewport(index: Int, key: KeyRect) = KeyStackViewport(
        key.spec.stack.size, key.rect.height(), min(keyboardVerticalGap(), dp(6f)).coerceAtLeast(0f),
        key.spec.stackItemHeightDp?.let { dp(it) }, dp(24f), stackOffsets[index] ?: 0f,
    )

    private fun actionForMode(item: KeyStackItem): KeyCommand =
        resolveStackItemCommand(item, isEnglishMode, keyboardLayer.isSymbolLayer())

    private fun labelForMode(key: KeySpec): String = labelForKeyMode(key, isEnglishMode)

    private fun stackLabelForMode(item: KeyStackItem): String {
        return if (isEnglishMode) {
            item.asciiLabel ?: item.label
        } else {
            item.label
        }
    }

    private fun valueForMode(key: KeySpec): String {
        return if (isEnglishMode) {
            key.asciiValue ?: key.value
        } else {
            key.value
        }
    }

    private fun valueForMode(item: KeyStackItem): String {
        val value = item.value ?: item.label
        return if (isEnglishMode) {
            item.asciiValue ?: value
        } else {
            value
        }
    }

    private fun KeyCommand.isTextInputCommand(): Boolean {
        return type == KeyCommandTypes.INPUT || type == KeyCommandTypes.RIME_INPUT || type == KeyCommandTypes.DIRECT_INPUT
    }

    private fun KeyStackItem.isTextInputItem(): Boolean {
        val actionType = action?.type
        return actionType == null ||
            actionType == KeyCommandTypes.INPUT ||
            actionType == KeyCommandTypes.RIME_INPUT ||
            actionType == KeyCommandTypes.DIRECT_INPUT
    }

    private fun toolbarActions(): List<ToolbarAction> {
        val base = baseToolbarActions()
        if (keyboardLayer != "symbols" && config.toolbarButtons.isNotEmpty()) {
            return buildCustomToolbarActions(base)
        }
        val byId = base.groupBy(ToolbarAction::id)
        val orderedIds = config.visibleToolbarActionIds(
            (configuredToolbarActionOrder + base.mapNotNull(ToolbarAction::id)).distinct(),
        )
        return orderedIds.flatMap { byId[it].orEmpty() }
    }

    private fun buildCustomToolbarActions(base: List<ToolbarAction>): List<ToolbarAction> {
        val byId = base.groupBy(ToolbarAction::id)
        return buildList {
            for (spec in config.toolbarButtons) {
                if (!spec.enabled) continue
                if (spec.id == "clipboard" && !config.clipboardHistoryEnabled && spec.action == null) continue
                val customAction = spec.action
                if (customAction == null) {
                    val builtIns = byId[spec.id]
                    if (!builtIns.isNullOrEmpty()) {
                        for (item in builtIns) {
                            add(
                                item.copy(
                                    label = if (builtIns.size == 1 && spec.label.isNotBlank()) spec.label else item.label,
                                    longPressCommand = spec.longPress ?: item.longPressCommand,
                                    icon = parseToolbarIcon(spec.icon) ?: item.icon,
                                ),
                            )
                        }
                    } else if (spec.id == "phrases") {
                        add(
                            ToolbarAction(
                                label = spec.label.ifBlank { "短语" },
                                command = KeyCommand.panel("phrases"),
                                selected = navigation.panel == KeyboardPanel.PHRASES,
                                icon = parseToolbarIcon(spec.icon),
                                longPressCommand = spec.longPress,
                                id = spec.id,
                            ),
                        )
                    }
                    continue
                }
                val customIcon = parseToolbarIcon(spec.icon)
                    ?: when {
                        spec.label.isBlank() && customAction.type == KeyCommandTypes.MODE -> when (customAction.value) {
                            "chinese" -> ToolbarIcon.CHINESE
                            "ascii", "english" -> ToolbarIcon.ENGLISH
                            else -> if (isEnglishMode) ToolbarIcon.ENGLISH else ToolbarIcon.CHINESE
                        }
                        customAction.type == KeyCommandTypes.EDIT -> toolbarIconFromEdit(
                            KeytaoEditIcons.toolbarIconForEditCommand(customAction, spec.label),
                        )
                        else -> null
                    }
                val isModeToggle = customAction.type == KeyCommandTypes.MODE && customAction.value !in setOf("chinese", "ascii")
                add(
                    ToolbarAction(
                        label = spec.label.ifBlank { defaultLabelForToolbarCommand(customAction) },
                        command = customAction,
                        selected = isToolbarCommandSelected(customAction),
                        icon = customIcon,
                        longPressCommand = spec.longPress,
                        id = spec.id,
                        accessibilityLabel = if (isModeToggle && spec.label.isBlank()) {
                            languageModeAccessibilityLabel(isEnglishMode)
                        } else {
                            null
                        },
                        accessibilityHint = if (isModeToggle) languageModeAccessibilityHint(isEnglishMode) else null,
                    ),
                )
            }
        }
    }

    private fun isToolbarCommandSelected(command: KeyCommand): Boolean {
        return when (command.type) {
            KeyCommandTypes.PANEL -> {
                val activePanel = navigation.panel?.name?.lowercase(Locale.ROOT)
                command.value != null && command.value == activePanel
            }
            KeyCommandTypes.KEYBOARD_MODE -> {
                val target = config.normalizedLayer(navigation.resolveLayer(command.value))
                target == keyboardLayer || (command.value == "emoji:last" && keyboardLayer.isEmojiLayer())
            }
            KeyCommandTypes.MODE -> when (command.value) {
                "chinese" -> !isEnglishMode
                "ascii" -> isEnglishMode
                else -> false
            }
            KeyCommandTypes.ONE_HANDED -> keyboardLayoutMode == KeyboardLayoutMode.ONE_HANDED
            KeyCommandTypes.FLOATING -> keyboardLayoutMode == KeyboardLayoutMode.FLOATING
            else -> false
        }
    }

    private fun toolbarIconFromEdit(icon: KeytaoToolbarEditIcon?): ToolbarIcon? = when (icon) {
        KeytaoToolbarEditIcon.SELECT_ALL -> ToolbarIcon.SELECT_ALL
        KeytaoToolbarEditIcon.COPY -> ToolbarIcon.COPY
        KeytaoToolbarEditIcon.CUT -> ToolbarIcon.CUT
        KeytaoToolbarEditIcon.PASTE -> ToolbarIcon.PASTE
        KeytaoToolbarEditIcon.UNDO -> ToolbarIcon.UNDO
        KeytaoToolbarEditIcon.REDO -> ToolbarIcon.REDO
        null -> null
    }

    private fun parseToolbarIcon(name: String?): ToolbarIcon? {
        return when (name?.trim()?.lowercase(Locale.ROOT)) {
            "ai" -> ToolbarIcon.AI
            "function", "rime" -> ToolbarIcon.FUNCTION
            "selection", "editor" -> ToolbarIcon.SELECTION
            "clipboard" -> ToolbarIcon.CLIPBOARD
            "emoji" -> ToolbarIcon.EMOJI
            "globe", "language" -> ToolbarIcon.GLOBE
            "onehanded", "one_handed" -> ToolbarIcon.ONE_HANDED
            "floating", "layout" -> ToolbarIcon.FLOATING
            "back" -> ToolbarIcon.BACK
            "forward" -> ToolbarIcon.FORWARD
            "edit" -> ToolbarIcon.EDIT
            "settings" -> ToolbarIcon.SETTINGS
            "selectall", "select_all", "select-all" -> ToolbarIcon.SELECT_ALL
            "copy" -> ToolbarIcon.COPY
            "cut", "scissors" -> ToolbarIcon.CUT
            "paste", "clipboard-text", "clipboard_text" -> ToolbarIcon.PASTE
            "undo", "arrow-back-up", "arrow_back_up" -> ToolbarIcon.UNDO
            "redo", "arrow-forward-up", "arrow_forward_up" -> ToolbarIcon.REDO
            else -> null
        }
    }

    private fun defaultLabelForToolbarCommand(command: KeyCommand): String {
        return when (command.type) {
            KeyCommandTypes.EDIT -> when (command.value) {
                "undo" -> "撤销"
                "redo" -> "重做"
                "forwardDelete" -> "向后删"
                "paste" -> "粘贴"
                "copy" -> "复制"
                "cut" -> "剪切"
                "selectAll" -> "全选"
                "lineStart", "home" -> "行首"
                "lineEnd", "end" -> "行尾"
                "cursorLeft", "left" -> "左移"
                "cursorRight", "right" -> "右移"
                else -> command.value ?: "编辑"
            }
            KeyCommandTypes.PANEL -> when (command.value) {
                "rime" -> "Rime"
                "clipboard" -> "剪贴板"
                "phrases" -> "短语"
                "settings" -> "设置"
                else -> command.value ?: "面板"
            }
            KeyCommandTypes.KEYBOARD_MODE -> when (command.value) {
                "editor" -> "选择"
                "emoji:last", "emoji" -> "Emoji"
                "numbers" -> "123"
                "symbols", "symbols:last" -> "符号"
                "letters" -> "ABC"
                else -> command.value ?: "键盘"
            }
            KeyCommandTypes.MODE -> languageModeLabel(isEnglishMode)
            KeyCommandTypes.ONE_HANDED -> "单手"
            KeyCommandTypes.FLOATING -> "悬浮"
            KeyCommandTypes.DISMISS_KEYBOARD -> "收起"
            KeyCommandTypes.INPUT, KeyCommandTypes.DIRECT_INPUT, KeyCommandTypes.RIME_INPUT ->
                command.value?.take(4) ?: "输入"
            else -> command.value ?: command.type
        }
    }

    private fun baseToolbarActions(): List<ToolbarAction> {
        val function = ToolbarAction("Rime", KeyCommand.panel("rime"),
            selected = navigation.panel == KeyboardPanel.RIME, icon = ToolbarIcon.FUNCTION, id = "rime")
        val languageToggle = languageToggleAction()
        val oneHanded = ToolbarAction(
            if (keyboardLayoutMode == KeyboardLayoutMode.ONE_HANDED) "退出单手" else "单手",
            KeyCommand(KeyCommandTypes.ONE_HANDED),
            selected = keyboardLayoutMode == KeyboardLayoutMode.ONE_HANDED,
            icon = ToolbarIcon.ONE_HANDED,
            id = "layout",
        )
        val floating = ToolbarAction(
            if (keyboardLayoutMode == KeyboardLayoutMode.FLOATING) "退出悬浮" else "悬浮",
            KeyCommand(KeyCommandTypes.FLOATING),
            selected = keyboardLayoutMode == KeyboardLayoutMode.FLOATING,
            icon = ToolbarIcon.FLOATING,
            id = "layout",
        )
        val layoutActions = buildList {
            if (!candidateStripOnly) {
                if (oneHandedAvailable) add(oneHanded)
                add(floating)
            }
        }
        return if (keyboardLayer == "symbols") {
            buildList {
                addAll(listOf(
                function,
                ToolbarAction("中文", KeyCommand(KeyCommandTypes.MODE, "chinese"), selected = !isEnglishMode, icon = ToolbarIcon.CHINESE, id = "chinese"),
                ToolbarAction("英文", KeyCommand(KeyCommandTypes.MODE, "ascii"), selected = isEnglishMode, icon = ToolbarIcon.ENGLISH, id = "english"),
                ToolbarAction("123", KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "numbers"), id = "numbers"),
                ToolbarAction("ABC", KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "letters"), id = "letters"),
                ))
                addAll(layoutActions)
            }
        } else {
            buildList {
                addAll(listOf(
                function,
                languageToggle,
                ToolbarAction("AI", KeyCommand.panel("ai"), icon = ToolbarIcon.AI, id = "ai"),
                ToolbarAction("选择", KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "editor"),
                    selected = keyboardLayer == "editor", icon = ToolbarIcon.SELECTION, id = "editor"),
                ToolbarAction(
                    "剪贴板",
                    KeyCommand.panel("clipboard"),
                    selected = navigation.panel == KeyboardPanel.CLIPBOARD,
                    icon = ToolbarIcon.CLIPBOARD,
                    longPressCommand = KeyCommand.panel("clearClipboardHistoryNow"),
                    id = "clipboard",
                ),
                ToolbarAction(
                    "Emoji",
                    KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "emoji:last"),
                    selected = keyboardLayer.isEmojiLayer(),
                    icon = ToolbarIcon.EMOJI,
                    id = "emoji",
                ),
                ))
                addAll(layoutActions)
            }
        }
    }

    private fun drawFloatingInteractionHints(canvas: Canvas) {
        if (keyboardLayoutMode != KeyboardLayoutMode.FLOATING) return
        val color = theme.toolbar.themeColor("foreground").toArgb()
        paint.style = Paint.Style.FILL
        paint.color = color
        val handleWidth = min(dp(30f), width * 0.12f)
        val handleHeight = max(dp(2f), dp(theme.candidateBorderWidthDp))
        val handleBottom = height - dp(2f)
        canvas.drawRoundRect(
            RectF(
                width / 2f - handleWidth / 2f,
                handleBottom - handleHeight,
                width / 2f + handleWidth / 2f,
                handleBottom,
            ),
            handleHeight / 2f,
            handleHeight / 2f,
            paint,
        )

    }

    private fun languageToggleAction(): ToolbarAction {
        return ToolbarAction(
            label = languageModeAccessibilityLabel(isEnglishMode),
            command = KeyCommand(KeyCommandTypes.MODE),
            icon = if (isEnglishMode) ToolbarIcon.ENGLISH else ToolbarIcon.CHINESE,
            longPressCommand = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "symbols:last"),
            id = "language",
            accessibilityLabel = languageModeAccessibilityLabel(isEnglishMode),
            accessibilityHint = languageModeAccessibilityHint(isEnglishMode),
        )
    }

    private fun functionPanelTitle(): String {
        return when (functionPanelMode) {
            FunctionPanelMode.RIME -> "选项"
            FunctionPanelMode.CLIPBOARD -> "剪贴板"
            FunctionPanelMode.SETTINGS -> if (settingsColorPickerOpen) "自定义颜色" else "键盘设置"
            FunctionPanelMode.PHRASES -> "短语"
        }
    }

    private fun isInCandidateBar(y: Float): Boolean {
        return y >= 0f && y < dp(config.candidateBarHeightDp)
    }

    private fun isInExpandedCandidatePanel(y: Float): Boolean {
        val top = dp(config.candidateBarHeightDp)
        return candidatePanelExpanded && y >= top && y < keyboardBottom()
    }

    private fun usesFullHeightSymbolKeyboard(): Boolean {
        return keyboardLayer.isSymbolLayer() &&
            !candidatePanelExpanded &&
            !functionPanelActive &&
            emojiSearchQuery == null &&
            KeytaoPageLayout.isTabbedPageRows(config.rowsForLayer(keyboardLayer, isEnglishMode))
    }

    private fun String.isSymbolLayer(): Boolean = KeytaoPageLayout.isSymbolFamilyLayer(this)

    private fun String.isEmojiLayer(): Boolean = KeytaoPageLayout.isEmojiLayer(this)

    private fun rememberRecentEmoji(command: KeyCommand) {
        if (!emojiHistoryLearningAllowed || !command.isTextInputCommand()) return
        val value = command.value?.takeIf(String::isNotBlank) ?: return
        when {
            keyboardLayer.isEmojiLayer() -> storeRecentEmoji(value)
            keyboardLayer.isSymbolLayer() -> storeRecentSymbol(value)
        }
    }

    private fun storeRecentEmoji(emoji: String) {
        val updated = KeytaoRecentEntriesPolicy.record(recentEmojis, emoji, emojiHistoryLearningAllowed, maxRecentEmojiCount)
        if (updated == recentEmojis) return
        recentEmojis = updated
        emojiPreferences.edit()
            .putString(recentEmojiPreferenceKey, JSONArray(recentEmojis).toString())
            .apply()
    }

    private fun storeRecentSymbol(symbol: String) {
        val updated = KeytaoRecentEntriesPolicy.record(recentSymbols, symbol, emojiHistoryLearningAllowed, maxRecentEmojiCount)
        if (updated == recentSymbols) return
        recentSymbols = updated
        emojiPreferences.edit()
            .putString(recentSymbolPreferenceKey, JSONArray(recentSymbols).toString())
            .apply()
    }

    private fun loadRecentEntries(preferenceKey: String): List<String> {
        val stored = emojiPreferences.getString(preferenceKey, null) ?: return emptyList()
        return runCatching {
            val array = JSONArray(stored)
            buildList {
                for (index in 0 until array.length()) {
                    array.optString(index).takeIf(String::isNotBlank)?.let(::add)
                }
            }.distinct().take(maxRecentEmojiCount)
        }.getOrDefault(emptyList())
    }

    private fun activateSearchStripItem(item: SearchStripItem) {
        if (item.isEmoji) {
            storeRecentEmoji(item.text)
            visibleRecentEmojis = KeytaoRecentEntriesPolicy.visible(recentEmojis, emojiHistoryLearningAllowed, maxRecentEmojiCount)
        } else {
            storeRecentSymbol(item.text)
            visibleRecentSymbols = KeytaoRecentEntriesPolicy.visible(recentSymbols, emojiHistoryLearningAllowed, maxRecentEmojiCount)
        }
        performConfiguredSelectionFeedback()
        listener?.onEmojiSearchResult(item.text)
        refreshUnifiedSearchResults()
        rebuildInteractiveRects()
        invalidate()
    }

    private fun usesCategorizedSymbolKeyboard(): Boolean {
        return usesFullHeightSymbolKeyboard() && keyboardLayoutCache?.categorizedSymbols == true
    }

    private fun expandedCandidatePanelHeight(): Float {
        return if (candidatePanelExpanded &&
            (functionPanelActive ||
                state.candidatePanel.candidates.isNotEmpty() ||
                handwritingCandidates.isNotEmpty() ||
                expandedCandidatesLoading)
        ) {
            (keyboardBottom() - dp(config.candidateBarHeightDp)).coerceAtLeast(0f)
        } else {
            0f
        }
    }

    private fun keyboardTop(): Float {
        if (usesFullHeightSymbolKeyboard()) return 0f
        return dp(config.candidateBarHeightDp)
    }

    private fun keyboardBottom(): Float {
        return height.toFloat() - bottomReservedInset()
    }

    private fun bottomReservedInset(): Float {
        return computeKeyboardBottomReservedInsetPx(
            requestedPx = min(dp(bottomInsetDp), dp(64f)),
            viewHeightPx = height.toFloat(),
            keyboardTopPx = keyboardTop(),
            showCandidateStrip = showCandidateStrip,
            handwritingFullScreenSingleRow = handwritingFullScreenMode && !candidatePanelExpanded,
            density = resources.displayMetrics.density,
        )
    }

    private fun toggleCandidatePanel() {
        if (candidatePanelExpanded) {
            closeCandidatePanel()
        } else {
            openCandidatePanel()
        }
    }

    private fun openCandidatePanel() {
        if (state.candidatePanel.candidates.isEmpty() && handwritingCandidates.isEmpty()) return
        if (handwritingFullScreenMode &&
            listener?.onBeforeHandwritingExpandCandidates { openCandidatePanel() } == true
        ) {
            return
        }
        if (state.candidatePanel.candidates.isEmpty() && handwritingCandidates.isEmpty()) return
        val started = System.nanoTime()
        navigate(expanded = true, panel = null)
        clipboardClearConfirmationPending = false
        expandedCandidates = emptyList()
        pressedToolbar = null
        toolbarTouchActive = false
        resetExpandedCandidateScroll()
        rebuildInteractiveRects()
        requestExpandedCandidatesAsync()
        startContentTransition()
        KeytaoRuntimeLog.event("ui", "panel_open", KeytaoRuntimeLog.elapsedMs(started)) {
            put("panel", "candidates")
        }
    }

    private fun closeCandidatePanel() {
        if (!candidatePanelExpanded && expandedCandidates.isEmpty() && !functionPanelActive) return
        val started = System.nanoTime()
        navigate(expanded = false, panel = null)
        rimeOptionsState = KeytaoRimeOptionsState.EMPTY
        rimeOptionsLoading = false
        schemeOperationProgress = null
        rimeSchemaSelection = null
        ViewCompat.setStateDescription(this, visibleDeploymentHint)
        clipboardClearConfirmationPending = false
        clipboardOrigin = null
        clearRecentClipboardSuggestion()
        expandedCandidates = emptyList()
        cancelExpandedCandidateRequest()
        clipboardItemsLoading = false
        clipboardItems = emptyList()
        settingsColorPickerOpen = false
        colorPickerEntryAccent = null
        cancelPendingAccentPreview()
        resetExpandedCandidateTouch()
        resetExpandedCandidateScroll()
        invalidateKeyboardLayoutCache()
        invalidateExpandedCandidateItemsCache()
        startContentTransition()
        KeytaoRuntimeLog.event("ui", "panel_close", KeytaoRuntimeLog.elapsedMs(started))
    }

    private fun openFunctionPanel(mode: FunctionPanelMode) {
        val started = System.nanoTime()
        if (mode == FunctionPanelMode.CLIPBOARD && navigation.panel != KeyboardPanel.CLIPBOARD) {
            clipboardOrigin = KeyboardNavigationState().also { it.restoreFrom(navigation) }
        }
        if (mode != FunctionPanelMode.CLIPBOARD || functionPanelMode != mode) {
            clipboardClearConfirmationPending = false
        }
        navigate(expanded = true, panel = mode)
        settingsColorPickerOpen = false
        colorPickerEntryAccent = null
        cancelPendingAccentPreview()
        expandedCandidates = emptyList()
        cancelExpandedCandidateRequest()
        clipboardItemsLoading = mode == FunctionPanelMode.CLIPBOARD
        rimeOptionsLoading = mode == FunctionPanelMode.RIME
        schemeOperationProgress = null
        rimeSchemaSelection = null
        if (rimeOptionsLoading) {
            rimeOptionsState = KeytaoRimeOptionsState.EMPTY
        }
        pressedToolbar = null
        toolbarTouchActive = false
        resetExpandedCandidateScroll()
        rebuildInteractiveRects()
        if (mode == FunctionPanelMode.CLIPBOARD) {
            requestClipboardItemsAsync()
        }
        startContentTransition()
        val panel = mode.name.lowercase(java.util.Locale.ROOT)
        KeytaoRuntimeLog.event("ui", "panel_open", KeytaoRuntimeLog.elapsedMs(started)) {
            put("panel", panel)
        }
    }

    private fun handleToolbarCommand(command: KeyCommand) {
        if (shouldCommitHandwritingBeforeCommand(command) &&
            listener?.onBeforeHandwritingKeyAction { executeToolbarCommandNow(command) } == true
        ) {
            return
        }
        executeToolbarCommandNow(command)
    }

    private fun executeToolbarCommandNow(command: KeyCommand) {
        if (command.type == KeyCommandTypes.KEYBOARD_MODE) {
            val target = config.normalizedLayer(navigation.resolveLayer(command.value))
            val active = target == keyboardLayer || command.value == "emoji:last" && keyboardLayer.isEmojiLayer()
            performConfiguredSelectionFeedback()
            setKeyboardLayer(if (active) "back" else command.value)
            return
        }
        if (command.type == KeyCommandTypes.PANEL &&
            command.value == navigation.panel?.name?.lowercase(Locale.ROOT)) {
            closeCandidatePanel()
            performConfiguredSelectionFeedback()
            return
        }
        if (handlePanelCommand(command)) {
            return
        }
        if (command.type == KeyCommandTypes.EDIT && command.value == "pasteText") {
            clearRecentClipboardSuggestion()
        } else {
            clearRecentClipboardSuggestionForCommand(command)
        }
        performConfiguredSelectionFeedback()
        listener?.onKeyCommand(command)
        clearOneShotShiftAfter(command)
        if (command.type == KeyCommandTypes.EDIT && command.value in setOf("paste", "pasteText") &&
            navigation.panel == KeyboardPanel.CLIPBOARD) {
            returnAfterClipboardPaste()
        }
    }

    private fun handlePanelCommand(command: KeyCommand): Boolean {
        if (command.type == KeyCommandTypes.PANEL &&
            (command.value?.startsWith("emojiSearch") == true || command.value == "symbolSearch")
        ) {
            when (command.value) {
                "emojiSearch", "symbolSearch" -> listener?.onEmojiSearchRequested(true)
                "emojiSearchCancel" -> listener?.onEmojiSearchRequested(false)
            }
            return true
        }
        if (emojiSearchQuery != null && command.type == KeyCommandTypes.PANEL) return true
        if (command.type == KeyCommandTypes.SETTING) {
            val key = command.value ?: return true
            val value = command.fallbackValue.orEmpty()
            when (key) {
                "accentColor" -> previewAccent(value)
                "colorScheme", "reset" -> Unit
                else -> listener?.onSettingPreview(key, value)
            }
            listener?.onSettingChanged(key, value)
            performConfiguredSelectionFeedback()
            invalidateExpandedCandidateItemsCache()
            rebuildInteractiveRects()
            invalidate()
            return true
        }
        if (command.type == KeyCommandTypes.PANEL) {
            if (command.value?.startsWith("pasteSuggestion:") == true) {
                val id = command.value.removePrefix("pasteSuggestion:")
                val chip = recentClipboardSuggestions.firstOrNull { it.id == id }
                if (chip != null && !chip.text.isNullOrEmpty()) {
                    listener?.onConsumeClipboardSuggestion(chip.key, chip.timestamp)
                    removeClipboardSuggestionChip(chip)
                    listener?.onKeyCommand(KeyCommand.edit("pasteSuggestionText", chip.text))
                    performConfiguredSelectionFeedback()
                }
                return true
            }
            if (command.value?.startsWith("pasteSuggestionMedia:") == true) {
                val id = command.value.removePrefix("pasteSuggestionMedia:")
                val chip = recentClipboardSuggestions.firstOrNull { it.id == id }
                if (chip != null) {
                    listener?.onConsumeClipboardSuggestion(chip.key, chip.timestamp)
                    removeClipboardSuggestionChip(chip)
                    listener?.onCommitClipboardMedia(chip.key)
                    performConfiguredSelectionFeedback()
                }
                return true
            }
            if (command.value?.startsWith("pasteMedia:") == true) {
                listener?.onCommitClipboardMedia(command.value.removePrefix("pasteMedia:"))
                performConfiguredSelectionFeedback()
                returnAfterClipboardPaste()
                return true
            }
            when (command.value) {
                "close" -> closeCandidatePanel()
                "dismissClipboard" -> clearRecentClipboardSuggestion(consume = true)
                "rime" -> {
                    openFunctionPanel(FunctionPanelMode.RIME)
                    listener?.onKeyCommand(KeyCommand(KeyCommandTypes.RIME_MENU))
                }
                "ai" -> listener?.onKeyCommand(command)
                "clipboard" -> openFunctionPanel(FunctionPanelMode.CLIPBOARD)
                "phrases" -> openFunctionPanel(FunctionPanelMode.PHRASES)
                "settings" -> openFunctionPanel(FunctionPanelMode.SETTINGS)
                "clearClipboardHistory" -> handleClearClipboardHistory()
                "clearClipboardHistoryNow" -> {
                    openFunctionPanel(FunctionPanelMode.CLIPBOARD)
                    clipboardClearConfirmationPending = true
                    rebuildInteractiveRects()
                }
                // The hue strip / SV square are drag surfaces; a plain activation does nothing.
                "colorPickerDrag" -> Unit
                "colorPickerConfirm" -> {
                    val hex = colorPickerHex()
                    flushAccentPreview(force = true)
                    listener?.onSettingChanged("accentColor", hex)
                    closeColorPicker()
                }
                "colorPickerCancel" -> {
                    restoreColorPickerAccent()
                    closeColorPicker()
                }
                else -> setKeyboardLayer("letters")
            }
            performConfiguredSelectionFeedback()
            invalidate()
            return true
        }
        return false
    }

    private fun activateExpandedCandidate(candidate: CandidateRect) {
        val command = candidate.command
        if (command != null) {
            if (!handlePanelCommand(command)) {
                performConfiguredSelectionFeedback()
                dispatchKeyCommand(command)
            }
            if (candidate.clipboardKey != null) {
                returnAfterClipboardPaste()
            } else if (functionPanelMode == FunctionPanelMode.PHRASES) {
                closeCandidatePanel()
            }
            return
        }
        closeCandidatePanel()
        performConfiguredSelectionFeedback()
        if (handwritingCandidates.isNotEmpty()) {
            listener?.onHandwritingCandidateSelected(candidate.index)
            return
        }
        listener?.onCandidate(candidate.index, candidate.global)
    }

    private fun returnAfterClipboardPaste() {
        if (!config.clipboardReturnAfterPaste || navigation.panel != KeyboardPanel.CLIPBOARD) return
        val origin = clipboardOrigin
        closeCandidatePanel()
        if (origin != null) {
            navigate(layer = origin.layer, expanded = false, panel = null, restore = origin)
            if (origin.panel == KeyboardPanel.EXPANDED_CANDIDATES) requestExpandedCandidatesAsync()
            if (origin.panel == KeyboardPanel.RIME) listener?.onKeyCommand(KeyCommand(KeyCommandTypes.RIME_MENU))
            invalidateKeyboardLayoutCache()
            invalidateExpandedCandidateItemsCache()
            rebuildInteractiveRects()
            invalidate()
        }
    }

    private fun requestExpandedCandidatesAsync() {
        pendingExpandedCandidateLoad?.let(longPressHandler::removeCallbacks)
        pendingExpandedCandidateLoad = null

        if (!canRequestExpandedCandidates()) {
            expandedCandidatesLoading = false
            return
        }

        val callback = listener ?: run {
            expandedCandidatesLoading = false
            return
        }
        val token = ++expandRequestToken
        expandedCandidatesLoading = true
        val request = Runnable {
            pendingExpandedCandidateLoad = null
            if (token != expandRequestToken || !canRequestExpandedCandidates()) {
                expandedCandidatesLoading = false
                invalidate()
                return@Runnable
            }
            val source = callback.candidateWordTarget(panelCandidateGlobalIndex(0))
            callback.onRequestExpandCandidates { candidates ->
                if (token != expandRequestToken || !canRequestExpandedCandidates()) return@onRequestExpandCandidates
                expandedCandidates = candidates
                expandedCandidateSource = source
                expandedCandidatesLoading = false
                coerceExpandedCandidateScroll()
                rebuildInteractiveRects()
                invalidate()
            }
        }
        pendingExpandedCandidateLoad = request
        longPressHandler.postDelayed(request, expandedCandidateLoadDelayMs)
        invalidate()
    }

    private fun canRequestExpandedCandidates(): Boolean {
        if (!candidatePanelExpanded || handwritingCandidates.isNotEmpty() || state.candidatePanel.candidates.isEmpty()) return false
        return !functionPanelActive
    }

    private fun cancelExpandedCandidateRequest() {
        pendingExpandedCandidateLoad?.let(longPressHandler::removeCallbacks)
        pendingExpandedCandidateLoad = null
        expandRequestToken++
        expandedCandidatesLoading = false
    }

    private fun requestClipboardItemsAsync() {
        val callback = listener ?: run {
            clipboardItemsLoading = false
            return
        }
        val token = ++expandRequestToken
        clipboardItemsLoading = true
        callback.onRequestClipboardHistory { items ->
            if (token != expandRequestToken || !candidatePanelExpanded || functionPanelMode != FunctionPanelMode.CLIPBOARD) {
                return@onRequestClipboardHistory
            }
            clipboardItems = items
            invalidateExpandedCandidateItemsCache()
            if (items.isEmpty()) {
                clipboardClearConfirmationPending = false
            }
            clipboardItemsLoading = false
            coerceExpandedCandidateScroll()
            rebuildInteractiveRects()
            invalidate()
        }
    }

    private fun panelCandidateGlobalIndex(localIndex: Int): Int {
        val pageSize = state.pageSize.takeIf { it > 0 }
            ?: state.candidatePanel.candidates.size.coerceAtLeast(1)
        return state.page * pageSize + localIndex
    }

    private fun selectedGlobalCandidateIndex(): Int {
        if (state.cloudFocused) return -1
        return panelCandidateGlobalIndex(state.highlightedCandidateIndex)
    }

    private fun resetCandidateTouch() {
        longPressHandler.removeCallbacks(candidateLongPressRunnable)
        pendingLongPressTarget = null
        candidateTouchActive = false
        candidateDragging = false
        pressedInlineCandidate = null
        candidateLongPressConsumed = false
    }

    private fun resetExpandedCandidateTouch() {
        expandedTouchActive = false
        expandedDragging = false
        pressedExpandedCandidate = null
        pressedClipboardDelete = null
        activeSettingItem = null
        activeSettingOriginalValue = null
        activeSettingValue = null
        activeSettingRect = null
    }

    private fun beginSettingControl(x: Float, y: Float) {
        if (!functionPanelActive || functionPanelMode != FunctionPanelMode.SETTINGS ||
            verticalScrollBrakeSurfaceAtDown == VerticalScrollSurface.EXPANDED_PANEL
        ) return
        val candidate = pressedExpandedCandidate ?: return
        val item = expandedCandidateItems().firstOrNull { it.index == candidate.index } ?: return
        if (item.style != PanelItemStyle.SLIDER &&
            item.style != PanelItemStyle.SWATCHES &&
            item.style != PanelItemStyle.COLOR_HUE &&
            item.style != PanelItemStyle.COLOR_SQUARE &&
            !isSettingsSegmentedItem(item)
        ) return
        activeSettingItem = item
        settingControlDragging = isColorPickerStyle(item.style)
        activeSettingRect = candidate.drawingRect
        activeSettingOriginalValue = when (item.style) {
            PanelItemStyle.SLIDER -> item.value?.let(::serializeSettingNumber)
            PanelItemStyle.SWATCHES -> (accentPreviewColor ?: theme.accentColor).toHex()
            PanelItemStyle.OPTION -> theme.uiColorScheme.takeIf { it in item.swatches } ?: "auto"
            else -> null
        }
        if (settingControlDragging) updateSettingControl(x, y)
        pressedExpandedCandidate = null
    }

    private fun updateSettingControl(x: Float, y: Float): Boolean {
        val item = activeSettingItem ?: return false
        val rect = activeSettingRect ?: return false
        val key = item.command?.value ?: return false
        if (item.style == PanelItemStyle.COLOR_HUE || item.style == PanelItemStyle.COLOR_SQUARE) {
            updateColorPickerDrag(item.style, rect, x, y)
            return true
        }
        val value = when (item.style) {
            PanelItemStyle.SLIDER -> {
                val minimum = item.minimumValue ?: return false
                val maximum = item.maximumValue ?: return false
                val step = item.step ?: 1f
                val trackLeft = rect.left
                val trackRight = rect.right
                val ratio = ((x - trackLeft) / (trackRight - trackLeft)).coerceIn(0f, 1f)
                val raw = minimum + (maximum - minimum) * ratio
                serializeSettingNumber((minimum + ((raw - minimum) / step).roundToInt() * step).coerceIn(minimum, maximum))
            }
            PanelItemStyle.SWATCHES -> {
                if (item.swatches.isEmpty()) return false
                val startX = settingsSwatchStartX(rect, item.swatches.size)
                val step = dp(SettingsPanelLayout.swatchDiameterDp + SettingsPanelLayout.swatchGapDp)
                val firstCenter = startX + dp(SettingsPanelLayout.swatchDiameterDp) / 2f
                val index = ((x - firstCenter) / step).roundToInt().coerceIn(0, item.swatches.lastIndex)
                item.swatches[index]
            }
            PanelItemStyle.OPTION -> {
                if (!isSettingsSegmentedItem(item) || item.swatches.isEmpty()) return false
                val segmentWidth = dp(SettingsPanelLayout.segmentWidthDp)
                val startX = rect.right - segmentWidth * item.swatches.size
                val index = ((x - startX) / segmentWidth).toInt().coerceIn(0, item.swatches.lastIndex)
                item.swatches[index]
            }
            else -> return false
        }
        if (value == activeSettingValue) return true
        activeSettingValue = value
        if (value == CUSTOM_SWATCH) return true
        if (key == "accentColor") {
            previewAccent(value)
        } else {
            listener?.onSettingPreview(key, value)
        }
        return true
    }

    private fun finishSettingControl(x: Float, y: Float, cancelled: Boolean): Boolean {
        val item = activeSettingItem ?: return false
        val key = item.command?.value ?: return false
        if (!cancelled) updateSettingControl(x, y)
        val pickerDrag = isColorPickerStyle(item.style)
        val original = activeSettingOriginalValue
        val value = if (cancelled) original.takeIf { activeSettingValue != null } else activeSettingValue
        activeSettingItem = null
        settingControlDragging = false
        activeSettingOriginalValue = null
        activeSettingValue = null
        activeSettingRect = null
        if (pickerDrag) {
            // A lifted or cancelled drag keeps what the user dragged to; only 取消 / 返回 roll back.
            flushAccentPreview(force = true)
        } else if (value == CUSTOM_SWATCH) {
            // `original` is the accent before this drag: previews from swatches slid over on the
            // way to 自定义 were never persisted and must not become the picker's entry colour.
            if (!cancelled) openColorPicker(original ?: theme.accentColor.toHex())
        } else if (value != null) {
            if (cancelled) {
                if (key == "accentColor") previewAccent(value) else listener?.onSettingPreview(key, value)
            } else {
                listener?.onSettingChanged(key, value)
                performConfiguredSelectionFeedback()
            }
        }
        invalidateExpandedCandidateItemsCache()
        rebuildInteractiveRects()
        invalidate()
        return true
    }

    private fun updateColorPickerDrag(style: PanelItemStyle, rect: RectF, x: Float, y: Float) {
        colorPickerHsv = if (style == PanelItemStyle.COLOR_HUE) {
            val ratio = ((x - rect.left) / rect.width().coerceAtLeast(1f)).coerceIn(0f, 1f)
            colorPickerHsv.copy(hue = ratio * 360f)
        } else {
            colorPickerHsv.copy(
                saturation = ((x - rect.left) / rect.width().coerceAtLeast(1f)).coerceIn(0f, 1f),
                value = 1f - ((y - rect.top) / rect.height().coerceAtLeast(1f)).coerceIn(0f, 1f),
            )
        }
        throttledAccentPreview(colorPickerHex())
        invalidate()
    }

    /** Coalesce swatch redraws while dragging; 确定 persists and resolves the theme in Rust. */
    private fun throttledAccentPreview(hex: String) {
        val now = SystemClock.uptimeMillis()
        val elapsed = now - accentPreviewLastAppliedMs
        longPressHandler.removeCallbacks(accentPreviewRunnable)
        if (elapsed >= KeytaoImeInteractionTuning.COLOR_PREVIEW_THROTTLE_MS) {
            accentPreviewPending = null
            accentPreviewLastAppliedMs = now
            previewAccent(hex)
            return
        }
        accentPreviewPending = hex
        longPressHandler.postDelayed(
            accentPreviewRunnable,
            KeytaoImeInteractionTuning.COLOR_PREVIEW_THROTTLE_MS - elapsed,
        )
    }

    private fun flushAccentPreview(force: Boolean = false) {
        longPressHandler.removeCallbacks(accentPreviewRunnable)
        val hex = accentPreviewPending ?: if (force) colorPickerHex() else return
        accentPreviewPending = null
        accentPreviewLastAppliedMs = SystemClock.uptimeMillis()
        previewAccent(hex)
    }

    private fun openColorPicker(entry: String) {
        cancelPendingAccentPreview()
        previewAccent(entry)
        colorPickerEntryAccent = entry
        colorPickerHsv = KeytaoColorMath.hexToHsv(entry) ?: KeytaoHsv(0f, 0f, 0f)
        settingsColorPickerOpen = true
        resetExpandedCandidateScroll()
        invalidateExpandedCandidateItemsCache()
        rebuildInteractiveRects()
        invalidate()
    }

    private fun closeColorPicker() {
        settingsColorPickerOpen = false
        colorPickerEntryAccent = null
        cancelPendingAccentPreview()
        resetExpandedCandidateScroll()
        invalidateExpandedCandidateItemsCache()
        rebuildInteractiveRects()
        invalidate()
    }

    private fun restoreColorPickerAccent() {
        cancelPendingAccentPreview()
        colorPickerEntryAccent?.let(::previewAccent)
    }

    /** Drops a trailing preview so a stale colour cannot land after the picker is gone. */
    private fun cancelPendingAccentPreview() {
        accentPreviewPending = null
        longPressHandler.removeCallbacks(accentPreviewRunnable)
    }

    private fun serializeSettingNumber(value: Float): String {
        return if (abs(value - value.roundToInt()) < 0.0001f) value.roundToInt().toString() else "%.1f".format(Locale.ROOT, value)
    }

    private fun deleteClipboardEntry(key: String, media: Boolean) {
        if (!functionPanelActive || functionPanelMode != FunctionPanelMode.CLIPBOARD) return
        clipboardClearConfirmationPending = false
        performConfiguredSelectionFeedback()
        listener?.onDeleteClipboardEntry(key, media)
        requestClipboardItemsAsync()
        invalidate()
    }

    private fun clipboardPinLabel(key: String, media: Boolean): String =
        if (listener?.onIsClipboardEntryPinned(key, media) == true) "取消置顶" else "置顶"

    private fun activateClipboardAction(action: ClipboardDeleteRect) {
        if (!action.pin) {
            deleteClipboardEntry(action.clipboardKey, action.media)
            return
        }
        clipboardClearConfirmationPending = false
        listener?.onToggleClipboardPin(action.clipboardKey, action.media)
        performConfiguredSelectionFeedback()
        requestClipboardItemsAsync()
        invalidate()
    }

    private fun handleClearClipboardHistory() {
        if (!functionPanelActive || functionPanelMode != FunctionPanelMode.CLIPBOARD || clipboardItems.isEmpty()) {
            clipboardClearConfirmationPending = false
            return
        }
        if (!clipboardClearConfirmationPending) {
            clipboardClearConfirmationPending = true
            rebuildInteractiveRects()
            return
        }
        clipboardClearConfirmationPending = false
        rebuildInteractiveRects()
        listener?.onClearClipboardHistory()
        requestClipboardItemsAsync()
    }

    private fun resetCandidateScroll() {
        candidateScrollX = 0f
        candidateContentWidth = width.toFloat()
        candidateViewportWidth = width.toFloat()
    }

    private fun resetExpandedCandidateScroll() {
        expandedPanelScroller.abortAnimation()
        expandedCandidateScrollY = 0f
        expandedCandidateOverscrollY = 0f
        expandedCandidateContentHeight = expandedCandidatePanelHeight()
    }

    private fun resetKeyboardScroll() {
        stackOffsets.clear()
        symbolKeyboardScroller.abortAnimation()
        keyboardScrollY = 0f
        keyboardOverscrollY = 0f
        keyboardDownY = 0f
        keyboardDownScrollY = 0f
        keyboardDragging = false
        keyboardScrollTouchActive = false
        keyboardScrollContentHeight = 0f
        keyboardScrollViewportHeight = 0f
        keyboardScrollViewportTop = keyboardTop()
        keyboardScrollViewportBottom = keyboardBottom()
        invalidateKeyboardLayoutCache()
    }

    private fun maxCandidateScroll(): Float {
        return max(0f, candidateContentWidth - candidateViewportWidth)
    }

    private fun maxToolbarScroll(): Float {
        return max(0f, toolbarContentWidth - toolbarViewportWidth)
    }

    private fun maxKeyboardScroll(): Float {
        return max(0f, keyboardScrollContentHeight - keyboardScrollViewportHeight)
    }

    private fun coerceCandidateScroll() {
        candidateScrollX = candidateScrollX.coerceIn(0f, maxCandidateScroll())
    }

    private fun coerceToolbarScroll() {
        toolbarScrollX = toolbarScrollX.coerceIn(0f, maxToolbarScroll())
    }

    private fun maxExpandedCandidateScroll(): Float {
        return max(0f, expandedCandidateContentHeight - expandedCandidatePanelHeight())
    }

    private fun coerceExpandedCandidateScroll() {
        expandedCandidateScrollY = expandedCandidateScrollY.coerceIn(0f, maxExpandedCandidateScroll())
    }

    private fun expandedCandidateVisualScrollY(): Float {
        return expandedCandidateScrollY + expandedCandidateOverscrollY
    }

    private fun keyboardVisualScrollY(): Float {
        return keyboardScrollY + keyboardOverscrollY
    }

    private fun setExpandedCandidateScroll(rawScrollY: Float, rubberBand: Boolean) {
        val maximum = maxExpandedCandidateScroll()
        val clamped = rawScrollY.coerceIn(0f, maximum)
        expandedCandidateScrollY = clamped
        expandedCandidateOverscrollY = (
            (rawScrollY - clamped) * if (rubberBand) scrollRubberBandFactor else 1f
        ).coerceIn(-dp(scrollOverscrollDistanceDp), dp(scrollOverscrollDistanceDp))
    }

    private fun setKeyboardScroll(rawScrollY: Float, rubberBand: Boolean) {
        val maximum = maxKeyboardScroll()
        val clamped = rawScrollY.coerceIn(0f, maximum)
        keyboardScrollY = clamped
        keyboardOverscrollY = (
            (rawScrollY - clamped) * if (rubberBand) scrollRubberBandFactor else 1f
        ).coerceIn(-dp(scrollOverscrollDistanceDp), dp(scrollOverscrollDistanceDp))
    }

    private fun trackVerticalVelocity(event: MotionEvent) {
        if (event.actionMasked == MotionEvent.ACTION_DOWN) {
            verticalScrollBrakeSurfaceAtDown = when {
                !expandedPanelScroller.isFinished -> VerticalScrollSurface.EXPANDED_PANEL
                !symbolKeyboardScroller.isFinished -> VerticalScrollSurface.SYMBOL_KEYBOARD
                else -> null
            }
            stopVerticalScrollAnimations()
            verticalVelocityTracker?.recycle()
            verticalVelocityTracker = VelocityTracker.obtain()
        }
        verticalVelocityTracker?.addMovement(event)
    }

    private fun showScrollIndicator(surface: VerticalScrollSurface) {
        scrollGesturePointerId = panelGesturePointerId ?: scrollGesturePointerId
        scrollIndicatorSurface = surface
        scrollIndicatorAlpha = 1f
        longPressHandler.removeCallbacks(hideScrollIndicatorRunnable)
        scrollIndicatorFadeAnimator?.cancel()
        scrollIndicatorFadeAnimator = null
    }

    private fun startVerticalFling(surface: VerticalScrollSurface) {
        val pointerId = scrollGesturePointerId
        val tracker = verticalVelocityTracker
        tracker?.computeCurrentVelocity(1_000, dp(maxScrollVelocityDpPerSecond))
        val velocityY = if (pointerId != null) -(tracker?.getYVelocity(pointerId) ?: 0f) else 0f
        val current = when (surface) {
            VerticalScrollSurface.EXPANDED_PANEL -> expandedCandidateVisualScrollY()
            VerticalScrollSurface.SYMBOL_KEYBOARD -> keyboardVisualScrollY()
        }
        val maximum = when (surface) {
            VerticalScrollSurface.EXPANDED_PANEL -> maxExpandedCandidateScroll()
            VerticalScrollSurface.SYMBOL_KEYBOARD -> maxKeyboardScroll()
        }
        val scroller = when (surface) {
            VerticalScrollSurface.EXPANDED_PANEL -> expandedPanelScroller
            VerticalScrollSurface.SYMBOL_KEYBOARD -> symbolKeyboardScroller
        }
        showScrollIndicator(surface)
        if (abs(velocityY) >= dp(minScrollVelocityDpPerSecond)) {
            scroller.fling(
                0,
                current.roundToInt(),
                0,
                velocityY.roundToInt(),
                0,
                0,
                0,
                maximum.roundToInt(),
                0,
                dp(scrollOverscrollDistanceDp).roundToInt(),
            )
        } else {
            val target = current.coerceIn(0f, maximum)
            scroller.startScroll(0, current.roundToInt(), 0, (target - current).roundToInt(), scrollBounceDurationMs.toInt())
        }
        postInvalidateOnAnimation()
    }

    private fun settleVerticalScrollAfterCancellation() {
        startScrollSpringBack(VerticalScrollSurface.EXPANDED_PANEL)
        startScrollSpringBack(VerticalScrollSurface.SYMBOL_KEYBOARD)
    }

    private fun startScrollSpringBack(surface: VerticalScrollSurface) {
        val current = when (surface) {
            VerticalScrollSurface.EXPANDED_PANEL -> expandedCandidateVisualScrollY()
            VerticalScrollSurface.SYMBOL_KEYBOARD -> keyboardVisualScrollY()
        }
        val maximum = when (surface) {
            VerticalScrollSurface.EXPANDED_PANEL -> maxExpandedCandidateScroll()
            VerticalScrollSurface.SYMBOL_KEYBOARD -> maxKeyboardScroll()
        }
        if (current in 0f..maximum) return
        val scroller = if (surface == VerticalScrollSurface.EXPANDED_PANEL) expandedPanelScroller else symbolKeyboardScroller
        val target = current.coerceIn(0f, maximum)
        scroller.startScroll(0, current.roundToInt(), 0, (target - current).roundToInt(), scrollBounceDurationMs.toInt())
        showScrollIndicator(surface)
        postInvalidateOnAnimation()
    }

    private fun stopVerticalScrollAnimations() {
        expandedPanelScroller.abortAnimation()
        symbolKeyboardScroller.abortAnimation()
        expandedCandidateOverscrollY = 0f
        keyboardOverscrollY = 0f
        coerceExpandedCandidateScroll()
        keyboardScrollY = keyboardScrollY.coerceIn(0f, maxKeyboardScroll())
        invalidateKeyboardLayoutCache()
    }

    override fun computeScroll() {
        super.computeScroll()
        var animating = false
        if (expandedPanelScroller.computeScrollOffset()) {
            setExpandedCandidateScroll(expandedPanelScroller.currY.toFloat(), rubberBand = false)
            if (candidatePanelExpanded) rebuildExpandedCandidateLayout() else rebuildInteractiveRects()
            accessibilityTargetCache = null
            scrollIndicatorSurface = VerticalScrollSurface.EXPANDED_PANEL
            scrollIndicatorAlpha = 1f
            animating = true
        } else if (expandedCandidateOverscrollY != 0f) {
            expandedCandidateOverscrollY = 0f
            if (candidatePanelExpanded) rebuildExpandedCandidateLayout() else rebuildInteractiveRects()
            accessibilityTargetCache = null
        }
        if (symbolKeyboardScroller.computeScrollOffset()) {
            setKeyboardScroll(symbolKeyboardScroller.currY.toFloat(), rubberBand = false)
            scrollIndicatorSurface = VerticalScrollSurface.SYMBOL_KEYBOARD
            scrollIndicatorAlpha = 1f
            invalidateKeyboardLayoutCache()
            animating = true
        } else if (keyboardOverscrollY != 0f) {
            keyboardOverscrollY = 0f
            invalidateKeyboardLayoutCache()
        }
        if (animating) {
            postInvalidateOnAnimation()
        } else if (scrollIndicatorAlpha > 0f) {
            longPressHandler.removeCallbacks(hideScrollIndicatorRunnable)
            longPressHandler.postDelayed(hideScrollIndicatorRunnable, scrollIndicatorHoldMs)
        }
    }

    private fun fadeScrollIndicator() {
        scrollIndicatorFadeAnimator?.cancel()
        if (!systemKeyAnimationsEnabled()) {
            scrollIndicatorAlpha = 0f
            invalidate()
            return
        }
        scrollIndicatorFadeAnimator = ValueAnimator.ofFloat(scrollIndicatorAlpha, 0f).apply {
            duration = KeytaoMotion.SCROLL_INDICATOR_FADE_MS
            interpolator = motionInterpolator
            addUpdateListener {
                scrollIndicatorAlpha = it.animatedValue as Float
                invalidate()
            }
            start()
        }
    }

    private fun drawVerticalScrollIndicator(
        canvas: Canvas,
        viewportTop: Float,
        viewportBottom: Float,
        contentHeight: Float,
        scrollY: Float,
        surface: VerticalScrollSurface,
    ) {
        if (scrollIndicatorSurface != surface || scrollIndicatorAlpha <= 0f) return
        val viewportHeight = viewportBottom - viewportTop
        if (viewportHeight <= 0f || contentHeight <= viewportHeight) return
        val maximum = contentHeight - viewportHeight
        val thumbHeight = max(dp(scrollIndicatorMinimumThumbDp), viewportHeight * viewportHeight / contentHeight)
        val travel = max(0f, viewportHeight - thumbHeight - dp(4f))
        val thumbTop = viewportTop + dp(2f) + travel * (scrollY.coerceIn(0f, maximum) / maximum)
        val right = width.toFloat() - dp(2f)
        paint.style = Paint.Style.FILL
        paint.color = theme.commentColor.toArgb()
        canvas.drawRoundRect(
            RectF(right - dp(scrollIndicatorWidthDp), thumbTop, right, thumbTop + thumbHeight),
            dp(scrollIndicatorWidthDp / 2f),
            dp(scrollIndicatorWidthDp / 2f),
            paint,
        )
    }

    private inline fun drawContentLayer(canvas: Canvas, top: Float, draw: () -> Unit) {
        val progress = contentTransitionProgress()
        if (progress >= 0.999f) {
            draw()
            return
        }
        val alpha = ((0.18f + 0.82f * progress) * 255f).roundToInt().coerceIn(0, 255)
        val offsetY = dp(14f) * (1f - progress)
        val scale = 0.978f + 0.022f * progress
        val pivotX = width / 2f
        val pivotY = top + (height - top) / 2f
        val checkpoint = canvas.saveLayerAlpha(0f, top, width.toFloat(), height.toFloat(), alpha)
        canvas.translate(0f, offsetY)
        canvas.scale(scale, scale, pivotX, pivotY)
        draw()
        canvas.restoreToCount(checkpoint)
    }

    private inline fun drawTabBodyLayer(canvas: Canvas, draw: () -> Unit) {
        val progress = contentTransitionProgress()
        val clip = canvas.save()
        canvas.clipRect(0f, keyboardScrollViewportTop, width.toFloat(), keyboardScrollViewportBottom)
        if (progress >= 0.999f) {
            draw()
            canvas.restoreToCount(clip)
            return
        }
        val alpha = ((0.25f + 0.75f * progress) * 255f).roundToInt().coerceIn(0, 255)
        val offsetX = tabTransitionDirection * dp(18f) * (1f - progress)
        val layer = canvas.saveLayerAlpha(0f, keyboardScrollViewportTop, width.toFloat(), keyboardScrollViewportBottom, alpha)
        canvas.translate(offsetX, 0f)
        draw()
        canvas.restoreToCount(layer)
        canvas.restoreToCount(clip)
    }

    private fun startContentTransition(mode: ContentTransitionMode = ContentTransitionMode.PANEL) {
        if (!systemKeyAnimationsEnabled()) {
            contentTransitionStartMs = 0L
            contentTransitionMode = ContentTransitionMode.PANEL
            return
        }
        contentTransitionMode = mode
        contentTransitionStartMs = SystemClock.uptimeMillis()
        postInvalidateOnAnimation()
    }

    private fun contentTransitionProgress(): Float {
        if (contentTransitionStartMs == 0L) return 1f
        val durationMs = if (contentTransitionMode == ContentTransitionMode.TAB_BODY) {
            theme.motionTabSwitchMs
        } else {
            theme.motionPanelTransitionMs
        }
        val elapsed = SystemClock.uptimeMillis() - contentTransitionStartMs
        if (durationMs <= 0L || elapsed >= durationMs) {
            contentTransitionStartMs = 0L
            contentTransitionMode = ContentTransitionMode.PANEL
            val duration = elapsed.toDouble()
            post {
                KeytaoRuntimeLog.event("ui", "content_transition", duration)
            }
            return 1f
        }
        postInvalidateOnAnimation()
        val t = (elapsed.toFloat() / durationMs).coerceIn(0f, 1f)
        return KeytaoMotion.easeOut(t)
    }

    private fun candidateSignature(next: KeytaoImeState): String {
        val panel = next.candidatePanel
        return buildString {
            append(next.schemaId)
            append('|')
            append(panel.preedit.orEmpty())
            append('|')
            append(panel.navigation.canGoPrevious)
            append(':')
            append(panel.navigation.canGoNext)
            append('|')
            append(next.schemaName)
            append('|')
            append(next.pageSize)
            append('|')
            append(next.page)
            panel.candidates.forEach { candidate ->
                append('|')
                append(candidate.index)
                append(':')
                append(candidate.label)
                append(':')
                append(candidate.text)
                append(':')
                append(candidate.comment.orEmpty())
                append(':')
                append(candidate.selected)
            }
        }
    }

    private fun updatePanelGestureMove(event: MotionEvent) {
        val pointerId = panelGesturePointerId ?: return
        val pointerIndex = event.findPointerIndex(pointerId)
        if (pointerIndex < 0) return
        val x = event.getX(pointerIndex)
        val y = event.getY(pointerIndex)
        if (keyboardDismissTouchActive && candidateTouchActive &&
            abs(x - downX) > touchSlop && abs(x - downX) > abs(y - downY)) {
            keyboardDismissTouchActive = false
        }
        if (pressedToolbar?.command?.type == KeyCommandTypes.NEXT_PAGE && abs(x - downX) > touchSlop) {
            pressedToolbar = null
            toolbarTouchActive = false
            candidateTouchActive = true
        }
        when {
            searchBarPressedPart != null -> {
                val rect = when (searchBarPressedPart) {
                    SearchBarPart.BACK -> searchBackRect
                    SearchBarPart.CLEAR -> searchClearRect
                    SearchBarPart.LANG -> searchLangRect
                    null -> null
                }
                if (rect == null || !rect.contains(x, y)) {
                    searchBarPressedPart = null
                    invalidate()
                }
            }
            searchStripTouchActive -> {
                val deltaX = x - searchStripDownX
                if (!searchStripDragging && abs(deltaX) > touchSlop) {
                    searchStripDragging = true
                    pressedSearchStripItem = null
                }
                if (searchStripDragging) {
                    val maxScroll = (searchStripContentWidth - searchStripViewport.width()).coerceAtLeast(0f)
                    searchStripScrollX = (searchStripDownScrollX - deltaX).coerceIn(0f, maxScroll)
                    rebuildSearchStripItems()
                    invalidate()
                } else if (pressedSearchStripItem != null && findSearchStripItem(x, y) !== pressedSearchStripItem) {
                    pressedSearchStripItem = null
                    invalidate()
                }
            }
            pageTabTouchActive -> {
                val deltaX = x - pageTabDownX
                if (!pageTabDragging && abs(deltaX) > touchSlop) {
                    pageTabDragging = true
                    cancelKeyTouch(panelGesturePointerId)
                }
                if (pageTabDragging) {
                    val tabsViewport = keyboardLayoutCache?.pageTabsViewport
                    val maxScroll = ((keyboardLayoutCache?.pageTabsContentWidth ?: 0f) - (tabsViewport?.width() ?: 0f)).coerceAtLeast(0f)
                    setCurrentPageTabScrollX((pageTabDownScrollX - deltaX).coerceIn(0f, maxScroll))
                    invalidateKeyboardLayoutCache()
                    invalidate()
                }
            }
            backspacePreviewDismissPressed -> {
                backspacePreviewDismissPressed = backspacePreviewDismissRect?.contains(x, y) == true
                invalidate()
            }
            backspacePreviewPressed -> {
                backspacePreviewPressed = backspacePreviewRect?.contains(x, y) == true
                invalidate()
            }
            statusMessageActionPressed -> {
                statusMessageActionPressed = statusMessageActionRect?.contains(x, y) == true
                invalidate()
            }
            statusMessageDismissPressed -> {
                statusMessageDismissPressed = statusMessageDismissRect?.contains(x, y) == true
                invalidate()
            }
            memoryReminderActionPressed -> {
                memoryReminderActionPressed = memoryReminderActionRect?.contains(x, y) == true
                invalidate()
            }
            candidateMenu != null -> {
                val pressed = pressedCandidateMenuAction
                if (pressed != null && !pressed.rect.contains(x, y)) {
                    pressedCandidateMenuAction = null
                    invalidate()
                }
            }
            toolbarTouchActive -> {
                val toolbar = pressedToolbar
                val deltaX = x - downX
                val deltaY = y - downY
                if (toolbar?.isPageButton == true && (abs(deltaX) > touchSlop || abs(deltaY) > touchSlop)) {
                    pressedToolbar = null
                } else if (
                    keyboardDismissTouchActive &&
                    deltaY > touchSlop &&
                    deltaY > abs(deltaX) * 1.2f
                ) {
                    toolbarTouchActive = false
                    pressedToolbar = null
                    if (clipboardSuggestionTouchGuard.onTouchCancelled(clipboardSuggestionPrunePending)) {
                        pruneExpiredClipboardSuggestions()
                    }
                    updateKeyboardDismissGesture(x, y)
                } else if (!toolbarDragging && abs(deltaX) > touchSlop && abs(deltaX) > abs(deltaY)) {
                    toolbarDragging = true
                    keyboardDismissTouchActive = false
                    longPressHandler.removeCallbacks(toolbarLongPressRunnable)
                    pressedToolbar = null
                }
                if (toolbarDragging) {
                    when (candidateBarContent()) {
                        CandidateBarContent.TOOLBAR -> {
                            toolbarScrollX = (toolbarDownScrollX - deltaX).coerceIn(0f, maxToolbarScroll())
                            rebuildInteractiveRects()
                        }
                        CandidateBarContent.CLIPBOARD_SUGGESTION -> {
                            clipboardSuggestionTouchGuard.invalidatePress()
                            clipboardSuggestionScrollX = (clipboardSuggestionDownScrollX - deltaX)
                                .coerceIn(0f, maxClipboardSuggestionScroll())
                            rebuildInteractiveRects()
                        }
                        else -> Unit
                    }
                } else if (toolbar != null && !toolbar.rect.contains(x, y)) {
                    longPressHandler.removeCallbacks(toolbarLongPressRunnable)
                    if (toolbar.suggestionChip != null) clipboardSuggestionTouchGuard.invalidatePress()
                    pressedToolbar = null
                }
                invalidate()
            }
            keyboardDismissTouchActive && !keyboardScrollTouchActive -> {
                updateKeyboardDismissGesture(x, y)
            }
            candidateExpandPressed || handwritingBackPressed -> invalidate()
            expandedTouchActive -> {
                val deltaX = x - downX
                val deltaY = y - expandedDownY
                val setting = activeSettingItem
                if (setting != null) {
                    if (settingControlDragging || (setting.style == PanelItemStyle.SLIDER &&
                            abs(deltaX) > touchSlop && abs(deltaX) > abs(deltaY))) {
                        settingControlDragging = true
                        updateSettingControl(x, y)
                        invalidate()
                        return
                    }
                    if (abs(deltaX) <= touchSlop && abs(deltaY) <= touchSlop) return
                    finishSettingControl(x, y, cancelled = true)
                }
                if (functionPanelActive && functionPanelMode == FunctionPanelMode.SETTINGS && abs(deltaX) > touchSlop) {
                    pressedExpandedCandidate = null
                }
                if (!expandedDragging && abs(deltaY) > touchSlop) {
                    expandedDragging = true
                    longPressHandler.removeCallbacks(candidateLongPressRunnable)
                    pressedExpandedCandidate = null
                    pressedClipboardDelete = null
                }
                if (expandedDragging) {
                    setExpandedCandidateScroll(expandedDownScrollY - deltaY, rubberBand = true)
                    if (candidatePanelExpanded) rebuildExpandedCandidateLayout() else rebuildInteractiveRects()
                    accessibilityTargetCache = null
                    showScrollIndicator(VerticalScrollSurface.EXPANDED_PANEL)
                    invalidate()
                }
            }
            aiTouchOwner != AiTouchOwner.NONE -> {
                val nowMs = SystemClock.uptimeMillis()
                when (aiTouchOwner) {
                    AiTouchOwner.POST_COMMIT_CLOSE -> {
                        pressedAiClose = isInCandidateBar(y) && x in aiGeometry.closeLeft..aiGeometry.closeRight
                        invalidate()
                    }
                    AiTouchOwner.AI_HANDLE -> {
                        val dt = (nowMs - aiLastMoveTimeMs).coerceAtLeast(1L)
                        val instantVel = (x - aiLastMoveX) * 1000f / dt
                        aiVelocityXPxPerSec = aiVelocityXPxPerSec * 0.4f + instantVel * 0.6f
                        aiLastMoveX = x
                        aiLastMoveTimeMs = nowMs
                        val handleW = dp(AiCandidateRowModel.MIN_HANDLE_WIDTH_DP)
                        val barHeight = dp(config.candidateBarHeightDp)
                        val firstCandExtent = aiFirstCandidateExtentPx()
                        val answersNeededW = aiAnswersNeededWidthPx(barHeight, handleW)
                        if (!aiDragging && abs(x - aiDownX) > touchSlop) {
                            if (aiRowModel.beginHandleDrag(
                                    fingerX = x,
                                    viewportRight = candidateViewport.right,
                                    rowWidth = candidateViewport.width(),
                                    candidatesContentWidth = aiBaseCandidateContentWidth,
                                    handleWidth = handleW,
                                    freeGapPx = dp(4f),
                                    firstCandidateExtentPx = firstCandExtent,
                                    answersNeededWidthPx = answersNeededW,
                                    currentDisplayedWidth = aiAnimatedWidthPx ?: aiGeometry.width,
                                )
                            ) {
                                cancelAiWidthAnimator()
                                aiDragging = true
                                pressedAiHandle = false
                            }
                        }
                        if (aiDragging) {
                            aiRowModel.updateHandleDrag(
                                fingerX = x,
                                viewportRight = candidateViewport.right,
                                rowWidth = candidateViewport.width(),
                                handleWidth = handleW,
                                candidatesContentWidth = aiBaseCandidateContentWidth,
                                freeGapPx = dp(4f),
                                firstCandidateExtentPx = firstCandExtent,
                                answersNeededWidthPx = answersNeededW,
                            )
                            refreshAiOverlayGeometryFrame()
                            invalidate()
                        } else {
                            pressedAiHandle = isInCandidateBar(y) && x in aiGeometry.handleLeft..aiGeometry.handleRight
                            invalidate()
                        }
                    }
                    AiTouchOwner.AI_CHIPS -> {
                        if (!aiRowModel.isPostCommit) {
                            val barHeight = dp(config.candidateBarHeightDp)
                            val handleW = dp(AiCandidateRowModel.MIN_HANDLE_WIDTH_DP)
                            val firstCandExtent = aiFirstCandidateExtentPx()
                            val answersNeededW = aiAnswersNeededWidthPx(barHeight, handleW)
                            val moved = aiRowModel.updateAreaDrag(
                                fingerX = x,
                                touchSlopPx = touchSlop.toFloat(),
                                rowWidth = candidateViewport.width(),
                                candidatesContentWidth = aiBaseCandidateContentWidth,
                                handleWidthPx = handleW,
                                freeGapPx = dp(4f),
                                firstCandidateExtentPx = firstCandExtent,
                                answersNeededWidthPx = answersNeededW,
                            )
                            if (moved) {
                                aiAnimatedWidthPx = null
                                if (!aiDragging) {
                                    aiDragging = true
                                    longPressHandler.removeCallbacks(aiChipLongPressRunnable)
                                    pressedAiChip = null
                                }
                                refreshAiAreaDragFrame(barHeight, handleW, firstCandExtent, answersNeededW)
                                invalidate()
                            } else if (pressedAiChip != null && findAiChip(x, y)?.candidate != pressedAiChip?.candidate) {
                                longPressHandler.removeCallbacks(aiChipLongPressRunnable)
                                pressedAiChip = null
                                invalidate()
                            }
                        } else {
                            val deltaX = x - aiDownX
                            if (!aiDragging && abs(deltaX) > touchSlop) {
                                aiDragging = true
                                longPressHandler.removeCallbacks(aiChipLongPressRunnable)
                                pressedAiChip = null
                            }
                            if (aiDragging) {
                                aiRowModel.aiScrollX = (aiDownScrollX - deltaX).coerceIn(0f, maxAiScroll())
                                refreshAiChipScrollFrame()
                                invalidate()
                            } else if (pressedAiChip != null && findAiChip(x, y)?.candidate != pressedAiChip?.candidate) {
                                longPressHandler.removeCallbacks(aiChipLongPressRunnable)
                                pressedAiChip = null
                                invalidate()
                            }
                        }
                    }
                    else -> Unit
                }
            }
            candidateTouchActive -> {
                val deltaX = x - candidateDownX
                val deltaY = y - candidateDownY
                val dragSlop = touchSlop.toFloat()
                if (!candidateDragging && (abs(deltaX) > dragSlop || abs(deltaY) > dragSlop)) {
                    candidateDragging = true
                    longPressHandler.removeCallbacks(candidateLongPressRunnable)
                    pressedInlineCandidate = null
                    val prevW = aiGeometry.width
                    if (aiRowModel.onCandidateScrollStarted(candidateViewport.width(), aiBaseCandidateContentWidth)) {
                        val barHeight = dp(config.candidateBarHeightDp)
                        val handleW = dp(AiCandidateRowModel.MIN_HANDLE_WIDTH_DP)
                        val targetW = aiRowModel.targetTypingWidth(
                            rowWidth = candidateViewport.width(),
                            candidatesContentWidth = aiBaseCandidateContentWidth,
                            handleWidthPx = handleW,
                            freeGapPx = dp(4f),
                            firstCandidateExtentPx = aiFirstCandidateExtentPx(),
                            answersNeededWidthPx = aiAnswersNeededWidthPx(barHeight, handleW),
                        )
                        animateAiOverlayWidth(prevW, targetW)
                    }
                }
                if (candidateDragging) {
                    val requested = candidateDownScrollX - deltaX
                    candidateScrollX = requested.coerceIn(0f, maxCandidateScroll())
                    if (candidateScrollX != requested) {
                        candidateDownX = x
                        candidateDownScrollX = candidateScrollX
                    }
                    refreshCandidateScrollFrame()
                    invalidate()
                }
            }
            keyboardScrollTouchActive -> {
                val deltaY = y - keyboardDownY
                if (!keyboardDragging && abs(deltaY) > touchSlop) {
                    keyboardDragging = true
                    cancelKeyTouch(panelGesturePointerId)
                }
                if (keyboardDragging) {
                    setKeyboardScroll(keyboardDownScrollY - deltaY, rubberBand = true)
                    showScrollIndicator(VerticalScrollSurface.SYMBOL_KEYBOARD)
                    invalidateKeyboardLayoutCache()
                    invalidate()
                }
            }
        }
    }

    private fun updateKeyboardDismissGesture(x: Float, y: Float) {
        val deltaX = x - downX
        val deltaY = y - downY
        val elapsedMs = (SystemClock.uptimeMillis() - keyboardDismissDownTimeMs).coerceAtLeast(1L)
        val velocityDpPerSecond = deltaY / resources.displayMetrics.density * 1_000f / elapsedMs
        if (
            !keyboardDismissConsumed &&
            deltaY > dp(config.swipeThresholdDp * 1.5f) &&
            deltaY > abs(deltaX) * 1.2f &&
            velocityDpPerSecond >= KeytaoImeInteractionTuning.KEYBOARD_DISMISS_VELOCITY_DP_PER_SECOND
        ) {
            keyboardDismissConsumed = true
            listener?.onDismissKeyboard()
        }
    }

    private fun finishPanelGesture(x: Float, y: Float): Boolean {
        searchBarPressedPart?.let { part ->
            searchBarPressedPart = null
            val rect = when (part) {
                SearchBarPart.BACK -> searchBackRect
                SearchBarPart.CLEAR -> searchClearRect
                SearchBarPart.LANG -> searchLangRect
            }
            if (rect?.contains(x, y) == true) {
                performConfiguredSelectionFeedback()
                when (part) {
                    SearchBarPart.BACK -> listener?.onEmojiSearchRequested(false)
                    SearchBarPart.CLEAR -> listener?.onUnifiedSearchClearQuery()
                    SearchBarPart.LANG -> listener?.onUnifiedSearchToggleLanguage()
                }
            } else {
                invalidate()
            }
            return true
        }
        if (searchStripTouchActive) {
            val wasDragging = searchStripDragging
            val pressed = pressedSearchStripItem
            searchStripTouchActive = false
            searchStripDragging = false
            pressedSearchStripItem = null
            if (!wasDragging && pressed != null && findSearchStripItem(x, y) === pressed) {
                activateSearchStripItem(pressed)
            } else {
                invalidate()
            }
            return true
        }
        if (pageTabTouchActive) {
            val wasDragging = pageTabDragging
            pageTabTouchActive = false
            pageTabDragging = false
            if (wasDragging) {
                cancelKeyTouch(panelGesturePointerId)
                return true
            }
        }
        if (backspacePreviewDismissPressed || backspacePreviewDismissRect?.contains(downX, downY) == true) {
            val activate = backspacePreviewDismissPressed && backspacePreviewDismissRect?.contains(x, y) == true
            backspacePreviewDismissPressed = false
            if (activate) {
                performConfiguredSelectionFeedback(playSound = false)
                hideBackspacePreviewRunnable.run()
            } else {
                invalidate()
            }
            return true
        }
        if (backspacePreviewPressed || backspacePreviewRect?.contains(downX, downY) == true) {
            val activate = backspacePreviewPressed && backspacePreviewRect?.contains(x, y) == true
            backspacePreviewPressed = false
            if (activate) {
                listener?.onKeyCommand(backspaceGestureCommand("restoreGesture"))
                hideBackspacePreviewRunnable.run()
            }
            return true
        }
        if (statusMessageActionPressed || statusMessageActionRect?.contains(downX, downY) == true) {
            val activate = statusMessageActionPressed && statusMessageActionRect?.contains(x, y) == true
            val callback = statusMessageActionCallback
            statusMessageActionPressed = false
            if (activate) {
                performConfiguredSelectionFeedback(playSound = false)
                dismissStatusMessage()
                callback?.invoke()
            } else {
                invalidate()
            }
            return true
        }
        if (statusMessageDismissPressed || statusMessageDismissRect?.contains(downX, downY) == true) {
            val activate = statusMessageDismissPressed && statusMessageDismissRect?.contains(x, y) == true
            statusMessageDismissPressed = false
            if (activate) {
                performConfiguredSelectionFeedback(playSound = false)
                dismissStatusMessage()
            } else {
                invalidate()
            }
            return true
        }
        if (memoryReminderActionPressed || memoryReminderActionRect?.contains(downX, downY) == true) {
            val activate = memoryReminderActionPressed && memoryReminderActionRect?.contains(x, y) == true
            memoryReminderActionPressed = false
            if (activate) {
                performConfiguredSelectionFeedback(playSound = false)
                listener?.onMemoryReminderLoginTapped()
            } else {
                invalidate()
            }
            return true
        }
        candidateMenu?.let {
            val action = pressedCandidateMenuAction
            pressedCandidateMenuAction = null
            resetCandidateTouch()
            resetExpandedCandidateTouch()
            if (action != null && action.rect.contains(x, y)) {
                activateCandidateMenuAction(action.action)
            }
            invalidate()
            return true
        }
        if (keyboardDismissTouchActive) {
            val wasConsumed = keyboardDismissConsumed
            keyboardDismissTouchActive = false
            keyboardDismissConsumed = false
            if (wasConsumed) return true
        }
        if (toolbarTouchActive) {
            longPressHandler.removeCallbacks(toolbarLongPressRunnable)
            val toolbar = pressedToolbar
            val longPressConsumed = toolbarLongPressConsumed
            val wasDragging = toolbarDragging
            pressedToolbar = null
            toolbarTouchActive = false
            toolbarDragging = false
            toolbarLongPressConsumed = false
            val allowSuggestionTap = if (toolbar?.suggestionChip != null) {
                val live = toolbarRects.firstOrNull { it.suggestionChip?.id == toolbar.suggestionChip.id }
                live != null && live.rect.contains(x, y) &&
                    clipboardSuggestionViewport.contains(x, y) &&
                    clipboardSuggestionTouchGuard.canActivate(toolbar.suggestionChip.id, live.rect.left, dp(2f))
            } else {
                true
            }
            if (!wasDragging && !longPressConsumed &&
                allowSuggestionTap &&
                toolbar != null && toolbar.rect.contains(x, y) &&
                (!toolbar.isPageButton || (abs(x - downX) <= touchSlop && abs(y - downY) <= touchSlop))) {
                handleToolbarCommand(toolbar.command)
            }
            if (clipboardSuggestionPrunePending) {
                pruneExpiredClipboardSuggestions()
            }
            return true
        }
        if (handwritingBackPressed) {
            handwritingBackPressed = false
            if (handwritingBackRect?.contains(x, y) == true) {
                performConfiguredSelectionFeedback(playSound = false)
                listener?.onHandwritingFullScreenBackTapped()
            }
            return true
        }
        if (candidateExpandPressed) {
            candidateExpandPressed = false
            if (candidateExpandRect?.contains(x, y) == true) {
                toggleCandidatePanel()
                performConfiguredSelectionFeedback()
            }
            return true
        }
        if (expandedTouchActive) {
            val settingsTap = !functionPanelActive || functionPanelMode != FunctionPanelMode.SETTINGS ||
                (abs(x - downX) <= touchSlop && abs(y - expandedDownY) <= touchSlop)
            if (activeSettingItem != null) {
                expandedTouchActive = false
                return finishSettingControl(x, y, cancelled = !settingControlDragging && !settingsTap)
            }
            val candidate = pressedExpandedCandidate
            val clipboardDelete = pressedClipboardDelete
            val wasBrakingScroll = verticalScrollBrakeSurfaceAtDown == VerticalScrollSurface.EXPANDED_PANEL
            expandedTouchActive = false
            pressedExpandedCandidate = null
            pressedClipboardDelete = null
            verticalScrollBrakeSurfaceAtDown = null
            if (expandedDragging) {
                startVerticalFling(VerticalScrollSurface.EXPANDED_PANEL)
            }
            if (!expandedDragging && !wasBrakingScroll && clipboardDelete != null && clipboardDelete.rect.contains(x, y)) {
                activateClipboardAction(clipboardDelete)
            } else if (settingsTap && !expandedDragging && !wasBrakingScroll && candidate != null && candidate.rect.contains(x, y)) {
                activateExpandedCandidate(candidate)
            }
            expandedDragging = false
            return true
        }
        if (aiTouchOwner != AiTouchOwner.NONE || aiRowModel.pointerActive) {
            longPressHandler.removeCallbacks(aiChipLongPressRunnable)
            val owner = aiTouchOwner
            val wasDragging = aiDragging
            val wasLongPress = aiLongPressConsumed
            val vel = aiVelocityXPxPerSec
            val nowMs = SystemClock.uptimeMillis()
            val handleW = dp(AiCandidateRowModel.MIN_HANDLE_WIDTH_DP)
            val tappedChip = if (
                owner == AiTouchOwner.AI_CHIPS &&
                !wasDragging &&
                !wasLongPress &&
                abs(x - aiDownX) <= touchSlop &&
                abs(y - aiDownY) <= touchSlop
            ) {
                findAiChip(x, y)
            } else {
                null
            }
            val hitClose = owner == AiTouchOwner.POST_COMMIT_CLOSE &&
                isInCandidateBar(y) && x in aiGeometry.closeLeft..aiGeometry.closeRight
            val hitHandle = owner == AiTouchOwner.AI_HANDLE &&
                !wasDragging && isInCandidateBar(y) && x in aiGeometry.handleLeft..aiGeometry.handleRight
            val fromW = when {
                wasDragging && owner == AiTouchOwner.AI_HANDLE -> aiRowModel.dragWidthPx
                wasDragging && owner == AiTouchOwner.AI_CHIPS && !aiRowModel.isPostCommit -> aiRowModel.areaDragWidthPx
                else -> aiAnimatedWidthPx ?: aiGeometry.width
            }

            aiTouchOwner = AiTouchOwner.NONE
            aiDragging = false
            aiLongPressConsumed = false
            pressedAiChip = null
            pressedAiHandle = false
            pressedAiClose = false

            when (owner) {
                AiTouchOwner.POST_COMMIT_CLOSE -> {
                    aiRowModel.endAiTouch(nowMs, candidateViewport.width(), aiBaseCandidateContentWidth)
                    if (hitClose) {
                        performConfiguredSelectionFeedback(playSound = false)
                        aiRowModel.onDismissPostCommit()
                        listener?.onDismissCloudPrediction()
                    }
                    rebuildInteractiveRects()
                    invalidate()
                }
                AiTouchOwner.AI_HANDLE -> {
                    val barHeight = dp(config.candidateBarHeightDp)
                    val firstCandExtent = aiFirstCandidateExtentPx()
                    val answersNeededW = aiAnswersNeededWidthPx(barHeight, handleW)
                    if (wasDragging) {
                        aiRowModel.finishHandleDrag(
                            velocityXPxPerSec = vel,
                            flickThresholdPxPerSec = dp(AiCandidateRowModel.FLICK_VELOCITY_DP_PER_SEC),
                            rowWidth = candidateViewport.width(),
                            handleWidth = handleW,
                            candidatesContentWidth = aiBaseCandidateContentWidth,
                            freeGapPx = dp(4f),
                            firstCandidateExtentPx = firstCandExtent,
                            answersNeededWidthPx = answersNeededW,
                        )
                        aiRowModel.endAiTouch(nowMs, candidateViewport.width(), aiBaseCandidateContentWidth)
                        val toW = aiRowModel.targetTypingWidth(
                            rowWidth = candidateViewport.width(),
                            candidatesContentWidth = aiBaseCandidateContentWidth,
                            handleWidthPx = handleW,
                            freeGapPx = dp(4f),
                            firstCandidateExtentPx = firstCandExtent,
                            answersNeededWidthPx = answersNeededW,
                        )
                        animateAiOverlayWidth(fromW, toW)
                    } else {
                        aiRowModel.endAiTouch(nowMs, candidateViewport.width(), aiBaseCandidateContentWidth)
                        if (hitHandle && aiRowModel.toggleHandle(candidateViewport.width(), aiBaseCandidateContentWidth)) {
                            performConfiguredSelectionFeedback(playSound = false)
                            val toW = aiRowModel.targetTypingWidth(
                                rowWidth = candidateViewport.width(),
                                candidatesContentWidth = aiBaseCandidateContentWidth,
                                handleWidthPx = handleW,
                                freeGapPx = dp(4f),
                                firstCandidateExtentPx = firstCandExtent,
                                answersNeededWidthPx = answersNeededW,
                            )
                            animateAiOverlayWidth(fromW, toW)
                        } else {
                            aiAnimatedWidthPx = null
                            rebuildInteractiveRects()
                            invalidate()
                        }
                    }
                }
                AiTouchOwner.AI_CHIPS -> {
                    val barHeight = dp(config.candidateBarHeightDp)
                    val firstCandExtent = aiFirstCandidateExtentPx()
                    val answersNeededW = aiAnswersNeededWidthPx(barHeight, handleW)
                    if (!aiRowModel.isPostCommit && wasDragging) {
                        aiRowModel.finishAreaDrag(
                            rowWidth = candidateViewport.width(),
                            candidatesContentWidth = aiBaseCandidateContentWidth,
                            handleWidthPx = handleW,
                            freeGapPx = dp(4f),
                            firstCandidateExtentPx = firstCandExtent,
                            answersNeededWidthPx = answersNeededW,
                        )
                        aiRowModel.endAiTouch(nowMs, candidateViewport.width(), aiBaseCandidateContentWidth)
                        val toW = aiRowModel.targetTypingWidth(
                            rowWidth = candidateViewport.width(),
                            candidatesContentWidth = aiBaseCandidateContentWidth,
                            handleWidthPx = handleW,
                            freeGapPx = dp(4f),
                            firstCandidateExtentPx = firstCandExtent,
                            answersNeededWidthPx = answersNeededW,
                        )
                        animateAiOverlayWidth(fromW, toW)
                    } else {
                        if (!aiRowModel.isPostCommit) {
                            aiRowModel.cancelAreaDrag()
                        }
                        aiRowModel.endAiTouch(nowMs, candidateViewport.width(), aiBaseCandidateContentWidth)
                        aiAnimatedWidthPx = null
                        if (tappedChip != null) {
                            performConfiguredSelectionFeedback()
                            listener?.onCloudCandidate(tappedChip.candidate)
                        }
                        rebuildInteractiveRects()
                        invalidate()
                    }
                }
                else -> {
                    aiRowModel.endAiTouch(nowMs, candidateViewport.width(), aiBaseCandidateContentWidth)
                    aiAnimatedWidthPx = null
                    rebuildInteractiveRects()
                    invalidate()
                }
            }
            return true
        }
        if (candidateTouchActive) {
            val wasDragging = candidateDragging
            val wasLongPress = candidateLongPressConsumed
            resetCandidateTouch()
            val dragSlop = touchSlop.toFloat()
            if (wasDragging) {
                rebuildInteractiveRects()
                invalidate()
            } else if (!wasLongPress &&
                abs(x - candidateDownX) <= dragSlop && abs(y - candidateDownY) <= dragSlop) {
                findCandidate(x, y)?.let(::activateInlineCandidate)
            }
            return true
        }
        if (keyboardScrollTouchActive) {
            val wasDragging = keyboardDragging
            val wasBrakingScroll = verticalScrollBrakeSurfaceAtDown == VerticalScrollSurface.SYMBOL_KEYBOARD
            keyboardScrollTouchActive = false
            keyboardDragging = false
            verticalScrollBrakeSurfaceAtDown = null
            if (wasDragging) {
                startVerticalFling(VerticalScrollSurface.SYMBOL_KEYBOARD)
                cancelKeyTouch(panelGesturePointerId)
                return true
            }
            if (wasBrakingScroll) {
                cancelKeyTouch(panelGesturePointerId)
                return true
            }
        }
        return false
    }

    private fun isBounceDown(pointerId: Int, eventTimeMs: Long, x: Float, y: Float): Boolean {
        val density = resources.displayMetrics.density
        return touchBounceTracker.isBounceDown(pointerId, eventTimeMs, x / density, y / density)
    }

    private fun recordPointerUp(pointerId: Int, eventTimeMs: Long, x: Float, y: Float): Boolean {
        val density = resources.displayMetrics.density
        return touchBounceTracker.recordUp(pointerId, eventTimeMs, x / density, y / density)
    }

    private fun beginKeyTouch(pointerId: Int, key: KeyRect, x: Float, y: Float, eventTime: Long): Boolean {
        if (key.spec.action.type == KeyCommandTypes.HANDWRITING) return false
        val keyIndex = keyRects.indexOfFirst { it === key }
        if (keyIndex < 0) return false
        val touch = KeyTouch(
            key = key,
            keyIndex = keyIndex,
            originKey = key,
            originKeyIndex = keyIndex,
            downX = x,
            downY = y,
            cursorGesture = if (emojiSearchQuery == null && isSpaceKey(key.spec) && !hasActiveComposition()) {
                CursorGestureTracker(
                    startX = x,
                    activationDistance = dp(KeytaoImeInteractionTuning.CURSOR_GESTURE_ACTIVATION_DP),
                    stepDistance = dp(KeytaoImeInteractionTuning.CURSOR_GESTURE_STEP_DP),
                )
            } else {
                null
            },
        )
        val command = actionForMode(key.spec)
        performConfiguredKeyPress(command)
        if (key.spec.stack.isNotEmpty()) {
            touch.stackStartOffset = stackViewport(keyIndex, key).offset
            activeKeyTouches.begin(pointerId, touch)
            pressKeyFeedback(touch, x, y, eventTime, command)
            return true
        }
        val keyPressEnglish = isEnglishMode
        val chordInput = KeytaoKeyPressLanguagePolicy.allowsChordComposer(
            chordComposer = state.chordComposer,
            searchActive = emojiSearchQuery != null,
            searchEnglishMode = unifiedSearchEnglishMode,
            keyboardEnglishMode = keyPressEnglish,
            allowsChordInput = listener?.allowsChordInput() == true,
        )
        val chordCommand = if (chordInput) resolveCommand(key.spec, 0f, 0f) ?: command else command
        // chord_composer rejects shifted letters; keep their normal tap fallback and Shift consumption.
        chordTouches.begin(pointerId, chordCommand, chordInput, keyPressEnglish, isShiftActive())?.let { event ->
            touch.chordCommand = chordCommand
            activeKeyTouches.begin(pointerId, touch)
            pressKeyFeedback(touch, x, y, eventTime, command)
            listener?.onChordKey(event.text, event.released)
            return true
        }
        if (isBackspaceKey(key.spec)) {
            if (hasConfiguredBackspaceLongPress(key.spec, isEnglishMode)) {
                touch.backspaceGestureUnits = 0
                registerLongPress(pointerId, touch)
            } else if (usesSelectionBackspaceGesture()) {
                touch.backspaceGestureUnits = 0
                activeKeyTouches.begin(
                    pointerId = pointerId,
                    state = touch,
                    delayMs = backspaceRepeatProfile().initialDelayMs,
                    onLongPress = { activeTouch -> startRepeatingKey(pointerId, activeTouch.key) },
                )
            } else {
                touch.longPressConsumed = true
                touch.backspaceGestureUnits = 1
                val profile = backspaceRepeatProfile()
                activeKeyTouches.begin(
                    pointerId = pointerId,
                    state = touch,
                    delayMs = profile.initialDelayMs,
                    onLongPress = { activeTouch -> startRepeatingKey(pointerId, activeTouch.key) },
                )
                listener?.onKeyCommand(backspaceGestureCommand("begin"))
                dispatchKeyCommand(actionForMode(key.spec))
            }
        } else {
            registerLongPress(pointerId, touch)
        }
        pressKeyFeedback(touch, x, y, eventTime, command)
        return true
    }

    private fun registerLongPress(pointerId: Int, touch: KeyTouch) {
        val spec = touch.key.spec
        val voiceLongPress = !voiceLongPressSuppressed && isVoiceInputOffered(spec)
        val hasLongPressAction = if (isBackspaceKey(spec)) {
            hasConfiguredBackspaceLongPress(spec, isEnglishMode)
        } else {
            hasConfiguredKeyLongPress(spec, isEnglishMode) || isRepeatableKey(spec)
        }
        activeKeyTouches.begin(
            pointerId = pointerId,
            state = touch,
            delayMs = config.longPressDelayMs.takeIf { hasLongPressAction || voiceLongPress },
            onLongPress = if (hasLongPressAction || voiceLongPress) {
                { activeTouch ->
                    if (voiceLongPress) {
                        if (!voiceLongPressSuppressed && isVoiceInputOffered(activeTouch.key.spec)) {
                            activeTouch.longPressConsumed = listener?.onVoiceInputRequested() == true
                            if (activeTouch.longPressConsumed) activeTouch.cursorGesture = null
                        }
                    } else {
                        activeTouch.longPressConsumed = true
                        val options = explicitAlternates(activeTouch.key.spec)
                        if (options.isNotEmpty()) {
                            activeTouch.alternatePanel = createAlternatePanel(activeTouch.key, options, activeTouch.currentX)
                        } else if (isRepeatableKey(activeTouch.key.spec)) {
                            startRepeatingKey(pointerId, activeTouch.key)
                        } else {
                            val command = normalizeDispatchedKeyCommand(
                                resolveLongPressCommand(activeTouch.key.spec),
                                isBackspaceKey(activeTouch.key.spec),
                            )
                            val fxTouch = currentPressFxTouch(activeTouch)
                            dispatchKeyCommand(command)
                            showKeyCommandOverlay(command, fxTouch)
                        }
                    }
                    if (activeTouch.longPressConsumed) performConfiguredHaptic(strong = true, playSound = false)
                    invalidate()
                }
            } else {
                null
            },
        )
    }

    private fun updateKeyTouchMove(event: MotionEvent) {
        for (pointerIndex in 0 until event.pointerCount) {
            val pointerId = event.getPointerId(pointerIndex)
            val touch = activeKeyTouches[pointerId] ?: continue
            if (chordTouches.contains(pointerId)) continue
            val x = event.getX(pointerIndex)
            val y = event.getY(pointerIndex)
            touch.currentX = x
            touch.currentY = y
            if (touch.key.spec.stack.isNotEmpty()) {
                updateStackDrag(touch, x, y)
                continue
            }
            if (touch.alternatePanel != null) {
                if (!alternatePanelTapTracker.isOwnerControlled(pointerId)) {
                    updateAlternateSelection(touch, x, y)
                }
                continue
            }
            if (handleBackspaceDrag(touch, pointerId, x, y)) {
                continue
            }
            if (handleSpaceCursorDrag(touch, pointerId, x)) {
                continue
            }
            if (touchSwipeDirection(touch, x, y) != SwipeDirection.TAP) {
                if (touch.keyIndex != touch.originKeyIndex) {
                    moveKeyTouch(touch, touch.originKey, touch.originKeyIndex, x, y, event.eventTime)
                }
                stopLongPressAndRepeat(pointerId)
                continue
            }
            if (retargetKeyIfNeeded(pointerId, touch, x, y, event.eventTime)) {
                continue
            }
            val holdTolerance = if (isBackspaceKey(touch.key.spec)) {
                dp(KeytaoImeInteractionTuning.BACKSPACE_HOLD_TOLERANCE_DP)
            } else {
                0f
            }
            if (!isInKeyTouchArea(touch.keyIndex, touch.key, x, y, holdTolerance)) {
                stopLongPressAndRepeat(pointerId)
            }
        }
        invalidate()
    }

    private fun finishKeyTouch(pointerId: Int, x: Float, y: Float, releasedAt: Long): Boolean {
        // Do not reintroduce release-time duration filtering; bounce suppression happens only on DOWN.
        stopLongPressAndRepeat(pointerId)
        alternatePanelTapTracker.clearForPointer(pointerId)
        val touch = activeKeyTouches.finish(pointerId) ?: return false
        val fxTouch = currentPressFxTouch(touch)
        releaseKeyFeedback(touch, releasedAt)
        if (touch.key.spec.stack.isNotEmpty()) {
            updateStackDrag(touch, x, y)
            val rect = touch.key.rect
            val capSlop = dp(KeytaoImeInteractionTuning.SLIDE_RETARGET_HYSTERESIS_DP)
            if (!touch.stackDragged && isInKeyTouchArea(touch.keyIndex, touch.key, x, y, capSlop)) {
                val clampedY = y.coerceIn(rect.top, (rect.bottom - 1f).coerceAtLeast(rect.top))
                val index = stackViewport(touch.keyIndex, touch.key).indexAt(clampedY - rect.top)
                if (index != null) dispatchKeyCommand(applyShift(actionForMode(touch.key.spec.stack[index])))
            }
            return true
        }
        chordTouches.finish(pointerId)?.let { event ->
            listener?.onChordKey(event.text, event.released)
            touch.chordCommand?.let(::clearOneShotShiftAfter)
            return true
        }
        touch.alternatePanel?.let { panel ->
            updateAlternateSelection(touch, x, y)
            panel.selectedIndex
                ?.takeIf { panel.selectionRect.contains(x, y) }
                ?.let(panel.options::get)
                ?.let { option ->
                    performConfiguredSelectionFeedback(playSound = false)
                    dispatchKeyCommand(normalizeDispatchedKeyCommand(option.command, isBackspaceKey(touch.key.spec)))
                }
            return true
        }
        if (touch.backspaceGestureConsumed) {
            handleBackspaceDrag(touch, pointerId, x, y, final = true)
            BackspaceGesturePolicy.releaseCommand(backspaceGestureMode(), touch.backspaceGestureUnits)?.let { command ->
                listener?.onKeyCommand(backspaceGestureCommand(command.action, command.count))
            }
            settleBackspaceDeletionPreview()
            return true
        }
        if (handleBackspaceRelease(touch, x, y)) {
            settleBackspaceDeletionPreview()
            return true
        }
        if (shouldAcceptKeyRelease(touch, x, y) && !touch.longPressConsumed) {
            val composingSpace = isSpaceKey(touch.key.spec) && hasActiveComposition()
            val direction = if (composingSpace) SwipeDirection.TAP else touchSwipeDirection(touch, x, y)
            val swiping = direction != SwipeDirection.TAP
            val targetKey = if (swiping) touch.originKey else touch.key
            activateKey(
                targetKey,
                deltaX = if (swiping) x - touch.downX else 0f,
                deltaY = if (swiping) y - touch.downY else 0f,
                feedbackAlreadyDelivered = true,
                touch = fxTouch,
            )
        }
        return true
    }

    private fun updateStackDrag(touch: KeyTouch, x: Float, y: Float) {
        val distance = touch.downY - y
        if (abs(distance) > touchSlop || abs(x - touch.downX) > touchSlop) touch.stackDragged = true
        if (touch.stackDragged) {
            val maxScroll = stackViewport(touch.keyIndex, touch.key).maxScroll
            stackOffsets[touch.keyIndex] = (touch.stackStartOffset + distance).coerceIn(0f, maxScroll)
        }
    }

    private fun settleBackspaceDeletionPreview() {
        if (backspacePreviewText.isNullOrEmpty()) return
        backspacePreviewSettled = true
        longPressHandler.removeCallbacks(hideBackspacePreviewRunnable)
        longPressHandler.postDelayed(hideBackspacePreviewRunnable, backspacePreviewDurationMs)
    }

    private fun handleSpaceCursorDrag(touch: KeyTouch, pointerId: Int, x: Float): Boolean {
        val tracker = touch.cursorGesture ?: return false
        if (hasActiveComposition()) {
            touch.cursorGesture = null
            return false
        }
        val update = tracker.update(x)
        if (!update.active) return false
        touch.longPressConsumed = true
        stopLongPressAndRepeat(pointerId)
        val command = KeyCommand.edit(if (update.stepDelta < 0) "cursorLeft" else "cursorRight")
        repeat(abs(update.stepDelta)) {
            listener?.onKeyCommand(command)
        }
        return true
    }

    private fun retargetKeyIfNeeded(pointerId: Int, touch: KeyTouch, x: Float, y: Float, eventTime: Long): Boolean {
        if (!isCharacterKey(touch.originKey.spec) || !isCharacterKey(touch.key.spec)) return false
        if (hasHorizontalSwipe(touch.originKey.spec)) return false
        val hysteresis = dp(KeytaoImeInteractionTuning.SLIDE_RETARGET_HYSTERESIS_DP)
        val retainedRect = RectF(touch.key.rect).apply { inset(-hysteresis, -hysteresis) }
        if (retainedRect.contains(x, y)) return false
        val targetIndex = findKeyIndex(x, y) ?: return false
        if (targetIndex == touch.keyIndex) return false
        val target = keyRects[targetIndex]
        if (!isCharacterKey(target.spec)) return false
        touch.alternatePanel = null
        moveKeyTouch(touch, target, targetIndex, x, y, eventTime)
        registerLongPress(pointerId, touch)
        return true
    }

    // The only place a live touch changes key: its press feedback must move with it.
    private fun moveKeyTouch(touch: KeyTouch, key: KeyRect, keyIndex: Int, x: Float, y: Float, eventTime: Long) {
        releaseKeyFeedback(touch, eventTime)
        touch.key = key
        touch.keyIndex = keyIndex
        pressKeyFeedback(touch, x, y, eventTime, touchDown = false)
    }

    private fun activateKey(
        key: KeyRect,
        deltaX: Float = 0f,
        deltaY: Float = 0f,
        feedbackAlreadyDelivered: Boolean = false,
        touch: KeyTouch? = null,
    ) {
        val raw = resolveCommand(key.spec, deltaX, deltaY) ?: return
        val command = normalizeDispatchedKeyCommand(raw, isBackspaceKey(key.spec))
        activateResolvedKeyCommand(command, feedbackAlreadyDelivered, touch)
    }

    private fun activateKeyForDirection(key: KeyRect, direction: SwipeDirection) {
        val raw = resolveCommandForDirection(key.spec, direction) ?: return
        val command = normalizeDispatchedKeyCommand(raw, isBackspaceKey(key.spec))
        activateResolvedKeyCommand(command, feedbackAlreadyDelivered = false, touch = null)
    }

    private fun activateResolvedKeyCommand(
        command: KeyCommand,
        feedbackAlreadyDelivered: Boolean,
        touch: KeyTouch?,
    ) {
        if (!feedbackAlreadyDelivered) {
            performConfiguredHaptic(soundEffect = keySoundEffect(command))
        } else if (isConfirmationCommand(command)) {
            performConfiguredSelectionFeedback(playSound = false)
        }
        dispatchKeyCommand(command)
        showKeyCommandOverlay(command, touch)
    }

    private fun currentPressFxTouch(touch: KeyTouch): KeyTouch? {
        val fx = touch.pressFxOwner ?: return null
        return touch.takeIf { fx === pressFx && it.pressFxGeneration == fx.state.generation }
    }

    private fun showKeyCommandOverlay(command: KeyCommand, touch: KeyTouch?) {
        val fx = touch?.pressFxOwner ?: return
        val style = touch.pressFxStyle ?: return
        // Dispatch can rebuild the key layout while leaving the overlay's view coordinates valid.
        if (fx !== pressFx || touch.pressFxLifecycleGeneration != fx.lifecycleGeneration || candidatePanelExpanded ||
            windowVisibility != VISIBLE || !isShown || width != touch.pressFxWidth || height != touch.pressFxHeight
        ) return
        val isEditSign = KeytaoEditIcons.previewEditSignText(touch.key.spec.label, touch.key.spec, command) != null
        if (!command.isTextInputCommand() && !isEditSign) return
        val overlay = KeytaoPressOverlay.parse(style.pressOverlay)?.takeIf { it.usesGlyph } ?: return
        val resolved = if (isEditSign) {
            KeytaoEditIcons.resolveKeySignDraw(
                text = touch.key.spec.label,
                key = touch.key.spec,
                hasIconFont = iconPaint.typeface != null,
                command = command,
            )
        } else {
            null
        }
        val glyph = resolved?.text ?: previewLabelForDirection(
            key = touch.key.spec,
            direction = touchSwipeDirection(touch, touch.currentX, touch.currentY),
            command = command,
            displayLabel = displayLabel(touch.key.spec),
            english = isEnglishMode,
        ).takeIf { it.isNotEmpty() } ?: command.value ?: return
        val barHeight = if (overlay == KeytaoPressOverlay.CHAR_FLY) {
            if (voiceState != KeytaoVoiceInput.State.IDLE ||
                candidateBarContent() == CandidateBarContent.FULL_HEIGHT_SYMBOL_KEYBOARD
            ) return
            minOf(height.toFloat(), dp(config.candidateBarHeightDp))
        } else {
            0f
        }
        fx.spawnOverlay(
            overlay, style, touch.key.rect, touch.currentX, touch.currentY,
            SystemClock.uptimeMillis(), touch.pressFxSeed, glyph, barHeight,
            useIconFont = resolved?.useIconFont == true,
        )
    }

    private fun dispatchKeyCommand(command: KeyCommand) {
        if (shouldCommitHandwritingBeforeCommand(command) &&
            listener?.onBeforeHandwritingKeyAction { executeKeyCommandNow(command) } == true
        ) {
            return
        }
        executeKeyCommandNow(command)
    }

    private fun executeKeyCommandNow(command: KeyCommand) {
        rememberRecentEmoji(command)
        clearRecentClipboardSuggestionForCommand(command)
        if (command.type == KeyCommandTypes.KEYBOARD_MODE) {
            setKeyboardLayer(command.value)
            return
        }
        if (handlePanelCommand(command)) return
        listener?.onKeyCommand(command)
        clearOneShotShiftAfter(command)
    }

    internal fun clearActiveKeyTouches() {
        activeKeyTouches.values
            .filter { it.backspaceGestureConsumed && usesSelectionBackspaceGesture() }
            .forEach { listener?.onKeyCommand(backspaceGestureCommand("cancelSelection")) }
        stopLongPressAndRepeat()
        if (pressFx != null) {
            val now = SystemClock.uptimeMillis()
            for (touch in activeKeyTouches.values) {
                if (touch.pressFxOwner != null) releaseKeyFeedback(touch, now)
            }
        } else {
            activeKeyTouches.values.map { it.keyIndex }.distinct().forEach { index ->
                animateKeyPress(index, pressed = false)
            }
        }
        activeKeyTouches.clear()
        alternatePanelTapTracker.clear()
        chordTouches.releaseAll().forEach { event -> listener?.onChordKey(event.text, event.released) }
    }

    internal fun releaseChordTouches() {
        chordTouches.releaseAll { pointerId -> cancelKeyTouch(pointerId) }
            .forEach { event -> listener?.onChordKey(event.text, event.released) }
    }

    private fun cancelKeyTouch(pointerId: Int?) {
        val resolvedPointerId = pointerId ?: return
        stopLongPressAndRepeat(resolvedPointerId)
        alternatePanelTapTracker.clearForPointer(resolvedPointerId)
        val touch = activeKeyTouches.finish(resolvedPointerId) ?: return
        if (touch.backspaceGestureConsumed && usesSelectionBackspaceGesture()) {
            listener?.onKeyCommand(backspaceGestureCommand("cancelSelection"))
        }
        releaseKeyFeedback(touch)
        chordTouches.finish(resolvedPointerId)?.let { event -> listener?.onChordKey(event.text, event.released) }
    }

    private fun stopLongPressAndRepeat(pointerId: Int? = null) {
        if (pointerId == null) {
            longPressHandler.removeCallbacks(toolbarLongPressRunnable)
            activeKeyTouches.cancelAllLongPress()
        } else {
            activeKeyTouches.cancelLongPress(pointerId)
        }
        if (pointerId == null) {
            repeatRunnablesByPointerId.values.toList().forEach(longPressHandler::removeCallbacks)
            repeatRunnablesByPointerId.clear()
        } else {
            repeatRunnablesByPointerId.remove(pointerId)?.let(longPressHandler::removeCallbacks)
        }
    }

    private fun isRepeatableKey(key: KeySpec): Boolean {
        val command = actionForMode(key)
        return command.type == KeyCommandTypes.BACKSPACE ||
            (command.type == KeyCommandTypes.EDIT && command.value in repeatableEditVerbs)
    }

    private fun isCharacterKey(key: KeySpec): Boolean {
        if (key.stack.isNotEmpty()) return false
        return actionForMode(key).type in setOf(
            KeyCommandTypes.INPUT,
            KeyCommandTypes.DIRECT_INPUT,
            KeyCommandTypes.RIME_INPUT,
        )
    }

    private fun handleBackspaceDrag(
        touch: KeyTouch,
        pointerId: Int,
        x: Float,
        y: Float,
        final: Boolean = false,
    ): Boolean {
        if (!isBackspaceKey(touch.key.spec)) return false
        val deltaX = x - touch.downX
        val deltaY = y - touch.downY
        val threshold = max(dp(8f), dp(config.swipeThresholdDp) * 0.65f)
        if (usesSelectionBackspaceGesture() && touch.backspaceGestureConsumed && abs(deltaX) <= threshold) {
            if (!final) {
                BackspaceGesturePolicy.dragCommand(
                    mode = BackspaceGestureMode.SELECT_THEN_DELETE,
                    currentUnits = touch.backspaceGestureUnits,
                    requestedUnits = 0,
                    maximumUnits = maxBackspaceGestureUnitsPerGesture,
                )?.let { command ->
                    listener?.onKeyCommand(backspaceGestureCommand(command.action, command.count))
                }
            }
            touch.backspaceGestureUnits = 0
            return true
        }
        if (abs(deltaX) <= threshold || abs(deltaX) <= abs(deltaY) * 0.75f) {
            return false
        }

        val firstDragUpdate = !touch.backspaceGestureConsumed
        stopLongPressAndRepeat(pointerId)
        touch.longPressConsumed = true
        touch.backspaceGestureConsumed = true

        val stepWidth = max(dp(8f), touch.key.rect.width() * 0.22f)
        val moved = max(0f, abs(deltaX) - threshold)
        val stepCount = max(1, (moved / stepWidth).toInt() + 1)
        val requestedUnits = if (deltaX < 0f) stepCount else -stepCount
        val targetUnits = if (usesSelectionBackspaceGesture()) {
            requestedUnits.coerceIn(0, maxBackspaceGestureUnitsPerGesture)
        } else {
            requestedUnits.coerceIn(-maxBackspaceGestureUnitsPerGesture, maxBackspaceGestureUnitsPerGesture)
        }
        val command = BackspaceGesturePolicy.dragCommand(
            mode = backspaceGestureMode(),
            currentUnits = touch.backspaceGestureUnits,
            requestedUnits = targetUnits,
            maximumUnits = maxBackspaceGestureUnitsPerGesture,
        )
        if (command == null) {
            if (firstDragUpdate) {
                listener?.onKeyCommand(backspaceGestureCommand("preview"))
            }
            return true
        }
        listener?.onKeyCommand(backspaceGestureCommand(command.action, command.count))
        touch.backspaceGestureUnits = targetUnits
        if (!final) performConfiguredHaptic(soundEffect = AudioManager.FX_KEYPRESS_DELETE)
        return true
    }

    private fun handleBackspaceRelease(touch: KeyTouch, x: Float, y: Float): Boolean {
        if (!isBackspaceKey(touch.key.spec) || touch.backspaceGestureConsumed) return false
        val deltaX = x - touch.downX
        val deltaY = y - touch.downY
        val threshold = max(dp(12f), dp(config.swipeThresholdDp))
        if (abs(deltaY) <= threshold || abs(deltaY) <= abs(deltaX) * 1.1f) {
            return false
        }

        val explicitSwipe = if (deltaY < 0f) touch.key.spec.swipeUp else touch.key.spec.swipeDown
        if (explicitSwipe != null) {
            val normalized = normalizeDispatchedKeyCommand(applyShift(explicitSwipe), isBackspaceKey = true)
            dispatchKeyCommand(normalized)
            performConfiguredHaptic(strong = true, soundEffect = keySoundEffect(normalized))
            return true
        }
        listener?.onKeyCommand(backspaceGestureCommand(if (deltaY < 0f) "deleteAll" else "restoreAll"))
        performConfiguredHaptic(strong = true, soundEffect = AudioManager.FX_KEYPRESS_DELETE)
        return true
    }

    private fun backspaceGestureCommand(action: String, count: Int = 1): KeyCommand {
        return KeyCommand(KeyCommandTypes.BACKSPACE_GESTURE, action, count.coerceAtLeast(1).toString())
    }

    private fun backspaceGestureMode(): BackspaceGestureMode {
        return if (textRecallAllowed) {
            BackspaceGestureMode.fromSetting(config.backspaceGestureMode)
        } else {
            BackspaceGestureMode.IMMEDIATE
        }
    }

    private fun usesSelectionBackspaceGesture(): Boolean {
        return backspaceGestureMode() == BackspaceGestureMode.SELECT_THEN_DELETE
    }

    private fun inlineCandidateItems(): List<CandidateDrawItem> {
        if (handwritingCandidates.isNotEmpty()) {
            return handwritingCandidates.mapIndexed { index, candidate ->
                CandidateDrawItem(
                    index = index,
                    label = theme.candidateLabel(index),
                    text = candidate.text,
                    comment = null,
                    selected = index == handwritingSelectedIndex,
                    global = false,
                )
            }
        }
        if (state.candidatePanel.candidates.isNotEmpty()) {
            return state.candidatePanel.candidates.map { candidate ->
                CandidateDrawItem(
                    index = candidate.index,
                    label = theme.candidateLabel(candidate.label),
                    text = candidate.text,
                    comment = candidate.comment,
                    selected = candidate.selected,
                )
            }
        }
        return emptyList()
    }

    private fun activateInlineCandidate(candidate: CandidateRect) {
        performConfiguredSelectionFeedback()
        candidate.command?.let(::dispatchKeyCommand)
            ?: if (handwritingCandidates.isNotEmpty()) {
                listener?.onHandwritingCandidateSelected(candidate.pageIndex)
            } else {
                listener?.onCandidate(candidate.index, candidate.global)
            }
    }

    private fun isBackspaceKey(key: KeySpec): Boolean {
        return actionForMode(key).type == KeyCommandTypes.BACKSPACE
    }

    private fun isSpaceKey(key: KeySpec): Boolean {
        return actionForMode(key).type == KeyCommandTypes.SPACE
    }

    private fun hasActiveComposition(): Boolean {
        return state.hasComposition ||
            !state.candidatePanel.preedit.isNullOrEmpty() ||
            state.candidatePanel.candidates.isNotEmpty()
    }

    private fun startRepeatingKey(pointerId: Int, key: KeyRect) {
        val repeatingKeyIndex = activeKeyTouches[pointerId]?.keyIndex ?: return
        repeatRunnablesByPointerId.remove(pointerId)?.let(longPressHandler::removeCallbacks)
        lateinit var repeatRunnable: Runnable
        repeatRunnable = Runnable {
            val touch = activeKeyTouches[pointerId]
            if (
                repeatRunnablesByPointerId[pointerId] !== repeatRunnable ||
                touch == null ||
                touch.keyIndex != repeatingKeyIndex ||
                touch.backspaceGestureConsumed
            ) {
                stopLongPressAndRepeat(pointerId)
                return@Runnable
            }
            dispatchRepeatedKey(touch, key)
            val intervalMs = if (isBackspaceKey(touch.key.spec)) {
                backspaceRepeatProfile().intervalMs
            } else {
                KeytaoImeInteractionTuning.REPEATABLE_EDIT_INTERVAL_MS
            }
            longPressHandler.postDelayed(repeatRunnable, intervalMs)
        }
        repeatRunnablesByPointerId[pointerId] = repeatRunnable
        repeatRunnable.run()
    }

    private fun dispatchRepeatedKey(touch: KeyTouch, key: KeyRect) {
        val holdDurationMs = (SystemClock.uptimeMillis() - touch.downTimeMs).coerceAtLeast(0L)
        val command = if (
            isBackspaceKey(key.spec) &&
            BackspaceRepeatPolicy(backspaceRepeatProfile()).granularityAt(holdDurationMs) == BackspaceDeletionGranularity.SEGMENT
        ) {
            backspaceGestureCommand("deleteSegment")
        } else {
            resolveCommand(key.spec, 0f, 0f) ?: return
        }
        performConfiguredHaptic(soundEffect = keySoundEffect(command))
        clearRecentClipboardSuggestionForCommand(command)
        listener?.onKeyCommand(command)
    }

    private fun backspaceRepeatProfile(): BackspaceRepeatProfile {
        return KeytaoImeInteractionTuning.backspaceProfile(DeleteSpeed.fromSetting(config.deleteSpeed))
    }

    private fun findKey(x: Float, y: Float): KeyRect? = findKeyIndex(x, y)?.let { keyHitLayout.items.getOrNull(it) }

    private fun keySurfaceTop(): Float {
        return if (emojiSearchQuery != null && !searchStripViewport.isEmpty) {
            val stripLayout = keyboardLayoutCache?.searchStripLayout
            if (stripLayout != null) {
                min(searchStripViewport.bottom, stripLayout.letterStartY - stripLayout.letterRowGap * 0.5f)
            } else {
                searchStripViewport.bottom
            }
        } else {
            keyboardTop()
        }
    }

    private fun keyTouchSurface(): KeyTouchSurface = KeyTouchSurface(
        left = 0f,
        top = keySurfaceTop(),
        right = width.toFloat(),
        bottom = keyboardBottom(),
    )

    private fun currentKeyHitBoxes(): List<KeyHitBox> {
        val items = keyHitLayout.items
        val cache = keyboardLayoutCache
        return if (cache != null && cache.keys === items) {
            cache.hitBoxes
        } else {
            items.map { it.hitBox }
        }
    }

    private fun resolveSearchStripTouchAt(x: Float, y: Float): KeytaoSearchStripHit {
        val stripLayout = keyboardLayoutCache?.searchStripLayout
            ?: return KeytaoSearchStripHit(KeytaoSearchStripHitKind.EMPTY, null)
        val stripBoxes = searchStripItems.map { item ->
            KeyHitBox(item.rect.left, item.rect.top, item.rect.right, item.rect.bottom)
        }
        return KeytaoPageLayout.resolveSearchStripTouch(
            x = x,
            y = y,
            stripBoxes = stripBoxes,
            stripViewportLeft = searchStripViewport.left,
            stripViewportTop = searchStripViewport.top,
            stripViewportRight = searchStripViewport.right,
            stripViewportBottom = searchStripViewport.bottom,
            outerLeft = 0f,
            outerRight = width.toFloat(),
            letterStartY = stripLayout.letterStartY,
            letterRowGap = stripLayout.letterRowGap,
            keyBoxes = currentKeyHitBoxes(),
            keySurfaceBottom = keyboardBottom(),
        )
    }

    private fun findSearchStripItem(x: Float, y: Float): SearchStripItem? {
        if (searchStripItems.isEmpty() || searchStripViewport.isEmpty) return null
        val surface = KeyTouchSurface(
            left = 0f,
            top = searchStripViewport.top,
            right = width.toFloat(),
            bottom = searchStripViewport.bottom,
        )
        val boxes = searchStripItems.map { item ->
            KeyHitBox(item.rect.left, item.rect.top, item.rect.right, item.rect.bottom)
        }
        val index = KeytaoPageLayout.findBoundedCellIndex(
            x = x,
            y = y,
            boxes = boxes,
            contentLeft = searchStripViewport.left,
            contentRight = searchStripViewport.right,
            surface = surface,
        ) ?: return null
        return searchStripItems[index]
    }

    private fun findKeyIndex(x: Float, y: Float): Int? {
        val items = keyHitLayout.items
        if (items.isEmpty()) return null
        val surface = keyTouchSurface()
        if (!usesCategorizedSymbolKeyboard()) {
            return KeytaoRowLayout.findNearestKeyIndex(x, y, currentKeyHitBoxes(), surface)
        }
        if (!surface.contains(x, y)) return null
        val tabsViewport = keyboardLayoutCache?.pageTabsViewport
        val zoneIndices = ArrayList<Int>()
        val zoneBoxes = ArrayList<KeyHitBox>()
        val inPageBody = y >= keyboardScrollViewportTop && y < keyboardScrollViewportBottom
        val zoneSurface = when {
            y < keyboardScrollViewportTop -> KeyTouchSurface(0f, surface.top, surface.right, keyboardScrollViewportTop)
            inPageBody -> KeyTouchSurface(0f, keyboardScrollViewportTop, surface.right, keyboardScrollViewportBottom)
            else -> KeyTouchSurface(0f, keyboardScrollViewportBottom, surface.right, surface.bottom)
        }
        for (index in items.indices) {
            val key = items[index]
            val rect = key.rect
            val box = when {
                y < keyboardScrollViewportTop -> when (key.role) {
                    KeyVisualRole.TAB_ACTION -> key.hitBox
                    KeyVisualRole.TAB_ITEM -> {
                        if (tabsViewport == null || rect.right <= tabsViewport.left || rect.left >= tabsViewport.right) {
                            null
                        } else {
                            KeyHitBox(
                                left = max(rect.left, tabsViewport.left),
                                top = rect.top,
                                right = min(rect.right, tabsViewport.right),
                                bottom = rect.bottom,
                            )
                        }
                    }
                    else -> null
                }
                inPageBody -> {
                    if (key.role == KeyVisualRole.PAGE_CELL &&
                        rect.bottom > keyboardScrollViewportTop &&
                        rect.top < keyboardScrollViewportBottom
                    ) {
                        KeyHitBox(
                            left = rect.left,
                            top = max(rect.top, keyboardScrollViewportTop),
                            right = rect.right,
                            bottom = min(rect.bottom, keyboardScrollViewportBottom),
                        )
                    } else {
                        null
                    }
                }
                else -> {
                    if (key.sticky && key.role != KeyVisualRole.TAB_ACTION && key.role != KeyVisualRole.TAB_ITEM) {
                        key.hitBox
                    } else {
                        null
                    }
                }
            }
            if (box != null) {
                zoneIndices.add(index)
                zoneBoxes.add(box)
            }
        }
        val localIndex = if (inPageBody) {
            val outer = keyboardOuterInset()
            KeytaoPageLayout.findBoundedCellIndex(
                x = x,
                y = y,
                boxes = zoneBoxes,
                contentLeft = outer,
                contentRight = (width - outer).coerceAtLeast(outer),
                surface = zoneSurface,
            )
        } else {
            KeytaoRowLayout.findNearestKeyIndex(x, y, zoneBoxes, zoneSurface)
        } ?: return null
        return zoneIndices[localIndex]
    }

    private fun isInKeyTouchArea(
        keyIndex: Int,
        key: KeyRect,
        x: Float,
        y: Float,
        capSlopPx: Float = 0f,
    ): Boolean {
        val surface = keyTouchSurface()
        if (!usesCategorizedSymbolKeyboard()) {
            return KeytaoRowLayout.isInKeyTouchArea(
                keyIndex = keyIndex,
                x = x,
                y = y,
                boxes = currentKeyHitBoxes(),
                surface = surface,
                capSlopPx = capSlopPx,
            )
        }
        val zoneSurface = when (key.role) {
            KeyVisualRole.TAB_ACTION, KeyVisualRole.TAB_ITEM ->
                KeyTouchSurface(0f, surface.top, surface.right, keyboardScrollViewportTop)
            KeyVisualRole.PAGE_CELL ->
                KeyTouchSurface(0f, keyboardScrollViewportTop, surface.right, keyboardScrollViewportBottom)
            else ->
                KeyTouchSurface(0f, keyboardScrollViewportBottom, surface.right, surface.bottom)
        }
        if (!zoneSurface.contains(x, y)) return false
        val inCap = if (capSlopPx > 0f) {
            key.hitBox.containsExpanded(x, y, capSlopPx)
        } else {
            key.hitBox.contains(x, y)
        }
        if (inCap) return true
        return findKeyIndex(x, y) == keyIndex
    }

    private fun findCandidate(x: Float, y: Float): CandidateRect? {
        return candidateRects.firstOrNull { it.rect.contains(x, y) }
    }

    private fun findExpandedCandidate(x: Float, y: Float): CandidateRect? {
        return expandedCandidateRects.firstOrNull { it.rect.contains(x, y) }
    }

    private fun findClipboardDelete(x: Float, y: Float): ClipboardDeleteRect? {
        return clipboardDeleteRects.firstOrNull { it.rect.contains(x, y) }
    }

    private fun findToolbar(x: Float, y: Float): ToolbarRect? {
        if (candidateBarContent() == CandidateBarContent.CLIPBOARD_SUGGESTION) {
            toolbarRects.firstOrNull { it.fixedButton && it.rect.contains(x, y) }?.let { return it }
            if (!clipboardSuggestionViewport.contains(x, y)) return null
            return toolbarRects.firstOrNull { it.suggestionChip != null && it.rect.contains(x, y) }
        }
        return toolbarRects.firstOrNull { it.rect.contains(x, y) }
    }

    private fun shouldAcceptKeyRelease(touch: KeyTouch, x: Float, y: Float): Boolean {
        val key = touch.key
        val composingSpace = isSpaceKey(key.spec) && hasActiveComposition()
        val capSlop = dp(KeytaoImeInteractionTuning.SLIDE_RETARGET_HYSTERESIS_DP)
        val horizontalSwipeEnabled = touch.keyIndex == touch.originKeyIndex && hasHorizontalSwipe(touch.originKey.spec)
        if (!usesCategorizedSymbolKeyboard()) {
            return KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = touch.keyIndex,
                x = x,
                y = y,
                downX = touch.downX,
                downY = touch.downY,
                originKeyWidthPx = touch.originKey.rect.width(),
                swipeDirection = touchSwipeDirection(touch, x, y),
                composingSpace = composingSpace,
                boxes = currentKeyHitBoxes(),
                surface = keyTouchSurface(),
                capSlopPx = capSlop,
                minVerticalSwipeHorizontalLimitPx = touchSlop * 2f,
                horizontalSwipeEnabled = horizontalSwipeEnabled,
            )
        }
        if (composingSpace) return true
        if (isInKeyTouchArea(touch.keyIndex, key, x, y, capSlop)) return true
        when (touchSwipeDirection(touch, x, y)) {
            SwipeDirection.LEFT, SwipeDirection.RIGHT -> return true
            SwipeDirection.TAP -> return horizontalSwipeEnabled
            else -> Unit
        }
        return acceptsVerticalSwipeRelease(
            dxPx = x - touch.downX,
            dyPx = y - touch.downY,
            keyWidthPx = touch.originKey.rect.width(),
            minHorizontalLimitPx = touchSlop * 2f,
        )
    }

    private fun resolvedKeyStyle(
        key: KeySpec,
        command: KeyCommand = actionForMode(key),
        group: KeyGroupStyle? = null,
        groupName: String? = key.group,
    ): KeytaoKeyStyle {
        val resolvedGroup = group ?: groupName?.let { config.keyGroups[it]?.resolve(theme.isDark) }
        return theme.keyStyle(
            command.type,
            key.style == "accent",
            isActiveKey(command),
            isShiftKeyHighlighted(),
            group,
            key.row.takeIf { keyboardLayer == "letters" && command.type != KeyCommandTypes.SHIFT },
            valueForMode(key),
            functionFallback = isSemanticFunctionGroup(groupName, resolvedGroup),
        )
    }

    private fun keyShadowLayers(
        style: KeytaoKeyStyle,
        pressAmount: Float,
        sinkAmount: Float = 0f,
    ): List<ShadowLayer> {
        val blur = if (Build.VERSION.SDK_INT >= 28) dp(style.shadowBlur) else 0f
        val color = if (pressAmount > 0f) style.pressedShadowColor ?: style.shadowColor else style.shadowColor
        val hardSink = sinkAmount > 0f && style.shadowBlur == 0f && style.shadowOffsetY > 0f
        val rawOffsetX = if (hardSink) style.shadowOffsetX * (1f - sinkAmount) else style.shadowOffsetX
        val rawOffsetY = if (hardSink) style.shadowOffsetY * (1f - sinkAmount) else style.shadowOffsetY
        val shadow = (!hardSink || sinkAmount < 0.999f) &&
            (rawOffsetX != 0f || rawOffsetY != 0f || blur != 0f) && color.alpha != 0
        // The highlight sits on a raised key only: pressAmount > 0 means the key swaps to its pressed colours.
        val highlightBlur = if (Build.VERSION.SDK_INT >= 28) dp(style.highlightBlur) else 0f
        val highlight = style.highlightColor?.takeIf {
            pressAmount <= 0f && it.alpha != 0 &&
                (style.highlightOffsetX != 0f || style.highlightOffsetY != 0f || highlightBlur != 0f)
        }
        // The caller consumes the layers immediately in the synchronous draw path.
        if (shadow) {
            keyShadow.color = color.toArgb()
            keyShadow.offsetX = dp(rawOffsetX)
            keyShadow.offsetY = dp(rawOffsetY)
            keyShadow.blur = blur
        }
        if (highlight == null) return if (shadow) shadowLayers else emptyList()
        keyHighlight.color = highlight.toArgb()
        keyHighlight.offsetX = dp(style.highlightOffsetX)
        keyHighlight.offsetY = dp(style.highlightOffsetY)
        keyHighlight.blur = highlightBlur
        return if (shadow) highlightShadowLayers else highlightLayers
    }

    private fun keyShadowLayers(
        style: KeytaoKeyStyle,
        pressAmount: Float,
        fx: KeytaoPressFx,
        slot: KeytaoPressSlots.Slot,
    ): List<ShadowLayer> = fx.shadowLayers(keyShadowLayers(style, pressAmount, slot.sinkAmount), slot)

    private fun drawShadowLayers(canvas: Canvas, rect: RectF, radius: Float, layers: List<ShadowLayer>) {
        if (layers.isEmpty()) return
        shadowCutout.rewind()
        shadowCutout.addRoundRect(rect, radius, radius, Path.Direction.CW)
        val saveCount = canvas.save()
        try {
            @Suppress("DEPRECATION")
            canvas.clipPath(shadowCutout, Region.Op.DIFFERENCE)
            paint.style = Paint.Style.FILL
            for (index in layers.indices) {
                val layer = layers[index]
                shadowRect.set(rect)
                shadowRect.offset(layer.offsetX, layer.offsetY)
                paint.color = layer.color
                paint.maskFilter = layer.filter ?: if (layer.blur > 0f) {
                    shadowBlurFilters.getOrPut(layer.blur) { BlurMaskFilter(layer.blur, BlurMaskFilter.Blur.NORMAL) }
                } else {
                    null
                }
                canvas.drawRoundRect(shadowRect, radius, radius, paint)
            }
        } finally {
            paint.maskFilter = null
            paint.shader = null
            canvas.restoreToCount(saveCount)
        }
    }

    private fun drawKeyShadow(
        canvas: Canvas,
        rect: RectF,
        style: KeytaoKeyStyle,
        pressAmount: Float,
        sinkAmount: Float = 0f,
        cornerRadiusDp: Float = style.cornerRadius,
    ) {
        val radius = clampedCornerRadius(dp(cornerRadiusDp), rect.width(), rect.height())
        drawShadowLayers(canvas, rect, radius, keyShadowLayers(style, pressAmount, sinkAmount))
    }

    private fun drawSurfaceShadow(
        canvas: Canvas,
        rect: RectF,
        pressed: Boolean = false,
        cornerRadiusDp: Float = theme.key.cornerRadius,
    ) {
        drawKeyShadow(canvas, rect, theme.key, pressAmount = if (pressed) 1f else 0f, sinkAmount = 0f, cornerRadiusDp = cornerRadiusDp)
    }

    private fun drawKeyOutline(canvas: Canvas, rect: RectF, style: KeytaoKeyStyle, scratch: RectF? = null) {
        val borderWidth = dp(style.borderWidth)
        if (borderWidth <= 0f) return
        val outline = (scratch?.apply { set(rect) } ?: RectF(rect)).apply { inset(borderWidth / 2f, borderWidth / 2f) }
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = borderWidth
        paint.color = style.borderColor.toArgb()
        val radius = clampedCornerRadius(dp(style.cornerRadius), outline.width(), outline.height())
        canvas.drawRoundRect(outline, radius, radius, paint)
    }

    private fun keyBackgroundColor(key: KeySpec? = null): Int =
        (key?.let { resolvedKeyStyle(it) } ?: theme.key).background.toArgb()

    private fun keyForegroundColor(style: KeytaoKeyStyle, pressProgress: Float): Int {
        return (if (pressProgress > 0f) style.pressedForeground else style.foreground).toArgb()
    }

    private fun isToolbarPressed(item: ToolbarRect): Boolean {
        return pressedToolbar?.label == item.label && pressedToolbar?.command == item.command
    }

    private fun clearRecentClipboardSuggestionForCommand(command: KeyCommand) {
        if (command.type == KeyCommandTypes.SHIFT) return
        if (command.type == KeyCommandTypes.PANEL &&
            (command.value?.startsWith("pasteSuggestion:") == true ||
                command.value?.startsWith("pasteSuggestionMedia:") == true)
        ) {
            return
        }
        clearRecentClipboardSuggestion()
    }

    private fun panelBackgroundColor(): Int = theme.keyboard.themeColor("background").toArgb()

    private fun statusMessageColor(): Int = theme.candidateBar.themeColor("foreground").toArgb()

    private fun keyboardHorizontalGap(): Float {
        return dp(config.horizontalGapDp)
    }

    private fun keyboardVerticalGap(): Float {
        return dp(config.verticalGapDp)
    }

    private fun keyRowSpan(key: KeySpec): Int {
        return key.rowSpan.coerceIn(1, 8)
    }

    private fun keyboardOuterInset(): Float {
        return dp(config.outerInsetDp)
    }

    private fun keyboardRowShouldFillWidth(
        row: List<KeySpec>,
        rowIndex: Int,
        rows: List<List<KeySpec>>,
        hasActiveLeadingSpans: Boolean = false,
    ): Boolean {
        if (keyboardLayer != "letters") return true
        if (rowIndex == 0 || rowIndex == rows.lastIndex) return true
        if (hasActiveLeadingSpans || row.any { keyRowSpan(it) > 1 }) return true
        if (row.size <= 5) return true
        return row.any { key ->
            val type = actionForMode(key).type
            type == KeyCommandTypes.SHIFT || type == KeyCommandTypes.BACKSPACE
        }
    }

    private fun textBaselineOffset(paint: Paint): Float {
        return KeytaoInkText.centeredBaselineOffset(paint)
    }

    private fun fitTextSize(
        desiredSizePx: Float,
        boxHeightPx: Float,
        paint: Paint = textPaint,
        maxFillRatio: Float = 0.86f,
    ): InkFittedText = KeytaoInkText.fitInBox(paint, desiredSizePx, boxHeightPx, maxFillRatio)

    /**
     * Key feedback has to follow the system switches, not only our own config:
     * "touch vibration" and "keypress sound" in Settings apply to every keyboard,
     * and a raw `Vibrator.vibrate` runs with USAGE_UNKNOWN, which bypasses them.
     */
    private fun performConfiguredHaptic(
        strong: Boolean = false,
        soundEffect: Int = AudioManager.FX_KEYPRESS_STANDARD,
        playSound: Boolean = true,
        hapticConstant: Int = if (strong) HapticFeedbackConstants.LONG_PRESS else HapticFeedbackConstants.KEYBOARD_RELEASE,
    ) {
        // Dispatch audio immediately before vibration: AudioFlinger FastMixer (~10–15ms)
        // has slightly higher pipeline latency than the linear motor (~6–10ms), so firing
        // audio first aligns perceived sound and haptic click tightly together.
        if (playSound) {
            playConfiguredKeySound(soundEffect)
        }
        performConfiguredVibration(strong, hapticConstant)
        maybeRefreshFeedbackSystemStateInBackground()
    }

    private fun performConfiguredKeyPress(command: KeyCommand) {
        performConfiguredHaptic(
            soundEffect = keySoundEffect(command),
            hapticConstant = HapticFeedbackConstants.KEYBOARD_PRESS,
        )
    }

    private fun performConfiguredSelectionFeedback(playSound: Boolean = true) {
        performConfiguredHaptic(
            strong = true,
            playSound = playSound,
            hapticConstant = HapticFeedbackConstants.LONG_PRESS,
        )
    }

    private fun performConfiguredVibration(strong: Boolean, hapticConstant: Int) {
        if (!config.hapticsEnabled || !cachedSystemHapticsEnabled) {
            return
        }
        val deviceVibrator = vibrator
        if (deviceVibrator == null || !deviceVibrator.hasVibrator()) {
            performHapticFeedback(hapticConstant)
            return
        }
        val scaled = (config.hapticIntensity * if (strong) 3.0f else 2.55f).roundToInt()
        val amplitude = scaled.coerceIn(1, 255)
        val durationMs = if (strong) hapticMediumDurationMs else hapticLightDurationMs
        runCatching {
            val effect = VibrationEffect.createOneShot(durationMs, amplitude)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                deviceVibrator.vibrate(
                    effect,
                    VibrationAttributes.createForUsage(VibrationAttributes.USAGE_TOUCH),
                )
            } else {
                deviceVibrator.vibrate(effect)
            }
        }
    }

    private fun cancelDeferredKeySoundWarmUp() {
        deferredKeySoundWarmUpRunnable?.let { removeCallbacks(it) }
        deferredKeySoundWarmUpRunnable = null
    }

    fun warmUpKeySoundPlayer() {
        refreshFeedbackSystemStateSync()
        customKeySoundPlayer.onKeyboardShown()
        customKeySoundPlayer.warmUp(config)
    }

    /** Runs audio/haptics warm-up off the UI thread after the first frame so opening never stalls on IPC/FUSE. */
    fun warmUpKeySoundPlayerDeferred() {
        customKeySoundPlayer.onKeyboardShown()
        cancelDeferredKeySoundWarmUp()
        val runnable = Runnable {
            deferredKeySoundWarmUpRunnable = null
            if (!isAttachedToWindow || visibility != VISIBLE) return@Runnable
            val currentConfig = config
            backgroundImageExecutor.execute {
                refreshFeedbackSystemStateSync()
                customKeySoundPlayer.warmUp(currentConfig)
            }
        }
        deferredKeySoundWarmUpRunnable = runnable
        postOnAnimation(runnable)
    }

    fun onKeyboardHidden() {
        cancelAiWidthAnimator()
        resetAiTouch(cancelled = true)
        aiSparkleAnimator?.cancel()
        aiSparkleAnimator = null
        lastHandwritingPadVisible = false
        cancelHandwritingAnimationsAndTouches()
        cancelDeferredKeySoundWarmUp()
        customKeySoundPlayer.onKeyboardHidden()
    }

    fun isHandwritingPadVisible(): Boolean = activeHandwritingPadIndex >= 0

    fun setHandwritingFullScreenMode(active: Boolean) {
        if (handwritingFullScreenMode == active) return
        handwritingFullScreenMode = active
        handwritingPendingTogglePointerId = null
        handwritingPendingTogglePointCount = 0
        handwritingBackPressed = false
        handwritingStrokePointerId = null
        handwritingIgnorePointer = false
        keyboardLayoutCache = null
        interactiveRectsDirty = true
        requestLayout()
        rebuildInteractiveRects()
        invalidate()
    }

    fun isHandwritingWritingLayerActive(): Boolean =
        keyboardLayer == "letters" && !isEnglishMode && !usesCategorizedSymbolKeyboard()

    fun isHandwritingPanelOrOverlayBlocking(): Boolean =
        candidatePanelExpanded || emojiSearchQuery != null || voiceState != KeytaoVoiceInput.State.IDLE || showCandidateStrip

    internal fun handwritingFullScreenRowContentHeightDp(targetConfig: KeytaoAndroidImeConfig = config): Float {
        val normalRows = targetConfig.rowsForLayer("letters", english = false).size.coerceAtLeast(1)
        return computeHandwritingFullScreenRowContentHeightDp(
            normalKeyboardHeightDp = targetConfig.effectiveKeyboardHeightDp,
            normalRowCount = normalRows,
            candidateBarHeightDp = targetConfig.candidateBarHeightDp.toFloat(),
            verticalGapDp = targetConfig.verticalGapDp,
            keyInsetYDp = theme.keyInsetYDp,
        )
    }

    internal fun handwritingFullScreenBottomBarHeightDp(
        targetConfig: KeytaoAndroidImeConfig = config,
        targetBottomInsetDp: Int = bottomInsetDp,
    ): Float = handwritingFullScreenRowContentHeightDp(targetConfig) + targetConfig.candidateBarHeightDp + targetBottomInsetDp

    fun syncHandwritingPadOnShow() {
        if (activeHandwritingPadIndex >= 0 || hasHandwritingLayout()) {
            syncHandwritingPadSurface()
        }
    }

    fun hasHandwritingLayout(): Boolean =
        activeHandwritingPadIndex >= 0 || configHasHandwritingLayout

    /** The writing keyboard does not use the scheme, so its space key keeps its own label. */
    private val spaceSchemaName: String
        get() = if (hasHandwritingLayout()) "" else state.schemaName

    fun hasHandwritingCandidates(): Boolean = handwritingCandidates.isNotEmpty()

    internal fun updateHandwritingUiState(next: HandwritingUiState) {
        val prev = handwritingUiState
        handwritingUiState = next
        if (next.modelState == HandwritingModelState.DOWNLOADING) {
            handwritingFadeAnimator?.cancel()
            handwritingFadeAnimator = null
            handwritingFadeAlpha = 0f
            val target = next.progress.coerceIn(0f, 1f)
            if (prev.modelState != HandwritingModelState.DOWNLOADING) {
                handwritingProgressAnimator?.cancel()
                handwritingProgressAnimator = null
                handwritingDisplayProgress = target
            } else if (abs(target - handwritingDisplayProgress) >= 0.002f) {
                animateHandwritingProgress(handwritingDisplayProgress, target)
            }
        } else if (next.modelState == HandwritingModelState.FAILED) {
            handwritingProgressAnimator?.cancel()
            handwritingProgressAnimator = null
            handwritingDisplayProgress = next.progress.coerceIn(0f, 1f)
        } else if (next.modelState == HandwritingModelState.MISSING) {
            handwritingProgressAnimator?.cancel()
            handwritingProgressAnimator = null
            handwritingFadeAnimator?.cancel()
            handwritingFadeAnimator = null
            handwritingDisplayProgress = 0f
            handwritingFadeAlpha = 0f
        } else if (next.modelState == HandwritingModelState.READY) {
            handwritingProgressAnimator?.cancel()
            handwritingProgressAnimator = null
            handwritingDisplayProgress = 1f
        }
        accessibilityTargetCache = null
        refreshAccessibilityNodes()
        invalidateHandwritingPad()
    }

    fun startHandwritingDownloadFadeOut() {
        handwritingFadeAnimator?.cancel()
        handwritingFadeAnimator = null
        if (!systemKeyAnimationsEnabled()) {
            handwritingFadeAlpha = 0f
            invalidateHandwritingPad()
            return
        }
        handwritingFadeAlpha = 1f
        handwritingFadeAnimator = ValueAnimator.ofFloat(1f, 0f).apply {
            duration = 250L
            interpolator = android.view.animation.DecelerateInterpolator()
            addUpdateListener { anim ->
                handwritingFadeAlpha = (anim.animatedValue as Float).coerceIn(0f, 1f)
                invalidateHandwritingPad()
            }
            addListener(object : android.animation.AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: android.animation.Animator) {
                    if (handwritingFadeAnimator === animation) {
                        handwritingFadeAnimator = null
                        handwritingFadeAlpha = 0f
                        invalidateHandwritingPad()
                    }
                }
            })
            start()
        }
    }

    internal fun updateHandwritingCandidates(
        candidates: List<HandwritingCandidate>,
        selectedIndex: Int,
        replaceable: Boolean,
    ) {
        val listChanged = handwritingCandidates != candidates
        handwritingCandidates = candidates
        handwritingSelectedIndex = selectedIndex.coerceIn(0, (candidates.size - 1).coerceAtLeast(0))
        handwritingReplaceable = replaceable
        if (listChanged) {
            resetCandidateScroll()
            invalidateExpandedCandidateItemsCache()
        }
        if (candidates.isEmpty() && candidatePanelExpanded && !functionPanelActive && state.candidatePanel.candidates.isEmpty()) {
            navigate(expanded = false)
            resetExpandedCandidateScroll()
        }
        interactiveRectsDirty = true
        rebuildInteractiveRects()
        invalidate()
    }

    fun clearHandwritingStrokes() {
        handwritingPendingTogglePointerId = null
        handwritingPendingTogglePointCount = 0
        handwritingStrokeBuffer.clear()
        accessibilityTargetCache = null
        invalidateHandwritingPad()
    }

    fun popHandwritingStroke() {
        if (handwritingStrokeBuffer.popLastStroke()) {
            accessibilityTargetCache = null
            invalidateHandwritingPad()
        }
    }

    fun startHandwritingStrokeAt(x: Float, y: Float) {
        if (handwritingPadDrawRect.isEmpty) return
        val wasEmpty = handwritingStrokeBuffer.isEmpty
        handwritingStrokeBuffer.resetDirty()
        handwritingStrokeBuffer.beginStroke(x, y, handwritingPadDrawRect.width(), handwritingPadDrawRect.height())
        invalidateDirtyHandwritingPadRect()
        if (wasEmpty) {
            accessibilityTargetCache = null
            invalidateHandwritingToggleButton()
        }
    }

    fun finishHandwritingActiveStrokeForWait() {
        if (handwritingPadDrawRect.isEmpty) return
        handwritingStrokeBuffer.resetDirty()
        if (handwritingStrokeBuffer.finishActiveStroke(handwritingPadDrawRect.height())) {
            invalidateDirtyHandwritingPadRect()
        }
    }

    fun ignoreActiveHandwritingPointer() {
        handwritingIgnorePointer = true
        handwritingPendingTogglePointerId = null
        handwritingPendingTogglePointCount = 0
        handwritingStrokeBuffer.discardActiveStroke()
        accessibilityTargetCache = null
        invalidateHandwritingPad()
    }

    internal fun snapshotHandwritingStrokes(): HandwritingStrokeSnapshot? {
        if (handwritingPadDrawRect.isEmpty) return null
        return handwritingStrokeBuffer.snapshotCompleted(
            areaWidth = handwritingPadDrawRect.width(),
            areaHeight = handwritingPadDrawRect.height(),
        )
    }

    private fun animateHandwritingProgress(from: Float, to: Float) {
        handwritingProgressAnimator?.cancel()
        handwritingProgressAnimator = null
        if (!systemKeyAnimationsEnabled() || abs(to - from) < 0.002f) {
            handwritingDisplayProgress = to
            invalidateHandwritingPad()
            return
        }
        handwritingProgressAnimator = ValueAnimator.ofFloat(from, to).apply {
            duration = 250L
            interpolator = android.view.animation.DecelerateInterpolator()
            addUpdateListener { anim ->
                handwritingDisplayProgress = (anim.animatedValue as Float).coerceIn(0f, 1f)
                invalidateHandwritingPad()
            }
            addListener(object : android.animation.AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: android.animation.Animator) {
                    if (handwritingProgressAnimator === animation) {
                        handwritingProgressAnimator = null
                        handwritingDisplayProgress = to
                        invalidateHandwritingPad()
                    }
                }
            })
            start()
        }
    }

    private fun cancelHandwritingAnimationsAndTouches() {
        handwritingProgressAnimator?.cancel()
        handwritingProgressAnimator = null
        handwritingFadeAnimator?.cancel()
        handwritingFadeAnimator = null
        handwritingFadeAlpha = 0f
        handwritingStrokePointerId = null
        handwritingIgnorePointer = false
        handwritingDownloadPointerId = null
        handwritingDownloadButtonPressed = false
        handwritingPendingTogglePointerId = null
        handwritingPendingTogglePointCount = 0
        handwritingBackPressed = false
        updateHandwritingGestureExclusion(null)
    }

    private fun handwritingCandidateSignature(): String {
        if (handwritingCandidates.isEmpty()) return ""
        return buildString {
            append("hw:")
            append(handwritingSelectedIndex)
            append(':')
            append(if (handwritingReplaceable) '1' else '0')
            for (c in handwritingCandidates) {
                append('|').append(c.text)
            }
        }
    }

    private fun effectiveInlineCandidateSignature(): String =
        if (handwritingCandidates.isNotEmpty()) handwritingCandidateSignature() else candidateSignature

    private fun shouldCommitHandwritingBeforeCommand(command: KeyCommand): Boolean =
        shouldCommitHandwritingBeforeCommand(command, handwritingFullScreenMode)

    private fun syncHandwritingPadSurface() {
        if (!handwritingFullScreenMode &&
            !configHasHandwritingLayout &&
            activeHandwritingPadIndex < 0 &&
            !lastHandwritingPadVisible
        ) {
            if (lastHandwritingSurfaceSignature.isNotEmpty()) {
                lastHandwritingSurfaceSignature = ""
                listener?.onHandwritingSurfaceContextChanged()
            }
            return
        }
        val visible = !handwritingFullScreenMode &&
            !candidatePanelExpanded &&
            !showCandidateStrip &&
            emojiSearchQuery == null &&
            voiceState == KeytaoVoiceInput.State.IDLE &&
            !usesCategorizedSymbolKeyboard()
        val firstPadIndex = if (visible) {
            keyRects.indexOfFirst { it.spec.action.type == KeyCommandTypes.HANDWRITING }
        } else {
            -1
        }
        activeHandwritingPadIndex = firstPadIndex
        val padVisible = firstPadIndex >= 0
        if (padVisible) {
            val raw = keyRects[firstPadIndex].rect
            handwritingPadDrawRect.set(raw)
            handwritingPadDrawRect.inset(dp(theme.keyInsetXDp), dp(theme.keyInsetYDp))
            val padW = handwritingPadDrawRect.width().roundToInt()
            val padH = handwritingPadDrawRect.height().roundToInt()
            if (lastHandwritingPadWidthPx > 0 && lastHandwritingPadHeightPx > 0 &&
                (padW != lastHandwritingPadWidthPx || padH != lastHandwritingPadHeightPx)
            ) {
                lastHandwritingPadWidthPx = padW
                lastHandwritingPadHeightPx = padH
                listener?.onHandwritingPadAreaSizeChanged()
            } else {
                lastHandwritingPadWidthPx = padW
                lastHandwritingPadHeightPx = padH
            }
            handwritingToggleButtonRect = computeHandwritingToggleButtonRect(
                handwritingPadDrawRect,
                resources.displayMetrics.density,
            )
            handwritingBlockLayoutCache = computeHandwritingDownloadBlockLayout(
                padLeft = handwritingPadDrawRect.left,
                padTop = handwritingPadDrawRect.top,
                padWidth = handwritingPadDrawRect.width(),
                padHeight = handwritingPadDrawRect.height(),
                density = resources.displayMetrics.density,
            )
            updateHandwritingGestureExclusion(
                android.graphics.Rect(
                    handwritingPadDrawRect.left.toDirtyFloor(),
                    handwritingPadDrawRect.top.toDirtyFloor(),
                    handwritingPadDrawRect.right.toDirtyCeil(),
                    handwritingPadDrawRect.bottom.toDirtyCeil(),
                ),
            )
        } else {
            handwritingPadDrawRect.setEmpty()
            handwritingToggleButtonRect = null
            handwritingBlockLayoutCache = null
            handwritingStrokePointerId = null
            handwritingPendingTogglePointerId = null
            handwritingPendingTogglePointCount = 0
            handwritingDownloadPointerId = null
            handwritingDownloadButtonPressed = false
            updateHandwritingGestureExclusion(null)
        }
        if (padVisible != lastHandwritingPadVisible) {
            lastHandwritingPadVisible = padVisible
            listener?.onHandwritingPadVisibilityChanged(padVisible)
        }
        val surfaceSig = "${hasHandwritingLayout()}|$keyboardLayer|$isEnglishMode|$candidatePanelExpanded|$showCandidateStrip|${emojiSearchQuery != null}|$voiceState|$handwritingFullScreenMode"
        if (surfaceSig != lastHandwritingSurfaceSignature) {
            lastHandwritingSurfaceSignature = surfaceSig
            listener?.onHandwritingSurfaceContextChanged()
        }
    }

    private fun updateHandwritingGestureExclusion(rect: android.graphics.Rect?) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        if (rect == lastGestureExclusionRect) return
        lastGestureExclusionRect = rect?.let { android.graphics.Rect(it) }
        systemGestureExclusionRects = if (rect != null && !rect.isEmpty) listOf(rect) else emptyList()
    }

    private fun appendPendingTogglePoint(x: Float, y: Float) {
        val needed = (handwritingPendingTogglePointCount + 1) * 2
        if (needed > handwritingPendingTogglePoints.size) {
            handwritingPendingTogglePoints = handwritingPendingTogglePoints.copyOf(handwritingPendingTogglePoints.size * 2)
        }
        handwritingPendingTogglePoints[handwritingPendingTogglePointCount * 2] = x
        handwritingPendingTogglePoints[handwritingPendingTogglePointCount * 2 + 1] = y
        handwritingPendingTogglePointCount += 1
    }

    private fun promotePendingToggleToStroke(pointerId: Int): Boolean {
        if (handwritingPadDrawRect.isEmpty) {
            handwritingPendingTogglePointerId = null
            handwritingPendingTogglePointCount = 0
            return false
        }
        val downX = handwritingPendingToggleDownX
        val downY = handwritingPendingToggleDownY
        val bufferedCount = handwritingPendingTogglePointCount
        handwritingPendingTogglePointerId = null
        handwritingPendingTogglePointCount = 0

        handwritingStrokePointerId = pointerId
        handwritingIgnorePointer = false
        val padL = handwritingPadDrawRect.left
        val padT = handwritingPadDrawRect.top
        val padW = handwritingPadDrawRect.width()
        val padH = handwritingPadDrawRect.height()
        val downLx = (downX - padL).coerceIn(0f, padW)
        val downLy = (downY - padT).coerceIn(0f, padH)
        val accepted = listener?.onHandwritingStrokeDown(downLx, downLy, padW, padH) ?: false
        if (!accepted) {
            handwritingStrokePointerId = null
            return false
        }
        handwritingStrokeBuffer.resetDirty()
        for (i in 0 until bufferedCount) {
            handwritingStrokeBuffer.appendPoint(
                handwritingPendingTogglePoints[i * 2] - padL,
                handwritingPendingTogglePoints[i * 2 + 1] - padT,
                padW,
                padH,
            )
        }
        if (handwritingStrokeBuffer.hasDirty) {
            invalidateDirtyHandwritingPadRect()
        }
        invalidateHandwritingToggleButton()
        return true
    }

    private fun handleHandwritingPadPointerDown(pointerId: Int, x: Float, y: Float): Boolean {
        if (activeHandwritingPadIndex < 0 || handwritingPadDrawRect.isEmpty) return false
        val padHitRect = keyRects.getOrNull(activeHandwritingPadIndex)?.rect ?: handwritingPadDrawRect
        if (!padHitRect.contains(x, y)) return false
        if (handwritingUiState.showsDownloadBlock) {
            val block = handwritingBlockLayoutCache
            if (handwritingDownloadPointerId == null && block?.buttonContains(x, y, dp(8f)) == true) {
                handwritingDownloadPointerId = pointerId
                handwritingDownloadButtonPressed = true
                invalidateHandwritingPad()
            }
            return true
        }
        if (handwritingUiState.canWrite &&
            handwritingStrokePointerId == null &&
            handwritingPendingTogglePointerId == null
        ) {
            val toggleRect = handwritingToggleButtonRect
            if (handwritingStrokeBuffer.isEmpty &&
                handwritingUiState.modelState == HandwritingModelState.READY &&
                toggleRect?.contains(x, y) == true
            ) {
                handwritingPendingTogglePointerId = pointerId
                handwritingPendingToggleDownX = x
                handwritingPendingToggleDownY = y
                handwritingPendingTogglePointCount = 0
                return true
            }
            handwritingStrokePointerId = pointerId
            handwritingIgnorePointer = false
            val lx = (x - handwritingPadDrawRect.left).coerceIn(0f, handwritingPadDrawRect.width())
            val ly = (y - handwritingPadDrawRect.top).coerceIn(0f, handwritingPadDrawRect.height())
            val accepted = listener?.onHandwritingStrokeDown(
                lx,
                ly,
                handwritingPadDrawRect.width(),
                handwritingPadDrawRect.height(),
            ) ?: false
            if (!accepted) {
                handwritingStrokePointerId = null
            }
        }
        return true
    }

    private fun handleHandwritingPadMove(event: MotionEvent) {
        val pendingTogglePid = handwritingPendingTogglePointerId
        if (pendingTogglePid != null && !handwritingPadDrawRect.isEmpty) {
            val pIdx = event.findPointerIndex(pendingTogglePid)
            if (pIdx >= 0) {
                val slopSq = touchSlop.toFloat() * touchSlop.toFloat()
                var promoted = false
                val hist = event.historySize
                for (h in 0 until hist) {
                    val hx = event.getHistoricalX(pIdx, h)
                    val hy = event.getHistoricalY(pIdx, h)
                    appendPendingTogglePoint(hx, hy)
                    if (!promoted) {
                        val dx = hx - handwritingPendingToggleDownX
                        val dy = hy - handwritingPendingToggleDownY
                        if (dx * dx + dy * dy > slopSq) {
                            promoted = true
                        }
                    }
                }
                val cx = event.getX(pIdx)
                val cy = event.getY(pIdx)
                appendPendingTogglePoint(cx, cy)
                if (!promoted) {
                    val dx = cx - handwritingPendingToggleDownX
                    val dy = cy - handwritingPendingToggleDownY
                    if (dx * dx + dy * dy > slopSq) {
                        promoted = true
                    }
                }
                if (promoted) {
                    promotePendingToggleToStroke(pendingTogglePid)
                }
                return
            }
        }
        val strokePid = handwritingStrokePointerId
        if (strokePid != null && !handwritingIgnorePointer && !handwritingPadDrawRect.isEmpty) {
            val pIdx = event.findPointerIndex(strokePid)
            if (pIdx >= 0) {
                val padL = handwritingPadDrawRect.left
                val padT = handwritingPadDrawRect.top
                val padW = handwritingPadDrawRect.width()
                val padH = handwritingPadDrawRect.height()
                handwritingStrokeBuffer.resetDirty()
                val hist = event.historySize
                for (h in 0 until hist) {
                    handwritingStrokeBuffer.appendPoint(
                        event.getHistoricalX(pIdx, h) - padL,
                        event.getHistoricalY(pIdx, h) - padT,
                        padW,
                        padH,
                    )
                }
                handwritingStrokeBuffer.appendPoint(
                    event.getX(pIdx) - padL,
                    event.getY(pIdx) - padT,
                    padW,
                    padH,
                )
                if (handwritingStrokeBuffer.hasDirty) {
                    invalidateDirtyHandwritingPadRect()
                }
            }
        }
        val dlPid = handwritingDownloadPointerId
        if (dlPid != null) {
            val pIdx = event.findPointerIndex(dlPid)
            if (pIdx >= 0) {
                val inside = handwritingBlockLayoutCache?.buttonContains(
                    event.getX(pIdx),
                    event.getY(pIdx),
                    dp(12f),
                ) == true
                if (inside != handwritingDownloadButtonPressed) {
                    handwritingDownloadButtonPressed = inside
                    invalidateHandwritingPad()
                }
            }
        }
    }

    private fun handleHandwritingPadPointerUp(pointerId: Int, x: Float, y: Float): Boolean {
        if (pointerId == handwritingPendingTogglePointerId) {
            val dx = x - handwritingPendingToggleDownX
            val dy = y - handwritingPendingToggleDownY
            val slopSq = touchSlop.toFloat() * touchSlop.toFloat()
            if (dx * dx + dy * dy > slopSq) {
                appendPendingTogglePoint(x, y)
                if (promotePendingToggleToStroke(pointerId)) {
                    handwritingStrokePointerId = null
                    if (!handwritingIgnorePointer) {
                        handwritingStrokeBuffer.resetDirty()
                        handwritingStrokeBuffer.finishActiveStroke(handwritingPadDrawRect.height())
                        invalidateDirtyHandwritingPadRect()
                        listener?.onHandwritingStrokeUp()
                    }
                    handwritingIgnorePointer = false
                }
            } else {
                handwritingPendingTogglePointerId = null
                handwritingPendingTogglePointCount = 0
                performConfiguredSelectionFeedback(playSound = false)
                listener?.onHandwritingFullScreenExpandTapped()
            }
            return true
        }
        if (pointerId == handwritingStrokePointerId) {
            handwritingStrokePointerId = null
            if (!handwritingIgnorePointer) {
                handwritingStrokeBuffer.resetDirty()
                handwritingStrokeBuffer.finishActiveStroke(handwritingPadDrawRect.height())
                invalidateDirtyHandwritingPadRect()
                listener?.onHandwritingStrokeUp()
            }
            handwritingIgnorePointer = false
            return true
        }
        if (pointerId == handwritingDownloadPointerId) {
            handwritingDownloadPointerId = null
            val shouldTap = handwritingDownloadButtonPressed &&
                handwritingBlockLayoutCache?.buttonContains(x, y, dp(12f)) == true
            handwritingDownloadButtonPressed = false
            invalidateHandwritingPad()
            if (shouldTap) {
                performConfiguredSelectionFeedback(playSound = false)
                listener?.onHandwritingDownloadButtonTapped()
            }
            return true
        }
        return false
    }

    private fun handleHandwritingPadCancel() {
        if (handwritingPendingTogglePointerId != null) {
            handwritingPendingTogglePointerId = null
            handwritingPendingTogglePointCount = 0
        }
        if (handwritingStrokePointerId != null) {
            handwritingStrokePointerId = null
            if (!handwritingIgnorePointer) {
                handwritingStrokeBuffer.discardActiveStroke()
                accessibilityTargetCache = null
                invalidateHandwritingPad()
                listener?.onHandwritingStrokeCancel()
            }
            handwritingIgnorePointer = false
        }
        if (handwritingDownloadPointerId != null) {
            handwritingDownloadPointerId = null
            handwritingDownloadButtonPressed = false
            invalidateHandwritingPad()
        }
    }

    private fun invalidateHandwritingToggleButton() {
        val rect = handwritingToggleButtonRect ?: return
        @Suppress("DEPRECATION")
        invalidate(
            rect.left.toDirtyFloor(),
            rect.top.toDirtyFloor(),
            rect.right.toDirtyCeil(),
            rect.bottom.toDirtyCeil(),
        )
    }

    private fun invalidateHandwritingPad() {
        if (handwritingPadDrawRect.isEmpty) {
            invalidate()
            return
        }
        @Suppress("DEPRECATION")
        invalidate(
            handwritingPadDrawRect.left.toDirtyFloor(),
            handwritingPadDrawRect.top.toDirtyFloor(),
            handwritingPadDrawRect.right.toDirtyCeil(),
            handwritingPadDrawRect.bottom.toDirtyCeil(),
        )
    }

    private fun invalidateDirtyHandwritingPadRect() {
        if (!handwritingStrokeBuffer.hasDirty || handwritingPadDrawRect.isEmpty) return
        val l = (handwritingPadDrawRect.left + handwritingStrokeBuffer.dirtyLeft)
            .coerceAtLeast(handwritingPadDrawRect.left).toDirtyFloor()
        val t = (handwritingPadDrawRect.top + handwritingStrokeBuffer.dirtyTop)
            .coerceAtLeast(handwritingPadDrawRect.top).toDirtyFloor()
        val r = (handwritingPadDrawRect.left + handwritingStrokeBuffer.dirtyRight)
            .coerceAtMost(handwritingPadDrawRect.right).toDirtyCeil()
        val b = (handwritingPadDrawRect.top + handwritingStrokeBuffer.dirtyBottom)
            .coerceAtMost(handwritingPadDrawRect.bottom).toDirtyCeil()
        @Suppress("DEPRECATION")
        invalidate(l, t, r, b)
    }

    private fun handwritingPadColors(): HandwritingPadColors {
        val current = theme
        if (handwritingPadColorsCacheTheme === current && handwritingPadColorsCache != null) {
            return handwritingPadColorsCache!!
        }
        val fnStyle = current.keyStyle("backspace", accent = false, selected = false, shiftOn = false)
        val resolved = resolveHandwritingPadColors(
            isDark = current.isDark,
            effectiveKeyboardBackground = effectiveKeyboardBackgroundRgba(),
            keyBackground = current.key.background.toRgba(),
            keyBorder = current.key.borderColor.toRgba(),
            panelBorder = current.panelBorder.toRgba(),
            keyForeground = current.keyForeground.toRgba(),
            fnBackground = fnStyle.background.toRgba(),
            fnBorder = fnStyle.borderColor.toRgba(),
            accentColor = current.accentColor.toRgba(),
            accentForeground = current.candidateSelectedForeground.toRgba(),
            mutedForeground = current.commentColor.toRgba(),
        )
        handwritingPadColorsCacheTheme = current
        handwritingPadColorsCache = resolved
        return resolved
    }

    private fun drawHandwritingPad(canvas: Canvas, keyIndex: Int, rawRect: RectF) {
        val renderer = handwritingRenderer ?: KeytaoHandwritingPadRenderer().also { handwritingRenderer = it }
        val colors = handwritingPadColors()
        val drawRect = if (keyIndex == activeHandwritingPadIndex && !handwritingPadDrawRect.isEmpty) {
            handwritingPadDrawRect
        } else {
            RectF(rawRect).apply { inset(dp(theme.keyInsetXDp), dp(theme.keyInsetYDp)) }
        }
        val radius = clampedCornerRadius(
            dp((theme.keyCornerRadiusDp + 2f).coerceIn(4f, 14f)),
            drawRect.width(),
            drawRect.height(),
        )
        if (keyIndex != activeHandwritingPadIndex) {
            // Secondary duplicate pad in custom layout: draw quiet empty surface only, no crash.
            renderer.drawPad(
                canvas = canvas,
                padRect = drawRect,
                cornerRadiusPx = radius,
                colors = colors,
                strokeBuffer = EMPTY_HANDWRITING_BUFFER,
                uiState = READY_EMPTY_HANDWRITING_UI_STATE,
                blockLayout = EMPTY_HANDWRITING_BLOCK_LAYOUT,
                displayProgress = 0f,
                fadeAlpha = 0f,
                buttonPressed = false,
                density = resources.displayMetrics.density,
                scaledDensity = resources.displayMetrics.scaledDensity,
                typeface = theme.typeface,
                iconTypeface = iconPaint.typeface,
            )
            return
        }
        val block = handwritingBlockLayoutCache ?: computeHandwritingDownloadBlockLayout(
            padLeft = drawRect.left,
            padTop = drawRect.top,
            padWidth = drawRect.width(),
            padHeight = drawRect.height(),
            density = resources.displayMetrics.density,
        )
        renderer.drawPad(
            canvas = canvas,
            padRect = drawRect,
            cornerRadiusPx = radius,
            colors = colors,
            strokeBuffer = handwritingStrokeBuffer,
            uiState = handwritingUiState,
            blockLayout = block,
            displayProgress = handwritingDisplayProgress,
            fadeAlpha = handwritingFadeAlpha,
            buttonPressed = handwritingDownloadButtonPressed,
            density = resources.displayMetrics.density,
            scaledDensity = resources.displayMetrics.scaledDensity,
            typeface = theme.typeface,
            iconTypeface = iconPaint.typeface,
            toggleButtonRect = handwritingToggleButtonRect,
        )
    }

    /** Releases the decoded background photo: on detach, or hidden under memory pressure (a reopen would flash without it). */
    fun trimCachesWhileHidden() {
        backgroundImageGeneration++
        pendingBackgroundSignature = null
        pendingBackgroundTargetW = 0
        pendingBackgroundTargetH = 0
        if (keyboardImage != null) {
            keyboardImage = null
            keyboardImagePaint.shader = null
            backgroundImageSignature = null
            backgroundImageTargetW = 0
            backgroundImageTargetH = 0
        }
    }

    fun onTrimMemory(level: Int) {
        val visible = isAttachedToWindow && visibility == VISIBLE && windowVisibility == VISIBLE
        if (!visible && level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) {
            trimCachesWhileHidden()
        }
    }

    fun trimKeySoundPlayer() {
        customKeySoundPlayer.trimPool()
    }

    fun releaseKeySoundPlayer() {
        cancelDeferredKeySoundWarmUp()
        customKeySoundPlayer.release()
    }

    private fun playConfiguredKeySound(soundEffect: Int) {
        if (!config.keySoundEnabled) return
        if (cachedRingerMode == AudioManager.RINGER_MODE_SILENT) return
        val volume = (config.keySoundVolume / 100f).coerceIn(0f, 1f)
        if (volume <= 0f) return
        if (customKeySoundPlayer.play(soundEffect, volume, config)) {
            return
        }
        runCatching { audioManager?.playSoundEffect(soundEffect, volume) }
    }

    private fun refreshFeedbackSystemStateSync() {
        cachedRingerMode = runCatching {
            audioManager?.ringerMode ?: AudioManager.RINGER_MODE_NORMAL
        }.getOrDefault(AudioManager.RINGER_MODE_NORMAL)
        cachedSystemHapticsEnabled = systemSettingEnabled(Settings.System.HAPTIC_FEEDBACK_ENABLED)
        lastFeedbackSystemRefreshMs = SystemClock.elapsedRealtime()
    }

    private fun refreshFeedbackSystemStateAsync(force: Boolean = false) {
        val now = SystemClock.elapsedRealtime()
        if (!force && now - lastFeedbackSystemRefreshMs < FEEDBACK_SYSTEM_CACHE_TTL_MS) return
        lastFeedbackSystemRefreshMs = now
        backgroundImageExecutor.execute {
            cachedRingerMode = runCatching {
                audioManager?.ringerMode ?: AudioManager.RINGER_MODE_NORMAL
            }.getOrDefault(AudioManager.RINGER_MODE_NORMAL)
            cachedSystemHapticsEnabled = systemSettingEnabled(Settings.System.HAPTIC_FEEDBACK_ENABLED)
        }
    }

    private fun maybeRefreshFeedbackSystemStateInBackground() {
        val now = SystemClock.elapsedRealtime()
        if (now - lastFeedbackSystemRefreshMs >= FEEDBACK_SYSTEM_CACHE_TTL_MS) {
            refreshFeedbackSystemStateAsync(force = true)
        }
    }

    private fun systemSettingEnabled(name: String): Boolean {
        return runCatching {
            Settings.System.getInt(context.contentResolver, name, 1) != 0
        }.getOrDefault(true)
    }

    private fun keySoundEffect(command: KeyCommand): Int = when (command.type) {
        KeyCommandTypes.BACKSPACE, KeyCommandTypes.BACKSPACE_GESTURE -> AudioManager.FX_KEYPRESS_DELETE
        KeyCommandTypes.ENTER -> AudioManager.FX_KEYPRESS_RETURN
        KeyCommandTypes.SPACE -> AudioManager.FX_KEYPRESS_SPACEBAR
        else -> AudioManager.FX_KEYPRESS_STANDARD
    }

    private fun isConfirmationCommand(command: KeyCommand): Boolean {
        return command.type in setOf(
            KeyCommandTypes.SHIFT,
            KeyCommandTypes.MODE,
            KeyCommandTypes.OPEN_PAGE,
            KeyCommandTypes.KEYBOARD_PICKER,
            KeyCommandTypes.NEXT_INPUT_METHOD,
            KeyCommandTypes.KEYBOARD_MODE,
            KeyCommandTypes.NEXT_PAGE,
            KeyCommandTypes.PREVIOUS_PAGE,
            KeyCommandTypes.RESET,
            KeyCommandTypes.RIME_MENU,
            KeyCommandTypes.RIME_SCHEMA,
            KeyCommandTypes.RIME_OPTION,
            KeyCommandTypes.SETTING,
            KeyCommandTypes.PANEL,
            KeyCommandTypes.ONE_HANDED,
            KeyCommandTypes.FLOATING,
        )
    }

    private fun dp(value: Int): Float = dp(value.toFloat())

    private fun dp(value: Float): Float = value * resources.displayMetrics.density

    private fun sp(value: Float): Float = value * resources.displayMetrics.scaledDensity

    private val floatingOutlineProvider = object : ViewOutlineProvider() {
        override fun getOutline(view: View, outline: Outline) {
            outline.setRoundRect(
                0,
                0,
                view.width,
                view.height,
                dp(theme.panelCornerRadiusDp),
            )
        }
    }

    companion object {
        /** Middle of the twinkle, same as on iPhone. */
        private const val AI_SPARKLE_REST_PHASE = 0.5f
        private val defaultModeLabels = setOf("中", "英", "En", "en", "EN", "中/英", "中/En")
        internal const val MODE_ICON_CHINESE = "\uf8c5"
        internal const val MODE_ICON_ENGLISH = "\uf1e1"
        internal fun usesIconFontForKeyHint(hint: String?): Boolean =
            KeytaoEditIcons.resolveGlyph(hint, isEditContext = true) != null
        internal fun languageModeLabel(english: Boolean): String = if (english) "英" else "中"
        internal fun languageModeAccessibilityLabel(english: Boolean): String = if (english) "英文" else "中文"
        internal fun languageModeAccessibilityHint(english: Boolean): String =
            if (english) "点按切换到中文" else "点按切换到英文"
        internal fun modeKeyIconGlyph(key: KeySpec, command: KeyCommand, english: Boolean): String? {
            if (command.type != KeyCommandTypes.MODE) return null
            if (showsCustomFunctionKeyText(key, KeyCommandTypes.MODE, labelForKeyMode(key, english))) return null
            return when (command.value) {
                "chinese" -> MODE_ICON_CHINESE
                "ascii", "english" -> MODE_ICON_ENGLISH
                else -> if (english) MODE_ICON_ENGLISH else MODE_ICON_CHINESE
            }
        }
        private val backgroundImageExecutor = Executors.newSingleThreadExecutor()
        private const val FEEDBACK_SYSTEM_CACHE_TTL_MS = 3_000L
        @Volatile private var cachedEmojiKeywordIndex: Map<String, List<String>>? = null
        @Volatile private var cachedEmojiSearchIndex: KeytaoPreparedSearchIndex? = null
        @Volatile private var cachedSymbolKeywordMap: Map<String, List<String>>? = null
        private val keywordExecutor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "keytao-keywords").apply { isDaemon = true }
        }
        private const val fontSizeSp = 20f
        private const val labelSizeSp = 15f
        private const val commentSizeSp = 16f
        private const val preeditSizeSp = 15f
        private const val panelGapDp = 4f
        private const val stackedCandidateHeightDp = 46f
        private const val keyPreviewMarginDp = 4f
        private const val keyPreviewMinimumWidthDp = 48f
        private const val keyPreviewMinimumHeightDp = 48f
        private const val keyPreviewMaximumHeightDp = 64f
        private const val keyPreviewKeyOverlapDp = 6f
        private const val keyPreviewTextSizeSp = 28f
        private const val alternatePanelMarginDp = 4f
        private const val alternatePanelGapDp = 6f
        private const val alternatePanelMinimumItemWidthDp = 40f
        private const val alternatePanelMinimumHeightDp = 44f
        private const val alternatePanelMaximumHeightDp = 56f
        private const val alternatePanelTextSizeSp = 20f
        private const val maxBackspaceGestureUnitsPerGesture = 96
        private const val keyPressAnimationDurationMs = 80L
        private const val scrollRubberBandFactor = 0.28f
        private const val scrollOverscrollDistanceDp = 18f
        private const val minScrollVelocityDpPerSecond = 120f
        private const val maxScrollVelocityDpPerSecond = 8_000f
        private const val scrollBounceDurationMs = 180L
        private const val scrollIndicatorHoldMs = 320L
        private const val scrollIndicatorFadeDurationMs = 220L
        private const val scrollIndicatorMinimumThumbDp = 18f
        private const val scrollIndicatorWidthDp = 2.5f
        private const val scrollIndicatorMaxAlpha = 180f
        private const val contentTransitionDurationMs = 140L
        private const val expandedCandidateLoadDelayMs = 180L
        private const val hapticLightDurationMs = 8L
        private const val hapticMediumDurationMs = 18L
        private const val backspacePreviewDurationMs = 2_000L
        private const val emojiPreferencesName = "keytao_ime_emoji"
        private const val recentEmojiPreferenceKey = "recent_emoji"
        private const val recentSymbolPreferenceKey = "recent_symbols"
        private const val maxRecentEmojiCount = 32
        private val accentPresets = listOf("#3B73D9", "#0F9F8F", "#D87A32", "#8B5CF6")
        /** Sentinel occupying the last 主题色 swatch: opens the custom colour picker instead of applying a colour. */
        private const val CUSTOM_SWATCH = "custom"
        private const val colorPickerCancelRectIndex = -4903
        private const val colorPickerConfirmRectIndex = -4904

        /** Virtual accessibility node id ranges, one block per hit-test list. */
        private const val accessibilityExpandNodeId = 1
        private const val accessibilityPreviousPageNodeId = 3
        private const val accessibilityNextPageNodeId = 4
        private const val accessibilitySearchBackNodeId = 5
        private const val accessibilitySearchFieldNodeId = 6
        private const val accessibilitySearchClearNodeId = 7
        private const val accessibilitySearchLangNodeId = 8
        private const val accessibilityCandidateMenuBase = 10
        private const val accessibilityAiHandleNodeId = 900
        private const val accessibilityAiCloseNodeId = 901
        private const val accessibilityStatusActionNodeId = 902
        private const val accessibilityStatusDismissNodeId = 903
        private const val accessibilityHandwritingDownloadNodeId = 904
        private const val accessibilityMemoryReminderTextNodeId = 905
        private const val accessibilityMemoryReminderActionNodeId = 906
        private const val accessibilityHandwritingToggleNodeId = 907
        private const val accessibilityHandwritingBackNodeId = 908
        private val EMPTY_HANDWRITING_BUFFER = HandwritingStrokeBuffer(buildPaths = false)
        private val READY_EMPTY_HANDWRITING_UI_STATE = HandwritingUiState(modelState = HandwritingModelState.READY)
        private val EMPTY_HANDWRITING_BLOCK_LAYOUT = HandwritingDownloadBlockLayout(
            showCells = false, scale = 1f,
            cellsLeft = 0f, cellsTop = 0f, cellsRight = 0f, cellsBottom = 0f,
            buttonLeft = 0f, buttonTop = 0f, buttonRight = 0f, buttonBottom = 0f,
            cornerRadiusPx = 0f,
        )
        private const val accessibilityToolbarNodeBase = 1_000
        private const val accessibilityAiChipNodeBase = 1_500
        private const val accessibilityCandidateNodeBase = 2_000
        private const val accessibilityExpandedNodeBase = 3_000
        private const val accessibilityClipboardDeleteNodeBase = 4_000
        private const val accessibilityKeyNodeBase = 5_000
        private const val accessibilitySearchResultNodeBase = 9_000
        private const val accessibilityStackNodeBase = 100_000
        private val whitespaceRegex = Regex("\\s+")
        private val repeatableEditVerbs = setOf(
            "cursorLeft",
            "cursorRight",
            "cursorUp",
            "cursorDown",
            "forwardDelete",
        )
    }
}
