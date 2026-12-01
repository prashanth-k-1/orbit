package app.orbit

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Environment
import android.os.StatFs
import android.telephony.CellSignalStrengthLte
import android.telephony.CellSignalStrengthNr
import android.telephony.SignalStrength
import android.telephony.SubscriptionManager
import android.telephony.TelephonyManager
import org.json.JSONObject

/** Signal, mobile data and storage for the Mac's notch (sent only when the Mac asks, on hover). */
object PhoneInfo {
    fun read(ctx: Context): JSONObject {
        val msg = JSONObject().put("t", "phone_info")
        runCatching {
            // The SIM used for mobile data (the plain TelephonyManager is the call SIM).
            val sub = SubscriptionManager.getDefaultDataSubscriptionId()
            val base = ctx.getSystemService(TelephonyManager::class.java)
            val tm = if (sub >= 0) base.createForSubscriptionId(sub) else base
            val (bars, dbm) = bars(tm.signalStrength)
            msg.put("signal", bars)          // 0–4
            if (dbm != null) msg.put("dbm", dbm)
            msg.put("carrier", tm.networkOperatorName.orEmpty())
            msg.put("data", tm.isDataEnabled)
            msg.put("net", netName(tm.dataNetworkType))
        }.onFailure { OrbitLink.diag("phone info: $it") }
        runCatching {
            val cm = ctx.getSystemService(ConnectivityManager::class.java)
            val caps = cm.getNetworkCapabilities(cm.activeNetwork)
            msg.put("wifi", caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true)
        }
        runCatching {
            val s = StatFs(Environment.getDataDirectory().path)
            msg.put("free", s.availableBytes).put("total", s.totalBytes)
        }
        return msg
    }

    /**
     * Bars on a scale close to Realme's status bar. Android's own `level` is stricter
     * (−106 dBm on 5G is 1 bar for Android, 3 on the phone's status bar).
     */
    private fun bars(ss: SignalStrength?): Pair<Int, Int?> {
        ss ?: return -1 to null
        val cell = ss.cellSignalStrengths.firstOrNull { it is CellSignalStrengthNr && it.ssRsrp != Int.MAX_VALUE }
            ?: ss.cellSignalStrengths.firstOrNull { it is CellSignalStrengthLte && it.rsrp != Int.MAX_VALUE }
            ?: return ss.level to null
        val dbm = when (cell) {
            is CellSignalStrengthNr -> cell.ssRsrp
            is CellSignalStrengthLte -> cell.rsrp
            else -> return ss.level to null
        }
        val n = when {
            dbm >= -100 -> 4
            dbm >= -110 -> 3
            dbm >= -118 -> 2
            dbm >= -128 -> 1
            else -> 0
        }
        return n to dbm
    }

    private fun netName(type: Int) = when (type) {
        TelephonyManager.NETWORK_TYPE_NR -> "5G"
        TelephonyManager.NETWORK_TYPE_LTE, TelephonyManager.NETWORK_TYPE_IWLAN -> "4G"
        TelephonyManager.NETWORK_TYPE_HSPAP, TelephonyManager.NETWORK_TYPE_HSPA, TelephonyManager.NETWORK_TYPE_HSDPA,
        TelephonyManager.NETWORK_TYPE_HSUPA, TelephonyManager.NETWORK_TYPE_UMTS -> "3G"
        TelephonyManager.NETWORK_TYPE_EDGE, TelephonyManager.NETWORK_TYPE_GPRS -> "2G"
        else -> ""
    }
}
