import ArgusCore
import ArgusShared
import Foundation
import Testing

/// WorkstationHealthModule (M11): parser contracts for toolchain versions,
/// paired-host drift, git porcelain v2, credential expiry, Time Machine /
/// restic backups and build-hook timings; module sampling through the
/// injectable runner (ADR-0006: tests never depend on host tools, except the
/// one real-runner round-trip against `/bin/echo`).
@Suite
struct WorkstationHealthModuleTests {
    // MARK: - Fixtures

    /// Exact-match routes; unmatched probes throw `missingBinary`, which is
    /// what a host without the tool produces.
    actor StubWorkstationRunner: WorkstationCommandRunner {
        struct Route: Sendable {
            let executable: String
            let arguments: [String]
            let output: String
            var failure: WorkstationError? = nil

            init(
                executable: String,
                arguments: [String],
                output: String,
                failure: WorkstationError? = nil
            ) {
                self.executable = executable
                self.arguments = arguments
                self.output = output
                self.failure = failure
            }
        }

        private var routes: [Route]
        private(set) var invocations: [(executable: String, arguments: [String])] = []

        init(routes: [Route] = []) {
            self.routes = routes
        }

        func run(executable: String, arguments: [String]) async throws -> String {
            invocations.append((executable, arguments))
            for route in routes where route.executable == executable && route.arguments == arguments {
                if let failure = route.failure {
                    throw failure
                }
                return route.output
            }
            throw WorkstationError.missingBinary(executable: executable)
        }
    }

    static func utcDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int = 0,
        _ minute: Int = 0,
        _ second: Int = 0
    ) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        components.timeZone = TimeZone(identifier: "UTC")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar.date(from: components)!
    }

    static let dirtyPorcelainOutput = """
        # branch.oid 1234567890abcdef1234567890abcdef12345678
        # branch.head main
        # branch.upstream origin/main
        # branch.ab +2 -1
        1 .M N... 100644 100644 100644 111111111111111111111111111111111111111 222222222222222222222222222222222222222 docs/SYSTEM.md
        1 .M N... 100644 100644 100644 333333333333333333333333333333333333333 444444444444444444444444444444444444444 TASTE.md
        u N... 100644 100644 100644 555555555555555555555555555555555555555 666666666666666666666666666666666666666 untracked.swift
        ? scratch.md
        """

    // MARK: - Toolchain versions

    @Test
    func toolchainVersionParsingPerTool() {
        let swift = WorkstationHealthModule.parseToolchainVersion(
            tool: "swift",
            output: """
            swift-driver version: 1.168.6
            Apple Swift version 6.4.4 (swiftlang-...)
            Target: arm64-apple-macosx27.3.0
            """
        )
        #expect(swift?.version == "6.4.4")

        let node = WorkstationHealthModule.parseToolchainVersion(tool: "node", output: "v22.3.0\n")
        #expect(node?.version == "22.3.0")

        let python = WorkstationHealthModule.parseToolchainVersion(
            tool: "python3",
            output: "Python 3.12.4\n"
        )
        #expect(python?.version == "3.12.4")

        let go = WorkstationHealthModule.parseToolchainVersion(
            tool: "go",
            output: "go version go1.22.5 darwin/arm64\n"
        )
        #expect(go?.version == "1.22.5")

        let rust = WorkstationHealthModule.parseToolchainVersion(
            tool: "rustc",
            output: "rustc 1.79.0 (cf9afda 2024-06-17)\n"
        )
        #expect(rust?.version == "1.79.0")

        let git = WorkstationHealthModule.parseToolchainVersion(
            tool: "git",
            output: "git version 2.45.2 (Apple Git-154)\n"
        )
        #expect(git?.version == "2.45.2")

        let docker = WorkstationHealthModule.parseToolchainVersion(
            tool: "docker",
            output: "Docker version 26.1.4, build cb74dcd\n"
        )
        #expect(docker?.version == "26.1.4")

        let brew = WorkstationHealthModule.parseToolchainVersion(
            tool: "brew",
            output: "Homebrew 4.3.12\n"
        )
        #expect(brew?.version == "4.3.12")

        let unknown = WorkstationHealthModule.parseToolchainVersion(
            tool: "deno",
            output: "deno 1.44.0 (a5be45a)\nv8 12.6.228.9\n"
        )
        #expect(unknown?.version == "1.44.0")

        let garbage = WorkstationHealthModule.parseToolchainVersion(tool: "swift", output: "not installed")
        #expect(garbage == nil)
    }

    @Test
    func toolchainDriftAcrossHosts() {
        let local = [
            ToolchainVersion(name: "node", version: "22.3.0"),
            ToolchainVersion(name: "go", version: "1.22.5"),
            ToolchainVersion(name: "git", version: "2.45.2"),
        ]
        let remoteByHost: [String: [ToolchainVersion]] = [
            "buildbox": [
                ToolchainVersion(name: "node", version: "22.3.0"),  // same → not drift
                ToolchainVersion(name: "go", version: "1.23.0"),  // drift
            ],
            "docker-host": [
                ToolchainVersion(name: "git", version: "2.44.0"),  // drift
                ToolchainVersion(name: "docker", version: "27.0.1"),  // not installed locally → not drift
            ],
        ]
        let items = WorkstationHealthModule.computeToolchainDrift(local: local, remoteByHost: remoteByHost)
        let ids = items.map(\.id)
        #expect(ids == ["buildbox/go", "docker-host/git"])

        let first = items.first
        let second = items.last
        #expect(first?.tool == "go")
        #expect(first?.localVersion == "1.22.5")
        #expect(first?.remoteVersion == "1.23.0")
        #expect(first?.remoteHost == "buildbox")
        #expect(second?.tool == "git")
        #expect(second?.localVersion == "2.45.2")
        #expect(second?.remoteVersion == "2.44.0")
    }

    // MARK: - Git porcelain v2

    @Test
    func gitPorcelainV2DirtyAndUnpushed() {
        let summary = WorkstationHealthModule.parseGitPorcelainV2(
            Self.dirtyPorcelainOutput,
            repoPath: "/Users/jerin/Developer/argus-tool"
        )
        #expect(summary.id == "/Users/jerin/Developer/argus-tool")
        #expect(summary.name == "argus-tool")
        #expect(summary.branch == "main")
        #expect(summary.uncommittedCount == 4)
        #expect(summary.unpushedCount == 2)
    }

    @Test
    func gitPorcelainV2DetachedHead() {
        let output = """
            # branch.oid 1234567890abcdef1234567890abcdef12345678
            # branch.head (detached)
            # branch.ab +0 -0
            """
        let summary = WorkstationHealthModule.parseGitPorcelainV2(output, repoPath: "/src/kernel")
        #expect(summary.branch == nil)
        #expect(summary.uncommittedCount == 0)
        #expect(summary.unpushedCount == 0)
        #expect(summary.name == "kernel")
    }

    @Test
    func gitPorcelainV2Clean() {
        let output = """
            # branch.oid 1234567890abcdef1234567890abcdef12345678
            # branch.head main
            # branch.upstream origin/main
            # branch.ab +0 -0
            """
        let summary = WorkstationHealthModule.parseGitPorcelainV2(output, repoPath: "/src/clean")
        #expect(summary.branch == "main")
        #expect(summary.uncommittedCount == 0)
        #expect(summary.unpushedCount == 0)
    }

    // MARK: - Credential expiry

    @Test
    func certExpiryDateParsing() {
        let expected = Self.utcDate(2027, 1, 15, 12, 0, 0)

        let openSSL = WorkstationHealthModule.parseCertExpiryDate("notAfter=Jan 15 12:00:00 2027 GMT")
        #expect(openSSL == expected)

        let doubleSpacedDay = WorkstationHealthModule.parseCertExpiryDate("notAfter=Jan  5 12:00:00 2027 GMT")
        #expect(doubleSpacedDay == Self.utcDate(2027, 1, 5, 12, 0, 0))

        let iso = WorkstationHealthModule.parseCertExpiryDate("2027-01-15T12:00:00Z")
        #expect(iso == expected)

        let fractional = WorkstationHealthModule.parseCertExpiryDate("2027-01-15T12:00:00.123Z")
        let delta = fractional.map { abs($0.timeIntervalSince(expected) - 0.123) }
        #expect((delta ?? 1) < 0.001)

        let offset = WorkstationHealthModule.parseCertExpiryDate("2027-01-15T13:00:00+01:00")
        #expect(offset == expected)

        let garbage = WorkstationHealthModule.parseCertExpiryDate("expires soon-ish")
        #expect(garbage == nil)
    }

    @Test
    func certExpiryLinesAndDaysRemaining() {
        let now = Self.utcDate(2027, 1, 1)
        let output = """
        Apple Development: Jerin (AB12CD34)\tnotAfter=Jan 15 12:00:00 2027 GMT
        iOS Distribution\t2027-06-01T00:00:00Z
        broken\tnot a date
        """
        let items = WorkstationHealthModule.parseCertExpiryLines(output, now: now)
        let names = items.map(\.name)
        #expect(names == ["Apple Development: Jerin (AB12CD34)", "iOS Distribution"])

        let first = items.first
        #expect(first?.kind == .certificate)
        #expect(first?.id == "Apple Development: Jerin (AB12CD34)")
        #expect(first?.daysRemaining == 14)

        let last = items.last
        #expect(last?.daysRemaining == 151)

        let profiles = WorkstationHealthModule.parseCertExpiryLines(
            output,
            kind: .provisioningProfile,
            now: now
        )
        let profileKinds = profiles.map(\.kind)
        #expect(profileKinds == [.provisioningProfile, .provisioningProfile])
    }

    // MARK: - Backups

    @Test
    func timeMachineLatestBackupFromPath() {
        let now = Self.utcDate(2026, 12, 31, 14, 5, 32)
        let output = "/Volumes/Argus Backup/Backups.backupdb/jerin/2026-12-28-140532.backup\n"
        let status = WorkstationHealthModule.parseTimeMachineLatestBackup(output, now: now)
        #expect(status.provider == .timeMachine)
        #expect(status.lastBackupAt == Self.utcDate(2026, 12, 28, 14, 5, 32))
        #expect(status.ageDays == 3.0)
    }

    @Test
    func timeMachineLatestBackupBareStamp() {
        let now = Self.utcDate(2026, 12, 31, 14, 5, 32)
        let status = WorkstationHealthModule.parseTimeMachineLatestBackup("2026-12-28-140532", now: now)
        #expect(status.lastBackupAt == Self.utcDate(2026, 12, 28, 14, 5, 32))
        #expect(status.ageDays == 3.0)
    }

    @Test
    func timeMachineNoParsableBackup() {
        let status = WorkstationHealthModule.parseTimeMachineLatestBackup(
            "tmutil: no backups found.",
            now: Self.utcDate(2027, 1, 1)
        )
        #expect(status.lastBackupAt == nil)
        #expect(status.ageDays == nil)
        #expect(status.detail == "tmutil: no backups found.")
    }

    @Test
    func resticSnapshotsLatestOfMultiple() {
        let now = Self.utcDate(2026, 12, 31, 14, 5, 32)
        let json = """
        [
          {"time": "2026-12-20T10:00:00.123456+01:00"},
          {"time": "2026-12-28T14:05:32Z"}
        ]
        """
        let status = WorkstationHealthModule.parseResticSnapshotsJSON(Data(json.utf8), now: now)
        #expect(status.provider == .restic)
        #expect(status.lastBackupAt == Self.utcDate(2026, 12, 28, 14, 5, 32))
        #expect(status.ageDays == 3.0)
        #expect(status.detail == "2 snapshots")
    }

    @Test
    func resticSnapshotsEmptyAndUnparsable() {
        let empty = WorkstationHealthModule.parseResticSnapshotsJSON(
            Data("[]".utf8),
            now: Self.utcDate(2027, 1, 1)
        )
        #expect(empty.lastBackupAt == nil)
        #expect(empty.detail == "no snapshots")

        let garbage = WorkstationHealthModule.parseResticSnapshotsJSON(
            Data("{not json".utf8),
            now: Self.utcDate(2027, 1, 1)
        )
        #expect(garbage.lastBackupAt == nil)
        #expect(garbage.detail == "unparsable snapshots")
    }

    // MARK: - Build timings

    @Test
    func buildTimingLineParsing() {
        let record = WorkstationHealthModule.parseBuildTimingLine(
            #"{"id":"argus/test","project":"argus","command":"npm test","durationSeconds":12.5,"succeeded":true,"timestamp":"2026-12-31T12:00:00Z"}"#
        )
        #expect(record?.id == "argus/test")
        #expect(record?.project == "argus")
        #expect(record?.command == "npm test")
        #expect(record?.durationSeconds == 12.5)
        #expect(record?.succeeded == true)
        #expect(record?.timestamp == Self.utcDate(2026, 12, 31, 12, 0, 0))

        let withoutID = WorkstationHealthModule.parseBuildTimingLine(
            #"{"project":"argus","command":"npm run build","durationSeconds":3.5,"succeeded":false,"timestamp":"2026-12-31T12:00:00Z"}"#
        )
        #expect(withoutID?.id == "argus/npm run build")

        let garbage = WorkstationHealthModule.parseBuildTimingLine(#"{"broken"#)
        #expect(garbage == nil)
        let blank = WorkstationHealthModule.parseBuildTimingLine("   ")
        #expect(blank == nil)
    }

    // MARK: - Module contract and sampling

    @Test
    func moduleContractMetadata() {
        let module = WorkstationHealthModule(runner: StubWorkstationRunner())
        let id = module.id
        let displayName = module.displayName
        let interval = module.sampleInterval
        let actions = module.actions
        #expect(id == "workstation")
        #expect(displayName == "Workstation")
        #expect(interval == .seconds(300))
        #expect(actions.map(\.id) == ["reveal-in-finder", "open-repo"])
        #expect(actions.allSatisfy { $0.risk == .read && $0.targetRequired })
    }

    @Test
    func sampleWorkstationThroughStubRunner() async throws {
        let repoPath = "/Users/jerin/Developer/argus-tool"
        let stub = StubWorkstationRunner(routes: [
            StubWorkstationRunner.Route(
                executable: "git",
                arguments: ["--version"],
                output: "git version 2.45.2 (Apple Git-154)\n"
            ),
            StubWorkstationRunner.Route(
                executable: "swift",
                arguments: ["--version"],
                output: """
                swift-driver version: 1.168.6
                Apple Swift version 6.4.4 (swiftlang-...)
                Target: arm64-apple-macosx27.3.0
                """
            ),
            StubWorkstationRunner.Route(
                executable: "node",
                arguments: ["--version"],
                output: "v22.3.0\n"
            ),
            StubWorkstationRunner.Route(
                executable: "tmutil",
                arguments: ["latestbackup"],
                output: "/Volumes/Argus Backup/Backups.backupdb/jerin/2026-12-28-140532.backup\n"
            ),
            StubWorkstationRunner.Route(
                executable: "git",
                arguments: ["-C", repoPath, "status", "--porcelain=v2", "--branch"],
                output: Self.dirtyPorcelainOutput
            ),
        ])
        let module = WorkstationHealthModule(runner: stub, repoRoots: [repoPath])

        let now = Self.utcDate(2026, 12, 31, 14, 5, 32)
        let snapshot = await module.sampleWorkstation(now: now)

        let toolchainNames = snapshot.toolchains.map(\.name)
        #expect(toolchainNames == ["swift", "node", "git"])
        let versions = snapshot.toolchains.map(\.version)
        #expect(versions == ["6.4.4", "22.3.0", "2.45.2"])

        let repos = snapshot.repos
        #expect(repos.count == 1)
        #expect(repos.first?.name == "argus-tool")
        #expect(repos.first?.uncommittedCount == 4)
        #expect(repos.first?.unpushedCount == 2)

        let backups = snapshot.backups
        #expect(backups.count == 1)
        #expect(backups.first?.lastBackupAt == Self.utcDate(2026, 12, 28, 14, 5, 32))
        #expect(backups.first?.ageDays == 3.0)

        #expect(snapshot.certs.isEmpty)
        #expect(snapshot.drift.isEmpty)
        #expect(snapshot.buildTimings.isEmpty)
        #expect(snapshot.timestamp == now)
        #expect(snapshot.status == "warn")
        #expect(snapshot.summary == "3 toolchains · 1 dirty repo · 1 unpushed repo")

        let invocations = await stub.invocations
        let probedGitStatus = invocations.contains {
            $0.executable == "git" && $0.arguments.contains(repoPath)
        }
        #expect(probedGitStatus)

        let moduleSnapshot = try await module.sample()
        let metrics = moduleSnapshot.metrics
        #expect(moduleSnapshot.moduleID == "workstation")
        #expect(moduleSnapshot.status == "warn")
        #expect(moduleSnapshot.summary == "3 toolchains · 1 dirty repo · 1 unpushed repo")
        #expect(metrics["dirtyRepos"] == .number(1))
        #expect(metrics["unpushedRepos"] == .number(1))
        #expect(metrics["expiringCerts"] == .number(0))
        #expect(metrics["toolchainDriftCount"] == .number(0))
        // sample() samples at wall-clock now, so only presence is asserted.
        #expect(metrics["oldestBackupDays"] != nil)
    }

    @Test
    func sampleWorkstationWithoutTimeMachineStaysFactual() async throws {
        let stub = StubWorkstationRunner(routes: [
            StubWorkstationRunner.Route(
                executable: "git",
                arguments: ["--version"],
                output: "git version 2.45.2\n"
            ),
        ])
        let module = WorkstationHealthModule(runner: stub, repoRoots: [])
        let snapshot = await module.sampleWorkstation(now: Self.utcDate(2027, 1, 1))
        let backups = snapshot.backups
        #expect(backups.count == 1)
        #expect(backups.first?.lastBackupAt == nil)
        #expect(backups.first?.ageDays == nil)
        #expect(backups.first?.detail == "unavailable")
        #expect(snapshot.status == "ok")
        #expect(snapshot.summary == "1 toolchain")

        let moduleSnapshot = try await module.sample()
        #expect(moduleSnapshot.metrics["oldestBackupDays"] == nil)
        #expect(moduleSnapshot.metrics["dirtyRepos"] == .number(0))
    }

    @Test
    func availabilityFollowsGitProbe() async {
        let present = WorkstationHealthModule(runner: StubWorkstationRunner(routes: [
            StubWorkstationRunner.Route(
                executable: "git",
                arguments: ["--version"],
                output: "git version 2.45.2\n"
            ),
        ]))
        let available = await present.availability()
        #expect(available == .available)

        let absent = WorkstationHealthModule(runner: StubWorkstationRunner())
        let notInstalled = await absent.availability()
        #expect(notInstalled == .notInstalled)
    }

    // MARK: - Real runner round-trip

    @Test
    func processRunnerExecutesRealCommand() async throws {
        let runner = ProcessWorkstationCommandRunner()
        let output = try await runner.run(executable: "/bin/echo", arguments: ["hello"])
        #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")
    }

    @Test
    func processRunnerReportsMissingBinary() async {
        let runner = ProcessWorkstationCommandRunner()
        do {
            _ = try await runner.run(executable: "/nonexistent/argus-missing", arguments: [])
            Issue.record("expected missingBinary for a nonexistent executable")
        } catch let error as WorkstationError {
            #expect(error == .missingBinary(executable: "/nonexistent/argus-missing"))
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }
}
