import ArgusShared
import Foundation
import Observation
import Security

/// Paired hosts known to this device.
///
/// Host metadata (`PairedHost`) is persisted as JSON in `UserDefaults`. Bearer tokens are
/// secrets and live only in the Keychain, keyed by `host.id.uuidString`.
@MainActor
@Observable
final class HostStore {
    private(set) var hosts: [PairedHost] = []

    @ObservationIgnored private let defaults: UserDefaults

    private static let hostsKey = "argus.pairedHosts.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hosts = Self.loadHosts(from: defaults)
        // Keychain items outlive an app deletion while UserDefaults does not, so drop any
        // token that no longer belongs to a known host.
        KeychainTokenStore.removeAll(except: Set(hosts.map(\.id.uuidString)))
    }

    /// Pairs a host from a decoded QR / manual payload.
    ///
    /// Pairing again with a Mac that is already known (same certificate fingerprint) updates
    /// that entry in place instead of creating a duplicate. Throws if the token cannot be
    /// written to the Keychain, in which case nothing is saved.
    @discardableResult
    func addHost(from payload: PairingPayload) throws -> PairedHost {
        let existingIndex = hosts.firstIndex { $0.fingerprint == payload.fp.lowercased() }
        let existing = existingIndex.map { hosts[$0] }
        let host = PairedHost(
            payload: payload,
            id: existing?.id ?? UUID(),
            fallbackName: existing?.name
        )

        try KeychainTokenStore.setToken(payload.tok, account: host.id.uuidString)

        if let existingIndex {
            hosts[existingIndex] = host
        } else {
            hosts.append(host)
        }
        persist()
        return host
    }

    /// The bearer token for `host`, or `nil` if the Keychain has none (e.g. restored backup).
    func token(for host: PairedHost) -> String? {
        KeychainTokenStore.token(account: host.id.uuidString)
    }

    func removeHost(_ host: PairedHost) {
        KeychainTokenStore.removeToken(account: host.id.uuidString)
        hosts.removeAll { $0.id == host.id }
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        defaults.set(data, forKey: Self.hostsKey)
    }

    private static func loadHosts(from defaults: UserDefaults) -> [PairedHost] {
        guard
            let data = defaults.data(forKey: hostsKey),
            let hosts = try? JSONDecoder().decode([PairedHost].self, from: data)
        else {
            return []
        }
        return hosts
    }
}

struct KeychainError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
        return "Couldn't save the pairing token to the Keychain (\(detail))."
    }
}

/// Generic-password Keychain items holding one sync bearer token per paired host.
private enum KeychainTokenStore {
    private static let service = "com.example.argus.mobile.sync-token"

    private static func query(account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        return query
    }

    static func setToken(_ token: String, account: String) throws {
        let data = Data(token.utf8)
        var attributes = query(account: account)
        attributes[kSecValueData as String] = data
        // Tokens are only needed while the app is in use and must not migrate to other devices.
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(
                query(account: account) as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            )
        }
        guard status == errSecSuccess else {
            throw KeychainError(status: status)
        }
    }

    static func token(account: String) -> String? {
        var query = query(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard
            SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
            let data = item as? Data
        else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func removeToken(account: String) {
        SecItemDelete(query(account: account) as CFDictionary)
    }

    static func removeAll(except keptAccounts: Set<String>) {
        var query = query()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll

        var items: CFTypeRef?
        guard
            SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
            let entries = items as? [[String: Any]]
        else {
            return
        }
        for entry in entries {
            guard let account = entry[kSecAttrAccount as String] as? String else { continue }
            if !keptAccounts.contains(account) {
                removeToken(account: account)
            }
        }
    }
}
