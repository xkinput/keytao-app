package ink.rea.keytao_app

import android.content.Context
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.LinearGradient
import android.graphics.Shader
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.system.Os
import android.system.OsConstants
import androidx.core.graphics.TypefaceCompat
import androidx.core.provider.FontsContractCompat
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.max
import kotlin.math.roundToInt
import org.json.JSONObject

data class KeytaoColor(val red: Int, val green: Int, val blue: Int, val alpha: Int = 255) {
    fun toArgb(): Int = Color.argb(alpha, red, green, blue)
    fun toHex(): String = "#%02X%02X%02X".format(red, green, blue)

    companion object {
        fun fromHex(value: String): KeytaoColor? {
            val hex = value.trim().removePrefix("#")
            if ((hex.length != 6 && hex.length != 8) || hex.any { !it.isDigit() && it.lowercaseChar() !in 'a'..'f' }) return null
            return runCatching {
                val r = hex.substring(0, 2).toInt(16)
                val g = hex.substring(2, 4).toInt(16)
                val b = hex.substring(4, 6).toInt(16)
                val a = if (hex.length == 8) hex.substring(6, 8).toInt(16) else 255
                KeytaoColor(r, g, b, a)
            }.getOrNull()
        }
    }
}

internal fun JSONObject.themeColor(field: String): KeytaoColor = getJSONObject(field).toKeytaoColor()

internal fun normalizeThemeCategory(raw: String?): String = if (raw == "solid") "solid" else "custom"

internal val KEYBOARD_THEME_SECTIONS: List<Pair<String, String>> = listOf(
    "solid" to "纯色",
    "custom" to "定制",
)

internal fun groupThemeOptionsBySection(
    themes: List<KeytaoThemeOption>,
): List<Pair<String, List<KeytaoThemeOption>>> = KEYBOARD_THEME_SECTIONS.mapNotNull { (category, title) ->
    val matching = themes.filter { normalizeThemeCategory(it.category) == category }
    if (matching.isEmpty()) null else title to matching
}

internal object KeyboardBackgroundImage {
    private val validId = Regex(
        "(?:ridge|sky|leaves)-(?:day|night)(?:-panel)?|ink-mist|tidal-blue|dune-light|custom-[0-9a-f]{64}"
    )

    fun file(root: File?, id: String?): File? {
        if (root == null || id == null || !validId.matches(id)) return null
        val jpg = File(root, "theme-backgrounds/$id.jpg")
        return if (jpg.isFile) jpg else File(root, "theme-backgrounds/$id.png")
    }

    internal fun computeSampleSize(outWidth: Int, outHeight: Int, targetWidth: Int, targetHeight: Int): Int {
        if (outWidth <= 0 || outHeight <= 0) return 1
        var sample = 1
        if (targetWidth > 0 && targetHeight > 0) {
            while (
                outWidth / (sample * 2) >= targetWidth &&
                outHeight / (sample * 2) >= targetHeight
            ) {
                sample *= 2
            }
        } else {
            val longest = max(outWidth, outHeight)
            while (longest / sample > 1600) sample *= 2
        }
        return sample
    }

    fun decode(file: File, targetWidth: Int = 0, targetHeight: Int = 0): Bitmap? {
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.path, options)
        if ((options.outMimeType != "image/png" && options.outMimeType != "image/jpeg") ||
            options.outWidth <= 0 || options.outHeight <= 0) return null
        options.inSampleSize = computeSampleSize(options.outWidth, options.outHeight, targetWidth, targetHeight)
        options.inJustDecodeBounds = false
        val decoded = BitmapFactory.decodeFile(file.path, options) ?: return null
        if (targetWidth > 0 && targetHeight > 0) {
            val coverScale = max(
                targetWidth.toFloat() / decoded.width.toFloat(),
                targetHeight.toFloat() / decoded.height.toFloat(),
            )
            // Only downscale when significantly larger than the keyboard surface (>1.25x in pixels)
            // so built-in 1200x900 backgrounds stay pixel-identical while huge custom photos shrink.
            if (coverScale < 0.8f) {
                val scaledW = (decoded.width * coverScale).roundToInt().coerceAtLeast(targetWidth)
                val scaledH = (decoded.height * coverScale).roundToInt().coerceAtLeast(targetHeight)
                val scaled = Bitmap.createScaledBitmap(decoded, scaledW, scaledH, true)
                if (scaled !== decoded) decoded.recycle()
                return scaled
            }
        }
        return decoded
    }
}

private fun JSONObject.toKeytaoColor(): KeytaoColor =
    KeytaoColor(getInt("red"), getInt("green"), getInt("blue"), getInt("alpha"))

// Renderers re-clamp, because compiled mobile JSON is merged in verbatim.
private fun JSONObject.clampedFloat(field: String, min: Double, max: Double): Float =
    optDouble(field, 0.0).let { if (it.isNaN()) 0f else it.coerceIn(min, max).toFloat() }

private val pressMotionFields = setOf("pressEffect", "pressOverlay", "pressNeighbors", "pressDuration")

private fun JSONObject.hasPressMotionFields(): Boolean = pressMotionFields.any { has(it) }

private fun JSONObject.hasPressFx(): Boolean {
    if (optJSONObject("key")?.hasPressMotionFields() == true) return true
    for (name in listOf("keyTypes", "keyClasses")) {
        val styles = optJSONObject(name) ?: continue
        if (styles.keys().asSequence().any { styles.optJSONObject(it)?.hasPressMotionFields() == true }) return true
    }
    return false
}

/** A gradient beside a solid color, with the angles of CSS: 180 runs down, 90 to the right. */
class KeytaoGradient(stops: IntArray, val angle: Float) {
    // One unit shader for every size: from (0, -0.5) to (0, 0.5), placed with a matrix when it is drawn.
    val shader = LinearGradient(0f, -0.5f, 0f, 0.5f, stops, null, Shader.TileMode.CLAMP)
}

private fun JSONObject.themeGradient(field: String): KeytaoGradient? {
    val stops = optJSONArray("${field}Gradient")?.takeIf { it.length() in 2..3 } ?: return null
    val colors = runCatching { IntArray(stops.length()) { stops.getJSONObject(it).toKeytaoColor().toArgb() } }.getOrNull()
        ?: return null
    return KeytaoGradient(colors, optDouble("${field}GradientAngle", 180.0).toFloat())
}

/** The bubble above a pressed key. A width or height of 0 follows the key. */
internal class KeytaoBubble(json: JSONObject) {
    val background = json.themeColor("background")
    val gradient = json.themeGradient("background")
    val foreground = json.themeColor("foreground")
    val borderColor = json.themeColor("borderColor")
    val cornerRadius = json.clampedFloat("cornerRadius", 0.0, 64.0)
    val width = json.clampedFloat("width", 0.0, 96.0)
    val height = json.clampedFloat("height", 0.0, 96.0)
    val gap = json.clampedFloat("gap", -12.0, 16.0)
    val fontSize = json.optDouble("fontSize", 28.0).toFloat()

    /** Color, offset down and blur of each layer, all in dp. */
    val shadows = json.optJSONArray("shadowLayers")?.let { layers ->
        List(layers.length()) { index ->
            val layer = layers.getJSONObject(index)
            Triple(layer.themeColor("color"), layer.clampedFloat("offsetY", 0.0, 32.0), layer.clampedFloat("blurRadius", 0.0, 64.0))
        }
    }.orEmpty()
}

private fun themeTypeface(weight: String, family: Typeface): Typeface {
    val fontWeight = when (weight) {
        "ultralight" -> 100
        "thin" -> 200
        "light" -> 300
        "medium" -> 500
        "semibold" -> 600
        "bold" -> 700
        "heavy" -> 800
        "black" -> 900
        else -> 400
    }
    return if (android.os.Build.VERSION.SDK_INT >= 28) {
        Typeface.create(family, fontWeight, false)
    } else {
        Typeface.create(family, if (fontWeight >= 700) Typeface.BOLD else Typeface.NORMAL)
    }
}

data class KeytaoKeyStyle(
    val background: KeytaoColor,
    val foreground: KeytaoColor,
    val hintForeground: KeytaoColor,
    val pressedBackground: KeytaoColor,
    val pressedForeground: KeytaoColor,
    val borderColor: KeytaoColor,
    val borderWidth: Float,
    val cornerRadius: Float,
    val shadowColor: KeytaoColor,
    val shadowOffsetY: Float,
    val shadowBlur: Float,
    val pressedShadowColor: KeytaoColor?,
    val shadowOffsetX: Float = 0f,
    val highlightColor: KeytaoColor? = null,
    val highlightOffsetX: Float = 0f,
    val highlightOffsetY: Float = 0f,
    val highlightBlur: Float = 0f,
    val fontScale: Float,
    val hintFontScale: Float,
    val swipeHintForeground: KeytaoColor,
    val swipeHintVisible: Boolean,
    val typeface: Typeface,
    val pressEffect: KeytaoPressBody = KeytaoPressBody.SINK,
    val pressOverlay: String = "none",
    val pressNeighbors: String = "none",
    val pressDuration: Float = 80f,
    val pressEffectColor: KeytaoColor? = null,
    val hasPressFx: Boolean = false,
    @Suppress("ArrayInDataClass") val backgroundGradient: IntArray? = null,
    val backgroundGradientAngle: Float = 180f,
    // The theme's unit vertical shader for these stops, from (0, -0.5) to (0, 0.5).
    val backgroundGradientShader: LinearGradient? = null,
) {
    constructor(json: JSONObject, family: Typeface, hasPressFx: Boolean) : this(
        background = json.themeColor("background"),
        foreground = json.themeColor("foreground"),
        hintForeground = json.themeColor("hintForeground"),
        pressedBackground = json.themeColor("pressedBackground"),
        pressedForeground = json.themeColor("pressedForeground"),
        borderColor = json.themeColor("borderColor"),
        borderWidth = json.getDouble("borderWidth").toFloat(),
        cornerRadius = json.getDouble("cornerRadius").toFloat(),
        shadowColor = json.themeColor("shadowColor"),
        shadowOffsetY = json.getDouble("shadowOffsetY").toFloat(),
        shadowBlur = json.optDouble("shadowBlur", 0.0).toFloat(),
        pressedShadowColor = json.optJSONObject("pressedShadowColor")?.toKeytaoColor(),
        shadowOffsetX = json.clampedFloat("shadowOffsetX", -4.0, 4.0),
        highlightColor = json.optJSONObject("highlightColor")?.let { runCatching { it.toKeytaoColor() }.getOrNull() },
        highlightOffsetX = json.clampedFloat("highlightOffsetX", -4.0, 4.0),
        highlightOffsetY = json.clampedFloat("highlightOffsetY", -4.0, 4.0),
        highlightBlur = json.clampedFloat("highlightBlur", 0.0, 8.0),
        fontScale = json.getDouble("fontScale").toFloat(),
        hintFontScale = json.getDouble("hintFontScale").toFloat(),
        swipeHintForeground = json.themeColor("swipeHintForeground"),
        swipeHintVisible = json.getBoolean("swipeHintVisible"),
        typeface = themeTypeface(json.getString("fontWeight"), family),
        pressEffect = if (hasPressFx) KeytaoPressBody.parse(json.optString("pressEffect")) else KeytaoPressBody.SINK,
        pressOverlay = if (hasPressFx) when (val value = json.optString("pressOverlay")) {
            "ring", "sparkle", "confetti", "stars", "bubble", "wave", "ink", "charFly" -> value
            else -> "none"
        } else "none",
        pressNeighbors = if (hasPressFx) when (val value = json.optString("pressNeighbors")) {
            "avoid", "shrink", "domino", "shake" -> value
            else -> "none"
        } else "none",
        pressDuration = if (hasPressFx) json.optDouble("pressDuration", 80.0).let {
            if (it.isNaN()) 80f else it.coerceIn(0.0, 200.0).toFloat()
        } else 80f,
        pressEffectColor = if (hasPressFx) json.optJSONObject("pressEffectColor")?.let {
            runCatching { it.toKeytaoColor() }.getOrNull()
        } else null,
        hasPressFx = hasPressFx,
        backgroundGradient = json.optJSONArray("backgroundGradient")?.takeIf { it.length() in 2..3 }?.let { stops ->
            runCatching { IntArray(stops.length()) { stops.getJSONObject(it).toKeytaoColor().toArgb() } }.getOrNull()
        },
        backgroundGradientAngle = json.optDouble("backgroundGradientAngle", 180.0).let {
            if (it.isNaN()) 180f else it.coerceIn(0.0, 360.0).toFloat()
        },
    )

    fun withGroupStyle(group: KeyGroupStyle?, backgroundOpacity: Double): KeytaoKeyStyle {
        if (group == null) return this
        val groupBackground = group.background?.let(KeytaoColor::fromHex)
        val bg = groupBackground?.let {
            it.copy(alpha = (it.alpha * backgroundOpacity).roundToInt())
        } ?: background
        val fg = group.foreground?.let(KeytaoColor::fromHex) ?: foreground
        val hint = group.hintForeground?.let(KeytaoColor::fromHex) ?: hintForeground
        val swipeHint = group.hintForeground?.let(KeytaoColor::fromHex) ?: swipeHintForeground
        val border = group.borderColor?.let(KeytaoColor::fromHex) ?: borderColor
        val nextBorderWidth = if (group.borderColor != null && borderWidth <= 0f) 1f else borderWidth
        return copy(
            background = bg,
            foreground = fg,
            hintForeground = hint,
            swipeHintForeground = swipeHint,
            borderColor = border,
            borderWidth = nextBorderWidth,
            // A group background replaces the whole fill, as in the preview.
            backgroundGradient = backgroundGradient.takeIf { groupBackground == null },
            backgroundGradientShader = backgroundGradientShader.takeIf { groupBackground == null },
        )
    }
}

internal fun isSemanticFunctionGroup(groupName: String?, groupStyle: KeyGroupStyle?): Boolean =
    groupName == "tone" && groupStyle == null

class KeytaoImeTheme private constructor(
    root: JSONObject,
    context: Context,
    fontsDirSignature: String = "-",
    reloadStamp: String = "-",
) {
    private val ui = root.getJSONObject("ui")
    private val font = root.getJSONObject("font")
    internal val effectiveFontFilePath: String? =
        if (font.isNull("effectiveFile")) null else font.optString("effectiveFile").takeIf { it.isNotEmpty() }
    private val fontFamily = if (font.isNull("effectiveFamily")) {
        if (font.optString("family") == "serif") Typeface.SERIF else Typeface.DEFAULT
    } else {
        val file = effectiveFontFilePath
        val loaded = file?.let { path ->
            val key = KeytaoFontLoadKey(path, font.optInt("effectiveIndex"), fontsDirSignature, reloadStamp)
            fontLoadGate.load(key) { fontPath, index ->
                val face = FontsContractCompat.FontInfo(Uri.fromFile(File(fontPath)), index, 400, false, 0)
                TypefaceCompat.createFromFontInfo(context, null, arrayOf(face), Typeface.NORMAL)
            }
        }
        loaded ?: Typeface.create(font.getString("effectiveFamily"), Typeface.NORMAL)
    }
    private val modeHint = root.getJSONObject("modeHint")
    private val mobile = root.getJSONObject("mobile")
    val keyboard = mobile.getJSONObject("keyboard")
    internal val backgroundImageId: String? = keyboard.optString("backgroundImage").takeIf { it.isNotEmpty() }
    val hasPressFx = keyboard.hasPressFx()
    private val motion = keyboard.optJSONObject("motion")
    val motionKeyPressMs: Long = motion?.optDouble("keyPressDuration", Double.NaN)
        ?.takeIf { it.isFinite() }?.coerceIn(0.0, 250.0)?.roundToInt()?.toLong()
        ?: KeytaoMotion.KEY_PRESS_MS
    val motionPanelTransitionMs: Long = motion?.optDouble("panelTransitionDuration", Double.NaN)
        ?.takeIf { it.isFinite() }?.coerceIn(0.0, 500.0)?.roundToInt()?.toLong()
        ?: KeytaoMotion.PANEL_TRANSITION_MS
    val motionTabSwitchMs: Long = motion?.optDouble("tabSwitchDuration", Double.NaN)
        ?.takeIf { it.isFinite() }?.coerceIn(0.0, 400.0)?.roundToInt()?.toLong()
        ?: KeytaoMotion.TAB_SWITCH_MS
    val motionPopupEnterMs: Long = motion?.optDouble("popupEnterDuration", Double.NaN)
        ?.takeIf { it.isFinite() }?.coerceIn(0.0, 350.0)?.roundToInt()?.toLong()
        ?: KeytaoMotion.POPUP_ENTER_MS
    val backgroundOpacity = keyboard.optDouble("backgroundOpacity", 1.0).coerceIn(0.0, 1.0)
    val backgroundGradient = keyboard.optJSONArray("backgroundGradient")
        ?.takeIf { it.length() in 2..3 }
        ?.let { stops -> IntArray(stops.length()) { stops.getJSONObject(it).toKeytaoColor().toArgb() } }
    val backgroundGradientAngle = keyboard.optDouble("backgroundGradientAngle", 180.0)
    val candidateBar = mobile.getJSONObject("candidateBar")
    val hasLiquidMaterial = candidateBar.optString("material") == "liquid"
    val toolbar = keyboard.getJSONObject("toolbar")
    val floating = keyboard.getJSONObject("floating")
    val key = keyboard.getJSONObject("key").let {
        KeytaoKeyStyle(it, fontFamily, hasPressFx && it.hasPressMotionFields())
    }
    val isDark = mobile.getBoolean("isDark")
    val uiColorScheme = ui.getString("colorScheme")
    val accentColor = ui.optJSONObject("accentColor")?.toKeytaoColor()
        ?: candidateBar.themeColor("selectedLabelColor")
    val panelBackground = keyboard.themeColor("background")
    val panelBorder = key.borderColor
    val keyBackground = key.background
    val keyPressedBackground = key.pressedBackground
    val keySelectedBackground = keyboard.getJSONObject("keyStates").getJSONObject("selected").themeColor("background")
    val keyForeground = key.foreground
    val keySelectedForeground = keyboard.getJSONObject("keyStates").getJSONObject("selected").themeColor("foreground")
    val labelColor = candidateBar.themeColor("labelColor")
    val selectedLabelColor = candidateBar.themeColor("selectedLabelColor")
    val commentColor = candidateBar.themeColor("commentColor")
    val selectedCommentColor = candidateBar.themeColor("selectedCommentColor")
    val candidateBackground = candidateBar.themeColor("itemBackground")
    val candidateBorderColor = candidateBar.themeColor("borderColor")
    val candidateSelectedBorderColor = candidateBar.themeColor("selectedBorderColor")
    val candidateSelectedIndicatorColor = candidateBar.optJSONObject("selectedIndicatorColor")
        ?.toKeytaoColor()
    val candidateBorderWidthDp = candidateBar.getDouble("borderWidth").toFloat()
    val candidateSelectedBorderWidthDp = candidateBar.getDouble("selectedBorderWidth").toFloat()
    val candidateCornerRadiusDp = candidateBar.getDouble("cornerRadius").toFloat()
    val candidatePaddingXDp = candidateBar.getDouble("paddingX").toFloat()
    val candidateInlineGapDp = candidateBar.getDouble("inlineGap").toFloat()
    val candidateSelectedBackground = candidateBar.themeColor("selectedBackground")
    val candidateSelectedForeground = candidateBar.themeColor("selectedForeground")
    val candidateForeground = candidateBar.themeColor("foreground")
    val typeface = themeTypeface(font.getString("weight"), fontFamily)
    val panelCornerRadiusDp = key.cornerRadius
    val keyCornerRadiusDp = key.cornerRadius
    val modeHintChineseText = modeHint.getString("chineseText")
    val modeHintEnglishText = modeHint.getString("englishText")
    val candidateFontScale = candidateBar.getDouble("fontScale").toFloat()
    val candidateSelectedGradient = candidateBar.themeGradient("selectedBackground")
    val candidateSeparatorColor = candidateBar.optJSONObject("separatorColor")?.toKeytaoColor()
    private val candidateLabelSuffix = candidateBar.optString("labelSuffix").takeIf { candidateBar.has("labelSuffix") }
    private val panelLabelSuffix = root.getJSONObject("candidate").optString("labelSuffix")
    val candidateLabelFontSize = candidateBar.optDouble("labelFontSize", 14.0).toFloat()
    val keyInsetXDp = keyboard.clampedFloat("keyInsetX", 0.0, 4.0)
    val keyInsetYDp = keyboard.clampedFloat("keyInsetY", 0.0, 4.0)
    val enterIcon = keyboard.optBoolean("enterIcon")
    internal val bubble = keyboard.optJSONObject("bubble")?.let { runCatching { KeytaoBubble(it) }.getOrNull() }
    val candidateCommentFontSize = candidateBar.optDouble("commentFontSize").toFloat()
        .takeIf { it.isFinite() && it > 0f }
    val showComment = candidateBar.getBoolean("showComment")
    val commentBelow = candidateBar.optString("commentPosition") == "below"

    /** The label of a candidate in the bar. The runtime builds it for the panel of a desktop. */
    fun candidateLabel(label: String): String =
        candidateLabelSuffix?.let { label.removeSuffix(panelLabelSuffix) + it } ?: label

    fun candidateLabel(index: Int): String = "${index + 1}${candidateLabelSuffix ?: "."}"

    private data class KeyStyleCacheKey(
        var type: String,
        var accent: Boolean,
        var selected: Boolean,
        var shiftOn: Boolean,
        var group: KeyGroupStyle? = null,
        var row: Int? = null,
        var id: String? = null,
        var functionFallback: Boolean = false,
    )

    private val keyStyleCache = mutableMapOf<KeyStyleCacheKey, KeytaoKeyStyle>()
    private val keyGradientShaders = HashMap<List<Int>, LinearGradient>()
    private val functionCommands: Set<String> = parseFunctionCommands(keyboard)
    private val keyRowStyles = keyboard.optJSONObject("keyRows")?.let { rows -> Array(8) { rows.optJSONObject(it.toString()) } }
    private val keyIdStyles = keyboard.optJSONObject("keyIds")
    private val pressFxLookupKey = if (hasPressFx) KeyStyleCacheKey("", false, false, false) else null

    fun keyStyle(
        type: String,
        accent: Boolean,
        selected: Boolean,
        shiftOn: Boolean,
        group: KeyGroupStyle? = null,
        row: Int? = null,
        id: String? = null,
        functionFallback: Boolean = false,
    ): KeytaoKeyStyle {
        // D11: rows tint the keyIds domain only (one a-z or 0-9), never function keys.
        val function = functionFallback || type in functionCommands
        val rowStyle = if (
            row != null && id != null && id.length == 1 && (id[0] in 'a'..'z' || id[0] in '0'..'9') &&
            !function
        ) keyRowStyles?.getOrNull(row) else null
        val idStyle = if (id != null) keyIdStyles?.optJSONObject(id) else null
        val rowKey = row.takeIf { rowStyle != null }
        val idKey = id.takeIf { idStyle != null }
        val lookup = pressFxLookupKey
        val cacheKey = if (lookup == null) {
            KeyStyleCacheKey(
                type,
                accent,
                selected,
                shiftOn,
                row = rowKey,
                id = idKey,
                functionFallback = functionFallback,
            )
        } else {
            lookup.type = type
            lookup.accent = accent
            lookup.selected = selected
            lookup.shiftOn = shiftOn
            lookup.group = group
            lookup.row = rowKey
            lookup.id = idKey
            lookup.functionFallback = functionFallback
            keyStyleCache[lookup]?.let { return it }
            // Only the lookup key is mutable after insertion.
            lookup.copy()
        }
        return keyStyleCache.getOrPut(cacheKey) {
            val style = JSONObject(keyboard.getJSONObject("key").toString())
            fun overlay(source: JSONObject, colorsOnly: Boolean = false) {
                source.keys().forEach { field ->
                    if (!colorsOnly ||
                        (source.opt(field) is JSONObject && (!hasPressFx || field !in pressMotionFields)) ||
                        field == "backgroundGradient" || field == "backgroundGradientAngle"
                    ) {
                        style.put(field, if (hasPressFx) source.opt(field) else source.get(field))
                    }
                }
            }
            val types = keyboard.getJSONObject("keyTypes")
            val classes = keyboard.getJSONObject("keyClasses")
            val states = keyboard.getJSONObject("keyStates")
            overlay(types.getJSONObject(if (function) "function" else "character"))
            rowStyle?.let { overlay(it, colorsOnly = true) }
            if (type in setOf("space", "enter", "backspace", "shift")) overlay(types.getJSONObject(type))
            if (accent) overlay(classes.getJSONObject("accent"))
            idStyle?.let { overlay(it, colorsOnly = true) }
            if (selected) {
                val state = states.getJSONObject("selected")
                overlay(state, colorsOnly = true)
                if (function || accent) style.put("background", state.getJSONObject("softBackground"))
            }
            if (shiftOn && type == "shift") overlay(states.getJSONObject("shiftOn"), colorsOnly = true)
            val parsed = KeytaoKeyStyle(style, fontFamily, hasPressFx && style.hasPressMotionFields())
            val stops = parsed.backgroundGradient
            val resolved = if (stops == null) parsed else parsed.copy(
                backgroundGradientShader = keyGradientShaders.getOrPut(stops.asList()) {
                    LinearGradient(0f, -0.5f, 0f, 0.5f, stops, null, Shader.TileMode.CLAMP)
                },
            )
            if (hasPressFx && group != null) resolved.withGroupStyle(group, backgroundOpacity) else resolved
        }
    }

    companion object {
        private fun parseFunctionCommands(keyboard: JSONObject): Set<String> {
            val array = keyboard.optJSONArray("functionCommands")
                ?: return defaultTheme?.functionCommands ?: emptySet()
            return buildSet(array.length()) {
                for (i in 0 until array.length()) {
                    array.optString(i).takeIf { it.isNotEmpty() }?.let(::add)
                }
            }
        }

        private var bundledDefault: String? = null
        private var defaultTheme: KeytaoImeTheme? = null
        private val fontLoadGate = KeytaoFontLoadGate()

        fun loadDefault(context: Context) {
            if (bundledDefault == null) bundledDefault = context.assets.open("keytao-default-theme.json").bufferedReader().use { it.readText() }
        }

        fun fallback(context: Context): KeytaoImeTheme {
            defaultTheme?.let { return it }
            loadDefault(context)
            val resolved = KeytaoNativeBridge.resolveThemeJson(null, null, null)
                ?.let { runCatching { KeytaoImeTheme(JSONObject(it), context) }.getOrNull() }
            return (resolved ?: KeytaoImeTheme(JSONObject(bundledDefault
                ?: error("The bundled theme has not been loaded")), context)).also { defaultTheme = it }
        }

        fun fromJson(
            json: String?,
            context: Context,
            fontsDirSignature: String = "-",
            reloadStamp: String = "-",
        ): KeytaoImeTheme = runCatching {
            KeytaoImeTheme(
                JSONObject(json ?: error("Theme resolution failed")),
                context,
                fontsDirSignature = fontsDirSignature,
                reloadStamp = reloadStamp,
            )
        }.getOrElse {
            KeytaoRuntimeLog.event("error", "theme_resolve_failed")
            fallback(context)
        }
    }
}

object KeytaoSystemPalette {
    private var synced = false
    private var lastReading: String? = null

    private fun read(context: Context): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null
        val shades = mapOf(
            "accent1_0" to android.R.color.system_accent1_0,
            "accent1_100" to android.R.color.system_accent1_100,
            "accent1_200" to android.R.color.system_accent1_200,
            "accent1_300" to android.R.color.system_accent1_300,
            "accent1_600" to android.R.color.system_accent1_600,
            "accent1_700" to android.R.color.system_accent1_700,
            "accent1_800" to android.R.color.system_accent1_800,
            "accent2_100" to android.R.color.system_accent2_100,
            "accent2_700" to android.R.color.system_accent2_700,
            "neutral1_10" to android.R.color.system_neutral1_10,
            "neutral1_50" to android.R.color.system_neutral1_50,
            "neutral1_100" to android.R.color.system_neutral1_100,
            "neutral1_700" to android.R.color.system_neutral1_700,
            "neutral1_800" to android.R.color.system_neutral1_800,
            "neutral1_900" to android.R.color.system_neutral1_900,
            "neutral2_200" to android.R.color.system_neutral2_200,
            "neutral2_700" to android.R.color.system_neutral2_700,
        )
        val palette = JSONObject()
        for ((key, id) in shades) {
            val color = context.getColor(id)
            palette.put(key, KeytaoColor(Color.red(color), Color.green(color), Color.blue(color)).toHex())
        }
        return palette.toString()
    }

    @Synchronized
    fun hasPaletteChanged(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return false
        val reading = runCatching { read(context) }.getOrElse { return false }
        return !synced || reading != lastReading
    }

    @Synchronized
    fun sync(context: Context): Boolean {
        val path = KeytaoAndroidPaths.themeFileOrNull(context) ?: return false
        val reading = runCatching { read(context) }.getOrElse { return false }
        if (synced && reading == lastReading) return false
        // Unchanged resources in this process must not overwrite a newer palette from another process.
        lastReading = reading
        synced = true
        return KeytaoNativeBridge.syncSystemPalette(path.absolutePath, reading)
    }
}

internal class KeytaoSystemFontWarmCoordinator(
    private val submit: (() -> Unit) -> Unit,
) {
    private val inFlight = AtomicBoolean(false)

    fun trigger(warm: () -> Boolean, onCompleted: (Boolean) -> Unit): Boolean {
        if (!inFlight.compareAndSet(false, true)) return false
        try {
            submit {
                var rebuilt = false
                try {
                    rebuilt = runCatching(warm).getOrDefault(false)
                } finally {
                    inFlight.set(false)
                }
                onCompleted(rebuilt)
            }
            return true
        } catch (_: Throwable) {
            inFlight.set(false)
            return false
        }
    }
}

object KeytaoSystemFontCache {
    private const val cacheFileName = "keytao-system-fonts-v2.json"
    private val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "keytao-font-cache").apply { isDaemon = true }
    }
    private val coordinator = KeytaoSystemFontWarmCoordinator { task -> executor.execute(task) }
    @Volatile
    private var lastConfigured: Triple<String, String, Boolean>? = null

    fun cacheFile(context: Context): File =
        File(context.applicationContext.cacheDir, cacheFileName)

    fun configure(context: Context, nonBlocking: Boolean) {
        val path = cacheFile(context).absolutePath
        val fingerprint = Build.FINGERPRINT.orEmpty()
        val key = Triple(path, fingerprint, nonBlocking)
        if (lastConfigured == key) return
        if (!KeytaoNativeBridge.loaded) return
        KeytaoNativeBridge.configureSystemFontCache(path, fingerprint, nonBlocking)
        lastConfigured = key
    }

    /** Fill or refresh the shared system font cache off the UI thread at App start. */
    fun warmAppAsync(context: Context) {
        val appContext = context.applicationContext
        coordinator.trigger(
            warm = {
                configure(appContext, nonBlocking = false)
                KeytaoNativeBridge.warmSystemFontCache()
            },
            onCompleted = {},
        )
    }

    /** Fill or refresh the shared system font cache off the IME UI thread after a miss. */
    fun warmImeAsync(context: Context, onCompleted: () -> Unit) {
        val appContext = context.applicationContext
        coordinator.trigger(
            warm = {
                configure(appContext, nonBlocking = true)
                KeytaoNativeBridge.warmSystemFontCache()
            },
            onCompleted = { onCompleted() },
        )
    }
}

object KeytaoThemeResolver {
    private val cache = KeytaoThemeCache<KeytaoImeTheme>()
    private var cachedSystemScheme: String? = null
    private var cachedAssetSignature: String? = null
    @Volatile
    private var imeNonBlocking = false
    @Volatile
    private var onSystemFontCacheWarmed: (() -> Unit)? = null

    fun configureImeFontCache(onWarmed: () -> Unit) {
        imeNonBlocking = true
        onSystemFontCacheWarmed = onWarmed
    }

    fun clearImeFontCacheCallback() {
        onSystemFontCacheWarmed = null
    }

    /**
     * Fast-path returning the already-resolved theme without touching FUSE when the
     * caller knows no watched theme/reload files have changed and both day/night mode
     * and the Material You dynamic palette match.
     */
    @Synchronized
    fun cachedForCurrentSchemeOrNull(context: Context): KeytaoImeTheme? {
        val scheme = systemColorScheme(context)
        if (cachedSystemScheme != scheme) return null
        if (KeytaoSystemPalette.hasPaletteChanged(context)) return null
        return cache.lastValue()
    }

    @Synchronized
    fun resolve(context: Context): KeytaoImeTheme {
        val userTheme = KeytaoAndroidPaths.themeFileOrNull(context)
        return resolveLocked(context, userTheme, themeReloadStampSignature(userTheme?.parentFile))
    }

    @Synchronized
    fun resolve(context: Context, reloadStamp: String?): KeytaoImeTheme {
        val userTheme = KeytaoAndroidPaths.themeFileOrNull(context)
        return resolveLocked(context, userTheme, effectiveReloadStamp(userTheme?.parentFile, reloadStamp))
    }

    @Synchronized
    fun isStale(context: Context, reloadStamp: String?): Boolean {
        if (KeytaoSystemPalette.sync(context)) return true
        val userTheme = KeytaoAndroidPaths.themeFileOrNull(context)
        val userRoot = userTheme?.parentFile
        val fontsDir = userRoot?.let { File(it, "fonts") }
        val stamp = effectiveReloadStamp(userRoot, reloadStamp)
        val paletteFile = userRoot?.let { File(it, "themes/.system-palette.json") }
        val signature = themeCacheSignature(userTheme, fontsDir, stamp, systemColorScheme(context), paletteFile)
        if (cache.isStale(signature)) return true
        val cached = cache.lastValue() ?: return true
        val assetSig = activeThemeAssetSignature(userRoot, cached)
        return assetSig != cachedAssetSignature
    }

    private fun activeThemeAssetSignature(userRoot: File?, theme: KeytaoImeTheme?): String {
        val effectiveFile = theme?.effectiveFontFilePath?.let(::File)
        val bgFile = KeyboardBackgroundImage.file(userRoot, theme?.backgroundImageId)
        return "${fileSignature(effectiveFile)}|${fileSignature(bgFile)}"
    }

    private fun resolveLocked(context: Context, userTheme: File?, reloadStamp: String): KeytaoImeTheme {
        KeytaoSystemPalette.sync(context)
        KeytaoImeTheme.loadDefault(context)
        val userRoot = userTheme?.parentFile
        val fontsDir = userRoot?.let { File(it, "fonts") }
        val fontsDirSig = directoryMtimeSignature(fontsDir)
        val scheme = systemColorScheme(context)
        val paletteFile = userRoot?.let { File(it, "themes/.system-palette.json") }
        val signature = themeCacheSignature(userTheme, fontsDirSig, reloadStamp, scheme, paletteFile)
        cache.getIfMatching(signature)?.let { cached ->
            val assetSig = activeThemeAssetSignature(userRoot, cached)
            if (assetSig == cachedAssetSignature) return cached
        }
        KeytaoSystemFontCache.configure(context, nonBlocking = imeNonBlocking)
        val resolvedJson = KeytaoNativeBridge.resolveThemeJson(null, userTheme?.absolutePath, scheme)
        if (imeNonBlocking && KeytaoNativeBridge.takeSystemFontCacheNeedsWarm()) {
            KeytaoSystemFontCache.warmImeAsync(context) {
                onSystemFontCacheWarmed?.invoke()
            }
        }
        if (resolvedJson == null && (userTheme?.isFile == true || userTheme == null)) {
            cache.lastValue()?.let { return it }
            return KeytaoImeTheme.fromJson(
                null,
                context,
                fontsDirSignature = fontsDirSig,
                reloadStamp = reloadStamp,
            )
        }
        val theme = KeytaoImeTheme.fromJson(
            resolvedJson,
            context,
            fontsDirSignature = fontsDirSig,
            reloadStamp = reloadStamp,
        )
        val effectiveFile = theme.effectiveFontFilePath?.let(::File)
        val bgFile = KeyboardBackgroundImage.file(userRoot, theme.backgroundImageId)
        val assetSig = "${fileSignature(effectiveFile)}|${fileSignature(bgFile)}"
        cache.put(signature, theme)
        cachedSystemScheme = scheme
        cachedAssetSignature = assetSig
        return theme
    }

    @Synchronized
    fun invalidate() {
        cache.invalidate()
        cachedSystemScheme = null
        cachedAssetSignature = null
    }

    private fun effectiveReloadStamp(userRoot: File?, reloadStamp: String?): String = when {
        reloadStamp != null -> reloadStamp
        userRoot == null -> "-"
        KeytaoNativeBridge.loaded -> "-"
        else -> fileSignature(File(userRoot, "keytao-ime.reload"))
    }

    private fun systemColorScheme(context: Context): String {
        val nightMode = context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK
        return if (nightMode == Configuration.UI_MODE_NIGHT_YES) "dark" else "light"
    }
}

internal data class KeytaoFontLoadKey(
    val path: String,
    val index: Int,
    val fontsDirSignature: String,
    val reloadStamp: String,
)

internal class KeytaoFontLoadGate {
    private var failedKey: KeytaoFontLoadKey? = null

    @Synchronized
    fun <T : Any> load(key: KeytaoFontLoadKey, loader: (String, Int) -> T?): T? {
        if (failedKey == key) return null
        val loaded = runCatching { loader(key.path, key.index) }.getOrNull()
        failedKey = if (loaded == null) key else null
        return loaded
    }

    @Synchronized
    fun clear() {
        failedKey = null
    }
}

internal class KeytaoThemeCache<T : Any> {
    private var cachedSignature: String? = null
    private var cachedValue: T? = null

    @Synchronized
    fun isStale(signature: String): Boolean = cachedValue == null || signature != cachedSignature

    @Synchronized
    fun getIfMatching(signature: String): T? = cachedValue?.takeIf { signature == cachedSignature }

    @Synchronized
    fun lastValue(): T? = cachedValue

    @Synchronized
    fun put(signature: String, value: T) {
        cachedSignature = signature
        cachedValue = value
    }

    @Synchronized
    fun getOrLoad(signature: String, load: () -> T): T {
        cachedValue?.let { if (signature == cachedSignature) return it }
        cachedSignature = null
        cachedValue = null
        val loaded = load()
        cachedSignature = signature
        cachedValue = loaded
        return loaded
    }

    @Synchronized
    fun invalidate() {
        cachedSignature = null
        cachedValue = null
    }
}

internal fun shouldRefreshThemeOnAvailability(
    recovered: Boolean,
    stampChanged: Boolean,
    themeStale: Boolean,
): Boolean = recovered || stampChanged || themeStale

internal fun shouldApplyLiveTheme(
    recovered: Boolean,
    viewHasSameTheme: Boolean,
): Boolean = recovered || !viewHasSameTheme

internal fun themeReloadStampSignature(userRoot: File?): String {
    if (userRoot == null) return "-"
    if (KeytaoNativeBridge.loaded) {
        return KeytaoNativeBridge.reloadStampSignature(userRoot.absolutePath) ?: "-"
    }
    return fileSignature(File(userRoot, "keytao-ime.reload"))
}

internal fun themeCacheSignature(
    userTheme: File?,
    fontsDirSignature: String,
    reloadStamp: String?,
    scheme: String,
    systemPaletteFile: File? = null,
): String = "${fileSignature(userTheme)}|$fontsDirSignature|${reloadStamp ?: "-"}|$scheme|${fileSignature(systemPaletteFile)}"

internal fun themeCacheSignature(
    userTheme: File?,
    fontsDir: File?,
    reloadStamp: String?,
    scheme: String,
    systemPaletteFile: File? = null,
): String = themeCacheSignature(userTheme, directoryMtimeSignature(fontsDir), reloadStamp, scheme, systemPaletteFile)

@Volatile
internal var keytaoFileStatObserver: ((String) -> Unit)? = null

internal fun directoryIdentitySignature(file: File?): String {
    if (file == null) return "-"
    val path = file.absolutePath
    keytaoFileStatObserver?.invoke(path)
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
        return runCatching {
            val st = Os.stat(path)
            "$path:${st.st_dev}:${st.st_ino}"
        }.getOrDefault("$path:-")
    }
    if (!file.exists()) return "$path:-"
    return runCatching {
        val attrs = java.nio.file.Files.readAttributes(file.toPath(), "unix:dev,ino")
        "$path:${attrs["dev"]}:${attrs["ino"]}"
    }.getOrElse {
        "$path:exists"
    }
}

internal fun singleNodeStatSignature(file: File?): String {
    if (file == null) return "-"
    val path = file.absolutePath
    keytaoFileStatObserver?.invoke(path)
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
        return runCatching {
            val st = Os.stat(path)
            "$path:${st.st_dev}:${st.st_ino}:${st.st_size}:${st.st_mtim.tv_sec}:${st.st_mtim.tv_nsec}:${st.st_ctim.tv_sec}:${st.st_ctim.tv_nsec}"
        }.getOrDefault("$path:-")
    }
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
        return runCatching {
            val st = Os.stat(path)
            "$path:${st.st_dev}:${st.st_ino}:${st.st_size}:${st.st_mtime}:${st.st_ctime}"
        }.getOrDefault("$path:-")
    }
    if (!file.exists()) return "$path:-"
    return runCatching {
        val attrs = java.nio.file.Files.readAttributes(
            file.toPath(),
            "unix:dev,ino,size,lastModifiedTime,ctime",
        )
        val mtime = (attrs["lastModifiedTime"] as? java.nio.file.attribute.FileTime)?.toInstant()
        val ctime = (attrs["ctime"] as? java.nio.file.attribute.FileTime)?.toInstant()
        "$path:${attrs["dev"]}:${attrs["ino"]}:${attrs["size"]}:${mtime?.epochSecond ?: 0}:${mtime?.nano ?: 0}:${ctime?.epochSecond ?: 0}:${ctime?.nano ?: 0}"
    }.getOrElse {
        "$path:${file.length()}:${file.lastModified()}"
    }
}

internal fun directoryMtimeSignature(dir: File?): String {
    if (dir == null) return "-"
    val path = dir.absolutePath
    val dirSig = singleNodeStatSignature(dir)
    if (dirSig.endsWith(":-") || !dir.isDirectory) return "$path:-"
    val children = dir.listFiles() ?: return dirSig
    if (children.isEmpty()) return dirSig
    children.sortBy { it.name }
    return buildString {
        append(dirSig)
        val limit = minOf(children.size, 64)
        for (i in 0 until limit) {
            val child = children[i]
            if (child.isFile) {
                append('|').append(singleNodeStatSignature(child))
            }
        }
    }
}

internal fun fileSignature(file: java.io.File?): String {
    if (file == null) return "-"
    val path = file.absolutePath
    if (!file.isFile) {
        keytaoFileStatObserver?.invoke(path)
        return "$path:-"
    }
    return singleNodeStatSignature(file)
}
