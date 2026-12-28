package com.example.argus.mobile.ui

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.SystemClock
import android.provider.Settings
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LifecycleResumeEffect

class RuntimePermissionState(
    val granted: Boolean,
    /** False once Android no longer shows the permission dialog; system settings is the way then. */
    val canAskAgain: Boolean,
    /** Shows the system permission dialog, or opens the app's settings page when it cannot. */
    val request: () -> Unit,
)

/**
 * Tracks one runtime permission, including a grant made in system settings while the app was
 * away, and works out when Android has stopped showing the dialog (after repeated denials), so
 * the caller can offer system settings instead of a button that does nothing.
 *
 * @param required false when the permission does not exist on this Android version; the state
 *   then always reports granted.
 */
@Composable
fun rememberRuntimePermission(permission: String, required: Boolean = true): RuntimePermissionState {
    val context = LocalContext.current
    val activity = LocalActivity.current

    fun isGranted(): Boolean =
        !required || ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED

    fun showsRationale(): Boolean =
        activity != null && ActivityCompat.shouldShowRequestPermissionRationale(activity, permission)

    var granted by remember { mutableStateOf(isGranted()) }
    var deniedBefore by rememberSaveable { mutableStateOf(false) }
    var permanentlyDenied by rememberSaveable { mutableStateOf(false) }
    val pending = remember { PendingRequest() }

    val launcher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { result ->
        granted = result
        if (result) {
            permanentlyDenied = false
            return@rememberLauncherForActivityResult
        }
        // An answer this fast was not given by a person: Android denied without showing the dialog.
        val answeredBySystem = SystemClock.elapsedRealtime() - pending.launchedAt < AUTO_DENY_MILLIS
        // Android reports "show a rationale" after a first denial and stops once it will not ask
        // again. A dialog that was merely dismissed leaves that answer unchanged.
        val blocked = !showsRationale() && (pending.rationaleBefore || deniedBefore || answeredBySystem)
        deniedBefore = true
        permanentlyDenied = blocked
        // The tap produced no dialog, so take the user where the permission can be changed.
        if (blocked && answeredBySystem) context.openAppSettings()
    }

    LifecycleResumeEffect(permission) {
        granted = isGranted()
        if (granted) permanentlyDenied = false
        onPauseOrDispose { }
    }

    return RuntimePermissionState(
        granted = granted,
        canAskAgain = !permanentlyDenied,
        request = {
            if (permanentlyDenied) {
                context.openAppSettings()
            } else {
                pending.rationaleBefore = showsRationale()
                pending.launchedAt = SystemClock.elapsedRealtime()
                launcher.launch(permission)
            }
        },
    )
}

private class PendingRequest {
    var launchedAt = 0L
    var rationaleBefore = false
}

private const val AUTO_DENY_MILLIS = 400L

internal fun Context.openAppSettings() {
    val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null))
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    try {
        startActivity(intent)
    } catch (_: ActivityNotFoundException) {
        // No settings activity on this device; nothing more can be offered here.
    }
}
