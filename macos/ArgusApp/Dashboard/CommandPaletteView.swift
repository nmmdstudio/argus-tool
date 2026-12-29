import ArgusCore
import SwiftUI

/// `⌘K` command palette (SYSTEM.md §4): search input, grouped results, key
/// hints. Runs navigation, toggles, and export commands from one place.
struct CommandPaletteView: View {
    @Bindable var runtime: AppRuntime
    let onSelectSection: (DashboardView.SidebarSection) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""
    @State private var selectedID: String?
    @FocusState private var searchFocused: Bool

    private struct Command: Identifiable {
        let id: String
        let title: String
        let group: String
        let symbol: String
        let perform: () -> Void
    }

    private let groupOrder = ["Go to", "Toggle", "Export"]

    private var allCommands: [Command] {
        var commands = DashboardView.SidebarSection.allCases.map { section in
            Command(
                id: "goto-\(section.rawValue)",
                title: "Go to \(section.rawValue)",
                group: "Go to",
                symbol: section.symbol,
                perform: { onSelectSection(section) }
            )
        }
        commands.append(
            Command(
                id: "toggle-host",
                title: runtime.isHostModeEnabled ? "Disable Host Mode" : "Enable Host Mode",
                group: "Toggle",
                symbol: "antenna.radiowaves.left.and.right",
                perform: { runtime.setHostMode(enabled: !runtime.isHostModeEnabled) }
            )
        )
        commands.append(
            Command(
                id: "toggle-density",
                title: runtime.dataDensity == .calm ? "Switch to Dense Layout" : "Switch to Calm Layout",
                group: "Toggle",
                symbol: "rectangle.compress.vertical",
                perform: { runtime.setDataDensity(runtime.dataDensity == .calm ? .dense : .calm) }
            )
        )
        commands.append(contentsOf: [
            Command(
                id: "export-csv-1h",
                title: "Export Raw CSV (1 h)",
                group: "Export",
                symbol: "square.and.arrow.up",
                perform: { runtime.exportMetrics(tier: .raw, format: .csv, window: .oneHour) }
            ),
            Command(
                id: "export-json-1h",
                title: "Export Raw JSON (1 h)",
                group: "Export",
                symbol: "square.and.arrow.up",
                perform: { runtime.exportMetrics(tier: .raw, format: .json, window: .oneHour) }
            ),
            Command(
                id: "export-csv-24h",
                title: "Export 24 h CSV",
                group: "Export",
                symbol: "square.and.arrow.up",
                perform: { runtime.exportMetrics(tier: .oneMinute, format: .csv, window: .twentyFourHours) }
            ),
            Command(
                id: "export-json-24h",
                title: "Export 24 h JSON",
                group: "Export",
                symbol: "square.and.arrow.up",
                perform: { runtime.exportMetrics(tier: .oneMinute, format: .json, window: .twentyFourHours) }
            ),
        ])
        return commands
    }

    private var filteredCommands: [Command] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return allCommands }
        return allCommands.filter {
            $0.title.localizedCaseInsensitiveContains(trimmed)
                || $0.group.localizedCaseInsensitiveContains(trimmed)
        }
    }

    private var groupedCommands: [(name: String, commands: [Command])] {
        groupOrder.compactMap { name in
            let matches = filteredCommands.filter { $0.group == name }
            return matches.isEmpty ? nil : (name, matches)
        }
    }

    var body: some View {
        VStack(spacing: ArgusTheme.Space.sm) {
            TextField("Search commands", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onSubmit(runSelected)

            List(selection: $selectedID) {
                ForEach(groupedCommands, id: \.name) { group in
                    Section(group.name) {
                        ForEach(group.commands) { command in
                            HStack(spacing: ArgusTheme.Space.sm) {
                                Label(command.title, systemImage: command.symbol)
                                Spacer()
                            }
                            .tag(command.id)
                            .contentShape(Rectangle())
                            .onTapGesture { run(command) }
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            Text("↩ run · esc close")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(ArgusTheme.Space.md)
        .frame(width: 520, height: 380)
        .onAppear {
            selectedID = filteredCommands.first?.id
            searchFocused = true
        }
    }

    private func runSelected() {
        if let selectedID, let command = filteredCommands.first(where: { $0.id == selectedID }) {
            run(command)
        } else if let first = filteredCommands.first {
            run(first)
        }
    }

    private func run(_ command: Command) {
        dismiss()
        command.perform()
    }
}
