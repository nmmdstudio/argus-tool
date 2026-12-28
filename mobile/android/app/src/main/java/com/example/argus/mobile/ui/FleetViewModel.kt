package com.example.argus.mobile.ui

import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import com.example.argus.mobile.ArgusApplication
import com.example.argus.mobile.data.BonjourDiscovery
import com.example.argus.mobile.data.DiscoveredHost
import com.example.argus.mobile.data.HostStore
import com.example.argus.mobile.data.PairedHost
import com.example.argus.mobile.data.PairingPayload
import java.security.GeneralSecurityException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class FleetViewModel(
    private val hostStore: HostStore,
    discovery: BonjourDiscovery,
    localNetworkGranted: Boolean,
) : ViewModel() {

    val pairedHosts: StateFlow<List<PairedHost>> = hostStore.hosts

    private val localNetworkGranted = MutableStateFlow(localNetworkGranted)

    /**
     * Browsing runs only while the Fleet screen is visible (plus a short grace period) and only
     * with local network access: without it the system rejects the browse, and a browse started
     * before the grant would never recover.
     */
    @OptIn(ExperimentalCoroutinesApi::class) // flatMapLatest
    val discoveredHosts: StateFlow<List<DiscoveredHost>> = this.localNetworkGranted
        .flatMapLatest { granted -> if (granted) discovery.discover() else flowOf(emptyList()) }
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(STOP_TIMEOUT_MILLIS), emptyList())

    /** Reports the current state of local network access; a grant starts browsing. */
    fun setLocalNetworkGranted(granted: Boolean) {
        localNetworkGranted.value = granted
    }

    /**
     * Stores a pairing: metadata in preferences, token encrypted with the Android Keystore.
     * Fails (storing nothing) when the Keystore cannot encrypt the token.
     */
    suspend fun pair(payload: PairingPayload, fallbackName: String?): Result<PairedHost> =
        withContext(Dispatchers.IO) {
            try {
                Result.success(hostStore.save(PairedHost.fromPayload(payload, fallbackName), payload.tok))
            } catch (error: GeneralSecurityException) {
                Result.failure(error)
            }
        }

    fun remove(hostId: String) {
        viewModelScope.launch(Dispatchers.IO) { hostStore.remove(hostId) }
    }

    companion object {
        private const val STOP_TIMEOUT_MILLIS = 5_000L

        val Factory: ViewModelProvider.Factory = viewModelFactory {
            initializer {
                val app = this[ViewModelProvider.AndroidViewModelFactory.APPLICATION_KEY] as ArgusApplication
                FleetViewModel(app.hostStore, app.discovery, LocalNetworkAccess.isGranted(app))
            }
        }
    }
}
