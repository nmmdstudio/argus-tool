#if os(macOS)
import ArgusShared
import CryptoKit
import Foundation
import Network
import Security

public enum HostSyncServerError: Error, Sendable {
    case identityGenerationFailed(String)
    case pkcs12ImportFailed(OSStatus)
    case missingIdentityInPKCS12
    case listenerFailed(String)
    case invalidPort(UInt16)
}

/// Embedded TLS WebSocket server implementing `sync-v1` Host Mode (`wss://<host>:48291/argus/v1`).
public actor HostSyncServer {
    private let requestedPort: UInt16
    private let storageDirectory: URL
    private let hostDisplayName: String
    private let portMonitor: PortMonitor
    private let listenerQueue = DispatchQueue(label: "argus.sync.host")

    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var currentFingerprint: String = ""
    private var currentToken: String = ""
    private var allowRemoteStop: Bool = false
    private var actualPort: UInt16 = 0
    private var cachedCandidateHosts: [String] = []

    public init(
        port: UInt16 = SyncConstants.defaultPort,
        storageDirectory: URL? = nil,
        hostDisplayName: String? = nil,
        portMonitor: PortMonitor = PortMonitor()
    ) {
        self.requestedPort = port
        if let storageDirectory {
            self.storageDirectory = storageDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.storageDirectory = appSupport.appendingPathComponent("Argus", isDirectory: true)
        }
        self.hostDisplayName = hostDisplayName ?? Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        self.portMonitor = portMonitor
    }

    public var isRunning: Bool {
        listener != nil
    }

    public var listeningPort: UInt16 {
        actualPort > 0 ? actualPort : requestedPort
    }

    public var connectedClientCount: Int {
        activeConnections.count
    }

    public var candidateHosts: [String] {
        cachedCandidateHosts.isEmpty ? NetworkAddressDetector.candidateHostAddresses() : cachedCandidateHosts
    }

    public func setAllowRemoteStop(_ allowed: Bool) {
        allowRemoteStop = allowed
    }

    /// Starts the TLS WebSocket listener and advertises `_argus._tcp` via Bonjour.
    public func start(advertiseBonjour: Bool = true, candidateHostsOverride: [String]? = nil) async throws {
        if listener != nil {
            return
        }

        let (identity, certificate) = try Self.loadOrCreateIdentity(in: storageDirectory)
        let fingerprint = TLSIdentitySupport.sha256Hex(of: certificate)
        let token = try Self.loadOrCreateToken(in: storageDirectory)
        let hosts = candidateHostsOverride ?? NetworkAddressDetector.candidateHostAddresses()

        self.currentFingerprint = fingerprint
        self.currentToken = token
        self.cachedCandidateHosts = hosts

        let tlsOptions = NWProtocolTLS.Options()
        guard let secIdentity = sec_identity_create(identity) else {
            throw HostSyncServerError.missingIdentityInPKCS12
        }
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        let expectedToken = token
        wsOptions.setClientRequestHandler(listenerQueue) { _, headers in
            var providedAuth: String?
            for (name, value) in headers where name.lowercased() == "authorization" {
                providedAuth = value
                break
            }
            guard let providedAuth, providedAuth.hasPrefix("Bearer ") else {
                return .init(status: .reject, subprotocol: nil, additionalHeaders: nil)
            }
            let suppliedToken = String(providedAuth.dropFirst("Bearer ".count))
            guard TLSIdentitySupport.constantTimeEqual(suppliedToken, expectedToken) else {
                return .init(status: .reject, subprotocol: nil, additionalHeaders: nil)
            }
            return .init(status: .accept, subprotocol: nil, additionalHeaders: nil)
        }

        let parameters = NWParameters(tls: tlsOptions)
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        parameters.includePeerToPeer = true
        parameters.allowLocalEndpointReuse = true

        let newListener: NWListener
        if requestedPort == 0 {
            newListener = try NWListener(using: parameters, on: .any)
        } else {
            guard let nwPort = NWEndpoint.Port(rawValue: requestedPort) else {
                throw HostSyncServerError.invalidPort(requestedPort)
            }
            newListener = try NWListener(using: parameters, on: nwPort)
        }

        if advertiseBonjour {
            let shortFP = String(fingerprint.prefix(16))
            let sanitizedName = String(hostDisplayName.prefix(48))
            var txt = NWTXTRecord()
            txt["v"] = "\(SyncConstants.protocolVersion)"
            txt["plat"] = "macos"
            txt["nm"] = sanitizedName
            txt["fp"] = shortFP
            newListener.service = NWListener.Service(
                name: sanitizedName,
                type: SyncConstants.bonjourServiceType,
                domain: nil,
                txtRecord: txt
            )
        }

        self.listener = newListener

        newListener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            Task { await self.acceptConnection(connection) }
        }

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let gate = ServerStartGate()
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.tryClaim() {
                        continuation.resume(returning: newListener.port?.rawValue ?? self.requestedPort)
                    }
                case let .failed(error):
                    if gate.tryClaim() {
                        continuation.resume(throwing: HostSyncServerError.listenerFailed(error.localizedDescription))
                    }
                case .cancelled:
                    if gate.tryClaim() {
                        continuation.resume(throwing: HostSyncServerError.listenerFailed("Listener cancelled"))
                    }
                default:
                    break
                }
            }
            newListener.start(queue: listenerQueue)
        }

        self.actualPort = boundPort
    }

    public func stop() {
        for connection in activeConnections.values {
            connection.cancel()
        }
        activeConnections.removeAll()
        listener?.cancel()
        listener = nil
        actualPort = 0
    }

    public func pairingPayload() -> PairingPayload? {
        guard !currentFingerprint.isEmpty, !currentToken.isEmpty else {
            return nil
        }
        let hosts = candidateHosts
        return PairingPayload(
            v: SyncConstants.protocolVersion,
            hosts: hosts.isEmpty ? ["127.0.0.1"] : hosts,
            port: listeningPort,
            fp: currentFingerprint,
            tok: currentToken,
            perm: allowRemoteStop ? .rw : .ro,
            name: hostDisplayName
        )
    }

    public func broadcast(snapshot: SystemSnapshot) {
        guard !activeConnections.isEmpty else { return }
        broadcast(frame: .snapshot(snapshot))
    }

    public func broadcast(ports: [PortEntry]) {
        guard !activeConnections.isEmpty else { return }
        broadcast(frame: .portsList(ports))
    }

    private func broadcast(frame: SyncFrame) {
        guard let data = try? SyncFrame.makeEncoder().encode(frame) else { return }
        for connection in activeConnections.values {
            sendData(data, over: connection)
        }
    }

    private func acceptConnection(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        activeConnections[id] = connection

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                Task { await self.handleReadyConnection(connection) }
            case .failed, .cancelled:
                Task { await self.removeConnection(id: id) }
            default:
                break
            }
        }
        connection.start(queue: listenerQueue)
    }

    private func handleReadyConnection(_ connection: NWConnection) {
        let hello = SyncFrame.hello(
            platform: "macos",
            argusVersion: "0.1.0",
            hostName: hostDisplayName,
            permission: allowRemoteStop ? .rw : .ro
        )
        if let data = try? SyncFrame.makeEncoder().encode(hello) {
            sendData(data, over: connection)
        }
        receiveLoop(for: connection)
    }

    private func removeConnection(id: ObjectIdentifier) {
        activeConnections.removeValue(forKey: id)
    }

    private func receiveLoop(for connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connection.receiveMessage { [weak self] content, context, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                Task { await self.removeConnection(id: id) }
                return
            }
            let wsMetadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if wsMetadata?.opcode == .close {
                connection.cancel()
                Task { await self.removeConnection(id: id) }
                return
            }
            if let content, !content.isEmpty {
                Task { await self.handleIncomingMessage(content, from: connection) }
            }
            // Control frames (e.g. WebSocket ping/pong) arrive with nil content and
            // isComplete == true — only treat nil+isComplete as EOF when there is no
            // WebSocket metadata attached.
            let isRawEOF = content == nil && isComplete && wsMetadata == nil
            if !isRawEOF {
                Task { await self.receiveLoop(for: connection) }
            } else {
                connection.cancel()
                Task { await self.removeConnection(id: id) }
            }
        }
    }

    private func handleIncomingMessage(_ data: Data, from connection: NWConnection) {
        guard let frame = try? SyncFrame.makeDecoder().decode(SyncFrame.self, from: data) else {
            return
        }
        switch frame {
        case let .stopRequest(pid, _):
            guard allowRemoteStop else {
                sendFrame(.stopResult(ok: false, pid: pid, reason: "Read-only pairing"), over: connection)
                return
            }
            let matchingName = portMonitor.listeningPorts().first(where: { $0.pid == pid })?.processName ?? "pid-\(pid)"
            do {
                try portMonitor.terminate(pid: pid, processName: matchingName, allowConfirmedSystem: false)
                sendFrame(.stopResult(ok: true, pid: pid, reason: nil), over: connection)
            } catch let error as PortMonitor.TerminationError {
                let reason = switch error {
                case let .blocked(msg): msg
                case let .confirmationRequired(msg): "Requires confirmation on host: \(msg)"
                case let .signalFailed(code): "SIGTERM failed (errno \(code))"
                }
                sendFrame(.stopResult(ok: false, pid: pid, reason: reason), over: connection)
            } catch {
                sendFrame(.stopResult(ok: false, pid: pid, reason: error.localizedDescription), over: connection)
            }

        case .hello, .snapshot, .portsList, .stopResult, .error:
            break
        }
    }

    private func sendFrame(_ frame: SyncFrame, over connection: NWConnection) {
        guard let data = try? SyncFrame.makeEncoder().encode(frame) else { return }
        sendData(data, over: connection)
    }

    private func sendData(_ data: Data, over connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "syncFrame", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private static func loadOrCreateToken(in directory: URL) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let tokenURL = directory.appendingPathComponent("host-token")
        if let existing = try? String(contentsOf: tokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count >= 32 {
            return existing
        }
        let token = generateToken()
        try token.write(to: tokenURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
        return token
    }

    /// Generates and persists a fresh bearer token (revoking prior pairings on next restart or reconnect).
    public func rotateToken() throws -> PairingPayload? {
        let fm = FileManager.default
        try fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let tokenURL = storageDirectory.appendingPathComponent("host-token")
        let token = Self.generateToken()
        try token.write(to: tokenURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
        currentToken = token
        for connection in activeConnections.values {
            connection.cancel()
        }
        activeConnections.removeAll()
        return pairingPayload()
    }

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func loadOrCreateIdentity(in directory: URL) throws -> (SecIdentity, SecCertificate) {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let p12URL = directory.appendingPathComponent("host-identity.p12")
        let passphrase = "argus-local-identity"

        if !fm.fileExists(atPath: p12URL.path) {
            try generatePKCS12Identity(at: p12URL, passphrase: passphrase, tempDirectory: directory)
        }

        let p12Data = try Data(contentsOf: p12URL)
        return try importPKCS12Identity(data: p12Data, passphrase: passphrase)
    }

    private static func generatePKCS12Identity(
        at p12URL: URL,
        passphrase: String,
        tempDirectory: URL
    ) throws {
        let keyURL = tempDirectory.appendingPathComponent("tmp-\(UUID().uuidString).key.pem")
        let certURL = tempDirectory.appendingPathComponent("tmp-\(UUID().uuidString).cert.pem")
        defer {
            try? FileManager.default.removeItem(at: keyURL)
            try? FileManager.default.removeItem(at: certURL)
        }

        try runOpenSSL([
            "req", "-x509",
            "-newkey", "rsa:2048",
            "-nodes",
            "-keyout", keyURL.path,
            "-out", certURL.path,
            "-days", "3650",
            "-subj", "/CN=argus-host",
        ])

        try runOpenSSL([
            "pkcs12", "-export",
            "-out", p12URL.path,
            "-inkey", keyURL.path,
            "-in", certURL.path,
            "-passout", "pass:\(passphrase)",
        ])

        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12URL.path)
    }

    private static func runOpenSSL(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = Pipe()
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(decoding: errData, as: UTF8.self)
            throw HostSyncServerError.identityGenerationFailed(errText)
        }
    }

    private static func importPKCS12Identity(data: Data, passphrase: String) throws -> (SecIdentity, SecCertificate) {
        var rawItems: CFArray?
        var options: [String: Any] = [
            kSecImportExportPassphrase as String: passphrase,
        ]
        if #available(macOS 15.0, *) {
            options[kSecImportToMemoryOnly as String] = true
        }
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &rawItems)
        guard status == errSecSuccess else {
            throw HostSyncServerError.pkcs12ImportFailed(status)
        }
        guard
            let items = rawItems as? [[String: Any]],
            let first = items.first,
            let identityRef = first[kSecImportItemIdentity as String]
        else {
            throw HostSyncServerError.missingIdentityInPKCS12
        }
        let identity = identityRef as! SecIdentity
        var certRef: SecCertificate?
        let certStatus = SecIdentityCopyCertificate(identity, &certRef)
        guard certStatus == errSecSuccess, let certificate = certRef else {
            throw HostSyncServerError.missingIdentityInPKCS12
        }
        return (identity, certificate)
    }
}

private final class ServerStartGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func tryClaim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
#endif
