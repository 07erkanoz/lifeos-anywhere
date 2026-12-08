package com.lifeos.anyware

import android.Manifest
import android.annotation.SuppressLint
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * The LifeOS channel's native side (lib/features/kanal/data/kanal_platform.dart):
 *
 * - `com.lifeos.anyware/kanal/bildirim` (events): notifications from [KanalNotificationListener];
 * - `com.lifeos.anyware/kanal` (methods): notification access, reply, dismiss, ring, Bluetooth; SMS, calls and
 *   contacts ([KanalTelefon]);
 * - `com.lifeos.anyware/kanal/telefon` (events): new SMS and the call state ([KanalTelefon]).
 */
object KanalBridge {
    private const val TAG = "KanalBridge"
    private const val METHODS = "com.lifeos.anyware/kanal"
    private const val EVENTS = "com.lifeos.anyware/kanal/bildirim"
    private const val TELEFON_EVENTS = "com.lifeos.anyware/kanal/telefon"

    private val main = Handler(Looper.getMainLooper())

    @Volatile
    private var sink: EventChannel.EventSink? = null

    fun listening(): Boolean = sink != null

    /** One event to Dart, on the main thread; dropped when nobody listens. */
    fun emit(event: Map<String, Any?>) {
        main.post { sink?.success(event) }
    }

    fun register(engine: FlutterEngine, context: Context) {
        val app = context.applicationContext
        EventChannel(engine.dartExecutor.binaryMessenger, EVENTS).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                sink = events
            }

            override fun onCancel(arguments: Any?) {
                sink = null
            }
        })
        EventChannel(engine.dartExecutor.binaryMessenger, TELEFON_EVENTS).setStreamHandler(KanalTelefon.streamHandler(app))
        MethodChannel(engine.dartExecutor.binaryMessenger, METHODS).setMethodCallHandler { call, result ->
            when (call.method) {
                "notificationAccess" -> result.success(
                    NotificationManagerCompat.getEnabledListenerPackages(app).contains(app.packageName)
                )
                "openNotificationAccess" -> {
                    try {
                        val intent = Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            // straight to AnyWhere's own switch where the system offers it
                            val detail = Intent(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS).putExtra(
                                Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME,
                                ComponentName(app, KanalNotificationListener::class.java).flattenToString()
                            )
                            detail.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            try {
                                app.startActivity(detail)
                                result.success(true)
                                return@setMethodCallHandler
                            } catch (_: Exception) {
                            }
                        }
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        app.startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("SETTINGS", e.message, null)
                    }
                }
                "reply" -> {
                    val key = call.argument<String>("key") ?: ""
                    val text = call.argument<String>("text") ?: ""
                    result.success(KanalNotificationListener.instance?.reply(key, text) ?: false)
                }
                "dismiss" -> {
                    KanalNotificationListener.instance?.dismiss(call.argument<String>("key") ?: "")
                    result.success(null)
                }
                "ring" -> {
                    KanalRinger.start(
                        app,
                        call.argument<String>("title") ?: "",
                        call.argument<String>("stop") ?: "",
                        call.argument<String>("channel") ?: ""
                    )
                    result.success(null)
                }
                "stopRing" -> {
                    KanalRinger.stop(app)
                    result.success(null)
                }
                "bluetoothBonded" -> result.success(bonded(app, call.argument<String>("address") ?: ""))
                "bluetoothPair" -> result.success(pair(app, call.argument<String>("address") ?: ""))
                // SMS, calls, contacts (protocol 1.3)
                "smsThreads" -> KanalTelefon.async(result) { KanalTelefon.smsThreads(app) }
                "callLog" -> KanalTelefon.async(result) { KanalTelefon.callLog(app) }
                "contacts" -> KanalTelefon.async(result) { KanalTelefon.contacts(app) }
                "markSmsRead" -> {
                    val ids = call.argument<List<String>>("ids") ?: emptyList()
                    KanalTelefon.async(result) { KanalTelefon.markRead(app, ids) }
                }
                "sendSms" -> KanalTelefon.sendSms(
                    app,
                    call.argument<String>("number") ?: "",
                    call.argument<String>("text") ?: "",
                    result
                )
                "placeCall" -> result.success(KanalTelefon.placeCall(app, call.argument<String>("number") ?: ""))
                "answerCall" -> result.success(KanalTelefon.answerCall(app))
                "endCall" -> result.success(KanalTelefon.endCall(app))
                "telephonyPackages" -> result.success(KanalTelefon.packages(app))
                else -> result.notImplemented()
            }
        }
    }

    private fun adapter(context: Context): BluetoothAdapter? =
        (context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter

    private fun mayConnect(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            context.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED

    /** Whether this phone is bonded with [address]; null when it cannot tell (no adapter, no permission). */
    @SuppressLint("MissingPermission")
    private fun bonded(context: Context, address: String): Boolean? {
        val adapter = adapter(context) ?: return null
        if (!BluetoothAdapter.checkBluetoothAddress(address.uppercase())) return null
        if (!mayConnect(context)) return false // asked when the user taps "pair"
        return try {
            adapter.bondedDevices?.any { it.address.equals(address, ignoreCase = true) } ?: false
        } catch (_: SecurityException) {
            null
        }
    }

    /** Starts pairing with [address]: Android shows its own confirmation, the computer its own. */
    @SuppressLint("MissingPermission")
    private fun pair(context: Context, address: String): Boolean {
        val adapter = adapter(context) ?: return false
        if (!mayConnect(context) || !BluetoothAdapter.checkBluetoothAddress(address.uppercase())) return false
        return try {
            val device: BluetoothDevice = adapter.getRemoteDevice(address.uppercase())
            device.bondState == BluetoothDevice.BOND_BONDED || device.createBond()
        } catch (e: Exception) {
            Log.w(TAG, "pair: ${e.message}")
            false
        }
    }
}

/** "Ring my phone": the alarm sound at full volume, looping, with a notification to stop it; 60 s at most. */
object KanalRinger {
    private const val TAG = "KanalRinger"
    private const val CHANNEL = "lifeos_kanal_cal"
    private const val NOTIFICATION_ID = 48741
    private const val LIMIT_MS = 60_000L

    private val main = Handler(Looper.getMainLooper())
    private var player: MediaPlayer? = null
    private var savedVolume: Int? = null
    private val timeout = Runnable { stopOnMain(null) }
    private var appContext: Context? = null

    fun start(context: Context, title: String, stop: String, channelName: String) {
        main.post { startOnMain(context.applicationContext, title, stop, channelName) }
    }

    fun stop(context: Context) {
        main.post { stopOnMain(context.applicationContext) }
    }

    private fun startOnMain(context: Context, title: String, stop: String, channelName: String) {
        appContext = context
        stopSound(context)
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        try {
            if (savedVolume == null) savedVolume = audio.getStreamVolume(AudioManager.STREAM_ALARM)
            audio.setStreamVolume(AudioManager.STREAM_ALARM, audio.getStreamMaxVolume(AudioManager.STREAM_ALARM), 0)
        } catch (e: Exception) {
            Log.w(TAG, "volume: ${e.message}") // Do Not Disturb may refuse it
        }
        val uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
        try {
            player = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_ALARM)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build()
                )
                setDataSource(context, uri)
                isLooping = true
                prepare()
                start()
            }
        } catch (e: Exception) {
            Log.w(TAG, "sound: ${e.message}")
            player = null
        }
        notify(context, title, stop, channelName)
        main.removeCallbacks(timeout)
        main.postDelayed(timeout, LIMIT_MS)
    }

    private fun notify(context: Context, title: String, stop: String, channelName: String) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(CHANNEL, channelName.ifEmpty { title }, NotificationManager.IMPORTANCE_HIGH)
            channel.setSound(null, null) // the sound is the player's, on the alarm stream
            manager.createNotificationChannel(channel)
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        val stopIntent = PendingIntent.getBroadcast(
            context, 0, Intent(context, KanalRingStopReceiver::class.java), flags
        )
        val open = context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
            PendingIntent.getActivity(context, 1, it, flags)
        }
        val notification = NotificationCompat.Builder(context, CHANNEL)
            .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
            .setContentTitle(title)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setOngoing(true)
            .setAutoCancel(false)
            .setDeleteIntent(stopIntent)
            .setContentIntent(open)
            .addAction(0, stop, stopIntent)
            .build()
        try {
            manager.notify(NOTIFICATION_ID, notification)
        } catch (e: SecurityException) {
            Log.w(TAG, "notification: ${e.message}") // no POST_NOTIFICATIONS: the sound still plays
        }
    }

    private fun stopSound(context: Context) {
        try {
            player?.stop()
        } catch (_: Exception) {
        }
        player?.release()
        player = null
    }

    private fun stopOnMain(context: Context?) {
        val ctx = context ?: appContext ?: return
        main.removeCallbacks(timeout)
        stopSound(ctx)
        savedVolume?.let {
            try {
                (ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager)
                    .setStreamVolume(AudioManager.STREAM_ALARM, it, 0)
            } catch (_: Exception) {
            }
        }
        savedVolume = null
        (ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(NOTIFICATION_ID)
    }

    internal fun stopFromReceiver(context: Context) = stop(context)
}

/** The ringing notification's "Durdur" (and swiping it away). */
class KanalRingStopReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        KanalRinger.stopFromReceiver(context)
    }
}
