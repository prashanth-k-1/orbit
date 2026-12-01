package app.orbit

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationManager
import android.os.Build
import android.os.CancellationSignal
import org.json.JSONObject
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Find my phone: where the phone is right now (for the map on the Mac). */
@SuppressLint("MissingPermission")
object Locator {
    fun hasPermission(ctx: Context) =
        ctx.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED

    fun hasBackground(ctx: Context) = Build.VERSION.SDK_INT < 29 ||
        ctx.checkSelfPermission(Manifest.permission.ACCESS_BACKGROUND_LOCATION) == PackageManager.PERMISSION_GRANTED

    /** Blocking (run off the main thread). */
    fun locate(ctx: Context): JSONObject {
        val out = JSONObject().put("t", "location")
        if (!hasPermission(ctx)) return out.put("err", "Allow Location for Orbit on the phone (Find my phone in setup).")
        if (!hasBackground(ctx)) return out.put("err", "Set Orbit's location access to \"Allow all the time\" on the phone.")
        val lm = ctx.getSystemService(LocationManager::class.java)
        if (!lm.isLocationEnabled) return out.put("err", "Location is off on the phone.").put("off", true)

        val providers = listOf(
            if (Build.VERSION.SDK_INT >= 31) LocationManager.FUSED_PROVIDER else null,
            LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER,
        ).filterNotNull().filter { runCatching { lm.isProviderEnabled(it) }.getOrDefault(false) }

        var best: Location? = null
        // A fresh fix (up to ~20 s), falling back to the most recent known one.
        if (Build.VERSION.SDK_INT >= 30) {
            for (p in providers) {
                val done = CountDownLatch(1)
                var got: Location? = null
                val cancel = CancellationSignal()
                runCatching {
                    lm.getCurrentLocation(p, cancel, Executors.newSingleThreadExecutor()) { loc -> got = loc; done.countDown() }
                }.onFailure { done.countDown() }
                if (!done.await(20, TimeUnit.SECONDS)) cancel.cancel()
                if (got != null && (best == null || got!!.accuracy < best!!.accuracy)) best = got
                if (best != null && best!!.accuracy < 50) break
            }
        }
        if (best == null) {
            best = providers.mapNotNull { runCatching { lm.getLastKnownLocation(it) }.getOrNull() }.maxByOrNull { it.time }
        }
        val b = best ?: return out.put("err", "The phone couldn't find its location right now.")
        return out.put("lat", b.latitude).put("lon", b.longitude).put("acc", b.accuracy.toDouble())
            .put("time", b.time).put("provider", b.provider ?: "")
    }
}
