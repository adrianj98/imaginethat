package ai.alertd.imagethat.data

import ai.alertd.imagethat.ui.cropFractions
import androidx.compose.ui.geometry.Rect
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.InputStream

class EditRecipeTest {
    /** Like a real vault: hidden files aren't listed, and nothing is ever overwritten. */
    private class Vault : VaultSource {
        val files = linkedMapOf<String, ByteArray>()
        var failMoveTo: String? = null
        var failDelete: String? = null
        override suspend fun list(path: String) = files.filterKeys { !it.substringAfterLast('/').startsWith('.') }
            .map { (p, b) -> Item(p, p.substringAfterLast('/'), false, b.size.toLong(), MediaKind.IMAGE) }
        override suspend fun open(path: String, range: LongRange?): InputStream = ByteArrayInputStream(files[path] ?: throw SourceError.NotFound)
        override suspend fun size(path: String) = files[path]?.size?.toLong() ?: throw SourceError.NotFound
        override suspend fun thumbnail(path: String, px: Int) = ByteArray(0)
        override suspend fun upload(dir: String, name: String, input: InputStream, length: Long) {
            val p = childPath(dir, name)
            if (p in files) throw SourceError.Exists
            files[p] = input.use { it.readBytes() }
            assertEquals(length, files[p]!!.size.toLong())
        }
        override suspend fun mkdir(path: String) = Unit
        override suspend fun move(from: String, to: String) {
            // The first move there fails; putting things back works.
            if (to == failMoveTo) { failMoveTo = null; throw SourceError.Other("no network") }
            if (to in files) throw SourceError.Exists
            files[to] = files.remove(from) ?: throw SourceError.NotFound
        }
        override suspend fun delete(path: String) {
            if (path == failDelete) throw SourceError.Other("no network")
            files.remove(path) ?: throw SourceError.NotFound
        }
    }

    private val photo = "/a/pic.jpg"
    private val sidecar = "/a/.pic.jpg.edit.json"
    private val old = byteArrayOf(1)
    private val new = byteArrayOf(2, 2)

    @Test fun readsARecipeTheMacWrote() {
        val r = EditRecipe.decode("""{"version":1,"exposure":0.5,"look":"file:x.cube","rotation":90,"crop":[[0.1,0.2],[0.5,0.6]],"later":1}""")!!
        assertEquals(EditRecipe(exposure = 0.5f, look = "file:x.cube", rotation = 90, crop = listOf(listOf(0.1f, 0.2f), listOf(0.5f, 0.6f))), r)
        assertEquals(r, EditRecipe.decode(r.encoded()))
        assertTrue("no nulls for Swift to trip on", "null" !in EditRecipe().encoded())
        for (bad in listOf("nope", """{"crop":[[1]]}""", """{"rotation":45}""", """{"exposure":"x"}""")) assertNull(bad, EditRecipe.decode(bad))
    }

    @Test fun aKeyframedCropEasesFromTheKeyframeBeforeThePlayhead() {
        // As the Mac writes it, here out of order.
        val r = EditRecipe.decode(
            """{"crop":[[0,0],[0.5,0.5]],"cropKeys":[{"time":4,"crop":[[0.5,0.5],[0.5,0.5]]},{"time":2,"crop":[[0,0],[0.5,0.5]]}],"trimStart":1.5,"version":1}""",
        )!!
        assertEquals(listOf(2.0, 4.0), r.cropKeys!!.map { it.time })
        assertEquals(1.5, r.trimStart!!, 0.0)
        assertTrue(r.turnsOrCrops)
        assertEquals(CropBox(0f, 0f, 0.5f, 0.5f), r.cropAt(0.0))
        assertEquals(CropBox(0f, 0f, 0.5f, 0.5f), r.cropAt(2.0))
        assertEquals(CropBox(0.25f, 0.25f, 0.5f, 0.5f), r.cropAt(3.0))
        // Eased: a quarter of the way in time is less than a quarter of the way there.
        assertEquals(0.078125f, r.cropAt(2.5)!!.x, 0.0001f)
        assertEquals(CropBox(0.5f, 0.5f, 0.5f, 0.5f), r.cropAt(9.0))
        // Saved again, the keyframes and trim are still there.
        assertEquals(r, EditRecipe.decode(r.encoded()))
    }

    @Test fun withoutKeyframesTheCropIsTheSameThroughout() {
        val r = EditRecipe.decode("""{"crop":[[0.1,0.2],[0.3,0.4]],"cropKeys":[]}""")!!
        assertNull(r.cropKeys)
        assertEquals(CropBox(0.1f, 0.2f, 0.3f, 0.4f), r.cropAt(7.0))
        assertNull(EditRecipe().cropAt(1.0))
        assertTrue(!EditRecipe().turnsOrCrops)
        assertNull(EditRecipe.decode("""{"cropKeys":[{"time":1,"crop":[[0,0]]}]}"""))
    }

    @Test fun fourTurnsComeBackToTheStart() {
        val r = EditRecipe(crop = listOf(listOf(0.125f, 0.25f), listOf(0.5f, 0.25f)))
        assertEquals(EditRecipe(rotation = 90, crop = listOf(listOf(0.5f, 0.125f), listOf(0.25f, 0.5f))), r.turned())
        assertEquals(r, r.turned().turned().turned().turned())
    }

    @Test fun savesReplacesAndRemovesTheRecipe() = runBlocking {
        val v = Vault()
        assertNull(v.loadRecipe(photo))
        v.saveRecipe(photo, EditRecipe(exposure = 1f))
        v.saveRecipe(photo, EditRecipe(exposure = 0.5f))
        assertEquals(0.5f, v.loadRecipe(photo)!!.exposure)
        assertEquals(setOf(sidecar), v.files.keys)
        v.moveSidecar(photo, "/b/pic.jpg")
        assertEquals(setOf("/b/.pic.jpg.edit.json"), v.files.keys)
        v.saveRecipe("/b/pic.jpg", EditRecipe())
        assertTrue(v.files.isEmpty())
        v.deleteSidecar(photo)
        v.moveSidecar(photo, "/b/pic.jpg")
    }

    @Test fun copiesTakeAFreeName() = runBlocking {
        val v = Vault()
        v.files[photo] = old
        assertEquals("pic edited.jpg", v.saveEditedCopy(photo, "jpg", new))
        assertEquals("pic edited 2.jpg", v.saveEditedCopy(photo, "jpg", new))
        assertArrayEquals(old, v.files[photo])
    }

    @Test fun replaceSwapsTheFileAndDropsTheEdits() = runBlocking {
        val v = Vault()
        v.files[photo] = old
        v.files[sidecar] = byteArrayOf()
        v.replacePhoto(photo, new)
        assertEquals(setOf(photo), v.files.keys)
        assertArrayEquals(new, v.files[photo])
    }

    @Test fun aFailedReplaceKeepsTheOriginalAndItsEdits() = runBlocking {
        for (fail in listOf<(Vault) -> Unit>({ it.failMoveTo = photo }, { it.failDelete = sidecar })) {
            val v = Vault()
            v.files[photo] = old
            v.files[sidecar] = byteArrayOf()
            fail(v)
            try {
                v.replacePhoto(photo, new)
                fail("no error")
            } catch (e: SourceError.Other) {
                assertEquals("no network", e.msg)
            }
            assertEquals(setOf(photo, sidecar), v.files.keys)
            assertArrayEquals(old, v.files[photo])
        }
    }

    @Test fun cropFollowsThePhotoOnScreen() {
        val shown = Rect(0f, 100f, 200f, 200f)
        assertEquals(listOf(listOf(0.25f, 0f), listOf(0.75f, 0.5f)), cropFractions(Rect(50f, 20f, 400f, 150f), shown))
        assertNull(cropFractions(Rect(0f, 0f, 200f, 50f), shown))
    }
}
