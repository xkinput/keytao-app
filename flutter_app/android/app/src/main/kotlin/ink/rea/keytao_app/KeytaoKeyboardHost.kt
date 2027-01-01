package ink.rea.keytao_app

import android.animation.ValueAnimator
import android.content.Context
import android.content.res.Configuration
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PointF
import android.graphics.Region
import android.graphics.RectF
import android.os.Build
import android.provider.Settings
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewTreeObserver
import android.view.WindowInsets
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.animation.PathInterpolator
import android.widget.FrameLayout
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt

class KeytaoKeyboardHost(context: Context) : FrameLayout(context) {
    interface Listener {
        fun onLayoutStateChanged(state: KeyboardLayoutState, finished: Boolean)

        /** Real bottom avoidance for this window, in pixels. */
        fun onSystemBottomInsetChanged(insetPx: Int, navigationInsetPx: Int)

        fun onHostSizeChanged(widthPx: Int, heightPx: Int) {}
    }

    var listener: Listener? = null

    private var layoutState = KeyboardLayoutState(
        mode = KeyboardLayoutMode.FULL,
        floatingScale = 1f,
    )
    private var marginPx = 0
    private var normalHeightPx = 0
    private var safeBottomInsetPx = 0
    private var reportedBottomInsetPx = -1
    private var reportedNavigationInsetPx = -1
    private var insetsAfterLayoutPending = true
    private var isLandscape = false
    private var dragMode = FloatingDragMode.NONE
    private var dragStartX = 0f
    private var dragStartY = 0f
    private var dragStartScale = 1f
    private var dragStartRect = RectF()
    private var dragHasMoved = false
    private val edgeTouchSizePx = 18f * resources.displayMetrics.density
    private val dockThresholdPx = DOCK_THRESHOLD_DP * resources.displayMetrics.density
    private val touchSlopPx = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
    internal val voiceBarView = KeytaoVoiceBarView(context)
    internal val floatingCodeView = KeytaoFloatingCodeView(context)
    private val aiLiveBarHeight = (40f * resources.displayMetrics.density).roundToInt()
    private val floatingCodeHeight = (KeytaoFloatingCodeView.HEIGHT_DP * resources.displayMetrics.density).roundToInt()
    private val cloudBandHeight = aiLiveBarHeight + floatingCodeHeight
    internal var aiPanel: KeytaoAiPanel? = null
        private set
    private var aiBounds: CloudBarBounds? = null
    private var departingAiPanel: KeytaoAiPanel? = null
    private var aiAnchorInKeyboard: PointF? = null
    internal var handwritingOverlayView: KeytaoHandwritingOverlayView? = null
        private set

    val isHandwritingOverlayVisible: Boolean
        get() = handwritingOverlayView?.let {
            it.parent === this && it.visibility == View.VISIBLE && it.width > 0 && it.height > 0
        } == true

    internal fun setHandwritingOverlayVisible(
        visible: Boolean,
        theme: KeytaoImeTheme,
        strokeBuffer: HandwritingStrokeBuffer,
        overlayListener: KeytaoHandwritingOverlayView.Listener,
    ) {
        if (visible) {
            val existing = handwritingOverlayView
            if (existing != null && existing.parent === this) {
                existing.listener = overlayListener
                existing.updateTheme(theme)
                if (existing.visibility != View.VISIBLE) {
                    existing.visibility = View.VISIBLE
                    requestLayout()
                }
                return
            }
            val overlay = KeytaoHandwritingOverlayView(context, strokeBuffer).apply {
                this.listener = overlayListener
                updateTheme(theme)
            }
            handwritingOverlayView = overlay
            addView(overlay)
            requestLayout()
        } else {
            val existing = handwritingOverlayView ?: return
            existing.listener = null
            existing.clearGestureExclusion()
            handwritingOverlayView = null
            removeView(existing)
            requestLayout()
        }
    }

    private fun animatorsEnabled(): Boolean = if (Build.VERSION.SDK_INT >= 26) {
        ValueAnimator.areAnimatorsEnabled()
    } else {
        Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) != 0f
    }

    private fun clearDepartingAiPanel() {
        departingAiPanel?.let { old ->
            old.animate().cancel()
            removeView(old)
        }
        departingAiPanel = null
    }

    internal fun showAiPanel(
        panel: KeytaoAiPanel?,
        anchorInKeyboard: PointF? = null,
        animate: Boolean = false,
    ) {
        clearDepartingAiPanel()
        val previous = aiPanel
        aiPanel = panel
        aiBounds = null
        if (panel != null && anchorInKeyboard != null) {
            aiAnchorInKeyboard = PointF(anchorInKeyboard.x, anchorInKeyboard.y)
        }
        if (previous != null) {
            previous.animate().cancel()
            if (panel == null && animate && !previous.live && animatorsEnabled() && previous.width > 0 && previous.height > 0) {
                departingAiPanel = previous
                val anchor = aiAnchorInKeyboard
                previous.pivotX = (anchor?.x ?: (previous.width * 0.35f)).coerceIn(0f, previous.width.toFloat())
                previous.pivotY = (anchor?.y ?: 0f).coerceIn(0f, previous.height.toFloat())
                previous.animate()
                    .scaleX(0.18f)
                    .scaleY(0.12f)
                    .translationY(-6f * resources.displayMetrics.density)
                    .alpha(0f)
                    .setDuration(165L)
                    .setInterpolator(PathInterpolator(0.4f, 0f, 1f, 1f))
                    .withEndAction {
                        if (departingAiPanel === previous) {
                            departingAiPanel = null
                            removeView(previous)
                        }
                    }
                    .start()
            } else {
                removeView(previous)
            }
        }
        panel?.updateBottomInset(effectiveAiBottomInsetPx())
        updateAiAccessibility()
        if (panel != null) {
            addView(panel)
            if (animate && !panel.live && animatorsEnabled()) {
                panel.alpha = 0f
                panel.viewTreeObserver.addOnPreDrawListener(object : ViewTreeObserver.OnPreDrawListener {
                    override fun onPreDraw(): Boolean {
                        panel.viewTreeObserver.removeOnPreDrawListener(this)
                        if (aiPanel !== panel || panel.live || panel.width <= 0 || panel.height <= 0) {
                            panel.alpha = 1f
                            return true
                        }
                        val anchor = aiAnchorInKeyboard
                        panel.pivotX = (anchor?.x ?: (panel.width * 0.35f)).coerceIn(0f, panel.width.toFloat())
                        panel.pivotY = (anchor?.y ?: 0f).coerceIn(0f, panel.height.toFloat())
                        panel.scaleX = 0.18f
                        panel.scaleY = 0.12f
                        panel.translationY = -6f * resources.displayMetrics.density
                        panel.alpha = 0f
                        panel.animate()
                            .scaleX(1f)
                            .scaleY(1f)
                            .translationY(0f)
                            .alpha(1f)
                            .setDuration(240L)
                            .setInterpolator(PathInterpolator(0.2f, 0.9f, 0.2f, 1f))
                            .start()
                        return true
                    }
                })
            }
        }
        requestLayout()
    }

    private fun effectiveAiBottomInsetPx(): Int =
        if (layoutState.mode == KeyboardLayoutMode.FLOATING) 0 else safeBottomInsetPx

    val keyboardTop: Int get() = getChildAt(0)?.top ?: 0
    val effectiveKeyboardTop: Int
        get() {
            val kbTop = getChildAt(0)?.top ?: return 0
            return resolveEffectiveKeyboardTop(
                keyboardTop = kbTop,
                aiLivePanelVisible = aiPanel?.live == true,
                aiLiveBarTop = aiBounds?.top,
                aiLiveBarHeight = aiLiveBarHeight,
            )
        }
    val hasLaidOutKeyboard: Boolean
        get() = getChildAt(0)?.let { it.width > 0 && it.height > 0 } == true
    private val sideSwitchView = KeyboardSideSwitchView(context).apply {
        visibility = View.GONE
        setOnClickListener {
            if (layoutState.mode != KeyboardLayoutMode.ONE_HANDED) return@setOnClickListener
            layoutState = layoutState.copy(oneHandedSide = layoutState.oneHandedSide.opposite)
            listener?.onLayoutStateChanged(layoutState, true)
            requestLayout()
        }
    }
    init {
        setBackgroundColor(Color.TRANSPARENT)
        clipChildren = false
        clipToPadding = false
        addView(
            sideSwitchView,
            LayoutParams(
                (48f * resources.displayMetrics.density).roundToInt(),
                (48f * resources.displayMetrics.density).roundToInt(),
            ),
        )
        addView(voiceBarView)
        addView(floatingCodeView)
        voiceBarView.onVisibilityChanged = { visible ->
            applyChildAccessibility(restoreKeyboardFocus = !visible)
        }
    }

    /**
     * An IME window is not padded for the navigation bar or the gesture handle,
     * so the keyboard has to read the real bottom inset itself instead of
     * assuming the three-button 48dp.
     */
    override fun onApplyWindowInsets(insets: WindowInsets): WindowInsets {
        val bottom = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            insets.getInsets(
                WindowInsets.Type.navigationBars() or WindowInsets.Type.systemGestures()
            ).bottom
        } else {
            @Suppress("DEPRECATION")
            insets.systemWindowInsetBottom
        }
        val navigationBottom = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            insets.getInsets(WindowInsets.Type.navigationBars()).bottom
        } else {
            bottom
        }
        if (bottom != reportedBottomInsetPx || navigationBottom != reportedNavigationInsetPx) {
            reportedBottomInsetPx = bottom
            reportedNavigationInsetPx = navigationBottom
            listener?.onSystemBottomInsetChanged(bottom, navigationBottom)
        }
        return super.onApplyWindowInsets(insets)
    }

    private var lastTheme: KeytaoImeTheme? = null

    fun updatePresentation(
        nextState: KeyboardLayoutState,
        marginDp: Float,
        normalHeightDp: Float,
        safeBottomInsetDp: Float,
        isLandscape: Boolean,
        theme: KeytaoImeTheme,
    ) {
        val nextNormalized = nextState.normalized(
            allowOneHanded = !isLandscape,
            isLandscape = isLandscape,
        )
        val nextMarginPx = (marginDp.coerceIn(0f, 24f) * resources.displayMetrics.density).roundToInt()
        val nextNormalHeightPx = (normalHeightDp.coerceAtLeast(1f) * resources.displayMetrics.density).roundToInt()
        val nextSafeBottomInsetPx = (safeBottomInsetDp.coerceIn(0f, 80f) * resources.displayMetrics.density).roundToInt()
        val orientationChanged = this.isLandscape != isLandscape
        val layoutChanged = orientationChanged ||
            layoutState != nextNormalized ||
            marginPx != nextMarginPx ||
            normalHeightPx != nextNormalHeightPx ||
            safeBottomInsetPx != nextSafeBottomInsetPx
        this.isLandscape = isLandscape
        layoutState = nextNormalized
        marginPx = nextMarginPx
        normalHeightPx = nextNormalHeightPx
        safeBottomInsetPx = nextSafeBottomInsetPx
        if (lastTheme !== theme) {
            updateTheme(theme)
        }
        aiPanel?.updateBottomInset(effectiveAiBottomInsetPx())
        sideSwitchView.destination = layoutState.oneHandedSide.opposite
        if (layoutState.mode != KeyboardLayoutMode.FLOATING || orientationChanged) {
            resetDragState()
        }
        if (layoutChanged) {
            requestLayout()
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        val nextLandscape = newConfig.orientation == Configuration.ORIENTATION_LANDSCAPE
        if (nextLandscape != isLandscape && dragMode != FloatingDragMode.NONE) {
            cancelDrag()
        }
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        if (w > 0 && h > 0 && (w != oldw || h != oldh)) {
            listener?.onHostSizeChanged(w, h)
        }
    }

    fun updateTheme(theme: KeytaoImeTheme) {
        lastTheme = theme
        sideSwitchView.updateTheme(theme)
        voiceBarView.updateTheme(theme)
        floatingCodeView.updateTheme(theme)
        aiPanel?.updateTheme(theme)
        handwritingOverlayView?.updateTheme(theme)
    }

    fun populateFloatingTouchableRegion(outRegion: Region): Boolean {
        if (layoutState.mode == KeyboardLayoutMode.FULL || width <= 0 || height <= 0) {
            return false
        }
        val child = getChildAt(0) ?: return false
        if (child.width <= 0 || child.height <= 0) return false
        val edge = if (layoutState.mode == KeyboardLayoutMode.FLOATING) edgeTouchSizePx else 0f
        val left = (child.left - edge).roundToInt().coerceIn(0, width)
        val top = child.top.coerceIn(0, height)
        val right = (child.right + edge).roundToInt().coerceIn(left, width)
        val bottom = (child.bottom + edge).roundToInt().coerceIn(top, height)
        outRegion.set(left, top, right, bottom)
        if (layoutState.mode == KeyboardLayoutMode.ONE_HANDED && sideSwitchView.visibility == View.VISIBLE) {
            outRegion.op(
                sideSwitchView.left, sideSwitchView.top, sideSwitchView.right, sideSwitchView.bottom,
                Region.Op.UNION,
            )
        }
        return true
    }

    fun unionCloudTouchableRegion(outRegion: Region) {
        aiBounds?.let { outRegion.op(it.left, it.top, it.right, it.bottom, Region.Op.UNION) }
    }

    internal fun updateAiAccessibility() {
        applyChildAccessibility(restoreKeyboardFocus = false)
    }

    private fun applyChildAccessibility(restoreKeyboardFocus: Boolean) {
        val voiceVisible = voiceBarView.visibility == VISIBLE
        val hideKeyboard = aiPanel?.live == false || voiceVisible
        val keyboard = getChildAt(0)
        keyboard?.importantForAccessibility = if (hideKeyboard) {
            IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        } else {
            IMPORTANT_FOR_ACCESSIBILITY_AUTO
        }
        sideSwitchView.importantForAccessibility = if (voiceVisible) {
            IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        } else {
            IMPORTANT_FOR_ACCESSIBILITY_AUTO
        }
        voiceBarView.importantForAccessibility = if (aiPanel?.live == false) {
            IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        } else {
            IMPORTANT_FOR_ACCESSIBILITY_AUTO
        }
        if (restoreKeyboardFocus && !hideKeyboard && keyboard != null) {
            keyboard.sendAccessibilityEvent(AccessibilityEvent.TYPE_VIEW_FOCUSED)
            keyboard.performAccessibilityAction(AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS, null)
        }
    }

    fun requestInsetsAfterLayout() {
        insetsAfterLayoutPending = true
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val child = getChildAt(0)
        if (child == null) {
            setMeasuredDimension(
                resolveSize(suggestedMinimumWidth, widthMeasureSpec),
                resolveSize(suggestedMinimumHeight, heightMeasureSpec),
            )
            return
        }

        val width = MeasureSpec.getSize(widthMeasureSpec)
        val compact = layoutState.mode != KeyboardLayoutMode.FULL
        val horizontalInsets = paddingLeft + paddingRight + if (compact) marginPx * 2 else 0
        val availableWidth = (width - horizontalInsets).coerceAtLeast(1)
        val targetWidth = if (compact) {
            (width * layoutState.activeScale).roundToInt().coerceAtMost(availableWidth)
        } else {
            availableWidth
        }
        val availableHeight = MeasureSpec.getSize(heightMeasureSpec).takeIf { it > 0 } ?: normalHeightPx
        child.measure(
            MeasureSpec.makeMeasureSpec(targetWidth, MeasureSpec.EXACTLY),
            MeasureSpec.makeMeasureSpec((availableHeight - cloudBandHeight).coerceAtLeast(1), MeasureSpec.AT_MOST),
        )

        sideSwitchView.measure(
            MeasureSpec.makeMeasureSpec(sideSwitchView.layoutParams.width, MeasureSpec.EXACTLY),
            MeasureSpec.makeMeasureSpec(sideSwitchView.layoutParams.height, MeasureSpec.EXACTLY),
        )
        if (voiceBarView.visibility != GONE) {
            voiceBarView.measure(
                MeasureSpec.makeMeasureSpec(targetWidth, MeasureSpec.EXACTLY),
                MeasureSpec.makeMeasureSpec(voiceBarView.desiredHeightPx(child.measuredHeight), MeasureSpec.EXACTLY),
            )
        }
        floatingCodeView.measure(
            MeasureSpec.makeMeasureSpec(targetWidth.coerceAtLeast(0), MeasureSpec.AT_MOST),
            MeasureSpec.makeMeasureSpec(floatingCodeHeight, MeasureSpec.EXACTLY),
        )
        aiPanel?.let { panel ->
            panel.measure(
                MeasureSpec.makeMeasureSpec(targetWidth, MeasureSpec.EXACTLY),
                MeasureSpec.makeMeasureSpec(if (panel.live) aiLiveBarHeight else child.measuredHeight, MeasureSpec.EXACTLY),
            )
        }
        // Fill the full IME window height so onComputeInsets reports the real keyboard
        // top to the window manager; the keyboard itself is bottom-aligned in onLayout.
        val specMode = MeasureSpec.getMode(heightMeasureSpec)
        val measuredHeight = if (specMode == MeasureSpec.UNSPECIFIED) {
            val desiredHeight = layoutState.resolveHostHeight(
                availableHeight = availableHeight,
                normalHeight = normalHeightPx,
                childHeight = cloudBandHeight + child.measuredHeight + if (layoutState.mode == KeyboardLayoutMode.FULL) {
                    paddingTop + paddingBottom
                } else {
                    0
                },
                margin = marginPx,
            )
            resolveSize(desiredHeight, heightMeasureSpec)
        } else {
            MeasureSpec.getSize(heightMeasureSpec).coerceAtLeast(1)
        }
        handwritingOverlayView?.let { overlay ->
            val overlayHeight = (measuredHeight - paddingBottom - child.measuredHeight).coerceAtLeast(0)
            overlay.measure(
                MeasureSpec.makeMeasureSpec(width.coerceAtLeast(0), MeasureSpec.EXACTLY),
                MeasureSpec.makeMeasureSpec(overlayHeight, MeasureSpec.EXACTLY),
            )
        }
        setMeasuredDimension(
            resolveSize(width, widthMeasureSpec),
            measuredHeight,
        )
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        val child = getChildAt(0) ?: return
        when (layoutState.mode) {
            KeyboardLayoutMode.FULL -> {
                sideSwitchView.visibility = View.GONE
                // Full-height window: the keys stay at the bottom edge and the cloud
                // band above them keeps its place relative to the keyboard.
                val childTop = (height - paddingBottom - child.measuredHeight)
                    .coerceAtLeast(paddingTop + cloudBandHeight)
                child.layout(
                    paddingLeft,
                    childTop,
                    paddingLeft + child.measuredWidth,
                    childTop + child.measuredHeight,
                )
            }
            KeyboardLayoutMode.ONE_HANDED -> {
                val bounds = availableBounds()
                val childLeft = if (layoutState.oneHandedSide == KeyboardSide.LEFT) {
                    bounds.left
                } else {
                    bounds.right - child.measuredWidth
                }
                val childTop = bounds.bottom - child.measuredHeight
                child.layout(
                    childLeft.roundToInt(),
                    childTop.roundToInt(),
                    (childLeft + child.measuredWidth).roundToInt(),
                    (childTop + child.measuredHeight).roundToInt(),
                )
                layoutSideSwitch(childRect())
            }
            KeyboardLayoutMode.FLOATING -> {
                sideSwitchView.visibility = View.GONE
                val bounds = availableBounds()
                val horizontalSpace = (bounds.width() - child.measuredWidth).coerceAtLeast(0f)
                val verticalSpace = (bounds.height() - child.measuredHeight).coerceAtLeast(0f)
                val childLeft = bounds.left + horizontalSpace * layoutState.floatingHorizontalPosition
                val childTop = bounds.top + verticalSpace * layoutState.floatingVerticalPosition
                child.layout(
                    childLeft.roundToInt(),
                    childTop.roundToInt(),
                    (childLeft + child.measuredWidth).roundToInt(),
                    (childTop + child.measuredHeight).roundToInt(),
                )
            }
        }
        voiceBarView.setCompactMode(layoutState.mode != KeyboardLayoutMode.FULL)
        if (voiceBarView.visibility != GONE) {
            voiceBarView.layout(child.left, child.top, child.right, child.top + voiceBarView.measuredHeight)
        }
        aiBounds = aiPanel?.let { panel ->
            val panelTop = if (panel.live) (child.top - aiLiveBarHeight).coerceAtLeast(0) else child.top
            CloudBarBounds(child.left, panelTop, child.right, panelTop + panel.measuredHeight)
                .also { panel.layout(it.left, it.top, it.right, it.bottom) }
        }
        val aiBarTop = if (aiPanel?.live == true && aiBounds != null) aiBounds!!.top else null
        val codeBounds = floatingCodeBounds(
            visible = floatingCodeView.visibility == VISIBLE,
            keyboardLeft = child.left,
            keyboardTop = child.top,
            keyboardRight = child.right,
            aiBarTop = aiBarTop,
            measuredWidth = floatingCodeView.measuredWidth,
            height = floatingCodeHeight,
        )
        if (codeBounds != null) {
            floatingCodeView.layout(codeBounds.left, codeBounds.top, codeBounds.right, codeBounds.bottom)
        } else {
            floatingCodeView.layout(0, 0, 0, 0)
        }
        handwritingOverlayView?.let { overlay ->
            val overlayBottom = child.top.coerceIn(0, height)
            overlay.layout(0, 0, width.coerceAtLeast(0), overlayBottom)
        }
        if (insetsAfterLayoutPending && width > 0 && height > 0 && child.width > 0 && child.height > 0) {
            insetsAfterLayoutPending = false
            // A single traversal after the first usable layout recomputes IME insets.
            post { requestLayout() }
        }
    }

    override fun onInterceptTouchEvent(event: MotionEvent): Boolean {
        if (handwritingOverlayView != null || layoutState.mode != KeyboardLayoutMode.FLOATING) return false
        return when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                if (aiBounds?.let { event.x >= it.left && event.x < it.right && event.y >= it.top && event.y < it.bottom } == true) {
                    return false
                }
                if (voiceBarView.visibility == VISIBLE &&
                    voiceBarView.isInsideCloseCircle(event.x - voiceBarView.x, event.y - voiceBarView.y)
                ) return false
                dragMode = dragModeAt(event.x, event.y)
                if (dragMode != FloatingDragMode.NONE) {
                    beginDrag(event)
                    true
                } else {
                    false
                }
            }
            else -> dragMode != FloatingDragMode.NONE
        }
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (layoutState.mode != KeyboardLayoutMode.FLOATING || dragMode == FloatingDragMode.NONE) return false
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> beginDrag(event)
            MotionEvent.ACTION_MOVE -> updateDrag(event)
            MotionEvent.ACTION_UP -> finishDrag(event)
            MotionEvent.ACTION_CANCEL -> cancelDrag()
        }
        return true
    }

    private fun beginDrag(event: MotionEvent) {
        dragStartX = event.x
        dragStartY = event.y
        dragStartScale = layoutState.floatingScale
        dragStartRect = childRect()
        dragHasMoved = false
    }

    private fun updateDrag(event: MotionEvent) {
        val next = geometryForDrag(event, dragMode) ?: return
        layoutState = next.normalized(
            allowOneHanded = !isLandscape,
            isLandscape = isLandscape,
        )
        requestLayout()
        listener?.onLayoutStateChanged(layoutState, false)
    }

    private fun finishDrag(event: MotionEvent) {
        val activeMode = dragMode
        val next = geometryForDrag(event, activeMode)
        val shouldDock = FloatingHandleInteraction.shouldDockOnRelease(
            dragMode = activeMode,
            dragHasMoved = dragHasMoved,
            releaseY = event.y,
            bottomEdge = availableBounds().bottom,
            threshold = dockThresholdPx,
        )
        val finalState = when {
            shouldDock -> (next ?: layoutState).copy(mode = KeyboardLayoutMode.FULL)
            next != null -> next
            else -> null
        }?.normalized(
            allowOneHanded = !isLandscape,
            isLandscape = isLandscape,
        )

        // The listener can synchronously re-apply presentation, so end the gesture
        // before delivering its single finished callback.
        resetDragState()
        if (finalState == null) return

        layoutState = finalState
        requestLayout()
        if (shouldDock) {
            performHapticFeedback(
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    HapticFeedbackConstants.CONFIRM
                } else {
                    HapticFeedbackConstants.LONG_PRESS
                },
            )
        }
        listener?.onLayoutStateChanged(layoutState, true)
    }

    private fun cancelDrag() {
        val finalState = layoutState
        resetDragState()
        requestLayout()
        listener?.onLayoutStateChanged(finalState, true)
    }

    private fun resetDragState() {
        dragMode = FloatingDragMode.NONE
        dragStartX = 0f
        dragStartY = 0f
        dragStartScale = 1f
        dragStartRect = RectF()
        dragHasMoved = false
    }

    private fun geometryForDrag(
        event: MotionEvent,
        activeMode: FloatingDragMode,
    ): KeyboardLayoutState? {
        val deltaX = event.x - dragStartX
        val deltaY = event.y - dragStartY
        if (activeMode == FloatingDragMode.MOVE && !dragHasMoved) {
            if (FloatingHandleInteraction.isTap(deltaX, deltaY, touchSlopPx)) {
                return null
            }
            dragHasMoved = true
        }
        return if (activeMode == FloatingDragMode.MOVE) {
            movedGeometry(deltaX, deltaY)
        } else {
            resizedGeometry(deltaX, deltaY, activeMode)
        }
    }

    private fun movedGeometry(deltaX: Float, deltaY: Float): KeyboardLayoutState {
        val bounds = availableBounds()
        val width = dragStartRect.width()
        val height = dragStartRect.height()
        val left = (dragStartRect.left + deltaX).coerceIn(bounds.left, max(bounds.left, bounds.right - width))
        val top = (dragStartRect.top + deltaY).coerceIn(bounds.top, max(bounds.top, bounds.bottom - height))
        return geometryForRect(left, top, width, height, dragStartScale)
    }

    private fun resizedGeometry(
        deltaX: Float,
        deltaY: Float,
        activeMode: FloatingDragMode,
    ): KeyboardLayoutState {
        val baseWidth = dragStartRect.width() / dragStartScale.coerceAtLeast(0.01f)
        val dragStartHeightScale = KeyboardLayoutState.heightScaleForFloatingWidth(
            dragStartScale,
            isLandscape,
        )
        val baseHeight = dragStartRect.height() / dragStartHeightScale.coerceAtLeast(0.01f)
        val scaleCandidates = mutableListOf<Float>()
        if (activeMode.hasLeftEdge()) scaleCandidates += dragStartScale - deltaX / baseWidth
        if (activeMode.hasRightEdge()) scaleCandidates += dragStartScale + deltaX / baseWidth
        if (activeMode.hasTopEdge()) {
            scaleCandidates += KeyboardLayoutState.widthScaleForFloatingHeight(
                dragStartHeightScale - deltaY / baseHeight,
                isLandscape,
            )
        }
        if (activeMode.hasBottomEdge()) {
            scaleCandidates += KeyboardLayoutState.widthScaleForFloatingHeight(
                dragStartHeightScale + deltaY / baseHeight,
                isLandscape,
            )
        }
        val nextScale = scaleCandidates
            .maxByOrNull { abs(it - dragStartScale) }
            ?.coerceIn(
                KeyboardLayoutState.minimumFloatingScale(isLandscape),
                KeyboardLayoutState.MAX_SCALE,
            )
            ?: dragStartScale
        val width = baseWidth * nextScale
        val height = baseHeight * KeyboardLayoutState.heightScaleForFloatingWidth(nextScale, isLandscape)
        val left = when {
            activeMode.hasLeftEdge() -> dragStartRect.right - width
            activeMode.hasRightEdge() -> dragStartRect.left
            else -> dragStartRect.centerX() - width / 2f
        }
        val top = when {
            activeMode.hasTopEdge() -> dragStartRect.bottom - height
            activeMode.hasBottomEdge() -> dragStartRect.top
            else -> dragStartRect.centerY() - height / 2f
        }
        val bounds = availableBounds()
        val clampedLeft = left.coerceIn(bounds.left, max(bounds.left, bounds.right - width))
        val clampedTop = top.coerceIn(bounds.top, max(bounds.top, bounds.bottom - height))
        return geometryForRect(clampedLeft, clampedTop, width, height, nextScale)
    }

    private fun geometryForRect(
        left: Float,
        top: Float,
        childWidth: Float,
        childHeight: Float,
        scale: Float,
    ): KeyboardLayoutState {
        val bounds = availableBounds()
        val horizontalSpace = (bounds.width() - childWidth).coerceAtLeast(0f)
        val verticalSpace = (bounds.height() - childHeight).coerceAtLeast(0f)
        return layoutState.copy(
            mode = KeyboardLayoutMode.FLOATING,
            floatingScale = scale,
            floatingHorizontalPosition = if (horizontalSpace > 0f) (left - bounds.left) / horizontalSpace else 0.5f,
            floatingVerticalPosition = if (verticalSpace > 0f) (top - bounds.top) / verticalSpace else 0.5f,
        )
    }

    private fun dragModeAt(x: Float, y: Float): FloatingDragMode {
        val rect = childRect()
        return FloatingHandleInteraction.dragModeAt(
            x = x,
            y = y,
            left = rect.left,
            top = rect.top,
            right = rect.right,
            bottom = rect.bottom,
            edgeTouchSize = edgeTouchSizePx,
        )
    }

    private fun childRect(): RectF {
        val child = getChildAt(0) ?: return RectF()
        return RectF(child.left.toFloat(), child.top.toFloat(), child.right.toFloat(), child.bottom.toFloat())
    }

    private fun layoutSideSwitch(keyboardRect: RectF) {
        val bounds = availableBounds()
        val gap = 4f * resources.displayMetrics.density
        val availableLeft = if (layoutState.oneHandedSide == KeyboardSide.LEFT) {
            keyboardRect.right + gap
        } else {
            bounds.left
        }
        val availableRight = if (layoutState.oneHandedSide == KeyboardSide.LEFT) {
            bounds.right
        } else {
            keyboardRect.left - gap
        }
        val availableWidth = availableRight - availableLeft
        val minimumWidth = 26f * resources.displayMetrics.density
        if (availableWidth < minimumWidth + gap) {
            sideSwitchView.visibility = View.GONE
            return
        }

        val buttonSize = minOf(
            sideSwitchView.measuredWidth.toFloat(),
            availableWidth - gap,
            keyboardRect.height() - gap * 2f,
        ).coerceAtLeast(minimumWidth)
        val buttonLeft = (availableLeft + availableRight - buttonSize) / 2f
        val buttonTop = keyboardRect.centerY() - buttonSize / 2f
        sideSwitchView.destination = layoutState.oneHandedSide.opposite
        sideSwitchView.visibility = View.VISIBLE
        sideSwitchView.layout(
            buttonLeft.roundToInt(),
            buttonTop.roundToInt(),
            (buttonLeft + buttonSize).roundToInt(),
            (buttonTop + buttonSize).roundToInt(),
        )
    }

    private fun availableBounds(): RectF {
        val inset = if (layoutState.mode == KeyboardLayoutMode.FULL) 0f else marginPx.toFloat()
        val safeBottom = if (layoutState.mode == KeyboardLayoutMode.FLOATING) safeBottomInsetPx.toFloat() else 0f
        val boundsTop = paddingTop + inset + cloudBandHeight
        return RectF(
            paddingLeft + inset,
            boundsTop,
            width - paddingRight - inset,
            (height - paddingBottom - inset - safeBottom).coerceAtLeast(boundsTop + 1f),
        )
    }

    private fun FloatingDragMode.hasLeftEdge(): Boolean {
        return this == FloatingDragMode.RESIZE_LEFT ||
            this == FloatingDragMode.RESIZE_TOP_LEFT ||
            this == FloatingDragMode.RESIZE_BOTTOM_LEFT
    }

    private fun FloatingDragMode.hasTopEdge(): Boolean {
        return this == FloatingDragMode.RESIZE_TOP ||
            this == FloatingDragMode.RESIZE_TOP_LEFT ||
            this == FloatingDragMode.RESIZE_TOP_RIGHT
    }

    private fun FloatingDragMode.hasRightEdge(): Boolean {
        return this == FloatingDragMode.RESIZE_RIGHT ||
            this == FloatingDragMode.RESIZE_TOP_RIGHT ||
            this == FloatingDragMode.RESIZE_BOTTOM_RIGHT
    }

    private fun FloatingDragMode.hasBottomEdge(): Boolean {
        return this == FloatingDragMode.RESIZE_BOTTOM ||
            this == FloatingDragMode.RESIZE_BOTTOM_LEFT ||
            this == FloatingDragMode.RESIZE_BOTTOM_RIGHT
    }

    companion object {
        private const val DOCK_THRESHOLD_DP = 24f
    }
}

private class KeyboardSideSwitchView(context: Context) : View(context) {
    var destination = KeyboardSide.LEFT
        set(value) {
            field = value
            contentDescription = if (value == KeyboardSide.LEFT) {
                "切换到左侧单手键盘"
            } else {
                "切换到右侧单手键盘"
            }
            invalidate()
        }

    private var theme = KeytaoImeTheme.fallback(context)
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)

    init {
        isClickable = true
        isFocusable = true
        destination = KeyboardSide.LEFT
        elevation = 0f
    }

    fun updateTheme(next: KeytaoImeTheme) {
        if (theme === next) return
        theme = next
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val rect = RectF(0f, 0f, width.toFloat(), height.toFloat())
        val radius = dp(theme.keyCornerRadiusDp)

        paint.style = Paint.Style.FILL
        paint.color = theme.key.shadowColor.toArgb()
        val shadow = RectF(rect).apply { offset(0f, dp(theme.key.shadowOffsetY)) }
        canvas.drawRoundRect(shadow, radius, radius, paint)
        paint.color = if (isPressed) {
            theme.key.pressedBackground.toArgb()
        } else {
            theme.key.background.toArgb()
        }
        canvas.drawRoundRect(rect, radius, radius, paint)

        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(theme.key.borderWidth)
        paint.color = theme.key.borderColor.toArgb()
        if (paint.strokeWidth > 0f) canvas.drawRoundRect(rect, radius, radius, paint)

        val iconColor = if (isPressed) {
            theme.key.pressedForeground.toArgb()
        } else {
            theme.keyForeground.toArgb()
        }
        val iconTf = KeytaoTablerIcons.typeface(context)
        val glyph = if (destination == KeyboardSide.LEFT) {
            if (iconTf != null) KeytaoTablerIcons.CHEVRON_LEFT else KeytaoTablerIcons.FALLBACK_CHEVRON_LEFT
        } else {
            if (iconTf != null) KeytaoTablerIcons.CHEVRON_RIGHT else KeytaoTablerIcons.FALLBACK_CHEVRON_RIGHT
        }
        paint.style = Paint.Style.FILL
        paint.color = iconColor
        paint.textAlign = Paint.Align.CENTER
        paint.typeface = iconTf ?: theme.typeface
        val desiredSize = minOf(width, height) * 0.56f
        val baseline = if (iconTf != null) {
            paint.textSize = desiredSize
            height / 2f - (paint.ascent() + paint.descent()) / 2f
        } else {
            val fitted = KeytaoInkText.fitInBox(paint, desiredSize, height.toFloat(), maxFillRatio = 0.80f)
            height / 2f + fitted.baselineOffsetPx
        }
        canvas.drawText(glyph, width / 2f, baseline, paint)
    }

    override fun drawableStateChanged() {
        super.drawableStateChanged()
        invalidate()
    }

    private fun dp(value: Float): Float = value * resources.displayMetrics.density
}
