import ArgusCore
import Charts
import SwiftUI

/// Coding-agent token & cost usage (`SYSTEM.md` §8, Milestone 9).
/// Offline-first: reads local logs only; never leaves the device unless the
/// user explicitly enables "Share usage with my devices" in Settings.
struct UsageView: View {
    @Bindable var runtime: AppRuntime

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                summaryPanel
                dailyChartPanel
                projectsPanel
                privacyNote
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Usage")
    }

    // MARK: - Headline costs & local/cloud split

    private var summaryPanel: some View {
        let summary = runtime.usageSummary
        let totalToday = (summary?.localTokens ?? 0) + (summary?.cloudTokens ?? 0)
        let localPct = totalToday > 0
            ? Double(summary?.localTokens ?? 0) / Double(totalToday) * 100.0
            : 0
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: ArgusTheme.Space.lg, alignment: .top),
                    count: 3
                ),
                spacing: ArgusTheme.Space.lg
            ) {
                ArgusMetric(
                    label: "Today",
                    value: summary.map { String(format: "$%.2f", $0.todayCostUSD) } ?? "—",
                    detail: summary.map { "\(compactTokens($0.todayTokens.totalTokens)) tokens" } ?? "No local logs yet"
                )
                ArgusMetric(
                    label: "Last 7 Days",
                    value: summary.map { String(format: "$%.2f", $0.sevenDayCostUSD) } ?? "—",
                    detail: summary.map { String(format: "30 d: $%.2f", $0.thirtyDayCostUSD) } ?? "Estimate from list prices"
                )
                ArgusMetric(
                    label: "Local Share",
                    value: summary != nil ? String(format: "%.0f", localPct) : "—",
                    unit: "%",
                    detail: summary.map { String(format: "Est. saved $%.2f today", $0.estimatedLocalSavingsUSD) } ?? "Offline only",
                    hue: ArgusTheme.memory
                )
            }
        }
    }

    // MARK: - Daily cost chart

    private struct DayPoint: Identifiable {
        let id: String
        let day: String
        let costUSD: Double
    }

    private var dailyPoints: [DayPoint] {
        guard let buckets = runtime.usageSummary?.byDay, !buckets.isEmpty else { return [] }
        var totals: [String: Double] = [:]
        for bucket in buckets {
            totals[bucket.date, default: 0] += bucket.estimatedCostUSD
        }
        return totals.keys.sorted().suffix(14).map { day in
            DayPoint(id: day, day: String(day.suffix(5)), costUSD: totals[day] ?? 0)
        }
    }

    private var dailyChartPanel: some View {
        ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.sm) {
                Text("Daily Estimated Cost (USD)")
                    .font(.subheadline.weight(.semibold))
                if dailyPoints.isEmpty {
                    Text("No coding-agent usage records found in local log directories.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.lg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Chart(dailyPoints) { point in
                        BarMark(
                            x: .value("Day", point.day),
                            y: .value("Cost", point.costUSD)
                        )
                        .foregroundStyle(Color.accentColor)
                    }
                    .chartYAxis {
                        AxisMarks(position: .trailing) {
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                            AxisValueLabel()
                        }
                    }
                    .frame(height: 180)
                }
            }
        }
    }

    // MARK: - Project breakdown

    private var projectsPanel: some View {
        let projects = runtime.usageSummary?.byProject ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("By Project")
                        .font(.subheadline.weight(.semibold))
                    Text("\(projects.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if projects.isEmpty {
                    Text("Project totals appear once Claude Code, Codex, or Gemini CLI logs are present.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(Array(projects.prefix(12).enumerated()), id: \.element.id) { index, project in
                        if index > 0 {
                            Divider()
                        }
                        HStack(spacing: ArgusTheme.Space.sm) {
                            Text(project.project)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            ForEach(project.agents, id: \.self) { agent in
                                ArgusNeutralTag(text: agent.rawValue)
                            }
                            Spacer()
                            Text("\(compactTokens(project.tokens.totalTokens)) tok")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(String(format: "$%.2f", project.estimatedCostUSD))
                                .font(.callout.monospacedDigit())
                                .frame(width: 68, alignment: .trailing)
                        }
                        .padding(.vertical, ArgusTheme.Space.xs)
                        .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
                    }
                }
            }
        }
    }

    private var privacyNote: some View {
        Text(
            runtime.shareUsageWithDevices
                ? "Read from local logs only. Usage summary sharing with paired devices is enabled in Settings."
                : "Read from local logs only. Usage data never leaves this Mac unless you opt in under Settings."
        )
        .font(.caption)
        .foregroundStyle(.tertiary)
    }

    private func compactTokens(_ count: Int) -> String {
        let value = Double(count)
        if value >= 1_000_000 {
            return String(format: "%.1fM", value / 1_000_000)
        }
        if value >= 1_000 {
            return String(format: "%.0fK", value / 1_000)
        }
        return "\(count)"
    }
}
