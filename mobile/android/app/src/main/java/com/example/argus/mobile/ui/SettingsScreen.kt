package com.example.argus.mobile.ui

import android.content.Context
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.example.argus.mobile.ArgusApplication
import com.example.argus.mobile.BuildConfig
import com.example.argus.mobile.data.SyncConstants
import com.example.argus.mobile.ui.theme.ArgusSpacing
import com.example.argus.mobile.ui.theme.ArgusType
import com.example.argus.mobile.ui.theme.DataDensity

private const val DENSITY_PREFS = "argus_ui"
private const val DENSITY_KEY = "argus_ui_density"

private fun DataDensity.label(): String = when (this) {
    DataDensity.CALM -> "Calm"
    DataDensity.DENSE -> "Dense"
}

private fun readDensity(context: Context): DataDensity {
    val stored = context.getSharedPreferences(DENSITY_PREFS, Context.MODE_PRIVATE)
        .getString(DENSITY_KEY, null)
    return runCatching { DataDensity.valueOf(stored ?: "") }.getOrDefault(DataDensity.CALM)
}

private fun writeDensity(context: Context, density: DataDensity) {
    context.getSharedPreferences(DENSITY_PREFS, Context.MODE_PRIVATE)
        .edit()
        .putString(DENSITY_KEY, density.name)
        .apply()
}

/**
 * Settings tab (SYSTEM.md §3.3): the Calm/Dense density selector (§6), the paired host count,
 * the offline privacy note, and version/About. The density choice is stored in SharedPreferences
 * under the same key the iOS app uses; no screen reads it yet — wiring it into layouts is a
 * follow-up.
 */
@OptIn(ExperimentalMaterial3Api::class) // TopAppBar, SegmentedButton
@Composable
fun SettingsScreen() {
    val context = LocalContext.current
    // Process-wide singletons live on the Application (no DI framework in this app).
    val app = context.applicationContext as ArgusApplication
    val pairedHosts by app.hostStore.hosts.collectAsStateWithLifecycle()
    var density by remember { mutableStateOf(readDensity(context)) }

    Scaffold(
        topBar = { TopAppBar(title = { Text("Settings") }) },
        contentWindowInsets = WindowInsets.safeDrawing,
    ) { innerPadding ->
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(
                start = ArgusSpacing.lg,
                end = ArgusSpacing.lg,
                top = innerPadding.calculateTopPadding() + ArgusSpacing.sm,
                bottom = innerPadding.calculateBottomPadding() + ArgusSpacing.lg,
            ),
            verticalArrangement = Arrangement.spacedBy(ArgusSpacing.md),
        ) {
            item {
                SettingsCard(title = "Appearance") {
                    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                        DataDensity.entries.forEachIndexed { index, option ->
                            SegmentedButton(
                                selected = density == option,
                                onClick = {
                                    density = option
                                    writeDensity(context, option)
                                },
                                shape = SegmentedButtonDefaults.itemShape(
                                    index = index,
                                    count = DataDensity.entries.size,
                                ),
                                label = { Text(option.label()) },
                            )
                        }
                    }
                    SettingsText("Calm is the default. Dense tightens rows and shows more columns.")
                }
            }
            item {
                SettingsCard(title = "Pairing") {
                    SettingsRow(label = "Paired Macs", value = pairedHosts.size.toString())
                }
            }
            item {
                SettingsCard(title = "Privacy") {
                    SettingsText(
                        "Argus is offline-first. Telemetry stays on your Mac and your local " +
                            "network — nothing leaves your devices unless you opt in.",
                    )
                }
            }
            item {
                SettingsCard(title = "About") {
                    SettingsRow(label = "Version", value = BuildConfig.VERSION_NAME)
                    SettingsRow(label = "Sync protocol", value = "v${SyncConstants.PROTOCOL_VERSION}")
                    // Mono is reserved for ports, PIDs, IPs, hashes and quant names (SYSTEM.md v3).
                    SettingsRow(
                        label = "Default port",
                        value = TelemetryFormat.port(SyncConstants.DEFAULT_PORT),
                        mono = true,
                    )
                }
            }
            item {
                SettingsCard(title = "Viewer only") {
                    SettingsText(
                        "This app shows live telemetry and listening ports from desktops running " +
                            "Argus Host Mode. It never collects metrics from this phone.",
                    )
                }
            }
            item {
                SettingsCard(title = "How the connection is secured") {
                    SettingsText(
                        "Each host is identified by the SHA-256 fingerprint of its certificate, " +
                            "captured when you pair. The app refuses any host presenting a different " +
                            "certificate, before anything is sent.",
                    )
                    SettingsText(
                        "Pairing tokens are encrypted with a key held in the Android Keystore and " +
                            "are excluded from backups and device transfers.",
                    )
                    SettingsText(
                        "Pairings are read-only unless the host allows remote stop. Stopping a " +
                            "process always asks for confirmation first.",
                    )
                }
            }
        }
    }
}

@Composable
private fun SettingsCard(title: String, content: @Composable ColumnScope.() -> Unit) {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        shape = MaterialTheme.shapes.large,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(ArgusSpacing.lg),
            verticalArrangement = Arrangement.spacedBy(ArgusSpacing.sm),
        ) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            content()
        }
    }
}

@Composable
private fun SettingsRow(label: String, value: String, mono: Boolean = false) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(label, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(
            value,
            style = if (mono) {
                ArgusType.mono
            } else {
                MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum")
            },
        )
    }
}

@Composable
private fun SettingsText(text: String) {
    Text(text, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
}
