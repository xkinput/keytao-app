package ink.rea.keytao_app

import android.util.Log
import dalvik.system.BaseDexClassLoader
import org.json.JSONArray
import org.json.JSONObject

object KeytaoNativeBridge {
    private const val libraryName = "keytao_app_bridge"

    val loaded: Boolean = runCatching {
        System.loadLibrary(libraryName)
        true
    }.onFailure {
        // JNI is unavailable here; never include loader messages or filesystem paths.
        runCatching { Log.e("KeytaoNative", "{\"cat\":\"error\",\"ev\":\"native_lib_missing\"}") }
    }.getOrDefault(false)

    fun configureLibjd(dataDir: String) {
        if (!loaded) return
        val loader = javaClass.classLoader as? BaseDexClassLoader
        nativeConfigureLibjd(dataDir, loader?.findLibrary("jd-engine"))
    }

    private external fun nativeConfigureLibjd(dataDir: String, libraryPath: String?)

    fun speechModelPath(dataDir: String, modelId: String = "sensevoice-small"): String? {
        if (!loaded || dataDir.isBlank() || modelId.isBlank()) return null
        return runCatching { nativeSpeechModelPath(dataDir, modelId) }
            .getOrNull()
            ?.takeIf { it.isNotBlank() }
    }

    private external fun nativeSpeechModelPath(dataDir: String, modelId: String): String?

    external fun nativeClaimLuaAction(userDir: String): String?

    inline fun rtLog(
        level: Int,
        cat: String,
        ev: String,
        durMs: Double = Double.NaN,
        noinline build: (JSONObject.() -> Unit)? = null,
    ) {
        if (!loaded || !runCatching { nativeLogEnabled(level) }.getOrDefault(false)) return
        val kv = runCatching { build?.let { JSONObject().apply(it).toString() } }.getOrNull()
        runCatching { nativeLogEvent(level, cat, ev, durMs, kv) }
    }

    fun configureSystemFontCache(
        cachePath: String,
        buildFingerprint: String?,
        nonBlocking: Boolean,
    ) {
        if (!loaded || cachePath.isBlank()) return
        runCatching { nativeConfigureSystemFontCache(cachePath, buildFingerprint, nonBlocking) }
    }

    fun warmSystemFontCache(): Boolean {
        if (!loaded) return false
        return runCatching { nativeWarmSystemFontCache() }.getOrDefault(false)
    }

    fun takeSystemFontCacheNeedsWarm(): Boolean {
        if (!loaded) return false
        return runCatching { nativeTakeSystemFontCacheNeedsWarm() }.getOrDefault(false)
    }

    fun resolveThemeJson(
        defaultThemePath: String?,
        userThemePath: String?,
        systemColorScheme: String?,
    ): String? {
        if (!loaded) return null
        return runCatching { nativeResolveThemeJson(defaultThemePath, userThemePath, systemColorScheme) }
            .getOrNull()
            ?.takeIf { it.isNotBlank() }
    }

    fun writeThemeUi(path: String, colorScheme: String, accentHex: String?): Boolean {
        if (!loaded) return false
        return runCatching { nativeWriteThemeUi(path, colorScheme, accentHex) }.getOrDefault(false)
    }

    fun syncSystemPalette(path: String, paletteJson: String?): Boolean {
        if (!loaded) return false
        return runCatching { nativeSyncSystemPalette(path, paletteJson) }.getOrDefault(false)
    }

    fun writeThemeAppearance(
        path: String,
        colorScheme: String,
        accentHex: String?,
        cornerRadius: Float,
        backgroundHex: String?,
    ): Boolean {
        if (!loaded) return false
        return runCatching {
            nativeWriteThemeAppearance(path, colorScheme, accentHex, cornerRadius, backgroundHex)
        }.getOrDefault(false)
    }

    fun defaultKeyboardYaml(): String? {
        if (!loaded) return null
        return runCatching { nativeDefaultKeyboardYaml() }
            .getOrNull()
            ?.takeIf { it.isNotBlank() }
    }

    fun resolveKeyboardJson(
        defaultKeyboardPath: String?,
        userKeyboardPath: String?,
    ): String? {
        if (!loaded) return null
        return runCatching { nativeResolveKeyboardJson(defaultKeyboardPath, userKeyboardPath) }
            .getOrNull()
            ?.takeIf { it.isNotBlank() }
    }

    fun listKeyboardsJson(userKeyboardPath: String?): String? {
        if (!loaded || userKeyboardPath.isNullOrBlank()) return null
        return runCatching { nativeListKeyboardsJson(userKeyboardPath) }
            .getOrNull()
            ?.takeIf { it.isNotBlank() }
    }

    fun applyKeyboard(userKeyboardPath: String?, keyboardId: String): Boolean {
        if (!loaded || userKeyboardPath.isNullOrBlank()) return false
        return runCatching { nativeApplyKeyboard(userKeyboardPath, keyboardId) == 1 }
            .getOrDefault(false)
    }

    fun listThemesJson(themePath: String?): String? {
        if (!loaded || themePath.isNullOrBlank()) return null
        return runCatching { nativeListThemesJson(themePath) }
            .getOrNull()
            ?.takeIf { it.isNotBlank() }
    }

    fun applyTheme(themePath: String?, themeId: String): Boolean {
        if (!loaded || themePath.isNullOrBlank()) return false
        return runCatching { nativeApplyTheme(themePath, themeId) }.getOrDefault(false)
    }

    fun hasDeployedSchema(userDir: String): Boolean {
        if (!loaded) return false
        return runCatching { nativeHasDeployedSchema(userDir) }.getOrDefault(false)
    }

    fun isolatedSchemaState(userDir: String): Readiness? {
        if (!loaded) return null
        return when (runCatching { nativeIsolatedSchemaState(userDir) }.getOrNull()) {
            0 -> Readiness.NOT_INSTALLED
            1 -> Readiness.NOT_DEPLOYED
            2 -> Readiness.READY
            else -> null
        }
    }

    fun deploymentInProgress(userDir: String): Boolean =
        loaded && runCatching { nativeDeploymentInProgress(userDir) }.getOrDefault(false)

    fun deploymentBlocksInput(userDir: String): Boolean =
        loaded && runCatching { nativeDeploymentBlocksInput(userDir) }.getOrDefault(false)

    fun deploymentHint(userDir: String): String? =
        if (loaded) runCatching { nativeDeploymentHint(userDir) }.getOrNull() else null

    fun deploymentProgressMessage(userDir: String): String? =
        if (loaded) runCatching { nativeDeploymentProgressMessage(userDir) }.getOrNull() else null

    fun schemeOperationProgress(userDir: String): String? =
        if (loaded) runCatching { nativeSchemeOperationProgress(userDir) }.getOrNull() else null

    fun deploymentKeyPressed(userDir: String): String? =
        if (loaded) runCatching { nativeDeploymentKeyPressed(userDir) }.getOrNull() else null

    fun resetDeploymentInput() {
        if (loaded) runCatching { nativeResetDeploymentInput() }
    }

    fun retainSession(session: Long): Long =
        if (loaded && session != 0L) runCatching { nativeRetainSession(session) }.getOrDefault(0L) else 0L

    fun prewarm(session: Long): Boolean =
        loaded && runCatching { nativePrewarm(session) }.getOrDefault(false)

    internal fun completeDeployment(userDir: String): Boolean {
        check(KeytaoAndroidPaths.testRootOverride?.absolutePath == userDir) {
            "Complete deployment fixture requires a test root"
        }
        if (!loaded) return false
        return runCatching { nativeCompleteDeployment(userDir) }.getOrDefault(false)
    }

    fun init(userDir: String, deploy: Boolean): Boolean {
        if (!loaded) return false
        return runCatching { nativeInit(userDir, deploy) }.getOrDefault(false).also {
            KeytaoRuntimeLog.nativeInitialized()
        }
    }

    fun reinitialize(userDir: String): Boolean {
        if (!loaded) return false
        return runCatching { nativeReinitialize(userDir) }.getOrDefault(false).also {
            KeytaoRuntimeLog.nativeInitialized()
        }
    }

    fun engineEnabled(userDir: String): Boolean =
        !loaded || runCatching { nativeEngineEnabled(userDir) }.getOrDefault(true)

    fun suspendEngine(userDir: String): Boolean =
        loaded && runCatching { nativeSuspendEngine(userDir) }.getOrDefault(false)

    fun createSession(): Long {
        if (!loaded) return 0L
        return runCatching { nativeCreateSession() }.getOrDefault(0L)
    }

    fun destroySession(session: Long) {
        if (!loaded || session == 0L) return
        runCatching { nativeDestroySession(session) }
    }

    fun sessionState(session: Long): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(runCatching { nativeSessionState(session) }.getOrNull())
    }

    fun drainPendingState(session: Long): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(runCatching { nativeDrainPendingState(session) }.getOrNull())
    }

    fun processKey(session: Long, keyValue: Int, modifiers: Int): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeProcessKey(session, keyValue, modifiers) }.getOrNull()
        )
    }

    fun processEnter(session: Long): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeProcessEnter(session) }.getOrNull()
        )
    }

    fun selectCandidate(session: Long, index: Int): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeSelectCandidate(session, index) }.getOrNull()
        )
    }

    fun deleteCandidate(session: Long, index: Int): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeDeleteCandidate(session, index) }.getOrNull()
        )
    }

    fun candidateIsUserPhrase(session: Long, index: Int): Boolean {
        return loaded && session != 0L &&
            runCatching { nativeCandidateIsUserPhrase(session, index) }.getOrDefault(false)
    }

    fun selectCandidateGlobal(session: Long, index: Int, nativeOnly: Boolean = false): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeSelectCandidateGlobal(session, index, nativeOnly) }.getOrNull()
        )
    }

    fun allCandidates(session: Long, limit: Int): List<KeytaoCandidate> {
        if (!loaded || session == 0L) return emptyList()
        return KeytaoImeState.parseCandidateArray(
            runCatching { nativeAllCandidates(session, limit.coerceAtLeast(0)) }.getOrNull()
        )
    }

    fun listSchemas(session: Long): List<KeytaoRimeSchema> {
        if (!loaded || session == 0L) return emptyList()
        return KeytaoRimeSchema.parseArray(runCatching { nativeListSchemas(session) }.getOrNull())
    }

    fun listSwitcherPackages(session: Long): List<KeytaoRimeSwitcherPackage> {
        if (!loaded || session == 0L) return emptyList()
        return KeytaoRimeSwitcherPackage.parseArray(
            runCatching { nativeListSwitcherPackages(session) }.getOrNull()
        )
    }

    fun schemaSwitches(session: Long): List<KeytaoRimeSchemaSwitch> {
        if (!loaded || session == 0L) return emptyList()
        return KeytaoRimeSchemaSwitch.parseArray(
            runCatching { nativeSchemaSwitches(session) }.getOrNull()
        )
    }

    fun currentSchema(session: Long): KeytaoRimeSchema? {
        if (!loaded || session == 0L) return null
        return KeytaoRimeSchema.fromJson(runCatching { nativeCurrentSchema(session) }.getOrNull())
    }

    fun selectSchema(session: Long, schemaId: String): KeytaoImeState? {
        if (!loaded || session == 0L || schemaId.isBlank()) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeSelectSchema(session, schemaId) }.getOrNull()
        )
    }

    fun selectPackageSchema(session: Long, packageKey: String, schemaId: String): KeytaoImeState? {
        if (!loaded || session == 0L || packageKey.isBlank() || schemaId.isBlank()) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeSelectPackageSchema(session, packageKey, schemaId) }.getOrNull()
        )
    }

    fun getOption(session: Long, optionName: String): Boolean {
        if (!loaded || session == 0L || optionName.isBlank()) return false
        return runCatching { nativeGetOption(session, optionName) }.getOrDefault(false)
    }

    fun setOption(session: Long, optionName: String, enabled: Boolean): KeytaoImeState? {
        if (!loaded || session == 0L || optionName.isBlank()) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeSetOption(session, optionName, enabled) }.getOrNull()
        )
    }

    fun setSwitchOptions(session: Long, options: List<Pair<String, Boolean>>): KeytaoImeState? {
        if (!loaded || session == 0L || options.isEmpty()) return null
        val payload = JSONArray().apply {
            for ((name, enabled) in options) {
                if (name.isBlank()) continue
                put(JSONObject().put("name", name).put("enabled", enabled))
            }
        }
        if (payload.length() == 0) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeSetSwitchOptions(session, payload.toString()) }.getOrNull()
        )
    }

    fun changePage(session: Long, backward: Boolean): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeChangePage(session, backward) }.getOrNull()
        )
    }

    fun reset(session: Long): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(runCatching { nativeReset(session) }.getOrNull())
    }

    fun commitComposition(session: Long): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(runCatching { nativeCommitComposition(session) }.getOrNull())
    }

    fun clearComposition(session: Long): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(runCatching { nativeClearComposition(session) }.getOrNull())
    }

    /**
     * Sensitive editors turn composing off so keys never reach librime, which is
     * also what keeps them out of the user dictionary.
     */
    fun setInputPolicy(session: Long, composing: Boolean, learning: Boolean, candidateWordActions: Boolean): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeSetEditorPolicy(session, composing, learning, candidateWordActions) }.getOrNull()
        )
    }

    /**
     * The X11 keysym for a soft keyboard key, or 0 when the text has to be
     * committed straight to the editor instead of going through Rime.
     */
    fun textToKeysym(text: String): Int {
        if (!loaded) return 0
        return runCatching { nativeTextToKeysym(text) }.getOrDefault(0)
    }

    fun shouldBypassKey(session: Long, keyValue: Int, modifiers: Int): Boolean {
        if (!loaded || session == 0L) return false
        return runCatching { nativeShouldBypassKey(session, keyValue, modifiers) }.getOrDefault(false)
    }

    /** Turn a Unicode scalar offset into the UTF-16 offset `InputConnection` counts in. */
    fun utf16OffsetFromChars(text: String, charOffset: Int): Int {
        if (!loaded) return charOffset.coerceIn(0, text.length)
        return runCatching { nativeUtf16OffsetFromChars(text, charOffset) }
            .getOrDefault(charOffset.coerceIn(0, text.length))
    }

    /**
     * Signature of the reload signal keytao-core writes after a deployment, or
     * null when no reload has been requested yet.
     */
    fun reloadStampSignature(userDir: String): String? {
        if (!loaded) return null
        return runCatching { nativeReloadStampSignature(userDir) }
            .getOrNull()
            ?.takeIf { it.isNotBlank() }
    }

    fun reloadStampPath(userDir: String): String? {
        if (!loaded) return null
        return runCatching { nativeReloadStampPath(userDir) }
            .getOrNull()
            ?.takeIf { it.isNotBlank() }
    }

    fun quickAddUserWord(
        userDir: String,
        packageKey: String?,
        schemaId: String?,
        word: String,
        code: String,
    ): QuickAddWordResult {
        if (!loaded) return QuickAddWordResult(ok = false, error = "本地输入法核心未就绪")
        val raw = runCatching {
            nativeQuickAddUserWord(userDir, packageKey, schemaId, word, code)
        }.getOrNull() ?: return QuickAddWordResult(ok = false, error = "写入用户词库失败")
        return runCatching {
            val json = JSONObject(raw)
            QuickAddWordResult(
                ok = json.optBoolean("ok", false),
                message = json.optString("message").ifBlank { null },
                error = json.optString("error").ifBlank { null },
                alreadyExists = json.optBoolean("alreadyExists", false),
                needsDeploy = json.optBoolean("needsDeploy", false),
            )
        }.getOrElse { QuickAddWordResult(ok = false, error = "解析加词结果失败") }
    }

    fun setInputHabitsDir(dir: String?) {
        if (!loaded) return
        runCatching { nativeSetInputHabitsDir(dir) }
    }

    fun syncInputHabits() {
        if (!loaded) return
        runCatching { nativeSyncInputHabits() }
    }

    fun memoryReminderStep(): Int {
        if (!loaded) return 0
        return runCatching { nativeMemoryReminderStep() }.getOrDefault(0).coerceAtLeast(0)
    }

    fun markMemoryReminderShown(step: Int): Boolean {
        if (!loaded || step <= 0) return false
        return runCatching { nativeMemoryReminderShown(step) }.getOrDefault(false)
    }

    fun markPredictionInUse(session: Long) {
        if (!loaded || session == 0L) return
        runCatching { nativeMarkPredictionInUse(session) }
    }

    fun forgetHabitSuggestion(session: Long, text: String): KeytaoImeState? {
        if (!loaded || session == 0L || text.isEmpty()) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeForgetHabitSuggestion(session, text) }.getOrNull()
        )
    }

    fun discardPredictionAfterDelete(session: Long) {
        if (!loaded || session == 0L) return
        runCatching { nativeDiscardPredictionAfterDelete(session) }
    }

    fun candidateWordAction(
        userDir: String,
        packageKey: String,
        schemaId: String,
        action: String,
        word: String,
        code: String,
        newWord: String? = null,
        newCode: String? = null,
        restoreChain: List<String>? = null,
    ): CandidateWordActionResult {
        if (!loaded) return CandidateWordActionResult(ok = false, error = "本地输入法核心未就绪")
        val restoreJson = restoreChain?.let { JSONArray(it).toString() }
        val raw = runCatching {
            nativeCandidateWordAction(
                userDir,
                packageKey,
                schemaId,
                action,
                word,
                code,
                newWord,
                newCode,
                restoreJson,
            )
        }.getOrNull() ?: return CandidateWordActionResult(ok = false, error = "更新词库失败")
        return runCatching {
            val json = JSONObject(raw)
            val prevArray = json.optJSONArray("previousChain")
            val prevList = prevArray?.let { arr -> List(arr.length()) { arr.optString(it) } }
            CandidateWordActionResult(
                ok = json.optBoolean("ok", false),
                message = json.optString("message").ifBlank { null },
                error = json.optString("error").ifBlank { null },
                resolvedCode = json.optString("resolvedCode").ifBlank { null },
                needsDeploy = json.optBoolean("needsDeploy", false),
                previousChain = prevList,
            )
        }.getOrElse { CandidateWordActionResult(ok = false, error = "解析词库操作结果失败") }
    }

    fun setAsciiMode(session: Long, enabled: Boolean): KeytaoImeState? {
        if (!loaded || session == 0L) return null
        return KeytaoImeState.fromJson(
            runCatching { nativeSetAsciiMode(session, enabled) }.getOrNull()
        )
    }

    external fun nativeLogEnabled(level: Int): Boolean

    external fun nativeLogEvent(level: Int, cat: String, ev: String, durMs: Double, kvJson: String?)

    external fun nativeLogKeystroke(ms: Double)

    external fun nativeLogDrainKeyStats()

    external fun nativeLogFlush(timeoutMs: Int)

    external fun nativeConfigureSystemFontCache(
        cachePath: String,
        buildFingerprint: String?,
        nonBlocking: Boolean,
    )

    external fun nativeWarmSystemFontCache(): Boolean

    external fun nativeTakeSystemFontCacheNeedsWarm(): Boolean

    external fun nativeResolveThemeJson(
        defaultThemePath: String?,
        userThemePath: String?,
        systemColorScheme: String?,
    ): String

    external fun nativeWriteThemeUi(path: String, colorScheme: String, accentHex: String?): Boolean

    external fun nativeSyncSystemPalette(path: String, paletteJson: String?): Boolean

    external fun nativeWriteThemeAppearance(
        path: String,
        colorScheme: String,
        accentHex: String?,
        cornerRadius: Float,
        backgroundHex: String?,
    ): Boolean

    external fun nativeDefaultKeyboardYaml(): String

    external fun nativeResolveKeyboardJson(
        defaultKeyboardPath: String?,
        userKeyboardPath: String?,
    ): String?

    external fun nativeListKeyboardsJson(userKeyboardPath: String?): String

    external fun nativeApplyKeyboard(userKeyboardPath: String?, keyboardId: String): Int

    external fun nativeListThemesJson(themePath: String?): String

    external fun nativeApplyTheme(themePath: String?, themeId: String): Boolean

    private external fun nativeEngineEnabled(userDir: String): Boolean

    private external fun nativeSuspendEngine(userDir: String): Boolean

    external fun nativeDeployPackages(userDir: String, hasPlan: Boolean): String?

    external fun nativeHasDeployedSchema(userDir: String): Boolean

    external fun nativeIsolatedSchemaState(userDir: String): Int

    external fun nativeDeploymentInProgress(userDir: String): Boolean

    external fun nativeDeploymentBlocksInput(userDir: String): Boolean

    external fun nativeDeploymentHint(userDir: String): String?

    external fun nativeDeploymentProgressMessage(userDir: String): String?

    private external fun nativeSchemeOperationProgress(userDir: String): String?

    external fun nativeDeploymentKeyPressed(userDir: String): String?

    external fun nativeResetDeploymentInput()

    external fun nativeRetainSession(session: Long): Long

    external fun nativePrewarm(session: Long): Boolean

    external fun nativeCompleteDeployment(userDir: String): Boolean

    external fun nativeInit(userDir: String, deploy: Boolean): Boolean

    external fun nativeReinitialize(userDir: String): Boolean

    external fun nativeCreateSession(): Long

    external fun nativeConfigurePrediction(session: Long, dataDir: String, callback: Runnable)

    // Performs a network request. Call from a background thread.
    external fun nativeAiTransform(dataDir: String, requestJson: String): String?

    // Performs a network request. Call from a background thread.
    external fun nativeSuggestKeytaoCodes(word: String): String?

    external fun nativeCancelKeytaoCodeSuggest()

    internal fun suggestKeytaoCodes(word: String): KeytaoCodeSuggestionResult? {
        if (!loaded || word.isBlank()) return null
        val raw = runCatching { nativeSuggestKeytaoCodes(word) }.getOrNull() ?: return null
        return KeytaoCodeSuggestionResult.fromJson(raw)
    }

    internal fun cancelKeytaoCodeSuggest() {
        if (!loaded) return
        runCatching { nativeCancelKeytaoCodeSuggest() }
    }

    external fun nativeTriggerArmedPrediction(session: Long): Boolean

    external fun nativeInvalidatePredictionContext(session: Long)

    external fun nativeDiscardPredictionAfterDelete(session: Long)

    external fun nativeSetInputHabitsDir(dir: String?)

    external fun nativeSyncInputHabits()

    external fun nativeMemoryReminderStep(): Int

    external fun nativeMemoryReminderShown(step: Int): Boolean

    external fun nativeMarkPredictionInUse(session: Long)

    external fun nativeForgetHabitSuggestion(session: Long, text: String): String?

    external fun nativeDestroySession(session: Long)

    external fun nativeSessionState(session: Long): String?

    external fun nativeDrainPendingState(session: Long): String?

    external fun nativeProcessKey(session: Long, keyValue: Int, modifiers: Int): String?

    external fun nativeProcessEnter(session: Long): String?

    external fun nativeSelectCandidate(session: Long, index: Int): String?

    external fun nativeDeleteCandidate(session: Long, index: Int): String?

    external fun nativeCandidateIsUserPhrase(session: Long, index: Int): Boolean

    external fun nativeCandidateWordTarget(session: Long, index: Int): String?

    external fun nativeLoadedPackageKey(session: Long): String?

    external fun nativeSelectCandidateGlobal(session: Long, index: Int, nativeOnly: Boolean): String?

    external fun nativeAllCandidates(session: Long, limit: Int): String?

    external fun nativeListSchemas(session: Long): String?

    external fun nativeListSwitcherPackages(session: Long): String?

    external fun nativeSchemaSwitches(session: Long): String?

    external fun nativeCurrentSchema(session: Long): String?

    external fun nativeSelectSchema(session: Long, schemaId: String): String?

    external fun nativeSelectPackageSchema(session: Long, packageKey: String, schemaId: String): String?

    external fun nativeGetOption(session: Long, optionName: String): Boolean

    external fun nativeSetOption(session: Long, optionName: String, enabled: Boolean): String?

    external fun nativeSetSwitchOptions(session: Long, optionsJson: String): String?

    external fun nativeChangePage(session: Long, backward: Boolean): String?

    external fun nativeReset(session: Long): String?

    external fun nativeCommitComposition(session: Long): String?

    external fun nativeClearComposition(session: Long): String?

    private external fun nativeSetEditorPolicy(session: Long, composing: Boolean, learning: Boolean, candidateWordActions: Boolean): String?

    external fun nativeSetAsciiMode(session: Long, enabled: Boolean): String?

    external fun nativeTextToKeysym(text: String): Int

    external fun nativeShouldBypassKey(session: Long, keyValue: Int, modifiers: Int): Boolean

    external fun nativeUtf16OffsetFromChars(text: String, charOffset: Int): Int

    external fun nativeReloadStampSignature(userDir: String): String?

    external fun nativeReloadStampPath(userDir: String): String

    external fun nativeQuickAddUserWord(
        userDir: String,
        packageKey: String?,
        schemaId: String?,
        word: String,
        code: String,
    ): String?

    external fun nativeCandidateWordAction(
        userDir: String,
        packageKey: String,
        schemaId: String,
        action: String,
        word: String,
        code: String,
        newWord: String?,
        newCode: String?,
        restoreChainJson: String?,
    ): String?

    fun handwritingLoadFile(path: String): Boolean {
        if (!loaded || path.isBlank()) return false
        return runCatching { nativeHandwritingLoadFile(path) }.getOrDefault(false)
    }

    fun handwritingLoadBytes(bytes: ByteArray): Boolean {
        if (!loaded || bytes.isEmpty()) return false
        return runCatching { nativeHandwritingLoadBytes(bytes) }.getOrDefault(false)
    }

    fun handwritingIsLoaded(): Boolean {
        if (!loaded) return false
        return runCatching { nativeHandwritingIsLoaded() }.getOrDefault(false)
    }

    fun handwritingUnload() {
        if (!loaded) return
        runCatching { nativeHandwritingUnload() }
    }

    fun handwritingRecognize(
        pointsXy: FloatArray,
        strokeLengths: IntArray,
        areaWidth: Float,
        areaHeight: Float,
        generation: Long,
        maxCandidates: Int = 10,
        preferSimplified: Boolean = true,
    ): String {
        if (!loaded) {
            return """{"ok":false,"generation":$generation,"cancelled":false,"error":"native_unavailable","candidates":[]}"""
        }
        return runCatching {
            nativeHandwritingRecognize(
                pointsXy,
                strokeLengths,
                areaWidth,
                areaHeight,
                generation,
                maxCandidates,
                preferSimplified,
            )
        }.getOrElse {
            """{"ok":false,"generation":$generation,"cancelled":false,"error":"jni_error","candidates":[]}"""
        }
    }

    fun handwritingModelStatus(dataDir: String): String {
        if (!loaded || dataDir.isBlank()) {
            return """{"state":"failed","id":"handwriting-small","fileName":"ppocrv6-small.kthw","size":5629081,"done":0,"total":5629081,"path":null,"error":"手写模型状态异常"}"""
        }
        return runCatching { nativeHandwritingModelStatus(dataDir) }.getOrElse {
            """{"state":"failed","id":"handwriting-small","fileName":"ppocrv6-small.kthw","size":5629081,"done":0,"total":5629081,"path":null,"error":"手写模型状态异常"}"""
        }
    }

    fun handwritingModelDownload(dataDir: String): String {
        if (!loaded || dataDir.isBlank()) {
            return """{"state":"failed","id":"handwriting-small","fileName":"ppocrv6-small.kthw","size":5629081,"done":0,"total":5629081,"path":null,"error":"手写模型下载异常"}"""
        }
        return runCatching { nativeHandwritingModelDownload(dataDir) }.getOrElse {
            """{"state":"failed","id":"handwriting-small","fileName":"ppocrv6-small.kthw","size":5629081,"done":0,"total":5629081,"path":null,"error":"手写模型下载异常"}"""
        }
    }

    fun handwritingModelCancel() {
        if (!loaded) return
        runCatching { nativeHandwritingModelCancel() }
    }

    fun handwritingSessionCreate(): Long {
        if (!loaded) return 0L
        return runCatching { nativeHandwritingSessionCreate() }.getOrDefault(0L)
    }

    fun handwritingSessionDestroy(session: Long) {
        if (!loaded || session == 0L) return
        runCatching { nativeHandwritingSessionDestroy(session) }
    }

    fun handwritingSessionStrokeDown(session: Long): String {
        if (!loaded || session == 0L) return HANDWRITING_IDLE_RESPONSE_JSON
        return runCatching { nativeHandwritingSessionStrokeDown(session) }.getOrDefault(HANDWRITING_IDLE_RESPONSE_JSON)
    }

    fun handwritingSessionStrokeUp(session: Long): String {
        if (!loaded || session == 0L) return HANDWRITING_IDLE_RESPONSE_JSON
        return runCatching { nativeHandwritingSessionStrokeUp(session) }.getOrDefault(HANDWRITING_IDLE_RESPONSE_JSON)
    }

    fun handwritingSessionStrokeCancel(session: Long): String {
        if (!loaded || session == 0L) return HANDWRITING_IDLE_RESPONSE_JSON
        return runCatching { nativeHandwritingSessionStrokeCancel(session) }.getOrDefault(HANDWRITING_IDLE_RESPONSE_JSON)
    }

    fun handwritingSessionRecognitionResult(
        session: Long,
        generation: Long,
        candidatesJson: String,
        elapsedMs: Int,
    ): String {
        if (!loaded || session == 0L) return HANDWRITING_IDLE_RESPONSE_JSON
        return runCatching {
            nativeHandwritingSessionRecognitionResult(session, generation, candidatesJson, elapsedMs)
        }.getOrDefault(HANDWRITING_IDLE_RESPONSE_JSON)
    }

    fun handwritingSessionTimerFired(session: Long, generation: Long): String {
        if (!loaded || session == 0L) return HANDWRITING_IDLE_RESPONSE_JSON
        return runCatching { nativeHandwritingSessionTimerFired(session, generation) }.getOrDefault(HANDWRITING_IDLE_RESPONSE_JSON)
    }

    fun handwritingSessionSelectCandidate(session: Long, index: Int): String {
        if (!loaded || session == 0L) return HANDWRITING_IDLE_RESPONSE_JSON
        return runCatching { nativeHandwritingSessionSelectCandidate(session, index) }.getOrDefault(HANDWRITING_IDLE_RESPONSE_JSON)
    }

    fun handwritingSessionBackspace(session: Long): String {
        if (!loaded || session == 0L) return HANDWRITING_IDLE_RESPONSE_JSON
        return runCatching { nativeHandwritingSessionBackspace(session) }.getOrDefault(HANDWRITING_IDLE_RESPONSE_JSON)
    }

    fun handwritingSessionBeforeKeyCommit(session: Long): String {
        if (!loaded || session == 0L) return HANDWRITING_IDLE_RESPONSE_JSON
        return runCatching { nativeHandwritingSessionBeforeKeyCommit(session) }.getOrDefault(HANDWRITING_IDLE_RESPONSE_JSON)
    }

    fun handwritingSessionInvalidateReplace(session: Long): String {
        if (!loaded || session == 0L) return HANDWRITING_IDLE_RESPONSE_JSON
        return runCatching { nativeHandwritingSessionInvalidateReplace(session) }.getOrDefault(HANDWRITING_IDLE_RESPONSE_JSON)
    }

    fun handwritingSessionReset(session: Long): String {
        if (!loaded || session == 0L) return HANDWRITING_IDLE_RESPONSE_JSON
        return runCatching { nativeHandwritingSessionReset(session) }.getOrDefault(HANDWRITING_IDLE_RESPONSE_JSON)
    }

    fun handwritingSessionState(session: Long): String {
        if (!loaded || session == 0L) return HANDWRITING_IDLE_RESPONSE_JSON
        return runCatching { nativeHandwritingSessionState(session) }.getOrDefault(HANDWRITING_IDLE_RESPONSE_JSON)
    }

    private const val HANDWRITING_IDLE_RESPONSE_JSON =
        """{"effect":"none","text":null,"previousText":null,"deleteChars":0,"deleteUtf16":0,"consumed":false,"popStroke":false,"strokesCleared":false,"needRecognize":false,"cancelTimer":false,"autoCommitDelayMs":null,"flushPendingKeys":false,"stale":false,"state":{"phase":"idle","generation":0,"strokeCount":0,"replaceable":false,"waitingKeyCommit":false,"selectedIndex":0,"candidates":[]}}"""

    private external fun nativeHandwritingLoadFile(path: String): Boolean

    private external fun nativeHandwritingLoadBytes(bytes: ByteArray): Boolean

    private external fun nativeHandwritingIsLoaded(): Boolean

    private external fun nativeHandwritingUnload()

    private external fun nativeHandwritingRecognize(
        pointsXy: FloatArray,
        strokeLengths: IntArray,
        areaWidth: Float,
        areaHeight: Float,
        generation: Long,
        maxCandidates: Int,
        preferSimplified: Boolean,
    ): String

    private external fun nativeHandwritingModelStatus(dataDir: String): String

    private external fun nativeHandwritingModelDownload(dataDir: String): String

    private external fun nativeHandwritingModelCancel()

    private external fun nativeHandwritingSessionCreate(): Long

    private external fun nativeHandwritingSessionDestroy(session: Long)

    private external fun nativeHandwritingSessionStrokeDown(session: Long): String

    private external fun nativeHandwritingSessionStrokeUp(session: Long): String

    private external fun nativeHandwritingSessionStrokeCancel(session: Long): String

    private external fun nativeHandwritingSessionRecognitionResult(
        session: Long,
        generation: Long,
        candidatesJson: String,
        elapsedMs: Int,
    ): String

    private external fun nativeHandwritingSessionTimerFired(session: Long, generation: Long): String

    private external fun nativeHandwritingSessionSelectCandidate(session: Long, index: Int): String

    private external fun nativeHandwritingSessionBackspace(session: Long): String

    private external fun nativeHandwritingSessionBeforeKeyCommit(session: Long): String

    private external fun nativeHandwritingSessionInvalidateReplace(session: Long): String

    private external fun nativeHandwritingSessionReset(session: Long): String

    private external fun nativeHandwritingSessionState(session: Long): String
}

data class QuickAddWordResult(
    val ok: Boolean,
    val message: String? = null,
    val error: String? = null,
    val alreadyExists: Boolean = false,
    val needsDeploy: Boolean = false,
)

data class CandidateWordActionResult(
    val ok: Boolean,
    val message: String? = null,
    val error: String? = null,
    val resolvedCode: String? = null,
    val needsDeploy: Boolean = false,
    val previousChain: List<String>? = null,
)

data class KeytaoRimeSchema(
    val id: String,
    val name: String,
) {
    companion object {
        fun fromJson(json: String?): KeytaoRimeSchema? {
            if (json.isNullOrBlank()) return null
            return runCatching { fromJsonObject(JSONObject(json)) }.getOrNull()
        }

        fun parseArray(json: String?): List<KeytaoRimeSchema> {
            if (json.isNullOrBlank()) return emptyList()
            return runCatching { parseArray(JSONArray(json)) }.getOrDefault(emptyList())
        }

        fun parseArray(array: JSONArray?): List<KeytaoRimeSchema> {
            if (array == null) return emptyList()
            return buildList {
                for (index in 0 until array.length()) {
                    array.optJSONObject(index)?.let(::fromJsonObject)?.let(::add)
                }
            }
        }

        private fun fromJsonObject(root: JSONObject): KeytaoRimeSchema? {
            val id = root.optString("id").trim()
            if (id.isEmpty()) return null
            return KeytaoRimeSchema(
                id = id,
                name = root.optString("name").trim().ifEmpty { id },
            )
        }
    }
}

data class KeytaoRimeSwitcherPackage(
    val key: String,
    val displayName: String,
    val active: Boolean,
    val ready: Boolean,
    val schemas: List<KeytaoRimeSchema>,
) {
    companion object {
        fun parseArray(json: String?): List<KeytaoRimeSwitcherPackage> {
            if (json.isNullOrBlank()) return emptyList()
            return runCatching {
                val array = JSONArray(json)
                buildList {
                    for (index in 0 until array.length()) {
                        val entry = array.optJSONObject(index) ?: continue
                        val key = entry.optString("package_key").trim()
                        if (key.isEmpty()) continue
                        add(KeytaoRimeSwitcherPackage(
                            key = key,
                            displayName = entry.optString("display_name").trim().ifEmpty { key },
                            active = entry.optBoolean("active"),
                            ready = entry.optBoolean("ready"),
                            schemas = KeytaoRimeSchema.parseArray(entry.optJSONArray("schemas")),
                        ))
                    }
                }
            }.getOrDefault(emptyList())
        }
    }
}

data class KeytaoRimeSchemaSwitch(
    val name: String?,
    val options: List<String>,
    val states: List<String>,
    val reset: Int?,
    val title: String? = null,
    val toggle: Boolean? = null,
) {
    val optionNames: List<String>
        get() = if (options.isEmpty()) {
            listOfNotNull(name?.trim()?.takeIf(String::isNotEmpty))
        } else {
            options.map(String::trim).filter(String::isNotEmpty)
        }

    companion object {
        fun parseArray(json: String?): List<KeytaoRimeSchemaSwitch> {
            if (json.isNullOrBlank()) return emptyList()
            return runCatching {
                val array = JSONArray(json)
                buildList {
                    for (index in 0 until array.length()) {
                        val root = array.optJSONObject(index) ?: continue
                        val name = if (root.has("name") && !root.isNull("name")) {
                            root.optString("name").trim().takeIf(String::isNotEmpty)
                        } else {
                            null
                        }
                        val options = root.stringList("options")
                        if (name == null && options.none(String::isNotEmpty)) continue
                        val title = if (root.has("title") && !root.isNull("title")) {
                            root.optString("title").trim().takeIf(String::isNotEmpty)
                        } else {
                            null
                        }
                        val toggle = if (root.has("toggle") && !root.isNull("toggle") && root.opt("toggle") is Boolean) {
                            root.optBoolean("toggle")
                        } else {
                            null
                        }
                        add(
                            KeytaoRimeSchemaSwitch(
                                name = name,
                                options = options,
                                states = root.stringList("states"),
                                reset = if (root.has("reset") && !root.isNull("reset")) {
                                    root.optInt("reset")
                                } else {
                                    null
                                },
                                title = title,
                                toggle = toggle,
                            )
                        )
                    }
                }
            }.getOrDefault(emptyList())
        }

        private fun JSONObject.stringList(name: String): List<String> {
            val values = optJSONArray(name) ?: return emptyList()
            return buildList(values.length()) {
                for (index in 0 until values.length()) {
                    add(if (values.isNull(index)) "" else values.optString(index).trim())
                }
            }
        }
    }
}
