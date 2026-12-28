package com.example.argus.mobile.ui

import com.example.argus.mobile.data.MemoryPressure
import com.example.argus.mobile.data.SystemSnapshot
import com.example.argus.mobile.ui.theme.ArgusRoles
import java.util.Locale

/** A threshold condition on a host that deserves the user's attention. */
data class TelemetryAlert(
    val kind: Kind,
    /** True once the condition is critical rather than a caution. */
    val critical: Boolean,
    /** Shown in the banner, e.g. `"High temperature on Studio: 88.2 °C"`. */
    val message: String,
    /**
     * Spoken once when the alert appears. It leaves out values that change every second, so a
     * screen reader does not repeat the banner on each update; the live value is in the tile.
     */
    val announcement: String,
) {
    enum class Kind { HIGH_TEMPERATURE, CRITICAL_MEMORY_PRESSURE }
}

/**
 * Decides which threshold alerts apply to a snapshot. Pure logic, so it is unit-tested without
 * a device. Alerts are raised only for live telemetry: a stale reading describes the past and
 * must not look like a current condition (DESIGN.md §1.1, "Stale is not live").
 */
object TelemetryAlerts {
    /** A reading at or above this raises the temperature alert. */
    const val HIGH_TEMPERATURE_CELSIUS = 85.0

    fun evaluate(
        snapshot: SystemSnapshot?,
        hostName: String,
        isLive: Boolean,
        locale: Locale = Locale.getDefault(),
    ): List<TelemetryAlert> {
        if (!isLive || snapshot == null) return emptyList()
        val alerts = ArrayList<TelemetryAlert>(2)

        val celsius = snapshot.thermal?.celsius
        if (celsius != null && celsius.isFinite() && celsius >= HIGH_TEMPERATURE_CELSIUS) {
            alerts += TelemetryAlert(
                kind = TelemetryAlert.Kind.HIGH_TEMPERATURE,
                critical = celsius >= ArgusRoles.THERMAL_CRITICAL_CELSIUS,
                message = "High temperature on $hostName: ${String.format(locale, "%.1f", celsius)} °C",
                announcement = "High temperature on $hostName",
            )
        }

        if (snapshot.memory.pressure == MemoryPressure.CRITICAL) {
            val text = "Critical memory pressure on $hostName"
            alerts += TelemetryAlert(
                kind = TelemetryAlert.Kind.CRITICAL_MEMORY_PRESSURE,
                critical = true,
                message = text,
                announcement = text,
            )
        }
        return alerts
    }
}
