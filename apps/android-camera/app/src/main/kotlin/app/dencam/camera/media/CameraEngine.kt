package app.dencam.camera.media

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import android.hardware.camera2.CameraAccessException
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.TotalCaptureResult
import android.hardware.camera2.params.DynamicRangeProfiles
import android.hardware.camera2.params.MeteringRectangle
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.Image
import android.media.ImageReader
import android.media.MediaCodec
import android.os.Handler
import android.os.HandlerThread
import android.util.Range
import android.util.Size
import android.view.Surface
import app.dencam.camera.core.VideoFormat
import app.dencam.camera.core.json
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.math.abs
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.serialization.json.JsonObject

class PreviewFrame(val jpeg: ByteArray, val width: Int, val height: Int, val monoMs: Long)

class LensFormat(val width: Int, val height: Int, val fps: List<Int>, val codecs: List<String>, val range: String? = null)
class Lens(val id: String, val name: String, val facing: String, val zoom: Range<Float>, val sensorOrientation: Int, val formats: List<LensFormat>, private val c: CameraCharacteristics,
    /** Zoom 1 of this lens compared with the main camera. */
    val factor: Float = 1f) {
    val afModes: IntArray get() = c[CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES] ?: intArrayOf()
    val afRegions get() = (c[CameraCharacteristics.CONTROL_MAX_REGIONS_AF] ?: 0) > 0
    val aeRegions get() = (c[CameraCharacteristics.CONTROL_MAX_REGIONS_AE] ?: 0) > 0
    val active: Rect get() = c[CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE]!!
    val aeLock get() = c[CameraCharacteristics.CONTROL_AE_LOCK_AVAILABLE] == true
    val evRange: Range<Int> get() = c[CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE] ?: Range(0, 0)
    val evStep: Float get() = c[CameraCharacteristics.CONTROL_AE_COMPENSATION_STEP]?.toFloat() ?: 0f
    val awb: List<String> get() = (c[CameraCharacteristics.CONTROL_AWB_AVAILABLE_MODES] ?: intArrayOf()).toList().mapNotNull { m -> WB.entries.find { it.value == m }?.key }
    /** One id for several cameras: Android changes between them while zooming, also during a recording. */
    val combined get() = has(CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA)
    val awbLock get() = c[CameraCharacteristics.CONTROL_AWB_LOCK_AVAILABLE] == true
    val torch get() = c[CameraCharacteristics.FLASH_INFO_AVAILABLE] == true
    private fun has(capability: Int) = capability in (c[CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES] ?: intArrayOf())
    val iso: Range<Int>? get() = c[CameraCharacteristics.SENSOR_INFO_SENSITIVITY_RANGE]?.takeIf { manualExposure }
    val shutterNs: Range<Long>? get() = c[CameraCharacteristics.SENSOR_INFO_EXPOSURE_TIME_RANGE]?.takeIf { manualExposure }
    private val manualExposure get() = has(CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR) && CameraMetadata.CONTROL_AE_MODE_OFF in (c[CameraCharacteristics.CONTROL_AE_AVAILABLE_MODES] ?: intArrayOf())
    /** Nearest focus in dioptres, 0 for a lens that cannot be set by hand. */
    val nearest: Float get() = if (CameraMetadata.CONTROL_AF_MODE_OFF in afModes) c[CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE] ?: 0f else 0f
    val whiteBalances get() = awb + if (awbLock) listOf("locked") else emptyList()
    val videoStabilisation get() = CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_ON in (c[CameraCharacteristics.CONTROL_AVAILABLE_VIDEO_STABILIZATION_MODES] ?: intArrayOf())

    fun supports(f: VideoFormat) = formats.any { it.width == f.width && it.height == f.height && f.fps in it.fps && f.codec in it.codecs && it.range == f.dynamicRange } && SegmentRecorder.findEncoder(f) != null

    fun json(): JsonObject = json("id" to id, "name" to name, "facing" to facing, "minZoom" to zoom.lower, "maxZoom" to zoom.upper, "factor" to factor, "combined" to combined,
        "formats" to formats.map { json("width" to it.width, "height" to it.height, "fps" to it.fps, "codecs" to it.codecs, "dynamicRanges" to listOf(it.range ?: "sdr")) })
}

val WB = linkedMapOf(
    "auto" to CameraMetadata.CONTROL_AWB_MODE_AUTO, "incandescent" to CameraMetadata.CONTROL_AWB_MODE_INCANDESCENT,
    "fluorescent" to CameraMetadata.CONTROL_AWB_MODE_FLUORESCENT, "daylight" to CameraMetadata.CONTROL_AWB_MODE_DAYLIGHT,
    "cloudy" to CameraMetadata.CONTROL_AWB_MODE_CLOUDY_DAYLIGHT, "shade" to CameraMetadata.CONTROL_AWB_MODE_SHADE,
)

data class Controls(
    val zoom: Float = 1f, val exposure: String = "auto", val ev: Float = 0f, val iso: Int = 100, val shutterUs: Long = 10_000,
    /** auto, locked, point or manual; [distance] goes from 0, nearest, to 1, farthest. */
    val focus: String = "auto", val focusX: Float = 0.5f, val focusY: Float = 0.5f, val distance: Float = 1f,
    val whiteBalance: String = "auto", val torch: Boolean = false, val stabilised: Boolean = false,
)

/** Camera2 session with two outputs: the recorder's encoder surface and a small YUV reader for previews and QR scanning. */
class CameraEngine(context: Context, private val onFailure: (code: String, message: String) -> Unit) {
    private val manager = context.getSystemService(CameraManager::class.java)
    private val thread = HandlerThread("dencam-camera").apply { start() }
    private val handler = Handler(thread.looper)
    private val executor = Executor { handler.post(it) }
    private val jpegWorker = Executors.newSingleThreadExecutor { Thread(it, "dencam-preview") }
    private val jpegBusy = AtomicBoolean()

    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var reader: ImageReader? = null
    private var encoder: Surface? = null
    private var lens: Lens? = null
    private var fps = 30
    @Volatile private var recording = false
    @Volatile private var controls = Controls()
    @Volatile var lastFrameMs = 0L; private set
    /** Pictures per second for the preview, 0 = none, and their width. */
    @Volatile var previewFps = 15
    @Volatile var previewWidth = 640
    /** What the camera reports with each frame, also in automatic exposure. */
    @Volatile var iso: Int? = null; private set
    @Volatile var shutterUs: Long? = null; private set
    @Volatile var distance: Float? = null; private set
    @Volatile var onPreview: ((PreviewFrame) -> Unit)? = null
    /** Full luminance plane for QR scanning while pairing. */
    @Volatile var onLuma: ((ByteArray, Int, Int) -> Unit)? = null
    private var lastJpegMs = 0L

    @Volatile private var known = emptyList<Lens>()
    @Volatile private var queriedAt = Long.MIN_VALUE / 2
    /** Cached once found. An empty answer is asked again, because the camera service can come up late after a boot. */
    val lenses: List<Lens> get() {
        val now = System.nanoTime()
        if (known.isEmpty() && now - queriedAt < 2_000_000_000) return known
        if (known.isEmpty()) queriedAt = now
        if (known.isEmpty()) known = runCatching { queryLenses() }.onFailure { android.util.Log.w("DenCam", "Lens query failed", it) }.getOrDefault(emptyList())
        return known
    }

    private fun queryLenses(): List<Lens> {
        // Android lists the main back camera first.
        val main = manager.cameraIdList.map(manager::getCameraCharacteristics).firstOrNull { it[CameraCharacteristics.LENS_FACING] == CameraMetadata.LENS_FACING_BACK }?.let(::reach)
        return manager.cameraIdList.mapNotNull { id -> describe(id, main) }
    }

    private fun describe(id: String, main: Float?): Lens? = run {
        val c = manager.getCameraCharacteristics(id)
        val caps = c[CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES] ?: return@run null
        if (CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_BACKWARD_COMPATIBLE !in caps) return@run null
        val map = c[CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP] ?: return@run null
        val ranges = c[CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES].orEmpty()
        val sizes = map.getOutputSizes(MediaCodec::class.java).orEmpty().toSet()
        val hlg = c[CameraCharacteristics.REQUEST_AVAILABLE_DYNAMIC_RANGE_PROFILES]?.takeIf { DynamicRangeProfiles.HLG10 in it.supportedProfiles }
            ?.getProfileCaptureRequestConstraints(DynamicRangeProfiles.HLG10)?.let { it.isEmpty() || DynamicRangeProfiles.STANDARD in it } == true
        val facing = when (c[CameraCharacteristics.LENS_FACING]) {
            CameraMetadata.LENS_FACING_FRONT -> "front"
            CameraMetadata.LENS_FACING_BACK -> "back"
            else -> "external"
        }
        val formats = listOf(Size(1920, 1080), Size(3840, 2160), Size(1280, 720)).filter { it in sizes }.flatMap { size ->
            val min = map.getOutputMinFrameDuration(MediaCodec::class.java, size)
            val rates = listOf(24, 25, 30, 60).filter { f -> ranges.any { it.lower == f && it.upper == f } && min <= 1_010_000_000L / f }
            val codecs = listOf("h264", "hevc").filter { k -> rates.any { SegmentRecorder.findEncoder(VideoFormat(size.width, size.height, it, k, 16_000_000)) != null } }
            // HDR is a format of its own, and only where the camera can feed the ordinary preview at the same time.
            val hdr = if (hlg) rates.filter { SegmentRecorder.findEncoder(VideoFormat(size.width, size.height, it, "hevc", 16_000_000, "hlg")) != null } else emptyList()
            listOfNotNull(
                if (rates.isEmpty() || codecs.isEmpty()) null else LensFormat(size.width, size.height, rates, codecs),
                if (hdr.isEmpty()) null else LensFormat(size.width, size.height, hdr, listOf("hevc"), "hlg"),
            )
        }
        if (formats.isEmpty()) {
            android.util.Log.w("DenCam", "Camera $id skipped: sizes=${sizes.associateWith { map.getOutputMinFrameDuration(MediaCodec::class.java, it) }} ranges=${ranges.toList()} encoder720=${SegmentRecorder.findEncoder(VideoFormat(1280, 720, 30, "h264", 16_000_000))}")
            return@run null
        }
        val focal = c[CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS]?.firstOrNull()
        val label = facing.replaceFirstChar { it.uppercase() } + " camera" + (focal?.let { " (%.1f mm)".format(it) } ?: "")
        Lens(id, label, facing, c[CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE] ?: Range(1f, 1f), c[CameraCharacteristics.SENSOR_ORIENTATION] ?: 90, formats, c,
            if (facing == "back") reach(c)?.let { r -> main?.let { m -> Math.round(r / m * 10) / 10f } }?.coerceAtLeast(0.1f) ?: 1f else 1f)
    }

    /** Focal length by sensor width: how far a lens reaches. */
    private fun reach(c: CameraCharacteristics): Float? {
        val focal = c[CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS]?.firstOrNull() ?: return null
        return c[CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE]?.width?.takeIf { it > 0 }?.let { focal / it }
    }

    @SuppressLint("MissingPermission")
    suspend fun open(lens: Lens, format: VideoFormat, encoder: Surface?, controls: Controls) {
        close()
        this.lens = lens
        fps = format.fps
        this.encoder = encoder
        this.controls = controls
        recording = false
        val map = manager.getCameraCharacteristics(lens.id)[CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP]!!
        val sizes = map.getOutputSizes(ImageFormat.YUV_420_888)
        val size = sizes.filter { it.width <= 1280 && it.height <= 720 && it.width * 9 == it.height * 16 }.maxByOrNull { it.width } ?: Size(640, 480)
        val r = ImageReader.newInstance(size.width, size.height, ImageFormat.YUV_420_888, 3)
        r.setOnImageAvailableListener({ runCatching { it.acquireLatestImage()?.use(::onImage) } }, handler)
        reader = r
        val camera = suspendCancellableCoroutine { cont ->
            manager.openCamera(lens.id, executor, object : CameraDevice.StateCallback() {
                override fun onOpened(c: CameraDevice) = if (cont.isActive) cont.resume(c) else c.close()
                override fun onDisconnected(c: CameraDevice) = lost(c, "CAMERA_DISCONNECTED", "Another app or the system took the camera")
                override fun onError(c: CameraDevice, error: Int) = lost(c, "CAMERA_ERROR", "Camera error $error")
                private fun lost(c: CameraDevice, code: String, message: String) {
                    c.close()
                    if (cont.isActive) cont.resumeWithException(IllegalStateException(message))
                    else if (device === c) { device = null; session = null; onFailure(code, message) }
                }
            })
        }
        device = camera
        val outputs = listOfNotNull(
            OutputConfiguration(r.surface).apply { timestampBase = OutputConfiguration.TIMESTAMP_BASE_MONOTONIC },
            encoder?.let {
                OutputConfiguration(it).apply {
                    timestampBase = OutputConfiguration.TIMESTAMP_BASE_MONOTONIC
                    if (format.dynamicRange == "hlg") dynamicRangeProfile = DynamicRangeProfiles.HLG10
                }
            },
        )
        session = suspendCancellableCoroutine { cont ->
            val config = SessionConfiguration(SessionConfiguration.SESSION_REGULAR, outputs, executor, object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(s: CameraCaptureSession) { if (cont.isActive) cont.resume(s) }
                override fun onConfigureFailed(s: CameraCaptureSession) {
                    if (cont.isActive) cont.resumeWithException(IllegalStateException("This camera cannot record this format with a preview"))
                }
            })
            config.sessionParameters = request(camera, false).build()
            camera.createCaptureSession(config)
        }
        repeat()
    }

    fun close() {
        val d = device
        device = null
        session = null
        d?.close()
        reader?.close()
        reader = null
        lastFrameMs = 0
        iso = null
        shutterUs = null
        distance = null
    }

    fun release() {
        close()
        jpegWorker.shutdown()
        thread.quitSafely()
    }

    /** Adds or removes the encoder from the running request; no reconfiguration, so preview never stutters. */
    fun setRecording(on: Boolean) { recording = on; repeat() }
    fun apply(c: Controls) { controls = c; repeat() }

    private fun repeat() {
        val d = device ?: return
        val s = session ?: return
        try {
            if (controls.focus == "point") {
                s.capture(request(d, recording).apply { set(CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_START) }.build(), null, handler)
            }
            s.setRepeatingRequest(request(d, recording).build(), measured, handler)
        } catch (e: CameraAccessException) {
            onFailure("CAMERA_ERROR", e.message ?: "Camera access failed")
        } catch (_: IllegalStateException) {
            // Session closed underneath us; the device callback reports the reason.
        }
    }

    private val measured = object : CameraCaptureSession.CaptureCallback() {
        override fun onCaptureCompleted(s: CameraCaptureSession, r: CaptureRequest, result: TotalCaptureResult) {
            iso = result[CaptureResult.SENSOR_SENSITIVITY]
            shutterUs = result[CaptureResult.SENSOR_EXPOSURE_TIME]?.div(1000)
            distance = lens?.nearest?.takeIf { it > 0 }?.let { n -> result[CaptureResult.LENS_FOCUS_DISTANCE]?.let { (1 - it / n).coerceIn(0f, 1f) } }
        }
    }

    private fun request(d: CameraDevice, withEncoder: Boolean): CaptureRequest.Builder {
        val l = lens!!
        val c = controls
        return d.createCaptureRequest(CameraDevice.TEMPLATE_RECORD).apply {
            addTarget(reader!!.surface)
            if (withEncoder) encoder?.let(::addTarget)
            set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, Range(fps, fps))
            set(CaptureRequest.CONTROL_AE_ANTIBANDING_MODE, CameraMetadata.CONTROL_AE_ANTIBANDING_MODE_AUTO)
            set(CaptureRequest.CONTROL_ZOOM_RATIO, l.zoom.clamp(c.zoom))
            val isos = l.iso
            val shutters = l.shutterNs
            if (c.exposure == "manual" && isos != null && shutters != null) {
                val frame = 1_000_000_000L / fps
                set(CaptureRequest.CONTROL_AE_MODE, CameraMetadata.CONTROL_AE_MODE_OFF)
                set(CaptureRequest.SENSOR_SENSITIVITY, isos.clamp(c.iso))
                set(CaptureRequest.SENSOR_EXPOSURE_TIME, minOf(shutters.clamp(c.shutterUs * 1000), frame)) // longer would lower the frame rate
                set(CaptureRequest.SENSOR_FRAME_DURATION, frame)
            } else set(CaptureRequest.CONTROL_AE_LOCK, c.exposure == "locked" && l.aeLock)
            if (c.torch && l.torch) set(CaptureRequest.FLASH_MODE, CameraMetadata.FLASH_MODE_TORCH)
            // The template may turn this on by itself, so both states are set.
            set(CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE, if (c.stabilised && l.videoStabilisation) CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_ON else CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_OFF)
            if (l.evStep > 0) set(CaptureRequest.CONTROL_AE_EXPOSURE_COMPENSATION, l.evRange.clamp(Math.round(c.ev / l.evStep)))
            if (c.whiteBalance == "locked") set(CaptureRequest.CONTROL_AWB_LOCK, l.awbLock)
            else WB[c.whiteBalance]?.let { set(CaptureRequest.CONTROL_AWB_MODE, it) }
            val continuous = CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO in l.afModes
            val auto = CameraMetadata.CONTROL_AF_MODE_AUTO in l.afModes
            when {
                c.focus == "manual" && l.nearest > 0 -> { set(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_OFF); set(CaptureRequest.LENS_FOCUS_DISTANCE, l.nearest * (1 - c.distance)) }
                c.focus == "auto" && continuous -> set(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO)
                auto -> set(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_AUTO)
            }
            if (c.focus == "point") {
                val a = l.active
                val half = a.width() / 14
                val x = (a.left + c.focusX * a.width()).toInt().coerceIn(a.left + half, a.right - half)
                val y = (a.top + c.focusY * a.height()).toInt().coerceIn(a.top + half, a.bottom - half)
                val area = arrayOf(MeteringRectangle(Rect(x - half, y - half, x + half, y + half), MeteringRectangle.METERING_WEIGHT_MAX - 1))
                if (l.afRegions) set(CaptureRequest.CONTROL_AF_REGIONS, area)
                if (l.aeRegions) set(CaptureRequest.CONTROL_AE_REGIONS, area)
            }
        }
    }

    private fun onImage(image: Image) {
        val now = System.nanoTime() / 1_000_000
        lastFrameMs = now
        onLuma?.let { cb ->
            val p = image.planes[0]
            val row = ByteArray(image.width * image.height)
            for (y in 0 until image.height) { p.buffer.position(y * p.rowStride); p.buffer.get(row, y * image.width, image.width) }
            cb(row, image.width, image.height)
        }
        val sink = onPreview ?: return
        val rate = previewFps
        // Half a camera frame of tolerance; without it 15 of 30 frames would become 10.
        if (rate <= 0 || abs(now - lastJpegMs) < 1000 / rate - 500 / fps || !jpegBusy.compareAndSet(false, true)) return
        lastJpegMs = now
        val step = Math.round(image.width / previewWidth.toFloat()).coerceAtLeast(1)
        val width = image.width / step and 1.inv()
        val height = image.height / step and 1.inv()
        val nv21 = try { nv21(image, step, width, height) } catch (e: Exception) { jpegBusy.set(false); return }
        jpegWorker.execute {
            try {
                val out = ByteArrayOutputStream(48 * 1024)
                YuvImage(nv21, ImageFormat.NV21, width, height, null).compressToJpeg(Rect(0, 0, width, height), if (width > 640) 65 else 60, out)
                sink(PreviewFrame(out.toByteArray(), width, height, now))
            } finally {
                jpegBusy.set(false)
            }
        }
    }

    private fun nv21(image: Image, step: Int, width: Int, height: Int): ByteArray {
        val out = ByteArray(width * height * 3 / 2)
        fun plane(p: Image.Plane, w: Int, h: Int, start: Int, outStep: Int) {
            val b = p.buffer
            val row = ByteArray(p.rowStride)
            var o = start
            for (y in 0 until h) {
                val at = y * step * p.rowStride
                val n = minOf(p.rowStride, b.capacity() - at)
                b.position(at)
                b.get(row, 0, n)
                if (outStep == 1 && step == 1 && p.pixelStride == 1) { System.arraycopy(row, 0, out, o, w); o += w; continue }
                var i = 0
                for (x in 0 until w) { out[o] = row[i]; o += outStep; i += step * p.pixelStride }
            }
        }
        plane(image.planes[0], width, height, 0, 1)
        plane(image.planes[2], width / 2, height / 2, width * height, 2)
        plane(image.planes[1], width / 2, height / 2, width * height + 1, 2)
        return out
    }
}
