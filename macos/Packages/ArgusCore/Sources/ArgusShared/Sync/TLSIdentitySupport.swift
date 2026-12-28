import CryptoKit
import Foundation
import Network
import Security

/// TLS fingerprint pinning and bearer-auth WebSocket helpers shared across macOS and iOS.
public enum TLSIdentitySupport {
    /// Lowercase SHA-256 hex digest of a DER-encoded `SecCertificate`.
    public static func sha256Hex(of certificate: SecCertificate) -> String {
        let data = SecCertificateCopyData(certificate) as Data
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Constant-time string comparison (prevents timing leaks on tokens and fingerprints).
    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        let minCount = min(a.count, b.count)
        for index in 0..<minCount {
            diff |= a[index] ^ b[index]
        }
        return diff == 0
    }

    /// Returns `NWProtocolTLS.Options` that accepts a self-signed host certificate
    /// ONLY if its leaf certificate's SHA-256 digest matches `expectedFingerprintHex`.
    public static func makePinnedTLSOptions(expectedFingerprintHex: String) -> NWProtocolTLS.Options {
        let expected = expectedFingerprintHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tlsOptions = NWProtocolTLS.Options()
        let queue = DispatchQueue(label: "argus.tls.verify")

        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard
                let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                let leaf = chain.first
            else {
                complete(false)
                return
            }
            let actual = sha256Hex(of: leaf)
            complete(constantTimeEqual(actual, expected))
        }, queue)

        return tlsOptions
    }

    /// Returns `NWProtocolWebSocket.Options` configured with the viewer bearer token.
    public static func makeClientWebSocketOptions(token: String) -> NWProtocolWebSocket.Options {
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.setAdditionalHeaders([
            ("Authorization", "Bearer \(token)")
        ])
        return wsOptions
    }
}
