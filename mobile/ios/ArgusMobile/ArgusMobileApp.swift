import SwiftUI

/// Argus iOS companion: a viewer that pairs to desktop hosts and renders their live telemetry.
/// It never collects metrics from the phone itself.
@main
struct ArgusMobileApp: App {
    @State private var hostStore = HostStore()

    var body: some Scene {
        WindowGroup {
            FleetView(hostStore: hostStore)
        }
    }
}
