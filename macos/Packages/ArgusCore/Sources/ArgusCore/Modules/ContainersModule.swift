#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

import ArgusShared
import Foundation

// Milestone 10 — the `containers` workstation module (ADR-0007,
// `ARCHITECTURE.md` §10). Talks to Docker / OrbStack / Podman over their
// Engine API unix sockets — no SDKs, no CLIs, no web UI scraping. Everything
// that touches a socket goes through the `ContainerEngineClient` seam, so
// tests run against pinned fixtures and a real in-process unix socket
// instead of whatever happens to be installed on the host.

/// Errors the module surfaces to the Containers & VMs section and its actions.
public enum ContainersError: Error, Sendable, Equatable {
    /// No candidate socket answered — nothing is installed or running.
    case runtimeUnavailable
    /// The Engine API answered with an unexpected status.
    case httpStatus(Int)
    /// The response could not be parsed as HTTP.
    case malformedResponse
    /// POSIX-level failure (socket/connect/read/write), message included.
    case transport(String)
}

/// Transport seam for Engine API calls: one request over a unix socket,
/// status returned separately so callers decide what "reachable" means.
public protocol ContainerEngineClient: Sendable {
    func request(method: String, path: String, socketPath: String) async throws -> (Data, Int)
}

/// HTTP/1.1 over a POSIX `AF_UNIX` `SOCK_STREAM` socket — Darwin/Glibc, zero
/// external dependencies. Understands `Content-Length` and
/// `Transfer-Encoding: chunked` responses, and parks its blocking I/O on the
/// global concurrent queue with short read/write timeouts so a hung engine
/// never stalls the sample cadence or a Swift-concurrency cooperative thread.
public struct UnixSocketHTTPClient: ContainerEngineClient {
    /// Seconds per blocking read/write — deliberately short.
    public let timeoutSeconds: Int

    public init(timeoutSeconds: Int = 2) {
        self.timeoutSeconds = timeoutSeconds
    }

    public func request(method: String, path: String, socketPath: String) async throws -> (Data, Int) {
        let timeoutSeconds = self.timeoutSeconds
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let response = try Self.perform(
                        method: method,
                        path: path,
                        socketPath: socketPath,
                        timeoutSeconds: timeoutSeconds
                    )
                    continuation.resume(returning: response)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Blocking POSIX exchange (runs off the cooperative pool)

    static func perform(
        method: String,
        path: String,
        socketPath: String,
        timeoutSeconds: Int
    ) throws -> (Data, Int) {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw ContainersError.transport("socket: \(Self.errnoMessage)")
        }
        defer { close(descriptor) }

        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        let optionSize = socklen_t(MemoryLayout<timeval>.size)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, optionSize)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, optionSize)

        let address = try Self.makeSocketAddress(path: socketPath)
        let connected = withUnsafePointer(to: address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPointer in
                connect(descriptor, sockPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            throw ContainersError.transport("connect: \(Self.errnoMessage)")
        }

        // Every Engine API call in this module is body-less (GET queries,
        // POST lifecycle calls); `Connection: close` bounds each read at EOF.
        let head = "\(method) \(path) HTTP/1.1\r\n"
            + "Host: docker\r\n"
            + "Accept: */*\r\n"
            + "Connection: close\r\n"
            + "Content-Length: 0\r\n"
            + "\r\n"
        try Self.writeAll(descriptor, Data(head.utf8))
        return try Self.parse(response: Self.readToEnd(descriptor))
    }

    /// `sockaddr_un` for `path`. Family sits at offset 0 (Darwin adds
    /// `sun_len` before it) and `sun_path` starts at offset 2 on every
    /// platform this file compiles for.
    static func makeSocketAddress(path socketPath: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        let bytes = Array(socketPath.utf8)
        // +2 header bytes, +1 NUL terminator must fit inside the struct.
        guard bytes.count + 3 <= MemoryLayout<sockaddr_un>.size else {
            throw ContainersError.transport("unix socket path too long: \(socketPath)")
        }
        withUnsafeMutableBytes(of: &address) { buffer in
            let typed = buffer.bindMemory(to: UInt8.self)
            for (index, byte) in bytes.enumerated() {
                typed[2 + index] = byte
            }
            typed[2 + bytes.count] = 0
        }
        return address
    }

    static func writeAll(_ descriptor: Int32, _ data: Data) throws {
        var sent = 0
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            while sent < data.count {
                let written = write(descriptor, base + sent, data.count - sent)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ContainersError.transport("write: \(Self.errnoMessage)")
                }
                if written == 0 {
                    throw ContainersError.transport("write: socket closed early")
                }
                sent += written
            }
        }
    }

    static func readToEnd(_ descriptor: Int32) throws -> Data {
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let readCount = buffer.withUnsafeMutableBytes { raw in
                read(descriptor, raw.baseAddress, raw.count)
            }
            if readCount < 0 {
                if errno == EINTR { continue }
                throw ContainersError.transport("read: \(Self.errnoMessage)")
            }
            if readCount == 0 {
                return response
            }
            response.append(contentsOf: buffer[0..<readCount])
        }
    }

    /// Splits a raw HTTP/1.1 response into (body, status). Handles
    /// `Content-Length` bodies, `Transfer-Encoding: chunked` bodies, and —
    /// as a last resort — everything up to the `Connection: close` EOF.
    static func parse(response data: Data) throws -> (Data, Int) {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.firstRange(of: separator) else {
            throw ContainersError.malformedResponse
        }
        let headerText = String(decoding: data[..<headerRange.lowerBound], as: UTF8.self)
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let statusLine = lines.first else {
            throw ContainersError.malformedResponse
        }
        let statusParts = statusLine.split(separator: " ")
        guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/"), let status = Int(statusParts[1]) else {
            throw ContainersError.malformedResponse
        }

        var contentLength: Int?
        var chunked = false
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                contentLength = Int(lower.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
            } else if lower.hasPrefix("transfer-encoding:"), lower.contains("chunked") {
                chunked = true
            }
        }

        let rawBody = data[headerRange.upperBound...]
        let body: Data
        if chunked {
            body = try Self.decodeChunked(rawBody)
        } else if let contentLength {
            guard rawBody.count >= contentLength else {
                throw ContainersError.malformedResponse
            }
            body = rawBody.prefix(contentLength)
        } else {
            body = rawBody
        }
        return (Data(body), status)
    }

    static func decodeChunked(_ data: Data) throws -> Data {
        var decoded = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while true {
            guard let lineEnd = data[index...].firstRange(of: crlf) else {
                throw ContainersError.malformedResponse
            }
            // Chunk extensions (";name=value") are legal after the size —
            // keep the hex token before the first ";".
            let sizeToken = String(decoding: data[index..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(sizeToken, radix: 16), size >= 0 else {
                throw ContainersError.malformedResponse
            }
            index = lineEnd.upperBound
            if size == 0 {
                return decoded // trailers after the last chunk are ignored
            }
            guard data.distance(from: index, to: data.endIndex) >= size else {
                throw ContainersError.malformedResponse
            }
            let chunkEnd = data.index(index, offsetBy: size)
            decoded.append(data[index..<chunkEnd])
            index = chunkEnd
            guard data.distance(from: index, to: data.endIndex) >= 2 else {
                throw ContainersError.malformedResponse
            }
            index = data.index(index, offsetBy: 2) // chunk + CRLF terminator
        }
    }

    static var errnoMessage: String {
        String(cString: strerror(errno))
    }
}

/// The `containers` workstation module. A struct: sampling rediscovers the
/// active socket every cycle, so there is no mutable state to isolate.
public struct ContainersModule: WorkstationModule {
    public let id = "containers"
    public let displayName = "Containers"
    public let sampleInterval: Duration = .seconds(5)
    public let actions: [ModuleActionDescriptor] = [
        ModuleActionDescriptor(id: "start", title: "Start", risk: .localWrite, targetRequired: true),
        ModuleActionDescriptor(id: "stop", title: "Stop", risk: .destructive, targetRequired: true),
        ModuleActionDescriptor(id: "restart", title: "Restart", risk: .localWrite, targetRequired: true),
        ModuleActionDescriptor(id: "tail-logs", title: "Logs", risk: .read, targetRequired: true),
    ]

    /// Sockets in discovery order, most desktop-friendly first.
    public let socketCandidates: [(ContainerRuntimeKind, String)]
    public let client: any ContainerEngineClient

    public init(
        socketCandidates: [(ContainerRuntimeKind, String)] = ContainersModule.defaultSocketCandidates(),
        client: any ContainerEngineClient = UnixSocketHTTPClient()
    ) {
        self.socketCandidates = socketCandidates
        self.client = client
    }

    /// Default candidate sockets (macOS host order): OrbStack's rootless
    /// socket first, then system Docker, then rootless Docker, then Podman.
    public static func defaultSocketCandidates() -> [(ContainerRuntimeKind, String)] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            (.orbStack, "\(home)/.orbstack/run/docker.sock"),
            (.docker, "/var/run/docker.sock"),
            (.docker, "\(home)/.docker/run/docker.sock"),
            (.podman, "\(home)/.local/share/containers/podman/machine/podman.sock"),
        ]
    }

    // MARK: - WorkstationModule contract

    /// `.available` when any candidate socket exists and answers `/_ping`,
    /// else `.notInstalled`.
    public func availability() async -> ModuleAvailability {
        await firstResponsiveRuntime() == nil ? .notInstalled : .available
    }

    /// One `ModuleSnapshot` for the collector bus / sync frames:
    /// `runningCount`, `stoppedCount`, `totalCount` and `runtime`
    /// (absent when no runtime answered).
    public func sample() async throws -> ModuleSnapshot {
        let detailed = await sampleDetailed()
        var metrics: [String: ModuleMetricValue] = [
            "runningCount": .number(Double(detailed.runningCount)),
            "stoppedCount": .number(Double(detailed.stoppedCount)),
            "totalCount": .number(Double(detailed.containers.count)),
        ]
        guard let runtime = detailed.runtime else {
            return ModuleSnapshot(
                moduleID: id,
                timestamp: detailed.timestamp,
                status: "down",
                summary: "No container runtime reachable",
                metrics: metrics
            )
        }
        metrics["runtime"] = .text(runtime.rawValue)
        let summary = detailed.containers.isEmpty
            ? "\(runtime.rawValue) · no containers"
            : "\(runtime.rawValue) · \(detailed.runningCount) running · \(detailed.stoppedCount) stopped"
        return ModuleSnapshot(
            moduleID: id,
            timestamp: detailed.timestamp,
            status: "ok",
            summary: summary,
            metrics: metrics
        )
    }

    // MARK: - Sampling

    /// One reading of the first runtime that answers in candidate order.
    /// A runtime that pings but fails to list still reports its identity
    /// with an empty container list — a sample never crashes the bus.
    public func sampleDetailed() async -> ContainersSnapshot {
        guard let (runtime, socketPath) = await firstResponsiveRuntime() else {
            return ContainersSnapshot(
                timestamp: .now,
                runtime: nil,
                socketPath: nil,
                containers: [],
                runningCount: 0,
                stoppedCount: 0
            )
        }
        let containers: [ContainerSummary]
        do {
            let (data, status) = try await client.request(
                method: "GET",
                path: "/containers/json?all=1",
                socketPath: socketPath
            )
            guard (200...299).contains(status) else {
                throw ContainersError.httpStatus(status)
            }
            containers = try Self.parseContainersJSON(data, runtime: runtime)
        } catch {
            return ContainersSnapshot(
                timestamp: .now,
                runtime: runtime,
                socketPath: socketPath,
                containers: [],
                runningCount: 0,
                stoppedCount: 0
            )
        }
        let running = containers.filter { state in
            state.state == .running || state.state == .paused || state.state == .restarting
        }.count
        return ContainersSnapshot(
            timestamp: .now,
            runtime: runtime,
            socketPath: socketPath,
            containers: containers,
            runningCount: running,
            stoppedCount: containers.count - running
        )
    }

    /// First candidate whose socket file exists and answers `/_ping` 2xx.
    private func firstResponsiveRuntime() async -> (runtime: ContainerRuntimeKind, socketPath: String)? {
        for (runtime, socketPath) in socketCandidates {
            guard FileManager.default.fileExists(atPath: socketPath) else { continue }
            if let (_, status) = try? await client.request(method: "GET", path: "/_ping", socketPath: socketPath),
               (200...299).contains(status) {
                return (runtime, socketPath)
            }
        }
        return nil
    }

    // MARK: - Static parsers

    /// Engine API `/containers/json?all=1` -> summaries: strips the leading
    /// `/` from `Names[0]`, slices the 12-char short ID, maps `State`
    /// (unknown wire states land on `.unknown`), keeps `Status` verbatim,
    /// maps `Ports` (unpublished ports keep `hostPort == nil`), and turns
    /// the `Created` epoch seconds into a `Date`.
    public static func parseContainersJSON(_ data: Data, runtime: ContainerRuntimeKind) throws -> [ContainerSummary] {
        let entries = try JSONDecoder().decode([EngineContainerEntry].self, from: data)
        return entries.map { entry in
            let fullID = entry.id
            let rawName = entry.names?.first ?? fullID
            return ContainerSummary(
                id: String(fullID.prefix(12)),
                fullID: fullID,
                name: rawName.hasPrefix("/") ? String(rawName.dropFirst()) : rawName,
                image: entry.image ?? "",
                runtime: runtime,
                state: ContainerState(rawValue: entry.state ?? "") ?? .unknown,
                statusText: entry.status ?? "",
                ports: (entry.ports ?? []).compactMap { port in
                    guard let containerPort = port.privatePort else { return nil }
                    return ContainerPortMapping(
                        hostPort: port.publicPort,
                        containerPort: containerPort,
                        transport: port.type ?? "tcp"
                    )
                },
                createdAt: entry.created.map { Date(timeIntervalSince1970: $0) },
                cpuPercent: nil, // stats enrichment lands with its own pass
                memoryBytes: nil
            )
        }
    }

    /// Strips Docker's 8-byte multiplexed stream headers
    /// (`[streamType, 0, 0, 0, sizeBE32]`) when the buffer is validly
    /// framed, and returns the concatenated payload. TTY logs arrive raw,
    /// so anything that fails framing falls back to plain UTF-8.
    public static func stripDockerLogHeaders(_ data: Data) -> String {
        let bytes = [UInt8](data)
        var payload = ""
        var offset = 0
        while offset < bytes.count {
            guard bytes.count - offset >= 8 else {
                return String(decoding: bytes, as: UTF8.self)
            }
            let streamType = bytes[offset]
            let size = (Int(bytes[offset + 4]) << 24)
                | (Int(bytes[offset + 5]) << 16)
                | (Int(bytes[offset + 6]) << 8)
                | Int(bytes[offset + 7])
            guard (streamType == 0 || streamType == 1 || streamType == 2),
                  bytes[offset + 1] == 0, bytes[offset + 2] == 0, bytes[offset + 3] == 0,
                  offset + 8 + size <= bytes.count,
                  size <= 1_000_000
            else {
                return String(decoding: bytes, as: UTF8.self)
            }
            payload += String(decoding: bytes[(offset + 8)..<(offset + 8 + size)], as: UTF8.self)
            offset += 8 + size
        }
        return payload
    }

    // MARK: - Operations

    /// `Start`: POST `/containers/<id>/start`.
    public func startContainer(id: String) async throws {
        try await performAction("start", on: id)
    }

    /// `Stop`: POST `/containers/<id>/stop` (destructive — the remote-action
    /// policy allows it only on RW pairings, per ADR-0007).
    public func stopContainer(id: String) async throws {
        try await performAction("stop", on: id)
    }

    /// `Restart`: POST `/containers/<id>/restart`.
    public func restartContainer(id: String) async throws {
        try await performAction("restart", on: id)
    }

    /// GET `/containers/<id>/logs?stdout=1&stderr=1&tail=<lines>` with the
    /// multiplexed headers stripped — plain, readable log text.
    public func tailLogs(id: String, lines: Int = 100) async throws -> String {
        guard let (_, socketPath) = await firstResponsiveRuntime() else {
            throw ContainersError.runtimeUnavailable
        }
        let path = "/containers/\(Self.escapedPathComponent(id))/logs?stdout=1&stderr=1&tail=\(lines)"
        let (data, status) = try await client.request(method: "GET", path: path, socketPath: socketPath)
        guard (200...299).contains(status) else {
            throw ContainersError.httpStatus(status)
        }
        return Self.stripDockerLogHeaders(data)
    }

    /// POSTs one lifecycle call. 304 (already started/stopped) is success —
    /// the world is in the requested state either way.
    private func performAction(_ action: String, on id: String) async throws {
        guard let (_, socketPath) = await firstResponsiveRuntime() else {
            throw ContainersError.runtimeUnavailable
        }
        let path = "/containers/\(Self.escapedPathComponent(id))/\(action)"
        let (_, status) = try await client.request(method: "POST", path: path, socketPath: socketPath)
        guard (200...299).contains(status) || status == 304 else {
            throw ContainersError.httpStatus(status)
        }
    }

    /// Container ids and names are mostly safe already, but anything odd is
    /// percent-encoded rather than spliced raw into a request line.
    static func escapedPathComponent(_ component: String) -> String {
        component.addingPercentEncoding(
            withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
        ) ?? component
    }

    // MARK: - Engine API payload shapes

    private struct EngineContainerEntry: Decodable {
        let id: String
        let names: [String]?
        let image: String?
        let state: String?
        let status: String?
        let ports: [EnginePort]?
        let created: Double?

        struct EnginePort: Decodable {
            let privatePort: UInt16?
            let publicPort: UInt16?
            let type: String?

            enum CodingKeys: String, CodingKey {
                case privatePort = "PrivatePort"
                case publicPort = "PublicPort"
                case type = "Type"
            }
        }

        enum CodingKeys: String, CodingKey {
            case id = "Id"
            case names = "Names"
            case image = "Image"
            case state = "State"
            case status = "Status"
            case ports = "Ports"
            case created = "Created"
        }
    }
}
