package app.orbit

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import java.io.File

/**
 * Finds out why Orbit stopped on the phone and tells the Mac's log (logs/orbit.log, "[phone] crash: …").
 * 1. Our own crashes: the error and where it happened, saved to a file and sent on the next start.
 * 2. Android's own record of how the app last ended (crash, "not responding", killed by the phone to save
 *    battery/memory) — this also covers stops that happened before this code existed.
 */
object CrashLog {
    @Volatile private var installed = false

    fun install(ctx: Context) {
        if (installed) return
        installed = true
        val file = File(ctx.applicationContext.filesDir, "crash.txt")
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { t, e ->
            runCatching {
                val trace = e.stackTraceToString().lines().take(30).joinToString("\n")
                file.writeText("${System.currentTimeMillis()}\nthread ${t.name}\n$trace")
            }
            previous?.uncaughtException(t, e)
        }
    }

    fun report(ctx: Context) {
        val app = ctx.applicationContext
        val file = File(app.filesDir, "crash.txt")
        runCatching {
            if (file.exists()) {
                val lines = file.readLines()
                val at = lines.firstOrNull()?.toLongOrNull()?.let { fmt(it) } ?: "?"
                OrbitLink.diag("crash: Orbit crashed at $at — ${lines.drop(1).take(14).joinToString(" | ") { it.trim() }}")
                file.delete()
            }
        }
        if (Build.VERSION.SDK_INT < 30) return
        runCatching {
            val prefs = app.getSharedPreferences("crashlog", Context.MODE_PRIVATE)
            val last = prefs.getLong("seen", 0L)
            val am = app.getSystemService(ActivityManager::class.java)
            val exits = am.getHistoricalProcessExitReasons(app.packageName, 0, 10).filter { it.timestamp > last }
            for (e in exits.reversed()) {
                if (e.reason == ApplicationExitInfo.REASON_USER_REQUESTED ||
                    e.reason == ApplicationExitInfo.REASON_PACKAGE_UPDATED) continue   // updates / force stop by you
                val anr = if (e.reason == ApplicationExitInfo.REASON_ANR)
                    runCatching { e.traceInputStream?.bufferedReader()?.useLines { s ->
                        s.dropWhile { !it.contains("\"main\"") }.take(12).joinToString(" | ") { it.trim() } } }.getOrNull()
                    else null
                OrbitLink.diag("crash: Orbit stopped at ${fmt(e.timestamp)} — ${reason(e.reason)}" +
                    (e.description?.let { " ($it)" } ?: "") + (anr?.let { " — $it" } ?: ""))
            }
            exits.maxOfOrNull { it.timestamp }?.let { prefs.edit().putLong("seen", it).apply() }
        }
    }

    private fun fmt(t: Long) = java.text.SimpleDateFormat("d MMM HH:mm:ss", java.util.Locale.US).format(java.util.Date(t))

    private fun reason(r: Int) = when (r) {
        ApplicationExitInfo.REASON_CRASH -> "crashed (app error)"
        ApplicationExitInfo.REASON_CRASH_NATIVE -> "crashed (native)"
        ApplicationExitInfo.REASON_ANR -> "not responding (froze)"
        ApplicationExitInfo.REASON_LOW_MEMORY -> "closed by the phone (low memory)"
        ApplicationExitInfo.REASON_SIGNALED -> "closed by the phone (killed)"
        ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "closed by the phone (used too much battery/CPU)"
        ApplicationExitInfo.REASON_DEPENDENCY_DIED -> "closed (a part it needs stopped)"
        ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "closed (a permission was changed)"
        ApplicationExitInfo.REASON_FREEZER -> "frozen by the phone"
        ApplicationExitInfo.REASON_INITIALIZATION_FAILURE -> "failed to start"
        ApplicationExitInfo.REASON_EXIT_SELF -> "closed itself"
        else -> "stopped (reason $r)"
    }
}
