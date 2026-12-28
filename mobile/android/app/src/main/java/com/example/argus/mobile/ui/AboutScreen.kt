package com.example.argus.mobile.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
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
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.example.argus.mobile.BuildConfig
import com.example.argus.mobile.data.SyncConstants
import com.example.argus.mobile.ui.theme.ArgusType

@OptIn(ExperimentalMaterial3Api::class) // TopAppBar
@Composable
fun AboutScreen() {
    Scaffold(
        topBar = { TopAppBar(title = { Text("About") }) },
        contentWindowInsets = WindowInsets.safeDrawing,
    ) { innerPadding ->
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(
                start = 16.dp,
                end = 16.dp,
                top = innerPadding.calculateTopPadding() + 8.dp,
                bottom = innerPadding.calculateBottomPadding() + 16.dp,
            ),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            item {
                AboutCard(title = "Argus for Android") {
                    AboutRow("Version", BuildConfig.VERSION_NAME)
                    AboutRow("Sync protocol", "v${SyncConstants.PROTOCOL_VERSION}")
                    AboutRow("Default port", TelemetryFormat.port(SyncConstants.DEFAULT_PORT))
                }
            }
            item {
                AboutCard(title = "Viewer only") {
                    AboutText(
                        "This app shows live telemetry and listening ports from desktops running Argus " +
                            "Host Mode. It never collects metrics from this phone.",
                    )
                }
            }
            item {
                AboutCard(title = "How the connection is secured") {
                    AboutText(
                        "Each host is identified by the SHA-256 fingerprint of its certificate, captured " +
                            "when you pair. The app refuses any host presenting a different certificate, " +
                            "before anything is sent.",
                    )
                    AboutText(
                        "Pairing tokens are encrypted with a key held in the Android Keystore and are " +
                            "excluded from backups and device transfers.",
                    )
                    AboutText(
                        "Pairings are read-only unless the host allows remote stop. Stopping a process " +
                            "always asks for confirmation first.",
                    )
                }
            }
        }
    }
}

@Composable
private fun AboutCard(title: String, content: @Composable () -> Unit) {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        shape = MaterialTheme.shapes.large,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            content()
        }
    }
}

@Composable
private fun AboutRow(label: String, value: String) {
    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
        Text(label, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(value, style = ArgusType.mono)
    }
}

@Composable
private fun AboutText(text: String) {
    Text(text, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
}
