package com.supremelyre.rtkmanager

import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.nio.charset.StandardCharsets
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock
import javax.net.SocketFactory
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory

enum class NativeMqttState {
    DISCONNECTED,
    CONNECTING,
    CONNECTED,
    RECONNECTING,
    FAILED,
}

data class NativeMqttConfig(
    val host: String,
    val port: Int,
    val topic: String,
    val username: String = "",
    val password: String = "",
    val tls: Boolean = false,
    val clientId: String,
    val keepAliveSeconds: Int = 20,
    val pingTimeoutSeconds: Int = 10,
    val connectTimeoutMs: Int = 10_000,
    val subscribeTimeoutMs: Int = 10_000,
)

interface NativeMqttListener {
    fun onStateChanged(
        state: NativeMqttState,
        reconnectAttempt: Int,
        reconnectCount: Int,
        error: String?,
        lastDisconnectReason: String?,
    )

    fun onMessage(payload: String, receivedAtWallMs: Long)
}

data class MqttPacket(val type: Int, val flags: Int, val body: ByteArray)

data class DecodedPublish(
    val topic: String,
    val qos: Int,
    val packetId: Int?,
    val payload: ByteArray,
)

/** Minimal OASIS MQTT v3.1.1 wire codec (pure JVM, zero Android dependencies). */
object MqttCodec {
    const val TYPE_CONNECT = 1
    const val TYPE_CONNACK = 2
    const val TYPE_PUBLISH = 3
    const val TYPE_PUBACK = 4
    const val TYPE_PUBREC = 5
    const val TYPE_PUBREL = 6
    const val TYPE_PUBCOMP = 7
    const val TYPE_SUBSCRIBE = 8
    const val TYPE_SUBACK = 9
    const val TYPE_PINGREQ = 12
    const val TYPE_PINGRESP = 13
    const val TYPE_DISCONNECT = 14

    fun encodeRemainingLength(length: Int): ByteArray {
        require(length in 0..268_435_455) { "Invalid MQTT remaining length: $length" }
        val out = ByteArrayOutputStream(4)
        var x = length
        do {
            var digit = x % 128
            x /= 128
            if (x > 0) digit = digit or 0x80
            out.write(digit)
        } while (x > 0)
        return out.toByteArray()
    }

    fun decodeRemainingLength(input: InputStream): Int? {
        var multiplier = 1
        var value = 0
        var digits = 0
        do {
            val byte = input.read()
            if (byte < 0) {
                return if (digits == 0) null else throw EOFException("Truncated remaining length")
            }
            digits++
            if (digits > 4) {
                throw IOException("Malformed MQTT remaining length")
            }
            value += (byte and 0x7F) * multiplier
            multiplier *= 128
        } while ((byte and 0x80) != 0)
        return value
    }

    private fun writeUtf8(out: ByteArrayOutputStream, text: String) {
        val bytes = text.toByteArray(StandardCharsets.UTF_8)
        require(bytes.size <= 65_535) { "MQTT UTF-8 field exceeds 65535 bytes" }
        out.write((bytes.size ushr 8) and 0xFF)
        out.write(bytes.size and 0xFF)
        out.write(bytes)
    }

    private fun frame(headerByte: Int, body: ByteArray): ByteArray {
        val remLen = encodeRemainingLength(body.size)
        val out = ByteArray(1 + remLen.size + body.size)
        out[0] = headerByte.toByte()
        System.arraycopy(remLen, 0, out, 1, remLen.size)
        System.arraycopy(body, 0, out, 1 + remLen.size, body.size)
        return out
    }

    fun encodeConnect(
        clientId: String,
        keepAliveSeconds: Int,
        username: String = "",
        password: String = "",
    ): ByteArray {
        val body = ByteArrayOutputStream(64)
        // Protocol name "MQTT" + level 4 (MQTT 3.1.1)
        body.write(byteArrayOf(0x00, 0x04, 'M'.code.toByte(), 'Q'.code.toByte(), 'T'.code.toByte(), 'T'.code.toByte(), 0x04))
        var flags = 0x02 // cleanSession
        val hasUser = username.isNotEmpty()
        val hasPass = hasUser && password.isNotEmpty() // MQTT 3.1.1 §3.1.2.9
        if (hasUser) flags = flags or 0x80
        if (hasPass) flags = flags or 0x40
        body.write(flags)
        val ka = keepAliveSeconds.coerceIn(0, 65_535)
        body.write((ka ushr 8) and 0xFF)
        body.write(ka and 0xFF)
        writeUtf8(body, clientId)
        if (hasUser) writeUtf8(body, username)
        if (hasPass) writeUtf8(body, password)
        return frame(0x10, body.toByteArray())
    }

    fun encodeSubscribe(packetId: Int, topic: String, qos: Int = 0): ByteArray {
        val body = ByteArrayOutputStream(topic.length + 8)
        body.write((packetId ushr 8) and 0xFF)
        body.write(packetId and 0xFF)
        writeUtf8(body, topic)
        body.write(qos and 0x03)
        return frame(0x82, body.toByteArray())
    }

    fun encodePubAck(packetId: Int): ByteArray = byteArrayOf(
        0x40,
        0x02,
        ((packetId ushr 8) and 0xFF).toByte(),
        (packetId and 0xFF).toByte(),
    )

    fun encodePubRec(packetId: Int): ByteArray = byteArrayOf(
        0x50,
        0x02,
        ((packetId ushr 8) and 0xFF).toByte(),
        (packetId and 0xFF).toByte(),
    )

    fun encodePubComp(packetId: Int): ByteArray = byteArrayOf(
        0x70,
        0x02,
        ((packetId ushr 8) and 0xFF).toByte(),
        (packetId and 0xFF).toByte(),
    )

    fun encodePingReq(): ByteArray = byteArrayOf(0xC0.toByte(), 0x00)

    fun encodeDisconnect(): ByteArray = byteArrayOf(0xE0.toByte(), 0x00)

    fun readFully(input: InputStream, target: ByteArray) {
        var offset = 0
        while (offset < target.size) {
            val read = input.read(target, offset, target.size - offset)
            if (read < 0) throw EOFException("Unexpected EOF in MQTT packet")
            offset += read
        }
    }

    private fun drainFully(input: InputStream, count: Int) {
        val scratch = ByteArray(minOf(count, 4096))
        var remaining = count
        while (remaining > 0) {
            val read = input.read(scratch, 0, minOf(remaining, scratch.size))
            if (read < 0) throw EOFException("Unexpected EOF while draining oversized MQTT packet")
            remaining -= read
        }
    }

    fun readPacket(input: InputStream, maxRemainingLength: Int = 65_536): MqttPacket? {
        val first = input.read()
        if (first < 0) return null
        val type = (first ushr 4) and 0x0F
        val flags = first and 0x0F
        val remainingLength = decodeRemainingLength(input)
            ?: throw EOFException("Unexpected EOF reading remaining length")
        if (remainingLength > maxRemainingLength) {
            drainFully(input, remainingLength)
            return MqttPacket(type, flags, ByteArray(0))
        }
        val body = ByteArray(remainingLength)
        if (remainingLength > 0) {
            readFully(input, body)
        }
        return MqttPacket(type, flags, body)
    }

    fun decodePublish(packet: MqttPacket): DecodedPublish? {
        if (packet.type != TYPE_PUBLISH || packet.body.size < 2) return null
        val body = packet.body
        val topicLen = ((body[0].toInt() and 0xFF) shl 8) or (body[1].toInt() and 0xFF)
        if (2 + topicLen > body.size) return null
        val topic = String(body, 2, topicLen, StandardCharsets.UTF_8)
        var offset = 2 + topicLen
        val qos = (packet.flags ushr 1) and 0x03
        val packetId = if (qos > 0) {
            if (offset + 2 > body.size) return null
            val id = ((body[offset].toInt() and 0xFF) shl 8) or (body[offset + 1].toInt() and 0xFF)
            offset += 2
            id
        } else {
            null
        }
        val payload = if (offset <= body.size) body.copyOfRange(offset, body.size) else ByteArray(0)
        return DecodedPublish(topic, qos, packetId, payload)
    }
}

/**
 * Service-owned MQTT v3.1.1 client running on a dedicated daemon thread with
 * monotonic elapsed-time keep-alive tracking and wakeable exponential backoff.
 */
class NativeMqttSession(
    private val config: NativeMqttConfig,
    private val listener: NativeMqttListener,
    private val socketFactoryProvider: () -> SocketFactory = { SocketFactory.getDefault() },
    private val elapsedMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val wallClockMs: () -> Long = { System.currentTimeMillis() },
    private val reconnectDelayMs: (Int) -> Long = { attempt ->
        minOf(15_000L, 1_000L shl (attempt - 1).coerceIn(0, 4))
    },
) {
    private val writeLock = Any()
    private val sleepLock = ReentrantLock()
    private val sleepCondition = sleepLock.newCondition()

    @Volatile private var stopped = false
    @Volatile private var activeSocket: Socket? = null
    @Volatile private var awaitingPong = false
    @Volatile private var lastSentElapsedMs = 0L
    @Volatile private var lastPingSentElapsedMs = 0L
    @Volatile private var pendingReconnectReason: String? = null
    @Volatile private var forceWake = false
    @Volatile private var currentState = NativeMqttState.DISCONNECTED
    @Volatile private var hasConnectedOnce = false
    @Volatile private var reconnectAttempt = 0
    @Volatile private var reconnectCount = 0
    @Volatile private var lastDisconnectReason: String? = null

    private var worker: Thread? = null

    fun start() {
        synchronized(this) {
            if (worker != null || stopped) return
            val thread = Thread(::runLoop, "rtkmanager-mqtt-io").apply { isDaemon = true }
            worker = thread
            thread.start()
        }
    }

    fun stop() {
        stopped = true
        val socket = activeSocket
        if (socket != null) {
            runCatching {
                synchronized(writeLock) {
                    if (!socket.isClosed) {
                        socket.soTimeout = 500
                        socket.getOutputStream().write(MqttCodec.encodeDisconnect())
                        socket.getOutputStream().flush()
                    }
                }
            }
            closeQuietly(socket)
        }
        sleepLock.lock()
        try {
            forceWake = true
            sleepCondition.signalAll()
        } finally {
            sleepLock.unlock()
        }
        worker?.interrupt()
    }

    fun forceReconnect(reason: String) {
        if (stopped) return
        pendingReconnectReason = reason
        closeQuietly(activeSocket)
        sleepLock.lock()
        try {
            forceWake = true
            sleepCondition.signalAll()
        } finally {
            sleepLock.unlock()
        }
    }

    /** Called by AlarmManager watchdog to probe keep-alive or wake backoff sleep. */
    fun triggerWatchdog() {
        if (stopped) return
        val socket = activeSocket
        if (currentState == NativeMqttState.RECONNECTING || socket == null || socket.isClosed) {
            sleepLock.lock()
            try {
                forceWake = true
                sleepCondition.signalAll()
            } finally {
                sleepLock.unlock()
            }
            return
        }
        if (currentState == NativeMqttState.CONNECTED) {
            val now = elapsedMs()
            val keepAliveMs = config.keepAliveSeconds.coerceAtLeast(1) * 1_000L
            val pingTimeoutMs = config.pingTimeoutSeconds.coerceAtLeast(1) * 1_000L
            if (awaitingPong) {
                if (now - lastPingSentElapsedMs >= pingTimeoutMs) {
                    forceReconnect("心跳超时 (PINGRESP 未响应)")
                }
            } else if (now - lastSentElapsedMs >= keepAliveMs) {
                runCatching {
                    sendPacket(socket, MqttCodec.encodePingReq())
                    awaitingPong = true
                    lastPingSentElapsedMs = elapsedMs()
                }.onFailure {
                    forceReconnect(formatReason(it))
                }
            }
        }
    }

    private fun runLoop() {
        emitState(NativeMqttState.CONNECTING, error = null)
        while (!stopped) {
            var socket: Socket? = null
            var fatalError: String? = null
            var disconnectReason: String? = null
            try {
                socket = openSocket()
                activeSocket = socket
                val input = socket.getInputStream()

                // CONNECT -> CONNACK
                sendPacket(
                    socket,
                    MqttCodec.encodeConnect(
                        clientId = config.clientId,
                        keepAliveSeconds = config.keepAliveSeconds,
                        username = config.username,
                        password = config.password,
                    ),
                )
                val connAck = awaitConnAck(socket, input)
                if (stopped) break
                if (connAck != 0) {
                    val reason = connAckMessage(connAck)
                    if (isFatalConnAck(connAck) || !hasConnectedOnce) {
                        throw FatalMqttException(reason)
                    }
                    disconnectReason = reason
                    throw IOException(reason)
                }

                // SUBSCRIBE -> SUBACK
                sendPacket(socket, MqttCodec.encodeSubscribe(packetId = 1, topic = config.topic, qos = 0))
                val subOk = awaitSubAck(socket, input)
                if (stopped) break
                if (subOk == SubAckResult.REJECTED) {
                    throw FatalMqttException("服务器拒绝订阅，请检查主题和账号权限。")
                }
                if (subOk == SubAckResult.TIMEOUT) {
                    if (!hasConnectedOnce) {
                        throw FatalMqttException("主题订阅超时，请检查主题和访问权限。")
                    }
                    disconnectReason = "订阅响应超时 (SUBACK)"
                    throw IOException(disconnectReason)
                }

                // Connected
                hasConnectedOnce = true
                reconnectAttempt = 0
                awaitingPong = false
                pendingReconnectReason = null
                emitState(NativeMqttState.CONNECTED, error = null)

                // Read & keep-alive loop
                socket.soTimeout = 3_000
                val keepAliveMs = config.keepAliveSeconds.coerceAtLeast(1) * 1_000L
                val pingTimeoutMs = config.pingTimeoutSeconds.coerceAtLeast(1) * 1_000L
                while (!stopped) {
                    try {
                        val packet = MqttCodec.readPacket(input)
                        if (packet == null) {
                            disconnectReason = pendingReconnectReason ?: "对端关闭连接 (EOF)"
                            break
                        }
                        handlePacket(socket, packet)
                    } catch (_: SocketTimeoutException) {
                        // Fall through to monotonic keep-alive check.
                    }

                    if (stopped) break
                    val forced = pendingReconnectReason
                    if (forced != null) {
                        disconnectReason = forced
                        break
                    }

                    val now = elapsedMs()
                    if (awaitingPong) {
                        if (now - lastPingSentElapsedMs >= pingTimeoutMs) {
                            disconnectReason = "心跳超时 (PINGRESP 未响应)"
                            break
                        }
                    } else if (now - lastSentElapsedMs >= keepAliveMs) {
                        sendPacket(socket, MqttCodec.encodePingReq())
                        awaitingPong = true
                        lastPingSentElapsedMs = elapsedMs()
                    }
                }
            } catch (e: FatalMqttException) {
                fatalError = e.message
                disconnectReason = e.message
            } catch (e: Exception) {
                if (!stopped) {
                    disconnectReason = pendingReconnectReason ?: disconnectReason ?: formatReason(e)
                    if (!hasConnectedOnce && fatalError == null) {
                        fatalError = "无法连接 MQTT，请检查地址、端口、TLS 和账号。"
                    }
                }
            } finally {
                pendingReconnectReason = null
                awaitingPong = false
                activeSocket = null
                closeQuietly(socket)
            }

            if (stopped) break

            if (fatalError != null) {
                lastDisconnectReason = disconnectReason ?: fatalError
                emitState(NativeMqttState.FAILED, error = fatalError)
                return
            }

            reconnectCount++
            reconnectAttempt++
            lastDisconnectReason = disconnectReason ?: "连接中断"
            emitState(NativeMqttState.RECONNECTING, error = null)
            waitBackoff(reconnectDelayMs(reconnectAttempt))
        }

        if (currentState != NativeMqttState.FAILED) {
            emitState(NativeMqttState.DISCONNECTED, error = null)
        }
    }

    private fun openSocket(): Socket {
        val raw = socketFactoryProvider().createSocket()
        try {
            raw.tcpNoDelay = true
            raw.keepAlive = true
            raw.connect(InetSocketAddress(config.host, config.port), config.connectTimeoutMs)
            raw.soTimeout = minOf(config.connectTimeoutMs, 3_000)
            if (!config.tls) return raw

            val sslFactory = SSLSocketFactory.getDefault() as SSLSocketFactory
            val ssl = sslFactory.createSocket(raw, config.host, config.port, true) as SSLSocket
            val params = ssl.sslParameters
            params.endpointIdentificationAlgorithm = "HTTPS"
            ssl.sslParameters = params
            ssl.soTimeout = config.connectTimeoutMs
            ssl.startHandshake()
            ssl.soTimeout = minOf(config.connectTimeoutMs, 3_000)
            return ssl
        } catch (e: Exception) {
            closeQuietly(raw)
            throw e
        }
    }

    private fun awaitConnAck(socket: Socket, input: java.io.InputStream): Int {
        val deadline = elapsedMs() + config.connectTimeoutMs
        while (!stopped && elapsedMs() < deadline) {
            try {
                val packet = MqttCodec.readPacket(input) ?: throw EOFException("CONNACK EOF")
                if (packet.type == MqttCodec.TYPE_CONNACK) {
                    if (packet.body.size < 2) throw IOException("Malformed CONNACK")
                    return packet.body[1].toInt() and 0xFF
                }
            } catch (_: SocketTimeoutException) {
                // Retry until deadline.
            }
        }
        if (stopped) return 0
        throw SocketTimeoutException("CONNACK timeout")
    }

    private enum class SubAckResult { ACCEPTED, REJECTED, TIMEOUT }

    private fun awaitSubAck(socket: Socket, input: java.io.InputStream): SubAckResult {
        val deadline = elapsedMs() + config.subscribeTimeoutMs
        while (!stopped && elapsedMs() < deadline) {
            try {
                val packet = MqttCodec.readPacket(input) ?: throw EOFException("SUBACK EOF")
                when (packet.type) {
                    MqttCodec.TYPE_SUBACK -> {
                        if (packet.body.size < 3) throw IOException("Malformed SUBACK")
                        val code = packet.body[2].toInt() and 0xFF
                        return if (code == 0x80) SubAckResult.REJECTED else SubAckResult.ACCEPTED
                    }
                    MqttCodec.TYPE_PUBLISH -> handlePublish(socket, packet)
                    MqttCodec.TYPE_PINGRESP -> awaitingPong = false
                }
            } catch (_: SocketTimeoutException) {
                // Retry until deadline.
            }
        }
        return SubAckResult.TIMEOUT
    }

    private fun handlePacket(socket: Socket, packet: MqttPacket) {
        when (packet.type) {
            MqttCodec.TYPE_PUBLISH -> handlePublish(socket, packet)
            MqttCodec.TYPE_PINGRESP -> awaitingPong = false
            MqttCodec.TYPE_PUBREL -> {
                if (packet.body.size >= 2) {
                    val packetId = ((packet.body[0].toInt() and 0xFF) shl 8) or (packet.body[1].toInt() and 0xFF)
                    sendPacket(socket, MqttCodec.encodePubComp(packetId))
                }
            }
        }
    }

    private fun handlePublish(socket: Socket, packet: MqttPacket) {
        val publish = MqttCodec.decodePublish(packet) ?: return
        if (publish.qos == 1 && publish.packetId != null) {
            sendPacket(socket, MqttCodec.encodePubAck(publish.packetId))
        } else if (publish.qos == 2 && publish.packetId != null) {
            sendPacket(socket, MqttCodec.encodePubRec(publish.packetId))
        }
        val text = String(publish.payload, StandardCharsets.UTF_8)
        listener.onMessage(text, wallClockMs())
    }

    private fun sendPacket(socket: Socket, bytes: ByteArray) {
        synchronized(writeLock) {
            val out = socket.getOutputStream()
            out.write(bytes)
            out.flush()
            lastSentElapsedMs = elapsedMs()
        }
    }

    private fun waitBackoff(delayMs: Long) {
        if (delayMs <= 0L) return
        val end = elapsedMs() + delayMs
        sleepLock.lock()
        try {
            forceWake = false
            while (!stopped && !forceWake) {
                val remaining = end - elapsedMs()
                if (remaining <= 0L) break
                try {
                    sleepCondition.await(remaining, TimeUnit.MILLISECONDS)
                } catch (_: InterruptedException) {
                    if (stopped) break
                }
            }
            forceWake = false
        } finally {
            sleepLock.unlock()
        }
    }

    private class FatalMqttException(message: String) : IOException(message)

    private fun emitState(state: NativeMqttState, error: String?) {
        currentState = state
        listener.onStateChanged(
            state = state,
            reconnectAttempt = reconnectAttempt,
            reconnectCount = reconnectCount,
            error = error,
            lastDisconnectReason = lastDisconnectReason,
        )
    }

    private fun isFatalConnAck(code: Int): Boolean = code in setOf(1, 2, 4, 5)

    private fun connAckMessage(code: Int): String = when (code) {
        1 -> "连接被拒绝：不支持的 MQTT 协议版本"
        2 -> "连接被拒绝：客户端标识无效"
        3 -> "连接被拒绝：服务器不可用"
        4 -> "连接被拒绝：用户名或密码错误"
        5 -> "连接被拒绝：未授权"
        else -> "连接被拒绝：错误码 $code"
    }

    private fun formatReason(error: Throwable): String {
        val name = error.javaClass.simpleName
        val message = error.message?.takeIf { it.isNotBlank() }
        return if (message == null) name else "$name: $message"
    }

    private fun closeQuietly(socket: Socket?) {
        if (socket == null) return
        runCatching { socket.close() }
    }
}
