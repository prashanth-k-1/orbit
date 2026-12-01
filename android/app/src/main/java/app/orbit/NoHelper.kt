package app.orbit

import android.annotation.SuppressLint
import android.content.Context
import android.location.LocationManager
import android.media.AudioManager
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSuggestion
import android.os.Build
import android.provider.Settings
import org.json.JSONArray
import org.json.JSONObject

/**
 * Phone switches a normal app may do (plus WRITE_SECURE_SETTINGS, granted once on Nov 17 and kept
 * even with Developer options off). No helper, no tapping the screen (owner, Nov 25).
 */
object Direct {
    /** Location on/off: Android's own call (needs WRITE_SECURE_SETTINGS), then the old setting. */
    fun location(ctx: Context, on: Boolean): String? {
        val lm = ctx.getSystemService(LocationManager::class.java)
        if (lm.isLocationEnabled == on) return null
        val way1 = runCatching {
            lm.javaClass.getMethod("setLocationEnabledForUser", Boolean::class.javaPrimitiveType, android.os.UserHandle::class.java)
                .invoke(lm, on, android.os.Process.myUserHandle())
        }
        Thread.sleep(400)
        if (lm.isLocationEnabled == on) { OrbitLink.diag("location ${if (on) "on" else "off"} (Android call): ok"); return null }
        val way2 = runCatching { Settings.Secure.putInt(ctx.contentResolver, "location_mode", if (on) 3 else 0) }
        Thread.sleep(600)
        val ok = lm.isLocationEnabled == on
        OrbitLink.diag("location ${if (on) "on" else "off"} (setting): ${if (ok) "ok" else "no (call: ${way1.exceptionOrNull()?.let { it.cause ?: it }}, setting: ${way2.exceptionOrNull() ?: "ignored"})"}")
        return if (ok) null else "not switched"
    }

    /** Ring / vibrate / silent. Silent needs "Do Not Disturb access" (Orbit has it with notification access). */
    fun ringer(ctx: Context, mode: String): String? {
        val audio = ctx.getSystemService(AudioManager::class.java)
        val want = when (mode) {
            "silent" -> AudioManager.RINGER_MODE_SILENT
            "vibrate" -> AudioManager.RINGER_MODE_VIBRATE
            else -> AudioManager.RINGER_MODE_NORMAL
        }
        runCatching { audio.ringerMode = want }.onFailure { return "Allow Do Not Disturb access for Orbit on the phone" }
        Thread.sleep(200)
        return if (audio.ringerMode == want) null else "The phone didn't switch the sound mode"
    }

    // ---- Wi-Fi networks ----

    @SuppressLint("MissingPermission")
    fun wifiList(ctx: Context): JSONObject {
        val wm = ctx.getSystemService(WifiManager::class.java)
        if (!wm.isWifiEnabled) return JSONObject().put("t", "wifi_list").put("networks", JSONArray()).put("err", "Wi-Fi is off on the phone")
        @Suppress("DEPRECATION") runCatching { wm.startScan() }   // throttled by Android; old results still come back
        Thread.sleep(1500)
        @Suppress("DEPRECATION")
        val current = runCatching { wm.connectionInfo?.ssid?.trim('"') }.getOrNull()?.takeIf { it.isNotEmpty() && it != "<unknown ssid>" }
        val best = LinkedHashMap<String, Pair<Int, String>>()
        val results = runCatching { wm.scanResults }.getOrElse {
            return JSONObject().put("t", "wifi_list").put("err", "Allow location for Orbit on the phone")
        }
        for (r in results) {
            @Suppress("DEPRECATION") val ssid = r.SSID?.takeIf { it.isNotEmpty() } ?: continue
            val c = r.capabilities.orEmpty()
            val sec = when {
                c.contains("SAE") -> "wpa3"; c.contains("PSK") -> "wpa2"; c.contains("OWE") -> "owe"
                c.contains("WEP") || c.contains("EAP") -> "other"; else -> "open"
            }
            val prev = best[ssid]
            if (prev == null || r.level > prev.first) best[ssid] = r.level to sec
        }
        val list = JSONArray()
        best.entries.sortedWith(compareByDescending<Map.Entry<String, Pair<Int, String>>> { it.key == current }.thenByDescending { it.value.first })
            .take(25).forEach { (ssid, v) ->
                list.put(JSONObject().put("ssid", ssid).put("rssi", v.first).put("sec", v.second)
                    .put("saved", ssid == current).put("connected", ssid == current))
            }
        return JSONObject().put("t", "wifi_list").put("networks", list)
    }

    /** Offers the network to Android ("suggestion"); the phone joins it by itself when it's in range. */
    fun joinWifi(ctx: Context, m: JSONObject): String? {
        val ssid = m.optString("ssid").takeIf { it.isNotEmpty() } ?: return "No network name"
        val pass = m.optString("pass")
        val b = WifiNetworkSuggestion.Builder().setSsid(ssid)
        when (m.optString("sec")) {
            "wpa3" -> b.setWpa3Passphrase(pass)
            "wpa2" -> b.setWpa2Passphrase(pass)
            "owe" -> if (Build.VERSION.SDK_INT >= 29) b.setIsEnhancedOpen(true)
            "open" -> {}
            else -> return "This kind of network can only be joined on the phone"
        }
        val wm = ctx.getSystemService(WifiManager::class.java)
        val sugg = b.build()
        runCatching { wm.removeNetworkSuggestions(listOf(sugg)) }
        val status = wm.addNetworkSuggestions(listOf(sugg))
        OrbitLink.diag("wifi join $ssid: suggestion status $status")
        return when (status) {
            WifiManager.STATUS_NETWORK_SUGGESTIONS_SUCCESS ->
                if (!wm.isWifiEnabled) "Saved. The phone joins it when its Wi-Fi is on" else null
            WifiManager.STATUS_NETWORK_SUGGESTIONS_ERROR_APP_DISALLOWED -> "Allow Orbit's Wi-Fi suggestions on the phone (Settings › Apps › Orbit)"
            else -> "The phone refused (code $status)"
        }
    }
}
