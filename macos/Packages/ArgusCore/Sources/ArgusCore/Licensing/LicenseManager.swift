import Foundation

/// Free vs. Pro licensing (ROADMAP M6): Lemon Squeezy license-key validation
/// with a 14-day offline grace period, persisted as JSON in `app_config`
/// (`shared/specs/analytics-ping-v1.md`-style minimal persistence — the
/// `LicenseManager.configKey` row of the store's `app_config` table).

// MARK: - Feature gate

/// Every user-facing capability, classified Free vs. Pro.
public enum ArgusFeature: String, CaseIterable, Sendable {
    case localMonitoring
    case devToolkit
    case csvJsonExport
    case tier1LanVpnFleet
    case extendedTrends
    case customAlertRules
    case proStatelessRelay

    /// `false` for the Free tier (ROADMAP M6: local monitoring, dev toolkit,
    /// CSV/JSON export, LAN/VPN Fleet View); `true` for Pro features.
    public var requiresPro: Bool {
        switch self {
        case .localMonitoring, .devToolkit, .csvJsonExport, .tier1LanVpnFleet:
            false
        case .extendedTrends, .customAlertRules, .proStatelessRelay:
            true
        }
    }
}

// MARK: - State

public enum LicenseTier: String, Sendable, Equatable, Codable {
    case free, pro
}

/// The persisted license state machine.
public enum LicenseState: Sendable, Equatable, Codable {
    /// Never activated (or activation failed).
    case free
    /// Activated and valid, including the 14-day offline grace window.
    case pro(maskedKey: String, validatedAt: Date, offlineGraceUntil: Date)
    /// Was Pro, but the offline grace window elapsed without a revalidation.
    case graceExpired(maskedKey: String)

    /// `.pro` only while actually valid; a grace expiry degrades to Free.
    public var tier: LicenseTier {
        switch self {
        case .free, .graceExpired: .free
        case .pro: .pro
        }
    }
}

// MARK: - Manager

/// Pure licensing logic — no storage or networking of its own. The store row
/// and the Lemon Squeezy call are injected by callers (see `activate`).
public struct LicenseManager: Sendable {
    /// Offline grace window after each successful validation (spec: 14 days).
    public static let offlineGraceInterval: TimeInterval = 14 * 24 * 60 * 60

    /// `app_config` key the persisted JSON lives under.
    public static let configKey = "license_state_json"

    /// Lemon Squeezy license-key validation endpoint.
    public static let lemonSqueezyValidateURL = URL(string: "https://api.lemonsqueezy.com/v1/licenses/validate")!

    /// Mask a license key for display: keep the last 4 characters, mask the
    /// prefix (`"••••-XXXX"`). Short keys keep whatever they have; empty or
    /// whitespace-only input stays empty.
    public static func maskKey(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return "••••-" + trimmed.suffix(4)
    }

    /// Apply the offline-grace rule: a `.pro` state whose grace window is in
    /// the past becomes `.graceExpired`; everything else passes through.
    public static func effectiveState(_ stored: LicenseState, now: Date = .now) -> LicenseState {
        if case let .pro(maskedKey, _, offlineGraceUntil) = stored,
           now > offlineGraceUntil {
            return .graceExpired(maskedKey: maskedKey)
        }
        return stored
    }

    /// Feature gate: Free-tier features are always unlocked; Pro features are
    /// unlocked only while the (effective) state is `.pro`.
    public static func isUnlocked(
        _ feature: ArgusFeature,
        state: LicenseState,
        now: Date = .now
    ) -> Bool {
        guard feature.requiresPro else { return true }
        if case .pro = effectiveState(state, now: now) { return true }
        return false
    }

    /// Activate a license key against Lemon Squeezy (validator injectable).
    ///
    /// - Trims the key; an empty key returns `.free` without validating.
    /// - `validate` defaults to a POST of `{ "license_key", "instance_name" }`
    ///   decoding `{ "valid": Bool }` from the Lemon Squeezy API.
    /// - `true` → `.pro` masked with `maskKey(key)`, grace until
    ///   `now + offlineGraceInterval`; `false` or any thrown error → `.free`.
    public static func activate(
        key: String,
        instanceName: String,
        now: Date = .now,
        validate: (@Sendable (String, String) async throws -> Bool)? = nil
    ) async -> LicenseState {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .free }

        let validator = validate ?? defaultValidate
        do {
            if try await validator(trimmed, instanceName) {
                return .pro(
                    maskedKey: maskKey(trimmed),
                    validatedAt: now,
                    offlineGraceUntil: now.addingTimeInterval(offlineGraceInterval)
                )
            }
        } catch {
            // Network/decode failures never escalate: fall through to `.free`
            // so activation is safe to retry on the next launch.
        }
        return .free
    }

    /// JSON persistence (ISO-8601 dates) for the `app_config` row.
    public static func encodeState(_ state: LicenseState) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(state), as: UTF8.self)
    }

    public static func decodeState(from json: String) throws -> LicenseState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(LicenseState.self, from: Data(json.utf8))
    }

    /// Default Lemon Squeezy transport: JSON POST, decode `{"valid": bool}`.
    /// Delivery problems surface as thrown errors to `activate`, which maps
    /// them to `.free`.
    private static func defaultValidate(key: String, instanceName: String) async throws -> Bool {
        var request = URLRequest(url: lemonSqueezyValidateURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10
        request.httpBody = try JSONEncoder().encode([
            "license_key": key,
            "instance_name": instanceName,
        ])

        struct Response: Decodable {
            let valid: Bool
        }
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONDecoder().decode(Response.self, from: data).valid
    }
}
