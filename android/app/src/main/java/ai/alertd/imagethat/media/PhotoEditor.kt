package ai.alertd.imagethat.media

import ai.alertd.imagethat.data.EditRecipe
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapRegionDecoder
import android.graphics.ColorSpace
import android.graphics.Rect
import mobile.Mobile
import java.io.IOException
import java.nio.ByteBuffer

/**
 * Renders edit recipes on one photo with the Go engine (core/edit), in memory. Copies [source]'s
 * pixels, so it can be recycled afterwards. Calls block; close it to free and wipe the pixels.
 */
class PhotoEditor private constructor(width: Int, height: Int, private val turn: Int) : AutoCloseable {
    private val editor = Mobile.newEditor(width.toLong(), height.toLong())

    constructor(source: Bitmap) : this(source.width, source.height, 0) {
        setRows(source, 0)
    }

    /** Copies [source], as wide as the photo, in from row [at] on. */
    private fun setRows(source: Bitmap, at: Int) {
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
            editor.setRows((at + y).toLong(), rgba)
            y += n
        }
    }

    fun render(recipe: EditRecipe, skipCrop: Boolean = false): Bitmap {
        val p = editor.render(recipe.upright().encoded(), skipCrop)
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
    fun export(recipe: EditRecipe, format: String, original: ByteArray): ByteArray = editor.export(recipe.upright().encoded(), format, original)

    /** Turns a photo whose pixels were read as stored; a crop is of the turned photo, so it stays. */
    private fun EditRecipe.upright() = if (turn == 0) this else copy(rotation = (rotation + turn).mod(360))

    override fun close() = editor.close()

    companion object {
        private const val STRIP = 64
        private const val REGION = 256

        /**
         * An editor on a whole photo too large for one bitmap, read a band at a time. [degrees] is
         * the clockwise turn that shows it the right way up.
         */
        fun ofLarge(file: ByteArray, degrees: Int): PhotoEditor {
            @Suppress("DEPRECATION") // its replacement needs API 31
            val decoder = BitmapRegionDecoder.newInstance(file, 0, file.size, false) ?: throw IOException("This photo is too large to export on this phone")
            try {
                val editor = PhotoEditor(decoder.width, decoder.height, degrees)
                try {
                    val opts = BitmapFactory.Options().apply { inPreferredColorSpace = ColorSpace.get(ColorSpace.Named.SRGB) }
                    for (y in 0 until decoder.height step REGION) {
                        val band = decoder.decodeRegion(Rect(0, y, decoder.width, minOf(y + REGION, decoder.height)), opts)
                            ?: throw IOException("Could not read this photo")
                        editor.setRows(band, y)
                        band.recycle()
                    }
                    return editor
                } catch (e: Throwable) {
                    editor.close()
                    throw e
                }
            } finally {
                decoder.recycle()
            }
        }
    }
}
