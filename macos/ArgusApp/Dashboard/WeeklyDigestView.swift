import ArgusCore
import SwiftUI

/// Weekly Digest & Calm Retention (`SYSTEM.md` §8, Milestone 12).
/// Obeys the ROADMAP Do / Never table strictly: opt-in digest (default off),
/// factual forecast alerts with stated reason & off switch, quiet hours,
/// ≤ 1 non-critical notification/week budget, machine spec card export, and
/// local machine events changelog. Zero streaks, badges, or gamification.
struct WeeklyDigestView: View {
    @Bindable var runtime: AppRuntime

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                digestPanel
                forecastAlertsPanel
                quietHoursPanel
                specCardPanel
                eventsPanel
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Weekly")
    }

    // MARK: - Opt-in Weekly Digest

    private var digestPanel: some View {
        let report = runtime.digestReport
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                        Text("Weekly Digest")
                            .font(.subheadline.weight(.semibold))
                        Text("Opt-in Monday summary built from local SQLite rollups only. One notification or none.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle(
                        "Enable",
                        isOn: Binding(
                            get: { runtime.quietHoursPolicy.weeklyDigestOptIn },
                            set: { runtime.setWeeklyDigestOptIn($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()
                    Button("Export Markdown") {
                        runtime.exportWeeklyDigestMarkdown()
                    }
                    .controlSize(.small)
                    .disabled(report == nil)
                }

                if let report {
                    LazyVGrid(
                        columns: Array(
                            repeating: GridItem(.flexible(), spacing: ArgusTheme.Space.lg, alignment: .top),
                            count: 3
                        ),
                        spacing: ArgusTheme.Space.lg
                    ) {
                        ArgusMetric(
                            label: "Build Hours",
                            value: String(format: "%.1f", report.buildHours),
                            unit: "hr",
                            detail: "\(report.eventsCount) machine \(report.eventsCount == 1 ? "event" : "events")"
                        )
                        ArgusMetric(
                            label: "Coding Tokens",
                            value: compactTokens(report.totalTokens),
                            detail: String(format: "$%.2f est. (local logs)", report.estimatedCostUSD)
                        )
                        ArgusMetric(
                            label: "Hottest Machine",
                            value: report.peakTempC.map { String(format: "%.0f", $0) } ?? "—",
                            unit: report.peakTempC != nil ? "°C" : nil,
                            detail: report.hottestMachine ?? "No peak temperature recorded"
                        )
                    }

                    if !report.highlights.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                            ForEach(report.highlights, id: \.self) { line in
                                Text("· \(line)")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    if let health = report.hardwareHealth {
                        Divider()
                        HStack(spacing: ArgusTheme.Space.lg) {
                            if let healthPct = health.batteryHealthPercent {
                                Text(String(format: "Battery %.0f%%", healthPct))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let cycles = health.batteryCycleCount {
                                Text("\(cycles) cycles")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let wear = health.ssdWearPercent {
                                Text(String(format: "SSD wear %.0f%%", wear))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let fan = health.fanActiveHours7d {
                                Text(String(format: "Fan %.1f hr (7 d)", fan))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                } else {
                    Text("No weekly rollup recorded yet.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    // MARK: - Forecast Alerts

    private var forecastAlertsPanel: some View {
        let alerts = runtime.activeForecastAlerts
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Forecast Alerts")
                        .font(.subheadline.weight(.semibold))
                    Text("\(alerts.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Toggle(
                        "Forecast alerts",
                        isOn: Binding(
                            get: { runtime.quietHoursPolicy.forecastAlertsEnabled },
                            set: { runtime.setForecastAlertsEnabled($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if alerts.isEmpty {
                    Text("No active forecast alerts right now.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                } else {
                    ForEach(Array(alerts.enumerated()), id: \.element.id) { index, alert in
                        if index > 0 {
                            Divider()
                        }
                        HStack(alignment: .top, spacing: ArgusTheme.Space.sm) {
                            ArgusStatusIndicator(state: .warn)
                                .frame(width: 64, alignment: .leading)
                            VStack(alignment: .leading, spacing: 0) {
                                Text("\(alert.message) · \(alert.target)")
                                    .font(.callout.weight(.medium))
                                Text(alert.reason)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Button("Snooze 24 h") {
                                runtime.snoozeForecastAlert(alert, hours: 24)
                            }
                            .controlSize(.small)
                            Button("Mute kind") {
                                runtime.muteForecastKind(alert.kind)
                            }
                            .controlSize(.small)
                        }
                        .padding(.vertical, ArgusTheme.Space.xs)
                        .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
                    }
                }
            }
        }
    }

    // MARK: - Quiet Hours & Budget

    private var quietHoursPanel: some View {
        ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.sm) {
                HStack {
                    VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                        Text("Quiet Hours & Budget")
                            .font(.subheadline.weight(.semibold))
                        Text("Default budget: ≤ \(runtime.quietHoursPolicy.maxNonCriticalPerWeek) non-critical notification per week.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle(
                        "Quiet hours",
                        isOn: Binding(
                            get: { runtime.quietHoursPolicy.isEnabled },
                            set: { runtime.setQuietHoursEnabled($0) }
                        )
                    )
                    .toggleStyle(.switch)
                }
                HStack(spacing: ArgusTheme.Space.md) {
                    Text(verbatim: String(format: "Window: %02d:00–%02d:00", runtime.quietHoursPolicy.startHour, runtime.quietHoursPolicy.endHour))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if !runtime.quietHoursPolicy.mutedKinds.isEmpty {
                        ArgusNeutralTag(text: "\(runtime.quietHoursPolicy.mutedKinds.count) kind muted")
                        Button("Reset mutes") {
                            runtime.resetMutedForecastKinds()
                        }
                        .controlSize(.small)
                    }
                    Spacer()
                }
            }
        }
    }

    // MARK: - Machine Spec Card

    private var specCardPanel: some View {
        let card = runtime.machineSpecCard
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.sm) {
                HStack {
                    Text("Machine Spec Card")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Copy Markdown") {
                        runtime.copyMachineSpecCardMarkdown()
                    }
                    .controlSize(.small)
                    .disabled(card == nil)
                }
                if let card {
                    Text(verbatim: DigestModule.renderMachineSpecCardMarkdown(card))
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(ArgusTheme.Space.sm)
                        .background(ArgusTheme.surfaceSunken, in: RoundedRectangle(cornerRadius: ArgusTheme.Radius.md, style: .continuous))
                } else {
                    Text("Paste-ready hardware summary for issues and forums.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    // MARK: - Changelog Events Feed

    private var eventsPanel: some View {
        let events = runtime.workstationEvents
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Machine Changelog")
                        .font(.subheadline.weight(.semibold))
                    Text("\(events.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if events.isEmpty {
                    Text("No recorded machine events yet.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                } else {
                    ForEach(Array(events.prefix(12).enumerated()), id: \.element.id) { index, event in
                        if index > 0 {
                            Divider()
                        }
                        HStack(spacing: ArgusTheme.Space.sm) {
                            ArgusNeutralTag(text: event.moduleID)
                            Text(event.text)
                                .font(.callout)
                                .lineLimit(1)
                            Spacer()
                            Text(TelemetryFormat.relativeTime(from: event.timestamp))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, ArgusTheme.Space.xs)
                        .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
                    }
                }
            }
        }
    }

    private func compactTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.2fM", Double(count) / 1_000_000)
        } else if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000)
        }
        return "\(count)"
    }
}
