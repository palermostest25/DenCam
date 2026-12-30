package app.dencam.camera.net

import android.annotation.SuppressLint
import android.net.Network
import android.os.Build
import app.dencam.camera.BuildConfig
import app.dencam.camera.core.Frame
import app.dencam.camera.core.FrameLimits
import app.dencam.camera.core.Frames
import app.dencam.camera.core.Protocol
import app.dencam.camera.core.ProtocolException
import app.dencam.camera.core.json
import app.dencam.camera.core.long
import app.dencam.camera.core.obj
import app.dencam.camera.core.str
import java.io.BufferedInputStream
import java.io.Closeable
import java.net.InetSocketAddress
import java.net.Socket
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509TrustManager
import kotlinx.serialization.json.JsonObject

/** One authenticated TLS channel to the enrolled Studio. Blocking; callers run it on Dispatchers.IO. */
class Connection private constructor(private val socket: SSLSocket) : Closeable {
    private val input = BufferedInputStream(socket.inputStream, 64 * 1024)
    private val output = socket.outputStream
    private var limits = FrameLimits.PRE_AUTH
    val host: String get() = socket.inetAddress?.hostAddress.orEmpty()

    fun send(header: JsonObject, body: ByteArray = ByteArray(0), length: Int = body.size) = synchronized(output) { Frames.write(output, header, body, length) }
    fun receive(): Frame = Frames.read(input, limits)
    override fun close() { runCatching { socket.close() } }

    companion object {
        private const val CONNECT_MS = 5000
        const val SILENCE_MS = 15_000

        /** Opens TLS and rejects any certificate other than the pinned one during the handshake. */
        private fun tls(host: String, port: Int, network: Network?, urgent: Boolean = false, check: (String) -> Boolean): SSLSocket {
            val raw = network?.socketFactory?.createSocket() ?: Socket()
            try {
                if (urgent) runCatching { raw.trafficClass = 0xA0 } // Wi-Fi sends these as video, ahead of the copies
                raw.connect(InetSocketAddress(network?.getByName(host) ?: java.net.InetAddress.getByName(host), port), CONNECT_MS)
                raw.soTimeout = SILENCE_MS
                raw.tcpNoDelay = true
                val context = SSLContext.getInstance("TLS")
                context.init(null, arrayOf(Pin(check)), SecureRandom())
                return (context.socketFactory.createSocket(raw, host, port, true) as SSLSocket).apply { startHandshake() }
            } catch (e: Exception) {
                raw.close()
                throw e
            }
        }

        /** Manual pairing, step one: read the certificate fingerprint without sending anything about this phone. */
        fun probeFingerprint(host: String, port: Int, network: Network?): String {
            var seen = ""
            tls(host, port, network) { seen = it; true }.close()
            return seen
        }

        fun open(channel: String, hosts: List<String>, port: Int, fingerprint: String, network: Network?, name: String, pairing: JsonObject? = null): Connection {
            var last: Exception = ProtocolException("No Studio address known")
            for (host in hosts.distinct()) {
                val socket = try { tls(host, port, network, channel == "preview") { it == fingerprint } } catch (e: Exception) { last = e; continue }
                val c = Connection(socket)
                try {
                    val challenge = c.receive()
                    if (challenge.type != "CHALLENGE" || challenge.header.obj("protocol")?.long("major") != Protocol.MAJOR.toLong()) {
                        throw ProtocolException("Studio speaks a different protocol version. Update both apps.", "PROTOCOL_VERSION")
                    }
                    val nonce = challenge.header.str("nonce") ?: throw ProtocolException("Bad challenge")
                    val hello = json(
                        "type" to "HELLO", "protocol" to json("major" to Protocol.MAJOR, "minor" to Protocol.MINOR), "channel" to channel,
                        "deviceId" to Identity.deviceId, "publicKey" to Identity.publicKey,
                        "signature" to Identity.sign(Protocol.signaturePayload(channel, Identity.deviceId, nonce, fingerprint)),
                        "name" to name, "platform" to "android", "model" to "${Build.MANUFACTURER} ${Build.MODEL}",
                        "osVersion" to Build.VERSION.RELEASE, "appVersion" to BuildConfig.VERSION_NAME,
                    )
                    c.send(if (pairing == null) hello else JsonObject(hello + ("pairing" to pairing)))
                    val reply = c.receive()
                    if (reply.type != "WELCOME") throw ProtocolException(reply.header.str("message") ?: "Studio refused the connection", reply.header.str("code") ?: "BAD_REQUEST")
                    c.limits = FrameLimits.POST_AUTH
                    return c
                } catch (e: Exception) {
                    c.close()
                    throw e
                }
            }
            throw last
        }
    }

    @SuppressLint("CustomX509TrustManager") // stricter than CA validation: exactly one certificate is acceptable
    private class Pin(private val accept: (String) -> Boolean) : X509TrustManager {
        override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) = throw CertificateException()
        override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {
            if (!accept(Protocol.sha256Hex(chain[0].encoded))) throw CertificateException("Studio identity does not match the paired one")
        }
        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
    }
}
