package ai.alertd.imagethat.ui

import ai.alertd.imagethat.data.CropBox
import ai.alertd.imagethat.data.Item
import ai.alertd.imagethat.data.MediaKind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.lifecycle.Lifecycle
import androidx.media3.common.Player
import java.lang.reflect.Proxy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ViewerHelpersTest {
    private val page = IntSize(800, 600)

    @Test fun zoomStaysBetweenFitAndTheMaximum() {
        assertEquals(6f, Zoom().transformed(100f, Offset.Zero, page).scale)
        assertEquals(Zoom(), Zoom(2f, Offset(100f, 50f)).transformed(0.001f, Offset.Zero, page))
    }

    @Test fun panOnlyWhileZoomedAndNeverOffThePage() {
        assertEquals(Zoom(), Zoom().transformed(1f, Offset(50f, 50f), page))
        assertEquals(Offset(100f, -50f), Zoom(2f).transformed(1f, Offset(100f, -50f), page).offset)
        assertEquals(Offset(400f, -300f), Zoom(2f).transformed(1f, Offset(5000f, -5000f), page).offset)
        assertEquals(Zoom(1.5f, Offset(200f, -150f)), Zoom(2f, Offset(400f, -300f)).transformed(0.75f, Offset.Zero, page))
    }

    @Test fun doubleTapZoomsInOnThePointAndBack() {
        val z = Zoom().toggled(Offset(100f, -60f), page)
        assertEquals(Zoom(2.5f, Offset(-150f, 90f)), z)
        assertEquals(Zoom(2.5f, Offset(-600f, -450f)), Zoom().toggled(Offset(400f, 300f), page))
        assertEquals(Zoom(), z.toggled(Offset.Zero, page))
    }

    @Test fun doubleTapFillsThePageHeightWithAWidePicture() {
        // 800 x 600 page, 1600 x 600 picture: shown 800 x 300, so 2x brings top and bottom to the edges.
        val z = Zoom().toggled(Offset(100f, -60f), page, IntSize(1600, 600))
        assertEquals(Zoom(2f, Offset(-100f, 0f)), z)
        // Sideways it follows the tap, but never past the picture's edge.
        assertEquals(Zoom(2f, Offset(-400f, 0f)), Zoom().toggled(Offset(400f, 300f), page, IntSize(1600, 600)))
        assertEquals(Zoom(), z.toggled(Offset.Zero, page, IntSize(1600, 600)))
    }

    @Test fun doubleTapFillsTheWidthWhenTheHeightIsAlreadyFilled() {
        // 400 x 600 picture: shown 400 x 600, so 2x fills the width.
        assertEquals(Zoom(2f, Offset(0f, 60f)), Zoom().toggled(Offset(100f, -60f), page, IntSize(400, 600)))
    }

    @Test fun doubleTapZoomsOnThePointWhenThePictureFillsThePage() {
        assertEquals(Zoom(2.5f, Offset(-150f, 90f)), Zoom().toggled(Offset(100f, -60f), page, IntSize(1600, 1200)))
    }

    @Test fun doubleTapNeverZoomsPastTheLimit() {
        assertEquals(6f, Zoom().toggled(Offset.Zero, page, IntSize(8000, 100)).scale)
    }

    @Test fun aCroppedVideoIsFittedToThePageAndCutToTheKeptPart() {
        // The right half of a 1600 x 1200 video: 800 x 1200 kept, shown 400 x 600 in the middle.
        val p = placeVideo(page, IntSize(1600, 1200), 0, CropBox(0.5f, 0f, 0.5f, 1f))
        assertEquals(VideoPlacement(IntRect(200, 0, 600, 600), 1f, 1f, 0f, -200f, 0f), p)
        assertEquals(IntRect(800, 0, 1600, 1200), keptRect(IntSize(1600, 1200), 0, CropBox(0.5f, 0f, 0.5f, 1f)))
    }

    @Test fun aTurnedVideoFillsThePageTheOtherWayRound() {
        // Stored 1200 x 1600, turned a quarter: 1600 x 1200, which fits the 800 x 600 page at half size.
        val p = placeVideo(page, IntSize(1200, 1600), 90, null)!!
        assertEquals(IntRect(0, 0, 800, 600), p.clip)
        assertEquals(90f, p.rotation)
        assertEquals(600f, p.scaleX * page.width, 0.01f)
        assertEquals(800f, p.scaleY * page.height, 0.01f)
        assertEquals(IntRect(0, 0, 1600, 1200), keptRect(IntSize(1200, 1600), 90, null))
        assertEquals(null, placeVideo(page, IntSize.Zero, 0, null))
    }

    @Test fun sampleSizeKeepsLongEdgeAtOrBelow2048() {
        assertEquals(1, decodeSampleSize(2048, 1000))
        assertEquals(2, decodeSampleSize(2049, 100))
        assertEquals(2, decodeSampleSize(4000, 3000))
        assertEquals(2, decodeSampleSize(4095, 10))
        assertEquals(2, decodeSampleSize(4096, 10))
        assertEquals(4, decodeSampleSize(4100, 10))
        assertEquals(4, decodeSampleSize(8000, 6000))
        for (edge in listOf(1, 500, 2047, 4095, 4096, 4097, 12000, 20000)) {
            assertTrue(edge / decodeSampleSize(edge, 1) <= 2048)
        }
    }

    private fun fakePlayer(calls: MutableList<String>): Player =
        Proxy.newProxyInstance(Player::class.java.classLoader, arrayOf(Player::class.java)) { _, m, _ ->
            calls += m.name
            null
        } as Player

    @Test fun playbackPausesOnStopOnly() {
        val calls = ArrayList<String>()
        val p = fakePlayer(calls)
        for (e in listOf(Lifecycle.Event.ON_CREATE, Lifecycle.Event.ON_START, Lifecycle.Event.ON_RESUME, Lifecycle.Event.ON_PAUSE)) pauseOnStop(p, e)
        assertTrue(calls.isEmpty())
        pauseOnStop(p, Lifecycle.Event.ON_STOP)
        assertEquals(listOf("pause"), calls)
        pauseOnStop(p, Lifecycle.Event.ON_START)
        assertEquals(listOf("pause"), calls) // no auto-resume
    }

    @Test fun detailsLineLeavesOutWhatIsUnknown() {
        val img = Item("/a.jpg", "a.jpg", false, 3_984_588, MediaKind.IMAGE)
        assertEquals("4032 × 3024 · 3.8 MB", details(img, IntSize(4032, 3024)))
        assertEquals("3.8 MB", details(img, null))
        assertEquals("", details(img.copy(size = 0), null))
    }

    @Test fun fileTypeNamesExtensionAndKind() {
        assertEquals("JPG image", fileType(Item("/a.jpg", "a.jpg", false, 1, MediaKind.IMAGE)))
        assertEquals("MP4 video", fileType(Item("/c.mp4", "c.mp4", false, 1, MediaKind.VIDEO)))
        assertEquals("File", fileType(Item("/README", "README", false, 1, MediaKind.OTHER)))
    }

    // A 400 × 400 picture on the 800 × 600 page fits at 1.5x: 600 × 600, 100 px bars left and right.
    private val square = IntSize(400, 400)

    @Test fun selectionAtFitMapsThroughTheLetterbox() {
        assertEquals(IntRect(0, 0, 400, 400), selectionToSource(Rect(0f, 0f, 800f, 600f), page, square, Zoom()))
        assertEquals(IntRect(0, 0, 200, 200), selectionToSource(Rect(100f, 0f, 400f, 300f), page, square, Zoom()))
        assertEquals(IntRect(0, 100, 100, 200), selectionToSource(Rect(20f, 150f, 250f, 300f), page, square, Zoom()))
    }

    @Test fun selectionOnTheBarsOnlyIsNothing() {
        assertNull(selectionToSource(Rect(0f, 0f, 100f, 600f), page, square, Zoom()))
        assertNull(selectionToSource(Rect(720f, 10f, 800f, 20f), page, square, Zoom()))
        assertNull(selectionToSource(Rect(300f, 300f, 300f, 400f), page, square, Zoom()))
        assertNull(selectionToSource(Rect(0f, 0f, 800f, 600f), IntSize.Zero, square, Zoom()))
    }

    @Test fun selectionFollowsZoomAndPan() {
        // Zoomed 2x about the centre: the lower-right quarter of the page.
        assertEquals(IntRect(200, 200, 333, 300), selectionToSource(Rect(400f, 300f, 800f, 600f), page, square, Zoom(2f)))
        // Panned right 100 and up 50 as well.
        assertEquals(IntRect(200, 200, 267, 267), selectionToSource(Rect(500f, 250f, 700f, 450f), page, square, Zoom(2f, Offset(100f, -50f))))
        // A Zoom produced by a double-tap round-trips: the tapped point lands where it was.
        val z = Zoom().toggled(Offset(100f, -60f), page)
        // Tapped at (500, 240) on the page, which is (266.7, 160) in the picture.
        assertEquals(IntRect(264, 157, 269, 163), selectionToSource(Rect(490f, 230f, 510f, 250f), page, square, z))
    }

    @Test fun selectionOfAWidePictureAtFullSize() {
        // 4000 × 1000 shown 800 × 200 in the middle of the page (bars above and below).
        val wide = IntSize(4000, 1000)
        assertEquals(IntRect(0, 0, 4000, 1000), selectionToSource(Rect(0f, 0f, 800f, 600f), page, wide, Zoom()))
        assertEquals(IntRect(2000, 500, 4000, 1000), selectionToSource(Rect(400f, 300f, 900f, 700f), page, wide, Zoom()))
    }

    /** [raw] turned clockwise by [degrees], as rows of pixel values. */
    private fun rotate(raw: List<List<Int>>, degrees: Int): List<List<Int>> {
        var img = raw
        repeat(degrees / 90) { val h = img.size; img = List(img[0].size) { y -> List(h) { x -> img[h - 1 - x][y] } } }
        return img
    }

    private fun crop(img: List<List<Int>>, r: IntRect) = (r.top until r.bottom).map { y -> (r.left until r.right).map { x -> img[y][x] } }

    @Test fun uprightRegionsComeFromTheRightStoredPixels() {
        val raw = List(6) { y -> List(8) { x -> y * 8 + x } } // 8 × 6, every pixel unique
        val region = IntRect(1, 2, 4, 5)
        for (degrees in listOf(0, 90, 180, 270)) {
            val upright = rotate(raw, degrees)
            val r = uprightToRaw(region, IntSize(8, 6), degrees)
            assertEquals("$degrees°", crop(upright, region), rotate(crop(raw, r), degrees))
        }
    }

    @Test fun copiesStayFullSizeUpTo24Megapixels() {
        assertEquals(1, copySampleSize(4000, 3000))
        assertEquals(1, copySampleSize(4898, 4898))
        assertEquals(2, copySampleSize(6000, 4001))
        assertEquals(2, copySampleSize(8000, 6000))
        assertEquals(4, copySampleSize(16000, 12000))
    }
}
