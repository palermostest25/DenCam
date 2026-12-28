package app.dencam.camera.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

object Ink {
    val base = Color(0xFF0C0E11)
    val panel = Color(0xFF16191E)
    val raised = Color(0xFF20242B)
    val text = Color(0xFFF2F4F7)
    val muted = Color(0xFF9AA3AF)
    val rec = Color(0xFFFF4338)
    val ok = Color(0xFF4CD08A)
    val warn = Color(0xFFF5B83D)
}

@Composable
fun DenCamTheme(content: @Composable () -> Unit) = MaterialTheme(
    colorScheme = darkColorScheme(
        primary = Ink.text, onPrimary = Ink.base, secondary = Ink.raised, onSecondary = Ink.text, background = Ink.base, onBackground = Ink.text,
        surface = Ink.panel, onSurface = Ink.text, surfaceVariant = Ink.raised, onSurfaceVariant = Ink.muted, error = Ink.rec, onError = Color.White,
        surfaceContainerHigh = Ink.raised, outline = Color(0xFF3A414C),
    ),
    content = content,
)

@Composable
fun Panel(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) = Column(
    modifier.fillMaxWidth().background(Ink.panel, RoundedCornerShape(16.dp)).padding(16.dp), Arrangement.spacedBy(10.dp), content = content,
)

@Composable
fun Heading(text: String) = Text(text, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)

@Composable
fun Note(text: String, color: Color = Ink.muted) = Text(text, style = MaterialTheme.typography.bodyMedium, color = color)

@Composable
fun Fact(label: String, value: String, color: Color = Ink.text) = Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween) {
    Note(label)
    Text(value, style = MaterialTheme.typography.bodyMedium, color = color, fontWeight = FontWeight.Medium)
}

@Composable
fun Dot(color: Color, size: Int = 10) = Box(Modifier.size(size.dp).background(color, CircleShape))

@Composable
fun Big(text: String, color: Color = Ink.text, enabled: Boolean = true, onClick: () -> Unit) = Button(
    onClick, Modifier.fillMaxWidth().heightIn(min = 56.dp), enabled, RoundedCornerShape(14.dp),
    ButtonDefaults.buttonColors(color, if (color == Ink.rec) Color.White else Ink.base),
) { Text(text, style = MaterialTheme.typography.titleMedium) }

@Composable
fun Quiet(text: String, modifier: Modifier = Modifier, enabled: Boolean = true, onClick: () -> Unit) =
    OutlinedButton(onClick, modifier.heightIn(min = 48.dp), enabled, RoundedCornerShape(12.dp)) { Text(text, color = if (enabled) Ink.text else Ink.muted) }

@Composable
fun Toggle(title: String, detail: String, on: Boolean, enabled: Boolean = true, change: (Boolean) -> Unit) =
    Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) { Text(title); Note(detail) }
        Switch(on, change, enabled = enabled)
    }

fun clock(ms: Long): String = (ms / 1000).let { if (it >= 3600) "%d:%02d:%02d".format(it / 3600, it / 60 % 60, it % 60) else "%02d:%02d".format(it / 60, it % 60) }
fun size(bytes: Long): String = if (bytes >= 1_000_000_000) "%.1f GB".format(bytes / 1e9) else "%.0f MB".format(bytes / 1e6)
