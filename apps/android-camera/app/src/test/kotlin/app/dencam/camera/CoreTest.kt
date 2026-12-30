package app.dencam.camera

import app.dencam.camera.core.*
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.file.Files
import java.security.KeyFactory
import java.security.Signature
import java.security.spec.X509EncodedKeySpec
import java.util.Base64
import java.util.UUID
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class CoreTest {
    private fun vector(name: String) = Json.parseToJsonElement(javaClass.getResource("/$name")!!.readText())
    private fun String.unhex() = chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    @Test fun frames() {
        for (v in vector("frames.json").jsonArray.map { it.jsonObject }) {
            val out = ByteArrayOutputStream()
            Frames.write(out, v.obj("header")!!, v.str("bodyHex")!!.unhex())
            assertEquals(v.str("frameHex"), out.toByteArray().hex())
            val back = Frames.read(ByteArrayInputStream(out.toByteArray()), FrameLimits.POST_AUTH)
            assertEquals(v.obj("header"), back.header)
            assertEquals(v.str("bodyHex"), back.body.hex())
        }
        val big = "7fffffff00000000".unhex()
        assertThrows(ProtocolException::class.java) { Frames.read(ByteArrayInputStream(big), FrameLimits.POST_AUTH) }
        val body = ByteArrayOutputStream().also { Frames.write(it, json("type" to "X"), ByteArray(1)) }.toByteArray()
        assertThrows(ProtocolException::class.java) { Frames.read(ByteArrayInputStream(body), FrameLimits.PRE_AUTH) }
    }

    @Test fun pairing() {
        val v = vector("pairing.json").jsonObject
        for (o in v.array("valid").map { it.jsonObject }) {
            val p = PairOffer.parse(o.str("uri")!!)!!
            assertEquals(o.array("hosts").map { it.jsonPrimitive.content }, p.hosts)
            assertEquals(o.long("port")!!.toInt(), p.port)
            assertEquals(listOf(o.str("fingerprint"), o.str("token"), o.str("name")), listOf(p.fingerprint, p.token, p.name))
        }
        v.array("invalid").forEach { assertNull(it.toString(), PairOffer.parse(it.jsonPrimitive.content)) }
        v.array("codes").map { it.jsonObject }.forEach { assertEquals(it.str("output"), Protocol.normaliseCode(it.str("input")!!)) }
    }

    @Test fun formatsAndVersions() {
        val hdr = VideoFormat(3840, 2160, 30, "hevc", 45_000_000, "hlg")
        assertEquals("4K30 HEVC HDR", hdr.label)
        assertEquals(hdr, VideoFormat.of(hdr.json(true)))
        assertEquals("sdr", VideoFormat.DEFAULT.json(true).str("dynamicRange"))
        assertEquals(VideoFormat.DEFAULT, VideoFormat.of(VideoFormat.DEFAULT.json(true)))
        assertTrue(app.dencam.camera.net.Releases.isNewer("1.10.0", "1.9.3"))
        assertFalse(app.dencam.camera.net.Releases.isNewer("1.1.0", "1.1.0"))
    }

    @Test fun handshakePayload() {
        val h = vector("handshake.json").jsonObject
        val payload = Protocol.signaturePayload(h.str("channel")!!, h.str("deviceId")!!, h.str("nonce")!!, h.str("fingerprint")!!)
        assertEquals(h.str("payload"), payload.decodeToString())
        val spki = Base64.getDecoder().decode(h.str("publicKey"))
        assertEquals(h.str("deviceId"), Protocol.deviceId(spki))
        val ok = Signature.getInstance("SHA256withECDSA").run {
            initVerify(KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(spki)))
            update(payload)
            verify(Base64.getDecoder().decode(h.str("signature")))
        }
        assertTrue(ok)
    }

    @Test fun stateMachine() {
        val t = vector("state-machine.json").jsonObject.obj("transitions")!!
        assertEquals(RecState.entries.map { it.name }.toSet(), t.keys)
        for (from in RecState.entries) {
            assertEquals(t.array(from.name).map { it.jsonPrimitive.content }.toSet(), RecState.transitions.getValue(from).map { it.name }.toSet())
        }
    }

    // ---- journal ----
    private val tmp = Files.createTempDirectory("dencam").toFile()
    private val probe = { f: File -> if (Mp4.isComplete(f)) Probe(1000, 1920, 1080, 90, 30, "aac") else null }
    private fun mp4(f: File, complete: Boolean = true) {
        fun box(t: String, n: Int) = java.nio.ByteBuffer.allocate(8 + n).putInt(8 + n).put(t.toByteArray()).array()
        f.writeBytes(box("ftyp", 8) + box("mdat", 100) + if (complete) box("moov", 50) else ByteArray(0))
    }
    private fun session(id: String) = Session(id, "Gig", "0".repeat(32), 1, 5, VideoFormat.DEFAULT, 90)
    private fun clip(seq: Int) = Clip(UUID.randomUUID().toString(), seq, "%06d.mp4".format(seq), 0, "", seq * 1000L, 0, 1000, 1920, 1080, 30, "h264", 90, 30, 0, "aac", false)

    @Test fun crashRecovery() {
        val id = UUID.randomUUID().toString()
        val a = SessionStore(tmp, probe)
        a.begin(session(id))
        a.firstSample(id, 10)
        val p1 = File(a.dir(id), "000001.partial").also { mp4(it) }
        val done = a.publish(id, p1, clip(1))
        assertEquals(done.sha256, SessionStore.sha256(File(a.dir(id), "000001.mp4")))
        mp4(File(a.dir(id), "000002.mp4"))                       // renamed, crash before journal line
        mp4(File(a.dir(id), "000003.partial"))                   // container closed, crash before rename
        mp4(File(a.dir(id), "000004.partial"), complete = false) // the unfinished tail
        File(a.dir(id), SessionStore.JOURNAL).appendText("{\"e\":\"STA")  // torn write

        val s = SessionStore(tmp, probe)[id]!!
        assertEquals(RecState.INTERRUPTED, s.state)
        assertEquals(listOf(1, 2, 3), s.clips.map { it.seq })
        assertEquals(listOf(false, true, true), s.clips.map { it.recovered })
        assertEquals(done, s.clips[0])
        assertEquals(listOf("000004.corrupt"), s.corrupt.map { it.file })
        assertTrue(File(a.dir(id), "000004.corrupt").exists())
        val again = SessionStore(tmp, probe)[id]!!               // reconciling twice changes nothing
        assertEquals(s, again)
    }

    @Test fun deletionNeedsReceipt() {
        val id = UUID.randomUUID().toString()
        val a = SessionStore(tmp, probe)
        a.begin(session(id))
        val c = a.publish(id, File(a.dir(id), "000001.partial").also { mp4(it) }, clip(1))
        assertFalse(a.deleteVerified(id, listOf(c.clipId)))
        assertTrue(a.file(id, c).exists())
        a.verified(id, c.clipId)
        assertTrue(a.deleteVerified(id, listOf(c.clipId)))
        assertFalse(a.file(id, c).exists())
        assertTrue(SessionStore(tmp, probe)[id]!!.present.isEmpty())
    }

    @Test fun incompleteContainerIsNeverPublished() {
        val id = UUID.randomUUID().toString()
        val a = SessionStore(tmp, probe)
        a.begin(session(id))
        assertThrows(IllegalStateException::class.java) { a.publish(id, File(a.dir(id), "000001.partial").also { mp4(it, false) }, clip(1)) }
        assertThrows(IllegalArgumentException::class.java) { a.begin(session("../../x")) }
    }

    @Test fun previewIsSmoothUnlessThePhoneNeedsHelp() {
        fun p(mode: String = "grid", quality: String = "auto", dimmed: Boolean = false, heat: String = "nominal", struggling: Boolean = false, slow: Boolean = false) = Preview.limits(mode, quality, dimmed, heat, struggling, slow)
        assertEquals(Preview(15, 640), p())
        assertEquals(Preview(30, 960), p("focus", dimmed = true))
        assertEquals(8, p(dimmed = true).fps)
        assertEquals(Preview(30, 960), p(quality = "smooth", dimmed = true))
        assertEquals(Preview(5, 480), p(quality = "saver", heat = "serious"))
        assertEquals(Preview(2, 480, "The phone is overheating"), p("live", heat = "critical", struggling = true))
        assertEquals(5, p("focus", struggling = true).fps)
        assertEquals(480, p("live", slow = true).width)
        assertEquals(0, p("off").fps)
    }
}
