import ArgusCore
import SwiftUI

/// Containers & VMs (`SYSTEM.md` §8, Milestone 10): Docker/OrbStack/Podman
/// containers and local VMs (UTM, Parallels, Lima, Colima, Multipass).
/// Destructive Stop actions confirm inline naming the container or VM.
struct ContainersVMsView: View {
    @Bindable var runtime: AppRuntime

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                summaryPanel
                containersPanel
                vmsPanel
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Containers & VMs")
        .sheet(item: $runtime.containerLogsTarget) { container in
            ContainerLogsSheet(
                container: container,
                logsText: runtime.containerLogsText
            ) {
                runtime.containerLogsTarget = nil
            }
        }
    }

    // MARK: - Summary

    private var summaryPanel: some View {
        let cSnap = runtime.containersSnapshot
        let vSnap = runtime.vmsSnapshot
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: ArgusTheme.Space.lg, alignment: .top),
                    count: 3
                ),
                spacing: ArgusTheme.Space.lg
            ) {
                ArgusMetric(
                    label: "Containers",
                    value: cSnap.map { "\($0.runningCount)" } ?? "—",
                    unit: "running",
                    detail: cSnap.map { "\($0.stoppedCount) stopped · \($0.runtime?.rawValue ?? "none")" } ?? "No runtime detected",
                    hue: ArgusTheme.cpu
                )
                ArgusMetric(
                    label: "Virtual Machines",
                    value: vSnap.map { "\($0.runningCount)" } ?? "—",
                    unit: "running",
                    detail: vSnap.map { "\($0.stoppedCount) stopped · \($0.availableProviders.count) provider(s)" } ?? "No VM provider detected",
                    hue: ArgusTheme.gpu
                )
                ArgusMetric(
                    label: "Socket",
                    value: cSnap?.runtime?.rawValue ?? "—",
                    detail: cSnap?.socketPath ?? "Auto-detecting OrbStack / Docker / Podman"
                )
            }
        }
    }

    // MARK: - Containers

    private var containersPanel: some View {
        let containers = runtime.containersSnapshot?.containers ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Containers")
                        .font(.subheadline.weight(.semibold))
                    Text("\(containers.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button("Refresh") {
                        Task { await runtime.refreshContainers() }
                    }
                    .controlSize(.small)
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if containers.isEmpty {
                    Text("No containers found. Start Docker Desktop, OrbStack, or Podman to inspect containers here.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.lg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(Array(containers.enumerated()), id: \.element.id) { index, container in
                        if index > 0 {
                            Divider()
                        }
                        containerRow(container)
                    }
                }
            }
        }
    }

    private func containerRow(_ container: ContainerSummary) -> some View {
        Group {
            if runtime.inlineConfirmStopContainerID == container.id {
                HStack(spacing: ArgusTheme.Space.sm) {
                    Text(verbatim: "Stop container \(container.name) (\(container.id))?")
                        .font(.callout)
                        .lineLimit(1)
                    Spacer()
                    Button("Stop") {
                        runtime.stopContainer(container)
                    }
                    .foregroundStyle(ArgusTheme.bad)
                    .fontWeight(.semibold)
                    .buttonStyle(.plain)
                    Button("Cancel") {
                        runtime.inlineConfirmStopContainerID = nil
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, ArgusTheme.Space.xs)
            } else {
                HStack(spacing: ArgusTheme.Space.sm) {
                    ArgusStatusIndicator(state: containerStatusState(container.state))
                        .frame(width: 72, alignment: .leading)
                    Text(verbatim: container.id)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .frame(width: 92, alignment: .leading)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(container.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Text(container.image)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if let firstPort = container.ports.first(where: { $0.hostPort != nil }),
                       let hostPort = firstPort.hostPort {
                        Text(verbatim: ":\(hostPort)→\(firstPort.containerPort)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Button("Logs") {
                        runtime.loadContainerLogs(container)
                    }
                    .controlSize(.small)
                    if container.state == .running || container.state == .restarting {
                        Button("Restart") {
                            runtime.restartContainer(container)
                        }
                        .controlSize(.small)
                        Button("Stop") {
                            runtime.inlineConfirmStopContainerID = container.id
                        }
                        .foregroundStyle(ArgusTheme.bad)
                        .buttonStyle(.plain)
                        .font(.caption)
                    } else {
                        Button("Start") {
                            runtime.startContainer(container)
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, ArgusTheme.Space.xs)
                .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
            }
        }
    }

    // MARK: - VMs

    private var vmsPanel: some View {
        let vms = runtime.vmsSnapshot?.vms ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Virtual Machines")
                        .font(.subheadline.weight(.semibold))
                    Text("\(vms.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button("Refresh") {
                        Task { await runtime.refreshVMs() }
                    }
                    .controlSize(.small)
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if vms.isEmpty {
                    Text("No local VMs found across UTM, Parallels, Lima, Colima, or Multipass.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.lg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(Array(vms.enumerated()), id: \.element.id) { index, vm in
                        if index > 0 {
                            Divider()
                        }
                        vmRow(vm)
                    }
                }
            }
        }
    }

    private func vmRow(_ vm: VMSummary) -> some View {
        Group {
            if runtime.inlineConfirmStopVMID == vm.id {
                HStack(spacing: ArgusTheme.Space.sm) {
                    Text(verbatim: "Stop VM \(vm.name)?")
                        .font(.callout)
                        .lineLimit(1)
                    Spacer()
                    Button("Stop") {
                        runtime.stopVM(vm)
                    }
                    .foregroundStyle(ArgusTheme.bad)
                    .fontWeight(.semibold)
                    .buttonStyle(.plain)
                    Button("Cancel") {
                        runtime.inlineConfirmStopVMID = nil
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, ArgusTheme.Space.xs)
            } else {
                HStack(spacing: ArgusTheme.Space.sm) {
                    ArgusStatusIndicator(state: vmStatusState(vm.state))
                        .frame(width: 72, alignment: .leading)
                    Text(vm.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    ArgusNeutralTag(text: vm.provider.rawValue)
                    if let address = vm.address {
                        Text(verbatim: address)
                            .font(.caption.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    if let cpus = vm.cpus {
                        Text("\(cpus) vCPU")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if let mem = vm.memoryBytes {
                        Text(TelemetryFormat.gigabytes(mem))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 64, alignment: .trailing)
                    }
                    if vm.state == .running || vm.state == .paused {
                        Button("Stop") {
                            runtime.inlineConfirmStopVMID = vm.id
                        }
                        .foregroundStyle(ArgusTheme.bad)
                        .buttonStyle(.plain)
                        .font(.caption)
                    } else {
                        Button("Start") {
                            runtime.startVM(vm)
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, ArgusTheme.Space.xs)
                .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
            }
        }
    }

    private func containerStatusState(_ state: ContainerState) -> ArgusStatusIndicator.State {
        switch state {
        case .running: .ok
        case .paused, .restarting: .warn
        case .dead: .down
        case .exited, .created, .unknown: .unknown
        }
    }

    private func vmStatusState(_ state: VMState) -> ArgusStatusIndicator.State {
        switch state {
        case .running: .ok
        case .paused, .suspended: .warn
        case .stopped, .unknown: .unknown
        }
    }
}

private struct ContainerLogsSheet: View {
    let container: ContainerSummary
    let logsText: String
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
            HStack {
                Text(verbatim: "Logs — \(container.name) (\(container.id))")
                    .font(.headline)
                Spacer()
                Button("Close", action: onClose)
                    .controlSize(.small)
            }
            ScrollView {
                Text(verbatim: logsText.isEmpty ? "No log output." : logsText)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(ArgusTheme.Space.sm)
            }
            .background(ArgusTheme.surfaceSunken, in: RoundedRectangle(cornerRadius: ArgusTheme.Radius.md, style: .continuous))
        }
        .padding(ArgusTheme.Space.lg)
        .frame(width: 680, height: 420)
    }
}
