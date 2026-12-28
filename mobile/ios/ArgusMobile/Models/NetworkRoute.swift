import Foundation

/// How the viewer is reaching a host, inferred from the address it connected to.
enum NetworkRoute: String, Sendable, Equatable {
    case tailscale = "Tailscale"
    case lan = "LAN"

    init(host: String) {
        self = Self.isTailscale(host) ? .tailscale : .lan
    }

    var systemImage: String {
        switch self {
        case .tailscale: "point.3.connected.trianglepath.dotted"
        case .lan: "wifi"
        }
    }

    /// Tailscale hands out IPv4 addresses from the CGNAT block `100.64.0.0/10`
    /// (`100.64.*.*` through `100.127.*.*`). Its IPv6 ULA prefix and MagicDNS names are
    /// recognized as well, since hosts can be entered manually in either form.
    static func isTailscale(_ host: String) -> Bool {
        let address = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()

        let octets = address.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4 {
            let values = octets.compactMap { UInt8($0) }
            if values.count == 4 {
                return values[0] == 100 && (64...127).contains(values[1])
            }
        }

        if address.hasPrefix("fd7a:115c:a1e0:") {
            return true
        }
        return address.hasSuffix(".ts.net") || address.hasSuffix(".ts.net.")
    }
}
