package app.dencam.camera.net

import app.dencam.camera.core.str
import java.net.HttpURLConnection
import java.net.URL
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject

/** Reads the public release list when the owner asks. Nothing is downloaded or changed here. */
object Releases {
    const val PAGE = "https://github.com/palermostest25/DenCam/releases/latest"

    suspend fun latest(): String? = withContext(Dispatchers.IO) {
        runCatching {
            val c = URL("https://api.github.com/repos/palermostest25/DenCam/releases/latest").openConnection() as HttpURLConnection
            c.connectTimeout = 8000
            c.readTimeout = 8000
            c.setRequestProperty("User-Agent", "DenCam")
            try { Json.parseToJsonElement(c.inputStream.bufferedReader().readText()).jsonObject.str("tag_name")?.takeIf { it.startsWith("v") }?.drop(1) } finally { c.disconnect() }
        }.getOrNull()
    }

    fun isNewer(latest: String, current: String): Boolean {
        val (a, b) = listOf(latest, current).map { v -> v.split(".").map { it.toIntOrNull() ?: 0 } }
        for (i in 0 until maxOf(a.size, b.size)) { val d = a.getOrElse(i) { 0 } - b.getOrElse(i) { 0 }; if (d != 0) return d > 0 }
        return false
    }
}
