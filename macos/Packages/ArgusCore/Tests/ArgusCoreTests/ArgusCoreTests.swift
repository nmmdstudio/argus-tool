import ArgusCore
import Foundation
import Testing

// Coverage for the scaffold's real behavior: exports, ping throttle, bus
// aggregation, store buffering. The collectors themselves are stubs until M1;
// their implementations get their own focused tests as they land.

@Suite
struct MetricsExporterTests {
    private static let header = MetricsExporter.csvColumns.joined(separator: ",")

    private static func fullSnapshot() -> SystemSnapshot {
        SystemSnapshot(
            timestamp: Date(timeIntervalSince1970: 0),
            cpu: CpuMetrics(usagePercent: 42.5),
            memory: MemoryMetrics(
                totalBytes: 34_359_738_368,
                usedBytes: 17_179_869_184,
                pressure: .warning
            ),
            gpu: GpuMetrics(usagePercent: 88.8),
            npu: NpuMetrics(usagePercent: 12.3),
            thermal: ThermalReading(sensor: "GPU", celsius: 65.5),
            network: NetworkThroughput(bytesPerSecondIn: 1_048_576, bytesPerSecondOut: 131_072),
            brightness: DisplayBrightness(level: 0.75)
        )
    }

    private static func minimalSnapshot() -> SystemSnapshot {
        SystemSnapshot(
            timestamp: Date(timeIntervalSince1970: 0),
            cpu: CpuMetrics(usagePercent: 42.5),
            memory: MemoryMetrics(
                totalBytes: 34_359_738_368,
                usedBytes: 17_179_869_184,
                pressure: .warning
            ),
            network: NetworkThroughput(bytesPerSecondIn: 1_048_576, bytesPerSecondOut: 131_072)
        )
    }

    private static func rows(in csv: String) -> [[String]] {
        csv.split(separator: "\n")
            .map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
    }

    @Test func csvWithNoSnapshotsIsJustTheHeader() {
        #expect(MetricsExporter.csv(from: []) == Self.header + "\n")
    }

    @Test func csvRendersEveryColumn() {
        let csv = MetricsExporter.csv(from: [Self.fullSnapshot()])
        let rows = Self.rows(in: csv)
        #expect(rows.count == 2)
        #expect(rows[0] == MetricsExporter.csvColumns)
        let row = rows[1]
        #expect(row.count == MetricsExporter.csvColumns.count)
        #expect(row[0] == "1970-01-01T00:00:00Z")
        #expect(row[1] == "42.5")
        #expect(row[2] == "17179869184")
        #expect(row[3] == "34359738368")
        #expect(row[4] == "warning")
        #expect(row[5] == "88.8")
        #expect(row[6] == "12.3")
        #expect(row[7] == "65.5")
        #expect(row[8] == "1048576")
        #expect(row[9] == "131072")
        #expect(row[10] == "0.75")
    }

    @Test func csvLeavesMissingOptionalsEmpty() {
        let csv = MetricsExporter.csv(from: [Self.minimalSnapshot()])
        let row = Self.rows(in: csv)[1]
        #expect(row[2] == "17179869184")
        #expect(row[5].isEmpty)
        #expect(row[6].isEmpty)
        #expect(row[7].isEmpty)
        #expect(row[10].isEmpty)
    }

    @Test func jsonRoundTripsSnapshots() throws {
        let snapshots = [Self.fullSnapshot(), Self.minimalSnapshot()]
        let data = try MetricsExporter.json(from: snapshots)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([SystemSnapshot].self, from: data)

        #expect(decoded == snapshots)
    }
}

@Suite
struct ActiveDevicePingTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func dueWhenNeverSent() {
        #expect(ActiveDevicePing.isDue(lastPingAt: nil, now: now))
    }

    @Test func notDueBefore24Hours() {
        #expect(!ActiveDevicePing.isDue(lastPingAt: now - 23 * 60 * 60, now: now))
    }

    @Test func dueAtExactly24Hours() {
        #expect(ActiveDevicePing.isDue(lastPingAt: now - 24 * 60 * 60, now: now))
    }

    @Test func payloadEncodesSpecFieldNames() throws {
        let id = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let data = try JSONEncoder().encode(
            ActiveDevicePing.Payload(installID: id, platform: .macOS)
        )
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains(#""install_id":"00000000-0000-0000-0000-000000000001""#))
        #expect(json.contains(#""platform":"macos""#))
    }
}

@Suite
struct CollectorBusTests {
    private struct StubCollector: Collector {
        let id = "stub"
        let name = "Stub Collector"

        func collect() async throws -> [CollectorSample] {
            [
                CollectorSample(
                    timestamp: Date(timeIntervalSince1970: 0),
                    payload: .cpu(CpuMetrics(usagePercent: 10))
                )
            ]
        }
    }

    private struct ThrowingCollector: Collector {
        struct SensorUnavailable: Error, Sendable {}

        let id = "throws"
        let name = "Always Fails"

        func collect() async throws -> [CollectorSample] {
            throw SensorUnavailable()
        }
    }

    @Test func aggregatesSamplesAcrossCollectors() async {
        let bus = CollectorBus(collectors: [StubCollector(), StubCollector()])
        let result = await bus.runOnce()
        #expect(result.samples.count == 2)
        #expect(result.failures.isEmpty)
    }

    @Test func capturesFailuresWithoutStoppingTheCycle() async throws {
        let bus = CollectorBus(collectors: [ThrowingCollector(), StubCollector()])
        let result = await bus.runOnce()

        #expect(result.samples.count == 1)
        #expect(result.failures.count == 1)

        let failure = try #require(result.failures.first)
        #expect(failure.collectorID == "throws")
        #expect(!failure.message.isEmpty)
    }
}

@Suite
struct MetricsStoreTests {
    @Test func buffersUntilFlushed() async {
        let store = MetricsStore()
        let sample = CollectorSample(
            timestamp: Date(timeIntervalSince1970: 0),
            payload: .memory(MemoryMetrics(totalBytes: 1, usedBytes: 1, pressure: .nominal))
        )

        await store.append(sample)
        await store.append(sample)
        let buffered = await store.bufferedCount
        #expect(buffered == 2)

        let flushed = await store.flush()
        #expect(flushed == [sample, sample])

        let afterFlush = await store.bufferedCount
        #expect(afterFlush == 0)
    }
}

@Suite
struct CpuMemoryCollectorTests {
    @Test func readsLiveCpuAndMemory() async throws {
        let collector = CpuMemoryCollector()
        let samples = try await collector.collect()
        var foundCPU = false
        var foundMemory = false
        for sample in samples {
            switch sample.payload {
            case let .cpu(cpu):
                foundCPU = true
                #expect((0.0...100.0).contains(cpu.usagePercent))
            case let .memory(memory):
                foundMemory = true
                #expect(memory.totalBytes > 0)
                #expect(memory.usedBytes > 0)
                #expect(memory.usedBytes <= memory.totalBytes)
            default:
                break
            }
        }
        #expect(foundCPU)
        #expect(foundMemory)
    }
}

@Suite
struct NetworkAddressDetectorTests {
    @Test func ordersPrimaryLanBeforeOtherLanAndTailscale() {
        let ordered = NetworkAddressDetector.classifyAndOrder(interfaces: [
            (name: "lo0", ipv4: "127.0.0.1"),
            (name: "utun4", ipv4: "100.88.12.5"),
            (name: "en5", ipv4: "192.168.50.10"),
            (name: "en0", ipv4: "192.168.1.42"),
            (name: "en1", ipv4: "169.254.10.2"),
            (name: "en2", ipv4: "10.0.0.8"),
        ])
        #expect(ordered == ["192.168.1.42", "192.168.50.10", "10.0.0.8", "100.88.12.5"])
    }

    @Test func identifiesTailscaleCGNATRange() {
        #expect(NetworkAddressDetector.isTailscaleIPv4("100.64.0.1"))
        #expect(NetworkAddressDetector.isTailscaleIPv4("100.127.255.254"))
        #expect(!NetworkAddressDetector.isTailscaleIPv4("100.63.255.254"))
        #expect(!NetworkAddressDetector.isTailscaleIPv4("100.128.0.1"))
        #expect(!NetworkAddressDetector.isTailscaleIPv4("192.168.1.1"))
    }
}

@Suite
struct PortMonitorTests {
    @Test func resolvesProjectNameFromNearestManifest() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("argus-pm-\(UUID().uuidString)")
        let nested = root.appendingPathComponent("packages/api/src")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try "{}".write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        let project = PortMonitor.resolveProjectName(fromDirectory: nested.path, fileManager: fm)
        #expect(project == root.lastPathComponent)
    }

    @Test func enforcesTerminationSafetyGuards() {
        #expect(
            PortMonitor.evaluateTermination(pid: 1, processName: "launchd", ownerUID: 0, currentUID: 501, selfPID: 999)
                != .allowed
        )
        #expect(
            PortMonitor.evaluateTermination(pid: 999, processName: "argus", ownerUID: 501, currentUID: 501, selfPID: 999)
                != .allowed
        )
        let otherUser = PortMonitor.evaluateTermination(pid: 200, processName: "node", ownerUID: 0, currentUID: 501, selfPID: 999)
        if case .blocked = otherUser {} else {
            Issue.record("Expected other-user process to be blocked, got \(otherUser)")
        }
        let systemProc = PortMonitor.evaluateTermination(pid: 201, processName: "Dock", ownerUID: 501, currentUID: 501, selfPID: 999)
        if case .requiresConfirmation = systemProc {} else {
            Issue.record("Expected system process to require confirmation, got \(systemProc)")
        }
        let devServer = PortMonitor.evaluateTermination(pid: 202, processName: "node", ownerUID: 501, currentUID: 501, selfPID: 999)
        #expect(devServer == .allowed)
    }

    @Test func resolvesGitBranchDetachedAndWorktree() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("argus-git-\(UUID().uuidString)")
        let nested = root.appendingPathComponent("repo/src/app")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let dotGit = root.appendingPathComponent("repo/.git")
        try fm.createDirectory(at: dotGit, withIntermediateDirectories: true)
        try "ref: refs/heads/feat/ports-branch\n".write(
            to: dotGit.appendingPathComponent("HEAD"),
            atomically: true,
            encoding: .utf8
        )
        #expect(PortMonitor.resolveGitBranch(fromDirectory: nested.path, fileManager: fm) == "feat/ports-branch")

        // Detached HEAD returns 7-char SHA.
        try "abcdef1234567890abcdef1234567890abcdef12\n".write(
            to: dotGit.appendingPathComponent("HEAD"),
            atomically: true,
            encoding: .utf8
        )
        #expect(PortMonitor.resolveGitBranch(fromDirectory: nested.path, fileManager: fm) == "abcdef1")

        // Worktree `.git` file pointing to external gitdir.
        let wtRepo = root.appendingPathComponent("worktree/sub")
        let wtGitDir = root.appendingPathComponent("actual-gitdir")
        try fm.createDirectory(at: wtRepo, withIntermediateDirectories: true)
        try fm.createDirectory(at: wtGitDir, withIntermediateDirectories: true)
        try "gitdir: \(wtGitDir.path)\n".write(
            to: root.appendingPathComponent("worktree/.git"),
            atomically: true,
            encoding: .utf8
        )
        try "ref: refs/heads/main\n".write(
            to: wtGitDir.appendingPathComponent("HEAD"),
            atomically: true,
            encoding: .utf8
        )
        #expect(PortMonitor.resolveGitBranch(fromDirectory: wtRepo.path, fileManager: fm) == "main")
    }

    @Test func detectsConflictingPortsAndOrdersDescendantsPostOrder() {
        let entries = [
            PortEntry(port: 3000, transport: .tcp, pid: 100, processName: "node"),
            PortEntry(port: 3000, transport: .tcp, pid: 200, processName: "next-server"),
            PortEntry(port: 5432, transport: .tcp, pid: 300, processName: "postgres"),
            PortEntry(port: 5432, transport: .udp, pid: 301, processName: "postgres-udp"),
        ]
        #expect(PortMonitor.conflictingPorts(in: entries) == [3000])

        // Tree: 10 -> [20, 30], 20 -> [40], cycle 40 -> 10 ignored safely.
        let parentMap: [Int32: Int32] = [20: 10, 30: 10, 40: 20, 10: 40]
        let order = PortMonitor.descendantPIDs(of: 10, parentByPID: parentMap)
        #expect(order == [40, 20, 30])
    }
}

@Suite
struct SyncProtocolTests {
    @Test func pairingPayloadRoundTripsCompactJSON() throws {
        let original = PairingPayload(
            hosts: ["192.168.1.42", "100.88.12.5"],
            port: SyncConstants.defaultPort,
            fp: "abcdef0123456789",
            tok: "secret-token",
            perm: .ro,
            name: "MacBook Air"
        )
        let json = try original.encodeCompactJSON()
        let decoded = try PairingPayload.decode(from: json)
        #expect(decoded == original)
    }

    @Test func syncFramesRoundTrip() throws {
        let snapshot = SystemSnapshot(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            cpu: CpuMetrics(usagePercent: 31.2),
            memory: MemoryMetrics(totalBytes: 16_000, usedBytes: 8_000, pressure: .nominal),
            network: NetworkThroughput(bytesPerSecondIn: 1024, bytesPerSecondOut: 256)
        )
        let ports = [PortEntry(port: 3000, transport: .tcp, pid: 1234, processName: "node", project: "web")]
        let frames: [SyncFrame] = [
            .hello(platform: "macos", argusVersion: "0.1.0", hostName: "Studio", permission: .ro),
            .snapshot(snapshot),
            .portsList(ports),
            .stopRequest(pid: 1234, port: 3000),
            .stopResult(ok: false, pid: 1234, reason: "Read-only pairing"),
            .error(code: "forbidden", message: "Nope"),
        ]
        let encoder = SyncFrame.makeEncoder()
        let decoder = SyncFrame.makeDecoder()
        for frame in frames {
            let data = try encoder.encode(frame)
            let decoded = try decoder.decode(SyncFrame.self, from: data)
            #expect(decoded == frame)
        }
    }
}

@Suite
struct SyncLoopbackTests {
    @Test(.timeLimit(.minutes(1)))
    func hostAndClientExchangePinnedTLSTelemetry() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("argus-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = HostSyncServer(port: 0, storageDirectory: tempDir, hostDisplayName: "Loopback Mac")
        try await server.start(advertiseBonjour: false, candidateHostsOverride: ["127.0.0.1"])
        defer { Task { await server.stop() } }

        let payload = try #require(await server.pairingPayload())
        let client = SyncClient()
        let events = await client.connect(
            hosts: payload.hosts,
            port: payload.port,
            fingerprint: payload.fp,
            token: payload.tok,
            perHostTimeout: .seconds(5)
        )

        let expectedSnapshot = SystemSnapshot(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            cpu: CpuMetrics(usagePercent: 55.5),
            memory: MemoryMetrics(totalBytes: 1000, usedBytes: 500, pressure: .nominal),
            network: NetworkThroughput(bytesPerSecondIn: 100, bytesPerSecondOut: 50)
        )
        let expectedPorts = [PortEntry(port: 8080, transport: .tcp, pid: 4242, processName: "python3", project: "api")]

        var gotHello = false
        var gotSnapshot = false
        var gotPorts = false
        var gotStopRejected = false

        for await event in events {
            switch event {
            case .stateChanged(.connected):
                await server.broadcast(snapshot: expectedSnapshot)
                await server.broadcast(ports: expectedPorts)
                try await client.sendStopRequest(pid: 4242, port: 8080)
            case let .hello(hostName, platform, permission):
                #expect(hostName == "Loopback Mac")
                #expect(platform == "macos")
                #expect(permission == .ro)
                gotHello = true
            case let .snapshot(snapshot):
                #expect(snapshot == expectedSnapshot)
                gotSnapshot = true
            case let .ports(ports):
                #expect(ports == expectedPorts)
                gotPorts = true
            case let .stopResult(ok, pid, _):
                #expect(!ok)
                #expect(pid == 4242)
                gotStopRejected = true
            case let .stateChanged(.failed(msg)):
                Issue.record("Loopback sync failed: \(msg)")
                break
            default:
                break
            }

            if gotHello && gotSnapshot && gotPorts && gotStopRejected {
                await client.disconnect()
                break
            }
        }

        #expect(gotHello)
        #expect(gotSnapshot)
        #expect(gotPorts)
        #expect(gotStopRejected)
    }

    @Test(.timeLimit(.minutes(1)))
    func hostKeepsHandlingFramesAfterWebSocketPing() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("argus-sync-ping-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = HostSyncServer(port: 0, storageDirectory: tempDir, hostDisplayName: "Ping Mac")
        try await server.start(advertiseBonjour: false, candidateHostsOverride: ["127.0.0.1"])
        defer { Task { await server.stop() } }

        let payload = try #require(await server.pairingPayload())
        let client = SyncClient()
        let events = await client.connect(
            hosts: payload.hosts,
            port: payload.port,
            fingerprint: payload.fp,
            token: payload.tok,
            perHostTimeout: .seconds(5)
        )

        var stopResults = 0
        for await event in events {
            switch event {
            case .stateChanged(.connected):
                try await client.sendPing()
                try await client.sendStopRequest(pid: 1111, port: 3000)
                try await client.sendPing()
                try await client.sendStopRequest(pid: 2222, port: 3001)
            case .stopResult:
                stopResults += 1
                if stopResults == 2 {
                    await client.disconnect()
                }
            case let .stateChanged(.failed(msg)):
                Issue.record("Ping loopback sync failed: \(msg)")
                break
            default:
                break
            }
            if stopResults == 2 { break }
        }
        #expect(stopResults == 2)
    }
}
