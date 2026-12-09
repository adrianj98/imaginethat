package ai.alertd.imagethat.media

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import mobile.Mobile
import java.io.File
import java.io.IOException

/** The user's own looks: .cube files copied into the app. They hold colours, nothing from a vault. */
object Looks {
    private const val MAX_BYTES = 16 * 1024 * 1024

    fun dir(context: Context): File = File(context.filesDir, "looks")

    /** Recipe id to name. The id is the Mac's, so a look that is on both shows on both. */
    fun list(context: Context): List<Pair<String, String>> =
        dir(context).listFiles().orEmpty().filter { it.extension.lowercase() == "cube" }.sortedBy { it.name.lowercase() }
            .map { "file:${it.name}" to it.nameWithoutExtension }

    /** Copies a picked file in, replacing one of the same name; fails when it isn't a usable look. */
    fun add(context: Context, uri: Uri) {
        val shown = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        } ?: throw IOException("That file has no name")
        val name = File(shown).name
        if (!name.lowercase().endsWith(".cube")) throw IOException("$name isn't a .cube file")
        val input = context.contentResolver.openInputStream(uri) ?: throw IOException("Could not read $name")
        val bytes = input.use {
            val out = java.io.ByteArrayOutputStream()
            val chunk = ByteArray(64 * 1024)
            while (true) {
                val n = it.read(chunk)
                if (n < 0) break
                out.write(chunk, 0, n)
                if (out.size() > MAX_BYTES) throw IOException("$name is too large")
            }
            out.toByteArray()
        }
        try {
            Mobile.checkLook(bytes)
        } catch (e: Exception) {
            throw IOException("$name: ${e.message}", e)
        }
        dir(context).mkdirs()
        File(dir(context), name).writeBytes(bytes)
    }
}
