package ink.rea.keytao_app

import android.app.Activity
import android.graphics.Color
import android.os.Bundle
import android.view.Gravity
import android.view.ViewGroup
import android.widget.FrameLayout

/**
 * Minimal debug-only hardware-accelerated host Activity mounting a real
 * [KeytaoKeyboardHost] + [KeytaoKeyboardView] (+ isolated [KeytaoVoiceBarView])
 * so instrumentation benchmarks measure real RenderThread gfxinfo and view invalidation.
 */
class KeytaoVoiceBenchActivity : Activity() {
    lateinit var keyboardHost: KeytaoKeyboardHost
        private set
    lateinit var keyboardView: KeytaoKeyboardView
        private set

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val theme = KeytaoImeTheme.fallback(this)

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.WHITE)
        }
        val host = KeytaoKeyboardHost(this)
        val view = KeytaoKeyboardView(this).apply {
            voiceBarView = host.voiceBarView
            updateTheme(theme)
            updateState(KeytaoImeState.empty())
            updateVoiceInput(
                available = true,
                privacyAllowed = true,
                permanentlyDenied = false,
                voiceState = KeytaoVoiceInput.State.IDLE,
            )
        }
        host.addView(
            view,
            0,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        host.updatePresentation(
            nextState = KeyboardLayoutState(mode = KeyboardLayoutMode.FULL, floatingScale = 1f),
            marginDp = 0f,
            normalHeightDp = 300f,
            safeBottomInsetDp = 0f,
            isLandscape = false,
            theme = theme,
        )
        root.addView(
            host,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM,
            ),
        )
        setContentView(root)
        keyboardHost = host
        keyboardView = view
    }
}
