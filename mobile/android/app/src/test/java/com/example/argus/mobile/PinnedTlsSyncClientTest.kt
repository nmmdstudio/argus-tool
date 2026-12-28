package com.example.argus.mobile

import com.example.argus.mobile.data.ConnectionState
import com.example.argus.mobile.data.CpuMetrics
import com.example.argus.mobile.data.Fingerprint
import com.example.argus.mobile.data.MemoryMetrics
import com.example.argus.mobile.data.MemoryPressure
import com.example.argus.mobile.data.NetworkThroughput
import com.example.argus.mobile.data.PairedHost
import com.example.argus.mobile.data.PinnedLeafTrustManager
import com.example.argus.mobile.data.PinnedTlsSyncClient
import com.example.argus.mobile.data.PortEntry
import com.example.argus.mobile.data.PortTransport
import com.example.argus.mobile.data.SyncErrorCodes
import com.example.argus.mobile.data.SyncEvent
import com.example.argus.mobile.data.SyncFrame
import com.example.argus.mobile.data.SyncPermission
import com.example.argus.mobile.data.SystemSnapshot
import java.security.cert.CertificateException
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.flow.buffer
import kotlinx.coroutines.flow.produceIn
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * Exercises the real client against a local TLS WebSocket server that, like an Argus host,
 * presents a self-signed RSA-2048 certificate.
 */
class PinnedTlsSyncClientTest {

    private val hostCertificate = HeldCertificate.Builder().commonName("Argus Host").rsa2048().build()
    private val otherCertificate = HeldCertificate.Builder().commonName("Someone Else").rsa2048().build()
    private val hostFingerprint = Fingerprint.sha256Hex(hostCertificate.certificate.encoded)

    private val server = MockWebServer()
    private val scope = CoroutineScope(Dispatchers.Default)
    private val clients = mutableListOf<PinnedTlsSyncClient>()

    private val snapshot = SystemSnapshot(
        timestamp = "2026-12-28T10:15:30Z",
        cpu = CpuMetrics(42.0),
        memory = MemoryMetrics(totalBytes = 32, usedBytes = 20, pressure = MemoryPressure.NOMINAL),
        network = NetworkThroughput(bytesPerSecondIn = 1_000, bytesPerSecondOut = 2_000),
    )
    private val ports = listOf(PortEntry(3000, PortTransport.TCP, 4242, "node", "argus-tool"))

    @Before
    fun setUp() {
        val certificates = HandshakeCertificates.Builder().heldCertificate(hostCertificate).build()
        server.useHttps(certificates.sslSocketFactory())
        server.start()
    }

    @After
    fun tearDown() {
        clients.forEach { it.shutdown() }
        scope.cancel()
        server.close()
    }

    private fun client(
        fingerprint: String = hostFingerprint,
        hosts: List<String> = listOf(server.hostName),
        token: String = TOKEN,
        idleTimeoutMillis: Long = PinnedTlsSyncClient.DEFAULT_IDLE_TIMEOUT_MILLIS,
    ): Pair<PinnedTlsSyncClient, ReceiveChannel<SyncEvent>> {
        val host = PairedHost(name = "Test Mac", hosts = hosts, port = server.port, fingerprint = fingerprint)
        val client = PinnedTlsSyncClient(
            host,
            token,
            clientVersion = "0.1.0-test",
            clientName = "Unit Test",
            idleTimeoutMillis = idleTimeoutMillis,
        )
        clients += client
        return client to client.events.buffer(Channel.UNLIMITED).produceIn(scope)
    }

    private suspend inline fun <reified T : SyncEvent> ReceiveChannel<SyncEvent>.next(): T = withTimeout(TIMEOUT_MS) {
        var event = receive()
        while (event !is T) event = receive()
        event
    }

    /** A host that greets, streams one snapshot and one port list, and answers stop requests. */
    private class FakeHost(
        private val greeting: List<String>,
    ) : WebSocketListener() {
        val received = LinkedBlockingQueue<String>()
        @Volatile var socket: WebSocket? = null

        override fun onOpen(webSocket: WebSocket, response: Response) {
            socket = webSocket
            greeting.forEach { webSocket.send(it) }
        }

        override fun onMessage(webSocket: WebSocket, text: String) {
            received += text
            val frame = SyncFrame.decode(text)
            if (frame is SyncFrame.StopRequest) {
                webSocket.send(SyncFrame.StopResult(ok = true, pid = frame.pid).encode())
            }
        }

        override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
            webSocket.close(code, null) // Complete the close handshake, as the real host does.
        }
    }

    private fun hostGreeting() = listOf(
        SyncFrame.Hello("macos", "0.1.0", hostName = "Studio Mac", permission = SyncPermission.RW).encode(),
        SyncFrame.Snapshot(snapshot).encode(),
        SyncFrame.PortsList(ports).encode(),
    )

    @Test
    fun connectsWithPinnedCertificateSendsBearerTokenAndStreamsFrames() = runBlocking {
        val fakeHost = FakeHost(hostGreeting())
        server.enqueue(MockResponse.Builder().webSocketUpgrade(fakeHost).build())
        val (client, events) = client()

        assertTrue(client.connect())

        val request = server.takeRequest(TIMEOUT_MS, TimeUnit.MILLISECONDS)
        assertNotNull(request)
        assertEquals("Bearer $TOKEN", request!!.headers["Authorization"])
        assertEquals("/argus/v1", request.url.encodedPath)
        assertTrue(request.url.isHttps)

        assertEquals(
            ConnectionState.Connecting(server.hostName, attempt = 1, total = 1),
            events.next<SyncEvent.StateChanged>().state,
        )
        assertEquals(ConnectionState.Connected(server.hostName), events.next<SyncEvent.StateChanged>().state)
        assertEquals(SyncEvent.Hello("macos", "0.1.0", "Studio Mac", SyncPermission.RW), events.next<SyncEvent.Hello>())
        assertEquals(snapshot, events.next<SyncEvent.Snapshot>().snapshot)
        assertEquals(ports, events.next<SyncEvent.Ports>().ports)
        assertEquals(ConnectionState.Connected(server.hostName), client.state.value)

        // The viewer introduces itself first, as read-only.
        val hello = SyncFrame.decode(fakeHost.received.poll(TIMEOUT_MS, TimeUnit.MILLISECONDS)!!)
        assertEquals(SyncFrame.Hello("android", "0.1.0-test", "Unit Test", SyncPermission.RO), hello)

        assertTrue(client.sendStopRequest(pid = 4242, port = 3000))
        val stop = SyncFrame.decode(fakeHost.received.poll(TIMEOUT_MS, TimeUnit.MILLISECONDS)!!)
        assertEquals(SyncFrame.StopRequest(pid = 4242, port = 3000), stop)
        assertEquals(SyncEvent.StopResult(ok = true, pid = 4242, reason = null), events.next<SyncEvent.StopResult>())

        client.disconnect()
        assertEquals(ConnectionState.Disconnected(reason = null), client.state.value)
        assertFalse(client.sendStopRequest(pid = 1, port = 1))
    }

    @Test
    fun refusesAHostWithADifferentCertificateWithoutSendingTheToken() = runBlocking {
        server.enqueue(MockResponse.Builder().webSocketUpgrade(FakeHost(hostGreeting())).build())
        val wrongFingerprint = Fingerprint.sha256Hex(otherCertificate.certificate.encoded)
        val (client, events) = client(fingerprint = wrongFingerprint)

        assertFalse(client.connect())

        val error = events.next<SyncEvent.Error>()
        assertEquals(error.message, SyncErrorCodes.FINGERPRINT_MISMATCH, error.code)
        assertTrue(client.state.value is ConnectionState.Disconnected)
        // The TLS handshake failed, so no HTTP request (and no Authorization header) was ever sent.
        assertEquals(0, server.requestCount)
    }

    @Test
    fun fallsThroughToTheNextAddressWhenTheFirstIsUnreachable() = runBlocking {
        server.enqueue(MockResponse.Builder().webSocketUpgrade(FakeHost(hostGreeting())).build())
        val unreachable = "argus-host-that-does-not-exist.invalid"
        val (client, events) = client(hosts = listOf(unreachable, server.hostName))

        assertTrue(client.connect())

        assertEquals(ConnectionState.Connecting(unreachable, 1, 2), events.next<SyncEvent.StateChanged>().state)
        assertEquals(ConnectionState.Connecting(server.hostName, 2, 2), events.next<SyncEvent.StateChanged>().state)
        assertEquals(ConnectionState.Connected(server.hostName), events.next<SyncEvent.StateChanged>().state)
        assertEquals(1, server.requestCount)
    }

    @Test
    fun stopsAfterTheHostRejectsTheToken() = runBlocking {
        server.enqueue(MockResponse.Builder().code(401).build())
        server.enqueue(MockResponse.Builder().webSocketUpgrade(FakeHost(hostGreeting())).build())
        val (client, events) = client(hosts = listOf(server.hostName, server.hostName), token = "stale-token")

        assertFalse(client.connect())

        assertEquals(SyncErrorCodes.UNAUTHORIZED, events.next<SyncEvent.Error>().code)
        assertEquals("The second address must not be tried with a rejected token", 1, server.requestCount)
    }

    @Test
    fun reportsUnreachableWhenNoAddressAnswers() = runBlocking {
        val (client, events) = client(hosts = listOf("argus-host-that-does-not-exist.invalid"))
        assertFalse(client.connect())
        val error = events.next<SyncEvent.Error>()
        assertEquals(SyncErrorCodes.UNREACHABLE, error.code)
        assertEquals(ConnectionState.Disconnected(error.message), client.state.value)
    }

    @Test
    fun skipsUnknownFrameTypesAndReportsALostConnection() = runBlocking {
        val fakeHost = FakeHost(
            listOf("""{"v":1,"type":"alert","ts":1,"severity":"high"}""", SyncFrame.Snapshot(snapshot).encode()),
        )
        server.enqueue(MockResponse.Builder().webSocketUpgrade(fakeHost).build())
        val (client, events) = client()
        assertTrue(client.connect())

        // The unknown "alert" frame is skipped: the next data event is the snapshot, not an error.
        var event = events.next<SyncEvent>()
        while (event is SyncEvent.StateChanged) event = events.next<SyncEvent>()
        assertEquals(SyncEvent.Snapshot(snapshot), event)

        fakeHost.received.poll(TIMEOUT_MS, TimeUnit.MILLISECONDS) // the viewer hello; the socket is open
        fakeHost.socket!!.close(1001, "host going away")
        assertEquals(SyncErrorCodes.CONNECTION_LOST, events.next<SyncEvent.Error>().code)
        assertTrue(events.next<SyncEvent.StateChanged>().state is ConnectionState.Disconnected)
        assertFalse(client.sendStopRequest(pid = 1, port = 1))
    }

    @Test
    fun dropsALinkThatGoesSilent() = runBlocking {
        // The host greets, sends one snapshot, then says nothing more (asleep, or the network changed).
        val fakeHost = FakeHost(hostGreeting())
        server.enqueue(MockResponse.Builder().webSocketUpgrade(fakeHost).build())
        val (client, events) = client(idleTimeoutMillis = 600)

        assertTrue(client.connect())
        assertEquals(snapshot, events.next<SyncEvent.Snapshot>().snapshot)

        val error = events.next<SyncEvent.Error>()
        assertEquals(SyncErrorCodes.CONNECTION_LOST, error.code)
        assertEquals(ConnectionState.Disconnected(error.message), events.next<SyncEvent.StateChanged>().state)
        assertFalse(client.sendStopRequest(pid = 1, port = 1))
    }

    @Test
    fun neverSendsWebSocketPings() {
        // The macOS host stops reading client frames after a ping, which would silently break
        // stop requests. Liveness comes from the idle watchdog instead.
        val (client, _) = client()
        val field = PinnedTlsSyncClient::class.java.getDeclaredField("httpClient").apply { isAccessible = true }
        assertEquals(0, (field.get(client) as okhttp3.OkHttpClient).pingIntervalMillis)
    }

    @Test
    fun trustManagerAcceptsOnlyThePinnedLeaf() {
        val trustManager = PinnedLeafTrustManager(hostFingerprint.uppercase().chunked(2).joinToString(":"))
        assertTrue(trustManager.matches(hostCertificate.certificate))
        assertFalse(trustManager.matches(otherCertificate.certificate))
        trustManager.checkServerTrusted(arrayOf(hostCertificate.certificate), "RSA")
        assertThrows(CertificateException::class.java) {
            trustManager.checkServerTrusted(arrayOf(otherCertificate.certificate), "RSA")
        }
        assertThrows(CertificateException::class.java) { trustManager.checkServerTrusted(emptyArray(), "RSA") }
        assertThrows(CertificateException::class.java) {
            trustManager.checkClientTrusted(arrayOf(hostCertificate.certificate), "RSA")
        }
        // A malformed pin can never match anything.
        assertFalse(PinnedLeafTrustManager("").matches(hostCertificate.certificate))
        assertFalse(PinnedLeafTrustManager(hostFingerprint.take(16)).matches(hostCertificate.certificate))
    }

    private companion object {
        const val TOKEN = "c2VjcmV0LXRva2Vu"
        const val TIMEOUT_MS = 10_000L
    }
}
