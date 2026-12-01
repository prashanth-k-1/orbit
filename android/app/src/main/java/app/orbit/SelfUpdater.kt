package app.orbit

import android.app.Notification
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import java.io.File

/**
 * Installs an Orbit update that the Mac sent. The first update asks you to tap
 * "Update" once (that makes Orbit its own installer); after that, on Android 12+,
 * updates install silently.
 */
object SelfUpdater {
    fun install(ctx: Context, apk: File) {
        OrbitLink.diag("update: received ${apk.length() / 1024} KB from the Mac, installing")
        runCatching {
            val installer = ctx.packageManager.packageInstaller
            val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
            params.setAppPackageName(ctx.packageName)   // only ever installs Orbit itself
            params.setSize(apk.length())
            if (Build.VERSION.SDK_INT >= 31) {
                params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
            }
            val sessionId = installer.createSession(params)
            installer.openSession(sessionId).use { session ->
                apk.inputStream().use { input ->
                    session.openWrite("orbit.apk", 0, apk.length()).use { out ->
                        input.copyTo(out)
                        session.fsync(out)
                    }
                }
                val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                    (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
                val callback = PendingIntent.getBroadcast(ctx, sessionId,
                    Intent(ctx, InstallReceiver::class.java), flags)
                session.commit(callback.intentSender)
            }
        }.onFailure {
            OrbitLink.diag("update: couldn't start the install: ${it.message}")
            Notify.post(ctx, Notify.ID_UPDATE, Notify.simple(ctx, "Orbit update failed", it.message ?: "Couldn't install"))
        }
    }
}

class InstallReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                OrbitLink.diag("update: Android wants a tap (\"Orbit update ready\" notification)")
                @Suppress("DEPRECATION")
                val confirm = (if (Build.VERSION.SDK_INT >= 33)
                    intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                else intent.getParcelableExtra(Intent.EXTRA_INTENT)) ?: return
                confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                // Try to show the "Update?" screen right away; also leave a notification in case Android blocks it.
                runCatching { ctx.startActivity(confirm) }
                val pi = PendingIntent.getActivity(ctx, 9, confirm,
                    PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
                Notify.post(ctx, Notify.ID_UPDATE, Notification.Builder(ctx, Notify.CH_FILES)
                    .setSmallIcon(R.drawable.ic_orbit)
                    .setContentTitle("Orbit update ready")
                    .setContentText("Tap to install")
                    .setContentIntent(pi)
                    .setAutoCancel(true)
                    .build())
            }
            PackageInstaller.STATUS_SUCCESS -> Notify.cancel(ctx, Notify.ID_UPDATE)
            else -> {
                val msg = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE) ?: "Couldn't install"
                OrbitLink.diag("update: install failed: $msg")
                Notify.post(ctx, Notify.ID_UPDATE, Notify.simple(ctx, "Orbit update failed", msg))
            }
        }
    }
}
