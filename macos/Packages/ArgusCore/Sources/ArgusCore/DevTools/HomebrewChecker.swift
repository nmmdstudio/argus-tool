import Foundation

/// One outdated Homebrew formula or cask.
public struct OutdatedPackage: Sendable, Equatable, Codable, Identifiable {
    public var name: String
    public var installedVersion: String
    public var currentVersion: String
    public var isCask: Bool

    public init(name: String, installedVersion: String, currentVersion: String, isCask: Bool = false) {
        self.name = name
        self.installedVersion = installedVersion
        self.currentVersion = currentVersion
        self.isCask = isCask
    }

    /// Stable identity — a formula and a cask may share a name, so the kind
    /// is part of the ID.
    public var id: String { "\(isCask ? "cask" : "formula"):\(name)" }
}

/// Errors surfaced by ``HomebrewChecker``.
public enum CheckError: Error, Sendable, Equatable {
    case brewNotFound
    case commandFailed(Int32, String)
    case invalidOutput(String)
}

/// Checks for outdated Homebrew packages via the local `brew` CLI (no private APIs).
public struct HomebrewChecker: Sendable {
    public init() {}

    /// Decodes a `brew outdated --json=v2` report into packages sorted
    /// case-insensitively by name (formulae win name ties against casks).
    ///
    /// Accepts both the modern `[String]` and the legacy single-`String`
    /// shape of a cask's `installed_versions`. Throws
    /// ``CheckError/invalidOutput`` on malformed JSON.
    public static func parseOutdatedJSON(_ data: Data) throws -> [OutdatedPackage] {
        let report: BrewOutdatedReport
        do {
            report = try JSONDecoder().decode(BrewOutdatedReport.self, from: data)
        } catch let error as CheckError {
            throw error
        } catch {
            throw CheckError.invalidOutput("Malformed brew outdated JSON: \(error)")
        }

        var packages: [OutdatedPackage] = []
        packages.reserveCapacity(report.formulae.count + report.casks.count)
        for entry in report.formulae {
            packages.append(OutdatedPackage(
                name: entry.name,
                installedVersion: entry.installedVersions.joined(separator: ", "),
                currentVersion: entry.currentVersion,
                isCask: false
            ))
        }
        for entry in report.casks {
            packages.append(OutdatedPackage(
                name: entry.name,
                installedVersion: entry.installedVersions.joined(separator: ", "),
                currentVersion: entry.currentVersion,
                isCask: true
            ))
        }

        return packages.sorted { lhs, rhs in
            let l = lhs.name.lowercased()
            let r = rhs.name.lowercased()
            if l == r {
                return !lhs.isCask && rhs.isCask // tie-break: formulae before casks
            }
            return l < r
        }
    }

    /// Outdated formulae/casks from the local Homebrew installation.
    ///
    /// Runs `brew outdated --json=v2` off the calling thread with
    /// `HOMEBREW_NO_AUTO_UPDATE=1` so the check stays fast and read-only.
    /// Throws ``CheckError/brewNotFound`` when no brew executable exists
    /// (always the case off macOS).
    public func outdatedPackages() async throws -> [OutdatedPackage] {
        #if os(macOS)
        guard let brewPath = Self.findBrewExecutable() else {
            throw CheckError.brewNotFound
        }
        let (stdout, stderr, status) = try await Self.runBrew(at: brewPath)
        guard status == 0 else {
            let message = String(decoding: stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw CheckError.commandFailed(status, message)
        }
        return try Self.parseOutdatedJSON(stdout)
        #else
        throw CheckError.brewNotFound
        #endif
    }

    #if os(macOS)
    /// `/opt/homebrew/bin/brew` (Apple Silicon) before `/usr/local/bin/brew` (Intel).
    private static func findBrewExecutable() -> String? {
        let candidates = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Lock-protected data sink so pipe-draining queues can hand bytes back
    /// to the continuation under Swift 6 concurrency rules.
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

    /// Runs `brew outdated --json=v2`, draining stdout and stderr concurrently
    /// on background queues so a chatty child can never block on a full pipe
    /// buffer. The continuation resumes from `terminationHandler` only after
    /// both drains reach EOF, i.e. all output has been collected.
    private static func runBrew(at path: String) async throws -> (stdout: Data, stderr: Data, status: Int32) {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<(stdout: Data, stderr: Data, status: Int32), Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["outdated", "--json=v2"]

            // Read-only and fast: never let brew auto-update itself mid-check.
            var environment = ProcessInfo.processInfo.environment
            environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
            process.environment = environment

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let stdoutBox = DataBox()
            let stderrBox = DataBox()
            let group = DispatchGroup()
            let stdoutHandle = stdoutPipe.fileHandleForReading
            let stderrHandle = stderrPipe.fileHandleForReading

            group.enter()
            DispatchQueue.global().async {
                stdoutBox.set((try? stdoutHandle.readToEnd()) ?? Data())
                group.leave()
            }
            group.enter()
            DispatchQueue.global().async {
                stderrBox.set((try? stderrHandle.readToEnd()) ?? Data())
                group.leave()
            }

            process.terminationHandler = { proc in
                group.notify(queue: .global()) {
                    continuation.resume(returning: (stdoutBox.data, stderrBox.data, proc.terminationStatus))
                }
            }

            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                // No child was spawned, so only we hold the pipes' write ends
                // open — close them so the drain tasks see EOF and finish.
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()
                continuation.resume(throwing: error)
            }
        }
    }
    #endif
}

// MARK: - `brew outdated --json=v2` decoding

private struct BrewOutdatedReport: Decodable {
    struct Entry: Decodable {
        let name: String
        let installedVersions: [String]
        let currentVersion: String

        enum CodingKeys: String, CodingKey {
            case name
            case installedVersions = "installed_versions"
            case currentVersion = "current_version"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            currentVersion = try container.decode(String.self, forKey: .currentVersion)
            // Older Homebrew builds emitted a cask's installed_versions as a
            // single string; current builds always use an array. Accept both.
            if let versions = try? container.decode([String].self, forKey: .installedVersions) {
                installedVersions = versions
            } else if let version = try? container.decode(String.self, forKey: .installedVersions) {
                installedVersions = [version]
            } else {
                throw CheckError.invalidOutput("entry '\(name)' has no usable installed_versions")
            }
        }
    }

    let formulae: [Entry]
    let casks: [Entry]

    private enum CodingKeys: String, CodingKey {
        case formulae
        case casks
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        formulae = try container.decodeIfPresent([Entry].self, forKey: .formulae) ?? []
        casks = try container.decodeIfPresent([Entry].self, forKey: .casks) ?? []
    }
}
