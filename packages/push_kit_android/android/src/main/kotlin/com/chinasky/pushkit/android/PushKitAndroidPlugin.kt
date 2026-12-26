package com.chinasky.pushkit.android

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

class PushKitAndroidPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    ActivityAware,
    PluginRegistry.NewIntentListener,
    PluginRegistry.RequestPermissionsResultListener {
    private lateinit var applicationContext: Context
    private lateinit var methodChannel: MethodChannel
    private lateinit var messageChannel: EventChannel
    private lateinit var notificationTapChannel: EventChannel
    private lateinit var tokenRefreshChannel: EventChannel
    private lateinit var errorChannel: EventChannel

    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var permissionResult: MethodChannel.Result? = null
    private var bootstrapStarted = false

    @Suppress("DEPRECATION")
    private val packageInfo by lazy {
        runCatching {
            applicationContext.packageManager.getPackageInfo(applicationContext.packageName, 0)
        }.getOrNull()
    }

    @Suppress("DEPRECATION")
    private val buildNumber by lazy {
        packageInfo?.let {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) it.longVersionCode.toString()
            else it.versionCode.toString()
        }
    }

    private val permissionRequestCode = 42420
    private val initTimeoutMs = 4_000L
    private val tokenTimeoutMs = 6_000L

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        applicationContext = binding.applicationContext
        methodChannel = MethodChannel(binding.binaryMessenger, "com.chinasky.pushkit/methods")
        messageChannel =
            EventChannel(binding.binaryMessenger, "com.chinasky.pushkit/events/messages")
        notificationTapChannel =
            EventChannel(
                binding.binaryMessenger,
                "com.chinasky.pushkit/events/notification_taps",
            )
        tokenRefreshChannel =
            EventChannel(binding.binaryMessenger, "com.chinasky.pushkit/events/token_refreshes")
        errorChannel = EventChannel(binding.binaryMessenger, "com.chinasky.pushkit/events/errors")

        methodChannel.setMethodCallHandler(this)
        messageChannel.setStreamHandler(PushKitAndroidBridge.messageEvents)
        notificationTapChannel.setStreamHandler(PushKitAndroidBridge.notificationTapEvents)
        tokenRefreshChannel.setStreamHandler(PushKitAndroidBridge.tokenRefreshEvents)
        errorChannel.setStreamHandler(PushKitAndroidBridge.errorEvents)
        PushKitAndroidBridge.updatePermissionStatus(currentPermissionStatus())
        refreshPlatformSnapshot()
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel.setMethodCallHandler(null)
        messageChannel.setStreamHandler(null)
        notificationTapChannel.setStreamHandler(null)
        tokenRefreshChannel.setStreamHandler(null)
        errorChannel.setStreamHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "init" -> {
                val snapshot = refreshPlatformSnapshot()
                maybeBootstrapProvider()
                result.success(snapshot)
            }

            "isSupported" -> {
                val snapshot = refreshPlatformSnapshot()
                result.success(snapshot["supportStatus"])
            }

            "requestPermission" -> requestPermission(result)
            "getToken" -> getToken(result)
            "updatePushPresentation" -> {
                try {
                    PushPresentation.update(
                        applicationContext,
                        call.argument<Boolean>("active") == true,
                        call.argument<String>("user"),
                        call.argument<Boolean>("clear") == true,
                    )
                    result.success(null)
                } catch (_: Exception) {
                    result.error("push_presentation_unavailable", "Cannot set notification policy.", null)
                }
            }
            "getPushStorageDirectory" -> {
                try {
                    result.success(applicationContext.noBackupFilesDir.absolutePath)
                } catch (_: Exception) {
                    result.error("push_storage_unavailable", "Cannot open private app storage.", null)
                }
            }
            "getPlatformInfo" -> result.success(refreshPlatformSnapshot())
            else -> result.notImplemented()
        }
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addOnNewIntentListener(this)
        binding.addRequestPermissionsResultListener(this)
        PushKitAndroidBridge.maybeEmitNotificationTap(binding.activity.intent, true)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        detachFromActivity()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() {
        detachFromActivity()
    }

    override fun onNewIntent(intent: Intent): Boolean {
        PushKitAndroidBridge.maybeEmitNotificationTap(intent, false)
        return false
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != permissionRequestCode) {
            return false
        }
        val granted =
            grantResults.isNotEmpty() && grantResults.first() == PackageManager.PERMISSION_GRANTED
        val status = if (granted) "authorized" else "denied"
        PushKitAndroidBridge.updatePermissionStatus(status)
        val snapshot = refreshPlatformSnapshot()
        permissionResult?.success(snapshot["permissionStatus"])
        permissionResult = null
        return true
    }

    private fun detachFromActivity() {
        activityBinding?.removeOnNewIntentListener(this)
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
        activity = null
    }

    private fun requestPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            PushKitAndroidBridge.updatePermissionStatus("authorized")
            refreshPlatformSnapshot()
            result.success("authorized")
            return
        }
        if (
            ContextCompat.checkSelfPermission(
                applicationContext,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
        ) {
            PushKitAndroidBridge.updatePermissionStatus("authorized")
            refreshPlatformSnapshot()
            result.success("authorized")
            return
        }
        val currentActivity = activity
        if (currentActivity == null) {
            PushKitAndroidBridge.updatePermissionStatus("notDetermined")
            refreshPlatformSnapshot()
            result.success("notDetermined")
            return
        }
        permissionResult = result
        ActivityCompat.requestPermissions(
            currentActivity,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            permissionRequestCode,
        )
    }

    private fun getToken(result: MethodChannel.Result) {
        val snapshot = refreshPlatformSnapshot()
        val supportStatus = snapshot["supportStatus"]?.toString() ?: "unavailable"
        val activeProvider = activeProvider(snapshot)
        if (activeProvider == null) {
            result.success(
                mapOf(
                    "provider" to null,
                    "supportStatus" to supportStatus,
                    "available" to false,
                    "errorCode" to "no_active_provider",
                    "errorMessage" to "No Android push provider is available on this device.",
                ),
            )
            return
        }
        activeProvider.fetchToken(applicationContext, tokenTimeoutMs) { tokenResult ->
            val payload =
                mapOf(
                    "token" to tokenResult.token,
                    "provider" to activeProvider.name,
                    "supportStatus" to tokenResult.supportStatus,
                    "available" to tokenResult.available,
                    "lastUpdatedAt" to System.currentTimeMillis(),
                    "errorCode" to tokenResult.errorCode,
                    "errorMessage" to tokenResult.errorMessage,
                )
            PushKitAndroidBridge.updateDynamicState(
                fcmInitialized = true,
                fcmTokenAvailable = tokenResult.available,
                networkDegraded = tokenResult.networkDegraded,
                supportStatus = tokenResult.supportStatus,
                activeProvider = activeProvider.name,
            )
            PushKitAndroidBridge.updateTokenResult(payload)
            if (tokenResult.errorCode != null) {
                PushKitAndroidBridge.emitError(
                    code = tokenResult.errorCode,
                    message = tokenResult.errorMessage ?: "Failed to fetch token.",
                    supportStatus = tokenResult.supportStatus,
                )
            }
            result.success(payload)
        }
    }

    private fun maybeBootstrapProvider() {
        if (bootstrapStarted) {
            return
        }
        val snapshot = refreshPlatformSnapshot()
        val provider = activeProvider(snapshot) ?: return
        bootstrapStarted = true
        provider.initialize(applicationContext, initTimeoutMs) { bootstrap ->
            PushKitAndroidBridge.updateDynamicState(
                fcmInitialized = bootstrap.initialized,
                fcmTokenAvailable = !bootstrap.token.isNullOrBlank(),
                networkDegraded = bootstrap.networkDegraded,
                supportStatus = bootstrap.supportStatus,
                activeProvider = provider.name,
            )
            val tokenPayload =
                mapOf(
                    "token" to bootstrap.token,
                    "provider" to provider.name,
                    "supportStatus" to bootstrap.supportStatus,
                    "available" to !bootstrap.token.isNullOrBlank(),
                    "lastUpdatedAt" to System.currentTimeMillis(),
                    "errorCode" to bootstrap.errorCode,
                    "errorMessage" to bootstrap.errorMessage,
                )
            PushKitAndroidBridge.updateTokenResult(tokenPayload)
            if (bootstrap.errorCode != null) {
                PushKitAndroidBridge.emitError(
                    code = bootstrap.errorCode,
                    message = bootstrap.errorMessage ?: "Android provider bootstrap failed.",
                    supportStatus = bootstrap.supportStatus,
                )
            }
            refreshPlatformSnapshot()
        }
    }

    private fun refreshPlatformSnapshot(): Map<String, Any?> {
        val resolver = PushProviderResolver(applicationContext)
        val gmsAvailable = resolver.gmsAvailable()
        val manufacturer = PushProviderDiagnostics.manufacturer()
        val brand = PushProviderDiagnostics.brand()
        val model = PushProviderDiagnostics.model()
        val currentInfo = PushKitAndroidBridge.currentPlatformInfo()
        val activeProvider = resolver.resolveActiveProvider(gmsAvailable, manufacturer)
        val permissionStatus = currentPermissionStatus()
        val supportStatus =
            when {
                !gmsAvailable -> "unsupportedNoGms"
                activeProvider == null -> "unsupportedNoPushProvider"
                permissionStatus == "denied" -> "permissionDenied"
                else -> currentInfo["supportStatus"]?.toString() ?: "notInitialized"
            }

        val snapshot =
            mapOf(
                "platform" to "android",
                "appVersion" to packageInfo?.versionName,
                "buildNumber" to buildNumber,
                "manufacturer" to manufacturer,
                "brand" to brand,
                "model" to model,
                "gmsAvailable" to gmsAvailable,
                "fcmSupported" to (activeProvider?.name == PushKitAndroidBridge.PROVIDER_FCM),
                "fcmInitialized" to (currentInfo["fcmInitialized"] == true),
                "fcmTokenAvailable" to (currentInfo["fcmTokenAvailable"] == true),
                "networkDegraded" to (currentInfo["networkDegraded"] == true),
                "providerCandidates" to
                    resolver.resolveCapabilities(
                        gmsAvailable = gmsAvailable,
                        manufacturer = manufacturer,
                        activeProviderName = activeProvider?.name,
                    ),
                "supportStatus" to supportStatus,
                "permissionStatus" to permissionStatus,
                "activeProvider" to activeProvider?.name,
            )
        PushKitAndroidBridge.updatePermissionStatus(permissionStatus)
        PushKitAndroidBridge.updatePlatformInfo(snapshot)
        return snapshot
    }

    private fun currentPermissionStatus(): String {
        return if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            "authorized"
        } else if (
            ContextCompat.checkSelfPermission(
                applicationContext,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
        ) {
            "authorized"
        } else {
            val currentActivity = activity
            if (
                currentActivity != null &&
                    ActivityCompat.shouldShowRequestPermissionRationale(
                        currentActivity,
                        Manifest.permission.POST_NOTIFICATIONS,
                    )
            ) {
                "denied"
            } else {
                "notDetermined"
            }
        }
    }

    private fun activeProvider(snapshot: Map<String, Any?>): PushProvider? {
        val activeName = snapshot["activeProvider"]?.toString() ?: return null
        return PushProviderResolver(applicationContext)
            .resolveActiveProvider(
                gmsAvailable = snapshot["gmsAvailable"] == true,
                manufacturer = snapshot["manufacturer"]?.toString() ?: "",
            )
            ?.takeIf { it.name == activeName }
    }
}
