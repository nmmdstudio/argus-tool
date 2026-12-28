package com.example.argus.mobile.ui.theme

import android.os.Build
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialExpressiveTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MotionScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import com.example.argus.mobile.data.MemoryPressure
import com.example.argus.mobile.data.NetworkRoute
import com.example.argus.mobile.data.SyncPermission

private val LocalArgusExtendedColors = staticCompositionLocalOf { ArgusLightExtendedColors }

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

    CompositionLocalProvider(LocalArgusExtendedColors provides extendedColors) {
        MaterialExpressiveTheme(
            colorScheme = colorScheme,
            motionScheme = MotionScheme.expressive(),
            content = content,
        )
    }
}

object ArgusTheme {
    /** Extended colour roles (`success`, `warning`, `download`, `upload`). */
    val colors: ArgusExtendedColors
        @Composable @ReadOnlyComposable
        get() = LocalArgusExtendedColors.current
}

/** A container colour with the content colour that is legible on it. */
data class BadgeColors(val container: Color, val content: Color)

/**
 * The one place semantic roles from DESIGN.md §1.3 are resolved to colours on Android.
 * Composables ask for a role; they never pick a colour themselves.
 */
object ArgusRoles {
    /** Warm at 70 °C, critical at 90 °C (DESIGN.md §1.3, "Thresholds are tokens too"). */
    const val THERMAL_WARM_CELSIUS = 70.0
    const val THERMAL_CRITICAL_CELSIUS = 90.0

    val neutral: Color
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.colorScheme.onSurfaceVariant

    val cpu: Color
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.colorScheme.primary.liveOrNeutral()

    val download: Color
        @Composable @ReadOnlyComposable
        get() = ArgusTheme.colors.download.liveOrNeutral()

    val upload: Color
        @Composable @ReadOnlyComposable
        get() = ArgusTheme.colors.upload.liveOrNeutral()

    @Composable
    @ReadOnlyComposable
    fun pressure(pressure: MemoryPressure): Color = when (pressure) {
        MemoryPressure.NOMINAL -> ArgusTheme.colors.success
        MemoryPressure.WARNING -> ArgusTheme.colors.warning
        MemoryPressure.CRITICAL -> MaterialTheme.colorScheme.error
    }.liveOrNeutral()

    @Composable
    @ReadOnlyComposable
    fun thermal(celsius: Double): Color = when {
        celsius >= THERMAL_CRITICAL_CELSIUS -> MaterialTheme.colorScheme.error
        celsius >= THERMAL_WARM_CELSIUS -> ArgusTheme.colors.warning
        else -> MaterialTheme.colorScheme.onSurfaceVariant
    }.liveOrNeutral()

    @Composable
    @ReadOnlyComposable
    fun pressureBadge(pressure: MemoryPressure): BadgeColors {
        if (!LocalTelemetryLive.current) return neutralBadge()
        val scheme = MaterialTheme.colorScheme
        val extended = ArgusTheme.colors
        return when (pressure) {
            MemoryPressure.NOMINAL -> BadgeColors(extended.successContainer, extended.onSuccessContainer)
            MemoryPressure.WARNING -> BadgeColors(extended.warningContainer, extended.onWarningContainer)
            MemoryPressure.CRITICAL -> BadgeColors(scheme.errorContainer, scheme.onErrorContainer)
        }
    }

    /** `LAN` uses the secondary role, `Tailscale` the tertiary role. */
    @Composable
    @ReadOnlyComposable
    fun routeBadge(routeLabel: String): BadgeColors {
        val scheme = MaterialTheme.colorScheme
        return if (routeLabel == NetworkRoute.TAILSCALE) {
            BadgeColors(scheme.tertiaryContainer, scheme.onTertiaryContainer)
        } else {
            BadgeColors(scheme.secondaryContainer, scheme.onSecondaryContainer)
        }
    }

    /** `RO` is the quiet, safe default; `RW` carries the caution role. */
    @Composable
    @ReadOnlyComposable
    fun permissionBadge(permission: SyncPermission): BadgeColors = when (permission) {
        SyncPermission.RO -> neutralBadge()
        SyncPermission.RW -> BadgeColors(ArgusTheme.colors.warningContainer, ArgusTheme.colors.onWarningContainer)
    }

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
    fun neutralBadge(): BadgeColors = BadgeColors(
        MaterialTheme.colorScheme.surfaceContainerHighest,
        MaterialTheme.colorScheme.onSurfaceVariant,
    )

    @Composable
    @ReadOnlyComposable
    private fun Color.liveOrNeutral(): Color =
        if (LocalTelemetryLive.current) this else MaterialTheme.colorScheme.onSurfaceVariant
}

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

    val badge: TextStyle
        @Composable @ReadOnlyComposable
        get() = MaterialTheme.typography.labelMedium.tabularNumerals()
}
