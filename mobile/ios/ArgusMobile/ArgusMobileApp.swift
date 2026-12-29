import SwiftUI

/// Argus iOS companion: a viewer that pairs to desktop hosts and renders their live telemetry.
/// It never collects metrics from the phone itself.
///
/// Layout (SYSTEM.md §3.3): four tabs — Fleet, AI, Alerts, Settings. Host detail is a pushed
/// screen inside the Fleet tab, not a tab of its own.
@main
struct ArgusMobileApp: App {
    @State private var hostStore = HostStore()

    var body: some Scene {
        WindowGroup {
            TabView {
                NavigationStack {
                    FleetView(hostStore: hostStore)
                }
                .tabItem {
                    Label("Fleet", systemImage: "server.rack")
                }

                NavigationStack {
                    LocalAITabView()
                }
                .tabItem {
                    Label("AI", systemImage: "cpu")
                }

                NavigationStack {
                    AlertsTabView()
                }
                .tabItem {
                    Label("Alerts", systemImage: "bell")
                }

                NavigationStack {
                    SettingsTabView(hostStore: hostStore)
                }
                .tabItem {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
    }
}

// MARK: - AI tab

/// Local AI engine metrics are streamed by a paired host; until one is, the tab is a native
/// empty state rather than placeholder cards.
private struct LocalAITabView: View {
    var body: some View {
        ContentUnavailableView {
            Label("Local AI", systemImage: "cpu")
        } description: {
            Text("Local AI engine metrics appear here when streamed by a paired host.")
        }
        .navigationTitle("AI")
    }
}

// MARK: - Alerts tab

private struct AlertsTabView: View {
    var body: some View {
        ContentUnavailableView {
            Label("Alerts", systemImage: "bell")
        } description: {
            Text("No active alerts.")
        }
        .navigationTitle("Alerts")
    }
}

// MARK: - Settings tab

/// Data density preference (SYSTEM.md §6). Stored as its raw string so `@AppStorage`
/// needs no custom coding.
private enum DataDensity: String, CaseIterable, Identifiable {
    case calm
    case dense

    var id: Self { self }

    var label: String {
        switch self {
        case .calm: "Calm"
        case .dense: "Dense"
        }
    }
}

private struct SettingsTabView: View {
    let hostStore: HostStore

    @AppStorage("argus_ui_density") private var densityRawValue: String = DataDensity.calm.rawValue

    private var density: Binding<DataDensity> {
        Binding(
            get: { DataDensity(rawValue: densityRawValue) ?? .calm },
            set: { densityRawValue = $0.rawValue }
        )
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    var body: some View {
        Form {
            Section {
                Picker("Data Density", selection: density) {
                    ForEach(DataDensity.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Appearance")
            } footer: {
                Text("Calm is the default. Dense tightens rows and shows more columns.")
            }

            Section("Pairing") {
                LabeledContent("Paired Macs") {
                    Text(verbatim: "\(hostStore.hosts.count)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Text("Argus is offline-first. Telemetry stays on your Mac and your local network — nothing leaves your devices unless you opt in.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Privacy")
            }

            Section {
                LabeledContent("Version") {
                    Text(appVersion)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Settings")
    }
}
