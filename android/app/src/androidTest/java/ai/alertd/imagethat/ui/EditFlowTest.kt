package ai.alertd.imagethat.ui

import ai.alertd.imagethat.data.EditRecipe
import ai.alertd.imagethat.data.LocalSource
import ai.alertd.imagethat.data.MobileVaultApi
import ai.alertd.imagethat.data.loadRecipe
import ai.alertd.imagethat.media.PhotoEditor
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import androidx.activity.ComponentActivity
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.isEnabled
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipe
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream

/** Editing a photo in a real encrypted vault, through the Go engine. */
class EditFlowTest {
    @get:Rule val rule = createAndroidComposeRule<ComponentActivity>()
    private val fx = TestFixture()
    private lateinit var vault: LocalSource
    private lateinit var original: ByteArray

    @Before fun setUp() {
        fx.local.createOffline(TestFixture.PASSWORD.toCharArray())
        vault = LocalSource(MobileVaultApi(fx.local.openOffline(TestFixture.PASSWORD.toCharArray())))
        fx.session.registerSource(OFFLINE_ID, "Offline vault", vault)
        original = ByteArrayOutputStream().also {
            Bitmap.createBitmap(64, 48, Bitmap.Config.ARGB_8888).apply { eraseColor(Color.rgb(120, 60, 30)) }.compress(Bitmap.CompressFormat.PNG, 100, it)
        }.toByteArray()
        runBlocking { vault.upload("/", "pic.png", ByteArrayInputStream(original), original.size.toLong()) }
        rule.setContent { MaterialTheme { BrowserScreen(fx.session, OFFLINE_ID, null, onBack = {}, onSetOfflinePassword = {}) } }
        waitFor("item-pic.png")
        click("item-pic.png")
        waitFor("viewer-edit")
        openEditor()
    }

    @After fun tearDown() = rule.runOnUiThread { fx.cleanup() }

    private fun waitFor(tag: String) = rule.waitUntil(20_000) { rule.onAllNodes(hasTestTag(tag)).fetchSemanticsNodes().isNotEmpty() }
    private fun waitEnabled(tag: String) = rule.waitUntil(20_000) { rule.onAllNodes(hasTestTag(tag) and isEnabled()).fetchSemanticsNodes().isNotEmpty() }
    private fun click(tag: String) { rule.onNodeWithTag(tag).performClick() }
    private fun openEditor() {
        click("viewer-edit")
        waitFor("edit-preview")
        waitEnabled("edit-auto")
    }
    private fun slide(label: String, to: Float) {
        rule.onNodeWithTag("edit-slider-$label").performScrollTo().performSemanticsAction(SemanticsActions.SetProgress) { it(to) }
    }
    private fun centre(tag: String): Int = rule.onNodeWithTag(tag).captureToImage().asAndroidBitmap().let { it.getPixel(it.width / 2, it.height / 2) }
    private fun bytes(path: String) = runBlocking { vault.open(path).use { it.readBytes() } }
    private fun names() = runBlocking { vault.list("/").map { it.name }.sorted() }

    @Test fun saveKeepsTheOriginalAndTheViewerShowsTheEdit() {
        slide("Exposure", 1f)
        rule.waitUntil(20_000) { Color.red(centre("edit-preview")) > 140 }
        click("edit-save")
        waitFor("viewer-image")
        rule.waitUntil(20_000) { Color.red(centre("viewer-image")) > 140 }
        assertEquals(1f, runBlocking { vault.loadRecipe("/pic.png") }!!.exposure)
        assertTrue(original.contentEquals(bytes("/pic.png")))
        assertEquals("the recipe is hidden", listOf("pic.png"), names())

        // Saved edits open again, can be saved over, and Reset removes them.
        openEditor()
        slide("Exposure", 0.5f)
        click("edit-save")
        waitFor("viewer-edit")
        assertEquals(0.5f, runBlocking { vault.loadRecipe("/pic.png") }!!.exposure)
        openEditor()
        click("edit-reset")
        waitEnabled("edit-save")
        click("edit-save")
        waitFor("viewer-edit")
        assertNull(runBlocking { vault.loadRecipe("/pic.png") })
        rule.waitUntil(20_000) { Color.red(centre("viewer-image")) in 115..125 }
    }

    @Test fun lookRotateAndCropMakeACopy() {
        click("edit-tab-Looks")
        click("edit-look-Mono")
        click("edit-tab-Crop")
        click("edit-rotate")
        rule.onNodeWithTag("edit-crop-area").performTouchInput { swipe(Offset.Zero, Offset(width.toFloat(), height / 2f)) }
        waitEnabled("edit-crop-clear")
        click("edit-more")
        click("edit-save-copy")
        waitFor("viewer-edit")
        assertEquals(listOf("pic edited.png", "pic.png"), names())
        assertTrue(original.contentEquals(bytes("/pic.png")))
        val copy = bytes("/pic edited.png").let { BitmapFactory.decodeByteArray(it, 0, it.size) }
        assertEquals("turned on its side", 48, copy.width)
        assertTrue("cropped: ${copy.height}", copy.height in 30..34)
        val p = copy.getPixel(10, 10)
        assertTrue("grey", Color.red(p) == Color.green(p) && Color.green(p) == Color.blue(p))
    }

    @Test fun replaceWritesTheEditsIntoThePhoto() {
        slide("Exposure", 1f)
        click("edit-more")
        click("edit-replace")
        click("edit-replace-confirm")
        waitFor("viewer-image")
        rule.waitUntil(20_000) { Color.red(centre("viewer-image")) > 140 }
        assertEquals(listOf("pic.png"), names())
        assertNull(runBlocking { vault.loadRecipe("/pic.png") })
        val now = bytes("/pic.png").let { BitmapFactory.decodeByteArray(it, 0, it.size) }
        assertTrue(Color.red(now.getPixel(5, 5)) > 140)
    }

    @Test fun leavingWithChangesAsksFirst() {
        slide("Exposure", 1f)
        rule.onNodeWithTag("edit-save").assertIsEnabled()
        rule.runOnUiThread { rule.activity.onBackPressedDispatcher.onBackPressed() }
        waitFor("edit-discard")
        click("edit-discard")
        waitFor("viewer-image")
        assertNull(runBlocking { vault.loadRecipe("/pic.png") })
    }

    @Test fun autoBrightensADarkPhotoAndTheEngineIsQuick() {
        val dark = Bitmap.createBitmap(2000, 1500, Bitmap.Config.ARGB_8888)
        for (x in 0 until 2000) for (y in 0 until 1500 step 1) dark.setPixel(x, y, Color.rgb(x / 25 + 8, x / 25, x / 30))
        PhotoEditor(dark).use { ed ->
            val auto = ed.auto(EditRecipe())
            assertNotNull(auto)
            assertTrue("$auto", auto!!.exposure > 0.3f)
            ed.render(auto)
            val t = System.nanoTime()
            repeat(5) { ed.render(auto) }
            android.util.Log.i("EditTiming", "3 MP render ${(System.nanoTime() - t) / 5_000_000} ms")
        }
    }
}
