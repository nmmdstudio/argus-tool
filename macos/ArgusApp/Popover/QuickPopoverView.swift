import SwiftUI

/// The 360×560 quick-glance popover anchored to the menu-bar icon.
///
/// TODO(M2): Fill in real content:
///  - live sparklines (CPU/RAM/Net/Temp) fed by CollectorBus snapshots
///  - top telemetry cards + a Settings shortcut
///  - popover mechanics (NSPopover + NSHostingController) live in
///    StatusBarController, not here — keep this view pure SwiftUI
/// TODO(M3): port list with project labels + stop controls (safe-kill guards
/// are enforced by PortMonitor, never by the view).
struct QuickPopoverView: View {
    var body: some View {
        VStack(spacing: 12) {
            Label("Argus", systemImage: "gauge")
                .font(.headline)
            // TODO(M2): replace the placeholder with live cards + sparklines.
            Text("Quick-glance popover — placeholder (M2)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(width: 360, height: 560)
    }
}

#Preview {
    QuickPopoverView()
}
