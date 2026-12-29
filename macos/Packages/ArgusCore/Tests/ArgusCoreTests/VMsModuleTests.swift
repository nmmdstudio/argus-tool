import ArgusCore
import Foundation
import Testing

// Milestone 10 vms module: the five provider-CLI parsers over injected
// fixtures, availability, sampleDetailed/sample aggregation, exact start/stop
// CLI dispatch per provider, action error paths, and the remote-action policy
// (destructive stop is always blocked remotely for "vms").
//
// No test spawns a real provider CLI: `FakeRunner` substitutes
// `VMCommandRunner` (ADR-0006 injectable-fixture discipline). The one test
// that touches the real filesystem only resolves well-known /usr/bin paths.

@Suite
struct VMsModuleTests {
    private let now = Date(timeIntervalSince1970: 1_767_268_800) // 2026-01-01T12:00:00Z

    // MARK: - Helpers

    /// Test double for `VMCommandRunner`. Each test owns its instance and
    /// drives it from a single task, so the unchecked Sendable is safe here.
    private final class FakeRunner: VMCommandRunner, @unchecked Sendable {
        enum FakeError: Error { case boom }

        var executables: [String: String] = [:]
        var outputs: [String: (stdout: String, exitCode: Int32)] = [:]
        var errors: [String: any Error] = [:]
        private(set) var calls: [(path: String, arguments: [String])] = []

        func resolveExecutable(_ name: String) -> String? {
            executables[name]
        }

        func run(executablePath: String, arguments: [String]) async throws -> (stdout: String, exitCode: Int32) {
            calls.append((executablePath, arguments))
            let key = ([executablePath] + arguments).joined(separator: " ")
            if let error = errors[key] {
                throw error
            }
            return outputs[key] ?? ("", 0)
        }

        /// Resolves `cli` at `/fake/<cli>` and stubs one invocation's output.
        func stub(_ cli: String, arguments: [String], stdout: String, exitCode: Int32 = 0) {
            let path = "/fake/\(cli)"
            executables[cli] = path
            outputs[([path] + arguments).joined(separator: " ")] = (stdout, exitCode)
        }
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func vm(
        id: String = "VM-ID-123",
        name: String = "VM Name",
        provider: VMProviderKind,
        state: VMState = .stopped
    ) -> VMSummary {
        VMSummary(
            id: id,
            name: name,
            provider: provider,
            state: state,
            cpus: nil,
            memoryBytes: nil,
            diskBytes: nil,
            address: nil
        )
    }

    // MARK: - Models

    @Test func providerAndStateRawValues() {
        #expect(VMProviderKind.allCases.count == 7)
        #expect(VMProviderKind.utm.rawValue == "UTM")
        #expect(VMProviderKind.parallels.rawValue == "Parallels")
        #expect(VMProviderKind.lima.rawValue == "Lima")
        #expect(VMProviderKind.colima.rawValue == "Colima")
        #expect(VMProviderKind.multipass.rawValue == "Multipass")
        #expect(VMProviderKind.wsl2.rawValue == "WSL2")
        #expect(VMProviderKind.proxmox.rawValue == "Proxmox")
        #expect(VMState.running.rawValue == "running")
        #expect(VMState.stopped.rawValue == "stopped")
        #expect(VMState.paused.rawValue == "paused")
        #expect(VMState.suspended.rawValue == "suspended")
        #expect(VMState.unknown.rawValue == "unknown")
    }

    @Test func vmModelsRoundTrip() throws {
        let full = VMSummary(
            id: "id-1",
            name: "VM One",
            provider: .utm,
            state: .running,
            cpus: 4,
            memoryBytes: 8_589_934_592,
            diskBytes: 107_374_182_400,
            address: "10.0.0.5"
        )
        #expect(try roundTrip(full) == full)
        #expect(full.id == "id-1") // Identifiable

        let sparse = VMSummary(
            id: "id-2",
            name: "VM Two",
            provider: .colima,
            state: .unknown,
            cpus: nil,
            memoryBytes: nil,
            diskBytes: nil,
            address: nil
        )
        #expect(try roundTrip(sparse) == sparse)

        let snapshot = VMsSnapshot(
            timestamp: now,
            vms: [full, sparse],
            runningCount: 1,
            stoppedCount: 0,
            availableProviders: [.utm, .colima]
        )
        #expect(try roundTrip(snapshot) == snapshot)
    }

    // MARK: - UTM

    @Test func parseUTMListSkipsHeaderAndParsesRows() {
        let text = """
        UUID                                 Status   Name
        -----------------------------------  -------  ---------
        A1B2C3D4-E5F6-7890-ABCD-EF1234567890  Running  Windows 11
        B2C3D4E5-F6A7-8901-BCDE-F12345678901  Stopped  Ubuntu LTS
        not a vm row
        """
        let vms = VMsModule.parseUTMList(text)
        #expect(vms.count == 2)
        #expect(vms[0].id == "A1B2C3D4-E5F6-7890-ABCD-EF1234567890")
        #expect(vms[0].name == "Windows 11") // names may contain spaces
        #expect(vms[0].provider == .utm)
        #expect(vms[0].state == .running)
        #expect(vms[0].cpus == nil)
        #expect(vms[1].state == .stopped)
        #expect(vms[1].name == "Ubuntu LTS")
        #expect(VMsModule.parseUTMList("").isEmpty)
    }

    // MARK: - Parallels

    @Test func parseParallelsJSONParsesList() {
        let json = """
        [
          {"uuid": "{AAAA1111-2222-3333-4444-555555555555}", "status": "running", "name": "Win11", "ip_configured": "10.211.55.5"},
          {"uuid": "BBBB2222-3333-4444-5555-666666666666", "status": "stopped", "name": "Ubuntu"},
          {"uuid": "CCCC3333-4444-5555-6666-777777777777", "status": "suspended", "name": "Old", "ip_configured": ""},
          {"status": "running", "name": "NoUUID"}
        ]
        """
        let vms = VMsModule.parseParallelsJSON(Data(json.utf8))
        #expect(vms.count == 3) // the row without a uuid is skipped
        #expect(vms[0].id == "AAAA1111-2222-3333-4444-555555555555") // braces stripped
        #expect(vms[0].state == .running)
        #expect(vms[0].address == "10.211.55.5")
        #expect(vms[1].state == .stopped)
        #expect(vms[1].address == nil)
        #expect(vms[2].state == .suspended)
        #expect(vms[2].address == nil) // empty string means no address
        #expect(vms.allSatisfy { $0.provider == .parallels })
    }

    // MARK: - Lima

    @Test func parseLimaJSONParsesNDJSON() {
        let text = """
        {"name":"default","status":"Running","cpus":4,"memory":8589934592,"disk":21474836480}
        {"name":"old","status":"Stopped","cpus":2,"memory":2147483648,"disk":10737418240}
        {"status":"Running"}
        not json
        """
        let vms = VMsModule.parseLimaJSON(text)
        #expect(vms.count == 2) // missing name and torn lines are skipped
        #expect(vms[0].id == "default")
        #expect(vms[0].state == .running)
        #expect(vms[0].cpus == 4)
        #expect(vms[0].memoryBytes == 8_589_934_592)
        #expect(vms[0].diskBytes == 21_474_836_480)
        #expect(vms[1].state == .stopped)
        #expect(vms.allSatisfy { $0.provider == .lima })
    }

    @Test func parseLimaJSONParsesJSONArrayForm() {
        let text = #"[{"name":"default","status":"Running","cpus":2,"memory":1024,"disk":2048}]"#
        let vms = VMsModule.parseLimaJSON(text)
        #expect(vms.count == 1)
        #expect(vms[0].name == "default")
        #expect(vms[0].cpus == 2)
        #expect(vms[0].memoryBytes == 1024)
        #expect(VMsModule.parseLimaJSON("").isEmpty)
    }

    // MARK: - Colima

    @Test func parseColimaStatusJSONParsesStats() {
        let running = Data(
            #"{"cpu":4,"memory":8589934592,"disk":107374182400,"runtime":"running"}"#.utf8
        )
        let vms = VMsModule.parseColimaStatusJSON(running)
        #expect(vms.count == 1)
        #expect(vms[0].id == "colima")
        #expect(vms[0].provider == .colima)
        #expect(vms[0].state == .running)
        #expect(vms[0].cpus == 4)
        #expect(vms[0].memoryBytes == 8_589_934_592)
        #expect(vms[0].diskBytes == 107_374_182_400)

        // Anything that is not running counts as stopped.
        let stopped = VMsModule.parseColimaStatusJSON(Data(#"{"runtime":"none"}"#.utf8))
        #expect(stopped.count == 1)
        #expect(stopped[0].state == .stopped)

        #expect(VMsModule.parseColimaStatusJSON(Data("not json".utf8)).isEmpty)
        #expect(VMsModule.parseColimaStatusJSON(Data("{}".utf8)).isEmpty)
    }

    // MARK: - Multipass

    @Test func parseMultipassJSONParsesList() {
        let json = #"""
        {"list":[
            {"name":"primary","state":"Running","ipv4":["10.0.2.15","192.168.64.2"]},
            {"name":"dev","state":"Stopped","ipv4":[]},
            {"name":"old","state":"Suspended"},
            {"name":"booting","state":"Starting","ipv4":[""]},
            {"state":"Running"}
        ]}
        """#
        let vms = VMsModule.parseMultipassJSON(Data(json.utf8))
        #expect(vms.count == 4) // the row without a name is skipped
        #expect(vms[0].address == "10.0.2.15") // first non-empty ipv4
        #expect(vms[0].state == .running)
        #expect(vms[1].address == nil)
        #expect(vms[1].state == .stopped)
        #expect(vms[2].state == .suspended)
        #expect(vms[3].state == .unknown) // "Starting" is not a settled state
        #expect(vms[3].address == nil)    // empty string is not an address
        #expect(vms.allSatisfy { $0.provider == .multipass })
    }

    // MARK: - Malformed input

    @Test func malformedParserInputsNeverCrash() {
        let garbage = Data("definitely not json".utf8)
        #expect(VMsModule.parseUTMList("garbage\nmore garbage").isEmpty)
        #expect(VMsModule.parseParallelsJSON(garbage).isEmpty)
        #expect(VMsModule.parseLimaJSON("garbage").isEmpty)
        #expect(VMsModule.parseColimaStatusJSON(garbage).isEmpty)
        #expect(VMsModule.parseMultipassJSON(garbage).isEmpty)
        // Wrong JSON shapes are skipped too, never force-unwrapped.
        #expect(VMsModule.parseParallelsJSON(Data(#"{"a":1}"#.utf8)).isEmpty)
        #expect(VMsModule.parseMultipassJSON(Data(#"{"list":{}}"#.utf8)).isEmpty)
    }

    // MARK: - Availability

    @Test func availabilityNotInstalledWithoutCLIs() async {
        let module = VMsModule(runner: FakeRunner())
        #expect(await module.availability() == .notInstalled)
    }

    @Test func availabilityAvailableWhenAnyCLIResolves() async {
        let runner = FakeRunner()
        runner.executables["limactl"] = "/fake/limactl"
        let module = VMsModule(runner: runner)
        #expect(await module.availability() == .available)
    }

    @Test func processRunnerResolvesRealPathsOnly() {
        let runner = ProcessVMCommandRunner()
        // `xcrun` ships with the macOS developer tools in /usr/bin and is
        // never shadowed by Homebrew, so it is stable on any machine that can
        // run `swift test`. (`ls` lives in /bin on modern macOS — outside the
        // mandated search paths — and Homebrew shadows `git`.)
        #expect(runner.resolveExecutable("xcrun") == "/usr/bin/xcrun")
        #expect(runner.resolveExecutable("/usr/bin/xcrun") == "/usr/bin/xcrun")
        #expect(runner.resolveExecutable("/bin/ls") == "/bin/ls")
        #expect(runner.resolveExecutable("definitely-not-a-real-cli-xyz") == nil)
        #expect(runner.resolveExecutable("/nonexistent/path/to/cli") == nil)
    }

    // MARK: - Sampling

    @Test func sampleDetailedAggregatesAcrossProviders() async {
        let runner = FakeRunner()
        runner.stub("utmctl", arguments: ["list"], stdout: """
        UUID                                 Status   Name
        -----------------------------------  -------  ---------
        A1B2C3D4-E5F6-7890-ABCD-EF1234567890  Running  Windows 11
        B2C3D4E5-F6A7-8901-BCDE-F12345678901  Stopped  Ubuntu LTS
        """)
        runner.stub(
            "multipass",
            arguments: ["list", "--format", "json"],
            stdout: #"{"list":[{"name":"dev","state":"Running","ipv4":["10.0.2.15"]}]}"#
        )
        let module = VMsModule(runner: runner)
        let snapshot = await module.sampleDetailed()
        #expect(snapshot.vms.count == 3)
        #expect(snapshot.runningCount == 2)
        #expect(snapshot.stoppedCount == 1)
        #expect(snapshot.availableProviders == [.utm, .multipass])
        #expect(snapshot.vms.map(\.provider) == [.utm, .utm, .multipass])
    }

    @Test func sampleDetailedSkipsACliThatFails() async {
        let runner = FakeRunner()
        runner.stub("utmctl", arguments: ["list"], stdout: "garbage")
        runner.errors["/fake/utmctl list"] = FakeRunner.FakeError.boom
        runner.stub(
            "limactl",
            arguments: ["list", "--json"],
            stdout: #"{"name":"default","status":"Running","cpus":2,"memory":1024,"disk":2048}"#
        )
        let module = VMsModule(runner: runner)
        let snapshot = await module.sampleDetailed()
        #expect(snapshot.vms.count == 1)
        #expect(snapshot.vms[0].provider == .lima)
        // Both CLIs resolved, so both count as available providers.
        #expect(snapshot.availableProviders == [.utm, .lima])
    }

    @Test func sampleReturnsTypedCounts() async throws {
        let runner = FakeRunner()
        runner.stub(
            "multipass",
            arguments: ["list", "--format", "json"],
            stdout: #"{"list":[{"name":"a","state":"Running","ipv4":[]},{"name":"b","state":"Stopped","ipv4":[]}]}"#
        )
        let module = VMsModule(runner: runner)
        let snapshot = try await module.sample()
        #expect(snapshot.moduleID == "vms")
        #expect(snapshot.status == "ok")
        #expect(snapshot.metrics["runningCount"] == .number(1))
        #expect(snapshot.metrics["stoppedCount"] == .number(1))
        #expect(snapshot.metrics["totalCount"] == .number(2))
        #expect(snapshot.summary.contains("1 running"))
    }

    // MARK: - Actions

    @Test(
        arguments: [
            (VMProviderKind.utm, "utmctl", ["start", "VM-ID-123"]),
            (VMProviderKind.parallels, "prlctl", ["start", "VM-ID-123"]),
            (VMProviderKind.lima, "limactl", ["start", "VM Name"]),
            (VMProviderKind.colima, "colima", ["start"]),
            (VMProviderKind.multipass, "multipass", ["start", "VM Name"]),
        ]
    )
    func startVMDispatchesExactProviderArgs(
        _ provider: VMProviderKind,
        _ cli: String,
        _ expectedArguments: [String]
    ) async throws {
        let runner = FakeRunner()
        runner.executables[cli] = "/fake/\(cli)"
        let module = VMsModule(runner: runner)
        try await module.startVM(vm(provider: provider))
        #expect(runner.calls.count == 1)
        #expect(runner.calls[0].path == "/fake/\(cli)")
        #expect(runner.calls[0].arguments == expectedArguments)
    }

    @Test func stopVMDispatchesStopVerb() async throws {
        let runner = FakeRunner()
        runner.executables["multipass"] = "/fake/multipass"
        runner.executables["colima"] = "/fake/colima"
        let module = VMsModule(runner: runner)
        try await module.stopVM(vm(id: "dev", name: "dev", provider: .multipass, state: .running))
        try await module.stopVM(vm(id: "colima", name: "colima", provider: .colima, state: .running))
        #expect(runner.calls.map(\.arguments) == [["stop", "dev"], ["stop"]])
    }

    @Test func startVMThrowsWhenCLINotInstalled() async {
        let module = VMsModule(runner: FakeRunner())
        await #expect(throws: VMModuleError.cliNotInstalled("utmctl")) {
            try await module.startVM(vm(provider: .utm))
        }
    }

    @Test func startVMThrowsOnNonZeroExitCode() async {
        let runner = FakeRunner()
        runner.stub("utmctl", arguments: ["start", "VM-ID-123"], stdout: "", exitCode: 1)
        let module = VMsModule(runner: runner)
        await #expect(throws: VMModuleError.commandFailed(exitCode: 1)) {
            try await module.startVM(vm(provider: .utm))
        }
    }

    @Test func startVMThrowsForProvidersWithoutLocalCLI() async {
        let module = VMsModule(runner: FakeRunner())
        for provider in [VMProviderKind.wsl2, .proxmox] {
            await #expect(throws: VMModuleError.unsupportedProvider(provider)) {
                try await module.startVM(vm(provider: provider))
            }
        }
    }

    // MARK: - Metadata and remote-action policy

    @Test func moduleMetadata() {
        let module = VMsModule(runner: FakeRunner())
        #expect(module.id == "vms")
        #expect(module.displayName == "VMs")
        #expect(module.sampleInterval == .seconds(10))
        #expect(module.actions == [
            ModuleActionDescriptor(id: "start", title: "Start", risk: .localWrite, targetRequired: true),
            ModuleActionDescriptor(id: "stop", title: "Stop", risk: .destructive, targetRequired: true),
        ])
    }

    @Test func destructiveStopIsAlwaysBlockedRemotelyForVMs() {
        #expect(RemoteActionPolicy.isAllowedRemotely(moduleID: "vms", risk: .destructive, permission: .rw) == false)
        #expect(RemoteActionPolicy.isAllowedRemotely(moduleID: "vms", risk: .destructive, permission: .ro) == false)
        #expect(RemoteActionPolicy.isAllowedRemotely(moduleID: "vms", risk: .localWrite, permission: .rw) == true)
        #expect(RemoteActionPolicy.isAllowedRemotely(moduleID: "vms", risk: .localWrite, permission: .ro) == false)
        #expect(RemoteActionPolicy.isAllowedRemotely(moduleID: "vms", risk: .read, permission: .ro) == true)
    }
}
