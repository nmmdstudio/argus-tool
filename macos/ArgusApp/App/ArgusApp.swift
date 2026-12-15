import SwiftUI

/// Argus — single binary for the menu-bar agent and the dashboard (ADR-001).
///
/// TODO(M2): Own the runtime here:
///  - start the CollectorBus (1s cadence) + MetricsStore flush timer at launch
///  - install StatusBarController (NSStatusItem) and keep it alive for the
///    app's lifetime
///  - toggle NSApp.activationPolicy: .accessory while the dashboard is closed,
///    .regular while it is open
///  - Launch at Login via SMAppService.mainApp
/// TODO(M4): Settings scene — active-device ping opt-out, units, dashboard
/// preferences (ROADMAP M4).
@main
struct ArgusApp: App {
    var body: some Scene {
        WindowGroup("Argus Dashboard") {
            DashboardView()
        }
        .defaultSize(width: 1200, height: 800)
        // TODO(M4): Settings { ... } scene with the active-device ping opt-out.
    }
}
