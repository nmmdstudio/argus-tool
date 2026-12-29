import ArgusCore
import ArgusShared
import Foundation
import Testing

/// Milestone 10 tailnet module: status/ping parsing, action helpers,
/// Wake-on-LAN safety, the `WorkstationModule` seam, and the ROADMAP M10 exit
/// criterion — a 40-peer tailnet parses in under 100 ms.
@Suite
struct TailnetModuleTests {

    // MARK: - Fixtures & helpers

    private struct StubCLIRunner: TailscaleCLIRunner {
        var executable: String?
        var stdout: String = ""
        var exitCode: Int32 = 0

        func resolveExecutable() -> String? {
            executable
        }

        func run(executablePath: String, arguments: [String]) async throws -> (stdout: String, exitCode: Int32) {
            (stdout, exitCode)
        }
    }

    /// Deterministic `tailscale status --json` payload: every third peer is
    /// direct (`CurAddr`), the next third DERP-relayed, the last third
    /// offline; peer 3 carries a real key expiry, and `100.101.102.13`
    /// (peer 3's IPv4) is the Argus-paired IP.
    private static func statusJSON(peerCount: Int) -> Data {
        var peers: [String: [String: Any]] = [:]
        for index in 0..<peerCount {
            let nodeKey = String(repeating: String(format: "%02x", index % 256), count: 32)
            let entry: [String: Any] = [
                "ID": String(1000 + index),
                "HostName": "host-\(String(format: "%02d", index))",
                "DNSName": "host-\(String(format: "%02d", index)).tail1234.ts.net.",
                "OS": ["macOS", "linux", "Windows"][index % 3],
                "TailscaleIPs": ["100.101.102.\(index + 10)", "fd7a:115c:a1e0::\(index)"],
                "Online": index % 3 != 2,
                "CurAddr": index % 3 == 0 ? "192.168.1.\(index + 1):41641" : "",
                "Relay": index % 3 == 1 ? "fra" : "",
                "KeyExpiry": index == 3 ? "2027-06-01T12:00:00Z" : "0001-01-01T00:00:00Z",
                "ExitNode": index == 0,
                "ExitNodeOption": index % 5 == 0,
            ]
            peers[nodeKey] = entry
        }
        let status: [String: Any] = [
            "BackendState": "Running",
            "MagicDNSSuffix": "tail1234.ts.net",
            "CurrentTailnet": ["Name": "jerin-labs.github.ts.net"],
            "Self": [
                "ID": "self",
                "HostName": "this-mac",
                "DNSName": "this-mac.tail1234.ts.net.",
                "OS": "macOS",
                "TailscaleIPs": ["100.64.0.1"],
                "Online": true,
                "CurAddr": "",
                "Relay": "",
                "KeyExpiry": "0001-01-01T00:00:00Z",
                "ExitNode": false,
                "ExitNodeOption": false,
            ],
            "Peer": peers,
        ]
        return try! JSONSerialization.data(withJSONObject: status)
    }

    private static func peer(
        hostName: String,
        ips: [String],
        online: Bool = true,
        dnsName: String = "studio.tail1234.ts.net."
    ) -> TailnetPeer {
        TailnetPeer(
            id: "node-\(hostName)",
            hostName: hostName,
            dnsName: dnsName,
            os: "macOS",
            tailscaleIPs: ips,
            isOnline: online,
            isSelf: false,
            isExitNode: false,
            isExitNodeOption: false,
            path: .direct,
            relayRegion: nil,
            latencyMs: nil,
            keyExpiry: nil,
            hasArgus: false
        )
    }

    private static let pairedIP = "100.101.102.13"  // host-03's IPv4 in the generated fixture

    // MARK: - Status parsing

    @Test func parseStatusJSONClassifiesPathsCountsAndSelfNode() throws {
        let snapshot = try TailnetModule.parseStatusJSON(
            Self.statusJSON(peerCount: 40),
            pairedHostIPs: [Self.pairedIP],
            timestamp: Date(timeIntervalSince1970: 1_767_225_600)
        )

        // Generated fixture: thirds are direct / DERP / offline.
        #expect(snapshot.peers.count == 40)
        #expect(snapshot.onlineCount == 27)
        #expect(snapshot.directCount == 14)
        #expect(snapshot.derpCount == 13)
        #expect(snapshot.backendState == "Running")
        #expect(snapshot.tailnetName == "jerin-labs.github.ts.net")
        #expect(snapshot.timestamp == Date(timeIntervalSince1970: 1_767_225_600))

        // Self node: always online, "self" path, never counted in the totals.
        #expect(snapshot.selfNode?.isSelf == true)
        #expect(snapshot.selfNode?.path == .selfNode)
        #expect(snapshot.selfNode?.hostName == "this-mac")

        // Peers are sorted by host name; paths follow the classification.
        #expect(snapshot.peers.map(\.hostName).first == "host-00")
        #expect(snapshot.peers.first?.path == .direct)
        #expect(snapshot.peers.first?.isExitNode == true)
        #expect(snapshot.peers.first?.isExitNodeOption == true)
        #expect(snapshot.peers[1].path == .derp)
        #expect(snapshot.peers[1].relayRegion == "fra")
        #expect(snapshot.peers[2].path == .offline)

        // Trailing dot trimmed from the MagicDNS name.
        #expect(snapshot.peers.first?.dnsName == "host-00.tail1234.ts.net")
    }

    @Test func parseStatusJSONMarksArgusHostsAndKeyExpiry() throws {
        let snapshot = try TailnetModule.parseStatusJSON(
            Self.statusJSON(peerCount: 6),
            pairedHostIPs: [Self.pairedIP]
        )
        let paired = snapshot.peers.first { $0.hostName == "host-03" }
        let unpaired = snapshot.peers.first { $0.hostName == "host-00" }
        #expect(paired?.hasArgus == true)
        #expect(unpaired?.hasArgus == false)

        // Tailscale's zero expiry parses as nil; a real one round-trips.
        #expect(unpaired?.keyExpiry == nil)
        let expected = ISO8601DateFormatter().date(from: "2027-06-01T12:00:00Z")
        #expect(paired?.keyExpiry == expected)

        // Unknown JSON throws invalidStatus, never a crash.
        #expect(throws: TailnetError.self) {
            _ = try TailnetModule.parseStatusJSON(Data("not json".utf8))
        }
    }

    @Test func tailnetModelsCodableRoundTrip() throws {
        let snapshot = try TailnetModule.parseStatusJSON(Self.statusJSON(peerCount: 3))
        let data = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(TailnetSnapshot.self, from: data) == snapshot)
    }

    // MARK: - Ping parsing

    @Test func parsePingOutputHandlesDirectAndDERPForms() {
        let direct = TailnetModule.parsePingOutput(
            "pong from studio (100.101.102.103) via 192.168.1.5:41641 in 2.4ms\n"
        )
        #expect(direct.path == .direct)
        #expect(direct.latencyMs == 2.4)
        #expect(direct.relay == nil)

        let derp = TailnetModule.parsePingOutput(
            "pong from studio (100.101.102.103) via DERP(fra) in 18.2ms\n"
        )
        #expect(derp.path == .derp)
        #expect(derp.latencyMs == 18.2)
        #expect(derp.relay == "fra")

        // A ping upgrades DERP -> direct mid-flight: the last pong wins.
        let upgraded = TailnetModule.parsePingOutput(
            "pong from studio (100.101.102.103) via DERP(fra) in 18.2ms\n"
                + "pong from studio (100.101.102.103) via 192.168.1.5:41641 in 2.4ms\n"
        )
        #expect(upgraded.path == .direct)
        #expect(upgraded.latencyMs == 2.4)

        // No pong line (timeout / failure) -> offline with nils.
        let failed = TailnetModule.parsePingOutput("ping failed: no answer\n")
        #expect(failed.path == .offline)
        #expect(failed.latencyMs == nil)
        #expect(failed.relay == nil)
    }

    // MARK: - Action helpers

    @Test func sshCommandPrefersIPv4AndHonoursUser() {
        let dualStack = Self.peer(hostName: "studio", ips: ["fd7a:115c:a1e0::1", "100.101.102.103"])
        #expect(TailnetModule.sshCommand(for: dualStack) == "ssh 100.101.102.103")
        #expect(TailnetModule.sshCommand(for: dualStack, user: "jerin") == "ssh jerin@100.101.102.103")

        let v6Only = Self.peer(hostName: "studio", ips: ["fd7a:115c:a1e0::1"])
        #expect(TailnetModule.sshCommand(for: v6Only) == "ssh fd7a:115c:a1e0::1")

        let noIPs = Self.peer(hostName: "studio", ips: [], dnsName: "studio.tail1234.ts.net")
        #expect(TailnetModule.sshCommand(for: noIPs) == "ssh studio.tail1234.ts.net")
    }

    @Test func screenSharingURLUsesIPv4VNCForm() {
        let dualStack = Self.peer(hostName: "studio", ips: ["fd7a:115c:a1e0::1", "100.101.102.103"])
        #expect(TailnetModule.screenSharingURL(for: dualStack) == URL(string: "vnc://100.101.102.103"))

        let noIPs = Self.peer(hostName: "studio", ips: [])
        #expect(TailnetModule.screenSharingURL(for: noIPs) == nil)
    }

    // MARK: - Wake-on-LAN

    @Test func normalizeMACAcceptsColonAndDashForms() {
        #expect(WakeOnLAN.normalizeMAC("aa:bb:cc:dd:ee:ff") == "AA:BB:CC:DD:EE:FF")
        #expect(WakeOnLAN.normalizeMAC("AA-BB-CC-DD-EE-FF") == "AA:BB:CC:DD:EE:FF")
        #expect(WakeOnLAN.normalizeMAC("AA:BB:CC:DD:EE") == nil)
        #expect(WakeOnLAN.normalizeMAC("AA:BB:CC:DD:EE:GG") == nil)
        #expect(WakeOnLAN.normalizeMAC("aabbccddeeff") == nil)  // separated form only
    }

    @Test func buildMagicPacketIsExactly102Bytes() throws {
        let packet = try WakeOnLAN.buildMagicPacket(mac: "aa:bb:cc:dd:ee:ff")
        #expect(packet.count == 102)
        #expect(Array(packet.prefix(6)) == Array(repeating: 0xFF, count: 6))
        let macBytes: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]
        #expect(Array(packet.dropFirst(6).prefix(6)) == macBytes)
        #expect(Array(packet.suffix(6)) == macBytes)
        #expect(throws: WakeOnLAN.WakeOnLANError.self) {
            _ = try WakeOnLAN.buildMagicPacket(mac: "not-a-mac")
        }
    }

    @Test func isAllowedNormalizesBothSides() {
        #expect(WakeOnLAN.isAllowed(mac: "aa:bb:cc:dd:ee:ff", allowlist: ["AA:BB:CC:DD:EE:FF"]))
        #expect(WakeOnLAN.isAllowed(mac: "AA-BB-CC-DD-EE-FF", allowlist: ["aa:bb:cc:dd:ee:ff"]))
        #expect(!WakeOnLAN.isAllowed(mac: "11:22:33:44:55:66", allowlist: ["AA:BB:CC:DD:EE:FF"]))
        #expect(!WakeOnLAN.isAllowed(mac: "garbage", allowlist: ["AA:BB:CC:DD:EE:FF"]))
    }

    @Test func sendMagicPacketRefusesNonAllowlistedMACs() {
        // The allowlist guard fires before any packet is built or sent.
        #expect(throws: WakeOnLAN.WakeOnLANError.notAllowlisted("11:22:33:44:55:66")) {
            try WakeOnLAN.sendMagicPacket(mac: "11:22:33:44:55:66", allowlist: ["AA:BB:CC:DD:EE:FF"])
        }
        #expect(throws: WakeOnLAN.WakeOnLANError.notAllowlisted("not-a-mac")) {
            try WakeOnLAN.sendMagicPacket(mac: "not-a-mac", allowlist: [])
        }
    }

    // MARK: - Module seam

    @Test func moduleContractMatchesTheSpec() {
        let module = TailnetModule()
        #expect(module.id == "tailnet")
        #expect(module.displayName == "Tailscale")
        #expect(module.sampleInterval == .seconds(15))
        #expect(module.actions == [
            ModuleActionDescriptor(id: "copy-ssh", title: "Copy SSH", risk: .read, targetRequired: true),
            ModuleActionDescriptor(id: "wake-on-lan", title: "Wake", risk: .localWrite, targetRequired: true),
            ModuleActionDescriptor(id: "screen-share", title: "Screen Share", risk: .read, targetRequired: true),
        ])
    }

    @Test func availabilityReflectsExecutablePresence() async {
        let missing = TailnetModule(cliRunner: StubCLIRunner(executable: nil))
        #expect(await missing.availability() == .notInstalled)
        let installed = TailnetModule(
            cliRunner: StubCLIRunner(executable: "/opt/homebrew/bin/tailscale")
        )
        #expect(await installed.availability() == .available)
    }

    @Test func sampleProducesAModuleSnapshotFromStatus() async throws {
        let module = TailnetModule(
            cliRunner: StubCLIRunner(
                executable: "/opt/homebrew/bin/tailscale",
                stdout: String(decoding: Self.statusJSON(peerCount: 40), as: UTF8.self)
            )
        )
        let snapshot = try await module.sample()
        #expect(snapshot.moduleID == "tailnet")
        #expect(snapshot.status == "ok")
        #expect(snapshot.summary == "27 online · 14 direct · 13 via DERP")
        #expect(snapshot.metrics["peersTotal"] == .number(40))
        #expect(snapshot.metrics["peersOnline"] == .number(27))
        #expect(snapshot.metrics["directCount"] == .number(14))
        #expect(snapshot.metrics["derpCount"] == .number(13))
        #expect(snapshot.metrics["backendState"] == .text("Running"))
    }

    @Test func sampleThrowsWithoutCLIOrOnFailure() async {
        let noCLI = TailnetModule(cliRunner: StubCLIRunner(executable: nil))
        await #expect(throws: TailnetError.cliNotFound) {
            _ = try await noCLI.sample()
        }
        let failing = TailnetModule(
            cliRunner: StubCLIRunner(executable: "/opt/homebrew/bin/tailscale", exitCode: 1)
        )
        await #expect(throws: TailnetError.commandFailed(1)) {
            _ = try await failing.sample()
        }
    }

    // MARK: - ROADMAP M10 exit criterion

    @Test func parsing40PeersCompletesUnder100Milliseconds() throws {
        let data = Self.statusJSON(peerCount: 40)
        let clock = ContinuousClock()
        let start = clock.now
        let snapshot = try TailnetModule.parseStatusJSON(data)
        let elapsed = clock.now - start
        #expect(snapshot.peers.count == 40)
        #expect(elapsed < .milliseconds(100))
    }
}
