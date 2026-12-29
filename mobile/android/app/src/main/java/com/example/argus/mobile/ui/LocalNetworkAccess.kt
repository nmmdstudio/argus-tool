package com.example.argus.mobile.ui

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import com.example.argus.mobile.ui.theme.ArgusShapes
import com.example.argus.mobile.ui.theme.ArgusSpacing

/**
 * Local network access. From Android 17 (API 37), an app that targets API 37 cannot browse
 * with mDNS or open a socket to a LAN address until the user grants `ACCESS_LOCAL_NETWORK`;
 * without it, discovery finds nothing and connections fail. Older Android versions have no such permission and
 * always count as granted.
 */
object LocalNetworkAccess {
    private const val ENFORCED_FROM_API = 37

    /** `Manifest.permission.ACCESS_LOCAL_NETWORK`, added in API 37. Only used when [isEnforced]. */
    const val PERMISSION = "android.permission.ACCESS_LOCAL_NETWORK"

    val isEnforced: Boolean get() = Build.VERSION.SDK_INT >= ENFORCED_FROM_API

    fun isGranted(context: Context): Boolean =
        !isEnforced || ContextCompat.checkSelfPermission(context, PERMISSION) == PackageManager.PERMISSION_GRANTED
}

/** Local network access as a runtime permission; always granted where it is not enforced. */
@Composable
fun rememberLocalNetworkAccess(): RuntimePermissionState =
    rememberRuntimePermission(LocalNetworkAccess.PERMISSION, required = LocalNetworkAccess.isEnforced)

/** Explains why local network access is needed and offers the next step. */
@Composable
fun LocalNetworkNotice(access: RuntimePermissionState, body: String, modifier: Modifier = Modifier) {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainer,
        shape = ArgusShapes.statusCard,
        modifier = modifier.fillMaxWidth(),
    ) {
        Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(ArgusSpacing.sm)) {
            Text("Local network access needed", style = MaterialTheme.typography.titleMedium)
            Text(
                if (access.canAskAgain) {
                    body
                } else {
                    "Local network access is turned off for Argus. Allow \"Nearby devices\" in system settings."
                },
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(ArgusSpacing.xs))
            FilledTonalButton(onClick = access.request) {
                Text(if (access.canAskAgain) "Allow access" else "Open settings")
            }
        }
    }
}
