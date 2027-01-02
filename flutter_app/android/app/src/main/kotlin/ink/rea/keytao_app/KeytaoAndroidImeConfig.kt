package ink.rea.keytao_app

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest
import kotlin.math.roundToInt

object KeyCommandTypes {
    const val INPUT = "input"
    const val DIRECT_INPUT = "directInput"
    const val RIME_INPUT = "rimeInput"
    const val BACKSPACE = "backspace"
    const val BACKSPACE_GESTURE = "backspaceGesture"
    const val ENTER = "enter"
    const val SPACE = "space"
    const val SHIFT = "shift"
    const val MODE = "mode"
    const val OPEN_PAGE = "openPage"
    const val KEYBOARD_PICKER = "keyboardPicker"
    const val NEXT_INPUT_METHOD = "nextInputMethod"
    const val KEYBOARD_MODE = "keyboardMode"
    const val NEXT_PAGE = "nextCandidatePage"
    const val PREVIOUS_PAGE = "previousCandidatePage"
    const val RESET = "reset"
    const val RIME_MENU = "rimeMenu"
    const val RIME_SCHEMA = "rimeSchema"
    const val RIME_OPTION = "rimeOption"
    const val PANEL = "panel"
    const val EDIT = "edit"
    const val ONE_HANDED = "oneHanded"
    const val FLOATING = "floating"
    const val SETTING = "setting"
    const val DISMISS_KEYBOARD = "dismissKeyboard"
    const val HANDWRITING = "handwriting"
}

object EnterKeyBehaviors {
    const val SYSTEM = "system"
    const val NEWLINE = "newline"
}

data class KeyCommand(
    val type: String,
    val value: String? = null,
    val fallbackValue: String? = null,
) {
    companion object {
        fun input(value: String, fallbackValue: String? = null) = KeyCommand(KeyCommandTypes.INPUT, value, fallbackValue)
        fun directInput(value: String) = KeyCommand(KeyCommandTypes.DIRECT_INPUT, value)
        fun rimeInput(value: String, fallbackValue: String? = null) =
            KeyCommand(KeyCommandTypes.RIME_INPUT, value, fallbackValue)
        fun panel(value: String) = KeyCommand(KeyCommandTypes.PANEL, value)
        fun edit(value: String, fallbackValue: String? = null) =
            KeyCommand(KeyCommandTypes.EDIT, value, fallbackValue)
    }
}

data class KeyStackItem(
    val label: String,
    val value: String? = null,
    val asciiLabel: String? = null,
    val asciiValue: String? = null,
    val rimeValue: String? = null,
    val action: KeyCommand? = null,
    val asciiAction: KeyCommand? = null,
)

data class KeyAlternate(
    val label: String,
    val value: String? = null,
    val rimeValue: String? = null,
    val action: KeyCommand = KeyCommand.input(value ?: label),
    val hasExplicitAction: Boolean = false,
)

data class KeyGroupStyle(
    val background: String? = null,
    val foreground: String? = null,
    val hintForeground: String? = null,
    val borderColor: String? = null,
)

data class KeyGroup(
    val light: KeyGroupStyle? = null,
    val dark: KeyGroupStyle? = null,
) {
    fun resolve(isDark: Boolean): KeyGroupStyle? = if (isDark) dark ?: light else light ?: dark
}

data class KeySlots(
    val topLeft: String? = null,
    val topCenter: String? = null,
    val topRight: String? = null,
    val centerLeft: String? = null,
    val centerRight: String? = null,
    val labelSub: String? = null,
    val bottomLeft: String? = null,
    val bottomCenter: String? = null,
    val bottomRight: String? = null,
    val bottomLines: List<String> = emptyList(),
) {
    val resolvedBottomLines: List<String>
        get() = if (bottomLines.isNotEmpty()) bottomLines else listOfNotNull(bottomCenter?.takeIf { it.isNotBlank() })

    fun hasContent(): Boolean =
        !topLeft.isNullOrBlank() ||
            !topCenter.isNullOrBlank() ||
            !topRight.isNullOrBlank() ||
            !centerLeft.isNullOrBlank() ||
            !centerRight.isNullOrBlank() ||
            !labelSub.isNullOrBlank() ||
            !bottomLeft.isNullOrBlank() ||
            !bottomCenter.isNullOrBlank() ||
            !bottomRight.isNullOrBlank() ||
            bottomLines.isNotEmpty()
}

data class KeyMnemonic(
    val top: String? = null,
    val topBadge: String? = null,
    val bottomLines: List<String> = emptyList(),
    val tone: String? = null,
    val group: String? = null,
    val hideRegularSlots: Boolean = true,
) {
    val topText: String?
        get() = listOfNotNull(top?.takeIf { it.isNotBlank() }, topBadge?.takeIf { it.isNotBlank() })
            .joinToString(" ")
            .takeIf { it.isNotBlank() }

    fun isNonEmpty(): Boolean = topText != null || bottomLines.any { it.isNotBlank() } || !group.isNullOrBlank()
}

data class KeySpec(
    val label: String,
    val value: String,
    val accessibilityLabel: String? = null,
    val asciiLabel: String? = null,
    val asciiValue: String? = null,
    val rimeValue: String? = null,
    val weight: Float = 1f,
    val gapLeft: Float = 0f,
    val gapRight: Float = 0f,
    val style: String? = null,
    val group: String? = null,
    val hint: String? = null,
    // Display only; never part of any gesture fallback.
    val bottomHint: String? = null,
    val slots: KeySlots? = null,
    val mnemonic: KeyMnemonic? = null,
    val action: KeyCommand = KeyCommand.input(value),
    val hasExplicitAction: Boolean = action.type !in setOf(
        KeyCommandTypes.INPUT,
        KeyCommandTypes.DIRECT_INPUT,
        KeyCommandTypes.RIME_INPUT,
    ) || (!action.value.isNullOrEmpty() && action.value != value),
    val asciiAction: KeyCommand? = null,
    val swipeUp: KeyCommand? = null,
    val swipeDown: KeyCommand? = null,
    val swipeLeft: KeyCommand? = null,
    val swipeRight: KeyCommand? = null,
    val longPress: KeyCommand? = null,
    val asciiLongPress: KeyCommand? = null,
    val alternates: List<KeyAlternate> = emptyList(),
    val asciiAlternates: List<KeyAlternate> = emptyList(),
    val rowSpan: Int = 1,
    val stack: List<KeyStackItem> = emptyList(),
    val icon: String? = null,
    val stackItemHeightDp: Float? = null,
    // The authored JSON row index, for keyRows; synthetic rows keep null.
    val row: Int? = null,
) {
    val slotWeight: Float
        get() = gapLeft + weight + gapRight
}

enum class HintAlign { LEFT, CENTER, RIGHT }

data class FloatingKeyboardProfile(
    val enabled: Boolean,
    val scale: Float,
)

data class FloatingKeyboardConfig(
    val marginDp: Float,
    val portrait: FloatingKeyboardProfile,
    val landscape: FloatingKeyboardProfile,
) {
    fun profile(isLandscape: Boolean): FloatingKeyboardProfile {
        return if (isLandscape) landscape else portrait
    }
}

data class ToolbarButtonSpec(
    val id: String,
    val label: String = "",
    val action: KeyCommand? = null,
    val longPress: KeyCommand? = null,
    val icon: String? = null,
    val enabled: Boolean = true,
)

data class KeytaoAndroidImeConfig(
    val keyboardHeightDp: Int,
    val candidateBarHeightDp: Int,
    val clipboardRowHeightDp: Float,
    val clipboardDeleteHitWidthDp: Float,
    val keyboardBottomInsetDp: Int,
    val horizontalGapDp: Float,
    val verticalGapDp: Float,
    val outerInsetDp: Float,
    val maxKeyHeightDp: Float,
    val floating: FloatingKeyboardConfig,
    val hapticsEnabled: Boolean,
    val hapticIntensity: Int,
    val enterKeyBehavior: String,
    val keyPreviewEnabled: Boolean,
    val longPressDelayMs: Long,
    val keyboardHeightScale: Int,
    val deleteSpeed: String,
    val englishMode: String,
    val backspaceGestureMode: String,
    val toolbarActionOrder: List<String>,
    val toolbarPinnedCount: Int,
    val keySoundEnabled: Boolean,
    val keySoundVolume: Int,
    val keySoundProfile: String = "system",
    val keySoundCustomStandard: String? = null,
    val keySoundCustomDelete: String? = null,
    val keySoundCustomSpace: String? = null,
    val keySoundCustomReturn: String? = null,
    val keyHintVisible: Boolean,
    val mnemonicHintsEnabled: Boolean,
    val flickKeysEnabled: Boolean,
    val numberRowEnabled: Boolean,
    val candidateFontScale: Float,
    val doubleSpacePeriodEnabled: Boolean,
    val embeddedComposition: Boolean = false,
    val swipeThresholdDp: Float,
    val rows: List<List<KeySpec>>,
    val asciiRows: List<List<KeySpec>>,
    val numberRows: List<List<KeySpec>>,
    val symbolRows: List<List<KeySpec>>,
    val customRows: Map<String, List<List<KeySpec>>> = emptyMap(),
    val toolbarSymbolActionOrder: List<String> = emptyList(),
    val toolbarSymbolPinnedCount: Int = 5,
    val symbolAutoReturn: Boolean = false,
    val phrases: List<String> = listOf("谢谢", "好的", "收到", "稍等", "我在路上"),
    val toolbarButtons: List<ToolbarButtonSpec> = emptyList(),
    val clipboardHistoryEnabled: Boolean = true,
    val clipboardHistoryLimit: Int = 50,
    val clipboardSuggestionEnabled: Boolean = true,
    val clipboardSuggestionTimeoutSec: Int = 30,
    val clipboardReturnAfterPaste: Boolean = true,
    val clipboardHideSensitive: Boolean = true,
    val keyboardId: String = "keytao.qwerty26",
    val keyboardVariant: String? = null,
    val keyboardName: String = "标准 26 键",
    val builtIn: Boolean = false,
    val adaptiveHeight: Boolean = false,
    val hasMnemonics: Boolean = false,
    val numberRowMode: String = "auto",
    val keyGroups: Map<String, KeyGroup> = emptyMap(),
    val hasCustomKeyboardHeight: Boolean = false,
    val hintAlign: HintAlign = HintAlign.LEFT,
    val bottomHintAlign: HintAlign = HintAlign.RIGHT,
) {
    val effectiveKeyboardHeightDp: Float
        get() = keyboardHeightDp * numberRowHeightFactor * keyboardHeightScaleFactor

    val hasHandwritingLayout: Boolean =
        rows.any { row -> row.any { it.action.type == KeyCommandTypes.HANDWRITING } }

    private val numberRowHeightFactor: Float
        get() = if (numberRowEnabled && numberRowMode == "auto" && rows.isNotEmpty()) {
            (rows.size + 1f) / rows.size
        } else 1f

    val keyboardHeightScaleFactor: Float
        get() = keyboardHeightScale / 100f

    fun supportsNumberRow(english: Boolean) = numberRowMode == "auto" || (numberRowMode == "embedded" && english)

    fun visibleToolbarActionIds(actionIds: List<String>): List<String> {
        return actionIds.filter { clipboardHistoryEnabled || it != "clipboard" }
    }

    fun emojiSearchHeightDp(maxContentHeightDp: Float = 420f): Float {
        val desired = effectiveKeyboardHeightDp + KeytaoPageLayout.SEARCH_STRIP_HEIGHT_DP + verticalGapDp
        return minOf(desired, maxOf(effectiveKeyboardHeightDp, maxContentHeightDp))
    }

    fun hasEmojiPage(): Boolean {
        return customRows.any { (id, layerRows) ->
            KeytaoPageLayout.isEmojiLayer(id) && layerRows.isNotEmpty()
        }
    }

    fun hasSymbolPage(): Boolean {
        return symbolRows.isNotEmpty() || customRows.any { (id, layerRows) ->
            KeytaoPageLayout.isSymbolFamilyLayer(id) && !KeytaoPageLayout.isEmojiLayer(id) && layerRows.isNotEmpty()
        }
    }

    fun symbolLayersEqual(other: KeytaoAndroidImeConfig): Boolean {
        if (keyboardId != other.keyboardId || keyboardVariant != other.keyboardVariant || symbolRows != other.symbolRows) return false
        val currentSymbolCustom = customRows.filterKeys { KeytaoPageLayout.isSymbolFamilyLayer(it) }
        val otherSymbolCustom = other.customRows.filterKeys { KeytaoPageLayout.isSymbolFamilyLayer(it) }
        return currentSymbolCustom == otherSymbolCustom
    }

    internal fun layoutChangedFrom(other: KeytaoAndroidImeConfig): Boolean =
        keyboardHeightScale != other.keyboardHeightScale ||
            keyboardId != other.keyboardId ||
            keyboardVariant != other.keyboardVariant ||
            numberRowEnabled != other.numberRowEnabled ||
            numberRowMode != other.numberRowMode ||
            rows != other.rows ||
            asciiRows != other.asciiRows ||
            numberRows != other.numberRows ||
            symbolRows != other.symbolRows ||
            customRows != other.customRows

    fun firstEmojiLayer(): String {
        if (hasLayer(KeytaoPageLayout.DEFAULT_FIRST_EMOJI_LAYER)) {
            return KeytaoPageLayout.DEFAULT_FIRST_EMOJI_LAYER
        }
        return customRows.keys.firstOrNull { KeytaoPageLayout.isEmojiLayer(it) }
            ?: KeytaoPageLayout.DEFAULT_FIRST_EMOJI_LAYER
    }

    fun rowsForLayer(layer: String, english: Boolean = false): List<List<KeySpec>> {
        return when (layer) {
            "numbers" -> numberRows
            "symbols" -> symbolRows
            "letters" -> if (english) asciiRows.ifEmpty { rows } else rows
            else -> customRows[layer] ?: rows
        }
    }

    fun hasLayer(layer: String): Boolean {
        return layer == "letters" || layer == "numbers" || layer == "symbols" || customRows.containsKey(layer)
    }

    fun normalizedLayer(layer: String?): String {
        val value = when (layer) {
            "symbols:last" -> "symbols"
            "emoji:last", KeytaoPageLayout.LEGACY_EMOJI_RECENT_LAYER -> firstEmojiLayer()
            else -> layer?.takeIf { it.isNotBlank() } ?: "letters"
        }
        return if (hasLayer(value)) value else "letters"
    }

    fun scaledForFloating(
        profile: FloatingKeyboardProfile,
        isLandscape: Boolean = false,
    ): KeytaoAndroidImeConfig {
        val widthScale = profile.scale.coerceIn(
            KeyboardLayoutState.minimumFloatingScale(isLandscape),
            1f,
        )
        if (!profile.enabled || widthScale >= 0.999f) return this
        return scaledForCompact(
            horizontalScale = widthScale,
            verticalScale = KeyboardLayoutState.heightScaleForFloatingWidth(widthScale, isLandscape),
            clearBottomInset = true,
        )
    }

    fun scaledForOneHanded(requestedScale: Float): KeytaoAndroidImeConfig {
        val scale = requestedScale.coerceIn(minOneHandedScale, 1f)
        if (scale >= 0.999f) return this
        return scaledForCompact(
            horizontalScale = scale,
            verticalScale = scale,
            clearBottomInset = false,
        )
    }

    fun fittedToDefaultHeight(screenHeightDp: Int, wide: Boolean): KeytaoAndroidImeConfig {
        if (screenHeightDp <= 0 || hasCustomKeyboardHeight || !adaptiveHeight) return this
        val totalHeight = (screenHeightDp * 0.15f + 152).roundToInt()
            .coerceIn(if (wide) 280 else 240, if (wide) 324 else 280)
        val rowCount = maxOf(rows.size, asciiRows.size, 1) +
            if (numberRowEnabled && numberRowMode == "auto") 1 else 0
        val preferredKeyHeight = if (rowCount <= 4) 48f else 36f
        val minimumKeyboardHeight = preferredKeyHeight * rowCount + keyboardBottomInsetDp
        val keyboardHeight = maxOf((totalHeight - candidateBarHeightDp).toFloat(), minimumKeyboardHeight)
        return copy(
            keyboardHeightDp = (keyboardHeight / numberRowHeightFactor).roundToInt().coerceAtLeast(160),
            verticalGapDp = minOf(verticalGapDp, (keyboardHeight - minimumKeyboardHeight) / rowCount),
        )
    }

    fun fittedToCompactLandscape(screenHeightDp: Int): KeytaoAndroidImeConfig {
        if (screenHeightDp <= 0) return this
        val keyboardHeight = effectiveKeyboardHeightDp
        val total = keyboardHeight + candidateBarHeightDp
        val target = minOf(total, screenHeightDp * 0.55f)
        if (target >= total) return this
        val toolbar = minOf(candidateBarHeightDp, maxOf(32, (candidateBarHeightDp * target / total).roundToInt()))
        val rowCount = maxOf(
            rows.size + if (numberRowEnabled && numberRowMode != "hidden") 1 else 0,
            asciiRows.size, numberRows.size,
            customRows.filterKeys { it != "symbols" && !it.startsWith("symbols_") }.values.maxOfOrNull { it.size } ?: 0,
            1,
        )
        val minimumKeyboardHeight = rowCount * 36f
        val targetKeyboardHeight = maxOf(target - toolbar, minimumKeyboardHeight)
        val scale = targetKeyboardHeight / keyboardHeight
        return copy(
            keyboardHeightDp = (keyboardHeightDp * scale).roundToInt(),
            candidateBarHeightDp = toolbar,
            verticalGapDp = minOf(verticalGapDp * scale, (targetKeyboardHeight - minimumKeyboardHeight) / rowCount),
            maxKeyHeightDp = maxOf(36f / keyboardHeightScaleFactor, maxKeyHeightDp * scale),
        )
    }

    private fun scaledForCompact(
        horizontalScale: Float,
        verticalScale: Float,
        clearBottomInset: Boolean,
    ): KeytaoAndroidImeConfig {
        return copy(
            keyboardHeightDp = (keyboardHeightDp * verticalScale).roundToInt().coerceAtLeast(120),
            candidateBarHeightDp = (candidateBarHeightDp * verticalScale).roundToInt().coerceAtLeast(32),
            keyboardBottomInsetDp = if (clearBottomInset) 0 else keyboardBottomInsetDp,
            horizontalGapDp = horizontalGapDp * horizontalScale,
            verticalGapDp = verticalGapDp * verticalScale,
            outerInsetDp = outerInsetDp * horizontalScale,
            maxKeyHeightDp = (maxKeyHeightDp * verticalScale).coerceAtLeast(30f),
            swipeThresholdDp = (swipeThresholdDp * minOf(horizontalScale, verticalScale)).coerceAtLeast(12f),
        )
    }

    companion object {
        private const val minOneHandedScale = 0.78f
        private const val keyboardHeightScaleMin = 85
        private const val keyboardHeightScaleMax = 130
        private const val keyboardHeightScaleStep = 5
        private const val keyboardHeightScaleDefault = 100
        private const val keyboardSeedFileName = ".keyboard.seed"
        internal const val defaultKeyAreaHeightDp = 238
        internal const val defaultCandidateBarHeightDp = 50
        private const val defaultHapticIntensity = 20

        /**
         * The App, the cloud and older versions store 42, the old default, for a strength nobody chose.
         * It means the default of this platform, so the slider stores its neighbour.
         */
        internal const val unchosenHapticIntensity = 42
        private const val excludedToolbarActionId = "settings"
        internal val defaultToolbarActionOrder = listOf("rime", "language", "ai", "editor", "clipboard", "emoji", "layout")
        internal val defaultSymbolToolbarActionOrder = listOf("rime", "chinese", "english", "numbers", "letters", "layout")
        // All versions of crates/keytao-theme/default-keyboard.yaml in Git history.
        internal val historicalDefaultKeyboardHashes = setOf(
            "d4bc138744096264fac805d286c96d92e0841339c0f78745dd71b1d41a273957",
            "3fc4b50a4ddf2a37f24d63671f788414e32776f78334ae741444eaaade513a66",
            "6f34882fe10e215dd0351c5e8e990e9b2ed40afb351668ca2104ab49e8da2549",
            "eeb40d355a81a536b3b3bb2d11b5ea889f0ea656220b956bda9e45f1e11caf31",
            "7168cea0f730954a7d93f748275fd7f6c3f82f83ced681e9aff4fa60d870a9a4",
            "046288ffa66825452485199a9c5d5fba0f1de5c6d6e50d9ea1c21acc09aa90ab",
            "169d17974591052bd9e4481f45d1f442acfb6c0d376fb6a8aa283dc37520fb78",
            "cea5f21a618e959d230a637aa6350506dbeb6e7c22bcd2ecca5147adb004cc7a",
            "e4d7aa7445ac138286941d095017ee7d9e397ecc5501cfb744482835538e5329",
            "3ebe95295376bfeffb79c0106f86bc7e3d8631311dae0c595d330ed4c1b2805c",
            "25ae1b176617c64fec16a55b73c9faae8abd17c3eba12d1fc67ec9f66364b854",
            "34475509153894fcd8e53f5d21b1f6d0852b800731d670e9cfe7694cdf64df2c",
            "eb7d1c456fcd78bc8505aed56ad4dad2d491327f1fbe7fce90fe1a1d438b0a09",
            "6d6dd33d7c28255a08bb7a5baa170a8fd58c58a45c60441b6c00af2aec25d1b4",
            "857d930fe2ac0ef2df587a2550fe421c27def0e9bce3ab7ea7abd9ed8382877d",
            "d0e665d23172a11c465a3666c506e28208de74445c0d9313f4013cfc56108d20",
        )

        private var cachedSignature: String? = null
        private var cachedConfig: KeytaoAndroidImeConfig? = null

        /**
         * Write the bundled keyboard.yaml when the user has none, or reseed it
         * when a known default hash proves it is still untouched. Blocking and
         * writing, so it belongs on a background thread — [load] never does it.
         */
        fun ensureDefaults(context: Context) {
            ensureDefaultKeyboardConfig(context)
        }

        @Synchronized
        fun resetDefaultKeyboard(context: Context) {
            val file = KeytaoAndroidPaths.keyboardFileOrNull(context) ?: error("键盘存储不可用")
            val yaml = KeytaoNativeBridge.defaultKeyboardYaml() ?: error("默认键盘不可用")
            ensureDefaultKeyboardConfig(file, yaml, restore = true)
            cachedSignature = null
            cachedConfig = null
        }

        /**
         * Parsing means reading keyboard.yaml plus android_ime.json and crossing
         * JNI twice, so the result is cached until one of those files changes.
         * Only the cache miss touches the disk; the steady state costs two stats.
         */
        @Synchronized
        fun invalidateCache() {
            cachedSignature = null
            cachedConfig = null
        }

        @Synchronized
        fun load(context: Context): KeytaoAndroidImeConfig {
            val userConfig = KeytaoAndroidPaths.imeConfigFileOrNull(context)
            val userKeyboardFile = KeytaoAndroidPaths.keyboardFileOrNull(context)
            val signature = "${fileSignature(userConfig)}|${fileSignature(userKeyboardFile)}"
            cachedConfig?.let { config ->
                if (signature == cachedSignature) return config
            }
            val defaultJson = context.resources
                .openRawResource(R.raw.keytao_android_ime)
                .bufferedReader()
                .use { it.readText() }
            val userJson = userConfig?.takeIf { it.isFile }?.let { runCatching { it.readText() }.getOrNull() }
            val rawUserKeyboard = resolvedUserKeyboard(userKeyboardFile)
            val userKeyboard = rawUserKeyboard?.takeIf { parseRows(it.optJSONArray("rows")).isNotEmpty() }
            val defaultRoot = JSONObject(defaultJson)
            if (userKeyboard == null && (userKeyboardFile?.isFile == true || (userKeyboardFile == null && cachedConfig != null))) {
                // keyboard.yaml exists (or storage became temporarily unavailable) and did not resolve:
                // keep the last good layout instead of snapping to default, and never pin a fallback under this signature.
                val reason = when {
                    userKeyboardFile == null -> "storage_unavailable"
                    rawUserKeyboard != null -> "empty_rows"
                    else -> "resolve_null"
                }
                KeytaoRuntimeLog.event("error", "keyboard_resolve_failed") {
                    put("reason", reason)
                    put("kept_cached", cachedConfig != null)
                }
                cachedConfig?.let { return it }
            }
            userKeyboard?.optJSONObject("problem")?.let { problem ->
                KeytaoRuntimeLog.event("warn", "keyboard_fallback") {
                    put("id", optJsonString(userKeyboard, "id").orEmpty())
                    put("code", optJsonString(problem, "code").orEmpty())
                    put("reason", optJsonString(problem, "message").orEmpty())
                }
            }
            val parsed = parseSources(userKeyboard, userJson, defaultRoot) { layer ->
                KeytaoRuntimeLog.event("error", "config_rows_empty") { put("layer", layer) }
            }
            val config = migrateToolbarCustomization(userConfig, userJson, parsed)
            if (userKeyboard == null && (userKeyboardFile?.isFile == true || userKeyboardFile == null)) {
                return cachedConfig ?: config
            }
            cachedSignature = signature
            cachedConfig = config
            return config
        }

        internal fun parseSources(
            userKeyboard: JSONObject?,
            userJson: String?,
            defaultRoot: JSONObject,
            onEmptyRows: (String) -> Unit = {},
        ): KeytaoAndroidImeConfig {
            val parsed = if (userKeyboard != null) {
                // A resolved keyboard layout is used completely: never pull layers from the bundle.
                parseRoot(userKeyboard, null, onEmptyRows, runtimeDefaultsRoot = defaultRoot)
            } else {
                val root = userJson?.let { runCatching { JSONObject(it) }.getOrNull() } ?: defaultRoot
                val fallbackRoot = if (root === defaultRoot) null else defaultRoot
                parseRoot(root, fallbackRoot, onEmptyRows)
            }
            val base = if (userKeyboard != null) parsed.copy(embeddedComposition = false) else parsed
            return applyRuntimeSettings(
                base,
                userJson?.let { runCatching { JSONObject(it) }.getOrNull() },
            )
        }

        fun parse(json: String): KeytaoAndroidImeConfig {
            val root = JSONObject(json)
            return parseRoot(root, null)
        }

        @Synchronized
        fun persistSettings(context: Context, patch: Map<String, Any>): Boolean {
            val file = KeytaoAndroidPaths.imeConfigFileOrNull(context) ?: return false
            return persistSettings(file, patch)
        }

        @Synchronized
        internal fun persistSettings(file: File, patch: Map<String, Any>): Boolean {
            return runCatching {
                val root = file.takeIf { it.isFile }
                    ?.readText()
                    ?.let(::JSONObject)
                    ?: JSONObject()
                patch.forEach { (key, value) ->
                    when (key) {
                        "haptics.enabled", "haptics.intensity" -> {
                            val haptics = root.optJSONObject("haptics") ?: JSONObject()
                            haptics.put(key.substringAfter('.'), value)
                            root.put("haptics", haptics)
                        }
                        else -> if (value == JSONObject.NULL) root.remove(key) else root.put(key, value)
                    }
                }
                file.parentFile?.mkdirs()
                val temporary = File(file.parentFile, ".${file.name}.settings.tmp")
                temporary.writeText(root.toString(2))
                if (!temporary.renameTo(file)) {
                    file.writeText(root.toString(2))
                    temporary.delete()
                }
                cachedSignature = null
                cachedConfig = null
                true
            }.getOrDefault(false)
        }

        private fun parseRoot(
            root: JSONObject,
            fallbackRoot: JSONObject?,
            onEmptyRows: (String) -> Unit = {},
            runtimeDefaultsRoot: JSONObject? = fallbackRoot,
        ): KeytaoAndroidImeConfig {
            val isResolvedLayout = fallbackRoot == null && runtimeDefaultsRoot != null
            val rows = rowArray(root, fallbackRoot, "rows")
                ?.let { normalizeRows(parseRows(it)) }
                .orEmpty()
            val asciiRows = root.optJSONArray("asciiRows")?.let { normalizeRows(parseRows(it)) }.orEmpty()
            val numberRows = rowArray(root, fallbackRoot, "numberRows")
                ?.let { normalizeNumberRows(parseRows(it)) }
                .orEmpty()
            val symbolRows = rowArray(root, fallbackRoot, "symbolRows")
                ?.let { normalizeRows(parseRows(it)) }
                .orEmpty()
            if (rows.isEmpty()) onEmptyRows("letters")
            if (numberRows.isEmpty()) onEmptyRows("numbers")
            if (symbolRows.isEmpty()) onEmptyRows("symbols")
            val customRows = layerRows(root, fallbackRoot, onEmptyRows)
            val haptics = root.optJSONObject("haptics")
            val fallbackHaptics = runtimeDefaultsRoot?.optJSONObject("haptics")
            val floating = parseFloatingConfig(root, fallbackRoot)
            return KeytaoAndroidImeConfig(
                keyboardHeightDp = mergedInt(root, fallbackRoot, listOf("height", "heightDp", "keyboardHeightDp"), defaultKeyAreaHeightDp)
                    .coerceIn(160, 420),
                candidateBarHeightDp = mergedInt(
                    root,
                    fallbackRoot,
                    listOf("candidateBarHeight", "candidateBarHeightDp"),
                    defaultCandidateBarHeightDp,
                ).coerceIn(36, 96),
                clipboardRowHeightDp = mergedDouble(
                    root,
                    fallbackRoot,
                    listOf("clipboardRowHeight", "clipboardRowHeightDp"),
                    44.0,
                ).toFloat().coerceIn(44f, 44f),
                clipboardDeleteHitWidthDp = mergedDouble(
                    root,
                    fallbackRoot,
                    listOf("clipboardDeleteHitWidth", "clipboardDeleteHitWidthDp"),
                    44.0,
                ).toFloat().coerceIn(44f, 44f),
                keyboardBottomInsetDp = mergedInt(root, fallbackRoot, listOf("bottomInset", "bottomInsetDp", "keyboardBottomInsetDp"), 0)
                    .coerceIn(0, 80),
                horizontalGapDp = mergedDouble(root, fallbackRoot, listOf("horizontalGap", "horizontalGapDp"), 4.0)
                    .toFloat()
                    .coerceIn(0f, 24f),
                verticalGapDp = mergedDouble(root, fallbackRoot, listOf("verticalGap", "verticalGapDp"), 6.0)
                    .toFloat()
                    .coerceIn(0f, 24f),
                outerInsetDp = mergedDouble(root, fallbackRoot, listOf("outerInset", "outerInsetDp"), 6.0)
                    .toFloat()
                    .coerceIn(0f, 32f),
                maxKeyHeightDp = mergedDouble(root, fallbackRoot, listOf("maxKeyHeight", "maxKeyHeightDp"), 54.0)
                    .toFloat()
                    .coerceIn(36f, 84f),
                floating = floating,
                hapticsEnabled = mergedBoolean(root, runtimeDefaultsRoot, haptics, fallbackHaptics, "enabled", "hapticsEnabled", true),
                hapticIntensity = mergedInt(root, runtimeDefaultsRoot, haptics, fallbackHaptics, "intensity", "hapticIntensity", defaultHapticIntensity)
                    .let(::hapticIntensityOf),
                enterKeyBehavior = normalizeEnterKeyBehavior(
                    mergedString(root, runtimeDefaultsRoot, "enterKeyBehavior", EnterKeyBehaviors.SYSTEM),
                ),
                keyPreviewEnabled = mergedBoolean(root, runtimeDefaultsRoot, "keyPreviewEnabled", true),
                longPressDelayMs = mergedInt(
                    root,
                    runtimeDefaultsRoot,
                    "longPressDelayMs",
                    KeytaoImeInteractionTuning.LONG_PRESS_DELAY_DEFAULT_MS.toInt(),
                ).toLong().coerceIn(
                    KeytaoImeInteractionTuning.LONG_PRESS_DELAY_MIN_MS,
                    KeytaoImeInteractionTuning.LONG_PRESS_DELAY_MAX_MS,
                ),
                keyboardHeightScale = mergedKeyboardHeightScale(root, runtimeDefaultsRoot),
                deleteSpeed = normalizeDeleteSpeed(mergedString(root, runtimeDefaultsRoot, "deleteSpeed", "standard")),
                englishMode = normalizeEnglishMode(mergedString(root, runtimeDefaultsRoot, "englishMode", "schema")),
                backspaceGestureMode = normalizeBackspaceGestureMode(
                    mergedString(root, runtimeDefaultsRoot, "backspaceGestureMode", "immediate"),
                ),
                toolbarActionOrder = normalizeToolbarActionOrder(
                    mergedStringList(root, runtimeDefaultsRoot, "toolbarActionOrder"),
                ),
                toolbarPinnedCount = mergedInt(root, runtimeDefaultsRoot, "toolbarPinnedCount", 5).coerceIn(1, 12),
                keySoundEnabled = mergedBoolean(root, runtimeDefaultsRoot, "keySoundEnabled", false),
                keySoundVolume = mergedInt(root, runtimeDefaultsRoot, "keySoundVolume", 100).coerceIn(0, 100),
                keySoundProfile = normalizeKeySoundProfile(mergedString(root, runtimeDefaultsRoot, "keySoundProfile", "system")),
                keySoundCustomStandard = KeytaoKeySoundPlayer.sanitizeFilename(
                    mergedString(root, runtimeDefaultsRoot, "keySoundCustomStandard", ""),
                ),
                keySoundCustomDelete = KeytaoKeySoundPlayer.sanitizeFilename(
                    mergedString(root, runtimeDefaultsRoot, "keySoundCustomDelete", ""),
                ),
                keySoundCustomSpace = KeytaoKeySoundPlayer.sanitizeFilename(
                    mergedString(root, runtimeDefaultsRoot, "keySoundCustomSpace", ""),
                ),
                keySoundCustomReturn = KeytaoKeySoundPlayer.sanitizeFilename(
                    mergedString(root, runtimeDefaultsRoot, "keySoundCustomReturn", ""),
                ),
                keyHintVisible = mergedBoolean(root, runtimeDefaultsRoot, "keyHintVisible", true),
                mnemonicHintsEnabled = mergedBoolean(root, runtimeDefaultsRoot, "mnemonicHintsEnabled", false),
                flickKeysEnabled = mergedBoolean(root, runtimeDefaultsRoot, "flickKeysEnabled", true),
                numberRowEnabled = mergedBoolean(root, runtimeDefaultsRoot, "numberRowEnabled", false),
                candidateFontScale = mergedDouble(root, runtimeDefaultsRoot, "candidateFontScale", 1.0)
                    .toFloat()
                    .coerceIn(0.8f, 1.4f),
                doubleSpacePeriodEnabled = mergedBoolean(root, runtimeDefaultsRoot, "doubleSpacePeriodEnabled", true),
                embeddedComposition = strictBoolean(root, runtimeDefaultsRoot, "embeddedComposition", false),
                symbolAutoReturn = mergedBoolean(root, fallbackRoot, "symbolAutoReturn", false),
                phrases = phraseList(root.opt("phrases"))
                    ?: phraseList(fallbackRoot?.opt("phrases"))
                    ?: listOf("谢谢", "好的", "收到", "稍等", "我在路上"),
                toolbarButtons = parseToolbarButtons(root.optJSONArray("toolbarButtons")),
                clipboardHistoryEnabled = clipboardBoolean(root, runtimeDefaultsRoot, "clipboardHistoryEnabled"),
                clipboardHistoryLimit = clipboardInteger(root, runtimeDefaultsRoot, "clipboardHistoryLimit", 50, 10, 200),
                clipboardSuggestionEnabled = clipboardBoolean(root, runtimeDefaultsRoot, "clipboardSuggestionEnabled"),
                clipboardSuggestionTimeoutSec = clipboardInteger(root, runtimeDefaultsRoot, "clipboardSuggestionTimeoutSec", 30, 5, 120),
                clipboardReturnAfterPaste = clipboardBoolean(root, runtimeDefaultsRoot, "clipboardReturnAfterPaste"),
                clipboardHideSensitive = clipboardBoolean(root, runtimeDefaultsRoot, "clipboardHideSensitive"),
                swipeThresholdDp = mergedDouble(root, runtimeDefaultsRoot, "swipeThresholdDp", 34.0).toFloat().coerceIn(12f, 96f),
                rows = if (isResolvedLayout) rows else rows.ifEmpty { defaultRows() },
                asciiRows = asciiRows.ifEmpty {
                    if (isResolvedLayout) {
                        rows
                    } else {
                        fallbackRoot?.optJSONArray("rows")?.let { normalizeRows(parseRows(it)) }
                            ?.takeIf { it.isNotEmpty() } ?: rows.ifEmpty { defaultRows() }
                    }
                },
                numberRows = if (isResolvedLayout) numberRows else numberRows.ifEmpty { defaultNumberRows() },
                symbolRows = if (isResolvedLayout) symbolRows else symbolRows.ifEmpty { defaultSymbolRows() },
                customRows = customRows,
                toolbarSymbolActionOrder = normalizeToolbarActionOrder(
                    mergedStringList(root, runtimeDefaultsRoot, "toolbarSymbolActionOrder"),
                ),
                toolbarSymbolPinnedCount = mergedInt(root, runtimeDefaultsRoot, "toolbarSymbolPinnedCount", 5).coerceIn(1, 12),
                keyboardId = optJsonString(root, "id")?.takeIf { it.isNotBlank() } ?: "keytao.qwerty26",
                keyboardVariant = optJsonString(root, "variantId")?.takeIf { it.isNotBlank() },
                keyboardName = optJsonString(root, "name")?.takeIf { it.isNotBlank() } ?: "标准 26 键",
                builtIn = if (root.has("builtIn")) {
                    root.optBoolean("builtIn", false)
                } else {
                    fallbackRoot?.optBoolean("builtIn", false) ?: false
                },
                adaptiveHeight = when {
                    root.has("adaptiveHeight") -> root.optBoolean("adaptiveHeight", false)
                    root.has("builtIn") -> root.optBoolean("builtIn", false)
                    else -> fallbackRoot?.optBoolean("adaptiveHeight", false) ?: false
                },
                hasMnemonics = root.optBoolean("hasMnemonics", false) ||
                    rows.any { row -> row.any { it.mnemonic?.isNonEmpty() == true } },
                numberRowMode = optJsonString(root, "numberRow")?.takeIf { it in setOf("auto", "embedded", "hidden") } ?: "auto",
                keyGroups = parseKeyGroups(root.optJSONObject("keyGroups")),
                hintAlign = parseHintAlign(optJsonString(root, "hintAlign").orEmpty(), HintAlign.LEFT),
                bottomHintAlign = parseHintAlign(optJsonString(root, "bottomHintAlign").orEmpty(), HintAlign.RIGHT),
            )
        }

        private fun parseHintAlign(value: String, default: HintAlign): HintAlign = when (value) {
            "left" -> HintAlign.LEFT
            "center" -> HintAlign.CENTER
            "right" -> HintAlign.RIGHT
            else -> default
        }

        private fun parseFloatingConfig(root: JSONObject, fallbackRoot: JSONObject?): FloatingKeyboardConfig {
            val floating = root.optJSONObject("floating")
            val fallbackFloating = fallbackRoot?.optJSONObject("floating")
            return FloatingKeyboardConfig(
                marginDp = mergedFloatingDouble(floating, fallbackFloating, "margin", 8.0)
                    .toFloat()
                    .coerceIn(0f, 24f),
                portrait = parseFloatingProfile(
                    floating?.optJSONObject("portrait"),
                    fallbackFloating?.optJSONObject("portrait"),
                    defaultEnabled = false,
                    defaultScale = 0.88f,
                    minimumScale = KeyboardLayoutState.MIN_PORTRAIT_FLOATING_SCALE,
                ),
                landscape = parseFloatingProfile(
                    floating?.optJSONObject("landscape"),
                    fallbackFloating?.optJSONObject("landscape"),
                    defaultEnabled = true,
                    defaultScale = 0.62f,
                    minimumScale = KeyboardLayoutState.MIN_LANDSCAPE_FLOATING_SCALE,
                ),
            )
        }

        private fun parseFloatingProfile(
            root: JSONObject?,
            fallbackRoot: JSONObject?,
            defaultEnabled: Boolean,
            defaultScale: Float,
            minimumScale: Float,
        ): FloatingKeyboardProfile {
            val enabled = when {
                root?.has("enabled") == true -> root.optBoolean("enabled", defaultEnabled)
                fallbackRoot?.has("enabled") == true -> fallbackRoot.optBoolean("enabled", defaultEnabled)
                else -> defaultEnabled
            }
            val scale = mergedFloatingDouble(root, fallbackRoot, "scale", defaultScale.toDouble())
            return FloatingKeyboardProfile(enabled, normalizeFloatingScale(scale, minimumScale))
        }

        private fun mergedFloatingDouble(
            root: JSONObject?,
            fallbackRoot: JSONObject?,
            name: String,
            defaultValue: Double,
        ): Double {
            return when {
                root?.has(name) == true -> root.optDouble(name, defaultValue)
                fallbackRoot?.has(name) == true -> fallbackRoot.optDouble(name, defaultValue)
                else -> defaultValue
            }
        }

        private fun normalizeFloatingScale(value: Double, minimumScale: Float): Float {
            val ratio = if (value > 1.5) value / 100.0 else value
            return ratio.toFloat().coerceIn(minimumScale, 1f)
        }

        private fun mergedKeyboardHeightScale(root: JSONObject, fallbackRoot: JSONObject?): Int {
            val value = when {
                root.has("keyboardHeightScale") -> root.opt("keyboardHeightScale")
                fallbackRoot?.has("keyboardHeightScale") == true -> fallbackRoot.opt("keyboardHeightScale")
                else -> null
            }
            return normalizeKeyboardHeightScale(value)
        }

        private fun normalizeKeyboardHeightScale(value: Any?): Int {
            val numericValue = (value as? Number)?.toDouble() ?: return keyboardHeightScaleDefault
            return if (
                numericValue.isFinite() &&
                numericValue >= keyboardHeightScaleMin &&
                numericValue <= keyboardHeightScaleMax &&
                numericValue % keyboardHeightScaleStep == 0.0
            ) {
                numericValue.toInt()
            } else {
                keyboardHeightScaleDefault
            }
        }

        private fun hapticIntensityOf(stored: Int): Int =
            if (stored == unchosenHapticIntensity) defaultHapticIntensity else stored.coerceIn(1, 100)

        private fun applyRuntimeSettings(
            config: KeytaoAndroidImeConfig,
            runtimeRoot: JSONObject?,
        ): KeytaoAndroidImeConfig {
            if (runtimeRoot == null) return config
            val haptics = runtimeRoot.optJSONObject("haptics")
            val floating = runtimeRoot.optJSONObject("floating")
            // Older versions stored the standard height with every other setting: it is no wish of the user.
            val storedHeight = runtimeRoot.optInt("keyboardHeightDp", defaultKeyAreaHeightDp).coerceIn(160, 420)
            val keyboardHeight =
                if (storedHeight == defaultKeyAreaHeightDp) config.keyboardHeightDp else storedHeight
            return config.copy(
                hapticsEnabled = when {
                    haptics?.has("enabled") == true -> haptics.optBoolean("enabled", config.hapticsEnabled)
                    runtimeRoot.has("hapticsEnabled") -> runtimeRoot.optBoolean("hapticsEnabled", config.hapticsEnabled)
                    else -> config.hapticsEnabled
                },
                hapticIntensity = when {
                    haptics?.has("intensity") == true -> haptics.optInt("intensity", config.hapticIntensity)
                    runtimeRoot.has("hapticIntensity") -> runtimeRoot.optInt("hapticIntensity", config.hapticIntensity)
                    else -> config.hapticIntensity
                }.let(::hapticIntensityOf),
                enterKeyBehavior = if (runtimeRoot.has("enterKeyBehavior")) {
                    normalizeEnterKeyBehavior(optJsonString(runtimeRoot, "enterKeyBehavior").orEmpty())
                } else {
                    config.enterKeyBehavior
                },
                keyPreviewEnabled = if (runtimeRoot.has("keyPreviewEnabled")) {
                    runtimeRoot.optBoolean("keyPreviewEnabled", config.keyPreviewEnabled)
                } else {
                    config.keyPreviewEnabled
                },
                longPressDelayMs = if (runtimeRoot.has("longPressDelayMs")) {
                    runtimeRoot.optLong("longPressDelayMs", config.longPressDelayMs).coerceIn(
                        KeytaoImeInteractionTuning.LONG_PRESS_DELAY_MIN_MS,
                        KeytaoImeInteractionTuning.LONG_PRESS_DELAY_MAX_MS,
                    )
                } else {
                    config.longPressDelayMs
                },
                keyboardHeightScale = if (runtimeRoot.has("keyboardHeightScale")) {
                    normalizeKeyboardHeightScale(runtimeRoot.opt("keyboardHeightScale"))
                } else {
                    config.keyboardHeightScale
                },
                deleteSpeed = if (runtimeRoot.has("deleteSpeed")) {
                    normalizeDeleteSpeed(optJsonString(runtimeRoot, "deleteSpeed").orEmpty())
                } else {
                    config.deleteSpeed
                },
                englishMode = if (runtimeRoot.has("englishMode")) {
                    normalizeEnglishMode(optJsonString(runtimeRoot, "englishMode").orEmpty())
                } else {
                    config.englishMode
                },
                backspaceGestureMode = if (runtimeRoot.has("backspaceGestureMode")) {
                    normalizeBackspaceGestureMode(optJsonString(runtimeRoot, "backspaceGestureMode").orEmpty())
                } else {
                    config.backspaceGestureMode
                },
                toolbarActionOrder = if (runtimeRoot.has("toolbarActionOrder")) {
                    normalizeToolbarActionOrder(stringList(runtimeRoot.optJSONArray("toolbarActionOrder")))
                } else {
                    config.toolbarActionOrder
                },
                toolbarPinnedCount = if (runtimeRoot.has("toolbarPinnedCount")) {
                    runtimeRoot.optInt("toolbarPinnedCount", config.toolbarPinnedCount).coerceIn(1, 12)
                } else {
                    config.toolbarPinnedCount
                },
                toolbarSymbolActionOrder = if (runtimeRoot.has("toolbarSymbolActionOrder")) {
                    normalizeToolbarActionOrder(stringList(runtimeRoot.optJSONArray("toolbarSymbolActionOrder")))
                } else {
                    config.toolbarSymbolActionOrder
                },
                toolbarSymbolPinnedCount = if (runtimeRoot.has("toolbarSymbolPinnedCount")) {
                    runtimeRoot.optInt("toolbarSymbolPinnedCount", config.toolbarSymbolPinnedCount).coerceIn(1, 12)
                } else {
                    config.toolbarSymbolPinnedCount
                },
                keyboardHeightDp = keyboardHeight,
                hasCustomKeyboardHeight = keyboardHeight != config.keyboardHeightDp,
                candidateBarHeightDp = if (runtimeRoot.has("candidateBarHeightDp")) {
                    runtimeRoot.optInt("candidateBarHeightDp", config.candidateBarHeightDp).coerceIn(36, 96)
                } else {
                    config.candidateBarHeightDp
                },
                swipeThresholdDp = if (runtimeRoot.has("swipeThresholdDp")) {
                    runtimeRoot.optDouble("swipeThresholdDp", config.swipeThresholdDp.toDouble())
                        .toFloat()
                        .coerceIn(12f, 96f)
                } else {
                    config.swipeThresholdDp
                },
                keySoundEnabled = if (runtimeRoot.has("keySoundEnabled")) {
                    runtimeRoot.optBoolean("keySoundEnabled", config.keySoundEnabled)
                } else {
                    config.keySoundEnabled
                },
                keySoundVolume = if (runtimeRoot.has("keySoundVolume")) {
                    runtimeRoot.optInt("keySoundVolume", config.keySoundVolume).coerceIn(0, 100)
                } else {
                    config.keySoundVolume
                },
                keySoundProfile = if (runtimeRoot.has("keySoundProfile")) {
                    normalizeKeySoundProfile(optJsonString(runtimeRoot, "keySoundProfile").orEmpty())
                } else {
                    config.keySoundProfile
                },
                keySoundCustomStandard = if (runtimeRoot.has("keySoundCustomStandard")) {
                    optJsonString(runtimeRoot, "keySoundCustomStandard")?.let(KeytaoKeySoundPlayer::sanitizeFilename)
                } else {
                    config.keySoundCustomStandard
                },
                keySoundCustomDelete = if (runtimeRoot.has("keySoundCustomDelete")) {
                    optJsonString(runtimeRoot, "keySoundCustomDelete")?.let(KeytaoKeySoundPlayer::sanitizeFilename)
                } else {
                    config.keySoundCustomDelete
                },
                keySoundCustomSpace = if (runtimeRoot.has("keySoundCustomSpace")) {
                    optJsonString(runtimeRoot, "keySoundCustomSpace")?.let(KeytaoKeySoundPlayer::sanitizeFilename)
                } else {
                    config.keySoundCustomSpace
                },
                keySoundCustomReturn = if (runtimeRoot.has("keySoundCustomReturn")) {
                    optJsonString(runtimeRoot, "keySoundCustomReturn")?.let(KeytaoKeySoundPlayer::sanitizeFilename)
                } else {
                    config.keySoundCustomReturn
                },
                keyHintVisible = if (runtimeRoot.has("keyHintVisible")) {
                    runtimeRoot.optBoolean("keyHintVisible", config.keyHintVisible)
                } else {
                    config.keyHintVisible
                },
                mnemonicHintsEnabled = if (runtimeRoot.has("mnemonicHintsEnabled")) {
                    runtimeRoot.optBoolean("mnemonicHintsEnabled", config.mnemonicHintsEnabled)
                } else {
                    config.mnemonicHintsEnabled
                },
                flickKeysEnabled = if (runtimeRoot.has("flickKeysEnabled")) {
                    runtimeRoot.optBoolean("flickKeysEnabled", config.flickKeysEnabled)
                } else {
                    config.flickKeysEnabled
                },
                numberRowEnabled = if (runtimeRoot.has("numberRowEnabled")) {
                    runtimeRoot.optBoolean("numberRowEnabled", config.numberRowEnabled)
                } else {
                    config.numberRowEnabled
                },
                candidateFontScale = if (runtimeRoot.has("candidateFontScale")) {
                    runtimeRoot.optDouble("candidateFontScale", config.candidateFontScale.toDouble())
                        .toFloat()
                        .coerceIn(0.8f, 1.4f)
                } else {
                    config.candidateFontScale
                },
                doubleSpacePeriodEnabled = if (runtimeRoot.has("doubleSpacePeriodEnabled")) {
                    runtimeRoot.optBoolean("doubleSpacePeriodEnabled", config.doubleSpacePeriodEnabled)
                } else {
                    config.doubleSpacePeriodEnabled
                },
                embeddedComposition = if (runtimeRoot.has("embeddedComposition")) {
                    runtimeRoot.opt("embeddedComposition") as? Boolean ?: false
                } else {
                    config.embeddedComposition
                },
                symbolAutoReturn = runtimeRoot.optBoolean("symbolAutoReturn", config.symbolAutoReturn),
                phrases = phraseList(runtimeRoot.opt("phrases")) ?: config.phrases,
                toolbarButtons = if (runtimeRoot.has("toolbarButtons")) {
                    parseToolbarButtons(runtimeRoot.optJSONArray("toolbarButtons"))
                } else {
                    config.toolbarButtons
                },
                clipboardHistoryEnabled = if (runtimeRoot.has("clipboardHistoryEnabled")) {
                    clipboardBoolean(runtimeRoot, null, "clipboardHistoryEnabled")
                } else config.clipboardHistoryEnabled,
                clipboardHistoryLimit = if (runtimeRoot.has("clipboardHistoryLimit")) {
                    clipboardInteger(runtimeRoot, null, "clipboardHistoryLimit", 50, 10, 200)
                } else config.clipboardHistoryLimit,
                clipboardSuggestionEnabled = if (runtimeRoot.has("clipboardSuggestionEnabled")) {
                    clipboardBoolean(runtimeRoot, null, "clipboardSuggestionEnabled")
                } else config.clipboardSuggestionEnabled,
                clipboardSuggestionTimeoutSec = if (runtimeRoot.has("clipboardSuggestionTimeoutSec")) {
                    clipboardInteger(runtimeRoot, null, "clipboardSuggestionTimeoutSec", 30, 5, 120)
                } else config.clipboardSuggestionTimeoutSec,
                clipboardReturnAfterPaste = if (runtimeRoot.has("clipboardReturnAfterPaste")) {
                    clipboardBoolean(runtimeRoot, null, "clipboardReturnAfterPaste")
                } else config.clipboardReturnAfterPaste,
                clipboardHideSensitive = if (runtimeRoot.has("clipboardHideSensitive")) {
                    clipboardBoolean(runtimeRoot, null, "clipboardHideSensitive")
                } else config.clipboardHideSensitive,
                floating = config.floating.copy(
                    marginDp = floating?.optDouble("margin", config.floating.marginDp.toDouble())
                        ?.toFloat()
                        ?.coerceIn(0f, 24f)
                        ?: config.floating.marginDp,
                    portrait = applyRuntimeFloatingProfile(
                        config.floating.portrait,
                        floating?.optJSONObject("portrait"),
                        KeyboardLayoutState.MIN_PORTRAIT_FLOATING_SCALE,
                    ),
                    landscape = applyRuntimeFloatingProfile(
                        config.floating.landscape,
                        floating?.optJSONObject("landscape"),
                        KeyboardLayoutState.MIN_LANDSCAPE_FLOATING_SCALE,
                    ),
                ),
            )
        }

        private fun applyRuntimeFloatingProfile(
            profile: FloatingKeyboardProfile,
            runtime: JSONObject?,
            minimumScale: Float,
        ): FloatingKeyboardProfile {
            if (runtime == null) return profile
            return profile.copy(
                enabled = if (runtime.has("enabled")) {
                    runtime.optBoolean("enabled", profile.enabled)
                } else {
                    profile.enabled
                },
                scale = if (runtime.has("scale")) {
                    normalizeFloatingScale(runtime.optDouble("scale", profile.scale.toDouble()), minimumScale)
                } else {
                    profile.scale
                },
            )
        }

        private fun rowArray(root: JSONObject, fallbackRoot: JSONObject?, name: String): JSONArray? {
            return root.optJSONArray(name) ?: fallbackRoot?.optJSONArray(name)
        }

        private fun mergedStringList(root: JSONObject, fallbackRoot: JSONObject?, name: String): List<String> {
            return stringList(root.optJSONArray(name) ?: fallbackRoot?.optJSONArray(name))
        }

        private fun phraseList(value: Any?): List<String>? {
            val array = value as? JSONArray ?: return null
            if (array.length() == 0) return emptyList()
            val valid = buildList {
                for (index in 0 until array.length()) {
                    val item = array.opt(index)
                    if (item is String) add(item)
                }
            }
            return valid.takeIf { it.isNotEmpty() }
        }

        private fun clipboardBoolean(root: JSONObject, fallbackRoot: JSONObject?, name: String): Boolean {
            return strictBoolean(root, fallbackRoot, name, true)
        }

        private fun strictBoolean(
            root: JSONObject,
            fallbackRoot: JSONObject?,
            name: String,
            defaultValue: Boolean,
        ): Boolean {
            val source = if (root.has(name)) root else fallbackRoot
            return source?.opt(name) as? Boolean ?: defaultValue
        }

        private fun clipboardInteger(
            root: JSONObject,
            fallbackRoot: JSONObject?,
            name: String,
            defaultValue: Int,
            minimum: Int,
            maximum: Int,
        ): Int {
            val source = if (root.has(name)) root else fallbackRoot
            val value = (source?.opt(name) as? Number)?.toDouble() ?: return defaultValue
            if (!value.isFinite() || value % 1.0 != 0.0) return defaultValue
            return value.coerceIn(minimum.toDouble(), maximum.toDouble()).toInt()
        }

        private fun stringList(array: JSONArray?): List<String> {
            if (array == null) return emptyList()
            return buildList {
                for (index in 0 until array.length()) {
                    optJsonArrayString(array, index)?.trim()?.takeIf(String::isNotEmpty)?.let(::add)
                }
            }.distinct()
        }

        private fun normalizeToolbarActionOrder(order: List<String>): List<String> {
            return order.map(String::trim)
                .filter { it.isNotEmpty() && it != excludedToolbarActionId }
                .distinct()
        }

        internal fun mergeToolbarCustomization(
            order: List<String>,
            pinnedCount: Int,
            seenActionIds: Set<String>,
            defaultOrder: List<String> = defaultToolbarActionOrder,
        ): Pair<List<String>, Int> {
            if (order.isEmpty()) return order to pinnedCount
            val merged = normalizeToolbarActionOrder(order).toMutableList()
            var pinned = pinnedCount.coerceIn(1, merged.size.coerceAtLeast(1))
            for ((defaultIndex, id) in defaultOrder.withIndex()) {
                if (id in merged) continue
                if (id in seenActionIds) {
                    merged.add(id)
                } else {
                    val index = defaultIndex.coerceAtMost(merged.size)
                    merged.add(index, id)
                    if (index < pinned) pinned = (pinned + 1).coerceAtMost(12)
                }
            }
            return merged to pinned
        }

        internal fun migrateToolbarCustomization(
            file: File?,
            userJson: String?,
            config: KeytaoAndroidImeConfig,
        ): KeytaoAndroidImeConfig {
            val root = userJson?.let { runCatching { JSONObject(it) }.getOrNull() } ?: JSONObject()
            val previousSeen = stringList(root.optJSONArray("toolbarSeenActionIds")).toSet()
            val symbolOrder = if (root.has("toolbarSymbolActionOrder")) config.toolbarSymbolActionOrder else {
                config.toolbarActionOrder.filter(defaultSymbolToolbarActionOrder::contains)
            }
            val symbolPinned = if (root.has("toolbarSymbolPinnedCount")) config.toolbarSymbolPinnedCount else config.toolbarPinnedCount
            val seen = previousSeen + config.toolbarActionOrder + symbolOrder
            val normalOrder = config.toolbarActionOrder.filter(defaultToolbarActionOrder::contains)
            val (order, pinned) = mergeToolbarCustomization(normalOrder, config.toolbarPinnedCount, seen)
            val (symbols, symbolsPinned) = mergeToolbarCustomization(symbolOrder, symbolPinned, seen, defaultSymbolToolbarActionOrder)
            val updatedSeen = seen + defaultToolbarActionOrder + defaultSymbolToolbarActionOrder
            if (file != null && (order != config.toolbarActionOrder || pinned != config.toolbarPinnedCount ||
                    symbols != config.toolbarSymbolActionOrder || symbolsPinned != config.toolbarSymbolPinnedCount ||
                    updatedSeen != previousSeen)) {
                persistSettings(file, mapOf(
                    "toolbarActionOrder" to JSONArray(order),
                    "toolbarPinnedCount" to pinned,
                    "toolbarSymbolActionOrder" to JSONArray(symbols),
                    "toolbarSymbolPinnedCount" to symbolsPinned,
                    "toolbarSeenActionIds" to JSONArray(updatedSeen.toList()),
                ))
            }
            return config.copy(
                toolbarActionOrder = order,
                toolbarPinnedCount = pinned,
                toolbarSymbolActionOrder = symbols,
                toolbarSymbolPinnedCount = symbolsPinned,
            )
        }

        private fun layerRows(
            root: JSONObject,
            fallbackRoot: JSONObject?,
            onEmptyRows: (String) -> Unit,
        ): Map<String, List<List<KeySpec>>> {
            val fallbackRows = parseLayerRows(fallbackRoot)
            val primaryRows = parseLayerRows(root)
            return buildMap {
                for (layer in fallbackRows.keys + primaryRows.keys) {
                    if (layer.isBlank() || layer in builtInLayers) continue
                    val rows = primaryRows[layer]?.takeIf { it.isNotEmpty() } ?: fallbackRows[layer].orEmpty()
                    if (rows.isEmpty()) onEmptyRows(layer) else put(layer, rows)
                }
            }
        }

        private fun parseLayerRows(root: JSONObject?): Map<String, List<List<KeySpec>>> {
            if (root == null) return emptyMap()
            val layers = root.optJSONObject("layers")
                ?: root.optJSONObject("pages")
                ?: root.optJSONObject("keyboards")
                ?: return emptyMap()
            return buildMap {
                val names = layers.keys()
                while (names.hasNext()) {
                    val name = names.next()
                    val rows = when (val value = layers.opt(name)) {
                        is JSONArray -> value
                        is JSONObject -> value.optJSONArray("rows")
                        else -> null
                    } ?: continue
                    val parsed = normalizeRows(parseRows(rows))
                    put(name, parsed)
                }
            }
        }

        private fun ensureDefaultKeyboardConfig(context: Context) {
            val file = KeytaoAndroidPaths.keyboardFileOrNull(context) ?: return
            val yaml = KeytaoNativeBridge.defaultKeyboardYaml() ?: return
            runCatching { ensureDefaultKeyboardConfig(file, yaml) }
        }

        private fun hasUserKeyboardOrLastGood(parentDir: File?): Boolean {
            if (parentDir == null) return false
            if (File(parentDir, ".keyboard.last-good.json").isFile) return true
            val keyboardsDir = File(parentDir, "keyboards")
            val files = keyboardsDir.takeIf { it.isDirectory }?.listFiles() ?: return false
            return files.any { child ->
                if (!child.isFile || child.name.startsWith(".")) return@any false
                val ext = child.extension.lowercase()
                ext == "yaml" || ext == "yml" || ext == "json"
            }
        }

        @Synchronized
        internal fun ensureDefaultKeyboardConfig(file: File, yaml: String, restore: Boolean = false) {
            val seedFile = File(file.parentFile, keyboardSeedFileName)
            val seededHashes = readKeyboardSeedHistory(
                seedFile.takeIf { it.isFile }?.readText(),
            ).toMutableSet()
            val bundledHash = sha256(yaml)
            if (file.isFile) {
                val existing = file.readText()
                val existingHash = sha256(existing)
                val refreshDefault = shouldRefreshDefaultKeyboard(existingHash, bundledHash, seededHashes)
                val knownDefault = existingHash == bundledHash || refreshDefault
                if (!restore && existing.isBlank() && hasUserKeyboardOrLastGood(file.parentFile)) {
                    return
                }
                if (!restore && !existing.isBlank() && !refreshDefault) {
                    if (existingHash == bundledHash && bundledHash !in seededHashes) {
                        seedFile.writeText((seededHashes + bundledHash).joinToString("\n"))
                    }
                    return
                }
                val backup = File(file.parentFile, "keyboard.yaml.bak")
                if (restore && !knownDefault && !existing.isBlank()) {
                    file.copyTo(backup, overwrite = true)
                }
                if (existingHash in historicalDefaultKeyboardHashes) seededHashes.add(existingHash)
            }
            file.parentFile?.mkdirs()
            val temporary = File(file.parentFile, ".${file.name}.tmp")
            try {
                temporary.writeText(yaml)
                check(temporary.renameTo(file)) { "恢复默认键盘失败" }
                if (restore) {
                    File(file.parentFile, ".keyboard.last-good.json").delete()
                }
                seedFile.writeText((seededHashes + bundledHash).joinToString("\n"))
            } finally {
                temporary.delete()
            }
        }

        internal fun readKeyboardSeedHistory(seed: String?): Set<String> {
            return seed.orEmpty().lineSequence().map(String::trim)
                .filter { it.matches(Regex("[a-f0-9]{64}")) }.toSet()
        }

        internal fun shouldRefreshDefaultKeyboard(
            existingHash: String,
            bundledHash: String,
            seededHashes: Set<String>,
        ): Boolean {
            if (existingHash == bundledHash) return false
            return existingHash in seededHashes || existingHash in historicalDefaultKeyboardHashes
        }

        private fun sha256(value: String): String {
            return MessageDigest.getInstance("SHA-256")
                .digest(value.toByteArray(Charsets.UTF_8))
                .joinToString("") { byte -> "%02x".format(byte.toInt() and 0xff) }
        }

        /**
         * The mobile layout lives in keyboard.yaml only; keytao-theme dropped the
         * `keyboard:` section from the shared theme model, so theme.yaml is no
         * longer consulted for key rows.
         */
        private fun resolvedUserKeyboard(userKeyboard: File?): JSONObject? {
            return runCatching {
                val path = userKeyboard?.takeIf { it.isFile }?.absolutePath
                val json = KeytaoNativeBridge.resolveKeyboardJson(null, path)
                    ?: return@runCatching null
                JSONObject(json)
            }.getOrNull()
        }

        private fun mergedInt(root: JSONObject, fallbackRoot: JSONObject?, names: List<String>, defaultValue: Int): Int {
            for (name in names) {
                if (root.has(name)) return root.optInt(name, defaultValue)
            }
            if (fallbackRoot != null) {
                for (name in names) {
                    if (fallbackRoot.has(name)) return fallbackRoot.optInt(name, defaultValue)
                }
            }
            return defaultValue
        }

        private fun mergedDouble(root: JSONObject, fallbackRoot: JSONObject?, names: List<String>, defaultValue: Double): Double {
            for (name in names) {
                if (root.has(name)) return root.optDouble(name, defaultValue)
            }
            if (fallbackRoot != null) {
                for (name in names) {
                    if (fallbackRoot.has(name)) return fallbackRoot.optDouble(name, defaultValue)
                }
            }
            return defaultValue
        }

        private fun mergedInt(root: JSONObject, fallbackRoot: JSONObject?, name: String, defaultValue: Int): Int {
            return when {
                root.has(name) -> root.optInt(name, defaultValue)
                fallbackRoot?.has(name) == true -> fallbackRoot.optInt(name, defaultValue)
                else -> defaultValue
            }
        }

        private fun mergedDouble(root: JSONObject, fallbackRoot: JSONObject?, name: String, defaultValue: Double): Double {
            return when {
                root.has(name) -> root.optDouble(name, defaultValue)
                fallbackRoot?.has(name) == true -> fallbackRoot.optDouble(name, defaultValue)
                else -> defaultValue
            }
        }

        private fun mergedString(root: JSONObject, fallbackRoot: JSONObject?, name: String, defaultValue: String): String {
            return when {
                root.has(name) -> optJsonString(root, name) ?: defaultValue
                fallbackRoot?.has(name) == true -> optJsonString(fallbackRoot, name) ?: defaultValue
                else -> defaultValue
            }
        }

        private fun normalizeEnterKeyBehavior(value: String): String {
            return when (value.trim().lowercase()) {
                "newline", "linebreak", "line_break" -> EnterKeyBehaviors.NEWLINE
                else -> EnterKeyBehaviors.SYSTEM
            }
        }

        private fun normalizeDeleteSpeed(value: String): String {
            return when (DeleteSpeed.fromSetting(value)) {
                DeleteSpeed.SLOW -> "slow"
                DeleteSpeed.STANDARD -> "standard"
                DeleteSpeed.FAST -> "fast"
            }
        }

        private fun normalizeEnglishMode(value: String): String {
            return if (value.trim().equals("schema", ignoreCase = true)) "schema" else "ascii"
        }

        private fun normalizeKeySoundProfile(value: String): String {
            return when (value.trim().lowercase()) {
                "custom" -> "custom"
                "mechanical_blue" -> "mechanical_blue"
                "mechanical_brown" -> "mechanical_brown"
                "mahjong_thock" -> "mahjong_thock"
                "typewriter" -> "typewriter"
                "waterdrop" -> "waterdrop"
                else -> "system"
            }
        }

        private fun normalizeBackspaceGestureMode(value: String): String {
            return if (value.trim().equals("selectThenDelete", ignoreCase = true)) {
                "selectThenDelete"
            } else {
                "immediate"
            }
        }

        private fun mergedBoolean(
            root: JSONObject,
            fallbackRoot: JSONObject?,
            name: String,
            defaultValue: Boolean,
        ): Boolean {
            return when {
                root.has(name) -> root.optBoolean(name, defaultValue)
                fallbackRoot?.has(name) == true -> fallbackRoot.optBoolean(name, defaultValue)
                else -> defaultValue
            }
        }

        private fun mergedInt(
            root: JSONObject,
            fallbackRoot: JSONObject?,
            nested: JSONObject?,
            fallbackNested: JSONObject?,
            nestedName: String,
            flatName: String,
            defaultValue: Int,
        ): Int {
            return when {
                nested?.has(nestedName) == true -> nested.optInt(nestedName, defaultValue)
                root.has(flatName) -> root.optInt(flatName, defaultValue)
                fallbackNested?.has(nestedName) == true -> fallbackNested.optInt(nestedName, defaultValue)
                fallbackRoot?.has(flatName) == true -> fallbackRoot.optInt(flatName, defaultValue)
                else -> defaultValue
            }
        }

        private fun mergedBoolean(
            root: JSONObject,
            fallbackRoot: JSONObject?,
            nested: JSONObject?,
            fallbackNested: JSONObject?,
            nestedName: String,
            flatName: String,
            defaultValue: Boolean,
        ): Boolean {
            return when {
                nested?.has(nestedName) == true -> nested.optBoolean(nestedName, defaultValue)
                root.has(flatName) -> root.optBoolean(flatName, defaultValue)
                fallbackNested?.has(nestedName) == true -> fallbackNested.optBoolean(nestedName, defaultValue)
                fallbackRoot?.has(flatName) == true -> fallbackRoot.optBoolean(flatName, defaultValue)
                else -> defaultValue
            }
        }

        private fun normalizeNumberRows(rows: List<List<KeySpec>>): List<List<KeySpec>> {
            return normalizeRows(rows).map { row ->
                row.map { key ->
                    val uneditedAction = !key.hasExplicitAction ||
                        (key.action.type == KeyCommandTypes.INPUT &&
                            (key.action.value.isNullOrEmpty() || key.action.value == "#+="))
                    if (key.label == "#+=" &&
                        uneditedAction &&
                        (key.value.isEmpty() || key.value == "#+=")
                    ) {
                        key.copy(
                            value = "",
                            action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "symbols:last"),
                            hasExplicitAction = true,
                        )
                    } else {
                        key
                    }
                }
            }
        }

        private fun normalizeRows(rows: List<List<KeySpec>>): List<List<KeySpec>> {
            return rows.map { row ->
                row.map { key ->
                    if (!key.hasExplicitAction && key.value == key.label) {
                        when (key.label) {
                            "，" -> key.withAsciiVariant(",", ",")
                            "。" -> key.withAsciiVariant(".", ".")
                            else -> key
                        }
                    } else {
                        key
                    }
                }
            }
        }

        private fun KeySpec.withAsciiVariant(label: String, value: String): KeySpec {
            if (asciiLabel != null || asciiValue != null || asciiAction != null) return this
            return copy(asciiLabel = label, asciiValue = value)
        }

        private fun parseRows(rows: JSONArray): List<List<KeySpec>> {
            return buildList {
                for (rowIndex in 0 until rows.length()) {
                    val row = rows.optJSONArray(rowIndex) ?: continue
                    val keys = buildList {
                        for (keyIndex in 0 until row.length()) {
                            val key = row.optJSONObject(keyIndex) ?: continue
                            if (!key.has("label") || key.opt("label") !is String) continue
                            val parsed = runCatching { parseKey(key, rowIndex) }.getOrNull()
                            if (parsed != null) add(parsed)
                        }
                    }
                    if (keys.isNotEmpty()) add(keys)
                }
            }
        }

        internal fun parseKeyboardJsonForTest(jsonText: String): List<KeySpec> {
            val rows = parseRows(JSONObject(jsonText).optJSONArray("rows"))
            return rows.firstOrNull().orEmpty()
        }

        private fun parseKeyGap(json: JSONObject, name: String): Float {
            val number = json.opt(name) as? Number ?: return 0f
            val value = number.toDouble()
            if (!value.isFinite()) return 0f
            return value.toFloat().coerceIn(0f, 3f)
        }

        /**
         * Single optional JSON text reader (M3): missing or JSON null -> null;
         * every other value unchanged (including spaces and empty strings),
         * avoiding AOSP org.json.JSONObject.optString turning JSON null into "null".
         */
        internal fun optJsonString(json: JSONObject, name: String): String? {
            if (!json.has(name) || json.isNull(name)) return null
            val raw = json.opt(name) ?: return null
            if (raw == JSONObject.NULL || raw is JSONObject || raw is JSONArray) return null
            return raw as? String ?: raw.toString()
        }

        internal fun optJsonArrayString(array: JSONArray, index: Int): String? {
            if (array.isNull(index)) return null
            val raw = array.opt(index) ?: return null
            if (raw == JSONObject.NULL) return null
            return raw as? String ?: raw.toString()
        }

        private fun optNonEmptyString(json: JSONObject, name: String): String? =
            optJsonString(json, name)?.takeIf { it.isNotEmpty() }

        internal fun parseKeyJsonForTest(json: JSONObject, row: Int = 0): KeySpec = parseKey(json, row)

        internal fun parseStackItemJsonForTest(json: JSONObject): KeyStackItem =
            parseKeyStack(JSONArray().put(json)).single()

        private fun parseKey(json: JSONObject, row: Int): KeySpec {
            val label = optJsonString(json, "label") ?: ""
            val value = optJsonString(json, "value") ?: label
            val rawAction = parseOptionalCommand(json.opt("action"))
            val rawWeight = (json.opt("weight") as? Number)?.toDouble()?.takeIf { it.isFinite() } ?: 1.0
            val rawRowSpan = (json.opt("rowSpan") as? Number)?.toInt() ?: 1
            return KeySpec(
                label = label,
                value = value,
                accessibilityLabel = optJsonString(json, "accessibilityLabel")?.takeIf { it.isNotBlank() },
                asciiLabel = optNonEmptyString(json, "asciiLabel"),
                asciiValue = optNonEmptyString(json, "asciiValue"),
                rimeValue = optNonEmptyString(json, "rimeValue"),
                weight = rawWeight.toFloat().coerceIn(0.25f, 8f),
                gapLeft = parseKeyGap(json, "gapLeft"),
                gapRight = parseKeyGap(json, "gapRight"),
                style = optJsonString(json, "style")?.takeIf { it.isNotBlank() },
                group = optJsonString(json, "group")?.takeIf { it.isNotBlank() },
                hint = optJsonString(json, "hint")?.takeIf { it.isNotBlank() },
                bottomHint = optJsonString(json, "bottomHint")?.takeIf { it.isNotBlank() },
                slots = parseKeySlots(json.optJSONObject("slots")),
                mnemonic = parseKeyMnemonic(json.optJSONObject("mnemonic")),
                action = rawAction ?: KeyCommand.input(value),
                hasExplicitAction = rawAction != null,
                asciiAction = parseOptionalCommand(json.opt("asciiAction")),
                swipeUp = parseOptionalCommand(json.opt("swipeUp")),
                swipeDown = parseOptionalCommand(json.opt("swipeDown")),
                swipeLeft = parseOptionalCommand(json.opt("swipeLeft")),
                swipeRight = parseOptionalCommand(json.opt("swipeRight")),
                longPress = parseOptionalCommand(json.opt("longPress")),
                asciiLongPress = parseOptionalCommand(json.opt("asciiLongPress")),
                alternates = parseAlternates(json.optJSONArray("alternates")),
                asciiAlternates = parseAlternates(json.optJSONArray("asciiAlternates")),
                rowSpan = rawRowSpan.coerceIn(1, 8),
                stack = parseKeyStack(json.optJSONArray("stack")),
                stackItemHeightDp = (json.opt("stackItemHeight") as? Number)?.toFloat()
                    ?.takeIf { it.isFinite() }?.coerceIn(24f, 96f),
                icon = optJsonString(json, "icon")?.takeIf { it.isNotBlank() },
                row = row,
            )
        }

        private fun parseKeySlots(json: JSONObject?): KeySlots? {
            if (json == null) return null
            val lines = mutableListOf<String>()
            json.optJSONArray("bottomLines")?.let { arr ->
                for (i in 0 until arr.length()) {
                    optJsonArrayString(arr, i)?.takeIf { it.isNotBlank() }?.let(lines::add)
                }
            }
            val slots = KeySlots(
                topLeft = optJsonString(json, "topLeft")?.takeIf { it.isNotBlank() },
                topCenter = optJsonString(json, "topCenter")?.takeIf { it.isNotBlank() },
                topRight = optJsonString(json, "topRight")?.takeIf { it.isNotBlank() },
                centerLeft = optJsonString(json, "centerLeft")?.takeIf { it.isNotBlank() },
                centerRight = optJsonString(json, "centerRight")?.takeIf { it.isNotBlank() },
                labelSub = optJsonString(json, "labelSub")?.takeIf { it.isNotBlank() },
                bottomLeft = optJsonString(json, "bottomLeft")?.takeIf { it.isNotBlank() },
                bottomCenter = optJsonString(json, "bottomCenter")?.takeIf { it.isNotBlank() },
                bottomRight = optJsonString(json, "bottomRight")?.takeIf { it.isNotBlank() },
                bottomLines = lines,
            )
            return slots.takeIf { it.hasContent() }
        }

        private fun parseKeyMnemonic(json: JSONObject?): KeyMnemonic? {
            if (json == null) return null
            val lines = mutableListOf<String>()
            json.optJSONArray("bottomLines")?.let { arr ->
                for (i in 0 until arr.length()) {
                    optJsonArrayString(arr, i)?.takeIf { it.isNotBlank() }?.let(lines::add)
                }
            }
            val mnemonic = KeyMnemonic(
                top = optJsonString(json, "top")?.takeIf { it.isNotBlank() },
                topBadge = optJsonString(json, "topBadge")?.takeIf { it.isNotBlank() },
                bottomLines = lines,
                tone = optJsonString(json, "tone")?.takeIf { it.isNotBlank() },
                group = optJsonString(json, "group")?.takeIf { it.isNotBlank() },
                hideRegularSlots = json.optBoolean("hideRegularSlots", true),
            )
            return mnemonic.takeIf { it.isNonEmpty() }
        }

        private fun parseKeyGroups(json: JSONObject?): Map<String, KeyGroup> {
            if (json == null) return emptyMap()
            val result = linkedMapOf<String, KeyGroup>()
            json.keys().forEach { name ->
                val obj = json.optJSONObject(name) ?: return@forEach
                result[name] = KeyGroup(
                    light = parseKeyGroupStyle(obj.optJSONObject("light")),
                    dark = parseKeyGroupStyle(obj.optJSONObject("dark")),
                )
            }
            return result
        }

        private fun parseKeyGroupStyle(json: JSONObject?): KeyGroupStyle? {
            if (json == null) return null
            return KeyGroupStyle(
                background = optJsonString(json, "background")?.takeIf { it.isNotBlank() },
                foreground = optJsonString(json, "foreground")?.takeIf { it.isNotBlank() },
                hintForeground = optJsonString(json, "hintForeground")?.takeIf { it.isNotBlank() },
                borderColor = optJsonString(json, "borderColor")?.takeIf { it.isNotBlank() },
            )
        }

        private fun parseAlternates(alternates: JSONArray?): List<KeyAlternate> {
            if (alternates == null) return emptyList()
            return buildList {
                for (index in 0 until alternates.length()) {
                    val alternate = alternates.optJSONObject(index) ?: continue
                    val label = optJsonString(alternate, "label")?.takeIf { it.isNotEmpty() } ?: continue
                    val value = optJsonString(alternate, "value")
                    val rimeValue = optJsonString(alternate, "rimeValue")?.takeIf { it.isNotEmpty() }
                    val explicitAction = parseOptionalCommand(alternate.opt("action"))
                    val action = explicitAction
                        ?: rimeValue?.let { KeyCommand.rimeInput(it, value ?: label) }
                        ?: KeyCommand.input(value ?: label)
                    add(KeyAlternate(label, value, rimeValue, action, hasExplicitAction = explicitAction != null))
                }
            }
        }

        private fun parseKeyStack(stack: JSONArray?): List<KeyStackItem> {
            if (stack == null) return emptyList()
            return buildList {
                for (index in 0 until stack.length()) {
                    val item = stack.optJSONObject(index) ?: continue
                    val label = (item.opt("label") as? String) ?: continue
                    val value = optJsonString(item, "value")
                    add(
                        KeyStackItem(
                            label = label,
                            value = value,
                            asciiLabel = optNonEmptyString(item, "asciiLabel"),
                            asciiValue = optNonEmptyString(item, "asciiValue"),
                            rimeValue = optNonEmptyString(item, "rimeValue"),
                            action = parseOptionalCommand(item.opt("action")),
                            asciiAction = parseOptionalCommand(item.opt("asciiAction")),
                        ),
                    )
                }
            }
        }

        private fun parseToolbarButtons(buttons: JSONArray?): List<ToolbarButtonSpec> {
            if (buttons == null) return emptyList()
            val builtInIds = setOf("rime", "language", "ai", "editor", "clipboard", "emoji", "layout", "phrases")
            val seen = mutableSetOf<String>()
            return buildList {
                for (index in 0 until buttons.length()) {
                    if (size >= 24) break
                    val obj = buttons.optJSONObject(index) ?: continue
                    val id = optJsonString(obj, "id")?.trim().orEmpty()
                    if (id.isEmpty() || !seen.add(id)) continue
                    val label = optJsonString(obj, "label")?.trim().orEmpty()
                    val action = parseOptionalCommand(obj.opt("action"))
                    val longPress = parseOptionalCommand(obj.opt("longPress"))
                    val icon = optJsonString(obj, "icon")?.trim()?.takeIf { it.isNotEmpty() }
                    val enabled = obj.optBoolean("enabled", true)
                    if (action == null && id !in builtInIds) continue
                    add(
                        ToolbarButtonSpec(
                            id = id,
                            label = label,
                            action = action,
                            longPress = longPress,
                            icon = icon,
                            enabled = enabled,
                        ),
                    )
                }
            }
        }

        private fun parseOptionalCommand(value: Any?): KeyCommand? {
            if (value == null || value == JSONObject.NULL) return null
            return when (value) {
                is JSONObject -> {
                    val type = optJsonString(value, "type")?.trim()?.takeIf { it.isNotEmpty() } ?: return null
                    val commandValue = optJsonString(value, "value")
                    val commandFallbackValue = optJsonString(value, "fallbackValue")
                    KeyCommand(type, commandValue, commandFallbackValue)
                }
                is String -> value.takeIf { it.isNotEmpty() }?.let { KeyCommand.input(it) }
                else -> null
            }
        }

        private fun defaultRows(): List<List<KeySpec>> = listOf(
            listOf(
                letterKey("q", "1"),
                letterKey("w", "2"),
                letterKey("e", "3"),
                letterKey("r", "4"),
                letterKey("t", "5"),
                letterKey("y", "6"),
                letterKey("u", "7"),
                letterKey("i", "8"),
                letterKey("o", "9"),
                letterKey("p", "0"),
            ),
            listOf(
                letterKey(
                    label = "a",
                    hint = "@",
                    longPress = KeyCommand.directInput("@"),
                    alternates = listOf(
                        KeyAlternate("@", action = KeyCommand.directInput("@"), hasExplicitAction = true),
                        KeyAlternate("全选", action = KeyCommand.edit("selectAll"), hasExplicitAction = true),
                    ),
                    asciiAlternates = listOf(
                        KeyAlternate("@", action = KeyCommand.directInput("@"), hasExplicitAction = true),
                        KeyAlternate("全选", action = KeyCommand.edit("selectAll"), hasExplicitAction = true),
                        KeyAlternate("á", "á"),
                        KeyAlternate("à", "à"),
                        KeyAlternate("â", "â"),
                        KeyAlternate("ä", "ä"),
                        KeyAlternate("ã", "ã"),
                        KeyAlternate("å", "å"),
                    ),
                ),
                letterKey("s", "#", longPress = KeyCommand.directInput("#")),
                letterKey("d", "%", longPress = KeyCommand.directInput("%")),
                letterKey("f", "/", longPress = KeyCommand.directInput("/")),
                letterKey("g", ":", longPress = KeyCommand.directInput(":")),
                letterKey("h", "~", longPress = KeyCommand.directInput("~")),
                letterKey("j", "("),
                letterKey("k", ")"),
                letterKey("l", "_"),
            ),
            listOf(
                letterKey("z", "-", longPress = KeyCommand.directInput("-")),
                letterKey("x", "✂", swipeUp = KeyCommand.input("/"), longPress = KeyCommand.edit("cut")),
                letterKey(
                    label = "c",
                    hint = "❐",
                    swipeUp = KeyCommand.input(":"),
                    longPress = KeyCommand.edit("copy"),
                    asciiAlternates = listOf(
                        KeyAlternate("复制", action = KeyCommand.edit("copy"), hasExplicitAction = true),
                        KeyAlternate(":", ":"),
                        KeyAlternate("ç", "ç"),
                    ),
                ),
                letterKey("v", "▣", swipeUp = KeyCommand.input(";"), longPress = KeyCommand.edit("paste")),
                letterKey("b", "\""),
                letterKey("n", "'"),
                letterKey("m", "="),
            ),
        )

        private fun defaultNumberRows(): List<List<KeySpec>> = listOf(
            listOf(
                KeySpec(
                    label = "+",
                    value = "+",
                    rowSpan = 3,
                    stack = listOf("+", "*", "-", "/", "=", "%", ".", ",", "(", ")").map { KeyStackItem(label = it, value = it) },
                ),
                KeySpec(label = "1", value = "1"),
                KeySpec(label = "2", value = "2"),
                KeySpec(label = "3", value = "3"),
                KeySpec(label = "⌫", value = "", action = KeyCommand(KeyCommandTypes.BACKSPACE)),
            ),
            listOf(
                KeySpec(label = "4", value = "4"),
                KeySpec(label = "5", value = "5"),
                KeySpec(label = "6", value = "6"),
                KeySpec(label = "·", value = "."),
            ),
            listOf(
                KeySpec(label = "7", value = "7"),
                KeySpec(label = "8", value = "8"),
                KeySpec(label = "9", value = "9"),
                KeySpec(label = "=", value = "="),
            ),
            listOf(
                KeySpec(
                    label = "返回",
                    value = "",
                    action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "back"),
                ),
                KeySpec(
                    label = "#+=",
                    value = "",
                    action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "symbols:last"),
                ),
                KeySpec(label = "0", value = "0"),
                KeySpec(
                    label = "␣",
                    value = " ",
                    action = KeyCommand(KeyCommandTypes.SPACE),
                ),
                KeySpec(
                    label = "发送",
                    value = "\n",
                    action = KeyCommand(KeyCommandTypes.ENTER),
                ),
            ),
        )

        private fun defaultSymbolRows(): List<List<KeySpec>> = listOf(
            listOf(
                symbolKey("【", "【", "[", "["),
                symbolKey("】", "】", "]", "]"),
                symbolKey("《", "《", "<", "<"),
                symbolKey("》", "》", ">", ">"),
                symbolKey("「", "「", "{", "{"),
                symbolKey("」", "」", "}", "}"),
                symbolKey("、", "、", "\\", "\\"),
                symbolKey("：", "：", ":", ":"),
                symbolKey("；", "；", ";", ";"),
                symbolKey("？", "？", "?", "?"),
            ),
            listOf(
                symbolKey("！", "！", "!", "!"),
                symbolKey("（", "（", "(", "("),
                symbolKey("）", "）", ")", ")"),
                symbolKey("￥", "￥", "$", "$"),
                symbolKey("……", "……", "^", "^"),
                symbolKey("—", "—", "_", "_"),
                symbolKey("·", "·", "`", "`"),
                symbolKey("～", "～", "~", "~"),
                symbolKey("“", "“", "\"", "\""),
                symbolKey("”", "”", "'", "'"),
            ),
            listOf(
                KeySpec(
                    label = "123",
                    value = "",
                    weight = 1.35f,
                    action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "numbers"),
                ),
                symbolKey("，", "，", ",", ","),
                symbolKey("。", "。", ".", "."),
                symbolKey("、", "、", "/", "/"),
                symbolKey("…", "…", "...", "..."),
                KeySpec(
                    label = "⌫",
                    value = "",
                    weight = 1.35f,
                    action = KeyCommand(KeyCommandTypes.BACKSPACE),
                ),
            ),
            listOf(
                KeySpec(
                    label = "ABC",
                    value = "",
                    weight = 1.35f,
                    action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "letters"),
                ),
                KeySpec(
                    label = "空格",
                    value = " ",
                    weight = 4.4f,
                    action = KeyCommand(KeyCommandTypes.SPACE),
                ),
                KeySpec(
                    label = "↵",
                    value = "\n",
                    weight = 1.35f,
                    action = KeyCommand(KeyCommandTypes.ENTER),
                ),
            ),
        )

        private fun symbolKey(
            label: String,
            value: String,
            asciiLabel: String,
            asciiValue: String,
            weight: Float = 1f,
        ) = KeySpec(
            label = label,
            value = value,
            asciiLabel = asciiLabel,
            asciiValue = asciiValue,
            weight = weight,
        )

        private fun letterKey(
            label: String,
            hint: String,
            swipeUp: KeyCommand? = null,
            longPress: KeyCommand = KeyCommand.input(hint),
            alternates: List<KeyAlternate> = emptyList(),
            asciiAlternates: List<KeyAlternate> = emptyList(),
        ) = KeySpec(
            label = label,
            value = label,
            hint = hint,
            swipeUp = swipeUp,
            longPress = longPress,
            alternates = alternates,
            asciiAlternates = asciiAlternates,
        )

        private val builtInLayers = setOf("letters", "numbers", "symbols")
    }
}
