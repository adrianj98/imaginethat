package ai.alertd.imagethat.ui

import ai.alertd.imagethat.data.EditRecipe
import ai.alertd.imagethat.data.Item
import ai.alertd.imagethat.data.SourceError
import ai.alertd.imagethat.data.VaultSource
import ai.alertd.imagethat.data.loadRecipe
import ai.alertd.imagethat.data.replacePhoto
import ai.alertd.imagethat.data.saveEditedCopy
import ai.alertd.imagethat.data.saveRecipe
import ai.alertd.imagethat.media.PhotoEditor
import ai.alertd.imagethat.ui.components.AppIcons
import ai.alertd.imagethat.ui.components.DialogButton
import ai.alertd.imagethat.ui.components.RoundIconButton
import ai.alertd.imagethat.ui.theme.Palette
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ColorSpace
import android.graphics.Matrix
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.PopupProperties
import androidx.compose.ui.window.SecureFlagPolicy
import coil3.SingletonImageLoader
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.IOException
import kotlin.math.roundToInt

/** Formats that can be opened for editing: not GIF, which would lose its animation. */
internal fun canEdit(item: Item): Boolean =
    item.name.substringAfterLast('.', "").lowercase() in setOf("jpg", "jpeg", "png", "webp", "heic", "heif", "bmp")

/** The format an edited photo is written in: PNG stays PNG, everything else becomes JPEG. */
internal fun exportFormat(name: String): String = if (name.substringAfterLast('.', "").lowercase() == "png") "png" else "jpeg"

/** Only a file that keeps its format can be replaced under its own name. */
internal fun canReplace(name: String): Boolean = name.substringAfterLast('.', "").lowercase() in setOf("jpg", "jpeg", "png")

/** Decodes a whole image upright and in sRGB, halved [sample] times over. */
internal fun decodeUpright(bytes: ByteArray, sample: Int): Bitmap {
    val opts = BitmapFactory.Options().apply {
        inSampleSize = sample
        inPreferredColorSpace = ColorSpace.get(ColorSpace.Named.SRGB)
    }
    val raw = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts) ?: throw IOException("Not an image this device can display")
    val degrees = exifDegrees(bytes)
    if (degrees == 0) return raw
    val turned = Bitmap.createBitmap(raw, 0, 0, raw.width, raw.height, Matrix().apply { postRotate(degrees.toFloat()) }, true)
    if (turned !== raw) raw.recycle()
    return turned
}

internal fun imageBounds(bytes: ByteArray): IntSize {
    val o = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, o)
    if (o.outWidth <= 0) throw IOException("Not an image this device can display")
    return IntSize(o.outWidth, o.outHeight)
}

/** An editor on the photo, downsampled by [sample]. */
internal fun openEditor(bytes: ByteArray, sample: Int): PhotoEditor {
    val bitmap = decodeUpright(bytes, sample)
    return try {
        PhotoEditor(bitmap)
    } finally {
        bitmap.recycle()
    }
}

private class Control(val label: String, val min: Float, val max: Float, val neutral: Float, val get: (EditRecipe) -> Float, val set: (EditRecipe, Float) -> EditRecipe)

private val CONTROLS = listOf(
    Control("Exposure", -2f, 2f, 0f, { it.exposure }, { r, v -> r.copy(exposure = v) }),
    Control("Brightness", -1f, 1f, 0f, { it.brightness }, { r, v -> r.copy(brightness = v) }),
    Control("Contrast", 0f, 2f, 1f, { it.contrast }, { r, v -> r.copy(contrast = v) }),
    Control("Highlights", -1f, 1f, 0f, { it.highlights }, { r, v -> r.copy(highlights = v) }),
    Control("Shadows", -1f, 1f, 0f, { it.shadows }, { r, v -> r.copy(shadows = v) }),
    Control("Saturation", 0f, 2f, 1f, { it.saturation }, { r, v -> r.copy(saturation = v) }),
    Control("Vibrance", -1f, 1f, 0f, { it.vibrance }, { r, v -> r.copy(vibrance = v) }),
    Control("Warmth", -1f, 1f, 0f, { it.warmth }, { r, v -> r.copy(warmth = v) }),
    Control("Tint", -1f, 1f, 0f, { it.tint }, { r, v -> r.copy(tint = v) }),
    Control("Sharpness", 0f, 1f, 0f, { it.sharpness }, { r, v -> r.copy(sharpness = v) }),
    Control("Vignette", 0f, 1f, 0f, { it.vignette }, { r, v -> r.copy(vignette = v) }),
)

private val LOOKS = listOf(null to "None") + listOf("Mono", "Noir", "Sepia", "Warm", "Cool", "Fade").map { "builtin:${it.lowercase()}" to it }

private enum class EditTab(val label: String) { ADJUST("Adjust"), LOOKS("Looks"), CROP("Crop") }

/**
 * Edits one photo. Save keeps the original and stores the edits beside it; Save a copy and
 * Replace write the edited pixels. [onDone] gets true when anything in the vault changed.
 */
@Composable
fun EditScreen(session: Session, sourceId: String, source: VaultSource, item: Item, onDone: (changed: Boolean) -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var editor by remember { mutableStateOf<PhotoEditor?>(null) }
    var saved by remember { mutableStateOf(EditRecipe()) }
    var recipe by remember { mutableStateOf(EditRecipe()) }
    var preview by remember { mutableStateOf<Bitmap?>(null) }
    var tab by remember { mutableStateOf(EditTab.ADJUST) }
    var failure by remember { mutableStateOf<String?>(null) }
    var note by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var menu by remember { mutableStateOf(false) }
    var confirmReplace by remember { mutableStateOf(false) }
    var confirmDiscard by remember { mutableStateOf(false) }

    fun describe(e: Throwable): String = when (e) {
        is SourceError.Locked -> {
            session.reportLocked(sourceId)
            "The vault is locked."
        }
        is OutOfMemoryError -> "This photo is too large to edit on this phone"
        else -> e.message ?: "Something went wrong"
    }

    LaunchedEffect(Unit) {
        try {
            // The saved edits first: starting without them would overwrite them on Save.
            saved = source.loadRecipe(item.path) ?: EditRecipe()
            recipe = saved
            editor = withContext(Dispatchers.IO) {
                val bytes = readImage(source, item)
                val size = imageBounds(bytes)
                openEditor(bytes, decodeSampleSize(size.width, size.height))
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            failure = describe(e)
        } catch (e: OutOfMemoryError) {
            failure = describe(e)
        }
        val ed = editor ?: return@LaunchedEffect
        // Only the newest settings matter: those passed while a render runs are skipped.
        snapshotFlow { recipe to (tab == EditTab.CROP) }.conflate().collect { (r, wholeFrame) ->
            try {
                preview = withContext(Dispatchers.Default) { ed.render(r, wholeFrame) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                note = describe(e)
            } catch (e: OutOfMemoryError) {
                note = describe(e)
            }
        }
    }
    DisposableEffect(Unit) { onDispose { editor?.close() } }

    fun run(block: suspend () -> Unit) {
        if (busy) return
        busy = true
        note = null
        scope.launch {
            try {
                block()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                note = describe(e)
            } catch (e: OutOfMemoryError) {
                note = describe(e)
            } finally {
                busy = false
            }
        }
    }

    /** The edited photo at its full size, encoded. */
    suspend fun export(format: String): ByteArray = withContext(Dispatchers.IO) {
        val bytes = readImage(source, item)
        val size = imageBounds(bytes)
        // Never quietly save fewer pixels than the original has.
        if (copySampleSize(size.width, size.height) > 1) throw IOException("This photo is too large to export on this phone. Save keeps your edits with the original.")
        openEditor(bytes, 1).use { it.export(recipe, format, bytes) }
    }

    fun close() {
        if (busy) return
        if (recipe != saved) confirmDiscard = true else onDone(false)
    }
    BackHandler { close() }

    Column(Modifier.fillMaxSize().background(Color.Black).testTag("edit-screen")) {
        Row(
            Modifier.fillMaxWidth().statusBarsPadding().padding(horizontal = 16.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            RoundIconButton(AppIcons.Close, "Cancel", { close() }, Modifier.testTag("edit-cancel"))
            Text("Edit", Modifier.weight(1f).padding(start = 8.dp), color = Palette.Text, style = MaterialTheme.typography.titleMedium)
            val ready = editor != null && !busy
            DialogButton("Reset", { recipe = EditRecipe(); note = null }, Modifier.testTag("edit-reset"), enabled = ready && !recipe.isIdentity, emphasized = false)
            DialogButton(
                "Save", { run { source.saveRecipe(item.path, recipe); onDone(true) } },
                Modifier.testTag("edit-save"), enabled = ready && recipe != saved,
            )
            Box {
                RoundIconButton(AppIcons.More, "More ways to save", { if (ready) menu = true }, Modifier.testTag("edit-more"))
                DropdownMenu(
                    expanded = menu, onDismissRequest = { menu = false }, containerColor = Palette.Surface,
                    properties = PopupProperties(focusable = true, securePolicy = SecureFlagPolicy.SecureOn),
                ) {
                    DropdownMenuItem(
                        text = { Text("Save a copy") }, modifier = Modifier.testTag("edit-save-copy"),
                        onClick = {
                            menu = false
                            run {
                                val format = exportFormat(item.name)
                                source.saveEditedCopy(item.path, if (format == "png") "png" else "jpg", export(format))
                                onDone(true)
                            }
                        },
                    )
                    if (canReplace(item.name)) {
                        DropdownMenuItem(
                            text = { Text("Replace original") }, modifier = Modifier.testTag("edit-replace"),
                            enabled = !recipe.isIdentity, onClick = { menu = false; confirmReplace = true },
                        )
                    }
                }
            }
        }

        var frame by remember { mutableStateOf(IntSize.Zero) }
        Box(Modifier.weight(1f).fillMaxWidth().onSizeChanged { frame = it }, contentAlignment = Alignment.Center) {
            val shown = preview
            if (shown != null) {
                Image(shown.asImageBitmap(), item.name, Modifier.fillMaxSize().testTag("edit-preview"), contentScale = ContentScale.Fit)
                if (tab == EditTab.CROP && !busy) CropOverlay(recipe, IntSize(shown.width, shown.height), frame) { recipe = recipe.copy(crop = it) }
            }
            if (busy || (shown == null && failure == null)) CircularProgressIndicator(color = Palette.Accent)
            failure?.let { Text(it, Modifier.padding(32.dp).testTag("edit-error"), color = Palette.TextSecondary) }
        }

        Column(Modifier.fillMaxWidth().background(Palette.Background).navigationBarsPadding().padding(horizontal = 16.dp, vertical = 8.dp)) {
            note?.let { Text(it, Modifier.padding(8.dp).testTag("edit-note"), color = Palette.Accent, style = MaterialTheme.typography.bodySmall) }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                EditTab.entries.forEach { t ->
                    DialogButton(t.label, { tab = t }, Modifier.testTag("edit-tab-${t.label}"), emphasized = t == tab)
                }
            }
            val ready = editor != null && !busy
            Column(Modifier.fillMaxWidth().height(220.dp).verticalScroll(rememberScrollState())) {
                when (tab) {
                    EditTab.ADJUST -> {
                        DialogButton(
                            "Auto", {
                                val ed = editor ?: return@DialogButton
                                run {
                                    val auto = withContext(Dispatchers.Default) { ed.auto(recipe) }
                                    if (auto != null) recipe = auto else note = "This photo already looks balanced."
                                }
                            },
                            Modifier.testTag("edit-auto"), enabled = ready,
                        )
                        CONTROLS.forEach { c ->
                            EditSlider(c.label, c.get(recipe), c.min, c.max, c.neutral, ready) { recipe = c.set(recipe, it) }
                        }
                    }
                    EditTab.LOOKS -> {
                        Row(Modifier.horizontalScroll(rememberScrollState())) {
                            LOOKS.forEach { (id, name) ->
                                DialogButton(name, { recipe = recipe.copy(look = id, lookAmount = 1f) }, Modifier.testTag("edit-look-$name"), enabled = ready, emphasized = recipe.look == id)
                            }
                        }
                        val look = recipe.look
                        if (look != null && LOOKS.none { it.first == look }) {
                            Text(
                                "This photo uses the look “${look.removePrefix("file:")}”, which isn't on this phone. It's kept, but not shown here.",
                                color = Palette.TextSecondary, style = MaterialTheme.typography.bodySmall,
                            )
                        } else if (look != null) {
                            EditSlider("Amount", recipe.lookAmount, 0f, 1f, 1f, ready) { recipe = recipe.copy(lookAmount = it) }
                        }
                    }
                    EditTab.CROP -> {
                        Text("Drag on the photo to choose the part to keep.", color = Palette.TextSecondary, style = MaterialTheme.typography.bodySmall)
                        Row {
                            DialogButton("Rotate", { recipe = recipe.turned() }, Modifier.testTag("edit-rotate"), enabled = ready)
                            DialogButton("Clear crop", { recipe = recipe.copy(crop = null) }, Modifier.testTag("edit-crop-clear"), enabled = ready && recipe.crop != null)
                        }
                    }
                }
            }
        }
    }

    if (confirmReplace) {
        SecureAlertDialog(
            onDismissRequest = { confirmReplace = false }, title = "Replace the original?",
            confirmButton = {
                DialogButton("Replace", {
                    confirmReplace = false
                    run {
                        source.replacePhoto(item.path, export(exportFormat(item.name)))
                        // Thumbnails of the old file.
                        SingletonImageLoader.get(context).memoryCache?.clear()
                        onDone(true)
                    }
                }, Modifier.testTag("edit-replace-confirm"), destructive = true)
            },
            dismissButton = { DialogButton("Cancel", { confirmReplace = false }, emphasized = false) },
        ) { Text("The edits are written into the photo and can't be undone.") }
    }
    if (confirmDiscard) {
        SecureAlertDialog(
            onDismissRequest = { confirmDiscard = false }, title = "Discard your changes?",
            confirmButton = { DialogButton("Discard", { confirmDiscard = false; onDone(false) }, Modifier.testTag("edit-discard"), destructive = true) },
            dismissButton = { DialogButton("Keep editing", { confirmDiscard = false }, emphasized = false) },
        ) { Text("The changes you made to this photo haven't been saved.") }
    }
}

@Composable
private fun EditSlider(label: String, value: Float, min: Float, max: Float, neutral: Float, enabled: Boolean, onChange: (Float) -> Unit) {
    Row(Modifier.fillMaxWidth().height(44.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.width(92.dp), color = Palette.TextSecondary, style = MaterialTheme.typography.bodySmall)
        Slider(
            value.coerceIn(min, max),
            // Whole points, and an easy way back to no change.
            { v -> onChange(if (kotlin.math.abs(v - neutral) < (max - min) * 0.015f) neutral else (v * 100).roundToInt() / 100f) },
            Modifier.weight(1f).testTag("edit-slider-$label").semantics { contentDescription = label },
            enabled = enabled, valueRange = min..max,
            colors = SliderDefaults.colors(thumbColor = Palette.Accent, activeTrackColor = Palette.Accent, inactiveTrackColor = Palette.Raised),
        )
        Text("${((value - if (neutral == 1f && max == 2f) 1f else 0f) * 100).roundToInt()}", Modifier.width(44.dp).padding(start = 8.dp), color = Palette.Text, style = MaterialTheme.typography.bodySmall)
    }
}

/** The crop drawn over the whole rotated photo, [picture] in size, fitted into [frame]. */
@Composable
private fun CropOverlay(recipe: EditRecipe, picture: IntSize, frame: IntSize, onCrop: (List<List<Float>>?) -> Unit) {
    if (frame.width == 0 || frame.height == 0) return
    val fit = minOf(frame.width.toFloat() / picture.width, frame.height.toFloat() / picture.height)
    val w = picture.width * fit
    val h = picture.height * fit
    val left = (frame.width - w) / 2
    val top = (frame.height - h) / 2
    val shown = recipe.crop?.let { (at, size) ->
        Rect(left + at[0] * w, top + at[1] * h, left + (at[0] + size[0]) * w, top + (at[1] + size[1]) * h)
    }
    SelectionOverlay(
        shown,
        { r ->
            onCrop(
                r?.let { cropFractions(it, Rect(left, top, left + w, top + h)) },
            )
        },
        Modifier.fillMaxSize().testTag("edit-crop-area"),
    )
}

/** [selection] as recipe fractions of the [photo] on screen; null when it keeps next to nothing. */
internal fun cropFractions(selection: Rect, photo: Rect): List<List<Float>>? {
    val x0 = ((selection.left - photo.left) / photo.width).coerceIn(0f, 1f)
    val x1 = ((selection.right - photo.left) / photo.width).coerceIn(0f, 1f)
    val y0 = ((selection.top - photo.top) / photo.height).coerceIn(0f, 1f)
    val y1 = ((selection.bottom - photo.top) / photo.height).coerceIn(0f, 1f)
    return if (x1 - x0 < 0.02f || y1 - y0 < 0.02f) null else listOf(listOf(x0, y0), listOf(x1 - x0, y1 - y0))
}
