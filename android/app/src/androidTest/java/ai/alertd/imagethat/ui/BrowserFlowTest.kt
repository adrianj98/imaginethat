package ai.alertd.imagethat.ui

import ai.alertd.imagethat.data.Item
import ai.alertd.imagethat.data.LocalSource
import ai.alertd.imagethat.data.MediaKind
import ai.alertd.imagethat.data.MobileVaultApi
import ai.alertd.imagethat.data.SourceError
import ai.alertd.imagethat.data.VaultSource
import android.content.ClipboardManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import androidx.activity.ComponentActivity
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.doubleClick
import androidx.compose.ui.test.pinch
import androidx.compose.ui.test.swipe
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream

/** A remote-like vault held in memory. */
internal class MemVault : VaultSource {
    val files = linkedMapOf<String, ByteArray>()
    var lockedList = false
    override suspend fun list(path: String): List<Item> {
        if (lockedList) throw SourceError.Locked
        return files.map { (p, b) ->
            val name = p.substringAfterLast('/')
            val kind = when (name.substringAfterLast('.')) { "png" -> MediaKind.IMAGE; "mp4" -> MediaKind.VIDEO; else -> MediaKind.OTHER }
            Item(p, name, false, b.size.toLong(), kind)
        }
    }
    override suspend fun open(path: String, range: LongRange?): InputStream = ByteArrayInputStream(files[path] ?: throw SourceError.NotFound)
    override suspend fun size(path: String) = files[path]?.size?.toLong() ?: throw SourceError.NotFound
    override suspend fun thumbnail(path: String, px: Int) = ByteArray(0)
    override suspend fun upload(dir: String, name: String, input: InputStream, length: Long) { files["/$name"] = input.use { it.readBytes() } }
    override suspend fun mkdir(path: String) = Unit
    override suspend fun move(from: String, to: String) { files[to] = files.remove(from)!! }
    override suspend fun delete(path: String) { files.remove(path) }
}

class BrowserFlowTest {
    @get:Rule val rule = createAndroidComposeRule<ComponentActivity>()
    private val fx = TestFixture()
    private val mem = MemVault()
    private lateinit var offline: LocalSource

    private fun png(): ByteArray = ByteArrayOutputStream().also {
        Bitmap.createBitmap(64, 48, Bitmap.Config.ARGB_8888).apply { eraseColor(0xFF3366CC.toInt()) }.compress(Bitmap.CompressFormat.PNG, 100, it)
    }.toByteArray()

    @Before fun setUp() {
        fx.local.createOffline(TestFixture.PASSWORD.toCharArray())
        offline = LocalSource(MobileVaultApi(fx.local.openOffline(TestFixture.PASSWORD.toCharArray())))
        fx.session.registerSource(OFFLINE_ID, "Offline vault", offline)
        mem.files["/pic.png"] = png()
        mem.files["/clip.mp4"] = ByteArray(2048) { 7 }
        mem.files["/notes.txt"] = "hello".toByteArray()
        fx.session.registerSource("srv:v1", "Trips", mem)
    }

    @After fun tearDown() {
        rule.runOnUiThread { fx.cleanup() }
    }

    private fun show(id: String) = rule.setContent {
        MaterialTheme { BrowserScreen(fx.session, id, null, onBack = {}, onSetOfflinePassword = {}) }
    }

    private fun waitForTag(tag: String) = rule.waitUntil(20_000) { rule.onAllNodes(hasTestTag(tag)).fetchSemanticsNodes().isNotEmpty() }
    private fun gone(tag: String) = rule.waitUntil(20_000) { rule.onAllNodes(hasTestTag(tag)).fetchSemanticsNodes().isEmpty() }

    @Test fun imageOpensInViewerAndClosesBack() {
        show("srv:v1")
        waitForTag("item-pic.png")
        rule.onNodeWithTag("item-pic.png").performClick()
        waitForTag("viewer-image")
        rule.onNodeWithTag("viewer").assertIsDisplayed()
        rule.onNodeWithTag("viewer-close").performClick()
        waitForTag("browser-grid")
    }

    private fun statusBarShown(): Boolean {
        var shown = true
        rule.runOnUiThread {
            val insets = ViewCompat.getRootWindowInsets(rule.activity.window.decorView)
            shown = insets?.isVisible(WindowInsetsCompat.Type.statusBars()) ?: true
        }
        return shown
    }

    @Test fun fullscreenHidesTheBarsAndATapOnTheImageBringsThemBack() {
        show("srv:v1")
        waitForTag("item-pic.png")
        rule.onNodeWithTag("item-pic.png").performClick()
        waitForTag("viewer-image")
        rule.onNodeWithTag("viewer-fullscreen").performClick()
        gone("viewer-close")
        gone("viewer-info")
        rule.waitUntil(10_000) { !statusBarShown() }
        rule.onNodeWithTag("viewer-image").performClick()
        waitForTag("viewer-close")
        rule.waitUntil(10_000) { statusBarShown() }
    }

    @Test fun backLeavesFullscreenBeforeItClosesTheViewer() {
        show("srv:v1")
        waitForTag("item-clip.mp4")
        rule.onNodeWithTag("item-clip.mp4").performClick()
        waitForTag("viewer-video")
        rule.onNodeWithTag("viewer-fullscreen").performClick()
        gone("viewer-close")
        rule.runOnUiThread { rule.activity.onBackPressedDispatcher.onBackPressed() }
        waitForTag("viewer-close")
        rule.onNodeWithTag("viewer").assertIsDisplayed()
        rule.waitUntil(10_000) { statusBarShown() }
    }

    @Test fun doubleTapZoomsAnImageInAndBackOut() {
        show("srv:v1")
        waitForTag("item-pic.png")
        rule.onNodeWithTag("item-pic.png").performClick()
        waitForTag("viewer-image")
        // How far depends on the picture's shape and the screen's: it grows to fill the page.
        val zoomed = SemanticsMatcher("is zoomed") {
            it.config.getOrNull(SemanticsProperties.StateDescription)?.startsWith("Zoomed") == true
        }
        val fit = SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Fit")
        rule.onNodeWithTag("viewer-image").assert(fit)
        rule.onNodeWithTag("viewer-image").performTouchInput { doubleClick() }
        rule.waitUntil(5_000) { rule.onAllNodes(hasTestTag("viewer-image") and zoomed).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithTag("viewer-image").performTouchInput { doubleClick() }
        rule.waitUntil(5_000) { rule.onAllNodes(hasTestTag("viewer-image") and fit).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun pinchAndDoubleTapZoomAVideo() {
        show("srv:v1")
        waitForTag("item-clip.mp4")
        rule.onNodeWithTag("item-clip.mp4").performClick()
        waitForTag("viewer-video")
        val fit = SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Fit")
        fun isFit() = rule.onAllNodes(hasTestTag("viewer-video") and fit).fetchSemanticsNodes().isNotEmpty()
        assertTrue(isFit())
        rule.onNodeWithTag("viewer-video").performTouchInput {
            pinch(center - Offset(40f, 0f), center - Offset(200f, 0f), center + Offset(40f, 0f), center + Offset(200f, 0f))
        }
        rule.waitUntil(5_000) { !isFit() }
        // Zoomed: a double-tap goes back to fit, and another zooms in again.
        rule.onNodeWithTag("viewer-video").performTouchInput { doubleClick(center - Offset(0f, 200f)) }
        rule.waitUntil(5_000) { isFit() }
        rule.onNodeWithTag("viewer-video").performTouchInput { doubleClick(center - Offset(0f, 200f)) }
        rule.waitUntil(5_000) { !isFit() }
    }

    @Test fun unsupportedTypeShowsNameAndSizeOnly() {
        show("srv:v1")
        waitForTag("item-notes.txt")
        rule.onNodeWithTag("item-notes.txt").performClick()
        waitForTag("viewer-unsupported")
        rule.onAllNodes(hasText("notes.txt")).fetchSemanticsNodes().isNotEmpty().let { assertTrue(it) }
        rule.onAllNodes(hasText("5 B")).fetchSemanticsNodes().isNotEmpty().let { assertTrue(it) }
    }

    @Test fun undecodableVideoShowsAnErrorInsteadOfCrashing() {
        show("srv:v1")
        waitForTag("item-clip.mp4")
        rule.onNodeWithTag("item-clip.mp4").performClick()
        waitForTag("viewer-video")
        waitForTag("viewer-error")
        rule.onNodeWithTag("viewer-close").performClick()
        waitForTag("browser-grid")
    }

    @Test fun saveOfflineShowsPerFileResultAndWritesToTheOfflineVault() {
        show("srv:v1")
        waitForTag("item-pic.png")
        rule.onNodeWithTag("item-pic.png").performTouchInput { longClick() }
        waitForTag("action-save-offline")
        rule.onNodeWithTag("action-save-offline").performClick()
        waitForTag("result-saved")
        rule.onNodeWithTag("result-ok").performClick()
        val saved = runBlocking { offline.list("/Server/Trips") }
        assertEquals(listOf("pic.png"), saved.map { it.name })
    }

    @Test fun saveOfflineIsNotOfferedInsideTheOfflineVault() {
        runBlocking { offline.upload("/", "x.png", ByteArrayInputStream(png()), png().size.toLong()) }
        show(OFFLINE_ID)
        waitForTag("item-x.png")
        rule.onNodeWithTag("item-x.png").performTouchInput { longClick() }
        waitForTag("action-delete")
        assertTrue(rule.onAllNodes(hasTestTag("action-save-offline")).fetchSemanticsNodes().isEmpty())
    }

    @Test fun deleteAsksThenRemovesTheFile() {
        show("srv:v1")
        waitForTag("item-notes.txt")
        rule.onNodeWithTag("item-notes.txt").performTouchInput { longClick() }
        rule.onNodeWithTag("action-delete").performClick()
        waitForTag("delete-confirm")
        assertTrue("/notes.txt" in mem.files)
        rule.onNodeWithTag("delete-confirm").performClick()
        gone("item-notes.txt")
        assertTrue("/notes.txt" !in mem.files)
    }

    @Test fun deleteFromTheViewerAsksThenShowsTheNextImage() {
        mem.files["/pic2.png"] = png()
        show("srv:v1")
        waitForTag("item-pic.png")
        rule.onNodeWithTag("item-pic.png").performClick()
        waitForTag("viewer-image")
        rule.onNodeWithTag("viewer-delete").performClick()
        waitForTag("delete-confirm")
        rule.onNodeWithTag("delete-confirm").performClick()
        rule.waitUntil(20_000) { "/pic.png" !in mem.files && rule.onAllNodes(hasText("pic2.png")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithTag("viewer").assertIsDisplayed()
        rule.onNodeWithTag("viewer-close").performClick()
        waitForTag("browser-grid")
        // The viewer's one-file selection does not leak into the grid.
        assertTrue(rule.onAllNodes(hasTestTag("action-delete")).fetchSemanticsNodes().isEmpty())
    }

    @Test fun viewerInfoShowsTheFullImageSize() {
        show("srv:v1")
        waitForTag("item-pic.png")
        rule.onNodeWithTag("item-pic.png").performClick()
        waitForTag("viewer-image")
        rule.onNodeWithTag("viewer-info").performClick()
        waitForTag("viewer-info-dialog")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("64 × 48")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithTag("viewer-info-done").performClick()
        gone("viewer-info-dialog")
    }

    @Test fun selectThenSelectAllPicksEveryItem() {
        show("srv:v1")
        waitForTag("item-pic.png")
        rule.onNodeWithTag("browser-select").performClick()
        waitForTag("selection-all")
        rule.onNodeWithTag("selection-all").performClick()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("3 selected")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithTag("selection-cancel").performClick()
        waitForTag("browser-select")
    }

    @Test fun lockedListingReportsTheSourceLockedInsteadOfShowingAnEmptyFolder() {
        mem.lockedList = true
        val seen = java.util.concurrent.atomic.AtomicReference<SessionEvent?>()
        val collector = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.Default).launch {
            fx.session.events.collect { seen.set(it) }
        }
        try {
            rule.setContent { MaterialTheme { BrowserScreen(fx.session, "srv:v1", null, onBack = {}, onSetOfflinePassword = {}) } }
            rule.waitUntil(20_000) { seen.get() != null }
            assertEquals(SessionEvent.SourceLocked("srv:v1"), seen.get())
            assertTrue(fx.session.source("srv:v1") == null)
            assertTrue(rule.onAllNodes(hasTestTag("browser-empty")).fetchSemanticsNodes().isEmpty())
        } finally {
            collector.cancel()
        }
    }

    @Test fun offlineSetupDetourReturnsToTheSameBrowser() {
        lateinit var nav: androidx.navigation.NavHostController
        rule.setContent {
            nav = androidx.navigation.compose.rememberNavController()
            MaterialTheme { AppNav(fx.session, null, nav) }
        }
        rule.waitUntil(20_000) { nav.currentDestination?.route == Routes.HOME }
        rule.runOnUiThread { nav.navigate(Routes.browser("srv:v1")) }
        waitForTag("item-pic.png")
        rule.onNodeWithTag("item-pic.png").performTouchInput { longClick() }
        rule.runOnUiThread { nav.navigate(Routes.SET_OFFLINE) }
        rule.waitUntil(20_000) { nav.currentDestination?.route == Routes.SET_OFFLINE }
        rule.onNode(hasText("Not now")).performClick()
        rule.waitUntil(20_000) { nav.currentDestination?.route == Routes.BROWSER }
        // Same browser with its selection; Back leads to Home, not to a second browser.
        waitForTag("action-save-offline")
        rule.runOnUiThread { nav.popBackStack() }
        rule.waitUntil(20_000) { nav.currentDestination?.route == Routes.HOME }
        rule.runOnUiThread { assertTrue(!nav.popBackStack()) }
    }

    /** 64 × 48: left half red, right half blue. */
    private fun halves(): ByteArray = ByteArrayOutputStream().also { out ->
        val b = Bitmap.createBitmap(64, 48, Bitmap.Config.ARGB_8888)
        for (y in 0 until 48) for (x in 0 until 64) b.setPixel(x, y, if (x < 32) Color.RED else Color.BLUE)
        b.compress(Bitmap.CompressFormat.PNG, 100, out)
    }.toByteArray()

    private fun clipUri(): Uri? {
        var uri: Uri? = null
        rule.runOnUiThread {
            val cm = rule.activity.getSystemService(ClipboardManager::class.java)
            uri = cm.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.uri
        }
        return uri
    }

    /** Waits for a new image on the clipboard (not [previous]) and decodes it through ClipProvider. */
    private fun clippedImage(previous: Uri?): Pair<Uri, Bitmap> {
        rule.waitUntil(20_000) { clipUri().let { it != null && it != previous } }
        val uri = clipUri()!!
        assertEquals("${rule.activity.packageName}.clip", uri.authority)
        rule.runOnUiThread {
            val cm = rule.activity.getSystemService(ClipboardManager::class.java)
            val desc = cm.primaryClipDescription!!
            assertTrue(desc.hasMimeType("image/png"))
            assertTrue(desc.extras?.getBoolean("android.content.extra.IS_SENSITIVE") == true)
        }
        assertEquals("image/png", rule.activity.contentResolver.getType(uri))
        val bitmap = rule.activity.contentResolver.openInputStream(uri)!!.use { BitmapFactory.decodeStream(it) }
        assertNotNull("the clip decodes as an image", bitmap)
        return uri to bitmap
    }

    private fun copiedConfirmation() {
        // Android 13 and later show their own confirmation; earlier, the viewer does.
        if (Build.VERSION.SDK_INT < 33) waitForTag("viewer-notice")
    }

    /**
     * Drags out, on the select layer, the region of a [w] × [h] picture shown fitted on the page
     * from picture x [fromX] to past its right edge, and from above it to below it.
     */
    private fun selectRightOf(fromX: Float, w: Int, h: Int) {
        val page = rule.onNodeWithTag("viewer-select-area").fetchSemanticsNode().size
        val fit = minOf(page.width.toFloat() / w, page.height.toFloat() / h)
        val left = (page.width - w * fit) / 2f
        val top = (page.height - h * fit) / 2f
        rule.onNodeWithTag("viewer-select-area").performTouchInput {
            swipe(Offset(left + fromX * fit, top - 20f), Offset(left + w * fit + 20f, top + h * fit + 20f), 400)
        }
    }

    @Test fun copyPutsTheWholeImageAndThenASelectedRegionOnTheClipboard() {
        mem.files["/halves.png"] = halves()
        show("srv:v1")
        waitForTag("item-halves.png")
        rule.onNodeWithTag("item-halves.png").performClick()
        waitForTag("viewer-copy")
        val before = clipUri()
        rule.onNodeWithTag("viewer-copy").performClick()
        val (first, whole) = clippedImage(before)
        copiedConfirmation()
        assertEquals(64 to 48, whole.width to whole.height)
        assertEquals(Color.RED, whole.getPixel(5, 5))
        assertEquals(Color.BLUE, whole.getPixel(60, 40))

        // Select mode: the right half, at the picture's own resolution.
        rule.onNodeWithTag("viewer-select").performClick()
        waitForTag("viewer-select-area")
        selectRightOf(32.3f, 64, 48)
        rule.onNodeWithTag("viewer-copy").performClick()
        val (_, region) = clippedImage(first)
        assertEquals(32 to 48, region.width to region.height)
        for (y in 0 until region.height) for (x in 0 until region.width) assertEquals("($x, $y)", Color.BLUE, region.getPixel(x, y))
        // Copying a selection leaves select mode.
        gone("viewer-select-area")
        rule.onNodeWithTag("viewer-close").assertIsDisplayed()
    }

    @Test fun backLeavesSelectModeBeforeItClosesTheViewer() {
        show("srv:v1")
        waitForTag("item-pic.png")
        rule.onNodeWithTag("item-pic.png").performClick()
        waitForTag("viewer-select")
        rule.onNodeWithTag("viewer-select").performClick()
        waitForTag("viewer-select-area")
        gone("viewer-close")
        rule.runOnUiThread { rule.activity.onBackPressedDispatcher.onBackPressed() }
        gone("viewer-select-area")
        waitForTag("viewer-close")
        rule.onNodeWithTag("viewer").assertIsDisplayed()
    }

    @Test fun lockingDropsTheCopiedImage() {
        show("srv:v1")
        waitForTag("item-pic.png")
        rule.onNodeWithTag("item-pic.png").performClick()
        waitForTag("viewer-copy")
        val before = clipUri()
        rule.onNodeWithTag("viewer-copy").performClick()
        val (uri, _) = clippedImage(before)
        rule.runOnUiThread { fx.session.lockAll() }
        assertTrue(runCatching { rule.activity.contentResolver.openInputStream(uri)!!.use { it.readBytes() } }.isFailure)
    }

    /**
     * A one-second, all-green 320 × 240 H.264 MP4, encoded on the device (the repo has no video
     * fixture). Null when the device has no encoder that takes a Surface.
     */
    private fun greenMp4(): ByteArray? = runCatching {
        val w = 320
        val h = 240
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w, h).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, 400_000)
            setInteger(MediaFormat.KEY_FRAME_RATE, 20)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
        }
        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        val surface = codec.createInputSurface()
        codec.start()
        // Test fixture only: synthetic frames, not vault content.
        val file = File.createTempFile("green", ".mp4", rule.activity.cacheDir)
        val muxer = MediaMuxer(file.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        var track = -1
        val info = MediaCodec.BufferInfo()
        fun drain(end: Boolean) {
            while (true) {
                val i = codec.dequeueOutputBuffer(info, 10_000)
                when {
                    i == MediaCodec.INFO_TRY_AGAIN_LATER -> if (!end) return
                    i == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> { track = muxer.addTrack(codec.outputFormat); muxer.start() }
                    i >= 0 -> {
                        val buf = codec.getOutputBuffer(i)!!
                        if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) info.size = 0
                        if (info.size > 0 && track >= 0) muxer.writeSampleData(track, buf, info)
                        codec.releaseOutputBuffer(i, false)
                        if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
                    }
                }
            }
        }
        repeat(20) {
            val c = surface.lockHardwareCanvas()
            c.drawColor(Color.GREEN)
            surface.unlockCanvasAndPost(c)
            drain(false)
            SystemClock.sleep(50) // frames are timestamped when posted
        }
        codec.signalEndOfInputStream()
        drain(true)
        codec.stop()
        codec.release()
        surface.release()
        muxer.stop()
        muxer.release()
        file.readBytes().also { file.delete() }
    }.getOrNull()

    private fun isGreen(c: Int) = Color.green(c) > 180 && Color.red(c) < 80 && Color.blue(c) < 80

    @Test fun copyPutsTheVideosCurrentFrameAndThenARegionOfItOnTheClipboard() {
        val mp4 = greenMp4()
        assumeTrue("no Surface-input H.264 encoder on this device", mp4 != null)
        mem.files["/green.mp4"] = mp4!!
        show("srv:v1")
        waitForTag("item-green.mp4")
        rule.onNodeWithTag("item-green.mp4").performClick()
        // Copy appears once the player has drawn a frame.
        waitForTag("viewer-copy")
        val before = clipUri()
        rule.onNodeWithTag("viewer-copy").performClick()
        val (first, frame) = clippedImage(before)
        copiedConfirmation()
        assertEquals(320 to 240, frame.width to frame.height)
        assertTrue("centre is green: ${Integer.toHexString(frame.getPixel(160, 120))}", isGreen(frame.getPixel(160, 120)))

        rule.onNodeWithTag("viewer-select").performClick()
        waitForTag("viewer-select-area")
        selectRightOf(160.4f, 320, 240)
        rule.onNodeWithTag("viewer-copy").performClick()
        val (_, region) = clippedImage(first)
        assertEquals(160 to 240, region.width to region.height)
        assertTrue(isGreen(region.getPixel(80, 120)))
    }
}
