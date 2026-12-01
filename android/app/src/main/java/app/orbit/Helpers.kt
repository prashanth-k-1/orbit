package app.orbit

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.net.Uri
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import java.io.File
import java.io.FileOutputStream
import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

// ---------------- Notifications shown on the phone ----------------

object Notify {
    const val CH_LINK = "link"
    const val CH_FILES = "files"
    const val CH_RING = "ring"
    const val ID_SERVICE = 1
    const val ID_RING = 2
    const val ID_UPDATE = 3

    fun channels(ctx: Context) {
        val nm = ctx.getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CH_LINK, "Connection", NotificationManager.IMPORTANCE_MIN).apply {
            setShowBadge(false)
        })
        nm.createNotificationChannel(NotificationChannel(CH_FILES, "Files and links from Mac", NotificationManager.IMPORTANCE_DEFAULT))
        nm.createNotificationChannel(NotificationChannel(CH_RING, "Find my phone", NotificationManager.IMPORTANCE_HIGH).apply {
            setSound(null, null)
        })
    }

    fun service(ctx: Context, text: String, connected: Boolean = false): Notification {
        val b = Notification.Builder(ctx, CH_LINK)
            .setSmallIcon(R.drawable.ic_orbit)
            .setContentTitle("Orbit")
            .setContentText(text)
            .setOngoing(true)
            .setContentIntent(openApp(ctx))
        if (connected) {
            val clip = PendingIntent.getActivity(ctx, 7,
                Intent(ctx, ClipboardActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION),
                PendingIntent.FLAG_IMMUTABLE)
            b.addAction(Notification.Action.Builder(null as Icon?, "Send clipboard to Mac", clip).build())
        }
        return b.build()
    }

    fun fileReceived(ctx: Context, uri: Uri, name: String, mime: String) {
        val view = Intent(Intent.ACTION_VIEW).setDataAndType(uri, mime)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        val pi = PendingIntent.getActivity(ctx, uri.hashCode(), view,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        post(ctx, uri.hashCode(), Notification.Builder(ctx, CH_FILES)
            .setSmallIcon(R.drawable.ic_orbit)
            .setContentTitle("Received from Mac")
            .setContentText(name)
            .setContentIntent(pi)
            .setAutoCancel(true)
            .build())
    }

    fun link(ctx: Context, url: String) {
        val uri = runCatching { Uri.parse(url) }.getOrNull() ?: return
        if (uri.scheme != "http" && uri.scheme != "https") return
        val pi = PendingIntent.getActivity(ctx, url.hashCode(),
            Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        post(ctx, url.hashCode(), Notification.Builder(ctx, CH_FILES)
            .setSmallIcon(R.drawable.ic_orbit)
            .setContentTitle("Link from Mac")
            .setContentText(url)
            .setContentIntent(pi)
            .setAutoCancel(true)
            .build())
    }

    fun ringing(ctx: Context): Notification {
        val stop = PendingIntent.getService(ctx, 0,
            Intent(ctx, OrbitService::class.java).setAction(OrbitService.ACTION_STOP_RING),
            PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(ctx, CH_RING)
            .setSmallIcon(R.drawable.ic_orbit)
            .setContentTitle("Your Mac is looking for this phone")
            .setContentText("Tap to stop")
            .setContentIntent(stop)
            .setDeleteIntent(stop)
            .addAction(Notification.Action.Builder(null as Icon?, "Stop", stop).build())
            .setCategory(Notification.CATEGORY_ALARM)
            .build()
    }

    fun simple(ctx: Context, title: String, text: String): Notification =
        Notification.Builder(ctx, CH_FILES)
            .setSmallIcon(R.drawable.ic_orbit)
            .setContentTitle(title)
            .setContentText(text)
            .setAutoCancel(true)
            .build()

    fun post(ctx: Context, id: Int, n: Notification) {
        runCatching { ctx.getSystemService(NotificationManager::class.java).notify(id, n) }
    }

    fun cancel(ctx: Context, id: Int) {
        ctx.getSystemService(NotificationManager::class.java).cancel(id)
    }

    private fun openApp(ctx: Context): PendingIntent =
        PendingIntent.getActivity(ctx, 0, Intent(ctx, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE)
}

// ---------------- Files from the Mac → Downloads/Orbit ----------------

object FileSaver {
    private class Incoming(val uri: Uri?, val file: File?, val out: OutputStream, val name: String,
                           val mime: String, val size: Long, var received: Long, val kind: String = "")

    private val active = ConcurrentHashMap<UUID, Incoming>()

    fun offer(ctx: Context, id: UUID, rawName: String, size: Long, install: Boolean = false, kind: String = "") {
        val name = rawName.substringAfterLast('/').substringAfterLast('\\').trim().ifEmpty { "file" }
        if (kind == "clip") {
            // Copied on the Mac: kept privately, then put on the phone's clipboard.
            val dir = File(ctx.cacheDir, "clip").apply { mkdirs(); listFiles()?.forEach { it.delete() } }
            val f = File(dir, name)
            val ext0 = name.substringAfterLast('.', "").lowercase()
            val mime0 = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext0) ?: "application/octet-stream"
            active[id] = Incoming(null, f, FileOutputStream(f), name, mime0, size, 0, kind)
            return
        }
        if (install) {
            // An Orbit update: keep it private and install it when it's complete.
            val f = File(ctx.cacheDir, "orbit-update.apk")
            active[id] = Incoming(null, f, FileOutputStream(f), "Orbit update", "", size, 0)
            OrbitLink.transfer.value = OrbitLink.Transfer("Orbit update", 0f, false)
            return
        }
        val ext = name.substringAfterLast('.', "").lowercase()
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name)
            put(MediaStore.Downloads.MIME_TYPE, mime)
            put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/Orbit")
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val resolver = ctx.contentResolver
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: return
        val out = resolver.openOutputStream(uri) ?: run { resolver.delete(uri, null, null); return }
        active[id] = Incoming(uri, null, out, name, mime, size, 0, kind)
        OrbitLink.transfer.value = OrbitLink.Transfer(name, 0f, false)
    }

    fun chunk(id: UUID, data: ByteArray) {
        val f = active[id] ?: return
        f.out.write(data)
        f.received += data.size
        val p = if (f.size > 0) (f.received.toFloat() / f.size).coerceAtMost(1f) else 0f
        OrbitLink.transfer.value = OrbitLink.Transfer(f.name, p, false)
    }

    fun end(ctx: Context, id: UUID) {
        val f = active.remove(id) ?: return
        runCatching { f.out.close() }
        OrbitLink.transfer.value = null
        if (f.kind == "clip" && f.file != null) {
            ClipFiles.putOnClipboard(ctx, f.file, f.mime)
            return
        }
        if (f.file != null) {
            SelfUpdater.install(ctx, f.file)
            return
        }
        val uri = f.uri ?: return
        ActivityLog.add(ctx, "Received ${f.name} from the Mac")
        ctx.contentResolver.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
        Notify.fileReceived(ctx, uri, f.name, f.mime)
    }

    fun cancel(ctx: Context, id: UUID) {
        val f = active.remove(id) ?: return
        runCatching { f.out.close() }
        f.file?.delete()
        f.uri?.let { u -> runCatching { ctx.contentResolver.delete(u, null, null) } }
        OrbitLink.transfer.value = null
    }

    fun abortAll(ctx: Context) {
        for (id in active.keys.toList()) cancel(ctx, id)
    }
}

// ---------------- Ring my phone ----------------

object Ringer {
    private val main = Handler(Looper.getMainLooper())
    private var player: MediaPlayer? = null
    private var previousVolume = -1
    private val autoStop = Runnable { stopNow() }
    private lateinit var appCtx: Context

    fun start(ctx: Context) = main.post {
        appCtx = ctx.applicationContext
        if (player != null) return@post
        val am = appCtx.getSystemService(AudioManager::class.java)
        runCatching {
            previousVolume = am.getStreamVolume(AudioManager.STREAM_ALARM)
            am.setStreamVolume(AudioManager.STREAM_ALARM, am.getStreamMaxVolume(AudioManager.STREAM_ALARM), 0)
        }
        val uri = RingtoneManager.getActualDefaultRingtoneUri(appCtx, RingtoneManager.TYPE_ALARM)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
        player = runCatching {
            MediaPlayer().apply {
                setAudioAttributes(AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build())
                setDataSource(appCtx, uri)
                isLooping = true
                prepare()
                start()
            }
        }.getOrNull()
        Notify.post(appCtx, Notify.ID_RING, Notify.ringing(appCtx))
        main.postDelayed(autoStop, 30_000)
    }

    fun stop(ctx: Context) = main.post {
        appCtx = ctx.applicationContext
        stopNow()
    }

    private fun stopNow() {
        main.removeCallbacks(autoStop)
        player?.let { runCatching { it.stop() }; it.release() }
        player = null
        if (previousVolume >= 0) {
            runCatching {
                appCtx.getSystemService(AudioManager::class.java)
                    .setStreamVolume(AudioManager.STREAM_ALARM, previousVolume, 0)
            }
            previousVolume = -1
        }
        if (::appCtx.isInitialized) Notify.cancel(appCtx, Notify.ID_RING)
    }
}


// ---------------- Images / files on the clipboard ----------------

object ClipFiles {
    /** Copied on the Mac → the phone's clipboard (paste it into WhatsApp, Gmail, …). */
    fun putOnClipboard(ctx: Context, file: File, mime: String) {
        val uri = androidx.core.content.FileProvider.getUriForFile(ctx, ctx.packageName + ".files", file)
        Handler(Looper.getMainLooper()).post {
            runCatching {
                val cm = ctx.getSystemService(android.content.ClipboardManager::class.java)
                val clip = android.content.ClipData(file.name, arrayOf(mime), android.content.ClipData.Item(uri)).markFromOrbit()
                OrbitLink.markClipFromMac(uri.toString())
                cm.setPrimaryClip(clip)
            }.onFailure { OrbitLink.diag("clipboard image: $it") }
        }
    }
}
