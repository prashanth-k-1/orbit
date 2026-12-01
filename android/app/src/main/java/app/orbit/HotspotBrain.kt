package app.orbit

import android.content.Context
import android.net.wifi.WifiManager
import android.telephony.TelephonyManager

/** Reads the hotspot and signal state for the Mac. (Switching the hotspot from the Mac was removed
 *  Nov 25: Android only allows it with Developer options or by tapping the screen.) */
object HotspotBrain {
    private lateinit var app: Context

    fun init(ctx: Context) { app = ctx.applicationContext }

    fun isHotspotOn(): Boolean = runCatching {
        val wm = app.getSystemService(WifiManager::class.java)
        wm.javaClass.getMethod("isWifiApEnabled").invoke(wm) as Boolean
    }.getOrDefault(false)

    /** 0 (none) … 4 (excellent), or -1 if unknown. */
    fun cellLevel(): Int = runCatching {
        app.getSystemService(TelephonyManager::class.java).signalStrength?.level ?: -1
    }.getOrDefault(-1)
}
