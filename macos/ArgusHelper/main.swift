import Foundation
import Security

// ArgusHelper — minimal SMAppService privileged daemon: serves the read-only
// sensor allowlist over XPC. Runs as root; deliberately nothing else.

final class HelperService: NSObject, HelperProtocol {
    func protocolVersion(reply: @escaping (Int) -> Void) {
        reply(HelperConstants.currentProtocolVersion)
    }

    func readHardwareSensors(reply: @escaping ([String: Double]) -> Void) {
        // Read-only telemetry allowlist only — no writes, no command execution,
        // no process control. Populate channels proven to require root (ADR-002).
        reply([:])
    }
}

final class HelperDelegate: NSObject, NSXPCListenerDelegate {
    private static let allowedClientRequirementString =
        "anchor apple generic and identifier \"com.example.argus\""

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        guard Self.isAuthorizedClient(pid: newConnection.processIdentifier) else {
            return false
        }
        newConnection.exportedInterface = NSXPCInterface(with: HelperProtocol.self)
        newConnection.exportedObject = HelperService()
        newConnection.resume()
        return true
    }

    /// Validates the connecting process's code signature via Security.framework.
    /// In release builds, pin `and certificate leaf[subject.OU] = "<TEAM_ID>"`
    /// inside `allowedClientRequirementString` before shipping `SMAppService.daemon`.
    private static func isAuthorizedClient(pid: pid_t) -> Bool {
        #if DEBUG
        // Allow ad-hoc local development builds to connect while testing XPC.
        // Release builds MUST pass strict signature validation below.
        var debugCode: SecCode?
        let debugAttrs = [kSecGuestAttributePid as String: pid] as CFDictionary
        return SecCodeCopyGuestWithAttributes(nil, debugAttrs, [], &debugCode) == errSecSuccess
        #else
        var guestCode: SecCode?
        let attrs = [kSecGuestAttributePid as String: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &guestCode) == errSecSuccess,
              let code = guestCode else {
            return false
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(allowedClientRequirementString as CFString, [], &requirement) == errSecSuccess,
              let req = requirement else {
            return false
        }
        return SecCodeCheckValidity(code, [], req) == errSecSuccess
        #endif
    }
}

let listener = NSXPCListener(machServiceName: HelperConstants.machServiceName)
let delegate = HelperDelegate()
listener.delegate = delegate
listener.resume()
RunLoop.main.run() // Block forever serving XPC requests.
