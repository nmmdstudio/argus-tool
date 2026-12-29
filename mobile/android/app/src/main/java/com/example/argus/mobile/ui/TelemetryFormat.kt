package com.example.argus.mobile.ui

import com.example.argus.mobile.data.MemoryMetrics
import com.example.argus.mobile.data.MemoryPressure
import com.example.argus.mobile.data.SyncPermission
import java.util.Locale
import kotlin.math.roundToInt

/**
 * Display formatting for live telemetry, shared with the other platforms (DESIGN.md §1.2):
 * percentages without fraction digits, memory in binary GB with one fraction digit, rates in
 * decimal kB/s, MB/s, GB/s, ports as `:3000`, and identifiers (ports, PIDs) never locale-grouped.
 */
object TelemetryFormat {
    private const val BYTES_PER_GIB = 1_073_741_824.0

    /** `"42%"`, clamped to 0...100 so the value never changes width class unexpectedly. */
    fun percent(value: Double): String = "${clampPercent(value).roundToInt()}%"

    fun clampPercent(value: Double): Double = if (value.isNaN()) 0.0 else value.coerceIn(0.0, 100.0)

    /** Memory in binary gigabytes, the unit the host OS itself reports (a "16 GB" Mac). */
    fun gigabytes(bytes: Long, locale: Locale = Locale.getDefault()): String =
        String.format(locale, "%.1f", bytes.coerceAtLeast(0) / BYTES_PER_GIB)

    /** `"20.0 / 32.0 GB"` */
    fun memoryUsage(memory: MemoryMetrics, locale: Locale = Locale.getDefault()): String =
        "${gigabytes(memory.usedBytes, locale)} / ${gigabytes(memory.totalBytes, locale)} GB"

    fun memoryPercent(memory: MemoryMetrics): Double {
        if (memory.totalBytes <= 0) return 0.0
        return (memory.usedBytes.toDouble() / memory.totalBytes.toDouble() * 100.0).coerceIn(0.0, 100.0)
    }

    /** `"1.3 MB/s"`. Decimal units; whole kilobytes, one fraction digit above that. */
    fun byteRate(bytesPerSecond: Long, locale: Locale = Locale.getDefault()): String {
        val value = bytesPerSecond.coerceAtLeast(0).toDouble()
        return when {
            value < 999_500 -> String.format(locale, "%.0f kB/s", value / 1_000)
            value < 999_950_000 -> String.format(locale, "%.1f MB/s", value / 1_000_000)
            else -> String.format(locale, "%.1f GB/s", value / 1_000_000_000)
        }
    }

    /** `"61 °C"` */
    fun celsius(value: Double): String = "${value.roundToInt()} °C"

    /** `":3000"`. Never grouped: a port is an identifier, not a quantity. */
    fun port(port: Int): String = ":$port"

    /** `"PID 4242"` */
    fun pid(pid: Int): String = "PID $pid"

    /** `"192.168.1.20:48291"`, bracketing IPv6 literals. */
    fun endpoint(host: String, port: Int): String {
        val needsBrackets = host.contains(':') && !host.startsWith("[")
        return (if (needsBrackets) "[$host]" else host) + ":$port"
    }

    fun platformName(raw: String): String = when (raw.lowercase(Locale.ROOT)) {
        "macos" -> "macOS"
        "ios" -> "iOS"
        "windows" -> "Windows"
        "linux" -> "Linux"
        "android" -> "Android"
        else -> raw
    }

    /** Short badge text: `ro` / `rw` (sentence case, matching the wire format). */
    fun permissionBadge(permission: SyncPermission): String = permission.wireName

    fun permissionDescription(permission: SyncPermission): String = when (permission) {
        SyncPermission.RO -> "Read-only"
        SyncPermission.RW -> "Remote stop allowed"
    }

    fun pressureLabel(pressure: MemoryPressure): String = when (pressure) {
        MemoryPressure.NOMINAL -> "Normal"
        MemoryPressure.WARNING -> "Warning"
        MemoryPressure.CRITICAL -> "Critical"
    }
}
