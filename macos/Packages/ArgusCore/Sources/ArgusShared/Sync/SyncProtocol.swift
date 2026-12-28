import Foundation

/// Canonical constants for the `sync-v1` protocol (`shared/specs/sync-protocol-v1.md`).
public enum SyncConstants {
    public static let protocolVersion: Int = 1
    public static let defaultPort: UInt16 = 48291
    public static let bonjourServiceType: String = "_argus._tcp"
    public static let webSocketPath: String = "/argus/v1"
}

/// Permission scope granted to a paired viewer (`ro` by default).
public enum SyncPermission: String, Sendable, Equatable, Codable {
    case ro
    case rw
}

/// Compact JSON payload encoded into the host pairing QR code.
public struct PairingPayload: Sendable, Equatable, Codable {
    public var v: Int
    public var hosts: [String]
    public var port: UInt16
    public var fp: String
    public var tok: String
    public var perm: SyncPermission
    public var name: String?

    public init(
        v: Int = SyncConstants.protocolVersion,
        hosts: [String],
        port: UInt16 = SyncConstants.defaultPort,
        fp: String,
        tok: String,
        perm: SyncPermission = .ro,
        name: String? = nil
    ) {
        self.v = v
        self.hosts = hosts
        self.port = port
        self.fp = fp.lowercased()
        self.tok = tok
        self.perm = perm
        self.name = name
    }

    public func encodeCompactJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        return String(decoding: data, as: UTF8.self)
    }

    public static func decode(from jsonString: String) throws -> PairingPayload {
        let trimmed = jsonString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else {
            throw SyncProtocolError.invalidEncoding
        }
        let payload = try JSONDecoder().decode(PairingPayload.self, from: data)
        guard payload.v == SyncConstants.protocolVersion else {
            throw SyncProtocolError.unsupportedVersion(payload.v)
        }
        guard !payload.hosts.isEmpty else {
            throw SyncProtocolError.missingHosts
        }
        return payload
    }
}

/// Metadata stored locally by a viewer for a paired host.
/// Bearer tokens are stored separately in Keychain — never inside this struct.
public struct PairedHost: Identifiable, Sendable, Equatable, Codable {
    public var id: UUID
    public var name: String
    public var hosts: [String]
    public var port: UInt16
    public var fingerprint: String
    public var permission: SyncPermission

    public init(
        id: UUID = UUID(),
        name: String,
        hosts: [String],
        port: UInt16 = SyncConstants.defaultPort,
        fingerprint: String,
        permission: SyncPermission = .ro
    ) {
        self.id = id
        self.name = name
        self.hosts = hosts
        self.port = port
        self.fingerprint = fingerprint.lowercased()
        self.permission = permission
    }

    public init(payload: PairingPayload, id: UUID = UUID(), fallbackName: String? = nil) {
        self.id = id
        self.name = payload.name ?? fallbackName ?? payload.hosts.first ?? "Argus Host"
        self.hosts = payload.hosts
        self.port = payload.port
        self.fingerprint = payload.fp.lowercased()
        self.permission = payload.perm
    }
}

public enum SyncProtocolError: Error, Sendable, Equatable {
    case invalidEncoding
    case unsupportedVersion(Int)
    case missingHosts
    case unknownFrameType(String)
    case missingField(String)
}

/// Flat JSON envelope matching `shared/specs/sync-protocol-v1.md` §6.
public enum SyncFrame: Sendable, Equatable, Codable {
    case hello(platform: String, argusVersion: String, hostName: String?, permission: SyncPermission)
    case snapshot(SystemSnapshot)
    case portsList([PortEntry])
    case stopRequest(pid: Int32, port: UInt16)
    case stopResult(ok: Bool, pid: Int32, reason: String?)
    case error(code: String, message: String)

    private enum FrameType: String, Codable {
        case hello
        case snapshot
        case portsList = "ports_list"
        case stopRequest = "stop_request"
        case stopResult = "stop_result"
        case error
    }

    private enum CodingKeys: String, CodingKey {
        case v
        case type
        case ts
        case platform
        case argusVersion = "argus_version"
        case hostName = "host_name"
        case permission
        case snapshot
        case ports
        case pid
        case port
        case ok
        case reason
        case code
        case message
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(SyncConstants.protocolVersion, forKey: .v)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        try container.encode(nowMs, forKey: .ts)

        switch self {
        case let .hello(platform, argusVersion, hostName, permission):
            try container.encode(FrameType.hello, forKey: .type)
            try container.encode(platform, forKey: .platform)
            try container.encode(argusVersion, forKey: .argusVersion)
            try container.encodeIfPresent(hostName, forKey: .hostName)
            try container.encode(permission, forKey: .permission)

        case let .snapshot(snapshot):
            try container.encode(FrameType.snapshot, forKey: .type)
            try container.encode(snapshot, forKey: .snapshot)

        case let .portsList(ports):
            try container.encode(FrameType.portsList, forKey: .type)
            try container.encode(ports, forKey: .ports)

        case let .stopRequest(pid, port):
            try container.encode(FrameType.stopRequest, forKey: .type)
            try container.encode(pid, forKey: .pid)
            try container.encode(port, forKey: .port)

        case let .stopResult(ok, pid, reason):
            try container.encode(FrameType.stopResult, forKey: .type)
            try container.encode(ok, forKey: .ok)
            try container.encode(pid, forKey: .pid)
            try container.encodeIfPresent(reason, forKey: .reason)

        case let .error(code, message):
            try container.encode(FrameType.error, forKey: .type)
            try container.encode(code, forKey: .code)
            try container.encode(message, forKey: .message)
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .v)
        guard version == SyncConstants.protocolVersion else {
            throw SyncProtocolError.unsupportedVersion(version)
        }
        let type = try container.decode(FrameType.self, forKey: .type)

        switch type {
        case .hello:
            let platform = try container.decode(String.self, forKey: .platform)
            let argusVersion = try container.decode(String.self, forKey: .argusVersion)
            let hostName = try container.decodeIfPresent(String.self, forKey: .hostName)
            let permission = try container.decodeIfPresent(SyncPermission.self, forKey: .permission) ?? .ro
            self = .hello(
                platform: platform,
                argusVersion: argusVersion,
                hostName: hostName,
                permission: permission
            )

        case .snapshot:
            let snapshot = try container.decode(SystemSnapshot.self, forKey: .snapshot)
            self = .snapshot(snapshot)

        case .portsList:
            let ports = try container.decode([PortEntry].self, forKey: .ports)
            self = .portsList(ports)

        case .stopRequest:
            let pid = try container.decode(Int32.self, forKey: .pid)
            let port = try container.decode(UInt16.self, forKey: .port)
            self = .stopRequest(pid: pid, port: port)

        case .stopResult:
            let ok = try container.decode(Bool.self, forKey: .ok)
            let pid = try container.decode(Int32.self, forKey: .pid)
            let reason = try container.decodeIfPresent(String.self, forKey: .reason)
            self = .stopResult(ok: ok, pid: pid, reason: reason)

        case .error:
            let code = try container.decode(String.self, forKey: .code)
            let message = try container.decode(String.self, forKey: .message)
            self = .error(code: code, message: message)
        }
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
