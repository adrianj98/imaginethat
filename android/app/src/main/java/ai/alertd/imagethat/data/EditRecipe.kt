package ai.alertd.imagethat.data

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import java.io.ByteArrayInputStream
import java.io.IOException

/**
 * The edits made to one photo, in the format every app shares (docs/superpowers/specs,
 * image-editing-design): JSON in a hidden file beside the photo, which itself stays untouched.
 */
@Serializable
data class EditRecipe(
    val version: Int = 1,
    val exposure: Float = 0f,
    val brightness: Float = 0f,
    val contrast: Float = 1f,
    val saturation: Float = 1f,
    val vibrance: Float = 0f,
    val warmth: Float = 0f,
    val tint: Float = 0f,
    val highlights: Float = 0f,
    val shadows: Float = 0f,
    val sharpness: Float = 0f,
    val vignette: Float = 0f,
    val look: String? = null,
    val lookAmount: Float = 1f,
    val rotation: Int = 0,
    /** [[x, y], [width, height]], fractions of the rotated photo from its top left. */
    val crop: List<List<Float>>? = null,
    /** A video's crop over time, in time order; null = [crop] throughout. The crop pans and zooms between them. */
    val cropKeys: List<CropKey>? = null,
    /** Seconds where a video starts and stops playing. Kept for the apps that trim; not applied here. */
    val trimStart: Double? = null,
    val trimEnd: Double? = null,
) {
    /** True when the recipe leaves the photo as it is. */
    val isIdentity: Boolean
        get() = copy(version = 1, lookAmount = if (look == null) 1f else lookAmount) == EditRecipe()

    /** True when a video is turned or cropped as it plays. */
    val turnsOrCrops: Boolean get() = rotation.mod(360) != 0 || crop != null || !cropKeys.isNullOrEmpty()

    /**
     * The crop [seconds] into a video: eased from the last keyframe at or before that moment
     * towards the next one, wherever the playhead came from. The same curve as the Mac app's.
     */
    fun cropAt(seconds: Double): CropBox? {
        val keys = cropKeys
        if (keys.isNullOrEmpty()) return crop?.let(CropBox::of)
        if (seconds <= keys.first().time) return CropBox.of(keys.first().crop)
        if (seconds >= keys.last().time) return CropBox.of(keys.last().crop)
        val i = keys.indexOfLast { it.time <= seconds }
        val from = CropBox.of(keys[i].crop)
        val to = CropBox.of(keys[i + 1].crop)
        if (from == null || to == null) return from ?: to
        val u = ((seconds - keys[i].time) / maxOf(keys[i + 1].time - keys[i].time, 0.001)).toFloat()
        val e = u * u * (3f - 2f * u)
        fun mix(a: Float, b: Float) = a + (b - a) * e
        return CropBox(mix(from.x, to.x), mix(from.y, to.y), mix(from.width, to.width), mix(from.height, to.height))
    }

    fun encoded(): String = JSON.encodeToString(serializer(), this)

    /** A quarter turn clockwise, taking the crop along. */
    fun turned(): EditRecipe = copy(
        rotation = (rotation + 90).mod(360),
        crop = crop?.let { (at, size) -> listOf(listOf(1f - at[1] - size[1], at[0]), listOf(size[1], size[0])) },
    )

    /** A one-tap colour correction, applied to a recipe. */
    @Serializable
    class Preset(val name: String, val recipe: EditRecipe)

    companion object {
        /** Reads the list Mobile.editPresets returns. */
        fun presets(presetsJson: String): List<Preset> = JSON.decodeFromString(presetsJson)

        private val JSON = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

        /** Null for a file that is not a recipe. */
        fun decode(text: String): EditRecipe? = try {
            JSON.decodeFromString(serializer(), text).let { r ->
                fun shaped(c: List<List<Float>>) = c.size == 2 && c.all { it.size == 2 }
                val ok = (r.crop == null || shaped(r.crop)) && r.cropKeys.orEmpty().all { shaped(it.crop) }
                if (ok && r.rotation % 90 == 0) r.copy(cropKeys = r.cropKeys?.sortedBy { it.time }?.takeIf { it.isNotEmpty() }) else null
            }
        } catch (e: SerializationException) {
            null
        }
    }
}

/** A video's crop at one moment. */
@Serializable
data class CropKey(
    /** Seconds into the video. */
    val time: Double,
    /** As [EditRecipe.crop]. */
    val crop: List<List<Float>>,
)

/** A crop as fractions of the rotated picture, from its top left. */
data class CropBox(val x: Float, val y: Float, val width: Float, val height: Float) {
    companion object {
        /** Null for a crop that keeps nothing. */
        fun of(crop: List<List<Float>>): CropBox? =
            CropBox(crop[0][0], crop[0][1], crop[1][0], crop[1][1]).takeIf { it.width > 0f && it.height > 0f }
    }
}

internal fun sidecarPath(path: String): String {
    val (dir, name) = parentOf(path)
    return childPath(dir, ".$name.edit.json")
}

/** The photo's saved edits; null when it has none. Fails when they could not be read. */
suspend fun VaultSource.loadRecipe(path: String): EditRecipe? {
    val bytes = try {
        withContext(Dispatchers.IO) { open(sidecarPath(path)).use { it.readBytes() } }
    } catch (e: SourceError.NotFound) {
        return null
    } catch (e: IOException) {
        throw SourceError.Other(e.message ?: "read failed", e)
    }
    return EditRecipe.decode(bytes.decodeToString())
}

/** Saves the photo's edits beside it; null, or a recipe that changes nothing, removes them. */
suspend fun VaultSource.saveRecipe(path: String, recipe: EditRecipe?) {
    val sidecar = sidecarPath(path)
    // Vaults never overwrite, so the older recipe goes first; once it has, the new one must follow.
    withContext(NonCancellable) {
        try {
            delete(sidecar)
        } catch (e: SourceError.NotFound) {
            // None yet.
        }
        if (recipe != null && !recipe.isIdentity) {
            val (dir, name) = parentOf(sidecar)
            put(dir, name, recipe.encoded().toByteArray())
        }
    }
}

/** Deletes the edits of a photo that was deleted; a failure leaves only a hidden file behind. */
suspend fun VaultSource.deleteSidecar(path: String) = ignoringFailure { delete(sidecarPath(path)) }

/** Takes a moved photo's edits along. */
suspend fun VaultSource.moveSidecar(from: String, to: String) = ignoringFailure { move(sidecarPath(from), sidecarPath(to)) }

private suspend fun ignoringFailure(block: suspend () -> Unit) = try {
    block()
} catch (e: CancellationException) {
    throw e
} catch (e: SourceError) {
    // Most photos have no edits.
}

private suspend fun VaultSource.put(dir: String, name: String, bytes: ByteArray) =
    upload(dir, name, ByteArrayInputStream(bytes), bytes.size.toLong())

/** Saves [bytes] beside [path] as "<name> edited[ n].<ext>", under the first free name; returns that name. */
suspend fun VaultSource.saveEditedCopy(path: String, ext: String, bytes: ByteArray): String {
    val (dir, name) = parentOf(path)
    val stem = name.substringBeforeLast('.')
    val taken = list(dir).mapTo(HashSet()) { it.name.lowercase() }
    val free = generateSequence(1) { it + 1 }
        .map { if (it == 1) "$stem edited.$ext" else "$stem edited $it.$ext" }
        .first { it.lowercase() !in taken }
    put(dir, free, bytes)
    return free
}

/**
 * Replaces the photo's file with [bytes] and drops its edits, which are in the pixels now. The
 * new file is stored whole before the original is touched, and the original is only deleted once
 * the new one has its name.
 */
suspend fun VaultSource.replacePhoto(path: String, bytes: ByteArray) {
    val (dir, name) = parentOf(path)
    val tag = System.currentTimeMillis()
    val fresh = ".$name.$tag.new"
    val old = childPath(dir, ".$name.$tag.old")
    put(dir, fresh, bytes)
    withContext(NonCancellable) {
        try {
            move(path, old)
        } catch (e: SourceError) {
            ignoringFailure { delete(childPath(dir, fresh)) }
            throw e
        }
        try {
            move(childPath(dir, fresh), path)
        } catch (e: SourceError) {
            move(old, path)
            ignoringFailure { delete(childPath(dir, fresh)) }
            throw e
        }
        // Edits left behind would be applied twice; with the original still there, undo instead.
        try {
            saveRecipe(path, null)
        } catch (e: SourceError) {
            move(path, childPath(dir, fresh))
            move(old, path)
            ignoringFailure { delete(childPath(dir, fresh)) }
            throw e
        }
        ignoringFailure { delete(old) }
    }
}
