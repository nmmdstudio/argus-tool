package com.example.argus.mobile.ui.theme

import androidx.compose.animation.core.FiniteAnimationSpec
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

// Everything "Expressive" the app uses goes through this file (DESIGN.md §4.2).
//
// Material3 1.5.0 exposes Material 3 Expressive publicly:
//
//  - Theme: `MaterialExpressiveTheme` is the theme root (ArgusTheme.kt) with
//    `MotionScheme.expressive()`, so Material components animate with the expressive springs.
//  - Motion: `ArgusMotion` reads the theme's `MotionScheme` for the app's own state changes.
//  - Shape: `ArgusShapes` maps the status card and the hero tile to the theme's increased
//    corners (`largeIncreased`, `extraLargeIncreased`).
//  - Loading: `ConnectingIndicator` wraps the Expressive `LoadingIndicator`.
//
// APIs that are still experimental in 1.5.0 are opted into here and in ArgusTheme.kt only, so
// a signature change in a later release stays a local fix.

/**
 * Motion for the app's own animations, taken from the theme's Expressive `MotionScheme`: spatial
 * specs (position, size) overshoot slightly, effects specs (colour, alpha) never bounce.
 *
 * Used only for state changes and primary actions, never for values that update every second
 * (DESIGN.md §4.2). The specs honour the system animator duration scale, so they snap when
 * animations are turned off.
 */
object ArgusMotion {
    @Composable
    @ReadOnlyComposable
    fun <T> defaultSpatial(): FiniteAnimationSpec<T> = MaterialTheme.motionScheme.defaultSpatialSpec()

    @Composable
    @ReadOnlyComposable
    fun <T> fastSpatial(): FiniteAnimationSpec<T> = MaterialTheme.motionScheme.fastSpatialSpec()

    @Composable
    @ReadOnlyComposable
    fun <T> defaultEffects(): FiniteAnimationSpec<T> = MaterialTheme.motionScheme.defaultEffectsSpec()

    @Composable
    @ReadOnlyComposable
    fun <T> fastEffects(): FiniteAnimationSpec<T> = MaterialTheme.motionScheme.fastEffectsSpec()
}

/**
 * Shape tokens. Expressive (larger) corners are reserved for the hero KPI tile, the connection
 * status and primary actions; dense telemetry keeps standard M3 shapes (DESIGN.md §4.2).
 */
object ArgusShapes {
    /** Expressive `largeIncreased` corner: status cards, banners and the connection pill. */
    val statusCard: Shape
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.shapes.largeIncreased

    /** Expressive `extraLargeIncreased` corner: the hero KPI tile. */
    val heroTile: Shape
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.shapes.extraLargeIncreased

    /** Standard M3 `large` corner for the other KPI tiles and grouped lists. */
    val tile: Shape
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.shapes.large

    /** Fully rounded: connection pill and badges. */
    val pill: Shape = RoundedCornerShape(percent = 50)
}

/**
 * The Expressive `LoadingIndicator` (a morphing shape) for the short, bounded wait while a
 * connection is being established. This is the only place the experimental API is called.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class) // LoadingIndicator
@Composable
fun ConnectingIndicator(modifier: Modifier = Modifier, size: Dp = 24.dp) {
    LoadingIndicator(
        modifier = modifier.size(size),
        color = MaterialTheme.colorScheme.primary,
    )
}

/**
 * Standard M3 circular indicator for open-ended or in-row activity (browsing for hosts, a stop
 * request in flight), where a morphing shape would draw more attention than the wait deserves.
 */
@Composable
fun ActivityIndicator(modifier: Modifier = Modifier, size: Dp = 20.dp) {
    CircularProgressIndicator(
        modifier = modifier.size(size),
        strokeWidth = 2.5.dp,
        color = MaterialTheme.colorScheme.primary,
        trackColor = MaterialTheme.colorScheme.surfaceContainerHighest,
    )
}
