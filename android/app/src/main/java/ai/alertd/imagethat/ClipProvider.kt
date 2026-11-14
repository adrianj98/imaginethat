package ai.alertd.imagethat

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.PersistableBundle
import android.provider.OpenableColumns
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.IOException
import java.util.UUID

/**
 * Serves the one image last copied from the viewer, as PNG, to whoever pastes it. The bytes are
 * only ever in memory and are written straight into a pipe, never a file (no FileProvider, no
 * cache file). Not exported: other apps read a clip only through the URI grant the clipboard
 * gives them. Copying again replaces the clip and makes the old URI fail; locking drops it.
 */
class ClipProvider : ContentProvider() {
    private class Clip(val name: String, val png: ByteArray)

    companion object {
        const val MIME = "image/png"
        @Volatile private var latest: Clip? = null

        /** Holds [png] as the latest clip and returns its URI. */
        fun publish(context: Context, png: ByteArray): Uri {
            val clip = Clip("${UUID.randomUUID()}.png", png)
            latest = clip
            return Uri.Builder().scheme("content").authority("${context.packageName}.clip").appendPath(clip.name).build()
        }

        /** Forgets the clip; a paste of it afterwards fails. */
        fun clear() {
            latest = null
        }

        /**
         * Puts [png] on the clipboard, marked sensitive so the system's clipboard preview does not
         * show it.
         */
        fun copy(context: Context, label: String, png: ByteArray) {
            val uri = publish(context, png)
            val description = ClipDescription(label, arrayOf(MIME)).apply {
                extras = PersistableBundle().apply {
                    // The constant is API 33; earlier versions read the same key.
                    putBoolean(
                        if (Build.VERSION.SDK_INT >= 33) ClipDescription.EXTRA_IS_SENSITIVE else "android.content.extra.IS_SENSITIVE",
                        true,
                    )
                }
            }
            context.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData(description, ClipData.Item(uri)))
        }
    }

    private fun clipFor(uri: Uri): Clip? = latest?.takeIf { uri.pathSegments.singleOrNull() == it.name }

    override fun onCreate(): Boolean = true

    override fun getType(uri: Uri): String? = clipFor(uri)?.let { MIME }

    override fun getStreamTypes(uri: Uri, mimeTypeFilter: String): Array<String>? =
        getType(uri)?.takeIf { ClipDescription.compareMimeTypes(it, mimeTypeFilter) }?.let { arrayOf(it) }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw SecurityException("Clips are read-only")
        val clip = clipFor(uri) ?: throw FileNotFoundException("No such clip")
        return openPipeHelper(uri, MIME, null, clip.png) { out, _, _, _, png ->
            // The helper closes the write end once this returns.
            try {
                FileOutputStream(out.fileDescriptor).run { write(png); flush() }
            } catch (_: IOException) {
                // The reader went away early.
            }
        }
    }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor? {
        val clip = clipFor(uri) ?: return null
        val columns = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        return MatrixCursor(columns, 1).apply {
            addRow(columns.map {
                when (it) {
                    OpenableColumns.DISPLAY_NAME -> "image.png"
                    OpenableColumns.SIZE -> clip.png.size.toLong()
                    else -> null
                }
            })
        }
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = throw UnsupportedOperationException()
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
}
