package ai.alertd.imagethat.ui

import ai.alertd.imagethat.ClipProvider
import ai.alertd.imagethat.R
import ai.alertd.imagethat.data.CropBox
import ai.alertd.imagethat.data.EditRecipe
import ai.alertd.imagethat.data.Item
import ai.alertd.imagethat.data.LocalSource
import ai.alertd.imagethat.data.MediaKind
import ai.alertd.imagethat.data.RemoteSource
import ai.alertd.imagethat.data.SourceError
import ai.alertd.imagethat.data.VaultSource
import ai.alertd.imagethat.data.loadRecipe
import ai.alertd.imagethat.media.PhotoEditor
import ai.alertd.imagethat.media.VaultDataSource
import ai.alertd.imagethat.ui.components.AccentChip
import ai.alertd.imagethat.ui.components.ActionTile
import ai.alertd.imagethat.ui.components.ActionTone
import ai.alertd.imagethat.ui.components.AppIcons
import ai.alertd.imagethat.ui.components.DialogButton
import ai.alertd.imagethat.ui.components.IconTile
import ai.alertd.imagethat.ui.components.RoundIconButton
import ai.alertd.imagethat.ui.components.SectionLabel
import ai.alertd.imagethat.ui.theme.Palette
import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapRegionDecoder
import android.graphics.Rect as AndroidRect
import android.graphics.Matrix
import android.net.Uri
import android.os.Build
import android.view.TextureView
import android.view.LayoutInflater
import android.view.View
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.PopupProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.HttpDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import androidx.media3.ui.TimeBar
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException

/** Images above this many bytes are not previewed: they are read whole into memory to be decoded. */
private const val MAX_IMAGE_BYTES = 48L * 1024 * 1024
/** Decoded images are downsampled until the long edge is at most about this many pixels. */
private const val MAX_DECODE_EDGE = 2048
private const val MAX_ZOOM = 6f
/** Where a double-tap zooms to when the picture's shape is not known, or it already fills the page. */
private const val TOGGLE_ZOOM = 2.5f
/** A picture this close to filling the page one way is taken as filling it. */
private const val FILL_SLACK = 1.01f
private const val DOUBLE_TAP_MS = 300L
/** Height, from the bottom of a video, left to the player's own control bar while it shows. */
private val PLAYER_CONTROLS_BAND = 120.dp

/** Zoom and pan of the photo or video on a page. Scale 1 is "fit"; [offset] is in pixels. */
internal data class Zoom(val scale: Float = 1f, val offset: Offset = Offset.Zero) {
    val isZoomed: Boolean get() = scale > 1f

    /** Applies a pinch and a drag, keeping the media from being dragged off a page of [size]. */
    fun transformed(zoomBy: Float, pan: Offset, size: IntSize): Zoom {
        val s = (scale * zoomBy).coerceIn(1f, MAX_ZOOM)
        return if (s == 1f) Zoom() else Zoom(s, clamp(offset + pan, s, size))
    }

    /**
     * Double-tap: back to fit when zoomed. Otherwise the picture ([media] is its size) grows until
     * its top and bottom reach the top and bottom of the page, staying centred that way and moving
     * sideways towards [tap] (measured from the centre of the page). A picture that already fills
     * the height grows to fill the width instead. Without [media], or when it fills the page both
     * ways, zooms in on [tap].
     */
    fun toggled(tap: Offset, size: IntSize, media: IntSize? = null): Zoom {
        if (isZoomed) return Zoom()
        if (media != null && media.width > 0 && media.height > 0 && size.width > 0 && size.height > 0) {
            val fit = minOf(size.width.toFloat() / media.width, size.height.toFloat() / media.height)
            val fillHeight = size.height / (media.height * fit)
            val fillWidth = size.width / (media.width * fit)
            if (fillHeight > FILL_SLACK) {
                val s = fillHeight.coerceAtMost(MAX_ZOOM)
                return Zoom(s, Offset(clamp(tap - tap * s, s, size).x, 0f))
            }
            if (fillWidth > FILL_SLACK) {
                val s = fillWidth.coerceAtMost(MAX_ZOOM)
                return Zoom(s, Offset(0f, clamp(tap - tap * s, s, size).y))
            }
        }
        return Zoom(TOGGLE_ZOOM, clamp(tap - tap * TOGGLE_ZOOM, TOGGLE_ZOOM, size))
    }

    /** Spoken by screen readers, and read by the UI tests. */
    val description: String get() = if (isZoomed) "Zoomed ${(scale * 100).toInt()}%" else "Fit"

    private fun clamp(o: Offset, s: Float, size: IntSize): Offset {
        val mx = size.width * (s - 1f) / 2f
        val my = size.height * (s - 1f) / 2f
        return Offset(o.x.coerceIn(-mx, mx), o.y.coerceIn(-my, my))
    }
}

/**
 * Maps [selection], in pixels of a page of [page] size, to pixels of the full-size picture
 * ([source] size) shown fitted and centred on that page (letterboxed) and then zoomed by [zoom]
 * about the page's centre. Clamped to the picture; null when it covers no whole pixel of it.
 */
internal fun selectionToSource(selection: Rect, page: IntSize, source: IntSize, zoom: Zoom): IntRect? {
    if (page.width <= 0 || page.height <= 0 || source.width <= 0 || source.height <= 0) return null
    val fit = minOf(page.width.toFloat() / source.width, page.height.toFloat() / source.height)
    val left = (page.width - source.width * fit) / 2f
    val top = (page.height - source.height * fit) / 2f
    val centre = Offset(page.width / 2f, page.height / 2f)
    fun toSource(p: Offset): Offset {
        val unzoomed = centre + (p - centre - zoom.offset) / zoom.scale
        return Offset((unzoomed.x - left) / fit, (unzoomed.y - top) / fit)
    }
    val a = toSource(selection.topLeft)
    val b = toSource(selection.bottomRight)
    val l = Math.round(minOf(a.x, b.x)).coerceIn(0, source.width)
    val r = Math.round(maxOf(a.x, b.x)).coerceIn(0, source.width)
    val t = Math.round(minOf(a.y, b.y)).coerceIn(0, source.height)
    val btm = Math.round(maxOf(a.y, b.y)).coerceIn(0, source.height)
    return if (r > l && btm > t) IntRect(l, t, r, btm) else null
}

/**
 * The rectangle of the stored (un-rotated) image of [raw] size that becomes [upright] once
 * turned clockwise by [degrees] (0, 90, 180 or 270), as the EXIF orientation asks.
 */
internal fun uprightToRaw(upright: IntRect, raw: IntSize, degrees: Int): IntRect = when (degrees) {
    90 -> IntRect(upright.top, raw.height - upright.right, upright.bottom, raw.height - upright.left)
    180 -> IntRect(raw.width - upright.right, raw.height - upright.bottom, raw.width - upright.left, raw.height - upright.top)
    270 -> IntRect(raw.width - upright.bottom, upright.left, raw.width - upright.top, upright.right)
    else -> upright
}

/**
 * The part of a [video] that [crop] keeps once it is turned clockwise by [rotation], in pixels of
 * the turned picture.
 */
internal fun keptRect(video: IntSize, rotation: Int, crop: CropBox?): IntRect {
    val quarter = rotation.mod(180) != 0
    val w = if (quarter) video.height else video.width
    val h = if (quarter) video.width else video.height
    if (crop == null || w <= 0 || h <= 0) return IntRect(0, 0, w, h)
    val l = Math.round(crop.x * w).coerceIn(0, w - 1)
    val t = Math.round(crop.y * h).coerceIn(0, h - 1)
    return IntRect(l, t, Math.round((crop.x + crop.width) * w).coerceIn(l + 1, w), Math.round((crop.y + crop.height) * h).coerceIn(t + 1, h))
}

/**
 * How a turned and cropped video sits on its page. The video's view fills the page; it is scaled
 * about the page's centre (stretched to the page as it is, so each side has its own factor),
 * turned, moved, and then cut to [clip], the kept part fitted and centred on the page.
 */
internal data class VideoPlacement(
    val clip: IntRect, val scaleX: Float, val scaleY: Float, val rotation: Float, val translationX: Float, val translationY: Float,
)

/** Where a [video] turned clockwise by [rotation] and cropped to [crop] goes on a [page]; null while a size is not known. */
internal fun placeVideo(page: IntSize, video: IntSize, rotation: Int, crop: CropBox?): VideoPlacement? {
    if (page.width <= 0 || page.height <= 0 || video.width <= 0 || video.height <= 0) return null
    val degrees = rotation.mod(360)
    val quarter = degrees % 180 != 0
    val turnedW = (if (quarter) video.height else video.width).toFloat()
    val turnedH = (if (quarter) video.width else video.height).toFloat()
    val c = crop ?: CropBox(0f, 0f, 1f, 1f)
    val keptW = turnedW * c.width
    val keptH = turnedH * c.height
    if (keptW <= 0f || keptH <= 0f) return null
    val scale = minOf(page.width / keptW, page.height / keptH)
    val left = (page.width - keptW * scale) / 2f
    val top = (page.height - keptH * scale) / 2f
    return VideoPlacement(
        IntRect(Math.round(left), Math.round(top), Math.round(left + keptW * scale), Math.round(top + keptH * scale)),
        video.width * scale / page.width, video.height * scale / page.height, degrees.toFloat(),
        // The crop's centre goes to the page's centre.
        (0.5f - (c.x + c.width / 2f)) * turnedW * scale, (0.5f - (c.y + c.height / 2f)) * turnedH * scale,
    )
}

/** Copies are decoded at full size up to this many pixels, then halved until they fit (memory). */
private const val MAX_COPY_PIXELS = 24_000_000L

/** Smallest power-of-two inSampleSize that brings [width] × [height] to at most [MAX_COPY_PIXELS]. */
internal fun copySampleSize(width: Int, height: Int): Int {
    var sample = 1
    while ((width / sample).toLong() * (height / sample) > MAX_COPY_PIXELS) sample *= 2
    return sample
}

/**
 * What a page offers to Copy: the full-size [source] size of its picture as shown now, the zoom it
 * is shown at, and [capture], which returns the full-size pixels of a region of it (or all of it).
 */
private class CopyTarget(
    val source: () -> IntSize,
    val zoom: () -> Zoom,
    val pause: () -> Unit = {},
    val capture: suspend (region: IntRect?) -> Bitmap,
)

private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}
private const val KEEP_ALIVE_MS = 30_000L

internal fun formatSize(bytes: Long): String = when {
    bytes < 1024 -> "$bytes B"
    bytes < 1024 * 1024 -> "%.1f KB".format(bytes / 1024.0)
    bytes < 1024L * 1024 * 1024 -> "%.1f MB".format(bytes / 1048576.0)
    else -> "%.2f GB".format(bytes / 1073741824.0)
}

/** What the viewer can do to the current file, run through the browser's selection actions. */
class ViewerActions(
    val canSaveOffline: Boolean,
    val onSaveOffline: (Item) -> Unit,
    val onMove: (Item) -> Unit,
    val onDelete: (Item) -> Unit,
    /** A photo was edited: the folder may list differently now. */
    val onEdited: () -> Unit = {},
)

/**
 * Full-screen pager over [items] (the folder's media). Images are decoded in memory and
 * pinch-zoomable; videos stream through Media3. Nothing is exported, shared or cached; Copy puts
 * the picture (or a selected region of it, or a video's current frame) on the clipboard, served
 * from memory by [ClipProvider].
 * Tapping an image hides the top bar and the bottom panel. Fullscreen hides those and the system
 * bars; Back, or a tap on an image, leaves it. Select mode draws a region to copy; Back leaves it.
 */
@Composable
fun ViewerScreen(
    session: Session,
    sourceId: String,
    source: VaultSource,
    items: List<Item>,
    startIndex: Int,
    onClose: () -> Unit,
    actions: ViewerActions? = null,
) {
    var fullscreen by remember { mutableStateOf(false) }
    var selecting by remember { mutableStateOf(false) }
    var selection by remember { mutableStateOf<Rect?>(null) }
    fun leaveSelect() {
        selecting = false
        selection = null
    }
    BackHandler {
        when {
            selecting -> leaveSelect()
            fullscreen -> fullscreen = false
            else -> onClose()
        }
    }
    val view = LocalView.current
    DisposableEffect(fullscreen) {
        val window = view.context.findActivity()?.window
        val bars = window?.let { WindowCompat.getInsetsController(it, view) }
        if (fullscreen) {
            bars?.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            bars?.hide(WindowInsetsCompat.Type.systemBars())
        }
        // Also runs when the viewer closes while fullscreen.
        onDispose { bars?.show(WindowInsetsCompat.Type.systemBars()) }
    }
    val pager = rememberPagerState(initialPage = startIndex.coerceIn(0, (items.size - 1).coerceAtLeast(0))) { items.size }
    var chromeWanted by remember { mutableStateOf(true) }
    val chrome = (chromeWanted && !fullscreen) || selecting
    // Whether the video player's own control bar is showing; in fullscreen the exit button rides with it.
    var playerControls by remember { mutableStateOf(false) }
    var info by remember { mutableStateOf<Item?>(null) }
    var editing by remember { mutableStateOf<Item?>(null) }
    // Counts the edits made to each photo here, so its page loads again.
    val revisions = remember { mutableStateMapOf<String, Int>() }
    var menu by remember { mutableStateOf(false) }
    // Full-size pixel dimensions, learned when a page decodes its image or the player reports the video size.
    val dims = remember { mutableStateMapOf<String, IntSize>() }
    // What each page shown can copy, once its picture is ready.
    val targets = remember { mutableStateMapOf<String, CopyTarget>() }
    var pageSize by remember { mutableStateOf(IntSize.Zero) }
    var copying by remember { mutableStateOf(false) }
    var notice by remember { mutableStateOf<String?>(null) }
    val cur = items.getOrNull(pager.currentPage)
    // A photo or video being looked at is not touched: the screen must not dim or lock over it.
    // The app's own idle auto-lock still applies.
    val showsMedia = cur?.media == MediaKind.IMAGE || cur?.media == MediaKind.VIDEO
    DisposableEffect(showsMedia) {
        if (showsMedia) view.keepScreenOn = true
        onDispose { view.keepScreenOn = false }
    }
    // What is on screen downloads before thumbnails, neighbouring pages and caching.
    LaunchedEffect(source, cur?.path) { (source as? LocalSource)?.focus(cur?.path) }
    DisposableEffect(source) { onDispose { (source as? LocalSource)?.focus(null) } }
    val target = cur?.let { targets[it.path] }
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    // A selection belongs to one page's picture.
    LaunchedEffect(cur?.path, target == null) { leaveSelect() }
    LaunchedEffect(notice) {
        if (notice != null) {
            delay(2_000)
            notice = null
        }
    }

    fun copy() {
        val t = target ?: return
        val item = cur ?: return
        val region = selection?.let { sel ->
            selectionToSource(sel, pageSize, t.source(), t.zoom()) ?: run {
                notice = "The selection is outside the picture"
                return
            }
        }
        copying = true
        scope.launch {
            try {
                val bitmap = t.capture(region)
                val png = withContext(Dispatchers.Default) {
                    try {
                        ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
                    } finally {
                        bitmap.recycle()
                    }
                }
                ClipProvider.copy(context, item.name, png)
                leaveSelect()
                // Android 13 and later confirm a copy themselves.
                if (Build.VERSION.SDK_INT < 33) notice = "Copied"
            } catch (e: CancellationException) {
                throw e
            } catch (e: SourceError.Locked) {
                session.reportLocked(sourceId)
                notice = "The vault is locked."
            } catch (e: Exception) {
                notice = "Could not copy"
            } catch (e: OutOfMemoryError) {
                notice = "Too large to copy"
            } finally {
                copying = false
            }
        }
    }

    editing?.let { item ->
        EditScreen(session, sourceId, source, item) { changed ->
            editing = null
            if (changed) {
                revisions[item.path] = (revisions[item.path] ?: 0) + 1
                actions?.onEdited?.invoke()
            }
        }
        return
    }

    Column(Modifier.fillMaxSize().background(Color.Black).testTag("viewer")) {
        Box(Modifier.weight(1f).fillMaxWidth().onSizeChanged { pageSize = it }) {
            HorizontalPager(
                pager, Modifier.fillMaxSize(), beyondViewportPageCount = 0, key = { items[it].path },
                userScrollEnabled = !selecting,
            ) { page ->
                // After Replace, the listed size may be the old file's until the folder reloads.
                val item = items[page].let { if (revisions[it.path] != null) it.copy(size = 0) else it }
                val onCopyTarget: (CopyTarget?) -> Unit = { if (it != null) targets[item.path] = it else targets.remove(item.path) }
                when (item.media) {
                    MediaKind.IMAGE -> ImagePage(
                        session, sourceId, source, item, onSize = { dims[item.path] = it }, onCopyTarget = onCopyTarget,
                        onTap = { if (fullscreen) fullscreen = false else chromeWanted = !chromeWanted },
                    )
                    MediaKind.VIDEO -> if (pager.settledPage == page) {
                        VideoPage(session, sourceId, source, item, onSize = { dims[item.path] = it }, onControls = { playerControls = it }, onCopyTarget = onCopyTarget)
                    } else Box(Modifier.fillMaxSize())
                    MediaKind.OTHER -> UnsupportedPage(item)
                }
            }
            // Above the page, so a drag draws the selection instead of panning or swiping.
            if (selecting) SelectionOverlay(selection, { selection = it }, Modifier.matchParentSize().testTag("viewer-select-area"))
            if (chrome) {
                Row(
                    Modifier.fillMaxWidth().statusBarsPadding().padding(start = 16.dp, end = 16.dp, top = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    if (selecting) {
                        RoundIconButton(AppIcons.Close, "Cancel selection", { leaveSelect() }, Modifier.testTag("viewer-select-cancel"), background = Palette.Scrim)
                    } else {
                        RoundIconButton(AppIcons.Back, "Close", onClose, Modifier.testTag("viewer-close"), background = Palette.Scrim)
                    }
                    Column(Modifier.weight(1f).padding(horizontal = 12.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                        if (selecting) {
                            Text(
                                if (selection == null) "Drag to select an area" else "Copy the selected area",
                                color = Palette.Text, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis,
                            )
                        } else {
                            Text(cur?.name.orEmpty(), color = Palette.Text, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text("${pager.currentPage + 1} of ${items.size}", color = Palette.TextSecondary, style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.Normal))
                        }
                    }
                    if (target != null) {
                        if (!selecting) {
                            RoundIconButton(
                                AppIcons.Select, "Select an area",
                                {
                                    target.pause()
                                    selecting = true
                                },
                                Modifier.padding(end = 8.dp).testTag("viewer-select"), background = Palette.Scrim,
                            )
                        }
                        RoundIconButton(
                            AppIcons.Copy, if (selection != null) "Copy selection" else "Copy",
                            { if (!copying) copy() },
                            Modifier.padding(end = if (selecting) 0.dp else 8.dp).testTag("viewer-copy")
                                .semantics { if (copying) stateDescription = "Copying" },
                            background = Palette.Scrim,
                        )
                    }
                    if (!selecting) {
                        RoundIconButton(AppIcons.Fullscreen, "Full screen", { fullscreen = true }, Modifier.padding(end = 8.dp).testTag("viewer-fullscreen"), background = Palette.Scrim)
                        Box {
                            RoundIconButton(AppIcons.More, "More options", { menu = true }, Modifier.testTag("viewer-more"), background = Palette.Scrim)
                            DropdownMenu(
                                expanded = menu,
                                onDismissRequest = { menu = false },
                                containerColor = Palette.Surface,
                                properties = PopupProperties(focusable = true, securePolicy = SecureFlagPolicy.SecureOn),
                            ) {
                                DropdownMenuItem(text = { Text("Info") }, onClick = { menu = false; info = cur })
                                DropdownMenuItem(text = { Text("Hide controls") }, onClick = { menu = false; chromeWanted = false })
                            }
                        }
                    }
                }
            }
            // A fullscreen video has no tap of its own to leave with, so the way out shows with its controls.
            if (fullscreen && !selecting && cur?.media == MediaKind.VIDEO && playerControls) {
                RoundIconButton(
                    AppIcons.FullscreenExit, "Exit full screen", { fullscreen = false },
                    Modifier.align(Alignment.TopEnd).statusBarsPadding().padding(16.dp).testTag("viewer-fullscreen-exit"),
                    background = Palette.Scrim,
                )
            }
            notice?.let {
                Text(
                    it, color = Palette.Text, style = MaterialTheme.typography.bodyMedium,
                    modifier = Modifier.align(Alignment.BottomCenter).padding(24.dp).clip(RoundedCornerShape(20.dp))
                        .background(Palette.Surface).padding(horizontal = 16.dp, vertical = 10.dp).testTag("viewer-notice"),
                )
            }
        }
        if (chrome && !selecting && cur != null) {
            ViewerPanel(
                cur, dims[cur.path], actions, onInfo = { info = cur },
                onEdit = if (target != null && cur.media == MediaKind.IMAGE && canEdit(cur)) {
                    { editing = if (revisions[cur.path] != null) cur.copy(size = 0) else cur }
                } else null,
                keep = (source as? LocalSource)?.takeIf { it.cachesFiles },
            )
        }
    }

    info?.let { item -> InfoDialog(item, dims[item.path], onDismiss = { info = null }) }
}

/**
 * Select mode's layer over the page: a drag draws [selection] (a new drag draws it again), the
 * rest of the page is dimmed and the selection outlined. A tap clears it.
 */
@Composable
internal fun SelectionOverlay(selection: Rect?, onSelection: (Rect?) -> Unit, modifier: Modifier) {
    val set by rememberUpdatedState(onSelection)
    val dim = Color.Black.copy(alpha = 0.55f)
    Canvas(
        modifier
            .semantics { stateDescription = selection?.let { "Selected ${it.width.toInt()} × ${it.height.toInt()}" } ?: "Nothing selected" }
            .pointerInput(Unit) {
                awaitEachGesture {
                    val down = awaitFirstDown()
                    down.consume()
                    fun clamp(p: Offset) = Offset(p.x.coerceIn(0f, size.width.toFloat()), p.y.coerceIn(0f, size.height.toFloat()))
                    val start = clamp(down.position)
                    var end = start
                    do {
                        val ev = awaitPointerEvent()
                        ev.changes.firstOrNull()?.let { end = clamp(it.position) }
                        ev.changes.forEach { it.consume() }
                        val r = Rect(minOf(start.x, end.x), minOf(start.y, end.y), maxOf(start.x, end.x), maxOf(start.y, end.y))
                        if (r.width > viewConfiguration.touchSlop || r.height > viewConfiguration.touchSlop) set(r)
                    } while (ev.changes.any { it.pressed })
                    if ((end - start).getDistance() <= viewConfiguration.touchSlop) set(null)
                }
            },
    ) {
        val r = selection ?: return@Canvas
        drawRect(dim, Offset.Zero, Size(size.width, r.top))
        drawRect(dim, Offset(0f, r.bottom), Size(size.width, size.height - r.bottom))
        drawRect(dim, Offset(0f, r.top), Size(r.left, r.height))
        drawRect(dim, Offset(r.right, r.top), Size(size.width - r.right, r.height))
        drawRect(Color.White, r.topLeft, r.size, style = Stroke(2.dp.toPx()))
    }
}

@Composable
private fun ViewerPanel(item: Item, size: IntSize?, actions: ViewerActions?, onInfo: () -> Unit, onEdit: (() -> Unit)?, keep: LocalSource?) {
    Column(
        Modifier.fillMaxWidth().background(Palette.Background).navigationBarsPadding().padding(start = 16.dp, end = 16.dp, top = 16.dp, bottom = 20.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Row(Modifier.padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            AccentChip("Encrypted at rest", filled = false, icon = AppIcons.Lock)
            Text(
                details(item, size), Modifier.testTag("viewer-details"),
                color = Palette.TextSecondary, style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.Normal),
                maxLines = 1, overflow = TextOverflow.Ellipsis,
            )
        }
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            val tile = Palette.Surface
            if (actions?.canSaveOffline == true) {
                ActionTile("Save offline", AppIcons.SaveOffline, { actions.onSaveOffline(item) }, Modifier.testTag("viewer-save-offline"), height = 60.dp, background = tile)
            }
            if (keep != null) KeepOnPhoneTile(keep, item, tile)
            if (onEdit != null) ActionTile("Edit", AppIcons.Edit, onEdit, Modifier.testTag("viewer-edit"), height = 60.dp, background = tile)
            if (actions != null) ActionTile("Move", AppIcons.MoveTo, { actions.onMove(item) }, Modifier.testTag("viewer-move"), height = 60.dp, background = tile)
            ActionTile("Info", AppIcons.Info, onInfo, Modifier.testTag("viewer-info"), height = 60.dp, background = tile)
            if (actions != null) {
                ActionTile("Delete", AppIcons.Delete, { actions.onDelete(item) }, Modifier.testTag("viewer-delete"), tone = ActionTone.Destructive, height = 60.dp, background = tile)
            }
        }
    }
}

private sealed interface Keep {
    object Checking : Keep
    object Remote : Keep
    /** Being fetched; [fraction] is null until the size is known. */
    class Fetching(val fraction: Float?) : Keep
    object OnPhone : Keep
}

/**
 * Keeps the file of a vault that lives elsewhere (client-decrypt server, Google Drive) on the
 * phone, as ciphertext the engine reads without the network. Tapping again cancels a fetch in
 * progress, or drops the phone's copy. A fetch stops when the viewer closes.
 */
@Composable
private fun RowScope.KeepOnPhoneTile(source: LocalSource, item: Item, background: Color) {
    val scope = rememberCoroutineScope()
    var state by remember(item.path) { mutableStateOf<Keep>(Keep.Checking) }
    var fetch by remember(item.path) { mutableStateOf<Job?>(null) }
    var error by remember(item.path) { mutableStateOf<String?>(null) }
    LaunchedEffect(item.path) {
        state = if (runCatching { source.isCached(item.path) }.getOrDefault(false)) Keep.OnPhone else Keep.Remote
    }
    fun onClick() {
        error = null
        when (state) {
            Keep.Checking -> Unit
            is Keep.Fetching -> fetch?.cancel()
            Keep.Remote -> {
                state = Keep.Fetching(null)
                fetch = scope.launch {
                    state = try {
                        source.cacheFile(item.path) { done, total ->
                            state = Keep.Fetching(if (total > 0) (done.toFloat() / total).coerceIn(0f, 1f) else null)
                        }
                        Keep.OnPhone
                    } catch (e: CancellationException) {
                        state = Keep.Remote
                        throw e
                    } catch (e: Exception) {
                        error = e.message ?: "Could not keep the file"
                        Keep.Remote
                    }
                }
            }
            Keep.OnPhone -> scope.launch {
                state = try {
                    source.uncache(item.path)
                    Keep.Remote
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    error = e.message ?: "Could not remove the copy"
                    Keep.OnPhone
                }
            }
        }
    }
    val label = when (val st = state) {
        Keep.Checking, Keep.Remote -> if (error != null) "Retry" else "Cache"
        is Keep.Fetching -> st.fraction?.let { "Cancel ${(it * 100).toInt()}%" } ?: "Cancel"
        Keep.OnPhone -> "Cached"
    }
    ActionTile(
        label, if (state == Keep.OnPhone) AppIcons.Check else AppIcons.Phone, { onClick() },
        Modifier.testTag("viewer-keep").semantics { error?.let { stateDescription = it } },
        tone = if (state == Keep.OnPhone) ActionTone.Accent else ActionTone.Default,
        enabled = state != Keep.Checking, height = 60.dp, background = background,
    )
}

/** "4032 × 3024 · 3.8 MB", leaving out what is not known yet. */
internal fun details(item: Item, size: IntSize?): String = listOfNotNull(
    size?.let { "${it.width} × ${it.height}" },
    item.size.takeIf { it > 0 }?.let { formatSize(it) },
).joinToString(" · ")

/** Human file type from the name and media kind, e.g. "JPG image". */
internal fun fileType(item: Item): String {
    val ext = item.name.substringAfterLast('.', "").uppercase().takeIf { it.isNotEmpty() && it.length <= 5 }
    val kind = when (item.media) { MediaKind.IMAGE -> "image"; MediaKind.VIDEO -> "video"; MediaKind.OTHER -> "file" }
    return if (ext != null) "$ext $kind" else kind.replaceFirstChar { it.uppercase() }
}

@Composable
private fun InfoDialog(item: Item, size: IntSize?, onDismiss: () -> Unit) {
    SecureAlertDialog(
        onDismissRequest = onDismiss,
        title = "Info",
        confirmButton = { DialogButton("Done", onDismiss, Modifier.testTag("viewer-info-done")) },
    ) {
        Column(Modifier.testTag("viewer-info-dialog"), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            InfoLine("Name", item.name)
            InfoLine("Type", fileType(item))
            if (item.size > 0) InfoLine("Size", formatSize(item.size))
            InfoLine("Dimensions", size?.let { "${it.width} × ${it.height}" } ?: "Not known")
            InfoLine("Storage", "Encrypted in the vault; decrypted only in memory")
        }
    }
}

@Composable
private fun InfoLine(label: String, value: String) {
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        SectionLabel(label)
        Text(value, color = Palette.Text, style = MaterialTheme.typography.bodyMedium)
    }
}

@Composable
private fun UnsupportedPage(item: Item) {
    Column(
        Modifier.fillMaxSize().padding(32.dp).testTag("viewer-unsupported"),
        verticalArrangement = Arrangement.spacedBy(10.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        IconTile(AppIcons.File, tint = Palette.TextSecondary, background = Palette.Surface, border = Palette.Divider, size = 72.dp, radius = 22.dp, iconSize = 28.dp)
        Text(item.name, color = Palette.Text, style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
        Text(formatSize(item.size), color = Palette.TextSecondary, style = MaterialTheme.typography.bodySmall)
        Text("This file type cannot be previewed.", color = Palette.TextTertiary, style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(top = 8.dp))
    }
}

private sealed interface ImageLoad {
    object Loading : ImageLoad
    class Ready(val bitmap: Bitmap, val fullSize: IntSize, val recipe: EditRecipe?) : ImageLoad
    class Failed(val message: String) : ImageLoad
}

@Composable
private fun ImagePage(
    session: Session, sourceId: String, source: VaultSource, item: Item,
    onSize: (IntSize) -> Unit, onCopyTarget: (CopyTarget?) -> Unit, onTap: () -> Unit,
) {
    var load by remember(item.path) { mutableStateOf<ImageLoad>(ImageLoad.Loading) }
    var zoom by remember(item.path) { mutableStateOf(Zoom()) }
    LaunchedEffect(item.path) {
        load = try {
            loadBitmap(source, item).also { onSize(it.fullSize) }
        } catch (e: CancellationException) {
            throw e
        } catch (e: SourceError.Locked) {
            session.reportLocked(sourceId)
            ImageLoad.Failed("The vault is locked.")
        } catch (e: Exception) {
            ImageLoad.Failed(e.message ?: "Could not load the image")
        }
    }
    // Free the decoded pixels as soon as the page leaves composition.
    DisposableEffect(item.path) {
        onDispose { (load as? ImageLoad.Ready)?.bitmap?.recycle() }
    }
    when (val l = load) {
        ImageLoad.Loading -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = Palette.Accent) }
        is ImageLoad.Failed -> Box(Modifier.fillMaxSize().padding(32.dp), contentAlignment = Alignment.Center) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(item.name, color = Palette.Text, style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
                Text(l.message, color = Palette.TextSecondary, style = MaterialTheme.typography.bodySmall, textAlign = TextAlign.Center, modifier = Modifier.testTag("viewer-error"))
            }
        }
        is ImageLoad.Ready -> {
            ZoomableImage(l.bitmap, item.name, zoom, { zoom = it }, onTap)
            // Copies decode the file again at full size: the bitmap shown may be downsampled.
            DisposableEffect(l) {
                onCopyTarget(CopyTarget({ l.fullSize }, zoom = { zoom }, capture = { region ->
                    if (l.recipe != null) copyEdited(source, item, l.recipe, l.fullSize, region) else copyImage(source, item, l.fullSize, region)
                }))
                onDispose { onCopyTarget(null) }
            }
        }
    }
}

@Composable
private fun ZoomableImage(bitmap: Bitmap, description: String, zoom: Zoom, onZoom: (Zoom) -> Unit, onTap: () -> Unit) {
    val zoomNow by rememberUpdatedState(zoom)
    var size by remember { mutableStateOf(IntSize.Zero) }

    Image(
        bitmap = bitmap.asImageBitmap(),
        contentDescription = description,
        contentScale = ContentScale.Fit,
        modifier = Modifier
            .fillMaxSize()
            .testTag("viewer-image")
            .semantics { stateDescription = zoom.description }
            .onSizeChanged { size = it }
            .pointerInput(bitmap) {
                detectTapGestures(
                    onTap = { onTap() },
                    onDoubleTap = { tap ->
                        onZoom(zoomNow.toggled(tap - Offset(size.width / 2f, size.height / 2f), size, IntSize(bitmap.width, bitmap.height)))
                    },
                )
            }
            .pointerInput(bitmap) {
                // Single-finger drags are only taken while zoomed in, so the pager can still swipe at 1x.
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false)
                    do {
                        val ev = awaitPointerEvent(PointerEventPass.Main)
                        if (ev.changes.size > 1 || zoomNow.isZoomed) {
                            onZoom(zoomNow.transformed(ev.calculateZoom(), ev.calculatePan(), size))
                            ev.changes.forEach { if (it.positionChanged()) it.consume() }
                        }
                    } while (ev.changes.any { it.pressed })
                }
            }
            .graphicsLayer(scaleX = zoom.scale, scaleY = zoom.scale, translationX = zoom.offset.x, translationY = zoom.offset.y),
    )
}

/** Smallest power-of-two inSampleSize that brings the long edge to at most [MAX_DECODE_EDGE]. */
internal fun decodeSampleSize(width: Int, height: Int): Int {
    var sample = 1
    while (maxOf(width, height) / sample > MAX_DECODE_EDGE) sample *= 2
    return sample
}

/** Private audio must not play on after the app leaves the foreground; playback is not resumed automatically. */
internal fun pauseOnStop(player: Player, event: Lifecycle.Event) {
    if (event == Lifecycle.Event.ON_STOP) player.pause()
}

/** Reads the whole (bounded) file into memory and decodes a downsampled, upright bitmap with its saved edits, and the full size of that. */
private suspend fun loadBitmap(source: VaultSource, item: Item): ImageLoad.Ready = withContext(Dispatchers.IO) {
    // A photo whose edits can't be read is still worth showing.
    val recipe = if (!canEdit(item)) null else try {
        source.loadRecipe(item.path)?.takeUnless { it.isIdentity }
    } catch (e: SourceError.Locked) {
        throw e
    } catch (e: SourceError) {
        null
    }
    val bytes = readImage(source, item)
    val raw = imageBounds(bytes)
    val degrees = exifDegrees(bytes)
    val full = if (degrees == 90 || degrees == 270) IntSize(raw.height, raw.width) else raw
    val upright = decodeUpright(bytes, decodeSampleSize(raw.width, raw.height))
    if (recipe == null) return@withContext ImageLoad.Ready(upright, full, null)
    val scale = full.width.toFloat() / upright.width
    val edited = try {
        PhotoEditor(upright).use { it.render(recipe) }
    } finally {
        upright.recycle()
    }
    ImageLoad.Ready(edited, IntSize((edited.width * scale).toInt(), (edited.height * scale).toInt()), recipe)
}

/** [region] of the edited picture ([full] is its size), or all of it, as [copyImage] does for an unedited one. */
private suspend fun copyEdited(source: VaultSource, item: Item, recipe: EditRecipe, full: IntSize, region: IntRect?): Bitmap = withContext(Dispatchers.IO) {
    val bytes = readImage(source, item)
    val size = imageBounds(bytes)
    val edited = openEditor(bytes, copySampleSize(size.width, size.height)).use { it.render(recipe) }
    if (region == null) return@withContext edited
    val k = edited.width.toFloat() / full.width
    val l = (region.left * k).toInt().coerceIn(0, edited.width - 1)
    val t = (region.top * k).toInt().coerceIn(0, edited.height - 1)
    val cut = Bitmap.createBitmap(
        edited, l, t, (region.width * k).toInt().coerceIn(1, edited.width - l), (region.height * k).toInt().coerceIn(1, edited.height - t),
    )
    if (cut !== edited) edited.recycle()
    cut
}

/** Reads the whole (bounded) image file into memory. */
internal suspend fun readImage(source: VaultSource, item: Item): ByteArray {
    val total = if (item.size > 0) item.size else source.size(item.path)
    if (total > MAX_IMAGE_BYTES) throw IOException("Too large to preview (${formatSize(total)})")
    val bytes = ByteArray(total.toInt())
    source.open(item.path).use { input ->
        var n = 0
        while (n < bytes.size) {
            val r = input.read(bytes, n, bytes.size - n)
            if (r < 0) break
            n += r
        }
        if (n < bytes.size) throw IOException("The file ended early")
    }
    return bytes
}

/** Clockwise turn (0, 90, 180, 270) the EXIF orientation asks for; mirrored orientations are not handled. */
internal fun exifDegrees(bytes: ByteArray): Int = runCatching {
    when (android.media.ExifInterface(ByteArrayInputStream(bytes))
        .getAttributeInt(android.media.ExifInterface.TAG_ORIENTATION, android.media.ExifInterface.ORIENTATION_NORMAL)) {
        android.media.ExifInterface.ORIENTATION_ROTATE_90 -> 90
        android.media.ExifInterface.ORIENTATION_ROTATE_180 -> 180
        android.media.ExifInterface.ORIENTATION_ROTATE_270 -> 270
        else -> 0
    }
}.getOrDefault(0)

/**
 * Decodes [region] of the upright picture ([upright] is its full size), or all of it, from the
 * file again at full resolution (halved while over [MAX_COPY_PIXELS]), upright. In memory only.
 */
private suspend fun copyImage(source: VaultSource, item: Item, upright: IntSize, region: IntRect?): Bitmap = withContext(Dispatchers.IO) {
    val bytes = readImage(source, item)
    val degrees = exifDegrees(bytes)
    val want = region ?: IntRect(0, 0, upright.width, upright.height)
    val sample = copySampleSize(want.width, want.height)
    val opts = BitmapFactory.Options().apply { inSampleSize = sample }
    val decoder = try {
        @Suppress("DEPRECATION")
        BitmapRegionDecoder.newInstance(bytes, 0, bytes.size, false)
    } catch (e: IOException) {
        null // A format the region decoder does not read (GIF, BMP): decode it whole and crop.
    }
    val raw = if (decoder != null) {
        try {
            val r = uprightToRaw(want, IntSize(decoder.width, decoder.height), degrees)
            decoder.decodeRegion(AndroidRect(r.left, r.top, r.right, r.bottom), opts)
        } finally {
            decoder.recycle()
        }
    } else {
        val whole = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts) ?: throw IOException("Not an image this device can display")
        val r = uprightToRaw(want, IntSize(whole.width * sample, whole.height * sample), degrees)
        val l = (r.left / sample).coerceIn(0, whole.width - 1)
        val t = (r.top / sample).coerceIn(0, whole.height - 1)
        val cropped = Bitmap.createBitmap(whole, l, t, (r.width / sample).coerceIn(1, whole.width - l), (r.height / sample).coerceIn(1, whole.height - t))
        if (cropped !== whole) whole.recycle()
        cropped
    } ?: throw IOException("Could not decode the image")
    if (degrees == 0) raw else {
        val rotated = Bitmap.createBitmap(raw, 0, 0, raw.width, raw.height, Matrix().apply { postRotate(degrees.toFloat()) }, true)
        if (rotated !== raw) raw.recycle()
        rotated
    }
}

/**
 * The video's current frame from the player's TextureView, at the video's own size, as it is
 * shown: turned clockwise by [rotation] and cut to [kept] (see [keptRect]), then to [region] of that.
 */
private suspend fun copyFrame(texture: TextureView, video: IntSize, rotation: Int, kept: IntRect, region: IntRect?): Bitmap {
    val frame = withContext(Dispatchers.Main) { texture.getBitmap(video.width, video.height) } ?: throw IOException("No frame to copy")
    val degrees = rotation.mod(360)
    val want = if (region == null) kept else {
        val l = (kept.left + region.left).coerceIn(kept.left, kept.right - 1)
        val t = (kept.top + region.top).coerceIn(kept.top, kept.bottom - 1)
        IntRect(l, t, (kept.left + region.right).coerceIn(l + 1, kept.right), (kept.top + region.bottom).coerceIn(t + 1, kept.bottom))
    }
    return withContext(Dispatchers.Default) {
        val r = uprightToRaw(want, video, degrees)
        val l = r.left.coerceIn(0, frame.width - 1)
        val t = r.top.coerceIn(0, frame.height - 1)
        val turn = if (degrees == 0) null else Matrix().apply { postRotate(degrees.toFloat()) }
        val out = Bitmap.createBitmap(frame, l, t, r.width.coerceIn(1, frame.width - l), r.height.coerceIn(1, frame.height - t), turn, true)
        if (out !== frame) frame.recycle()
        out
    }
}

@Composable
private fun VideoPage(
    session: Session, sourceId: String, source: VaultSource, item: Item,
    onSize: (IntSize) -> Unit, onControls: (Boolean) -> Unit, onCopyTarget: (CopyTarget?) -> Unit,
) {
    val context = LocalContext.current
    var error by remember(item.path) { mutableStateOf<String?>(null) }
    var playing by remember(item.path) { mutableStateOf(false) }
    var videoSize by remember(item.path) { mutableStateOf<IntSize?>(null) }
    var frameShown by remember(item.path) { mutableStateOf(false) }
    var texture by remember(item.path) { mutableStateOf<TextureView?>(null) }

    val player = remember(item.path) {
        // No CacheDataSource anywhere: decrypted bytes only ever live in player memory.
        val (factory: DataSource.Factory, uri) = if (source is RemoteSource) {
            OkHttpDataSource.Factory(source.httpClient) to Uri.parse(source.fileUrl(item.path))
        } else {
            DataSource.Factory { VaultDataSource(source) } to Uri.parse("vault://local").buildUpon().path(item.path).build()
        }
        ExoPlayer.Builder(context)
            .setMediaSourceFactory(ProgressiveMediaSource.Factory(factory))
            .build()
            .apply {
                setMediaItem(MediaItem.fromUri(uri))
                playWhenReady = true
                prepare()
            }
    }
    DisposableEffect(player) {
        val l = object : Player.Listener {
            override fun onIsPlayingChanged(isPlaying: Boolean) { playing = isPlaying }
            override fun onVideoSizeChanged(size: VideoSize) {
                if (size.width > 0 && size.height > 0) {
                    IntSize(size.width, size.height).let { onSize(it); videoSize = it }
                }
            }
            override fun onRenderedFirstFrame() { frameShown = true }
            override fun onPlayerError(e: PlaybackException) {
                val http = e.cause as? HttpDataSource.InvalidResponseCodeException
                if (http?.responseCode == 401) {
                    session.reportLocked(sourceId)
                    error = "The vault is locked."
                } else {
                    error = "Could not play this video (${e.errorCodeName})."
                }
            }
        }
        player.addListener(l)
        onDispose {
            player.removeListener(l)
            player.release()
        }
    }
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(player, lifecycleOwner) {
        val obs = LifecycleEventObserver { _, event -> pauseOnStop(player, event) }
        lifecycleOwner.lifecycle.addObserver(obs)
        onDispose { lifecycleOwner.lifecycle.removeObserver(obs) }
    }
    // Watching a long video is activity: keep the idle auto-lock from firing mid-playback.
    LaunchedEffect(playing) {
        while (playing) {
            session.touch()
            delay(KEEP_ALIVE_MS)
        }
    }

    var zoom by remember(item.path) { mutableStateOf(Zoom()) }
    var controlsShown by remember(item.path) { mutableStateOf(false) }
    DisposableEffect(item.path) { onDispose { onControls(false) } }

    // The rotation, crop and crop keyframes saved beside the video (by the Mac app): it plays
    // that way, and the file is not changed. The picture stays hidden until they are known.
    var edit by remember(item.path) { mutableStateOf<EditRecipe?>(null) }
    var editKnown by remember(item.path) { mutableStateOf(false) }
    var playerView by remember(item.path) { mutableStateOf<PlayerView?>(null) }
    LaunchedEffect(item.path) {
        edit = try {
            source.loadRecipe(item.path)?.takeIf { it.turnsOrCrops }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            null // A video whose edits can't be read still plays, as it is.
        }
        editKnown = true
    }
    val tv = texture
    val vs = videoSize
    val pv = playerView
    val shape = edit
    /**
     * The crop at the playhead: eased from the keyframe before it, also right after a seek or
     * while scrubbing. Zooming in by hand takes over from a keyframed crop: all of the picture,
     * to look around in, until it is back at fit.
     */
    fun cropNow(): CropBox? = edit?.let { if (zoom.isZoomed && !it.cropKeys.isNullOrEmpty()) null else it.cropAt(player.currentPosition / 1000.0) }
    /** The part of the video shown now, in pixels of the turned video. */
    fun keptNow(): IntRect? = videoSize?.let { keptRect(it, edit?.rotation ?: 0, cropNow()) }
    /** What a zoom works on: all of a video with a keyframed crop, since zooming turns that off. */
    fun zoomedSize(): IntSize? = videoSize?.let {
        keptRect(it, edit?.rotation ?: 0, if (edit?.cropKeys.isNullOrEmpty()) cropNow() else null).size
    }
    if (shape != null && pv != null && tv != null && vs != null) {
        LaunchedEffect(shape, pv, tv, vs) {
            // The video's view takes the whole page, and is placed inside it here.
            pv.resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FILL
            val frame = pv.findViewById<View>(androidx.media3.ui.R.id.exo_content_frame) ?: return@LaunchedEffect
            var placed: VideoPlacement? = null
            // Every screen frame: a keyframed crop moves with the playhead, and the page can change size.
            while (true) {
                val p = placeVideo(IntSize(frame.width, frame.height), vs, shape.rotation, cropNow())
                if (p != null && p != placed) {
                    placed = p
                    tv.pivotX = tv.width / 2f
                    tv.pivotY = tv.height / 2f
                    tv.scaleX = p.scaleX
                    tv.scaleY = p.scaleY
                    tv.rotation = p.rotation
                    tv.translationX = p.translationX
                    tv.translationY = p.translationY
                    frame.clipBounds = AndroidRect(p.clip.left, p.clip.top, p.clip.right, p.clip.bottom)
                }
                withFrameNanos { }
            }
        }
    }

    // Copy grabs the frame on screen once there is one: the TextureView holds it at the video's size.
    val copyable = tv != null && vs != null && frameShown && error == null && editKnown
    DisposableEffect(copyable, tv, vs, shape) {
        if (copyable) {
            onCopyTarget(CopyTarget(
                { keptNow()?.size ?: vs!! }, zoom = { zoom }, pause = { player.pause() },
                capture = { region -> copyFrame(tv!!, vs!!, shape?.rotation ?: 0, keptRect(vs, shape?.rotation ?: 0, cropNow()), region) },
            ))
        }
        onDispose { if (copyable) onCopyTarget(null) }
    }

    Box(
        Modifier.fillMaxSize().testTag("viewer-video")
            .semantics { stateDescription = zoom.description }
            // Before the player sees the touches (Initial pass): pinches, drags of a zoomed picture
            // and double-taps are taken here; everything else, single taps included, goes on to the
            // player and its controls.
            .pointerInput(item.path) {
                var lastTap = 0L
                var lastTapAt = Offset.Zero
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                    // Leave the seek bar alone: a drag there scrubs, it does not pan.
                    val onPlayerControls = controlsShown && down.position.y > size.height - PLAYER_CONTROLS_BAND.toPx()
                    var travel = 0f
                    var taken = false
                    var upTime = down.uptimeMillis
                    do {
                        val ev = awaitPointerEvent(PointerEventPass.Initial)
                        upTime = ev.changes.first().uptimeMillis
                        val pan = ev.calculatePan()
                        travel += pan.getDistance()
                        if (!onPlayerControls && (ev.changes.size > 1 || (zoom.isZoomed && travel > viewConfiguration.touchSlop))) {
                            taken = true
                            zoom = zoom.transformed(ev.calculateZoom(), pan, size)
                            ev.changes.forEach { if (it.positionChanged()) it.consume() }
                        }
                    } while (ev.changes.any { it.pressed })
                    if (!taken && !onPlayerControls && travel <= viewConfiguration.touchSlop) {
                        val near = (down.position - lastTapAt).getDistance() < viewConfiguration.touchSlop * 4
                        if (upTime - lastTap < DOUBLE_TAP_MS && near) {
                            zoom = zoom.toggled(down.position - Offset(size.width / 2f, size.height / 2f), size, zoomedSize())
                            lastTap = 0L
                        } else {
                            lastTap = upTime
                            lastTapAt = down.position
                        }
                    }
                }
            },
    ) {
        AndroidView(
            factory = { ctx ->
                (LayoutInflater.from(ctx).inflate(R.layout.vault_player, null) as PlayerView).also {
                    it.player = player
                    texture = it.videoSurfaceView as? TextureView
                    playerView = it
                    // Scrubbing shows the frame under the finger as it moves (the player's own bar
                    // only seeks on release), so a keyframed crop is the one for that moment.
                    (it.findViewById<View>(androidx.media3.ui.R.id.exo_progress) as? TimeBar)?.addListener(object : TimeBar.OnScrubListener {
                        override fun onScrubStart(timeBar: TimeBar, position: Long) = player.seekTo(position)
                        override fun onScrubMove(timeBar: TimeBar, position: Long) = player.seekTo(position)
                        override fun onScrubStop(timeBar: TimeBar, position: Long, canceled: Boolean) = Unit
                    })
                    it.setControllerVisibilityListener(PlayerView.ControllerVisibilityListener { visibility ->
                        controlsShown = visibility == View.VISIBLE
                        onControls(controlsShown)
                    })
                }
            },
            // Only the picture is zoomed: the player's controls sit beside this frame, not inside it.
            update = { pv ->
                pv.findViewById<View>(androidx.media3.ui.R.id.exo_content_frame)?.apply {
                    alpha = if (editKnown) 1f else 0f
                    scaleX = zoom.scale
                    scaleY = zoom.scale
                    translationX = zoom.offset.x
                    translationY = zoom.offset.y
                }
            },
            modifier = Modifier.fillMaxSize(),
        )
        error?.let {
            Text(
                it, color = Palette.Text, style = MaterialTheme.typography.bodyMedium,
                modifier = Modifier.align(Alignment.Center).padding(24.dp).clip(RoundedCornerShape(16.dp)).background(Palette.Surface).padding(16.dp).testTag("viewer-error"),
            )
        }
    }
}
