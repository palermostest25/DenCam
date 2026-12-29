package app.dencam.camera.media

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTimestamp
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaRecorder
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.view.Surface
import app.dencam.camera.core.VideoFormat
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import kotlin.math.roundToInt

class ClosedSegment(
    val seq: Int, val partial: File, val startPtsUs: Long, val durationMs: Long, val frames: Long, val gapBeforeUs: Long, val hasAudio: Boolean,
)

/**
 * One continuously running hardware encoder feeding a chain of MP4 containers.
 *
 * The encoder never stops between segments. When a keyframe arrives after the target length, that very sample opens the
 * next container, so no frame is lost at the boundary. Audio is split at the same timestamp. All muxer work happens on a
 * single thread; hashing and publishing happen on another so disk reads cannot stall the encoder.
 */
class SegmentRecorder(val format: VideoFormat, private val withAudio: Boolean, private val segmentMs: Long, private val listener: Listener) {
    interface Listener {
        fun onFirstSample(ptsUs: Long)
        fun onSegmentOpened(seq: Int)
        /** Runs on the finaliser thread; the container is closed and synced. */
        fun onSegmentClosed(segment: ClosedSegment)
        fun onAudioLost(message: String)
        fun onFailure(code: String, message: String)
        /** All segments were handed to [onSegmentClosed]. */
        fun onFinished()
    }

    private class Sample(val video: Boolean, val data: ByteBuffer, val info: MediaCodec.BufferInfo)

    private inner class Segment(val seq: Int, val startUs: Long, val gapUs: Long) {
        val file = File(directory, "%06d.partial".format(seq))
        private val raf = RandomAccessFile(file, "rw")
        private val muxer = MediaMuxer(raf.fd, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4).apply { setOrientationHint(rotation) }
        private val videoTrack = muxer.addTrack(videoFormat!!)
        private val audioTrack = audioFormat?.let(muxer::addTrack)
        var frames = 0L
        var audioSamples = 0L
        var lastVideoUs = startUs
        var endUs = Long.MAX_VALUE
        init { muxer.start() }

        fun write(s: Sample) {
            val track = if (s.video) videoTrack else audioTrack ?: return
            val at = s.info.presentationTimeUs
            if (at < startUs) return
            val info = MediaCodec.BufferInfo().apply { set(s.info.offset, s.info.size, at - startUs, s.info.flags) }
            muxer.writeSampleData(track, s.data, info)
            if (s.video) { frames++; lastVideoUs = at } else audioSamples++
            bytesWritten += s.info.size
        }

        fun close(): ClosedSegment {
            val end = if (endUs != Long.MAX_VALUE) endUs else lastVideoUs + frameUs
            // An empty last sample tells the container how long the final frame lasts. Without it a file with a single frame has no length.
            if (frames > 0) muxer.writeSampleData(videoTrack, ByteBuffer.allocateDirect(1), MediaCodec.BufferInfo().apply { set(0, 0, end - startUs, MediaCodec.BUFFER_FLAG_END_OF_STREAM) })
            muxer.stop()
            muxer.release()
            raf.fd.sync()
            raf.close()
            return ClosedSegment(seq, file, startUs - firstPtsUs, (end - startUs) / 1000, frames, gapUs, audioSamples > 0)
        }

        fun abandon() {
            runCatching { muxer.release() }
            runCatching { raf.close() }
        }
    }

    private val thread = HandlerThread("dencam-recorder").apply { start() }
    private val handler = Handler(thread.looper)
    private val finaliser = Executors.newSingleThreadExecutor { Thread(it, "dencam-finaliser") }
    private val frameUs = 1_000_000L / format.fps
    private val encoder: MediaCodec
    val surface: Surface

    private var directory: File? = null
    private var rotation = 0
    private var gateUs = Long.MAX_VALUE
    private var firstPtsUs = -1L
    private var videoFormat: MediaFormat? = null
    private var audioFormat: MediaFormat? = null
    private var audioWanted = withAudio
    private val pending = ArrayDeque<Sample>()
    private var current: Segment? = null
    private var closing: Segment? = null
    private var failed = false
    private var finishing = false
    private var released = false
    private var audioThread: Thread? = null
    @Volatile private var audioRunning = false

    @Volatile var samples = 0L; private set
    @Volatile var dropped = 0L; private set
    @Volatile var bytesWritten = 0L; private set
    @Volatile var lastPtsUs = 0L; private set

    init {
        val mime = if (format.codec == "hevc") MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        val config = MediaFormat.createVideoFormat(mime, format.width, format.height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, format.bitrate)
            setInteger(MediaFormat.KEY_FRAME_RATE, format.fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            setInteger(MediaFormat.KEY_PRIORITY, 0)
            setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
            val hlg = format.dynamicRange == "hlg"
            if (hlg) setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10)
            setInteger(MediaFormat.KEY_COLOR_STANDARD, if (hlg) MediaFormat.COLOR_STANDARD_BT2020 else MediaFormat.COLOR_STANDARD_BT709)
            setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
            setInteger(MediaFormat.KEY_COLOR_TRANSFER, if (hlg) MediaFormat.COLOR_TRANSFER_HLG else MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
        }
        val name = findEncoder(format) ?: throw IllegalStateException("No encoder supports ${format.label}")
        encoder = MediaCodec.createByCodecName(name)
        encoder.setCallback(object : MediaCodec.Callback() {
            override fun onInputBufferAvailable(codec: MediaCodec, index: Int) = Unit
            override fun onOutputFormatChanged(codec: MediaCodec, f: MediaFormat) { videoFormat = f }
            override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) = fail("ENCODER_ERROR", e.diagnosticInfo)
            override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
                try {
                    val config = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
                    if (!config && info.size > 0 && !failed) onVideo(codec.getOutputBuffer(index)!!, info)
                    codec.releaseOutputBuffer(index, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) finish()
                } catch (e: Exception) {
                    fail("WRITE_ERROR", e.message ?: e.javaClass.simpleName)
                }
            }
        }, handler)
        try {
            encoder.configure(config, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            surface = encoder.createInputSurface()
            encoder.start()
        } catch (e: Exception) {
            encoder.release()
            thread.quitSafely()
            throw e
        }
    }

    /** Accept the first keyframe at or after [notBeforeUs] on the monotonic clock. */
    fun start(directory: File, rotation: Int, notBeforeUs: Long) {
        handler.post {
            this.directory = directory
            this.rotation = rotation
            gateUs = notBeforeUs
            if (audioWanted) startAudio()
            val wait = (notBeforeUs - System.nanoTime() / 1000) / 1000
            handler.postDelayed({ requestKeyframe() }, wait.coerceAtLeast(0))
        }
    }

    private fun requestKeyframe() {
        if (!released) runCatching { encoder.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) }) }
    }

    /** Flushes the encoder and finalises. Safe to call once frames stopped arriving, for whatever reason. */
    fun stop() {
        handler.post {
            if (finishing || failed) return@post
            finishing = true
            audioRunning = false
            runCatching { encoder.signalEndOfInputStream() }
            handler.postDelayed({ finish() }, 2500) // a dead camera can leave the encoder without an EOS
        }
    }

    fun release() {
        audioRunning = false
        handler.post {
            if (!released) {
                released = true
                runCatching { encoder.stop() }
                encoder.release()
                surface.release()
            }
            finaliser.shutdown()
            thread.quitSafely()
        }
    }

    private fun onVideo(data: ByteBuffer, info: MediaCodec.BufferInfo) {
        val at = info.presentationTimeUs
        val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
        if (firstPtsUs < 0) {
            if (!key || at < gateUs) { if (!key && at >= gateUs) requestKeyframe(); return }
            firstPtsUs = at
        } else {
            val step = ((at - lastPtsUs).toDouble() / frameUs).roundToInt()
            if (step > 1) dropped += step - 1
        }
        val sample = Sample(true, data, info)
        if (current == null && !open(sample)) return
        val c = current!!
        if (key && at - c.startUs >= segmentMs * 1000) {
            closing?.let(::close)
            c.endUs = at
            closing = c
            current = Segment(c.seq + 1, at, at - (c.lastVideoUs + frameUs))
            listener.onSegmentOpened(c.seq + 1)
            if (audioFormat == null) closing?.let(::close).also { closing = null }
        }
        // Audio normally trails video by a few frames; one second without it means it is not coming.
        closing?.let { if (at - it.endUs > 1_000_000) { close(it); closing = null } }
        current!!.write(sample)
        accept(at)
    }

    private fun accept(at: Long) {
        val first = samples == 0L
        lastPtsUs = at
        samples++
        if (first) listener.onFirstSample(at)
    }

    /** Opens the first container once both track formats are known; until then samples are held in memory. */
    private fun open(sample: Sample): Boolean {
        if (audioWanted && audioFormat == null) {
            if (sample.info.presentationTimeUs - firstPtsUs < 1_500_000) {
                pending += copy(sample)
                lastPtsUs = sample.info.presentationTimeUs
                return false
            }
            audioLost("Microphone delivered no audio; recording video only")
        }
        current = Segment(1, firstPtsUs, 0)
        listener.onSegmentOpened(1)
        while (pending.isNotEmpty()) {
            val s = pending.removeFirst()
            current!!.write(s)
            if (s.video) accept(s.info.presentationTimeUs)
        }
        return true
    }

    private fun onAudio(s: Sample) {
        if (failed || firstPtsUs < 0 || s.info.presentationTimeUs < firstPtsUs) return
        val c = current ?: run { pending += s; return }
        val old = closing
        if (old != null && s.info.presentationTimeUs < old.endUs) return old.write(s)
        if (old != null) { close(old); closing = null }
        c.write(s)
    }

    private fun close(s: Segment) {
        val closed = s.close()
        finaliser.execute {
            try { listener.onSegmentClosed(closed) } catch (e: Exception) { listener.onFailure("FINALISE_ERROR", e.message ?: "Could not finalise segment") }
        }
    }

    private fun finish() {
        if (failed || released && current == null) return
        finishing = true
        audioRunning = false
        try {
            closing?.let(::close)
            current?.takeIf { it.frames > 0 }?.let(::close)
        } catch (e: Exception) {
            return fail("WRITE_ERROR", e.message ?: "Could not close the last segment")
        }
        closing = null
        current = null
        failed = true // nothing more may be written
        finaliser.execute(listener::onFinished)
    }

    private fun fail(code: String, message: String) {
        if (failed) return
        failed = true
        audioRunning = false
        closing?.let { runCatching { close(it) }.onFailure { _ -> it.abandon() } }
        current?.let { runCatching { close(it) }.onFailure { _ -> it.abandon() } }
        closing = null
        current = null
        listener.onFailure(code, message)
        finaliser.execute(listener::onFinished)
    }

    private fun audioLost(message: String) {
        audioWanted = false
        audioRunning = false
        listener.onAudioLost(message)
    }

    private fun copy(s: Sample): Sample {
        val b = ByteBuffer.allocateDirect(s.info.size)
        s.data.position(s.info.offset).limit(s.info.offset + s.info.size)
        b.put(s.data).flip()
        return Sample(s.video, b, MediaCodec.BufferInfo().apply { set(0, s.info.size, s.info.presentationTimeUs, s.info.flags) })
    }

    @SuppressLint("MissingPermission") // the controller only asks for audio when the permission is granted
    private fun startAudio() {
        audioRunning = true
        audioThread = Thread({
            var record: AudioRecord? = null
            var codec: MediaCodec? = null
            try {
                val min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
                record = AudioRecord(MediaRecorder.AudioSource.CAMCORDER, RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, maxOf(min * 4, RATE))
                check(record.state == AudioRecord.STATE_INITIALIZED) { "Microphone unavailable" }
                codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
                codec.configure(MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, RATE, 1).apply {
                    setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                    setInteger(MediaFormat.KEY_BIT_RATE, 128_000)
                    setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 8192)
                }, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                codec.start()
                record.startRecording()
                check(record.recordingState == AudioRecord.RECORDSTATE_RECORDING) { "Microphone is in use" }
                pump(record, codec)
            } catch (e: Exception) {
                handler.post { if (!failed && !finishing) audioLost("Microphone stopped: ${e.message}") }
            } finally {
                runCatching { record?.stop() }
                record?.release()
                runCatching { codec?.stop() }
                codec?.release()
            }
        }, "dencam-audio").apply { priority = Thread.MAX_PRIORITY; start() }
    }

    private fun pump(record: AudioRecord, codec: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        val stamp = AudioTimestamp()
        var read = 0L
        var lastUs = 0L
        while (audioRunning) {
            val index = codec.dequeueInputBuffer(20_000)
            if (index >= 0) {
                val buffer = codec.getInputBuffer(index)!!
                val n = record.read(buffer, minOf(buffer.capacity(), 2048))
                check(n >= 0) { "read error $n" }
                val frames = n / 2
                val ns = if (record.getTimestamp(stamp, AudioTimestamp.TIMEBASE_MONOTONIC) == AudioRecord.SUCCESS) {
                    stamp.nanoTime + (read - stamp.framePosition) * 1_000_000_000L / RATE
                } else {
                    System.nanoTime() - frames * 1_000_000_000L / RATE
                }
                read += frames
                lastUs = maxOf(ns / 1000, lastUs + 1)
                codec.queueInputBuffer(index, 0, n, lastUs, 0)
            }
            while (true) {
                val out = codec.dequeueOutputBuffer(info, 0)
                if (out == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val f = codec.outputFormat
                    handler.post { audioFormat = f }
                } else if (out >= 0) {
                    if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                        val s = copy(Sample(false, codec.getOutputBuffer(out)!!, info))
                        handler.post { try { onAudio(s) } catch (e: Exception) { fail("WRITE_ERROR", e.message ?: "Audio write failed") } }
                    }
                    codec.releaseOutputBuffer(out, false)
                } else break
            }
        }
    }

    companion object {
        private const val RATE = 48_000

        fun findEncoder(f: VideoFormat): String? = encoderFor(f)?.first

        /** The bitrate this phone will really use. Studio always sees the effective value. */
        fun effective(f: VideoFormat): VideoFormat = encoderFor(f)?.let { (_, range) -> f.copy(bitrate = range.clamp(f.bitrate)) } ?: f

        private fun encoderFor(f: VideoFormat): Pair<String, android.util.Range<Int>>? {
            val mime = if (f.codec == "hevc") MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
            return MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
                .filter { it.isEncoder && mime in it.supportedTypes }
                .sortedByDescending { it.isHardwareAccelerated }
                .firstNotNullOfOrNull {
                    val caps = it.getCapabilitiesForType(mime)
                    val v = caps.videoCapabilities ?: return@firstNotNullOfOrNull null
                    if (f.dynamicRange != null && (f.dynamicRange != "hlg" || caps.profileLevels.none { p -> p.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10 })) return@firstNotNullOfOrNull null
                    if (v.areSizeAndRateSupported(f.width, f.height, f.fps.toDouble())) it.name to v.bitrateRange else null
                }
        }
    }
}
