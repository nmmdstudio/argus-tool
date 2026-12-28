import ArgusCore
import Foundation
import Observation
import Security

/// Persists paired remote host metadata in `UserDefaults` and bearer tokens in macOS Keychain.
@MainActor
@Observable
final class MacHostStore {
    private(set) var hosts: [PairedHost] = []

    private let defaults: UserDefaults
    private let defaultsKey = "argus.viewer.pairedHosts.v1"
    private let keychainService = "com.example.argus.viewer"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    @discardableResult
    func addHost(from payload: PairingPayload, fallbackName: String? = nil) -> PairedHost {
        let host = PairedHost(payload: payload, fallbackName: fallbackName)
        if let existingIdx = hosts.firstIndex(where: { $0.fingerprint == host.fingerprint }) {
            let previous = hosts[existingIdx]
            deleteToken(for: previous)
            hosts[existingIdx] = host
        } else {
            hosts.append(host)
        }
        saveToken(payload.tok, for: host)
        persist()
        return host
    }

    func removeHost(_ host: PairedHost) {
        deleteToken(for: host)
        hosts.removeAll { $0.id == host.id }
        persist()
    }

    func token(for host: PairedHost) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: host.id.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func saveToken(_ token: String, for host: PairedHost) {
        deleteToken(for: host)
        let data = Data(token.utf8)
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: host.id.uuidString,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        _ = SecItemAdd(attributes as CFDictionary, nil)
    }

    private func deleteToken(for host: PairedHost) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: host.id.uuidString,
        ]
        _ = SecItemDelete(query as CFDictionary)
    }

    private func load() {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([PairedHost].self, from: data) else {
            hosts = []
            return
        }
        hosts = decoded
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}
