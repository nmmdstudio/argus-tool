package com.example.argus.mobile.ui.components

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.example.argus.mobile.data.NetworkRoute
import com.example.argus.mobile.data.SyncPermission
import com.example.argus.mobile.ui.TelemetryFormat
import com.example.argus.mobile.ui.theme.ArgusRadius
import com.example.argus.mobile.ui.theme.ArgusSizes
import com.example.argus.mobile.ui.theme.ArgusSpacing
import com.example.argus.mobile.ui.theme.ArgusTheme
import com.example.argus.mobile.ui.theme.ArgusType

/** Status levels for [StatusSquare] (SYSTEM.md §4: ok / warn / down / unknown). */
enum class StatusLevel { OK, WARN, BAD, NEUTRAL, UNKNOWN }

/**
 * Neutral tag: a hairline border and no fill (SYSTEM.md §4, Tag — "neutral only, no filled
 * coloured pills"). The text always carries the meaning; colour is never the only signal.
 */
@Composable
fun NeutralTag(
    text: String,
    modifier: Modifier = Modifier,
    description: String? = null,
) {
    Surface(
        color = Color.Transparent,
        contentColor = MaterialTheme.colorScheme.onSurfaceVariant,
        shape = RoundedCornerShape(ArgusRadius.sm),
        border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
        modifier = if (description != null) modifier.semantics { contentDescription = description } else modifier,
    ) {
        Text(
            text = text,
            style = ArgusType.badge,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(horizontal = ArgusSpacing.sm, vertical = ArgusSpacing.xs),
        )
    }
}

/** `LAN` or `Tailscale`, derived from the address the host is (or would be) reached on. */
@Composable
fun RouteBadge(routeLabel: String, modifier: Modifier = Modifier) {
    NeutralTag(
        text = routeLabel,
        modifier = modifier,
        description = if (routeLabel == NetworkRoute.TAILSCALE) "Route: Tailscale" else "Route: local network",
    )
}

/** `ro` or `rw`. */
@Composable
fun PermissionBadge(permission: SyncPermission, modifier: Modifier = Modifier) {
    NeutralTag(
        text = TelemetryFormat.permissionBadge(permission),
        modifier = modifier,
        description = "Permission: ${TelemetryFormat.permissionDescription(permission)}",
    )
}

/** Neutral tag for project names, transports, counts and similar labels. */
@Composable
fun NeutralBadge(text: String, modifier: Modifier = Modifier, description: String? = null) {
    NeutralTag(text = text, modifier = modifier, description = description)
}

/**
 * Status: a small square plus a word (SYSTEM.md §4, Status). The word carries the meaning and
 * the square reinforces it; [StatusLevel.UNKNOWN] is a hollow square. No glow, no pulse, never
 * colour alone.
 */
@Composable
fun StatusSquare(
    level: StatusLevel,
    word: String,
    modifier: Modifier = Modifier,
    squareSide: Dp = ArgusSizes.statusSquareSide,
) {
    val scheme = MaterialTheme.colorScheme
    val squareColor = when (level) {
        StatusLevel.OK -> ArgusTheme.colors.success
        StatusLevel.WARN -> ArgusTheme.colors.warning
        StatusLevel.BAD -> scheme.error
        StatusLevel.NEUTRAL, StatusLevel.UNKNOWN -> scheme.outline
    }
    Row(
        modifier = modifier.clearAndSetSemantics { contentDescription = word },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(ArgusSpacing.xs),
    ) {
        Box(
            modifier = Modifier
                .size(squareSide)
                .then(
                    if (level == StatusLevel.UNKNOWN) {
                        Modifier.border(1.dp, squareColor)
                    } else {
                        Modifier.background(squareColor)
                    },
                ),
        )
        Text(
            text = word,
            style = ArgusType.badge,
            color = scheme.onSurfaceVariant,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
