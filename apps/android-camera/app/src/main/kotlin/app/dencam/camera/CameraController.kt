package app.dencam.camera

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.wifi.WifiManager
import android.os.BatteryManager
import android.os.PowerManager
import android.os.StatFs
import android.os.VibrationEffect
import android.os.VibratorManager
import android.view.OrientationEventListener
import androidx.core.content.edit
import app.dencam.camera.core.*
import app.dencam.camera.media.*
import app.dencam.camera.net.*
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors
import kotlin.math.sin
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

data class Issue(val code: String, val severity: String, val message: String)

data class Settings(
    val name: String, val format: VideoFormat, val lensId: String?, val audio: Boolean, val rotation: Int,
    val autoArm: Boolean, val remoteArm: Boolean, val onboarded: Boolean, val segmentSeconds: Int,
    val volumeKeys: Boolean = false,
    /** Every file goes to Studio at once and leaves this phone after Studio verified it. For phones with little storage. */
    val direct: Boolean = false,
    val stabilised: Boolean = false,
) {
    /** Short files, so that little has to wait on the phone. */
    val fileSeconds get() = if (direct) minOf(segmentSeconds, 15) else segmentSeconds
}

/** Countdown to the sync flash, shown over whatever screen is open. */
data class Cue(val at: Long, val flash: Boolean = false)

data class UiState(
    val state: RecState = RecState.NOT_ARMED, val armed: Boolean = false, val sessionName: String? = null, val elapsedMs: Long = 0,
    val segments: Int = 0, val dropped: Long = 0, val error: String? = null, val issues: List<Issue> = emptyList(), val flags: List<String> = emptyList(),
    val batteryPercent: Int? = null, val charging: Boolean? = null, val freeBytes: Long = 0, val minutesLeft: Long? = null, val thermal: String = "unknown",
    val uploads: Int = 0, val sessions: List<Session> = emptyList(), val rotation: Int = 0,
)

/**
 * The single owner of camera, recorder and session state. Everything mutable is confined to one thread. The network layer
 * only delivers commands and carries reports; losing it changes nothing here.
 */
class CameraController(private val app: Context) : StudioClient.Events {
    private val confined = Executors.newSingleThreadExecutor { Thread(it, "dencam-control") }.asCoroutineDispatcher()
    private val scope = CoroutineScope(SupervisorJob() + confined)
    private val prefs = app.getSharedPreferences("dencam", Context.MODE_PRIVATE)
    private val power = app.getSystemService(PowerManager::class.java)
    private val mediaRoot = File(app.getExternalFilesDir(null) ?: app.filesDir, "sessions")

    val settings = MutableStateFlow(loadSettings())
    val studio = MutableStateFlow(loadStudio())
    val ui = MutableStateFlow(UiState())
    val preview = MutableStateFlow<PreviewFrame?>(null)
    val cue = MutableStateFlow<Cue?>(null)
    val logs = ArrayDeque<String>()

    private lateinit var store: SessionStore
    val camera = CameraEngine(app) { code, message -> scope.launch { cameraLost(code, message) } }
    private val client = StudioClient(app, scope, this)
    val link get() = client.link

    @Volatile private var state = RecState.NOT_ARMED
    private var armed = false
    private var visible = false
    private var error: Issue? = null
    private var recorder: SegmentRecorder? = null
    private var recorderIsOpen = false
    private val opening = Mutex()
    private var session: Session? = null
    private var interruption: Issue? = null
    private var started: CompletableDeferred<Long>? = null
    private var stopped = CompletableDeferred<Unit>()
    private var startJob: Job? = null
    private var controls = Controls()
    private var previewMode = "grid"
    private var previewQuality = "auto"
    private var previewLimit: String? = null
    private var dimmed = false
    private var seq = 0L
    private var deviceDegrees = 0
    private var stateSince = mono()
    private var reopenAt = 0L
    private var rate = 0L
    private var rateMark = 0L to 0L
    private val warned = mutableSetOf<String>()
    /** Last dropped frame or stall of this take. Copying and previews step back for a minute. */
    @Volatile private var troubleAt: Long? = null
    private var seenDropped = 0L
    private var loggedDropped = 0L to 0L
    /** An emulator drops frames all the time. Its test shortens this to reach the copying; release builds cannot. */
    private val calmMs = if (BuildConfig.DEBUG) prefs.getLong("calmMs", 60_000) else 60_000L
    private val answers = object : LinkedHashMap<String, MutableList<JsonObject>>() {
        override fun removeEldestEntry(eldest: Map.Entry<String, MutableList<JsonObject>>) = size > 256
    }

    private val orientation = object : OrientationEventListener(app) {
        override fun onOrientationChanged(degrees: Int) {
            if (degrees != ORIENTATION_UNKNOWN) deviceDegrees = (degrees + 45) / 90 * 90 % 360
        }
    }

    init {
        client.rotation = ::totalRotation
        scope.launch {
            // No suspension before this line: every other entry point is queued behind recovery on the same thread.
            store = SessionStore(mediaRoot, ::probe)
            store.all().firstOrNull()?.takeIf { it.state == RecState.INTERRUPTED && it.id != prefs.getString("seenInterrupted", null) }?.let {
                log("Previous recording \"${it.name}\" was interrupted; ${it.clips.size} segments are safe")
                error = Issue("PREVIOUS_INTERRUPTED", "warning", "\"${it.name}\" was interrupted. ${it.clips.size} finished segments are safe.")
            }
            client.connect(studio.value)
            while (true) { tick(); delay(500) }
        }
    }

    fun mono() = System.nanoTime() / 1_000_000

    // ---- local actions -----------------------------------------------------------

    fun setVisible(now: Boolean) = scope.launch {
        visible = now
        if (now) {
            client.wake()
            if (!armed && settings.value.autoArm && settings.value.onboarded && granted(Manifest.permission.CAMERA)) arm()
        } else if (state.busy) event("warning", "APP_HIDDEN", "DenCam is no longer on screen. Recording continues; keep the app open.")
        publish()
    }

    /** The screen is nearly black on its stand; nobody looks at this phone. */
    fun setDimmed(on: Boolean) = scope.launch { dimmed = on; applyPreviewMode() }

    fun arm() = scope.launch { doArm() }
    fun disarm() = scope.launch { if (!state.busy) doDisarm() }
    fun startLocal(name: String) = scope.launch { runCatching { start(UUID.randomUUID().toString(), name, mono() + 1200) } }

    /**
     * A volume key was held for two seconds: up starts, down stops. For phones whose screen is broken or out of reach.
     * One long vibration means a real frame was recorded, two short ones that everything is saved, five that it did not work.
     */
    fun volumeHeld(up: Boolean) = scope.launch {
        if (!settings.value.volumeKeys) return@launch
        val ok = if (up) {
            if (state.busy) return@launch
            doArm()
            withTimeoutOrNull(10_000) { while (state != RecState.READY && state != RecState.COMPLETE) { evaluate(force = true); delay(200) } }
            runCatching { start(UUID.randomUUID().toString(), "Local recording", mono() + 1200) }.onFailure { log("Volume key start failed: ${it.message}") }.isSuccess
        } else {
            if (!state.busy) return@launch
            stop()
            session?.state == RecState.COMPLETE
        }
        buzz(if (!ok) longArrayOf(0, 120, 120, 120, 120, 120, 120, 120, 120, 120) else if (up) longArrayOf(0, 700) else longArrayOf(0, 150, 150, 150))
    }
    private fun buzz(pattern: LongArray) = app.getSystemService(VibratorManager::class.java).defaultVibrator.vibrate(VibrationEffect.createWaveform(pattern, -1))

    fun stopLocal() = scope.launch { stop() }
    fun dismissError() = scope.launch {
        store.all().firstOrNull { it.state == RecState.INTERRUPTED }?.let { s -> prefs.edit { putString("seenInterrupted", s.id) } }
        error = null
        if (state == RecState.ERROR || state == RecState.INTERRUPTED) evaluate(force = true)
        publish()
    }
    fun update(change: (Settings) -> Settings) = scope.launch {
        if (state.busy) return@launch
        val old = settings.value
        val new = change(old)
        saveSettings(new)
        if (armed && (old.format != new.format || old.lensId != new.lensId || old.audio != new.audio || old.stabilised != new.stabilised || old.fileSeconds != new.fileSeconds)) openPipeline()
        publish()
    }
    fun deleteVerified(id: String) = scope.launch {
        store[id]?.let { s -> store.deleteVerified(id, s.present.map { it.clipId }.filter { it in s.verified }) }
        sendManifests()
        publish()
    }
    fun fileOf(s: Session, c: Clip): File = store.file(s.id, c)

    /** Pairing replaces the enrolled Studio, so it is refused during a recording. */
    suspend fun pair(action: (StudioClient) -> PairedStudio): Result<PairedStudio> = withContext(confined) {
        if (state.busy) return@withContext Result.failure(IllegalStateException("Stop recording before changing Studio"))
        withContext(Dispatchers.IO) { runCatching { action(client) } }.onSuccess {
            saveStudio(it)
            client.connect(it)
        }
    }
    fun unpair() = scope.launch { if (!state.busy) { saveStudio(null); client.connect(null) } }
    suspend fun fingerprintOf(host: String, port: Int) = withContext(Dispatchers.IO) { runCatching { client.fingerprintOf(host, port) } }

    // ---- pipeline ------------------------------------------------------------------

    private suspend fun doArm(): Boolean {
        if (!granted(Manifest.permission.CAMERA)) { error = Issue("PERMISSION_CAMERA", "critical", "Camera permission is off"); publish(); return false }
        if (armed) { opening.withLock {}; if (recorder == null) openPipeline(); evaluate(force = true); return true }
        if (!visible) return false
        armed = true
        // On the way first: a fast camera delivers pictures before it says that it is open, and "not armed" cannot become "ready" directly.
        if (state == RecState.NOT_ARMED) move(RecState.PREVIEW)
        if (error?.code != "PREVIOUS_INTERRUPTED") error = null
        if (orientation.canDetectOrientation()) orientation.enable()
        CameraService.start(app)
        openPipeline()
        return true
    }

    private fun doDisarm() {
        armed = false
        orientation.disable()
        camera.onPreview = null
        camera.close()
        recorder?.release()
        recorder = null
        preview.value = null
        controls = controls.copy(torch = false)
        error = null
        move(RecState.NOT_ARMED)
        CameraService.stop(app)
    }

    private fun lens(): Lens? = camera.lenses.let { all -> all.find { it.id == settings.value.lensId } ?: all.firstOrNull { it.facing == "back" } ?: all.firstOrNull() }

    /** One after the other. Two overlapping ones would take the camera away from each other. */
    private suspend fun openPipeline() = opening.withLock { openNow() }

    private suspend fun openNow() {
        if (!armed || state.busy) return
        recorder?.release()
        recorder = null
        recorderIsOpen = false
        reopenAt = 0
        if (state == RecState.READY) move(RecState.PREVIEW)
        if (settings.value.format != SegmentRecorder.effective(settings.value.format)) saveSettings(settings.value.run { copy(format = SegmentRecorder.effective(format)) })
        val s = settings.value
        val lens = lens() ?: return pipelineError("No usable camera was found")
        if (!lens.supports(s.format)) return pipelineError("${lens.name} does not support ${s.format.label}")
        try {
            val r = SegmentRecorder(s.format, s.audio && granted(Manifest.permission.RECORD_AUDIO), s.fileSeconds * 1000L, Listener())
            recorder = r
            applyPreviewMode()
            camera.onPreview = { preview.value = it; client.offerPreview(it) }
            controls = controls.copy(stabilised = s.stabilised)
            withTimeoutOrNull(15_000) { camera.open(lens, s.format, r.surface, controls); true } ?: error("The camera does not answer")
            // Disarmed while the camera was starting: it must not stay on.
            if (!armed) { camera.close(); return }
            recorderIsOpen = true
        } catch (e: Exception) {
            recorder?.release()
            recorder = null
            camera.close()
            if (!armed) return
            reopenAt = mono() + 3000
            return pipelineError(e.message ?: "Camera could not be opened")
        }
        if (error?.code == "CAMERA_UNAVAILABLE") error = null
        client.send(capabilities())
        evaluate()
    }

    private fun pipelineError(message: String) {
        log("Camera pipeline: $message")
        if (state == RecState.INTERRUPTED) return publish()
        error = Issue("CAMERA_UNAVAILABLE", "critical", message)
        move(RecState.ERROR)
    }

    private fun cameraLost(code: String, message: String) {
        log("$code: $message")
        recorderIsOpen = false
        reopenAt = mono() + 2000
        if (state == RecState.START_PENDING || state == RecState.RECORDING) interrupt(Issue(code, "critical", message))
        else if (armed && !state.busy) { error = Issue("CAMERA_UNAVAILABLE", "critical", message); move(RecState.ERROR) }
    }

    /** Ends the take because something outside the operator's control happened. Finished segments are kept. */
    private fun interrupt(why: Issue) {
        if (interruption != null) return
        interruption = why
        error = why
        event("critical", why.code, why.message)
        startJob?.cancel()
        camera.setRecording(false)
        recorder?.stop()
    }

    private inner class Listener : SegmentRecorder.Listener {
        private val id get() = session!!.id
        override fun onFirstSample(ptsUs: Long) {
            val at = ptsUs / 1000
            store.firstSample(id, at)
            scope.launch {
                session = store[id]
                if (state == RecState.START_PENDING) move(RecState.RECORDING)
                started?.complete(at)
            }
        }
        override fun onSegmentOpened(seq: Int) { store.segmentOpened(id, seq) }
        override fun onSegmentClosed(segment: ClosedSegment) {
            val s = session!!
            val first = store[s.id]?.firstSampleMonoMs ?: 0
            store.publish(s.id, segment.partial, Clip(
                UUID.randomUUID().toString(), segment.seq, "%06d.mp4".format(segment.seq), 0, "", segment.startPtsUs, first + segment.startPtsUs / 1000,
                segment.durationMs, s.format.width, s.format.height, s.format.fps, s.format.codec, s.rotation, segment.frames, segment.gapBeforeUs,
                if (segment.hasAudio) "aac" else null, false, s.format.dynamicRange,
            ))
            scope.launch { session = store[s.id]; sendManifest(s.id); publish() }
        }
        override fun onAudioLost(message: String) { scope.launch { warned += "AUDIO_LOST"; event("warning", "AUDIO_LOST", message) } }
        override fun onFailure(code: String, message: String) {
            scope.launch {
                if (state == RecState.START_PENDING || state == RecState.RECORDING) interrupt(Issue(code, "critical", message))
                else { error = Issue(code, "critical", message); interruption = interruption ?: error; event("critical", code, message) }
            }
        }
        override fun onFinished() { scope.launch { finished() } }
    }

    private suspend fun start(id: String, name: String, at: Long): Long {
        val issue = preflight(0).firstOrNull { it.severity == "critical" }
        if (issue != null) throw Refusal(issue.code, issue.message)
        val r = recorder
        if (r == null || !recorderIsOpen) throw Refusal("CAMERA_UNAVAILABLE", "Camera is not running")
        val s = Session(id, name.take(120), studio.value?.studioId ?: "0".repeat(32), System.currentTimeMillis(), at, settings.value.format, totalRotation())
        try { store.begin(s) } catch (e: Exception) { throw Refusal("STORAGE_ERROR", e.message ?: "Cannot create the session") }
        session = s
        interruption = null
        error = null
        warned.clear()
        troubleAt = null
        seenDropped = 0
        loggedDropped = 0L to 0L
        val first = CompletableDeferred<Long>()
        started = first
        stopped = CompletableDeferred()
        move(RecState.START_PENDING)
        CameraService.recording(app, true)
        startJob = scope.launch {
            delay((at - mono() - WARM_UP_MS).coerceAtLeast(0))
            // Frames flow into the encoder before the deadline; the recorder drops everything before the exact start.
            r.start(store.dir(id), s.rotation, maxOf(at, mono()) * 1000)
            camera.setRecording(true)
            if (withTimeoutOrNull((at - mono()).coerceAtLeast(0) + 6000) { first.await() } == null) {
                interrupt(Issue("NO_SAMPLES", "critical", "The camera produced no video. Nothing is being recorded."))
            }
        }
        return first.await()
    }

    private suspend fun stop() {
        if (state == RecState.START_PENDING || state == RecState.RECORDING) {
            startJob?.cancel()
            move(RecState.STOP_PENDING)
            camera.setRecording(false)
            recorder?.stop()
        }
        if (state.busy) stopped.await()
    }

    private suspend fun finished() {
        val s = session ?: return
        if (!state.busy) return
        val why = interruption
        if (why == null) {
            if (state == RecState.STOP_PENDING) move(RecState.FINALISING)
        }
        // A segment that could not be closed stays on disk, labelled, for manual salvage.
        withContext(Dispatchers.IO) {
            store.dir(s.id).listFiles { f -> f.extension == "partial" }.orEmpty().forEach {
                val bad = File(it.parentFile, it.nameWithoutExtension + ".corrupt")
                if (it.renameTo(bad)) store.corrupt(s.id, CorruptFile(bad.name, bad.length(), why?.message ?: "Segment could not be finalised"))
            }
        }
        val result = store[s.id]!!
        val empty = result.clips.isEmpty()
        val end = if (why == null && !empty && result.corrupt.isEmpty()) RecState.COMPLETE else RecState.INTERRUPTED
        if (why == null && empty) error = Issue("EMPTY_RECORDING", "warning", "Stopped before any video was written")
        store.state(s.id, end)
        started?.completeExceptionally(Refusal(why?.code ?: "STOPPED", why?.message ?: "Stopped before the first frame"))
        log("Session \"${s.name}\" $end: ${result.clips.size} segments")
        session = store[s.id]
        move(end)
        sendManifest(s.id)
        stopped.complete(Unit)
        CameraService.recording(app, false)
        openPipeline()
    }

    // ---- state ---------------------------------------------------------------------

    private fun move(next: RecState) {
        if (state == next) return publish()
        if (!state.canBecome(next)) { log("Ignored transition $state -> $next"); return }
        state = next
        stateSince = mono()
        publish()
    }

    /** Idle states are derived from facts. Terminal states stay visible until acknowledged or superseded. */
    private fun evaluate(force: Boolean = false) {
        if (!armed || state.busy) return
        if (!force && (state == RecState.INTERRUPTED || state == RecState.ERROR && recorderIsOpen.not())) return
        if (!force && state == RecState.COMPLETE && mono() - stateSince < 5000) return
        val blocked = preflight(0).any { it.severity == "critical" && it.code != "NO_FRAMES" }
        val live = camera.lastFrameMs > 0 && mono() - camera.lastFrameMs < 2000
        move(when { blocked -> RecState.PREFLIGHT_BLOCKED; live && recorderIsOpen -> RecState.READY; else -> RecState.PREVIEW })
    }

    private suspend fun tick() {
        val now = mono()
        val r = recorder
        if (state == RecState.RECORDING && r != null) {
            val idle = now - r.lastPtsUs / 1000
            if (idle > 3000 && warned.add("STALL")) event("critical", "CAPTURE_STALLED", "No new video for ${idle / 1000} s")
            if (idle < 1000) warned.remove("STALL")
            if (idle > 1000 || r.dropped > seenDropped) troubleAt = now
            seenDropped = r.dropped
            if (r.dropped > loggedDropped.second && now - loggedDropped.first >= 5000) {
                log("Lost ${r.dropped - loggedDropped.second} frames before ${elapsed() / 1000} s of the take, ${r.dropped} in total. Heat: ${thermal() ?: "unknown"}")
                loggedDropped = now to r.dropped
            }
            if (idle > 10_000) interrupt(Issue("CAPTURE_STALLED", "critical", "The camera stopped delivering video"))
            if (free() < HARD_RESERVE) interrupt(Issue("STORAGE_FULL", "critical", "Phone storage is full. Everything recorded so far was finalised."))
            if (now - rateMark.first >= 5000) {
                rate = if (rateMark.first == 0L) 0 else (r.bytesWritten - rateMark.second) * 1000 / (now - rateMark.first)
                rateMark = now to r.bytesWritten
            }
        } else { rateMark = 0L to 0L; rate = 0 }
        if (armed && !state.busy && !recorderIsOpen && reopenAt in 1..now) openPipeline()
        evaluate()
        applyPreviewMode()
        publish()
        if (seq % 4 == 0L) client.send(health())
    }

    fun preflight(plannedMinutes: Int): List<Issue> = buildList {
        val s = settings.value
        if (!granted(Manifest.permission.CAMERA)) add(Issue("PERMISSION_CAMERA", "critical", "Camera permission is off. Open DenCam > Setup on the phone."))
        if (s.audio && !granted(Manifest.permission.RECORD_AUDIO)) add(Issue("PERMISSION_MICROPHONE", "critical", "Scratch audio is on but the microphone permission is off."))
        if (!armed) add(Issue("NOT_ARMED", "critical", "Tap Arm on the phone."))
        if (armed && camera.lastFrameMs == 0L || armed && mono() - camera.lastFrameMs > 2000) add(Issue("NO_FRAMES", "critical", "The camera is not delivering images."))
        val needed = s.format.bitrate / 8L * 60 * plannedMinutes * 11 / 10 + RESERVE
        if (s.direct) {
            val buffer = HARD_RESERVE + s.format.bitrate / 8L * 120 // two minutes for a link that stops
            if (free() < buffer) add(Issue("STORAGE_LOW", "critical", "Needs ${buffer / 1_000_000} MB free to bridge a lost connection, has ${free() / 1_000_000} MB."))
            if (client.link.value !is Link.Connected) add(Issue("NOT_SENDING", "warning", "Studio is not connected. Footage stays on this phone until it is, about ${minutesLeft()} minutes fit."))
        } else if (free() < needed) add(Issue("STORAGE_LOW", "critical", "Needs ${needed / GB} GB free for this recording, has ${free() / GB} GB."))
        val (percent, charging) = battery()
        if (percent != null && percent < 10 && charging == false) add(Issue("BATTERY_CRITICAL", "critical", "Battery is at $percent %. Connect power."))
        else if (percent != null && percent < 30 && charging == false) add(Issue("BATTERY_LOW", "warning", "Battery is at $percent % and not charging."))
        when (thermal()) {
            "critical" -> add(Issue("THERMAL_CRITICAL", "critical", "The phone is overheating."))
            "serious" -> add(Issue("THERMAL_HIGH", "warning", "The phone is hot. Add airflow or use a lower format."))
        }
        if (power.isPowerSaveMode) add(Issue("POWER_SAVER", "warning", "Battery Saver is on and can slow recording."))
        if (!visible) add(Issue("APP_HIDDEN", "warning", "Keep DenCam open on the phone."))
        if (store.all().none { it.state == RecState.COMPLETE && it.format == s.format }) add(Issue("NOT_TESTED", "warning", "No completed test recording in ${s.format.label} on this phone yet."))
    }

    private fun elapsed(): Long {
        val first = session?.firstSampleMonoMs ?: return 0
        return (recorder?.lastPtsUs ?: 0) / 1000 - first
    }

    private fun publish() {
        val r = recorder
        val busy = state.busy
        val (percent, charging) = battery()
        ui.value = UiState(
            state, armed, session?.name, if (busy) elapsed() else 0, session?.clips?.size ?: 0, r?.dropped ?: 0, error?.message,
            if (armed && !busy) preflight(0) else emptyList(), flags(), percent, charging, free(), minutesLeft(), thermal(),
            client.activeUploads, store.all(), totalRotation(),
        )
        client.send(stateMessage())
    }

    private fun flags() = buildList {
        if (!visible) add("APP_HIDDEN")
        if ("AUDIO_LOST" in warned) add("AUDIO_LOST")
        if ("STALL" in warned) add("CAPTURE_STALLED")
        if ((recorder?.dropped ?: 0) > 0) add("FRAMES_DROPPED")
        if (error?.code == "PREVIOUS_INTERRUPTED") add("PREVIOUS_INTERRUPTED")
    }

    private fun stateMessage(): JsonObject {
        val now = mono()
        val s = session
        val r = recorder
        val showing = s != null && (state.busy || state == RecState.COMPLETE || state == RecState.INTERRUPTED)
        val waiting = store.all().flatMap { x -> x.present.filter { it.clipId !in x.verified } }
        return json(
            "type" to "STATE", "seq" to ++seq, "monoMs" to now, "state" to state, "armed" to armed, "visible" to visible,
            "sessionId" to if (showing) s.id else null, "sessionName" to if (showing) s.name else null,
            "format" to settings.value.run { format.json(audio) },
            "recording" to if (showing && state.busy) json(
                "firstSampleMonoMs" to s.firstSampleMonoMs, "requestedStartMonoMs" to s.requestedStartMonoMs, "elapsedMs" to elapsed().coerceAtLeast(0),
                "samples" to (r?.samples ?: 0), "dropped" to (r?.dropped ?: 0),
                "lastSampleAgeMs" to r?.lastPtsUs?.takeIf { it > 0 }?.let { (now - it / 1000).coerceAtLeast(0) },
                "segments" to s.clips.size, "bytes" to (r?.bytesWritten ?: 0),
            ) else null,
            "preview" to json("mode" to previewMode, "quality" to previewQuality, "fps" to camera.previewFps, "width" to camera.previewWidth, "limited" to previewLimit, "lastFrameAgeMs" to camera.lastFrameMs.takeIf { it > 0 }?.let { (now - it).coerceAtLeast(0) }),
            "transfers" to json("active" to client.activeUploads, "unverifiedClips" to waiting.size, "unverifiedBytes" to waiting.sumOf { it.bytes }, "held" to copyHold),
            "controls" to controls.run { json(
                "exposure" to exposure, "ev" to ev, "iso" to camera.iso, "shutterUs" to camera.shutterUs, "focus" to focus, "focusDistance" to if (focus == "manual") distance else camera.distance,
                "whiteBalance" to whiteBalance, "temperature" to null, "torch" to torch, "stabilised" to settings.value.stabilised,
            ) },
            "flags" to flags(), "error" to error?.let { json("code" to it.code, "message" to it.message) },
            "lensId" to lens()?.id, "zoom" to controls.zoom, "rotation" to totalRotation(), "segmentSeconds" to settings.value.fileSeconds, "direct" to settings.value.direct,
        )
    }

    override val isRecording get() = state == RecState.RECORDING

    /** Copying during a recording is a favour to the operator. The recorder decides whether there is room for it. */
    override val copyHold: String? get() {
        if (!state.busy) return null
        if (state != RecState.RECORDING || elapsed() < 10_000) return "The recording is just starting or ending"
        if (settings.value.direct) {
            // Here copying is what keeps the take alive: a full phone ends it. So only real trouble stops it, and nothing does when space runs out.
            if ((minutesLeft() ?: 0) < 3) return null
            if (thermal() == "critical") return "The phone is overheating"
            return if (troubleAt?.let { mono() - it < minOf(calmMs, 10_000) } == true) "Frames were dropped a moment ago" else null
        }
        if (thermal() == "serious" || thermal() == "critical") return "The phone is hot"
        val (percent, charging) = battery()
        if (percent != null && percent < 20 && charging != true) return "The battery is low"
        return if (troubleAt?.let { mono() - it < calmMs } == true) "Frames were dropped a moment ago" else null
    }

    private fun health(): JsonObject {
        val (percent, charging) = battery()
        return json(
            "type" to "HEALTH", "monoMs" to mono(), "battery" to json("percent" to percent, "charging" to charging),
            "storage" to json("freeBytes" to free(), "totalBytes" to StatFs(mediaRoot.path).totalBytes, "reserveBytes" to RESERVE),
            "thermal" to thermal(), "writeBytesPerSec" to rate.takeIf { it > 0 }, "estimatedMinutesRemaining" to minutesLeft(), "visible" to visible,
            "permissions" to json("camera" to granted(Manifest.permission.CAMERA), "microphone" to granted(Manifest.permission.RECORD_AUDIO),
                "notifications" to granted(Manifest.permission.POST_NOTIFICATIONS), "localNetwork" to null),
            "network" to json("kind" to "wifi", "rssi" to rssi()),
        )
    }

    private fun capabilities(): JsonObject {
        val l = lens()
        return json(
            "type" to "CAPABILITIES", "lenses" to camera.lenses.map { it.json() },
            "controls" to json("focusPoint" to (l?.afRegions == true), "focusLock" to (l != null && l.afModes.size > 1), "exposureLock" to (l?.aeLock == true),
                "evMin" to (l?.run { evRange.lower * evStep } ?: 0f), "evMax" to (l?.run { evRange.upper * evStep } ?: 0f), "whiteBalance" to l?.whiteBalances.orEmpty(),
                "isoMin" to (l?.iso?.lower ?: 0), "isoMax" to (l?.iso?.upper ?: 0), "shutterMinUs" to (l?.shutterNs?.let { maxOf(1, it.lower / 1000) } ?: 0),
                "shutterMaxUs" to (l?.shutterNs?.let { minOf(it.upper / 1000, 1_000_000L / settings.value.format.fps) } ?: 0), "temperatureMin" to 0, "temperatureMax" to 0,
                "manualFocus" to ((l?.nearest ?: 0f) > 0), "torch" to (l?.torch == true), "stabilisation" to (l?.videoStabilisation == true)),
            "microphone" to app.packageManager.hasSystemFeature(PackageManager.FEATURE_MICROPHONE),
            "features" to listOf("cue", "copy-while-recording", "segment-length", "live-preview", "diagnostics", "direct", "manual-camera", "preview-quality"),
            "limitations" to listOf("Reported by Android for this phone; confirm each format with a test recording"),
        )
    }

    // ---- network events --------------------------------------------------------------

    override val cameraName get() = settings.value.name
    override fun log(line: String) {
        val stamped = "%tT %s".format(System.currentTimeMillis(), line)
        android.util.Log.i("DenCam", line)
        synchronized(logs) { logs.addLast(stamped); while (logs.size > 300) logs.removeFirst() }
    }
    override fun onHostsLearned(hosts: List<String>, port: Int) { studio.value?.let { saveStudio(it.copy(hosts = hosts, port = port)) } }
    override fun onVerified(sessionId: String, clipId: String) { 
        store.verified(sessionId, clipId)
        if (settings.value.direct && store.deleteVerified(sessionId, listOf(clipId))) scope.launch { if (session?.id == sessionId) session = store[sessionId]; sendManifest(sessionId); publish() }
        else scope.launch { publish() }
    }
    override fun onConnected() {
        scope.launch { client.send(capabilities()); publish(); client.send(health()); sendManifests() }
    }
    override fun onFrame(frame: Frame) {
        when (frame.type) {
            "PING" -> client.send(json("type" to "PONG", "id" to frame.header.long("id"), "monoMs" to mono()))
            "COMMAND" -> scope.launch { command(frame.header) }
        }
    }

    private fun sendManifest(id: String) { store[id]?.let { client.send(it.manifest()) } }
    private fun sendManifests() = store.all().take(50).reversed().forEach { client.send(it.manifest()) }
    private fun event(severity: String, code: String, message: String) {
        log("$code: $message")
        client.send(json("type" to "EVENT", "severity" to severity, "code" to code, "message" to message, "monoMs" to mono()))
    }

    // ---- commands --------------------------------------------------------------------

    private class Refusal(val code: String, message: String) : Exception(message)

    private suspend fun command(m: JsonObject) {
        val id = m.str("id") ?: return
        answers[id]?.let { it.forEach(client::send); return } // a retry gets the original answer and has no other effect
        val log = mutableListOf<JsonObject>().also { answers[id] = it }
        fun reply(o: JsonObject) { log += o; client.send(o) }
        fun ack(code: String? = null, message: String? = null) =
            reply(json("type" to "ACK", "commandId" to id, "accepted" to (code == null), "code" to code, "message" to message))
        val expires = m.long("expiresAtMonoMs")
        val work = try {
            if (expires != null && mono() > expires) throw Refusal("EXPIRED", "The command arrived too late")
            accept(m.str("action").orEmpty(), m.str("sessionId"), m.obj("args") ?: JsonObject(emptyMap()))
        } catch (e: Refusal) {
            return ack(e.code, e.message)
        }
        ack()
        try {
            val data = work()
            reply(json("type" to "RESULT", "commandId" to id, "ok" to true, "data" to data))
        } catch (e: Refusal) {
            reply(json("type" to "RESULT", "commandId" to id, "ok" to false, "code" to e.code, "message" to e.message))
        }
    }

    /** Validates synchronously (ACK or NAK), returns the work whose outcome becomes the RESULT. */
    private fun accept(action: String, sid: String?, args: JsonObject): suspend () -> JsonObject? {
        fun idle() { if (state.busy) throw Refusal("RECORDING", "Not possible while recording") }
        fun later(block: suspend () -> JsonObject?) = block
        fun bad(what: String): Nothing = throw Refusal("UNSUPPORTED", what)
        return when (action) {
            "ARM" -> {
                if (!armed && !(visible && settings.value.remoteArm)) throw Refusal("LOCAL_CONSENT_REQUIRED", "Open DenCam on the phone and tap Arm")
                later { if (!doArm()) throw Refusal("NOT_ARMED", error?.message ?: "Could not arm"); null }
            }
            "DISARM" -> { idle(); later { doDisarm(); null } }
            "PREPARE" -> {
                val minutes = (args.long("plannedMinutes") ?: 0).coerceIn(0, 1440).toInt()
                later {
                    if (!state.busy && armed) evaluate(force = true)
                    val issues = preflight(minutes)
                    json("ready" to issues.none { it.severity == "critical" },
                        "issues" to issues.map { json("code" to it.code, "severity" to it.severity, "message" to it.message) })
                }
            }
            "SET_FORMAT" -> {
                idle()
                val f = VideoFormat.of(args)?.let { SegmentRecorder.effective(it.copy(bitrate = it.bitrate.coerceIn(2_000_000, 120_000_000))) } ?: bad("Incomplete format")
                if (lens()?.supports(f) != true) bad("This lens does not support ${f.label}")
                later { saveSettings(settings.value.copy(format = f, audio = args.bool("audio") ?: settings.value.audio)); if (armed) openPipeline(); publish(); null }
            }
            "SET_CAMERA" -> {
                val lensId = args.str("lensId")
                val zoom = args.double("zoom")?.toFloat()
                if (lensId != null && lensId != lens()?.id) {
                    idle()
                    val l = camera.lenses.find { it.id == lensId } ?: bad("No such lens")
                    if (!l.supports(settings.value.format)) bad("${l.name} does not support ${settings.value.format.label}")
                }
                later {
                    if (zoom != null) controls = controls.copy(zoom = lens()?.zoom?.clamp(zoom) ?: zoom)
                    if (lensId != null && lensId != lens()?.id) {
                        saveSettings(settings.value.copy(lensId = lensId))
                        controls = Controls(zoom = zoom ?: 1f)
                        if (armed) openPipeline()
                        else client.send(capabilities())
                    } else camera.apply(controls)
                    publish(); null
                }
            }
            "SET_EXPOSURE" -> {
                val mode = args.str("mode")
                if (mode !in setOf("auto", "locked", "manual")) bad("Exposure mode")
                val l = lens()
                if (mode == "manual" && l?.iso == null) bad("This lens has no manual exposure")
                // What is not given stays as the camera measured it, so changing to manual does not make the picture jump.
                val iso = args.long("iso")?.toInt() ?: if (controls.exposure == "manual") controls.iso else camera.iso ?: controls.iso
                val shutter = args.long("shutterUs") ?: if (controls.exposure == "manual") controls.shutterUs else camera.shutterUs ?: controls.shutterUs
                later {
                    controls = controls.copy(exposure = mode!!, ev = args.double("ev")?.toFloat() ?: controls.ev, iso = l?.iso?.clamp(iso) ?: iso, shutterUs = shutter.coerceIn(1, 1_000_000L / settings.value.format.fps))
                    camera.apply(controls); publish(); null
                }
            }
            "SET_TORCH" -> {
                val on = args.bool("on") ?: bad("on is missing")
                if (lens()?.torch != true) bad("This lens has no light")
                if (!armed) throw Refusal("NOT_ARMED", "Camera is not armed")
                later { controls = controls.copy(torch = on); camera.apply(controls); publish(); null }
            }
            "SET_STABILISATION" -> {
                idle()
                val on = args.bool("on") ?: bad("on is missing")
                if (on && lens()?.videoStabilisation != true) bad("This lens has no video stabilisation")
                later { saveSettings(settings.value.copy(stabilised = on)); if (armed) openPipeline(); publish(); null }
            }
            "SET_FOCUS" -> {
                val mode = args.str("mode")
                if (mode !in setOf("auto", "locked", "point", "manual")) bad("Focus mode")
                if (mode == "manual" && (lens()?.nearest ?: 0f) <= 0) bad("This lens cannot be focused by hand")
                val distance = (args.double("distance")?.toFloat() ?: camera.distance ?: controls.distance).coerceIn(0f, 1f)
                val (x, y) = toSensor((args.double("x") ?: 0.5).toFloat().coerceIn(0f, 1f), (args.double("y") ?: 0.5).toFloat().coerceIn(0f, 1f))
                later { controls = controls.copy(focus = mode!!, focusX = x, focusY = y, distance = distance); camera.apply(controls); publish(); null }
            }
            "SET_WHITE_BALANCE" -> {
                val mode = args.str("mode")
                if (mode !in lens()?.whiteBalances.orEmpty()) bad("White balance $mode")
                later { controls = controls.copy(whiteBalance = mode!!); camera.apply(controls); publish(); null }
            }
            "SET_ORIENTATION" -> {
                idle()
                val d = args.long("degrees")?.toInt()
                if (d !in setOf(0, 90, 180, 270)) bad("Orientation")
                later { saveSettings(settings.value.copy(rotation = d!!)); publish(); null }
            }
            "SET_SEGMENT" -> {
                idle()
                val n = args.long("seconds")?.toInt()
                if (n !in 15..300) bad("Files can be 15 to 300 seconds long")
                later { saveSettings(settings.value.copy(segmentSeconds = n!!)); if (armed) openPipeline(); publish(); null }
            }
            "SET_DIRECT" -> {
                val on = args.bool("on") ?: bad("on is missing")
                later {
                    val old = settings.value
                    saveSettings(old.copy(direct = on))
                    if (armed && !state.busy && old.fileSeconds != settings.value.fileSeconds) openPipeline()
                    publish(); null
                }
            }
            "SYNC_CUE" -> {
                if (!armed || !visible) throw Refusal("NOT_ARMED", "DenCam is not armed and on screen")
                if (cue.value != null) throw Refusal("BUSY", "A sync cue is already running")
                val at = args.long("atMonoMs")
                if (at == null || at - mono() !in 0..15_000) bad("Cue time")
                cue.value = Cue(at)
                later { json("flashMonoMs" to flash(at, args.bool("sound") == true)) }
            }
            "SET_NAME" -> { val n = args.str("name")?.trim()?.take(40).orEmpty(); if (n.isEmpty()) bad("Name"); later { saveSettings(settings.value.copy(name = n)); null } }
            "START_AT" -> {
                if (sid == null || !SessionStore.UUID_PATTERN.matches(sid)) bad("Session id")
                if (state.busy) {
                    if (sid == session?.id) return later { null }
                    throw Refusal("SESSION_ACTIVE", "Another session is recording")
                }
                if (store[sid] != null) throw Refusal("SESSION_CLOSED", "This session already ended")
                if (!armed) throw Refusal("NOT_ARMED", "Camera is not armed")
                val at = args.long("startAtMonoMs") ?: mono()
                if (at - mono() > 60_000) bad("Start is too far in the future")
                later { json("firstSampleMonoMs" to start(sid, args.str("sessionName").orEmpty().ifBlank { "Session" }, at)) }
            }
            "STOP" -> {
                if (state.busy && sid != session?.id) throw Refusal("WRONG_SESSION", "That session is not the active one")
                if (!state.busy && (sid == null || store[sid] == null)) throw Refusal("WRONG_SESSION", "Unknown session")
                later {
                    if (state.busy) stop()
                    val s = store[sid!!]!!
                    if (s.state != RecState.COMPLETE) throw Refusal(error?.code ?: "INTERRUPTED", error?.message ?: "The recording did not complete cleanly")
                    json("clips" to s.clips.size)
                }
            }
            "PREVIEW_MODE" -> {
                val mode = args.str("mode")
                if (mode !in setOf("off", "grid", "focus", "live")) bad("Preview mode")
                val quality = args.str("quality") ?: previewQuality
                if (quality !in setOf("auto", "smooth", "saver")) bad("Preview quality")
                later { previewMode = mode!!; previewQuality = quality; applyPreviewMode(); publish(); null }
            }
            "LIST_CLIPS" -> { later { sendManifests(); null } }
            "TRANSFER" -> {
                val s = sid?.let { store[it] }
                val clip = s?.present?.find { it.clipId == args.str("clipId") } ?: throw Refusal("UNKNOWN_CLIP", "The clip is not on this phone")
                if (state.busy && args.bool("whileRecording") != true) throw Refusal("RECORDING", "Recording has priority")
                copyHold?.let { throw Refusal("RECORDER_PRIORITY", it) }
                val limit = (args.long("maxBytesPerSec") ?: 3_000_000).coerceIn(250_000, 50_000_000)
                later { client.upload(s.id, clip, store.file(s.id, clip), limit); null }
            }
            "CANCEL_TRANSFER" -> { later { args.str("clipId")?.let(client::cancelUpload); null } }
            "DELETE_VERIFIED" -> {
                val ids = args.array("clipIds").mapNotNull { it.jsonPrimitive.contentOrNull }
                later { if (sid == null || !store.deleteVerified(sid, ids)) throw Refusal("NOT_VERIFIED", "A clip has no verified copy"); sendManifests(); null }
            }
            "DIAGNOSTICS" -> { later { json("lines" to synchronized(logs) { logs.takeLast(200) }) } }
            else -> bad("Unknown action $action")
        }
    }

    /** Returns when the screen was told to turn white. */
    private suspend fun flash(at: Long, sound: Boolean): Long {
        val tone = if (sound) runCatching { tone() }.onFailure { log("No tone: ${it.message}") }.getOrNull() else null
        delay((at - mono()).coerceAtLeast(0))
        cue.value = Cue(at, true)
        val shown = mono()
        tone?.play()
        scope.launch { delay(200); cue.value = null; delay(300); tone?.release() }
        return shown
    }

    /** 1 kHz for 150 ms, ready before the flash so that playing it takes no time. */
    private fun tone(): AudioTrack {
        val rate = 48_000
        val pcm = ShortArray(rate * 15 / 100) { (28_000 * sin(it * 2 * Math.PI * 1000 / rate)).toInt().toShort() }
        return AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build())
            .setAudioFormat(AudioFormat.Builder().setSampleRate(rate).setEncoding(AudioFormat.ENCODING_PCM_16BIT).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
            .setTransferMode(AudioTrack.MODE_STATIC).setBufferSizeInBytes(pcm.size * 2).build().apply { write(pcm, 0, pcm.size) }
    }

    private fun applyPreviewMode() {
        val heat = thermal()
        val struggling = state == RecState.RECORDING && troubleAt?.let { mono() - it < minOf(calmMs, 20_000) } == true
        val p = Preview.limits(previewMode, previewQuality, dimmed, heat, struggling, client.previewSlow)
        camera.previewFps = p.fps
        camera.previewWidth = p.width
        previewLimit = p.limited
    }

    /** Upright preview coordinates back to sensor coordinates. */
    private fun toSensor(x: Float, y: Float): Pair<Float, Float> = when (totalRotation()) {
        90 -> y to 1 - x
        180 -> 1 - x to 1 - y
        270 -> 1 - y to x
        else -> x to y
    }

    private fun totalRotation(): Int {
        session?.takeIf { state.busy }?.let { return it.rotation }
        val l = lens() ?: return 0
        val d = if (l.facing == "front") -deviceDegrees else deviceDegrees
        return (l.sensorOrientation + d + settings.value.rotation + 720) % 360
    }

    // ---- facts -----------------------------------------------------------------------

    fun granted(p: String) = app.checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED
    private fun free() = runCatching { StatFs(mediaRoot.path).availableBytes }.getOrDefault(0)
    private fun minutesLeft(): Long? {
        val perSecond = if (rate > 0) rate else settings.value.format.bitrate / 8L
        return ((free() - if (settings.value.direct) HARD_RESERVE else RESERVE) / perSecond / 60).coerceAtLeast(0)
    }
    private fun battery(): Pair<Int?, Boolean?> {
        val i = app.registerReceiver(null as BroadcastReceiver?, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) ?: return null to null
        val level = i.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        val scale = i.getIntExtra(BatteryManager.EXTRA_SCALE, 0)
        val status = i.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
        return (if (level >= 0 && scale > 0) level * 100 / scale else null) to
            if (status < 0) null else status == BatteryManager.BATTERY_STATUS_CHARGING || status == BatteryManager.BATTERY_STATUS_FULL
    }
    private fun thermal() = when (power.currentThermalStatus) {
        PowerManager.THERMAL_STATUS_NONE -> "nominal"
        PowerManager.THERMAL_STATUS_LIGHT, PowerManager.THERMAL_STATUS_MODERATE -> "fair"
        PowerManager.THERMAL_STATUS_SEVERE -> "serious"
        else -> "critical"
    }
    @Suppress("DEPRECATION")
    private fun rssi(): Int? = runCatching { app.getSystemService(WifiManager::class.java).connectionInfo.rssi.takeIf { it in -120..-1 } }.getOrNull()

    private fun probe(file: File): Probe? {
        val m = MediaMetadataRetriever()
        return try {
            m.setDataSource(file.path)
            fun n(key: Int) = m.extractMetadata(key)?.toLongOrNull()
            val x = MediaExtractor()
            x.setDataSource(file.path)
            val audio = (0 until x.trackCount).any { x.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true }
            x.release()
            Probe(n(MediaMetadataRetriever.METADATA_KEY_DURATION) ?: return null, n(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toInt() ?: return null,
                n(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toInt() ?: return null, n(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toInt() ?: 0,
                n(MediaMetadataRetriever.METADATA_KEY_VIDEO_FRAME_COUNT) ?: 0, if (audio) "aac" else null)
        } catch (_: Exception) { null } finally { m.release() }
    }

    // ---- persistence -------------------------------------------------------------------

    private fun loadSettings() = Settings(
        prefs.getString("name", null) ?: android.os.Build.MODEL,
        VideoFormat(prefs.getInt("w", 1920), prefs.getInt("h", 1080), prefs.getInt("fps", 30), prefs.getString("codec", "h264")!!, prefs.getInt("bitrate", 16_000_000), prefs.getString("range", null)),
        prefs.getString("lens", null), prefs.getBoolean("audio", true), prefs.getInt("rotation", 0), prefs.getBoolean("autoArm", true),
        prefs.getBoolean("remoteArm", true), prefs.getBoolean("onboarded", false), prefs.getInt("segment", 60),
        prefs.getBoolean("volumeKeys", false), prefs.getBoolean("direct", false), prefs.getBoolean("stabilised", false),
    )
    private fun saveSettings(s: Settings) {
        prefs.edit {
            putString("name", s.name); putInt("w", s.format.width); putInt("h", s.format.height); putInt("fps", s.format.fps); putString("codec", s.format.codec)
            putInt("bitrate", s.format.bitrate); putString("lens", s.lensId); putBoolean("audio", s.audio); putInt("rotation", s.rotation)
            putBoolean("autoArm", s.autoArm); putBoolean("remoteArm", s.remoteArm); putBoolean("onboarded", s.onboarded); putInt("segment", s.segmentSeconds)
            putString("range", s.format.dynamicRange); putBoolean("volumeKeys", s.volumeKeys); putBoolean("direct", s.direct); putBoolean("stabilised", s.stabilised)
        }
        settings.value = s
    }
    private fun loadStudio(): PairedStudio? {
        return PairedStudio(prefs.getString("studioName", "")!!, prefs.getString("studioFp", null) ?: return null, prefs.getInt("studioPort", Protocol.DEFAULT_PORT),
            prefs.getString("studioHosts", "")!!.split(",").filter { it.isNotEmpty() })
    }
    private fun saveStudio(s: PairedStudio?) {
        prefs.edit {
            if (s == null) remove("studioFp") else {
                putString("studioName", s.name); putString("studioFp", s.fingerprint); putInt("studioPort", s.port); putString("studioHosts", s.hosts.joinToString(","))
            }
        }
        studio.value = s
    }

    companion object {
        const val GB = 1_000_000_000L
        const val RESERVE = 1_000_000_000L
        const val HARD_RESERVE = 300_000_000L
        const val WARM_UP_MS = 700L
    }
}
