package app.dencam.camera.core

import java.io.DataInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.URI
import java.net.URLDecoder
import java.security.MessageDigest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull

/** DenCam protocol v1. Normative text: docs/protocol-v1.md */
object Protocol {
    const val MAJOR = 1
    const val MINOR = 3
    const val DEFAULT_PORT = 47800
    const val CHUNK_BYTES = 4 * 1024 * 1024
    const val GENTLE_CHUNK_BYTES = 512 * 1024
    const val SERVICE_TYPE = "_dencam._tcp"

    fun signaturePayload(channel: String, deviceId: String, nonce: String, fingerprint: String): ByteArray =
        "dencam-v1\n$channel\n$deviceId\n$nonce\n$fingerprint".toByteArray()

    fun sha256Hex(data: ByteArray, length: Int = data.size): String =
        MessageDigest.getInstance("SHA-256").run { update(data, 0, length); digest().hex() }

    fun deviceId(spki: ByteArray) = sha256Hex(spki).take(32)

    fun shortFingerprint(fingerprint: String) = fingerprint.take(16).uppercase().chunked(4).joinToString("-")

    fun normaliseCode(code: String) = code.filterNot { it.isWhitespace() || it == '-' }.uppercase()
}

fun ByteArray.hex(): String = joinToString("") { "%02x".format(it) }

class ProtocolException(message: String, val code: String = "BAD_REQUEST") : IOException(message)

class Frame(val header: JsonObject, val body: ByteArray, val bodyLength: Int = body.size) {
    val type: String get() = header.str("type") ?: ""
}

class FrameLimits(val header: Int, val body: Int) {
    companion object {
        val PRE_AUTH = FrameLimits(16 * 1024, 0)
        val POST_AUTH = FrameLimits(1024 * 1024, 8 * 1024 * 1024)
    }
}

object Frames {
    fun write(out: OutputStream, header: JsonObject, body: ByteArray = ByteArray(0), length: Int = body.size) {
        val raw = header.toString().toByteArray()
        val head = ByteArray(8 + raw.size)
        putInt(head, 0, raw.size)
        putInt(head, 4, length)
        raw.copyInto(head, 8)
        out.write(head)
        if (length > 0) out.write(body, 0, length)
        out.flush()
    }

    fun read(input: InputStream, limits: FrameLimits): Frame {
        val data = DataInputStream(input)
        val headerLength = data.readInt()
        val bodyLength = data.readInt()
        if (headerLength !in 1..limits.header || bodyLength !in 0..limits.body) throw ProtocolException("Frame limit exceeded")
        val raw = ByteArray(headerLength).also(data::readFully)
        val body = ByteArray(bodyLength).also(data::readFully)
        val header = runCatching { Json.parseToJsonElement(raw.decodeToString(throwOnInvalidSequence = true)).jsonObject }
            .getOrElse { throw ProtocolException("Invalid frame header") }
        if (header.str("type") == null) throw ProtocolException("Frame has no type")
        return Frame(header, body)
    }

    private fun putInt(target: ByteArray, at: Int, value: Int) {
        for (i in 0..3) target[at + i] = (value ushr (24 - 8 * i)).toByte()
    }
}

/** Contents of a pairing QR code or link. */
data class PairOffer(val hosts: List<String>, val port: Int, val fingerprint: String, val token: String, val name: String) {
    companion object {
        private val HOST = Regex("[A-Za-z0-9.:%_-]{1,253}")
        private val HEX64 = Regex("[0-9a-f]{64}")
        private val HEX32 = Regex("[0-9a-f]{32}")

        fun parse(text: String): PairOffer? {
            val uri = runCatching { URI(text.trim()) }.getOrNull() ?: return null
            if (uri.scheme != "dencam" || uri.rawAuthority != "pair") return null
            val q = (uri.rawQuery ?: "").split("&").mapNotNull {
                val i = it.indexOf('=')
                if (i <= 0) null else it.substring(0, i) to
                    (runCatching { URLDecoder.decode(it.substring(i + 1), "UTF-8") }.getOrNull() ?: return null)
            }.toMap()
            val hosts = q["h"].orEmpty().split(",").filter { it.isNotEmpty() }
            val port = q["p"]?.toIntOrNull() ?: 0
            val ok = q["v"] == "1" && hosts.size in 1..8 && hosts.all(HOST::matches) && port in 1..65535 &&
                HEX64.matches(q["fp"].orEmpty()) && HEX32.matches(q["t"].orEmpty())
            return if (ok) PairOffer(hosts, port, q.getValue("fp"), q.getValue("t"), q["n"].orEmpty().take(64)) else null
        }
    }
}

enum class RecState {
    NOT_ARMED, PREVIEW, PREFLIGHT_BLOCKED, READY, START_PENDING, RECORDING, STOP_PENDING, FINALISING, COMPLETE, INTERRUPTED, ERROR;

    val busy get() = this == START_PENDING || this == RECORDING || this == STOP_PENDING || this == FINALISING

    fun canBecome(next: RecState) = next == this || next in transitions.getValue(this)

    companion object {
        private val idle = setOf(NOT_ARMED, PREVIEW, PREFLIGHT_BLOCKED, READY)
        val transitions: Map<RecState, Set<RecState>> = mapOf(
            NOT_ARMED to setOf(PREVIEW, PREFLIGHT_BLOCKED, ERROR),
            PREVIEW to setOf(NOT_ARMED, PREFLIGHT_BLOCKED, READY, START_PENDING, ERROR),
            PREFLIGHT_BLOCKED to setOf(NOT_ARMED, PREVIEW, READY, ERROR),
            READY to setOf(NOT_ARMED, PREVIEW, PREFLIGHT_BLOCKED, START_PENDING, ERROR),
            START_PENDING to setOf(RECORDING, STOP_PENDING, INTERRUPTED, ERROR),
            RECORDING to setOf(STOP_PENDING, INTERRUPTED, ERROR),
            STOP_PENDING to setOf(FINALISING, INTERRUPTED, ERROR),
            FINALISING to setOf(COMPLETE, INTERRUPTED, ERROR),
            COMPLETE to idle + START_PENDING + ERROR,
            INTERRUPTED to idle + START_PENDING + ERROR,
            ERROR to idle,
        )
    }
}

/** [dynamicRange] is `hlg` or `log`; null is ordinary SDR. */
data class VideoFormat(val width: Int, val height: Int, val fps: Int, val codec: String, val bitrate: Int, val dynamicRange: String? = null) {
    fun json(audio: Boolean) = json(
        "width" to width, "height" to height, "fps" to fps, "codec" to codec, "bitrate" to bitrate,
        "dynamicRange" to (dynamicRange ?: "sdr"), "audio" to audio,
    )

    val label get() = "${if (height == 2160) "4K" else "${height}p"}$fps ${if (codec == "hevc") "HEVC" else "H.264"}${when (dynamicRange) { "hlg" -> " HDR"; "log" -> " Log"; else -> "" }}"

    companion object {
        val DEFAULT = VideoFormat(1920, 1080, 30, "h264", 16_000_000)

        fun of(o: JsonObject): VideoFormat? {
            return VideoFormat(
                o.long("width")?.toInt() ?: return null, o.long("height")?.toInt() ?: return null,
                o.long("fps")?.toInt() ?: return null, o.str("codec") ?: return null, o.long("bitrate")?.toInt() ?: return null,
                o.str("dynamicRange")?.takeIf { it != "sdr" },
            )
        }
    }
}

/** How many preview pictures a phone makes, and how large. The table is in the protocol; the recorder always comes first. */
data class Preview(val fps: Int, val width: Int, val limited: String? = null) {
    companion object {
        fun limits(mode: String, quality: String, dimmed: Boolean, heat: String, struggling: Boolean, slow: Boolean): Preview {
            if (mode == "off") return Preview(0, 480)
            val want = when (mode) {
                "live" -> if (quality == "saver") Preview(15, 960) else Preview(30, 1280)
                "focus" -> when (quality) { "smooth" -> Preview(30, 1280); "saver" -> Preview(12, 640); else -> Preview(30, 960) }
                else -> when (quality) { "smooth" -> Preview(30, 960); "saver" -> Preview(5, 480); else -> Preview(15, 640) }
            }
            fun atMost(fps: Int, width: Int, why: String) = if (want.fps <= fps && want.width <= width) want else Preview(minOf(want.fps, fps), minOf(want.width, width), why)
            return when {
                heat == "critical" -> atMost(2, 480, "The phone is overheating")
                struggling -> atMost(5, 480, "Frames were dropped a moment ago")
                heat == "serious" -> atMost(8, 480, "The phone is hot")
                slow -> atMost(15, 480, "The Wi-Fi is slow")
                dimmed && mode == "grid" && quality == "auto" -> atMost(8, 640, "The phone saves power while its screen is dimmed")
                else -> want
            }
        }
    }
}

// ---- small JSON helpers -------------------------------------------------------

fun json(vararg pairs: Pair<String, Any?>) = JsonObject(pairs.associate { (k, v) -> k to toJson(v) })

fun toJson(v: Any?): JsonElement = when (v) {
    null -> JsonNull
    is JsonElement -> v
    is String -> JsonPrimitive(v)
    is Boolean -> JsonPrimitive(v)
    is Number -> JsonPrimitive(v)
    is Enum<*> -> JsonPrimitive(v.name)
    is Iterable<*> -> kotlinx.serialization.json.JsonArray(v.map(::toJson))
    else -> error("Unsupported JSON value ${v::class}")
}

private fun JsonObject.prim(k: String) = this[k] as? JsonPrimitive
fun JsonObject.str(k: String): String? = prim(k)?.takeIf { it.isString }?.contentOrNull
fun JsonObject.long(k: String): Long? = prim(k)?.takeUnless { it.isString }?.run { longOrNull ?: doubleOrNull?.toLong() }
fun JsonObject.double(k: String): Double? = prim(k)?.takeUnless { it.isString }?.doubleOrNull
fun JsonObject.bool(k: String): Boolean? = prim(k)?.takeUnless { it.isString }?.booleanOrNull
fun JsonObject.obj(k: String): JsonObject? = this[k] as? JsonObject
fun JsonObject.array(k: String): List<JsonElement> = (this[k] as? kotlinx.serialization.json.JsonArray).orEmpty()
