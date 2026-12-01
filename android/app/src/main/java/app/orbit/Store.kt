package app.orbit

import android.content.Context
import android.net.Uri
import android.provider.Settings
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

data class Pairing(
    val macId: String,
    val macName: String,
    val secret: ByteArray,
    val hosts: List<String>,
    val port: Int,
) {
    companion object {
        /** orbit://pair?v=1&id=..&n=..&p=..&h=ip1,ip2&k=<base64url> */
        fun fromUri(text: String): Pairing? = runCatching {
            val uri = Uri.parse(text.trim())
            if (uri.scheme != "orbit" || uri.host != "pair") return null
            val secret = Base64.decode(uri.getQueryParameter("k")!!,
                Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
            if (secret.size != 32) return null
            Pairing(
                macId = uri.getQueryParameter("id")!!,
                macName = uri.getQueryParameter("n") ?: "Mac",
                secret = secret,
                // Only Macs on the local network (Dec 1): a link can't point the phone at a server on the internet.
                hosts = uri.getQueryParameter("h").orEmpty().split(',').map { it.trim() }.filter { isLocalHost(it) },
                port = uri.getQueryParameter("p")?.toIntOrNull() ?: 47823,
            )
        }.getOrNull()
    }
}

/** 10.x, 172.16–31.x, 192.168.x, 169.254.x (private / link-local IPv4). */
fun isLocalHost(h: String): Boolean {
    val p = h.split('.').mapNotNull { it.toIntOrNull() }
    if (p.size != 4 || p.any { it !in 0..255 }) return false
    return p[0] == 10 || (p[0] == 172 && p[1] in 16..31) || (p[0] == 192 && p[1] == 168) || (p[0] == 169 && p[1] == 254)
}

/** Settings + pairing. The shared secret is encrypted with a key that never leaves the Android Keystore. */
object Store {
    private const val PREFS = "orbit"
    private const val KEY_ALIAS = "orbit_master"

    private fun prefs(ctx: Context) = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun deviceId(ctx: Context): String {
        val p = prefs(ctx)
        p.getString("deviceId", null)?.let { return it }
        val id = UUID.randomUUID().toString()
        p.edit().putString("deviceId", id).apply()
        return id
    }

    fun deviceName(ctx: Context): String =
        Settings.Global.getString(ctx.contentResolver, Settings.Global.DEVICE_NAME)
            ?.takeIf { it.isNotBlank() } ?: Build.MODEL

    fun pairing(ctx: Context): Pairing? {
        val p = prefs(ctx)
        val macId = p.getString("macId", null) ?: return null
        val enc = p.getString("secret", null) ?: return null
        val secret = runCatching { decrypt(Base64.decode(enc, Base64.NO_WRAP)) }.getOrNull() ?: return null
        return Pairing(
            macId = macId,
            macName = p.getString("macName", "Mac")!!,
            secret = secret,
            hosts = p.getString("hosts", "")!!.split(',').filter { it.isNotEmpty() },
            port = p.getInt("port", 47823),
        )
    }

    fun savePairing(ctx: Context, pairing: Pairing) {
        prefs(ctx).edit()
            .putString("macId", pairing.macId)
            .putString("macName", pairing.macName)
            .putString("secret", Base64.encodeToString(encrypt(pairing.secret), Base64.NO_WRAP))
            .putString("hosts", pairing.hosts.joinToString(","))
            .putInt("port", pairing.port)
            .apply()
    }

    fun updateHosts(ctx: Context, hosts: List<String>, name: String?) {
        if (prefs(ctx).getString("macId", null) == null) return
        val e = prefs(ctx).edit()
        if (hosts.isNotEmpty()) e.putString("hosts", hosts.joinToString(","))
        if (!name.isNullOrBlank()) e.putString("macName", name)
        e.apply()
    }

    /** Old Tailscale address saved by 7.7–8.3 (Tailscale support was removed in 8.4). */
    fun forgetRemoteHost(ctx: Context) {
        if (prefs(ctx).contains("remoteHost")) prefs(ctx).edit().remove("remoteHost").apply()
    }

    fun clearPairing(ctx: Context) {
        prefs(ctx).edit().remove("macId").remove("macName").remove("secret").remove("hosts").remove("port").remove("remoteHost").apply()
    }

    fun forwardNotifications(ctx: Context) = prefs(ctx).getBoolean("forwardNotifs", true)
    fun setForwardNotifications(ctx: Context, on: Boolean) =
        prefs(ctx).edit().putBoolean("forwardNotifs", on).apply()


    // --- Keystore helpers ---

    private fun masterKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return gen.generateKey()
    }

    private fun encrypt(plain: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, masterKey())
        return c.iv + c.doFinal(plain)
    }

    private fun decrypt(data: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, masterKey(), GCMParameterSpec(128, data.copyOfRange(0, 12)))
        return c.doFinal(data, 12, data.size - 12)
    }
}
