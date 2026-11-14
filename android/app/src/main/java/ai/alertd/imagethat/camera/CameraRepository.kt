package ai.alertd.imagethat.camera

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import java.util.concurrent.Executors

/** What a Bluetooth connection reports. Calls may arrive on any thread. */
interface RadioEvents {
    fun onReady(link: ByteLink)
    fun onNotify(char: String, data: ByteArray)
    fun onDisconnected(reason: String)
}

/** Android's Bluetooth, reduced to what the camera link needs. */
interface CameraRadio {
    fun permissionsGranted(): Boolean
    fun enabled(): Boolean
    fun startScan(service: String, onFound: (address: String, name: String) -> Unit)
    fun stopScan()
    fun connect(address: String, spec: LinkSpec, events: RadioEvents)
    fun disconnect(address: String)
}

/**
 * Ties the radio to Go: connects devices whose name has Go's prefix, hands
 * each connection to Go, and passes bytes both ways. Calls into Go go through
 * [run], one at a time and in order, so notifications reach Go as they came.
 */
class CameraRepository(
    private val radio: CameraRadio,
    val go: GoCameraApi,
    private val run: (() -> Unit) -> Unit = serial(),
) {
    private val spec: LinkSpec by lazy { cameraJson.decodeFromString<LinkSpec>(go.linkSpecJson()) }
    private val lock = Any()
    private var enabled = false
    private var visible = false // the Cameras screen is showing; scan only then
    private val connecting = HashSet<String>()
    private val connected = HashMap<String, String>() // address -> camera ID

    private val _cameras = MutableStateFlow<List<CameraStatus>>(emptyList())
    val cameras: StateFlow<List<CameraStatus>> = _cameras
    private val _problem = MutableStateFlow<String?>(null)
    val problem: StateFlow<String?> = _problem

    /** The Cameras screen is showing: scan, and watch the camera's Wi-Fi. */
    fun start(bluetooth: Boolean) {
        synchronized(lock) {
            enabled = bluetooth
            visible = true
        }
        run { go.watchWifi(true) }
        rescan()
    }

    /** The Cameras screen closed: stop scanning and watching; connections stay. */
    fun stop() {
        synchronized(lock) { visible = false }
        radio.stopScan()
        run { go.watchWifi(false) }
    }

    /** Call when permissions or the Bluetooth switch may have changed. */
    fun rescan() {
        val (on, shown) = synchronized(lock) { enabled to visible }
        if (!shown) {
            radio.stopScan()
            return
        }
        if (!on) {
            _problem.value = null
            radio.stopScan()
            return
        }
        _problem.value = when {
            !radio.permissionsGranted() -> "Allow Nearby devices to control your camera."
            !radio.enabled() -> "Turn on Bluetooth to control your camera."
            else -> null
        }
        if (_problem.value == null) radio.startScan(spec.service, ::found) else radio.stopScan()
    }

    /** Go's event listener: something about [id] changed. */
    fun onGoEvent(@Suppress("UNUSED_PARAMETER") kind: String, @Suppress("UNUSED_PARAMETER") id: String) {
        run { refresh() }
    }

    fun setBluetooth(on: Boolean) {
        val drop = synchronized(lock) {
            enabled = on
            if (on) emptyList() else (connected.keys + connecting).toList().also { connecting.clear() }
        }
        if (!on) {
            radio.stopScan()
            drop.forEach(radio::disconnect)
        }
        run {
            go.setBluetooth(on)
            refresh()
        }
        if (on) rescan()
    }

    private fun found(address: String, name: String) {
        val connect = synchronized(lock) {
            enabled && name.startsWith(spec.namePrefix) && address !in connected && connecting.add(address)
        }
        if (connect) radio.connect(address, spec, events(address, name))
    }

    private fun events(address: String, name: String) = object : RadioEvents {
        override fun onReady(link: ByteLink) = run {
            val wanted = synchronized(lock) { enabled && connecting.remove(address) }
            if (!wanted) {
                radio.disconnect(address)
                return@run
            }
            try {
                val id = go.attach(name, link)
                synchronized(lock) { connected[address] = id }
            } catch (e: Exception) {
                radio.disconnect(address)
            }
            refresh()
        }

        override fun onNotify(char: String, data: ByteArray) = run {
            val id = synchronized(lock) { connected[address] } ?: return@run
            go.deliver(id, char, data)
        }

        override fun onDisconnected(reason: String) = run {
            val (id, scan) = synchronized(lock) {
                connecting.remove(address)
                connected.remove(address) to enabled
            }
            if (id != null) go.detached(id, reason)
            refresh()
            if (scan) rescan()
        }
    }

    private fun refresh() {
        _cameras.value = runCatching { cameraJson.decodeFromString<List<CameraStatus>>(go.listJson()) }
            .getOrDefault(emptyList()).sortedBy { it.name }
    }

    companion object {
        /** One background thread, so calls into Go keep their order. */
        fun serial(): (() -> Unit) -> Unit {
            val executor = Executors.newSingleThreadExecutor { r -> Thread(r, "camera-go").apply { isDaemon = true } }
            return { work -> executor.execute(work) }
        }
    }
}
