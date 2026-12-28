#if os(macOS)
import Foundation

/// Objective-C XPC mirror of `macos/ArgusHelper/HelperProtocol.swift`.
/// Keep strictly read-only telemetry methods matching `HelperConstants`.
@objc protocol ArgusHelperXPCProtocol {
    func protocolVersion(reply: @escaping (Int) -> Void)
    func readHardwareSensors(reply: @escaping ([String: Double]) -> Void)
}

/// Optional user-space XPC client seam for `ArgusHelper` (`SMAppService.daemon`).
/// Always degrades gracefully to `nil` when the privileged helper is not installed.
public actor HelperSensorClient {
    public static let defaultMachServiceName = "com.example.argus.helper"
    public static let expectedProtocolVersion = 1

    private let machServiceName: String

    public init(machServiceName: String = defaultMachServiceName) {
        self.machServiceName = machServiceName
    }

    /// Queries elevated read-only hardware sensors if the helper is installed
    /// and matches `expectedProtocolVersion`; otherwise returns `nil`.
    public func readHardwareSensors(timeout: Duration = .seconds(2)) async -> [String: Double]? {
        let connection = NSXPCConnection(machServiceName: machServiceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: ArgusHelperXPCProtocol.self)
        connection.resume()
        defer { connection.invalidate() }

        guard let version = await queryVersion(over: connection, timeout: timeout),
              version == Self.expectedProtocolVersion else {
            return nil
        }
        return await querySensors(over: connection, timeout: timeout)
    }

    private func queryVersion(over connection: NSXPCConnection, timeout: Duration) async -> Int? {
        let gate = XPCResumeGate()
        return await withCheckedContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                if gate.tryClaim() {
                    continuation.resume(returning: nil)
                }
            } as? ArgusHelperXPCProtocol
            guard let proxy else {
                if gate.tryClaim() {
                    continuation.resume(returning: nil)
                }
                return
            }
            proxy.protocolVersion { version in
                if gate.tryClaim() {
                    continuation.resume(returning: version)
                }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if gate.tryClaim() {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func querySensors(over connection: NSXPCConnection, timeout: Duration) async -> [String: Double]? {
        let gate = XPCResumeGate()
        return await withCheckedContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                if gate.tryClaim() {
                    continuation.resume(returning: nil)
                }
            } as? ArgusHelperXPCProtocol
            guard let proxy else {
                if gate.tryClaim() {
                    continuation.resume(returning: nil)
                }
                return
            }
            proxy.readHardwareSensors { readings in
                if gate.tryClaim() {
                    continuation.resume(returning: readings)
                }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if gate.tryClaim() {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

private final class XPCResumeGate: @unchecked Sendable {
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
