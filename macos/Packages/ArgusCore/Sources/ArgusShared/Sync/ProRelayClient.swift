import Foundation

/// Events emitted by ``ProRelayClient`` to host/viewer UI.
public enum ProRelayEvent: Sendable, Equatable {
    case stateChanged(SyncConnectionState)
    case frame(SyncFrame)
    case error(String)
}

/// Client for the Tier 3 pro stateless relay
/// (`/v1/relay/:sessionId/ws?role=host|viewer`, spec §9.2). Carries sync-v1
/// ``SyncFrame`` JSON as WebSocket text messages through the opaque relay:
/// frames are end-to-end encrypted payloads the worker forwards verbatim
/// only while both peers are connected.
///
/// State is actor-isolated; a generation token guards against a stale
/// receive task tearing down a newer connection.
public actor ProRelayClient {
    /// Worker-enforced frame size limit (64 KB).
    public static let maxFrameBytes = 64 * 1024

    private let connector: any RemoteWebSocketConnector
    private var connection: (any RemoteWebSocketConnection)?
    private var connectionID: UUID?
    private var receiveTask: Task<Void, Never>?

    public init(connector: any RemoteWebSocketConnector = URLSessionWebSocketConnector()) {
        self.connector = connector
    }

    /// Connects to a relay session and streams ``ProRelayEvent``s.
    ///
    /// Sends `Authorization: Bearer <proToken>` on the upgrade request (the
    /// worker verifies it in constant time against `PRO_RELAY_TOKEN`). An
    /// empty/whitespace token fails fast with `.stateChanged(.failed("Missing Pro token"))`.
    /// Any previous connection is torn down first.
    public func connect(
        baseURL: URL,
        sessionID: String,
        role: RemotePeerRole,
        proToken: String
    ) -> AsyncStream<ProRelayEvent> {
        // Tear down any previous generation synchronously (actor-isolated).
        let previous = connection
        connection = nil
        receiveTask?.cancel()
        receiveTask = nil

        let generation = UUID()
        connectionID = generation

        if let previous {
            Task { await previous.close(code: 1000, reason: "client disconnect") }
        }

        let token = proToken.trimmingCharacters(in: .whitespacesAndNewlines)

        return AsyncStream { continuation in
            let task = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                await self.runConnection(
                    generation: generation,
                    baseURL: baseURL,
                    sessionID: sessionID,
                    role: role,
                    proToken: token,
                    continuation: continuation
                )
            }
            self.setReceiveTask(task)
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                guard let self else { return }
                Task { await self.disconnectIfCurrent(generation) }
            }
        }
    }

    /// Encodes `frame` with the canonical sync-v1 encoder and sends it as a
    /// text frame. Throws ``RemoteEndpointError/payloadTooLarge`` when the
    /// encoded payload exceeds ``maxFrameBytes`` (the worker rejects larger
    /// frames too).
    public func send(frame: SyncFrame) async throws {
        guard let connection else {
            throw RemoteEndpointError.notConnected
        }
        let data = try SyncFrame.makeEncoder().encode(frame)
        guard data.count <= Self.maxFrameBytes else {
            throw RemoteEndpointError.payloadTooLarge(actual: data.count, limit: Self.maxFrameBytes)
        }
        try await connection.sendText(String(decoding: data, as: UTF8.self))
    }

    /// Closes the connection with code `1000` ("client disconnect"), cancels
    /// the receive task, and clears connection state.
    public func disconnect() async {
        let socket = connection
        connection = nil
        connectionID = nil
        receiveTask?.cancel()
        receiveTask = nil
        guard let socket else { return }
        await socket.close(code: 1000, reason: "client disconnect")
    }

    // MARK: - Internals

    private func setReceiveTask(_ task: Task<Void, Never>) {
        receiveTask = task
    }

    private func disconnectIfCurrent(_ generation: UUID) async {
        guard connectionID == generation else { return }
        await disconnect()
    }

    private func runConnection(
        generation: UUID,
        baseURL: URL,
        sessionID: String,
        role: RemotePeerRole,
        proToken: String,
        continuation: AsyncStream<ProRelayEvent>.Continuation
    ) async {
        guard !proToken.isEmpty else {
            continuation.yield(.stateChanged(.failed("Missing Pro token")))
            continuation.finish()
            return
        }

        let url: URL
        do {
            url = try RemoteEndpointConfig.proRelayWebSocketURL(baseURL: baseURL, sessionID: sessionID, role: role)
        } catch {
            continuation.yield(.stateChanged(.failed(String(describing: error))))
            continuation.finish()
            return
        }

        let host = url.host ?? baseURL.absoluteString
        continuation.yield(.stateChanged(.connecting(host: host)))

        let socket: any RemoteWebSocketConnection
        do {
            socket = try await connector.connect(url: url, headers: ["Authorization": "Bearer \(proToken)"])
        } catch {
            guard !Task.isCancelled else {
                continuation.finish()
                return
            }
            continuation.yield(.stateChanged(.failed(String(describing: error))))
            continuation.finish()
            return
        }

        // A newer connect() (or disconnect()) may have started while the
        // handshake was in flight — never let this stale socket take over.
        guard connectionID == generation else {
            await socket.close(code: 1000, reason: "superseded")
            continuation.finish()
            return
        }
        connection = socket
        continuation.yield(.stateChanged(.connected(host: host)))

        let decoder = SyncFrame.makeDecoder()
        while !Task.isCancelled {
            do {
                let message = try await socket.receive()
                let data: Data
                switch message {
                case let .text(text):
                    data = Data(text.utf8)
                case let .data(raw):
                    data = raw
                }
                guard data.count <= Self.maxFrameBytes else {
                    continuation.yield(.error("relay frame exceeds \(Self.maxFrameBytes) bytes"))
                    continue
                }
                do {
                    continuation.yield(.frame(try decoder.decode(SyncFrame.self, from: data)))
                } catch {
                    continuation.yield(.error("invalid relay frame: \(error.localizedDescription)"))
                }
            } catch {
                if !Task.isCancelled {
                    let description = String(describing: error)
                    continuation.yield(.error(description))
                    continuation.yield(.stateChanged(.failed(description)))
                }
                break
            }
        }

        // Teardown — only clear state if this generation is still active, so a
        // stale receive task can never overwrite a newer connection.
        if connectionID == generation {
            connection = nil
            connectionID = nil
        }
        await socket.close(code: 1000, reason: nil)
        continuation.yield(.stateChanged(.disconnected))
        continuation.finish()
    }
}
