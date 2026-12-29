import ArgusShared
import Foundation

/// Workstation module (M11, `ARCHITECTURE.md` §10, ADR-0007): development
/// health of this machine — toolchain versions and drift against paired
/// hosts, uncommitted/unpushed work in user-listed repos, developer
/// credential expiry, and backup freshness (Time Machine / restic).
///
/// Runs entirely in the user context — no new privileges, no shell: every
/// external command goes through `WorkstationCommandRunner` (direct exec,
/// PATH-resolved, never `sh -c`), so injection surface stays zero and tests
/// route through a stub. Repo roots are user-listed paths, never discovered
/// by scanning.
public struct WorkstationHealthModule: WorkstationModule {
    public let id = "workstation"
    public let displayName = "Workstation"
    /// Inside the §10 5–30 min band; slow probes (git status, tmutil) make
    /// the fast end the useful end.
    public let sampleInterval: Duration = .seconds(300)
    public let actions: [ModuleActionDescriptor] = [
        ModuleActionDescriptor(id: "reveal-in-finder", title: "Reveal in Finder", risk: .read, targetRequired: true),
        ModuleActionDescriptor(id: "open-repo", title: "Open Repo", risk: .read, targetRequired: true),
    ]

    public let runner: any WorkstationCommandRunner
    /// User-listed repo paths, each probed directly (`git -C <path>`).
    public let repoRoots: [String]
    /// JSONL file the opt-in shell build hook appends to; nil disables
    /// build-timing collection.
    public let buildTimingsPath: String?

    public init(
        runner: any WorkstationCommandRunner = ProcessWorkstationCommandRunner(),
        repoRoots: [String] = [],
        buildTimingsPath: String? = nil
    ) {
        self.runner = runner
        self.repoRoots = repoRoots
        self.buildTimingsPath = buildTimingsPath
    }

    /// Fixed probe list: `--version` everywhere except Go, which spells it
    /// `go version`. A missing or failing tool is simply absent from the
    /// snapshot — never an error for the whole sample.
    static let probedTools: [(name: String, arguments: [String])] = [
        ("swift", ["--version"]),
        ("node", ["--version"]),
        ("python3", ["--version"]),
        ("go", ["version"]),
        ("rustc", ["--version"]),
        ("git", ["--version"]),
        ("docker", ["--version"]),
        ("brew", ["--version"]),
    ]

    public func availability() async -> ModuleAvailability {
        if (try? await runner.run(executable: "git", arguments: ["--version"])) != nil {
            return .available
        }
        return .notInstalled
    }

    /// One full collection pass. Failures of individual probes degrade to
    /// absent entries (or factual `detail` text) rather than throwing: a
    /// workstation with no Time Machine still reports repos and toolchains.
    public func sampleWorkstation(now: Date = .now) async -> WorkstationSnapshot {
        var toolchains: [ToolchainVersion] = []
        for (tool, arguments) in Self.probedTools {
            guard let output = try? await runner.run(executable: tool, arguments: arguments),
                  let version = Self.parseToolchainVersion(tool: tool, output: output) else { continue }
            toolchains.append(version)
        }

        var repos: [RepoStatusSummary] = []
        for path in repoRoots {
            guard let output = try? await runner.run(
                executable: "git",
                arguments: ["-C", path, "status", "--porcelain=v2", "--branch"]
            ) else { continue }
            repos.append(Self.parseGitPorcelainV2(output, repoPath: path))
        }

        var backups: [BackupStatus] = []
        if let output = try? await runner.run(executable: "tmutil", arguments: ["latestbackup"]) {
            backups.append(Self.parseTimeMachineLatestBackup(output, now: now))
        } else {
            backups.append(
                BackupStatus(provider: .timeMachine, lastBackupAt: nil, ageDays: nil, detail: "unavailable")
            )
        }

        var buildTimings: [BuildTimingRecord] = []
        if let buildTimingsPath,
           let contents = try? String(contentsOfFile: buildTimingsPath, encoding: .utf8) {
            buildTimings = contents.split(separator: "\n", omittingEmptySubsequences: true)
                .compactMap { Self.parseBuildTimingLine(String($0)) }
        }

        // Cert collection (`security`/mkcert) and paired-host toolchain
        // comparison arrive with their own passes; the parsers here are the
        // locked contract they feed.
        let health = Self.healthSummary(
            toolchains: toolchains,
            drift: [],
            repos: repos,
            certs: [],
            backups: backups
        )
        return WorkstationSnapshot(
            timestamp: now,
            toolchains: toolchains,
            drift: [],
            repos: repos,
            certs: [],
            backups: backups,
            buildTimings: buildTimings,
            status: health.status,
            summary: health.summary
        )
    }

    public func sample() async throws -> ModuleSnapshot {
        let snapshot = await sampleWorkstation()
        let dirty = snapshot.repos.filter { $0.uncommittedCount > 0 }.count
        let unpushed = snapshot.repos.filter { $0.unpushedCount > 0 }.count
        let expiring = snapshot.certs.filter { $0.daysRemaining <= 14 }.count
        var metrics: [String: ModuleMetricValue] = [
            "dirtyRepos": .number(Double(dirty)),
            "unpushedRepos": .number(Double(unpushed)),
            "expiringCerts": .number(Double(expiring)),
            "toolchainDriftCount": .number(Double(snapshot.drift.count)),
        ]
        if let oldestBackupDays = snapshot.backups.compactMap(\.ageDays).max() {
            metrics["oldestBackupDays"] = .number(oldestBackupDays)
        }
        return ModuleSnapshot(
            moduleID: id,
            timestamp: snapshot.timestamp,
            status: snapshot.status,
            summary: snapshot.summary,
            metrics: metrics
        )
    }

    // MARK: - Parsers (pure, cross-platform contract)

    /// Extracts the version from a tool's `--version` output. Per-tool
    /// patterns first — `swift --version` prints a swift-driver version
    /// before the real one, so a generic scan would pick the wrong token.
    public static func parseToolchainVersion(tool: String, output: String) -> ToolchainVersion? {
        guard let version = firstVersionToken(tool: tool, in: output) else { return nil }
        return ToolchainVersion(name: tool, version: version)
    }

    static func firstVersionToken(tool: String, in output: String) -> String? {
        let pattern: String
        switch tool {
        case "swift":
            pattern = "Apple Swift version ([0-9][^\\s]*)"
        case "python3", "python":
            pattern = "Python ([0-9][\\w.]*)"
        case "go":
            pattern = "go version go([0-9][\\w.]*)"
        case "rustc":
            pattern = "rustc ([0-9][\\w.]*)"
        case "git":
            pattern = "git version ([0-9][\\w.]*)"
        case "docker":
            pattern = "Docker version ([0-9][\\w.]*)"
        case "brew":
            pattern = "Homebrew ([0-9][\\w.]*)"
        case "node":
            pattern = "\\bv([0-9][\\w.]*)"
        default:
            pattern = "([0-9]+\\.[0-9]+(?:\\.[0-9]+)?)"
        }
        return firstMatch(of: pattern, in: output)
    }

    /// Version drift between this machine and paired hosts, matched by tool
    /// name. Hosts are visited sorted — dictionary order is not stable and
    /// the item order is user-visible. Remote-only tools (not installed
    /// locally) are skipped: absence is not drift.
    public static func computeToolchainDrift(
        local: [ToolchainVersion],
        remoteByHost: [String: [ToolchainVersion]]
    ) -> [ToolchainDriftItem] {
        let localByName = Dictionary(uniqueKeysWithValues: local.map { ($0.name, $0.version) })
        var items: [ToolchainDriftItem] = []
        for host in remoteByHost.keys.sorted() {
            for remote in remoteByHost[host] ?? [] {
                guard let localVersion = localByName[remote.name],
                      localVersion != remote.version else { continue }
                items.append(
                    ToolchainDriftItem(
                        tool: remote.name,
                        localVersion: localVersion,
                        remoteVersion: remote.version,
                        remoteHost: host
                    )
                )
            }
        }
        return items
    }

    /// `git status --porcelain=v2 --branch`: header lines start with `#`,
    /// change entries with `1`/`2`/`u`/`?`. Ahead count (`# branch.ab +A -B`)
    /// is the unpushed commit count.
    public static func parseGitPorcelainV2(_ output: String, repoPath: String) -> RepoStatusSummary {
        var branch: String?
        var unpushed = 0
        var uncommitted = 0
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if line.hasPrefix("# branch.head ") {
                let head = String(line.dropFirst("# branch.head ".count))
                branch = head == "(detached)" ? nil : head
            } else if line.hasPrefix("# branch.ab ") {
                let parts = line.split(separator: " ")
                if let aheadToken = parts.first(where: { $0.hasPrefix("+") }) {
                    unpushed = Int(aheadToken.dropFirst()) ?? 0
                }
            } else if line.hasPrefix("1 ")
                || line.hasPrefix("2 ")
                || line.hasPrefix("u ")
                || line.hasPrefix("? ")
            {
                uncommitted += 1
            }
        }
        let name = URL(fileURLWithPath: repoPath).lastPathComponent
        return RepoStatusSummary(
            name: name,
            path: repoPath,
            branch: branch,
            uncommittedCount: uncommitted,
            unpushedCount: unpushed
        )
    }

    /// Expiry date from either OpenSSL text
    /// (`notAfter=Jan 15 12:00:00 2027 GMT`, day single- or double-spaced)
    /// or an ISO-8601 string (fractional seconds and offsets allowed).
    /// Formatters are built per call — they are not Sendable.
    public static func parseCertExpiryDate(_ raw: String) -> Date? {
        if let matched = firstMatch(
            of: "([A-Z][a-z]{2} +\\d{1,2} \\d{2}:\\d{2}:\\d{2} \\d{4} GMT)",
            in: raw
        ) {
            let normalized = matched.replacingOccurrences(of: "  ", with: " ")
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "MMM d HH:mm:ss yyyy 'GMT'"
            return formatter.date(from: normalized)
        }
        if let candidate = firstMatch(
            of: "(\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(?:\\.\\d+)?(?:Z|[+-]\\d{2}:\\d{2}))",
            in: raw
        ) {
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: candidate) {
                return date
            }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return fractional.date(from: candidate)
        }
        return nil
    }

    /// Lines of `<name>\t<raw expiry>` (the pairing the credential-collection
    /// step emits). Lines without a parsable date are skipped, not guessed.
    public static func parseCertExpiryLines(
        _ output: String,
        kind: CertExpiryItem.Kind = .certificate,
        now: Date = .now
    ) -> [CertExpiryItem] {
        var items: [CertExpiryItem] = []
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let tab = rawLine.firstIndex(of: "\t") else { continue }
            let name = rawLine[..<tab].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            let expiryRaw = String(rawLine[rawLine.index(after: tab)...])
            guard let expiresAt = parseCertExpiryDate(expiryRaw) else { continue }
            let daysRemaining = Int(floor(expiresAt.timeIntervalSince(now) / 86400))
            items.append(
                CertExpiryItem(
                    name: name,
                    kind: kind,
                    expiresAt: expiresAt,
                    daysRemaining: daysRemaining
                )
            )
        }
        return items
    }

    /// `tmutil latestbackup` output — the backup set path (or a bare stamp).
    /// The `YYYY-MM-DD-HHMMSS` token is read anywhere in the text and parsed
    /// as UTC so ages stay deterministic regardless of host timezone.
    public static func parseTimeMachineLatestBackup(_ output: String, now: Date = .now) -> BackupStatus {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let stamp = firstMatch(of: "(\\d{4}-\\d{2}-\\d{2}-\\d{6})", in: trimmed),
              let lastBackupAt = dateFromBackupStamp(stamp) else {
            return BackupStatus(provider: .timeMachine, lastBackupAt: nil, ageDays: nil, detail: trimmed)
        }
        let ageDays = floor(now.timeIntervalSince(lastBackupAt) / 86400)
        return BackupStatus(
            provider: .timeMachine,
            lastBackupAt: lastBackupAt,
            ageDays: ageDays,
            detail: trimmed
        )
    }

    static func dateFromBackupStamp(_ stamp: String) -> Date? {
        let parts = stamp.split(separator: "-", omittingEmptySubsequences: true)
        guard parts.count == 4,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              let clock = Int(parts[3]) else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = clock / 10000
        components.minute = (clock % 10000) / 100
        components.second = clock % 100
        components.timeZone = TimeZone(identifier: "UTC")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar.date(from: components)
    }

    /// `restic snapshots --json` — array of snapshots with RFC 3339 `time`.
    /// Reports the newest snapshot; detail states the count factually.
    public static func parseResticSnapshotsJSON(_ data: Data, now: Date = .now) -> BackupStatus {
        guard let snapshots = try? JSONDecoder().decode([ResticSnapshotDTO].self, from: data) else {
            return BackupStatus(provider: .restic, lastBackupAt: nil, ageDays: nil, detail: "unparsable snapshots")
        }
        let times = snapshots.compactMap { parseRFC3339Timestamp($0.time) }
        guard let latest = times.max() else {
            let detail = snapshots.isEmpty ? "no snapshots" : "no parsable timestamps"
            return BackupStatus(provider: .restic, lastBackupAt: nil, ageDays: nil, detail: detail)
        }
        let ageDays = floor(now.timeIntervalSince(latest) / 86400)
        return BackupStatus(
            provider: .restic,
            lastBackupAt: latest,
            ageDays: ageDays,
            detail: "\(snapshots.count) snapshots"
        )
    }

    static func parseRFC3339Timestamp(_ raw: String) -> Date? {
        guard let candidate = firstMatch(
            of: "(\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(?:Z|[+-]\\d{2}:\\d{2}))",
            in: raw
        ) else { return nil }
        let formatter = ISO8601DateFormatter()
        return formatter.date(from: candidate)
    }

    /// One JSONL line from the opt-in build hook:
    /// `{"id":"…","project":"argus","command":"npm test","durationSeconds":12.5,
    ///   "succeeded":true,"timestamp":"2026-12-31T12:00:00Z"}`.
    /// Malformed lines yield nil — a bad line never drops the whole file.
    public static func parseBuildTimingLine(_ line: String) -> BuildTimingRecord? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let dto = try? decoder.decode(BuildTimingDTO.self, from: data) else { return nil }
        return BuildTimingRecord(
            id: dto.id,
            project: dto.project,
            command: dto.command,
            durationSeconds: dto.durationSeconds,
            succeeded: dto.succeeded,
            timestamp: dto.timestamp
        )
    }

    // MARK: - Status composition

    static func healthSummary(
        toolchains: [ToolchainVersion],
        drift: [ToolchainDriftItem],
        repos: [RepoStatusSummary],
        certs: [CertExpiryItem],
        backups: [BackupStatus]
    ) -> (status: String, summary: String) {
        let expiring = certs.filter { $0.daysRemaining <= 14 }.count
        let dirty = repos.filter { $0.uncommittedCount > 0 }.count
        let unpushed = repos.filter { $0.unpushedCount > 0 }.count
        let oldestBackupDays = backups.compactMap(\.ageDays).max()
        let needsAttention =
            expiring > 0 || dirty > 0 || unpushed > 0 || !drift.isEmpty
            || (oldestBackupDays ?? 0) > 7
        var parts = [counted(toolchains.count, "toolchain")]
        if dirty > 0 { parts.append(counted(dirty, "dirty repo")) }
        if unpushed > 0 { parts.append(counted(unpushed, "unpushed repo")) }
        if expiring > 0 { parts.append(counted(expiring, "expiring cert")) }
        if !drift.isEmpty { parts.append(counted(drift.count, "toolchain drift")) }
        return (needsAttention ? "warn" : "ok", parts.joined(separator: " · "))
    }

    static func counted(_ count: Int, _ noun: String) -> String {
        count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }

    static func firstMatch(of pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 2,
              let captured = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[captured])
    }
}

/// Errors surfaced by command execution. `missingBinary` is a fact about the
/// host, not a failure of the probe — callers degrade to "absent".
public enum WorkstationError: Error, Sendable, Equatable {
    case missingBinary(executable: String)
    case nonZeroExit(executable: String, status: Int32)
}

/// Injectable command surface (ADR-0006 fixture discipline): the module
/// never spawns processes directly, tests never depend on host tools.
public protocol WorkstationCommandRunner: Sendable {
    func run(executable: String, arguments: [String]) async throws -> String
}

/// Direct-exec runner: resolves the executable against PATH (no shell, no
/// `sh -c`), captures stdout (stderr only when stdout is empty — some tools
/// print versions there), and reports non-zero exits as facts.
public struct ProcessWorkstationCommandRunner: WorkstationCommandRunner {
    public init() {}

    public func run(executable: String, arguments: [String]) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.resume(
                        returning: try Self.perform(executable: executable, arguments: arguments)
                    )
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Synchronous exec; `Process` is not Sendable, so it is constructed and
    /// consumed entirely inside this function.
    static func perform(executable: String, arguments: [String]) throws -> String {
        guard let resolved = Self.resolveExecutable(executable) else {
            throw WorkstationError.missingBinary(executable: executable)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolved)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw WorkstationError.missingBinary(executable: executable)
        }
        // Short-lived probes: read to EOF first, then reap — output is tiny,
        // so pipe-buffer deadlock is not in play.
        let stdoutData = stdout.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw WorkstationError.nonZeroExit(executable: executable, status: process.terminationStatus)
        }
        var text = String(decoding: stdoutData, as: UTF8.self)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text = String(decoding: stderrData, as: UTF8.self)
        }
        return text
    }

    /// PATH lookup for bare names (`FileManager` checks executability);
    /// paths containing `/` are checked verbatim.
    public static func resolveExecutable(_ name: String) -> String? {
        if name.contains("/") {
            return FileManager.default.isExecutableFile(atPath: name) ? name : nil
        }
        let searchPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/local/bin"
        for directory in searchPath.split(separator: ":", omittingEmptySubsequences: true) {
            let candidate = "\(directory)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}

/// `restic snapshots --json` entry — only `time` is needed here.
struct ResticSnapshotDTO: Decodable {
    let time: String
}

/// Build-hook JSONL entry (see `parseBuildTimingLine`).
struct BuildTimingDTO: Decodable {
    let id: String?
    let project: String
    let command: String
    let durationSeconds: Double
    let succeeded: Bool
    let timestamp: Date
}
