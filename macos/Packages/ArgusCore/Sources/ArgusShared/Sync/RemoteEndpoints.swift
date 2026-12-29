import Foundation

/// Peer role in a Tier 2 signaling room or Tier 3 relay session
/// (`shared/specs/sync-protocol-v1.md` §9).
public enum RemotePeerRole: String, Sendable, Equatable, Codable {
    case host
    case viewer
}

/// Errors surfaced by the remote-endpoint helpers and Tier 2/3 clients.
public enum RemoteEndpointError: Error, Sendable, Equatable {
    case missingBaseURL
    case invalidBaseURL(String)
    case invalidSessionIdentifier(String)
    case invalidPayload(String)
    case payloadTooLarge(actual: Int, limit: Int)
    case notConnected
}

/// Locally configured remote endpoints (stored as plain `app_config` strings;
/// see the `*EndpointKey` constants). Validation helpers enforce the
/// privacy posture: TLS everywhere except explicit loopback development.
public struct RemoteEndpointConfig: Sendable, Equatable, Codable {
    public var analyticsPingURL: URL?
    public var signalingBaseURL: URL?
    public var proRelayBaseURL: URL?

    public init(
        analyticsPingURL: URL? = nil,
        signalingBaseURL: URL? = nil,
        proRelayBaseURL: URL? = nil
    ) {
        self.analyticsPingURL = analyticsPingURL
        self.signalingBaseURL = signalingBaseURL
        self.proRelayBaseURL = proRelayBaseURL
    }

    /// `app_config` keys for the three endpoint URLs.
    public static let analyticsEndpointKey = "analytics_endpoint_url"
    public static let signalingEndpointKey = "signaling_endpoint_url"
    public static let proRelayEndpointKey = "pro_relay_endpoint_url"

    // MARK: - Validation

    /// Validates an analytics endpoint URL from a raw config string.
    ///
    /// Trims whitespace and returns `nil` for empty input. Requires an `https`
    /// scheme with a non-empty host — plain `http` is accepted **only** for
    /// loopback development hosts (`localhost`, `127.0.0.1`, `::1`).
    public static func validatedAnalyticsURL(from raw: String?) -> URL? {
        validatedURL(from: raw, secureScheme: "https", insecureScheme: "http")
    }

    /// Validates a WebSocket base URL from a raw config string.
    ///
    /// Trims whitespace and returns `nil` for empty input. Requires a `wss`
    /// scheme with a non-empty host — plain `ws` is accepted **only** for
    /// loopback development hosts (`localhost`, `127.0.0.1`, `::1`).
    public static func validatedWebSocketBaseURL(from raw: String?) -> URL? {
        validatedURL(from: raw, secureScheme: "wss", insecureScheme: "ws")
    }

    /// Session/room identifiers must match the workers' route pattern
    /// `^[a-zA-Z0-9_-]{8,64}$` (`infra/workers/*/src/index.mjs`).
    public static func isValidSessionIdentifier(_ value: String) -> Bool {
        guard (8...64).contains(value.count) else { return false }
        return value.allSatisfy { character in
            character.isASCII
                && (character.isLetter || character.isNumber || character == "-" || character == "_")
        }
    }

    // MARK: - URL builders

    /// Builds `<signalingBaseURL>/v1/rooms/<roomID>/ws?role=<role>`.
    /// Throws ``RemoteEndpointError/missingBaseURL`` when no signaling base URL
    /// is configured, or ``RemoteEndpointError/invalidSessionIdentifier`` when
    /// `roomID` does not match the worker route pattern.
    public func signalingWebSocketURL(roomID: String, role: RemotePeerRole) throws -> URL {
        guard let signalingBaseURL else {
            throw RemoteEndpointError.missingBaseURL
        }
        return try Self.signalingWebSocketURL(baseURL: signalingBaseURL, roomID: roomID, role: role)
    }

    /// Builds `<proRelayBaseURL>/v1/relay/<sessionID>/ws?role=<role>`.
    /// Throws ``RemoteEndpointError/missingBaseURL`` when no relay base URL is
    /// configured, or ``RemoteEndpointError/invalidSessionIdentifier`` when
    /// `sessionID` does not match the worker route pattern.
    public func proRelayWebSocketURL(sessionID: String, role: RemotePeerRole) throws -> URL {
        guard let proRelayBaseURL else {
            throw RemoteEndpointError.missingBaseURL
        }
        return try Self.proRelayWebSocketURL(baseURL: proRelayBaseURL, sessionID: sessionID, role: role)
    }

    /// Static builder so clients can construct signaling URLs directly.
    public static func signalingWebSocketURL(
        baseURL: URL,
        roomID: String,
        role: RemotePeerRole
    ) throws -> URL {
        guard isValidSessionIdentifier(roomID) else {
            throw RemoteEndpointError.invalidSessionIdentifier(roomID)
        }
        return try buildWebSocketURL(baseURL: baseURL, path: "v1/rooms/\(roomID)/ws", role: role)
    }

    /// Static builder so clients can construct relay URLs directly.
    public static func proRelayWebSocketURL(
        baseURL: URL,
        sessionID: String,
        role: RemotePeerRole
    ) throws -> URL {
        guard isValidSessionIdentifier(sessionID) else {
            throw RemoteEndpointError.invalidSessionIdentifier(sessionID)
        }
        return try buildWebSocketURL(baseURL: baseURL, path: "v1/relay/\(sessionID)/ws", role: role)
    }

    // MARK: - Private helpers

    private static func validatedURL(from raw: String?, secureScheme: String, insecureScheme: String) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host,
              !host.isEmpty
        else {
            return nil
        }
        if scheme == secureScheme {
            return url
        }
        if scheme == insecureScheme, isLoopbackHost(host) {
            return url
        }
        return nil
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        let lowered = host.lowercased()
        return lowered == "localhost" || lowered == "127.0.0.1" || lowered == "::1"
    }

    private static func buildWebSocketURL(baseURL: URL, path: String, role: RemotePeerRole) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw RemoteEndpointError.invalidBaseURL(baseURL.absoluteString)
        }
        let basePath = components.path
        if basePath.isEmpty || basePath == "/" {
            components.path = "/\(path)"
        } else {
            components.path = "\(basePath.hasSuffix("/") ? basePath : basePath + "/")\(path)"
        }
        components.queryItems = [URLQueryItem(name: "role", value: role.rawValue)]
        guard let url = components.url else {
            throw RemoteEndpointError.invalidBaseURL(baseURL.absoluteString)
        }
        return url
    }
}

// MARK: - WebSocket transport seam

/// A single inbound WebSocket message.
public enum RemoteWebSocketMessage: Sendable, Equatable {
    case text(String)
    case data(Data)
}

/// Minimal WebSocket connection abstraction so clients work against
/// `URLSession` in production and mocks in tests.
public protocol RemoteWebSocketConnection: Sendable {
    func sendText(_ text: String) async throws
    func sendData(_ data: Data) async throws
    func receive() async throws -> RemoteWebSocketMessage
    func close(code: Int, reason: String?) async
}

/// Opens WebSocket connections; injectable for tests.
public protocol RemoteWebSocketConnector: Sendable {
    func connect(url: URL, headers: [String: String]) async throws -> any RemoteWebSocketConnection
}

/// Production connector backed by `URLSession.shared.webSocketTask`.
public struct URLSessionWebSocketConnector: RemoteWebSocketConnector {
    public init() {}

    public func connect(url: URL, headers: [String: String]) async throws -> any RemoteWebSocketConnection {
        var request = URLRequest(url: url)
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let task = URLSession.shared.webSocketTask(with: request)
        task.resume()
        return URLSessionWebSocketConnection(task: task)
    }
}

/// Wraps a `URLSessionWebSocketTask` behind ``RemoteWebSocketConnection``.
///
/// `URLSessionWebSocketTask` is not `Sendable`, so this box is
/// `@unchecked Sendable`: the task is only driven from the owning client
/// actor's tasks, and `close` is idempotent via the lock-guarded flag.
final class URLSessionWebSocketConnection: @unchecked Sendable, RemoteWebSocketConnection {
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var closed = false

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    func sendText(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func sendData(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func receive() async throws -> RemoteWebSocketMessage {
        let message = try await task.receive()
        switch message {
        case let .string(text):
            return .text(text)
        case let .data(data):
            return .data(data)
        @unknown default:
            throw RemoteEndpointError.invalidPayload("unsupported WebSocket message kind")
        }
    }

    func close(code: Int, reason: String?) async {
        // Scoped locking: NSLock.lock()/unlock() are unavailable from async
        // contexts in recent SDKs — withLock is the async-safe form.
        let alreadyClosed = lock.withLock { () -> Bool in
            if closed { return true }
            closed = true
            return false
        }
        guard !alreadyClosed else { return }
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure
        task.cancel(with: closeCode, reason: reason?.data(using: .utf8))
    }
}
