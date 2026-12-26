package com.chinasky.pushkit.android

import android.app.NotificationManager
import android.content.Context
import android.util.AtomicFile
import java.io.File
import java.io.FileNotFoundException

/** FCM may start the process without constructing a Flutter engine. */
internal object PushPresentation {
    private fun file(context: Context) =
        AtomicFile(File(context.noBackupFilesDir, "push-kit-presentation"))

    private var blocked = false

    @Synchronized
    fun update(context: Context, active: Boolean, user: String?, clear: Boolean) {
        blocked = true
        val state = when {
            !active -> "off"
            user == null -> "anonymous"
            else -> "user:$user"
        }
        val file = file(context)
        val output = file.startWrite()
        try {
            output.write(state.toByteArray())
            file.finishWrite(output)
        } catch (failure: Exception) {
            file.failWrite(output)
            throw failure
        }
        blocked = false
        if (clear) {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            for (item in manager.activeNotifications) {
                if (item.notification.channelId == PushNotificationHelper.channelId ||
                    item.notification.channelId == "fcm_fallback_notification_channel" ||
                    item.tag?.startsWith("FCM-Notification:") == true
                ) {
                    manager.cancel(item.tag, item.id)
                }
            }
        }
    }

    // Check and post under the same monitor so a concurrent logout either
    // suppresses the notification or removes it after it was posted.
    @Synchronized
    fun deliver(context: Context, payload: Map<String, Any?>, foreground: Boolean) {
        if (blocked) return
        val state = try {
            file(context).readFully().decodeToString()
        } catch (_: FileNotFoundException) {
            null // Legacy integration has never enabled managed presentation.
        } catch (_: Exception) {
            return
        }
        val allowed = when {
            state == null -> true
            state == "anonymous" -> PushRecipient.matches(payload, null)
            state.startsWith("user:") -> PushRecipient.matches(payload, state.removePrefix("user:"))
            else -> false
        }
        if (!allowed) return
        PushKitAndroidBridge.emitMessage(payload)
        if (!foreground) PushNotificationHelper.maybeShowNotification(context, payload)
    }
}
