package app.orbit

import android.Manifest
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.lifecycleScope
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {

    private var notifPermission by mutableStateOf(true)
    private var listenerEnabled by mutableStateOf(true)
    private var batteryUnrestricted by mutableStateOf(true)
    private var forwardNotifs by mutableStateOf(true)
    private var clipWatcher by mutableStateOf(true)
    private var mediaManage by mutableStateOf(true)
    private var btPermission by mutableStateOf(true)
    private var commsPermission by mutableStateOf(true)
    private var shotsPermission by mutableStateOf(true)
    private var findPermission by mutableStateOf(true)
    private var usageAccess by mutableStateOf(true)
    private var selfUpdates by mutableStateOf(true)

    private val requestNotifPermission =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { refresh() }

    private val requestCommsPermission =
        registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { refresh() }

    private val requestBtPermission =
        registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
            refresh()
            BleLink.start(this)
        }

    private val pickFiles =
        registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
            if (uris.isNotEmpty()) lifecycleScope.launch {
                val ok = OrbitLink.sendUris(this@MainActivity, uris)
                toast(if (ok) "Sent to ${OrbitLink.macName.value ?: "Mac"}" else "Couldn't send")
            }
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        CrashLog.install(this)
        enableEdgeToEdge()
        OrbitService.start(this)
        handlePairIntent(intent)

        setContent {
            OrbitTheme {
                LaunchedEffect(Unit) {
                    OrbitLink.events.collect { toast(it) }
                }
                Home()
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handlePairIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        OrbitLink.checkAlive()
        refresh()
    }

    private fun refresh() {
        notifPermission = Build.VERSION.SDK_INT < 33 ||
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        listenerEnabled = NotifListener.isEnabled(this)
        batteryUnrestricted = getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(packageName)
        forwardNotifs = Store.forwardNotifications(this)
        clipWatcher = ClipWatcher.isEnabled(this) || PayMode.isOn(this)   // off on purpose during Payment mode
        usageAccess = PayMode.hasUsageAccess(this)
        selfUpdates = packageManager.canRequestPackageInstalls()
        mediaManage = DeleteActivity.allowed(this) || Build.VERSION.SDK_INT < 31
        btPermission = BleLink.hasPermissions(this)
        commsPermission = PhoneComms.hasPermissions(this)
        shotsPermission = Screenshots.hasPermission(this)
        findPermission = Locator.hasPermission(this) && Locator.hasBackground(this)
        if (shotsPermission) Screenshots.start(this)
        ActivityLog.load(this)
        if (btPermission) BleLink.start(this)
    }

    /** A pairing link opened from outside Orbit (camera app, browser, another app): always ask first,
     *  so a web page can't quietly link this phone to someone else's Mac. */
    private fun handlePairIntent(intent: Intent?) {
        val data = intent?.dataString ?: return
        intent.data = null
        val p = Pairing.fromUri(data) ?: run { toast("That isn't an Orbit pairing code"); return }
        val replacing = Store.pairing(this)?.let { it.macId != p.macId } == true
        android.app.AlertDialog.Builder(this)
            .setTitle("Pair with “${p.macName}”?")
            .setMessage("This Mac will receive this phone's notifications, messages, calls and codes." +
                (if (replacing) "\n\nIt replaces the Mac Orbit is paired with now." else "") +
                "\n\nOnly continue if you just showed the pairing code on your own Mac.")
            .setPositiveButton("Pair") { _, _ -> startPairing(data) }
            .setNegativeButton("Cancel", null)
            .show()
    }

    private fun startPairing(text: String) {
        val p = Pairing.fromUri(text)
        if (p == null) {
            toast("That isn't an Orbit pairing code")
            return
        }
        toast("Pairing with ${p.macName}…")
        OrbitService.start(this)
        OrbitLink.pair(p)
    }

    private fun scanQr() {
        val options = GmsBarcodeScannerOptions.Builder()
            .setBarcodeFormats(Barcode.FORMAT_QR_CODE)
            .build()
        GmsBarcodeScanning.getClient(this, options).startScan()
            .addOnSuccessListener { code -> code.rawValue?.let { startPairing(it) } }
            .addOnFailureListener { toast("Scanner unavailable. Scan the code with your camera app instead.") }
    }

    private fun sendClipboard() {
        val text = getSystemService(ClipboardManager::class.java).primaryClip
            ?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()
        if (text.isNullOrEmpty()) {
            toast("Clipboard is empty")
            return
        }
        OrbitLink.sendText(text)
        toast("Sent to ${OrbitLink.macName.value ?: "Mac"}")
    }

    private fun toast(msg: String) = Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()

    // ---------------- UI ----------------

    @Composable
    private fun Home() {
        val state by OrbitLink.state.collectAsState()
        val mac by OrbitLink.macName.collectAsState()
        val transfer by OrbitLink.transfer.collectAsState()

        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(
                Modifier
                    .safeDrawingPadding()
                    .verticalScroll(rememberScrollState())
                    .padding(horizontal = 24.dp, vertical = 16.dp),
            ) {
                Text("Orbit", fontSize = 28.sp, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.height(24.dp))

                StatusCard(state, mac)
                Spacer(Modifier.height(16.dp))

                if (state == OrbitLink.State.UNPAIRED) {
                    Button(onClick = ::scanQr, modifier = Modifier.fillMaxWidth().height(52.dp),
                        shape = RoundedCornerShape(16.dp)) {
                        Text("Pair with your Mac", fontSize = 16.sp)
                    }
                    Spacer(Modifier.height(10.dp))
                    Text(
                        "On your Mac, open Orbit from the menu bar and click “Pair a phone”, then scan the code.",
                        fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                } else {
                    val enabled = state == OrbitLink.State.CONNECTED
                    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        ActionTile(R.drawable.ic_upload, "Send files", enabled, Modifier.weight(1f)) {
                            pickFiles.launch(arrayOf("*/*"))
                        }
                        ActionTile(R.drawable.ic_paste, "Send clipboard", enabled, Modifier.weight(1f)) {
                            sendClipboard()
                        }
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        ActionTile(R.drawable.ic_laptop, "Mac remote", enabled, Modifier.weight(1f)) {
                            startActivity(Intent(this@MainActivity, MacRemoteActivity::class.java))
                        }
                        Spacer(Modifier.weight(1f))
                    }
                    AnimatedVisibility(transfer != null) {
                        transfer?.let { TransferRow(it) }
                    }
                }

                val missing = !notifPermission || !listenerEnabled || !batteryUnrestricted || !clipWatcher || !btPermission || !commsPermission || !shotsPermission || !findPermission || !mediaManage || !usageAccess || !selfUpdates
                if (missing) {
                    SectionTitle("Finish setup")
                    if (!notifPermission) SetupRow("Allow notifications", "So Orbit can show files and links from your Mac") {
                        if (Build.VERSION.SDK_INT >= 33) requestNotifPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
                    }
                    if (!listenerEnabled) SetupRow("Mirror notifications",
                        if (Build.VERSION.SDK_INT >= 33) "Show this phone's notifications on your Mac. Greyed out? App info › ⋮ › Allow restricted settings"
                        else "Show this phone's notifications on your Mac") {
                        startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
                    }
                    if (!clipWatcher) SetupRow("Copy to Mac & lock",
                        if (Build.VERSION.SDK_INT >= 33) "Accessibility → Orbit → on. Greyed out? App info › ⋮ › Allow restricted settings"
                        else "Settings → Accessibility → Orbit → turn on") {
                        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                    }
                    if (!selfUpdates) SetupRow("Updates from your Mac", "Allow Orbit to install its own updates (no tap each time)") {
                        runCatching { startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName"))) }
                    }
                    if (!usageAccess) SetupRow("Banking apps", "Allow Usage access so Orbit knows when you leave a banking app") {
                        runCatching { startActivity(Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS)) }
                    }
                    if (!btPermission) SetupRow("Stay connected without Wi-Fi", "Allow Nearby devices so your Mac can reach the phone over Bluetooth") {
                        if (Build.VERSION.SDK_INT >= 31) requestBtPermission.launch(arrayOf(
                            Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.BLUETOOTH_ADVERTISE))
                    }
                    if (!findPermission) SetupRow("Find my phone", "See where your phone is on a map from your Mac") {
                        if (!Locator.hasPermission(this@MainActivity))
                            requestCommsPermission.launch(arrayOf(android.Manifest.permission.ACCESS_FINE_LOCATION,
                                android.Manifest.permission.ACCESS_COARSE_LOCATION))
                        else   // Android asks for "Allow all the time" on its own screen
                            requestCommsPermission.launch(arrayOf(android.Manifest.permission.ACCESS_BACKGROUND_LOCATION))
                    }
                    if (!shotsPermission) SetupRow("Photos on Mac", "Browse photos and videos from your Mac; screenshots appear there, ready to paste") {
                        requestCommsPermission.launch(
                            if (android.os.Build.VERSION.SDK_INT >= 33)
                                arrayOf(android.Manifest.permission.READ_MEDIA_IMAGES, android.Manifest.permission.READ_MEDIA_VIDEO)
                            else arrayOf(Screenshots.permission))
                    }
                    if (!mediaManage) SetupRow("Delete photos from Mac", "Allow Media management so deleting doesn't ask on the phone each time") {
                        runCatching { startActivity(Intent(Settings.ACTION_REQUEST_MANAGE_MEDIA, android.net.Uri.parse("package:$packageName"))) }
                    }
                    if (!commsPermission) SetupRow("Messages & calls on Mac", "Texts, codes and calls on your Mac") {
                        requestCommsPermission.launch(PhoneComms.PERMISSIONS)
                    }
                    if (!batteryUnrestricted) SetupRow("Stay connected", "Let Orbit run in the background without being stopped") {
                        startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                            Uri.parse("package:$packageName")))
                    }
                }

                SectionTitle("Settings")
                Row(
                    Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp))
                        .clickable { startActivity(Intent(this@MainActivity, SignalFinderActivity::class.java)) }
                        .padding(vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(Modifier.weight(1f)) {
                        Text("Signal finder", fontSize = 16.sp)
                        Text("Find the spot at home with the best 5G/4G and Wi-Fi", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    Text("Open", color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.Medium)
                }
                Row(
                    Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp))
                        .clickable { if (!NetworkType.open(this@MainActivity)) toast("This phone doesn't have the network type screen") }
                        .padding(vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(Modifier.weight(1f)) {
                        Text("Network type", fontSize = 16.sp)
                        Text("5G only: choose NR only", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    Text("Open", color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.Medium)
                }
                ToggleRow("Show notifications on Mac", forwardNotifs) {
                    forwardNotifs = it
                    Store.setForwardNotifications(this@MainActivity, it)
                }
                val activity by ActivityLog.entries.collectAsState()
                if (activity.isNotEmpty()) {
                    SectionTitle("Recent activity from your Mac")
                    activity.take(8).forEach { e ->
                        Row(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
                            Text(e.text, fontSize = 14.sp, modifier = Modifier.weight(1f))
                            Text(ActivityLog.format(e), fontSize = 12.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                }

                if (state != OrbitLink.State.UNPAIRED) {
                    Spacer(Modifier.height(24.dp))
                    TextButton(onClick = { OrbitLink.unpair() }) {
                        Text("Unpair ${mac ?: "Mac"}", color = MaterialTheme.colorScheme.error)
                    }
                }
            }
        }
    }

    @Composable
    private fun StatusCard(state: OrbitLink.State, mac: String?) {
        val (dot, line) = when (state) {
            OrbitLink.State.CONNECTED -> Connected to "Connected"
            OrbitLink.State.SEARCHING -> Searching to "Looking for your Mac…"
            OrbitLink.State.UNPAIRED -> MaterialTheme.colorScheme.outline to "Not paired"
        }
        Surface(shape = RoundedCornerShape(24.dp), color = MaterialTheme.colorScheme.surfaceContainerHigh,
            modifier = Modifier.fillMaxWidth()) {
            Row(Modifier.padding(20.dp), verticalAlignment = Alignment.CenterVertically) {
                Box(
                    Modifier.size(52.dp).clip(CircleShape).background(MaterialTheme.colorScheme.surfaceContainerHighest),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(painterResource(R.drawable.ic_laptop), null, Modifier.size(26.dp))
                }
                Spacer(Modifier.width(16.dp))
                Column(Modifier.weight(1f)) {
                    Text(if (state == OrbitLink.State.UNPAIRED) "No Mac yet" else mac ?: "Mac",
                        fontSize = 18.sp, fontWeight = FontWeight.SemiBold,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Spacer(Modifier.height(4.dp))
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Box(Modifier.size(8.dp).clip(CircleShape).background(dot))
                        Spacer(Modifier.width(8.dp))
                        Text(line, fontSize = 14.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
            }
        }
    }

    @Composable
    private fun ActionTile(icon: Int, label: String, enabled: Boolean, modifier: Modifier, onClick: () -> Unit) {
        Surface(
            shape = RoundedCornerShape(20.dp),
            color = MaterialTheme.colorScheme.surfaceContainer,
            modifier = modifier
                .height(96.dp)
                .clip(RoundedCornerShape(20.dp))
                .clickable(enabled = enabled, onClick = onClick),
        ) {
            val alpha = if (enabled) 1f else 0.4f
            Column(Modifier.fillMaxSize().padding(16.dp)) {
                Icon(painterResource(icon), null, Modifier.size(24.dp),
                    tint = MaterialTheme.colorScheme.primary.copy(alpha = alpha))
                Spacer(Modifier.weight(1f))
                Text(label, fontSize = 15.sp, fontWeight = FontWeight.Medium,
                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = alpha))
            }
        }
    }

    @Composable
    private fun TransferRow(t: OrbitLink.Transfer) {
        Column(Modifier.padding(top = 16.dp)) {
            Row {
                Text(if (t.outgoing) "Sending" else "Receiving", fontSize = 13.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                Spacer(Modifier.width(6.dp))
                Text(t.name, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f))
                Text("${(t.progress * 100).toInt()}%", fontSize = 13.sp)
            }
            Spacer(Modifier.height(8.dp))
            LinearProgressIndicator(progress = { t.progress }, modifier = Modifier.fillMaxWidth())
        }
    }

    @Composable
    private fun SectionTitle(text: String) {
        Text(text, fontSize = 13.sp, fontWeight = FontWeight.Medium,
            color = MaterialTheme.colorScheme.primary,
            modifier = Modifier.padding(top = 32.dp, bottom = 8.dp))
    }

    @Composable
    private fun SetupRow(title: String, subtitle: String, onClick: () -> Unit) {
        Row(
            Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable(onClick = onClick)
                .padding(vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(Modifier.weight(1f)) {
                Text(title, fontSize = 16.sp)
                Text(subtitle, fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Text("Allow", color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.Medium)
        }
    }

    @Composable
    private fun ToggleRow(title: String, checked: Boolean, onChange: (Boolean) -> Unit) {
        Row(
            Modifier.fillMaxWidth().padding(vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(title, fontSize = 16.sp, modifier = Modifier.weight(1f))
            Switch(checked = checked, onCheckedChange = onChange)
        }
    }
}
