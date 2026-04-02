package com.chinasky.pushkit.android

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import java.util.concurrent.atomic.AtomicBoolean

internal data class ProviderBootstrapResult(
    val initialized: Boolean,
    val token: String? = null,
    val supportStatus: String,
    val networkDegraded: Boolean,
    val errorCode: String? = null,
    val errorMessage: String? = null,
)

internal data class ProviderTokenResult(
    val token: String? = null,
    val available: Boolean,
    val supportStatus: String,
    val networkDegraded: Boolean,
    val errorCode: String? = null,
    val errorMessage: String? = null,
)

internal interface PushProvider {
    val name: String

    fun buildCapability(
        context: Context,
        gmsAvailable: Boolean,
        manufacturer: String,
        active: Boolean,
    ): Map<String, Any?>

    fun isAvailable(context: Context, gmsAvailable: Boolean, manufacturer: String): Boolean

    fun initialize(context: Context, timeoutMs: Long, callback: (ProviderBootstrapResult) -> Unit)

    fun fetchToken(context: Context, timeoutMs: Long, callback: (ProviderTokenResult) -> Unit)
}

internal class PushProviderResolver(
    private val context: Context,
) {
    private val providers: List<PushProvider> =
        listOf(
            FcmPushProvider(),
            StubVendorPushProvider(
                name = PushKitAndroidBridge.PROVIDER_HUAWEI,
                preferredManufacturer = "HUAWEI",
            ),
            StubVendorPushProvider(
                name = PushKitAndroidBridge.PROVIDER_XIAOMI,
                preferredManufacturer = "XIAOMI",
            ),
            StubVendorPushProvider(
                name = PushKitAndroidBridge.PROVIDER_OPPO,
                preferredManufacturer = "OPPO",
            ),
            StubVendorPushProvider(
                name = PushKitAndroidBridge.PROVIDER_VIVO,
                preferredManufacturer = "VIVO",
            ),
        )

    fun gmsAvailable(): Boolean {
        val result = GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(context)
        return result == ConnectionResult.SUCCESS
    }

    fun resolveActiveProvider(gmsAvailable: Boolean, manufacturer: String): PushProvider? {
        return providers.firstOrNull { provider ->
            provider.isAvailable(context, gmsAvailable, manufacturer)
        }
    }

    fun resolveCapabilities(
        gmsAvailable: Boolean,
        manufacturer: String,
        activeProviderName: String?,
    ): List<Map<String, Any?>> {
        return providers.map { provider ->
            provider.buildCapability(
                context = context,
                gmsAvailable = gmsAvailable,
                manufacturer = manufacturer,
                active = provider.name == activeProviderName,
            )
        }
    }
}

internal class FcmPushProvider : PushProvider {
    override val name: String = PushKitAndroidBridge.PROVIDER_FCM

    private val handler = Handler(Looper.getMainLooper())

    override fun buildCapability(
        context: Context,
        gmsAvailable: Boolean,
        manufacturer: String,
        active: Boolean,
    ): Map<String, Any?> {
        val available = isAvailable(context, gmsAvailable, manufacturer)
        return mapOf(
            "provider" to name,
            "available" to available,
            "active" to active,
            "reason" to
                when {
                    available -> "gms_available"
                    !gmsAvailable -> "google_play_services_unavailable"
                    else -> "provider_unavailable"
                },
            "requiresGms" to true,
            "requiresNetwork" to true,
        )
    }

    override fun isAvailable(
        context: Context,
        gmsAvailable: Boolean,
        manufacturer: String,
    ): Boolean = gmsAvailable

    override fun initialize(
        context: Context,
        timeoutMs: Long,
        callback: (ProviderBootstrapResult) -> Unit,
    ) {
        if (!PushProviderDiagnostics.gmsAvailable(context)) {
            callback(
                ProviderBootstrapResult(
                    initialized = false,
                    supportStatus = "unsupportedNoGms",
                    networkDegraded = false,
                    errorCode = "gms_unavailable",
                    errorMessage = "Google Play services is unavailable.",
                ),
            )
            return
        }
        if (!PushProviderDiagnostics.isNetworkAvailable(context)) {
            callback(
                ProviderBootstrapResult(
                    initialized = false,
                    supportStatus = "degradedNetworkUnavailable",
                    networkDegraded = true,
                    errorCode = "network_unavailable",
                    errorMessage = "No active network is available for Firebase.",
                ),
            )
            return
        }
        if (!ensureFirebaseApp(context)) {
            callback(
                ProviderBootstrapResult(
                    initialized = false,
                    supportStatus = "degradedNetworkUnavailable",
                    networkDegraded = true,
                    errorCode = "firebase_not_configured",
                    errorMessage = "Firebase is not configured in the host app.",
                ),
            )
            return
        }

        fetchToken(context, timeoutMs) { result ->
            callback(
                ProviderBootstrapResult(
                    initialized = true,
                    token = result.token,
                    supportStatus = result.supportStatus,
                    networkDegraded = result.networkDegraded,
                    errorCode = result.errorCode,
                    errorMessage = result.errorMessage,
                ),
            )
        }
    }

    override fun fetchToken(
        context: Context,
        timeoutMs: Long,
        callback: (ProviderTokenResult) -> Unit,
    ) {
        if (!PushProviderDiagnostics.gmsAvailable(context)) {
            callback(
                ProviderTokenResult(
                    available = false,
                    supportStatus = "unsupportedNoGms",
                    networkDegraded = false,
                    errorCode = "gms_unavailable",
                    errorMessage = "Google Play services is unavailable.",
                ),
            )
            return
        }
        if (!PushProviderDiagnostics.isNetworkAvailable(context)) {
            callback(
                ProviderTokenResult(
                    available = false,
                    supportStatus = "degradedNetworkUnavailable",
                    networkDegraded = true,
                    errorCode = "network_unavailable",
                    errorMessage = "No active network is available for Firebase.",
                ),
            )
            return
        }
        if (!ensureFirebaseApp(context)) {
            callback(
                ProviderTokenResult(
                    available = false,
                    supportStatus = "degradedNetworkUnavailable",
                    networkDegraded = true,
                    errorCode = "firebase_not_configured",
                    errorMessage = "Firebase is not configured in the host app.",
                ),
            )
            return
        }

        val completed = AtomicBoolean(false)
        val timeoutRunnable =
            Runnable {
                if (completed.compareAndSet(false, true)) {
                    callback(
                        ProviderTokenResult(
                            available = false,
                            supportStatus = "degradedNetworkUnavailable",
                            networkDegraded = true,
                            errorCode = "token_timeout",
                            errorMessage = "Timed out while waiting for the FCM token.",
                        ),
                    )
                }
            }

        try {
            handler.postDelayed(timeoutRunnable, timeoutMs)
            FirebaseMessaging.getInstance().token.addOnCompleteListener { task ->
                if (!completed.compareAndSet(false, true)) {
                    return@addOnCompleteListener
                }
                handler.removeCallbacks(timeoutRunnable)
                if (task.isSuccessful) {
                    val token = task.result?.takeIf { it.isNotBlank() }
                    callback(
                        ProviderTokenResult(
                            token = token,
                            available = !token.isNullOrBlank(),
                            supportStatus =
                                if (token.isNullOrBlank()) {
                                    "degradedNetworkUnavailable"
                                } else {
                                    "supported"
                                },
                            networkDegraded = token.isNullOrBlank(),
                            errorCode = if (token.isNullOrBlank()) "empty_token" else null,
                            errorMessage =
                                if (token.isNullOrBlank()) {
                                    "Firebase returned an empty token."
                                } else {
                                    null
                                },
                        ),
                    )
                } else {
                    val exception = task.exception
                    callback(
                        ProviderTokenResult(
                            available = false,
                            supportStatus = "degradedNetworkUnavailable",
                            networkDegraded = true,
                            errorCode = "token_fetch_failed",
                            errorMessage =
                                exception?.message
                                    ?: "Failed to fetch the FCM registration token.",
                        ),
                    )
                }
            }
        } catch (error: Throwable) {
            handler.removeCallbacks(timeoutRunnable)
            callback(
                ProviderTokenResult(
                    available = false,
                    supportStatus = "degradedNetworkUnavailable",
                    networkDegraded = true,
                    errorCode = "token_fetch_exception",
                    errorMessage = error.message ?: "Failed to fetch the FCM token.",
                ),
            )
        }
    }

    private fun ensureFirebaseApp(context: Context): Boolean {
        return try {
            FirebaseApp.getApps(context).firstOrNull() ?: FirebaseApp.initializeApp(context)
            true
        } catch (_: Throwable) {
            false
        }
    }
}

internal class StubVendorPushProvider(
    override val name: String,
    private val preferredManufacturer: String,
) : PushProvider {
    override fun buildCapability(
        context: Context,
        gmsAvailable: Boolean,
        manufacturer: String,
        active: Boolean,
    ): Map<String, Any?> {
        val matchesManufacturer = manufacturer.equals(preferredManufacturer, ignoreCase = true)
        return mapOf(
            "provider" to name,
            "available" to false,
            "active" to active,
            "reason" to
                if (matchesManufacturer) {
                    "reserved_for_future_integration"
                } else {
                    "not_a_preferred_manufacturer"
                },
            "requiresGms" to false,
            "requiresNetwork" to true,
        )
    }

    override fun isAvailable(
        context: Context,
        gmsAvailable: Boolean,
        manufacturer: String,
    ): Boolean = false

    override fun initialize(
        context: Context,
        timeoutMs: Long,
        callback: (ProviderBootstrapResult) -> Unit,
    ) {
        callback(
            ProviderBootstrapResult(
                initialized = false,
                supportStatus = "unsupportedNoPushProvider",
                networkDegraded = false,
                errorCode = "${name}_not_implemented",
                errorMessage = "$name provider is reserved for future implementation.",
            ),
        )
    }

    override fun fetchToken(
        context: Context,
        timeoutMs: Long,
        callback: (ProviderTokenResult) -> Unit,
    ) {
        callback(
            ProviderTokenResult(
                available = false,
                supportStatus = "unsupportedNoPushProvider",
                networkDegraded = false,
                errorCode = "${name}_not_implemented",
                errorMessage = "$name provider is reserved for future implementation.",
            ),
        )
    }
}

internal object PushProviderDiagnostics {
    fun gmsAvailable(context: Context): Boolean {
        val result = GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(context)
        return result == ConnectionResult.SUCCESS
    }

    fun isNetworkAvailable(context: Context): Boolean {
        val connectivityManager =
            context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return false
        val network = connectivityManager.activeNetwork ?: return false
        val capabilities = connectivityManager.getNetworkCapabilities(network) ?: return false
        return capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
    }

    fun manufacturer(): String = Build.MANUFACTURER.ifBlank { "unknown" }

    fun brand(): String = Build.BRAND.ifBlank { "unknown" }

    fun model(): String = Build.MODEL.ifBlank { "unknown" }
}
