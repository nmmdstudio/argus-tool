import ArgusCore
import Foundation
import Testing

// ADR-0007 foundations: the module models' Codable round-trips (they are the
// sync-v1 §6.1 wire contract), the remote-action safety matrix, and the
// ModuleRegistry seam (registration, availability, resilient sampling, and
// the usage opt-in filter).

@Suite
struct WorkstationModuleTests {

    // -- helpers ------------------------------------------------------------

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func snapshot(moduleID: String) -> ModuleSnapshot {
        ModuleSnapshot(
            moduleID: moduleID,
            timestamp: Date(timeIntervalSince1970: 1_767_225_600),
            status: "ok",
            summary: "Ollama · qwen3:14b · 81.4 tok/s",
            metrics: [
                "decodeTokPerSec": .number(81.4),
                "ttftMillis": .number(213),
                "engineRunning": .bool(true),
                "bottleneck": .text("VRAM spill"),
            ]
        )
    }

    /// Test double for the `WorkstationModule` seam: cheap, Sendable, and
    /// able to play every availability/failure combination.
    private struct StubModule: WorkstationModule {
        enum SampleError: Error, Sendable { case offline }

        let id: String
        let displayName = "Stub"
        let sampleInterval = Duration.seconds(2)
        let actions: [ModuleActionDescriptor] = []
        let availabilityResult: ModuleAvailability
        let snapshot: ModuleSnapshot
        var sampleError: SampleError? = nil

        func availability() async -> ModuleAvailability {
            availabilityResult
        }

        func sample() async throws -> ModuleSnapshot {
            if let sampleError { throw sampleError }
            return snapshot
        }
    }

    // -- ModuleModels Codable round-trips -------------------------------------

    @Test(
        arguments: [
            ModuleAvailability.available,
            .notInstalled,
            .needsPermission("Full Disk Access"),
        ]
    )
    func availabilityRoundTrips(_ availability: ModuleAvailability) throws {
        #expect(try roundTrip(availability) == availability)
    }

    @Test func actionRiskUsesWireStrings() throws {
        #expect(ModuleActionRisk.read.rawValue == "read")
        #expect(ModuleActionRisk.localWrite.rawValue == "local-write")
        #expect(ModuleActionRisk.destructive.rawValue == "destructive")
        #expect(try roundTrip(ModuleActionRisk.destructive) == .destructive)
    }

    @Test func actionDescriptorRoundTrips() throws {
        let descriptor = ModuleActionDescriptor(
            id: "unload-model",
            title: "Unload model",
            risk: .localWrite,
            targetRequired: true
        )
        #expect(try roundTrip(descriptor) == descriptor)
        #expect(descriptor.id == "unload-model")  // Identifiable
    }

    @Test func metricValueRoundTrips() throws {
        let values: [ModuleMetricValue] = [.number(81.4), .text("VRAM spill"), .bool(true)]
        for value in values {
            #expect(try roundTrip(value) == value)
        }
    }

    @Test func metricValuesEncodeAsTypedSingleKeyObjects() throws {
        let data = try JSONEncoder().encode(["decodeTokPerSec": ModuleMetricValue.number(81.4)])
        #expect(String(decoding: data, as: UTF8.self) == #"{"decodeTokPerSec":{"number":81.4}}"#)
    }

    @Test func moduleSnapshotRoundTrips() throws {
        let snapshot = Self.snapshot(moduleID: "localai")
        #expect(try roundTrip(snapshot) == snapshot)
    }

    @Test func workstationEventRoundTrips() throws {
        let event = WorkstationEvent(
            id: try #require(UUID(uuidString: "12345678-1234-5678-1234-567812345678")),
            timestamp: Date(timeIntervalSince1970: 1_767_225_600),
            moduleID: "workstation",
            kind: "cert-expiring",
            text: "iOS dist cert expires in 9 days."
        )
        #expect(try roundTrip(event) == event)
    }

    // -- RemoteActionPolicy matrix (ADR-0007) ---------------------------------

    @Test(
        arguments: [
            // Reads are permitted on both permissions, for any module.
            ("localai", ModuleActionRisk.read, SyncPermission.ro, true),
            ("storage", ModuleActionRisk.read, SyncPermission.ro, true),
            ("vms", ModuleActionRisk.read, SyncPermission.rw, true),
            // local-write requires .rw.
            ("localai", ModuleActionRisk.localWrite, SyncPermission.ro, false),
            ("localai", ModuleActionRisk.localWrite, SyncPermission.rw, true),
            // destructive requires .rw…
            ("containers", ModuleActionRisk.destructive, SyncPermission.ro, false),
            ("containers", ModuleActionRisk.destructive, SyncPermission.rw, true),
            // …and is NEVER remote for vms / storage, even with .rw.
            ("vms", ModuleActionRisk.destructive, SyncPermission.ro, false),
            ("vms", ModuleActionRisk.destructive, SyncPermission.rw, false),
            ("storage", ModuleActionRisk.destructive, SyncPermission.rw, false),
        ]
    )
    func remoteActionPolicy(
        moduleID: String,
        risk: ModuleActionRisk,
        permission: SyncPermission,
        expected: Bool
    ) {
        #expect(
            RemoteActionPolicy.isAllowedRemotely(
                moduleID: moduleID,
                risk: risk,
                permission: permission
            ) == expected
        )
    }

    @Test func destructiveBlockedModulesAreVmsAndStorage() {
        #expect(RemoteActionPolicy.remoteDestructiveBlockedModules == ["vms", "storage"])
    }

    // -- ModuleRegistry -------------------------------------------------------

    @Test func registryListsRegisteredIDsSorted() async {
        let registry = ModuleRegistry()
        await registry.register(
            StubModule(id: "localai", availabilityResult: .available, snapshot: Self.snapshot(moduleID: "localai"))
        )
        await registry.register(
            StubModule(id: "containers", availabilityResult: .available, snapshot: Self.snapshot(moduleID: "containers"))
        )
        #expect(await registry.registeredIDs() == ["containers", "localai"])
    }

    @Test func registryReplacesModulesWithTheSameID() async {
        let registry = ModuleRegistry()
        await registry.register(
            StubModule(id: "localai", availabilityResult: .available, snapshot: Self.snapshot(moduleID: "localai"))
        )
        await registry.register(
            StubModule(id: "localai", availabilityResult: .notInstalled, snapshot: Self.snapshot(moduleID: "localai"))
        )
        #expect(await registry.registeredIDs() == ["localai"])
        #expect(await registry.availabilityMap() == ["localai": .notInstalled])
    }

    @Test func registryAvailabilityMapCoversEveryModule() async {
        let registry = ModuleRegistry()
        await registry.register(
            StubModule(id: "localai", availabilityResult: .available, snapshot: Self.snapshot(moduleID: "localai"))
        )
        await registry.register(
            StubModule(id: "workstation", availabilityResult: .needsPermission("Full Disk Access"), snapshot: Self.snapshot(moduleID: "workstation"))
        )
        await registry.register(
            StubModule(id: "tailnet", availabilityResult: .notInstalled, snapshot: Self.snapshot(moduleID: "tailnet"))
        )
        #expect(
            await registry.availabilityMap()
                == [
                    "localai": .available,
                    "workstation": .needsPermission("Full Disk Access"),
                    "tailnet": .notInstalled,
                ]
        )
    }

    @Test func sampleAvailableSkipsUnavailableModulesAndSurvivesFailures() async {
        let registry = ModuleRegistry()
        let good = Self.snapshot(moduleID: "localai")
        await registry.register(
            StubModule(id: "localai", availabilityResult: .available, snapshot: good)
        )
        // Throws on every sample: must not stop the other modules.
        await registry.register(
            StubModule(
                id: "containers",
                availabilityResult: .available,
                snapshot: Self.snapshot(moduleID: "containers"),
                sampleError: .offline
            )
        )
        // Unavailable: skipped without sampling.
        await registry.register(
            StubModule(id: "tailnet", availabilityResult: .notInstalled, snapshot: Self.snapshot(moduleID: "tailnet"))
        )
        #expect(await registry.sampleAvailable() == ["localai": good])
    }

    @Test func filterForSyncStripsUsageUnlessOptedIn() {
        let snapshots = [
            "localai": Self.snapshot(moduleID: "localai"),
            "usage": Self.snapshot(moduleID: "usage"),
        ]
        #expect(Array(ModuleRegistry.filterForSync(snapshots).keys) == ["localai"])
        #expect(ModuleRegistry.filterForSync(snapshots, shareUsageWithDevices: true) == snapshots)
        // usage absent already -> unchanged, no crash.
        let usageFree = ["localai": snapshots["localai"]!]
        #expect(ModuleRegistry.filterForSync(usageFree) == usageFree)
    }
}
