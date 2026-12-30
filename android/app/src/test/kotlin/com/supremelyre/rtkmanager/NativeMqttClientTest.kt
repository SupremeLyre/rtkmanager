package com.supremelyre.rtkmanager

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.ServerSocket
import java.net.Socket
import java.nio.charset.StandardCharsets
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

class NativeMqttClientTest {
    private fun waitUntil(timeoutMs: Long = 5_000L, predicate: () -> Boolean): Boolean {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (predicate()) return true
            Thread.sleep(15)
        }
        return predicate()
    }

    private fun buildPublishFrame(topic: String, payload: String, qos: Int = 0, packetId: Int? = null): ByteArray {
        val topicBytes = topic.toByteArray(StandardCharsets.UTF_8)
        val payloadBytes = payload.toByteArray(StandardCharsets.UTF_8)
        val body = ByteArrayOutputStream()
        body.write((topicBytes.size ushr 8) and 0xFF)
        body.write(topicBytes.size and 0xFF)
        body.write(topicBytes)
        if (qos > 0 && packetId != null) {
            body.write((packetId ushr 8) and 0xFF)
            body.write(packetId and 0xFF)
        }
        body.write(payloadBytes)
        val bodyBytes = body.toByteArray()
        val remLen = MqttCodec.encodeRemainingLength(bodyBytes.size)
        val header = 0x30 or ((qos and 0x03) shl 1)
        val out = ByteArrayOutputStream()
        out.write(header)
        out.write(remLen)
        out.write(bodyBytes)
        return out.toByteArray()
    }

    @Test
    fun codecHandlesRemainingLengthBoundariesAndConnectFlags() {
        for (value in listOf(0, 127, 128, 16_383, 16_384, 2_097_151)) {
            val encoded = MqttCodec.encodeRemainingLength(value)
            val decoded = MqttCodec.decodeRemainingLength(ByteArrayInputStream(encoded))
            assertEquals(value, decoded)
        }

        val noAuth = MqttCodec.encodeConnect("cid", 20)
        val noAuthPkt = MqttCodec.readPacket(ByteArrayInputStream(noAuth))!!
        assertEquals(MqttCodec.TYPE_CONNECT, noAuthPkt.type)
        assertEquals(0x02, noAuthPkt.body[7].toInt() and 0xFF)

        val userOnly = MqttCodec.encodeConnect("cid", 20, username = "u", password = "")
        val userOnlyPkt = MqttCodec.readPacket(ByteArrayInputStream(userOnly))!!
        assertEquals(0x82, userOnlyPkt.body[7].toInt() and 0xFF)

        val userPass = MqttCodec.encodeConnect("cid", 20, username = "u", password = "p")
        val userPassPkt = MqttCodec.readPacket(ByteArrayInputStream(userPass))!!
        assertEquals(0xC2, userPassPkt.body[7].toInt() and 0xFF)

        val pubBytes = buildPublishFrame("app", "{\"device_id\":\"d1\"}", qos = 1, packetId = 42)
        val pubPkt = MqttCodec.readPacket(ByteArrayInputStream(pubBytes))!!
        val decoded = MqttCodec.decodePublish(pubPkt)!!
        assertEquals("app", decoded.topic)
        assertEquals(1, decoded.qos)
        assertEquals(42, decoded.packetId)
        assertEquals("{\"device_id\":\"d1\"}", String(decoded.payload, StandardCharsets.UTF_8))

        val pubAck = MqttCodec.encodePubAck(42)
        assertArrayEquals(byteArrayOf(0x40, 0x02, 0x00, 0x2A), pubAck)
    }

    @Test
    fun loopbackConnectsSubscribesReceivesQos0AndQos1WithPubAck() {
        val server = ServerSocket(0)
        val receivedTopics = CopyOnWriteArrayList<String>()
        val pubAckIds = CopyOnWriteArrayList<Int>()
        val clientSocketRef = AtomicReferenceSocket()

        val brokerThread = Thread {
            val socket = server.accept()
            clientSocketRef.set(socket)
            val input = socket.getInputStream()
            val out = socket.getOutputStream()
            while (!socket.isClosed) {
                val pkt = MqttCodec.readPacket(input) ?: break
                when (pkt.type) {
                    MqttCodec.TYPE_CONNECT -> out.write(byteArrayOf(0x20, 0x02, 0x00, 0x00))
                    MqttCodec.TYPE_SUBSCRIBE -> {
                        val topicLen = ((pkt.body[2].toInt() and 0xFF) shl 8) or (pkt.body[3].toInt() and 0xFF)
                        receivedTopics.add(String(pkt.body, 4, topicLen, StandardCharsets.UTF_8))
                        out.write(byteArrayOf(0x90.toByte(), 0x03, pkt.body[0], pkt.body[1], 0x00))
                        out.write(buildPublishFrame("app", "{\"device_id\":\"a\",\"n\":1}", qos = 0))
                        out.write(buildPublishFrame("app", "{\"device_id\":\"a\",\"n\":2}", qos = 1, packetId = 7))
                        out.flush()
                    }
                    MqttCodec.TYPE_PUBACK -> {
                        val id = ((pkt.body[0].toInt() and 0xFF) shl 8) or (pkt.body[1].toInt() and 0xFF)
                        pubAckIds.add(id)
                    }
                }
            }
        }.apply { isDaemon = true; start() }

        val messages = CopyOnWriteArrayList<String>()
        val states = CopyOnWriteArrayList<NativeMqttState>()
        val session = NativeMqttSession(
            config = NativeMqttConfig(
                host = "127.0.0.1",
                port = server.localPort,
                topic = "app",
                clientId = "test_client_1",
                keepAliveSeconds = 10,
                pingTimeoutSeconds = 5,
            ),
            listener = object : NativeMqttListener {
                override fun onStateChanged(
                    state: NativeMqttState,
                    reconnectAttempt: Int,
                    reconnectCount: Int,
                    error: String?,
                    lastDisconnectReason: String?,
                ) {
                    states.add(state)
                }

                override fun onMessage(payload: String, receivedAtWallMs: Long) {
                    messages.add(payload)
                }
            },
        )
        session.start()
        try {
            assertTrue(waitUntil { messages.size == 2 && pubAckIds.contains(7) })
            assertEquals(listOf("app"), receivedTopics)
            assertTrue(states.contains(NativeMqttState.CONNECTED))
            assertEquals(listOf(7), pubAckIds)
        } finally {
            session.stop()
            clientSocketRef.close()
            server.close()
            brokerThread.join(1_000)
        }
    }

    @Test
    fun brokerDropReconnectsRecordsReasonAndResumesMessages() {
        val server = ServerSocket(0)
        val connCount = AtomicInteger(0)
        val activeSockets = CopyOnWriteArrayList<Socket>()

        val brokerThread = Thread {
            while (!server.isClosed) {
                val socket = try {
                    server.accept()
                } catch (_: Exception) {
                    break
                }
                val idx = connCount.incrementAndGet()
                activeSockets.add(socket)
                Thread {
                    val input = socket.getInputStream()
                    val out = socket.getOutputStream()
                    try {
                        while (!socket.isClosed) {
                            val pkt = MqttCodec.readPacket(input) ?: break
                            when (pkt.type) {
                                MqttCodec.TYPE_CONNECT -> out.write(byteArrayOf(0x20, 0x02, 0x00, 0x00))
                                MqttCodec.TYPE_SUBSCRIBE -> {
                                    out.write(byteArrayOf(0x90.toByte(), 0x03, pkt.body[0], pkt.body[1], 0x00))
                                    out.write(buildPublishFrame("app", "{\"seq\":$idx}", qos = 0))
                                    out.flush()
                                    if (idx == 1) {
                                        Thread.sleep(60)
                                        socket.close()
                                        break
                                    }
                                }
                            }
                        }
                    } catch (_: Exception) {
                    }
                }.apply { isDaemon = true; start() }
            }
        }.apply { isDaemon = true; start() }

        val messages = CopyOnWriteArrayList<String>()
        val lastReason = CopyOnWriteArrayList<String>()
        val maxReconnectCount = AtomicInteger(0)
        val session = NativeMqttSession(
            config = NativeMqttConfig(
                host = "127.0.0.1",
                port = server.localPort,
                topic = "app",
                clientId = "test_reconnect",
                keepAliveSeconds = 10,
                pingTimeoutSeconds = 5,
            ),
            reconnectDelayMs = { 50L },
            listener = object : NativeMqttListener {
                override fun onStateChanged(
                    state: NativeMqttState,
                    reconnectAttempt: Int,
                    reconnectCount: Int,
                    error: String?,
                    lastDisconnectReason: String?,
                ) {
                    if (reconnectCount > maxReconnectCount.get()) {
                        maxReconnectCount.set(reconnectCount)
                    }
                    if (lastDisconnectReason != null) {
                        lastReason.add(lastDisconnectReason)
                    }
                }

                override fun onMessage(payload: String, receivedAtWallMs: Long) {
                    messages.add(payload)
                }
            },
        )
        session.start()
        try {
            assertTrue(waitUntil(6_000L) { connCount.get() >= 2 && messages.contains("{\"seq\":2}") })
            assertTrue(maxReconnectCount.get() >= 1)
            assertTrue(lastReason.isNotEmpty())
        } finally {
            session.stop()
            activeSockets.forEach { runCatching { it.close() } }
            server.close()
            brokerThread.join(1_000)
        }
    }

    @Test
    fun missingPingRespTriggersElapsedClockTimeoutAndReconnect() {
        val server = ServerSocket(0)
        val connCount = AtomicInteger(0)
        val pingSeen = CountDownLatch(1)
        val fakeElapsed = AtomicLong(1_000L)

        val brokerThread = Thread {
            while (!server.isClosed) {
                val socket = try {
                    server.accept()
                } catch (_: Exception) {
                    break
                }
                val idx = connCount.incrementAndGet()
                Thread {
                    val input = socket.getInputStream()
                    val out = socket.getOutputStream()
                    try {
                        while (!socket.isClosed) {
                            val pkt = MqttCodec.readPacket(input) ?: break
                            when (pkt.type) {
                                MqttCodec.TYPE_CONNECT -> out.write(byteArrayOf(0x20, 0x02, 0x00, 0x00))
                                MqttCodec.TYPE_SUBSCRIBE -> {
                                    out.write(byteArrayOf(0x90.toByte(), 0x03, pkt.body[0], pkt.body[1], 0x00))
                                    out.flush()
                                }
                                MqttCodec.TYPE_PINGREQ -> {
                                    if (idx == 1) {
                                        pingSeen.countDown()
                                        // Intentionally omit PINGRESP to force ping timeout.
                                    } else {
                                        out.write(byteArrayOf(0xD0.toByte(), 0x00))
                                        out.flush()
                                    }
                                }
                            }
                        }
                    } catch (_: Exception) {
                    }
                }.apply { isDaemon = true; start() }
            }
        }.apply { isDaemon = true; start() }

        val connectedLatch = CountDownLatch(1)
        val reasons = CopyOnWriteArrayList<String>()
        val session = NativeMqttSession(
            config = NativeMqttConfig(
                host = "127.0.0.1",
                port = server.localPort,
                topic = "app",
                clientId = "test_ping_timeout",
                keepAliveSeconds = 1,
                pingTimeoutSeconds = 1,
            ),
            elapsedMs = { fakeElapsed.get() },
            reconnectDelayMs = { 0L },
            listener = object : NativeMqttListener {
                override fun onStateChanged(
                    state: NativeMqttState,
                    reconnectAttempt: Int,
                    reconnectCount: Int,
                    error: String?,
                    lastDisconnectReason: String?,
                ) {
                    if (state == NativeMqttState.CONNECTED) connectedLatch.countDown()
                    if (lastDisconnectReason != null) reasons.add(lastDisconnectReason)
                }

                override fun onMessage(payload: String, receivedAtWallMs: Long) {}
            },
        )
        session.start()
        try {
            assertTrue(connectedLatch.await(4, TimeUnit.SECONDS))
            // Advance monotonic elapsed clock past keepAlive to trigger PINGREQ.
            fakeElapsed.addAndGet(1_500L)
            session.triggerWatchdog()
            assertTrue(pingSeen.await(4, TimeUnit.SECONDS))
            // Advance past pingTimeout to trigger disconnect + reconnect.
            fakeElapsed.addAndGet(1_500L)
            session.triggerWatchdog()
            assertTrue(waitUntil(6_000L) { connCount.get() >= 2 })
            assertTrue(reasons.any { it.contains("心跳超时") })
        } finally {
            session.stop()
            server.close()
            brokerThread.join(1_000)
        }
    }

    @Test
    fun fatalSubAckAndConnAckFailWithoutReconnectLoop() {
        val server = ServerSocket(0)
        val connCount = AtomicInteger(0)

        val brokerThread = Thread {
            while (!server.isClosed) {
                val socket = try {
                    server.accept()
                } catch (_: Exception) {
                    break
                }
                val idx = connCount.incrementAndGet()
                val input = socket.getInputStream()
                val out = socket.getOutputStream()
                try {
                    while (!socket.isClosed) {
                        val pkt = MqttCodec.readPacket(input) ?: break
                        if (pkt.type == MqttCodec.TYPE_CONNECT) {
                            // First connection rejects credentials (code 4); second rejects SUBACK (0x80).
                            out.write(byteArrayOf(0x20, 0x02, 0x00, if (idx == 1) 0x04 else 0x00))
                            out.flush()
                        } else if (pkt.type == MqttCodec.TYPE_SUBSCRIBE) {
                            out.write(byteArrayOf(0x90.toByte(), 0x03, pkt.body[0], pkt.body[1], 0x80.toByte()))
                            out.flush()
                        }
                    }
                } catch (_: Exception) {
                } finally {
                    runCatching { socket.close() }
                }
            }
        }.apply { isDaemon = true; start() }

        try {
            val s1Errors = CopyOnWriteArrayList<String>()
            val s1States = CopyOnWriteArrayList<NativeMqttState>()
            val s1 = NativeMqttSession(
                config = NativeMqttConfig("127.0.0.1", server.localPort, "app", clientId = "fatal1"),
                listener = object : NativeMqttListener {
                    override fun onStateChanged(
                        state: NativeMqttState,
                        reconnectAttempt: Int,
                        reconnectCount: Int,
                        error: String?,
                        lastDisconnectReason: String?,
                    ) {
                        s1States.add(state)
                        if (error != null) s1Errors.add(error)
                    }

                    override fun onMessage(payload: String, receivedAtWallMs: Long) {}
                },
            )
            s1.start()
            assertTrue(waitUntil { s1States.contains(NativeMqttState.FAILED) })
            assertEquals(1, connCount.get())
            assertTrue(s1Errors.any { it.contains("用户名或密码错误") })
            s1.stop()

            val s2Errors = CopyOnWriteArrayList<String>()
            val s2States = CopyOnWriteArrayList<NativeMqttState>()
            val s2 = NativeMqttSession(
                config = NativeMqttConfig("127.0.0.1", server.localPort, "app", clientId = "fatal2"),
                listener = object : NativeMqttListener {
                    override fun onStateChanged(
                        state: NativeMqttState,
                        reconnectAttempt: Int,
                        reconnectCount: Int,
                        error: String?,
                        lastDisconnectReason: String?,
                    ) {
                        s2States.add(state)
                        if (error != null) s2Errors.add(error)
                    }

                    override fun onMessage(payload: String, receivedAtWallMs: Long) {}
                },
            )
            s2.start()
            assertTrue(waitUntil { s2States.contains(NativeMqttState.FAILED) })
            assertEquals(2, connCount.get())
            assertNotNull(s2Errors.firstOrNull { it.contains("拒绝订阅") })
            s2.stop()
        } finally {
            server.close()
            brokerThread.join(1_000)
        }
    }

    private class AtomicReferenceSocket {
        @Volatile private var socket: Socket? = null
        fun set(value: Socket) { socket = value }
        fun close() { runCatching { socket?.close() } }
    }
}
