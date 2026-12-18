package app.orbit

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.util.Base64
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.UUID

/** The phone's side of the link. Lives for the whole process; driven by [OrbitService]. */
object OrbitLink {
    enum class State { UNPAIRED, SEARCHING, CONNECTED }

    data class Transfer(val name: String, val progress: Float, val outgoing: Boolean)

    val state = MutableStateFlow(State.UNPAIRED)
    val macName = MutableStateFlow<String?>(null)
    val transfer = MutableStateFlow<Transfer?>(null)
    val events = MutableSharedFlow<String>(extraBufferCapacity = 8)

    private const val CHUNK = 256 * 1024

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO +
        kotlinx.coroutines.CoroutineExceptionHandler { _, e -> diag("error: $e") })   // never crash the app

    @OptIn(ExperimentalCoroutinesApi::class)
    private val sendQueue = Dispatchers.IO.limitedParallelism(1)
    private val wake = Channel<Unit>(Channel.CONFLATED)
    private val main = Handler(Looper.getMainLooper())

    @Volatile private var session: Session? = null
    @Volatile private var pendingPair: Pairing? = null
    @Volatile private var lastStatus: JSONObject? = null
    private var loopJob: Job? = null
    private lateinit var app: Context

    val isConnected get() = session != null
    /** The link runs over Bluetooth (slow: no pictures). */
    val overBluetooth get() = session?.viaBluetooth == true

    fun start(ctx: Context) {
        app = ctx.applicationContext
        HotspotBrain.init(app)
        if (loopJob?.isActive == true) {
            nudge()
            return
        }
        loopJob = scope.launch { loop() }
    }

    fun stop() {
        loopJob?.cancel()
        loopJob = null
        session?.close()
    }

    fun nudge() {
        wake.trySend(Unit)
    }

    /** When the last message from the Mac arrived (elapsedRealtime). */
    @Volatile private var lastRx = 0L
    @Volatile private var lastCheck = 0L

    /**
     * Dec 1 (9.10): "connected" on the phone while the Mac had restarted. A half-open connection only
     * showed up after 2.5 min. Now, when the screen turns on, the app opens or the network changes,
     * the phone pings the Mac and drops the link if nothing comes back within 6 s (then reconnects).
     */
    fun checkAlive() {
        val s = session ?: return
        val now = android.os.SystemClock.elapsedRealtime()
        if (now - lastCheck < 10_000) return
        lastCheck = now
        send(JSONObject().put("t", "ping"))
        scope.launch {
            delay(6_000)
            if (session === s && lastRx < now) {
                diag("link: the Mac didn't answer, reconnecting")
                s.close()
            }
        }
    }

    fun pair(p: Pairing) {
        pendingPair = p
        session?.close()
        nudge()
    }

    fun unpair() {
        val s = session
        if (s != null) send(JSONObject().put("t", "unpair"))
        scope.launch {
            delay(300)
            Store.clearPairing(app)
            s?.close()
            nudge()
        }
    }

    // ---- Sending ----

    fun send(obj: JSONObject) {
        val s = session ?: return
        scope.launch(sendQueue) { runCatching { s.sendJson(obj) } }
    }

    private val pendingDiag = java.util.concurrent.ConcurrentLinkedQueue<String>()

    /** A line for the Mac's log (logs/orbit.log in the orbit folder). Kept until connected. */
    fun diag(msg: String) {
        val line = "${java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.US).format(java.util.Date())} $msg"
        if (session != null) send(JSONObject().put("t", "diag").put("m", line))
        else {
            pendingDiag.add(line)
            while (pendingDiag.size > 60) pendingDiag.poll()
        }
    }

    /** Tells the Mac whether the phone is locked (for the Lock / Unlock button). */
    @Volatile private var lastLocked: Boolean? = null
    /** Sleep Orbit (set from the Mac): background checks pause. */
    @Volatile var sleeping = false
    /** The Mac has the call's sound right now (see CallAudio). */

    /** `force` on a new link; otherwise only sends when the state actually changed. */
    fun sendLockState(force: Boolean = true) {
        if (!::app.isInitialized) return
        val km = app.getSystemService(android.app.KeyguardManager::class.java) ?: return
        val locked = km.isKeyguardLocked
        if (!force && locked == lastLocked) return
        lastLocked = locked
        send(JSONObject().put("t", "lock_state").put("locked", locked))
    }

    fun sendText(text: String) {
        // Apps often share "Title https://…": a short text with one link counts as a link (opens on the Mac).
        val trimmed = text.trim()
        val url = Regex("https?://\\S+", RegexOption.IGNORE_CASE).find(trimmed)?.value?.trimEnd('.', ',', ')', '"', '\'')
        if (url != null && trimmed.length - url.length < 200) {
            diag("link → Mac: ${Uri.parse(url).host}")
            send(JSONObject().put("t", "url").put("url", url))
        } else send(JSONObject().put("t", "clip").put("text", text))
    }

    /** A link from the Mac: open it now if the phone is unlocked and in use, else a "Link from Mac" notification. */
    private fun openLink(url: String) {
        val uri = runCatching { Uri.parse(url) }.getOrNull() ?: return
        if (uri.scheme != "http" && uri.scheme != "https") return
        val km = app.getSystemService(android.app.KeyguardManager::class.java)
        val pm = app.getSystemService(android.os.PowerManager::class.java)
        if (pm.isInteractive && !km.isKeyguardLocked) {
            // The accessibility service may start activities from the background (the app itself often may not).
            val ctx: android.content.Context = ClipWatcher.instance ?: app
            val ok = runCatching {
                ctx.startActivity(Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }.isSuccess
            diag("link from Mac: ${uri.host} → ${if (ok) "opened" else "couldn't open, notification"}")
            if (ok) return
        } else diag("link from Mac: ${uri.host} → notification (phone locked)")
        Notify.link(app, url)
    }

    fun sendStatus(battery: Int, charging: Boolean) {
        val status = JSONObject().put("t", "status").put("battery", battery)
            .put("charging", charging).put("name", Store.deviceName(app))
        lastStatus = status
        send(status)
    }

    /** Streams files to the Mac. Returns false if not connected or a transfer failed. */
    suspend fun sendUris(ctx: Context, uris: List<Uri>, kind: String? = null): Boolean = withContext(Dispatchers.IO) {
        if (session?.viaBluetooth == true) {
            nudge()
            withTimeoutOrNull(40_000) {
                while (session?.viaBluetooth != false) delay(500)
            }
        }
        val s = session?.takeIf { !it.viaBluetooth } ?: return@withContext false
        try {
            for (uri in uris) {
                val (name, size) = meta(ctx, uri)
                val id = UUID.randomUUID()
                val input = ctx.contentResolver.openInputStream(uri) ?: continue
                transfer.value = Transfer(name, 0f, true)
                input.use { stream ->
                    s.sendJson(JSONObject().put("t", "file_offer").put("id", id.toString())
                        .put("name", name).put("size", size).apply { if (kind != null) put("kind", kind) })
                    val buf = ByteArray(CHUNK)
                    var sent = 0L
                    while (true) {
                        val n = stream.read(buf)
                        if (n < 0) break
                        if (n == 0) continue
                        s.sendChunk(id, buf, n)
                        sent += n
                        transfer.value = Transfer(name, if (size > 0) sent.toFloat() / size else 0f, true)
                    }
                    s.sendJson(JSONObject().put("t", "file_end").put("id", id.toString()))
                }
            }
            true
        } catch (e: Exception) {
            false
        } finally {
            transfer.value = null
        }
    }

    private fun meta(ctx: Context, uri: Uri): Pair<String, Long> {
        var name = uri.lastPathSegment ?: "file"
        var size = -1L
        if (uri.scheme == "file") return name to (uri.path?.let { java.io.File(it).length() } ?: -1L)
        runCatching {
            ctx.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
                null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    c.getString(0)?.let { name = it }
                    if (!c.isNull(1)) size = c.getLong(1)
                }
            }
        }
        return name to size
    }

    // ---- Connection loop ----

    private suspend fun loop() {
        var backoff = 2_000L
        while (currentCoroutineContext().isActive) {
            val pairing = pendingPair
            val saved = Store.pairing(app)
            val target = pairing ?: saved
            if (target == null) {
                state.value = State.UNPAIRED
                macName.value = null
                wake.receive()
                continue
            }
            if (session == null) {
                state.value = State.SEARCHING
                macName.value = target.macName
            }

            val connected = connectAny(target, pairing != null)

            if (pairing != null) {
                pendingPair = null
                if (connected == null) {
                    events.tryEmit("Couldn't reach your Mac. Keep both on the same Wi-Fi or hotspot and try again.")
                    continue
                }
                Store.savePairing(app, pairing.copy(macName = connected.peerName))
                events.tryEmit("Paired with ${connected.peerName}")
            }

            if (connected != null) {
                backoff = 2_000L
                runSession(connected)
                continue
            }
            withTimeoutOrNull(backoff) { wake.receive() }
            backoff = (backoff * 2).coerceAtMost(30_000L)
        }
    }

    private suspend fun connectAny(target: Pairing, pairing: Boolean): Session? {
        val tried = mutableSetOf<String>()
        suspend fun tryHosts(hosts: List<String>): Session? {
            for (h in hosts) {
                if (!tried.add(h)) continue
                val s = withContext(Dispatchers.IO) { runCatching { connect(h, target, pairing) }.getOrNull() }
                if (s != null) return s
            }
            return null
        }
        if (pairing) tryHosts(target.hosts)?.let { return it }
        tryHosts(Discovery.bonjour(app))?.let { return it }
        if (!pairing) tryHosts(target.hosts)?.let { return it }
        tryHosts(Discovery.scanLocal(target.port))?.let { return it }
        return null
    }

    private fun connect(host: String, target: Pairing, pairing: Boolean): Session {
        val sock = Socket()
        try {
            sock.connect(InetSocketAddress(host, target.port), 3000)
            sock.tcpNoDelay = true
            sock.keepAlive = true
            sock.soTimeout = 10_000
            val s = handshake(sock.getInputStream(), sock.getOutputStream(), sock, sock, false, target, pairing)
            s.setReadTimeout(150_000)
            return s
        } catch (e: Exception) {
            runCatching { sock.close() }
            throw e
        }
    }

    /** Orbit's encrypted handshake over any stream pair. */
    private fun handshake(rawIn: java.io.InputStream, rawOut: java.io.OutputStream, closer: java.io.Closeable,
                          sock: Socket?, bluetooth: Boolean, target: Pairing, pairing: Boolean): Session {
        val inp = DataInputStream(BufferedInputStream(rawIn, 64 * 1024))
        val out = DataOutputStream(BufferedOutputStream(rawOut, 64 * 1024))

        val clientNonce = OrbitCrypto.random(16)
        val hello = JSONObject()
            .put("t", "hello").put("v", 1)
            .put("mode", if (pairing) "pair" else "auth")
            .put("dev", Store.deviceId(app))
            .put("name", Store.deviceName(app))
            .put("nonce", Base64.encodeToString(clientNonce, Base64.NO_WRAP))
        Frames.write(out, hello.toString().toByteArray(Charsets.UTF_8))

        val reply = JSONObject(String(Frames.read(inp), Charsets.UTF_8))
        require(reply.optString("t") == "hello") { "bad hello" }
        require(reply.optString("dev") == target.macId) { "different Mac" }
        val serverNonce = Base64.decode(reply.getString("nonce"), Base64.DEFAULT)
        require(serverNonce.size == 16)

        val keys = OrbitCrypto.hkdf(target.secret, clientNonce + serverNonce,
            "orbit v1".toByteArray(Charsets.UTF_8), 64)
        val s = Session(closer, sock, bluetooth, inp, out,
            tx = FrameCipher(keys.copyOfRange(0, 32)),
            rx = FrameCipher(keys.copyOfRange(32, 64)),
            peerName = reply.optString("name", target.macName))

        s.sendJson(JSONObject().put("t", "auth"))
        val ack = s.read()
        require(ack is Msg.Json && ack.obj.optString("t") == "auth") { "auth failed" }
        return s
    }

    /** Bluetooth handshakes that failed in a row. While the Mac sleeps something on its side keeps
     *  reopening the pipe every 15 s without answering (Dec 18: ~90 log lines a night), so after
     *  two failures the repeats are logged only every 20th time. */
    val btFails = java.util.concurrent.atomic.AtomicInteger()
    fun btQuiet(): Boolean { val n = btFails.get(); return n >= 2 && n % 20 != 19 }

    /** Run the Orbit session over the Bluetooth LE (GATT) byte pipe. */
    fun attachStreams(input: java.io.InputStream, output: java.io.OutputStream, closer: java.io.Closeable) {
        if (!::app.isInitialized) { runCatching { closer.close() }; return }
        if (session?.viaBluetooth == false) diag("BT link while Wi-Fi link looked alive: replacing the stale Wi-Fi link")
        val target = Store.pairing(app) ?: run { runCatching { closer.close() }; return }
        scope.launch {
            // If the Mac's Bluetooth goes off mid-handshake (lid closed), Android may not report the
            // disconnect for many minutes (seen Nov 25: a pipe waited 13 min). Give up after 12 s.
            val watchdog = scope.launch {
                kotlinx.coroutines.delay(12_000)
                if (!btQuiet()) diag("Bluetooth link handshake: no answer from the Mac in 12 s, closing the pipe")
                runCatching { closer.close() }
            }
            val s = runCatching {
                handshake(input, output, closer, null, true, target, false)
            }.also { watchdog.cancel() }.getOrElse {
                val n = btFails.incrementAndGet()
                if (n <= 2 || n % 20 == 0)
                    diag("Bluetooth link handshake failed${if (n > 1) " ($n in a row)" else ""}: $it (${(closer as? GattPipe)?.stats ?: ""})")
                runCatching { closer.close() }; return@launch
            }
            val failed = btFails.getAndSet(0)
            if (failed > 2) diag("Bluetooth link handshake worked after $failed failed tries")
            runSession(s)
        }
    }

    val viaBluetooth = MutableStateFlow(false)

    private suspend fun runSession(s: Session) = coroutineScope {
        session?.let { if (it !== s) it.close() }   // Wi-Fi replaces Bluetooth
        session = s
        diag("link up via ${if (s.viaBluetooth) "Bluetooth" else "Wi-Fi"}")
        while (true) { val l = pendingDiag.poll() ?: break; send(JSONObject().put("t", "diag").put("m", l)) }
        viaBluetooth.value = s.viaBluetooth
        state.value = State.CONNECTED
        macName.value = s.peerName
        lastStatus?.let { send(it) }
        PhoneMedia.resend()
        sendLockState()

        val pinger = launch {
            while (isActive) {
                delay(60_000)
                send(JSONObject().put("t", "ping"))
            }
        }
        try {
            withContext(Dispatchers.IO) {
                while (isActive) {
                    val m = s.read()
                    lastRx = android.os.SystemClock.elapsedRealtime()
                    when (m) {
                        is Msg.Json -> handle(m.obj)
                        is Msg.Chunk -> FileSaver.chunk(m.id, m.data)
                    }
                }
            }
        } catch (_: Exception) {
        } finally {
            pinger.cancel()
            s.close()
            if (session === s) {
                session = null
                viaBluetooth.value = false
                FileSaver.abortAll(app)
                transfer.value = null
                state.value = if (Store.pairing(app) != null) State.SEARCHING else State.UNPAIRED
            }
        }
    }

    private fun handle(m: JSONObject) {
        handleNow(m)
    }

    private fun handleNow(m: JSONObject) {
        when (m.optString("t")) {
            "ping" -> send(JSONObject().put("t", "pong"))
            "clip" -> setClipboard(m.optString("text"))
            "url" -> openLink(m.optString("url"))
            "hosts" -> {
                val arr = m.optJSONArray("hosts") ?: JSONArray()
                val hosts = (0 until arr.length()).map { arr.optString(it) }.filter { it.isNotEmpty() }
                val name = m.optString("name").takeIf { it.isNotEmpty() }
                Store.updateHosts(app, hosts, name)
                Store.forgetRemoteHost(app)   // Tailscale support removed (8.4): drop the old saved address
                if (name != null) macName.value = name
            }
            "file_offer" -> runCatching {
                FileSaver.offer(app, UUID.fromString(m.getString("id")), m.optString("name", "file"),
                    m.optLong("size", -1), m.optBoolean("install", false), m.optString("kind", ""))
            }
            "file_end" -> runCatching { FileSaver.end(app, UUID.fromString(m.getString("id"))) }
            "file_cancel" -> runCatching { FileSaver.cancel(app, UUID.fromString(m.getString("id"))) }
            "notif_reply" -> {
                ActivityLog.add(app, "Mac replied to a notification")
                NotifListener.reply(m.optString("key"), m.optString("text"))
            }
            "notif_dismiss" -> NotifListener.dismiss(m.optString("key"))
            "pay_mode" -> scope.launch {
                val err = if (m.optBoolean("on")) PayMode.on(app, m.optInt("minutes", 15)) else PayMode.off(app)
                if (err != null) send(PayMode.state(app).put("err", err))
            }
            "pay_query" -> send(PayMode.state(app))
            "network_type" -> main.post { NetworkType.fromMac(app) }
            "usage_report" -> scope.launch { UsageReport.send(app) }
            "lock_phone" -> {
                ActivityLog.add(app, "Mac locked the phone")
                main.post {
                    ClipWatcher.instance?.lockScreen() ?: diag("lock: Orbit's accessibility service is off")
                }
            }
            "sms_threads" -> scope.launch { send(PhoneComms.threads(app)) }
            "sms_thread" -> scope.launch { send(PhoneComms.thread(app, m.optString("address"))) }
            "sms_send" -> scope.launch {
                val addr = m.optString("address")
                val err = PhoneComms.send(app, addr, m.optString("text"))
                send(JSONObject().put("t", "sms_sent").put("address", addr).put("err", err ?: ""))
                Thread.sleep(1500)   // the phone files the sent message; then refresh the chat
                send(PhoneComms.thread(app, addr))
            }
            "call_answer" -> PhoneComms.answer(app)
            "call_end" -> PhoneComms.end(app)
            "call_dial" -> scope.launch {
                PhoneComms.dial(app, m.optString("number"))?.let { send(JSONObject().put("t", "call_error").put("msg", it)) }
            }
            "calls_query" -> scope.launch { send(PhoneComms.recentCalls(app)) }
            "contacts_query" -> scope.launch { send(PhoneComms.contacts(app, m.optBoolean("photos", false))) }
            "gallery_list" -> scope.launch {
                send(Gallery.list(app, m.optString("kind", "photos"),
                    m.optString("album").takeIf { it.isNotEmpty() }, m.optInt("page", 0)))
            }
            "gallery_delete" -> scope.launch {
                val kind = m.optString("kind")
                val ids = m.optJSONArray("ids") ?: org.json.JSONArray()
                var deleted = 0
                run {
                    // Android's own delete request ("Media management" lets it skip the question).
                    val uris = (0 until ids.length()).mapNotNull { Gallery.uri(app, kind, ids.optLong(it)) }
                    if (!DeleteActivity.allowed(app)) diag("delete: allow Media management for Orbit on the phone (else the phone asks each time)")
                    if (DeleteActivity.delete(app, uris)) deleted = uris.size
                    diag("delete ${uris.size} item(s) without helper: ${if (deleted > 0) "ok" else "refused or not confirmed"}")
                }
                ActivityLog.add(app, "Mac deleted $deleted item(s) from the phone")
                send(JSONObject().put("t", "gallery_deleted").put("count", deleted).put("asked", ids.length()))
            }
            "gallery_thumbs" -> scope.launch {
                val ids = m.optJSONArray("ids") ?: org.json.JSONArray()
                Gallery.thumbs(app, m.optString("kind"), (0 until ids.length()).map { ids.optLong(it) }).forEach { send(it) }
            }
            "gallery_get" -> scope.launch {
                val kind = m.optString("kind")
                val ids = m.optJSONArray("ids") ?: org.json.JSONArray()
                ActivityLog.add(app, "Mac copied ${ids.length()} item(s) from the phone")
                for (i in 0 until ids.length()) {
                    val id = ids.optLong(i)
                    // "gallery:<id>" lets the Mac match the file to a drag in progress.
                    Gallery.uri(app, kind, id)?.let { sendUris(app, listOf(it), kind = "gallery:$id") }
                }
            }
            "sleep" -> {
                sleeping = m.optBoolean("on")
                diag("sleep mode ${if (sleeping) "on" else "off"}")
            }
            "shots" -> Screenshots.enabled = m.optBoolean("on", true)
            "wifi_list" -> scope.launch { send(Panels.wifi(app)) }
            "wifi_connect" -> scope.launch {
                val err = Panels.connectWifi(app, m)
                send(JSONObject().put("t", "panel_result").put("err", err ?: ""))
                Thread.sleep(4000)
                send(Panels.wifi(app))
                send(ControlCenter.state(app))
            }
            "bt_list" -> scope.launch { send(Panels.bluetooth(app)) }
            "apps_query" -> scope.launch {
                val pm = app.packageManager
                val intent = android.content.Intent(android.content.Intent.ACTION_MAIN)
                    .addCategory(android.content.Intent.CATEGORY_LAUNCHER)
                val list = org.json.JSONArray()
                pm.queryIntentActivities(intent, 0)
                    .map { it.activityInfo.packageName to it.loadLabel(pm).toString() }
                    .filter { it.first != app.packageName }
                    .distinctBy { it.first }
                    .sortedBy { it.second.lowercase() }
                    .forEach { (pkg, label) -> list.put(JSONObject().put("pkg", pkg).put("label", label)) }
                send(JSONObject().put("t", "apps_list").put("apps", list))
            }
            "app_icons" -> scope.launch {
                // Small PNG icons for the Mac launcher, a few at a time.
                val pm = app.packageManager
                val pkgs = m.optJSONArray("pkgs") ?: org.json.JSONArray()
                var batch = JSONObject()
                for (i in 0 until pkgs.length()) {
                    val pkg = pkgs.optString(i)
                    val png = runCatching {
                        val d = pm.getApplicationIcon(pkg)
                        val bmp = android.graphics.Bitmap.createBitmap(96, 96, android.graphics.Bitmap.Config.ARGB_8888)
                        val c = android.graphics.Canvas(bmp)
                        d.setBounds(0, 0, 96, 96)
                        d.draw(c)
                        val out = java.io.ByteArrayOutputStream()
                        bmp.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, out)
                        android.util.Base64.encodeToString(out.toByteArray(), android.util.Base64.NO_WRAP)
                    }.getOrNull() ?: continue
                    batch.put(pkg, png)
                    if (batch.length() >= 12) {
                        send(JSONObject().put("t", "app_icons").put("icons", batch)); batch = JSONObject()
                    }
                }
                if (batch.length() > 0) send(JSONObject().put("t", "app_icons").put("icons", batch))
            }
            "cc_query" -> scope.launch { send(ControlCenter.state(app)) }
            "cc_set" -> scope.launch {
                val key = m.optString("key")
                ActivityLog.add(app, "Mac changed $key")
                val err = ControlCenter.set(app, key, m)
                diag("Control Center $key ${m.opt("value") ?: m.opt("on") ?: m.opt("mode") ?: ""}: ${err ?: "done"}")
                Thread.sleep(700)   // let the setting settle before reading it back
                send(ControlCenter.state(app).apply { if (err != null) put("err", err) })
            }
            "hotspot_query" -> send(JSONObject().put("t", "hotspot_state").put("on", HotspotBrain.isHotspotOn()))
            "locate" -> scope.launch {
                ActivityLog.add(app, "Mac looked up where the phone is")
                send(Locator.locate(app))
            }
            "ring" -> { ActivityLog.add(app, "Mac rang the phone"); Ringer.start(app) }
            "media_cmd" -> PhoneMedia.command(m.optString("cmd"), m.optLong("pos"))
            "info_query" -> send(PhoneInfo.read(app))
            "ring_stop" -> Ringer.stop(app)
            "unpair" -> {
                Store.clearPairing(app)
                session?.close()
            }
        }
    }

    @Volatile private var lastClip: String? = null

    /** True if [text] is new (not just sent, not just received from the Mac). Remembers it. */
    fun shouldSendClip(text: String): Boolean {
        if (text == lastClip) return false
        lastClip = text
        return true
    }

    /** Clipboard image/file that came from the Mac (so it isn't sent straight back). */
    fun markClipFromMac(uri: String) { lastClip = uri }

    private fun setClipboard(text: String) {
        if (text.isEmpty()) return
        lastClip = text
        main.post {
            val cm = app.getSystemService(ClipboardManager::class.java)
            cm?.setPrimaryClip(ClipData.newPlainText("From Mac", text).markFromOrbit())
        }
    }
}
