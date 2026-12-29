import ArgusShared
import Foundation

// MARK: - Errors

/// Errors surfaced by ``TailnetModule``.
public enum TailnetError: Error, Sendable, Equatable {
    /// The `tailscale` executable was not found in any known location.
    case cliNotFound
    /// The CLI ran but exited non-zero (message carries exit code).
    case commandFailed(Int32)
    /// The status payload was not valid `tailscale status --json` output.
    case invalidStatus(String)
    /// `tailscale ping` produced no parseable pong line.
    case invalidPingOutput(String)
}

// MARK: - CLI seam

/// Injectable seam over the local `tailscale` CLI (zero Tailscale SDK,
/// ARCHITECTURE.md §10). Tests inject a stub; production uses
/// ``ProcessTailscaleCLIRunner``.
public protocol TailscaleCLIRunner: Sendable {
    /// Absolute path of the `tailscale` executable, nil when not installed.
    func resolveExecutable() -> String?
    /// Run one CLI invocation, direct exec (never a shell).
    func run(executablePath: String, arguments: [String]) async throws -> (stdout: String, exitCode: Int32)
}

/// Default runner: resolves the CLI by searching the known install paths in
/// order, then executes it directly (`Process`, no shell involved).
public struct ProcessTailscaleCLIRunner: TailscaleCLIRunner {
    /// Searched in order; the first existing path wins.
    static let candidatePaths = [
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/usr/bin/tailscale",
    ]

    public init() {}

    public func resolveExecutable() -> String? {
        ProcessTailscaleCLIRunner.candidatePaths.first {
            FileManager.default.fileExists(atPath: $0)
        }
    }

    public func run(executablePath: String, arguments: [String]) async throws -> (stdout: String, exitCode: Int32) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments

            // stdout drains on a background queue so a chatty child can never
            // block on a full pipe; stderr is discarded at the kernel.
            let stdoutPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = FileHandle.nullDevice

            let stdoutHandle = stdoutPipe.fileHandleForReading
            let stdoutBox = DataBox()
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async {
                stdoutBox.set((try? stdoutHandle.readToEnd()) ?? Data())
                group.leave()
            }

            // Resume only after termination AND a full stdout drain.
            process.terminationHandler = { proc in
                group.notify(queue: .global()) {
                    continuation.resume(
                        returning: (String(decoding: stdoutBox.data, as: UTF8.self), proc.terminationStatus)
                    )
                }
            }

            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                // No child was spawned, so only we hold the pipe's write end
                // open — close it so the drain task sees EOF and finishes.
                try? stdoutPipe.fileHandleForWriting.close()
                continuation.resume(throwing: error)
            }
        }
    }
}

/// Lock-guarded mutable data shared between the drain queue and the
/// termination continuation (same discipline as `HomebrewChecker`).
private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = Data()

    func set(_ data: Data) {
        lock.lock()
        stored = data
        lock.unlock()
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

// MARK: - Module

/// Tailscale tailnet module (Milestone 10, ARCHITECTURE.md §10): peers with
/// online/direct/DERP paths, Wake-on-LAN for allowlisted MACs, Copy SSH and
/// Screen Share — all through the local CLI, user space, no SDK, no shell.
public struct TailnetModule: WorkstationModule, Sendable {
    public let id = "tailnet"
    public let displayName = "Tailscale"
    public let sampleInterval: Duration = .seconds(15)
    public let actions: [ModuleActionDescriptor] = [
        ModuleActionDescriptor(id: "copy-ssh", title: "Copy SSH", risk: .read, targetRequired: true),
        ModuleActionDescriptor(id: "wake-on-lan", title: "Wake", risk: .localWrite, targetRequired: true),
        ModuleActionDescriptor(id: "screen-share", title: "Screen Share", risk: .read, targetRequired: true),
    ]

    private let cli: any TailscaleCLIRunner

    public init(cliRunner: any TailscaleCLIRunner = ProcessTailscaleCLIRunner()) {
        self.cli = cliRunner
    }

    public func availability() async -> ModuleAvailability {
        cli.resolveExecutable() == nil ? .notInstalled : .available
    }

    public func sample() async throws -> ModuleSnapshot {
        guard let executable = cli.resolveExecutable() else {
            throw TailnetError.cliNotFound
        }
        let (stdout, exitCode) = try await cli.run(executablePath: executable, arguments: ["status", "--json"])
        guard exitCode == 0 else {
            throw TailnetError.commandFailed(exitCode)
        }
        let snapshot = try Self.parseStatusJSON(Data(stdout.utf8))
        let summary = [
            "\(snapshot.onlineCount) online",
            "\(snapshot.directCount) direct",
            "\(snapshot.derpCount) via DERP",
        ].joined(separator: " · ")
        return ModuleSnapshot(
            moduleID: id,
            timestamp: snapshot.timestamp,
            status: snapshot.backendState == "Running" ? "ok" : "warn",
            summary: summary,
            metrics: [
                "peersTotal": .number(Double(snapshot.peers.count)),
                "peersOnline": .number(Double(snapshot.onlineCount)),
                "directCount": .number(Double(snapshot.directCount)),
                "derpCount": .number(Double(snapshot.derpCount)),
                "backendState": .text(snapshot.backendState),
            ]
        )
    }
}

// MARK: - Status parsing

extension TailnetModule {

    /// `tailscale status --json` payload shape (tolerant: every field
    /// optional; peers map is keyed by node public key).
    private struct StatusPayload: Decodable {
        struct PeerPayload: Decodable {
            let ID: String?
            let HostName: String?
            let DNSName: String?
            let OS: String?
            let TailscaleIPs: [String]?
            let Online: Bool?
            let CurAddr: String?
            let Relay: String?
            let KeyExpiry: String?
            let ExitNode: Bool?
            let ExitNodeOption: Bool?
        }
        struct TailnetInfo: Decodable {
            let Name: String?
        }

        enum CodingKeys: String, CodingKey {
            case BackendState
            case MagicDNSSuffix
            case CurrentTailnet
            case selfNode = "Self"  // keyword in Swift, key in the JSON
            case Peer
        }

        let BackendState: String?
        let MagicDNSSuffix: String?
        let CurrentTailnet: TailnetInfo?
        let selfNode: PeerPayload?
        let Peer: [String: PeerPayload]?
    }

    /// Decodes `tailscale status --json` output into a ``TailnetSnapshot``.
    ///
    /// - `hasArgus` is true for peers whose IPs intersect `pairedHostIPs`.
    /// - Path classification (per ADR-0007 / the M10 spec): offline peers are
    ///   `.offline`; online peers with a non-empty `CurAddr` are `.direct`;
    ///   other online peers with a `Relay` are `.derp`; an online peer with
    ///   neither address nor relay falls back to `.offline` (no observable
    ///   path — never invent one).
    /// - Tailscale's zero key expiry ("0001-01-01T00:00:00Z") parses as nil.
    /// - `DNSName` loses its trailing dot.
    public static func parseStatusJSON(
        _ data: Data,
        pairedHostIPs: Set<String> = [],
        timestamp: Date = .now
    ) throws -> TailnetSnapshot {
        let payload: StatusPayload
        do {
            payload = try JSONDecoder().decode(StatusPayload.self, from: data)
        } catch {
            throw TailnetError.invalidStatus("malformed tailscale status JSON: \(error)")
        }

        let formatters = RFC3339Formatters.make()
        var peers: [TailnetPeer] = []
        peers.reserveCapacity((payload.Peer ?? [:]).count)
        for (nodeKey, entry) in (payload.Peer ?? [:]) {
            peers.append(
                peer(
                    from: entry,
                    id: entry.ID ?? nodeKey,
                    isSelf: false,
                    pairedHostIPs: pairedHostIPs,
                    formatters: formatters
                )
            )
        }
        peers.sort { $0.hostName.localizedCaseInsensitiveCompare($1.hostName) == .orderedAscending }

        let selfNode = payload.selfNode.map {
            peer(from: $0, id: $0.ID ?? "self", isSelf: true, pairedHostIPs: pairedHostIPs, formatters: formatters)
        }

        let onlineCount = peers.filter(\.isOnline).count
        let directCount = peers.filter { $0.path == .direct }.count
        let derpCount = peers.filter { $0.path == .derp }.count

        return TailnetSnapshot(
            timestamp: timestamp,
            backendState: payload.BackendState ?? "",
            tailnetName: payload.CurrentTailnet?.Name ?? payload.MagicDNSSuffix,
            selfNode: selfNode,
            peers: peers,
            onlineCount: onlineCount,
            directCount: directCount,
            derpCount: derpCount
        )
    }

    /// Maps one payload entry. The self node is always online with the
    /// `.selfNode` path; peers follow the documented classification.
    private static func peer(
        from entry: StatusPayload.PeerPayload,
        id: String,
        isSelf: Bool,
        pairedHostIPs: Set<String>,
        formatters: RFC3339Formatters
    ) -> TailnetPeer {
        let ips = entry.TailscaleIPs ?? []
        let curAddr = entry.CurAddr ?? ""
        let relay = entry.Relay ?? ""
        let online = isSelf || (entry.Online ?? !(curAddr.isEmpty && relay.isEmpty))
        let path: TailnetConnectionPath
        if isSelf {
            path = .selfNode
        } else if !online {
            path = .offline
        } else if !curAddr.isEmpty {
            path = .direct
        } else if !relay.isEmpty {
            path = .derp
        } else {
            path = .offline  // online with no observable path (see doc comment)
        }
        return TailnetPeer(
            id: id,
            hostName: entry.HostName ?? "",
            dnsName: (entry.DNSName ?? "").hasSuffix(".")
                ? String((entry.DNSName ?? "").dropLast())
                : (entry.DNSName ?? ""),
            os: entry.OS ?? "",
            tailscaleIPs: ips,
            isOnline: online,
            isSelf: isSelf,
            isExitNode: entry.ExitNode ?? false,
            isExitNodeOption: entry.ExitNodeOption ?? false,
            path: path,
            relayRegion: relay.isEmpty ? nil : relay,
            latencyMs: nil,  // status never carries latency; `tailscale ping` does
            keyExpiry: formatters.date(from: entry.KeyExpiry),
            hasArgus: !ips.isEmpty && !pairedHostIPs.isDisjoint(with: ips)
        )
    }
}

/// RFC 3339 parsing tolerant of optional fractional seconds (Tailscale emits
/// both). Formatters are created per parse call and stay on one thread, so
/// the non-Sendable Foundation formatter never crosses isolation.
private struct RFC3339Formatters {
    private let plain: ISO8601DateFormatter
    private let fractional: ISO8601DateFormatter

    static func make() -> RFC3339Formatters {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return RFC3339Formatters(plain: plain, fractional: fractional)
    }

    /// Nil for nil/empty and Tailscale's zero value ("0001-01-01T00:00:00Z").
    func date(from string: String?) -> Date? {
        guard let string, !string.isEmpty, string != "0001-01-01T00:00:00Z" else { return nil }
        return fractional.date(from: string) ?? plain.date(from: string)
    }

    private init(plain: ISO8601DateFormatter, fractional: ISO8601DateFormatter) {
        self.plain = plain
        self.fractional = fractional
    }
}

// MARK: - Ping parsing

extension TailnetModule {

    /// Parses `tailscale ping` output into the connection verdict.
    ///
    ///     pong from studio (100.101.102.103) via 192.168.1.5:41641 in 2.4ms
    ///     pong from studio (100.101.102.103) via DERP(fra) in 18.2ms
    ///
    /// The last parseable pong line wins (a ping can upgrade DERP → direct
    /// mid-flight); output with no pong line yields `.offline` with nils.
    public static func parsePingOutput(_ text: String) -> (path: TailnetConnectionPath, latencyMs: Double?, relay: String?) {
        var result: (path: TailnetConnectionPath, latencyMs: Double?, relay: String?) = (.offline, nil, nil)
        for line in text.split(separator: "\n") {
            let line = String(line)
            if let match = line.firstMatch(of: /via DERP\((?<region>[^)]+)\) in (?<latency>[0-9.]+)ms/) {
                result = (.derp, Double(match.latency), String(match.region))
            } else if let match = line.firstMatch(of: /via (?<address>\S+) in (?<latency>[0-9.]+)ms/) {
                result = (.direct, Double(match.latency), nil)
            }
        }
        return result
    }
}

// MARK: - Action helpers

extension TailnetModule {

    /// `ssh [user@]host` for the peer: the first IPv4 Tailscale IP (stable,
    /// routable even from other networks), falling back to the first IP of
    /// any family, then the MagicDNS name, then the host name.
    public static func sshCommand(for peer: TailnetPeer, user: String? = nil) -> String {
        let address = peer.tailscaleIPs.first(where: { !$0.contains(":") })
            ?? peer.tailscaleIPs.first
            ?? (peer.dnsName.isEmpty ? nil : peer.dnsName)
            ?? peer.hostName
        if let user, !user.isEmpty {
            return "ssh \(user)@\(address)"
        }
        return "ssh \(address)"
    }

    /// `vnc://<ip>` for macOS Screen Sharing (the IPv4 Tailscale IP, falling
    /// back to the first IP of any family); nil when the peer has no IPs.
    public static func screenSharingURL(for peer: TailnetPeer) -> URL? {
        guard let address = peer.tailscaleIPs.first(where: { !$0.contains(":") }) ?? peer.tailscaleIPs.first,
              !address.isEmpty else { return nil }
        return URL(string: "vnc://\(address)")
    }
}

// MARK: - Wake-on-LAN

/// Wake-on-LAN for allowlisted MACs (ARCHITECTURE.md §10: allowlist is
/// mandatory — a Wake must never fire at an arbitrary machine).
public enum WakeOnLAN {

    /// Errors surfaced by Wake-on-LAN.
    public enum WakeOnLANError: Error, Sendable, Equatable {
        case invalidMAC(String)
        case notAllowlisted(String)
        case invalidAddress(String)
        case sendFailed(Int32)
    }

    /// Normalizes a MAC given as `:`- or `-`-separated hex pairs to the
    /// canonical uppercase `AA:BB:CC:DD:EE:FF`; nil for anything else.
    public static func normalizeMAC(_ raw: String) -> String? {
        let groups = raw.split(whereSeparator: { $0 == ":" || $0 == "-" }).map(String.init)
        guard groups.count == 6 else { return nil }
        let normalized = groups.map { $0.uppercased() }
        guard normalized.allSatisfy({ group in
            group.count == 2 && group.allSatisfy(\.isHexDigit)
        }) else { return nil }
        return normalized.joined(separator: ":")
    }

    /// The 102-byte magic packet: 6×0xFF followed by the 6-byte MAC repeated
    /// 16 times.
    public static func buildMagicPacket(mac: String) throws -> Data {
        guard let normalized = normalizeMAC(mac) else {
            throw WakeOnLANError.invalidMAC(mac)
        }
        let bytes = normalized.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        var packet = Data(repeating: 0xFF, count: 6)
        for _ in 0..<16 {
            packet.append(contentsOf: bytes)
        }
        return packet
    }

    /// True when the MAC (and the allowlist entry it matches) normalize to
    /// the same canonical form.
    public static func isAllowed(mac: String, allowlist: Set<String>) -> Bool {
        guard let normalized = normalizeMAC(mac) else { return false }
        let normalizedAllowlist = Set(allowlist.compactMap(normalizeMAC))
        return normalizedAllowlist.contains(normalized)
    }

    /// Sends the magic packet over UDP broadcast — but only for allowlisted
    /// MACs: the allowlist check happens before anything is built or sent.
    /// A 102-byte datagram send is effectively instant, so the one blocking
    /// `sendto` is acceptable for this user-initiated action.
    public static func sendMagicPacket(
        mac: String,
        allowlist: Set<String>,
        broadcastAddress: String = "255.255.255.255",
        port: UInt16 = 9
    ) throws {
        guard isAllowed(mac: mac, allowlist: allowlist) else {
            throw WakeOnLANError.notAllowlisted(mac)
        }
        let packet = try buildMagicPacket(mac: mac)

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, broadcastAddress, &address.sin_addr) == 1 else {
            throw WakeOnLANError.invalidAddress(broadcastAddress)
        }

        let socketFD = socket(AF_INET, SOCK_DGRAM, 0)
        guard socketFD >= 0 else {
            throw WakeOnLANError.sendFailed(errno)
        }
        defer { close(socketFD) }

        var broadcast: Int32 = 1
        guard setsockopt(socketFD, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw WakeOnLANError.sendFailed(errno)
        }

        let sent = packet.withUnsafeBytes { buffer in
            withUnsafePointer(to: &address) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                    sendto(
                        socketFD,
                        buffer.baseAddress,
                        buffer.count,
                        0,
                        sockAddr,
                        socklen_t(MemoryLayout<sockaddr_in>.size)
                    )
                }
            }
        }
        guard sent == packet.count else {
            throw WakeOnLANError.sendFailed(errno)
        }
    }
}
