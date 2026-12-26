package com.supremelyre.rtkmanager

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MqttBackgroundBridge(private val activity: Activity, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    companion object {
        private const val PERMISSION_REQUEST_CODE = 906
    }

    private data class PendingStart(
        val title: String,
        val text: String,
        val result: MethodChannel.Result,
    )

    private val appContext = activity.applicationContext
    private val methods = MethodChannel(messenger, "rtkmanager/mqtt_background")
    private val events = EventChannel(messenger, "rtkmanager/mqtt_background/events")
    private val main = Handler(Looper.getMainLooper())
    private val connectivityManager =
        appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    private var sink: EventChannel.EventSink? = null
    private var pendingStart: PendingStart? = null
    private var notificationRequested = false
    private var callbackRegistered = false
    private var initialized = false
    private var activeNetworkHandle: Long? = null
    private var disposed = false

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            val handle = network.networkHandle
            main.post {
                if (disposed) return@post
                if (!initialized) {
                    initialized = true
                    activeNetworkHandle = handle
                    return@post
                }
                if (handle != activeNetworkHandle) {
                    activeNetworkHandle = handle
                    emit("network_available")
                }
            }
        }

        override fun onLost(network: Network) {
            val handle = network.networkHandle
            main.post {
                if (disposed) return@post
                if (handle == activeNetworkHandle) {
                    activeNetworkHandle = null
                    emit("network_lost")
                }
            }
        }
    }

    init {
        methods.setMethodCallHandler(this)
        events.setStreamHandler(this)
        MqttKeepAliveService.onStopRequested = {
            main.post {
                if (!disposed) emit("stop_requested")
            }
        }
        runCatching {
            connectivityManager?.registerDefaultNetworkCallback(networkCallback)
            callbackRegistered = connectivityManager != null
        }
    }

    override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) {
        sink = eventSink
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    private fun emit(type: String) {
        if (!disposed) {
            sink?.success(mapOf("type" to type))
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "start" -> {
                    val title = call.argument<String>("title")?.takeIf { it.isNotBlank() }
                        ?: MqttKeepAliveService.lastTitle
                    val text = call.argument<String>("text")?.takeIf { it.isNotBlank() }
                        ?: MqttKeepAliveService.lastText
                    MqttKeepAliveService.lastTitle = title
                    MqttKeepAliveService.lastText = text

                    if (MqttKeepAliveService.isRunning) {
                        MqttKeepAliveService.updateNotification(appContext, title, text)
                        result.success(statusMap())
                        return
                    }

                    val needsNotificationPermission =
                        Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                            PackageManager.PERMISSION_GRANTED
                    if (needsNotificationPermission && !notificationRequested) {
                        notificationRequested = true
                        pendingStart?.result?.success(statusMap())
                        pendingStart = PendingStart(title, text, result)
                        activity.requestPermissions(
                            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                            PERMISSION_REQUEST_CODE,
                        )
                    } else {
                        startServiceNow(title, text)
                        result.success(statusMap())
                    }
                }
                "update" -> {
                    val title = call.argument<String>("title")?.takeIf { it.isNotBlank() }
                        ?: MqttKeepAliveService.lastTitle
                    val text = call.argument<String>("text")?.takeIf { it.isNotBlank() }
                        ?: MqttKeepAliveService.lastText
                    MqttKeepAliveService.updateNotification(appContext, title, text)
                    result.success(null)
                }
                "stop" -> {
                    val pending = pendingStart
                    pendingStart = null
                    pending?.result?.success(statusMap())
                    runCatching {
                        appContext.stopService(Intent(appContext, MqttKeepAliveService::class.java))
                    }
                    result.success(null)
                }
                "getStatus" -> result.success(statusMap())
                "requestIgnoreBatteryOptimizations" -> {
                    requestIgnoreBatteryOptimizations()
                    result.success(null)
                }
                "openNotificationSettings" -> {
                    openNotificationSettings()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("mqtt_background", e.message ?: "后台保活操作失败", null)
        }
    }

    private fun startServiceNow(title: String, text: String) {
        if (disposed) return
        runCatching {
            val intent = Intent(appContext, MqttKeepAliveService::class.java).apply {
                action = MqttKeepAliveService.ACTION_START
                putExtra(MqttKeepAliveService.EXTRA_TITLE, title)
                putExtra(MqttKeepAliveService.EXTRA_TEXT, text)
            }
            ContextCompat.startForegroundService(appContext, intent)
        }
    }

    fun onPermissionsResult(code: Int) {
        if (code != PERMISSION_REQUEST_CODE) return
        val pending = pendingStart ?: return
        pendingStart = null
        startServiceNow(pending.title, pending.text)
        pending.result.success(statusMap())
    }

    private fun statusMap(): Map<String, Boolean> = mapOf(
        "running" to MqttKeepAliveService.isRunning,
        "ignoringBatteryOptimizations" to isIgnoringBatteryOptimizations(),
        "notificationsGranted" to areNotificationsGranted(),
    )

    private fun isIgnoringBatteryOptimizations(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        val powerManager = appContext.getSystemService(Context.POWER_SERVICE) as? PowerManager
        return powerManager?.isIgnoringBatteryOptimizations(activity.packageName) ?: true
    }

    private fun areNotificationsGranted(): Boolean {
        val enabled = NotificationManagerCompat.from(activity).areNotificationsEnabled()
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            enabled && activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED
        } else {
            enabled
        }
    }

    @SuppressLint("BatteryLife")
    private fun requestIgnoreBatteryOptimizations() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val direct = Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:${activity.packageName}"),
            )
            if (tryStartActivity(direct)) return
            if (tryStartActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))) {
                return
            }
        }
        openAppDetails()
    }

    private fun openNotificationSettings() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, activity.packageName)
            if (tryStartActivity(intent)) return
        }
        openAppDetails()
    }

    private fun openAppDetails() {
        tryStartActivity(
            Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.parse("package:${activity.packageName}"),
            ),
        )
    }

    private fun tryStartActivity(intent: Intent): Boolean =
        runCatching {
            activity.startActivity(intent)
            true
        }.getOrDefault(false)

    fun dispose() {
        disposed = true
        val pending = pendingStart
        pendingStart = null
        pending?.result?.success(statusMap())
        MqttKeepAliveService.onStopRequested = null
        if (callbackRegistered) {
            runCatching {
                connectivityManager?.unregisterNetworkCallback(networkCallback)
            }
            callbackRegistered = false
        }
        runCatching {
            appContext.stopService(Intent(appContext, MqttKeepAliveService::class.java))
        }
        sink = null
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
    }
}
