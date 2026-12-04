package app.orbit

import android.content.Context
import android.net.wifi.WifiManager
import android.os.Bundle
import android.telephony.SubscriptionManager
import android.telephony.TelephonyManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.animation.core.animateFloat
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.withContext
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject

/**
 * Signal finder: walk around the home with the screen open. It shows the mobile (5G/4G) and Wi-Fi signal live,
 * tests the real speed by itself whenever the signal changes (you moved), and keeps the best signal and top
 * speed seen, saying when you're standing at the best spot. The best is sent to the Mac (`signal_best`).
 */
object SignalFinder {
    /** cellMbps = Android's own estimate for the mobile link; wifiMbps = the Wi-Fi link speed. No data used. */
    data class Reading(val cellDbm: Int?, val bars: Int, val net: String, val wifiDbm: Int?, val wifiName: String?,
                       val cellMbps: Int? = null, val wifiMbps: Int? = null)
    /** The best seen while walking around: strongest signal and top real speed (via "5G"/"4G"/"Wi-Fi"). */
    data class Best(val cellDbm: Int? = null, val net: String = "", val wifiDbm: Int? = null,
                    val mbps: Double? = null, val via: String = "", val at: Long = 0)

    fun read(ctx: Context): Reading {
        var cell: Int? = null; var bars = -1; var net = ""
        runCatching {
            val sub = SubscriptionManager.getDefaultDataSubscriptionId()
            val base = ctx.getSystemService(TelephonyManager::class.java)
            val tm = if (sub >= 0) base.createForSubscriptionId(sub) else base
            val (b, d) = PhoneInfo.bars(tm.signalStrength)
            bars = b; cell = d; net = PhoneInfo.netName(tm.dataNetworkType)
        }
        var wifi: Int? = null; var ssid: String? = null
        runCatching {
            val wm = ctx.applicationContext.getSystemService(WifiManager::class.java)
            @Suppress("DEPRECATION") val info = wm.connectionInfo
            if (info != null && info.networkId != -1 && info.rssi > -127) {
                wifi = info.rssi
                ssid = info.ssid?.trim('"')?.takeIf { it.isNotBlank() && it != "<unknown ssid>" }
            }
        }
        var cellMbps: Int? = null; var wifiMbps: Int? = null
        runCatching {
            val cm = ctx.getSystemService(android.net.ConnectivityManager::class.java)
            @Suppress("DEPRECATION") for (n in cm.allNetworks) {
                val c = cm.getNetworkCapabilities(n) ?: continue
                val kbps = c.linkDownstreamBandwidthKbps.takeIf { it > 0 } ?: continue
                if (c.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR)) cellMbps = kbps / 1000
            }
        }
        runCatching {
            val wm = ctx.applicationContext.getSystemService(WifiManager::class.java)
            @Suppress("DEPRECATION") val info = wm.connectionInfo
            if (wifi != null) wifiMbps = (info.rxLinkSpeedMbps.takeIf { it > 0 } ?: info.linkSpeed).takeIf { it > 0 }
        }
        return Reading(cell, bars, net, wifi, ssid, cellMbps, wifiMbps)
    }

    private fun prefs(ctx: Context) = ctx.getSharedPreferences("signal", Context.MODE_PRIVATE)

    fun lastBest(ctx: Context): Best = runCatching {
        val o = JSONObject(prefs(ctx).getString("best", "{}")!!)
        Best(o.optInt("cell").takeIf { o.has("cell") }, o.optString("net"), o.optInt("wifi").takeIf { o.has("wifi") },
            o.optDouble("mbps").takeIf { o.has("mbps") }, o.optString("via"), o.optLong("at"))
    }.getOrDefault(Best())

    fun saveBest(ctx: Context, b: Best) {
        prefs(ctx).edit().putString("best", b.json().toString()).apply()
        OrbitLink.send(message(ctx))
    }

    private fun Best.json() = JSONObject().put("net", net).put("via", via).put("at", at).apply {
        cellDbm?.let { put("cell", it) }; wifiDbm?.let { put("wifi", it) }; mbps?.let { put("mbps", it) }
    }

    fun message(ctx: Context): JSONObject = JSONObject().put("t", "signal_best").put("best", lastBest(ctx).json())

    /**
     * Real download speed over the phone's current internet (hotspot = mobile data, else Wi-Fi): downloads
     * from Cloudflare's public speed-test server, 4 MB at most (≤5 s) and returns the fastest speed (¼-second steps)
     * in Mbps; [live] gets each step for the gauge. Nothing about you is sent. Uses up to 4 MB of data per test.
     */
    fun speedTest(live: (Double) -> Unit = {}): Double? = runCatching {
        val c = java.net.URL("https://speed.cloudflare.com/__down?bytes=4000000").openConnection() as java.net.HttpURLConnection
        c.connectTimeout = 5000; c.readTimeout = 5000
        c.inputStream.use { input ->
            val buf = ByteArray(64 * 1024)
            val start = android.os.SystemClock.elapsedRealtime()
            var windowStart = start; var windowBytes = 0L; var best = 0.0; var total = 0L
            while (true) {
                val n = input.read(buf); if (n < 0) break
                windowBytes += n; total += n
                val now = android.os.SystemClock.elapsedRealtime()
                if (now - windowStart >= 250) {
                    val cur = windowBytes * 8 / 1000.0 / (now - windowStart)
                    live(cur)
                    if (now - start >= 500) best = maxOf(best, cur)   // skip the slow start
                    windowStart = now; windowBytes = 0
                }
                if (now - start > 5000) break
            }
            val now = android.os.SystemClock.elapsedRealtime()
            if (best == 0.0 && now > start) best = total * 8 / 1000.0 / (now - start)   // finished in under 1 s
            c.disconnect()
            Math.round(best * 10) / 10.0
        }
    }.getOrNull()

    /** What the phone's internet goes through right now: "Wi-Fi", or the mobile type ("5G"/"4G"). */
    fun via(ctx: Context, net: String): String = runCatching {
        val cm = ctx.getSystemService(android.net.ConnectivityManager::class.java)
        val c = cm.getNetworkCapabilities(cm.activeNetwork)
        if (c?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) == true) "Wi-Fi" else net.ifEmpty { "mobile" }
    }.getOrDefault("")

    fun mbps(v: Double?) = v?.let { if (it >= 10) "${it.toInt()} Mbps" else "$it Mbps" } ?: "—"

    /** Plain words for a mobile signal (RSRP) / Wi-Fi signal. */
    fun cellWord(dbm: Int?) = when {
        dbm == null -> "No signal"
        dbm >= -90 -> "Excellent"; dbm >= -100 -> "Good"; dbm >= -110 -> "Fair"; else -> "Weak"
    }
    fun wifiWord(dbm: Int?) = when {
        dbm == null -> "Not on Wi-Fi"
        dbm >= -55 -> "Excellent"; dbm >= -67 -> "Good"; dbm >= -75 -> "Fair"; else -> "Weak"
    }
}


class SignalFinderActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        CrashLog.install(this)
        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        setContent { OrbitTheme { Screen() } }
    }

    @Composable
    private fun Screen() {
        val ctx = this
        var now by remember { mutableStateOf(SignalFinder.read(ctx)) }
        var best by remember { mutableStateOf(SignalFinder.Best()) }
        var speed by remember { mutableStateOf<Double?>(null) }     // latest real speed
        var via by remember { mutableStateOf("") }
        var testing by remember { mutableStateOf(false) }
        var usedMb by remember { mutableStateOf(0) }
        var live by remember { mutableStateOf(0.0) }      // the gauge

        // Live signal every second; the best signal is remembered as you walk.
        LaunchedEffect(Unit) {
            while (true) {
                val r = SignalFinder.read(ctx); now = r
                val c = r.cellDbm; val w = r.wifiDbm
                if (c != null && (best.cellDbm == null || c > best.cellDbm!!)) best = best.copy(cellDbm = c, net = r.net, at = System.currentTimeMillis())
                if (w != null && (best.wifiDbm == null || w > best.wifiDbm!!)) best = best.copy(wifiDbm = w, at = System.currentTimeMillis())
                delay(1000)
            }
        }
        // Real speed: tested by itself when the signal changed by 3 dB or more (you moved), at most every 5 s,
        // and every 15 s while you stand still. 4 MB at most per test.
        LaunchedEffect(Unit) {
            var lastSig: Int? = null; var lastAt = 0L
            while (true) {
                val sig = now.wifiDbm.takeIf { SignalFinder.via(ctx, now.net) == "Wi-Fi" } ?: now.cellDbm
                val t = android.os.SystemClock.elapsedRealtime()
                val moved = lastSig == null || sig == null || kotlin.math.abs(sig - lastSig!!) >= 3
                if ((moved && t - lastAt >= 5000) || t - lastAt >= 15_000) {
                    testing = true
                    val v = SignalFinder.via(ctx, now.net)
                    val m = withContext(kotlinx.coroutines.Dispatchers.IO) { SignalFinder.speedTest { live = it } }
                    live = m ?: 0.0
                    testing = false; lastSig = sig; lastAt = android.os.SystemClock.elapsedRealtime(); usedMb += 4
                    if (m != null) {
                        speed = m; via = v
                        if (best.mbps == null || m > best.mbps!!) best = best.copy(mbps = m, via = v, at = System.currentTimeMillis())
                    }
                }
                delay(1000)
            }
        }
        // Keep the best for the Mac (sent when it changes, a few seconds apart).
        LaunchedEffect(best) { delay(3000); if (best.at > 0) SignalFinder.saveBest(ctx, best) }

        val atBestCell = now.cellDbm != null && best.cellDbm != null && now.cellDbm!! >= best.cellDbm!! - 2
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp)
                .padding(top = 56.dp, bottom = 32.dp)) {
                Text("Signal finder", fontSize = 28.sp, fontWeight = FontWeight.SemiBold)
                Text("Walk slowly around your home. Orbit tests by itself and remembers the best.",
                    fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(top = 4.dp))

                Row(Modifier.fillMaxWidth().padding(top = 24.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    Meter(Modifier.weight(1f), "Mobile${if (now.net.isNotEmpty()) " · ${now.net}" else ""}",
                        now.cellDbm, SignalFinder.cellWord(now.cellDbm), cellFraction(now.cellDbm),
                        if (via != "Wi-Fi" && speed != null) "${SignalFinder.mbps(speed)} now" else now.cellMbps?.let { "~$it Mbps" })
                    Meter(Modifier.weight(1f), now.wifiName ?: "Wi-Fi",
                        now.wifiDbm, SignalFinder.wifiWord(now.wifiDbm), wifiFraction(now.wifiDbm),
                        if (via == "Wi-Fi" && speed != null) "${SignalFinder.mbps(speed)} now" else now.wifiMbps?.let { "link $it Mbps" })
                }
                SpeedGauge(live, testing, via, Modifier.fillMaxWidth().padding(top = 16.dp))

                Column(Modifier.fillMaxWidth().padding(top = 16.dp).clip(RoundedCornerShape(16.dp))
                    .background(MaterialTheme.colorScheme.surfaceVariant).padding(16.dp)) {
                    Text("Best found", fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Text("Max speed ${SignalFinder.mbps(best.mbps)}${if (best.mbps != null && best.via.isNotEmpty()) " · ${best.via}" else ""}",
                        fontSize = 22.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(top = 4.dp))
                    Text("Mobile ${best.cellDbm?.let { "$it dBm${if (best.net.isNotEmpty()) " ${best.net}" else ""}" } ?: "—"}  ·  " +
                        "Wi-Fi ${best.wifiDbm?.let { "$it dBm" } ?: "—"}", fontSize = 13.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(top = 2.dp))
                    if (atBestCell) Text("You're at the best spot", fontSize = 14.sp, fontWeight = FontWeight.Medium,
                        color = Color(0xFF30D158), modifier = Modifier.padding(top = 8.dp))
                }
                Text("About ${usedMb} MB of data used for speed tests", fontSize = 12.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(top = 12.dp))
            }
        }
    }

    /** Speedometer: 0–500 Mbps on a log-like scale, the arc follows the live reading; a pulsing dot while reading. */
    @Composable
    private fun SpeedGauge(mbps: Double, reading: Boolean, via: String, modifier: Modifier) {
        val target = (kotlin.math.ln(1 + mbps) / kotlin.math.ln(501.0)).toFloat().coerceIn(0f, 1f)
        val f by androidx.compose.animation.core.animateFloatAsState(target,
            androidx.compose.animation.core.tween(240), label = "gauge")
        val pulse = androidx.compose.animation.core.rememberInfiniteTransition(label = "pulse")
        val a by pulse.animateFloat(0.25f, 1f, androidx.compose.animation.core.infiniteRepeatable(
            androidx.compose.animation.core.tween(600), androidx.compose.animation.core.RepeatMode.Reverse), label = "dot")
        val track = MaterialTheme.colorScheme.surfaceVariant
        val accent = Color(0xFF087AFF)
        Column(modifier.clip(RoundedCornerShape(16.dp)).background(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.5f))
            .padding(16.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            Box(Modifier.size(220.dp, 130.dp), contentAlignment = Alignment.BottomCenter) {
                androidx.compose.foundation.Canvas(Modifier.size(220.dp, 220.dp).align(Alignment.TopCenter)) {
                    val stroke = androidx.compose.ui.graphics.drawscope.Stroke(width = 16.dp.toPx(),
                        cap = androidx.compose.ui.graphics.StrokeCap.Round)
                    val inset = 8.dp.toPx()
                    val sz = androidx.compose.ui.geometry.Size(size.width - 2 * inset, size.height - 2 * inset)
                    val tl = androidx.compose.ui.geometry.Offset(inset, inset)
                    drawArc(track, 180f, 180f, false, tl, sz, style = stroke)
                    drawArc(accent, 180f, 180f * f, false, tl, sz, style = stroke)
                }
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(if (mbps >= 10) "${mbps.toInt()}" else String.format(java.util.Locale.US, "%.1f", mbps),
                        fontSize = 40.sp, fontWeight = FontWeight.SemiBold)
                    Text("Mbps${if (via.isNotEmpty()) " · $via" else ""}", fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            Row(Modifier.padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.size(8.dp).clip(RoundedCornerShape(4.dp))
                    .background(if (reading) Color(0xFF30D158).copy(alpha = a) else MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.4f)))
                Text(if (reading) "Reading…" else "Move to test again", fontSize = 12.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(start = 6.dp))
            }
        }
    }

    private fun cellFraction(d: Int?) = d?.let { ((it + 125) / 45f).coerceIn(0f, 1f) } ?: 0f   // −125 … −80 dBm
    private fun wifiFraction(d: Int?) = d?.let { ((it + 90) / 50f).coerceIn(0f, 1f) } ?: 0f    // −90 … −40 dBm

    private fun color(f: Float) = when {
        f >= 0.66f -> Color(0xFF30D158); f >= 0.4f -> Color(0xFF087AFF); f >= 0.2f -> Color(0xFFFF9F0A); else -> Color(0xFFFF453A)
    }

    @Composable
    private fun Meter(modifier: Modifier, title: String, dbm: Int?, word: String, f: Float, speed: String?) {
        Column(modifier.clip(RoundedCornerShape(16.dp)).background(MaterialTheme.colorScheme.surfaceVariant).padding(16.dp)) {
            Text(title, fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
            Text(dbm?.toString() ?: "—", fontSize = 34.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(top = 6.dp))
            Text(if (dbm != null) "dBm · $word" else word, fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            Text(speed ?: " ", fontSize = 13.sp, fontWeight = FontWeight.Medium, modifier = Modifier.padding(top = 4.dp))
            Box(Modifier.fillMaxWidth().padding(top = 10.dp).height(6.dp).clip(RoundedCornerShape(3.dp))
                .background(MaterialTheme.colorScheme.background)) {
                Box(Modifier.fillMaxWidth(f).fillMaxHeight().clip(RoundedCornerShape(3.dp)).background(color(f)))
            }
        }
    }
}
