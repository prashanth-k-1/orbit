package app.orbit

import android.os.Bundle
import android.view.HapticFeedbackConstants
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay
import org.json.JSONObject
import kotlin.math.abs

/**
 * "Mac remote" (Nov 17): the phone as a trackpad, keyboard and media / slides remote for the Mac.
 * Sends `remote {k: move|click|scroll|key|type|media|lock, …}`; the Mac's Window Helper does the input.
 * Moves are added up and sent every 16 ms (40 ms over Bluetooth) so the link isn't flooded.
 */
class MacRemoteActivity : ComponentActivity() {

    private object Sender {
        private var dx = 0f
        private var dy = 0f
        private var sx = 0f
        private var sy = 0f
        private val lock = Any()

        fun move(x: Float, y: Float) = synchronized(lock) { dx += x; dy += y }
        fun scroll(x: Float, y: Float) = synchronized(lock) { sx += x; sy += y }

        fun flush() {
            val (mx, my, wx, wy) = synchronized(lock) {
                val r = listOf(dx, dy, sx, sy); dx = 0f; dy = 0f; sx = 0f; sy = 0f; r
            }
            if (abs(mx) >= 0.5f || abs(my) >= 0.5f) send("move", "dx" to mx.toDouble(), "dy" to my.toDouble())
            if (abs(wx) >= 1f || abs(wy) >= 1f) send("scroll", "dx" to wx.toInt(), "dy" to wy.toInt())
        }

        fun send(k: String, vararg kv: Pair<String, Any>) {
            val o = JSONObject().put("t", "remote").put("k", k)
            kv.forEach { o.put(it.first, it.second) }
            OrbitLink.send(o)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent { OrbitTheme { Remote() } }
    }

    @Composable
    private fun Remote() {
        val state by OrbitLink.state.collectAsState()
        val connected = state == OrbitLink.State.CONNECTED
        LaunchedEffect(Unit) {
            while (true) { Sender.flush(); delay(if (OrbitLink.overBluetooth) 40 else 16) }
        }
        Surface(Modifier.fillMaxSize(), color = Color(0xFF0E0E10)) {
            Column(
                Modifier.fillMaxSize().systemBarsPadding().imePadding().padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("Mac remote", color = Color.White, fontSize = 22.sp, modifier = Modifier.weight(1f))
                    Text(if (connected) "Connected" else "Not connected",
                        color = if (connected) Color(0xFF34C759) else Color(0xFFFF9F0A), fontSize = 13.sp)
                }
                Trackpad(Modifier.weight(1f).fillMaxWidth())
                Keyboard()
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Key("◀", Modifier.weight(1f)) { Sender.send("key", "key" to "left") }
                    Key("▶", Modifier.weight(1f)) { Sender.send("key", "key" to "right") }
                    Key("esc", Modifier.weight(1f)) { Sender.send("key", "key" to "escape") }
                    Key("space", Modifier.weight(1f)) { Sender.send("key", "key" to "space") }
                }
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Key("⏮", Modifier.weight(1f)) { Sender.send("media", "action" to "prev") }
                    Key("⏯", Modifier.weight(1f)) { Sender.send("media", "action" to "playpause") }
                    Key("⏭", Modifier.weight(1f)) { Sender.send("media", "action" to "next") }
                    Key("🔉", Modifier.weight(1f)) { Sender.send("media", "action" to "voldown") }
                    Key("🔊", Modifier.weight(1f)) { Sender.send("media", "action" to "volup") }
                    Key("🔒", Modifier.weight(1f)) { Sender.send("lock") }
                }
            }
        }
    }

    /** One finger moves, tap = click, double tap = double-click, two-finger tap or long press = right-click,
     *  two fingers drag = scroll, pinch = zoom, three-finger swipe up = Mission Control, down = App Exposé,
     *  left / right = switch desktop. */
    @Composable
    private fun Trackpad(modifier: Modifier) {
        val view = LocalView.current
        val density = view.resources.displayMetrics.density
        var lastTap by remember { mutableLongStateOf(0L) }
        Box(
            modifier
                .clip(RoundedCornerShape(22.dp))
                .background(Color(0xFF1C1C1F))
                .pointerInput(Unit) {
                    awaitEachGesture {
                        awaitFirstDown(requireUnconsumed = false)
                        val start = System.currentTimeMillis()
                        var moved = 0f
                        var fingers = 1
                        var tx = 0f; var ty = 0f          // three-finger swipe, added up
                        var zoom = 1f; var pinching = false
                        do {
                            val ev = awaitPointerEvent()
                            val down = ev.changes.count { it.pressed }
                            fingers = maxOf(fingers, down)
                            val pan = ev.calculatePan()
                            moved += abs(pan.x) + abs(pan.y)
                            if (fingers >= 3) { tx += pan.x; ty += pan.y }
                            else if (down == 2) {
                                // Pinch = zoom (⌘+ / ⌘−), otherwise two fingers scroll.
                                zoom *= ev.calculateZoom()
                                if (!pinching && (zoom > 1.12f || zoom < 0.89f)) pinching = true
                                if (pinching) {
                                    if (zoom > 1.3f) { Sender.send("key", "key" to "=", "mods" to "cmd"); zoom = 1f }
                                    else if (zoom < 0.77f) { Sender.send("key", "key" to "-", "mods" to "cmd"); zoom = 1f }
                                } else Sender.scroll(pan.x / density * 2f, pan.y / density * 2f)
                            }
                            else if (down == 1 && fingers == 1) {
                                // A little acceleration: quick swipes go further.
                                val speed = (abs(pan.x) + abs(pan.y)) / density
                                val f = 1.2f + (speed / 12f).coerceAtMost(1.8f)
                                Sender.move(pan.x / density * f, pan.y / density * f)
                            }
                            ev.changes.forEach { it.consume() }
                        } while (ev.changes.any { it.pressed })
                        val held = System.currentTimeMillis() - start
                        if (fingers >= 3) {
                            // Three-finger swipes, like the Mac trackpad (sent as the matching shortcuts).
                            if (maxOf(abs(tx), abs(ty)) > 50 * density) {
                                view.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
                                val key = if (abs(ty) > abs(tx)) { if (ty < 0) "up" else "down" }   // Mission Control / App Exposé
                                          else { if (tx < 0) "right" else "left" }                  // next / previous desktop
                                Sender.send("key", "key" to key, "mods" to "ctrl")
                            }
                        } else if (!pinching && moved < 10 * density) {
                            Sender.flush()
                            when {
                                fingers >= 2 || held > 550 -> {
                                    view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                                    Sender.send("click", "button" to "right", "count" to 1)
                                }
                                else -> {
                                    val now = System.currentTimeMillis()
                                    val double = now - lastTap < 320
                                    lastTap = if (double) 0L else now
                                    Sender.send("click", "button" to "left", "count" to if (double) 2 else 1)
                                }
                            }
                        }
                    }
                },
            contentAlignment = Alignment.Center
        ) {
            Text("Trackpad\nTap to click · two fingers scroll · pinch zooms\nthree fingers: swipe up, down, left, right",
                color = Color.White.copy(alpha = 0.25f), fontSize = 13.sp,
                textAlign = androidx.compose.ui.text.style.TextAlign.Center)
        }
    }

    /** Typing goes straight to the Mac and stays visible here. Only the changes are sent (added letters,
     *  Backspace, autocorrect swaps). A hidden zero-width mark at the start lets Backspace on "empty" still
     *  reach the Mac. Enter sends Return and clears the box. */
    @Composable
    private fun Keyboard() {
        val mark = "\u200B"
        var value by remember { mutableStateOf(TextFieldValue(mark, TextRange(1))) }
        OutlinedTextField(
            value = value,
            onValueChange = { v ->
                val old = value.text
                var t = v.text
                if (!t.startsWith(mark)) {
                    // The mark itself was deleted = Backspace on an empty box.
                    if (t.isEmpty() || old == mark) Sender.send("key", "key" to "delete")
                    t = mark + t.removePrefix(mark)
                }
                if (t != old) {
                    var p = 0
                    while (p < old.length && p < t.length && old[p] == t[p]) p++
                    repeat(old.length - p) { Sender.send("key", "key" to "delete") }
                    if (p < t.length) Sender.send("type", "text" to t.substring(p))
                }
                value = if (t.length > 300) TextFieldValue(mark, TextRange(1))
                        else TextFieldValue(t, if (t == v.text) v.selection else TextRange(t.length))
            },
            label = { Text("Type on the Mac") },
            singleLine = true,
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
            keyboardActions = KeyboardActions(onSend = {
                Sender.send("key", "key" to "return"); value = TextFieldValue(mark, TextRange(1))
            }),
            modifier = Modifier.fillMaxWidth(),
            shape = RoundedCornerShape(14.dp)
        )
    }

    @Composable
    private fun Key(label: String, modifier: Modifier, onClick: () -> Unit) {
        val view = LocalView.current
        FilledTonalButton(
            onClick = { view.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP); onClick() },
            modifier = modifier.height(52.dp),
            shape = RoundedCornerShape(14.dp),
            contentPadding = PaddingValues(0.dp)
        ) { Text(label, fontSize = if (label.length > 2) 14.sp else 18.sp) }
    }
}
