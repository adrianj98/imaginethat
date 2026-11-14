package ai.alertd.imagethat.camera

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private const val SPEC = """{"namePrefix":"X5 ","service":"be80","write":"be81","notify":"be82","batteryService":"180f","batteryLevel":"2a19"}"""

private fun statusJson(id: String, bluetooth: Boolean = true, recording: Boolean = false) =
    """{"id":"$id","name":"$id","bluetooth":$bluetooth,"wifi":false,"recording":$recording,""" +
        """"recordingSince":"0001-01-01T00:00:00Z","battery":-1,"freeBytes":-1,"lastFile":"","error":""}"""

/** Stands in for Android's Bluetooth. */
class FakeRadio : CameraRadio {
    var granted = true
    var on = true
    var scanning: String? = null
    var onFound: ((String, String) -> Unit)? = null
    val connects = mutableListOf<String>()
    val disconnects = mutableListOf<String>()
    val events = HashMap<String, RadioEvents>()

    override fun permissionsGranted() = granted
    override fun enabled() = on
    override fun startScan(service: String, onFound: (address: String, name: String) -> Unit) {
        scanning = service
        this.onFound = onFound
    }
    override fun stopScan() { scanning = null }
    override fun connect(address: String, spec: LinkSpec, events: RadioEvents) {
        connects += address
        this.events[address] = events
    }
    override fun disconnect(address: String) {
        disconnects += address
        events[address]?.onDisconnected("closed")
    }
}

/** Stands in for the Go camera list. */
class FakeGo : GoCameraApi {
    val attached = mutableListOf<String>()
    val delivered = mutableListOf<Pair<String, ByteArray>>()
    val detached = mutableListOf<String>()
    var bluetoothOn = true
    var watching = false
    var list = "[]"

    override fun linkSpecJson() = SPEC
    override fun attach(name: String, link: ByteLink): String {
        if (!bluetoothOn) throw IllegalStateException("bluetooth_off: insta360: Bluetooth control is off")
        attached += name
        list = "[${statusJson(name)}]"
        return name
    }
    override fun deliver(id: String, char: String, data: ByteArray) { delivered += id to data }
    override fun detached(id: String, reason: String) {
        detached += id
        list = "[${statusJson(id, bluetooth = false)}]"
    }
    override fun listJson() = list
    override fun shutter(id: String, action: String) {}
    override fun settingsJson(id: String) = "[]"
    override fun set(id: String, key: String, value: String) {}
    override fun wifiOn(id: String) {}
    override fun previewStart(id: String) {}
    override fun previewStop(id: String) {}
    override fun previewFrame(id: String): ByteArray? = null
    override fun setBluetooth(on: Boolean) { bluetoothOn = on }
    override fun watchWifi(on: Boolean) { watching = on }
}

class CameraRepositoryTest {
    private val radio = FakeRadio()
    private val go = FakeGo()
    // Run everything inline, so the test sees each step's effect at once.
    private val repo = CameraRepository(radio, go, run = { it() })

    @Test
    fun deniedPermissionsMeanNoScanAndAnExplanation() {
        radio.granted = false
        repo.start(bluetooth = true)
        assertNull(radio.scanning)
        assertEquals("Allow Nearby devices to control your camera.", repo.problem.value)
    }

    @Test
    fun bluetoothOffMeansNoScanAndAnExplanation() {
        radio.on = false
        repo.start(bluetooth = true)
        assertNull(radio.scanning)
        assertEquals("Turn on Bluetooth to control your camera.", repo.problem.value)
    }

    @Test
    fun scansForTheServiceGoNames() {
        repo.start(bluetooth = true)
        assertEquals("be80", radio.scanning)
        assertNull(repo.problem.value)
    }

    @Test
    fun connectsOnlyToTheCameraPrefixAndAttaches() {
        repo.start(bluetooth = true)
        radio.onFound!!("AA:01", "Headphones")
        radio.onFound!!("AA:02", "X5 3SE4WG")
        radio.onFound!!("AA:02", "X5 3SE4WG") // seen again while connecting
        assertEquals(listOf("AA:02"), radio.connects)
        radio.events["AA:02"]!!.onReady(object : ByteLink {
            override fun write(char: String, data: ByteArray) {}
            override fun read(char: String) = ByteArray(0)
            override fun close() {}
        })
        assertEquals(listOf("X5 3SE4WG"), go.attached)
        assertEquals("X5 3SE4WG", repo.cameras.value.single().id)
        assertTrue(repo.cameras.value.single().bluetooth)
    }

    @Test
    fun notificationsReachGoAndADropIsReported() {
        repo.start(bluetooth = true)
        radio.onFound!!("AA:02", "X5 3SE4WG")
        val events = radio.events["AA:02"]!!
        events.onReady(NoLink)
        events.onNotify("be82", byteArrayOf(7, 0, 0, 0, 5, 0, 0))
        assertEquals("X5 3SE4WG", go.delivered.single().first)
        events.onDisconnected("out of range")
        assertEquals(listOf("X5 3SE4WG"), go.detached)
        assertFalse(repo.cameras.value.single().bluetooth)
        assertEquals("be80", radio.scanning) // looks for it again
    }

    @Test
    fun switchingBluetoothOffStopsAndDisconnects() {
        repo.start(bluetooth = true)
        radio.onFound!!("AA:02", "X5 3SE4WG")
        radio.events["AA:02"]!!.onReady(NoLink)
        repo.setBluetooth(false)
        assertNull(radio.scanning)
        assertEquals(listOf("AA:02"), radio.disconnects)
        assertFalse(go.bluetoothOn)
        radio.onFound?.invoke("AA:03", "X5 OTHER")
        assertEquals(listOf("AA:02"), radio.connects)
        repo.setBluetooth(true)
        assertEquals("be80", radio.scanning)
    }

    @Test
    fun scansAndWatchesWifiOnlyWhileTheScreenShows() {
        repo.start(bluetooth = true)
        assertTrue(go.watching)
        radio.onFound!!("AA:02", "X5 3SE4WG")
        radio.events["AA:02"]!!.onReady(NoLink)
        repo.stop()
        assertNull(radio.scanning)
        assertFalse(go.watching)
        // A drop after the screen closed does not start scanning again.
        radio.events["AA:02"]!!.onDisconnected("out of range")
        assertNull(radio.scanning)
        repo.start(bluetooth = true)
        assertEquals("be80", radio.scanning)
    }

    @Test
    fun withBluetoothOffTheWifiWatchStillRuns() {
        repo.start(bluetooth = false)
        assertNull(radio.scanning)
        assertTrue(go.watching)
    }

    @Test
    fun errorsReadInPlainWords() {
        assertEquals("The camera is still answering the last press.", CameraError.message(IllegalStateException("busy: insta360: still")))
        assertEquals("Join the camera's Wi-Fi first.", CameraError.message(IllegalStateException("wifi_not_joined: insta360: join")))
        assertEquals("The camera did not answer.", CameraError.message(IllegalStateException("timeout: insta360: no reply")))
        assertEquals("Not connected", CameraError.message(IllegalStateException("no_route: insta360: not connected")))
        assertEquals("something else", CameraError.message(IllegalStateException("something else")))
    }

    private object NoLink : ByteLink {
        override fun write(char: String, data: ByteArray) {}
        override fun read(char: String) = ByteArray(0)
        override fun close() {}
    }
}
