package com.chinasky.pushkit.android

import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel

internal object PushKitAndroidBridge {
    const val PROVIDER_FCM = "fcm"
    const val PROVIDER_HUAWEI = "huawei"
    const val PROVIDER_XIAOMI = "xiaomi"
    const val PROVIDER_OPPO = "oppo"
    const val PROVIDER_VIVO = "vivo"

    private val mainHandler = Handler(Looper.getMainLooper())

    val messageEvents = PushEventStreamHandler(mainHandler)
    val notificationTapEvents = PushEventStreamHandler(mainHandler, bufferTap = true)
    val tokenRefreshEvents = PushEventStreamHandler(mainHandler)
    val errorEvents = PushEventStreamHandler(mainHandler)

    private var platformInfo: MutableMap<String, Any?> =
        mutableMapOf(
            "platform" to "android",
            "manufacturer" to "unknown",
            "brand" to "unknown",
            "model" to "unknown",
            "gmsAvailable" to false,
            "fcmSupported" to false,
            "fcmInitialized" to false,
            "fcmTokenAvailable" to false,
            "networkDegraded" to false,
            "providerCandidates" to emptyList<Map<String, Any?>>(),
            "supportStatus" to "notInitialized",
            "permissionStatus" to "notDetermined",
            "activeProvider" to null,
        )

    private var tokenResult: MutableMap<String, Any?> =
        mutableMapOf(
            "supportStatus" to "notInitialized",
            "available" to false,
        )

    private var lastTapSignature: String? = null

    @Synchronized
    fun currentPlatformInfo(): Map<String, Any?> = HashMap(platformInfo)

    @Synchronized
    fun currentTokenResult(): Map<String, Any?> = HashMap(tokenResult)

    @Synchronized
    fun updatePlatformInfo(snapshot: Map<String, Any?>) {
        platformInfo.clear()
        platformInfo.putAll(snapshot)
    }

    @Synchronized
    fun updateDynamicState(
        fcmInitialized: Boolean? = null,
        fcmTokenAvailable: Boolean? = null,
        networkDegraded: Boolean? = null,
        supportStatus: String? = null,
        activeProvider: String? = null,
    ) {
        fcmInitialized?.let { platformInfo["fcmInitialized"] = it }
        fcmTokenAvailable?.let { platformInfo["fcmTokenAvailable"] = it }
        networkDegraded?.let { platformInfo["networkDegraded"] = it }
        supportStatus?.let { platformInfo["supportStatus"] = it }
        if (activeProvider != null || platformInfo.containsKey("activeProvider")) {
            platformInfo["activeProvider"] = activeProvider
        }
    }

    @Synchronized
    fun updatePermissionStatus(status: String) {
        platformInfo["permissionStatus"] = status
    }

    @Synchronized
    fun updateTokenResult(result: Map<String, Any?>, emitRefresh: Boolean = false) {
        tokenResult.clear()
        tokenResult.putAll(result)
        platformInfo["fcmTokenAvailable"] = result["available"] == true
        if (result["supportStatus"] is String) {
            platformInfo["supportStatus"] = result["supportStatus"] as String
        }
        if (emitRefresh) {
            tokenRefreshEvents.emit(HashMap(tokenResult))
        }
    }

    fun emitMessage(payload: Map<String, Any?>) {
        messageEvents.emit(HashMap(payload))
    }

    fun emitError(
        code: String,
        message: String,
        details: Any? = null,
        supportStatus: String? = null,
    ) {
        val payload =
            mutableMapOf<String, Any?>(
                "code" to code,
                "message" to message,
                "details" to details,
            )
        if (supportStatus != null) {
            payload["supportStatus"] = supportStatus
        }
        errorEvents.emit(payload)
    }

    fun emitNotificationTap(payload: Map<String, Any?>) {
        val signature = payload.toString()
        synchronized(this) {
            if (lastTapSignature == signature) {
                return
            }
            lastTapSignature = signature
        }
        notificationTapEvents.emit(HashMap(payload))
    }

    fun maybeEmitNotificationTap(intent: Intent?, launchedFromTerminated: Boolean) {
        if (intent == null) {
            return
        }
        val rawPayload = intent.extras.toPushPayload()
        if (!rawPayload.looksLikePushTap()) {
            return
        }
        emitNotificationTap(
            mapOf(
                "message" to rawPayload.toPushMessage(wasForeground = false),
                "actionIdentifier" to intent.action,
                "launchedFromTerminated" to launchedFromTerminated,
                "rawPayload" to rawPayload,
            ),
        )
    }
}

internal class PushEventStreamHandler(
    private val handler: Handler,
    private val bufferTap: Boolean = false,
) : EventChannel.StreamHandler {
    private var coldTap: Any? = null
    @Volatile private var sink: EventChannel.EventSink? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        sink = events
        coldTap?.let { events.success(it) }
        coldTap = null
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    fun emit(payload: Any?) {
        handler.post {
            val event = payload.toFlutterCodecValue()
            if (bufferTap && sink == null) coldTap = event else sink?.success(event)
        }
    }
}

internal fun Bundle?.toPushPayload(): Map<String, Any?> {
    if (this == null) {
        return emptyMap()
    }
    val payload = mutableMapOf<String, Any?>()
    for (key in keySet()) {
        payload[key] = get(key)
    }
    return payload
}

internal fun Any?.toFlutterCodecValue(): Any? {
    return when (this) {
        null,
        is Boolean,
        is Int,
        is Long,
        is Double,
        is String,
        is ByteArray,
        -> this
        is Float -> toDouble()
        is Short -> toInt()
        is Byte -> toInt()
        is CharSequence -> toString()
        is Char -> toString()
        is Bundle -> toPushPayload().mapValues { (_, value) -> value.toFlutterCodecValue() }
        is Map<*, *> ->
            entries.associate { entry ->
                entry.key.toString() to entry.value.toFlutterCodecValue()
            }
        is Iterable<*> -> map { item -> item.toFlutterCodecValue() }
        is Array<*> -> map { item -> item.toFlutterCodecValue() }
        is IntArray -> map { item -> item }
        is LongArray -> map { item -> item }
        is DoubleArray -> map { item -> item }
        is FloatArray -> map { item -> item.toDouble() }
        is BooleanArray -> map { item -> item }
        is ShortArray -> map { item -> item.toInt() }
        is CharArray -> concatToString()
        else -> toString()
    }
}

internal fun Map<String, Any?>.looksLikePushTap(): Boolean {
    return containsKey("google.message_id") ||
        containsKey("message_id") ||
        containsKey("from") ||
        containsKey("push_kit_provider")
}

internal fun Map<String, Any?>.toPushMessage(
    wasForeground: Boolean,
    provider: String = PushKitAndroidBridge.PROVIDER_FCM,
): Map<String, Any?> {
    val title = this["title"]?.toString() ?: this["gcm.notification.title"]?.toString()
    val body = this["body"]?.toString() ?: this["gcm.notification.body"]?.toString()
    val imageUrl =
        this["imageUrl"]?.toString() ?: this["gcm.notification.image"]?.toString()
    val notification =
        if (title != null || body != null || imageUrl != null) {
            mapOf(
                "title" to title,
                "body" to body,
                "imageUrl" to imageUrl,
            )
        } else {
            null
        }
    val data =
        entries.associate { entry ->
            entry.key to (entry.value?.toString() ?: "")
        }

    return mapOf(
        "id" to
            (
                this["google.message_id"]?.toString()
                    ?: this["message_id"]?.toString()
                    ?: this["collapse_key"]?.toString()
            ),
        "from" to this["from"]?.toString(),
        "collapseKey" to this["collapse_key"]?.toString(),
        "sentTime" to System.currentTimeMillis(),
        "data" to data,
        "notification" to notification,
        "provider" to (this["push_kit_provider"]?.toString() ?: provider),
        "rawPayload" to this,
        "wasForeground" to wasForeground,
    )
}
