package ai.alertd.imagethat.camera

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiNetworkSpecifier
import android.os.ParcelFileDescriptor

/**
 * Joins the camera's own Wi-Fi and routes the app's traffic through it, so
 * Go's HTTP reaches the camera at 192.168.42.1. The password is used for
 * this request only and never stored.
 */
class CameraWifi(context: Context) : WifiJoiner {
    private val cm = context.getSystemService(ConnectivityManager::class.java)
    private var callback: ConnectivityManager.NetworkCallback? = null
    @Volatile private var network: Network? = null

    /** True while the camera's network is up and the app is bound to it. */
    val joined: Boolean get() = network != null

    /**
     * Binds a socket Go opened to the camera's network, when it is joined. Go
     * opens sockets with raw system calls, so they do not follow
     * bindProcessToNetwork; this is how they reach 192.168.42.1.
     */
    fun bindSocket(fd: Int) {
        val net = network ?: return
        ParcelFileDescriptor.fromFd(fd).use { net.bindSocket(it.fileDescriptor) }
    }

    override fun join(ssid: String, password: String, onResult: (Boolean) -> Unit) {
        leave()
        val spec = WifiNetworkSpecifier.Builder().setSsid(ssid).setWpa2Passphrase(password).build()
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .setNetworkSpecifier(spec)
            .build()
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                this@CameraWifi.network = network
                cm.bindProcessToNetwork(network)
                onResult(true)
            }
            override fun onUnavailable() {
                callback = null
                onResult(false)
            }
            override fun onLost(network: Network) {
                this@CameraWifi.network = null
                cm.bindProcessToNetwork(null)
            }
        }
        callback = cb
        cm.requestNetwork(request, cb)
    }

    /** Unbinds the app from the camera's network. */
    override fun leave() {
        val cb = callback ?: return
        callback = null
        network = null
        cm.bindProcessToNetwork(null)
        runCatching { cm.unregisterNetworkCallback(cb) }
    }
}
