package com.lifeos.anyware

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.CallLog
import android.provider.ContactsContract
import android.provider.Telephony
import android.telecom.TelecomManager
import android.telephony.SmsManager
import android.telephony.TelephonyManager
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * SMS, the call log, contacts and the call state for the LifeOS channel (protocol 1.3,
 * lib/features/kanal/data/kanal_platform.dart). Dart asks for each feature's permissions when the user turns it on;
 * everything here checks them again and gives nothing without them.
 *
 * - `com.lifeos.anyware/kanal/telefon` (events, while a channel is open): `{t: "sms", ...}` for a new incoming SMS
 *   (a ContentObserver on content://sms: it gives the phone's own SMS id), `{t: "arama", state, number, name}` when
 *   the call state changes (the PHONE_STATE broadcast; the number only with READ_CALL_LOG).
 * - Methods on `com.lifeos.anyware/kanal` (through [KanalBridge]): smsThreads, callLog, contacts, sendSms,
 *   markSmsRead, placeCall, answerCall, endCall, telephonyPackages.
 *
 * Reading runs on a worker thread; answers go back on the main thread.
 */
object KanalTelefon {
    private const val TAG = "KanalTelefon"
    private const val THREADS = 50
    private const val PER_THREAD = 50
    private const val SCAN_LIMIT = 20_000
    private const val CALLS = 200
    private const val SENT_ACTION = "com.lifeos.anyware.KANAL_SMS_SENT"
    private const val SEND_LIMIT_MS = 120_000L

    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val sendCounter = AtomicInteger(0)

    @Volatile
    private var sink: EventChannel.EventSink? = null
    private var smsObserver: ContentObserver? = null
    private var phoneReceiver: BroadcastReceiver? = null

    // worker thread only
    private var lastSmsId = -1L
    private val names = HashMap<String, String>()

    // main thread only
    private var lastState: String = TelephonyManager.EXTRA_STATE_IDLE
    private var lastNumber = ""

    private val SMS_URI: Uri = Uri.parse("content://sms")
    private val INBOX_URI: Uri = Uri.parse("content://sms/inbox")

    fun streamHandler(context: Context) = object : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
            sink = events
            start(context)
        }

        override fun onCancel(arguments: Any?) {
            sink = null
            stop(context)
        }
    }

    private fun granted(context: Context, permission: String): Boolean =
        ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED

    private fun emit(event: Map<String, Any?>) {
        main.post { sink?.success(event) }
    }

    /** Runs [work] on the worker thread and answers [result] on the main thread. */
    fun async(result: MethodChannel.Result, work: () -> Any?) {
        worker.execute {
            try {
                val value = work()
                main.post { result.success(value) }
            } catch (e: Exception) {
                Log.w(TAG, "${e.message}")
                main.post { result.error("KANAL_TELEFON", e.message, null) }
            }
        }
    }

    // ── listening (only while Dart listens) ─────────────────────────────────

    @SuppressLint("UnspecifiedRegisterReceiverFlag")
    private fun start(context: Context) {
        stop(context)
        if (granted(context, Manifest.permission.READ_SMS)) {
            worker.execute { lastSmsId = newestInboxId(context) }
            val observer = object : ContentObserver(main) {
                override fun onChange(selfChange: Boolean) {
                    worker.execute { newSms(context) }
                }
            }
            try {
                context.contentResolver.registerContentObserver(SMS_URI, true, observer)
                smsObserver = observer
            } catch (e: Exception) {
                Log.w(TAG, "sms observer: ${e.message}")
            }
        }
        if (granted(context, Manifest.permission.READ_PHONE_STATE)) {
            lastState = TelephonyManager.EXTRA_STATE_IDLE
            lastNumber = ""
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(c: Context, intent: Intent) = phoneState(context, intent)
            }
            val filter = IntentFilter(TelephonyManager.ACTION_PHONE_STATE_CHANGED)
            try {
                // a protected system broadcast: no other app can send it
                if (Build.VERSION.SDK_INT >= 33) {
                    context.registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
                } else {
                    context.registerReceiver(receiver, filter)
                }
                phoneReceiver = receiver
            } catch (e: Exception) {
                Log.w(TAG, "phone state: ${e.message}")
            }
        }
    }

    private fun stop(context: Context) {
        smsObserver?.let {
            try {
                context.contentResolver.unregisterContentObserver(it)
            } catch (_: Exception) {
            }
        }
        smsObserver = null
        phoneReceiver?.let {
            try {
                context.unregisterReceiver(it)
            } catch (_: Exception) {
            }
        }
        phoneReceiver = null
    }

    private fun newestInboxId(context: Context): Long {
        try {
            context.contentResolver.query(INBOX_URI, arrayOf("_id"), null, null, "_id DESC")?.use { c ->
                if (c.moveToFirst()) return c.getLong(0)
            }
        } catch (e: Exception) {
            Log.w(TAG, "inbox: ${e.message}")
        }
        return 0L
    }

    /** Worker thread: incoming SMS with an id above the last one seen. */
    private fun newSms(context: Context) {
        if (sink == null || !granted(context, Manifest.permission.READ_SMS)) return
        if (lastSmsId < 0) lastSmsId = newestInboxId(context)
        try {
            context.contentResolver.query(
                INBOX_URI,
                arrayOf("_id", "address", "body", "date"),
                "_id > ?",
                arrayOf(lastSmsId.toString()),
                "_id ASC"
            )?.use { c ->
                while (c.moveToNext()) {
                    val id = c.getLong(0)
                    val number = c.getString(1) ?: ""
                    lastSmsId = maxOf(lastSmsId, id)
                    emit(
                        mapOf(
                            "t" to "sms",
                            "id" to id.toString(),
                            "number" to number,
                            "name" to nameOf(context, number),
                            "text" to (c.getString(2) ?: ""),
                            "when" to c.getLong(3),
                        )
                    )
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "new sms: ${e.message}")
        }
    }

    /** Main thread: RINGING / OFFHOOK / IDLE → calan / gorusmede / bitti. */
    private fun phoneState(context: Context, intent: Intent) {
        val state = intent.getStringExtra(TelephonyManager.EXTRA_STATE) ?: return
        @Suppress("DEPRECATION")
        val number = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER) ?: ""
        // with READ_CALL_LOG the broadcast comes twice: once without the number, once with it
        if (state == lastState && (number.isEmpty() || number == lastNumber)) return
        val kind = when (state) {
            TelephonyManager.EXTRA_STATE_RINGING -> "calan"
            TelephonyManager.EXTRA_STATE_OFFHOOK -> "gorusmede"
            TelephonyManager.EXTRA_STATE_IDLE -> "bitti"
            else -> return
        }
        lastState = state
        if (number.isNotEmpty()) lastNumber = number
        val shown = lastNumber
        if (state == TelephonyManager.EXTRA_STATE_IDLE) lastNumber = ""
        worker.execute {
            emit(mapOf("t" to "arama", "state" to kind, "number" to shown, "name" to nameOf(context, shown)))
        }
    }

    // ── reading ─────────────────────────────────────────────────────────────

    /** Worker thread: the contact's name for [number] ("" without READ_CONTACTS or none). */
    private fun nameOf(context: Context, number: String): String {
        if (number.isBlank() || !granted(context, Manifest.permission.READ_CONTACTS)) return ""
        names[number]?.let { return it }
        var name = ""
        try {
            val uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number))
            context.contentResolver.query(uri, arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME), null, null, null)
                ?.use { c -> if (c.moveToFirst()) name = c.getString(0) ?: "" }
        } catch (_: Exception) {
        }
        if (names.size > 2000) names.clear()
        names[number] = name
        return name
    }

    /** The last [THREADS] conversations with their last [PER_THREAD] messages each, newest message last. */
    fun smsThreads(context: Context): List<Map<String, Any?>> {
        if (!granted(context, Manifest.permission.READ_SMS)) return emptyList()
        names.clear() // the contacts may have changed
        val threads = LinkedHashMap<Long, MutableList<Map<String, Any?>>>()
        val numbers = HashMap<Long, String>()
        context.contentResolver.query(
            SMS_URI,
            arrayOf("_id", "thread_id", "address", "body", "date", "type", "read"),
            null,
            null,
            "date DESC"
        )?.use { c ->
            var scanned = 0
            while (c.moveToNext() && scanned++ < SCAN_LIMIT) {
                val type = c.getInt(5)
                if (type == 3) continue // a draft
                val thread = c.getLong(1)
                val address = c.getString(2) ?: ""
                val list = threads[thread] ?: run {
                    if (threads.size >= THREADS) null else mutableListOf<Map<String, Any?>>().also { threads[thread] = it }
                } ?: continue
                if (address.isNotEmpty() && numbers[thread].isNullOrEmpty()) numbers[thread] = address
                if (list.size >= PER_THREAD) continue
                list.add(
                    mapOf(
                        "id" to c.getLong(0).toString(),
                        "mine" to (type != 1),
                        "text" to (c.getString(3) ?: ""),
                        "when" to c.getLong(4),
                        "read" to (c.getInt(6) != 0),
                    )
                )
            }
        }
        return threads.map { (thread, messages) ->
            val number = numbers[thread] ?: ""
            mapOf(
                "key" to "",
                "number" to number,
                "name" to nameOf(context, number),
                "messages" to messages.reversed(),
            )
        }
    }

    /** The last [CALLS] calls, newest first; `type` is CallLog.Calls.TYPE (Dart names it). */
    fun callLog(context: Context): List<Map<String, Any?>> {
        if (!granted(context, Manifest.permission.READ_CALL_LOG)) return emptyList()
        val calls = ArrayList<Map<String, Any?>>()
        context.contentResolver.query(
            CallLog.Calls.CONTENT_URI,
            arrayOf(CallLog.Calls.NUMBER, CallLog.Calls.CACHED_NAME, CallLog.Calls.TYPE, CallLog.Calls.DATE),
            null,
            null,
            "${CallLog.Calls.DATE} DESC"
        )?.use { c ->
            while (c.moveToNext() && calls.size < CALLS) {
                calls.add(
                    mapOf(
                        "number" to (c.getString(0) ?: ""),
                        "name" to (c.getString(1) ?: ""),
                        "type" to c.getInt(2),
                        "when" to c.getLong(3),
                    )
                )
            }
        }
        return calls
    }

    /** Names and their numbers (no photos). */
    fun contacts(context: Context): List<Map<String, Any?>> {
        if (!granted(context, Manifest.permission.READ_CONTACTS)) return emptyList()
        val people = LinkedHashMap<Long, Pair<String, LinkedHashSet<String>>>()
        context.contentResolver.query(
            ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
            arrayOf(
                ContactsContract.CommonDataKinds.Phone.CONTACT_ID,
                ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
                ContactsContract.CommonDataKinds.Phone.NUMBER
            ),
            null,
            null,
            "${ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} ASC"
        )?.use { c ->
            while (c.moveToNext()) {
                val number = c.getString(2) ?: continue
                val entry = people.getOrPut(c.getLong(0)) { Pair(c.getString(1) ?: "", LinkedHashSet<String>()) }
                entry.second.add(number)
            }
        }
        return people.values.map { (name, numbers) -> mapOf("name" to name, "numbers" to numbers.toList()) }
    }

    // ── doing ───────────────────────────────────────────────────────────────

    /** Marks [ids] read. Only the default SMS app may write: for others nothing changes (no error). */
    fun markRead(context: Context, ids: List<String>): Int {
        val numeric = ids.filter { it.isNotEmpty() && it.all(Char::isDigit) }.take(500)
        if (numeric.isEmpty() || !granted(context, Manifest.permission.READ_SMS)) return 0
        return try {
            val values = ContentValues().apply {
                put("read", 1)
                put("seen", 1)
            }
            val where = "_id IN (${numeric.joinToString(",") { "?" }})"
            context.contentResolver.update(SMS_URI, values, where, numeric.toTypedArray())
        } catch (e: Exception) {
            Log.i(TAG, "mark read: ${e.message}")
            0
        }
    }

    /** Main thread: sends an SMS (in parts when long); answers `{ok, error}` once every part reported. */
    @Suppress("DEPRECATION")
    @SuppressLint("UnspecifiedRegisterReceiverFlag")
    fun sendSms(context: Context, number: String, text: String, result: MethodChannel.Result) {
        if (!granted(context, Manifest.permission.SEND_SMS)) {
            result.success(mapOf("ok" to false, "error" to "SMS gönderme izni yok"))
            return
        }
        if (number.isBlank() || text.isEmpty()) {
            result.success(mapOf("ok" to false, "error" to "numara ya da metin boş"))
            return
        }
        val manager: SmsManager = try {
            if (Build.VERSION.SDK_INT >= 31) {
                context.getSystemService(SmsManager::class.java)
            } else {
                SmsManager.getDefault()
            }
        } catch (e: Exception) {
            result.success(mapOf("ok" to false, "error" to (e.message ?: "SMS yok")))
            return
        }
        val parts = manager.divideMessage(text)
        val send = sendCounter.incrementAndGet()
        val action = "$SENT_ACTION.$send"
        var left = parts.size
        var failure: String? = null
        var answered = false
        var receiver: BroadcastReceiver? = null
        lateinit var limit: Runnable

        fun answer(ok: Boolean, error: String) {
            if (answered) return
            answered = true
            main.removeCallbacks(limit)
            receiver?.let {
                try {
                    context.unregisterReceiver(it)
                } catch (_: Exception) {
                }
            }
            result.success(mapOf("ok" to ok, "error" to error))
        }
        limit = Runnable { answer(false, "zaman aşımı") }

        val r = object : BroadcastReceiver() {
            override fun onReceive(c: Context, intent: Intent) {
                if (resultCode != Activity.RESULT_OK && failure == null) failure = errorText(resultCode)
                left--
                if (left <= 0) {
                    val why = failure
                    answer(why == null, why ?: "")
                }
            }
        }
        receiver = r
        try {
            // our own PendingIntents: the result comes from this app
            if (Build.VERSION.SDK_INT >= 33) {
                context.registerReceiver(r, IntentFilter(action), Context.RECEIVER_NOT_EXPORTED)
            } else {
                context.registerReceiver(r, IntentFilter(action))
            }
        } catch (e: Exception) {
            result.success(mapOf("ok" to false, "error" to (e.message ?: "gönderilemedi")))
            return
        }
        val flags = PendingIntent.FLAG_ONE_SHOT or
            (if (Build.VERSION.SDK_INT >= 23) PendingIntent.FLAG_IMMUTABLE else 0)
        val sent = ArrayList<PendingIntent>()
        for (i in parts.indices) {
            val intent = Intent(action).setPackage(context.packageName)
            sent.add(PendingIntent.getBroadcast(context, send * 64 + (i % 64), intent, flags))
        }
        main.postDelayed(limit, SEND_LIMIT_MS)
        try {
            if (parts.size <= 1) {
                manager.sendTextMessage(number, null, text, sent.firstOrNull(), null)
            } else {
                manager.sendMultipartTextMessage(number, null, parts, sent, null)
            }
        } catch (e: Exception) {
            answer(false, e.message ?: "gönderilemedi")
        }
    }

    private fun errorText(code: Int): String = when (code) {
        SmsManager.RESULT_ERROR_RADIO_OFF -> "şebeke kapalı"
        SmsManager.RESULT_ERROR_NO_SERVICE -> "şebeke yok"
        SmsManager.RESULT_ERROR_NULL_PDU -> "ileti oluşturulamadı"
        SmsManager.RESULT_ERROR_GENERIC_FAILURE -> "gönderilemedi"
        else -> "gönderilemedi ($code)"
    }

    private fun telecom(context: Context): TelecomManager? =
        context.getSystemService(Context.TELECOM_SERVICE) as? TelecomManager

    /** Calls [number] from this phone's own line (TelecomManager.placeCall works from the background). */
    @SuppressLint("MissingPermission")
    fun placeCall(context: Context, number: String): Boolean {
        if (number.isBlank() || !granted(context, Manifest.permission.CALL_PHONE)) return false
        val uri = Uri.fromParts("tel", number, null)
        return try {
            if (Build.VERSION.SDK_INT >= 23) {
                val manager = telecom(context) ?: return false
                manager.placeCall(uri, Bundle())
            } else {
                context.startActivity(Intent(Intent.ACTION_CALL, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }
            true
        } catch (e: Exception) {
            Log.w(TAG, "call: ${e.message}")
            false
        }
    }

    /** Answers the ringing call (Android 8+, ANSWER_PHONE_CALLS). */
    @Suppress("DEPRECATION")
    @SuppressLint("MissingPermission")
    fun answerCall(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < 26 || !granted(context, Manifest.permission.ANSWER_PHONE_CALLS)) return false
        return try {
            telecom(context)?.acceptRingingCall()
            true
        } catch (e: Exception) {
            Log.w(TAG, "answer: ${e.message}")
            false
        }
    }

    /** Rejects the ringing call or ends the current one (Android 9+, ANSWER_PHONE_CALLS). */
    @Suppress("DEPRECATION")
    @SuppressLint("MissingPermission")
    fun endCall(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < 28 || !granted(context, Manifest.permission.ANSWER_PHONE_CALLS)) return false
        return try {
            telecom(context)?.endCall() ?: false
        } catch (e: Exception) {
            Log.w(TAG, "end: ${e.message}")
            false
        }
    }

    /** The default SMS app (sms) and dialer (arama): their own notifications stay on the phone. */
    fun packages(context: Context): Map<String, List<String>> {
        val sms = try {
            Telephony.Sms.getDefaultSmsPackage(context)
        } catch (_: Exception) {
            null
        }
        val dialer = try {
            if (Build.VERSION.SDK_INT >= 23) telecom(context)?.defaultDialerPackage else null
        } catch (_: Exception) {
            null
        }
        return mapOf(
            "sms" to listOfNotNull(sms),
            // missed-call notifications come from the dialer, or from Telecom itself on some phones
            "arama" to listOfNotNull(dialer, "com.android.server.telecom"),
        )
    }
}
