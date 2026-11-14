package ai.alertd.imagethat

import ai.alertd.imagethat.camera.AndroidCameraRadio
import ai.alertd.imagethat.camera.CameraRepository
import ai.alertd.imagethat.camera.CameraWifi
import ai.alertd.imagethat.camera.GoCameras
import ai.alertd.imagethat.keys.KeyVault
import ai.alertd.imagethat.local.LocalVaults
import ai.alertd.imagethat.media.ThumbnailFetcher
import ai.alertd.imagethat.ui.Session
import android.app.Activity
import android.app.Application
import android.content.Context
import android.os.Bundle
import androidx.biometric.BiometricManager
import coil3.ImageLoader
import coil3.PlatformContext
import coil3.SingletonImageLoader
import coil3.memory.MemoryCache
import coil3.request.CachePolicy
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.File
import mobile.Mobile

/** The one KeyVault/StateStore and Session shared app-wide. */
class AppContainer(private val context: Context) {
    val keys = KeyVault(context)
    val local = LocalVaults(context, keys.store())
    val session = Session(
        keys, local,
        clearImageCache = { SingletonImageLoader.get(context).memoryCache?.clear() },
        appLockAvailable = {
            BiometricManager.from(context).canAuthenticate(KeyVault.appLockAuthenticators()) == BiometricManager.BIOMETRIC_SUCCESS
        },
        alarm = AndroidLockAlarm(context),
    )

    private val cameraPrefs = context.getSharedPreferences("camera", Context.MODE_PRIVATE)

    /** Bluetooth control of cameras; on unless switched off on the Cameras screen. */
    var cameraBluetooth: Boolean
        get() = cameraPrefs.getBoolean("bluetooth", true)
        set(value) = cameraPrefs.edit().putBoolean("bluetooth", value).apply()

    /** The camera's Wi-Fi; Go binds its camera sockets through it. */
    val cameraWifi by lazy { CameraWifi(context) }

    /** Made when the Cameras screen first opens, so nothing scans before then. */
    val cameras: CameraRepository by lazy {
        lateinit var repo: CameraRepository
        val go = GoCameras(cameraBluetooth, cameraWifi::bindSocket) { kind, id -> repo.onGoEvent(kind, id) }
        repo = CameraRepository(AndroidCameraRadio(context), go)
        repo
    }
}

class ImageThatApp : Application(), SingletonImageLoader.Factory {
    val container by lazy { AppContainer(this) }

    override fun onCreate() {
        super.onCreate()
        // Go's default temp dir (/data/local/tmp) is not writable by apps.
        Mobile.setTempDir(cacheDir.absolutePath)
        startAutoLock()
        // The saved idle timeout; until it loads the 5 minute default applies (nothing is unlocked yet).
        CoroutineScope(SupervisorJob() + Dispatchers.IO).launch {
            runCatching { container.session.loadIdleTimeout() }
        }
        // Ciphertext caches from before the one network cache; nothing reads them any more.
        CoroutineScope(SupervisorJob() + Dispatchers.IO).launch {
            OLD_CACHE_DIRS.forEach { File(noBackupFilesDir, it).deleteRecursively() }
        }
    }

    // androidx.startup's provider is removed from the manifest (so ProcessLifecycleOwner cannot
    // initialise itself); the app is "in the background" when no activity is started.
    private fun startAutoLock() {
        val session = container.session
        registerActivityLifecycleCallbacks(object : ActivityLifecycleCallbacks {
            private var started = 0

            override fun onActivityStarted(activity: Activity) {
                if (started++ == 0) session.onForeground()
            }

            override fun onActivityStopped(activity: Activity) {
                // A rotation stops and restarts the activity within milliseconds; that is harmless
                // because the 1 minute deadline is measured from here.
                if (--started == 0) session.onBackground()
            }

            override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit
            override fun onActivityResumed(activity: Activity) = Unit
            override fun onActivityPaused(activity: Activity) = Unit
            override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
            override fun onActivityDestroyed(activity: Activity) = Unit
        })
        // Deadlines are checked here while the process runs. A frozen background process is woken by
        // the Session's alarm (AutoLockReceiver), and onForeground is the backstop.
        CoroutineScope(SupervisorJob() + Dispatchers.Main).launch {
            while (true) {
                delay(TICK_MS)
                session.tick()
            }
        }
    }

    // Decrypted thumbnails must never reach disk, so Coil gets a memory cache only.
    override fun newImageLoader(context: PlatformContext): ImageLoader =
        ImageLoader.Builder(context)
            .memoryCache { MemoryCache.Builder().maxSizePercent(context, 0.25).build() }
            .diskCache(null)
            .diskCachePolicy(CachePolicy.DISABLED)
            .components { add(ThumbnailFetcher.Factory { container.session }) }
            .build()

    private companion object {
        const val TICK_MS = 5_000L
        val OLD_CACHE_DIRS = listOf("server-files", "drive-cache")
    }
}
