package com.supremelyre.rtkmanager

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MqttBackgroundBridge(private val activity: Activity, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler,
    MqttKeepAliveService.ServiceEventListener {
    companion object {
        private const val PERMISSION_REQUEST_CODE = 906
    }

    private val appContext = activity.applicationContext
    private val methods = MethodChannel(messenger, "rtkmanager/mqtt_background")
    private val events = EventChannel(messenger, "rtkmanager/mqtt_background/events")
    private var sink: EventChannel.EventSink? = null
    private var notificationRequested = false
    private var disposed = false

    init {
        methods.setMethodCallHandler(this)
        events.setStreamHandler(this)
        MqttKeepAliveService.attachListener(this)
    }

    override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) {
        sink = eventSink
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    override fun onStateChanged(payload: Map<String, Any?>) {
        if (!disposed) {
            sink?.success(payload)
        }
    }

    override fun onMessage(payload: Map<String, Any?>) {
        if (!disposed) {
            sink?.success(payload)
        }
    }

    override fun onStopRequested() {
        if (!disposed) {
            sink?.success(mapOf("type" to "stop_requested"))
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "connect" -> {
                    val host = call.argument<String>("host")?.trim().orEmpty()
                    val port = call.argument<Number>("port")?.toInt() ?: 1883
                    val topic = call.argument<String>("topic")?.trim().orEmpty()
                    if (host.isEmpty() || topic.isEmpty() || port !in 1..65535) {
                        result.error("invalid_args", "MQTT 地址、端口或主题无效", null)
                        return
                    }
                    val config = NativeMqttConfig(
                        host = host,
                        port = port,
                        topic = topic,
                        username = call.argument<String>("username").orEmpty(),
                        password = call.argument<String>("password").orEmpty(),
                        tls = call.argument<Boolean>("tls") == true,
                        clientId = MqttKeepAliveService.generateClientId(),
                        keepAliveSeconds = call.argument<Number>("keepAliveSeconds")?.toInt() ?: 20,
                        pingTimeoutSeconds = call.argument<Number>("pingTimeoutSeconds")?.toInt() ?: 10,
                        connectTimeoutMs = call.argument<Number>("connectTimeoutMs")?.toInt() ?: 10_000,
                        subscribeTimeoutMs = call.argument<Number>("subscribeTimeoutMs")?.toInt() ?: 10_000,
                    )
                    // Start service immediately without blocking behind the notification dialog.
                    MqttKeepAliveService.startSession(appContext, config)
                    requestNotificationPermissionOnce()
                    result.success(fullSnapshotMap())
                }
                "disconnect" -> {
                    MqttKeepAliveService.stopSession(appContext)
                    result.success(null)
                }
                "getSnapshot", "getStatus" -> result.success(fullSnapshotMap())
                "drainMessages" -> {
                    val sinceSeq = call.argument<Number>("sinceSeq")?.toLong() ?: 0L
                    val limit = call.argument<Number>("limit")?.toInt() ?: 500
                    result.success(MqttKeepAliveService.drainMessages(sinceSeq, limit))
                }
                "ackArchivedSeq" -> {
                    val sessionId = call.argument<Number>("sessionId")?.toLong() ?: 0L
                    val seq = call.argument<Number>("seq")?.toLong() ?: 0L
                    MqttKeepAliveService.ackArchivedSeq(sessionId, seq)
                    result.success(null)
                }
                "pokeWatchdog" -> {
                    MqttKeepAliveService.pokeWatchdog(appContext)
                    result.success(null)
                }
                "start" -> {
                    val title = call.argument<String>("title")?.takeIf { it.isNotBlank() }
                        ?: MqttKeepAliveService.lastTitle
                    val text = call.argument<String>("text")?.takeIf { it.isNotBlank() }
                        ?: MqttKeepAliveService.lastText
                    MqttKeepAliveService.lastTitle = title
                    MqttKeepAliveService.lastText = text
                    if (MqttKeepAliveService.isRunning) {
                        MqttKeepAliveService.updateNotification(appContext, title, text)
                    } else {
                        val intent = Intent(appContext, MqttKeepAliveService::class.java).apply {
                            action = MqttKeepAliveService.ACTION_START
                            putExtra(MqttKeepAliveService.EXTRA_TITLE, title)
                            putExtra(MqttKeepAliveService.EXTRA_TEXT, text)
                        }
                        ContextCompat.startForegroundService(appContext, intent)
                        requestNotificationPermissionOnce()
                    }
                    result.success(fullSnapshotMap())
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
                    MqttKeepAliveService.stopSession(appContext)
                    result.success(null)
                }
                "requestIgnoreBatteryOptimizations" -> {
                    requestIgnoreBatteryOptimizations()
                    result.success(null)
                }
                "openNotificationSettings" -> {
                    openNotificationSettings()
                    result.success(null)
                }
                "openOemBackgroundSettings" -> {
                    openOemBackgroundSettings()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("mqtt_background", e.message ?: "后台保活操作失败", null)
        }
    }

    private fun requestNotificationPermissionOnce() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            !notificationRequested &&
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            notificationRequested = true
            runCatching {
                activity.requestPermissions(
                    arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                    PERMISSION_REQUEST_CODE,
                )
            }
        }
    }

    fun onPermissionsResult(code: Int) {
        if (code != PERMISSION_REQUEST_CODE) return
        if (areNotificationsGranted() && MqttKeepAliveService.isRunning) {
            MqttKeepAliveService.updateNotification(
                appContext,
                MqttKeepAliveService.lastTitle,
                MqttKeepAliveService.lastText,
            )
        }
    }

    private fun fullSnapshotMap(): Map<String, Any?> {
        val snapshot = MqttKeepAliveService.snapshotMap().toMutableMap()
        snapshot["ignoringBatteryOptimizations"] = isIgnoringBatteryOptimizations()
        snapshot["notificationsGranted"] = areNotificationsGranted()
        snapshot["manufacturer"] = Build.MANUFACTURER ?: ""
        snapshot["nativeTransport"] = true
        return snapshot
    }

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

    private fun openOemBackgroundSettings() {
        val manufacturer = (Build.MANUFACTURER ?: "").lowercase()
        val candidates = mutableListOf<Intent>()
        when {
            manufacturer.contains("xiaomi") ||
                manufacturer.contains("redmi") ||
                manufacturer.contains("poco") -> {
                candidates.add(
                    Intent().setComponent(
                        ComponentName(
                            "com.miui.powerkeeper",
                            "com.miui.powerkeeper.ui.HiddenAppsConfigActivity",
                        ),
                    ).putExtra("package_name", activity.packageName)
                        .putExtra("package_label", activity.applicationInfo.loadLabel(activity.packageManager).toString()),
                )
                candidates.add(
                    Intent().setComponent(
                        ComponentName(
                            "com.miui.securitycenter",
                            "com.miui.permcenter.autostart.AutoStartManagementActivity",
                        ),
                    ),
                )
            }
            manufacturer.contains("huawei") || manufacturer.contains("honor") -> {
                candidates.add(
                    Intent().setComponent(
                        ComponentName(
                            "com.huawei.systemmanager",
                            "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
                        ),
                    ),
                )
                candidates.add(
                    Intent().setComponent(
                        ComponentName(
                            "com.huawei.systemmanager",
                            "com.huawei.systemmanager.optimize.process.ProtectActivity",
                        ),
                    ),
                )
            }
            manufacturer.contains("oppo") ||
                manufacturer.contains("oneplus") ||
                manufacturer.contains("realme") -> {
                candidates.add(
                    Intent().setComponent(
                        ComponentName(
                            "com.coloros.safecenter",
                            "com.coloros.safecenter.permission.startup.StartupAppListActivity",
                        ),
                    ),
                )
                candidates.add(
                    Intent().setComponent(
                        ComponentName(
                            "com.oplus.battery",
                            "com.oplus.powermanager.fuelgaue.PowerConsumptionActivity",
                        ),
                    ),
                )
            }
            manufacturer.contains("vivo") || manufacturer.contains("iqoo") -> {
                candidates.add(
                    Intent().setComponent(
                        ComponentName(
                            "com.iqoo.secure",
                            "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager",
                        ),
                    ),
                )
                candidates.add(
                    Intent().setComponent(
                        ComponentName(
                            "com.vivo.abe",
                            "com.vivo.applicationbehaviorengine.ui.ExcessivePowerManagerActivity",
                        ),
                    ),
                )
            }
        }
        for (intent in candidates) {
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
        // Do NOT stop MqttKeepAliveService here so background reception survives
        // Activity destruction / recreation.
        MqttKeepAliveService.detachListener(this)
        sink = null
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
    }
}
