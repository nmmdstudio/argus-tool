package com.example.argus.mobile

import com.example.argus.mobile.data.CpuMetrics
import com.example.argus.mobile.data.DisplayBrightness
import com.example.argus.mobile.data.GpuMetrics
import com.example.argus.mobile.data.MemoryMetrics
import com.example.argus.mobile.data.MemoryPressure
import com.example.argus.mobile.data.NetworkThroughput
import com.example.argus.mobile.data.NpuMetrics
import com.example.argus.mobile.data.PairedHost
import com.example.argus.mobile.data.PairingPayload
import com.example.argus.mobile.data.PortEntry
import com.example.argus.mobile.data.PortTransport
import com.example.argus.mobile.data.SyncConstants
import com.example.argus.mobile.data.SyncFrame
import com.example.argus.mobile.data.SyncPermission
import com.example.argus.mobile.data.SyncProtocolException
import com.example.argus.mobile.data.SystemSnapshot
import com.example.argus.mobile.data.ThermalReading
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class SyncProtocolTest {

    private val fingerprint = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"

    private val fullSnapshot = SystemSnapshot(
        timestamp = "2026-12-28T10:15:30Z",
        cpu = CpuMetrics(usagePercent = 42.5),
        memory = MemoryMetrics(totalBytes = 34_359_738_368, usedBytes = 21_474_836_480, pressure = MemoryPressure.WARNING),
        gpu = GpuMetrics(usagePercent = 18.0),
        npu = NpuMetrics(usagePercent = 3.5),
        thermal = ThermalReading(sensor = "CPU die", celsius = 61.25),
        network = NetworkThroughput(bytesPerSecondIn = 1_250_000, bytesPerSecondOut = 64_000),
        brightness = DisplayBrightness(level = 0.75),
    )

    private fun parse(json: String): JsonObject = Json.parseToJsonElement(json).jsonObject

    // --- Constants ---------------------------------------------------------------------

    @Test
    fun constantsMatchTheSpec() {
        assertEquals(1, SyncConstants.PROTOCOL_VERSION)
        assertEquals(48291, SyncConstants.DEFAULT_PORT)
        assertEquals("_argus._tcp.", SyncConstants.BONJOUR_SERVICE_TYPE)
        assertEquals("/argus/v1", SyncConstants.WS_PATH)
    }

    // --- PairingPayload ----------------------------------------------------------------

    @Test
    fun pairingPayloadRoundTrips() {
        val payload = PairingPayload(
            hosts = listOf("192.168.1.42", "100.101.102.103"),
            fp = fingerprint,
            tok = "c2VjcmV0LXRva2Vu_-",
            perm = SyncPermission.RW,
            name = "Studio Mac",
        )
        assertEquals(payload, PairingPayload.decode(payload.encodeCompactJson()))
    }

    @Test
    fun pairingPayloadEncodesExactlyLikeTheSwiftHost() {
        // Swift: JSONEncoder with [.sortedKeys, .withoutEscapingSlashes].
        val payload = PairingPayload(
            hosts = listOf("192.168.1.42", "100.101.102.103"),
            fp = fingerprint,
            tok = "ab/cd_ef-gh",
            name = "Studio Mac",
        )
        assertEquals(
            """{"fp":"$fingerprint","hosts":["192.168.1.42","100.101.102.103"],"name":"Studio Mac",""" +
                """"perm":"ro","port":48291,"tok":"ab/cd_ef-gh","v":1}""",
            payload.encodeCompactJson(),
        )
    }

    @Test
    fun pairingPayloadOmitsAbsentName() {
        val json = PairingPayload(hosts = listOf("10.0.0.2"), fp = fingerprint, tok = "t").encodeCompactJson()
        assertFalse(parse(json).containsKey("name"))
        assertNull(PairingPayload.decode(json).name)
    }

    @Test
    fun pairingPayloadDecodesHostQrJson() {
        val json = """
            {"v":1,"hosts":["192.168.1.42","100.101.102.103"],"port":48291,
             "fp":"${fingerprint.uppercase()}","tok":"dG9rZW4","perm":"ro","name":"Studio Mac"}
        """
        val payload = PairingPayload.decode(json)
        assertEquals(listOf("192.168.1.42", "100.101.102.103"), payload.hosts)
        assertEquals(48291, payload.port)
        assertEquals("Fingerprints are normalised to lowercase", fingerprint, payload.fp)
        assertEquals("dG9rZW4", payload.tok)
        assertEquals(SyncPermission.RO, payload.perm)
        assertEquals("Studio Mac", payload.name)
    }

    @Test
    fun pairingPayloadRejectsOtherVersions() {
        val json = PairingPayload(v = 2, hosts = listOf("10.0.0.2"), fp = fingerprint, tok = "t").encodeCompactJson()
        val error = assertThrows(SyncProtocolException.UnsupportedVersion::class.java) { PairingPayload.decode(json) }
        assertEquals(2, error.version)
    }

    @Test
    fun pairingPayloadRejectsEmptyHosts() {
        val json = PairingPayload(hosts = emptyList(), fp = fingerprint, tok = "t").encodeCompactJson()
        assertThrows(SyncProtocolException.MissingHosts::class.java) { PairingPayload.decode(json) }
    }

    @Test
    fun pairingPayloadRejectsGarbageAndMissingFields() {
        assertThrows(SyncProtocolException.InvalidEncoding::class.java) { PairingPayload.decode("not json") }
        assertThrows(SyncProtocolException.InvalidEncoding::class.java) { PairingPayload.decode("[1,2]") }
        val noToken = """{"v":1,"hosts":["10.0.0.2"],"port":48291,"fp":"$fingerprint","perm":"ro"}"""
        val error = assertThrows(SyncProtocolException.MissingField::class.java) { PairingPayload.decode(noToken) }
        assertEquals("tok", error.field)
        val badPort = """{"v":1,"hosts":["10.0.0.2"],"port":70000,"fp":"$fingerprint","tok":"t","perm":"ro"}"""
        assertThrows(SyncProtocolException.MissingField::class.java) { PairingPayload.decode(badPort) }
    }

    @Test
    fun pairingPayloadToStringNeverContainsTheToken() {
        val payload = PairingPayload(hosts = listOf("10.0.0.2"), fp = fingerprint, tok = "super-secret-token")
        assertFalse(payload.toString().contains("super-secret-token"))
    }

    @Test
    fun pairedHostFromPayloadUsesNameThenFallbackThenFirstHost() {
        val base = PairingPayload(hosts = listOf("10.0.0.2", "100.64.0.9"), fp = fingerprint.uppercase(), tok = "t")
        assertEquals("Studio", PairedHost.fromPayload(base.copy(name = "Studio")).name)
        assertEquals("Found via Bonjour", PairedHost.fromPayload(base, fallbackName = "Found via Bonjour").name)
        val host = PairedHost.fromPayload(base)
        assertEquals("10.0.0.2", host.name)
        assertEquals(fingerprint, host.fingerprint)
        assertEquals(base.hosts, host.hosts)
    }

    // --- SyncFrame: every variant round-trips with the shared field names ---------------

    @Test
    fun helloRoundTripsWithWireFieldNames() {
        val frame = SyncFrame.Hello("android", "0.1.0", hostName = "Pixel 9", permission = SyncPermission.RW)
        val json = parse(frame.encode(timestampMillis = 1_798_452_930_123))
        assertEquals(setOf("v", "type", "ts", "platform", "argus_version", "host_name", "permission"), json.keys)
        assertEquals(1, json.getValue("v").jsonPrimitive.content.toInt())
        assertEquals("hello", json.getValue("type").jsonPrimitive.content)
        assertEquals(1_798_452_930_123, json.getValue("ts").jsonPrimitive.content.toLong())
        assertEquals("android", json.getValue("platform").jsonPrimitive.content)
        assertEquals("0.1.0", json.getValue("argus_version").jsonPrimitive.content)
        assertEquals("Pixel 9", json.getValue("host_name").jsonPrimitive.content)
        assertEquals("rw", json.getValue("permission").jsonPrimitive.content)
        assertEquals(frame, SyncFrame.decode(frame.encode()))
    }

    @Test
    fun helloOmitsAbsentHostNameAndDefaultsPermissionToReadOnly() {
        val frame = SyncFrame.Hello("macos", "0.1.0")
        assertFalse(parse(frame.encode()).containsKey("host_name"))
        assertEquals(frame, SyncFrame.decode(frame.encode()))

        val fromHost = SyncFrame.decode("""{"v":1,"type":"hello","ts":1,"platform":"macos","argus_version":"0.1.0"}""")
        assertEquals(SyncFrame.Hello("macos", "0.1.0", hostName = null, permission = SyncPermission.RO), fromHost)
    }

    @Test
    fun snapshotRoundTripsWithWireFieldNames() {
        val frame = SyncFrame.Snapshot(fullSnapshot)
        val json = parse(frame.encode())
        assertEquals(setOf("v", "type", "ts", "snapshot"), json.keys)
        assertEquals("snapshot", json.getValue("type").jsonPrimitive.content)

        val snapshot = json.getValue("snapshot").jsonObject
        assertEquals(
            setOf("timestamp", "cpu", "memory", "gpu", "npu", "thermal", "network", "brightness"),
            snapshot.keys,
        )
        assertEquals(setOf("usagePercent"), snapshot.getValue("cpu").jsonObject.keys)
        assertEquals(setOf("totalBytes", "usedBytes", "pressure"), snapshot.getValue("memory").jsonObject.keys)
        assertEquals("warning", snapshot.getValue("memory").jsonObject.getValue("pressure").jsonPrimitive.content)
        assertEquals(setOf("usagePercent"), snapshot.getValue("gpu").jsonObject.keys)
        assertEquals(setOf("usagePercent"), snapshot.getValue("npu").jsonObject.keys)
        assertEquals(setOf("sensor", "celsius"), snapshot.getValue("thermal").jsonObject.keys)
        assertEquals(setOf("bytesPerSecondIn", "bytesPerSecondOut"), snapshot.getValue("network").jsonObject.keys)
        assertEquals(setOf("level"), snapshot.getValue("brightness").jsonObject.keys)

        assertEquals(frame, SyncFrame.decode(frame.encode()))
    }

    @Test
    fun snapshotWithoutOptionalSensorsOmitsThem() {
        val minimal = SystemSnapshot(
            timestamp = "2026-12-28T10:15:30Z",
            cpu = CpuMetrics(7.0),
            memory = MemoryMetrics(totalBytes = 8, usedBytes = 4, pressure = MemoryPressure.NOMINAL),
            network = NetworkThroughput(0, 0),
        )
        val frame = SyncFrame.Snapshot(minimal)
        val snapshot = parse(frame.encode()).getValue("snapshot").jsonObject
        assertEquals(setOf("timestamp", "cpu", "memory", "network"), snapshot.keys)
        assertEquals(frame, SyncFrame.decode(frame.encode()))
    }

    @Test
    fun snapshotDecodesFrameAsEmittedByTheMacHost() {
        // Shape produced by Swift's JSONEncoder (.iso8601 dates, integral doubles without ".0").
        val json = """
            {"v":1,"type":"snapshot","ts":1798452930123,"snapshot":{
              "timestamp":"2026-12-28T10:15:30Z",
              "cpu":{"usagePercent":42},
              "memory":{"totalBytes":34359738368,"usedBytes":21474836480,"pressure":"critical"},
              "thermal":{"sensor":"CPU die","celsius":91.5},
              "network":{"bytesPerSecondIn":1250000,"bytesPerSecondOut":64000},
              "futureField":{"ignored":true}}}
        """
        val snapshot = (SyncFrame.decode(json) as SyncFrame.Snapshot).snapshot
        assertEquals(42.0, snapshot.cpu.usagePercent, 0.0)
        assertEquals(34_359_738_368, snapshot.memory.totalBytes)
        assertEquals(MemoryPressure.CRITICAL, snapshot.memory.pressure)
        assertNull(snapshot.gpu)
        assertNull(snapshot.npu)
        assertNull(snapshot.brightness)
        assertEquals(91.5, snapshot.thermal!!.celsius, 0.0)
        assertEquals(1_250_000, snapshot.network.bytesPerSecondIn)
    }

    @Test
    fun portsListRoundTripsWithWireFieldNames() {
        val frame = SyncFrame.PortsList(
            listOf(
                PortEntry(port = 3000, transport = PortTransport.TCP, pid = 4242, processName = "node", project = "argus-tool"),
                PortEntry(port = 5353, transport = PortTransport.UDP, pid = 311, processName = "mDNSResponder"),
            ),
        )
        val json = parse(frame.encode())
        assertEquals(setOf("v", "type", "ts", "ports"), json.keys)
        assertEquals("ports_list", json.getValue("type").jsonPrimitive.content)
        val ports = json.getValue("ports").jsonArray
        assertEquals(setOf("port", "transport", "pid", "processName", "project"), ports[0].jsonObject.keys)
        assertEquals("tcp", ports[0].jsonObject.getValue("transport").jsonPrimitive.content)
        assertEquals("The computed id and an absent project are not on the wire",
            setOf("port", "transport", "pid", "processName"), ports[1].jsonObject.keys)
        assertEquals(frame, SyncFrame.decode(frame.encode()))
        assertEquals("tcp:3000:4242", frame.ports[0].id)
    }

    @Test
    fun stopRequestRoundTripsWithWireFieldNames() {
        val frame = SyncFrame.StopRequest(pid = 4242, port = 3000)
        val json = parse(frame.encode())
        assertEquals(setOf("v", "type", "ts", "pid", "port"), json.keys)
        assertEquals("stop_request", json.getValue("type").jsonPrimitive.content)
        assertEquals(frame, SyncFrame.decode(frame.encode()))
    }

    @Test
    fun stopResultRoundTripsWithWireFieldNames() {
        val refused = SyncFrame.StopResult(ok = false, pid = 4242, reason = "remote stop disabled")
        val json = parse(refused.encode())
        assertEquals(setOf("v", "type", "ts", "ok", "pid", "reason"), json.keys)
        assertEquals("stop_result", json.getValue("type").jsonPrimitive.content)
        assertEquals(refused, SyncFrame.decode(refused.encode()))

        val stopped = SyncFrame.StopResult(ok = true, pid = 4242)
        assertFalse(parse(stopped.encode()).containsKey("reason"))
        assertEquals(stopped, SyncFrame.decode(stopped.encode()))
    }

    @Test
    fun errorRoundTripsWithWireFieldNames() {
        val frame = SyncFrame.Error(code = "unauthorized", message = "Bad token")
        val json = parse(frame.encode())
        assertEquals(setOf("v", "type", "ts", "code", "message"), json.keys)
        assertEquals("error", json.getValue("type").jsonPrimitive.content)
        assertEquals(frame, SyncFrame.decode(frame.encode()))
    }

    @Test
    fun frameDecodingRejectsWhatItCannotUnderstand() {
        val wrongVersion = assertThrows(SyncProtocolException.UnsupportedVersion::class.java) {
            SyncFrame.decode("""{"v":2,"type":"hello","ts":1,"platform":"macos","argus_version":"9"}""")
        }
        assertEquals(2, wrongVersion.version)

        val unknown = assertThrows(SyncProtocolException.UnknownFrameType::class.java) {
            SyncFrame.decode("""{"v":1,"type":"alert","ts":1}""")
        }
        assertEquals("alert", unknown.type)

        val missing = assertThrows(SyncProtocolException.MissingField::class.java) {
            SyncFrame.decode("""{"v":1,"type":"stop_result","ts":1,"pid":7}""")
        }
        assertEquals("ok", missing.field)

        assertThrows(SyncProtocolException.MissingField::class.java) {
            SyncFrame.decode("""{"v":1,"type":"snapshot","ts":1,"snapshot":{"cpu":{"usagePercent":1}}}""")
        }
        assertThrows(SyncProtocolException.InvalidEncoding::class.java) { SyncFrame.decode("{") }
        assertTrue(SyncFrame.decode("""{"v":1,"type":"error","ts":1,"code":"c","message":"m","extra":1}""") is SyncFrame.Error)
    }
}
