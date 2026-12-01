package app.orbit

import android.annotation.SuppressLint
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** The small "›" panels in the Mac's menu: Wi-Fi networks, Bluetooth devices. */
@SuppressLint("MissingPermission")
object Panels {

    // MARK: Wi-Fi

    fun wifi(ctx: Context): JSONObject = Direct.wifiList(ctx)

    fun connectWifi(ctx: Context, m: JSONObject): String? = Direct.joinWifi(ctx, m)

    // MARK: Bluetooth

    fun bluetooth(ctx: Context): JSONObject {
        val list = JSONArray()
        val bm = ctx.getSystemService(BluetoothManager::class.java)
        val adapter = bm?.adapter
        if (adapter == null || !BleLink.hasPermissions(ctx)) {
            return JSONObject().put("t", "bt_list").put("err", "Allow Nearby devices for Orbit on the phone")
        }
        val connected = HashSet<String>()
        for (profile in intArrayOf(BluetoothProfile.A2DP, BluetoothProfile.HEADSET)) {
            val done = CountDownLatch(1)
            adapter.getProfileProxy(ctx, object : BluetoothProfile.ServiceListener {
                override fun onServiceConnected(p: Int, proxy: BluetoothProfile) {
                    runCatching { proxy.connectedDevices.forEach { connected.add(it.address) } }
                    adapter.closeProfileProxy(p, proxy)
                    done.countDown()
                }
                override fun onServiceDisconnected(p: Int) { done.countDown() }
            }, profile)
            done.await(2, TimeUnit.SECONDS)
        }
        runCatching {
            adapter.bondedDevices.sortedByDescending { it.address in connected }.forEach { d ->
                val kind = when (d.bluetoothClass?.majorDeviceClass) {
                    0x0400 -> "audio"; 0x0700 -> "watch"; 0x0100 -> "computer"; 0x0200 -> "phone"
                    0x0500 -> "input"; else -> "other"
                }
                list.put(JSONObject().put("name", d.name ?: d.address).put("addr", d.address)
                    .put("kind", kind).put("connected", d.address in connected))
            }
        }
        return JSONObject().put("t", "bt_list").put("devices", list).put("on", adapter.isEnabled)
    }
}
