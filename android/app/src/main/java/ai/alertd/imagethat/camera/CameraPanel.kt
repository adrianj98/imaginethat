package ai.alertd.imagethat.camera

/** What the camera screen shows for one camera, without views. */
data class CameraPanel(val camera: CameraStatus) {
    val batteryText: String get() = if (camera.battery < 0) "—" else "${camera.battery}%"

    val freeText: String
        get() = if (camera.freeBytes < 0) "—" else "%.1f GB".format(camera.freeBytes / 1e9)

    fun elapsedText(nowMillis: Long): String? {
        if (!camera.recording) return null
        val since = camera.recordingSinceMillis ?: return null
        val s = maxOf(0L, (nowMillis - since) / 1000)
        return if (s >= 3600) "%d:%02d:%02d".format(s / 3600, s / 60 % 60, s % 60) else "%d:%02d".format(s / 60, s % 60)
    }

    /** A problem the camera itself reports, such as a preview that stopped. */
    val problemText: String? get() = camera.error.ifEmpty { null }

    val recordTitle: String get() = if (camera.recording) "Stop" else "Record"
    /** Recording goes over Bluetooth, or the camera's Wi-Fi when joined. */
    val canRecord: Boolean get() = camera.bluetooth || camera.wifi
    val recordHint: String? get() = if (canRecord) null else "Not connected"
    /** The X5 takes photos only over Wi-Fi. */
    val canPhoto: Boolean get() = camera.wifi
    val photoHint: String? get() = if (canPhoto) null else "Join the camera's Wi-Fi to take a photo"

    fun settingHint(setting: CameraSetting): String? =
        if (setting.needsWiFi && !camera.wifi) "Join the camera's Wi-Fi to change this" else null

    /** The camera's Wi-Fi network name. */
    val wifiName: String get() = "${camera.name}.OSC"

    companion object {
        const val PREVIEW_NOTICE = "Your phone will leave the internet while it is on the camera's Wi-Fi."
    }
}
