package app.orbit

import android.Manifest
import android.content.ContentUris
import android.content.Context
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** New screenshot on the phone → sent to the Mac (and put on its clipboard). */
object Screenshots {
    @Volatile var enabled = true
    private var lastId = -1L
    private var observer: ContentObserver? = null
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    val permission: String =
        if (Build.VERSION.SDK_INT >= 33) Manifest.permission.READ_MEDIA_IMAGES else Manifest.permission.READ_EXTERNAL_STORAGE

    fun hasPermission(ctx: Context) = ctx.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    fun start(ctx: Context) {
        val app = ctx.applicationContext
        if (observer != null || !hasPermission(app)) return
        lastId = newest(app)?.first ?: -1L
        val o = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) {
                scope.launch { check(app) }
            }
        }
        app.contentResolver.registerContentObserver(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, true, o)
        observer = o
    }

    fun stop(ctx: Context) {
        observer?.let { ctx.applicationContext.contentResolver.unregisterContentObserver(it) }
        observer = null
    }

    /** Newest screenshot: (id, still being written). */
    private fun newest(ctx: Context): Pair<Long, Boolean>? = runCatching {
        ctx.contentResolver.query(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            arrayOf(MediaStore.Images.Media._ID, MediaStore.Images.Media.IS_PENDING),
            "${MediaStore.Images.Media.RELATIVE_PATH} LIKE ?", arrayOf("%Screenshot%"),
            "${MediaStore.Images.Media.DATE_ADDED} DESC"
        )?.use { c -> if (c.moveToFirst()) c.getLong(0) to (c.getInt(1) == 1) else null }
    }.getOrNull()

    @Synchronized
    private fun check(ctx: Context) {
        if (!enabled || OrbitLink.sleeping) return
        var n = newest(ctx) ?: return
        if (n.first <= lastId) return
        // Wait (briefly) until the phone has finished saving it.
        var tries = 0
        while (n.second && tries < 10) {
            Thread.sleep(300); tries++
            n = newest(ctx) ?: return
        }
        lastId = n.first
        val uri: Uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, n.first)
        // Only over Wi-Fi (over Bluetooth it would switch the hotspot on by itself).
        if (OrbitLink.viaBluetooth.value) return
        scope.launch {
            delay(300)
            OrbitLink.sendUris(ctx, listOf(uri), kind = "screenshot")
        }
    }
}
