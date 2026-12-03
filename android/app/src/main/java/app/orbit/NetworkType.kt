package app.orbit

import android.app.Notification
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.service.quicksettings.TileService

/**
 * Network type (5G only / 4G only …): Android lets only system apps change it, so Orbit opens Android's
 * hidden "Phone info" screen — the same one Force LTE opens. Pick "NR only" (= 5G only) under
 * "Set preferred network type". Nothing is tapped for you.
 */
object NetworkType {
    private val screens = listOf(
        ComponentName("com.android.phone", "com.android.phone.settings.RadioInfo"),   // Android 11+
        ComponentName("com.android.settings", "com.android.settings.RadioInfo"),      // older phones
    )

    fun intent(ctx: Context): Intent? = screens.firstNotNullOfOrNull { c ->
        Intent().setComponent(c).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            .takeIf { it.resolveActivity(ctx.packageManager) != null }
    }

    /** Opens the screen. Returns false if this phone doesn't have it (or blocks it). */
    fun open(ctx: Context): Boolean {
        val i = intent(ctx) ?: return false
        return runCatching { ctx.startActivity(i) }.isSuccess
    }

    /** Asked from the Mac: open it right away if the phone is unlocked and in use, else a notification. */
    fun fromMac(app: Context) {
        val km = app.getSystemService(android.app.KeyguardManager::class.java)
        val pm = app.getSystemService(android.os.PowerManager::class.java)
        if (pm.isInteractive && !km.isKeyguardLocked && open(ClipWatcher.instance ?: app)) {
            OrbitLink.diag("network type: opened Phone info (from Mac)"); return
        }
        val i = intent(app)
        if (i == null) { OrbitLink.diag("network type: this phone has no Phone info screen"); return }
        OrbitLink.diag("network type: notification (phone locked or busy)")
        val pi = PendingIntent.getActivity(app, 4636, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        Notify.post(app, 4636, Notification.Builder(app, Notify.CH_FILES)
            .setSmallIcon(R.drawable.ic_orbit)
            .setContentTitle("Network type")
            .setContentText("Tap, then choose NR only (5G only)")
            .setContentIntent(pi)
            .setAutoCancel(true)
            .build())
    }
}

/** Quick Settings tile "Network type": opens the Phone info screen. */
class NetTileService : TileService() {
    override fun onClick() {
        val i = NetworkType.intent(this) ?: return
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 4636, i, PendingIntent.FLAG_IMMUTABLE))
        } else {
            @Suppress("DEPRECATION") startActivityAndCollapse(i)
        }
    }
}
