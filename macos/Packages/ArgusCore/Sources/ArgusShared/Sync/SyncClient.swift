import Foundation
import Network

/// Current connection state of a `SyncClient`.
public enum SyncConnectionState: Sendable, Equatable {
    case disconnected
    case connecting(host: String)
    case connected(host: String)
    case failed(String)
}

/// High-level events emitted by `SyncClient` to viewers (macOS/iOS UI).
public enum SyncEvent: Sendable {
    case stateChanged(SyncConnectionState)
    case hello(hostName: String?, platform: String, permission: SyncPermission)
    case snapshot(SystemSnapshot)
    case ports([PortEntry])
    case stopResult(ok: Bool, pid: Int32, reason: String?)
    case error(code: String, message: String)
}

public enum SyncClientError: Error, Sendable {
    case notConnected
    case invalidEndpoint(String)
}

/// Client for the `sync-v1` TLS WebSocket protocol with certificate fingerprint pinning
/// and ordered candidate-host failover (e.g. LAN IP → Tailscale IP).
public actor SyncClient {
    private var activeConnection: NWConnection?
    private var activeConnectionID: UUID?
    private var streamTask: Task<Void, Never>?
    private let networkQueue = DispatchQueue(label: "argus.sync.client")

    public init() {}

    /// Connects to the first reachable candidate in `hosts` and streams `SyncEvent`s.
    public func connect(
        hosts: [String],
        port: UInt16 = SyncConstants.defaultPort,
        fingerprint: String,
        token: String,
        perHostTimeout: Duration = .seconds(3)
    ) -> AsyncStream<SyncEvent> {
        disconnect()
        let connectionID = UUID()
        activeConnectionID = connectionID

        return AsyncStream { continuation in
            let task = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                await self.runConnectionSequence(
                    connectionID: connectionID,
                    hosts: hosts,
                    port: port,
                    fingerprint: fingerprint,
                    token: token,
                    perHostTimeout: perHostTimeout,
                    continuation: continuation
                )
            }
            self.setStreamTask(task)
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                guard let self else { return }
                Task { await self.disconnectIfCurrent(connectionID) }
            }
        }
    }

    public func sendStopRequest(pid: Int32, port: UInt16) async throws {
        guard let connection = activeConnection else {
            throw SyncClientError.notConnected
        }
        try await sendFrame(.stopRequest(pid: pid, port: port), over: connection)
    }

    public func disconnect() {
        activeConnectionID = nil
        streamTask?.cancel()
        streamTask = nil
        activeConnection?.cancel()
        activeConnection = nil
    }

    private func disconnectIfCurrent(_ id: UUID) {
        guard activeConnectionID == id else { return }
        disconnect()
    }

    private func setStreamTask(_ task: Task<Void, Never>) {
        self.streamTask = task
    }

    private func runConnectionSequence(
        connectionID: UUID,
        hosts: [String],
        port: UInt16,
        fingerprint: String,
        token: String,
        perHostTimeout: Duration,
        continuation: AsyncStream<SyncEvent>.Continuation
    ) async {
        var lastError = "No hosts provided"
        var connectedHost: String?
        var establishedConnection: NWConnection?

        for candidate in hosts {
            if Task.isCancelled {
                continuation.yield(.stateChanged(.disconnected))
                continuation.finish()
                return
            }

            let host = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else { continue }
            continuation.yield(.stateChanged(.connecting(host: host)))

            do {
                let connection = try await openConnection(
                    host: host,
                    port: port,
                    fingerprint: fingerprint,
                    token: token,
                    timeout: perHostTimeout
                )
                connectedHost = host
                establishedConnection = connection
                break
            } catch {
                lastError = "\(host): \(error.localizedDescription)"
            }
        }

        guard let connection = establishedConnection, let host = connectedHost else {
            continuation.yield(.stateChanged(.failed(lastError)))
            continuation.finish()
            return
        }

        activeConnection = connection
        continuation.yield(.stateChanged(.connected(host: host)))

        #if os(iOS)
        let platformName = "ios"
        #else
        let platformName = "macos"
        #endif

        let clientHello = SyncFrame.hello(
            platform: platformName,
            argusVersion: "0.1.0",
            hostName: nil,
            permission: .ro
        )
        try? await sendFrame(clientHello, over: connection)

        let decoder = SyncFrame.makeDecoder()
        while !Task.isCancelled {
            do {
                guard let data = try await receiveMessage(over: connection) else {
                    break
                }
                let frame = try decoder.decode(SyncFrame.self, from: data)
                switch frame {
                case let .hello(platform, _, hostName, permission):
                    continuation.yield(.hello(hostName: hostName, platform: platform, permission: permission))
                case let .snapshot(snapshot):
                    continuation.yield(.snapshot(snapshot))
                case let .portsList(ports):
                    continuation.yield(.ports(ports))
                case let .stopResult(ok, pid, reason):
                    continuation.yield(.stopResult(ok: ok, pid: pid, reason: reason))
                case let .error(code, message):
                    continuation.yield(.error(code: code, message: message))
                case .stopRequest:
                    break
                }
            } catch {
                if !Task.isCancelled {
                    continuation.yield(.stateChanged(.failed(error.localizedDescription)))
                }
                break
            }
        }

        connection.cancel()
        if activeConnection === connection {
            activeConnection = nil
        }
        continuation.yield(.stateChanged(.disconnected))
        continuation.finish()
    }

    private func openConnection(
        host: String,
        port: UInt16,
        fingerprint: String,
        token: String,
        timeout: Duration
    ) async throws -> NWConnection {
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        guard let url = URL(string: "wss://\(formattedHost):\(port)\(SyncConstants.webSocketPath)") else {
            throw SyncClientError.invalidEndpoint("\(host):\(port)")
        }

        let tlsOptions = TLSIdentitySupport.makePinnedTLSOptions(expectedFingerprintHex: fingerprint)
        let parameters = NWParameters(tls: tlsOptions)
        let wsOptions = TLSIdentitySupport.makeClientWebSocketOptions(token: token)
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let connection = NWConnection(to: .url(url), using: parameters)
        let gate = ConnectResumeGate()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if gate.tryClaim() {
                            continuation.resume(returning: connection)
                        }
                    case let .failed(error):
                        if gate.tryClaim() {
                            connection.cancel()
                            continuation.resume(throwing: error)
                        }
                    case .cancelled:
                        if gate.tryClaim() {
                            continuation.resume(throwing: CancellationError())
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: networkQueue)

                Task {
                    try? await Task.sleep(for: timeout)
                    if gate.tryClaim() {
                        connection.cancel()
                        continuation.resume(throwing: URLError(.timedOut))
                    }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Sends a WebSocket ping control frame (used to verify keepalive and control-frame handling).
    public func sendPing() async throws {
        guard let connection = activeConnection else {
            throw SyncClientError.notConnected
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
        let context = NWConnection.ContentContext(identifier: "syncPing", metadata: [metadata])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func sendFrame(_ frame: SyncFrame, over connection: NWConnection) async throws {
        let data = try SyncFrame.makeEncoder().encode(frame)
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "syncFrame", metadata: [metadata])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func receiveMessage(over connection: NWConnection) async throws -> Data? {
        while true {
            let chunk: Data? = try await withCheckedThrowingContinuation { continuation in
                connection.receiveMessage { content, context, isComplete, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    let wsMetadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                    if wsMetadata?.opcode == .close {
                        continuation.resume(returning: nil)
                        return
                    }
                    if let opcode = wsMetadata?.opcode, opcode == .ping || opcode == .pong {
                        // Sentinel empty Data lets the loop skip control frames cleanly.
                        continuation.resume(returning: Data())
                        return
                    }
                    if content == nil && isComplete {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: content ?? Data())
                }
            }
            guard let chunk else { return nil }
            if chunk.isEmpty { continue }
            return chunk
        }
    }
}

private final class ConnectResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func tryClaim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if resumed {
            return false
        }
        resumed = true
        return true
    }
}
