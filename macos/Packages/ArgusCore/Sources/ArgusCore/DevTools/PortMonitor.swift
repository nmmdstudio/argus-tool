#if os(macOS)
import ArgusShared
import Darwin
import Foundation

/// Scans listening TCP/UDP sockets and resolves them to projects — no `lsof` subprocess (ADR-004).
public struct PortMonitor: Sendable {
    public enum TerminationDecision: Sendable, Equatable {
        case allowed
        case requiresConfirmation(reason: String)
        case blocked(reason: String)
    }

    public enum TerminationError: Error, Sendable, Equatable {
        case blocked(String)
        case confirmationRequired(String)
        case signalFailed(Int32)
    }

    private static let projectMarkers = [
        ".git",
        "Package.swift",
        "package.json",
        "Cargo.toml",
        "pyproject.toml",
    ]

    private static let systemProcessNames: Set<String> = [
        "launchd",
        "kernel_task",
        "WindowServer",
        "loginwindow",
        "ControlCenter",
        "Dock",
        "Finder",
        "SystemUIServer",
        "mDNSResponder",
        "sshd",
        "configd",
        "coreaudiod",
        "ArgusApp",
    ]

    public init() {}

    /// Currently listening TCP and bound UDP ports owned by accessible processes.
    public func listeningPorts() -> [PortEntry] {
        let estimatedCount = max(Int(proc_listallpids(nil, 0)), 512)
        var pids = [pid_t](repeating: 0, count: estimatedCount * 2)
        let bytesReturned = pids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        guard bytesReturned > 0 else {
            return []
        }

        let pidCount = Int(bytesReturned)
        var seen = Set<String>()
        var entries: [PortEntry] = []

        var processNameCache: [Int32: String] = [:]
        var projectCache: [Int32: String?] = [:]
        var branchCache: [Int32: String?] = [:]
        var cwdCache: [Int32: String?] = [:]

        for index in 0..<min(pidCount, pids.count) {
            let pid = pids[index]
            guard pid > 0 else { continue }

            let sockets = Self.listeningSockets(for: pid)
            guard !sockets.isEmpty else { continue }

            let processName: String
            if let cached = processNameCache[pid] {
                processName = cached
            } else {
                let resolved = Self.processName(for: pid)
                processNameCache[pid] = resolved
                processName = resolved
            }

            let cwd: String?
            if let cached = cwdCache[pid] {
                cwd = cached
            } else {
                let resolved = Self.workingDirectory(for: pid)
                cwdCache[pid] = resolved
                cwd = resolved
            }

            let project: String?
            if let cached = projectCache[pid] {
                project = cached
            } else {
                let resolved = cwd.flatMap {
                    Self.resolveProjectName(fromDirectory: $0)
                }
                projectCache[pid] = resolved
                project = resolved
            }

            let gitBranch: String?
            if let cached = branchCache[pid] {
                gitBranch = cached
            } else {
                let resolved = cwd.flatMap {
                    Self.resolveGitBranch(fromDirectory: $0)
                }
                branchCache[pid] = resolved
                gitBranch = resolved
            }

            for socket in sockets {
                let entry = PortEntry(
                    port: socket.port,
                    transport: socket.transport,
                    pid: pid,
                    processName: processName,
                    project: project,
                    gitBranch: gitBranch
                )
                if seen.insert(entry.id).inserted {
                    entries.append(entry)
                }
            }
        }

        return entries.sorted { lhs, rhs in
            if lhs.port != rhs.port { return lhs.port < rhs.port }
            if lhs.transport != rhs.transport { return lhs.transport.rawValue < rhs.transport.rawValue }
            return lhs.pid < rhs.pid
        }
    }

    /// Walks up from `path` to the nearest project marker and returns that directory's basename.
    public static func resolveProjectName(
        fromDirectory path: String,
        maxDepth: Int = 12,
        fileManager: FileManager = .default
    ) -> String? {
        guard !path.isEmpty, path != "/" else { return nil }
        var current = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        for _ in 0..<maxDepth {
            let currentPath = current.path
            if currentPath == "/" || currentPath == NSHomeDirectory() {
                break
            }
            for marker in projectMarkers {
                let candidate = current.appendingPathComponent(marker).path
                if fileManager.fileExists(atPath: candidate) {
                    let name = current.lastPathComponent
                    return name.isEmpty || name == "/" ? nil : name
                }
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == currentPath {
                break
            }
            current = parent
        }
        return nil
    }

    /// Walks up from `path` to find `.git/HEAD` (including worktree `gitdir:`
    /// pointer files) and returns the branch name or 7-char detached SHA.
    /// Reads files directly — zero subprocesses.
    public static func resolveGitBranch(
        fromDirectory path: String,
        maxDepth: Int = 12,
        fileManager: FileManager = .default
    ) -> String? {
        guard !path.isEmpty, path != "/" else { return nil }
        var current = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        for _ in 0..<maxDepth {
            let currentPath = current.path
            if currentPath == "/" { break }

            let dotGit = current.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                let headURL: URL
                if isDir.boolValue {
                    headURL = dotGit.appendingPathComponent("HEAD")
                } else if let content = try? String(contentsOf: dotGit, encoding: .utf8),
                          let line = content.split(whereSeparator: \.isNewline).first,
                          line.hasPrefix("gitdir:") {
                    let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                    let gitDir = raw.hasPrefix("/")
                        ? URL(fileURLWithPath: raw, isDirectory: true)
                        : current.appendingPathComponent(raw, isDirectory: true)
                    headURL = gitDir.appendingPathComponent("HEAD")
                } else {
                    return nil
                }

                guard let headRaw = try? String(contentsOf: headURL, encoding: .utf8) else {
                    return nil
                }
                return parseGitHEAD(headRaw)
            }

            let parent = current.deletingLastPathComponent()
            if parent.path == currentPath { break }
            current = parent
        }
        return nil
    }

    /// Parses the content of a `.git/HEAD` file into a branch name or 7-char SHA.
    public static func parseGitHEAD(_ content: String) -> String? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let branchPrefix = "ref: refs/heads/"
        if trimmed.hasPrefix(branchPrefix) {
            let branch = String(trimmed.dropFirst(branchPrefix.count))
            return branch.isEmpty ? nil : branch
        }
        let refPrefix = "ref: "
        if trimmed.hasPrefix(refPrefix) {
            let ref = String(trimmed.dropFirst(refPrefix.count))
            return ref.isEmpty ? nil : ref
        }
        return String(trimmed.prefix(7))
    }

    /// Returns ports where more than one distinct PID is bound on the same `(port, transport)`.
    public static func conflictingPorts(in entries: [PortEntry]) -> Set<UInt16> {
        struct Key: Hashable {
            let port: UInt16
            let transport: PortEntry.Transport
        }
        var pidsByKey: [Key: Set<Int32>] = [:]
        for entry in entries {
            pidsByKey[Key(port: entry.port, transport: entry.transport), default: []].insert(entry.pid)
        }
        var conflicts = Set<UInt16>()
        for (key, pids) in pidsByKey where pids.count > 1 {
            conflicts.insert(key.port)
        }
        return conflicts
    }

    /// Returns descendant PIDs of `rootPID` in post-order (deepest children first)
    /// so process trees can be signalled safely without orphaning grandchildren.
    /// Guards against cycles in synthetic or racing parent maps.
    public static func descendantPIDs(
        of rootPID: Int32,
        parentByPID: [Int32: Int32]
    ) -> [Int32] {
        var childrenByParent: [Int32: [Int32]] = [:]
        for (pid, ppid) in parentByPID where pid != ppid {
            childrenByParent[ppid, default: []].append(pid)
        }
        for key in childrenByParent.keys {
            childrenByParent[key]?.sort()
        }

        var result: [Int32] = []
        var visited: Set<Int32> = [rootPID]

        func visit(_ pid: Int32) {
            guard let children = childrenByParent[pid] else { return }
            for child in children where visited.insert(child).inserted {
                visit(child)
                result.append(child)
            }
        }
        visit(rootPID)
        return result
    }

    /// Safely terminates `rootPID` and all its same-user descendants (children first).
    /// Enforces `evaluateTermination` on the root AND every descendant before sending any signal.
    public func terminateProcessTree(
        rootPID: Int32,
        processName: String,
        allowConfirmedSystem: Bool = false
    ) throws {
        let rootOwner = Self.ownerUID(for: rootPID)
        let rootDecision = Self.evaluateTermination(pid: rootPID, processName: processName, ownerUID: rootOwner)
        switch rootDecision {
        case let .blocked(reason):
            throw TerminationError.blocked(reason)
        case let .requiresConfirmation(reason):
            guard allowConfirmedSystem else {
                throw TerminationError.confirmationRequired(reason)
            }
        case .allowed:
            break
        }

        let parentMap = Self.allParentPIDs()
        let descendants = Self.descendantPIDs(of: rootPID, parentByPID: parentMap)

        var safeDescendants: [Int32] = []
        for childPID in descendants {
            let childName = Self.processName(for: childPID)
            let childOwner = Self.ownerUID(for: childPID)
            let decision = Self.evaluateTermination(pid: childPID, processName: childName, ownerUID: childOwner)
            switch decision {
            case .allowed:
                safeDescendants.append(childPID)
            case .requiresConfirmation:
                if allowConfirmedSystem {
                    safeDescendants.append(childPID)
                } else {
                    throw TerminationError.confirmationRequired("\(childName) (PID \(childPID)) requires confirmation.")
                }
            case let .blocked(reason):
                throw TerminationError.blocked(reason)
            }
        }

        for childPID in safeDescendants {
            _ = kill(childPID, SIGTERM)
        }
        if kill(rootPID, SIGTERM) != 0 {
            throw TerminationError.signalFailed(errno)
        }
    }

    private static func allParentPIDs() -> [Int32: Int32] {
        let estimatedCount = max(Int(proc_listallpids(nil, 0)), 512)
        var pids = [pid_t](repeating: 0, count: estimatedCount * 2)
        let bytesReturned = pids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        guard bytesReturned > 0 else { return [:] }

        let pidCount = min(Int(bytesReturned), pids.count)
        var map: [Int32: Int32] = [:]
        for index in 0..<pidCount {
            let pid = pids[index]
            guard pid > 0 else { continue }
            var bsdInfo = proc_bsdinfo()
            let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, Int32(MemoryLayout<proc_bsdinfo>.stride))
            if size == MemoryLayout<proc_bsdinfo>.stride {
                map[pid] = Int32(bsdInfo.pbi_ppid)
            }
        }
        return map
    }

    /// Evaluates whether terminating `pid` is allowed, requires confirmation, or is hard-blocked.
    public static func evaluateTermination(
        pid: Int32,
        processName: String,
        ownerUID: uid_t?,
        currentUID: uid_t = getuid(),
        selfPID: Int32 = getpid()
    ) -> TerminationDecision {
        if pid <= 1 {
            return .blocked(reason: "System root process (PID \(pid)) cannot be terminated.")
        }
        if pid == selfPID {
            return .blocked(reason: "Argus cannot terminate itself.")
        }
        guard let ownerUID else {
            return .blocked(reason: "Cannot verify owner UID for PID \(pid).")
        }
        if ownerUID != currentUID {
            return .blocked(reason: "Process is owned by another user (UID \(ownerUID)).")
        }
        if systemProcessNames.contains(processName) {
            return .requiresConfirmation(reason: "\(processName) is a system or critical desktop process.")
        }
        return .allowed
    }

    /// Safely sends `SIGTERM` after enforcing UID and system-process guards.
    public func terminate(
        pid: Int32,
        processName: String,
        allowConfirmedSystem: Bool = false
    ) throws {
        let owner = Self.ownerUID(for: pid)
        let decision = Self.evaluateTermination(pid: pid, processName: processName, ownerUID: owner)
        switch decision {
        case let .blocked(reason):
            throw TerminationError.blocked(reason)
        case let .requiresConfirmation(reason):
            guard allowConfirmedSystem else {
                throw TerminationError.confirmationRequired(reason)
            }
        case .allowed:
            break
        }

        if kill(pid, SIGTERM) != 0 {
            throw TerminationError.signalFailed(errno)
        }
    }

    private struct RawSocket: Hashable {
        let port: UInt16
        let transport: PortEntry.Transport
    }

    private static func listeningSockets(for pid: pid_t) -> [RawSocket] {
        let bufferSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufferSize > 0 else { return [] }

        let fdCount = Int(bufferSize) / MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: max(fdCount, 1))
        let actualBytes = fds.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard actualBytes > 0 else { return [] }

        let count = Int(actualBytes) / MemoryLayout<proc_fdinfo>.stride
        var results: [RawSocket] = []

        for index in 0..<count {
            let fd = fds[index]
            guard fd.proc_fdtype == PROX_FDTYPE_SOCKET else { continue }

            var socketInfo = socket_fdinfo()
            let size = proc_pidfdinfo(
                pid,
                fd.proc_fd,
                PROC_PIDFDSOCKETINFO,
                &socketInfo,
                Int32(MemoryLayout<socket_fdinfo>.stride)
            )
            guard size == MemoryLayout<socket_fdinfo>.stride else { continue }

            let family = socketInfo.psi.soi_family
            guard family == AF_INET || family == AF_INET6 else { continue }

            switch socketInfo.psi.soi_kind {
            case Int32(SOCKINFO_TCP):
                let tcp = socketInfo.psi.soi_proto.pri_tcp
                guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
                let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
                if port > 0 {
                    results.append(RawSocket(port: port, transport: .tcp))
                }
            case Int32(SOCKINFO_IN):
                guard socketInfo.psi.soi_protocol == IPPROTO_UDP else { continue }
                let udp = socketInfo.psi.soi_proto.pri_in
                let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: udp.insi_lport))
                if port > 0 {
                    results.append(RawSocket(port: port, transport: .udp))
                }
            default:
                continue
            }
        }

        return results
    }

    private static func processName(for pid: pid_t) -> String {
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        if length > 0 {
            let truncated = pathBuffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
            let fullPath = String(decoding: truncated, as: UTF8.self)
            return URL(fileURLWithPath: fullPath).lastPathComponent
        }
        var bsdInfo = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, Int32(MemoryLayout<proc_bsdinfo>.stride))
        if size == MemoryLayout<proc_bsdinfo>.stride {
            return withUnsafeBytes(of: bsdInfo.pbi_name) { raw in
                let ptr = raw.bindMemory(to: CChar.self).baseAddress
                return ptr.map { String(cString: $0) } ?? "pid-\(pid)"
            }
        }
        return "pid-\(pid)"
    }

    private static func workingDirectory(for pid: pid_t) -> String? {
        var vnodeInfo = proc_vnodepathinfo()
        let size = proc_pidinfo(
            pid,
            PROC_PIDVNODEPATHINFO,
            0,
            &vnodeInfo,
            Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        )
        guard size == MemoryLayout<proc_vnodepathinfo>.stride else {
            return nil
        }
        return withUnsafeBytes(of: vnodeInfo.pvi_cdir.vip_path) { raw in
            guard let ptr = raw.bindMemory(to: CChar.self).baseAddress else { return nil }
            let path = String(cString: ptr)
            return path.isEmpty ? nil : path
        }
    }

    private static func ownerUID(for pid: pid_t) -> uid_t? {
        var bsdInfo = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, Int32(MemoryLayout<proc_bsdinfo>.stride))
        guard size == MemoryLayout<proc_bsdinfo>.stride else {
            return nil
        }
        return bsdInfo.pbi_uid
    }
}
#endif
