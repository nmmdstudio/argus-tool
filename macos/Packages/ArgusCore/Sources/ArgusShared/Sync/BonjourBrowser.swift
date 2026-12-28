import Foundation
import Network

/// An Argus desktop host discovered on the local network via Bonjour (`_argus._tcp`).
public struct DiscoveredHost: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let platform: String?
    public let fingerprintPrefix: String?

    public init(id: String, name: String, platform: String? = nil, fingerprintPrefix: String? = nil) {
        self.id = id
        self.name = name
        self.platform = platform
        self.fingerprintPrefix = fingerprintPrefix
    }
}

/// Discovers Argus hosts advertising `_argus._tcp` on the local network.
public actor BonjourHostBrowser {
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "argus.bonjour.browser")

    public init() {}

    public func browse() -> AsyncStream<[DiscoveredHost]> {
        stop()

        return AsyncStream { continuation in
            let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
                type: SyncConstants.bonjourServiceType,
                domain: nil
            )
            let parameters = NWParameters()
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: descriptor, using: parameters)
            self.browser = browser

            browser.browseResultsChangedHandler = { results, _ in
                let hosts = results.compactMap { result -> DiscoveredHost? in
                    guard case let .service(name, _, _, _) = result.endpoint else {
                        return nil
                    }
                    var displayName = name
                    var platform: String?
                    var fp: String?
                    if case let .bonjour(txt) = result.metadata {
                        if let nm = txt["nm"], !nm.isEmpty {
                            displayName = nm
                        }
                        platform = txt["plat"]
                        fp = txt["fp"]
                    }
                    return DiscoveredHost(
                        id: name,
                        name: displayName,
                        platform: platform,
                        fingerprintPrefix: fp
                    )
                }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                continuation.yield(hosts)
            }

            browser.stateUpdateHandler = { state in
                if case .cancelled = state {
                    continuation.finish()
                }
            }

            browser.start(queue: queue)

            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                Task { await self.stop() }
            }
        }
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }
}
