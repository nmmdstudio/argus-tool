#if os(macOS)
import Darwin
import Foundation

/// Detects local LAN and Tailscale/CGNAT IPv4 addresses via `getifaddrs` (no Tailscale SDK).
public enum NetworkAddressDetector {
    /// Returns candidate IPv4 host addresses ordered with primary LAN first, then Tailscale (`100.64.0.0/10`).
    public static func candidateHostAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else {
            return []
        }
        defer { freeifaddrs(head) }

        var pairs: [(name: String, ipv4: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let ifa = current.pointee
            let flags = Int32(ifa.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback, let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: ifa.ifa_name)
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(buffer.count)) != nil {
                    let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                    pairs.append((name: name, ipv4: String(decoding: bytes, as: UTF8.self)))
                }
            }
            cursor = ifa.ifa_next
        }

        return classifyAndOrder(interfaces: pairs)
    }

    /// Pure classification/ordering helper for unit tests.
    public static func classifyAndOrder(interfaces: [(name: String, ipv4: String)]) -> [String] {
        var primaryLAN: [String] = []
        var otherLAN: [String] = []
        var tailscale: [String] = []
        var otherRoutable: [String] = []
        var seen = Set<String>()

        for entry in interfaces {
            guard seen.insert(entry.ipv4).inserted else { continue }
            let octets = entry.ipv4.split(separator: ".").compactMap { Int($0) }
            guard octets.count == 4 else { continue }

            // Ignore loopback (127.0.0.0/8) and link-local (169.254.0.0/16).
            if octets[0] == 127 || (octets[0] == 169 && octets[1] == 254) {
                continue
            }

            if isTailscaleIPv4(octets) {
                tailscale.append(entry.ipv4)
            } else if isPrivateLANIPv4(octets) {
                if entry.name == "en0" {
                    primaryLAN.append(entry.ipv4)
                } else {
                    otherLAN.append(entry.ipv4)
                }
            } else {
                otherRoutable.append(entry.ipv4)
            }
        }

        return primaryLAN + otherLAN + tailscale + otherRoutable
    }

    /// True if an IPv4 address falls within Tailscale's CGNAT range (`100.64.0.0/10`).
    public static func isTailscaleIPv4(_ ipv4: String) -> Bool {
        let octets = ipv4.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else { return false }
        return isTailscaleIPv4(octets)
    }

    private static func isTailscaleIPv4(_ octets: [Int]) -> Bool {
        octets[0] == 100 && (64...127).contains(octets[1])
    }

    private static func isPrivateLANIPv4(_ octets: [Int]) -> Bool {
        if octets[0] == 10 { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        return false
    }
}
#endif
