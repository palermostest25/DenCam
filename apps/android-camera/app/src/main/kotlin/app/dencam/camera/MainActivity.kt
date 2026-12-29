package app.dencam.camera

import android.content.Intent
import android.os.Bundle
import android.view.KeyEvent
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.mutableStateOf
import androidx.lifecycle.lifecycleScope
import app.dencam.camera.core.PairOffer
import app.dencam.camera.ui.App
import app.dencam.camera.ui.DenCamTheme
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
    private val controller get() = (application as DenCamApp).controller
    private val offer = mutableStateOf<PairOffer?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge(SystemBarStyle.dark(0), SystemBarStyle.dark(0))
        if (savedInstanceState == null) take(intent)
        setContent {
            DenCamTheme { App(controller, offer.value, { offer.value = it }, ::keepAwake, ::dim) }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        take(intent)
    }

    /** A pairing link only opens the approval dialog. Nothing is enrolled until the owner taps Pair. */
    private fun take(intent: Intent) { intent.dataString?.let(PairOffer::parse)?.let { offer.value = it } }

    override fun onStart() { super.onStart(); controller.setVisible(true) }
    override fun onStop() { super.onStop(); holding?.cancel(); controller.setVisible(false) }

    private var holding: Job? = null

    /** Hold for two seconds. Only with the setting on; otherwise the keys keep their normal job. */
    override fun onKeyDown(code: Int, e: KeyEvent): Boolean {
        if (code != KeyEvent.KEYCODE_VOLUME_UP && code != KeyEvent.KEYCODE_VOLUME_DOWN || !controller.settings.value.volumeKeys) return super.onKeyDown(code, e)
        if (e.repeatCount == 0) {
            holding?.cancel()
            holding = lifecycleScope.launch { delay(2000); controller.volumeHeld(code == KeyEvent.KEYCODE_VOLUME_UP) }
        }
        return true
    }

    override fun onKeyUp(code: Int, e: KeyEvent): Boolean {
        val ours = holding != null && (code == KeyEvent.KEYCODE_VOLUME_UP || code == KeyEvent.KEYCODE_VOLUME_DOWN)
        if (!ours) return super.onKeyUp(code, e)
        holding?.cancel()
        holding = null
        return true
    }

    private fun keepAwake(on: Boolean) =
        if (on) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

    private fun dim(level: Float?) {
        window.attributes = window.attributes.apply { screenBrightness = level ?: WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE }
    }
}
