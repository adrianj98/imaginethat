package ai.alertd.imagethat.media

import ai.alertd.imagethat.data.MediaKind
import ai.alertd.imagethat.data.SourceError
import ai.alertd.imagethat.data.VaultSource
import ai.alertd.imagethat.data.loadRecipe
import ai.alertd.imagethat.data.mediaKindOf
import ai.alertd.imagethat.ui.Session
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import coil3.ImageLoader
import coil3.Uri
import coil3.asImage
import coil3.decode.DataSource
import coil3.decode.ImageSource
import coil3.fetch.FetchResult
import coil3.fetch.Fetcher
import coil3.fetch.ImageFetchResult
import coil3.fetch.SourceFetchResult
import coil3.request.Options
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okio.Buffer
import java.io.IOException
import java.net.URLDecoder
import java.net.URLEncoder

/** `vault://<sourceId>/<path>?thumb=<px>`: the key a thumbnail is requested, memory-cached and fetched by. */
object VaultUri {
    class Parsed(val sourceId: String, val path: String, val px: Int)

    private fun enc(s: String) = URLEncoder.encode(s, "UTF-8").replace("+", "%20")
    private fun dec(s: String) = URLDecoder.decode(s.replace("+", "%2B"), "UTF-8")

    fun build(sourceId: String, path: String, px: Int): String =
        "vault://${enc(sourceId)}/" + path.trim('/').split('/').filter { it.isNotEmpty() }.joinToString("/") { enc(it) } + "?thumb=$px"

    fun parse(uri: String): Parsed? {
        val rest = uri.removePrefix("vault://").takeIf { it.length != uri.length } ?: return null
        val q = rest.indexOf('?')
        val head = if (q < 0) rest else rest.substring(0, q)
        val px = if (q < 0) null else rest.substring(q + 1).removePrefix("thumb=").toIntOrNull()
        val slash = head.indexOf('/')
        if (slash < 0 || px == null) return null
        val path = "/" + head.substring(slash + 1).split('/').filter { it.isNotEmpty() }.joinToString("/") { dec(it) }
        return Parsed(dec(head.substring(0, slash)), path, px)
    }
}

/**
 * Coil fetcher that gets thumbnail bytes from the session's [ai.alertd.imagethat.data.VaultSource].
 * The bytes go to Coil as an in-memory okio Buffer over [ReadOnlyFileSystem]: nothing here touches
 * disk, a decoder cannot spill them to a temp file, and the app's ImageLoader has no disk cache.
 */
class ThumbnailFetcher(
    private val session: Session,
    private val target: VaultUri.Parsed,
    private val options: Options,
) : Fetcher {
    override suspend fun fetch(): FetchResult {
        val source = session.source(target.sourceId) ?: throw IOException("vault is locked")
        val bytes = try {
            source.thumbnail(target.path, target.px)
        } catch (e: CancellationException) {
            throw e
        } catch (e: ai.alertd.imagethat.data.SourceError.Locked) {
            session.reportLocked(target.sourceId)
            throw IOException("vault is locked", e)
        } catch (e: ai.alertd.imagethat.data.SourceError) {
            throw IOException(e.message, e)
        }
        if (bytes.isEmpty()) throw IOException("no preview")
        edited(source, bytes)?.let { return ImageFetchResult(it.asImage(), isSampled = true, dataSource = DataSource.NETWORK) }
        return SourceFetchResult(
            // ReadOnlyFileSystem: if a decoder ever wants a file path, it fails rather than writing plaintext.
            source = ImageSource(Buffer().apply { write(bytes) }, ReadOnlyFileSystem),
            mimeType = "image/jpeg",
            dataSource = DataSource.NETWORK,
        )
    }

    /** The preview with the photo's saved edits; null when there are none, or they can't be shown. */
    private suspend fun edited(source: VaultSource, jpeg: ByteArray): Bitmap? {
        if (mediaKindOf(target.path.substringAfterLast('/'), false, "") != MediaKind.IMAGE) return null
        val recipe = try {
            source.loadRecipe(target.path)?.takeUnless { it.isIdentity } ?: return null
        } catch (e: SourceError) {
            return null
        }
        val plain = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size) ?: return null
        return try {
            withContext(Dispatchers.Default) { PhotoEditor(plain).use { it.render(recipe) } }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            null
        } finally {
            plain.recycle()
        }
    }

    class Factory(private val session: () -> Session) : Fetcher.Factory<Uri> {
        override fun create(data: Uri, options: Options, imageLoader: ImageLoader): Fetcher? {
            val parsed = VaultUri.parse(data.toString()) ?: return null
            return ThumbnailFetcher(session(), parsed, options)
        }
    }
}
