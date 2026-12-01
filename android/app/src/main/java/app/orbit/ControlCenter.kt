package app.orbit

import android.app.NotificationManager
import android.bluetooth.BluetoothManager
import android.content.Context
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.location.LocationManager
import android.media.AudioManager
import android.net.wifi.WifiManager
import android.os.PowerManager
import android.provider.Settings
import org.json.JSONObject

/**
 * The phone's quick settings, read for the Mac's Orbit menu. Only a few can be switched from the Mac:
 * Android doesn't let normal apps switch Wi-Fi, data, Bluetooth, hotspot or battery saver.
 */
object ControlCenter {
    @Volatile private var torchOn = false
    private var torchWatching = false

    fun state(ctx: Context): JSONObject {
        watchTorch(ctx)
        val audio = ctx.getSystemService(AudioManager::class.java)
        val nm = ctx.getSystemService(NotificationManager::class.java)
        val ringer = when (audio.ringerMode) {
            AudioManager.RINGER_MODE_SILENT -> "silent"
            AudioManager.RINGER_MODE_VIBRATE -> "vibrate"
            else -> "normal"
        }
        val bright = runCatching {
            Settings.System.getInt(ctx.contentResolver, Settings.System.SCREEN_BRIGHTNESS)
        }.getOrDefault(128)
        val maxVol = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
        return JSONObject()
            .put("t", "cc_state")
            .put("wifi", ctx.getSystemService(WifiManager::class.java)?.isWifiEnabled == true)
            .put("data", Settings.Global.getInt(ctx.contentResolver, "mobile_data", 1) == 1)
            .put("bt", ctx.getSystemService(BluetoothManager::class.java)?.adapter?.isEnabled == true)
            .put("loc", ctx.getSystemService(LocationManager::class.java)?.isLocationEnabled == true)
            .put("dnd", nm.currentInterruptionFilter > NotificationManager.INTERRUPTION_FILTER_ALL)
            .put("saver", ctx.getSystemService(PowerManager::class.java)?.isPowerSaveMode == true)
            .put("torch", torchOn)
            .put("ringer", ringer)
            .put("vol", audio.getStreamVolume(AudioManager.STREAM_MUSIC).toDouble() / maxVol)
            .put("bright", bright / 255.0)
    }

    /** Applies one switch. Returns an error message, or null when done.
     *  Only what a normal app may do (Nov 25, owner: no Developer options, no tapping the screen):
     *  Focus (Do Not Disturb), ring / vibrate, location. */
    fun set(ctx: Context, key: String, m: JSONObject): String? {
        val on = m.optBoolean("on")
        return when (key) {
            // Ring / vibrate only: silent set by an app also turns on Do Not Disturb on this phone.
            "ringer" -> m.optString("mode", "normal").let { mode ->
                if (mode == "silent") "Silent isn't available (it would turn on Do Not Disturb). Use Focus." else Direct.ringer(ctx, mode)
            }

            "dnd" -> {
                // Orbit's notification access includes Do Not Disturb.
                val nm = ctx.getSystemService(android.app.NotificationManager::class.java)
                if (!nm.isNotificationPolicyAccessGranted) "Allow Do Not Disturb access for Orbit on the phone"
                else runCatching {
                    nm.setInterruptionFilter(if (on) android.app.NotificationManager.INTERRUPTION_FILTER_PRIORITY
                                             else android.app.NotificationManager.INTERRUPTION_FILTER_ALL)
                    null
                }.getOrElse { "Focus: ${it.message}" }
            }

            "loc" -> Direct.location(ctx, on)?.let { "The phone didn't switch location" }

            else -> "This switch only works on the phone"
        }
    }

    private fun watchTorch(ctx: Context) {
        if (torchWatching) return
        torchWatching = true
        runCatching {
            ctx.getSystemService(CameraManager::class.java).registerTorchCallback(object : CameraManager.TorchCallback() {
                override fun onTorchModeChanged(cameraId: String, enabled: Boolean) { torchOn = enabled }
            }, android.os.Handler(android.os.Looper.getMainLooper()))
        }
    }
}
