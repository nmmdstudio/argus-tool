import ArgusShared
import Foundation

/// Runs a provider CLI and returns its stdout. Injectable so tests never
/// spawn a real process (ADR-0006 injectable-fixture discipline); the default
/// ``ProcessVMCommandRunner`` executes `Process` directly — never a shell.
public protocol VMCommandRunner: Sendable {
    /// Absolute path of the CLI `name`, or nil when it is not installed.
    func resolveExecutable(_ name: String) -> String?
    func run(executablePath: String, arguments: [String]) async throws -> (stdout: String, exitCode: Int32)
}

/// Errors thrown by ``VMsModule/startVM(_:)`` and ``VMsModule/stopVM(_:)``.
public enum VMModuleError: Error, Sendable, Equatable {
    case cliNotInstalled(String)
    case commandFailed(exitCode: Int32)
    case unsupportedProvider(VMProviderKind)
}

/// The default command runner: resolves CLIs in the standard install
/// locations and executes them with `Process` directly — no shell, so no
/// shell-injection surface and no reliance on `PATH`.
public struct ProcessVMCommandRunner: VMCommandRunner, Sendable {
    /// Directories searched, in order, when resolving a CLI by bare name.
    /// The last one is where UTM keeps `utmctl` inside the app bundle.
    public static let searchPaths = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/Applications/UTM.app/Contents/MacOS",
    ]

    public init() {}

    public func resolveExecutable(_ name: String) -> String? {
        let manager = FileManager.default
        if name.hasPrefix("/") {
            return manager.isExecutableFile(atPath: name) ? name : nil
        }
        for directory in Self.searchPaths {
            let candidate = (directory as NSString).appendingPathComponent(name)
            if manager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    public func run(executablePath: String, arguments: [String]) async throws -> (stdout: String, exitCode: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        // Close the parent's copy of each write end, otherwise the readers
        // below never see EOF after the child exits.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        // Drain both pipes concurrently so a chatty child never blocks on a
        // full pipe buffer while we wait for it to exit.
        async let stdoutData = Self.readAll(stdoutPipe.fileHandleForReading)
        async let stderrData = Self.readAll(stderrPipe.fileHandleForReading)
        let exitCode = await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
            DispatchQueue.global().async {
                process.waitUntilExit()
                continuation.resume(returning: process.terminationStatus)
            }
        }
        let stdout = await stdoutData
        _ = await stderrData
        return (String(decoding: stdout, as: UTF8.self), exitCode)
    }

    /// Reads a pipe to EOF off the cooperative pool (the read blocks).
    private static func readAll(_ handle: FileHandle) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: handle.readDataToEndOfFile())
            }
        }
    }
}

/// Milestone 10 `vms` module (ADR-0007, `ARCHITECTURE.md` §10): inventories
/// local VMs from their provider CLIs — UTM, Parallels, Lima, Colima and
/// Multipass — strictly offline and read-only while sampling. `start`/`stop`
/// are explicit user actions; `stop` is `.destructive` and therefore always
/// blocked remotely for `vms` by `RemoteActionPolicy`.
public final class VMsModule: WorkstationModule, Sendable {
    public let id = "vms"
    public let displayName = "VMs"
    public let sampleInterval = Duration.seconds(10)
    public let actions: [ModuleActionDescriptor] = [
        ModuleActionDescriptor(id: "start", title: "Start", risk: .localWrite, targetRequired: true),
        ModuleActionDescriptor(id: "stop", title: "Stop", risk: .destructive, targetRequired: true),
    ]

    private let runner: any VMCommandRunner

    public init(runner: any VMCommandRunner = ProcessVMCommandRunner()) {
        self.runner = runner
    }

    // MARK: - WorkstationModule

    /// `.available` when any provider CLI resolves, else `.notInstalled`.
    public func availability() async -> ModuleAvailability {
        for cli in Self.providerCLIs where runner.resolveExecutable(cli) != nil {
            return .available
        }
        return .notInstalled
    }

    /// The full inventory: every resolvable provider's CLI is asked for its
    /// list; a CLI that fails contributes no VMs but still counts as an
    /// available provider (it is installed).
    public func sampleDetailed() async -> VMsSnapshot {
        var vms: [VMSummary] = []
        var providers: [VMProviderKind] = []

        if let path = runner.resolveExecutable("utmctl") {
            providers.append(.utm)
            if let result = try? await runner.run(executablePath: path, arguments: ["list"]) {
                vms.append(contentsOf: Self.parseUTMList(result.stdout))
            }
        }
        if let path = runner.resolveExecutable("prlctl") {
            providers.append(.parallels)
            if let result = try? await runner.run(executablePath: path, arguments: ["list", "-a", "--json"]),
               let data = result.stdout.data(using: .utf8) {
                vms.append(contentsOf: Self.parseParallelsJSON(data))
            }
        }
        if let path = runner.resolveExecutable("limactl") {
            providers.append(.lima)
            if let result = try? await runner.run(executablePath: path, arguments: ["list", "--json"]) {
                vms.append(contentsOf: Self.parseLimaJSON(result.stdout))
            }
        }
        if let path = runner.resolveExecutable("colima") {
            providers.append(.colima)
            if let result = try? await runner.run(executablePath: path, arguments: ["status", "-j"]),
               let data = result.stdout.data(using: .utf8) {
                vms.append(contentsOf: Self.parseColimaStatusJSON(data))
            }
        }
        if let path = runner.resolveExecutable("multipass") {
            providers.append(.multipass)
            if let result = try? await runner.run(executablePath: path, arguments: ["list", "--format", "json"]),
               let data = result.stdout.data(using: .utf8) {
                vms.append(contentsOf: Self.parseMultipassJSON(data))
            }
        }

        return VMsSnapshot(
            timestamp: Date(),
            vms: vms,
            runningCount: vms.filter { $0.state == .running }.count,
            stoppedCount: vms.filter { $0.state == .stopped }.count,
            availableProviders: providers
        )
    }

    /// The collector-bus snapshot: running / stopped / total counts.
    public func sample() async throws -> ModuleSnapshot {
        let snapshot = await sampleDetailed()
        let total = snapshot.vms.count
        let line: String
        if total == 0 {
            line = snapshot.availableProviders.isEmpty ? "No VM providers installed" : "No VMs"
        } else {
            line = "\(snapshot.runningCount) running · \(snapshot.stoppedCount) stopped · \(total) total"
        }
        return ModuleSnapshot(
            moduleID: id,
            timestamp: snapshot.timestamp,
            status: "ok",
            summary: line,
            metrics: [
                "runningCount": .number(Double(snapshot.runningCount)),
                "stoppedCount": .number(Double(snapshot.stoppedCount)),
                "totalCount": .number(Double(total)),
            ]
        )
    }

    // MARK: - Actions

    /// Starts a VM with its provider's CLI, e.g. `utmctl start <id>`.
    public func startVM(_ vm: VMSummary) async throws {
        try await setVM(vm, verb: "start")
    }

    /// Stops a VM with its provider's CLI, e.g. `multipass stop <name>`.
    /// Destructive: always confirm inline naming the target first, and never
    /// offer it remotely (`RemoteActionPolicy` blocks it for `vms`).
    public func stopVM(_ vm: VMSummary) async throws {
        try await setVM(vm, verb: "stop")
    }

    private func setVM(_ vm: VMSummary, verb: String) async throws {
        let cli: String
        let arguments: [String]
        switch vm.provider {
        case .utm:
            cli = "utmctl"
            arguments = [verb, vm.id]
        case .parallels:
            cli = "prlctl"
            arguments = [verb, vm.id]
        case .lima:
            cli = "limactl"
            arguments = [verb, vm.name]
        case .colima:
            // Colima manages a single VM per profile; no target argument.
            cli = "colima"
            arguments = [verb]
        case .multipass:
            cli = "multipass"
            arguments = [verb, vm.name]
        case .wsl2, .proxmox:
            throw VMModuleError.unsupportedProvider(vm.provider)
        }
        guard let path = runner.resolveExecutable(cli) else {
            throw VMModuleError.cliNotInstalled(cli)
        }
        let result = try await runner.run(executablePath: path, arguments: arguments)
        guard result.exitCode == 0 else {
            throw VMModuleError.commandFailed(exitCode: result.exitCode)
        }
    }

    // MARK: - Parsers (static, never throw, malformed input -> skipped)

    private static let providerCLIs = ["utmctl", "prlctl", "limactl", "colima", "multipass"]

    /// `utmctl list`: skips the header row, then parses `UUID Status Name`
    /// rows (the name may contain spaces). Resource columns are not reported
    /// by this command, so they stay nil.
    public static func parseUTMList(_ text: String) -> [VMSummary] {
        // Local constant: a static `let Regex` is not concurrency-safe under
        // Swift 6 checking (Regex is not Sendable in this toolchain).
        let rowRegex =
            /^([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\s+(\S+)\s+(.+)$/
        var vms: [VMSummary] = []
        for line in text.split(separator: "\n").dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let match = trimmed.wholeMatch(of: rowRegex) else { continue }
            let captures = match.output
            vms.append(VMSummary(
                id: String(captures.1),
                name: String(captures.3).trimmingCharacters(in: .whitespaces),
                provider: .utm,
                state: vmState(from: String(captures.2)),
                cpus: nil,
                memoryBytes: nil,
                diskBytes: nil,
                address: nil
            ))
        }
        return vms
    }

    /// `prlctl list -a --json`: a JSON array of
    /// `{uuid, status, name, ip_configured}` objects. UUIDs may arrive wrapped
    /// in braces; an empty `ip_configured` means no address.
    public static func parseParallelsJSON(_ data: Data) -> [VMSummary] {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return []
        }
        return array.compactMap { object in
            guard let rawUUID = object["uuid"] as? String, !rawUUID.isEmpty else { return nil }
            let id = rawUUID.trimmingCharacters(in: CharacterSet(charactersIn: "{}"))
            let address = (object["ip_configured"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return VMSummary(
                id: id,
                name: (object["name"] as? String) ?? id,
                provider: .parallels,
                state: vmState(from: object["status"] as? String),
                cpus: nil,
                memoryBytes: nil,
                diskBytes: nil,
                address: address
            )
        }
    }

    /// `limactl list --json`: accepts both NDJSON (one object per line) and a
    /// single JSON array. Lima's name is its identity and its CLI target.
    public static func parseLimaJSON(_ text: String) -> [VMSummary] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            return array.compactMap { limaEntry(from: $0) }
        }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return nil }
            return limaEntry(from: object)
        }
    }

    private static func limaEntry(from object: [String: Any]) -> VMSummary? {
        guard let name = object["name"] as? String, !name.isEmpty else { return nil }
        return VMSummary(
            id: name,
            name: name,
            provider: .lima,
            state: vmState(from: object["status"] as? String),
            cpus: object["cpus"] as? Int,
            memoryBytes: uint64(object["memory"]),
            diskBytes: uint64(object["disk"]),
            address: nil
        )
    }

    /// `colima status -j`: a single object with `cpu`, `memory`, `disk` and
    /// `runtime` (or `status`). Colima runs one VM per profile, reported here
    /// as `colima`; anything that is not running counts as stopped.
    public static func parseColimaStatusJSON(_ data: Data) -> [VMSummary] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return []
        }
        let runtime = (object["runtime"] as? String) ?? (object["status"] as? String)
        let hasStats = object["cpu"] != nil || object["memory"] != nil || object["disk"] != nil
        guard runtime != nil || hasStats else { return [] }
        let isRunning = (runtime ?? "").lowercased() == "running"
        return [VMSummary(
            id: "colima",
            name: "colima",
            provider: .colima,
            state: isRunning ? .running : .stopped,
            cpus: object["cpu"] as? Int,
            memoryBytes: uint64(object["memory"]),
            diskBytes: uint64(object["disk"]),
            address: nil
        )]
    }

    /// `multipass list --format json`: `{list: [{name, state, ipv4, ...}]}`.
    /// The first non-empty `ipv4` entry is the address.
    public static func parseMultipassJSON(_ data: Data) -> [VMSummary] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = object["list"] as? [[String: Any]]
        else { return [] }
        return list.compactMap { entry in
            guard let name = entry["name"] as? String, !name.isEmpty else { return nil }
            let addresses = entry["ipv4"] as? [String]
            return VMSummary(
                id: name,
                name: name,
                provider: .multipass,
                state: vmState(from: entry["state"] as? String),
                cpus: nil,
                memoryBytes: nil,
                diskBytes: nil,
                address: addresses?.first { !$0.isEmpty }
            )
        }
    }

    // MARK: - Mapping helpers

    /// Provider status words -> the coarse ``VMState``; anything unrecognized
    /// is `.unknown`, never guessed.
    private static func vmState(from raw: String?) -> VMState {
        switch raw?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "running": .running
        case "stopped": .stopped
        case "paused": .paused
        case "suspended": .suspended
        default: .unknown
        }
    }

    private static func uint64(_ value: Any?) -> UInt64? {
        (value as? NSNumber)?.uint64Value
    }
}
