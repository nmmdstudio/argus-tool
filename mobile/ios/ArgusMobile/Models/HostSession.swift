import ArgusShared
import Foundation
import Observation

/// Live connection to one paired host: owns the `SyncClient`, folds its events into
/// observable state, and keeps a rolling history for the sparklines.
@MainActor
@Observable
final class HostSession {
    /// One point of a rolling sparkline. `id` increases by one per snapshot.
    struct Sample: Identifiable, Equatable {
        let id: Int
        let value: Double
    }

    /// Transient result shown after a stop request or a host-reported error.
    struct Notice: Equatable {
        var isError: Bool
        var text: String
    }

    /// Why the session isn't connected.
    enum Failure: Equatable {
        /// No bearer token in the Keychain for this host; retrying can't help.
        case missingToken
        /// The host couldn't be reached or dropped the link. Carries `SyncClient`'s detail.
        case connection(String)
    }

    static let historyCapacity = 60
    /// Newest alerts stay at the front; older events trim off the back.
    static let alertCapacity = 10

    private(set) var state: SyncConnectionState = .disconnected
    /// Most recent connection failure; kept until the next successful connect so it stays
    /// readable while the session retries in the background.
    private(set) var lastFailure: Failure?
    /// Permission the host granted in its `hello` frame. `nil` until negotiated.
    private(set) var permission: SyncPermission?
    private(set) var remoteName: String?
    private(set) var remotePlatform: String?
    private(set) var snapshot: SystemSnapshot?
    private(set) var cpuHistory: [Sample] = []
    private(set) var memoryHistory: [Sample] = []
    private(set) var ports: [PortEntry] = []
    /// Sustained-threshold alerts fired by the host's telemetry, newest first and
    /// capped at `alertCapacity`. Survives a dropped link (they explain the drop);
    /// only an explicit disconnect or dismissal removes them.
    private(set) var activeAlerts: [AlertEvent] = []
    /// PIDs with a stop request in flight.
    private(set) var pendingStops: Set<Int32> = []
    var notice: Notice?

    /// Client for the current connection attempt. A new one is made per attempt: a finished
    /// `SyncClient` stream disconnects its client asynchronously, which could otherwise tear
    /// down a connection started on the same client right afterwards.
    @ObservationIgnored private var client: SyncClient?
    @ObservationIgnored private var sampleCount = 0
    /// Breach timers and cooldown state — mutable engine internals, not observable UI state.
    @ObservationIgnored private var alertEngine = AlertEngine()

    var isConnected: Bool {
        if case .connected = state { true } else { false }
    }

    /// Connects and streams until the surrounding task is cancelled, reconnecting with
    /// backoff when the link drops (phone locked, Wi-Fi roam, host restarted).
    func run(host: PairedHost, token: String?) async {
        guard let token, !token.isEmpty else {
            lastFailure = .missingToken
            state = .failed("Missing pairing token")
            return
        }

        let initialBackoff = Duration.seconds(2)
        let maxBackoff = Duration.seconds(15)
        var backoff = initialBackoff

        while !Task.isCancelled {
            let client = SyncClient()
            self.client = client
            let events = await client.connect(
                hosts: host.hosts,
                port: host.port,
                fingerprint: host.fingerprint,
                token: token
            )
            for await event in events {
                if case .stateChanged(.connected) = event {
                    backoff = initialBackoff
                }
                handle(event)
            }
            await client.disconnect()

            guard !Task.isCancelled else { break }
            try? await Task.sleep(for: backoff)
            backoff = min(backoff * 2, maxBackoff)
        }
    }

    func disconnect() async {
        await client?.disconnect()
        client = nil
        connectionEnded()
        // An explicit disconnect means the viewer is done with this host:
        // alerts go with the session.
        activeAlerts.removeAll()
        state = .disconnected
    }

    /// Removes one alert (its per-card ✕ button).
    func dismissAlert(_ id: UUID) {
        activeAlerts.removeAll { $0.id == id }
    }

    /// Removes every alert (the "Clear" button).
    func clearAlerts() {
        activeAlerts.removeAll()
    }

    /// Asks the host to stop the process behind `entry`. Only valid with `.rw` permission;
    /// the host re-checks and answers with a `stopResult`.
    func stop(_ entry: PortEntry) async {
        guard permission == .rw else { return }
        pendingStops.insert(entry.pid)
        do {
            guard let client else { throw SyncClientError.notConnected }
            try await client.sendStopRequest(pid: entry.pid, port: entry.port)
        } catch {
            pendingStops.remove(entry.pid)
            let reason = if case SyncClientError.notConnected = error {
                "not connected to the host"
            } else {
                error.localizedDescription
            }
            notice = Notice(isError: true, text: "Couldn't send the stop request: \(reason).")
        }
    }

    private func handle(_ event: SyncEvent) {
        switch event {
        case let .stateChanged(newState):
            state = newState
            switch newState {
            case .connected:
                lastFailure = nil
            case let .failed(message):
                lastFailure = .connection(message)
                connectionEnded()
            case .disconnected:
                connectionEnded()
            case .connecting:
                break
            }

        case let .hello(hostName, platform, permission):
            remoteName = hostName
            remotePlatform = platform
            self.permission = permission

        case let .snapshot(snapshot):
            self.snapshot = snapshot
            record(snapshot)
            recordAlerts(
                alertEngine.evaluate(snapshot: snapshot, ports: ports, now: snapshot.timestamp)
            )

        case let .ports(entries):
            ports = entries.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
            pendingStops.formIntersection(entries.map(\.pid))
            // Re-evaluating on the ports frame too makes duplicate-port alerts fire
            // promptly instead of waiting for the next snapshot (up to a second later).
            if let snapshot {
                recordAlerts(
                    alertEngine.evaluate(snapshot: snapshot, ports: entries, now: Date())
                )
            }

        case let .stopResult(ok, pid, reason):
            pendingStops.remove(pid)
            if ok {
                notice = Notice(isError: false, text: "Stopped process \(pid).")
            } else {
                notice = Notice(
                    isError: true,
                    text: "Couldn't stop process \(pid): \(reason ?? "the host refused the request")."
                )
            }

        case let .error(code, message):
            notice = Notice(isError: true, text: "\(message) (\(code))")
        }
    }

    private func connectionEnded() {
        permission = nil
        pendingStops.removeAll()
        // Breach timers and cooldowns belong to the link that just ended; a reconnect
        // evaluates from a clean slate. `AlertEngine` has no reset() — it is a value
        // type, so a fresh instance is the reset. Fired events stay visible: they
        // explain what was happening when the link dropped (DESIGN.md §1.1.5).
        alertEngine = AlertEngine()
    }

    /// Prepends freshly fired events, newest first, and trims the list to capacity.
    private func recordAlerts(_ events: [AlertEvent]) {
        guard !events.isEmpty else { return }
        activeAlerts = events + activeAlerts
        if activeAlerts.count > Self.alertCapacity {
            activeAlerts.removeLast(activeAlerts.count - Self.alertCapacity)
        }
    }

    private func record(_ snapshot: SystemSnapshot) {
        sampleCount += 1
        cpuHistory = Self.appending(
            Sample(id: sampleCount, value: snapshot.cpu.usagePercent),
            to: cpuHistory
        )
        memoryHistory = Self.appending(
            Sample(id: sampleCount, value: TelemetryFormat.memoryPercent(snapshot.memory)),
            to: memoryHistory
        )
    }

    private static func appending(_ sample: Sample, to history: [Sample]) -> [Sample] {
        var history = history
        history.append(sample)
        if history.count > historyCapacity {
            history.removeFirst(history.count - historyCapacity)
        }
        return history
    }
}
