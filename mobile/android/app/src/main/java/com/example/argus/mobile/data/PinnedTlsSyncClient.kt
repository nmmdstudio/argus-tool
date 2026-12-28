package com.example.argus.mobile.data

import android.annotation.SuppressLint
import java.net.Proxy
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import javax.net.ssl.HostnameVerifier
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLPeerUnverifiedException
import javax.net.ssl.X509TrustManager
import kotlin.coroutines.resume
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.HttpUrl
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString

/** Where the link to a host currently stands. */
sealed interface ConnectionState {
    data object Idle : ConnectionState

    /** Trying [host], candidate [attempt] of [total] (1-based). */
    data class Connecting(val host: String, val attempt: Int, val total: Int) : ConnectionState

    /** TLS pin verified, token accepted, WebSocket open on [host]. */
    data class Connected(val host: String) : ConnectionState

    /** Not connected. [reason] is null after a deliberate [PinnedTlsSyncClient.disconnect]. */
    data class Disconnected(val reason: String?) : ConnectionState
}

/** Everything a viewer can observe on a sync connection. */
sealed interface SyncEvent {
    data class StateChanged(val state: ConnectionState) : SyncEvent

    data class Hello(
        val platform: String,
        val argusVersion: String,
        val hostName: String?,
        val permission: SyncPermission,
    ) : SyncEvent

    data class Snapshot(val snapshot: SystemSnapshot) : SyncEvent

    data class Ports(val ports: List<PortEntry>) : SyncEvent

    data class StopResult(val ok: Boolean, val pid: Int, val reason: String?) : SyncEvent

    data class Error(val code: String, val message: String) : SyncEvent
}

/** Error codes produced locally by [PinnedTlsSyncClient] (hosts may send their own in `error` frames). */
object SyncErrorCodes {
    const val FINGERPRINT_MISMATCH = "fingerprint_mismatch"
    const val UNAUTHORIZED = "unauthorized"
    const val UNREACHABLE = "unreachable"
    const val CONNECTION_LOST = "connection_lost"
    const val BAD_FRAME = "bad_frame"
    const val NO_HOSTS = "no_hosts"
}

/** Thrown by the trust manager when the presented leaf certificate is not the pinned one. */
class FingerprintMismatchException :
    CertificateException("The host certificate does not match the fingerprint pinned at pairing")

/**
 * Accepts exactly one server certificate: the one whose SHA-256 (lowercase hex of the DER leaf)
 * equals the fingerprint captured at pairing. Argus hosts use a self-signed certificate, so the
 * system trust store and the certificate's names are irrelevant; identity is the pinned key.
 */
@SuppressLint("CustomX509TrustManager") // Deliberate: stricter than the system store (one pinned leaf).
class PinnedLeafTrustManager(pinnedFingerprint: String) : X509TrustManager {
    private val pinned: String = Fingerprint.normalize(pinnedFingerprint)

    fun matches(certificate: X509Certificate): Boolean =
        Fingerprint.isValid(pinned) && constantTimeEqual(Fingerprint.sha256Hex(certificate.encoded), pinned)

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
        val leaf = chain?.firstOrNull() ?: throw CertificateException("The host presented no certificate")
        if (!matches(leaf)) throw FingerprintMismatchException()
    }

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {
        throw CertificateException("Client certificates are not used by Argus")
    }

    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}

/**
 * `sync-v1` viewer client: a WebSocket to `wss://<host>:<port>/argus/v1`, authenticated by the
 * pinned certificate fingerprint (host to viewer) and a bearer token (viewer to host).
 *
 * The bearer token is only ever written to a connection whose certificate passed the pin, because
 * the TLS handshake fails before any HTTP request is sent to a host presenting another certificate.
 *
 * This class has no Android framework dependencies so it can be exercised in JVM unit tests.
 */
class PinnedTlsSyncClient(
    private val host: PairedHost,
    private val token: String,
    private val clientVersion: String,
    private val clientName: String? = null,
    connectTimeoutMillis: Long = DEFAULT_CONNECT_TIMEOUT_MILLIS,
    /** A connected link with no frame for this long is treated as lost. 0 disables the check. */
    private val idleTimeoutMillis: Long = DEFAULT_IDLE_TIMEOUT_MILLIS,
) {
    private val trustManager = PinnedLeafTrustManager(host.fingerprint)

    // Certificate names cannot be checked (hosts are reached by IP with a self-signed certificate),
    // so the "hostname" check re-verifies the pinned leaf on the negotiated session instead. This
    // also covers resumed TLS sessions, where the trust manager is not consulted again.
    private val pinVerifier = HostnameVerifier { _, session ->
        try {
            val leaf = session.peerCertificates.firstOrNull() as? X509Certificate
            leaf != null && trustManager.matches(leaf)
        } catch (_: SSLPeerUnverifiedException) {
            false
        }
    }

    private val handshakeTimeoutMillis = connectTimeoutMillis + HANDSHAKE_GRACE_MILLIS

    private val httpClient: OkHttpClient = run {
        val sslContext = SSLContext.getInstance("TLS")
        sslContext.init(null, arrayOf(trustManager), null)
        OkHttpClient.Builder()
            .sslSocketFactory(sslContext.socketFactory, trustManager)
            .hostnameVerifier(pinVerifier)
            .protocols(listOf(Protocol.HTTP_1_1))
            // Hosts are on the LAN or tailnet: never route through (or reveal the token to) a proxy.
            .proxy(Proxy.NO_PROXY)
            .connectTimeout(connectTimeoutMillis, TimeUnit.MILLISECONDS)
            .readTimeout(HANDSHAKE_GRACE_MILLIS, TimeUnit.MILLISECONDS) // handshake only; 0 after upgrade
            .writeTimeout(WRITE_TIMEOUT_MILLIS, TimeUnit.MILLISECONDS)
            // No WebSocket pings on purpose. Hosts stream a snapshot every second, so silence is
            // detected by the idle watchdog below; and the macOS host (as of Argus 0.1.0) stops
            // reading client frames, stop requests included, after it receives a ping.
            .retryOnConnectionFailure(false)
            .build()
    }

    private val eventChannel = Channel<SyncEvent>(EVENT_BUFFER, BufferOverflow.DROP_OLDEST)
    private val _state = MutableStateFlow<ConnectionState>(ConnectionState.Idle)

    /** Events in arrival order. Intended for a single collector. */
    val events: Flow<SyncEvent> = eventChannel.receiveAsFlow()

    /** Latest connection state (also delivered through [events] as [SyncEvent.StateChanged]). */
    val state: StateFlow<ConnectionState> = _state.asStateFlow()

    /** Why the most recent [connect] failed; null after a successful connect. */
    @Volatile
    var lastConnectFailure: SyncEvent.Error? = null
        private set

    private val lock = Any()
    private var activeSocket: WebSocket? = null
    private var activeAddress: String? = null

    @Volatile
    private var lastFrameNanos: Long = System.nanoTime()

    private val watchdog: ScheduledExecutorService? = if (idleTimeoutMillis > 0) {
        Executors.newSingleThreadScheduledExecutor { runnable ->
            Thread(runnable, "argus-sync-watchdog").apply { isDaemon = true }
        }.also { executor ->
            val period = (idleTimeoutMillis / WATCHDOG_CHECKS_PER_TIMEOUT).coerceAtLeast(MIN_WATCHDOG_PERIOD_MILLIS)
            executor.scheduleWithFixedDelay(::checkIdle, period, period, TimeUnit.MILLISECONDS)
        }
    } else {
        null
    }

    /**
     * Tries each address in `hosts` in order and stops at the first that opens. Returns true when
     * connected. On failure the most meaningful error is emitted, followed by `Disconnected`.
     */
    suspend fun connect(): Boolean {
        closeActive(code = CLOSE_NORMAL)
        lastConnectFailure = null
        val candidates = host.hosts.map { it.trim() }.filter { it.isNotEmpty() }
        if (candidates.isEmpty()) {
            return fail(SyncEvent.Error(SyncErrorCodes.NO_HOSTS, "This pairing has no host address."))
        }

        var worst: AttemptResult.Failed? = null
        for ((index, address) in candidates.withIndex()) {
            setState(ConnectionState.Connecting(address, index + 1, candidates.size))
            when (val result = attempt(address)) {
                is AttemptResult.Opened -> return true
                is AttemptResult.Failed -> {
                    if (worst == null || result.severity > worst.severity) worst = result
                    // The right host (pin verified) refused the token; other addresses reach the
                    // same host with the same token, so stop instead of hammering it.
                    if (result.error.code == SyncErrorCodes.UNAUTHORIZED) break
                }
            }
        }
        return fail(worst?.error ?: SyncEvent.Error(SyncErrorCodes.UNREACHABLE, "The host could not be reached."))
    }

    /** Asks the host to stop the process listening on [port]. Returns false when not connected. */
    fun sendStopRequest(pid: Int, port: Int): Boolean {
        val socket = synchronized(lock) { activeSocket } ?: return false
        return socket.send(SyncFrame.StopRequest(pid = pid, port = port).encode())
    }

    /** Closes the connection, if any. Safe to call repeatedly; [connect] may be called again. */
    fun disconnect() {
        closeActive(code = CLOSE_NORMAL)
        setState(ConnectionState.Disconnected(reason = null))
    }

    /** Releases threads and sockets. The client must not be used afterwards. */
    fun shutdown() {
        watchdog?.shutdownNow()
        closeActive(code = CLOSE_NORMAL)
        httpClient.dispatcher.executorService.shutdown()
        httpClient.connectionPool.evictAll()
        eventChannel.close()
    }

    // --- Connection attempts -------------------------------------------------------------

    private sealed interface AttemptResult {
        data object Opened : AttemptResult

        data class Failed(val error: SyncEvent.Error, val severity: Int) : AttemptResult
    }

    private suspend fun attempt(address: String): AttemptResult {
        val url = try {
            HttpUrl.Builder()
                .scheme("https") // OkHttp upgrades https to wss for WebSockets.
                .host(address)
                .port(host.port)
                .encodedPath(SyncConstants.WS_PATH)
                .build()
        } catch (_: IllegalArgumentException) {
            return unreachable("\"$address\" is not a valid host name or address.")
        }
        val request = Request.Builder()
            .url(url)
            .header("Authorization", "Bearer $token")
            .build()

        var socket: WebSocket? = null
        val result = withTimeoutOrNull(handshakeTimeoutMillis) {
            suspendCancellableCoroutine { continuation ->
                val listener = Listener(address) { outcome ->
                    if (continuation.isActive) continuation.resume(outcome)
                }
                val created = httpClient.newWebSocket(request, listener)
                socket = created
                continuation.invokeOnCancellation { created.cancel() }
            }
        }
        if (result == null) {
            socket?.cancel()
            return unreachable("Timed out connecting to $address:${host.port}.")
        }
        return result
    }

    private fun unreachable(message: String): AttemptResult.Failed =
        AttemptResult.Failed(SyncEvent.Error(SyncErrorCodes.UNREACHABLE, message), severity = SEVERITY_UNREACHABLE)

    private fun classifyHandshakeFailure(address: String, error: Throwable, response: Response?): AttemptResult.Failed {
        if (error.involves<FingerprintMismatchException>() || error.involves<SSLPeerUnverifiedException>()) {
            return AttemptResult.Failed(
                SyncEvent.Error(
                    SyncErrorCodes.FINGERPRINT_MISMATCH,
                    "$address presented a different certificate than the one pinned at pairing. " +
                        "Nothing was sent. Pair again if the host identity was reset.",
                ),
                severity = SEVERITY_FINGERPRINT,
            )
        }
        if (response != null && (response.code == HTTP_UNAUTHORIZED || response.code == HTTP_FORBIDDEN)) {
            return AttemptResult.Failed(
                SyncEvent.Error(
                    SyncErrorCodes.UNAUTHORIZED,
                    "The host rejected this pairing token. Pair again from the host.",
                ),
                severity = SEVERITY_UNAUTHORIZED,
            )
        }
        val detail = if (response != null) "HTTP ${response.code}" else error.message ?: error.javaClass.simpleName
        return unreachable("Could not reach $address:${host.port} ($detail).")
    }

    /** One listener per attempt. Callbacks for a socket that is no longer active are ignored. */
    private inner class Listener(
        private val address: String,
        private val onHandshake: (AttemptResult) -> Unit,
    ) : WebSocketListener() {
        @Volatile
        private var opened = false

        override fun onOpen(webSocket: WebSocket, response: Response) {
            opened = true
            lastFrameNanos = System.nanoTime()
            synchronized(lock) {
                activeSocket = webSocket
                activeAddress = address
            }
            // Viewers always introduce themselves as read-only; the host replies with what it grants.
            webSocket.send(
                SyncFrame.Hello(
                    platform = CLIENT_PLATFORM,
                    argusVersion = clientVersion,
                    hostName = clientName,
                    permission = SyncPermission.RO,
                ).encode(),
            )
            setState(ConnectionState.Connected(address))
            onHandshake(AttemptResult.Opened)
        }

        override fun onMessage(webSocket: WebSocket, text: String) {
            if (isActive(webSocket)) handleFrame(text)
        }

        override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
            if (isActive(webSocket)) handleFrame(bytes.utf8())
        }

        override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
            webSocket.close(code, null)
        }

        override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
            if (!clearIfActive(webSocket)) return
            val message = "The host closed the connection."
            emit(SyncEvent.Error(SyncErrorCodes.CONNECTION_LOST, message))
            setState(ConnectionState.Disconnected(message))
        }

        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
            if (!opened) {
                onHandshake(classifyHandshakeFailure(address, t, response))
                return
            }
            if (!clearIfActive(webSocket)) return
            val message = "Connection to $address was lost."
            emit(SyncEvent.Error(SyncErrorCodes.CONNECTION_LOST, message))
            setState(ConnectionState.Disconnected(message))
        }
    }

    private fun handleFrame(text: String) {
        lastFrameNanos = System.nanoTime()
        val frame = try {
            SyncFrame.decode(text)
        } catch (_: SyncProtocolException.UnknownFrameType) {
            return // A newer host may send frame types this viewer does not know; skip them.
        } catch (error: SyncProtocolException) {
            emit(SyncEvent.Error(SyncErrorCodes.BAD_FRAME, error.message ?: "Malformed frame"))
            return
        }
        when (frame) {
            is SyncFrame.Hello -> emit(
                SyncEvent.Hello(frame.platform, frame.argusVersion, frame.hostName, frame.permission),
            )
            is SyncFrame.Snapshot -> emit(SyncEvent.Snapshot(frame.snapshot))
            is SyncFrame.PortsList -> emit(SyncEvent.Ports(frame.ports))
            is SyncFrame.StopResult -> emit(SyncEvent.StopResult(frame.ok, frame.pid, frame.reason))
            is SyncFrame.Error -> emit(SyncEvent.Error(frame.code, frame.message))
            is SyncFrame.StopRequest -> Unit // Only hosts act on stop requests.
        }
    }

    // --- State ---------------------------------------------------------------------------

    private fun fail(error: SyncEvent.Error): Boolean {
        lastConnectFailure = error
        emit(error)
        setState(ConnectionState.Disconnected(error.message))
        return false
    }

    private fun emit(event: SyncEvent) {
        eventChannel.trySend(event)
    }

    private fun setState(state: ConnectionState) {
        _state.value = state
        emit(SyncEvent.StateChanged(state))
    }

    private fun isActive(webSocket: WebSocket): Boolean = synchronized(lock) { activeSocket === webSocket }

    private fun clearIfActive(webSocket: WebSocket): Boolean = synchronized(lock) {
        if (activeSocket === webSocket) {
            activeSocket = null
            true
        } else {
            false
        }
    }

    /**
     * Dead-link detection. A host that is still there sends a snapshot every second; if nothing
     * has arrived for [idleTimeoutMillis] the link is gone (host asleep, network changed) even
     * though TCP has not noticed yet, so drop it and let the caller reconnect.
     */
    private fun checkIdle() {
        val idleNanos = System.nanoTime() - lastFrameNanos
        if (idleNanos < TimeUnit.MILLISECONDS.toNanos(idleTimeoutMillis)) return
        val (socket, address) = synchronized(lock) {
            val current = activeSocket ?: return
            activeSocket = null
            current to activeAddress
        }
        socket.cancel()
        val message = "No data from ${address ?: "the host"} for ${idleTimeoutMillis / MILLIS_PER_SECOND} seconds."
        emit(SyncEvent.Error(SyncErrorCodes.CONNECTION_LOST, message))
        setState(ConnectionState.Disconnected(message))
    }

    private fun closeActive(code: Int) {
        val socket = synchronized(lock) { activeSocket.also { activeSocket = null } } ?: return
        if (!socket.close(code, null)) socket.cancel()
    }

    /**
     * True when [T] appears anywhere in this failure: the exception itself, its causes, or its
     * suppressed exceptions. OkHttp tries every resolved address of a host and reports the last
     * failure, attaching earlier ones (such as a pin mismatch on the first address) as suppressed.
     */
    private inline fun <reified T : Throwable> Throwable.involves(): Boolean {
        val pending = ArrayDeque<Throwable>().apply { add(this@involves) }
        var visited = 0
        while (pending.isNotEmpty() && visited < MAX_THROWABLES_INSPECTED) {
            val current = pending.removeFirst()
            visited++
            if (current is T) return true
            current.cause?.let(pending::add)
            pending.addAll(current.suppressed)
        }
        return false
    }

    companion object {
        const val CLIENT_PLATFORM = "android"

        /** Per-address TCP connect timeout, so an unreachable LAN address falls through quickly. */
        const val DEFAULT_CONNECT_TIMEOUT_MILLIS = 3_000L

        private const val HANDSHAKE_GRACE_MILLIS = 5_000L
        private const val WRITE_TIMEOUT_MILLIS = 10_000L

        /** Hosts send a snapshot every second; 15 quiet seconds means the link is dead. */
        const val DEFAULT_IDLE_TIMEOUT_MILLIS = 15_000L
        private const val WATCHDOG_CHECKS_PER_TIMEOUT = 3
        private const val MIN_WATCHDOG_PERIOD_MILLIS = 50L
        private const val MILLIS_PER_SECOND = 1_000L
        private const val EVENT_BUFFER = 256
        private const val CLOSE_NORMAL = 1000
        private const val HTTP_UNAUTHORIZED = 401
        private const val HTTP_FORBIDDEN = 403
        private const val MAX_THROWABLES_INSPECTED = 64

        private const val SEVERITY_UNREACHABLE = 0
        private const val SEVERITY_UNAUTHORIZED = 1
        private const val SEVERITY_FINGERPRINT = 2
    }
}
