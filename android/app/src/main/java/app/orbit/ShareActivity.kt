package app.orbit

import android.content.ClipboardManager
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/** "Share → Send to Mac". Shows a small bottom card while sending, then closes. */
class ShareActivity : ComponentActivity() {
    private var message by mutableStateOf("Connecting to your Mac…")
    private var done by mutableStateOf(false)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        OrbitService.start(this)

        val uris = sharedUris(intent)
        val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()

        setContent {
            OrbitTheme {
                val transfer by OrbitLink.transfer.collectAsState()
                Box(
                    Modifier.fillMaxSize().clickable(
                        interactionSource = remember { MutableInteractionSource() },
                        indication = null,
                    ) { if (done) finish() },
                    contentAlignment = Alignment.BottomCenter,
                ) {
                    Surface(
                        shape = RoundedCornerShape(28.dp),
                        color = MaterialTheme.colorScheme.surfaceContainerHigh,
                        modifier = Modifier.fillMaxWidth().navigationBarsPadding().padding(12.dp),
                    ) {
                        Column(Modifier.padding(24.dp)) {
                            Text(message, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
                            val t = transfer
                            if (t != null && !done) {
                                Spacer(Modifier.height(6.dp))
                                Text(t.name, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                                Spacer(Modifier.height(14.dp))
                                LinearProgressIndicator(progress = { t.progress }, modifier = Modifier.fillMaxWidth())
                            } else if (!done) {
                                Spacer(Modifier.height(14.dp))
                                LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                            }
                        }
                    }
                }
            }
        }

        lifecycleScope.launch {
            val connected = withTimeoutOrNull(8_000) {
                OrbitLink.state.first { it == OrbitLink.State.CONNECTED }
            } != null
            if (!connected) {
                finishWith(if (Store.pairing(this@ShareActivity) == null) "Pair Orbit with your Mac first"
                           else "Can't reach your Mac right now")
                return@launch
            }
            val mac = OrbitLink.macName.value ?: "Mac"
            message = "Sending to $mac…"
            val ok = when {
                uris.isNotEmpty() -> OrbitLink.sendUris(this@ShareActivity, uris)
                !text.isNullOrBlank() -> { OrbitLink.sendText(text); true }
                else -> false
            }
            finishWith(if (ok) "Sent to $mac" else "Couldn't send")
        }
    }

    private suspend fun finishWith(msg: String) {
        message = msg
        done = true
        delay(1_100)
        finish()
    }

    @Suppress("DEPRECATION")
    private fun sharedUris(intent: Intent): List<Uri> = when (intent.action) {
        Intent.ACTION_SEND -> listOfNotNull(
            if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            else intent.getParcelableExtra(Intent.EXTRA_STREAM)
        )
        Intent.ACTION_SEND_MULTIPLE ->
            (if (Build.VERSION.SDK_INT >= 33) intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
             else intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)) ?: emptyList()
        else -> emptyList()
    }
}

/**
 * Invisible activity opened by the Quick Settings tile and the notification button.
 * Android only lets the app in focus read the clipboard, so we read it once we have
 * focus, retrying briefly because some phones hand over focus a moment later.
 */
class ClipboardActivity : ComponentActivity() {
    companion object {
        const val EXTRA_AUTO = "auto"
    }

    private val handler = Handler(Looper.getMainLooper())
    private var handled = false
    private val auto get() = intent.getBooleanExtra(EXTRA_AUTO, false)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Close the notification shade so this window gets focus.
        @Suppress("DEPRECATION")
        if (Build.VERSION.SDK_INT < 31) sendBroadcast(Intent(Intent.ACTION_CLOSE_SYSTEM_DIALOGS))
        handler.postDelayed({
            if (!handled) finishWith(if (auto) null else "Couldn't read the clipboard. Open Orbit and tap Send clipboard.")
        }, 3000)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && !handled) tryRead(attempt = 0)
    }

    private fun tryRead(attempt: Int) {
        if (handled || isFinishing) return
        // An image or file copied on the phone → the Mac's clipboard (Wi-Fi link only).
        val item = runCatching {
            getSystemService(ClipboardManager::class.java).primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)
        }.getOrNull()
        val clipUri = item?.uri
        if (clipUri != null && auto) {
            handled = true
            if (OrbitLink.isConnected && !OrbitLink.viaBluetooth.value && OrbitLink.shouldSendClip(clipUri.toString())) {
                val ctx = applicationContext
                kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.IO).launch {
                    OrbitLink.sendUris(ctx, listOf(clipUri), kind = "clip")
                    OrbitLink.diag("clipboard → Mac: image/file")
                }
            }
            finishWith(null)
            return
        }
        val text = runCatching {
            getSystemService(ClipboardManager::class.java).primaryClip
                ?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()
        }.getOrNull()
        if (text.isNullOrEmpty() && attempt < 4) {
            handler.postDelayed({ tryRead(attempt + 1) }, 150)
            return
        }
        handled = true
        if (auto) {
            // Silent: skip repeats and text that just came from the Mac.
            if (!text.isNullOrEmpty() && OrbitLink.isConnected && OrbitLink.shouldSendClip(text)) {
                OrbitLink.sendText(text)
                OrbitLink.diag("clipboard → Mac: ${text.length} characters (copy guess)")
            }
            finishWith(null)
            return
        }
        finishWith(when {
            text.isNullOrEmpty() -> "Clipboard is empty"
            !OrbitLink.isConnected -> "Not connected to your Mac"
            else -> {
                OrbitLink.shouldSendClip(text)
                OrbitLink.sendText(text)
                "Clipboard sent to ${OrbitLink.macName.value ?: "Mac"}"
            }
        })
    }

    private fun finishWith(msg: String?) {
        handled = true
        handler.removeCallbacksAndMessages(null)
        if (msg != null) Toast.makeText(applicationContext, msg, Toast.LENGTH_SHORT).show()
        finish()
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }
}

/**
 * Invisible window that deletes phone photos/videos for the Mac without the shell helper.
 * Android requires its delete request to be shown by a window; with "Media management" allowed
 * for Orbit (Settings › Apps › Special access › Media management) it goes through without asking.
 */
class DeleteActivity : ComponentActivity() {
    companion object {
        @Volatile var pending: java.util.concurrent.CompletableFuture<Boolean>? = null
        @Volatile var uris: List<android.net.Uri> = emptyList()

        /** Deletes [list]; true when Android confirmed. Background thread only. */
        fun delete(ctx: android.content.Context, list: List<android.net.Uri>): Boolean {
            if (list.isEmpty() || Build.VERSION.SDK_INT < 30) return false
            val f = java.util.concurrent.CompletableFuture<Boolean>()
            pending = f; uris = list
            ctx.startActivity(android.content.Intent(ctx, DeleteActivity::class.java)
                .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK or android.content.Intent.FLAG_ACTIVITY_NO_ANIMATION
                    or android.content.Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS))
            return runCatching { f.get(60, java.util.concurrent.TimeUnit.SECONDS) }.getOrDefault(false)
        }

        fun allowed(ctx: android.content.Context): Boolean =
            Build.VERSION.SDK_INT >= 31 && android.provider.MediaStore.canManageMedia(ctx)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val req = runCatching { android.provider.MediaStore.createDeleteRequest(contentResolver, uris) }.getOrNull()
        if (req == null) { done(false); return }
        runCatching { startIntentSenderForResult(req.intentSender, 41, null, 0, 0, 0) }.onFailure { done(false) }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: android.content.Intent?) {
        @Suppress("DEPRECATION") super.onActivityResult(requestCode, resultCode, data)
        done(resultCode == RESULT_OK)
    }

    private fun done(ok: Boolean) {
        pending?.complete(ok); pending = null
        finish()
        @Suppress("DEPRECATION") overridePendingTransition(0, 0)
    }
}
