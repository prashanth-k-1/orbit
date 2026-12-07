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
     * Real download speed, measured all the time while [keepGoing] is true. Like fast.com / speedtest.net it
     * downloads over 6 connections at once (one connection alone often gets only part of a 5G line's speed —
     * that's why 9.21 showed much less than Chrome). Downloads from Cloudflare's public speed-test server over
     * the phone's current internet (hotspot = mobile data, else Wi-Fi). Every ¼ s [live] gets the true speed
     * of the last 2 seconds (bytes really received ÷ time) and the total data used. Nothing about you is sent.
     * Uses data continuously (fast 5G can use a few hundred MB a minute).
     */
    fun stream(keepGoing: () -> Boolean, live: (mbps: Double, usedBytes: Long) -> Unit) {
        val total = java.util.concurrent.atomic.AtomicLong(0)
        val workers = (1..6).map {
            Thread {
                val buf = ByteArray(64 * 1024)
                while (keepGoing()) {
                    runCatching {
                        val c = java.net.URL("https://speed.cloudflare.com/__down?bytes=50000000").openConnection() as java.net.HttpURLConnection
                        c.connectTimeout = 5000; c.readTimeout = 5000; c.useCaches = false
                        try {
                            c.inputStream.use { input ->
                                while (keepGoing()) { val n = input.read(buf); if (n < 0) break; total.addAndGet(n.toLong()) }
                            }
                        } finally { c.disconnect() }
                    }.onFailure { runCatching { Thread.sleep(1000) } }
                }
            }.apply { isDaemon = true; start() }
        }
        val window = ArrayDeque<Pair<Long, Long>>()   // (time, total bytes) samples for the last 2 s
        while (keepGoing()) {
            val now = android.os.SystemClock.elapsedRealtime(); val bytes = total.get()
            window.addLast(now to bytes)
            while (window.size > 1 && now - window.first().first > 2000) window.removeFirst()
            val (t0, b0) = window.first()
            live(if (now > t0) (bytes - b0) * 8 / 1000.0 / (now - t0) else 0.0, bytes)
            runCatching { Thread.sleep(250) }
        }
        workers.forEach { runCatching { it.join(6000) } }
    }

    /** What the phone's internet goes through right now: "Wi-Fi", or the mobile type ("5G"/"4G"). */
    fun via(ctx: Context, net: String): String = runCatching {
        val cm = ctx.getSystemService(android.net.ConnectivityManager::class.java)
        val c = cm.getNetworkCapabilities(cm.activeNetwork)
        if (c?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) == true) "Wi-Fi" else net.ifEmpty { "mobile" }
    }.getOrDefault("")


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

                Row(Modifier.fillMaxWidth().padding(top = 24.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    Meter(Modifier.weight(1f), "Mobile${if (now.net.isNotEmpty()) " · ${now.net}" else ""}",
                        now.cellDbm, SignalFinder.cellWord(now.cellDbm), cellFraction(now.cellDbm))
                    Meter(Modifier.weight(1f), now.wifiName ?: "Wi-Fi",
                        now.wifiDbm, SignalFinder.wifiWord(now.wifiDbm), wifiFraction(now.wifiDbm))
                }
                SpeedGauge(speed, reading, via, Modifier.fillMaxWidth().padding(top = 16.dp))
                Text("Data used: ${String.format(java.util.Locale.US, "%.0f", usedMb)} MB", fontSize = 12.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(top = 12.dp))
            }
        }
    }

    /** Speedometer (shown in KB/s · MB/s like Chrome): 0–62 MB/s on a log-like scale, the arc follows the live reading; a pulsing dot while reading. */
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
                    val bps = mbps * 1_000_000 / 8                      // bytes per second, like Chrome shows
                    val (num, unit) = when {
                        bps < 1_000_000 -> "${(bps / 1_000).toInt()}" to "KB/s"
                        bps < 10_000_000 -> String.format(java.util.Locale.US, "%.1f", bps / 1_000_000) to "MB/s"
                        else -> "${(bps / 1_000_000).toInt()}" to "MB/s"
                    }
                    Text(num, fontSize = 40.sp, fontWeight = FontWeight.SemiBold)
                    Text("$unit${if (via.isNotEmpty()) " · $via" else ""}", fontSize = 12.sp,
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
    private fun Meter(modifier: Modifier, title: String, dbm: Int?, word: String, f: Float) {
        Column(modifier.clip(RoundedCornerShape(16.dp)).background(MaterialTheme.colorScheme.surfaceVariant).padding(16.dp)) {
            Text(title, fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
            Text(dbm?.toString() ?: "—", fontSize = 34.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(top = 6.dp))
            Text(if (dbm != null) "dBm · $word" else word, fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            Box(Modifier.fillMaxWidth().padding(top = 12.dp).height(6.dp).clip(RoundedCornerShape(3.dp))
                .background(MaterialTheme.colorScheme.background)) {
                Box(Modifier.fillMaxWidth(f).fillMaxHeight().clip(RoundedCornerShape(3.dp)).background(color(f)))
            }
        }
    }
}
