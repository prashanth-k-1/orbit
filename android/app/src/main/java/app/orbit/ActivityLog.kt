package app.orbit

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** What the Mac did on this phone, newest first (last 100 entries, stored on the phone). */
object ActivityLog {
    data class Entry(val time: Long, val text: String)

    val entries = MutableStateFlow<List<Entry>>(emptyList())
    private var loaded = false

    private fun prefs(ctx: Context) = ctx.getSharedPreferences("orbit_activity", Context.MODE_PRIVATE)

    fun load(ctx: Context) {
        if (loaded) return
        loaded = true
        val arr = runCatching { JSONArray(prefs(ctx).getString("log", "[]")) }.getOrDefault(JSONArray())
        entries.value = (0 until arr.length()).mapNotNull { i ->
            arr.optJSONObject(i)?.let { Entry(it.optLong("t"), it.optString("x")) }
        }
    }

    @Synchronized
    fun add(ctx: Context, text: String) {
        load(ctx)
        val list = (listOf(Entry(System.currentTimeMillis(), text)) + entries.value).take(100)
        entries.value = list
        val arr = JSONArray()
        list.forEach { arr.put(JSONObject().put("t", it.time).put("x", it.text)) }
        prefs(ctx).edit().putString("log", arr.toString()).apply()
    }

    fun format(e: Entry): String =
        SimpleDateFormat("d MMM, HH:mm", Locale.getDefault()).format(Date(e.time))
}
