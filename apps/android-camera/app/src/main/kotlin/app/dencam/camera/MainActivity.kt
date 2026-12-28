package app.dencam.camera

import android.content.Intent
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.mutableStateOf
import app.dencam.camera.core.PairOffer
import app.dencam.camera.ui.App
import app.dencam.camera.ui.DenCamTheme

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
    override fun onStop() { super.onStop(); controller.setVisible(false) }

    private fun keepAwake(on: Boolean) =
        if (on) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

    private fun dim(on: Boolean) {
        window.attributes = window.attributes.apply { screenBrightness = if (on) 0.01f else WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE }
    }
}
