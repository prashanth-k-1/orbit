package app.orbit

import android.accessibilityservice.AccessibilityService
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/**
 * Orbit's Accessibility service, only for your paired Mac:
 *  1. Automatic phone → Mac clipboard (reacts to copy actions) and the last few notification
 *     texts (Android 15 hides codes in notifications).
 *  2. Locks the phone when the Mac asks. It never taps, types or unlocks.
 *  3. Switches itself off while a banking app is open (they refuse to run with it on): see PayMode.
 */
class ClipWatcher : AccessibilityService() {
    companion object {
        @Volatile var instance: ClipWatcher? = null
            private set

        fun isEnabled(ctx: Context): Boolean {
            val me = ComponentName(ctx, ClipWatcher::class.java).flattenToString()
            val list = Settings.Secure.getString(ctx.contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES) ?: return false
            return list.split(':').any { it.equals(me, ignoreCase = true) }
        }

    }

    private val handler = Handler(Looper.getMainLooper())
    private var lastTrigger = 0L

    override fun onServiceConnected() { instance = this }

    override fun onUnbind(intent: Intent?): Boolean {
        instance = null
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        instance = null
        super.onDestroy()
    }

    // ================= 1. Clipboard =================

    override fun onAccessibilityEvent(event: AccessibilityEvent) {
        // Never let one odd screen event crash Orbit (Dec 7: an empty text entry crashed it); log it instead.
        try { handle(event) } catch (t: Throwable) {
            val now = android.os.SystemClock.elapsedRealtime()
            if (now - lastError > 60_000) { lastError = now; OrbitLink.diag("accessibility: skipped an event after an error: $t") }
        }
    }
    private var lastError = 0L

    private fun handle(event: AccessibilityEvent) {
        // First: a banking app is opening → switch this service off before it starts (Payment mode).
        if (PayMode.watch(this, event)) return
        if (event.eventType == AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED) remember(event)
        if (!OrbitLink.isConnected) return
        if (event.packageName?.toString() == packageName) return
        looksLikeCopy(event)?.let { why ->
            if (triggerClipboard()) OrbitLink.diag("clipboard: copy guessed from $why")
        }
    }

    /** Returns why this looks like a copy (for the log), or null. */
    private fun looksLikeCopy(e: AccessibilityEvent): String? {
        val words = buildString {
            e.text?.forEach { append(it).append(' ') }
            e.contentDescription?.let { append(it) }
        }.lowercase()
        val pkg = e.packageName?.toString().orEmpty()
        val cls = e.className?.toString().orEmpty().lowercase()
        val system = pkg == "com.android.systemui" || pkg.startsWith("com.oplus") || pkg.startsWith("com.coloros")
        return when (e.eventType) {
            AccessibilityEvent.TYPE_VIEW_CLICKED -> when {
                Regex("\\bcopy\\b|copy link|copy text|copy to clipboard|copy code|\\bcopied\\b").containsMatchIn(words) -> "a Copy button"
                // Icon-only copy buttons: no label, but the view id says it (e.g. ".../copy_button").
                runCatching { e.source?.viewIdResourceName.orEmpty().lowercase() }.getOrDefault("")
                    .let { "copy" in it || "clipboard" in it } -> "a copy icon"
                else -> null
            }
            AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED ->
                if (system && ("clipboard" in cls || "copied" in words || "clipboard" in words)) "the clipboard pop-up" else null
            // Android 13+ announces "Copied" when anything is copied (its clipboard pop-up).
            AccessibilityEvent.TYPE_ANNOUNCEMENT ->
                if ("copied" in words || "clipboard" in words) "Android's \"Copied\" message" else null
            AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED ->
                if ("copied" in words && e.parcelableData !is android.app.Notification) "a \"Copied\" toast" else null
            else -> null
        }
    }

    // ---- Notification text as accessibility sees it (Android 15 hides codes from notification access) ----

    private data class Seen(val pkg: String, val title: String, val text: String, val at: Long)
    private val seen = ArrayDeque<Seen>()

    private fun remember(e: AccessibilityEvent) {
        val n = e.parcelableData as? android.app.Notification ?: return
        val ex = n.extras ?: return
        val text = (ex.getCharSequence(android.app.Notification.EXTRA_BIG_TEXT) ?: ex.getCharSequence(android.app.Notification.EXTRA_TEXT))?.toString() ?: return
        val title = ex.getCharSequence(android.app.Notification.EXTRA_TITLE)?.toString().orEmpty()
        synchronized(seen) {
            seen.addLast(Seen(e.packageName?.toString().orEmpty(), title, text, SystemClock.elapsedRealtime()))
            while (seen.size > 8) seen.removeFirst()
        }
    }

    /** The newest notification text from [pkg] seen in the last few seconds (title to text). */
    fun recentText(pkg: String, withinMs: Long = 5_000): Pair<String, String>? = synchronized(seen) {
        val now = SystemClock.elapsedRealtime()
        seen.lastOrNull { it.pkg == pkg && now - it.at < withinMs }?.let { it.title to it.text }
    }

    private fun triggerClipboard(): Boolean {
        val now = SystemClock.elapsedRealtime()
        if (now - lastTrigger < 800) return false
        lastTrigger = now
        handler.postDelayed({
            runCatching {
                startActivity(Intent(this, ClipboardActivity::class.java)
                    .putExtra(ClipboardActivity.EXTRA_AUTO, true)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION
                        or Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS))
            }
        }, 250)
        return true
    }

    override fun onInterrupt() {}

    // ================= 2. Lock the phone (from the Mac) =================

    fun lockScreen() {
        if (Build.VERSION.SDK_INT >= 28) performGlobalAction(GLOBAL_ACTION_LOCK_SCREEN)
    }
}
