package app.orbit

import android.content.ComponentName
import android.content.Context
import android.graphics.Bitmap
import android.media.MediaMetadata
import android.media.session.MediaController
import android.media.session.MediaSessionManager
import android.media.session.PlaybackState
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import org.json.JSONObject
import java.io.ByteArrayOutputStream

/**
 * What's playing on the phone (music, podcasts, videos) → the Mac's Now Playing and media keys.
 * Uses the notification-access permission Orbit already has. Mac → phone: "media_cmd".
 * Cover art goes only over Wi-Fi (too big for Bluetooth).
 */
object PhoneMedia {
    private val main = Handler(Looper.getMainLooper())
    private lateinit var app: Context
    private var manager: MediaSessionManager? = null
    private var controller: MediaController? = null
    private var started = false
    private var lastKey = ""
    private var lastArtKey = ""
    private var pending = false

    private val sessionsListener = MediaSessionManager.OnActiveSessionsChangedListener { list ->
        pick(list ?: emptyList())
    }

    private val callback = object : MediaController.Callback() {
        override fun onMetadataChanged(metadata: MediaMetadata?) = sendSoon()
        override fun onPlaybackStateChanged(state: PlaybackState?) = sendSoon()
        override fun onSessionDestroyed() { main.post { refresh() } }
    }

    /** Called when Orbit's notification listener connects (that's what allows reading media sessions). */
    fun start(ctx: Context) = main.post {
        app = ctx.applicationContext
        if (started) return@post
        val m = app.getSystemService(MediaSessionManager::class.java) ?: return@post
        val component = ComponentName(app, NotifListener::class.java)
        runCatching {
            m.addOnActiveSessionsChangedListener(sessionsListener, component, main)
            manager = m
            started = true
            pick(m.getActiveSessions(component))
        }.onFailure { OrbitLink.diag("media: can't read sessions: $it") }
    }

    fun stop() = main.post {
        runCatching { manager?.removeOnActiveSessionsChangedListener(sessionsListener) }
        controller?.unregisterCallback(callback)
        controller = null
        started = false
    }

    /** The link just came up: tell the Mac what's playing now (art too, if on Wi-Fi). */
    fun resend() = main.post { lastKey = ""; lastArtKey = ""; send() }

    private fun refresh() {
        val m = manager ?: return
        runCatching { pick(m.getActiveSessions(ComponentName(app, NotifListener::class.java))) }
    }

    /** The app that is playing, else the most recent one. */
    private fun pick(list: List<MediaController>) {
        val best = list.firstOrNull { it.playbackState?.state == PlaybackState.STATE_PLAYING } ?: list.firstOrNull()
        if (best?.sessionToken != controller?.sessionToken) {
            controller?.unregisterCallback(callback)
            controller = best
            best?.registerCallback(callback, main)
        }
        sendSoon()
    }

    /** Players send bursts of changes: send once they settle. */
    private fun sendSoon() {
        if (pending) return
        pending = true
        main.postDelayed({ pending = false; send() }, 300)
    }

    private fun send() {
        if (!::app.isInitialized || !OrbitLink.isConnected) return
        val c = controller
        val meta = c?.metadata
        val state = c?.playbackState
        val title = meta?.getString(MediaMetadata.METADATA_KEY_TITLE).orEmpty()
        if (c == null || title.isEmpty() || state == null || state.state == PlaybackState.STATE_NONE ||
            state.state == PlaybackState.STATE_STOPPED) {
            if (lastKey != "none") { lastKey = "none"; OrbitLink.send(JSONObject().put("t", "media").put("active", false)) }
            return
        }
        meta ?: return
        val playing = state.state == PlaybackState.STATE_PLAYING || state.state == PlaybackState.STATE_BUFFERING
        val artist = meta.getString(MediaMetadata.METADATA_KEY_ARTIST)
            ?: meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ARTIST).orEmpty()
        val album = meta.getString(MediaMetadata.METADATA_KEY_ALBUM).orEmpty()
        val duration = meta.getLong(MediaMetadata.METADATA_KEY_DURATION)
        // Position right now (players only update it on changes).
        var pos = state.position
        if (playing && state.lastPositionUpdateTime > 0) {
            pos += ((SystemClock.elapsedRealtime() - state.lastPositionUpdateTime) * state.playbackSpeed).toLong()
        }
        val appName = runCatching {
            val pm = app.packageManager
            pm.getApplicationLabel(pm.getApplicationInfo(c.packageName, 0)).toString()
        }.getOrDefault(c.packageName)

        val key = listOf(c.packageName, title, artist, album, duration, playing, state.position / 2000).joinToString("|")
        val artKey = "${c.packageName}|$title|$album"
        val withArt = artKey != lastArtKey && !OrbitLink.overBluetooth
        if (key == lastKey && !withArt) return
        lastKey = key

        val msg = JSONObject().put("t", "media").put("active", true)
            .put("app", appName).put("title", title).put("artist", artist).put("album", album)
            .put("playing", playing).put("pos", pos).put("dur", duration)
            .put("speed", if (playing) state.playbackSpeed.toDouble() else 0.0)
        if (withArt) {
            val bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ART) ?: meta.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART)
            jpeg(bmp)?.let { msg.put("art", it); lastArtKey = artKey }
        }
        OrbitLink.send(msg)
    }

    private fun jpeg(bmp: Bitmap?): String? {
        bmp ?: return null
        return runCatching {
            val side = 300f
            val scale = minOf(1f, side / maxOf(bmp.width, bmp.height))
            val small = if (scale < 1f) Bitmap.createScaledBitmap(bmp, (bmp.width * scale).toInt().coerceAtLeast(1),
                (bmp.height * scale).toInt().coerceAtLeast(1), true) else bmp
            val bytes = ByteArrayOutputStream().use { small.compress(Bitmap.CompressFormat.JPEG, 80, it); it.toByteArray() }
            if (small !== bmp) small.recycle()
            Base64.encodeToString(bytes, Base64.NO_WRAP)
        }.getOrNull()
    }

    /** From the Mac's media keys / Now Playing. */
    fun command(cmd: String, posMs: Long) = main.post {
        val t = controller?.transportControls ?: return@post
        when (cmd) {
            "play" -> t.play()
            "pause" -> t.pause()
            "toggle" -> if (controller?.playbackState?.state == PlaybackState.STATE_PLAYING) t.pause() else t.play()
            "next" -> t.skipToNext()
            "prev" -> t.skipToPrevious()
            "seek" -> t.seekTo(posMs)
        }
        sendSoon()
    }
}
