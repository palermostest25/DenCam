package app.dencam.camera.ui

import android.Manifest
import android.content.Intent
import android.graphics.BitmapFactory
import android.net.Uri
import android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.dencam.camera.CameraController
import app.dencam.camera.Cue
import app.dencam.camera.UiState
import app.dencam.camera.core.PairOffer
import app.dencam.camera.core.Protocol
import app.dencam.camera.core.RecState
import app.dencam.camera.core.json
import app.dencam.camera.net.Link
import app.dencam.camera.net.Releases
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private enum class Tab(val label: String) { Camera("Camera"), Clips("Recordings"), Setup("Setup") }

@Composable
fun App(c: CameraController, offer: PairOffer?, setOffer: (PairOffer?) -> Unit, keepAwake: (Boolean) -> Unit, dim: (Float?) -> Unit) {
    val ui by c.ui.collectAsStateWithLifecycle()
    val settings by c.settings.collectAsStateWithLifecycle()
    var tab by rememberSaveable { mutableStateOf(Tab.Camera) }
    var stand by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(ui.armed) { keepAwake(ui.armed); if (!ui.armed) stand = false }
    val cue by c.cue.collectAsStateWithLifecycle()
    LaunchedEffect(stand) { c.setDimmed(stand) }
    LaunchedEffect(stand, cue != null) { dim(if (cue != null) 1f else if (stand) 0.01f else null) }

    Surface(color = Ink.base, modifier = Modifier.fillMaxSize()) {
        if (stand) StandMode(ui, settings.name, { c.stopLocal() }) { stand = false }
        else if (!settings.onboarded) Page { Welcome(c) }
        else Scaffold(containerColor = Ink.base, bottomBar = {
            NavigationBar(containerColor = Ink.panel) {
                Tab.entries.forEach { t ->
                    NavigationBarItem(tab == t, { tab = t }, { Dot(if (tab == t) Ink.text else Color(0xFF3A414C), 8) }, label = { Text(t.label) },
                        colors = NavigationBarItemDefaults.colors(indicatorColor = Color.Transparent, selectedTextColor = Ink.text, unselectedTextColor = Ink.muted))
                }
            }
        }) { pad ->
            Box(Modifier.padding(pad)) {
                when (tab) {
                    Tab.Camera -> Page(false) { Home(c, ui, { stand = true }) { tab = Tab.Setup } }
                    Tab.Clips -> Page(false) { Recordings(c, ui) }
                    Tab.Setup -> Page(false) { Setup(c, ui) }
                }
            }
        }
        if (offer != null) Approve(c, offer) { setOffer(null) }
        cue?.let { CueScreen(c, it) }
    }
}

/** Countdown, then a white screen for every camera and eye to see. Brightness goes back to what it was. */
@Composable
private fun CueScreen(c: CameraController, cue: Cue) {
    var now by remember { mutableLongStateOf(c.mono()) }
    LaunchedEffect(cue.at) { while (true) { withFrameMillis { }; now = c.mono() } }
    Column(Modifier.fillMaxSize().background(if (cue.flash) Color.White else Color.Black).pointerInput(Unit) { detectTapGestures { } }, Arrangement.Center, Alignment.CenterHorizontally) {
        if (!cue.flash) {
            Text("${maxOf(1, (cue.at - now + 999) / 1000)}", fontSize = 160.sp, fontWeight = FontWeight.Bold)
            Text("Sync flash", style = MaterialTheme.typography.titleLarge)
        }
    }
}

@Composable
private fun Page(insets: Boolean = true, content: @Composable ColumnScope.() -> Unit) = Column(
    Modifier.fillMaxSize().then(if (insets) Modifier.safeDrawingPadding() else Modifier).verticalScroll(rememberScrollState()).padding(16.dp),
    Arrangement.spacedBy(12.dp), content = content,
)

// ---- first run ------------------------------------------------------------------

@Composable
private fun ColumnScope.Welcome(c: CameraController) {
    var name by rememberSaveable { mutableStateOf(c.settings.value.name) }
    val camera = permission(c, Manifest.permission.CAMERA)
    Spacer(Modifier.height(24.dp))
    Text("Set up this camera", style = MaterialTheme.typography.headlineMedium, fontWeight = FontWeight.SemiBold)
    Note("You do this once. After that, open DenCam and it joins your Studio by itself.")
    Panel {
        Heading("Name")
        OutlinedTextField(name, { name = it.take(40) }, Modifier.fillMaxWidth(), singleLine = true, supportingText = { Text("Shown in Studio, for example Decks or Front wide") })
    }
    Panel { Heading("Permissions"); Permissions(c) }
    Panel {
        Heading("What Studio may do")
        Note("Your paired Studio can start and stop recordings, change camera settings and copy recordings while DenCam is open. It cannot see your screen or other files. You can always stop from this phone.")
    }
    Big("Finish setup", enabled = camera && name.isNotBlank()) { c.update { it.copy(name = name.trim(), onboarded = true) }; c.arm() }
    if (!camera) Note("Allow the camera to continue.")
}

@Composable
private fun permission(c: CameraController, p: String): Boolean {
    var on by remember { mutableStateOf(c.granted(p)) }
    LifecycleResumeEffect(p) { on = c.granted(p); onPauseOrDispose { } }
    return on
}

@Composable
private fun Permissions(c: CameraController) {
    val context = LocalContext.current
    var version by remember { mutableIntStateOf(0) }
    var asked by remember { mutableStateOf<String?>(null) }
    val launcher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { ok ->
        version++
        // Android shows no dialog after two refusals; only system settings can change it then.
        val a = asked
        if (!ok && a != null && !(context as android.app.Activity).shouldShowRequestPermissionRationale(a)) {
            context.startActivity(Intent(ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}")))
        }
        c.setVisible(true)
    }
    LifecycleResumeEffect(Unit) { version++; onPauseOrDispose { } }
    key(version) {
        listOf(
            Triple(Manifest.permission.CAMERA, "Camera", "Required to record"),
            Triple(Manifest.permission.RECORD_AUDIO, "Microphone", "Optional. Scratch audio helps line up the angles"),
            Triple(Manifest.permission.POST_NOTIFICATIONS, "Notifications", "Optional. Shows that the camera is armed"),
        ).forEach { (p, title, why) ->
            Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) { Text(title); Note(why) }
                if (c.granted(p)) Text("Allowed", color = Ink.ok) else Quiet("Allow") { asked = p; launcher.launch(p) }
            }
        }
    }
}

// ---- camera ----------------------------------------------------------------------

fun label(s: RecState) = when (s) {
    RecState.NOT_ARMED -> "Not armed"
    RecState.PREVIEW -> "Starting camera"
    RecState.PREFLIGHT_BLOCKED -> "Needs attention"
    RecState.READY -> "Ready"
    RecState.START_PENDING -> "Starting"
    RecState.RECORDING -> "Recording"
    RecState.STOP_PENDING, RecState.FINALISING -> "Saving"
    RecState.COMPLETE -> "Saved"
    RecState.INTERRUPTED -> "Interrupted"
    RecState.ERROR -> "Camera problem"
}

private fun tint(s: RecState) = when (s) {
    RecState.RECORDING -> Ink.rec
    RecState.READY, RecState.COMPLETE -> Ink.ok
    RecState.NOT_ARMED, RecState.PREVIEW -> Ink.muted
    RecState.START_PENDING, RecState.STOP_PENDING, RecState.FINALISING, RecState.PREFLIGHT_BLOCKED -> Ink.warn
    else -> Ink.rec
}

@Composable
private fun ColumnScope.Home(c: CameraController, ui: UiState, stand: () -> Unit, setup: () -> Unit) {
    val settings by c.settings.collectAsStateWithLifecycle()
    val link by c.link.collectAsStateWithLifecycle()
    val studio by c.studio.collectAsStateWithLifecycle()
    Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween, Alignment.CenterVertically) {
        Text(settings.name, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold)
        Text(settings.format.label, color = Ink.muted)
    }
    Panel {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Dot(tint(ui.state), 16)
            Text(label(ui.state), style = MaterialTheme.typography.headlineMedium, color = tint(ui.state), fontWeight = FontWeight.SemiBold)
            if (ui.state.busy) Text(clock(ui.elapsedMs), style = MaterialTheme.typography.headlineMedium, fontFamily = FontFamily.Monospace)
        }
        ui.error?.let { Note(it, Ink.warn); if (!ui.state.busy) Quiet("Dismiss") { c.dismissError() } }
        ui.issues.filter { it.code != "NOT_ARMED" }.forEach { Note(it.message, if (it.severity == "critical") Ink.rec else Ink.warn) }
    }
    if (ui.armed) Preview(c, ui)
    when {
        ui.state == RecState.RECORDING || ui.state == RecState.START_PENDING -> {
            var ask by remember { mutableStateOf(false) }
            Big("Stop recording", Ink.rec) { ask = true }
            if (ask) AlertDialog({ ask = false }, { TextButton({ ask = false; c.stopLocal() }) { Text("Stop") } }, title = { Text("Stop this camera?") },
                text = { Text("Other cameras keep recording. What was recorded so far is saved.") }, dismissButton = { TextButton({ ask = false }) { Text("Keep recording") } })
            Quiet("Dim for the stand", Modifier.fillMaxWidth(), onClick = stand)
        }
        ui.state.busy -> Note("Finishing the last segment. Keep the app open.")
        ui.armed -> {
            Big("Dim for the stand", onClick = stand)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Quiet("Record here", Modifier.weight(1f), ui.state == RecState.READY || ui.state == RecState.COMPLETE) { c.startLocal("Local recording") }
                Quiet("Turn camera off", Modifier.weight(1f)) { c.disarm() }
            }
        }
        else -> Big("Arm camera") { c.arm() }
    }
    Panel {
        val l = link
        when (l) {
            is Link.Connected -> Fact("Studio", "${studio?.name} connected", Ink.ok)
            is Link.Searching -> { Fact("Studio", "Looking for ${studio?.name}", Ink.warn); Note("Both devices must be on the same Wi-Fi. Recording works without Studio.") }
            is Link.Refused -> { Fact("Studio", "Refused", Ink.rec); Note(l.message); Quiet("Pair again", onClick = setup) }
            Link.NotPaired -> { Fact("Studio", "Not paired", Ink.warn); Quiet("Pair with Studio", onClick = setup) }
        }
        Fact("Battery", (ui.batteryPercent?.let { "$it %" } ?: "Unknown") + if (ui.charging == true) ", charging" else "", if ((ui.batteryPercent ?: 100) < 20 && ui.charging != true) Ink.warn else Ink.text)
        Fact("Free space", size(ui.freeBytes) + (ui.minutesLeft?.let { ", about ${if (it > 120) "${it / 60} h" else "$it min"}" } ?: ""))
        Fact("Temperature", ui.thermal.replaceFirstChar { it.uppercase() }, if (ui.thermal == "nominal" || ui.thermal == "fair" || ui.thermal == "unknown") Ink.text else Ink.rec)
        if (ui.dropped > 0) Fact("Dropped frames", ui.dropped.toString(), Ink.warn)
        if (settings.direct) {
            val waiting = ui.sessions.sumOf { s -> s.present.count { it.clipId !in s.verified } }
            Fact("Straight to Studio", if (waiting == 0) "nothing waiting" else "$waiting files waiting", if (waiting > 4) Ink.warn else Ink.text)
        } else if (ui.uploads > 0) Fact("Copying to Studio", "${ui.uploads} active")
    }
}

@Composable
private fun Preview(c: CameraController, ui: UiState) {
    val frame by c.preview.collectAsStateWithLifecycle()
    val image = remember(frame) { frame?.let { BitmapFactory.decodeByteArray(it.jpeg, 0, it.jpeg.size)?.asImageBitmap() } }
    val turned = ui.rotation % 180 != 0
    BoxWithConstraints(Modifier.fillMaxWidth().aspectRatio(if (turned) 5f / 4f else 16f / 9f).clip(RoundedCornerShape(16.dp)).background(Color.Black), Alignment.Center) {
        if (image == null) Note("Waiting for the camera")
        else Image(image, "Live preview", (if (turned) Modifier.requiredSize(maxHeight, maxWidth) else Modifier.fillMaxSize()).rotate(ui.rotation.toFloat()), contentScale = ContentScale.Fit)
    }
}

/** Nearly black, never locks, and needs a deliberate hold to stop. */
@Composable
private fun StandMode(ui: UiState, name: String, stop: () -> Unit, leave: () -> Unit) {
    var hold by remember { mutableFloatStateOf(0f) }
    var holding by remember { mutableStateOf(false) }
    BackHandler { leave() }
    LaunchedEffect(holding) {
        hold = 0f
        while (holding) { delay(50); hold += 0.05f / 2; if (hold >= 1f) { if (ui.state == RecState.RECORDING) stop() else leave(); holding = false } }
    }
    val action = if (ui.state == RecState.RECORDING) "Hold for 2 seconds to stop recording" else "Hold for 2 seconds to leave"
    Box(Modifier.fillMaxSize().background(Color.Black)
        .semantics { contentDescription = "Stand mode. ${label(ui.state)}. $action"; onLongClick(action) { if (ui.state == RecState.RECORDING) stop() else leave(); true } }
        .pointerInput(Unit) { detectTapGestures(onPress = { holding = true; tryAwaitRelease(); holding = false }) }, Alignment.Center) {
        // Small drift protects OLED panels during long sets.
        val shift = ((ui.elapsedMs / 60_000) % 7 - 3).toInt() * 8
        Column(Modifier.offset(y = shift.dp).padding(24.dp), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
            Text(name, color = Ink.muted)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Dot(tint(ui.state), 18)
                Text(if (ui.state == RecState.RECORDING) "REC ${clock(ui.elapsedMs)}" else label(ui.state), color = tint(ui.state), fontSize = 40.sp, fontWeight = FontWeight.Bold, fontFamily = FontFamily.Monospace, textAlign = TextAlign.Center)
            }
            (ui.error ?: ui.issues.firstOrNull()?.message)?.let { Text(it, color = Ink.warn, textAlign = TextAlign.Center) }
            Note("${ui.batteryPercent ?: "?"} %   ${size(ui.freeBytes)} free")
            Spacer(Modifier.height(32.dp))
            if (hold > 0) LinearProgressIndicator({ hold }, color = Ink.rec) else Note(action)
        }
    }
}

// ---- recordings ----------------------------------------------------------------------

@Composable
private fun ColumnScope.Recordings(c: CameraController, ui: UiState) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var message by remember { mutableStateOf<String?>(null) }
    var delete by remember { mutableStateOf<String?>(null) }
    Text("Recordings", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold)
    message?.let { Note(it) }
    if (ui.sessions.isEmpty()) Panel { Note("Nothing recorded yet. Recordings stay on this phone until you delete them.") }
    ui.sessions.forEach { s ->
        Panel {
            Heading(s.name)
            Note(java.text.DateFormat.getDateTimeInstance().format(java.util.Date(s.startedUtcMs)))
            Fact("Length", clock(s.clips.sumOf { it.durationMs }))
            Fact("Segments", "${s.present.size}, ${size(s.present.sumOf { it.bytes })}")
            if (s.deleted.isNotEmpty()) Fact("Moved to Studio", "${s.deleted.size} of ${s.clips.size}", Ink.ok)
            val safe = s.present.count { it.clipId in s.verified }
            if (s.present.isNotEmpty() || s.deleted.isEmpty()) Fact("Copied and verified", "$safe of ${s.present.size}", if (safe == s.present.size && safe > 0) Ink.ok else Ink.text)
            if (s.state == RecState.INTERRUPTED) Note("This recording was interrupted. The segments listed are complete.", Ink.warn)
            s.corrupt.forEach { Note("${it.file}: ${it.reason}", Ink.warn) }
            if (!s.state.busy && s.present.isNotEmpty()) Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Quiet("Export to Downloads", enabled = !ui.state.busy) {
                    scope.launch { message = "Exporting…"; message = Export.toDownloads(context, s) { clip -> c.fileOf(s, clip) } }
                }
                if (safe > 0) Quiet("Delete verified", enabled = !ui.state.busy) { delete = s.id }
            }
        }
    }
    delete?.let { id ->
        AlertDialog({ delete = null }, { TextButton({ c.deleteVerified(id); delete = null }) { Text("Delete") } }, title = { Text("Delete verified segments from this phone?") },
            text = { Text("Only segments that Studio copied and checked are removed. Make sure that drive is safe first.") }, dismissButton = { TextButton({ delete = null }) { Text("Keep") } })
    }
}

private const val DIRECT = "For a phone with little storage. Records full-quality files of 15 seconds, sends each one at once, and deletes it here when Studio has checked its copy. If the connection stops, files stay here until it is back."

// ---- setup -------------------------------------------------------------------------------

@Composable
private fun ColumnScope.Setup(c: CameraController, ui: UiState) {
    val settings by c.settings.collectAsStateWithLifecycle()
    val studio by c.studio.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    var scanning by remember { mutableStateOf(false) }
    var manual by remember { mutableStateOf(false) }
    var found by remember { mutableStateOf<PairOffer?>(null) }
    var name by remember(settings.name) { mutableStateOf(settings.name) }
    val idle = !ui.state.busy
    Text("Setup", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold)
    if (!idle) Note("Settings are locked while recording.", Ink.warn)
    Panel {
        Heading("Studio")
        studio?.let { Fact(it.name, "ID ${Protocol.shortFingerprint(it.fingerprint)}") } ?: Note("In DenCam Studio choose Add camera, then scan the code shown there.")
        if (scanning) Scanner(c, { scanning = false }) { scanning = false; found = it }
        else Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Quiet("Scan code", enabled = idle && ui.armed) { scanning = true }
            Quiet("Enter by hand", enabled = idle) { manual = true }
        }
        if (!ui.armed) Note("Arm the camera to scan.")
        if (studio != null) Quiet("Forget this Studio", enabled = idle) { c.unpair() }
    }
    Panel {
        Heading("Camera")
        OutlinedTextField(name, { name = it.take(40) }, Modifier.fillMaxWidth(), label = { Text("Name") }, singleLine = true, enabled = idle)
        if (name.trim() != settings.name && name.isNotBlank()) Quiet("Save name") { c.update { it.copy(name = name.trim()) } }
        val lens = c.camera.lenses.find { it.id == settings.lensId } ?: c.camera.lenses.firstOrNull { it.facing == "back" }
        Choice("Lens", lens?.name ?: "None found", c.camera.lenses.map { it.name to it.id }, idle) { id -> c.update { it.copy(lensId = id) } }
        val formats = lens?.formats.orEmpty().flatMap { f -> f.fps.flatMap { r -> f.codecs.map { k ->
            app.dencam.camera.core.VideoFormat(f.width, f.height, r, k, (f.width * f.height / 1000 * r * (if (k == "hevc") 0.18 else 0.257)).toInt() * 1000, f.range) } } }.filter { lens?.supports(it) == true }
        Choice("Format", settings.format.label, formats.map { "${it.label}, ${it.bitrate / 1_000_000} Mb/s" to it }, idle) { f -> c.update { it.copy(format = f) } }
        Choice("Extra rotation", "${settings.rotation}°", listOf(0, 90, 180, 270).map { "$it°" to it }, idle) { r -> c.update { it.copy(rotation = r) } }
        val lengths = (listOf(30, 60, 120, 300) + settings.segmentSeconds).distinct().sorted()
        fun length(s: Int) = if (s < 60) "$s s" else "${s / 60} min"
        Choice("File length", length(settings.fileSeconds), lengths.map { length(it) to it }, idle && !settings.direct) { n -> c.update { it.copy(segmentSeconds = n) } }
        Note("If the phone loses power, the file being written is lost. Shorter files lose less.")
        Toggle("Scratch audio", "Records the phone microphone to help line up angles", settings.audio, idle) { on -> c.update { it.copy(audio = on) } }
    }
    Panel {
        Heading("At a gig")
        Toggle("Arm when opened", "Start the camera as soon as DenCam opens. It never records by itself.", settings.autoArm, idle) { on -> c.update { it.copy(autoArm = on) } }
        Toggle("Studio may arm", "Only while DenCam is open on this phone", settings.remoteArm, idle) { on -> c.update { it.copy(remoteArm = on) } }
        Toggle("Send footage straight to Studio", DIRECT, settings.direct, idle) { on -> c.update { it.copy(direct = on) } }
        Toggle("Volume keys", "Hold volume up for 2 seconds to record, volume down to stop, while DenCam is on screen. One long vibration: recording. Two short: saved. Five: it did not work.", settings.volumeKeys, idle) { on -> c.update { it.copy(volumeKeys = on) } }
    }
    Panel { Heading("Permissions"); Permissions(c) }
    Panel {
        val context = LocalContext.current
        Heading("Diagnostics")
        Note("Version ${app.dencam.camera.BuildConfig.VERSION_NAME}, protocol ${Protocol.MAJOR}.${Protocol.MINOR}. Logs hold no video and no keys.")
        var update by remember { mutableStateOf<String?>(null) }
        var newer by remember { mutableStateOf(false) }
        update?.let { Note(it) }
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Quiet("Check for updates") {
                update = "Checking…"
                scope.launch {
                    val latest = Releases.latest()
                    newer = latest != null && Releases.isNewer(latest, app.dencam.camera.BuildConfig.VERSION_NAME)
                    update = if (latest == null) "The release page cannot be reached. That is normal without internet."
                        else if (newer) "Version $latest is available. Install it over this one. Recordings and pairing stay." else "This is the newest version."
                }
            }
            if (newer) Quiet("Open page") { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(Releases.PAGE))) }
        }
        Quiet("Share log") {
            val text = synchronized(c.logs) { c.logs.joinToString("\n") }
            context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text), "DenCam log"))
        }
    }
    found?.let { Approve(c, it) { found = null } }
    if (manual) Manual(c, { manual = false }, scope)
}

@Composable
private fun <T> Choice(title: String, current: String, options: List<Pair<String, T>>, enabled: Boolean, pick: (T) -> Unit) {
    var open by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween, Alignment.CenterVertically) {
        Text(title)
        Box {
            Quiet(current, enabled = enabled && options.isNotEmpty()) { open = true }
            DropdownMenu(open, { open = false }) { options.forEach { (t, v) -> DropdownMenuItem({ Text(t) }, { open = false; pick(v) }) } }
        }
    }
}

@Composable
private fun Scanner(c: CameraController, close: () -> Unit, found: (PairOffer) -> Unit) {
    val ui by c.ui.collectAsStateWithLifecycle()
    var hint by remember { mutableStateOf("Point the camera at the code in Studio") }
    DisposableEffect(Unit) {
        val reader = QRCodeReader()
        var last = 0L
        var done = false
        c.camera.onLuma = { data, w, h ->
            val now = System.nanoTime() / 1_000_000
            if (!done && now - last > 200) {
                last = now
                runCatching {
                    reader.decode(BinaryBitmap(HybridBinarizer(PlanarYUVLuminanceSource(data, w, h, 0, 0, w, h, false))), mapOf(DecodeHintType.TRY_HARDER to true, DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE)))
                }.onSuccess { r -> PairOffer.parse(r.text)?.let { done = true; found(it) } ?: run { hint = "That is not a DenCam code" } }
                reader.reset()
            }
        }
        onDispose { c.camera.onLuma = null }
    }
    Preview(c, ui)
    Note(hint)
    Quiet("Cancel", onClick = close)
}

@Composable
private fun Approve(c: CameraController, offer: PairOffer, close: () -> Unit) {
    val scope = rememberCoroutineScope()
    val current by c.studio.collectAsStateWithLifecycle()
    var busy by remember { mutableStateOf(false) }
    var problem by remember { mutableStateOf<String?>(null) }
    AlertDialog({ if (!busy) close() }, {
        TextButton({ busy = true; scope.launch { c.pair { it.pair(offer) }.onSuccess { close() }.onFailure { problem = it.message; busy = false } } }, enabled = !busy) { Text(if (busy) "Pairing…" else "Pair") }
    }, title = { Text("Pair with ${offer.name.ifBlank { "this Studio" }}?") }, text = {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("It will be able to control recording and copy recordings while DenCam is open.")
            Text("Studio ID ${Protocol.shortFingerprint(offer.fingerprint)}", fontFamily = FontFamily.Monospace)
            current?.takeIf { it.fingerprint != offer.fingerprint }?.let { Text("This replaces ${it.name}.", color = Ink.warn) }
            problem?.let { Text(it, color = Ink.rec) }
        }
    }, dismissButton = { TextButton(close, enabled = !busy) { Text("Cancel") } })
}

/** The code is only sent after the owner confirmed that both screens show the same Studio ID. */
@Composable
private fun Manual(c: CameraController, close: () -> Unit, scope: kotlinx.coroutines.CoroutineScope) {
    var address by rememberSaveable { mutableStateOf("") }
    var code by rememberSaveable { mutableStateOf("") }
    var fingerprint by remember { mutableStateOf<String?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    val host = address.trim().substringBeforeLast(":", address.trim())
    val port = address.trim().substringAfterLast(":", "").toIntOrNull() ?: Protocol.DEFAULT_PORT
    AlertDialog({ if (!busy) close() }, {
        val f = fingerprint
        TextButton({
            busy = true
            problem = null
            scope.launch {
                if (f == null) c.fingerprintOf(host, port).onSuccess { fingerprint = it }.onFailure { problem = "Cannot reach $host. ${it.message}" }
                else c.pair { it.pair(listOf(host), port, f, "Studio", json("code" to Protocol.normaliseCode(code))) }.onSuccess { close() }.onFailure { problem = it.message; fingerprint = null }
                busy = false
            }
        }, enabled = !busy && host.isNotBlank() && Protocol.normaliseCode(code).length == 8) { Text(if (fingerprint == null) "Continue" else "It matches, pair") }
    }, properties = DialogProperties(dismissOnClickOutside = false), title = { Text(if (fingerprint == null) "Pair by hand" else "Compare the Studio ID") }, text = {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            val f = fingerprint
            if (f == null) {
                OutlinedTextField(address, { address = it }, label = { Text("Address") }, placeholder = { Text("192.168.1.20:47800") }, singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
                OutlinedTextField(code, { code = it }, label = { Text("Code") }, singleLine = true)
            } else {
                Text(Protocol.shortFingerprint(f), style = MaterialTheme.typography.titleLarge, fontFamily = FontFamily.Monospace)
                Text("Continue only if Studio shows exactly this ID.")
            }
            problem?.let { Text(it, color = Ink.rec) }
        }
    }, dismissButton = { TextButton(close, enabled = !busy) { Text("Cancel") } })
}
