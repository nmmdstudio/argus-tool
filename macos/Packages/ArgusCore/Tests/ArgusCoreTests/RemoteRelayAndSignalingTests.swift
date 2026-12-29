import ArgusShared
import Foundation
import Testing

// Coverage for the Tier 2 signaling / Tier 3 relay client seam
// (RemoteEndpoints, SignalingClient, ProRelayClient). All WebSocket transport
// is mocked — no real network connections are opened.

@Suite
struct RemoteRelayAndSignalingTests {
    private let signalingBase = URL(string: "wss://signaling.example.com")!
    private let relayBase = URL(string: "wss://relay.example.com")!

    // MARK: - RemoteEndpointConfig validation

    @Test func analyticsURLValidation() {
        let https = RemoteEndpointConfig.validatedAnalyticsURL(from: "https://ping.example.com/v1/ping")
        #expect(https?.absoluteString == "https://ping.example.com/v1/ping")
        #expect(RemoteEndpointConfig.validatedAnalyticsURL(from: "  https://ping.example.com/v1/ping  ") != nil, "whitespace is trimmed")
        #expect(RemoteEndpointConfig.validatedAnalyticsURL(from: "http://localhost:8080/ping") != nil)
        #expect(RemoteEndpointConfig.validatedAnalyticsURL(from: "http://127.0.0.1:8080/ping") != nil)
        #expect(RemoteEndpointConfig.validatedAnalyticsURL(from: "http://[::1]:8080/ping") != nil)
        #expect(RemoteEndpointConfig.validatedAnalyticsURL(from: "http://ping.example.com/v1/ping") == nil, "plain http on a remote host is rejected")
        #expect(RemoteEndpointConfig.validatedAnalyticsURL(from: "ftp://ping.example.com") == nil)
        #expect(RemoteEndpointConfig.validatedAnalyticsURL(from: "") == nil)
        #expect(RemoteEndpointConfig.validatedAnalyticsURL(from: "   ") == nil)
        #expect(RemoteEndpointConfig.validatedAnalyticsURL(from: nil) == nil)
        #expect(RemoteEndpointConfig.validatedAnalyticsURL(from: "not a url") == nil)
    }

    @Test func webSocketBaseURLValidation() {
        let wss = RemoteEndpointConfig.validatedWebSocketBaseURL(from: "wss://signaling.example.com")
        #expect(wss?.scheme == "wss")
        #expect(wss?.host == "signaling.example.com")
        #expect(RemoteEndpointConfig.validatedWebSocketBaseURL(from: "  wss://signaling.example.com  ") != nil, "whitespace is trimmed")
        #expect(RemoteEndpointConfig.validatedWebSocketBaseURL(from: "ws://localhost:8080") != nil)
        #expect(RemoteEndpointConfig.validatedWebSocketBaseURL(from: "ws://127.0.0.1:8080") != nil)
        #expect(RemoteEndpointConfig.validatedWebSocketBaseURL(from: "ws://[::1]:8080") != nil)
        #expect(RemoteEndpointConfig.validatedWebSocketBaseURL(from: "ws://signaling.example.com") == nil, "plain ws on a remote host is rejected")
        #expect(RemoteEndpointConfig.validatedWebSocketBaseURL(from: "https://signaling.example.com") == nil, "https is not a WebSocket scheme")
        #expect(RemoteEndpointConfig.validatedWebSocketBaseURL(from: "ftp://signaling.example.com") == nil)
        #expect(RemoteEndpointConfig.validatedWebSocketBaseURL(from: "") == nil)
        #expect(RemoteEndpointConfig.validatedWebSocketBaseURL(from: "   ") == nil)
        #expect(RemoteEndpointConfig.validatedWebSocketBaseURL(from: nil) == nil)
    }

    @Test func sessionIdentifierValidation() {
        #expect(RemoteEndpointConfig.isValidSessionIdentifier("abcd1234"), "8 chars is the minimum")
        #expect(RemoteEndpointConfig.isValidSessionIdentifier("room_1234-xYz"))
        #expect(RemoteEndpointConfig.isValidSessionIdentifier(String(repeating: "a", count: 64)), "64 chars is the maximum")
        #expect(!RemoteEndpointConfig.isValidSessionIdentifier("1234567"), "7 chars is too short")
        #expect(!RemoteEndpointConfig.isValidSessionIdentifier("short"))
        #expect(!RemoteEndpointConfig.isValidSessionIdentifier(String(repeating: "a", count: 65)), "65 chars is too long")
        #expect(!RemoteEndpointConfig.isValidSessionIdentifier("bad!chars"), "illegal character")
        #expect(!RemoteEndpointConfig.isValidSessionIdentifier("with space"))
        #expect(!RemoteEndpointConfig.isValidSessionIdentifier("room.id"), "dots are not allowed")
        #expect(!RemoteEndpointConfig.isValidSessionIdentifier(""))
    }

    @Test func urlBuildersMatchWorkerRoutes() throws {
        let config = RemoteEndpointConfig(signalingBaseURL: signalingBase, proRelayBaseURL: relayBase)

        let hostURL = try config.signalingWebSocketURL(roomID: "room1234", role: .host)
        #expect(hostURL.absoluteString == "wss://signaling.example.com/v1/rooms/room1234/ws?role=host")
        let viewerURL = try config.signalingWebSocketURL(roomID: "room1234", role: .viewer)
        #expect(viewerURL.absoluteString == "wss://signaling.example.com/v1/rooms/room1234/ws?role=viewer")

        let relayURL = try config.proRelayWebSocketURL(sessionID: "session42", role: .viewer)
        #expect(relayURL.absoluteString == "wss://relay.example.com/v1/relay/session42/ws?role=viewer")

        // Static builders agree with the instance builders.
        #expect(try RemoteEndpointConfig.signalingWebSocketURL(baseURL: signalingBase, roomID: "room1234", role: .host) == hostURL)
        #expect(try RemoteEndpointConfig.proRelayWebSocketURL(baseURL: relayBase, sessionID: "session42", role: .viewer) == relayURL)

        // A trailing slash on the base must not produce a double slash.
        let slashBase = URL(string: "wss://signaling.example.com/")!
        let slashURL = try RemoteEndpointConfig.signalingWebSocketURL(baseURL: slashBase, roomID: "room1234", role: .host)
        #expect(slashURL.absoluteString == "wss://signaling.example.com/v1/rooms/room1234/ws?role=host")
    }

    @Test func urlBuildersRejectInvalidInput() {
        let config = RemoteEndpointConfig(signalingBaseURL: signalingBase)

        do {
            _ = try config.signalingWebSocketURL(roomID: "short", role: .host)
            Issue.record("expected invalidSessionIdentifier")
        } catch let RemoteEndpointError.invalidSessionIdentifier(value) {
            #expect(value == "short")
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        let empty = RemoteEndpointConfig()
        do {
            _ = try empty.signalingWebSocketURL(roomID: "room1234", role: .host)
            Issue.record("expected missingBaseURL")
        } catch RemoteEndpointError.missingBaseURL {
            // expected
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        do {
            _ = try empty.proRelayWebSocketURL(sessionID: "session42", role: .viewer)
            Issue.record("expected missingBaseURL")
        } catch RemoteEndpointError.missingBaseURL {
            // expected
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        do {
            _ = try RemoteEndpointConfig.proRelayWebSocketURL(baseURL: relayBase, sessionID: "bad!id", role: .host)
            Issue.record("expected invalidSessionIdentifier")
        } catch RemoteEndpointError.invalidSessionIdentifier {
            // expected
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func endpointConfigCodableRoundTrip() throws {
        let config = RemoteEndpointConfig(
            analyticsPingURL: URL(string: "https://ping.example.com/v1/ping"),
            signalingBaseURL: signalingBase,
            proRelayBaseURL: nil
        )
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(RemoteEndpointConfig.self, from: data)
        #expect(decoded == config)
        #expect(RemoteEndpointConfig.analyticsEndpointKey == "analytics_endpoint_url")
        #expect(RemoteEndpointConfig.signalingEndpointKey == "signaling_endpoint_url")
        #expect(RemoteEndpointConfig.proRelayEndpointKey == "pro_relay_endpoint_url")
    }

    // MARK: - SignalingMessage wire format

    @Test func signalingMessageWireFormat() throws {
        let message = SignalingMessage(
            type: .iceCandidate,
            candidate: "candidate:1 1 udp 2130706431 192.168.1.5 5000 typ host",
            sdpMid: "0",
            sdpMLineIndex: 0
        )
        let data = try JSONEncoder().encode(message)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["type"] as? String == "ice_candidate", "worker allowlist spelling")
        #expect(object?["candidate"] as? String == message.candidate)
        #expect(object?["sdpMid"] as? String == "0")
        #expect(object?["sdpMLineIndex"] as? Int == 0)

        let decoded = try JSONDecoder().decode(SignalingMessage.self, from: data)
        #expect(decoded == message)

        // Nil optionals are omitted from the wire payload.
        let pingData = try JSONEncoder().encode(SignalingMessage(type: .ping))
        let pingObject = try JSONSerialization.jsonObject(with: pingData) as? [String: Any]
        #expect(pingObject?["type"] as? String == "ping")
        #expect(pingObject?["sdp"] == nil)
        #expect(pingObject?["candidate"] == nil)
    }

    // MARK: - SignalingClient

    @Test func signalingHostViewerExchange() async throws {
        let pair = makeSignalingPair()
        let hostCollector = EventCollector<SignalingEvent>()
        let viewerCollector = EventCollector<SignalingEvent>()

        let hostStream = await pair.host.connect(baseURL: signalingBase, roomID: "room1234", role: .host)
        let viewerStream = await pair.viewer.connect(baseURL: signalingBase, roomID: "room1234", role: .viewer)
        let hostTask = collectEvents(hostStream, into: hostCollector)
        let viewerTask = collectEvents(viewerStream, into: viewerCollector)

        let bothConnected = await waitUntil {
            let hostEvents = await hostCollector.snapshot
            let viewerEvents = await viewerCollector.snapshot
            return hasConnected(hostEvents.states) && hasConnected(viewerEvents.states)
        }
        #expect(bothConnected, "both clients should reach .connected")

        // Exact worker routes were requested.
        #expect(pair.hostConnector.connectCalls.first?.url.absoluteString == "wss://signaling.example.com/v1/rooms/room1234/ws?role=host")
        #expect(pair.viewerConnector.connectCalls.first?.url.absoluteString == "wss://signaling.example.com/v1/rooms/room1234/ws?role=viewer")

        // host → viewer: offer.
        let offer = SignalingMessage(type: .offer, sdp: "v=0,o=- 1 1 IN IP4 127.0.0.1")
        try await pair.host.send(offer)
        let viewerGotOffer = await waitUntil {
            await viewerCollector.snapshot.messages.contains(offer)
        }
        #expect(viewerGotOffer, "viewer should receive the offer")
        let hostMessagesAfterOffer = await hostCollector.snapshot.messages
        #expect(hostMessagesAfterOffer.isEmpty, "offer must not echo back to the sender")

        // viewer → host: answer.
        let answer = SignalingMessage(type: .answer, sdp: "v=0,o=- 2 2 IN IP4 127.0.0.1")
        try await pair.viewer.send(answer)
        let hostGotAnswer = await waitUntil {
            await hostCollector.snapshot.messages.contains(answer)
        }
        #expect(hostGotAnswer, "host should receive the answer")

        // host → viewer: ice_candidate (full ICE field round-trip).
        let candidate = SignalingMessage(
            type: .iceCandidate,
            candidate: "candidate:1 1 udp 2130706431 192.168.1.5 5000 typ host",
            sdpMid: "0",
            sdpMLineIndex: 0
        )
        try await pair.host.send(candidate)
        let viewerGotCandidate = await waitUntil {
            await viewerCollector.snapshot.messages.contains(candidate)
        }
        #expect(viewerGotCandidate, "viewer should receive the ice_candidate")

        // viewer → host: ping.
        let ping = SignalingMessage(type: .ping)
        try await pair.viewer.send(ping)
        let hostGotPing = await waitUntil {
            await hostCollector.snapshot.messages.contains(ping)
        }
        #expect(hostGotPing, "host should receive the ping")

        await pair.host.disconnect()
        await pair.viewer.disconnect()
        await hostTask.value
        await viewerTask.value
    }

    @Test func signalingSendRejectsOversizedMessage() async throws {
        let socket = MockWebSocketConnection()
        let connector = MockWebSocketConnector()
        connector.enqueue(socket)
        let client = SignalingClient(connector: connector)
        let collector = EventCollector<SignalingEvent>()
        let stream = await client.connect(baseURL: signalingBase, roomID: "room1234", role: .host)
        let task = collectEvents(stream, into: collector)

        let connected = await waitUntil { hasConnected(await collector.snapshot.states) }
        #expect(connected)

        let oversized = SignalingMessage(type: .offer, sdp: String(repeating: "x", count: SignalingClient.maxMessageBytes))
        do {
            try await client.send(oversized)
            Issue.record("expected payloadTooLarge")
        } catch let RemoteEndpointError.payloadTooLarge(actual, limit) {
            #expect(limit == SignalingClient.maxMessageBytes)
            #expect(actual > SignalingClient.maxMessageBytes)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(socket.sentTextSnapshot.isEmpty, "oversized message must not be sent")

        // A small message still sends fine.
        try await client.send(SignalingMessage(type: .ping))
        #expect(socket.sentTextSnapshot.count == 1)

        // A client that never connected throws notConnected.
        let idleClient = SignalingClient(connector: MockWebSocketConnector())
        do {
            try await idleClient.send(SignalingMessage(type: .ping))
            Issue.record("expected notConnected")
        } catch RemoteEndpointError.notConnected {
            // expected
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        await client.disconnect()
        await task.value
    }

    @Test func signalingConnectWithInvalidRoomIDFails() async {
        let connector = MockWebSocketConnector()
        let client = SignalingClient(connector: connector)

        var events: [SignalingEvent] = []
        let stream = await client.connect(baseURL: signalingBase, roomID: "short", role: .host)
        for await event in stream {
            events.append(event)
        }

        #expect(connector.connectCalls.isEmpty, "invalid room ID must fail before any connection attempt")
        #expect(events.states.contains { state in
            if case let .failed(message) = state {
                return message.contains("invalidSessionIdentifier")
            }
            return false
        }, "expected a .failed state describing the invalid session identifier")
    }

    @Test func signalingDisconnectClosesWith1000() async {
        let socket = MockWebSocketConnection()
        let connector = MockWebSocketConnector()
        connector.enqueue(socket)
        let client = SignalingClient(connector: connector)
        let collector = EventCollector<SignalingEvent>()
        let stream = await client.connect(baseURL: signalingBase, roomID: "room1234", role: .host)
        let task = collectEvents(stream, into: collector)

        let connected = await waitUntil { hasConnected(await collector.snapshot.states) }
        #expect(connected)

        await client.disconnect()

        #expect(socket.closeCallSnapshot.contains { $0.code == 1000 && $0.reason == "client disconnect" })

        await task.value
        let states = await collector.snapshot.states
        #expect(states.contains(.disconnected), "stream should end with .disconnected")
    }

    @Test func signalingReconnectSupersedesStaleConnection() async throws {
        let firstSocket = MockWebSocketConnection()
        let secondSocket = MockWebSocketConnection()
        let connector = MockWebSocketConnector()
        connector.enqueue(firstSocket)
        connector.enqueue(secondSocket)
        let client = SignalingClient(connector: connector)

        let firstCollector = EventCollector<SignalingEvent>()
        let firstStream = await client.connect(baseURL: signalingBase, roomID: "room1234", role: .host)
        let firstTask = collectEvents(firstStream, into: firstCollector)
        let firstConnected = await waitUntil { hasConnected(await firstCollector.snapshot.states) }
        #expect(firstConnected)

        let secondCollector = EventCollector<SignalingEvent>()
        let secondStream = await client.connect(baseURL: signalingBase, roomID: "room1234", role: .host)
        let secondTask = collectEvents(secondStream, into: secondCollector)
        let secondConnected = await waitUntil { hasConnected(await secondCollector.snapshot.states) }
        #expect(secondConnected)

        // The stale socket was closed when the new generation took over.
        let staleClosed = await waitUntil { !firstSocket.closeCallSnapshot.isEmpty }
        #expect(staleClosed, "superseded socket must be closed")

        // Sends now go to the NEW socket only — the stale generation must not
        // overwrite the newer connection state.
        try await client.send(SignalingMessage(type: .ping))
        #expect(secondSocket.sentTextSnapshot.count == 1)
        #expect(firstSocket.sentTextSnapshot.isEmpty, "stale socket must not receive sends")

        await client.disconnect()
        await firstTask.value
        await secondTask.value
    }

    // MARK: - ProRelayClient

    @Test func proRelaySendsBearerTokenHeader() async {
        let socket = MockWebSocketConnection()
        let connector = MockWebSocketConnector()
        connector.enqueue(socket)
        let client = ProRelayClient(connector: connector)
        let collector = EventCollector<ProRelayEvent>()
        let stream = await client.connect(baseURL: relayBase, sessionID: "session42", role: .host, proToken: "secret-token")
        let task = collectEvents(stream, into: collector)

        let connected = await waitUntil { hasConnected(await collector.snapshot.states) }
        #expect(connected)

        let calls = connector.connectCalls
        #expect(calls.count == 1)
        #expect(calls.first?.url.absoluteString == "wss://relay.example.com/v1/relay/session42/ws?role=host")
        #expect(calls.first?.headers["Authorization"] == "Bearer secret-token")

        await client.disconnect()
        await task.value
    }

    @Test func proRelayEmptyTokenFailsFast() async {
        let connector = MockWebSocketConnector()
        let client = ProRelayClient(connector: connector)

        var events: [ProRelayEvent] = []
        let stream = await client.connect(baseURL: relayBase, sessionID: "session42", role: .viewer, proToken: "   ")
        for await event in stream {
            events.append(event)
        }

        #expect(connector.connectCalls.isEmpty, "empty token must fail before any connection attempt")
        #expect(events.states.contains(.failed("Missing Pro token")))
    }

    @Test func proRelayFrameRoundTrip() async throws {
        let hostSocket = MockWebSocketConnection()
        let viewerSocket = MockWebSocketConnection()
        // Simulate the worker: forward each sent text to the opposite peer.
        hostSocket.onSendText = { [weak viewerSocket] text in viewerSocket?.deliver(.text(text)) }
        viewerSocket.onSendText = { [weak hostSocket] text in hostSocket?.deliver(.text(text)) }

        let hostConnector = MockWebSocketConnector()
        hostConnector.enqueue(hostSocket)
        let viewerConnector = MockWebSocketConnector()
        viewerConnector.enqueue(viewerSocket)

        let host = ProRelayClient(connector: hostConnector)
        let viewer = ProRelayClient(connector: viewerConnector)
        let hostCollector = EventCollector<ProRelayEvent>()
        let viewerCollector = EventCollector<ProRelayEvent>()

        let hostStream = await host.connect(baseURL: relayBase, sessionID: "session42", role: .host, proToken: "token-host")
        let viewerStream = await viewer.connect(baseURL: relayBase, sessionID: "session42", role: .viewer, proToken: "token-viewer")
        let hostTask = collectEvents(hostStream, into: hostCollector)
        let viewerTask = collectEvents(viewerStream, into: viewerCollector)

        let bothConnected = await waitUntil {
            let hostEvents = await hostCollector.snapshot
            let viewerEvents = await viewerCollector.snapshot
            return hasConnected(hostEvents.states) && hasConnected(viewerEvents.states)
        }
        #expect(bothConnected)

        // host → viewer: hello frame.
        let hello: SyncFrame = .hello(platform: "macos", argusVersion: "0.1.0", hostName: "Studio", permission: .ro)
        try await host.send(frame: hello)
        let viewerGotHello = await waitUntil {
            await viewerCollector.snapshot.frames.contains(hello)
        }
        #expect(viewerGotHello, "viewer should decode the relayed SyncFrame")

        // viewer → host: stop_request frame.
        let stopRequest: SyncFrame = .stopRequest(pid: 4242, port: 3000)
        try await viewer.send(frame: stopRequest)
        let hostGotStop = await waitUntil {
            await hostCollector.snapshot.frames.contains(stopRequest)
        }
        #expect(hostGotStop, "host should decode the relayed SyncFrame")

        // Binary frames decode too — the relay is opaque about text vs binary.
        let errorFrame: SyncFrame = .error(code: "forbidden", message: "Nope")
        let encoded = try SyncFrame.makeEncoder().encode(errorFrame)
        viewerSocket.deliver(.data(encoded))
        let viewerGotError = await waitUntil {
            await viewerCollector.snapshot.frames.contains(errorFrame)
        }
        #expect(viewerGotError, "binary frames should decode as SyncFrame JSON")

        await host.disconnect()
        await viewer.disconnect()
        await hostTask.value
        await viewerTask.value
    }

    @Test func proRelaySendRejectsOversizedFrame() async throws {
        let socket = MockWebSocketConnection()
        let connector = MockWebSocketConnector()
        connector.enqueue(socket)
        let client = ProRelayClient(connector: connector)
        let collector = EventCollector<ProRelayEvent>()
        let stream = await client.connect(baseURL: relayBase, sessionID: "session42", role: .host, proToken: "token")
        let task = collectEvents(stream, into: collector)

        let connected = await waitUntil { hasConnected(await collector.snapshot.states) }
        #expect(connected)

        let oversized: SyncFrame = .error(code: String(repeating: "x", count: ProRelayClient.maxFrameBytes), message: "boom")
        do {
            try await client.send(frame: oversized)
            Issue.record("expected payloadTooLarge")
        } catch let RemoteEndpointError.payloadTooLarge(actual, limit) {
            #expect(limit == ProRelayClient.maxFrameBytes)
            #expect(actual > ProRelayClient.maxFrameBytes)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(socket.sentTextSnapshot.isEmpty, "oversized frame must not be sent")

        await client.disconnect()
        await task.value
    }

    @Test func proRelayDisconnectClosesWith1000() async {
        let socket = MockWebSocketConnection()
        let connector = MockWebSocketConnector()
        connector.enqueue(socket)
        let client = ProRelayClient(connector: connector)
        let collector = EventCollector<ProRelayEvent>()
        let stream = await client.connect(baseURL: relayBase, sessionID: "session42", role: .viewer, proToken: "token")
        let task = collectEvents(stream, into: collector)

        let connected = await waitUntil { hasConnected(await collector.snapshot.states) }
        #expect(connected)

        await client.disconnect()

        #expect(socket.closeCallSnapshot.contains { $0.code == 1000 && $0.reason == "client disconnect" })

        await task.value
        let states = await collector.snapshot.states
        #expect(states.contains(.disconnected), "stream should end with .disconnected")
    }

    // MARK: - Helpers

    private func makeSignalingPair() -> (
        host: SignalingClient,
        viewer: SignalingClient,
        hostSocket: MockWebSocketConnection,
        viewerSocket: MockWebSocketConnection,
        hostConnector: MockWebSocketConnector,
        viewerConnector: MockWebSocketConnector
    ) {
        let hostSocket = MockWebSocketConnection()
        let viewerSocket = MockWebSocketConnection()
        // Simulate the worker: forward each sent text to the opposite peer.
        hostSocket.onSendText = { [weak viewerSocket] text in viewerSocket?.deliver(.text(text)) }
        viewerSocket.onSendText = { [weak hostSocket] text in hostSocket?.deliver(.text(text)) }
        let hostConnector = MockWebSocketConnector()
        hostConnector.enqueue(hostSocket)
        let viewerConnector = MockWebSocketConnector()
        viewerConnector.enqueue(viewerSocket)
        return (
            SignalingClient(connector: hostConnector),
            SignalingClient(connector: viewerConnector),
            hostSocket,
            viewerSocket,
            hostConnector,
            viewerConnector
        )
    }

    private func hasConnected(_ states: [SyncConnectionState]) -> Bool {
        states.contains { state in
            if case .connected(_) = state { return true }
            return false
        }
    }

    private func waitUntil(
        timeoutMilliseconds: Int = 3000,
        _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        var elapsed = 0
        while elapsed < timeoutMilliseconds {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
        return await condition()
    }

    private func collectEvents<Element: Sendable>(
        _ stream: AsyncStream<Element>,
        into collector: EventCollector<Element>
    ) -> Task<Void, Never> {
        Task {
            for await element in stream {
                await collector.add(element)
            }
        }
    }
}

// MARK: - Event accessor helpers

private extension Array where Element == SignalingEvent {
    var states: [SyncConnectionState] {
        compactMap { event in
            if case let .stateChanged(state) = event { return state }
            return nil
        }
    }

    var messages: [SignalingMessage] {
        compactMap { event in
            if case let .message(message) = event { return message }
            return nil
        }
    }
}

private extension Array where Element == ProRelayEvent {
    var states: [SyncConnectionState] {
        compactMap { event in
            if case let .stateChanged(state) = event { return state }
            return nil
        }
    }

    var frames: [SyncFrame] {
        compactMap { event in
            if case let .frame(frame) = event { return frame }
            return nil
        }
    }
}

// MARK: - Mock transport

private enum MockTransportError: Error, Sendable {
    case connectionClosed
    case noConnectionStubbed
}

private enum MockReceiveAction {
    case deliver(RemoteWebSocketMessage)
    case fail
    case parked
}

private struct MockConnectResult {
    var connection: (any RemoteWebSocketConnection)?
    var handler: (@Sendable (URL, [String: String]) throws -> any RemoteWebSocketConnection)?
}

/// Mock WebSocket connection. `deliver(_:)` simulates an inbound frame from
/// the worker; `onSendText`/`onSendData` let tests wire two mocks together to
/// simulate the worker forwarding between peers.
///
/// All mutual exclusion uses `NSLock.withLock` (scoped locking) — plain
/// `lock()`/`unlock()` are unavailable from async contexts in recent SDKs.
private final class MockWebSocketConnection: @unchecked Sendable, RemoteWebSocketConnection {
    private let lock = NSLock()
    private var inbox: [RemoteWebSocketMessage] = []
    private var waiters: [CheckedContinuation<RemoteWebSocketMessage, any Error>] = []
    private var closed = false
    private var sentTextsStorage: [String] = []
    private var sentDataStorage: [Data] = []
    private var closeCallsStorage: [(code: Int, reason: String?)] = []

    var onSendText: (@Sendable (String) -> Void)?
    var onSendData: (@Sendable (Data) -> Void)?

    var sentTextSnapshot: [String] {
        lock.withLock { sentTextsStorage }
    }

    var sentDataSnapshot: [Data] {
        lock.withLock { sentDataStorage }
    }

    var closeCallSnapshot: [(code: Int, reason: String?)] {
        lock.withLock { closeCallsStorage }
    }

    func sendText(_ text: String) async throws {
        let handler = lock.withLock { () -> (@Sendable (String) -> Void)? in
            sentTextsStorage.append(text)
            return onSendText
        }
        handler?(text)
    }

    func sendData(_ data: Data) async throws {
        let handler = lock.withLock { () -> (@Sendable (Data) -> Void)? in
            sentDataStorage.append(data)
            return onSendData
        }
        handler?(data)
    }

    func receive() async throws -> RemoteWebSocketMessage {
        try await withCheckedThrowingContinuation { continuation in
            let action = lock.withLock { () -> MockReceiveAction in
                if !inbox.isEmpty {
                    return .deliver(inbox.removeFirst())
                }
                if closed {
                    return .fail
                }
                waiters.append(continuation)
                return .parked
            }
            switch action {
            case let .deliver(message):
                continuation.resume(returning: message)
            case .fail:
                continuation.resume(throwing: MockTransportError.connectionClosed)
            case .parked:
                break
            }
        }
    }

    func close(code: Int, reason: String?) async {
        let pending = lock.withLock { () -> [CheckedContinuation<RemoteWebSocketMessage, any Error>] in
            closeCallsStorage.append((code: code, reason: reason))
            closed = true
            let pending = waiters
            waiters = []
            return pending
        }
        // Resume outside the lock.
        for waiter in pending {
            waiter.resume(throwing: MockTransportError.connectionClosed)
        }
    }

    /// Test helper: deliver an inbound message (as if the worker forwarded it).
    func deliver(_ message: RemoteWebSocketMessage) {
        let waiter = lock.withLock { () -> CheckedContinuation<RemoteWebSocketMessage, any Error>? in
            if !waiters.isEmpty {
                return waiters.removeFirst()
            }
            inbox.append(message)
            return nil
        }
        // Resume outside the lock.
        waiter?.resume(returning: message)
    }
}

/// Mock connector: records every connect call (URL + headers) and returns
/// queued connections in order, falling back to the `onConnect` handler.
private final class MockWebSocketConnector: @unchecked Sendable, RemoteWebSocketConnector {
    private let lock = NSLock()
    private var connectCallsStorage: [(url: URL, headers: [String: String])] = []
    private var queue: [any RemoteWebSocketConnection] = []

    var onConnect: (@Sendable (URL, [String: String]) throws -> any RemoteWebSocketConnection)?

    var connectCalls: [(url: URL, headers: [String: String])] {
        lock.withLock { connectCallsStorage }
    }

    func enqueue(_ connection: any RemoteWebSocketConnection) {
        lock.withLock { queue.append(connection) }
    }

    func connect(url: URL, headers: [String: String]) async throws -> any RemoteWebSocketConnection {
        let result = lock.withLock { () -> MockConnectResult in
            connectCallsStorage.append((url: url, headers: headers))
            if !queue.isEmpty {
                return MockConnectResult(connection: queue.removeFirst(), handler: nil)
            }
            return MockConnectResult(connection: nil, handler: onConnect)
        }
        if let connection = result.connection {
            return connection
        }
        guard let handler = result.handler else {
            throw MockTransportError.noConnectionStubbed
        }
        return try handler(url, headers)
    }
}

/// Actor-isolated event sink for AsyncStream assertions.
private actor EventCollector<Element: Sendable> {
    private var storage: [Element] = []

    func add(_ element: Element) {
        storage.append(element)
    }

    var snapshot: [Element] {
        storage
    }
}
