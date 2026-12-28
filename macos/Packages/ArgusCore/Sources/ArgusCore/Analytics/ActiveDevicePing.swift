import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The one and only outbound analytics call Argus ever makes: an active-device
/// heartbeat counting installs by platform (ARCHITECTURE.md §8). No personal,
/// hardware, or usage telemetry — ever.
public enum ActiveDevicePing {
    /// Platforms as spelled in `shared/specs/analytics-ping-v1.md`.
    public enum Platform: String, Sendable, Codable {
        case macOS = "macos"
        case linux
        case windows
        case ios
        case android
    }

    /// Exactly the fields the spec allows — adding anything here requires a spec
    /// change first (`shared/specs/analytics-ping-v1.md`, ROADMAP M0).
    public struct Payload: Sendable, Equatable, Codable {
        public let installID: UUID
        public let platform: Platform

        public init(installID: UUID, platform: Platform) {
            self.installID = installID
            self.platform = platform
        }

        enum CodingKeys: String, CodingKey {
            case installID = "install_id"
            case platform
        }
    }

    /// Send at most once every 24h (spec throttle).
    public static let throttleInterval: TimeInterval = 24 * 60 * 60

    /// `app_config` keys (shared/schema/v1.sql) used for ping bookkeeping.
    public static let installIDKey = "install_id"
    public static let optOutKey = "analytics_opt_out"
    public static let lastPingMillisKey = "analytics_last_ping_ms"

    /// A random UUIDv4 minted once on first launch — never hardware-, MAC-, or
    /// account-derived.
    public static func newInstallID() -> UUID {
        UUID()
    }

    /// Throttle rule: due when never sent, or ≥24h since the last send.
    public static func isDue(lastPingAt: Date?, now: Date = .now) -> Bool {
        guard let lastPingAt else { return true }
        return now.timeIntervalSince(lastPingAt) >= throttleInterval
    }

    /// The result of a ``sendIfDue`` attempt. Delivery is fire-and-forget, so
    /// this never throws — failures are reported here and dropped silently.
    public enum PingOutcome: Sendable, Equatable {
        case skippedOptOut
        case skippedThrottled
        case skippedNoEndpoint
        case sent(UUID)
        case failed(String)
    }

    /// Delivers the heartbeat when the spec allows it right now
    /// (`shared/specs/analytics-ping-v1.md`). Never throws.
    ///
    /// - Opt-out wins over everything: no ping, not even an install ID minted.
    /// - The install ID is seeded on first launch even when no endpoint is
    ///   configured yet, so it stays stable once delivery begins.
    /// - Skips when the last successful ping is < 24h old, and treats a
    ///   negative delta (clock jumped backwards, spec §4) as not-due.
    /// - Retries exactly once, immediately, after a failed first attempt.
    public static func sendIfDue(
        endpoint: URL?,
        platform: Platform,
        now: Date = .now,
        readConfig: @Sendable (String) async -> String?,
        writeConfig: @Sendable (String, String) async -> Void,
        send: (@Sendable (URL, Data) async throws -> Int)? = nil
    ) async -> PingOutcome {
        // 1. Opt-out check — no ping is attempted at all.
        if await readConfig(optOutKey) == "true" {
            return .skippedOptOut
        }

        // 2. Reuse the persisted install ID, or mint + persist a fresh UUIDv4.
        let installID: UUID
        if let stored = await readConfig(installIDKey), let uuid = UUID(uuidString: stored) {
            installID = uuid
        } else {
            installID = newInstallID()
            await writeConfig(installIDKey, installID.uuidString)
        }

        // 3. No endpoint configured yet — the ID above is seeded for later.
        guard let endpoint else {
            return .skippedNoEndpoint
        }

        // 4. Throttle: skip when the last success is < 24h old, and treat a
        //    negative delta (clock jumped backwards) as not-due (spec §4).
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        if let lastRaw = await readConfig(lastPingMillisKey), let lastMs = Int64(lastRaw) {
            if lastMs > nowMs {
                return .skippedThrottled
            }
            if nowMs - lastMs < Int64(throttleInterval * 1000) {
                return .skippedThrottled
            }
        }

        // 5. The spec-minimal payload — nothing else may be added.
        let body: Data
        do {
            body = try JSONEncoder().encode(Payload(installID: installID, platform: platform))
        } catch {
            return .failed("payload encoding failed: \(error)")
        }

        // 6. Deliver — injected transport in tests, URLSession in production.
        let deliver: @Sendable (URL, Data) async throws -> Int
        if let send {
            deliver = send
        } else {
            deliver = { url, data in try await defaultSend(url: url, body: data) }
        }

        // 7. One immediate retry, then give up until the next eligible launch.
        var lastReason = "unknown delivery failure"
        for _ in 0..<2 {
            do {
                let status = try await deliver(endpoint, body)
                if (200...299).contains(status) {
                    // 8. Success — record the attempt time for the throttle.
                    await writeConfig(lastPingMillisKey, "\(nowMs)")
                    return .sent(installID)
                }
                lastReason = "HTTP \(status)"
            } catch {
                lastReason = String(describing: error)
            }
        }
        return .failed(lastReason)
    }

    /// Default fire-and-forget transport: JSON POST, 10s timeout, returns the
    /// HTTP status code so the caller can apply the 2xx rule and retry policy.
    private static func defaultSend(url: URL, body: Data) async throws -> Int {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10
        request.httpBody = body

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DeliveryError.nonHTTPResponse
        }
        return http.statusCode
    }

    private enum DeliveryError: Error, CustomStringConvertible {
        case nonHTTPResponse

        var description: String {
            switch self {
            case .nonHTTPResponse:
                return "endpoint returned a non-HTTP response"
            }
        }
    }
}
