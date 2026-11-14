package ai.alertd.imagethat.camera

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Joins and leaves the camera's Wi-Fi. */
interface WifiJoiner {
    fun join(ssid: String, password: String, onResult: (Boolean) -> Unit)
    fun leave()
}

/**
 * The camera screen's actions. Calls into Go can wait seconds for the camera,
 * so they run on [io]. The Wi-Fi password is kept in memory for this session
 * only, so it is asked for once.
 */
class CameraViewModel(
    val repo: CameraRepository,
    private val joiner: WifiJoiner,
    private val scope: CoroutineScope,
    private val io: CoroutineDispatcher = Dispatchers.IO,
) {
    private val passwords = HashMap<String, String>() // SSID -> password, this session only

    private val _message = MutableStateFlow<String?>(null)
    val message: StateFlow<String?> = _message
    private val _busy = MutableStateFlow(false)
    val busy: StateFlow<Boolean> = _busy
    private val _settings = MutableStateFlow<List<CameraSetting>>(emptyList())
    val settings: StateFlow<List<CameraSetting>> = _settings

    private fun panel(id: String) = CameraPanel(
        repo.cameras.value.firstOrNull { it.id == id }
            ?: CameraStatus(id, id, false, false, false, "", -1, -1, "", ""),
    )

    fun passwordNeeded(id: String): Boolean = panel(id).wifiName !in passwords

    private fun act(work: () -> Unit, after: () -> Unit = {}) {
        _busy.value = true
        _message.value = null
        scope.launch {
            try {
                withContext(io) { work() }
                after()
            } catch (e: Exception) {
                _message.value = CameraError.message(e)
            } finally {
                _busy.value = false
            }
        }
    }

    fun shutter(id: String, action: String) = act({ repo.go.shutter(id, action) })
    fun wifiOn(id: String) = act({ repo.go.wifiOn(id) })
    fun set(id: String, key: String, value: String) = act({ repo.go.set(id, key, value) }) { loadSettings(id) }

    fun loadSettings(id: String) {
        scope.launch {
            _settings.value = runCatching {
                withContext(io) { cameraJson.decodeFromString<List<CameraSetting>>(repo.go.settingsJson(id)) }
            }.getOrDefault(emptyList())
        }
    }

    /** Joins the camera's Wi-Fi; [password] null uses the one given earlier this session. */
    fun joinWifi(id: String, password: String?) {
        val ssid = panel(id).wifiName
        val pw = password ?: passwords[ssid] ?: return
        // The result arrives on a system thread; handle it on the view model's scope.
        joiner.join(ssid, pw) { ok ->
            scope.launch {
                if (ok) {
                    passwords[ssid] = pw
                    loadSettings(id)
                } else {
                    passwords.remove(ssid)
                    _message.value = "Could not join $ssid."
                }
            }
        }
    }

    fun leaveWifi() = joiner.leave()

    fun startPreview(id: String, onStarted: () -> Unit) = act({ repo.go.previewStart(id) }, onStarted)
    fun stopPreview(id: String) {
        scope.launch { withContext(io) { repo.go.previewStop(id) } }
    }
    fun previewFrame(id: String): ByteArray? = repo.go.previewFrame(id)
}
