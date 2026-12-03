package app.orbit

import android.app.Notification
import android.app.PendingIntent
import android.app.RemoteInput
import android.app.Service
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.util.concurrent.ConcurrentHashMap

/** Keeps the link to the Mac alive in the background. */
class OrbitService : Service() {
    companion object {
        const val ACTION_STOP_RING = "app.orbit.STOP_RING"

        fun start(ctx: Context) {
            ContextCompat.startForegroundService(ctx, Intent(ctx, OrbitService::class.java))
        }
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var lastLevel = -1
    private var lastCharging = false

    private val batteryReceiver = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            val level = i.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
            val scale = i.getIntExtra(BatteryManager.EXTRA_SCALE, 100)
            if (level < 0 || scale <= 0) return
            val pct = level * 100 / scale
            val status = i.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
            val charging = status == BatteryManager.BATTERY_STATUS_CHARGING || status == BatteryManager.BATTERY_STATUS_FULL
            if (pct != lastLevel || charging != lastCharging) {
                lastLevel = pct
                lastCharging = charging
                OrbitLink.sendStatus(pct, charging)
            }
        }
    }

    /** Screen off / on / unlocked → tell the Mac (a moment later, once the lock state settles). */
    private val lockReceiver = object : android.content.BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            if (i.action != Intent.ACTION_SCREEN_OFF) OrbitLink.checkAlive()
            // The phone can take a few seconds to actually lock after the screen goes off.
            val h = android.os.Handler(mainLooper)
            for (d in longArrayOf(400, 1500, 4000, 8000)) h.postDelayed({ OrbitLink.sendLockState(force = false) }, d)
        }
    }

    private val lockHandler by lazy { android.os.Handler(mainLooper) }

    /** Safety net (e.g. screen off by scrcpy, then the power button): check every 3 s, send only changes. */
    private val lockPoll = object : Runnable {
        private var ticks = 0
        override fun run() {
            if (!OrbitLink.sleeping) OrbitLink.sendLockState(force = false)
            if (++ticks % 10 == 0) PayMode.keepAlive(this@OrbitService)   // about every 30 s
            lockHandler.postDelayed(this, if (OrbitLink.sleeping) 30_000 else 3000)
        }
    }

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) { OrbitLink.nudge(); OrbitLink.checkAlive() }
        override fun onLost(network: Network) { OrbitLink.nudge(); OrbitLink.checkAlive() }
    }

    override fun onCreate() {
        super.onCreate()
        CrashLog.install(this)
        Notify.channels(this)
        ServiceCompat.startForeground(this, Notify.ID_SERVICE, Notify.service(this, "Starting…"),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)

        OrbitLink.start(this)
        CrashLog.report(this)
        BleLink.start(this)
        Screenshots.start(this)
        PayMode.check(this)
        ContextCompat.registerReceiver(this, batteryReceiver, IntentFilter(Intent.ACTION_BATTERY_CHANGED),
            ContextCompat.RECEIVER_NOT_EXPORTED)
        runCatching {
            getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(networkCallback)
        }
        ContextCompat.registerReceiver(this, lockReceiver, IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_OFF); addAction(Intent.ACTION_SCREEN_ON); addAction(Intent.ACTION_USER_PRESENT)
        }, ContextCompat.RECEIVER_NOT_EXPORTED)
        lockHandler.postDelayed(lockPoll, 3000)

        scope.launch {
            combine(OrbitLink.state, OrbitLink.macName) { s, name -> s to name }.collect { (s, name) ->
                val text = when (s) {
                    OrbitLink.State.CONNECTED -> "Connected to ${name ?: "Mac"}"
                    OrbitLink.State.SEARCHING -> "Looking for ${name ?: "your Mac"}…"
                    OrbitLink.State.UNPAIRED -> "Not paired"
                }
                Notify.post(this@OrbitService, Notify.ID_SERVICE,
                    Notify.service(this@OrbitService, text, s == OrbitLink.State.CONNECTED))
                ClipTileService.refresh(this@OrbitService)
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP_RING) Ringer.stop(this)
        OrbitLink.start(this)
        BleLink.start(this)
        Screenshots.start(this)
        return START_STICKY
    }

    override fun onDestroy() {
        scope.cancel()
        runCatching { unregisterReceiver(batteryReceiver) }
        runCatching { unregisterReceiver(lockReceiver) }
        lockHandler.removeCallbacks(lockPoll)
        runCatching { getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(networkCallback) }
        OrbitLink.stop()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}

/** Mirrors phone notifications to the Mac, and handles replies/dismissals coming back. */
class NotifListener : NotificationListenerService() {
    companion object {
        @Volatile private var instance: NotifListener? = null

        fun isEnabled(ctx: Context) =
            NotificationManagerCompat.getEnabledListenerPackages(ctx).contains(ctx.packageName)

        fun reply(key: String, text: String) { instance?.doReply(key, text) }
        fun dismiss(key: String) { instance?.let { runCatching { it.cancelNotification(key) } } }
    }

    private val sent = ConcurrentHashMap<String, Int>()

    override fun onListenerConnected() { instance = this; PhoneMedia.start(this) }
    override fun onListenerDisconnected() { instance = null; PhoneMedia.stop() }

    override fun onNotificationPosted(sbn: StatusBarNotification) {
        // A finance app warning "accessibility detected" → Payment mode covers it from now on.
        runCatching {
            val ex0 = sbn.notification.extras
            PayMode.learnFrom(this, sbn.packageName, listOfNotNull(ex0.getCharSequence(Notification.EXTRA_TITLE),
                ex0.getCharSequence(Notification.EXTRA_BIG_TEXT) ?: ex0.getCharSequence(Notification.EXTRA_TEXT)).joinToString(" "))
        }
        if (!OrbitLink.isConnected || !Store.forwardNotifications(this)) return
        if (sbn.packageName == packageName || sbn.isOngoing) return
        // SMS and calls come to the Mac directly (with reply / answer), so skip their app notifications.
        if (PhoneComms.hasPermissions(this) && (sbn.notification.category == Notification.CATEGORY_CALL
                || sbn.notification.category == Notification.CATEGORY_MISSED_CALL)) return
        // Texts: sent too (marked "sms"), because some phones (Realme) hide OTP texts from other apps.
        val isSms = sbn.packageName == android.provider.Telephony.Sms.getDefaultSmsPackage(this)
        val n = sbn.notification
        if (n.flags and Notification.FLAG_GROUP_SUMMARY != 0) return
        if (n.category == Notification.CATEGORY_TRANSPORT || n.category == Notification.CATEGORY_PROGRESS) return

        val ex = n.extras
        val title = ex.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val text = (ex.getCharSequence(Notification.EXTRA_BIG_TEXT)
            ?: ex.getCharSequence(Notification.EXTRA_TEXT))?.toString().orEmpty()
        if (title.isBlank() && text.isBlank()) return

        val hash = (title + "\u0000" + text).hashCode()
        if (sent[sbn.key] == hash) return   // same content re-posted
        sent[sbn.key] = hash

        // Texts: Android 15 / Realme hide one-time codes from notification readers ("content hidden"),
        // so read the real text from the phone's messages instead when we can.
        if (isSms) {
            val real = PhoneComms.latestInbox(this)
            if (real != null) {
                OrbitLink.diag("text: read from messages (notification ${if (text.contains("hidden", true)) "was hidden" else "ok"})")
                OrbitLink.send(JSONObject()
                    .put("t", "sms_new")
                    .put("address", real.first)
                    .put("name", PhoneComms.nameFor(this, real.first))
                    .put("body", real.second)
                    .put("date", System.currentTimeMillis()))
                return
            }
            // Second way: the copy Orbit's accessibility service saw.
            val hidden = text.contains("hidden", true)
            Thread {
                Thread.sleep(400)
                // No helper needed: the copy of the notification Orbit's accessibility service saw.
                ClipWatcher.instance?.recentText(sbn.packageName)?.let { (t2, x2) ->
                    if (x2.isNotEmpty() && !x2.contains("hidden", true) && x2 != text) {
                        OrbitLink.diag("text: read through accessibility")
                        OrbitLink.send(JSONObject().put("t", "notif").put("key", sbn.key).put("pkg", sbn.packageName)
                            .put("app", "Messages").put("title", t2.ifEmpty { title })
                            .put("text", x2.take(2000))
                            .put("canReply", replyAction(n) != null).put("sms", true))
                        return@Thread
                    }
                    OrbitLink.diag("text: accessibility shows ${if (x2.contains("hidden", true)) "it hidden too" else "the same text"}")
                } ?: OrbitLink.diag("text: accessibility didn't see this notification")
                if (!hidden) OrbitLink.send(JSONObject().put("t", "notif").put("key", sbn.key).put("pkg", sbn.packageName)
                    .put("app", "Messages").put("title", title).put("text", text.take(2000))
                    .put("canReply", replyAction(n) != null).put("sms", true))
            }.start()
            return
        }

        val app = runCatching {
            packageManager.getApplicationLabel(packageManager.getApplicationInfo(sbn.packageName, 0)).toString()
        }.getOrDefault(sbn.packageName)

        OrbitLink.send(JSONObject()
            .put("t", "notif")
            .put("key", sbn.key)
            .put("pkg", sbn.packageName)
            .put("app", app)
            .put("title", title)
            .put("text", text.take(2000))
            .put("canReply", replyAction(n) != null)
            .put("sms", isSms))
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification) {
        if (sent.remove(sbn.key) != null) {
            OrbitLink.send(JSONObject().put("t", "notif_removed").put("key", sbn.key))
        }
    }

    private fun replyAction(n: Notification): Notification.Action? =
        n.actions?.firstOrNull { a -> a.remoteInputs?.any { it.allowFreeFormInput } == true }

    private fun doReply(key: String, text: String) {
        val sbn = runCatching { activeNotifications }.getOrNull()?.firstOrNull { it.key == key } ?: return
        val action = replyAction(sbn.notification) ?: return
        val inputs = action.remoteInputs ?: return
        val results = Bundle().apply { inputs.forEach { putCharSequence(it.resultKey, text) } }
        val intent = Intent()
        RemoteInput.addResultsToIntent(inputs, intent, results)
        runCatching { action.actionIntent.send(this, 0, intent) }
    }
}

/** Quick Settings tile: send the current clipboard to the Mac. */
class ClipTileService : TileService() {
    companion object {
        fun refresh(ctx: Context) {
            runCatching {
                TileService.requestListeningState(ctx, ComponentName(ctx, ClipTileService::class.java))
            }
        }
    }

    override fun onStartListening() {
        qsTile?.apply {
            state = if (OrbitLink.isConnected) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
            updateTile()
        }
    }

    override fun onClick() {
        val intent = Intent(this, ClipboardActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 0, intent, PendingIntent.FLAG_IMMUTABLE))
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }
}


class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (Store.pairing(context) != null) {
            runCatching { OrbitService.start(context) }
        }
        if (intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            Notify.channels(context)
            Notify.post(context, Notify.ID_UPDATE, Notify.simple(context, "Orbit updated",
                "Version ${runCatching { context.packageManager.getPackageInfo(context.packageName, 0).versionName }.getOrNull() ?: ""} is installed"))
        }
    }
}
