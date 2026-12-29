import ArgusCore
import ArgusShared
import Darwin
import Foundation
import Testing

// Milestone 10 Track 1 — `containers` module: Engine API parsing, multiplexed
// log demultiplexing, the WorkstationModule contract through a stubbed
// client (no Docker needed), and the POSIX unix-socket HTTP client against
// a real in-process socket server.

@Suite
struct ContainersModuleTests {

    // -- helpers ------------------------------------------------------------

    /// Routes by request path; records every request for exact assertions.
    /// Unknown paths behave like a closed socket.
    private actor StubContainersClient: ContainerEngineClient {
        private var responses: [String: (Data, Int)]
        private(set) var requests: [(method: String, path: String, socketPath: String)] = []

        init(responses: [String: (Data, Int)] = [:]) {
            self.responses = responses
        }

        func request(method: String, path: String, socketPath: String) async throws -> (Data, Int) {
            requests.append((method, path, socketPath))
            guard let response = responses[path] else {
                throw URLError(.cannotConnectToHost)
            }
            return response
        }

        /// Lets a test extend routing mid-flight (e.g. a second tail depth).
        func addResponse(path: String, response: (Data, Int)) {
            responses[path] = response
        }
    }

    private func json(_ string: String) -> Data {
        Data(string.utf8)
    }

    /// A path in the temp directory; the module only checks file existence,
    /// so the stub tests just need an empty file at this path.
    private func tempSocketPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("argus-containers-\(UUID().uuidString).sock")
            .path
    }

    /// Short root for REAL unix sockets: the default temp dir
    /// (`/var/folders/...`) can exceed `sun_path`'s 104-byte capacity, and
    /// AF_UNIX paths must fit it exactly.
    private func shortSocketPath() -> String {
        "/tmp/argus-containers-\(UUID().uuidString).sock"
    }

    @discardableResult
    private func touchFile(at path: String) -> Bool {
        FileManager.default.createFile(atPath: path, contents: Data())
    }

    /// One Docker multiplexed frame: [streamType, 0, 0, 0, sizeBE32] + payload.
    private func framed(_ streamType: UInt8, _ text: String) -> Data {
        var frame = Data([streamType, 0, 0, 0])
        let payload = Data(text.utf8)
        let size = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: size) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    // -- Engine API /containers/json parsing ---------------------------------

    @Test func parseContainersJSONMapsEngineFields() throws {
        let payload = #"""
        [
          {"Id":"8f0b4b3c9d0e1a2b3c4d5e6f7a8b9c0d1e2f3a4b","Names":["/nginx-dev"],"Image":"nginx:1.27","State":"running","Status":"Up 2 hours","Ports":[{"IP":"0.0.0.0","PrivatePort":80,"PublicPort":8080,"Type":"tcp"},{"PrivatePort":443,"Type":"tcp"}],"Created":1735689600},
          {"Id":"a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0","Names":["/worker-1"],"Image":"redis:7","State":"exited","Status":"Exited (0) 3 hours ago","Ports":[],"Created":1735678800}
        ]
        """#
        let containers = try ContainersModule.parseContainersJSON(json(payload), runtime: .docker)

        #expect(containers.count == 2)

        let nginx = containers[0]
        #expect(nginx.id == "8f0b4b3c9d0e")
        #expect(nginx.fullID == "8f0b4b3c9d0e1a2b3c4d5e6f7a8b9c0d1e2f3a4b")
        #expect(nginx.name == "nginx-dev") // leading "/" stripped
        #expect(nginx.image == "nginx:1.27")
        #expect(nginx.runtime == .docker)
        #expect(nginx.state == .running)
        #expect(nginx.statusText == "Up 2 hours")
        #expect(nginx.createdAt == Date(timeIntervalSince1970: 1_735_689_600))
        #expect(nginx.ports == [
            ContainerPortMapping(hostPort: 8080, containerPort: 80, transport: "tcp"),
            ContainerPortMapping(hostPort: nil, containerPort: 443, transport: "tcp"),
        ])
        #expect(nginx.cpuPercent == nil)
        #expect(nginx.memoryBytes == nil)

        let worker = containers[1]
        #expect(worker.state == .exited)
        #expect(worker.name == "worker-1")
        #expect(worker.ports.isEmpty)
    }

    @Test func parseContainersJSONToleratesOddWireShapes() throws {
        let payload = #"""
        [
          {"Id":"feed0000000000000000000000000000000000000","State":"removing","Ports":[{"Type":"udp"}],"Created":1735689600.5}
        ]
        """#
        let containers = try ContainersModule.parseContainersJSON(json(payload), runtime: .orbStack)
        #expect(containers.count == 1)
        let odd = containers[0]
        #expect(odd.id == "feed00000000")
        #expect(odd.name == "feed0000000000000000000000000000000000000") // no Names -> full ID
        #expect(odd.state == .unknown) // "removing" is not a ContainerState
        #expect(odd.image == "")
        #expect(odd.ports.isEmpty) // Ports entry without PrivatePort is skipped
        #expect(odd.createdAt == Date(timeIntervalSince1970: 1_735_689_600.5))
    }

    @Test func parseContainersJSONThrowsOnMalformedPayload() {
        #expect(throws: DecodingError.self) {
            try ContainersModule.parseContainersJSON(Data("not json".utf8), runtime: .docker)
        }
    }

    // -- Multiplexed log headers ---------------------------------------------

    @Test func stripDockerLogHeadersDemultiplexesFrames() {
        let data = framed(1, "line one\n") + framed(2, "line two\n") + framed(1, "")
        #expect(ContainersModule.stripDockerLogHeaders(data) == "line one\nline two\n")
    }

    @Test func stripDockerLogHeadersFallsBackForTTYLogs() {
        let plain = Data("plain tty log\nno frames here\n".utf8)
        #expect(ContainersModule.stripDockerLogHeaders(plain) == "plain tty log\nno frames here\n")
    }

    @Test func stripDockerLogHeadersFallsBackWhenFramingIsInvalid() {
        // Frame claims 5 payload bytes but only 3 remain.
        let truncated = Data([1, 0, 0, 0, 0, 0, 0, 5]) + Data("abc".utf8)
        #expect(ContainersModule.stripDockerLogHeaders(truncated) == String(decoding: truncated, as: UTF8.self))

        // Header pad bytes must be zero — anything else is not a frame.
        let padded = Data([1, 9, 0, 0, 0, 0, 0, 2]) + Data("hi".utf8)
        #expect(ContainersModule.stripDockerLogHeaders(padded) == String(decoding: padded, as: UTF8.self))

        // Sub-8-byte buffers cannot hold a frame.
        let tiny = Data([1, 0, 0])
        #expect(ContainersModule.stripDockerLogHeaders(tiny) == String(decoding: tiny, as: UTF8.self))
    }

    @Test func stripDockerLogHeadersHandlesEmptyInput() {
        #expect(ContainersModule.stripDockerLogHeaders(Data()) == "")
    }

    // -- Module contract ------------------------------------------------------

    @Test func moduleContractMetadata() {
        let module = ContainersModule()
        let id = module.id
        let displayName = module.displayName
        let sampleInterval = module.sampleInterval
        let actions = module.actions
        let actionIDs = actions.map(\.id)
        let actionRisks = actions.map(\.risk)
        let allTargeted = actions.allSatisfy(\.targetRequired)

        #expect(id == "containers")
        #expect(displayName == "Containers")
        #expect(sampleInterval == .seconds(5))
        #expect(actionIDs == ["start", "stop", "restart", "tail-logs"])
        #expect(actionRisks == [.localWrite, .destructive, .localWrite, .read])
        #expect(allTargeted)
    }

    @Test func defaultSocketCandidatesCoverAllRuntimesInOrder() {
        let candidates = ContainersModule.defaultSocketCandidates()
        let runtimes = candidates.map(\.0)
        let paths = candidates.map(\.1)
        #expect(runtimes == [.orbStack, .docker, .docker, .podman])
        #expect(paths[0].hasSuffix(".orbstack/run/docker.sock"))
        #expect(paths[1] == "/var/run/docker.sock")
        #expect(paths[2].hasSuffix(".docker/run/docker.sock"))
        #expect(paths[3].hasSuffix(".local/share/containers/podman/machine/podman.sock"))
    }

    @Test func availabilityRequiresARespondingSocket() async {
        let socketPath = tempSocketPath()
        touchFile(at: socketPath)
        defer { try? FileManager.default.removeItem(atPath: socketPath) }

        let up = ContainersModule(
            socketCandidates: [(.docker, socketPath)],
            client: StubContainersClient(responses: ["/_ping": (Data(), 200)])
        )
        #expect(await up.availability() == .available)

        // Socket exists but nothing answers: not installed.
        let silent = ContainersModule(
            socketCandidates: [(.docker, socketPath)],
            client: StubContainersClient()
        )
        #expect(await silent.availability() == .notInstalled)

        // Missing socket file: skipped without any request.
        let absent = ContainersModule(
            socketCandidates: [(.docker, tempSocketPath())],
            client: StubContainersClient()
        )
        #expect(await absent.availability() == .notInstalled)
    }

    // -- Sampling -------------------------------------------------------------

    @Test func sampleProducesExpectedKeysAndCounts() async throws {
        let socketPath = tempSocketPath()
        touchFile(at: socketPath)
        defer { try? FileManager.default.removeItem(atPath: socketPath) }

        let listing = #"""
        [
          {"Id":"1111111111111111111111111111111111111111","Names":["/api"],"Image":"api:dev","State":"running","Status":"Up 4 minutes","Created":1735689600},
          {"Id":"2222222222222222222222222222222222222222","Names":["/cache"],"Image":"redis:7","State":"paused","Status":"Up 1 hour (Paused)","Created":1735688600},
          {"Id":"3333333333333333333333333333333333333333","Names":["/migrator"],"Image":"migrate:latest","State":"exited","Status":"Exited (0) yesterday","Created":1735599000}
        ]
        """#
        let stub = StubContainersClient(responses: [
            "/_ping": (Data(), 200),
            "/containers/json?all=1": (json(listing), 200),
        ])
        let module = ContainersModule(socketCandidates: [(.docker, socketPath)], client: stub)

        let detailed = await module.sampleDetailed()
        #expect(detailed.runtime == .docker)
        #expect(detailed.socketPath == socketPath)
        #expect(detailed.containers.count == 3)
        // Paused containers still have a process: running counts them.
        #expect(detailed.runningCount == 2)
        #expect(detailed.stoppedCount == 1)

        let snapshot = try await module.sample()
        #expect(snapshot.moduleID == "containers")
        #expect(snapshot.status == "ok")
        #expect(snapshot.summary == "Docker · 2 running · 1 stopped")
        #expect(snapshot.metrics["runningCount"] == .number(2))
        #expect(snapshot.metrics["stoppedCount"] == .number(1))
        #expect(snapshot.metrics["totalCount"] == .number(3))
        #expect(snapshot.metrics["runtime"] == .text("Docker"))
    }

    @Test func sampleReportsDownWhenNoRuntimeIsReachable() async throws {
        let module = ContainersModule(
            socketCandidates: [(.docker, tempSocketPath())],
            client: StubContainersClient()
        )
        let snapshot = try await module.sample()
        let metricKeys = Set(snapshot.metrics.keys)
        #expect(snapshot.status == "down")
        #expect(snapshot.summary == "No container runtime reachable")
        #expect(metricKeys == ["runningCount", "stoppedCount", "totalCount"])
        #expect(snapshot.metrics["runtime"] == nil)
        #expect(snapshot.metrics["runningCount"] == .number(0))
    }

    // -- Lifecycle actions and logs -------------------------------------------

    @Test func lifecycleActionsValidateStatusesAndNameTargets() async throws {
        let socketPath = tempSocketPath()
        touchFile(at: socketPath)
        defer { try? FileManager.default.removeItem(atPath: socketPath) }

        let stub = StubContainersClient(responses: [
            "/_ping": (Data(), 200),
            "/containers/abc123def456/start": (Data(), 204),
            "/containers/abc123def456/stop": (Data(), 304), // already stopped is success
            "/containers/abc123def456/restart": (Data(), 204),
            "/containers/deadbeef0000/start": (json(#"{"message":"no such container"}"#), 404),
        ])
        let module = ContainersModule(socketCandidates: [(.docker, socketPath)], client: stub)

        try await module.startContainer(id: "abc123def456")
        try await module.stopContainer(id: "abc123def456")
        try await module.restartContainer(id: "abc123def456")

        let requests = await stub.requests
        let posts = requests.filter { $0.method == "POST" }
        #expect(posts.map(\.path) == [
            "/containers/abc123def456/start",
            "/containers/abc123def456/stop",
            "/containers/abc123def456/restart",
        ])
        #expect(posts.allSatisfy { $0.socketPath == socketPath })

        do {
            try await module.startContainer(id: "deadbeef0000")
            Issue.record("starting a missing container must throw")
        } catch let error as ContainersError {
            guard case .httpStatus(404) = error else {
                Issue.record("expected httpStatus(404), got \(error)")
                return
            }
        }

        // Nothing installed at all: runtimeUnavailable, no request made.
        let offline = ContainersModule(
            socketCandidates: [(.docker, tempSocketPath())],
            client: StubContainersClient()
        )
        do {
            try await offline.stopContainer(id: "abc123def456")
            Issue.record("stopping with no runtime must throw")
        } catch let error as ContainersError {
            guard case .runtimeUnavailable = error else {
                Issue.record("expected runtimeUnavailable, got \(error)")
                return
            }
        }
    }

    @Test func tailLogsRequestsTheRightPathAndStripsFrames() async throws {
        let socketPath = tempSocketPath()
        touchFile(at: socketPath)
        defer { try? FileManager.default.removeItem(atPath: socketPath) }

        let logPath = "/containers/abc123def456/logs?stdout=1&stderr=1&tail=100"
        let stub = StubContainersClient(responses: [
            "/_ping": (Data(), 200),
            logPath: (framed(1, "hello\n") + framed(2, "world\n"), 200),
        ])
        let module = ContainersModule(socketCandidates: [(.docker, socketPath)], client: stub)

        let logs = try await module.tailLogs(id: "abc123def456")
        #expect(logs == "hello\nworld\n")

        let shortPath = "/containers/abc123def456/logs?stdout=1&stderr=1&tail=50"
        await stub.addResponse(path: shortPath, response: (framed(1, "fifty\n"), 200))
        let shortLogs = try await module.tailLogs(id: "abc123def456", lines: 50)
        #expect(shortLogs == "fifty\n")

        let requests = await stub.requests
        let logRequests = requests.filter { $0.path.contains("/logs") }
        #expect(logRequests.map(\.path) == [logPath, shortPath])
        #expect(logRequests.allSatisfy { $0.method == "GET" })
    }

    // -- Real unix-socket HTTP client ----------------------------------------

    /// Binds and listens on a real AF_UNIX socket at `path`. Mirrors the
    /// module's path-length guard: a path that cannot fit `sun_path` is a
    /// setup error, never a buffer overflow.
    private static func bindListeningSocket(at path: String) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw ContainersError.transport("test socket() failed")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        guard bytes.count + 3 <= MemoryLayout<sockaddr_un>.size else {
            close(descriptor)
            throw ContainersError.transport("test socket path too long: \(path)")
        }
        withUnsafeMutableBytes(of: &address) { buffer in
            let typed = buffer.bindMemory(to: UInt8.self)
            for (index, byte) in bytes.enumerated() {
                typed[2 + index] = byte
            }
            typed[2 + bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPointer in
                bind(descriptor, sockPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(descriptor, 1) == 0 else {
            close(descriptor)
            throw ContainersError.transport("test bind/listen failed")
        }
        return descriptor
    }

    /// Accepts one connection, reads the request head, writes `response`,
    /// returns the raw request text.
    private static func acceptAndServeOnce(serverFD: Int32, response: Data) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let connection = accept(serverFD, nil, nil)
                guard connection >= 0 else {
                    continuation.resume(throwing: ContainersError.transport("test accept() failed"))
                    return
                }
                var request = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let readCount = buffer.withUnsafeMutableBytes { raw in
                        read(connection, raw.baseAddress, raw.count)
                    }
                    if readCount <= 0 { break }
                    request.append(contentsOf: buffer[0..<readCount])
                    if request.firstRange(of: Data("\r\n\r\n".utf8)) != nil { break }
                }
                do {
                    try Self.writeAllFD(connection, response)
                    close(connection)
                    continuation.resume(returning: String(decoding: request, as: UTF8.self))
                } catch {
                    close(connection)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func writeAllFD(_ descriptor: Int32, _ data: Data) throws {
        var sent = 0
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            while sent < data.count {
                let written = write(descriptor, base + sent, data.count - sent)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ContainersError.transport("test write failed")
                }
                sent += written
            }
        }
    }

    @Test func unixSocketClientRoundTripsContentLengthOverARealSocket() async throws {
        let socketPath = shortSocketPath()
        let serverFD = try Self.bindListeningSocket(at: socketPath)
        defer { close(serverFD); unlink(socketPath) }

        let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        async let requestText = Self.acceptAndServeOnce(serverFD: serverFD, response: Data(response.utf8))

        let (body, status) = try await UnixSocketHTTPClient().request(
            method: "GET",
            path: "/_ping",
            socketPath: socketPath
        )
        let request = try await requestText

        #expect(status == 200)
        #expect(String(decoding: body, as: UTF8.self) == "OK")
        #expect(request.hasPrefix("GET /_ping HTTP/1.1\r\n"))
        #expect(request.contains("Host: docker\r\n"))
        #expect(request.contains("Connection: close\r\n"))
    }

    @Test func unixSocketClientDecodesChunkedResponses() async throws {
        let socketPath = shortSocketPath()
        let serverFD = try Self.bindListeningSocket(at: socketPath)
        defer { close(serverFD); unlink(socketPath) }

        let response = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n"
        async let requestText = Self.acceptAndServeOnce(serverFD: serverFD, response: Data(response.utf8))

        let (body, status) = try await UnixSocketHTTPClient().request(
            method: "POST",
            path: "/containers/abc/start",
            socketPath: socketPath
        )
        let request = try await requestText

        #expect(status == 200)
        #expect(String(decoding: body, as: UTF8.self) == "Wikipedia")
        #expect(request.hasPrefix("POST /containers/abc/start HTTP/1.1\r\n"))
    }

    @Test func unixSocketClientFailsOnMissingSocket() async {
        let missingPath = tempSocketPath()
        do {
            _ = try await UnixSocketHTTPClient().request(
                method: "GET",
                path: "/_ping",
                socketPath: missingPath
            )
            Issue.record("connecting to a missing socket must throw")
        } catch let error as ContainersError {
            guard case .transport = error else {
                Issue.record("expected ContainersError.transport, got \(error)")
                return
            }
        } catch {
            Issue.record("expected ContainersError.transport, got \(error)")
        }
    }
}
