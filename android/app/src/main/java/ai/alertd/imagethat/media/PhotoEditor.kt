package ai.alertd.imagethat.media

import ai.alertd.imagethat.data.EditRecipe
import android.graphics.Bitmap
import mobile.Mobile
import java.nio.ByteBuffer

/**
 * Renders edit recipes on one photo with the Go engine (core/edit), in memory. Copies [source]'s
 * pixels, so it can be recycled afterwards. Calls block; close it to free and wipe the pixels.
 */
class PhotoEditor(source: Bitmap) : AutoCloseable {
    private val editor = Mobile.newEditor(source.width.toLong(), source.height.toLong())

    init {
        val w = source.width
        var y = 0
        // In strips: a whole photo in one array could exceed the app's heap.
        while (y < source.height) {
            val n = minOf(STRIP, source.height - y)
            val argb = IntArray(w * n)
            source.getPixels(argb, 0, w, 0, y, w, n)
            val rgba = ByteArray(argb.size * 4)
            var o = 0
            for (p in argb) {
                rgba[o++] = (p shr 16).toByte()
                rgba[o++] = (p shr 8).toByte()
                rgba[o++] = p.toByte()
                rgba[o++] = (p ushr 24).toByte()
            }
            editor.setRows(y.toLong(), rgba)
            y += n
        }
    }

    fun render(recipe: EditRecipe, skipCrop: Boolean = false): Bitmap {
        val p = editor.render(recipe.encoded(), skipCrop)
        val w = p.width().toInt()
        val h = p.height().toInt()
        val out = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val pixels = ByteBuffer.allocateDirect(w * h * 4)
        var y = 0
        while (y < h) {
            pixels.put(p.rows(y.toLong(), STRIP.toLong()))
            y += STRIP
        }
        pixels.rewind()
        out.copyPixelsFromBuffer(pixels)
        return out
    }

    /** Null when the photo needs nothing. */
    fun auto(recipe: EditRecipe): EditRecipe? = editor.auto(recipe.encoded()).takeIf { it.isNotEmpty() }?.let(EditRecipe::decode)

    /** The edited photo as a "jpeg" (with [original]'s date, place and camera) or "png" file. */
    fun export(recipe: EditRecipe, format: String, original: ByteArray): ByteArray = editor.export(recipe.encoded(), format, original)

    override fun close() = editor.close()

    private companion object {
        const val STRIP = 64
    }
}
