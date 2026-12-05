package app.orbit

import android.app.usage.NetworkStats
import android.app.usage.NetworkStatsManager
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.TrafficStats
import android.os.BatteryManager
import android.os.Build
import android.os.Process
import android.os.SystemClock
import java.util.Calendar

/**
 * A one-off report (asked by the Mac, `usage_report`) sent to the Mac log as "[phone] usage: …" lines:
 * battery health and drain, Orbit's own CPU time and data, and per-app data and screen time today.
 * Android doesn't let a normal app read the battery % per app (that's only in the phone's Settings › Battery).
 * Needs Usage access (already given for banking apps) for the per-app parts.
 */
object UsageReport {
    fun send(ctx: Context) {
        val app = ctx.applicationContext
        fun out(s: String) = OrbitLink.diag("usage: $s")
        runCatching { battery(app, ::out) }.onFailure { out("battery: $it") }
        runCatching { orbit(app, ::out) }.onFailure { out("orbit: $it") }
        runCatching { data(app, ::out) }.onFailure { out("data: $it") }
        runCatching { screen(app, ::out) }.onFailure { out("screen time: $it") }
        out("— end of report —")
    }

    private fun startOfDay() = Calendar.getInstance().apply {
        set(Calendar.HOUR_OF_DAY, 0); set(Calendar.MINUTE, 0); set(Calendar.SECOND, 0); set(Calendar.MILLISECOND, 0)
    }.timeInMillis

    private fun battery(ctx: Context, out: (String) -> Unit) {
        val i = ctx.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) ?: return
        val bm = ctx.getSystemService(BatteryManager::class.java)
        val level = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
        val plugged = i.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0
        val temp = i.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, 0) / 10.0
        val volt = i.getIntExtra(BatteryManager.EXTRA_VOLTAGE, 0)
        val health = when (i.getIntExtra(BatteryManager.EXTRA_HEALTH, 0)) {
            BatteryManager.BATTERY_HEALTH_GOOD -> "good"; BatteryManager.BATTERY_HEALTH_OVERHEAT -> "overheating"
            BatteryManager.BATTERY_HEALTH_DEAD -> "dead"; BatteryManager.BATTERY_HEALTH_COLD -> "cold"
            BatteryManager.BATTERY_HEALTH_OVER_VOLTAGE -> "over voltage"; else -> "unknown"
        }
        val cycles = if (Build.VERSION.SDK_INT >= 34) i.getIntExtra(BatteryManager.EXTRA_CYCLE_COUNT, -1) else -1
        val nowUa = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CURRENT_NOW)
        val counter = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CHARGE_COUNTER)   // µAh left
        val fullMah = if (counter > 0 && level > 0) counter / 10 / level else -1           // estimated full capacity
        // Some phones report mA instead of µA; a phone draws 50–5000 mA, so pick the scale that fits.
        val ma = kotlin.math.abs(nowUa).let { if (it > 20_000) it / 1000 else it }
        out("battery ${level}%${if (plugged) " (charging)" else ""} · health $health · ${temp}°C · ${volt} mV" +
            (if (cycles >= 0) " · $cycles charge cycles" else "") +
            (if (fullMah > 0) " · holds about $fullMah mAh when full (new: 5000)" else ""))
        out("battery drain right now: ${ma} mA${if (plugged) " (charging)" else ""}" +
            (if (!plugged && ma > 0 && counter > 0) " → about ${"%.1f".format(counter / 1000.0 / ma)} h left at this rate" else ""))
    }

    private fun orbit(ctx: Context, out: (String) -> Unit) {
        val upMs = SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime()
        val cpuMs = Process.getElapsedCpuTime()
        val uid = Process.myUid()
        val rx = TrafficStats.getUidRxBytes(uid); val tx = TrafficStats.getUidTxBytes(uid)
        out("Orbit running ${fmtDur(upMs)} since its last start · used the CPU for ${fmtDur(cpuMs)} " +
            "(${"%.2f".format(cpuMs * 100.0 / maxOf(1, upMs))}% of the time)")
        if (rx >= 0) out("Orbit network since the phone was switched on: ↓ ${mb(rx)} ↑ ${mb(tx)} (Wi-Fi to the Mac + mobile)")
        if (Build.VERSION.SDK_INT >= 29) {
            val us = ctx.getSystemService(UsageStatsManager::class.java)
            us.queryAndAggregateUsageStats(startOfDay(), System.currentTimeMillis())[ctx.packageName]?.let {
                out("Orbit today: screen open ${fmtDur(it.totalTimeVisible)} · background service ${fmtDur(it.totalTimeForegroundServiceUsed)}")
            }
        }
    }

    private fun data(ctx: Context, out: (String) -> Unit) {
        val nsm = ctx.getSystemService(NetworkStatsManager::class.java)
        val pm = ctx.packageManager
        val from = startOfDay(); val to = System.currentTimeMillis()
        for ((type, name) in listOf(ConnectivityManager.TYPE_MOBILE to "Mobile data", ConnectivityManager.TYPE_WIFI to "Wi-Fi")) {
            val per = HashMap<Int, Long>()
            nsm.querySummary(type, null, from, to).use { st ->
                val b = NetworkStats.Bucket()
                while (st.hasNextBucket()) { st.getNextBucket(b); per[b.uid] = (per[b.uid] ?: 0L) + b.rxBytes + b.txBytes }
            }
            val total = per.values.sum()
            val top = per.entries.sortedByDescending { it.value }.take(8)
                .joinToString(" · ") { "${label(pm, it.key)} ${mb(it.value)}" }
            out("$name today: ${mb(total)} total — $top")
            per[Process.myUid()]?.let { out("  Orbit's own $name today: ${mb(it)}") }
        }
    }

    private fun screen(ctx: Context, out: (String) -> Unit) {
        val us = ctx.getSystemService(UsageStatsManager::class.java)
        val pm = ctx.packageManager
        val top = us.queryAndAggregateUsageStats(startOfDay(), System.currentTimeMillis()).values
            .filter { it.totalTimeInForeground > 60_000 }.sortedByDescending { it.totalTimeInForeground }.take(10)
        out("screen time today: " + top.joinToString(" · ") {
            "${runCatching { pm.getApplicationLabel(pm.getApplicationInfo(it.packageName, 0)) }.getOrDefault(it.packageName)} ${fmtDur(it.totalTimeInForeground)}"
        })
    }

    private fun label(pm: android.content.pm.PackageManager, uid: Int): String = when (uid) {
        NetworkStats.Bucket.UID_TETHERING -> "Hotspot (your Mac etc.)"
        NetworkStats.Bucket.UID_REMOVED -> "removed apps"
        Process.SYSTEM_UID, 0 -> "Android system"
        else -> pm.getPackagesForUid(uid)?.firstOrNull()?.let { p ->
            runCatching { pm.getApplicationLabel(pm.getApplicationInfo(p, 0)).toString() }.getOrDefault(p)
        } ?: "uid $uid"
    }

    private fun mb(b: Long) = if (b >= 1_000_000_000) "%.2f GB".format(b / 1e9) else "%.0f MB".format(b / 1e6)
    private fun fmtDur(ms: Long): String {
        val m = ms / 60_000; return if (m >= 60) "${m / 60} h ${m % 60} min" else if (m > 0) "$m min" else "${ms / 1000} s"
    }
}
