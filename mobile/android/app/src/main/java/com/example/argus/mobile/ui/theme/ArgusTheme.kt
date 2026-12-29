package com.example.argus.mobile.ui.theme

import android.os.Build
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialExpressiveTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MotionScheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

// The ONE theme file for Android (SYSTEM.md §7: "Each platform must have exactly one theme
// file"). Everything the UI needs is defined here: colour schemes, extended semantic roles,
// Activity Monitor metric hues, the spacing and radius scales, type styles, motion specs,
// shapes and the loading indicators. Views reference these tokens; they never contain a hex
// literal, a raw font size or an off-scale spacing value.
//
// Material 3 Expressive is the theme root: dynamic colour on Android 12+, the Expressive motion
// scheme, and solid tonal surfaces everywhere (no blur, glass or gradients). APIs that are
// still experimental are opted into in this file only, so a signature change in a later
// release stays a local fix.

// --- Colour schemes (the only file in the app with colour literals) ------------------------

/** Static scheme used below Android 12, where dynamic colour is not available. Blue seed. */
internal val ArgusLightColorScheme: ColorScheme = lightColorScheme(
    primary = Color(0xFF415F91),
    onPrimary = Color(0xFFFFFFFF),
    primaryContainer = Color(0xFFD6E3FF),
    onPrimaryContainer = Color(0xFF284777),
    inversePrimary = Color(0xFFAAC7FF),
    secondary = Color(0xFF565F71),
    onSecondary = Color(0xFFFFFFFF),
    secondaryContainer = Color(0xFFDAE2F9),
    onSecondaryContainer = Color(0xFF3E4759),
    tertiary = Color(0xFF705575),
    onTertiary = Color(0xFFFFFFFF),
    tertiaryContainer = Color(0xFFFAD8FD),
    onTertiaryContainer = Color(0xFF573E5C),
    error = Color(0xFFBA1A1A),
    onError = Color(0xFFFFFFFF),
    errorContainer = Color(0xFFFFDAD6),
    onErrorContainer = Color(0xFF93000A),
    background = Color(0xFFF9F9FF),
    onBackground = Color(0xFF191C20),
    surface = Color(0xFFF9F9FF),
    onSurface = Color(0xFF191C20),
    surfaceVariant = Color(0xFFE0E2EC),
    onSurfaceVariant = Color(0xFF44474E),
    outline = Color(0xFF74777F),
    outlineVariant = Color(0xFFC4C6D0),
    scrim = Color(0xFF000000),
    inverseSurface = Color(0xFF2E3036),
    inverseOnSurface = Color(0xFFF0F0F7),
    surfaceDim = Color(0xFFD9D9E0),
    surfaceBright = Color(0xFFF9F9FF),
    surfaceContainerLowest = Color(0xFFFFFFFF),
    surfaceContainerLow = Color(0xFFF3F3FA),
    surfaceContainer = Color(0xFFEDEDF4),
    surfaceContainerHigh = Color(0xFFE7E8EE),
    surfaceContainerHighest = Color(0xFFE2E2E9),
)

internal val ArgusDarkColorScheme: ColorScheme = darkColorScheme(
    primary = Color(0xFFAAC7FF),
    onPrimary = Color(0xFF0A305F),
    primaryContainer = Color(0xFF284777),
    onPrimaryContainer = Color(0xFFD6E3FF),
    inversePrimary = Color(0xFF415F91),
    secondary = Color(0xFFBEC6DC),
    onSecondary = Color(0xFF283141),
    secondaryContainer = Color(0xFF3E4759),
    onSecondaryContainer = Color(0xFFDAE2F9),
    tertiary = Color(0xFFDDBCE0),
    onTertiary = Color(0xFF3F2844),
    tertiaryContainer = Color(0xFF573E5C),
    onTertiaryContainer = Color(0xFFFAD8FD),
    error = Color(0xFFFFB4AB),
    onError = Color(0xFF690005),
    errorContainer = Color(0xFF93000A),
    onErrorContainer = Color(0xFFFFDAD6),
    background = Color(0xFF111318),
    onBackground = Color(0xFFE2E2E9),
    surface = Color(0xFF111318),
    onSurface = Color(0xFFE2E2E9),
    surfaceVariant = Color(0xFF44474E),
    onSurfaceVariant = Color(0xFFC4C6D0),
    outline = Color(0xFF8E9099),
    outlineVariant = Color(0xFF44474E),
    scrim = Color(0xFF000000),
    inverseSurface = Color(0xFFE2E2E9),
    inverseOnSurface = Color(0xFF2E3036),
    surfaceDim = Color(0xFF111318),
    surfaceBright = Color(0xFF37393E),
    surfaceContainerLowest = Color(0xFF0C0E13),
    surfaceContainerLow = Color(0xFF191C20),
    surfaceContainer = Color(0xFF1D2024),
    surfaceContainerHigh = Color(0xFF282A2F),
    surfaceContainerHighest = Color(0xFF33353A),
)

/**
 * Semantic roles Material 3 has no slot for. These stay fixed under dynamic colour on purpose:
 * "warning" must look like a warning whatever the wallpaper is.
 */
@Immutable
data class ArgusExtendedColors(
    val success: Color,
    val warning: Color,
    val warningContainer: Color,
    val onWarningContainer: Color,
)

internal val ArgusLightExtendedColors = ArgusExtendedColors(
    success = Color(0xFF2D6A38),
    warning = Color(0xFF7A5800),
    warningContainer = Color(0xFFFFDEA6),
    onWarningContainer = Color(0xFF5C4200),
)

internal val ArgusDarkExtendedColors = ArgusExtendedColors(
    success = Color(0xFF95D69A),
    warning = Color(0xFFF5BE48),
    warningContainer = Color(0xFF5C4200),
    onWarningContainer = Color(0xFFFFDEA6),
)

/**
 * Activity Monitor metric hues (SYSTEM.md v3): CPU blue, memory green, GPU purple, network
 * teal, temperature orange. Fixed under dynamic colour so a metric keeps its conventional hue
 * whatever the wallpaper is. Used on sparklines and icons ONLY, never on value text.
 */
@Immutable
data class ArgusMetricHues(
    val cpu: Color,
    val memory: Color,
    val gpu: Color,
    val network: Color,
    val temperature: Color,
)

internal val ArgusLightMetricHues = ArgusMetricHues(
    cpu = Color(0xFF0B57D0),
    memory = Color(0xFF2D6A38),
    gpu = Color(0xFF705575),
    network = Color(0xFF006A69),
    temperature = Color(0xFF9A4500),
)

internal val ArgusDarkMetricHues = ArgusMetricHues(
    cpu = Color(0xFFA8C7FA),
    memory = Color(0xFF95D69A),
    gpu = Color(0xFFDDBCE0),
    network = Color(0xFF4CDAD8),
    temperature = Color(0xFFFFB59B),
)

// --- Theme root ----------------------------------------------------------------------------

private val LocalArgusExtendedColors = staticCompositionLocalOf { ArgusLightExtendedColors }
private val LocalArgusMetricHues = staticCompositionLocalOf { ArgusLightMetricHues }

/**
 * Whether telemetry on screen is live. When false, metric accents resolve to a neutral role:
 * stale values lose their colour but stay fully legible (DESIGN.md §1.1, "Stale is not live").
 */
val LocalTelemetryLive = staticCompositionLocalOf { true }

/**
 * Argus theme: Material 3 Expressive with dynamic colour on Android 12+ and a static blue scheme
 * below that. Shapes and typography are the Material defaults; motion is the Expressive scheme.
 * All surfaces are solid tonal surfaces; there is no blur or translucency anywhere in the app.
 */
@Composable
fun ArgusTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    dynamicColor: Boolean = true,
    content: @Composable () -> Unit,
) {
    val colorScheme = when {
        dynamicColor && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S -> {
            val context = LocalContext.current
            if (darkTheme) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
        }
        darkTheme -> ArgusDarkColorScheme
        else -> ArgusLightColorScheme
    }
    val extendedColors = if (darkTheme) ArgusDarkExtendedColors else ArgusLightExtendedColors
    val metricHues = if (darkTheme) ArgusDarkMetricHues else ArgusLightMetricHues

    CompositionLocalProvider(
        LocalArgusExtendedColors provides extendedColors,
        LocalArgusMetricHues provides metricHues,
    ) {
        MaterialExpressiveTheme(
            colorScheme = colorScheme,
            motionScheme = MotionScheme.expressive(),
            content = content,
        )
    }
}

object ArgusTheme {
    /** Extended colour roles (`success`, `warning`). */
    val colors: ArgusExtendedColors
        @Composable @ReadOnlyComposable
        get() = LocalArgusExtendedColors.current

    /** Activity Monitor metric hues: sparklines and icons only, never value text. */
    val metricHues: ArgusMetricHues
        @Composable @ReadOnlyComposable
        get() = LocalArgusMetricHues.current
}

// --- Scales (SYSTEM.md §2.4) ---------------------------------------------------------------

/** Space scale: 4, 8, 12, 16, 24, 32, 48. Nothing else. */
object ArgusSpacing {
    val xs = 4.dp
    val sm = 8.dp
    val md = 12.dp
    val lg = 16.dp
    val xl = 24.dp
    val xxl = 32.dp
    val xxxl = 48.dp
}

/** Corner radii: sm 4 (inputs, tags), md 8 (panels), lg 12 (mobile sheets). */
object ArgusRadius {
    val sm = 4.dp
    val md = 8.dp
    val lg = 12.dp
}

/** Component sizes fixed by SYSTEM.md that are not on the spacing scale. */
object ArgusSizes {
    /** The status square side (SYSTEM.md §4, Status: "6 px square + word"). */
    val statusSquareSide = 6.dp
}

/** Data density preference (SYSTEM.md §6). Calm is the default; never changes type sizes. */
enum class DataDensity { CALM, DENSE }

// --- Semantic roles ------------------------------------------------------------------------

/** A container colour with the content colour that is legible on it. */
data class BadgeColors(val container: Color, val content: Color)

/**
 * The one place semantic roles are resolved to colours on Android. Composables ask for a role;
 * they never pick a colour themselves.
 */
object ArgusRoles {
    /** Warm at 70 °C, critical at 90 °C (DESIGN.md §1.3, "Thresholds are tokens too"). */
    const val THERMAL_WARM_CELSIUS = 70.0
    const val THERMAL_CRITICAL_CELSIUS = 90.0

    val neutral: Color
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.colorScheme.onSurfaceVariant

    // Metric hues (Activity Monitor convention): sparklines and icons only, never value text.

    val cpu: Color
        @Composable @ReadOnlyComposable
        get() = ArgusTheme.metricHues.cpu.liveOrNeutral()

    val memory: Color
        @Composable @ReadOnlyComposable
        get() = ArgusTheme.metricHues.memory.liveOrNeutral()

    val gpu: Color
        @Composable @ReadOnlyComposable
        get() = ArgusTheme.metricHues.gpu.liveOrNeutral()

    val network: Color
        @Composable @ReadOnlyComposable
        get() = ArgusTheme.metricHues.network.liveOrNeutral()

    val temperature: Color
        @Composable @ReadOnlyComposable
        get() = ArgusTheme.metricHues.temperature.liveOrNeutral()

    /** Threshold alert banner: the caution role, or the error role once a condition is critical. */
    @Composable
    @ReadOnlyComposable
    fun alertBanner(critical: Boolean): BadgeColors = if (critical) {
        BadgeColors(MaterialTheme.colorScheme.errorContainer, MaterialTheme.colorScheme.onErrorContainer)
    } else {
        BadgeColors(ArgusTheme.colors.warningContainer, ArgusTheme.colors.onWarningContainer)
    }

    @Composable
    @ReadOnlyComposable
    private fun Color.liveOrNeutral(): Color =
        if (LocalTelemetryLive.current) this else MaterialTheme.colorScheme.onSurfaceVariant
}

// --- Type ----------------------------------------------------------------------------------

/** Tabular (fixed-width) digits, so live values do not jitter as they update (DESIGN.md §1.2). */
fun TextStyle.tabularNumerals(): TextStyle = copy(fontFeatureSettings = "tnum")

/** Text styles for telemetry. Every style that renders a number goes through here. */
object ArgusType {
    /** The live value of the hero KPI tile: the largest text on the screen. */
    val heroValue: TextStyle
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.typography.displaySmall.copy(fontWeight = FontWeight.SemiBold).tabularNumerals()

    /** The live value of a regular KPI tile. */
    val metricValue: TextStyle
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.typography.titleLarge.copy(fontWeight = FontWeight.SemiBold).tabularNumerals()

    /** Secondary live values (rates, totals, sensor rows). */
    val metricSecondary: TextStyle
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.typography.titleMedium.tabularNumerals()

    /** Small numeric captions (PIDs, sample counts). */
    val metricCaption: TextStyle
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.typography.bodySmall.tabularNumerals()

    /** Ports, addresses and fingerprints: monospaced and tabular. */
    val mono: TextStyle
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace).tabularNumerals()

    val monoLarge: TextStyle
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.typography.titleMedium.copy(
            fontFamily = FontFamily.Monospace,
            fontWeight = FontWeight.Medium,
        ).tabularNumerals()

    /** Tags and status words. */
    val badge: TextStyle
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.typography.labelMedium.tabularNumerals()
}

// --- Motion (from the theme's Expressive MotionScheme) --------------------------------------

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
    fun <T> defaultSpatial() = MaterialTheme.motionScheme.defaultSpatialSpec<T>()

    @Composable
    @ReadOnlyComposable
    fun <T> fastSpatial() = MaterialTheme.motionScheme.fastSpatialSpec<T>()

    @Composable
    @ReadOnlyComposable
    fun <T> defaultEffects() = MaterialTheme.motionScheme.defaultEffectsSpec<T>()

    @Composable
    @ReadOnlyComposable
    fun <T> fastEffects() = MaterialTheme.motionScheme.fastEffectsSpec<T>()
}

// --- Shapes ---------------------------------------------------------------------------------

/**
 * Shape tokens. Expressive (larger) corners are reserved for the hero KPI tile, the connection
 * status and primary actions; dense telemetry keeps standard M3 shapes (DESIGN.md §4.2).
 * Panels use the platform's own M3 shape tokens; [ArgusRadius] covers custom radii (tags).
 */
object ArgusShapes {
    /** Expressive `largeIncreased` corner: status cards, banners and the connection status. */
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
}

// --- Loading indicators ---------------------------------------------------------------------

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
