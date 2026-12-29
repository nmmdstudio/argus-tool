import ArgusShared

/// One Phase 6 workstation module (ADR-0007, `ARCHITECTURE.md` §10).
///
/// Modules run in the agent's user context — no new privileges; anything
/// needing root reuses the existing read-only helper through a separate ADR
/// (ADR-0002 precedent). `sample()` must stay cheap: the registry samples
/// modules sequentially, so one slow sample delays the bus for everyone.
public protocol WorkstationModule: Sendable {
    /// Locked `ARCHITECTURE.md` §10 id: "localai", "usage", "containers",
    /// "vms", "tailnet", "workstation", "storage", "digest".
    var id: String { get }
    var displayName: String { get }
    /// Cadence the collector bus samples this module at.
    var sampleInterval: Duration { get }
    /// Actions this module exposes; each declares its risk for the
    /// remote-action policy below.
    var actions: [ModuleActionDescriptor] { get }
    func availability() async -> ModuleAvailability
    func sample() async throws -> ModuleSnapshot
}

/// Remote-action safety matrix for module actions over sync (ADR-0007,
/// sync-protocol-v1 §6.1): `read` is allowed on `ro` and `rw`; `local-write`
/// and `destructive` require `.rw`; and `destructive` is never available
/// remotely for `vms` and `storage`, regardless of pairing.
public enum RemoteActionPolicy {
    /// Modules whose `destructive` actions are never available remotely
    /// (AGENTS.md product rule — too costly to misfire over the wire).
    public static let remoteDestructiveBlockedModules: Set<String> = ["vms", "storage"]

    public static func isAllowedRemotely(
        moduleID: String,
        risk: ModuleActionRisk,
        permission: SyncPermission
    ) -> Bool {
        guard risk != .read else { return true }
        guard permission == .rw else { return false }
        if risk == .destructive, remoteDestructiveBlockedModules.contains(moduleID) {
            return false
        }
        return true
    }
}

/// Registry of the host's installed modules — the one seam the collector bus
/// and the sync server both sample through (ADR-0007). An actor so concurrent
/// sampling tasks share it safely under Swift 6 checking.
public actor ModuleRegistry {
    private var modules: [String: any WorkstationModule] = [:]

    public init() {}

    /// Registers one module, replacing any earlier module with the same id.
    public func register(_ module: any WorkstationModule) {
        modules[module.id] = module
    }

    /// Registered module ids, sorted so section order is deterministic.
    public func registeredIDs() -> [String] {
        modules.keys.sorted()
    }

    /// Current availability per module id.
    public func availabilityMap() async -> [String: ModuleAvailability] {
        var availability: [String: ModuleAvailability] = [:]
        for id in modules.keys.sorted() {
            guard let module = modules[id] else { continue }
            availability[id] = await module.availability()
        }
        return availability
    }

    /// Samples every available module. Unavailable modules are skipped, and
    /// individual errors are swallowed, so one failing module never stops the
    /// others (ADR-0007).
    public func sampleAvailable() async -> [String: ModuleSnapshot] {
        var snapshots: [String: ModuleSnapshot] = [:]
        for id in modules.keys.sorted() {
            guard let module = modules[id], await module.availability() == .available else { continue }
            do {
                snapshots[id] = try await module.sample()
            } catch {
                continue
            }
        }
        return snapshots
    }

    /// Strips the `usage` module unless the user opted in to "Share usage with
    /// my devices" (AGENTS.md: usage logs never leave the device by default).
    /// Hosts apply this before encoding any sync frame.
    public static func filterForSync(
        _ snapshots: [String: ModuleSnapshot],
        shareUsageWithDevices: Bool = false
    ) -> [String: ModuleSnapshot] {
        guard !shareUsageWithDevices else { return snapshots }
        var shareable = snapshots
        shareable.removeValue(forKey: "usage")
        return shareable
    }
}
