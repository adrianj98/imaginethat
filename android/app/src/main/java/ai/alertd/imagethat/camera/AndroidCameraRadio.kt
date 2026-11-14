package ai.alertd.imagethat.camera

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.ParcelUuid
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit

/** A Bluetooth UUID from Go's spec: four hex digits for a 16-bit one. */
internal fun bleUuid(id: String): UUID =
    if (id.length == 4) UUID.fromString("0000$id-0000-1000-8000-00805f9b34fb") else UUID.fromString(id)

internal fun bleId(uuid: UUID): String {
    val s = uuid.toString().lowercase()
    return if (s.startsWith("0000") && s.endsWith("-0000-1000-8000-00805f9b34fb")) s.substring(4, 8) else s
}

/** [CameraRadio] over Android's Bluetooth LE. */
@SuppressLint("MissingPermission") // every entry point checks permissionsGranted first
class AndroidCameraRadio(private val context: Context) : CameraRadio {
    private val manager = context.getSystemService(BluetoothManager::class.java)
    private var scanCallback: ScanCallback? = null
    private val gatts = ConcurrentHashMap<String, BluetoothGatt>()

    override fun permissionsGranted(): Boolean = requiredPermissions().all {
        context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
    }

    override fun enabled(): Boolean = manager?.adapter?.isEnabled == true

    override fun startScan(service: String, onFound: (address: String, name: String) -> Unit) {
        if (!permissionsGranted()) return
        val scanner = manager?.adapter?.bluetoothLeScanner ?: return
        stopScan()
        val cb = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, result: ScanResult) {
                val name = result.scanRecord?.deviceName ?: result.device.name ?: return
                onFound(result.device.address, name)
            }
        }
        scanCallback = cb
        val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(bleUuid(service))).build()
        val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build()
        scanner.startScan(listOf(filter), settings, cb)
    }

    override fun stopScan() {
        val cb = scanCallback ?: return
        scanCallback = null
        if (permissionsGranted()) manager?.adapter?.bluetoothLeScanner?.stopScan(cb)
    }

    override fun connect(address: String, spec: LinkSpec, events: RadioEvents) {
        if (!permissionsGranted()) return
        val device = manager?.adapter?.getRemoteDevice(address) ?: return
        val gatt = device.connectGatt(context, false, GattSession(spec, events), BluetoothDevice.TRANSPORT_LE)
        gatts[address] = gatt
    }

    override fun disconnect(address: String) {
        gatts[address]?.takeIf { permissionsGranted() }?.disconnect()
    }

    /** One connection: finds the characteristics, turns on notifications, and runs writes one at a time. */
    private inner class GattSession(private val spec: LinkSpec, private val events: RadioEvents) :
        BluetoothGattCallback(), ByteLink {
        private var gatt: BluetoothGatt? = null
        private val chars = HashMap<String, BluetoothGattCharacteristic>()
        private val op = Semaphore(1) // GATT allows one operation at a time
        private val done = Semaphore(0)
        @Volatile private var lastRead: ByteArray? = null
        @Volatile private var ok = false

        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            gatt = g
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                g.requestMtu(64)
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                gatts.values.remove(g)
                g.close()
                done.release() // free any waiting write
                events.onDisconnected("disconnected (status $status)")
            }
        }

        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            g.discoverServices()
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            for (service in g.services) for (ch in service.characteristics) chars[bleId(ch.uuid)] = ch
            val notify = chars[spec.notify]
            if (notify == null || chars[spec.write] == null) {
                g.disconnect()
                return
            }
            g.setCharacteristicNotification(notify, true)
            val cccd = notify.getDescriptor(UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")) ?: run {
                g.disconnect()
                return
            }
            if (Build.VERSION.SDK_INT >= 33) {
                g.writeDescriptor(cccd, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
            } else {
                @Suppress("DEPRECATION")
                cccd.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                @Suppress("DEPRECATION")
                g.writeDescriptor(cccd)
            }
        }

        override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
            if (status == BluetoothGatt.GATT_SUCCESS) events.onReady(this) else g.disconnect()
        }

        override fun onCharacteristicChanged(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray) {
            events.onNotify(bleId(ch.uuid), value)
        }

        @Deprecated("Android 12 and earlier")
        override fun onCharacteristicChanged(g: BluetoothGatt, ch: BluetoothGattCharacteristic) {
            @Suppress("DEPRECATION")
            if (Build.VERSION.SDK_INT < 33) events.onNotify(bleId(ch.uuid), ch.value ?: return)
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
            ok = status == BluetoothGatt.GATT_SUCCESS
            done.release()
        }

        override fun onCharacteristicRead(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray, status: Int) {
            lastRead = if (status == BluetoothGatt.GATT_SUCCESS) value else null
            done.release()
        }

        @Deprecated("Android 12 and earlier")
        override fun onCharacteristicRead(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
            @Suppress("DEPRECATION")
            if (Build.VERSION.SDK_INT < 33) {
                lastRead = if (status == BluetoothGatt.GATT_SUCCESS) ch.value else null
                done.release()
            }
        }

        override fun write(char: String, data: ByteArray) {
            val g = gatt ?: throw IllegalStateException("not connected")
            val ch = chars[char] ?: throw IllegalStateException("no characteristic $char")
            op.acquire()
            try {
                done.drainPermits()
                ok = false
                val started = if (Build.VERSION.SDK_INT >= 33) {
                    g.writeCharacteristic(ch, data, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) == BluetoothGatt.GATT_SUCCESS
                } else {
                    @Suppress("DEPRECATION")
                    ch.value = data
                    ch.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                    @Suppress("DEPRECATION")
                    g.writeCharacteristic(ch)
                }
                if (!started || !done.tryAcquire(2, TimeUnit.SECONDS) || !ok) throw IllegalStateException("write failed")
            } finally {
                op.release()
            }
        }

        override fun read(char: String): ByteArray {
            val g = gatt ?: throw IllegalStateException("not connected")
            val ch = chars[char] ?: throw IllegalStateException("$char is not readable here")
            op.acquire()
            try {
                done.drainPermits()
                lastRead = null
                if (!g.readCharacteristic(ch) || !done.tryAcquire(2, TimeUnit.SECONDS)) throw IllegalStateException("read failed")
                return lastRead ?: throw IllegalStateException("read failed")
            } finally {
                op.release()
            }
        }

        override fun close() {
            gatt?.disconnect()
        }
    }

    companion object {
        fun requiredPermissions(): List<String> =
            if (Build.VERSION.SDK_INT >= 31) {
                listOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
            } else {
                listOf(Manifest.permission.ACCESS_FINE_LOCATION)
            }
    }
}
