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
 * Signal finder: walk around the home with the screen open. It shows the mobile (5G/4G) and Wi-Fi signal live
 * and measures the real download speed all the time (only while the screen is open and in front).
 */
object SignalFinder {
    data class Reading(val cellDbm: Int?, val bars: Int, val net: String, val wifiDbm: Int?, val wifiName: String?)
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
        return Reading(cell, bars, net, wifi, ssid)
    }

    /**
     * Real download speed, measured all the time while [keepGoing] is true: downloads from Cloudflare's public
     * speed-test server back to back over the phone's current internet (hotspot = mobile data, else Wi-Fi).
     * Every ¼ s [live] gets the true speed of the last 1 second (bytes really received ÷ time) and the total
     * data used. Nothing about you is sent. Uses data continuously (fast 5G can use 100+ MB a minute).
     */
    fun stream(keepGoing: () -> Boolean, live: (mbps: Double, usedBytes: Long) -> Unit) {
        val window = ArrayDeque<Pair<Long, Int>>()   // (time, bytes) for the last second
        var used = 0L
        var lastReport = 0L
        val buf = ByteArray(64 * 1024)
        while (keepGoing()) {
            runCatching {
                val c = java.net.URL("https://speed.cloudflare.com/__down?bytes=50000000").openConnection() as java.net.HttpURLConnection
                c.connectTimeout = 5000; c.readTimeout = 5000; c.useCaches = false
                try {
                    c.inputStream.use { input ->
                        while (keepGoing()) {
                            val n = input.read(buf); if (n < 0) break
                            val now = android.os.SystemClock.elapsedRealtime()
                            used += n; window.addLast(now to n)
                            while (window.isNotEmpty() && now - window.first().first > 1000) window.removeFirst()
                            if (now - lastReport >= 250) {
                                lastReport = now
                                val span = maxOf(250L, now - window.first().first)
                                live(window.sumOf { it.second.toLong() } * 8 / 1000.0 / span, used)
                            }
                        }
                    }
                } finally { c.disconnect() }
            }.onFailure {
                live(0.0, used)                       // no internet right now: show 0, try again
                Thread.sleep(1000)
            }
        }
    }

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
        var speed by remember { mutableStateOf(0.0) }
        var usedMb by remember { mutableStateOf(0.0) }
        var reading by remember { mutableStateOf(false) }
        var via by remember { mutableStateOf("") }
        val resumed = lifecycle.currentStateFlow.collectAsState().value.isAtLeast(androidx.lifecycle.Lifecycle.State.RESUMED)

        LaunchedEffect(Unit) {
            while (true) { now = SignalFinder.read(ctx); via = SignalFinder.via(ctx, now.net); delay(1000) }
        }
        // Speed: measured all the time while this screen is in front; stops when you leave it.
        LaunchedEffect(resumed) {
            if (!resumed) { reading = false; return@LaunchedEffect }
            reading = true
            val job = coroutineContext[kotlinx.coroutines.Job]
            withContext(kotlinx.coroutines.Dispatchers.IO) {
                SignalFinder.stream({ job?.isActive == true }) { m, used ->
                    speed = m; usedMb = used / 1_000_000.0
                }
            }
        }

        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp)
                .padding(top = 56.dp, bottom = 32.dp)) {
                Text("Signal finder", fontSize = 28.sp, fontWeight = FontWeight.SemiBold)
                Text("Walk slowly around your home and watch the signal and speed.",
                    fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(top = 4.dp))

                val onWifi = via == "Wi-Fi"
                Row(Modifier.fillMaxWidth().padding(top = 24.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    Meter(Modifier.weight(1f), "Mobile${if (now.net.isNotEmpty()) " · ${now.net}" else ""}",
                        now.cellDbm, SignalFinder.cellWord(now.cellDbm), cellFraction(now.cellDbm),
                        if (!onWifi && reading) SignalFinder.mbps(speed) else null)
                    Meter(Modifier.weight(1f), now.wifiName ?: "Wi-Fi",
                        now.wifiDbm, SignalFinder.wifiWord(now.wifiDbm), wifiFraction(now.wifiDbm),
                        if (onWifi && reading) SignalFinder.mbps(speed) else null)
                }
                SpeedGauge(speed, reading, via, Modifier.fillMaxWidth().padding(top = 16.dp))
                Text("Data used: ${String.format(java.util.Locale.US, "%.0f", usedMb)} MB", fontSize = 12.sp,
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
                Text(if (reading) "Reading live" else "Paused", fontSize = 12.sp,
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
