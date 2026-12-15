import Foundation

// ArgusHelper — minimal SMAppService privileged daemon: serves the read-only
// sensor allowlist over XPC. Runs as root; deliberately nothing else.

final class HelperService: NSObject, HelperProtocol {
    func protocolVersion(reply: @escaping (Int) -> Void) {
        reply(HelperConstants.currentProtocolVersion)
    }

    func readHardwareSensors(reply: @escaping ([String: Double]) -> Void) {
        // TODO(M4): IOReport / IOHIDEventSystem / SMC reads that the ADR-002 spike
        // proved need root. Keep strictly to the allowlist — no writes, no command
        // execution, no process control from this daemon.
        reply([:])
    }
}

final class HelperDelegate: NSObject, NSXPCListenerDelegate {
    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        // TODO(M4): REQUIRE the client's code signature before accepting:
        //  - verify the audit token against ArgusApp's Team ID and signing identity
        //    (SecCodeCopyGuestWithAttributes + SecCodeCheckValidity)
        //  - reject everything else, always — this daemon runs as root
        newConnection.exportedInterface = NSXPCInterface(with: HelperProtocol.self)
        newConnection.exportedObject = HelperService()
        newConnection.resume()
        return true
    }
}

// TODO(M4): SMAppService.daemon registration is driven by ArgusApp
// (SMAppService.register); the daemon itself only needs to answer XPC.

let listener = NSXPCListener(machServiceName: HelperConstants.machServiceName)
let delegate = HelperDelegate()
listener.delegate = delegate
listener.resume()
RunLoop.main.run() // Block forever serving XPC requests.
