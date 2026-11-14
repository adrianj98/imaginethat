package ai.alertd.imagethat.camera

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.time.Instant

internal val cameraJson = Json { ignoreUnknownKeys = true }

/** Bluetooth identifiers from Go. The app holds no camera constants. */
@Serializable
data class LinkSpec(
    val namePrefix: String,
    val service: String,
    val write: String,
    val notify: String,
    val batteryService: String,
    val batteryLevel: String,
)

/** One camera. [battery] and [freeBytes] are -1 when unknown. */
@Serializable
data class CameraStatus(
    val id: String,
    val name: String,
    val bluetooth: Boolean,
    val wifi: Boolean,
    val recording: Boolean,
    val recordingSince: String,
    val battery: Int,
    val freeBytes: Long,
    val lastFile: String,
    val error: String,
) {
    /** When recording started, or null (Go's zero time). */
    val recordingSinceMillis: Long?
        get() = runCatching { Instant.parse(recordingSince).toEpochMilli() }.getOrNull()?.takeIf { it > 0 }
}

/** One option the camera screen offers. */
@Serializable
data class CameraSetting(
    val key: String,
    val label: String,
    val value: String,
    val choices: List<String>? = null,
    val needsWiFi: Boolean,
)

/** Go's camera errors arrive as "<code>: <message>". */
object CameraError {
    fun code(e: Throwable): String = e.message?.substringBefore(": ", "") ?: ""

    fun message(e: Throwable): String = when (code(e)) {
        "wifi_not_joined" -> "Join the camera's Wi-Fi first."
        "no_route" -> "Not connected"
        "timeout" -> "The camera did not answer."
        "unreachable" -> "The camera is out of reach."
        "rejected" -> "The camera refused that."
        "bluetooth_off" -> "Bluetooth control is off."
        "not_allowed" -> "That is not allowed."
        "busy" -> "The camera is still answering the last press."
        else -> e.message ?: e.toString()
    }
}

/** A Bluetooth connection that only moves bytes. */
interface ByteLink {
    fun write(char: String, data: ByteArray)
    fun read(char: String): ByteArray
    fun close()
}

/** The Go camera list (core/mobile Cameras), as the app uses it. */
interface GoCameraApi {
    fun linkSpecJson(): String
    fun attach(name: String, link: ByteLink): String
    fun deliver(id: String, char: String, data: ByteArray)
    fun detached(id: String, reason: String)
    fun listJson(): String
    fun shutter(id: String, action: String)
    fun settingsJson(id: String): String
    fun set(id: String, key: String, value: String)
    fun wifiOn(id: String)
    fun previewStart(id: String)
    fun previewStop(id: String)
    fun previewFrame(id: String): ByteArray?
    fun setBluetooth(on: Boolean)
    /** Checks the camera's Wi-Fi every few seconds while on. */
    fun watchWifi(on: Boolean)
}

/**
 * [GoCameraApi] over the gomobile bindings. [bindSocket] binds each socket Go
 * opens to the camera's Wi-Fi; Go's sockets do not follow the process's
 * bound network.
 */
class GoCameras(
    bluetooth: Boolean,
    bindSocket: (fd: Int) -> Unit,
    onEvent: (kind: String, id: String) -> Unit,
) : GoCameraApi {
    private val cams: mobile.Cameras = mobile.Mobile.newCameras(
        bluetooth,
        { kind, id -> onEvent(kind, id) },
        { fd -> bindSocket(fd.toInt()) },
    )

    override fun linkSpecJson(): String = cams.linkSpecJSON()
    override fun attach(name: String, link: ByteLink): String = cams.attach(name, object : mobile.CameraLink {
        override fun write(char: String, data: ByteArray) = link.write(char, data)
        override fun read(char: String): ByteArray = link.read(char)
        override fun close() = link.close()
    })
    override fun deliver(id: String, char: String, data: ByteArray) = cams.deliver(id, char, data)
    override fun detached(id: String, reason: String) = cams.detached(id, reason)
    override fun listJson(): String = cams.listJSON()
    override fun shutter(id: String, action: String) = cams.shutter(id, action)
    override fun settingsJson(id: String): String = cams.settingsJSON(id)
    override fun set(id: String, key: String, value: String) = cams.set(id, key, value)
    override fun wifiOn(id: String) = cams.wiFiOn(id)
    override fun previewStart(id: String) = cams.previewStart(id)
    override fun previewStop(id: String) = cams.previewStop(id)
    override fun previewFrame(id: String): ByteArray? = cams.previewFrame(id)
    override fun setBluetooth(on: Boolean) = cams.setBluetooth(on)
    override fun watchWifi(on: Boolean) = cams.watchWiFi(on)
}
