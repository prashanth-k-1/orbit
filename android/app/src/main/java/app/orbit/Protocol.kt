package app.orbit

import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.Socket
import java.nio.ByteBuffer
import java.security.SecureRandom
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** See PROTOCOL.md — must match the Mac app exactly. */
object OrbitCrypto {
    private val rng = SecureRandom()

    fun random(count: Int) = ByteArray(count).also { rng.nextBytes(it) }

    /** RFC 5869 HKDF-SHA256. */
    fun hkdf(ikm: ByteArray, salt: ByteArray, info: ByteArray, length: Int): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(salt, "HmacSHA256"))
        val prk = mac.doFinal(ikm)
        mac.init(SecretKeySpec(prk, "HmacSHA256"))
        val out = ByteArrayOutputStream()
        var block = ByteArray(0)
        var i = 1
        while (out.size() < length) {
            mac.update(block)
            mac.update(info)
            mac.update(i.toByte())
            block = mac.doFinal()
            out.write(block)
            i++
        }
        return out.toByteArray().copyOf(length)
    }
}

/** AES-256-GCM with an implicit per-direction counter nonce. */
class FrameCipher(key: ByteArray) {
    private val keySpec = SecretKeySpec(key, "AES")
    private var counter = 0L

    private fun nextNonce(): ByteArray =
        ByteBuffer.allocate(12).putInt(0).putLong(counter++).array()

    fun seal(plain: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, keySpec, GCMParameterSpec(128, nextNonce()))
        return c.doFinal(plain)
    }

    fun open(body: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, keySpec, GCMParameterSpec(128, nextNonce()))
        return c.doFinal(body)
    }
}

object Frames {
    const val MAX = 2 * 1024 * 1024

    fun write(out: DataOutputStream, body: ByteArray) {
        out.writeInt(body.size)
        out.write(body)
        out.flush()
    }

    fun read(inp: DataInputStream): ByteArray {
        val n = inp.readInt()
        if (n <= 0 || n > MAX) throw IOException("Bad frame size $n")
        return ByteArray(n).also { inp.readFully(it) }
    }
}

sealed class Msg {
    class Json(val obj: JSONObject) : Msg()
    class Chunk(val id: UUID, val data: ByteArray) : Msg()
}

/** One authenticated, encrypted connection to the Mac. */
class Session(
    private val closer: java.io.Closeable,
    private val socket: Socket?,
    val viaBluetooth: Boolean,
    private val inp: DataInputStream,
    private val out: DataOutputStream,
    private val tx: FrameCipher,
    private val rx: FrameCipher,
    val peerName: String,
) {
    @Synchronized
    private fun sendPlain(plain: ByteArray) {
        Frames.write(out, tx.seal(plain))
    }

    fun sendRaw(plain: ByteArray) = sendPlain(plain)

    fun sendJson(obj: JSONObject) {
        val json = obj.toString().toByteArray(Charsets.UTF_8)
        val plain = ByteArray(json.size + 1)
        System.arraycopy(json, 0, plain, 1, json.size)
        sendPlain(plain)
    }

    fun sendChunk(id: UUID, buf: ByteArray, len: Int) {
        val plain = ByteArray(17 + len)
        plain[0] = 1
        ByteBuffer.wrap(plain, 1, 16).putLong(id.mostSignificantBits).putLong(id.leastSignificantBits)
        System.arraycopy(buf, 0, plain, 17, len)
        sendPlain(plain)
    }

    fun read(): Msg {
        val plain = rx.open(Frames.read(inp))
        if (plain.isEmpty()) throw IOException("Empty message")
        return when (plain[0].toInt()) {
            0 -> Msg.Json(JSONObject(String(plain, 1, plain.size - 1, Charsets.UTF_8)))
            1 -> {
                if (plain.size < 17) throw IOException("Short chunk")
                val bb = ByteBuffer.wrap(plain, 1, 16)
                val id = UUID(bb.long, bb.long)
                Msg.Chunk(id, plain.copyOfRange(17, plain.size))
            }
            else -> throw IOException("Unknown kind")
        }
    }

    fun setReadTimeout(ms: Int) {
        socket?.soTimeout = ms
    }

    fun close() {
        runCatching { closer.close() }
    }
}
