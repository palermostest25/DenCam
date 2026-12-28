package app.dencam.camera.ui

import android.content.ContentValues
import android.content.Context
import android.os.Environment
import android.provider.MediaStore
import app.dencam.camera.core.Clip
import app.dencam.camera.core.Session
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Copies a session plus its manifest to Downloads/DenCam so it can be fetched by USB and imported into Studio. */
object Export {
    suspend fun toDownloads(context: Context, s: Session, file: (Clip) -> File): String = withContext(Dispatchers.IO) {
        runCatching {
            val safe = s.name.replace(Regex("[^A-Za-z0-9_-]+"), "-").trim('-').take(48).ifEmpty { "untitled" }
            val path = "${Environment.DIRECTORY_DOWNLOADS}/DenCam/$safe-${s.id.take(8)}"
            s.present.forEach { clip -> write(context, path, clip.file, "video/mp4") { out -> file(clip).inputStream().use { it.copyTo(out, 1 shl 18) } } }
            write(context, path, "manifest.json", "application/json") { it.write(s.manifest().toString().toByteArray()) }
            "Exported to $path"
        }.getOrElse { "Export failed: ${it.message}" }
    }

    private fun write(context: Context, path: String, name: String, mime: String, body: (java.io.OutputStream) -> Unit) {
        val resolver = context.contentResolver
        val collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI
        val existing = resolver.query(collection, arrayOf(MediaStore.Downloads._ID), "${MediaStore.Downloads.RELATIVE_PATH}=? AND ${MediaStore.Downloads.DISPLAY_NAME}=?", arrayOf("$path/", name), null)
        if (existing?.use { it.count > 0 } == true) return
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name); put(MediaStore.Downloads.MIME_TYPE, mime)
            put(MediaStore.Downloads.RELATIVE_PATH, path); put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = checkNotNull(resolver.insert(collection, values)) { "Storage refused $name" }
        try {
            checkNotNull(resolver.openOutputStream(uri)).use(body)
            resolver.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
        } catch (e: Exception) {
            resolver.delete(uri, null, null)
            throw e
        }
    }
}
