package ink.rea.keytao_app

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Handler
import android.os.Looper
import android.text.TextUtils
import android.view.Gravity
import android.view.View
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import org.json.JSONObject
import java.util.concurrent.ExecutorService
import java.util.concurrent.Future
import kotlin.math.max
import kotlin.math.roundToInt

internal data class AiSource(
    val text: String,
    val selected: Boolean,
    val before: String,
    val after: String,
    val selectionStart: Int,
    val selectionEnd: Int,
)

internal fun latestAiSentence(before: String): String {
    val content = before.trimEnd()
    // Keep terminal punctuation and spaces so replacement deletes the exact suffix.
    val sentence = content.trimEnd { it in "。！？!?；;." }
    val boundary = sentence.indexOfLast { it in "。！？!?；;.\n\r" }
    val start = (boundary + 1 until content.length).firstOrNull { !content[it].isWhitespace() }
        ?: return ""
    return before.substring(start)
}

internal class KeytaoAiPanel(
    context: Context,
    private val executor: ExecutorService,
    private val capture: () -> AiSource?,
    private val write: (AiSource, String, Boolean) -> Boolean,
    private val onModeChanged: () -> Unit,
    private val openSubscription: (String) -> Unit,
    private val close: () -> Unit,
    private val onLoadingChanged: (Boolean) -> Unit = {},
) : LinearLayout(context) {
    private data class LanguageOption(val code: String, val name: String, val shortLabel: String)
    private data class Palette(
        val panelBg: Int,
        val liveBarBg: Int,
        val cardBg: Int,
        val cardBorder: Int,
        val cardBorderWidthPx: Int,
        val segmentBg: Int,
        val segmentBorder: Int,
        val foreground: Int,
        val muted: Int,
        val buttonBg: Int,
        val buttonFg: Int,
        val buttonBorder: Int,
        val buttonBorderWidthPx: Int,
        val accentBg: Int,
        val accentFg: Int,
        val accentBorder: Int,
        val accentSparkle: Int,
        val softAccentBg: Int,
        val softAccentFg: Int,
        val softAccentBorder: Int,
        val hairline: Int,
        val buttonRadiusPx: Float,
        val cardRadiusPx: Float,
    )

    private val handler = Handler(Looper.getMainLooper())
    private val languages = listOf(
        LanguageOption("en", "英语", "EN"),
        LanguageOption("zh", "中文", "中文"),
        LanguageOption("ja", "日语", "日语"),
        LanguageOption("ko", "韩语", "韩语"),
        LanguageOption("fr", "法语", "法语"),
        LanguageOption("de", "德语", "德语"),
        LanguageOption("es", "西班牙语", "西语"),
        LanguageOption("ru", "俄语", "俄语"),
    )
    private val styles = linkedMapOf(
        "natural" to "自然", "formal" to "正式", "concise" to "精简", "friendly" to "友好",
    )
    private var theme = KeytaoImeTheme.fallback(context)
    private var bottomInsetPx = 0
    private var translate = false
    private var target = "en"
    private var style = "natural"
    private var source: AiSource? = null
    private var result: String? = null
    private var detected = ""
    private var loading = false
    private var copied = false
    private var status = ""
    private var subscription: Pair<String, String>? = null
    private var generation = 0
    private var request: Future<*>? = null
    private val refresh = Runnable { load(force = false) }
    private val resetCopied = Runnable {
        copied = false
        render()
    }
    var live = false
        private set

    init {
        orientation = VERTICAL
        isClickable = true
    }

    fun open() = load()

    fun updateTheme(value: KeytaoImeTheme) {
        if (theme == value) return
        theme = value
        render()
    }

    fun updateBottomInset(insetPx: Int) {
        val next = insetPx.coerceAtLeast(0)
        if (bottomInsetPx == next) return
        bottomInsetPx = next
        if (!live) render()
    }

    fun editorChanged() {
        if (!live) return
        handler.removeCallbacks(refresh)
        handler.postDelayed(refresh, 550)
    }

    private fun setLoading(active: Boolean) {
        if (loading == active) return
        loading = active
        onLoadingChanged(active)
    }

    fun cancel() {
        generation++
        setLoading(false)
        handler.removeCallbacks(refresh)
        handler.removeCallbacks(resetCopied)
        request?.cancel(true)
    }

    private fun targetOption() = languages.firstOrNull { it.code == target } ?: languages.first()
    private fun styleName() = styles[style] ?: "自然"

    private fun load(force: Boolean = true) {
        val next = capture()
        if (!force && next == source) return
        cancel()
        source = next
        result = null
        detected = ""
        copied = false
        subscription = null
        if (next == null) {
            setLoading(false)
            status = if (live) {
                if (translate) "输入内容自动译为${targetOption().name}…" else "输入内容自动生成${styleName()}润色建议…"
            } else {
                "先在输入框选中文字，或输入一句话后再使用 AI"
            }
            render()
            return
        }
        setLoading(true)
        status = if (translate) "正在译为${targetOption().name}…" else "正在生成${styleName()}润色建议…"
        render()
        val payload = JSONObject()
            .put("mode", if (translate) "translate" else "polish")
            .put("text", next.text)
            .put(if (translate) "targetLang" else "style", if (translate) target else style)
            .toString()
        val dataDir = KeytaoAndroidPaths.appDataDir(context).absolutePath
        val revision = generation
        request = executor.submit {
            val response = runCatching {
                if (!KeytaoNativeBridge.loaded) null
                else KeytaoNativeBridge.nativeAiTransform(dataDir, payload)?.let(::JSONObject)
            }.getOrNull()
            handler.post {
                if (generation != revision) return@post
                setLoading(false)
                val data = response?.takeIf { it.optBoolean("ok") }?.optJSONObject("data")
                val rawResult = data?.optString("result")?.trim()?.takeIf { it.isNotBlank() }
                val unchangedPolish = live && !translate && rawResult != null && rawResult == next.text.trim()
                result = if (unchangedPolish) null else rawResult
                detected = data?.optString("detectedLang").orEmpty()
                status = when {
                    unchangedPolish -> "当前表达已很通顺，无需修改"
                    result != null -> ""
                    else -> response?.optString("error")?.takeIf { it.isNotBlank() } ?: "处理失败，请重试"
                }
                val code = response?.optString("code").orEmpty()
                val guidance = when (code) {
                    "AUTH_REQUIRED" -> "请先登录 KeyTao App" to "前往登录"
                    "UPGRADE_REQUIRED" -> (response?.optString("error")?.takeIf { it.isNotBlank() }
                        ?: "当前版本过旧，请升级至最新版 KeyTao App") to "前往更新"
                    "TRIAL_AVAILABLE" -> "可免费开启 3 天体验" to "开启 3 天试用"
                    "TRIAL_EXHAUSTED" -> "体验用量已用完" to "继续订阅使用"
                    "TRIAL_EXPIRED" -> "3 天免费体验已结束" to "继续订阅使用"
                    "SUBSCRIPTION_REQUIRED" -> "AI 订阅未开通或已到期" to "前往订阅"
                    "DAILY_QUOTA_EXCEEDED" -> "今日 AI 额度已用完" to "升级额度"
                    "MONTHLY_QUOTA_EXCEEDED" -> "当前周期 AI 额度已用完" to "升级额度"
                    else -> null
                }
                if (result == null && guidance != null) {
                    status = guidance.first
                    subscription = guidance.second to code
                }
                render()
            }
        }
    }

    private fun apply(replace: Boolean) {
        val original = source ?: return
        val output = result ?: return
        if (write(original, output, replace)) {
            close()
        } else {
            cancel()
            result = null
            status = "编辑位置已变化，请重试"
            render()
        }
    }

    private fun copyOutput() {
        val output = result?.takeIf { it.isNotBlank() } ?: return
        val manager = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
        manager.setPrimaryClip(ClipData.newPlainText("KeyTao AI", output))
        copied = true
        handler.removeCallbacks(resetCopied)
        render()
        handler.postDelayed(resetCopied, 1500)
    }

    private fun setLiveMode(enabled: Boolean) {
        live = enabled
        onModeChanged()
        if (enabled) {
            load()
        } else {
            render()
        }
    }

    private fun palette(): Palette {
        fun toRgba(argb: Int) = KeytaoRgba(Color.red(argb), Color.green(argb), Color.blue(argb), Color.alpha(argb))
        fun KeytaoRgba.toArgb() = Color.argb(alpha, red, green, blue)
        fun KeytaoColor.toRgba() = KeytaoRgba(red, green, blue, alpha)
        fun optColor(json: JSONObject, key: String): KeytaoRgba? =
            json.optJSONObject(key)?.let(::optThemeColor)?.let(::toRgba)

        val fallbackBase = if (theme.isDark) KeytaoRgba(28, 30, 38) else KeytaoRgba(236, 239, 244)
        val keyboardBase = KeytaoColorMath.compositeOver(theme.panelBackground.toRgba(), fallbackBase)
        val pageColor = optColor(theme.keyboard, "pageBackground") ?: keyboardBase
        val pageBase = KeytaoColorMath.compositeOver(pageColor, keyboardBase)
        val toolbarBg = optColor(theme.toolbar, "background")?.takeIf { it.alpha > 0 }
        val barBg = optColor(theme.candidateBar, "background")?.takeIf { it.alpha > 0 }
        val liveBase = KeytaoColorMath.compositeOver(toolbarBg ?: barBg ?: keyboardBase, keyboardBase)
        val cardBase = KeytaoColorMath.compositeOver(theme.keyBackground.toRgba(), pageBase)

        val toolbarBtnBg = optColor(theme.toolbar, "buttonBackground")?.takeIf { it.alpha > 0 }
        val rawButtonBg = toolbarBtnBg
            ?: theme.candidateBackground.toRgba().takeIf { it.alpha > 0 }
            ?: theme.keyBackground.toRgba()
        val buttonBase = KeytaoColorMath.compositeOver(rawButtonBg, pageBase)

        val toolbarFg = optColor(theme.toolbar, "foreground")?.takeIf { it.alpha > 0 }
        val preferredFg = toolbarFg
            ?: theme.candidateForeground.toRgba().takeIf { it.alpha > 0 }
            ?: theme.keyForeground.toRgba()
        val fgRgba = KeytaoColorMath.readableForeground(
            preferred = preferredFg,
            over = cardBase,
            fallbacks = listOf(theme.candidateForeground.toRgba(), theme.keyForeground.toRgba()),
            minRatio = 4.5,
        )
        val buttonFgRgba = KeytaoColorMath.readableForeground(
            preferred = preferredFg,
            over = buttonBase,
            fallbacks = listOf(theme.candidateForeground.toRgba(), theme.keyForeground.toRgba(), fgRgba),
            minRatio = 4.5,
        )
        val rawMuted = theme.commentColor.toRgba().takeIf { it.alpha > 0 }
            ?: theme.key.hintForeground.toRgba().takeIf { it.alpha > 0 }
            ?: fgRgba.copy(alpha = 158)
        val mutedRgba = KeytaoColorMath.readableForeground(
            preferred = rawMuted,
            over = cardBase,
            fallbacks = listOf(theme.key.hintForeground.toRgba(), fgRgba.copy(alpha = 178), fgRgba),
            minRatio = 3.0,
        )

        val toolbarSelectedBg = optColor(theme.toolbar, "selectedBackground")?.takeIf { it.alpha > 0 }
        val toolbarActiveBg = optColor(theme.toolbar, "activeBackground")?.takeIf { it.alpha > 0 }
        val toolbarActiveBorder = optColor(theme.toolbar, "activeBorderColor")?.takeIf { it.alpha > 0 }
        val rawAccentBg = toolbarSelectedBg
            ?: theme.candidateSelectedBackground.toRgba().takeIf { it.alpha > 0 }
            ?: theme.accentColor.toRgba().takeIf { it.alpha > 0 }
            ?: toolbarActiveBg
            ?: theme.keyPressedBackground.toRgba()
        val accentBase = KeytaoColorMath.compositeOver(rawAccentBg, pageBase)
        val preferredAccentFg = optColor(theme.toolbar, "selectedForeground")?.takeIf { it.alpha > 0 }
            ?: theme.candidateSelectedForeground.toRgba().takeIf { it.alpha > 0 }
            ?: fgRgba
        val accentFgRgba = KeytaoColorMath.readableForeground(
            preferred = preferredAccentFg,
            over = accentBase,
            fallbacks = listOf(theme.candidateSelectedForeground.toRgba(), preferredFg, theme.keyForeground.toRgba()),
            minRatio = 4.5,
        )
        val accentBorderRgba = toolbarActiveBorder
            ?: theme.candidateSelectedBorderColor.toRgba().takeIf { it.alpha > 0 }
            ?: accentBase

        val rawSoftBg = toolbarActiveBg
            ?: rawAccentBg.copy(alpha = if (theme.isDark) 96 else 36)
        val softBase = KeytaoColorMath.compositeOver(rawSoftBg, pageBase)
        val softCandidates = listOfNotNull(
            optColor(theme.toolbar, "selectedForeground")?.takeIf { it.alpha > 0 },
            theme.accentColor.toRgba().takeIf { it.alpha > 0 },
            toolbarActiveBorder,
            theme.selectedLabelColor.toRgba().takeIf { it.alpha > 0 },
            fgRgba,
        )
        val softFgRgba = KeytaoColorMath.readableForeground(
            preferred = softCandidates.firstOrNull() ?: fgRgba,
            over = softBase,
            fallbacks = softCandidates.drop(1),
            minRatio = 4.5,
        )
        val softBorder = (toolbarActiveBorder
            ?: theme.candidateSelectedBorderColor.toRgba().takeIf { it.alpha > 0 })
            ?.toArgb()
            ?: withAlpha(softFgRgba.toArgb(), 0.28f)

        val buttonBorder = (optColor(theme.toolbar, "buttonBorderColor")?.takeIf { it.alpha > 0 }
            ?: theme.candidateBorderColor.toRgba().takeIf { it.alpha > 0 })
            ?.toArgb()
            ?: withAlpha(fgRgba.toArgb(), 0.14f)
        val cardBorder = (theme.panelBorder.toRgba().takeIf { it.alpha > 0 }
            ?: theme.candidateBorderColor.toRgba().takeIf { it.alpha > 0 })
            ?.toArgb()
            ?: withAlpha(fgRgba.toArgb(), 0.14f)

        val segmentTrackRaw = toolbarBtnBg?.copy(alpha = max(96, (toolbarBtnBg.alpha * 0.72f).roundToInt()))
            ?: fgRgba.copy(alpha = if (theme.isDark) 26 else 18)
        val segmentTrack = KeytaoColorMath.compositeOver(segmentTrackRaw, pageBase)

        val sparkleCandidates = listOfNotNull(
            theme.accentColor.toRgba().takeIf { it.alpha >= 120 },
            toolbarActiveBorder?.takeIf { it.alpha >= 120 },
            theme.candidateSelectedBorderColor.toRgba().takeIf { it.alpha >= 120 },
            theme.selectedLabelColor.toRgba().takeIf { it.alpha >= 120 },
            accentBase,
        )
        val sparkleRgba = KeytaoColorMath.readableAccent(
            candidates = sparkleCandidates,
            over = cardBase,
            fallbackForeground = fgRgba,
            minRatio = 3.0,
        )

        val hairline = if (theme.candidateBorderColor.alpha > 0) {
            withAlpha(theme.candidateBorderColor.toArgb(), max(0.22f, theme.candidateBorderColor.alpha / 255f * 0.5f))
        } else {
            withAlpha(fgRgba.toArgb(), 0.12f)
        }
        val buttonBorderWidthDp = theme.toolbar.optDouble("buttonBorderWidth", 1.0).toFloat()
        val buttonBorderWidthPx = max(1, dpF(if (buttonBorderWidthDp > 0f) buttonBorderWidthDp else 1f).roundToInt())
        val cardBorderWidthPx = max(1, dpF(if (theme.key.borderWidth > 0f) theme.key.borderWidth else 1f).roundToInt())
        val buttonRadiusDp = max(6f, theme.toolbar.optDouble("buttonCornerRadius", 8.0).toFloat())
        val cardRadiusDp = max(8f, theme.keyCornerRadiusDp)

        return Palette(
            panelBg = pageBase.toArgb(),
            liveBarBg = liveBase.toArgb(),
            cardBg = cardBase.toArgb(),
            cardBorder = cardBorder,
            cardBorderWidthPx = cardBorderWidthPx,
            segmentBg = segmentTrack.toArgb(),
            segmentBorder = buttonBorder,
            foreground = fgRgba.toArgb(),
            muted = mutedRgba.toArgb(),
            buttonBg = buttonBase.toArgb(),
            buttonFg = buttonFgRgba.toArgb(),
            buttonBorder = buttonBorder,
            buttonBorderWidthPx = buttonBorderWidthPx,
            accentBg = accentBase.toArgb(),
            accentFg = accentFgRgba.toArgb(),
            accentBorder = accentBorderRgba.toArgb(),
            accentSparkle = sparkleRgba.toArgb(),
            softAccentBg = softBase.toArgb(),
            softAccentFg = softFgRgba.toArgb(),
            softAccentBorder = softBorder,
            hairline = hairline,
            buttonRadiusPx = dpF(buttonRadiusDp),
            cardRadiusPx = dpF(cardRadiusDp),
        )
    }

    private fun render() {
        removeAllViews()
        val colors = palette()
        setBackgroundColor(if (live) colors.liveBarBg else colors.panelBg)
        if (live) {
            setPadding(0, 0, 0, 0)
            renderLiveBar(colors)
            return
        }

        setPadding(dp(10), dp(8), dp(10), dp(10) + bottomInsetPx)

        // 1. Header row: Back icon + Segmented mode switcher + Live Translate pill
        val header = row().apply {
            addView(
                iconButton(
                    KeytaoTablerIcons.CHEVRON_LEFT,
                    KeytaoTablerIcons.FALLBACK_CHEVRON_LEFT,
                    "返回键盘",
                    dp(32),
                    colors,
                ) { close() },
                LayoutParams(dp(32), dp(32)),
            )

            val segmentWrap = LinearLayout(context).apply {
                orientation = HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(dp(2), dp(2), dp(2), dp(2))
                background = roundedRect(colors.segmentBg, colors.buttonRadiusPx + dp(2), colors.segmentBorder, colors.buttonBorderWidthPx)
                addView(
                    segmentButton("润色", !translate, dp(28), colors) {
                        translate = false
                        load()
                    },
                    LayoutParams(LayoutParams.WRAP_CONTENT, dp(28)),
                )
                addView(
                    segmentButton("翻译", translate, dp(28), colors) {
                        translate = true
                        load()
                    },
                    LayoutParams(LayoutParams.WRAP_CONTENT, dp(28)).apply { marginStart = dp(2) },
                )
            }
            addView(segmentWrap, LayoutParams(LayoutParams.WRAP_CONTENT, dp(32)).apply { marginStart = dp(8) })
            addView(View(context), LayoutParams(0, 1, 1f))
            addView(
                tintedPillButton(if (translate) "边输边译" else "边输边润色", dp(32), colors) { setLiveMode(true) },
                LayoutParams(LayoutParams.WRAP_CONTENT, dp(32)),
            )
        }
        addView(header, LayoutParams(LayoutParams.MATCH_PARENT, dp(34)))

        // 2. Style / Target language horizontal strip
        val optionStrip = row()
        if (translate) {
            languages.forEachIndexed { index, option ->
                val btn = pillButton(
                    if (option.code == "en") "英语 EN" else option.name,
                    selected = option.code == target,
                    compact = true,
                    heightPx = dp(30),
                    colors = colors,
                ) {
                    target = option.code
                    load()
                }
                optionStrip.addView(btn, LayoutParams(LayoutParams.WRAP_CONTENT, dp(30)).apply {
                    if (index > 0) marginStart = dp(6)
                })
            }
        } else {
            styles.entries.forEachIndexed { index, (id, name) ->
                val btn = pillButton(
                    name,
                    selected = id == style,
                    compact = true,
                    heightPx = dp(30),
                    colors = colors,
                ) {
                    style = id
                    load()
                }
                optionStrip.addView(btn, LayoutParams(LayoutParams.WRAP_CONTENT, dp(30)).apply {
                    if (index > 0) marginStart = dp(6)
                })
            }
        }
        val optionScroll = HorizontalScrollView(context).apply {
            isHorizontalScrollBarEnabled = false
            addView(optionStrip)
        }
        addView(optionScroll, LayoutParams(LayoutParams.MATCH_PARENT, dp(32)).apply { topMargin = dp(7) })

        // 3. Structured Preview Card
        val cardContent = LinearLayout(context).apply {
            orientation = VERTICAL
            setPadding(dp(12), dp(10), dp(12), dp(10))
        }
        source?.let { src ->
            val sourceRow = row()
            val badge = KeytaoInkTextView(context).apply {
                text = if (src.selected) "选中" else "上句"
                applyInkFlowing(10.5f, Typeface.create(theme.typeface, Typeface.BOLD), extraLineGapDp = 1f)
                setTextColor(colors.softAccentFg)
                background = roundedRect(colors.softAccentBg, dpF(5f))
                setPadding(dp(6), dp(2), dp(6), dp(2))
            }
            val sourceText = KeytaoInkTextView(context).apply {
                text = src.text
                applyInkFlowing(12f, theme.typeface, extraLineGapDp = 2f)
                maxLines = 2
                ellipsize = TextUtils.TruncateAt.END
                setTextColor(colors.muted)
            }
            sourceRow.addView(badge, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
            sourceRow.addView(sourceText, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f).apply { marginStart = dp(6) })

            if (translate && detected.isNotEmpty()) {
                val detectedCode = detected.substringBefore('-').lowercase()
                val detectedName = languages.firstOrNull { it.code == detectedCode }?.name ?: detected
                val langBadge = KeytaoInkTextView(context).apply {
                    text = android.text.SpannableStringBuilder().apply {
                        append(detectedName)
                        append(' ')
                        KeytaoTablerIcons.appendInlineIcon(
                            this,
                            context,
                            KeytaoTablerIcons.ARROW_RIGHT,
                            KeytaoTablerIcons.FALLBACK_ARROW_RIGHT,
                        )
                        append(' ')
                        append(targetOption().name)
                    }
                    contentDescription = "$detectedName 译为 ${targetOption().name}"
                    applyInkFlowing(11f, theme.typeface, extraLineGapDp = 1f)
                    setTextColor(colors.muted)
                }
                sourceRow.addView(langBadge, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
                    marginStart = dp(6)
                })
            }
            cardContent.addView(sourceRow, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
            cardContent.addView(View(context).apply {
                setBackgroundColor(colors.hairline)
            }, LayoutParams(LayoutParams.MATCH_PARENT, max(1, dp(1))).apply {
                topMargin = dp(8)
                bottomMargin = dp(8)
            })
        }

        when {
            loading -> {
                val loadingRow = row()
                val spinner = ProgressBar(context).apply {
                    isIndeterminate = true
                    indeterminateTintList = ColorStateList.valueOf(colors.accentSparkle)
                }
                val loadingText = KeytaoInkTextView(context).apply {
                    text = status
                    applyInkFlowing(13.5f, theme.typeface, extraLineGapDp = 2f)
                    setTextColor(colors.muted)
                }
                loadingRow.addView(spinner, LayoutParams(dp(18), dp(18)))
                loadingRow.addView(loadingText, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
                    marginStart = dp(8)
                })
                cardContent.addView(loadingRow)
            }
            result != null -> {
                cardContent.addView(KeytaoInkTextView(context).apply {
                    text = result
                    applyInkFlowing(14.5f, Typeface.create(theme.typeface, Typeface.NORMAL), extraLineGapDp = 4f)
                    setTextColor(colors.foreground)
                })
            }
            else -> {
                cardContent.addView(KeytaoInkTextView(context).apply {
                    text = status
                    applyInkFlowing(13.5f, theme.typeface, extraLineGapDp = 2f)
                    setTextColor(colors.muted)
                })
                if (source == null && subscription == null) {
                    val quickBtn = tintedPillButton(
                        if (translate) "开启边输边译（输入即译）" else "开启边输边润色（输入即润色）",
                        dp(32),
                        colors,
                    ) { setLiveMode(true) }
                    cardContent.addView(quickBtn, LayoutParams(LayoutParams.WRAP_CONTENT, dp(32)).apply {
                        topMargin = dp(10)
                    })
                }
            }
        }

        val cardScroll = ScrollView(context).apply {
            background = roundedRect(colors.cardBg, colors.cardRadiusPx, colors.cardBorder, colors.cardBorderWidthPx)
            isVerticalScrollBarEnabled = true
            addView(cardContent, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
        }
        addView(cardScroll, LayoutParams(LayoutParams.MATCH_PARENT, 0, 1f).apply {
            topMargin = dp(8)
            bottomMargin = dp(8)
        })

        // 4. Bottom Action Bar
        val actionsRow = row()
        val sub = subscription
        if (sub != null) {
            actionsRow.addView(
                pillButton(sub.first, selected = true, compact = false, heightPx = dp(36), colors = colors) {
                    openSubscription(sub.second)
                },
                LayoutParams(LayoutParams.WRAP_CONTENT, dp(36)),
            )
            actionsRow.addView(View(context), LayoutParams(0, 1, 1f))
            actionsRow.addView(
                pillButton("重试", selected = false, compact = false, heightPx = dp(36), colors = colors) { load() },
                LayoutParams(LayoutParams.WRAP_CONTENT, dp(36)),
            )
        } else {
            val hasResult = result != null
            actionsRow.addView(
                pillButton("替换原文", selected = hasResult, enabled = hasResult, compact = false, heightPx = dp(36), colors = colors) {
                    apply(true)
                },
                LayoutParams(LayoutParams.WRAP_CONTENT, dp(36)),
            )
            actionsRow.addView(
                pillButton("插入", selected = false, enabled = hasResult, compact = true, heightPx = dp(36), colors = colors) {
                    apply(false)
                },
                LayoutParams(LayoutParams.WRAP_CONTENT, dp(36)).apply { marginStart = dp(6) },
            )
            actionsRow.addView(
                pillButton(if (copied) "已复制" else "复制", selected = copied, enabled = hasResult, compact = true, heightPx = dp(36), colors = colors) {
                    copyOutput()
                },
                LayoutParams(LayoutParams.WRAP_CONTENT, dp(36)).apply { marginStart = dp(6) },
            )
            actionsRow.addView(View(context), LayoutParams(0, 1, 1f))
            actionsRow.addView(
                iconButton(
                    KeytaoTablerIcons.REFRESH,
                    KeytaoTablerIcons.FALLBACK_REFRESH,
                    "重试",
                    dp(34),
                    colors,
                    enabled = !loading,
                ) { load() },
                LayoutParams(dp(34), dp(34)),
            )
        }
        addView(actionsRow, LayoutParams(LayoutParams.MATCH_PARENT, dp(36)))
    }

    private fun renderLiveBar(colors: Palette) {
        val bar = row().apply {
            setPadding(dp(8), 0, dp(8), 0)
            addView(
                iconButton(
                    KeytaoTablerIcons.X,
                    KeytaoTablerIcons.FALLBACK_X,
                    if (translate) "关闭边输边译" else "关闭边输边润色",
                    dp(26),
                    colors,
                ) { close() },
                LayoutParams(dp(26), dp(26)),
            )
            val modeLabel = android.text.SpannableStringBuilder().apply {
                if (translate) {
                    append("译")
                    KeytaoTablerIcons.appendInlineIcon(
                        this,
                        context,
                        KeytaoTablerIcons.ARROW_RIGHT,
                        KeytaoTablerIcons.FALLBACK_ARROW_RIGHT,
                    )
                    append(targetOption().shortLabel)
                } else {
                    append("润色·")
                    append(styleName())
                }
                append(' ')
                KeytaoTablerIcons.appendInlineIcon(
                    this,
                    context,
                    KeytaoTablerIcons.CHEVRON_DOWN,
                    KeytaoTablerIcons.FALLBACK_CHEVRON_DOWN,
                )
            }
            addView(
                tintedPillButton(
                    modeLabel,
                    dp(28),
                    colors,
                    description = if (translate) "翻译目标：${targetOption().name}" else "润色风格：${styleName()}",
                ) { setLiveMode(false) },
                LayoutParams(LayoutParams.WRAP_CONTENT, dp(28)).apply { marginStart = dp(6) },
            )
            if (loading) {
                val spinner = ProgressBar(context).apply {
                    isIndeterminate = true
                    indeterminateTintList = ColorStateList.valueOf(colors.accentSparkle)
                }
                addView(spinner, LayoutParams(dp(16), dp(16)).apply { marginStart = dp(8) })
            }
            addView(KeytaoInkTextView(context).apply {
                text = result ?: status
                gravity = Gravity.CENTER_VERTICAL
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
                applyInkFixedHeight(13f, theme.typeface, dp(38))
                setTextColor(if (result == null) colors.muted else colors.foreground)
            }, LayoutParams(0, dp(38), 1f).apply {
                marginStart = dp(6)
                marginEnd = dp(6)
            })
            val sub = subscription
            val actionBtn = when {
                sub != null -> pillButton(sub.first, selected = true, compact = true, heightPx = dp(28), colors = colors) {
                    openSubscription(sub.second)
                }
                result != null -> pillButton("替换上屏", selected = true, compact = true, heightPx = dp(28), colors = colors) {
                    apply(true)
                }
                else -> pillButton(if (translate) "翻译" else "润色", selected = false, enabled = !loading && source != null, compact = true, heightPx = dp(28), colors = colors) {
                    load()
                }
            }
            addView(actionBtn, LayoutParams(LayoutParams.WRAP_CONTENT, dp(28)))
        }
        addView(bar, LayoutParams(LayoutParams.MATCH_PARENT, 0, 1f))
        addView(View(context).apply { setBackgroundColor(colors.hairline) }, LayoutParams(LayoutParams.MATCH_PARENT, max(1, dp(1))))
    }

    private fun row() = LinearLayout(context).apply {
        orientation = HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
    }

    private fun segmentButton(title: String, selected: Boolean, heightPx: Int, colors: Palette, action: () -> Unit) = KeytaoInkTextView(context).apply {
        text = title
        gravity = Gravity.CENTER
        maxLines = 1
        setPadding(dp(12), 0, dp(12), 0)
        applyInkFixedHeight(
            desiredTextSizeSp = 12.5f,
            typeface = Typeface.create(theme.typeface, if (selected) Typeface.BOLD else Typeface.NORMAL),
            boxHeightPx = heightPx,
        )
        setTextColor(if (selected) colors.accentFg else colors.muted)
        background = if (selected) roundedRect(colors.accentBg, max(dpF(6f), colors.buttonRadiusPx)) else null
        setOnClickListener { action() }
        attachButtonAccessibility(this, selected)
    }

    private fun tintedPillButton(
        title: CharSequence,
        heightPx: Int,
        colors: Palette,
        description: String? = null,
        action: () -> Unit,
    ) = KeytaoInkTextView(context).apply {
        text = title
        if (description != null) contentDescription = description
        gravity = Gravity.CENTER
        maxLines = 1
        setPadding(dp(10), 0, dp(10), 0)
        applyInkFixedHeight(
            desiredTextSizeSp = 12f,
            typeface = Typeface.create(theme.typeface, Typeface.BOLD),
            boxHeightPx = heightPx,
        )
        setTextColor(colors.softAccentFg)
        background = roundedRect(colors.softAccentBg, colors.buttonRadiusPx, colors.softAccentBorder, colors.buttonBorderWidthPx)
        setOnClickListener { action() }
        attachButtonAccessibility(this, false)
    }

    private fun iconButton(
        glyph: String,
        fallback: String,
        description: String,
        sizePx: Int,
        colors: Palette,
        enabled: Boolean = true,
        action: () -> Unit,
    ) = KeytaoInkTextView(context).apply {
        val iconTf = KeytaoTablerIcons.typeface(context)
        text = if (iconTf != null) glyph else fallback
        contentDescription = description
        gravity = Gravity.CENTER
        applyInkFixedHeight(
            desiredTextSizeSp = if (sizePx <= dp(26)) 15f else 18f,
            typeface = iconTf ?: Typeface.create(theme.typeface, Typeface.BOLD),
            boxHeightPx = sizePx,
            isIconFont = iconTf != null,
        )
        setTextColor(colors.buttonFg)
        background = roundedRect(colors.buttonBg, sizePx / 2f, colors.buttonBorder, colors.buttonBorderWidthPx)
        isEnabled = enabled
        alpha = if (enabled) 1f else 0.42f
        setOnClickListener { if (isEnabled) action() }
        attachButtonAccessibility(this, false)
    }

    private fun pillButton(
        title: String,
        selected: Boolean = false,
        enabled: Boolean = true,
        compact: Boolean = false,
        heightPx: Int,
        colors: Palette,
        action: () -> Unit,
    ) = KeytaoInkTextView(context).apply {
        text = title
        gravity = Gravity.CENTER
        maxLines = 1
        setPadding(dp(if (compact) 10 else 14), 0, dp(if (compact) 10 else 14), 0)
        applyInkFixedHeight(
            desiredTextSizeSp = if (compact) 12.5f else 13f,
            typeface = Typeface.create(theme.typeface, if (selected) Typeface.BOLD else Typeface.NORMAL),
            boxHeightPx = heightPx,
        )
        setTextColor(if (selected) colors.accentFg else colors.buttonFg)
        background = if (selected) {
            roundedRect(colors.accentBg, colors.buttonRadiusPx, colors.accentBorder, colors.buttonBorderWidthPx)
        } else {
            roundedRect(colors.buttonBg, colors.buttonRadiusPx, colors.buttonBorder, colors.buttonBorderWidthPx)
        }
        isEnabled = enabled
        alpha = if (enabled) 1f else 0.42f
        setOnClickListener { if (isEnabled) action() }
        attachButtonAccessibility(this, selected)
    }

    private fun attachButtonAccessibility(view: View, selected: Boolean) {
        view.accessibilityDelegate = object : View.AccessibilityDelegate() {
            override fun onInitializeAccessibilityNodeInfo(
                host: View,
                info: android.view.accessibility.AccessibilityNodeInfo,
            ) {
                super.onInitializeAccessibilityNodeInfo(host, info)
                info.className = android.widget.Button::class.java.name
                info.isSelected = selected
            }
        }
    }

    private fun roundedRect(fill: Int, radius: Float, stroke: Int? = null, strokeWidth: Int = 0) =
        GradientDrawable().apply {
            cornerRadius = radius
            setColor(fill)
            if (stroke != null && strokeWidth > 0) setStroke(strokeWidth, stroke)
        }

    private fun optThemeColor(json: JSONObject): Int? = runCatching {
        Color.argb(
            json.optInt("alpha", 255),
            json.getInt("red"),
            json.getInt("green"),
            json.getInt("blue"),
        )
    }.getOrNull()

    private fun withAlpha(color: Int, fraction: Float): Int = Color.argb(
        (fraction.coerceIn(0f, 1f) * 255f).roundToInt(),
        Color.red(color),
        Color.green(color),
        Color.blue(color),
    )

    private fun dp(value: Int) = (value * resources.displayMetrics.density + 0.5f).toInt()
    private fun dpF(value: Float) = value * resources.displayMetrics.density
}
