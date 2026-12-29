package com.example.argus.mobile.ui

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LifecycleStartEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.example.argus.mobile.data.ConnectionState
import com.example.argus.mobile.data.MemoryPressure
import com.example.argus.mobile.data.NetworkRoute
import com.example.argus.mobile.data.PortEntry
import com.example.argus.mobile.data.SyncErrorCodes
import com.example.argus.mobile.data.SyncEvent
import com.example.argus.mobile.data.SyncPermission
import com.example.argus.mobile.data.SystemSnapshot
import com.example.argus.mobile.ui.components.ArgusIcons
import com.example.argus.mobile.ui.components.NeutralBadge
import com.example.argus.mobile.ui.components.PermissionBadge
import com.example.argus.mobile.ui.components.RouteBadge
import com.example.argus.mobile.ui.components.Sparkline
import com.example.argus.mobile.ui.components.StatusLevel
import com.example.argus.mobile.ui.components.StatusSquare
import com.example.argus.mobile.ui.theme.ActivityIndicator
import com.example.argus.mobile.ui.theme.ArgusMotion
import com.example.argus.mobile.ui.theme.ArgusRoles
import com.example.argus.mobile.ui.theme.ArgusShapes
import com.example.argus.mobile.ui.theme.ArgusSpacing
import com.example.argus.mobile.ui.theme.ArgusType
import com.example.argus.mobile.ui.theme.ConnectingIndicator
import com.example.argus.mobile.ui.theme.LocalTelemetryLive
import com.example.argus.mobile.ui.theme.tabularNumerals

/** Window width from which the KPI grid uses four columns and the charts sit side by side. */
private val WideLayoutMinWidth = 600.dp

@OptIn(ExperimentalMaterial3Api::class) // TopAppBar
@Composable
fun HostDetailScreen(
    onBack: () -> Unit,
    viewModel: HostDetailViewModel = viewModel(factory = HostDetailViewModel.Factory),
) {
    val state by viewModel.uiState.collectAsStateWithLifecycle()
    val snackbarHostState = remember { SnackbarHostState() }
    var stopCandidate by remember { mutableStateOf<PortEntry?>(null) }

    // Connected only while the screen is visible: no background socket, no battery drain.
    LifecycleStartEffect(viewModel) {
        viewModel.start()
        onStopOrDispose { viewModel.stop() }
    }

    LaunchedEffect(viewModel) {
        viewModel.messages.collect { snackbarHostState.showSnackbar(it) }
    }

    // Android 17+: a LAN address is unreachable until local network access is granted. The
    // connection is still attempted without it, because other routes (Tailscale) may work.
    val localNetwork = rememberLocalNetworkAccess()
    var hadLocalNetwork by remember { mutableStateOf(localNetwork.granted) }
    LaunchedEffect(localNetwork.granted) {
        if (localNetwork.granted && !hadLocalNetwork) viewModel.retry()
        hadLocalNetwork = localNetwork.granted
    }

    // A stop offer must not outlive the conditions that allowed it.
    LaunchedEffect(state.canStop) {
        if (!state.canStop) stopCandidate = null
    }

    val hostName = state.host?.name ?: "Host"
    val alerts = TelemetryAlerts.evaluate(state.snapshot, hostName, state.isLive)

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(hostName, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back")
                    }
                },
            )
        },
        snackbarHost = { SnackbarHost(snackbarHostState) },
        contentWindowInsets = WindowInsets.safeDrawing,
    ) { innerPadding ->
        // Everything below resolves metric colours through ArgusRoles, which turn neutral when
        // the link is down: stale values lose their colour but stay fully legible.
        CompositionLocalProvider(LocalTelemetryLive provides state.isLive) {
            BoxWithConstraints(modifier = Modifier.fillMaxSize()) {
                val wide = maxWidth >= WideLayoutMinWidth
                val ports = state.ports

                LazyColumn(
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = PaddingValues(
                        start = 16.dp,
                        end = 16.dp,
                        top = innerPadding.calculateTopPadding() + 8.dp,
                        bottom = innerPadding.calculateBottomPadding() + 24.dp,
                    ),
                ) {
                    item(key = "alerts") { AlertBanner(alerts) }

                    item(key = "connection") {
                        ConnectionPill(state)
                        Spacer(Modifier.height(12.dp))
                    }

                    if (state.host == null) {
                        item(key = "unpaired") {
                            StatusCard(
                                title = "No longer paired",
                                body = "This Mac is no longer paired with this device.",
                                isError = false,
                            )
                        }
                        return@LazyColumn
                    }

                    item(key = "status") {
                        StatusSection(state, hostName, localNetwork, onRetry = viewModel::retry)
                    }

                    val snapshot = state.snapshot
                    if (snapshot == null) {
                        item(key = "waiting") {
                            StatusCard(
                                title = "Waiting for telemetry",
                                body = "Live metrics appear here once $hostName starts streaming.",
                                isError = false,
                            )
                            Spacer(Modifier.height(12.dp))
                        }
                    } else {
                        item(key = "kpi") {
                            KpiGrid(snapshot, columns = if (wide) 4 else 2)
                            Spacer(Modifier.height(12.dp))
                        }
                        item(key = "history") {
                            HistoryCharts(state, snapshot, sideBySide = wide)
                            Spacer(Modifier.height(8.dp))
                        }
                    }

                    item(key = "ports-header") {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            SectionHeader("Listening Ports")
                            if (ports != null) {
                                Spacer(Modifier.width(8.dp))
                                NeutralBadge(ports.size.toString(), description = "${ports.size} ports")
                            }
                        }
                    }

                    when {
                        ports == null -> item(key = "ports-waiting") {
                            PortsPlaceholder(if (state.isLive) "Waiting for the port list…" else "No port list received yet.")
                        }
                        ports.isEmpty() -> item(key = "ports-empty") {
                            PortsPlaceholder("Nothing is listening on $hostName.")
                        }
                        else -> itemsIndexed(ports, key = { _, entry -> entry.id }) { index, entry ->
                            PortRow(
                                entry = entry,
                                shape = groupedShape(index, ports.size),
                                showDivider = index < ports.lastIndex,
                                canStop = state.canStop,
                                stopping = entry.pid in state.stoppingPids,
                                confirming = stopCandidate?.id == entry.id,
                                onStop = { stopCandidate = entry },
                                onConfirmStop = {
                                    viewModel.requestStop(entry)
                                    stopCandidate = null
                                },
                                onCancelStop = { stopCandidate = null },
                            )
                        }
                    }

                    if (state.effectivePermission == SyncPermission.RO) {
                        item(key = "read-only-note") {
                            Text(
                                "This pairing is read-only. To stop processes from here, allow remote " +
                                    "stop in Argus on the Mac.",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.padding(start = 4.dp, end = 4.dp, top = 12.dp),
                            )
                        }
                    }
                }
            }
        }
    }
}

// --- Threshold alerts --------------------------------------------------------------------

/**
 * One calm, inline tonal banner for threshold conditions on live telemetry (DESIGN.md §4:
 * "an inline tonal banner for sustained conditions"). It is not dismissible: it leaves by
 * itself when the condition clears or the link drops. Icon and text carry the meaning; the
 * colour only reinforces it.
 */
@Composable
private fun AlertBanner(alerts: List<TelemetryAlert>) {
    // Keeps the last alerts on screen while the banner animates out.
    var shown by remember { mutableStateOf(alerts) }
    if (alerts.isNotEmpty()) shown = alerts

    // Effects specs for the size as well: the banner should arrive without any overshoot.
    AnimatedVisibility(
        visible = alerts.isNotEmpty(),
        enter = fadeIn(ArgusMotion.defaultEffects()) + expandVertically(ArgusMotion.defaultEffects<IntSize>()),
        exit = fadeOut(ArgusMotion.fastEffects()) + shrinkVertically(ArgusMotion.fastEffects<IntSize>()),
    ) {
        val colors = ArgusRoles.alertBanner(critical = shown.any { it.critical })
        // Spoken once when the banner appears or the set of conditions changes. The text that
        // changes every second is left out, so a screen reader is not interrupted on each update.
        val announcement = shown.joinToString(separator = ". ") { it.announcement }
        Column {
            Surface(
                color = colors.container,
                contentColor = colors.content,
                shape = ArgusShapes.statusCard,
                modifier = Modifier
                    .fillMaxWidth()
                    .clearAndSetSemantics {
                        liveRegion = LiveRegionMode.Polite
                        contentDescription = announcement
                    },
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Icon(Icons.Filled.Warning, contentDescription = null, modifier = Modifier.size(20.dp))
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        shown.forEach { alert ->
                            Text(alert.message, style = MaterialTheme.typography.bodyMedium.tabularNumerals())
                        }
                    }
                }
            }
            Spacer(Modifier.height(12.dp))
        }
    }
}

// --- Connection status -------------------------------------------------------------------

private enum class LinkStatus(val label: String) {
    CONNECTED("Connected"),
    CONNECTING("Connecting"),
    OFFLINE("Not connected"),
}

/**
 * Answers "am I connected, and how": status, the address in use, the route it implies and the
 * permission in force. This is one of the few places Expressive motion is used, because it marks
 * a state change rather than a value that ticks every second.
 */
@OptIn(ExperimentalLayoutApi::class) // FlowRow
@Composable
private fun ConnectionPill(state: HostDetailUiState) {
    val status = when {
        state.isLive -> LinkStatus.CONNECTED
        state.isConnecting -> LinkStatus.CONNECTING
        else -> LinkStatus.OFFLINE
    }
    val address = state.activeAddress ?: state.host?.hosts?.firstOrNull()
    val port = state.host?.port
    // Read here: the transition lambda below is not composable.
    val statusFadeIn = ArgusMotion.defaultEffects<Float>()
    val statusFadeOut = ArgusMotion.fastEffects<Float>()

    val containerColor by animateColorAsState(
        targetValue = when (status) {
            LinkStatus.CONNECTED -> MaterialTheme.colorScheme.surfaceContainerHigh
            else -> MaterialTheme.colorScheme.surfaceContainer
        },
        animationSpec = ArgusMotion.defaultEffects(),
        label = "pill-container",
    )

    Surface(color = containerColor, shape = ArgusShapes.statusCard, modifier = Modifier.fillMaxWidth()) {
        FlowRow(
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
            itemVerticalAlignment = Alignment.CenterVertically,
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier.semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite },
            ) {
                AnimatedContent(
                    targetState = status,
                    transitionSpec = {
                        fadeIn(statusFadeIn) togetherWith fadeOut(statusFadeOut)
                    },
                    label = "pill-status",
                ) { current ->
                    when (current) {
                        LinkStatus.CONNECTING -> Row(verticalAlignment = Alignment.CenterVertically) {
                            ConnectingIndicator()
                            Spacer(Modifier.width(ArgusSpacing.sm))
                            Text(current.label, style = MaterialTheme.typography.titleSmall)
                        }
                        LinkStatus.CONNECTED -> StatusSquare(level = StatusLevel.OK, word = current.label)
                        LinkStatus.OFFLINE -> StatusSquare(level = StatusLevel.UNKNOWN, word = current.label)
                    }
                }
            }
            if (address != null && port != null) {
                Text(
                    TelemetryFormat.endpoint(address, port),
                    style = ArgusType.mono,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                RouteBadge(NetworkRoute.routeLabel(address))
            }
            PermissionBadge(state.effectivePermission)
        }
    }
}

/** Explains why there is no live data. Renders nothing when there is nothing to explain. */
@Composable
private fun StatusSection(
    state: HostDetailUiState,
    hostName: String,
    localNetwork: RuntimePermissionState,
    onRetry: () -> Unit,
) {
    val error = state.error
    val shown = when {
        state.tokenMissing -> {
            StatusCard(
                title = "Pairing token unavailable",
                body = "The pairing token for $hostName can no longer be read on this device. Remove " +
                    "this Mac and pair it again.",
                isError = true,
            )
            true
        }
        state.isLive -> {
            if (state.unreadableFrames) {
                StatusCard(
                    title = "Some data could not be read",
                    body = "$hostName sent data this version of the app does not understand. It may be " +
                        "running a newer Argus.",
                    isError = false,
                )
            }
            state.unreadableFrames
        }
        // Without local network access a LAN connection cannot succeed, so explain the real
        // cause instead of reporting the host as unreachable.
        !localNetwork.granted && (error == null || error.code == SyncErrorCodes.UNREACHABLE) -> {
            LocalNetworkNotice(
                access = localNetwork,
                body = "Argus reaches $hostName over the local network. Allow access to connect." +
                    if (state.snapshot != null) " Showing the last values received." else "",
            )
            true
        }
        error != null -> {
            StatusCard(
                title = errorTitle(error, hostName),
                body = buildString {
                    append(errorBody(error))
                    if (state.snapshot != null) append(" Showing the last values received.")
                    if (state.retryingAutomatically) append(" Retrying automatically.")
                },
                isError = true,
                actionLabel = if (state.isConnecting) null else "Retry now",
                onAction = onRetry,
            )
            true
        }
        !state.isConnecting && state.snapshot != null -> {
            StatusCard(
                title = "Not connected",
                body = "Showing the last values received.",
                isError = false,
                actionLabel = "Reconnect",
                onAction = onRetry,
            )
            true
        }
        else -> false
    }
    if (shown) Spacer(Modifier.height(12.dp))
}

private fun errorTitle(error: SyncEvent.Error, hostName: String): String = when (error.code) {
    SyncErrorCodes.FINGERPRINT_MISMATCH -> "Host identity changed"
    SyncErrorCodes.UNAUTHORIZED -> "Pairing rejected"
    SyncErrorCodes.CONNECTION_LOST -> "Connection lost"
    else -> "Can't reach $hostName"
}

private fun errorBody(error: SyncEvent.Error): String = when (error.code) {
    SyncErrorCodes.UNREACHABLE ->
        "Check that Argus Host Mode is on and that this device is on the same network or Tailscale."
    else -> error.message
}

@Composable
private fun StatusCard(
    title: String,
    body: String,
    isError: Boolean,
    actionLabel: String? = null,
    onAction: (() -> Unit)? = null,
) {
    val scheme = MaterialTheme.colorScheme
    Surface(
        color = if (isError) scheme.errorContainer else scheme.surfaceContainer,
        contentColor = if (isError) scheme.onErrorContainer else scheme.onSurface,
        shape = ArgusShapes.statusCard,
        modifier = Modifier
            .fillMaxWidth()
            .semantics { liveRegion = LiveRegionMode.Polite },
    ) {
        Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(ArgusSpacing.sm)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            Text(body, style = MaterialTheme.typography.bodyMedium)
            if (actionLabel != null && onAction != null) {
                Spacer(Modifier.height(ArgusSpacing.xs))
                if (isError) {
                    OutlinedButton(
                        onClick = onAction,
                        colors = ButtonDefaults.outlinedButtonColors(contentColor = scheme.onErrorContainer),
                    ) { Text(actionLabel) }
                } else {
                    FilledTonalButton(onClick = onAction) { Text(actionLabel) }
                }
            }
        }
    }
}

// --- KPI tiles ---------------------------------------------------------------------------

@Composable
private fun KpiGrid(snapshot: SystemSnapshot, columns: Int) {
    val tiles: List<@Composable (Modifier) -> Unit> = listOf(
        { modifier -> CpuTile(snapshot, modifier) },
        { modifier -> MemoryTile(snapshot, modifier) },
        { modifier -> NetworkTile(snapshot, modifier) },
        { modifier -> SensorsTile(snapshot, modifier) },
    )
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        tiles.chunked(columns).forEach { rowTiles ->
            // IntrinsicSize.Max: tiles in a row share the height of the tallest one.
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(IntrinsicSize.Max),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                rowTiles.forEach { tile ->
                    tile(
                        Modifier
                            .weight(1f)
                            .fillMaxHeight(),
                    )
                }
            }
        }
    }
}

/**
 * One KPI tile. The number leads; the label is secondary and the icon alone carries the semantic
 * colour (DESIGN.md §1.1). A screen reader hears the whole tile as one sentence.
 */
@Composable
private fun KpiTile(
    title: String,
    icon: ImageVector,
    accent: Color,
    spokenSummary: String,
    modifier: Modifier = Modifier,
    hero: Boolean = false,
    content: @Composable ColumnScope.() -> Unit,
) {
    Surface(
        color = if (hero) MaterialTheme.colorScheme.surfaceContainerHigh else MaterialTheme.colorScheme.surfaceContainer,
        shape = if (hero) ArgusShapes.heroTile else ArgusShapes.tile,
        modifier = modifier.clearAndSetSemantics { contentDescription = spokenSummary },
    ) {
        Column(
            modifier = Modifier.padding(horizontal = ArgusSpacing.lg, vertical = ArgusSpacing.lg),
            verticalArrangement = Arrangement.spacedBy(ArgusSpacing.sm),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(icon, contentDescription = null, tint = accent, modifier = Modifier.size(20.dp))
                Spacer(Modifier.width(8.dp))
                Text(
                    title,
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            content()
        }
    }
}

/**
 * A live value on one line. It may shrink to 70 % before it would truncate (DESIGN.md §1.4).
 *
 * The box reserves exactly one line of the full-size style. Auto-sized text reports a smaller
 * intrinsic height than it finally occupies, which would let equal-height tile rows squeeze the
 * content below it; a fixed line box keeps the tile height stable while the value shrinks.
 */
@Composable
private fun MetricValue(text: String, style: TextStyle = ArgusType.metricValue, color: Color = Color.Unspecified) {
    val lineHeight = with(LocalDensity.current) { style.lineHeight.toDp() }
    Box(modifier = Modifier.height(lineHeight), contentAlignment = Alignment.CenterStart) {
        Text(
            text = text,
            style = style,
            color = color,
            maxLines = 1,
            softWrap = false,
            overflow = TextOverflow.Ellipsis,
            autoSize = TextAutoSize.StepBased(minFontSize = style.fontSize * 0.7f, maxFontSize = style.fontSize),
        )
    }
}

@Composable
private fun CpuTile(snapshot: SystemSnapshot, modifier: Modifier) {
    val percent = TelemetryFormat.percent(snapshot.cpu.usagePercent)
    KpiTile(
        title = "CPU",
        icon = ArgusIcons.Cpu,
        accent = ArgusRoles.cpu,
        spokenSummary = "CPU, ${percent.removeSuffix("%")} percent",
        modifier = modifier,
        hero = true,
    ) {
        MetricValue(percent, style = ArgusType.heroValue)
        Text("All cores", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun MemoryTile(snapshot: SystemSnapshot, modifier: Modifier) {
    val memory = snapshot.memory
    val usage = TelemetryFormat.memoryUsage(memory)
    val pressure = TelemetryFormat.pressureLabel(memory.pressure)
    KpiTile(
        title = "Memory",
        icon = ArgusIcons.Memory,
        accent = ArgusRoles.memory,
        spokenSummary = "Memory, $usage used, pressure $pressure",
        modifier = modifier,
    ) {
        MetricValue(usage, style = ArgusType.metricValue)
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            StatusSquare(
                level = when (memory.pressure) {
                    MemoryPressure.NOMINAL -> StatusLevel.OK
                    MemoryPressure.WARNING -> StatusLevel.WARN
                    MemoryPressure.CRITICAL -> StatusLevel.BAD
                },
                word = pressure,
            )
            Text(
                TelemetryFormat.percent(TelemetryFormat.memoryPercent(memory)),
                style = ArgusType.metricCaption,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

@Composable
private fun NetworkTile(snapshot: SystemSnapshot, modifier: Modifier) {
    val down = TelemetryFormat.byteRate(snapshot.network.bytesPerSecondIn)
    val up = TelemetryFormat.byteRate(snapshot.network.bytesPerSecondOut)
    KpiTile(
        title = "Network",
        icon = ArgusIcons.Network,
        accent = ArgusRoles.network,
        spokenSummary = "Network, download $down, upload $up",
        modifier = modifier,
    ) {
        RateRow(arrow = "↓", value = down)
        RateRow(arrow = "↑", value = up)
    }
}

@Composable
private fun RateRow(arrow: String, value: String) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(arrow, style = ArgusType.metricSecondary, color = ArgusRoles.network)
        Spacer(Modifier.width(ArgusSpacing.xs))
        MetricValue(value, style = ArgusType.metricSecondary)
    }
}

@Composable
private fun SensorsTile(snapshot: SystemSnapshot, modifier: Modifier) {
    val gpu = snapshot.gpu?.let { TelemetryFormat.percent(it.usagePercent) }
    val npu = snapshot.npu?.let { TelemetryFormat.percent(it.usagePercent) }
    val thermal = snapshot.thermal
    val brightness = snapshot.brightness?.let { TelemetryFormat.percent(it.level * 100.0) }
    // Colour is never the only signal: an elevated temperature also says so in words.
    val thermalText = thermal?.let {
        val level = when {
            it.celsius >= ArgusRoles.THERMAL_CRITICAL_CELSIUS -> " · Critical"
            it.celsius >= ArgusRoles.THERMAL_WARM_CELSIUS -> " · Warm"
            else -> ""
        }
        TelemetryFormat.celsius(it.celsius) + level
    }
    val summary = buildList {
        gpu?.let { add("GPU ${it.removeSuffix("%")} percent") }
        npu?.let { add("Neural engine ${it.removeSuffix("%")} percent") }
        thermalText?.let { add("Thermal $it") }
        brightness?.let { add("Brightness ${it.removeSuffix("%")} percent") }
    }.ifEmpty { listOf("no sensor data") }.joinToString(", ")

    KpiTile(
        title = "Sensors",
        icon = ArgusIcons.Gauge,
        // Metric hue on the icon only; warm and critical are carried by the words below.
        accent = when {
            thermal != null -> ArgusRoles.temperature
            gpu != null -> ArgusRoles.gpu
            else -> ArgusRoles.neutral
        },
        spokenSummary = "Sensors, $summary",
        modifier = modifier,
    ) {
        SensorRow("GPU", gpu)
        if (npu != null) SensorRow("NPU", npu)
        SensorRow(label = "Thermal", value = thermalText)
        SensorRow("Brightness", brightness)
    }
}

@Composable
private fun SensorRow(label: String, value: String?) {
    Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(
            label,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 1,
            modifier = Modifier.padding(end = 8.dp),
        )
        Spacer(Modifier.weight(1f))
        Text(
            value ?: "—",
            style = MaterialTheme.typography.labelLarge.copy(fontFeatureSettings = "tnum"),
            color = MaterialTheme.colorScheme.onSurface,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

// --- History -----------------------------------------------------------------------------

@Composable
private fun HistoryCharts(state: HostDetailUiState, snapshot: SystemSnapshot, sideBySide: Boolean) {
    val cpu: @Composable (Modifier) -> Unit = { modifier ->
        HistoryCard(
            title = "CPU",
            value = TelemetryFormat.percent(snapshot.cpu.usagePercent),
            samples = state.cpuHistory,
            lineColor = ArgusRoles.cpu,
            modifier = modifier,
        )
    }
    val memory: @Composable (Modifier) -> Unit = { modifier ->
        HistoryCard(
            title = "Memory",
            value = TelemetryFormat.percent(TelemetryFormat.memoryPercent(snapshot.memory)),
            samples = state.memoryHistory,
            lineColor = ArgusRoles.memory,
            modifier = modifier,
        )
    }
    if (sideBySide) {
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            cpu(Modifier.weight(1f))
            memory(Modifier.weight(1f))
        }
    } else {
        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            cpu(Modifier.fillMaxWidth())
            memory(Modifier.fillMaxWidth())
        }
    }
}

@Composable
private fun HistoryCard(
    title: String,
    value: String,
    samples: List<Float>,
    lineColor: Color,
    modifier: Modifier = Modifier,
) {
    val low = samples.minOrNull()?.toDouble()?.let(TelemetryFormat::percent)
    val high = samples.maxOrNull()?.toDouble()?.let(TelemetryFormat::percent)
    val summary = if (low != null && high != null) {
        "$title over the last ${samples.size} samples: now $value, lowest $low, highest $high"
    } else {
        "$title history, no samples yet"
    }
    Surface(color = MaterialTheme.colorScheme.surfaceContainer, shape = ArgusShapes.tile, modifier = modifier) {
        Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(ArgusSpacing.md)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    "$title history",
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.weight(1f),
                )
                Text(value, style = ArgusType.metricSecondary)
            }
            Sparkline(
                samples = samples,
                lineColor = lineColor,
                contentDescription = summary,
                capacity = HostDetailViewModel.HISTORY_CAPACITY,
            )
        }
    }
}

// --- Ports -------------------------------------------------------------------------------

@Composable
private fun PortsPlaceholder(text: String) {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        shape = MaterialTheme.shapes.large,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Text(
            text,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(16.dp),
        )
    }
}

/** A dense, calm row: standard shape, no motion (DESIGN.md §4.2). */
@OptIn(ExperimentalLayoutApi::class) // FlowRow
@Composable
private fun PortRow(
    entry: PortEntry,
    shape: Shape,
    showDivider: Boolean,
    canStop: Boolean,
    stopping: Boolean,
    confirming: Boolean,
    onStop: () -> Unit,
    onConfirmStop: () -> Unit,
    onCancelStop: () -> Unit,
) {
    Surface(color = MaterialTheme.colorScheme.surfaceContainerLow, shape = shape, modifier = Modifier.fillMaxWidth()) {
        Column {
            Row(
                modifier = Modifier.padding(
                    start = 16.dp,
                    end = 8.dp,
                    top = ArgusSpacing.md,
                    bottom = ArgusSpacing.md,
                ),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                        itemVerticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(TelemetryFormat.port(entry.port), style = ArgusType.monoLarge)
                        NeutralBadge(entry.transport.wireName, description = "Transport ${entry.transport.wireName}")
                        entry.project?.takeIf { it.isNotBlank() }?.let { project ->
                            NeutralBadge(project, description = "Project $project")
                        }
                    }
                    Text(
                        "${entry.processName} · ${TelemetryFormat.pid(entry.pid)}",
                        style = ArgusType.metricCaption,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                when {
                    stopping -> Box(
                        modifier = Modifier
                            .size(48.dp)
                            .semantics { contentDescription = "Stopping ${entry.processName}" },
                        contentAlignment = Alignment.Center,
                    ) { ActivityIndicator() }

                    canStop -> TextButton(
                        onClick = onStop,
                        colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                        modifier = Modifier.semantics {
                            contentDescription = "Stop ${entry.processName} on port ${entry.port}"
                        },
                    ) { Text("Stop") }
                }
            }
            // Destructive actions confirm inline and name the target (SYSTEM.md §4): no modal.
            if (confirming) {
                Column(
                    modifier = Modifier.padding(
                        start = ArgusSpacing.lg,
                        end = ArgusSpacing.lg,
                        bottom = ArgusSpacing.md,
                    ),
                    verticalArrangement = Arrangement.spacedBy(ArgusSpacing.xs),
                ) {
                    Text(
                        "Stop ${entry.processName} (pid ${entry.pid})?",
                        style = MaterialTheme.typography.bodyMedium,
                    )
                    Text(
                        "Listening on ${TelemetryFormat.port(entry.port)}. Unsaved work in that process may be lost.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(ArgusSpacing.sm)) {
                        TextButton(
                            onClick = onConfirmStop,
                            colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                        ) { Text("Stop") }
                        TextButton(onClick = onCancelStop) { Text("Cancel") }
                    }
                }
            }
            if (showDivider) HorizontalDivider(modifier = Modifier.padding(start = 16.dp))
        }
    }
}
