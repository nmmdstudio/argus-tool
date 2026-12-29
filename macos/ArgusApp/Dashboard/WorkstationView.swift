import ArgusCore
import SwiftUI

/// Workstation health (`SYSTEM.md` §8, Milestone 11): toolchains & drift
/// across paired hosts, git repos with uncommitted/unpushed work, developer
/// cert & profile expiry, backup freshness, and opt-in build timings.
struct WorkstationView: View {
    @Bindable var runtime: AppRuntime

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                summaryPanel
                reposPanel
                driftAndToolchainsPanel
                certsPanel
                backupsPanel
                buildTimingsPanel
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Workstation")
    }

    // MARK: - Summary

    private var summaryPanel: some View {
        let snap = runtime.workstationSnapshot
        let dirtyCount = snap?.repos.filter { $0.uncommittedCount > 0 }.count ?? 0
        let unpushedCount = snap?.repos.filter { $0.unpushedCount > 0 }.count ?? 0
        let expiringCount = snap?.certs.filter { $0.daysRemaining <= 14 }.count ?? 0
        let driftCount = snap?.drift.count ?? 0
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: ArgusTheme.Space.lg, alignment: .top),
                    count: 3
                ),
                spacing: ArgusTheme.Space.lg
            ) {
                ArgusMetric(
                    label: "Repos",
                    value: snap.map { "\($0.repos.count)" } ?? "—",
                    detail: snap != nil ? "\(dirtyCount) dirty · \(unpushedCount) unpushed" : "No repo roots configured"
                )
                ArgusMetric(
                    label: "Toolchain Drift",
                    value: snap != nil ? "\(driftCount)" : "—",
                    unit: driftCount == 1 ? "diff" : "diffs",
                    detail: snap.map { "\($0.toolchains.count) local \($0.toolchains.count == 1 ? "tool" : "tools") probed" } ?? "Waiting for first probe"
                )
                ArgusMetric(
                    label: "Expiring Certs",
                    value: snap != nil ? "\(expiringCount)" : "—",
                    unit: "≤ 14 d",
                    detail: snap.map { "\($0.certs.count) \($0.certs.count == 1 ? "credential" : "credentials") tracked" } ?? "No credentials tracked"
                )
            }
        }
    }

    // MARK: - Repos

    private var reposPanel: some View {
        let repos = runtime.workstationSnapshot?.repos ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Repositories")
                        .font(.subheadline.weight(.semibold))
                    Text("\(repos.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button("Refresh") {
                        Task { await runtime.refreshWorkstation() }
                    }
                    .controlSize(.small)
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if repos.isEmpty {
                    Text("No repository roots configured. List project folders to track uncommitted and unpushed work.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.lg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(Array(repos.enumerated()), id: \.element.id) { index, repo in
                        if index > 0 {
                            Divider()
                        }
                        repoRow(repo)
                    }
                }
            }
        }
    }

    private func repoRow(_ repo: RepoStatusSummary) -> some View {
        let isClean = repo.uncommittedCount == 0 && repo.unpushedCount == 0
        return HStack(spacing: ArgusTheme.Space.sm) {
            ArgusStatusIndicator(state: isClean ? .ok : .warn)
                .frame(width: 64, alignment: .leading)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text(repo.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if let branch = repo.branch {
                        ArgusNeutralTag(text: branch)
                    }
                }
                Text(verbatim: repo.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer()
            if repo.uncommittedCount > 0 {
                Text("\(repo.uncommittedCount) dirty")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if repo.unpushedCount > 0 {
                Text("\(repo.unpushedCount) unpushed")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if isClean {
                Text("Clean")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Button("Reveal") {
                runtime.revealPath(repo.path)
            }
            .controlSize(.small)
        }
        .padding(.vertical, ArgusTheme.Space.xs)
        .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
    }

    // MARK: - Toolchains & Drift

    private var driftAndToolchainsPanel: some View {
        let toolchains = runtime.workstationSnapshot?.toolchains ?? []
        let drift = runtime.workstationSnapshot?.drift ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.sm) {
                Text("Toolchains & Drift")
                    .font(.subheadline.weight(.semibold))

                if !drift.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(drift.enumerated()), id: \.element.id) { index, item in
                            if index > 0 {
                                Divider()
                            }
                            HStack(spacing: ArgusTheme.Space.sm) {
                                ArgusStatusIndicator(state: .warn)
                                    .frame(width: 64, alignment: .leading)
                                Text(item.tool)
                                    .font(.callout.weight(.medium))
                                Spacer()
                                Text(verbatim: "\(item.localVersion) local")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Text("vs")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                Text(verbatim: "\(item.remoteVersion) on \(item.remoteHost)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.primary)
                            }
                            .padding(.vertical, ArgusTheme.Space.xs)
                        }
                    }
                    Divider()
                }

                if toolchains.isEmpty {
                    Text("No toolchain versions detected yet.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                } else {
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: ArgusTheme.Space.md, alignment: .leading),
                            GridItem(.flexible(), spacing: ArgusTheme.Space.md, alignment: .leading),
                            GridItem(.flexible(), spacing: ArgusTheme.Space.md, alignment: .leading),
                        ],
                        spacing: ArgusTheme.Space.sm
                    ) {
                        ForEach(toolchains) { tool in
                            HStack(spacing: ArgusTheme.Space.xs) {
                                Text(tool.name)
                                    .font(.callout.weight(.medium))
                                Spacer()
                                Text(verbatim: tool.version)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Certificates & Provisioning

    private var certsPanel: some View {
        let certs = runtime.workstationSnapshot?.certs ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Certificates & Profiles")
                        .font(.subheadline.weight(.semibold))
                    Text("\(certs.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if certs.isEmpty {
                    Text("No developer certificates or provisioning profiles loaded.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                } else {
                    ForEach(Array(certs.enumerated()), id: \.element.id) { index, cert in
                        if index > 0 {
                            Divider()
                        }
                        HStack(spacing: ArgusTheme.Space.sm) {
                            ArgusStatusIndicator(state: certState(daysRemaining: cert.daysRemaining))
                                .frame(width: 64, alignment: .leading)
                            Text(cert.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            ArgusNeutralTag(text: certKindLabel(cert.kind))
                            Spacer()
                            Text(cert.daysRemaining <= 0 ? "Expired" : "in \(cert.daysRemaining) d")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(cert.expiresAt.formatted(date: .abbreviated, time: .omitted))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .frame(width: 96, alignment: .trailing)
                        }
                        .padding(.vertical, ArgusTheme.Space.xs)
                        .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
                    }
                }
            }
        }
    }

    // MARK: - Backups

    private var backupsPanel: some View {
        let backups = runtime.workstationSnapshot?.backups ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Backups")
                    .font(.subheadline.weight(.semibold))
                    .padding(.bottom, ArgusTheme.Space.sm)

                if backups.isEmpty {
                    Text("No backup provider status reported yet.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                } else {
                    ForEach(Array(backups.enumerated()), id: \.element.id) { index, backup in
                        if index > 0 {
                            Divider()
                        }
                        HStack(spacing: ArgusTheme.Space.sm) {
                            ArgusStatusIndicator(state: backupState(backup))
                                .frame(width: 64, alignment: .leading)
                            Text(backupProviderLabel(backup.provider))
                                .font(.callout.weight(.medium))
                            Text(backup.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            if let age = backup.ageDays {
                                Text(String(format: "%.1f d ago", age))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, ArgusTheme.Space.xs)
                        .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
                    }
                }
            }
        }
    }

    // MARK: - Build Timings

    private var buildTimingsPanel: some View {
        let timings = runtime.workstationSnapshot?.buildTimings ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Recent Build Timings")
                    .font(.subheadline.weight(.semibold))
                    .padding(.bottom, ArgusTheme.Space.sm)

                if timings.isEmpty {
                    Text("Enable the optional shell hook to record local build durations here.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                } else {
                    ForEach(Array(timings.enumerated()), id: \.element.id) { index, record in
                        if index > 0 {
                            Divider()
                        }
                        HStack(spacing: ArgusTheme.Space.sm) {
                            ArgusStatusIndicator(state: record.succeeded ? .ok : .down)
                                .frame(width: 64, alignment: .leading)
                            Text(record.project)
                                .font(.callout.weight(.medium))
                            Text(verbatim: record.command)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Text(String(format: "%.1f s", record.durationSeconds))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 64, alignment: .trailing)
                            Text(TelemetryFormat.relativeTime(from: record.timestamp))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .frame(width: 88, alignment: .trailing)
                        }
                        .padding(.vertical, ArgusTheme.Space.xs)
                        .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
                    }
                }
            }
        }
    }

    private func certState(daysRemaining: Int) -> ArgusStatusIndicator.State {
        if daysRemaining <= 0 { return .down }
        if daysRemaining <= 14 { return .warn }
        return .ok
    }

    private func certKindLabel(_ kind: CertExpiryItem.Kind) -> String {
        switch kind {
        case .certificate: "Certificate"
        case .provisioningProfile: "Profile"
        case .mkcertCA: "mkcert CA"
        }
    }

    private func backupProviderLabel(_ provider: BackupStatus.Provider) -> String {
        switch provider {
        case .timeMachine: "Time Machine"
        case .restic: "restic"
        }
    }

    private func backupState(_ backup: BackupStatus) -> ArgusStatusIndicator.State {
        guard let age = backup.ageDays else { return .unknown }
        return age > 2 ? .warn : .ok
    }
}
