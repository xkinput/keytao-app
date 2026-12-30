package ink.rea.keytao_app

import java.io.File
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * Independent review proof tests for `perf/android-keyboard` (base 2613cd5c..2d2e4127).
 *
 * Each test asserts the required invariant and FAILS against current product code (`2d2e4127`),
 * proving a real defect without modifying product code.
 */
class KeytaoPerfAndroidReviewProofTest {
    private lateinit var tempDir: File

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("keytao-perf-review-proof").toFile()
        KeytaoAndroidPaths.resetUserRootCacheForTests()
    }

    @After
    fun tearDown() {
        KeytaoAndroidPaths.resetUserRootCacheForTests()
        tempDir.deleteRecursively()
    }

    private fun readMain(fileName: String): String =
        File("src/main/kotlin/ink/rea/keytao_app/$fileName").readText()

    @Test
    fun proof1a_restingKeysSignatureAndCachedMetricsCoverAllDrawKeyInputs() {
        val view = readMain("KeytaoKeyboardView.kt")
        val restingSig = view
            .substringAfter("private fun currentRestingKeysSignature(")
            .substringBefore("private fun computeKeyRestingCutout(")
        val ensureResolved = view
            .substringAfter("private fun ensureResolvedKeyStates(")
            .substringBefore("private fun buildResolvedKeyDrawState(")
        val drawKey = view
            .substringAfter("private fun drawKey(")
            .substringBefore("private fun drawCachedSimpleKeyContent(")

        // 1. Editor layer's toggleSelection key highlights via isActiveKey -> selectionModeActive,
        //    but selectionModeActive is missing from RestingKeysSignature, ensureResolvedKeyStates,
        //    and CachedSimpleKeyMetrics validity checks.
        assertTrue(
            "RestingKeysSignature omits selectionModeActive (editor toggleSelection key stays stale)",
            restingSig.contains("selectionModeActive"),
        )
        assertTrue(
            "ensureResolvedKeyStates / CachedSimpleKeyMetrics omits selectionModeActive",
            ensureResolved.contains("selectionModeActive") || drawKey.contains("cachedMetricsSelection"),
        )

        // 2. Spacebar voice mic icon reads isVoiceInputOfferedFor -> voicePermanentlyDenied,
        //    but currentRestingKeysSignature omits voicePermanentlyDenied from voiceOffered.
        assertTrue(
            "RestingKeysSignature.voiceOffered omits voicePermanentlyDenied",
            restingSig.contains("voicePermanentlyDenied"),
        )

        // 3. Shift key style depends on isTemporaryEnglishActive() via resolvedKeyStyle -> isActiveKey,
        //    but ensureResolvedKeyStates never clears cachedMetrics when temporaryEnglish flips
        //    (e.g. true -> false on Backspace while shiftState remains OFF).
        assertTrue(
            "ensureResolvedKeyStates / CachedSimpleKeyMetrics omits temporaryEnglish so Shift active style stays stale",
            ensureResolved.contains("isTemporaryEnglishActive") || drawKey.contains("cachedMetricsTemporaryEnglish"),
        )

        // 4. System fontScale (scaledDensity) and density affect dp()/sp() in drawKey and CachedSimpleKeyMetrics,
        //    yet neither RestingKeysSignature, CachedSimpleKeyMetrics, nor keyboardLayoutSignature tracks scaledDensity.
        val layoutSig = view
            .substringAfter("private fun keyboardLayoutSignature(): String {")
            .substringBefore("private fun invalidateKeyboardLayoutCache()")
        assertTrue(
            "RestingKeysSignature omits scaledDensity (system font scale change leaves old key label sizes)",
            restingSig.contains("scaledDensity") || restingSig.contains("fontScale"),
        )
        assertTrue(
            "keyboardLayoutSignature omits scaledDensity so KeyRect.cachedMetrics survives fontScale changes",
            layoutSig.contains("scaledDensity") || layoutSig.contains("fontScale"),
        )
    }

    @Test
    fun proof1a_backgroundSignatureCoversDensityAndBottomInsetDependencies() {
        val view = readMain("KeytaoKeyboardView.kt")
        val bgSig = view
            .substringAfter("private fun currentBackgroundSignature()")
            .substringBefore("private fun drawBackgroundCached(")

        assertTrue(
            "BackgroundSignature omits display density (dp() border, radius, shadow, and bottom divider go stale)",
            bgSig.contains("density"),
        )
        assertTrue(
            "BackgroundSignature omits bottomReservedInset dependencies (showCandidateStrip / keyboardLayer / candidateBarHeightDp)",
            bgSig.contains("bottomReservedInset") || bgSig.contains("candidateStrip") || bgSig.contains("keyboardLayer"),
        )
    }

    @Test
    fun proof1a_unifiedStaticCutoutNeighborPadMatchesBlurAndPreservesCandidateBarZOrder() {
        val view = readMain("KeytaoKeyboardView.kt")
        val unified = view
            .substringAfter("private fun drawUnifiedStaticKeyboardAndActiveKeys(")
            .substringBefore("private fun drawKeyboard(")
        val onDraw = view
            .substringAfter("override fun onDraw(canvas: Canvas) {")
            .substringBefore("private fun emptyFrameRecovery(")

        // Neighbor discovery hardcodes `val pad = dp(8f)`, which is smaller than blurred themes'
        // shadow blur pad (`dp(6f) * 2.2f + offsetY = 13.2dp+`), leaving clipped notches in neighbor shadows.
        assertFalse(
            "drawUnifiedStaticKeyboardAndActiveKeys hardcodes dp(8f) neighbor pad, clipping blurred neighbor shadows",
            unified.contains("val pad = dp(8f)"),
        )

        // Unified path draws keys BEFORE drawCandidateBar, inverting Z-order relative to the uncached
        // path where drawCandidateBar runs before drawKeyboard (covering top-row key shadows / drawOnTop pop).
        val unifiedBranch = onDraw.substringAfter("if (canUseUnifiedStaticSurface)").substringBefore("} else {")
        val keysPos = unifiedBranch.indexOf("drawUnifiedStaticKeyboardAndActiveKeys(")
        val barPos = unifiedBranch.indexOf("drawCandidateBar(")
        assertTrue(
            "Unified static path draws keys before drawCandidateBar, inverting Z-order vs uncached onDraw",
            barPos in 0 until keysPos,
        )
    }

    @Test
    fun proof1a_symbolOpticalOffsetCacheAvoids32BitHashCollisionsAndLabelCacheIsWired() {
        // Prove two distinct short strings collide under String.hashCode().
        assertEquals("Aa".hashCode(), "BB".hashCode())
        assertNotEquals("Aa", "BB")

        val view = readMain("KeytaoKeyboardView.kt")
        val optical = view
            .substringAfter("private fun symbolOpticalOffsetX(")
            .substringBefore("private fun drawSearchMagnifier(")
        assertFalse(
            "symbolOpticalOffsetX keys HashMap on text.hashCode() (32-bit collision returns wrong glyph offset)",
            optical.contains("text.hashCode()"),
        )

        // KeytaoKeyLabelMeasureCache and KeytaoStaticLayerTracker.computeCutout exist only in tests
        // and are never used by KeytaoKeyboardView; moreover KeytaoKeyLabelMeasureCache.Key omits stepPx.
        val cache = KeytaoKeyLabelMeasureCache()
        val withCoarseStep = cache.getOrFit(
            text = "ABCDEF",
            widthPx = 100f,
            heightPx = 100f,
            initialSizePx = 50f,
            minSizePx = 10f,
            maxWidthPx = 40f,
            stepPx = 10f,
            typefaceIdentity = 1,
        ) { t, sz -> t.length * sz * 0.5f } // fits at size <= 13.33 -> coarse step 10 lands on 10f
        val withFineStep = cache.getOrFit(
            text = "ABCDEF",
            widthPx = 100f,
            heightPx = 100f,
            initialSizePx = 50f,
            minSizePx = 10f,
            maxWidthPx = 40f,
            stepPx = 1f,
            typefaceIdentity = 1,
        ) { t, sz -> t.length * sz * 0.5f } // fine step 1 should land on 13f
        assertEquals(
            "KeytaoKeyLabelMeasureCache.Key ignores stepPx and returns coarse cached result for finer step",
            13f,
            withFineStep,
            0.01f,
        )
        assertTrue(
            "KeytaoKeyLabelMeasureCache is dead code never referenced by KeytaoKeyboardView",
            view.contains("KeytaoKeyLabelMeasureCache"),
        )
    }

    @Test
    fun proof1a_materialYouWallpaperPaletteSyncedOnThemeFastPath() {
        val themeKt = readMain("KeytaoTheme.kt")
        val fastPath = themeKt
            .substringAfter("fun cachedForCurrentSchemeOrNull(")
            .substringBefore("fun resolve(context: Context): KeytaoImeTheme")
        val isStale = themeKt
            .substringAfter("fun isStale(")
            .substringBefore("private fun resolveLocked(")

        // Neither cachedForCurrentSchemeOrNull nor isStale calls KeytaoSystemPalette.sync(context),
        // so a Material You wallpaper change with unchanged light/dark scheme stays stale indefinitely.
        assertTrue(
            "KeytaoThemeResolver.cachedForCurrentSchemeOrNull skips KeytaoSystemPalette.sync (stale Material You colors)",
            fastPath.contains("KeytaoSystemPalette.sync") || isStale.contains("KeytaoSystemPalette.sync"),
        )
    }

    @Test
    fun proof2_fileObserverAndSignaturesDetectSubfoldersDirReplaceAndInPlaceFontReplace() {
        val service = readMain("KeytaoInputMethodService.kt")
        val configKt = readMain("KeytaoAndroidImeConfig.kt")
        val themeKt = readMain("KeytaoTheme.kt")

        val observerFn = service
            .substringAfter("private fun updateReloadStampObserver()")
            .substringBefore("private fun stopReloadStampObserver()")

        // 1. Directory delete/replace/unmount keeps the same path string with a new inode;
        //    checking only `reloadStampObservedDir == dir.absolutePath` leaves a dead watch forever.
        assertTrue(
            "updateReloadStampObserver compares only path string, missing replaced directory inode (DELETE_SELF/MOVE_SELF/UNMOUNT)",
            observerFn.contains("st_ino") || observerFn.contains("DELETE_SELF") || observerFn.contains("IN_IGNORED"),
        )

        // 2. Subdirectories (keyboards/, theme-backgrounds/, fonts/, key-sounds/) are not watched
        //    by a non-recursive FileObserver on userRoot, and KeytaoAndroidImeConfig.load ignores keyboards/.
        val loadFn = configKt
            .substringAfter("fun load(context: Context): KeytaoAndroidImeConfig {")
            .substringBefore("internal fun parseSources(")
        assertTrue(
            "KeytaoAndroidImeConfig.load signature ignores keyboards/ directory changes while keyboard.yaml is unchanged",
            loadFn.contains("keyboards"),
        )

        // 3. Replacing a user font file in place under the same path does not change fonts/ directory mtime,
        //    so directoryMtimeSignature(fontsDir) stays identical even though the font bytes changed!
        val fontsDir = File(tempDir, "fonts").apply { mkdirs() }
        val fontFile = File(fontsDir, "custom.ttf").apply { writeBytes(ByteArray(128) { 1 }) }
        val sigBefore = directoryMtimeSignature(fontsDir)
        // Overwrite existing file in place (truncate + write) without adding/removing directory entries.
        fontFile.writeBytes(ByteArray(256) { 2 })
        fontFile.setLastModified(System.currentTimeMillis() + 5_000L)
        val sigAfter = directoryMtimeSignature(fontsDir)
        assertNotEquals(
            "Replacing a user font file under the same path leaves directoryMtimeSignature(fontsDir) unchanged",
            sigBefore,
            sigAfter,
        )
        assertTrue(
            "KeytaoThemeResolver must stat active font file or theme-backgrounds file, not only fonts/ dir mtime",
            themeKt.contains("theme-backgrounds") && themeKt.substringAfter("fun resolveLocked(").contains("effectiveFile"),
        )
    }

    @Test
    fun proof3_storagePermissionRevocationNotMaskedBy2sTtlOrIsUserRootResolved() {
        val paths = readMain("KeytaoAndroidPaths.kt")
        val service = readMain("KeytaoInputMethodService.kt")
        val loadPres = service
            .substringAfter("private fun loadPresentationConfig()")
            .substringBefore("private fun resolvePresentationTheme()")

        // 1. userRootOrNull skips hasStorageAccess / isUnlockedAndMounted for 2 seconds.
        assertFalse(
            "KeytaoAndroidPaths caches permission & mount status for 2 s, returning inaccessible root after revocation/unmount",
            paths.contains("verifiedAccessTtlNs = 2_000_000_000L"),
        )
        // 2. loadPresentationConfig checks isUserRootResolved() which only reads `cachedRoot != null`
        //    and never re-verifies access even after 2 seconds.
        assertFalse(
            "loadPresentationConfig fast path relies on KeytaoAndroidPaths.isUserRootResolved() without verifying storage access",
            loadPres.contains("KeytaoAndroidPaths.isUserRootResolved()"),
        )
    }

    @Test
    fun proof4_deployCoordinatorMustNotKillProcessWhileBlockingMainThreadOrIgnoringStopSelfResult() {
        val deploy = readMain("KeytaoRimeDeployService.kt")
        val completeBatch = deploy
            .substringAfter("private fun completeBatch(")
            .substringBefore("private fun cancelPendingProcessExit()")
        val scheduleExit = deploy
            .substringAfter("private fun scheduleProcessExit()")
            .substringBefore("private fun deliverResult(")

        // 1. Must check the boolean return of stopSelfResult(lastStartId) before scheduling process exit,
        //    otherwise a newer startId already dispatched by AMS is ignored and killed.
        assertTrue(
            "completeBatch ignores boolean return of stopSelfResult(lastStartId) before calling scheduleProcessExit()",
            completeBatch.contains("if (stopSelfResult(lastStartId))") || completeBatch.contains("= stopSelfResult(lastStartId)"),
        )
        // 2. Must NOT block the main thread for up to 200ms in KeytaoRuntimeLog.flush(200) right before
        //    Process.killProcess(Process.myPid()), which widens the window where AMS queues a new startService
        //    on the main looper and gets killed.
        assertFalse(
            "scheduleProcessExit blocks mainHandler in KeytaoRuntimeLog.flush(200) immediately before Process.killProcess",
            scheduleExit.contains("KeytaoRuntimeLog.flush(200)") && scheduleExit.contains("Process.killProcess"),
        )
        // 3. Service must override onDestroy to cancel pendingProcessExit.
        assertTrue(
            "KeytaoRimeDeployService does not cancel pendingProcessExit in onDestroy()",
            deploy.contains("override fun onDestroy()"),
        )
    }

    @Test
    fun proof5_voiceAvailabilityMustNotFlashSpacebarOnFirstOpenOrStickStaleFor10s() {
        val service = readMain("KeytaoInputMethodService.kt")
        val onCreate = service
            .substringAfter("override fun onCreateInputView(): View {")
            .substringBefore("override fun onFinishInputView(")
        val refreshVoiceInput = service
            .substringAfter("private fun refreshVoiceInput() {")
            .substringBefore("private fun ")

        // onCreateInputView runs scheduleVoiceAvailabilityRefresh() (async) then immediately calls
        // refreshVoiceInput() with voiceRecognitionAvailable == false, causing spacebar mic icon
        // to be missing on first open and jump in later (re-ellipsizing spacebar and re-recording static layer).
        assertFalse(
            "onCreateInputView leaves voiceRecognitionAvailable=false on first draw via async scheduleVoiceAvailabilityRefresh()",
            onCreate.contains("scheduleVoiceAvailabilityRefresh()"),
        )
        // Even on first open, refreshVoiceInput still reads isPermanentlyDenied synchronously on UI thread.
        assertFalse(
            "refreshVoiceInput falls back to synchronous SharedPreferences read on UI thread",
            refreshVoiceInput.contains("KeytaoVoicePermissionActivity.isPermanentlyDenied(this)"),
        )
    }

    @Test
    fun proof6_onTrimMemoryWhileVisibleMustNotDropBackgroundImageWithoutReload() {
        val view = readMain("KeytaoKeyboardView.kt")
        val onTrim = view
            .substringAfter("fun onTrimMemory(level: Int) {")
            .substringBefore("fun releaseKeySoundPlayer()")

        // Calling trimCachesWhileHidden() unconditionally on TRIM_MEMORY_RUNNING_CRITICAL drops
        // keyboardImage even when the keyboard is currently shown, with no reload or invalidate().
        assertFalse(
            "onTrimMemory calls trimCachesWhileHidden() on TRIM_MEMORY_RUNNING_CRITICAL without checking visibility/reloading",
            onTrim.contains("TRIM_MEMORY_RUNNING_CRITICAL") &&
                onTrim.substringBefore("TRIM_MEMORY_BACKGROUND").contains("trimCachesWhileHidden()"),
        )
    }

    @Test
    fun proof7_floatingMoveInPlaceUpdatesInsetsOnCancelClampsOverlaysAndResetsOnRotation() {
        val host = readMain("KeytaoKeyboardHost.kt")
        val cancelDrag = host
            .substringAfter("private fun cancelDrag() {")
            .substringBefore("private fun resetDragState()")
        val offsetInPlace = host
            .substringAfter("private fun offsetFloatingChildrenInPlace(): Boolean {")
            .substringBefore("private fun finishDrag(")
        val updatePres = host
            .substringAfter("fun updatePresentation(")
            .substringBefore("fun updateTheme(")

        // 1. cancelDrag must call requestLayout() so ViewRootImpl recomputes IME touchableRegion insets
        //    after offsetFloatingChildrenInPlace() skipped layout passes during MOVE.
        assertTrue(
            "cancelDrag() omits requestLayout(), leaving IME touchableRegion stuck at pre-drag position",
            cancelDrag.contains("requestLayout()"),
        )
        // 2. offsetFloatingChildrenInPlace must clamp aiPanel / floatingCodeView bounds instead of
        //    blindly adding dy (which pushes live AI panel above top of screen < 0).
        assertTrue(
            "offsetFloatingChildrenInPlace blindly offsets aiPanel without coerceAtLeast(0) clamping like onLayout()",
            offsetInPlace.contains("coerceAtLeast(0)") || offsetInPlace.contains("floatingCodeBounds("),
        )
        // 3. Rotation while in FLOATING mode must reset active drag state (dragStartRect is in old orientation).
        assertTrue(
            "updatePresentation only resets drag state when leaving FLOATING mode, leaving stale portrait dragStartRect across rotation",
            updatePres.contains("this.isLandscape != isLandscape") &&
                updatePres.substringAfter("if (layoutState.mode != KeyboardLayoutMode.FLOATING").substringBefore("}").contains("resetDragState") &&
                updatePres.contains("isLandscape != isLandscape || layoutState.mode != KeyboardLayoutMode.FLOATING") ||
                updatePres.contains("if (layoutState.mode != KeyboardLayoutMode.FLOATING || orientationChanged)"),
        )
    }

    @Test
    fun proof8_backgroundBitmapRedecodesWhenSurfaceGrowsOrRotates() {
        // Demonstrate target-size downscaling loss on portrait -> landscape rotation:
        // A 4000x3000 user photo decoded for portrait 1080x861 gets sampleSize=2 (2000x1500)
        // and coverScale=0.574 (<0.8) -> scaled to 1148x861; rotated to 2400x700 it is >2x too small!
        val portraitSample = KeyboardBackgroundImage.computeSampleSize(4000, 3000, 1080, 861)
        val landscapeSample = KeyboardBackgroundImage.computeSampleSize(4000, 3000, 2400, 700)
        assertEquals(2, portraitSample)
        assertEquals(1, landscapeSample)

        val view = readMain("KeytaoKeyboardView.kt")
        val onSizeChanged = view
            .substringAfter("override fun onSizeChanged(")
            .substringBefore("private fun updateKeyboardOutline()")
        val updateBg = view
            .substringAfter("private fun updateBackgroundImage() {")
            .substringBefore("private fun updateBackgroundGradient()")

        assertTrue(
            "onSizeChanged() never triggers updateBackgroundImage() when keyboard grows or rotates to landscape",
            onSizeChanged.contains("updateBackgroundImage()"),
        )
        assertTrue(
            "updateBackgroundImage() ignores targetW/targetH in its cache guard so growing surface stays blurry",
            updateBg.contains("targetW") && updateBg.substringBefore("if (file == null)").contains("targetW"),
        )
    }

    @Test
    fun proof9_renderNodesAndBackgroundCallbacksCleanedUpOnDetachAndDestroy() {
        val view = readMain("KeytaoKeyboardView.kt")
        val service = readMain("KeytaoInputMethodService.kt")

        val onDetach = view
            .substringAfter("override fun onDetachedFromWindow() {")
            .substringBefore("override fun onWindowFocusChanged(")
        val onDestroy = service
            .substringAfter("override fun onDestroy() {")
            .substringBefore("override fun onCreateInputView(")

        assertTrue(
            "KeytaoKeyboardView.onDetachedFromWindow() never discards RenderNode static layers",
            onDetach.contains("discardStaticLayerNodes") || onDetach.contains("trimCachesWhileHidden"),
        )
        assertTrue(
            "KeytaoInputMethodService.onDestroy() never releases keyboardView static RenderNodes/bitmaps",
            onDestroy.contains("trimCachesWhileHidden") || onDestroy.contains("discardStaticLayerNodes"),
        )
    }
}
