import ArgusCore
import SwiftUI

/// Storage (`SYSTEM.md` §8, Milestone 11): mounted volume capacity &
/// linear-regression disk-full forecast, SMART/NVMe wear health, and
/// reclaimable dev caches with inline **Move to Trash** confirmation
/// (never permanent delete, never available remotely).
struct StorageView: View {
    @Bindable var runtime: AppRuntime

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                summaryPanel
                volumesPanel
                cachesPanel
                smartPanel
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Storage")
    }

    // MARK: - Summary

    private var summaryPanel: some View {
        let snap = runtime.storageSnapshot
        let primaryVolume = snap?.volumes.first
        let soonest = snap?.volumes.compactMap(\.freeDaysForecast).min()
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: ArgusTheme.Space.lg, alignment: .top),
                    count: 3
                ),
                spacing: ArgusTheme.Space.lg
            ) {
                ArgusMetric(
                    label: "Available",
                    value: primaryVolume.map { TelemetryFormat.gigabytes($0.availableBytes) } ?? "—",
                    detail: primaryVolume.map { "\(TelemetryFormat.gigabytes($0.totalBytes)) total · \($0.name)" } ?? "No volumes sampled"
                )
                ArgusMetric(
                    label: "Reclaimable",
                    value: snap.map { TelemetryFormat.gigabytes($0.totalReclaimableBytes) } ?? "—",
                    detail: snap.map { "\($0.caches.count) dev \($0.caches.count == 1 ? "cache" : "caches")" } ?? "Safe move to Trash"
                )
                ArgusMetric(
                    label: "Full Forecast",
                    value: soonest.map { "~\(Int($0.rounded()))" } ?? "—",
                    unit: soonest != nil ? "days" : nil,
                    detail: soonest != nil ? "Based on recent free-space trend" : "Free space steady or rising"
                )
            }
        }
    }

    // MARK: - Volumes

    private var volumesPanel: some View {
        let volumes = runtime.storageSnapshot?.volumes ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Volumes")
                        .font(.subheadline.weight(.semibold))
                    Text("\(volumes.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button("Refresh") {
                        Task { await runtime.refreshStorage() }
                    }
                    .controlSize(.small)
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if volumes.isEmpty {
                    Text("No mounted volumes reported.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                } else {
                    ForEach(Array(volumes.enumerated()), id: \.element.id) { index, volume in
                        if index > 0 {
                            Divider()
                        }
                        volumeRow(volume)
                    }
                }
            }
        }
    }

    private func volumeRow(_ volume: VolumeStatus) -> some View {
        let usedFraction = volume.totalBytes > 0
            ? min(max(Double(volume.usedBytes) / Double(volume.totalBytes), 0), 1)
            : 0
        return VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
            HStack(spacing: ArgusTheme.Space.sm) {
                Text(volume.name)
                    .font(.callout.weight(.medium))
                Text(verbatim: volume.mountPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer()
                if let days = volume.freeDaysForecast {
                    Text("Full in ~\(Int(days.rounded())) d")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text("\(TelemetryFormat.gigabytes(volume.availableBytes)) free")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: usedFraction)
                .tint(usedFraction > 0.9 ? ArgusTheme.bad : ArgusTheme.accent)
        }
        .padding(.vertical, ArgusTheme.Space.sm)
    }

    // MARK: - Reclaimable Caches (inline Move to Trash)

    private var cachesPanel: some View {
        let caches = runtime.storageSnapshot?.caches ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Reclaimable Dev Caches")
                        .font(.subheadline.weight(.semibold))
                    Text("\(caches.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Text("Moves to Trash — never permanently deleted")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if caches.isEmpty {
                    Text("No reclaimable caches found in Xcode, CoreSimulator, Homebrew, Gradle, or listed node_modules folders.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.lg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(Array(caches.enumerated()), id: \.element.id) { index, cache in
                        if index > 0 {
                            Divider()
                        }
                        cacheRow(cache)
                    }
                }
            }
        }
    }

    private func cacheRow(_ cache: ReclaimableCacheItem) -> some View {
        Group {
            if runtime.inlineConfirmCleanCacheID == cache.id {
                HStack(spacing: ArgusTheme.Space.sm) {
                    Text(verbatim: "Move \(cache.name) (\(TelemetryFormat.gigabytes(cache.sizeBytes))) to Trash?")
                        .font(.callout)
                        .lineLimit(1)
                    Spacer()
                    Button("Move to Trash") {
                        runtime.cleanCacheToTrash(cache)
                    }
                    .foregroundStyle(ArgusTheme.bad)
                    .fontWeight(.semibold)
                    .buttonStyle(.plain)
                    Button("Cancel") {
                        runtime.inlineConfirmCleanCacheID = nil
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, ArgusTheme.Space.xs)
            } else {
                HStack(spacing: ArgusTheme.Space.sm) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: ArgusTheme.Space.xs) {
                            Text(cache.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            ArgusNeutralTag(text: cacheKindLabel(cache.kind))
                        }
                        Text(verbatim: cache.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(TelemetryFormat.gigabytes(cache.sizeBytes))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 76, alignment: .trailing)
                    Button("Reveal") {
                        runtime.revealPath(cache.path)
                    }
                    .controlSize(.small)
                    Button("Trash") {
                        runtime.inlineConfirmCleanCacheID = cache.id
                    }
                    .foregroundStyle(ArgusTheme.bad)
                    .buttonStyle(.plain)
                    .font(.caption)
                }
                .padding(.vertical, ArgusTheme.Space.xs)
                .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
            }
        }
    }

    // MARK: - SMART / NVMe Health

    private var smartPanel: some View {
        let drives = runtime.storageSnapshot?.smart ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Drive Health (SMART / NVMe)")
                    .font(.subheadline.weight(.semibold))
                    .padding(.bottom, ArgusTheme.Space.sm)

                if drives.isEmpty {
                    Text("SMART wear readings appear when read-only helper output is available (no extra privileges required).")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                } else {
                    ForEach(Array(drives.enumerated()), id: \.element.id) { index, drive in
                        if index > 0 {
                            Divider()
                        }
                        HStack(spacing: ArgusTheme.Space.sm) {
                            ArgusStatusIndicator(state: drive.status == "ok" ? .ok : (drive.status == "fail" ? .down : .unknown))
                                .frame(width: 64, alignment: .leading)
                            Text(verbatim: drive.deviceName)
                                .font(.callout.monospaced())
                            Spacer()
                            if let wear = drive.wearPercent {
                                Text(String(format: "%.0f%% wear", wear))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let temp = drive.temperatureC {
                                Text(String(format: "%.0f °C", temp))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let hours = drive.powerOnHours {
                                Text("\(hours) hr")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, ArgusTheme.Space.xs)
                        .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
                    }
                }
            }
        }
    }

    private func cacheKindLabel(_ kind: ReclaimableCacheItem.Kind) -> String {
        switch kind {
        case .derivedData: "DerivedData"
        case .xcodeSimulators: "Simulators"
        case .homebrew: "Homebrew"
        case .gradle: "Gradle"
        case .nodeModules: "node_modules"
        case .docker: "Docker"
        case .other: "Cache"
        }
    }
}
