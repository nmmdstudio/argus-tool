package com.example.argus.mobile.data

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import androidx.annotation.RequiresApi
import java.net.Inet4Address
import java.net.InetAddress
import java.util.concurrent.Executor
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.conflate

/** An Argus host advertising `_argus._tcp` on the local network. */
data class DiscoveredHost(
    /** DNS-SD instance name; unique per advertisement and used as the list key. */
    val serviceName: String,
    /** Display name from the `nm` TXT record, or the instance name when absent. */
    val name: String,
    /** Host platform from the `plat` TXT record (`macos`, `linux`, `windows`), if advertised. */
    val platform: String?,
    /** First 16 hex characters of the host certificate fingerprint (`fp` TXT record), if advertised. */
    val fingerprintPrefix: String?,
    /** Resolved address, or null while resolution is pending or has failed. */
    val host: String?,
    val port: Int,
)

/**
 * Browses for Argus hosts with `NsdManager`. Discovery only tells the user a host exists and
 * pre-fills its address; pairing still needs the full fingerprint and token from the host's QR
 * code, so nothing here is trusted.
 */
class BonjourDiscovery(context: Context) {
    private val appContext = context.applicationContext

    /** Live list of hosts, sorted by name. Browsing runs only while the flow is collected. */
    fun discover(): Flow<List<DiscoveredHost>> = callbackFlow {
        val nsdManager = appContext.getSystemService(NsdManager::class.java)
        if (nsdManager == null) {
            trySend(emptyList())
            awaitClose { }
            return@callbackFlow
        }

        val lock = Any()
        val found = LinkedHashMap<String, DiscoveredHost>()

        fun publish() {
            val snapshot = synchronized(lock) { found.values.sortedBy { it.name.lowercase() } }
            trySend(snapshot)
        }

        fun update(info: NsdServiceInfo) {
            val host = info.toDiscoveredHost()
            synchronized(lock) { found[host.serviceName] = found[host.serviceName]?.mergedWith(host) ?: host }
            publish()
        }

        fun remove(serviceName: String) {
            synchronized(lock) { found.remove(serviceName) }
            publish()
        }

        val resolver: Resolver = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            CallbackResolver(nsdManager, appContext.mainExecutor, ::update)
        } else {
            QueuedResolver(nsdManager, ::update)
        }

        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) = Unit

            override fun onDiscoveryStopped(serviceType: String) = Unit

            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                // Discovery is a convenience; without it the list simply stays empty.
                publish()
            }

            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) = Unit

            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                update(serviceInfo) // Show it immediately; address and TXT follow after resolution.
                resolver.resolve(serviceInfo)
            }

            override fun onServiceLost(serviceInfo: NsdServiceInfo) {
                val name = serviceInfo.serviceName ?: return
                resolver.forget(name)
                remove(name)
            }
        }

        trySend(emptyList())
        val started = try {
            nsdManager.discoverServices(
                SyncConstants.BONJOUR_SERVICE_TYPE,
                NsdManager.PROTOCOL_DNS_SD,
                listener,
            )
            true
        } catch (_: RuntimeException) {
            false
        }

        awaitClose {
            resolver.close()
            if (started) {
                try {
                    nsdManager.stopServiceDiscovery(listener)
                } catch (_: IllegalArgumentException) {
                    // The listener was never registered (discovery failed to start).
                }
            }
        }
    }.conflate()

    private interface Resolver {
        fun resolve(info: NsdServiceInfo)

        fun forget(serviceName: String)

        fun close()
    }

    /** Android 14+: one long-lived callback per service, which also reports later changes. */
    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    private class CallbackResolver(
        private val nsdManager: NsdManager,
        private val executor: Executor,
        private val onResolved: (NsdServiceInfo) -> Unit,
    ) : Resolver {
        private val callbacks = HashMap<String, NsdManager.ServiceInfoCallback>()

        override fun resolve(info: NsdServiceInfo) {
            val name = info.serviceName ?: return
            synchronized(callbacks) { if (callbacks.containsKey(name)) return }
            val callback = object : NsdManager.ServiceInfoCallback {
                override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) {
                    synchronized(callbacks) { callbacks.remove(name) }
                }

                override fun onServiceUpdated(serviceInfo: NsdServiceInfo) = onResolved(serviceInfo)

                override fun onServiceLost() = Unit

                override fun onServiceInfoCallbackUnregistered() = Unit
            }
            synchronized(callbacks) { callbacks[name] = callback }
            try {
                nsdManager.registerServiceInfoCallback(info, executor, callback)
            } catch (_: RuntimeException) {
                synchronized(callbacks) { callbacks.remove(name) }
            }
        }

        override fun forget(serviceName: String) {
            val callback = synchronized(callbacks) { callbacks.remove(serviceName) } ?: return
            unregister(callback)
        }

        override fun close() {
            val all = synchronized(callbacks) { callbacks.values.toList().also { callbacks.clear() } }
            all.forEach(::unregister)
        }

        private fun unregister(callback: NsdManager.ServiceInfoCallback) {
            try {
                nsdManager.unregisterServiceInfoCallback(callback)
            } catch (_: IllegalArgumentException) {
                // Registration had already failed.
            }
        }
    }

    /**
     * Before Android 14 `resolveService` handles one request at a time and fails with
     * `FAILURE_ALREADY_ACTIVE` otherwise, so requests are queued and run one by one.
     */
    private class QueuedResolver(
        private val nsdManager: NsdManager,
        private val onResolved: (NsdServiceInfo) -> Unit,
    ) : Resolver {
        private val queue = ArrayDeque<NsdServiceInfo>()
        private var busy = false
        private var closed = false

        override fun resolve(info: NsdServiceInfo) {
            synchronized(queue) {
                if (closed) return
                queue.addLast(info)
            }
            drain()
        }

        override fun forget(serviceName: String) {
            synchronized(queue) { queue.removeAll { it.serviceName == serviceName } }
        }

        override fun close() {
            synchronized(queue) {
                closed = true
                queue.clear()
            }
        }

        private fun drain() {
            val next = synchronized(queue) {
                if (busy || closed) return
                val head = queue.removeFirstOrNull() ?: return
                busy = true
                head
            }
            val listener = object : NsdManager.ResolveListener {
                override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = finish()

                override fun onServiceResolved(serviceInfo: NsdServiceInfo) {
                    val stillOpen = synchronized(queue) { !closed }
                    if (stillOpen) onResolved(serviceInfo)
                    finish()
                }
            }
            try {
                @Suppress("DEPRECATION") // The replacement API is used on Android 14+ (CallbackResolver).
                nsdManager.resolveService(next, listener)
            } catch (_: RuntimeException) {
                finish()
            }
        }

        private fun finish() {
            synchronized(queue) { busy = false }
            drain()
        }
    }
}

private fun DiscoveredHost.mergedWith(update: DiscoveredHost): DiscoveredHost = update.copy(
    name = if (update.platform == null && update.fingerprintPrefix == null && update.host == null) name else update.name,
    platform = update.platform ?: platform,
    fingerprintPrefix = update.fingerprintPrefix ?: fingerprintPrefix,
    host = update.host ?: host,
    port = if (update.port > 0) update.port else port,
)

private fun NsdServiceInfo.toDiscoveredHost(): DiscoveredHost {
    val txt: Map<String, ByteArray?> = attributes ?: emptyMap()
    fun text(key: String): String? =
        txt[key]?.toString(Charsets.UTF_8)?.trim()?.takeIf { it.isNotEmpty() }

    val instanceName = serviceName.orEmpty()
    return DiscoveredHost(
        serviceName = instanceName,
        name = text("nm") ?: instanceName,
        platform = text("plat"),
        fingerprintPrefix = text("fp")?.lowercase(),
        host = preferredAddress(),
        port = port,
    )
}

/** Prefers IPv4 (what the pairing QR lists) and never returns an unusable link-local scope. */
private fun NsdServiceInfo.preferredAddress(): String? {
    val addresses: List<InetAddress> = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
        hostAddresses
    } else {
        @Suppress("DEPRECATION")
        listOfNotNull(host)
    }
    val chosen = addresses.firstOrNull { it is Inet4Address }
        ?: addresses.firstOrNull { !it.isLinkLocalAddress }
        ?: return null
    return chosen.hostAddress?.substringBefore('%')
}
