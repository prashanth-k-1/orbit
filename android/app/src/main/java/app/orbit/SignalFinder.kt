package app.orbit

import android.content.Context
import android.net.wifi.WifiManager
import android.os.Bundle
import android.telephony.SubscriptionManager
import android.telephony.TelephonyManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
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
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject

/**
 * Signal finder: walk around the home, save spots by name, see which has the best mobile (5G/4G) and Wi-Fi
 * signal. The phone can't know which room it's in, so you name each spot. Saved on the phone; the list is
 * also sent to the Mac (`signal_spots`).
 */
object SignalFinder {
    data class Reading(val cellDbm: Int?, val bars: Int, val net: String, val wifiDbm: Int?, val wifiName: String?)
    data class Spot(val name: String, val cellDbm: Int?, val net: String, val wifiDbm: Int?, val at: Long)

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

    private fun prefs(ctx: Context) = ctx.getSharedPreferences("signal", Context.MODE_PRIVATE)

    fun spots(ctx: Context): List<Spot> = runCatching {
        val a = JSONArray(prefs(ctx).getString("spots", "[]"))
        (0 until a.length()).map { i -> a.getJSONObject(i).let { o ->
            Spot(o.getString("name"), o.optInt("cell").takeIf { o.has("cell") }, o.optString("net"),
                o.optInt("wifi").takeIf { o.has("wifi") }, o.optLong("at"))
        } }
    }.getOrDefault(emptyList())

    private fun save(ctx: Context, list: List<Spot>) {
        prefs(ctx).edit().putString("spots", JSONArray(list.map { it.json() }).toString()).apply()
        OrbitLink.send(message(ctx))
    }

    /** A spot with the same name is replaced (measure the same room again). */
    fun add(ctx: Context, spot: Spot) = save(ctx, spots(ctx).filter { !it.name.equals(spot.name, true) } + spot)
    fun remove(ctx: Context, name: String) = save(ctx, spots(ctx).filter { it.name != name })
    fun clear(ctx: Context) = save(ctx, emptyList())

    fun bestCell(list: List<Spot>) = list.filter { it.cellDbm != null }.maxByOrNull { it.cellDbm!! }
    fun bestWifi(list: List<Spot>) = list.filter { it.wifiDbm != null }.maxByOrNull { it.wifiDbm!! }

    private fun Spot.json() = JSONObject().put("name", name).put("net", net).put("at", at).apply {
        cellDbm?.let { put("cell", it) }; wifiDbm?.let { put("wifi", it) }
    }

    fun message(ctx: Context): JSONObject =
        JSONObject().put("t", "signal_spots").put("spots", JSONArray(spots(ctx).map { it.json() }))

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
        setContent { OrbitTheme { Screen() } }
    }

    @Composable
    private fun Screen() {
        var now by remember { mutableStateOf(SignalFinder.read(this)) }
        var spots by remember { mutableStateOf(SignalFinder.spots(this)) }
        var measuring by remember { mutableStateOf(false) }
        var naming by remember { mutableStateOf<SignalFinder.Reading?>(null) }
        LaunchedEffect(Unit) { while (true) { now = SignalFinder.read(this@SignalFinderActivity); delay(1000) } }
        // Measure for 6 s and average, so one odd reading doesn't decide.
        LaunchedEffect(measuring) {
            if (!measuring) return@LaunchedEffect
            val rs = (1..6).map { delay(1000); SignalFinder.read(this@SignalFinderActivity) }
            fun avg(v: List<Int>) = if (v.isEmpty()) null else v.average().toInt()
            naming = SignalFinder.Reading(avg(rs.mapNotNull { it.cellDbm }), rs.last().bars,
                rs.mapNotNull { it.net.ifEmpty { null } }.lastOrNull() ?: "", avg(rs.mapNotNull { it.wifiDbm }), rs.last().wifiName)
            measuring = false
        }
        val bestCell = SignalFinder.bestCell(spots)
        val bestWifi = SignalFinder.bestWifi(spots)

        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp)
                .padding(top = 56.dp, bottom = 32.dp)) {
                Text("Signal finder", fontSize = 28.sp, fontWeight = FontWeight.SemiBold)
                Text("Walk to a spot, hold still, tap Save spot. The best ones are marked.",
                    fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(top = 4.dp))

                Row(Modifier.fillMaxWidth().padding(top = 24.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    Meter(Modifier.weight(1f), "Mobile${if (now.net.isNotEmpty()) " · ${now.net}" else ""}",
                        now.cellDbm, SignalFinder.cellWord(now.cellDbm), cellFraction(now.cellDbm))
                    Meter(Modifier.weight(1f), now.wifiName ?: "Wi-Fi",
                        now.wifiDbm, SignalFinder.wifiWord(now.wifiDbm), wifiFraction(now.wifiDbm))
                }

                Button(onClick = { measuring = true }, enabled = !measuring,
                    modifier = Modifier.fillMaxWidth().padding(top = 20.dp).height(52.dp), shape = RoundedCornerShape(14.dp)) {
                    Text(if (measuring) "Measuring… hold still" else "Save spot", fontSize = 16.sp)
                }

                if (spots.isNotEmpty()) {
                    Row(Modifier.fillMaxWidth().padding(top = 32.dp, bottom = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text("Spots", fontSize = 13.sp, fontWeight = FontWeight.Medium, color = MaterialTheme.colorScheme.primary,
                            modifier = Modifier.weight(1f))
                        Text("Clear", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant,
                            modifier = Modifier.clickable { SignalFinder.clear(this@SignalFinderActivity); spots = emptyList() })
                    }
                    spots.sortedByDescending { it.cellDbm ?: -999 }.forEach { s ->
                        SpotRow(s, s == bestCell, s == bestWifi) {
                            SignalFinder.remove(this@SignalFinderActivity, s.name); spots = SignalFinder.spots(this@SignalFinderActivity)
                        }
                    }
                }
            }
        }

        naming?.let { r ->
            var name by remember { mutableStateOf("") }
            AlertDialog(
                onDismissRequest = { naming = null },
                title = { Text("Name this spot") },
                text = {
                    Column {
                        Text("Mobile ${r.cellDbm?.let { "$it dBm" } ?: "—"} · Wi-Fi ${r.wifiDbm?.let { "$it dBm" } ?: "—"}",
                            fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        OutlinedTextField(name, { name = it }, singleLine = true, placeholder = { Text("Bedroom window") },
                            modifier = Modifier.padding(top = 12.dp))
                    }
                },
                confirmButton = {
                    TextButton(onClick = {
                        val n = name.trim().ifEmpty { "Spot ${spots.size + 1}" }
                        SignalFinder.add(this@SignalFinderActivity,
                            SignalFinder.Spot(n, r.cellDbm, r.net, r.wifiDbm, System.currentTimeMillis()))
                        spots = SignalFinder.spots(this@SignalFinderActivity); naming = null
                    }) { Text("Save") }
                },
                dismissButton = { TextButton(onClick = { naming = null }) { Text("Cancel") } },
            )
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

    @Composable
    private fun SpotRow(s: SignalFinder.Spot, bestCell: Boolean, bestWifi: Boolean, onDelete: () -> Unit) {
        Row(Modifier.fillMaxWidth().padding(vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(s.name, fontSize = 16.sp)
                    if (bestCell) Badge("Best mobile", Color(0xFF087AFF))
                    if (bestWifi) Badge("Best Wi-Fi", Color(0xFF30D158))
                }
                Text("Mobile ${s.cellDbm?.let { "$it dBm${if (s.net.isNotEmpty()) " ${s.net}" else ""}" } ?: "—"}  ·  " +
                    "Wi-Fi ${s.wifiDbm?.let { "$it dBm" } ?: "—"}", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Text("✕", fontSize = 16.sp, color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.clickable(onClick = onDelete).padding(8.dp))
        }
    }

    @Composable
    private fun Badge(text: String, c: Color) {
        Text(text, fontSize = 11.sp, color = Color.White, modifier = Modifier.padding(start = 8.dp)
            .clip(RoundedCornerShape(6.dp)).background(c).padding(horizontal = 6.dp, vertical = 2.dp))
    }
}
