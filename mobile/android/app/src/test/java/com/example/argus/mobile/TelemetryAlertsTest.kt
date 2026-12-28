package com.example.argus.mobile

import com.example.argus.mobile.data.CpuMetrics
import com.example.argus.mobile.data.MemoryMetrics
import com.example.argus.mobile.data.MemoryPressure
import com.example.argus.mobile.data.NetworkThroughput
import com.example.argus.mobile.data.SystemSnapshot
import com.example.argus.mobile.data.ThermalReading
import com.example.argus.mobile.ui.TelemetryAlert
import com.example.argus.mobile.ui.TelemetryAlerts
import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TelemetryAlertsTest {

    private fun snapshot(
        celsius: Double? = 55.0,
        pressure: MemoryPressure = MemoryPressure.NOMINAL,
    ) = SystemSnapshot(
        timestamp = "2026-12-28T10:15:30Z",
        cpu = CpuMetrics(usagePercent = 12.0),
        memory = MemoryMetrics(totalBytes = 34_359_738_368, usedBytes = 21_474_836_480, pressure = pressure),
        thermal = celsius?.let { ThermalReading(sensor = "CPU", celsius = it) },
        network = NetworkThroughput(bytesPerSecondIn = 0, bytesPerSecondOut = 0),
    )

    private fun evaluate(snapshot: SystemSnapshot?, isLive: Boolean = true, locale: Locale = Locale.US) =
        TelemetryAlerts.evaluate(snapshot, hostName = "Studio", isLive = isLive, locale = locale)

    @Test
    fun healthyHostRaisesNoAlert() {
        assertTrue(evaluate(snapshot()).isEmpty())
        assertTrue(evaluate(snapshot(pressure = MemoryPressure.WARNING)).isEmpty())
    }

    @Test
    fun temperatureAlertStartsAtExactly85Degrees() {
        assertTrue(evaluate(snapshot(celsius = 84.9)).isEmpty())
        assertTrue(evaluate(snapshot(celsius = 84.99)).isEmpty())

        val alert = evaluate(snapshot(celsius = 85.0)).single()
        assertEquals(TelemetryAlert.Kind.HIGH_TEMPERATURE, alert.kind)
        assertEquals("High temperature on Studio: 85.0 °C", alert.message)
    }

    @Test
    fun temperatureMessageNamesTheHostAndShowsOneFractionDigit() {
        assertEquals("High temperature on Studio: 88.2 °C", evaluate(snapshot(celsius = 88.2)).single().message)
        assertEquals("High temperature on Studio: 88.2 °C", evaluate(snapshot(celsius = 88.24)).single().message)
        assertEquals(
            "High temperature on Studio: 88,2 °C",
            evaluate(snapshot(celsius = 88.2), locale = Locale.FRANCE).single().message,
        )
    }

    @Test
    fun temperatureBecomesCriticalAtTheSharedCriticalThreshold() {
        assertFalse(evaluate(snapshot(celsius = 89.9)).single().critical)
        assertTrue(evaluate(snapshot(celsius = 90.0)).single().critical)
    }

    @Test
    fun temperatureAnnouncementOmitsTheChangingValue() {
        assertEquals("High temperature on Studio", evaluate(snapshot(celsius = 88.2)).single().announcement)
        assertEquals(
            evaluate(snapshot(celsius = 88.2)).single().announcement,
            evaluate(snapshot(celsius = 91.7)).single().announcement,
        )
    }

    @Test
    fun criticalMemoryPressureRaisesAnAlert() {
        val alert = evaluate(snapshot(pressure = MemoryPressure.CRITICAL)).single()
        assertEquals(TelemetryAlert.Kind.CRITICAL_MEMORY_PRESSURE, alert.kind)
        assertEquals("Critical memory pressure on Studio", alert.message)
        assertEquals(alert.message, alert.announcement)
        assertTrue(alert.critical)
    }

    @Test
    fun bothConditionsAreReportedTemperatureFirst() {
        val alerts = evaluate(snapshot(celsius = 88.2, pressure = MemoryPressure.CRITICAL))
        assertEquals(
            listOf(TelemetryAlert.Kind.HIGH_TEMPERATURE, TelemetryAlert.Kind.CRITICAL_MEMORY_PRESSURE),
            alerts.map { it.kind },
        )
    }

    @Test
    fun staleOrMissingTelemetryRaisesNoAlert() {
        val hot = snapshot(celsius = 95.0, pressure = MemoryPressure.CRITICAL)
        assertTrue(evaluate(hot, isLive = false).isEmpty())
        assertTrue(evaluate(null).isEmpty())
    }

    @Test
    fun missingOrUnusableThermalReadingRaisesNoTemperatureAlert() {
        assertTrue(evaluate(snapshot(celsius = null)).isEmpty())
        assertTrue(evaluate(snapshot(celsius = Double.NaN)).isEmpty())
        assertTrue(evaluate(snapshot(celsius = Double.POSITIVE_INFINITY)).isEmpty())
        // Memory pressure is still reported when the host has no temperature sensor.
        assertEquals(
            TelemetryAlert.Kind.CRITICAL_MEMORY_PRESSURE,
            evaluate(snapshot(celsius = null, pressure = MemoryPressure.CRITICAL)).single().kind,
        )
    }
}
