package app.orbit

import android.Manifest
import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.CallLog
import android.provider.ContactsContract
import android.provider.Telephony
import android.telecom.TelecomManager
import android.telephony.PhoneNumberUtils
import android.telephony.SmsManager
import android.telephony.TelephonyManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.Base64
import java.io.ByteArrayOutputStream
import org.json.JSONArray
import org.json.JSONObject

/** SMS and calls on the Mac: read, send, notify, answer, decline, call back. */
@SuppressLint("MissingPermission")
object PhoneComms {
    val PERMISSIONS = arrayOf(
        Manifest.permission.READ_SMS, Manifest.permission.RECEIVE_SMS, Manifest.permission.SEND_SMS,
        Manifest.permission.READ_PHONE_STATE, Manifest.permission.READ_CALL_LOG,
        Manifest.permission.ANSWER_PHONE_CALLS, Manifest.permission.CALL_PHONE,
        Manifest.permission.READ_CONTACTS,
    )

    fun hasPermissions(ctx: Context) = PERMISSIONS.all {
        ctx.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
    }

    private fun granted(ctx: Context, p: String) = ctx.checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED

    // MARK: Contacts

    private val nameCache = HashMap<String, String>()

    fun nameFor(ctx: Context, number: String?): String {
        if (number.isNullOrBlank() || !granted(ctx, Manifest.permission.READ_CONTACTS)) return ""
        nameCache[number]?.let { return it }
        val name = runCatching {
            ctx.contentResolver.query(
                Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number)),
                arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME), null, null, null
            )?.use { if (it.moveToFirst()) it.getString(0) else null }
        }.getOrNull() ?: ""
        nameCache[number] = name
        return name
    }

    // MARK: SMS

    /** Latest conversations: one row per address, newest first. */
    fun threads(ctx: Context): JSONObject {
        val list = JSONArray()
        if (granted(ctx, Manifest.permission.READ_SMS)) runCatching {
            val seen = HashSet<String>()
            ctx.contentResolver.query(
                Telephony.Sms.CONTENT_URI,
                arrayOf(Telephony.Sms.ADDRESS, Telephony.Sms.BODY, Telephony.Sms.DATE, Telephony.Sms.TYPE, Telephony.Sms.READ,
                        Telephony.Sms.THREAD_ID),
                null, null, "${Telephony.Sms.DATE} DESC"
            )?.use { c ->
                while (c.moveToNext() && list.length() < 60) {
                    val addr = c.getString(0) ?: continue
                    val key = PhoneNumberUtils.normalizeNumber(addr).takeLast(10).ifEmpty { addr }
                    if (!seen.add(key)) continue
                    list.put(JSONObject()
                        .put("address", addr)
                        .put("name", nameFor(ctx, addr))
                        .put("snippet", (c.getString(1) ?: "").take(120))
                        .put("date", c.getLong(2))
                        .put("out", c.getInt(3) != Telephony.Sms.MESSAGE_TYPE_INBOX)
                        .put("unread", c.getInt(4) == 0)
                        .put("thread", c.getLong(5)))
                }
            }
        }.onFailure { OrbitLink.diag("SMS list failed: $it") }
        return JSONObject().put("t", "sms_threads").put("threads", list)
            .put("allowed", hasPermissions(ctx))
    }

    /** Newest received text from the last 3 minutes: (address, body), or null. */
    fun latestInbox(ctx: Context): Pair<String, String>? {
        if (!granted(ctx, Manifest.permission.READ_SMS)) return null
        return runCatching {
            ctx.contentResolver.query(
                Telephony.Sms.Inbox.CONTENT_URI,
                arrayOf(Telephony.Sms.ADDRESS, Telephony.Sms.BODY, Telephony.Sms.DATE),
                null, null, "${Telephony.Sms.DATE} DESC"
            )?.use { c ->
                if (!c.moveToFirst()) return@use null
                val date = c.getLong(2)
                if (System.currentTimeMillis() - date > 180_000) return@use null
                val body = c.getString(1) ?: return@use null
                (c.getString(0) ?: "") to body
            }
        }.getOrNull()
    }

    /** Messages with one address (oldest first, last 150). */
    fun thread(ctx: Context, address: String): JSONObject {
        val msgs = JSONArray()
        if (granted(ctx, Manifest.permission.READ_SMS)) runCatching {
            val rows = ArrayList<JSONObject>()
            ctx.contentResolver.query(
                Telephony.Sms.CONTENT_URI,
                arrayOf(Telephony.Sms.ADDRESS, Telephony.Sms.BODY, Telephony.Sms.DATE, Telephony.Sms.TYPE, Telephony.Sms._ID),
                null, null, "${Telephony.Sms.DATE} DESC"
            )?.use { c ->
                while (c.moveToNext() && rows.size < 150) {
                    val a = c.getString(0) ?: continue
                    if (!PhoneNumberUtils.compare(a, address)) continue
                    rows.add(JSONObject()
                        .put("body", c.getString(1) ?: "")
                        .put("date", c.getLong(2))
                        .put("out", c.getInt(3) != Telephony.Sms.MESSAGE_TYPE_INBOX)
                        .put("id", c.getLong(4)))
                }
            }
            rows.asReversed().forEach { msgs.put(it) }
        }.onFailure { OrbitLink.diag("SMS chat failed: $it") }
        return JSONObject().put("t", "sms_list").put("address", address).put("msgs", msgs)
    }

    fun send(ctx: Context, address: String, text: String): String? {
        if (!granted(ctx, Manifest.permission.SEND_SMS)) return "Allow Messages & calls in Orbit on the phone"
        return runCatching {
            val sms = if (android.os.Build.VERSION.SDK_INT >= 31) ctx.getSystemService(SmsManager::class.java)
                      else @Suppress("DEPRECATION") SmsManager.getDefault()
            sms.sendMultipartTextMessage(address, null, sms.divideMessage(text), null, null)
            ActivityLog.add(ctx, "Mac sent an SMS to $address")
            null
        }.getOrElse { "Couldn't send: ${it.message}" }
    }

    // MARK: Calls

    fun answer(ctx: Context) = runCatching {
        ctx.getSystemService(TelecomManager::class.java).acceptRingingCall()
        ActivityLog.add(ctx, "Mac answered a call")
    }

    fun end(ctx: Context) = runCatching {
        @Suppress("DEPRECATION")
        ctx.getSystemService(TelecomManager::class.java).endCall()
        ActivityLog.add(ctx, "Mac ended a call")
    }

    fun dial(ctx: Context, number: String): String? {
        val clean = number.filter { it.isDigit() || it == '+' || it == '*' || it == '#' }
        if (clean.isEmpty()) return "No number"
        if (!granted(ctx, Manifest.permission.CALL_PHONE)) return "Allow Messages & calls in Orbit on the phone"
        return runCatching {
            ctx.getSystemService(TelecomManager::class.java).placeCall(Uri.fromParts("tel", clean, null), null)
            ActivityLog.add(ctx, "Mac called $clean")
            null
        }.getOrElse { "Couldn't call: ${it.message}" }
    }

    fun recentCalls(ctx: Context): JSONObject {
        val list = JSONArray()
        if (granted(ctx, Manifest.permission.READ_CALL_LOG)) runCatching {
            ctx.contentResolver.query(
                CallLog.Calls.CONTENT_URI,
                arrayOf(CallLog.Calls.NUMBER, CallLog.Calls.CACHED_NAME, CallLog.Calls.TYPE,
                        CallLog.Calls.DATE, CallLog.Calls.DURATION),
                null, null, "${CallLog.Calls.DATE} DESC"
            )?.use { c ->
                while (c.moveToNext()) {
                    val type = when (c.getInt(2)) {
                        CallLog.Calls.INCOMING_TYPE -> "in"
                        CallLog.Calls.OUTGOING_TYPE -> "out"
                        CallLog.Calls.MISSED_TYPE -> "missed"
                        CallLog.Calls.REJECTED_TYPE -> "declined"
                        else -> "other"
                    }
                    list.put(JSONObject()
                        .put("number", c.getString(0) ?: "")
                        .put("name", c.getString(1) ?: "")
                        .put("type", type)
                        .put("date", c.getLong(3))
                        .put("dur", c.getLong(4)))
                    if (list.length() >= 60) break
                }
            }
        }.onFailure { OrbitLink.diag("Call list failed: $it") }
        return JSONObject().put("t", "calls_list").put("calls", list)
    }

    /** Contacts with phone numbers for the Mac's Calls › Contacts tab. Photos (64 px JPEG) only when asked (Wi-Fi). */
    fun contacts(ctx: Context, photos: Boolean): JSONObject {
        val list = JSONArray()
        val allowed = granted(ctx, Manifest.permission.READ_CONTACTS)
        if (allowed) runCatching {
            val seen = HashSet<String>()
            ctx.contentResolver.query(
                ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
                arrayOf(ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME, ContactsContract.CommonDataKinds.Phone.NUMBER,
                        ContactsContract.CommonDataKinds.Phone.PHOTO_THUMBNAIL_URI),
                null, null, "${ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} COLLATE NOCASE ASC"
            )?.use { c ->
                while (c.moveToNext() && list.length() < 1500) {
                    val name = c.getString(0) ?: continue
                    val number = c.getString(1) ?: continue
                    val key = name + "|" + PhoneNumberUtils.normalizeNumber(number).takeLast(10)
                    if (!seen.add(key)) continue
                    val o = JSONObject().put("name", name).put("number", number)
                    if (photos) c.getString(2)?.let { uri -> thumb(ctx, uri)?.let { o.put("photo", it) } }
                    list.put(o)
                }
            }
        }.onFailure { OrbitLink.diag("Contacts list failed: $it") }
        return JSONObject().put("t", "contacts").put("allowed", allowed).put("items", list)
    }

    /** Caller's contact photo (64 px JPEG, base64) for the Mac's call card, or null. */
    fun photoFor(ctx: Context, number: String?): String? {
        if (number.isNullOrBlank() || !granted(ctx, Manifest.permission.READ_CONTACTS)) return null
        val uri = runCatching {
            ctx.contentResolver.query(
                Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number)),
                arrayOf(ContactsContract.PhoneLookup.PHOTO_THUMBNAIL_URI), null, null, null
            )?.use { if (it.moveToFirst()) it.getString(0) else null }
        }.getOrNull() ?: return null
        return thumb(ctx, uri)
    }

    private fun thumb(ctx: Context, uri: String): String? = runCatching {
        ctx.contentResolver.openInputStream(Uri.parse(uri))?.use { input ->
            val b = BitmapFactory.decodeStream(input) ?: return null
            val small = Bitmap.createScaledBitmap(b, 64, 64, true)
            val out = ByteArrayOutputStream()
            small.compress(Bitmap.CompressFormat.JPEG, 70, out)
            Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
        }
    }.getOrNull()

}

/** New SMS → Mac (with reply and one-time-code copy). */
class SmsReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        if (intent.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION) return
        val parts = Telephony.Sms.Intents.getMessagesFromIntent(intent) ?: return
        val from = parts.firstOrNull()?.originatingAddress ?: return
        val body = parts.joinToString("") { it.messageBody ?: "" }
        OrbitLink.send(JSONObject()
            .put("t", "sms_new")
            .put("address", from)
            .put("name", PhoneComms.nameFor(ctx, from))
            .put("body", body)
            .put("date", System.currentTimeMillis()))
    }
}

/** Ringing / talking / hung up → Mac. */
class CallReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        if (intent.action != TelephonyManager.ACTION_PHONE_STATE_CHANGED) return
        val state = when (intent.getStringExtra(TelephonyManager.EXTRA_STATE)) {
            TelephonyManager.EXTRA_STATE_RINGING -> "ringing"
            TelephonyManager.EXTRA_STATE_OFFHOOK -> "active"
            else -> "idle"
        }
        @Suppress("DEPRECATION")
        val number = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER)
        // Android sends this twice (once without the number); skip the empty ringing one.
        if (state == "ringing" && number.isNullOrEmpty()) return
        OrbitLink.send(JSONObject()
            .put("t", "call_state")
            .put("state", state)
            .put("number", number ?: "")
            .put("name", PhoneComms.nameFor(ctx, number)))
        // Photo goes separately, after the ringing card is already showing (it's a few KB).
        if (state == "ringing") {
            val app = ctx.applicationContext
            kotlin.concurrent.thread {
                PhoneComms.photoFor(app, number)?.let {
                    OrbitLink.send(JSONObject().put("t", "call_photo").put("number", number ?: "").put("photo", it))
                }
            }
        }
    }

}
