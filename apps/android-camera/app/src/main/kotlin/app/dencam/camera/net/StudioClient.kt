package app.dencam.camera.net

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import app.dencam.camera.core.Clip
import app.dencam.camera.core.Frame
import app.dencam.camera.core.PairOffer
import app.dencam.camera.core.Protocol
import app.dencam.camera.core.ProtocolException
import app.dencam.camera.core.json
import app.dencam.camera.core.long
import app.dencam.camera.core.str
import app.dencam.camera.media.PreviewFrame
import java.io.File
import java.io.RandomAccessFile
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicReference
import kotlin.random.Random
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject

data class PairedStudio(val name: String, val fingerprint: String, val port: Int, val hosts: List<String>) {
    val studioId get() = fingerprint.take(32)
}

sealed interface Link {
    data object NotPaired : Link
    data class Searching(val reason: String?) : Link
    data class Connected(val host: String) : Link
    data class Refused(val message: String) : Link
}

/** Keeps the control channel alive forever and owns preview and transfer connections. Never touches the recorder. */
class StudioClient(context: Context, private val scope: CoroutineScope, private val events: Events) {
    interface Events {
        val cameraName: String
        fun onConnected()
        fun onFrame(frame: Frame)
        fun onHostsLearned(hosts: List<String>, port: Int)
        val isRecording: Boolean
        /** Why a copy has to wait for the recorder, or null. */
        val copyHold: String?
        fun onVerified(sessionId: String, clipId: String)
        fun log(line: String)
    }

    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val lan = AtomicReference<Network?>()
    private val discovered = MutableStateFlow<Pair<List<String>, Int>?>(null)
    private val poke = Channel<Unit>(Channel.CONFLATED)
    @Volatile private var studio: PairedStudio? = null
    @Volatile private var control: Connection? = null
    private var job: Job? = null
    private var previewJob: Job? = null
    private var writer: Job? = null
    private val uploads = ConcurrentHashMap<String, Connection?>()
    private val uploadJobs = ConcurrentHashMap<String, Job>()
    private val outbox = Channel<JsonObject>(512)
    private val nextPreview = Channel<PreviewFrame>(Channel.CONFLATED)
    val link = MutableStateFlow<Link>(Link.NotPaired)
    val activeUploads get() = uploadJobs.size

    init {
        // The gig router usually has no internet, so Android would route around it. Ask for Wi-Fi explicitly.
        val request = NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET).build()
        runCatching {
            connectivity.requestNetwork(request, object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) { lan.set(network); wake() }
                override fun onLost(network: Network) { if (lan.compareAndSet(network, null)) control?.close() }
            })
        }.onFailure { events.log("Wi-Fi request refused: ${it.message}") }
    }

    fun wake() { poke.trySend(Unit) }

    fun connect(target: PairedStudio?) {
        job?.cancel()
        previewJob?.cancel()
        control?.close()
        uploads.values.forEach { it?.close() }
        stopDiscovery()
        studio = target
        link.value = if (target == null) Link.NotPaired else Link.Searching(null)
        if (target == null) return
        startDiscovery(target)
        job = scope.launch(Dispatchers.IO) { controlLoop(target) }
        previewJob = scope.launch(Dispatchers.IO) { previewLoop() }
    }

    /** Never blocks: a dead Wi-Fi link must not hold up the thread that starts and stops recordings. */
    fun send(message: JsonObject) {
        val c = control ?: return
        if (outbox.trySend(message).isFailure) c.close() // nothing drained for a long time; reconnect and resend state
    }

    private suspend fun drain(c: Connection) {
        while (true) {
            val m = outbox.receive()
            try { c.send(m) } catch (e: Exception) { c.close(); return }
        }
    }

    private var roundTrip = 0L
    @Volatile private var slowUntil = 0L
    /** Pictures take long to arrive, for example because the Wi-Fi is weak or full. */
    val previewSlow get() = System.nanoTime() / 1_000_000 < slowUntil

    fun offerPreview(frame: PreviewFrame) { nextPreview.trySend(frame) }

    private fun hosts(s: PairedStudio): Pair<List<String>, Int> {
        val d = discovered.value
        return (d?.first.orEmpty() + s.hosts) to (d?.second ?: s.port)
    }

    private fun open(channel: String): Connection {
        val s = studio ?: throw ProtocolException("Not paired")
        val (hosts, port) = hosts(s)
        return Connection.open(channel, listOfNotNull(control?.host?.takeIf { it.isNotEmpty() }) + hosts, port, s.fingerprint, lan.get(), events.cameraName)
    }

    private suspend fun controlLoop(target: PairedStudio) {
        var wait = 500L
        while (scope.isActive && studio === target) {
            try {
                val c = open("control")
                while (outbox.tryReceive().isSuccess) Unit
                control = c
                writer = scope.launch(Dispatchers.IO) { drain(c) }
                wait = 500
                link.value = Link.Connected(c.host)
                events.log("Connected to ${target.name}")
                events.onHostsLearned((listOf(c.host) + target.hosts).distinct().take(8), hosts(target).second)
                events.onConnected()
                while (true) events.onFrame(c.receive()) // SO_TIMEOUT ends this when Studio goes silent
            } catch (e: Exception) {
                control?.close()
                control = null
                writer?.cancel()
                if (studio !== target) return
                val refused = e is ProtocolException && e.code in setOf("NOT_PAIRED", "REVOKED", "PROTOCOL_VERSION")
                val before = link.value
                link.value = if (refused) Link.Refused(e.message.orEmpty()) else Link.Searching(e.message)
                if (before !is Link.Searching) events.log("Studio link lost: ${e.message}")
                if (refused) wait = 15_000
            }
            withTimeoutOrNull((wait * Random.nextDouble(0.8, 1.2)).toLong()) { poke.receive() }
            wait = minOf(wait * 2, 15_000)
        }
    }

    private suspend fun previewLoop() {
        while (true) {
            if (control == null) { delay(300); continue }
            try {
                open("preview").use { c ->
                    // Two pictures travel at once, so a slow answer does not halve the rate. A third waits here and is replaced by newer ones.
                    val sent = Channel<Pair<Long, Long>>(Channel.UNLIMITED)
                    val room = Semaphore(2)
                    coroutineScope {
                        val answers = launch {
                            for ((seq, at) in sent) {
                                while (c.receive().header.let { it.str("type") != "PREVIEW_ACK" || it.long("seq") != seq }) Unit
                                val took = System.nanoTime() / 1_000_000 - at
                                roundTrip = (roundTrip * 7 + took) / 8
                                if (roundTrip > 300) slowUntil = at + took + 15_000
                                room.release()
                            }
                        }
                        try {
                            var seq = 0L
                            roundTrip = 50 // so that one slow answer right after connecting does not count as a slow network
                            while (control != null) {
                                if (withTimeoutOrNull(1000) { room.acquire() } == null) continue
                                val f = withTimeoutOrNull(1000) { nextPreview.receive() }
                                if (f == null) { room.release(); continue }
                                sent.send(++seq to System.nanoTime() / 1_000_000)
                                c.send(json("type" to "PREVIEW", "seq" to seq, "monoMs" to f.monoMs, "width" to f.width, "height" to f.height, "rotation" to rotation()), f.jpeg)
                            }
                        } finally { answers.cancel(); c.close() }
                    }
                }
            } catch (e: Exception) {
                if (e is kotlinx.coroutines.CancellationException) throw e
                delay(1000)
            }
        }
    }

    @Volatile var rotation: () -> Int = { 0 }

    // ---- pairing -----------------------------------------------------------------

    fun fingerprintOf(host: String, port: Int): String = Connection.probeFingerprint(host, port, lan.get())

    fun pair(hosts: List<String>, port: Int, fingerprint: String, name: String, secret: JsonObject): PairedStudio {
        Connection.open("control", hosts, port, fingerprint, lan.get(), events.cameraName, secret).use {
            return PairedStudio(name, fingerprint, port, (listOf(it.host) + hosts).filter(String::isNotEmpty).distinct().take(8))
        }
    }

    fun pair(offer: PairOffer) = pair(offer.hosts, offer.port, offer.fingerprint, offer.name, json("token" to offer.token))

    // ---- transfers ---------------------------------------------------------------

    /** [limit] in bytes per second applies while a recording runs. */
    fun upload(sessionId: String, clip: Clip, file: File, limit: Long) {
        uploadJobs.computeIfAbsent(clip.clipId) {
            scope.launch(Dispatchers.IO) {
                try {
                    send(sessionId, clip, file, limit)
                } catch (e: Exception) {
                    events.log("Transfer of ${clip.file} paused: ${e.message}")
                } finally {
                    uploads.remove(clip.clipId)?.close()
                    uploadJobs.remove(clip.clipId)
                }
            }
        }
    }

    fun cancelUpload(clipId: String) {
        uploads[clipId]?.close()
        uploadJobs[clipId]?.cancel()
    }

    private suspend fun send(sessionId: String, clip: Clip, file: File, limit: Long) = open("transfer").use { c ->
        uploads[clip.clipId] = c
        c.send(json("type" to "UPLOAD_BEGIN", "sessionId" to sessionId, "clipId" to clip.clipId, "bytes" to clip.bytes, "sha256" to clip.sha256))
        val buffer = ByteArray(Protocol.CHUNK_BYTES)
        RandomAccessFile(file, "r").use { f ->
            while (true) {
                val m = c.receive()
                when (m.type) {
                    "UPLOAD_STATUS", "CHUNK_ACK" -> {
                        val at = m.header.long("offset") ?: throw ProtocolException("Missing offset")
                        if (at !in 0..clip.bytes) throw ProtocolException("Bad offset")
                        if (at == clip.bytes) { c.send(json("type" to "UPLOAD_END", "clipId" to clip.clipId)); continue }
                        // The recorder comes first: small pieces, a steady pace, and a stop as soon as the phone is under pressure.
                        val gentle = events.isRecording
                        if (gentle) delay(Protocol.GENTLE_CHUNK_BYTES * 1000L / limit)
                        events.copyHold?.let { throw ProtocolException(it, "RECORDER_PRIORITY") }
                        val n = minOf(if (gentle) Protocol.GENTLE_CHUNK_BYTES.toLong() else buffer.size.toLong(), clip.bytes - at).toInt()
                        f.seek(at)
                        f.readFully(buffer, 0, n)
                        c.send(json("type" to "CHUNK", "clipId" to clip.clipId, "offset" to at, "sha256" to Protocol.sha256Hex(buffer, n)), buffer, n)
                    }
                    "VERIFIED" -> {
                        if (m.header.str("sha256") == clip.sha256) events.onVerified(sessionId, clip.clipId)
                        break
                    }
                    "UPLOAD_ERROR" -> throw ProtocolException(m.header.str("message") ?: "Studio rejected the upload")
                }
            }
        }
    }

    // ---- discovery ---------------------------------------------------------------

    private var discovery: NsdManager.DiscoveryListener? = null

    private fun startDiscovery(target: PairedStudio) {
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(type: String) = Unit
            override fun onDiscoveryStopped(type: String) = Unit
            override fun onStartDiscoveryFailed(type: String, code: Int) = events.log("Discovery unavailable ($code); using known addresses")
            override fun onStopDiscoveryFailed(type: String, code: Int) = Unit
            override fun onServiceLost(info: NsdServiceInfo) = Unit
            @Suppress("DEPRECATION") // the replacement needs API 34; this app supports 33
            override fun onServiceFound(info: NsdServiceInfo) = nsd.resolveService(info, object : NsdManager.ResolveListener {
                override fun onResolveFailed(i: NsdServiceInfo, code: Int) = Unit
                override fun onServiceResolved(i: NsdServiceInfo) {
                    val id = i.attributes["id"]?.decodeToString()
                    val host = i.host?.hostAddress ?: return
                    if (id == target.studioId.take(16)) { discovered.value = listOf(host) to i.port; wake() }
                }
            })
        }
        runCatching { nsd.discoverServices(Protocol.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener) }
            .onSuccess { discovery = listener }.onFailure { events.log("Discovery unavailable: ${it.message}") }
    }

    private fun stopDiscovery() {
        discovery?.let { runCatching { nsd.stopServiceDiscovery(it) } }
        discovery = null
        discovered.value = null
    }
}
