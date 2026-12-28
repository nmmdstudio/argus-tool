package com.example.argus.mobile.ui.components

import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.example.argus.mobile.data.MemoryPressure
import com.example.argus.mobile.data.NetworkRoute
import com.example.argus.mobile.data.SyncPermission
import com.example.argus.mobile.ui.TelemetryFormat
import com.example.argus.mobile.ui.theme.ArgusRoles
import com.example.argus.mobile.ui.theme.ArgusShapes
import com.example.argus.mobile.ui.theme.ArgusType
import com.example.argus.mobile.ui.theme.BadgeColors

/**
 * Small text badge on a solid tonal container. Badges always carry text, so colour is never the
 * only signal (DESIGN.md §1.3).
 */
@Composable
fun LabelBadge(
    text: String,
    colors: BadgeColors,
    modifier: Modifier = Modifier,
    description: String? = null,
) {
    Surface(
        color = colors.container,
        contentColor = colors.content,
        shape = ArgusShapes.pill,
        modifier = if (description != null) modifier.semantics { contentDescription = description } else modifier,
    ) {
        Text(
            text = text,
            style = ArgusType.badge,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp),
        )
    }
}

/** `LAN` or `Tailscale`, derived from the address the host is (or would be) reached on. */
@Composable
fun RouteBadge(routeLabel: String, modifier: Modifier = Modifier) {
    LabelBadge(
        text = routeLabel,
        colors = ArgusRoles.routeBadge(routeLabel),
        modifier = modifier,
        description = if (routeLabel == NetworkRoute.TAILSCALE) "Route: Tailscale" else "Route: local network",
    )
}

/** `RO` or `RW`. */
@Composable
fun PermissionBadge(permission: SyncPermission, modifier: Modifier = Modifier) {
    LabelBadge(
        text = TelemetryFormat.permissionBadge(permission),
        colors = ArgusRoles.permissionBadge(permission),
        modifier = modifier,
        description = "Permission: ${TelemetryFormat.permissionDescription(permission)}",
    )
}

/** `Normal`, `Warning` or `Critical`, as reported by the host. */
@Composable
fun PressureBadge(pressure: MemoryPressure, modifier: Modifier = Modifier) {
    val label = TelemetryFormat.pressureLabel(pressure)
    LabelBadge(
        text = label,
        colors = ArgusRoles.pressureBadge(pressure),
        modifier = modifier,
        description = "Memory pressure $label",
    )
}

/** Neutral badge for project names, transports and similar labels. */
@Composable
fun NeutralBadge(text: String, modifier: Modifier = Modifier, description: String? = null) {
    LabelBadge(text = text, colors = ArgusRoles.neutralBadge(), modifier = modifier, description = description)
}
