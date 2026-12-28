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

            let project: String?
            if let cached = projectCache[pid] {
                project = cached
            } else {
                let resolved = Self.workingDirectory(for: pid).flatMap {
                    Self.resolveProjectName(fromDirectory: $0)
                }
                projectCache[pid] = resolved
                project = resolved
            }

            for socket in sockets {
                let entry = PortEntry(
                    port: socket.port,
                    transport: socket.transport,
                    pid: pid,
                    processName: processName,
                    project: project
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
