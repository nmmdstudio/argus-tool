package com.example.argus.mobile.data

import java.security.MessageDigest
import java.util.UUID
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put

// Kotlin mirror of `shared/specs/sync-protocol-v1.md` and of the Swift reference implementation
// in `macos/Packages/ArgusCore/Sources/ArgusShared` (SyncProtocol.swift, SystemSnapshot.swift).
// JSON field names in this file are wire format: do not rename them.

/** Canonical constants for the `sync-v1` protocol. */
object SyncConstants {
    const val PROTOCOL_VERSION: Int = 1
    const val DEFAULT_PORT: Int = 48291

    /** DNS-SD service type in the form `NsdManager` expects (trailing dot). */
    const val BONJOUR_SERVICE_TYPE: String = "_argus._tcp."
    const val WS_PATH: String = "/argus/v1"
}

/** Permission scope granted to a paired viewer (`ro` by default). */
@Serializable
enum class SyncPermission(val wireName: String) {
    @SerialName("ro")
    RO("ro"),

    @SerialName("rw")
    RW("rw");

    companion object {
        fun fromWire(value: String): SyncPermission? = entries.firstOrNull { it.wireName == value }
    }
}

/** Decoding failures, mirroring Swift's `SyncProtocolError`. */
sealed class SyncProtocolException(message: String) : Exception(message) {
    class InvalidEncoding(detail: String) : SyncProtocolException("Invalid encoding: $detail")
    class UnsupportedVersion(val version: Int) : SyncProtocolException("Unsupported protocol version $version")
    class MissingHosts : SyncProtocolException("Pairing payload has no hosts")
    class UnknownFrameType(val type: String) : SyncProtocolException("Unknown frame type \"$type\"")
    class MissingField(val field: String) : SyncProtocolException("Missing or invalid field \"$field\"")
}

/** Shared JSON configuration: tolerant of unknown keys, omits absent optionals like Swift does. */
internal val SyncJson: Json = Json {
    ignoreUnknownKeys = true
    explicitNulls = false
    encodeDefaults = true
}

/** Compact JSON payload encoded into the host pairing QR code. */
data class PairingPayload(
    val v: Int = SyncConstants.PROTOCOL_VERSION,
    val hosts: List<String>,
    val port: Int = SyncConstants.DEFAULT_PORT,
    val fp: String,
    val tok: String,
    val perm: SyncPermission = SyncPermission.RO,
    val name: String? = null,
) {
    /**
     * Encodes with sorted keys and no slash escaping, byte-for-byte what the Swift host emits
     * (`JSONEncoder` with `.sortedKeys` and `.withoutEscapingSlashes`).
     */
    fun encodeCompactJson(): String {
        val json = buildJsonObject {
            put("fp", fp.lowercase())
            put("hosts", buildJsonArray { hosts.forEach { add(JsonPrimitive(it)) } })
            if (name != null) put("name", name)
            put("perm", perm.wireName)
            put("port", port)
            put("tok", tok)
            put("v", v)
        }
        return json.toString()
    }

    // The bearer token must never end up in logs or crash reports through toString().
    override fun toString(): String =
        "PairingPayload(v=$v, hosts=$hosts, port=$port, fp=$fp, tok=<redacted>, perm=$perm, name=$name)"

    companion object {
        /**
         * Decodes a pairing payload. Throws [SyncProtocolException] when the text is not a
         * payload, the version is not supported, or no host is listed.
         */
        fun decode(jsonString: String): PairingPayload {
            val obj = parseObject(jsonString.trim())
            val version = obj.requireInt("v")
            if (version != SyncConstants.PROTOCOL_VERSION) {
                throw SyncProtocolException.UnsupportedVersion(version)
            }
            val hostsElement = obj["hosts"] as? JsonArray ?: throw SyncProtocolException.MissingField("hosts")
            val hosts = hostsElement.map { element ->
                (element as? JsonPrimitive)?.takeIf { it.isString }?.content
                    ?: throw SyncProtocolException.MissingField("hosts")
            }
            if (hosts.isEmpty()) throw SyncProtocolException.MissingHosts()
            val perm = SyncPermission.fromWire(obj.requireString("perm"))
                ?: throw SyncProtocolException.MissingField("perm")
            return PairingPayload(
                v = version,
                hosts = hosts,
                port = obj.requirePort("port"),
                fp = obj.requireString("fp").lowercase(),
                tok = obj.requireString("tok"),
                perm = perm,
                name = obj.optionalString("name"),
            )
        }
    }
}

/**
 * Metadata a viewer stores for a paired host. The bearer token is deliberately not part of this
 * class: it is stored separately, encrypted with the Android Keystore (see `HostStore`).
 */
@Serializable
data class PairedHost(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val hosts: List<String>,
    val port: Int = SyncConstants.DEFAULT_PORT,
    val fingerprint: String,
    val permission: SyncPermission = SyncPermission.RO,
) {
    companion object {
        fun fromPayload(payload: PairingPayload, fallbackName: String? = null): PairedHost = PairedHost(
            name = payload.name?.takeIf { it.isNotBlank() }
                ?: fallbackName?.takeIf { it.isNotBlank() }
                ?: payload.hosts.firstOrNull()
                ?: "Argus Host",
            hosts = payload.hosts,
            port = payload.port,
            fingerprint = payload.fp.lowercase(),
            permission = payload.perm,
        )
    }
}

/** One point-in-time reading of every metric Argus tracks on a host. */
@Serializable
data class SystemSnapshot(
    /** ISO-8601 instant, for example `2026-12-28T10:15:30Z`. */
    val timestamp: String,
    val cpu: CpuMetrics,
    val memory: MemoryMetrics,
    val gpu: GpuMetrics? = null,
    val npu: NpuMetrics? = null,
    val thermal: ThermalReading? = null,
    val network: NetworkThroughput,
    val brightness: DisplayBrightness? = null,
)

/** Total system-wide CPU utilization, 0...100. */
@Serializable
data class CpuMetrics(val usagePercent: Double)

@Serializable
enum class MemoryPressure {
    @SerialName("nominal")
    NOMINAL,

    @SerialName("warning")
    WARNING,

    @SerialName("critical")
    CRITICAL,
}

/** RAM utilization and the host-reported memory pressure (never recomputed by a viewer). */
@Serializable
data class MemoryMetrics(
    val totalBytes: Long,
    val usedBytes: Long,
    val pressure: MemoryPressure,
)

/** GPU utilization, 0...100. */
@Serializable
data class GpuMetrics(val usagePercent: Double)

/** NPU utilization, 0...100. */
@Serializable
data class NpuMetrics(val usagePercent: Double)

/** One temperature sensor reading. */
@Serializable
data class ThermalReading(val sensor: String, val celsius: Double)

/** Interface throughput in bytes per second. */
@Serializable
data class NetworkThroughput(val bytesPerSecondIn: Long, val bytesPerSecondOut: Long)

/** Screen brightness of the primary display, 0...1. */
@Serializable
data class DisplayBrightness(val level: Double)

@Serializable
enum class PortTransport(val wireName: String) {
    @SerialName("tcp")
    TCP("tcp"),

    @SerialName("udp")
    UDP("udp"),
}

/** One listening TCP/UDP socket mapped to its owning process and project. */
@Serializable
data class PortEntry(
    val port: Int,
    val transport: PortTransport,
    val pid: Int,
    val processName: String,
    val project: String? = null,
) {
    /** Stable identity, same derivation as Swift's computed `id` (not part of the wire format). */
    val id: String get() = "${transport.wireName}:$port:$pid"
}

/** Flat JSON envelope from `sync-protocol-v1.md` §6: `v`, `type`, `ts` plus per-type fields. */
sealed class SyncFrame {
    data class Hello(
        val platform: String,
        val argusVersion: String,
        val hostName: String? = null,
        val permission: SyncPermission = SyncPermission.RO,
    ) : SyncFrame()

    data class Snapshot(val snapshot: SystemSnapshot) : SyncFrame()

    data class PortsList(val ports: List<PortEntry>) : SyncFrame()

    data class StopRequest(val pid: Int, val port: Int) : SyncFrame()

    data class StopResult(val ok: Boolean, val pid: Int, val reason: String? = null) : SyncFrame()

    data class Error(val code: String, val message: String) : SyncFrame()

    /** Wire name of this frame's `type` field. */
    val type: String
        get() = when (this) {
            is Hello -> TYPE_HELLO
            is Snapshot -> TYPE_SNAPSHOT
            is PortsList -> TYPE_PORTS_LIST
            is StopRequest -> TYPE_STOP_REQUEST
            is StopResult -> TYPE_STOP_RESULT
            is Error -> TYPE_ERROR
        }

    /** Encodes this frame; `ts` is epoch milliseconds, as on every other platform. */
    fun encode(timestampMillis: Long = System.currentTimeMillis()): String {
        val frame = this
        val json = buildJsonObject {
            put("v", SyncConstants.PROTOCOL_VERSION)
            put("type", frame.type)
            put("ts", timestampMillis)
            when (frame) {
                is Hello -> {
                    put("platform", frame.platform)
                    put("argus_version", frame.argusVersion)
                    if (frame.hostName != null) put("host_name", frame.hostName)
                    put("permission", frame.permission.wireName)
                }
                is Snapshot -> put("snapshot", SyncJson.encodeToJsonElement(frame.snapshot))
                is PortsList -> put("ports", SyncJson.encodeToJsonElement(frame.ports))
                is StopRequest -> {
                    put("pid", frame.pid)
                    put("port", frame.port)
                }
                is StopResult -> {
                    put("ok", frame.ok)
                    put("pid", frame.pid)
                    if (frame.reason != null) put("reason", frame.reason)
                }
                is Error -> {
                    put("code", frame.code)
                    put("message", frame.message)
                }
            }
        }
        return json.toString()
    }

    companion object {
        const val TYPE_HELLO = "hello"
        const val TYPE_SNAPSHOT = "snapshot"
        const val TYPE_PORTS_LIST = "ports_list"
        const val TYPE_STOP_REQUEST = "stop_request"
        const val TYPE_STOP_RESULT = "stop_result"
        const val TYPE_ERROR = "error"

        /** Decodes one frame. Throws [SyncProtocolException] for anything that is not a v1 frame. */
        fun decode(text: String): SyncFrame {
            val obj = parseObject(text)
            val version = obj.requireInt("v")
            if (version != SyncConstants.PROTOCOL_VERSION) {
                throw SyncProtocolException.UnsupportedVersion(version)
            }
            return when (val type = obj.requireString("type")) {
                TYPE_HELLO -> Hello(
                    platform = obj.requireString("platform"),
                    argusVersion = obj.requireString("argus_version"),
                    hostName = obj.optionalString("host_name"),
                    // Absent permission means read-only, the safe default.
                    permission = when (val raw = obj.optionalString("permission")) {
                        null -> SyncPermission.RO
                        else -> SyncPermission.fromWire(raw)
                            ?: throw SyncProtocolException.MissingField("permission")
                    },
                )
                TYPE_SNAPSHOT -> Snapshot(obj.decodeField("snapshot"))
                TYPE_PORTS_LIST -> PortsList(obj.decodeField("ports"))
                TYPE_STOP_REQUEST -> StopRequest(pid = obj.requireInt("pid"), port = obj.requirePort("port"))
                TYPE_STOP_RESULT -> StopResult(
                    ok = obj.requireBoolean("ok"),
                    pid = obj.requireInt("pid"),
                    reason = obj.optionalString("reason"),
                )
                TYPE_ERROR -> Error(code = obj.requireString("code"), message = obj.requireString("message"))
                else -> throw SyncProtocolException.UnknownFrameType(type)
            }
        }
    }
}

/** How a host address is reached. Detection rules are shared with iOS (DESIGN.md §1.3). */
object NetworkRoute {
    const val TAILSCALE: String = "Tailscale"
    const val LAN: String = "LAN"

    /** True when [host] is a dotted IPv4 address inside Tailscale's CGNAT range `100.64.0.0/10`. */
    fun isTailscaleIpv4(host: String): Boolean {
        val octets = parseIpv4(host.trim()) ?: return false
        // /10: first octet is 100 and the top two bits of the second octet are `01` (64...127).
        return octets[0] == 100 && (octets[1] and 0xC0) == 0x40
    }

    /** True for Tailscale IPv4, Tailscale's IPv6 ULA `fd7a:115c:a1e0::/48`, or a MagicDNS name. */
    fun isTailscale(host: String): Boolean {
        val trimmed = host.trim()
        if (isTailscaleIpv4(trimmed)) return true
        val lowered = trimmed.lowercase().removeSuffix(".")
        if (lowered.endsWith(".ts.net")) return true
        return isTailscaleIpv6(lowered)
    }

    fun routeLabel(host: String): String = if (isTailscale(host)) TAILSCALE else LAN

    private fun parseIpv4(host: String): IntArray? {
        val parts = host.split('.')
        if (parts.size != 4) return null
        val octets = IntArray(4)
        for ((index, part) in parts.withIndex()) {
            if (part.isEmpty() || part.length > 3 || !part.all { it in '0'..'9' }) return null
            val value = part.toInt()
            if (value > 255) return null
            octets[index] = value
        }
        return octets
    }

    private fun isTailscaleIpv6(lowered: String): Boolean {
        val address = lowered.removePrefix("[").substringBefore(']').substringBefore('%')
        val groups = address.split(':')
        if (groups.size < 4) return false
        val prefix = groups.take(3).map { it.toIntOrNull(16) ?: return false }
        return prefix == listOf(0xfd7a, 0x115c, 0xa1e0)
    }
}

/**
 * Compares two strings without returning early on the first difference, so the time taken does
 * not reveal how many leading characters matched. Used for certificate fingerprints.
 */
fun constantTimeEqual(a: String, b: String): Boolean =
    constantTimeEqual(a.toByteArray(Charsets.UTF_8), b.toByteArray(Charsets.UTF_8))

fun constantTimeEqual(a: ByteArray, b: ByteArray): Boolean {
    var difference = a.size xor b.size
    val length = maxOf(a.size, b.size)
    for (index in 0 until length) {
        val left = if (index < a.size) a[index].toInt() else 0
        val right = if (index < b.size) b[index].toInt() else 0
        difference = difference or (left xor right)
    }
    return difference == 0
}

/** Helpers for the SHA-256 certificate fingerprint pinned at pairing. */
object Fingerprint {
    private const val HEX_LENGTH = 64
    private val hexDigits = "0123456789abcdef".toCharArray()

    /** Lowercase hex SHA-256 of [bytes] (the DER encoding of the leaf certificate). */
    fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        val out = CharArray(digest.size * 2)
        for ((index, byte) in digest.withIndex()) {
            val value = byte.toInt() and 0xFF
            out[index * 2] = hexDigits[value ushr 4]
            out[index * 2 + 1] = hexDigits[value and 0x0F]
        }
        return String(out)
    }

    /** Accepts `AB:CD:…` or spaced input and returns bare lowercase hex. */
    fun normalize(input: String): String =
        input.filterNot { it == ':' || it.isWhitespace() }.lowercase()

    fun isValid(fingerprint: String): Boolean =
        fingerprint.length == HEX_LENGTH && fingerprint.all { it in '0'..'9' || it in 'a'..'f' }
}

// --- JSON helpers -------------------------------------------------------------------------

private const val MAX_PORT = 65_535

private fun parseObject(text: String): JsonObject {
    val element = try {
        SyncJson.parseToJsonElement(text)
    } catch (error: SerializationException) {
        throw SyncProtocolException.InvalidEncoding(error.message ?: "not JSON")
    }
    return element as? JsonObject ?: throw SyncProtocolException.InvalidEncoding("expected a JSON object")
}

private fun JsonObject.primitive(key: String): JsonPrimitive? =
    (this[key] as? JsonPrimitive)?.takeUnless { it is JsonNull }

private fun JsonObject.requireString(key: String): String =
    primitive(key)?.takeIf { it.isString }?.content ?: throw SyncProtocolException.MissingField(key)

private fun JsonObject.optionalString(key: String): String? {
    val element: JsonElement = this[key] ?: return null
    if (element is JsonNull) return null
    return (element as? JsonPrimitive)?.takeIf { it.isString }?.content
        ?: throw SyncProtocolException.MissingField(key)
}

private fun JsonObject.requireInt(key: String): Int {
    val value = primitive(key)?.takeUnless { it.isString }?.longOrNull
        ?: throw SyncProtocolException.MissingField(key)
    if (value < Int.MIN_VALUE || value > Int.MAX_VALUE) throw SyncProtocolException.MissingField(key)
    return value.toInt()
}

private fun JsonObject.requirePort(key: String): Int {
    val value = requireInt(key)
    if (value !in 0..MAX_PORT) throw SyncProtocolException.MissingField(key)
    return value
}

private fun JsonObject.requireBoolean(key: String): Boolean =
    primitive(key)?.takeUnless { it.isString }?.booleanOrNull ?: throw SyncProtocolException.MissingField(key)

private inline fun <reified T> JsonObject.decodeField(key: String): T {
    val element = this[key]?.takeUnless { it is JsonNull } ?: throw SyncProtocolException.MissingField(key)
    return try {
        SyncJson.decodeFromJsonElement<T>(element)
    } catch (error: SerializationException) {
        throw SyncProtocolException.MissingField(key)
    } catch (error: IllegalArgumentException) {
        throw SyncProtocolException.MissingField(key)
    }
}
