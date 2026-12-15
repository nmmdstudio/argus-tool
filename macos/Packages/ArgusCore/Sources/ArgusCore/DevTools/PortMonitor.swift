import Foundation

/// One listening TCP/UDP socket mapped to its owning process and project.
public struct PortEntry: Sendable, Equatable, Codable {
    public enum Transport: String, Sendable, Codable {
        case tcp, udp
    }

    public var port: UInt16
    public var transport: Transport
    public var pid: Int32
    public var processName: String
    /// Project label resolved from the process working directory (ADR-004),
    /// e.g. "argus-tool" from the nearest `.git`.
    public var project: String?

    public init(
        port: UInt16,
        transport: Transport,
        pid: Int32,
        processName: String,
        project: String? = nil
    ) {
        self.port = port
        self.transport = transport
        self.pid = pid
        self.processName = processName
        self.project = project
    }
}

/// Scans listening sockets and resolves them to projects — no `lsof` subprocess (ADR-004).
public struct PortMonitor: Sendable {
    public init() {}

    /// Currently listening TCP/UDP ports.
    public func listeningPorts() -> [PortEntry] {
        // TODO(M3): Implement with libproc — never by polling lsof:
        //  1. Enumerate PIDs (`proc_listallpids`).
        //  2. Per PID: `proc_pidfdinfo` → socket descriptors (listen state, port, proto).
        //  3. Map PID → executable via `proc_pidpath`, CWD via `PROC_PIDVNODEPATHINFO`.
        //  4. Walk the CWD up to the nearest `.git` / `Package.swift` /
        //     `package.json` / `Cargo.toml` / `pyproject.toml` for the project label.
        // Target: local dev servers appear within 2s (ROADMAP M3 exit criteria).
        return []
    }

    // TODO(M3): Safe process termination — a separate, explicitly-invoked
    // operation, never part of scanning:
    //  - Hard-block any process not owned by the current UID (never escalate to kill(2)).
    //  - Treat system/critical/unfamiliar processes as requiring an explicit user
    //    confirmation dialog (ARCHITECTURE.md §7 "Scoped Process Termination").
    //  - SIGTERM first, optional SIGKILL only after a timeout.
    // Unit tests must cover the UID guard and system-process classification.
}
