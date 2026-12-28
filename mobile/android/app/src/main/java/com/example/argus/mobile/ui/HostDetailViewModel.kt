package com.example.argus.mobile.ui

import android.os.Build
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.createSavedStateHandle
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import androidx.navigation.toRoute
import com.example.argus.mobile.ArgusApplication
import com.example.argus.mobile.BuildConfig
import com.example.argus.mobile.data.ConnectionState
import com.example.argus.mobile.data.HostStore
import com.example.argus.mobile.data.PairedHost
import com.example.argus.mobile.data.PinnedTlsSyncClient
import com.example.argus.mobile.data.PortEntry
import com.example.argus.mobile.data.SyncErrorCodes
import com.example.argus.mobile.data.SyncEvent
import com.example.argus.mobile.data.SyncPermission
import com.example.argus.mobile.data.SystemSnapshot
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

data class HostDetailUiState(
    /** Null when the pairing no longer exists. */
    val host: PairedHost? = null,
    val connection: ConnectionState = ConnectionState.Idle,
    /** Address currently connected to or being tried; kept after a drop for context. */
    val activeAddress: String? = null,
    /** Permission the host granted in its hello; null until the host has said so. */
    val grantedPermission: SyncPermission? = null,
    val remotePlatform: String? = null,
    val remoteVersion: String? = null,
    val snapshot: SystemSnapshot? = null,
    /** Up to [HostDetailViewModel.HISTORY_CAPACITY] samples, oldest first, 0...100. */
    val cpuHistory: List<Float> = emptyList(),
    val memoryHistory: List<Float> = emptyList(),
    /** Null until the host has sent its first port list. */
    val ports: List<PortEntry>? = null,
    /** PIDs with a stop request in flight. */
    val stoppingPids: Set<Int> = emptySet(),
    val error: SyncEvent.Error? = null,
    /** True while the view model will try again by itself. */
    val retryingAutomatically: Boolean = false,
    /** The encrypted token is missing or can no longer be decrypted; the host must be paired again. */
    val tokenMissing: Boolean = false,
    /** The host sent data this version could not read (probably a newer Argus). */
    val unreadableFrames: Boolean = false,
) {
    /** True only while the link is up: the values on screen are current. */
    val isLive: Boolean get() = connection is ConnectionState.Connected

    val isConnecting: Boolean get() = connection is ConnectionState.Connecting

    /** What the host granted, or what was recorded at pairing until the host has spoken. */
    val effectivePermission: SyncPermission
        get() = grantedPermission ?: host?.permission ?: SyncPermission.RO

    /** Stop is offered only on a live link whose host allows remote stop. */
    val canStop: Boolean get() = isLive && effectivePermission == SyncPermission.RW
}

class HostDetailViewModel(
    private val hostStore: HostStore,
    private val hostId: String,
) : ViewModel() {

    private val _uiState = MutableStateFlow(HostDetailUiState(host = hostStore.host(hostId)))
    val uiState: StateFlow<HostDetailUiState> = _uiState.asStateFlow()

    private val messageChannel = Channel<String>(Channel.BUFFERED)

    /** One-shot results of user actions (for example, a stop request), shown as snackbars. */
    val messages: Flow<String> = messageChannel.receiveAsFlow()

    private var sessionJob: Job? = null
    private var pendingStop: Job? = null
    private var client: PinnedTlsSyncClient? = null
    private val stopTimeouts = HashMap<Int, Job>()

    /** Connects while the screen is visible. Called from `onStart`. */
    fun start() {
        pendingStop?.cancel()
        pendingStop = null
        if (sessionJob?.isActive == true) return
        launchSession()
    }

    /**
     * Called from `onStop`. Disconnects after a short grace period, so a rotation or a brief
     * trip to another app does not tear the link down and rebuild it.
     */
    fun stop() {
        pendingStop?.cancel()
        pendingStop = viewModelScope.launch {
            delay(STOP_GRACE_MILLIS)
            disconnectNow()
        }
    }

    private fun disconnectNow() {
        sessionJob?.cancel()
        sessionJob = null
        clearPendingStops()
        _uiState.update {
            it.copy(connection = ConnectionState.Disconnected(reason = null), retryingAutomatically = false)
        }
    }

    /** Manual retry from the error card. */
    fun retry() {
        sessionJob?.cancel()
        launchSession()
    }

    fun requestStop(entry: PortEntry) {
        val state = _uiState.value
        if (!state.canStop || entry.pid in state.stoppingPids) return
        val sent = client?.sendStopRequest(pid = entry.pid, port = entry.port) == true
        if (!sent) {
            messageChannel.trySend("Not connected. ${entry.processName} was not stopped.")
            return
        }
        _uiState.update { it.copy(stoppingPids = it.stoppingPids + entry.pid) }
        stopTimeouts[entry.pid] = viewModelScope.launch {
            delay(STOP_RESPONSE_TIMEOUT_MILLIS)
            _uiState.update { it.copy(stoppingPids = it.stoppingPids - entry.pid) }
            messageChannel.trySend("No answer from the host about ${TelemetryFormat.pid(entry.pid)}.")
        }
    }

    private fun launchSession() {
        val host = hostStore.host(hostId)
        if (host == null) {
            _uiState.update { it.copy(host = null, connection = ConnectionState.Disconnected(null)) }
            return
        }
        _uiState.update { it.copy(host = host, error = null, tokenMissing = false, retryingAutomatically = false) }

        sessionJob = viewModelScope.launch {
            val token = withContext(Dispatchers.IO) { hostStore.token(host.id) }
            if (token == null) {
                _uiState.update {
                    it.copy(tokenMissing = true, connection = ConnectionState.Disconnected("Pairing token unavailable"))
                }
                return@launch
            }

            val syncClient = withContext(Dispatchers.Default) {
                PinnedTlsSyncClient(
                    host = host,
                    token = token,
                    clientVersion = BuildConfig.VERSION_NAME,
                    clientName = Build.MODEL,
                )
            }
            client = syncClient
            try {
                coroutineScope {
                    val collector = launch { syncClient.events.collect(::handle) }
                    runConnectionLoop(syncClient)
                    collector.cancel()
                }
            } finally {
                if (client === syncClient) client = null
                withContext(NonCancellable + Dispatchers.IO) { syncClient.shutdown() }
            }
        }
    }

    /**
     * Connects, waits for the link to drop, and reconnects with a capped backoff for as long as
     * the screen is visible. Stops early for failures that retrying cannot fix.
     */
    private suspend fun runConnectionLoop(syncClient: PinnedTlsSyncClient) {
        var failures = 0
        while (true) {
            currentCoroutineContext().ensureActive()
            _uiState.update { it.copy(retryingAutomatically = false) }
            if (syncClient.connect()) {
                failures = 0
                syncClient.state.first { it is ConnectionState.Disconnected }
            } else {
                failures++
                if (syncClient.lastConnectFailure?.code in NON_RETRYABLE_ERRORS) return
            }
            _uiState.update { it.copy(retryingAutomatically = true) }
            delay(backoffMillis(failures))
        }
    }

    private fun handle(event: SyncEvent) {
        when (event) {
            is SyncEvent.StateChanged -> {
                val connection = event.state
                if (connection is ConnectionState.Disconnected) clearPendingStops()
                _uiState.update { state ->
                    when (connection) {
                        is ConnectionState.Connecting ->
                            state.copy(connection = connection, activeAddress = connection.host)
                        // A new link starts a new history: samples from before a gap are not
                        // contiguous in time with what follows, so the charts restart.
                        is ConnectionState.Connected -> state.copy(
                            connection = connection,
                            activeAddress = connection.host,
                            error = null,
                            retryingAutomatically = false,
                            cpuHistory = emptyList(),
                            memoryHistory = emptyList(),
                        )
                        is ConnectionState.Disconnected, ConnectionState.Idle -> state.copy(connection = connection)
                    }
                }
            }

            is SyncEvent.Hello -> _uiState.update {
                it.copy(
                    grantedPermission = event.permission,
                    remotePlatform = event.platform,
                    remoteVersion = event.argusVersion,
                )
            }

            is SyncEvent.Snapshot -> _uiState.update {
                val snapshot = event.snapshot
                it.copy(
                    snapshot = snapshot,
                    cpuHistory = it.cpuHistory.appended(TelemetryFormat.clampPercent(snapshot.cpu.usagePercent)),
                    memoryHistory = it.memoryHistory.appended(TelemetryFormat.memoryPercent(snapshot.memory)),
                )
            }

            is SyncEvent.Ports -> _uiState.update {
                it.copy(ports = event.ports.sortedWith(compareBy(PortEntry::port, PortEntry::pid)))
            }

            is SyncEvent.StopResult -> {
                stopTimeouts.remove(event.pid)?.cancel()
                _uiState.update { it.copy(stoppingPids = it.stoppingPids - event.pid) }
                val pid = TelemetryFormat.pid(event.pid)
                messageChannel.trySend(
                    if (event.ok) "Stopped $pid." else "Could not stop $pid: ${event.reason ?: "the host refused"}.",
                )
            }

            is SyncEvent.Error -> when (event.code) {
                SyncErrorCodes.BAD_FRAME -> _uiState.update { it.copy(unreadableFrames = true) }
                in CONNECTION_ERRORS -> _uiState.update { it.copy(error = event) }
                // Anything else is an `error` frame sent by the host about a request.
                else -> messageChannel.trySend(event.message)
            }
        }
    }

    private fun clearPendingStops() {
        stopTimeouts.values.forEach(Job::cancel)
        stopTimeouts.clear()
        _uiState.update { it.copy(stoppingPids = emptySet()) }
    }

    private fun List<Float>.appended(value: Double): List<Float> =
        (this + value.toFloat()).takeLast(HISTORY_CAPACITY)

    private fun backoffMillis(failures: Int): Long = when {
        failures <= 1 -> 2_000L
        failures == 2 -> 4_000L
        failures == 3 -> 8_000L
        else -> 15_000L
    }

    override fun onCleared() {
        sessionJob?.cancel()
        messageChannel.close()
    }

    companion object {
        /** Rolling window of samples kept for the sparklines (one minute at one sample per second). */
        const val HISTORY_CAPACITY = 60

        private const val STOP_RESPONSE_TIMEOUT_MILLIS = 10_000L

        /** How long the link is kept after the screen stops being visible. */
        private const val STOP_GRACE_MILLIS = 5_000L

        private val CONNECTION_ERRORS = setOf(
            SyncErrorCodes.UNREACHABLE,
            SyncErrorCodes.CONNECTION_LOST,
            SyncErrorCodes.FINGERPRINT_MISMATCH,
            SyncErrorCodes.UNAUTHORIZED,
            SyncErrorCodes.NO_HOSTS,
        )

        /** Retrying cannot fix a changed certificate, a rejected token, or a pairing without addresses. */
        private val NON_RETRYABLE_ERRORS = setOf(
            SyncErrorCodes.FINGERPRINT_MISMATCH,
            SyncErrorCodes.UNAUTHORIZED,
            SyncErrorCodes.NO_HOSTS,
        )

        val Factory: ViewModelProvider.Factory = viewModelFactory {
            initializer {
                val app = this[ViewModelProvider.AndroidViewModelFactory.APPLICATION_KEY] as ArgusApplication
                val route = createSavedStateHandle().toRoute<HostDetailRoute>()
                HostDetailViewModel(app.hostStore, route.hostId)
            }
        }
    }
}
