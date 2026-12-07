package app.orbit

import android.Manifest
import android.accessibilityservice.AccessibilityService
import android.app.AppOpsManager
import android.app.PendingIntent
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import android.provider.Settings
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.view.accessibility.AccessibilityEvent
import org.json.JSONObject

/**
 * Payment mode (Nov 30, no helper): banking / UPI apps (YONO SBI, BHIM, …) refuse to work while any
 * accessibility service is on. Orbit switches only its OWN accessibility service off while you use
 * one of them, and back on when you leave. Other accessibility services are never touched.
 *
 * Automatic (nothing to tap):
 *  - Start: Orbit's accessibility service sees you tap a banking app's icon (home screen, app drawer,
 *    recents, its notification) and switches itself off right away (`disableSelf`), before the bank
 *    app has finished starting. If the bank app opens some other way, it switches off as soon as the
 *    bank app's window appears (may be a moment late).
 *  - End: with Usage access, Orbit sees which app is in front and switches back on 20 s after you
 *    leave the bank app. Without Usage access: when the screen turns off, or after 15 minutes.
 *  - Back on uses WRITE_SECURE_SETTINGS (granted Nov 17, kept with Developer options off).
 * Manual: phone tile "Payment mode", Mac switch, `orbitmac://pay/on|off`.
 * Link: `pay_mode {on, minutes}` / `pay_query` → `pay_state {ok, on, until, auto, usage}`.
 */
object PayMode {
    private const val PREFS = "orbit_pay"
    private const val ID_RESTORE = 4
    private const val LEAVE_MS = 20_000L
    private val main = Handler(Looper.getMainLooper())
    private val restore = Runnable { appCtx?.let { off(it, why = "time's up") } }
    @Volatile private var appCtx: Context? = null

    /** Banking / UPI apps known to refuse while an accessibility service is on. */
    private val KNOWN = setOf(
        "com.sbi.lotusintouch",      // YONO SBI
        "com.sbi.SBIFreedomPlus",    // YONO Lite SBI
        "com.sbi.upi",               // BHIM SBI Pay
        "in.org.npci.upiapp",        // BHIM
        "com.infrasoft.uboi",        // Union Bank (Vyom / Union ease)
        "com.naviapp",               // Navi (Dec 1: "Accessibility permission detected" notification)
        "com.phonepe.app",           // PhonePe
        "net.one97.paytm",           // Paytm
        "com.google.android.apps.nbu.paisa.user", // Google Pay
        "com.dreamplug.androidapp",  // CRED
        "com.mobikwik_new",          // MobiKwik
        "com.freecharge.android",    // Freecharge
        "in.amazon.mShop.android.shopping.upi",
        "com.snapwork.hdfc",         // HDFC Bank
        "com.csam.icici.bank.imobile", // ICICI iMobile
        "com.axis.mobile",           // Axis Mobile
        "com.msf.kbank.mobile",      // Kotak
        "com.bob.bobworld",          // Bank of Baroda
        "com.canarabank.mobility",   // Canara ai1
        "com.pnb.pnbone",            // PNB ONE
        "com.idbibank.abhay_card",   // IDBI
        "com.nextbillion.groww",     // Groww
        "com.zerodha.kite3",         // Kite
        "com.creditcard.onecard",    // OneCard (Dec 2: wouldn't open while Orbit was on)
    )

    /** Apps Orbit learned by itself: they showed an "accessibility detected" warning (kept on the phone). */
    @Volatile private var learned: Set<String>? = null

    private fun learnedSet(): Set<String> = learned ?: (appCtx?.let { prefs(it).getStringSet("learned", emptySet())!!.toSet() }
        ?: emptySet()).also { if (appCtx != null) learned = it }

    private val WARNING = Regex("accessibility", RegexOption.IGNORE_CASE)
    private val WARNING2 = Regex("detect|disable|turn off|security|risk|not allowed|unsafe", RegexOption.IGNORE_CASE)

    /**
     * Any text an app shows (notification or its own screen). If it's an "accessibility detected" warning,
     * that app is added to the banking list, so next time Orbit switches off before it can check.
     * Returns true when [pkg] was newly learned.
     */
    fun learnFrom(ctx: Context, pkg: String, text: String): Boolean {
        if (pkg.isEmpty() || pkg == ctx.packageName || isBank(pkg)) return false
        if (pkg == "com.android.settings" || pkg == "com.android.systemui" || pkg.startsWith("com.oplus") ||
            pkg.startsWith("com.coloros") || pkg.startsWith("com.google.android.permissioncontroller")) return false
        if (!WARNING.containsMatchIn(text) || !WARNING2.containsMatchIn(text)) return false
        val app = ctx.applicationContext; appCtx = app
        val now = learnedSet() + pkg
        learned = now
        prefs(app).edit().putStringSet("learned", now).apply()
        labelsAt = 0   // rebuild the icon-name list with it
        val name = runCatching { app.packageManager.getApplicationLabel(app.packageManager.getApplicationInfo(pkg, 0)).toString() }.getOrDefault(pkg)
        OrbitLink.diag("payment mode: learned $name ($pkg) — it warned about accessibility; next time Orbit switches off for it")
        ActivityLog.add(app, "Payment mode will also cover $name")
        return true
    }

    private fun component(ctx: Context) = ComponentName(ctx, ClipWatcher::class.java).flattenToString()
    private fun prefs(ctx: Context) = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun allowed(ctx: Context) =
        ctx.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS) == PackageManager.PERMISSION_GRANTED

    /** End time in ms, or 0 when payment mode is off. */
    fun until(ctx: Context): Long = prefs(ctx).getLong("until", 0)
    fun isOn(ctx: Context) = until(ctx) > 0
    private fun isAuto(ctx: Context) = prefs(ctx).getBoolean("auto", false)

    // ---------------- Which apps are banking apps ----------------

    @Volatile private var labels: Map<String, String> = emptyMap()   // lower-case label → package
    @Volatile private var labelsAt = 0L

    /** KNOWN apps plus anything installed that looks like a bank / UPI app (package name). */
    fun isBank(pkg: String): Boolean {
        if (pkg in KNOWN || pkg in learnedSet()) return true
        val p = pkg.lowercase()
        return p.contains(".sbi") || p.contains("upi") || p.contains("bank") || p.contains("creditcard")
    }

    @Volatile private var home: String? = null

    /** Home screen, app drawer, recents and the notification shade: where app icons get tapped. */
    private fun isLauncher(ctx: Context, pkg: String): Boolean {
        val h = home ?: runCatching {
            ctx.packageManager.resolveActivity(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME), 0)
                ?.activityInfo?.packageName
        }.getOrNull().orEmpty().also { home = it }
        return pkg == h || pkg == "com.android.systemui" || "launcher" in pkg ||
            pkg.startsWith("com.oplus") || pkg.startsWith("com.coloros")
    }

    private fun bankLabels(ctx: Context): Map<String, String> {
        val now = SystemClock.elapsedRealtime()
        if (labels.isNotEmpty() && now - labelsAt < 10 * 60_000) return labels
        val pm = ctx.packageManager
        labels = runCatching {
            pm.getInstalledApplications(0).filter { isBank(it.packageName) }
                .associate { pm.getApplicationLabel(it).toString().trim().lowercase() to it.packageName }
                .filterKeys { it.length >= 3 }
        }.getOrDefault(emptyMap())
        labelsAt = now
        OrbitLink.diag("payment mode: banking apps on this phone: ${labels.keys.joinToString(", ").ifEmpty { "none found" }}")
        return labels
    }

    /**
     * Called by Orbit's accessibility service for every event, before anything else.
     * Returns true when it switched itself off for a banking app.
     */
    fun watch(service: AccessibilityService, e: AccessibilityEvent): Boolean {
        val pkg = e.packageName?.toString().orEmpty()
        if (pkg.isEmpty() || pkg == service.packageName) return false
        val bank: String? = when (e.eventType) {
            // A tap on a banking app's icon / recents card / notification (in the launcher or system UI).
            AccessibilityEvent.TYPE_VIEW_CLICKED -> if (!isLauncher(service, pkg)) null else {
                val words = buildList {
                    e.text?.forEach { t -> t?.let { add(it.toString()) } }   // entries can be null (crash Dec 7)
                    e.contentDescription?.let { add(it.toString()) }
                    // Some launchers (ColorOS) put the app's name only on the tapped view or its children.
                    runCatching { e.source }.getOrNull()?.let { addNodeText(it, this, depth = 2) }
                }.map { it.trim().lowercase() }.filter { it.isNotEmpty() }.distinct()
                val map = bankLabels(service)
                val hit = words.firstNotNullOfOrNull { w -> map[w] ?: map.entries.firstOrNull { w.startsWith(it.key) }?.value }
                if (hit == null) noteMiss(pkg, words)
                hit
            }
            // Opened some other way (a link, another app's Pay button): its window just appeared.
            // Or an app we didn't know just showed an "accessibility detected" warning: learn it and step aside now.
            AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> pkg.takeIf { isBank(it) } ?: pkg.takeIf {
                val words = buildList {
                    e.text?.forEach { t -> t?.let { add(it.toString()) } }   // entries can be null (crash Dec 7)
                    e.contentDescription?.let { add(it.toString()) }
                    runCatching { e.source }.getOrNull()?.let { addNodeText(it, this, depth = 3) }
                }.joinToString(" ")
                learnFrom(service, it, words)
            }
            else -> null
        } ?: return false
        if (!allowed(service)) {
            // Without the one-time computer step Orbit can still step aside; switching back on then
            // takes one tap on the "Turn Orbit's accessibility back on" notification.
            OrbitLink.diag("payment mode: $bank opening; no secure-settings grant, so coming back will need one tap")
        }
        val app = service.applicationContext; appCtx = app
        prefs(app).edit().putLong("until", System.currentTimeMillis() + 60 * 60_000L)
            .putBoolean("auto", true).putString("bank", bank).apply()
        OrbitLink.diag("payment mode on (auto): $bank ${if (e.eventType == AccessibilityEvent.TYPE_VIEW_CLICKED) "tapped" else "opened"}")
        ActivityLog.add(app, "Payment mode on for ${labels.entries.firstOrNull { it.value == bank }?.key ?: bank}")
        service.disableSelf()   // instant; Android removes Orbit from the accessibility list
        afterStart(app)
        return true
    }

    private fun addNodeText(n: android.view.accessibility.AccessibilityNodeInfo, out: MutableList<String>, depth: Int) {
        n.text?.let { out.add(it.toString()) }
        n.contentDescription?.let { out.add(it.toString()) }
        if (depth > 0) for (i in 0 until minOf(n.childCount, 6)) n.getChild(i)?.let { addNodeText(it, out, depth - 1) }
    }

    /** Troubleshooting (Dec 1): a tap on the home screen that didn't match a banking app. At most one line per 5 s. */
    private var lastMiss = 0L
    private fun noteMiss(pkg: String, words: List<String>) {
        val now = SystemClock.elapsedRealtime()
        if (now - lastMiss < 5000) return
        lastMiss = now
        // The notification shade shows message text: never log it, only the launcher's app names.
        val what = if (pkg == "com.android.systemui") "(notification shade or quick settings)"
            else words.take(4).joinToString(" | ") { it.take(30) }.ifEmpty { "(no text)" }
        OrbitLink.diag("payment mode: home-screen tap in $pkg didn't match a banking app: $what")
    }

    // ---------------- On / off ----------------

    private fun list(ctx: Context): String =
        Settings.Secure.getString(ctx.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES).orEmpty()

    /** Manual: switches Orbit's accessibility service off for [minutes]. Returns an error, or null. */
    @Synchronized
    fun on(ctx: Context, minutes: Int = 15): String? {
        val app = ctx.applicationContext; appCtx = app
        if (!allowed(app)) {
            // No secure-settings grant: the service can still switch itself off.
            val svc = ClipWatcher.instance ?: return "Orbit's accessibility is already off"
            prefs(app).edit().putLong("until", System.currentTimeMillis() + minutes.coerceIn(1, 60) * 60_000L)
                .putBoolean("auto", false).apply()
            svc.disableSelf()
            ActivityLog.add(app, "Payment mode on ($minutes min)")
            afterStart(app)
            return null
        }
        val me = component(app)
        val kept = list(app).split(":").filter { it.isNotEmpty() && !it.equals(me, ignoreCase = true) }
        val ok = runCatching {
            Settings.Secure.putString(app.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, kept.joinToString(":"))
        }.isSuccess
        if (!ok) return "The phone refused"
        prefs(app).edit().putLong("until", System.currentTimeMillis() + minutes.coerceIn(1, 60) * 60_000L)
            .putBoolean("auto", false).apply()
        ActivityLog.add(app, "Payment mode on ($minutes min)")
        OrbitLink.diag("payment mode on for $minutes min (Orbit's accessibility off)")
        afterStart(app)
        return null
    }

    private fun afterStart(app: Context) {
        main.removeCallbacks(restore)
        main.postDelayed(restore, (until(app) - System.currentTimeMillis()).coerceAtLeast(1000))
        Notify.cancel(app, ID_RESTORE)
        if (isAuto(app)) startLeaveWatch(app)
        sendState(app)
        PayTileService.refresh(app)
    }

    /** Puts Orbit's accessibility service back on. */
    @Synchronized
    fun off(ctx: Context, why: String = "turned off"): String? {
        val app = ctx.applicationContext; appCtx = app
        main.removeCallbacks(restore)
        main.removeCallbacks(leaveWatch)
        if (!isOn(app) && ClipWatcher.instance != null) return null
        prefs(app).edit().putLong("until", 0).putBoolean("auto", false).apply()
        val me = component(app)
        val cur = list(app).split(":").filter { it.isNotEmpty() }
        val ok = runCatching {
            if (cur.none { it.equals(me, ignoreCase = true) })
                Settings.Secure.putString(app.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, (cur + me).joinToString(":"))
            // The master switch too, or the service stays listed but doesn't run.
            Settings.Secure.putInt(app.contentResolver, Settings.Secure.ACCESSIBILITY_ENABLED, 1)
        }.isSuccess
        ActivityLog.add(app, "Payment mode off")
        OrbitLink.diag("payment mode off ($why)${if (ok) "" else ": couldn't switch accessibility back on"}")
        sendState(app)
        PayTileService.refresh(app)
        // ColorOS sometimes lists it without starting it: check, and ask for one tap only if needed.
        main.postDelayed({
            if (!isOn(app) && ClipWatcher.instance == null) {
                OrbitLink.diag("payment mode: accessibility didn't come back, asking on the phone")
                val pi = PendingIntent.getActivity(app, ID_RESTORE,
                    Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                    PendingIntent.FLAG_IMMUTABLE)
                Notify.post(app, ID_RESTORE, android.app.Notification.Builder(app, Notify.CH_FILES)
                    .setSmallIcon(R.drawable.ic_orbit)
                    .setContentTitle("Turn Orbit's accessibility back on")
                    .setContentText("Payment mode ended. Tap, then Orbit → on.")
                    .setContentIntent(pi)
                    .setAutoCancel(true)
                    .build())
            }
        }, 3000)
        return if (ok) null else "Couldn't switch Orbit's accessibility back on"
    }

    // ---------------- Watchdog (Dec 1, 9.9): keep copy detection running ----------------

    private var lastRevive = 0L

    /**
     * Called every 30 s by OrbitService. If Orbit's accessibility service isn't running and payment mode
     * is off, the phone stopped it (ColorOS sometimes does, e.g. after a restore or memory clean-up):
     * put it back. Without the secure-settings grant, one notification asks for the tap.
     */
    fun keepAlive(ctx: Context) {
        val app = ctx.applicationContext; appCtx = app
        if (isOn(app) || ClipWatcher.instance != null) return
        val now = System.currentTimeMillis()
        if (now - lastRevive < 120_000) return
        lastRevive = now
        if (!allowed(app)) {
            OrbitLink.diag("accessibility: Orbit's service is off (copy to Mac won't work), asking on the phone")
            restoreNotice(app); return
        }
        val me = component(app)
        val others = list(app).split(":").filter { it.isNotEmpty() && !it.equals(me, ignoreCase = true) }
        runCatching {
            val r = app.contentResolver
            // Listed but not running: take it out and put it back so Android starts it again.
            Settings.Secure.putString(r, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, others.joinToString(":"))
            Settings.Secure.putString(r, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, (others + me).joinToString(":"))
            Settings.Secure.putInt(r, Settings.Secure.ACCESSIBILITY_ENABLED, 1)
        }.onFailure { OrbitLink.diag("accessibility: couldn't switch it back on: ${it.message}") }
        main.postDelayed({
            if (ClipWatcher.instance != null) OrbitLink.diag("accessibility: Orbit's service was stopped by the phone, switched it back on")
            else { OrbitLink.diag("accessibility: still off after switching it on, asking on the phone"); restoreNotice(app) }
        }, 3000)
    }

    private fun restoreNotice(app: Context) {
        val pi = PendingIntent.getActivity(app, ID_RESTORE,
            Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_IMMUTABLE)
        Notify.post(app, ID_RESTORE, android.app.Notification.Builder(app, Notify.CH_FILES)
            .setSmallIcon(R.drawable.ic_orbit)
            .setContentTitle("Turn Orbit's accessibility back on")
            .setContentText("Needed for copying to the Mac. Tap, then Orbit → on.")
            .setContentIntent(pi)
            .setAutoCancel(true)
            .build())
    }

    // ---------------- Automatic end: you left the banking app ----------------

    fun hasUsageAccess(ctx: Context): Boolean = runCatching {
        val ops = ctx.getSystemService(AppOpsManager::class.java)
        ops.unsafeCheckOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), ctx.packageName) == AppOpsManager.MODE_ALLOWED
    }.getOrDefault(false)

    private var front = ""
    private var leftAt = 0L
    private var lastQuery = 0L

    private val leaveWatch = object : Runnable {
        override fun run() {
            val app = appCtx ?: return
            if (!isOn(app) || !isAuto(app)) return
            val screenOn = app.getSystemService(PowerManager::class.java).isInteractive
            if (!hasUsageAccess(app)) {
                // No Usage access: finish when the screen goes off.
                if (!screenOn) { off(app, why = "screen off"); return }
                main.postDelayed(this, 5000); return
            }
            if (screenOn) {
                val now = System.currentTimeMillis()
                runCatching {
                    val ev = app.getSystemService(UsageStatsManager::class.java).queryEvents(maxOf(lastQuery, now - 15_000), now)
                    val e = UsageEvents.Event()
                    while (ev.getNextEvent(e)) {
                        if (e.eventType == UsageEvents.Event.ACTIVITY_RESUMED) front = e.packageName
                    }
                }
                lastQuery = now
                val inBank = front.isEmpty() || isBank(front) || front == app.packageName ||
                    front == "com.android.systemui" || front.contains("permissioncontroller")
                if (inBank) leftAt = 0
                else if (leftAt == 0L) leftAt = now
                else if (now - leftAt >= LEAVE_MS) { off(app, why = "left the banking app for $front"); return }
            }
            main.postDelayed(this, if (screenOn) 2000 else 10_000)
        }
    }

    private fun startLeaveWatch(app: Context) {
        front = ""; leftAt = 0; lastQuery = System.currentTimeMillis() - 5000
        main.removeCallbacks(leaveWatch)
        main.postDelayed(leaveWatch, 2000)
    }

    /** On service start: finish a payment mode whose time ran out while Orbit wasn't running. */
    fun check(ctx: Context) {
        val app = ctx.applicationContext; appCtx = app
        val end = until(app)
        if (end <= 0) return
        val left = end - System.currentTimeMillis()
        if (left <= 0) off(app, why = "time ran out while Orbit was stopped")
        else {
            main.removeCallbacks(restore); main.postDelayed(restore, left)
            if (isAuto(app)) startLeaveWatch(app)
        }
    }

    fun state(ctx: Context): JSONObject = JSONObject().put("t", "pay_state")
        .put("ok", allowed(ctx)).put("on", isOn(ctx)).put("until", until(ctx))
        .put("auto", isAuto(ctx)).put("usage", hasUsageAccess(ctx))

    fun sendState(ctx: Context) { if (OrbitLink.isConnected) OrbitLink.send(state(ctx)) }
}

/** Quick-settings tile "Payment mode" (manual, rarely needed): tap = off for 15 min; tap again = back on. */
class PayTileService : TileService() {
    companion object {
        fun refresh(ctx: Context) {
            runCatching { TileService.requestListeningState(ctx, ComponentName(ctx, PayTileService::class.java)) }
        }
    }

    private fun show() {
        val tile = qsTile ?: return
        val on = PayMode.isOn(this)
        tile.state = if (on) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        if (Build.VERSION.SDK_INT >= 29) {
            val left = (PayMode.until(this) - System.currentTimeMillis()) / 60_000 + 1
            tile.subtitle = if (on) "$left min left" else "Auto"
        }
        tile.updateTile()
    }

    override fun onStartListening() = show()

    override fun onClick() {
        if (PayMode.isOn(this)) PayMode.off(this) else PayMode.on(this)
        show()
    }
}
