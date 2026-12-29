import Foundation

/// WebRTC signaling message relayed through the Tier 2 worker
/// (`infra/workers/webrtc-signaling/`, spec §9.1). Only the envelope is
/// modeled — SDP/ICE payloads remain opaque strings; the DataChannel itself
/// is end-to-end encrypted host↔viewer.
public struct SignalingMessage: Sendable, Equatable, Codable {
    /// Allowed `type` values, matching the worker's strict allowlist.
    public enum MessageType: String, Sendable, Equatable, Codable {
        case offer
        case answer
        case iceCandidate = "ice_candidate"
        case ping
    }

    public let type: MessageType
    public let sdp: String?
    public let candidate: String?
    public let sdpMid: String?
    public let sdpMLineIndex: Int32?

    public init(
        type: MessageType,
        sdp: String? = nil,
        candidate: String? = nil,
        sdpMid: String? = nil,
        sdpMLineIndex: Int32? = nil
    ) {
        self.type = type
        self.sdp = sdp
        self.candidate = candidate
        self.sdpMid = sdpMid
        self.sdpMLineIndex = sdpMLineIndex
    }
}

/// Events emitted by ``SignalingClient`` to host/viewer UI.
public enum SignalingEvent: Sendable, Equatable {
    case stateChanged(SyncConnectionState)
    case message(SignalingMessage)
    case error(String)
}

/// Client for the Tier 2 WebRTC signaling worker
/// (`/v1/rooms/:roomId/ws?role=host|viewer`). Messages are JSON text frames
/// of at most ``maxMessageBytes`` (16 KB, matching the worker limit) and are
/// relayed verbatim to the opposite peer.
///
/// State is actor-isolated; a generation token guards against a stale
/// receive task tearing down a newer connection.
public actor SignalingClient {
    /// Worker-enforced message size limit (16 KB).
    public static let maxMessageBytes = 16 * 1024

    private let connector: any RemoteWebSocketConnector
    private var connection: (any RemoteWebSocketConnection)?
    private var connectionID: UUID?
    private var receiveTask: Task<Void, Never>?

    public init(connector: any RemoteWebSocketConnector = URLSessionWebSocketConnector()) {
        self.connector = connector
    }

    /// Connects to a signaling room and streams ``SignalingEvent``s.
    /// Any previous connection is torn down first. Failures (invalid room ID,
    /// handshake errors) surface as `.stateChanged(.failed(...))` events.
    public func connect(baseURL: URL, roomID: String, role: RemotePeerRole) -> AsyncStream<SignalingEvent> {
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

        return AsyncStream { continuation in
            let task = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                await self.runConnection(
                    generation: generation,
                    baseURL: baseURL,
                    roomID: roomID,
                    role: role,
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

    /// Encodes `message` as JSON and sends it as a text frame. Throws
    /// ``RemoteEndpointError/payloadTooLarge`` when the encoded payload
    /// exceeds ``maxMessageBytes`` (the worker rejects larger frames too).
    public func send(_ message: SignalingMessage) async throws {
        guard let connection else {
            throw RemoteEndpointError.notConnected
        }
        let data = try JSONEncoder().encode(message)
        guard data.count <= Self.maxMessageBytes else {
            throw RemoteEndpointError.payloadTooLarge(actual: data.count, limit: Self.maxMessageBytes)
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
        roomID: String,
        role: RemotePeerRole,
        continuation: AsyncStream<SignalingEvent>.Continuation
    ) async {
        let url: URL
        do {
            url = try RemoteEndpointConfig.signalingWebSocketURL(baseURL: baseURL, roomID: roomID, role: role)
        } catch {
            continuation.yield(.stateChanged(.failed(String(describing: error))))
            continuation.finish()
            return
        }

        let host = url.host ?? baseURL.absoluteString
        continuation.yield(.stateChanged(.connecting(host: host)))

        let socket: any RemoteWebSocketConnection
        do {
            socket = try await connector.connect(url: url, headers: [:])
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

        let decoder = JSONDecoder()
        while !Task.isCancelled {
            do {
                let message = try await socket.receive()
                switch message {
                case let .text(text):
                    let data = Data(text.utf8)
                    guard data.count <= Self.maxMessageBytes else {
                        continuation.yield(.error("signaling message exceeds \(Self.maxMessageBytes) bytes"))
                        continue
                    }
                    do {
                        continuation.yield(.message(try decoder.decode(SignalingMessage.self, from: data)))
                    } catch {
                        continuation.yield(.error("invalid signaling message: \(error.localizedDescription)"))
                    }
                case .data:
                    continuation.yield(.error("unexpected binary signaling frame"))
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
