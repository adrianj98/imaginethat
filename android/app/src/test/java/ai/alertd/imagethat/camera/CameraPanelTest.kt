package ai.alertd.imagethat.camera

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private fun cam(
    recording: Boolean = false,
    since: String = "0001-01-01T00:00:00Z",
    battery: Int = -1,
    wifi: Boolean = false,
    bluetooth: Boolean = true,
) = CameraStatus("X5 3SE4WG", "X5 3SE4WG", bluetooth, wifi, recording, since, battery, -1, "", "")

class CameraPanelTest {
    private val wifiSetting = CameraSetting("captureMode", "Mode", "", null, needsWiFi = true)

    @Test
    fun theCamerasOwnProblemIsShown() {
        assertNull(CameraPanel(cam()).problemText)
        val failed = cam().copy(error = "Live preview stopped: the stream ended")
        assertEquals("Live preview stopped: the stream ended", CameraPanel(failed).problemText)
    }

    @Test fun unknownBatteryShowsADash() = assertEquals("—", CameraPanel(cam()).batteryText)
    @Test fun batteryShowsAPercentage() = assertEquals("57%", CameraPanel(cam(battery = 57)).batteryText)

    @Test
    fun recordingShowsElapsedTime() {
        val now = 1_800_000_000_000L
        val start = java.time.Instant.ofEpochMilli(now - 42_000).toString()
        assertEquals("0:42", CameraPanel(cam(recording = true, since = start)).elapsedText(now))
        val long = java.time.Instant.ofEpochMilli(now - 3_723_000).toString()
        assertEquals("1:02:03", CameraPanel(cam(recording = true, since = long)).elapsedText(now))
        assertNull(CameraPanel(cam()).elapsedText(now))
    }

    @Test
    fun shutterAndHints() {
        assertEquals("Stop", CameraPanel(cam(recording = true)).recordTitle)
        assertEquals("Record", CameraPanel(cam()).recordTitle)
        val off = CameraPanel(cam(bluetooth = false))
        assertFalse(off.canRecord)
        assertEquals("Not connected", off.recordHint)
        assertTrue(CameraPanel(cam()).canRecord)
        assertFalse(CameraPanel(cam()).canPhoto)
        assertEquals("Join the camera's Wi-Fi to take a photo", CameraPanel(cam()).photoHint)
        assertEquals("Join the camera's Wi-Fi to change this", CameraPanel(cam()).settingHint(wifiSetting))
        assertNull(CameraPanel(cam(wifi = true)).settingHint(wifiSetting))
        assertEquals("X5 3SE4WG.OSC", CameraPanel(cam()).wifiName)
        assertEquals("Your phone will leave the internet while it is on the camera's Wi-Fi.", CameraPanel.PREVIEW_NOTICE)
    }
}

/** Stands in for joining the camera's Wi-Fi. */
class FakeJoiner : WifiJoiner {
    val joins = mutableListOf<Pair<String, String>>()
    override fun join(ssid: String, password: String, onResult: (Boolean) -> Unit) {
        joins += ssid to password
        onResult(true)
    }
    override fun leave() {}
}

@OptIn(ExperimentalCoroutinesApi::class)
class CameraViewModelTest {
    @Test
    fun wifiPasswordIsAskedOncePerSession() = runTest {
        val go = FakeGo()
        val repo = CameraRepository(FakeRadio(), go, run = { it() })
        val joiner = FakeJoiner()
        val vm = CameraViewModel(repo, joiner, this, UnconfinedTestDispatcher(testScheduler))
        assertTrue(vm.passwordNeeded("X5 3SE4WG"))
        vm.joinWifi("X5 3SE4WG", "secret123")
        testScheduler.advanceUntilIdle()
        assertEquals(listOf("X5 3SE4WG.OSC" to "secret123"), joiner.joins)
        assertFalse(vm.passwordNeeded("X5 3SE4WG"))
        vm.joinWifi("X5 3SE4WG", null)
        assertEquals("secret123", joiner.joins.last().second)
    }

    @Test
    fun aFailedCommandShowsAPlainMessage() = runTest {
        val go = object : GoCameraApi by FakeGo() {
            override fun shutter(id: String, action: String) = throw IllegalStateException("timeout: insta360: no reply")
        }
        val vm = CameraViewModel(CameraRepository(FakeRadio(), go, run = { it() }), FakeJoiner(), this,
            UnconfinedTestDispatcher(testScheduler))
        vm.shutter("X5 3SE4WG", "start")
        testScheduler.advanceUntilIdle()
        assertEquals("The camera did not answer.", vm.message.value)
        assertFalse(vm.busy.value)
    }
}
