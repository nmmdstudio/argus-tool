package com.example.argus.mobile.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CornerSize
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.example.argus.mobile.data.DiscoveredHost
import com.example.argus.mobile.data.NetworkRoute
import com.example.argus.mobile.data.PairedHost
import com.example.argus.mobile.ui.components.ArgusIcons
import com.example.argus.mobile.ui.components.PermissionBadge
import com.example.argus.mobile.ui.components.RouteBadge
import com.example.argus.mobile.ui.components.StatusLevel
import com.example.argus.mobile.ui.components.StatusSquare
import com.example.argus.mobile.ui.theme.ArgusSpacing
import com.example.argus.mobile.ui.theme.ArgusType
import com.example.argus.mobile.ui.theme.ActivityIndicator

@OptIn(ExperimentalMaterial3Api::class) // TopAppBar
@Composable
fun FleetScreen(
    onOpenHost: (hostId: String) -> Unit,
    viewModel: FleetViewModel = viewModel(factory = FleetViewModel.Factory),
) {
    val pairedHosts by viewModel.pairedHosts.collectAsStateWithLifecycle()
    val discoveredHosts by viewModel.discoveredHosts.collectAsStateWithLifecycle()
    val localNetwork = rememberLocalNetworkAccess()
    LaunchedEffect(localNetwork.granted) { viewModel.setLocalNetworkGranted(localNetwork.granted) }

    var showPairSheet by rememberSaveable { mutableStateOf(false) }
    // Not saveable on purpose: a discovered host is transient, the sheet reopens without it.
    var pairPrefill by remember { mutableStateOf<DiscoveredHost?>(null) }
    var pendingRemovalId by rememberSaveable { mutableStateOf<String?>(null) }

    Scaffold(
        topBar = { TopAppBar(title = { Text("Argus") }) },
        floatingActionButton = {
            ExtendedFloatingActionButton(
                onClick = {
                    pairPrefill = null
                    showPairSheet = true
                },
                // Material3 clears the semantics of the FAB's text, so the icon carries the label.
                icon = { Icon(Icons.Filled.Add, contentDescription = "Pair a Mac") },
                text = { Text("Pair") },
            )
        },
        contentWindowInsets = WindowInsets.safeDrawing,
    ) { innerPadding ->
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(
                start = 16.dp,
                end = 16.dp,
                top = innerPadding.calculateTopPadding() + 8.dp,
                // Room for the FAB so the last row is never covered.
                bottom = innerPadding.calculateBottomPadding() + 96.dp,
            ),
        ) {
            item(key = "paired-header") { SectionHeader("Paired Macs") }

            if (pairedHosts.isEmpty()) {
                item(key = "paired-empty") {
                    EmptyPairedState(
                        onPair = {
                            pairPrefill = null
                            showPairSheet = true
                        },
                    )
                }
            } else {
                itemsIndexed(pairedHosts, key = { _, host -> "paired-${host.id}" }) { index, host ->
                    PairedHostRow(
                        host = host,
                        // "Online" when Bonjour sees the same machine (fingerprint prefix match).
                        online = discoveredHosts.any { host.matches(it) },
                        shape = groupedShape(index, pairedHosts.size),
                        showDivider = index < pairedHosts.lastIndex,
                        confirmingRemoval = pendingRemovalId == host.id,
                        onOpen = { onOpenHost(host.id) },
                        onRemove = { pendingRemovalId = host.id },
                        onConfirmRemove = {
                            viewModel.remove(host.id)
                            pendingRemovalId = null
                        },
                        onCancelRemove = { pendingRemovalId = null },
                    )
                }
            }

            item(key = "discovered-header") {
                Spacer(Modifier.height(16.dp))
                SectionHeader("Discovered on LAN")
                Text(
                    "Macs running Argus Host Mode on this network appear here. Discovery does not " +
                        "share credentials: pairing still needs the code shown by Argus on that Mac.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(start = 4.dp, end = 4.dp, bottom = 8.dp),
                )
            }

            if (!localNetwork.granted) {
                item(key = "local-network") {
                    LocalNetworkNotice(
                        access = localNetwork,
                        body = "Argus finds your Macs and connects to them over the local network. It " +
                            "only connects to Macs you have paired.",
                    )
                }
            } else if (discoveredHosts.isEmpty()) {
                item(key = "discovered-empty") { SearchingRow() }
            } else {
                itemsIndexed(discoveredHosts, key = { _, host -> "found-${host.serviceName}" }) { index, found ->
                    val paired = pairedHosts.firstOrNull { it.matches(found) }
                    DiscoveredHostRow(
                        found = found,
                        isPaired = paired != null,
                        shape = groupedShape(index, discoveredHosts.size),
                        showDivider = index < discoveredHosts.lastIndex,
                        onClick = {
                            if (paired != null) {
                                onOpenHost(paired.id)
                            } else {
                                pairPrefill = found
                                showPairSheet = true
                            }
                        },
                    )
                }
            }
        }
    }

    if (showPairSheet) {
        PairHostSheet(
            prefill = pairPrefill,
            onPair = viewModel::pair,
            onDismiss = { showPairSheet = false },
            onPaired = { host ->
                showPairSheet = false
                onOpenHost(host.id)
            },
        )
    }
}

/** A discovered host is "paired" when its advertised fingerprint prefix matches a stored pin. */
private fun PairedHost.matches(found: DiscoveredHost): Boolean {
    val prefix = found.fingerprintPrefix?.takeIf { it.length >= MIN_FINGERPRINT_PREFIX } ?: return false
    return fingerprint.startsWith(prefix)
}

private const val MIN_FINGERPRINT_PREFIX = 16

@Composable
internal fun SectionHeader(title: String, modifier: Modifier = Modifier) {
    Text(
        text = title,
        style = MaterialTheme.typography.titleSmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = modifier
            .padding(start = 4.dp, top = 8.dp, bottom = 8.dp)
            .semantics { heading() },
    )
}

/** Rounded only at the outer corners of a group, so consecutive rows read as one list. */
@Composable
internal fun groupedShape(index: Int, count: Int): Shape {
    val base = MaterialTheme.shapes.large
    val flat = CornerSize(0.dp)
    val first = index == 0
    val last = index == count - 1
    return base.copy(
        topStart = if (first) base.topStart else flat,
        topEnd = if (first) base.topEnd else flat,
        bottomStart = if (last) base.bottomStart else flat,
        bottomEnd = if (last) base.bottomEnd else flat,
    )
}

@Composable
private fun EmptyPairedState(onPair: () -> Unit) {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        shape = MaterialTheme.shapes.large,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(horizontal = ArgusSpacing.xl, vertical = ArgusSpacing.xl),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Icon(
                ArgusIcons.Host,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(40.dp),
            )
            Text("No paired Macs", style = MaterialTheme.typography.titleMedium)
            Text(
                "Turn on Host Mode in Argus on your Mac, then scan or paste its pairing code.",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(4.dp))
            FilledTonalButton(onClick = onPair) { Text("Pair a Mac") }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class) // FlowRow
@Composable
private fun PairedHostRow(
    host: PairedHost,
    online: Boolean,
    shape: Shape,
    showDivider: Boolean,
    confirmingRemoval: Boolean,
    onOpen: () -> Unit,
    onRemove: () -> Unit,
    onConfirmRemove: () -> Unit,
    onCancelRemove: () -> Unit,
) {
    Surface(
        onClick = onOpen,
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        shape = shape,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column {
            Row(
                modifier = Modifier.padding(start = 16.dp, top = 12.dp, bottom = 12.dp, end = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(ArgusIcons.Host, contentDescription = null, tint = MaterialTheme.colorScheme.primary)
                Spacer(Modifier.width(16.dp))
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(
                        host.name,
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        host.hosts.firstOrNull()?.let { TelemetryFormat.endpoint(it, host.port) } ?: "No address",
                        style = ArgusType.mono,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(ArgusSpacing.sm),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        // One chip per route this pairing can use, in the order addresses are tried.
                        host.hosts.map(NetworkRoute::routeLabel).distinct().forEach { RouteBadge(it) }
                        PermissionBadge(host.permission)
                    }
                }
                Spacer(Modifier.width(ArgusSpacing.sm))
                StatusSquare(
                    level = if (online) StatusLevel.OK else StatusLevel.NEUTRAL,
                    word = if (online) "Online" else "Paired",
                )
                IconButton(onClick = onRemove) {
                    Icon(
                        Icons.Outlined.Delete,
                        contentDescription = "Remove ${host.name}",
                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            // Destructive actions confirm inline and name the target (SYSTEM.md §4): no modal.
            if (confirmingRemoval) {
                Column(
                    modifier = Modifier.padding(
                        start = ArgusSpacing.lg,
                        end = ArgusSpacing.lg,
                        bottom = ArgusSpacing.md,
                    ),
                    verticalArrangement = Arrangement.spacedBy(ArgusSpacing.xs),
                ) {
                    Text("Remove ${host.name}?", style = MaterialTheme.typography.bodyMedium)
                    Text(
                        "This device forgets the pairing and deletes its token. To connect again, " +
                            "pair with the code shown by Argus on that Mac.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(ArgusSpacing.sm)) {
                        TextButton(
                            onClick = onConfirmRemove,
                            colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                        ) { Text("Remove") }
                        TextButton(onClick = onCancelRemove) { Text("Cancel") }
                    }
                }
            }
            if (showDivider) HorizontalDivider(modifier = Modifier.padding(start = 56.dp))
        }
    }
}

@Composable
private fun DiscoveredHostRow(
    found: DiscoveredHost,
    isPaired: Boolean,
    shape: Shape,
    showDivider: Boolean,
    onClick: () -> Unit,
) {
    Surface(
        onClick = onClick,
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        shape = shape,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column {
            Row(
                modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(ArgusIcons.Host, contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                Spacer(Modifier.width(16.dp))
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(ArgusSpacing.xs)) {
                    Text(
                        found.name,
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    val address = found.host?.let { TelemetryFormat.endpoint(it, found.port) } ?: "Resolving address…"
                    val platform = found.platform?.let(TelemetryFormat::platformName)
                    Text(
                        listOfNotNull(platform, address).joinToString(" · "),
                        style = ArgusType.mono,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                Spacer(Modifier.width(12.dp))
                if (isPaired) {
                    StatusSquare(level = StatusLevel.NEUTRAL, word = "Paired")
                } else {
                    Text("Pair", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
                }
            }
            if (showDivider) HorizontalDivider(modifier = Modifier.padding(start = 56.dp))
        }
    }
}

@Composable
private fun SearchingRow() {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        shape = MaterialTheme.shapes.large,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 16.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            ActivityIndicator()
            Spacer(Modifier.width(16.dp))
            Text(
                "Looking for Argus hosts…",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}
