package com.example.argus.mobile

import com.example.argus.mobile.data.MemoryMetrics
import com.example.argus.mobile.data.MemoryPressure
import com.example.argus.mobile.data.SyncPermission
import com.example.argus.mobile.ui.TelemetryFormat
import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Test

class TelemetryFormatTest {

    @Test
    fun percentHasNoFractionDigitsAndIsClamped() {
        assertEquals("42%", TelemetryFormat.percent(42.4))
        assertEquals("43%", TelemetryFormat.percent(42.5))
        assertEquals("0%", TelemetryFormat.percent(-3.0))
        assertEquals("100%", TelemetryFormat.percent(250.0))
        assertEquals("0%", TelemetryFormat.percent(Double.NaN))
    }

    @Test
    fun memoryIsBinaryGigabytesWithOneFractionDigit() {
        val memory = MemoryMetrics(totalBytes = 34_359_738_368, usedBytes = 21_474_836_480, pressure = MemoryPressure.NOMINAL)
        assertEquals("20.0 / 32.0 GB", TelemetryFormat.memoryUsage(memory, Locale.US))
        assertEquals("20,0 / 32,0 GB", TelemetryFormat.memoryUsage(memory, Locale.FRANCE))
        assertEquals(62.5, TelemetryFormat.memoryPercent(memory), 0.0001)
        assertEquals(0.0, TelemetryFormat.memoryPercent(memory.copy(totalBytes = 0)), 0.0)
        assertEquals(100.0, TelemetryFormat.memoryPercent(memory.copy(usedBytes = Long.MAX_VALUE)), 0.0)
    }

    @Test
    fun byteRatesUseDecimalUnits() {
        assertEquals("0 kB/s", TelemetryFormat.byteRate(0, Locale.US))
        assertEquals("0 kB/s", TelemetryFormat.byteRate(-5, Locale.US))
        assertEquals("64 kB/s", TelemetryFormat.byteRate(64_000, Locale.US))
        assertEquals("999 kB/s", TelemetryFormat.byteRate(999_400, Locale.US))
        assertEquals("1.0 MB/s", TelemetryFormat.byteRate(999_500, Locale.US))
        assertEquals("1.3 MB/s", TelemetryFormat.byteRate(1_250_000, Locale.US))
        assertEquals("1.0 GB/s", TelemetryFormat.byteRate(999_950_000, Locale.US))
        assertEquals("2.5 GB/s", TelemetryFormat.byteRate(2_500_000_000, Locale.US))
    }

    @Test
    fun identifiersAreNeverGrouped() {
        assertEquals(":48291", TelemetryFormat.port(48291))
        assertEquals("PID 104242", TelemetryFormat.pid(104242))
        assertEquals("192.168.1.42:48291", TelemetryFormat.endpoint("192.168.1.42", 48291))
        assertEquals("[fd7a:115c:a1e0::1]:48291", TelemetryFormat.endpoint("fd7a:115c:a1e0::1", 48291))
    }

    @Test
    fun labels() {
        assertEquals("61 °C", TelemetryFormat.celsius(61.4))
        assertEquals("RO", TelemetryFormat.permissionBadge(SyncPermission.RO))
        assertEquals("RW", TelemetryFormat.permissionBadge(SyncPermission.RW))
        assertEquals("Normal", TelemetryFormat.pressureLabel(MemoryPressure.NOMINAL))
        assertEquals("Warning", TelemetryFormat.pressureLabel(MemoryPressure.WARNING))
        assertEquals("Critical", TelemetryFormat.pressureLabel(MemoryPressure.CRITICAL))
        assertEquals("macOS", TelemetryFormat.platformName("macos"))
    }
}
