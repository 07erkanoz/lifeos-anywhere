package com.lifeos.anyware

import android.app.Notification
import android.app.RemoteInput
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.Bundle
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Base64
import android.util.Log
import java.io.ByteArrayOutputStream

/**
 * The phone's notifications for the LifeOS channel (lib/features/kanal): what is posted and removed goes to Dart
 * through [KanalBridge] while Dart listens (only while a channel is open; nothing is kept for later). Answering and
 * dismissing come back the same way.
 *
 * Skipped: ongoing notifications (music, calls, downloads), group summaries (their children come one by one), and
 * AnyWhere's own. The per-app choice is made in Dart.
 */
class KanalNotificationListener : NotificationListenerService() {

    companion object {
        private const val TAG = "KanalListener"

        /** The connected listener, for answering and dismissing. */
        @Volatile
        var instance: KanalNotificationListener? = null

        /** App icons as base64 PNG (48 px), by package. */
        private val icons = HashMap<String, String>()
        private val labels = HashMap<String, String>()
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        instance = this
    }

    override fun onListenerDisconnected() {
        if (instance === this) instance = null
        super.onListenerDisconnected()
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    private fun skipped(sbn: StatusBarNotification): Boolean {
        val n = sbn.notification ?: return true
        return sbn.isOngoing ||
            (n.flags and Notification.FLAG_GROUP_SUMMARY) != 0 ||
            (n.flags and Notification.FLAG_FOREGROUND_SERVICE) != 0 ||
            sbn.packageName == packageName
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null || !KanalBridge.listening() || skipped(sbn)) return
        try {
            val event = describe(sbn) ?: return
            KanalBridge.emit(event)
        } catch (e: Exception) {
            Log.w(TAG, "posted: ${e.message}")
        }
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        if (sbn == null || !KanalBridge.listening()) return
        KanalBridge.emit(mapOf("t" to "removed", "key" to sbn.key))
    }

    private fun describe(sbn: StatusBarNotification): Map<String, Any?>? {
        val n = sbn.notification
        val extras = n.extras ?: Bundle()
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()
            ?: extras.getCharSequence(Notification.EXTRA_TITLE_BIG)?.toString() ?: ""
        val big = extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString()
        val text = if (!big.isNullOrBlank()) big else extras.getCharSequence(Notification.EXTRA_TEXT)?.toString() ?: ""
        if (title.isBlank() && text.isBlank()) return null
        val app = sbn.packageName
        return mapOf(
            "t" to "posted",
            "key" to sbn.key,
            "app" to app,
            "appName" to label(app),
            "title" to title,
            "text" to text,
            "time" to sbn.postTime,
            "canReply" to (replyAction(n) != null),
            "canDismiss" to sbn.isClearable,
            "icon" to icon(app),
        )
    }

    private fun label(app: String): String = labels.getOrPut(app) {
        try {
            packageManager.getApplicationLabel(packageManager.getApplicationInfo(app, 0)).toString()
        } catch (_: Exception) {
            app
        }
    }

    /** The app's icon at 48 px as base64 PNG, once per package. */
    private fun icon(app: String): String? {
        icons[app]?.let { return it }
        return try {
            val drawable = packageManager.getApplicationIcon(app)
            val size = 48
            val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(bitmap)
            drawable.setBounds(0, 0, size, size)
            drawable.draw(canvas)
            val out = ByteArrayOutputStream()
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
            bitmap.recycle()
            val bytes = out.toByteArray()
            if (bytes.size > 64 * 1024) return null
            Base64.encodeToString(bytes, Base64.NO_WRAP).also { icons[app] = it }
        } catch (e: Exception) {
            null
        }
    }

    /** The action that takes a typed answer (a RemoteInput), also among Wear's actions. */
    private fun replyAction(n: Notification): Notification.Action? {
        val actions = (n.actions?.toList() ?: emptyList()) +
            try {
                Notification.WearableExtender(n).actions
            } catch (_: Exception) {
                emptyList()
            }
        return actions.firstOrNull { action ->
            action.remoteInputs?.any { it.allowFreeFormInput } == true
        }
    }

    /** Answers notification [key] with [text]; false if it is gone or takes no answer. */
    fun reply(key: String, text: String): Boolean {
        val sbn = try {
            getActiveNotifications(arrayOf(key))?.firstOrNull()
        } catch (_: Exception) {
            null
        } ?: return false
        val action = replyAction(sbn.notification) ?: return false
        val inputs = action.remoteInputs ?: return false
        return try {
            val intent = Intent()
            val results = Bundle()
            for (input in inputs) results.putCharSequence(input.resultKey, text)
            RemoteInput.addResultsToIntent(inputs, intent, results)
            action.actionIntent.send(this, 0, intent)
            true
        } catch (e: Exception) {
            Log.w(TAG, "reply: ${e.message}")
            false
        }
    }

    fun dismiss(key: String) {
        try {
            cancelNotification(key)
        } catch (e: Exception) {
            Log.w(TAG, "dismiss: ${e.message}")
        }
    }
}
