package app.orbit

import android.Manifest
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.ParcelUuid
import java.util.UUID

/**
 * Bluetooth Low Energy link to the Mac (like Apple's Continuity). No pairing needed.
 *  - Advertises Orbit's service so the Mac can find the phone.
 *  - "state" characteristic: the Mac writes its internet state / hotspot / ring commands
 *    (one byte: X P N H h R r).
 *  - RX writes + TX notifications: a byte pipe that carries the full encrypted Orbit link
 *    when there's no Wi-Fi between the phone and the Mac.
 */
@Suppress("MissingPermission")
object BleLink {
    val SERVICE: UUID = UUID.fromString("8f6b3a1e-6c1d-4b8e-9a2f-0b5e1c7a4d40")   // v2.1
    val STATE_CHAR: UUID = UUID.fromString("8f6b3a1e-6c1d-4b8e-9a2f-0b5e1c7a4d32")
    /** GATT data pipe: Mac → phone writes (RX), phone → Mac notifications (TX). */
    val RX_CHAR: UUID = UUID.fromString("8f6b3a1e-6c1d-4b8e-9a2f-0b5e1c7a4d33")
    val TX_CHAR: UUID = UUID.fromString("8f6b3a1e-6c1d-4b8e-9a2f-0b5e1c7a4d34")
    private val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    private var pipe: GattPipe? = null
    private var mtu = 23

    @Volatile private var started = false
    private var gatt: BluetoothGattServer? = null
    private var advertiseCb: AdvertiseCallback? = null
    private var watching = false
    /** The service as currently published (rebuilt on refresh) and its TX characteristic. */
    private var txChar: BluetoothGattCharacteristic? = null
    /** First Mac connection after start(): re-publish the service once (see [refreshForMac]). */
    @Volatile private var refreshPending = false

    /** Android allows at most 512 bytes per notification (MTU 517 − 3 = 514 crashed long messages). */
    private fun piece(mtu: Int) = minOf(512, mtu - 3)

    /**
     * Bluetooth turned off on the phone kills the GATT server and advertising; when it comes back on,
     * start them again (before 6.0 Orbit stayed invisible until the app restarted).
     */
    private fun watchBluetooth(app: Context) {
        if (watching) return
        watching = true
        val r = object : android.content.BroadcastReceiver() {
            override fun onReceive(c: Context, i: android.content.Intent) {
                when (i.getIntExtra(android.bluetooth.BluetoothAdapter.EXTRA_STATE, -1)) {
                    android.bluetooth.BluetoothAdapter.STATE_TURNING_OFF, android.bluetooth.BluetoothAdapter.STATE_OFF -> {
                        if (started) OrbitLink.diag("BLE: phone Bluetooth turned off")
                        stop(app)
                    }
                    android.bluetooth.BluetoothAdapter.STATE_ON -> {
                        OrbitLink.diag("BLE: phone Bluetooth turned on, starting again")
                        start(app)
                    }
                }
            }
        }
        androidx.core.content.ContextCompat.registerReceiver(app, r,
            android.content.IntentFilter(android.bluetooth.BluetoothAdapter.ACTION_STATE_CHANGED),
            androidx.core.content.ContextCompat.RECEIVER_NOT_EXPORTED)
    }

    /** Close everything (Bluetooth went off); start() can run again. */
    fun stop(ctx: Context) {
        pipe?.close("phone Bluetooth off"); pipe = null
        runCatching {
            val adapter = ctx.applicationContext.getSystemService(BluetoothManager::class.java)?.adapter
            advertiseCb?.let { adapter?.bluetoothLeAdvertiser?.stopAdvertising(it) }
        }
        advertiseCb = null
        runCatching { gatt?.close() }
        gatt = null
        started = false
    }

    private fun makeService(): BluetoothGattService {
        val service = BluetoothGattService(SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        service.addCharacteristic(BluetoothGattCharacteristic(STATE_CHAR,
            BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE))
        service.addCharacteristic(BluetoothGattCharacteristic(RX_CHAR,
            BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE))
        val tx = BluetoothGattCharacteristic(TX_CHAR,
            BluetoothGattCharacteristic.PROPERTY_NOTIFY, BluetoothGattCharacteristic.PERMISSION_READ)
        tx.addDescriptor(android.bluetooth.BluetoothGattDescriptor(CCCD,
            android.bluetooth.BluetoothGattDescriptor.PERMISSION_READ or android.bluetooth.BluetoothGattDescriptor.PERMISSION_WRITE))
        service.addCharacteristic(tx)
        txChar = tx
        return service
    }

    /**
     * After the phone's Bluetooth restarts, the Mac (bonded) keeps its old copy of where our characteristics
     * are, and every data-pipe attempt fails with "The handle is invalid" (seen Nov 14 morning). Publishing the
     * service again while the Mac is connected makes Android send "Service Changed", so macOS throws the old
     * copy away and looks again (Mac log: "phone's Bluetooth service changed, refreshing").
     */
    private fun refreshForMac(server: BluetoothGattServer) {
        if (gatt !== server || pipe != null) return
        runCatching {
            server.clearServices()
            server.addService(makeService())
            OrbitLink.diag("BLE: published the service again so the Mac refreshes it")
        }.onFailure { OrbitLink.diag("BLE: service refresh failed: $it") }
    }

    fun hasPermissions(ctx: Context): Boolean = Build.VERSION.SDK_INT < 31 ||
        (ctx.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED &&
         ctx.checkSelfPermission(Manifest.permission.BLUETOOTH_ADVERTISE) == PackageManager.PERMISSION_GRANTED)

    fun start(ctx: Context) {
        val app = ctx.applicationContext
        if (hasPermissions(app)) watchBluetooth(app)
        if (started) return
        if (!hasPermissions(app)) { OrbitLink.diag("BLE: needs Nearby devices permission"); return }
        val manager = app.getSystemService(BluetoothManager::class.java) ?: return
        val adapter = manager.adapter ?: return
        if (!adapter.isEnabled) { OrbitLink.diag("BLE: Bluetooth is off on the phone"); return }
        started = true
        HotspotBrain.init(app)

        // 1. GATT service: state/commands (write) + the RX/TX data pipe (built by makeService()).
        refreshPending = true

        lateinit var server: BluetoothGattServer
        server = manager.openGattServer(app, object : BluetoothGattServerCallback() {
            override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
                OrbitLink.diag("BLE: Mac ${if (newState == 2) "connected" else "disconnected"}")
                mtu = 23   // each connection starts at the default size until the Mac asks for more
                OrbitLink.btFails.set(0)   // new connection: log its first failures again
                if (newState != 2) { pipe?.close("Mac disconnected"); pipe = null }
                if (newState == 2 && refreshPending) {
                    refreshPending = false
                    android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({ refreshForMac(server) }, 1500)
                }
            }

            override fun onMtuChanged(device: BluetoothDevice, newMtu: Int) {
                OrbitLink.diag("BLE: message size $newMtu")
                mtu = newMtu
                pipe?.chunk = piece(newMtu)
            }

            override fun onNotificationSent(device: BluetoothDevice, status: Int) {
                pipe?.sent()
            }

            override fun onDescriptorWriteRequest(device: BluetoothDevice, requestId: Int,
                                                  d: android.bluetooth.BluetoothGattDescriptor, preparedWrite: Boolean,
                                                  responseNeeded: Boolean, offset: Int, value: ByteArray?) {
                if (d.uuid == CCCD && d.characteristic.uuid == TX_CHAR) {
                    pipe?.close("Mac re-subscribed / unsubscribed")
                    pipe = null
                    val enable = value != null && value.isNotEmpty() && value[0].toInt() != 0
                    if (enable) {
                        // The Mac opened the data pipe: start an Orbit session over it.
                        val p = GattPipe(server, device, txChar ?: return, piece(mtu))
                        pipe = p
                        // Device address: to find out what reopens the pipe every 15 s while the Mac sleeps.
                        if (!OrbitLink.btQuiet())
                            OrbitLink.diag("BLE: data pipe opened by ${device.address} (pieces of ${piece(mtu)} bytes)")
                        OrbitLink.attachStreams(p.input, p.output, p)
                    }
                }
                if (responseNeeded) server.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
            }

            override fun onCharacteristicReadRequest(device: BluetoothDevice, requestId: Int, offset: Int,
                                                     c: BluetoothGattCharacteristic) {
                val value = ByteArray(0)   // nothing readable
                server.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset,
                    if (offset < value.size) value.copyOfRange(offset, value.size) else ByteArray(0))
            }

            override fun onCharacteristicWriteRequest(device: BluetoothDevice, requestId: Int,
                                                      c: BluetoothGattCharacteristic, preparedWrite: Boolean,
                                                      responseNeeded: Boolean, offset: Int, value: ByteArray?) {
                if (c.uuid == RX_CHAR && value != null) pipe?.received(value)
                if (c.uuid == STATE_CHAR && value != null) {
                    var state: Char? = null
                    for (b in value) {
                        val ch = b.toInt().toChar()
                        // Find my phone over Bluetooth only (works without the full link).
                        if (ch == 'R') { OrbitLink.diag("BLE: ring from Mac"); app.let { Ringer.start(it) }; continue }
                        if (ch == 'r') { OrbitLink.diag("BLE: stop ring from Mac"); app.let { Ringer.stop(it) }; continue }
                        // 'X'/'P'/'N' (Mac's internet) and 'H'/'h' (hotspot) are ignored since Nov 25.
                    }
                }
                if (responseNeeded) server.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
            }
        }) ?: run { OrbitLink.diag("BLE: GATT server failed"); started = false; return }
        server.clearServices()
        server.addService(makeService())
        gatt = server

        // 2. Advertise so the Mac can find us (low power, always on while Orbit runs).
        val advertiser = adapter.bluetoothLeAdvertiser ?: run { OrbitLink.diag("BLE: no advertiser"); return }
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_BALANCED)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
            .setConnectable(true)
            .setTimeout(0)
            .build()
        val data = AdvertiseData.Builder()
            .addServiceUuid(ParcelUuid(SERVICE))
            .setIncludeDeviceName(false)
            .build()
        val cb = object : AdvertiseCallback() {
            override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
                OrbitLink.diag("BLE: advertising")
            }
            override fun onStartFailure(errorCode: Int) {
                OrbitLink.diag("BLE: advertising failed ($errorCode)")
            }
        }
        advertiseCb = cb
        advertiser.startAdvertising(settings, data, cb)
    }
}

/** A byte stream over GATT: writes from the Mac come in, notifications go out (one at a time). */
@Suppress("MissingPermission", "DEPRECATION")
class GattPipe(
    private val server: BluetoothGattServer,
    private val device: BluetoothDevice,
    private val tx: BluetoothGattCharacteristic,
    @Volatile var chunk: Int,
) : java.io.Closeable {
    private val incoming = java.util.concurrent.LinkedBlockingQueue<ByteArray>()
    private val EOF = ByteArray(0)
    private val queue = java.util.concurrent.LinkedBlockingQueue<ByteArray>()
    private val sentSignal = java.util.concurrent.Semaphore(0)
    @Volatile private var closed = false
    private val bytesIn = java.util.concurrent.atomic.AtomicInteger()
    private val bytesOut = java.util.concurrent.atomic.AtomicInteger()
    private val notifyFails = java.util.concurrent.atomic.AtomicInteger()

    /** For the log: how much went through the pipe each way. */
    val stats: String get() = "Mac→phone ${bytesIn.get()} bytes, phone→Mac ${bytesOut.get()} bytes, " +
        "queued ${queue.size}, notify retries ${notifyFails.get()}"

    // Own queue-based stream: PipedInputStream breaks when the reading/writing threads change.
    val input: java.io.InputStream = object : java.io.InputStream() {
        private var cur: ByteArray? = null
        private var pos = 0
        private fun fill(): Boolean {
            while (cur == null || pos >= cur!!.size) {
                if (closed && incoming.isEmpty()) return false
                val next = try { incoming.take() } catch (_: InterruptedException) { return false }
                if (next === EOF) { incoming.put(EOF); return false }
                cur = next; pos = 0
            }
            return true
        }
        override fun read(): Int = if (!fill()) -1 else (cur!![pos++].toInt() and 0xff)
        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (len == 0) return 0
            if (!fill()) return -1
            val n = minOf(len, cur!!.size - pos)
            System.arraycopy(cur!!, pos, b, off, n)
            pos += n
            return n
        }
    }

    val output: java.io.OutputStream = object : java.io.OutputStream() {
        private val pending = java.io.ByteArrayOutputStream()
        override fun write(b: Int) { pending.write(b) }
        override fun write(b: ByteArray, off: Int, len: Int) { pending.write(b, off, len) }
        override fun flush() {
            if (closed) throw java.io.IOException("closed")
            val all = pending.toByteArray()
            pending.reset()
            var i = 0
            val size = minOf(512, maxOf(20, chunk))
            while (i < all.size) {
                queue.put(all.copyOfRange(i, minOf(all.size, i + size)))
                i += size
            }
        }
    }

    private val sender = Thread({
        try {
            var retry: ByteArray? = null
            while (!closed) {
                val part = retry ?: queue.take()
                retry = null
                if (closed) break
                val ok = if (android.os.Build.VERSION.SDK_INT >= 33) {
                    server.notifyCharacteristicChanged(device, tx, false, part) == BluetoothGatt.GATT_SUCCESS
                } else {
                    tx.value = part
                    server.notifyCharacteristicChanged(device, tx, false)
                }
                if (!ok) {   // busy: retry shortly (at the front, so the order stays right)
                    if (notifyFails.incrementAndGet() % 100 == 1) OrbitLink.diag("BLE: notify busy ($stats)")
                    Thread.sleep(20); retry = part; continue
                }
                bytesOut.addAndGet(part.size)
                sentSignal.tryAcquire(2, java.util.concurrent.TimeUnit.SECONDS)
            }
        } catch (_: InterruptedException) {}
    }, "orbit-gatt-tx").apply { isDaemon = true; start() }

    fun received(bytes: ByteArray) {
        if (!closed && bytes.isNotEmpty()) { bytesIn.addAndGet(bytes.size); incoming.put(bytes.copyOf()) }
    }

    fun sent() = sentSignal.release()

    override fun close() = close("session ended")

    fun close(reason: String) {
        if (closed) return
        if (!OrbitLink.btQuiet()) OrbitLink.diag("BLE: data pipe closed: $reason ($stats)")
        closed = true
        sender.interrupt()
        incoming.put(EOF)
    }
}
