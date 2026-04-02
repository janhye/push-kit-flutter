package com.chinasky.pushkit.android

import android.Manifest
import android.app.ActivityManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.google.firebase.messaging.RemoteMessage

internal object PushNotificationHelper {
    private const val channelId = "push_kit_default"
    private const val channelName = "Push Notifications"

    fun buildRemoteMessagePayload(
        remoteMessage: RemoteMessage,
        wasForeground: Boolean,
    ): Map<String, Any?> {
        val notification =
            remoteMessage.notification?.let { notification ->
                mapOf(
                    "title" to notification.title,
                    "body" to notification.body,
                    "imageUrl" to notification.imageUrl?.toString(),
                )
            }

        return mapOf(
            "id" to remoteMessage.messageId,
            "from" to remoteMessage.from,
            "collapseKey" to remoteMessage.collapseKey,
            "sentTime" to remoteMessage.sentTime,
            "data" to remoteMessage.data,
            "notification" to notification,
            "provider" to PushKitAndroidBridge.PROVIDER_FCM,
            "rawPayload" to
                remoteMessage.data.toMutableMap().apply {
                    put("messageId", remoteMessage.messageId)
                    put("from", remoteMessage.from)
                    put("collapseKey", remoteMessage.collapseKey)
                },
            "wasForeground" to wasForeground,
        )
    }

    fun maybeShowNotification(context: Context, payload: Map<String, Any?>) {
        if (!canPostNotifications(context)) {
            return
        }
        val notificationMap = payload["notification"] as? Map<*, *>
        val title =
            notificationMap?.get("title")?.toString()
                ?: (payload["data"] as? Map<*, *>)?.get("title")?.toString()
        val body =
            notificationMap?.get("body")?.toString()
                ?: (payload["data"] as? Map<*, *>)?.get("body")?.toString()

        if (title.isNullOrBlank() && body.isNullOrBlank()) {
            return
        }

        ensureChannel(context)
        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val launchIntent =
            context.packageManager.getLaunchIntentForPackage(context.packageName)?.apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                putExtra("push_kit_provider", PushKitAndroidBridge.PROVIDER_FCM)
                val rawPayload = payload["rawPayload"] as? Map<*, *>
                rawPayload?.forEach { entry ->
                    if (entry.key is String && entry.value != null) {
                        putExtra(entry.key as String, entry.value.toString())
                    }
                }
                putExtra("title", title)
                putExtra("body", body)
            } ?: return

        val pendingIntent =
            PendingIntent.getActivity(
                context,
                payload.hashCode(),
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

        val iconRes =
            if (context.applicationInfo.icon != 0) {
                context.applicationInfo.icon
            } else {
                android.R.drawable.ic_dialog_info
            }

        val notification =
            NotificationCompat.Builder(context, channelId)
                .setSmallIcon(iconRes)
                .setContentTitle(title)
                .setContentText(body)
                .setAutoCancel(true)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setContentIntent(pendingIntent)
                .build()

        notificationManager.notify(payload.hashCode(), notification)
    }

    fun isAppInForeground(context: Context): Boolean {
        val activityManager =
            context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return false
        val runningProcesses = activityManager.runningAppProcesses ?: return false
        return runningProcesses.any { processInfo ->
            processInfo.processName == context.packageName &&
                processInfo.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
        }
    }

    private fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return
        }
        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (notificationManager.getNotificationChannel(channelId) != null) {
            return
        }
        val channel =
            NotificationChannel(
                channelId,
                channelName,
                NotificationManager.IMPORTANCE_HIGH,
            )
        notificationManager.createNotificationChannel(channel)
    }

    private fun canPostNotifications(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            return true
        }
        return ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
    }
}
