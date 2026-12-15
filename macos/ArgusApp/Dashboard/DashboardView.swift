import SwiftUI

/// The 1200×800 main dashboard window: historical charts, hardware breakdown,
/// developer toolkit, exports, and settings (ROADMAP M4).
struct DashboardView: View {
    var body: some View {
        // TODO(M4): real layout — sidebar sections:
        //  - Overview: Swift Charts history with a 1h/24h/7d/30d range picker (import Charts)
        //  - Hardware: CPU / GPU / NPU / thermal breakdown cards
        //  - Ports: searchable port-to-project table (PortMonitor) with safe stop controls (M3)
        //  - Updates: Homebrew outdated tab (HomebrewChecker)
        //  - Export: CSV/JSON via MetricsExporter + NSSavePanel
        //  - Fleet: multi-machine overview once Host Mode lands (M7)
        ContentUnavailableView(
            "Dashboard",
            systemImage: "chart.xyaxis.line",
            description: Text("Placeholder — ships in M4.")
        )
    }
}

#Preview {
    DashboardView()
}
