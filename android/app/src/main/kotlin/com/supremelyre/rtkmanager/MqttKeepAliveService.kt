package com.supremelyre.rtkmanager

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.Executors
import javax.net.SocketFactory

class MqttKeepAliveService : Service() {
    data class BufferedMessage(
        val seq: Long,
        val receivedAtMs: Long,
        val payload: String,
    )

    interface ServiceEventListener {
        fun onStateChanged(payload: Map<String, Any?>)
        fun onMessage(payload: Map<String, Any?>)
        fun onStopRequested()
    }

    companion object {
        const val CHANNEL_ID = "mqtt_position_receive_v2"
        const val NOTIFICATION_ID = 902
        const val ACTION_START = "com.supremelyre.rtkmanager.mqtt.START"
        const val ACTION_START_MQTT = "com.supremelyre.rtkmanager.mqtt.START_MQTT"
        const val ACTION_STOP = "com.supremelyre.rtkmanager.mqtt.STOP"
        const val ACTION_WATCHDOG = "com.supremelyre.rtkmanager.mqtt.WATCHDOG"
        const val EXTRA_TITLE = "title"
        const val EXTRA_TEXT = "text"
        private const val WATCHDOG_REQUEST_CODE = 9021
        private const val MAX_BUFFERED_MESSAGES = 20_000
        private const val NOTIFICATION_THROTTLE_MS = 2_000L

        private val deviceIdRegex = Regex("\"device_id\"\\s*:\\s*\"([^\"]{1,128})\"")
        private val stateLock = Any()

        @Volatile var isRunning: Boolean = false
            private set
        @Volatile var lastTitle: String = "RTK Manager · MQTT 接收"
        @Volatile var lastText: String = "正在保持后台连接"
        @Volatile var uiListener: ServiceEventListener? = null
        @Volatile var onStopRequested: (() -> Unit)? = null

        private var sessionId: Long = 0L
        private var activeConfig: NativeMqttConfig? = null
        private var connectionState: String = "disconnected"
        private var lastError: String? = null
        private var lastDisconnectReason: String? = null
        private var reconnectAttempt: Int = 0
        private var reconnectCount: Int = 0
        private var receivedCount: Long = 0L
        private var lastMessageAtMs: Long = 0L
        private var lastDeviceId: String? = null
        private var nextSeq: Long = 1L
        private var lastArchivedSeq: Long = 0L
        private var lastNotificationElapsedMs: Long = 0L
        private val buffer: ArrayDeque<BufferedMessage> = ArrayDeque()

        @Volatile private var activeSession: NativeMqttSession? = null
        @Volatile private var activeServiceRef: MqttKeepAliveService? = null

        fun ensureChannel(context: Context) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val manager = context.getSystemService(NotificationManager::class.java) ?: return
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "MQTT 位置后台接收",
                    NotificationManager.IMPORTANCE_DEFAULT,
                ).apply {
                    setSound(null, null)
                    enableVibration(false)
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                    setShowBadge(false)
                }
                manager.createNotificationChannel(channel)
            }
        }

        fun buildNotification(context: Context, title: String, text: String): Notification {
            val openIntent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val openPending = PendingIntent.getActivity(
                context,
                0,
                openIntent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val stopIntent = Intent(context, MqttKeepAliveService::class.java).setAction(ACTION_STOP)
            val stopPending = PendingIntent.getService(
                context,
                1,
                stopIntent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            return NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.ic_menu_mylocation)
                .setContentTitle(title)
                .setContentText(text)
                .setStyle(NotificationCompat.BigTextStyle().bigText(text))
                .setPriority(NotificationCompat.PRIORITY_DEFAULT)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
                .setCategory(NotificationCompat.CATEGORY_SERVICE)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
                .setContentIntent(openPending)
                .addAction(0, "断开", stopPending)
                .build()
        }

        fun updateNotification(context: Context, title: String, text: String) {
            lastTitle = title
            lastText = text
            if (!isRunning) return
            ensureChannel(context)
            runCatching {
                context.getSystemService(NotificationManager::class.java)
                    ?.notify(NOTIFICATION_ID, buildNotification(context, title, text))
            }
        }

        fun attachListener(listener: ServiceEventListener) {
            uiListener = listener
        }

        fun detachListener(listener: ServiceEventListener) {
            if (uiListener === listener) {
                uiListener = null
            }
        }

        fun generateClientId(): String =
            "rtkm_${System.currentTimeMillis().toString(36)}_${UUID.randomUUID().toString().take(6)}"

        fun startSession(context: Context, config: NativeMqttConfig): Long {
            val newId: Long
            synchronized(stateLock) {
                sessionId++
                newId = sessionId
                activeConfig = config
                connectionState = "connecting"
                lastError = null
                lastDisconnectReason = null
                reconnectAttempt = 0
                reconnectCount = 0
                receivedCount = 0L
                lastMessageAtMs = 0L
                lastDeviceId = null
                nextSeq = 1L
                lastArchivedSeq = 0L
                lastNotificationElapsedMs = 0L
                buffer.clear()
                lastTitle = "RTK Manager · MQTT 接收"
                lastText = "正在连接 ${config.host}:${config.port}"
            }
            val intent = Intent(context.applicationContext, MqttKeepAliveService::class.java).apply {
                action = ACTION_START_MQTT
                putExtra(EXTRA_TITLE, lastTitle)
                putExtra(EXTRA_TEXT, lastText)
            }
            ContextCompat.startForegroundService(context.applicationContext, intent)
            return newId
        }

        fun stopSession(context: Context) {
            val service = activeServiceRef
            if (service != null) {
                service.stopActiveSession(emitStopEvent = false)
                return
            }
            synchronized(stateLock) {
                activeConfig = null
                connectionState = "disconnected"
                lastError = null
                reconnectAttempt = 0
                buffer.clear()
            }
            activeSession?.stop()
            activeSession = null
            runCatching {
                context.applicationContext.stopService(
                    Intent(context.applicationContext, MqttKeepAliveService::class.java),
                )
            }
        }

        fun pokeWatchdog(context: Context) {
            val service = activeServiceRef
            if (service != null) {
                service.triggerWatchdogAsync()
                return
            }
            val hasConfig = synchronized(stateLock) {
                activeConfig != null && (connectionState == "connected" || connectionState == "reconnecting" || connectionState == "connecting")
            }
            if (hasConfig) {
                runCatching {
                    val intent = Intent(context.applicationContext, MqttKeepAliveService::class.java)
                        .setAction(ACTION_WATCHDOG)
                    context.applicationContext.startService(intent)
                }
            }
        }

        fun ackArchivedSeq(targetSessionId: Long, seq: Long) {
            synchronized(stateLock) {
                if (targetSessionId == sessionId && seq > lastArchivedSeq) {
                    lastArchivedSeq = seq
                }
            }
        }

        fun drainMessages(sinceSeq: Long, limit: Int): Map<String, Any?> {
            val clampedLimit = limit.coerceIn(1, 500)
            synchronized(stateLock) {
                val items = ArrayList<Map<String, Any?>>(minOf(clampedLimit, buffer.size))
                var lastSeqOut = sinceSeq
                var hasMore = false
                for (msg in buffer) {
                    if (msg.seq <= sinceSeq) continue
                    if (items.size >= clampedLimit) {
                        hasMore = true
                        break
                    }
                    items.add(
                        mapOf(
                            "sessionId" to sessionId,
                            "seq" to msg.seq,
                            "receivedAtMs" to msg.receivedAtMs,
                            "payload" to msg.payload,
                        ),
                    )
                    lastSeqOut = msg.seq
                }
                val latestSeq = if (nextSeq > 1L) nextSeq - 1L else 0L
                if (lastSeqOut < latestSeq && !hasMore && items.isEmpty()) {
                    lastSeqOut = latestSeq
                }
                return mapOf(
                    "sessionId" to sessionId,
                    "messages" to items,
                    "lastSeq" to lastSeqOut,
                    "hasMore" to hasMore,
                )
            }
        }

        fun snapshotMap(): Map<String, Any?> {
            synchronized(stateLock) {
                val config = activeConfig
                val configMap = if (config != null) {
                    mapOf(
                        "host" to config.host,
                        "port" to config.port,
                        "topic" to config.topic,
                        "username" to config.username,
                        "password" to config.password,
                        "tls" to config.tls,
                    )
                } else {
                    null
                }
                return mapOf(
                    "running" to isRunning,
                    "sessionId" to sessionId,
                    "connection" to connectionState,
                    "error" to lastError,
                    "lastDisconnectReason" to lastDisconnectReason,
                    "reconnectAttempt" to reconnectAttempt,
                    "reconnectCount" to reconnectCount,
                    "receivedCount" to receivedCount,
                    "lastMessageAtMs" to lastMessageAtMs,
                    "lastSeq" to if (nextSeq > 1L) nextSeq - 1L else 0L,
                    "lastArchivedSeq" to lastArchivedSeq,
                    "config" to configMap,
                )
            }
        }

        private fun extractDeviceId(payload: String): String? =
            deviceIdRegex.find(payload)?.groupValues?.getOrNull(1)

        private fun formatNotificationTextLocked(): String {
            val config = activeConfig
            return when (connectionState) {
                "connected" -> when {
                    receivedCount > 0L && !lastDeviceId.isNullOrBlank() ->
                        "已连接 · 已收 $receivedCount 条（最新：$lastDeviceId）"
                    receivedCount > 0L ->
                        "已连接 · 已收 $receivedCount 条"
                    config != null ->
                        "已连接 · 监听主题 ${config.topic}"
                    else ->
                        "已连接"
                }
                "connecting" ->
                    if (config != null) "正在连接 ${config.host}:${config.port}" else "正在连接 MQTT"
                "reconnecting" ->
                    "连接中断，正在重连（第 $reconnectAttempt 次）"
                "failed" ->
                    lastError ?: "连接失败"
                else ->
                    "已断开"
            }
        }

        private fun stateString(state: NativeMqttState): String = when (state) {
            NativeMqttState.DISCONNECTED -> "disconnected"
            NativeMqttState.CONNECTING -> "connecting"
            NativeMqttState.CONNECTED -> "connected"
            NativeMqttState.RECONNECTING -> "reconnecting"
            NativeMqttState.FAILED -> "failed"
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private val watchdogExecutor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "rtkmanager-mqtt-watchdog").apply { isDaemon = true }
    }
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var connectivityManager: ConnectivityManager? = null
    private var networkCallbackRegistered = false
    private var networkInitialized = false
    @Volatile private var activeNetwork: Network? = null
    @Volatile private var activeNetworkHandle: Long? = null

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            val handle = network.networkHandle
            if (!networkInitialized) {
                networkInitialized = true
                activeNetwork = network
                activeNetworkHandle = handle
                return
            }
            if (handle != activeNetworkHandle) {
                activeNetwork = network
                activeNetworkHandle = handle
                watchdogExecutor.execute {
                    activeSession?.forceReconnect("网络已切换")
                }
            }
        }

        override fun onLost(network: Network) {
            val handle = network.networkHandle
            if (handle == activeNetworkHandle) {
                activeNetwork = null
                activeNetworkHandle = null
                watchdogExecutor.execute {
                    activeSession?.forceReconnect("网络已断开")
                }
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        activeServiceRef = this
        connectivityManager = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        runCatching {
            val cm = connectivityManager ?: return@runCatching
            val current = cm.activeNetwork
            if (current != null) {
                activeNetwork = current
                activeNetworkHandle = current.networkHandle
                networkInitialized = true
            }
            cm.registerDefaultNetworkCallback(networkCallback)
            networkCallbackRegistered = true
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopActiveSession(emitStopEvent = true)
                return START_NOT_STICKY
            }
            ACTION_WATCHDOG -> {
                val config = synchronized(stateLock) { activeConfig }
                if (config == null || activeSession == null) {
                    cancelWatchdog()
                    stopForegroundAndSelf()
                    return START_NOT_STICKY
                }
                if (!isRunning) {
                    startForegroundCompat(lastTitle, lastText)
                    isRunning = true
                }
                acquireLocks()
                triggerWatchdogAsync()
                scheduleWatchdog(maxOf(15_000L, config.keepAliveSeconds * 1_000L))
                return START_NOT_STICKY
            }
            ACTION_START_MQTT -> {
                val title = intent.getStringExtra(EXTRA_TITLE)?.takeIf { it.isNotBlank() } ?: lastTitle
                val text = intent.getStringExtra(EXTRA_TEXT)?.takeIf { it.isNotBlank() } ?: lastText
                lastTitle = title
                lastText = text
                startForegroundCompat(title, text)
                acquireLocks()
                isRunning = true

                val (targetSessionId, config) = synchronized(stateLock) { sessionId to activeConfig }
                if (config != null) {
                    launchNativeSession(targetSessionId, config)
                    scheduleWatchdog(maxOf(15_000L, config.keepAliveSeconds * 1_000L))
                }
                return START_NOT_STICKY
            }
            else -> {
                val title = intent?.getStringExtra(EXTRA_TITLE)?.takeIf { it.isNotBlank() } ?: lastTitle
                val text = intent?.getStringExtra(EXTRA_TEXT)?.takeIf { it.isNotBlank() } ?: lastText
                lastTitle = title
                lastText = text
                startForegroundCompat(title, text)
                acquireLocks()
                isRunning = true
                return START_NOT_STICKY
            }
        }
    }

    private fun startForegroundCompat(title: String, text: String) {
        ensureChannel(this)
        val notification = buildNotification(this, title, text)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            try {
                ServiceCompat.startForeground(
                    this,
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING,
                )
            } catch (_: Exception) {
                ServiceCompat.startForeground(
                    this,
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
                )
            }
        } else {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, 0)
        }
    }

    private fun launchNativeSession(targetSessionId: Long, config: NativeMqttConfig) {
        activeSession?.stop()
        val session = NativeMqttSession(
            config = config,
            socketFactoryProvider = {
                activeNetwork?.socketFactory ?: SocketFactory.getDefault()
            },
            elapsedMs = { SystemClock.elapsedRealtime() },
            wallClockMs = { System.currentTimeMillis() },
            listener = object : NativeMqttListener {
                override fun onStateChanged(
                    state: NativeMqttState,
                    reconnectAttempt: Int,
                    reconnectCount: Int,
                    error: String?,
                    lastDisconnectReason: String?,
                ) {
                    val eventPayload: Map<String, Any?>?
                    val notificationText: String?
                    val isFatalFailure: Boolean
                    synchronized(stateLock) {
                        if (targetSessionId != sessionId) return
                        connectionState = stateString(state)
                        Companion.reconnectAttempt = reconnectAttempt
                        Companion.reconnectCount = reconnectCount
                        lastError = error
                        if (lastDisconnectReason != null) {
                            Companion.lastDisconnectReason = lastDisconnectReason
                        }
                        notificationText = formatNotificationTextLocked()
                        lastNotificationElapsedMs = SystemClock.elapsedRealtime()
                        isFatalFailure = state == NativeMqttState.FAILED
                        eventPayload = mapOf(
                            "type" to "native_state",
                            "sessionId" to targetSessionId,
                            "connection" to connectionState,
                            "reconnectAttempt" to reconnectAttempt,
                            "reconnectCount" to reconnectCount,
                            "error" to error,
                            "lastDisconnectReason" to Companion.lastDisconnectReason,
                            "running" to (!isFatalFailure && isRunning),
                        )
                    }
                    if (isFatalFailure) {
                        activeSession = null
                        cancelWatchdog()
                        releaseLocks()
                        isRunning = false
                        main.post {
                            uiListener?.onStateChanged(eventPayload!!)
                            ServiceCompat.stopForeground(
                                this@MqttKeepAliveService,
                                ServiceCompat.STOP_FOREGROUND_REMOVE,
                            )
                            stopSelf()
                        }
                    } else {
                        if (notificationText != null) {
                            updateNotification(this@MqttKeepAliveService, lastTitle, notificationText)
                        }
                        main.post { uiListener?.onStateChanged(eventPayload!!) }
                    }
                }

                override fun onMessage(payload: String, receivedAtWallMs: Long) {
                    val eventPayload: Map<String, Any?>
                    val notifyText: String?
                    synchronized(stateLock) {
                        if (targetSessionId != sessionId) return
                        val seq = nextSeq++
                        receivedCount++
                        lastMessageAtMs = receivedAtWallMs
                        val deviceId = extractDeviceId(payload)
                        if (!deviceId.isNullOrBlank()) {
                            lastDeviceId = deviceId
                        }
                        buffer.addLast(BufferedMessage(seq, receivedAtWallMs, payload))
                        while (buffer.size > MAX_BUFFERED_MESSAGES) {
                            buffer.removeFirst()
                        }
                        val nowElapsed = SystemClock.elapsedRealtime()
                        notifyText = if (nowElapsed - lastNotificationElapsedMs >= NOTIFICATION_THROTTLE_MS) {
                            lastNotificationElapsedMs = nowElapsed
                            formatNotificationTextLocked()
                        } else {
                            null
                        }
                        eventPayload = mapOf(
                            "type" to "native_message",
                            "sessionId" to targetSessionId,
                            "seq" to seq,
                            "receivedAtMs" to receivedAtWallMs,
                            "payload" to payload,
                        )
                    }
                    if (notifyText != null) {
                        updateNotification(this@MqttKeepAliveService, lastTitle, notifyText)
                    }
                    main.post { uiListener?.onMessage(eventPayload) }
                }
            },
        )
        activeSession = session
        session.start()
    }

    private fun triggerWatchdogAsync() {
        watchdogExecutor.execute {
            activeSession?.triggerWatchdog()
        }
    }

    private fun watchdogPendingIntent(): PendingIntent {
        val intent = Intent(this, MqttKeepAliveService::class.java).setAction(ACTION_WATCHDOG)
        return PendingIntent.getService(
            this,
            WATCHDOG_REQUEST_CODE,
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    private fun scheduleWatchdog(delayMs: Long) {
        val alarmManager = getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        val triggerAt = SystemClock.elapsedRealtime() + delayMs.coerceAtLeast(15_000L)
        runCatching {
            alarmManager.setAndAllowWhileIdle(
                AlarmManager.ELAPSED_REALTIME_WAKEUP,
                triggerAt,
                watchdogPendingIntent(),
            )
        }
    }

    private fun cancelWatchdog() {
        val alarmManager = getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        runCatching {
            alarmManager.cancel(watchdogPendingIntent())
        }
    }

    private fun stopActiveSession(emitStopEvent: Boolean) {
        val session = activeSession
        activeSession = null
        synchronized(stateLock) {
            sessionId++
            activeConfig = null
            connectionState = "disconnected"
            lastError = null
            reconnectAttempt = 0
            buffer.clear()
        }
        session?.stop()
        cancelWatchdog()
        stopForegroundAndSelf()
        if (emitStopEvent) {
            main.post {
                uiListener?.onStopRequested()
                onStopRequested?.invoke()
            }
        }
    }

    private fun stopForegroundAndSelf() {
        releaseLocks()
        isRunning = false
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun acquireLocks() {
        runCatching {
            val powerManager = getSystemService(Context.POWER_SERVICE) as? PowerManager
            if (wakeLock == null && powerManager != null) {
                wakeLock = powerManager.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "rtkmanager:mqttKeepAlive",
                ).apply { setReferenceCounted(false) }
            }
            if (wakeLock?.isHeld == false) {
                wakeLock?.acquire()
            }
        }

        runCatching {
            val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            if (wifiLock == null && wifiManager != null) {
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    @Suppress("DEPRECATION")
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                wifiLock = wifiManager.createWifiLock(mode, "rtkmanager:mqttWifiLock").apply {
                    setReferenceCounted(false)
                }
            }
            if (wifiLock?.isHeld == false) {
                wifiLock?.acquire()
            }
        }
    }

    private fun releaseLocks() {
        runCatching {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
        }
        wakeLock = null

        runCatching {
            if (wifiLock?.isHeld == true) {
                wifiLock?.release()
            }
        }
        wifiLock = null
    }

    override fun onDestroy() {
        if (activeServiceRef === this) {
            activeServiceRef = null
        }
        if (networkCallbackRegistered) {
            runCatching {
                connectivityManager?.unregisterNetworkCallback(networkCallback)
            }
            networkCallbackRegistered = false
        }
        cancelWatchdog()
        activeSession?.stop()
        activeSession = null
        watchdogExecutor.shutdownNow()
        isRunning = false
        releaseLocks()
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }
}
