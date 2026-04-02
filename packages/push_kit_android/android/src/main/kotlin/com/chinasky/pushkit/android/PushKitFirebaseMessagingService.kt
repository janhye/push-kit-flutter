package com.chinasky.pushkit.android

import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

class PushKitFirebaseMessagingService : FirebaseMessagingService() {
    override fun onNewToken(token: String) {
        super.onNewToken(token)
        PushKitAndroidBridge.updateDynamicState(
            fcmInitialized = true,
            fcmTokenAvailable = token.isNotBlank(),
            networkDegraded = false,
            supportStatus = if (token.isNotBlank()) "supported" else "degradedNetworkUnavailable",
            activeProvider = PushKitAndroidBridge.PROVIDER_FCM,
        )
        PushKitAndroidBridge.updateTokenResult(
            result =
                mapOf(
                    "token" to token,
                    "provider" to PushKitAndroidBridge.PROVIDER_FCM,
                    "supportStatus" to
                        if (token.isNotBlank()) {
                            "supported"
                        } else {
                            "degradedNetworkUnavailable"
                        },
                    "available" to token.isNotBlank(),
                    "lastUpdatedAt" to System.currentTimeMillis(),
                ),
            emitRefresh = true,
        )
    }

    override fun onMessageReceived(remoteMessage: RemoteMessage) {
        super.onMessageReceived(remoteMessage)
        val isForeground = PushNotificationHelper.isAppInForeground(applicationContext)
        val payload =
            PushNotificationHelper.buildRemoteMessagePayload(
                remoteMessage = remoteMessage,
                wasForeground = isForeground,
            )
        PushKitAndroidBridge.updateDynamicState(
            fcmInitialized = true,
            supportStatus = "supported",
            networkDegraded = false,
            activeProvider = PushKitAndroidBridge.PROVIDER_FCM,
        )
        PushKitAndroidBridge.emitMessage(payload)
        if (!isForeground) {
            PushNotificationHelper.maybeShowNotification(this, payload)
        }
    }
}
