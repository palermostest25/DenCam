package app.dencam.camera.core

import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.UUID
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject

data class Clip(
    val clipId: String, val seq: Int, val file: String, val bytes: Long, val sha256: String,
    val startPtsUs: Long, val startMonoMs: Long, val durationMs: Long,
    val width: Int, val height: Int, val fps: Int, val codec: String, val rotation: Int,
    val frames: Long, val gapBeforeUs: Long, val audioCodec: String?, val recovered: Boolean, val dynamicRange: String? = null,
) {
    fun json() = json(
        "clipId" to clipId, "seq" to seq, "file" to file, "bytes" to bytes, "sha256" to sha256, "startPtsUs" to startPtsUs,
        "startMonoMs" to startMonoMs, "durationMs" to durationMs, "width" to width, "height" to height, "fps" to fps,
        "codec" to codec, "rotation" to rotation, "frames" to frames, "gapBeforeUs" to gapBeforeUs,
        "audioCodec" to audioCodec, "recovered" to recovered, "dynamicRange" to (dynamicRange ?: "sdr"),
    )

    companion object {
        fun of(o: JsonObject) = Clip(
            o.str("clipId")!!, o.long("seq")!!.toInt(), o.str("file")!!, o.long("bytes")!!, o.str("sha256")!!,
            o.long("startPtsUs")!!, o.long("startMonoMs")!!, o.long("durationMs")!!,
            o.long("width")!!.toInt(), o.long("height")!!.toInt(), o.long("fps")!!.toInt(), o.str("codec")!!,
            o.long("rotation")!!.toInt(), o.long("frames")!!, o.long("gapBeforeUs")!!, o.str("audioCodec"), o.bool("recovered") ?: false,
            o.str("dynamicRange")?.takeIf { it != "sdr" },
        )
    }
}

data class CorruptFile(val file: String, val bytes: Long, val reason: String)

data class Session(
    val id: String, val name: String, val studioId: String, val startedUtcMs: Long, val requestedStartMonoMs: Long?,
    val format: VideoFormat, val rotation: Int,
    val state: RecState = RecState.START_PENDING, val firstSampleMonoMs: Long? = null,
    val clips: List<Clip> = emptyList(), val corrupt: List<CorruptFile> = emptyList(),
    val verified: Set<String> = emptySet(), val deleted: Set<String> = emptySet(),
) {
    /** Clips whose media still exists on the phone. */
    val present get() = clips.filter { it.clipId !in deleted }

    fun manifest() = json(
        "type" to "MANIFEST", "sessionId" to id, "sessionName" to name, "studioId" to studioId, "state" to state,
        "startedUtcMs" to startedUtcMs, "firstSampleMonoMs" to firstSampleMonoMs, "requestedStartMonoMs" to requestedStartMonoMs,
        "clips" to present.map { it.json() },
        "corrupt" to corrupt.map { json("file" to it.file, "bytes" to it.bytes, "reason" to it.reason) },
    )
}

/** What a media probe found inside a finished container. */
data class Probe(val durationMs: Long, val width: Int, val height: Int, val rotation: Int, val frames: Long, val audioCodec: String?)

/**
 * Append-only journal per session directory. Every line is flushed to storage before the event is considered to have
 * happened. State is always rebuilt by replaying the journal, so a killed process loses at most an unfinished tail.
 */
class SessionStore(private val root: File, private val probe: (File) -> Probe?) {
    private val sessions = LinkedHashMap<String, Session>()
    private val lock = Any()

    init {
        root.mkdirs()
        root.listFiles { f -> f.isDirectory }.orEmpty().sortedBy { it.name }.forEach { dir ->
            replay(dir)?.let { sessions[it.id] = reconcile(dir, it) }
        }
    }

    fun all(): List<Session> = synchronized(lock) { sessions.values.sortedByDescending { it.startedUtcMs } }
    operator fun get(id: String): Session? = synchronized(lock) { sessions[id] }
    fun dir(id: String) = File(root, id)
    fun file(id: String, clip: Clip) = File(dir(id), clip.file)

    fun begin(s: Session): Session = synchronized(lock) {
        require(UUID_PATTERN.matches(s.id)) { "Session id" }
        check(s.id !in sessions) { "Session exists" }
        check(dir(s.id).mkdirs()) { "Cannot create session directory" }
        append(s.id, json("e" to "BEGIN", "id" to s.id, "name" to s.name, "studioId" to s.studioId, "utc" to s.startedUtcMs,
            "requested" to s.requestedStartMonoMs, "format" to s.format.json(false), "rotation" to s.rotation))
        sessions[s.id] = s
        s
    }

    fun firstSample(id: String, monoMs: Long) = update(id, json("e" to "FIRST_SAMPLE", "mono" to monoMs))
    fun segmentOpened(id: String, seq: Int) = update(id, json("e" to "SEGMENT_OPEN", "seq" to seq))
    fun state(id: String, state: RecState) = update(id, json("e" to "STATE", "state" to state))
    fun corrupt(id: String, c: CorruptFile) =
        update(id, json("e" to "CORRUPT", "file" to c.file, "bytes" to c.bytes, "reason" to c.reason))
    fun verified(id: String, clipId: String) = update(id, json("e" to "VERIFIED", "clipId" to clipId))

    /** Hashes a closed container, publishes it under its final name, then journals it. */
    fun publish(id: String, partial: File, clip: Clip): Clip {
        check(Mp4.isComplete(partial)) { "Container is not complete" }
        val done = clip.copy(bytes = partial.length(), sha256 = sha256(partial))
        val target = File(dir(id), clip.file)
        check(!target.exists()) { "Refusing to overwrite ${clip.file}" }
        check(partial.renameTo(target)) { "Cannot publish ${clip.file}" }
        update(id, json("e" to "CLIP", "clip" to done.json()))
        return done
    }

    /** Only clips Studio confirmed as verified can be removed. */
    fun deleteVerified(id: String, clipIds: Collection<String>): Boolean {
        val s = get(id) ?: return false
        if (!s.verified.containsAll(clipIds)) return false
        s.present.filter { it.clipId in clipIds }.forEach {
            update(id, json("e" to "DELETED", "clipId" to it.clipId))
            file(id, it).delete()
        }
        return true
    }

    private fun update(id: String, event: JsonObject): Session = synchronized(lock) {
        val s = checkNotNull(sessions[id]) { "Unknown session" }
        append(id, event)
        apply(s, event).also { sessions[id] = it }
    }

    private fun append(id: String, event: JsonObject) {
        FileOutputStream(File(dir(id), JOURNAL), true).use {
            it.write((event.toString() + "\n").toByteArray())
            it.fd.sync()
        }
    }

    private fun replay(dir: File): Session? {
        val journal = File(dir, JOURNAL).takeIf { it.exists() } ?: return null
        val raw = journal.readText()
        val torn = raw.isNotEmpty() && !raw.endsWith("\n")
        val lines = raw.split("\n").filter { it.isNotBlank() }
        // A torn last line is the only damage an append-only file can get from a crash.
        val events = lines.mapNotNull { l -> runCatching { Json.parseToJsonElement(l).jsonObject }.getOrNull() }
        if (torn) RandomAccessFile(journal, "rw").use { it.seek(it.length()); it.write('\n'.code) }
        val b = events.firstOrNull { it.str("e") == "BEGIN" } ?: return null
        val first = Session(
            b.str("id") ?: return null, b.str("name").orEmpty(), b.str("studioId").orEmpty(), b.long("utc") ?: 0, b.long("requested"),
            b.obj("format")?.let(VideoFormat::of) ?: VideoFormat.DEFAULT, b.long("rotation")?.toInt() ?: 0,
        )
        if (first.id != dir.name) return null
        return events.fold(first, ::apply)
    }

    private fun apply(s: Session, e: JsonObject): Session = when (e.str("e")) {
        "FIRST_SAMPLE" -> s.copy(firstSampleMonoMs = e.long("mono"), state = RecState.RECORDING)
        "STATE" -> s.copy(state = RecState.valueOf(e.str("state")!!))
        "CLIP" -> s.copy(clips = (s.clips + Clip.of(e.obj("clip")!!)).sortedBy { it.seq })
        "CORRUPT" -> s.copy(corrupt = s.corrupt + CorruptFile(e.str("file")!!, e.long("bytes") ?: 0, e.str("reason").orEmpty()))
        "VERIFIED" -> s.copy(verified = s.verified + e.str("clipId")!!)
        "DELETED" -> s.copy(deleted = s.deleted + e.str("clipId")!!)
        else -> s
    }

    /** Runs once per launch: salvage finished containers, label the unfinished tail, never claim success. */
    private fun reconcile(dir: File, loaded: Session): Session {
        var s = loaded
        fun log(e: JsonObject) { append(s.id, e); s = apply(s, e) }
        // The app may have ended between noting a deletion and doing it.
        s.clips.filter { it.clipId in s.deleted }.forEach { File(dir, it.file).delete() }
        val known = s.clips.map { it.file }.toSet() + s.corrupt.map { it.file }
        for (f in dir.listFiles().orEmpty().sortedBy { it.name }) {
            val seq = MEDIA.matchEntire(f.name)?.groupValues?.get(1)?.toInt() ?: continue
            val finalName = "%06d.mp4".format(seq)
            if (f.name in known) continue
            val found = if (finalName !in known && Mp4.isComplete(f)) runCatching { probe(f) }.getOrNull() else null
            if (found == null) {
                val bad = if (f.extension == "corrupt") f else File(dir, "%06d.corrupt".format(seq)).also { f.renameTo(it) }
                if (bad.name !in known) {
                    log(json("e" to "CORRUPT", "file" to bad.name, "bytes" to bad.length(),
                        "reason" to "Recording ended before this segment was finalised"))
                }
                continue
            }
            val target = File(dir, finalName)
            if (f != target && !f.renameTo(target)) continue
            val previous = s.clips.lastOrNull { it.seq < seq }
            val start = previous?.let { it.startPtsUs + it.durationMs * 1000 } ?: 0
            log(json("e" to "CLIP", "clip" to Clip(
                UUID.randomUUID().toString(), seq, finalName, target.length(), sha256(target), start,
                (s.firstSampleMonoMs ?: 0) + start / 1000, found.durationMs, found.width, found.height, s.format.fps, s.format.codec,
                found.rotation, found.frames, 0, found.audioCodec, recovered = true, s.format.dynamicRange,
            ).json()))
        }
        if (s.state.busy) log(json("e" to "STATE", "state" to RecState.INTERRUPTED))
        return s
    }

    companion object {
        const val JOURNAL = "journal.jsonl"
        private val MEDIA = Regex("([0-9]{6})\\.(mp4|partial|corrupt)")
        val UUID_PATTERN = Regex("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")

        fun sha256(file: File): String {
            val md = MessageDigest.getInstance("SHA-256")
            val buffer = ByteArray(1 shl 18)
            FileInputStream(file).use { while (true) { val n = it.read(buffer); if (n < 0) break; md.update(buffer, 0, n) } }
            return md.digest().hex()
        }
    }
}

/** Walks top-level MP4 boxes: a playable file has moov and mdat and its boxes fill the file exactly. */
object Mp4 {
    fun isComplete(file: File): Boolean = runCatching {
        RandomAccessFile(file, "r").use { f ->
            val length = f.length()
            var at = 0L
            var moov = false
            var mdat = false
            while (at < length) {
                if (length - at < 8) return false
                f.seek(at)
                var size = f.readInt().toLong() and 0xffffffffL
                val type = ByteArray(4).also(f::readFully).decodeToString()
                var header = 8L
                if (size == 1L) { size = f.readLong(); header = 16 }
                if (size == 0L || size < header || at + size > length) return false
                if (type == "moov") moov = size > header
                if (type == "mdat") mdat = mdat || size > header
                at += size
            }
            moov && mdat
        }
    }.getOrDefault(false)
}
