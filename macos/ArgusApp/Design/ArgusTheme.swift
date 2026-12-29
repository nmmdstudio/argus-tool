import ArgusCore
import Charts
import SwiftUI

/// The single macOS theme file (SYSTEM.md §7): every colour, spacing, radius
/// and density token maps here exactly once, plus the shared components from
/// SYSTEM.md §4 and the Liquid Glass chrome wrappers. Views reference tokens
/// only — a view with a hex literal, raw font size, or off-scale spacing fails
/// review (TASTE.md §2).
enum ArgusTheme {
    // MARK: Space (base unit 4; scale 4, 8, 12, 16, 24, 32, 48 — nothing else)

    enum Space {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
        static let xxxl: CGFloat = 48
    }

    // MARK: Radius

    enum Radius {
        static let sm: CGFloat = 4
        static let md: CGFloat = 8
        static let lg: CGFloat = 12
    }

    // MARK: Density (SYSTEM.md §6 — Calm default, Dense never changes type sizes)

    enum DataDensity: String, CaseIterable, Identifiable, Sendable {
        case calm = "Calm"
        case dense = "Dense"

        var id: String { rawValue }

        var panelPadding: CGFloat {
            switch self {
            case .calm: ArgusTheme.Space.lg
            case .dense: ArgusTheme.Space.md
            }
        }

        var rowHeight: CGFloat {
            switch self {
            case .calm: ArgusTheme.Space.xxl
            case .dense: ArgusTheme.Space.xl
            }
        }
    }

    // MARK: Surfaces & ink (system colours; v3 native-first)

    /// Window background.
    static let surfaceBase = Color(nsColor: .windowBackgroundColor)
    /// Panels and popover bodies.
    static let surfaceRaised = Color(nsColor: .controlBackgroundColor)
    /// Code, logs, input wells.
    static let surfaceSunken = Color(nsColor: .underPageBackgroundColor)
    /// 1 px dividers and panel borders.
    static let hairline = Color(nsColor: .separatorColor)

    /// The system accent — `.tint`. No brand accent (v3 #2).
    static let accent = Color.accentColor

    // MARK: Metric hues (Activity Monitor convention, v3 #4)
    // Sparklines and icons ONLY — never on value text.

    static let cpu = Color(nsColor: .systemBlue)
    static let memory = Color(nsColor: .systemGreen)
    static let gpu = Color(nsColor: .systemPurple)
    static let network = Color(nsColor: .systemTeal)
    static let temperature = Color(nsColor: .systemOrange)

    // MARK: Status (text first; the square carries the hue)

    static let ok = Color(nsColor: .systemGreen)
    static let warn = Color(nsColor: .systemOrange)
    static let bad = Color(nsColor: .systemRed)

    static func memoryPressure(_ pressure: MemoryMetrics.Pressure?) -> Color {
        switch pressure {
        case .critical: bad
        case .warning: warn
        default: ok
        }
    }
}

// MARK: - Liquid Glass chrome wrappers (macOS 26+, `.ultraThinMaterial` fallback)

/// Groups adjacent glass chrome elements so they sample the same shared layer.
/// Glass stays strictly on the functional chrome layer (pills, floating bars,
/// controls) — never stacked over dense content or other glass.
struct ArgusGlassContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: Content

    init(spacing: CGFloat = ArgusTheme.Space.sm, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

/// Liquid Glass on macOS 26+; `.ultraThinMaterial` on macOS 14–25.
/// `S: InsettableShape` so any insettable shape (capsule, rounded rect…) works.
struct ArgusGlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay {
                    shape.strokeBorder(.separator.opacity(0.6), lineWidth: 0.5)
                }
        } else if #available(macOS 26.0, *) {
            let base: Glass = tint.map { Glass.regular.tint($0) } ?? .regular
            let resolved: Glass = interactive ? base.interactive() : base
            content
                .contentShape(shape)
                .glassEffect(resolved, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay {
                    shape.strokeBorder(.white.opacity(0.16), lineWidth: 0.5)
                }
        }
    }
}

private struct ArgusGlassButtonStyleModifier: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else {
            if prominent {
                content.buttonStyle(.borderedProminent)
            } else {
                content.buttonStyle(.bordered)
            }
        }
    }
}

private struct ArgusSoftScrollEdgeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content
        }
    }
}

extension View {
    func argusGlassSurface<S: InsettableShape>(
        in shape: S = Capsule(),
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(ArgusGlassSurfaceModifier(shape: shape, tint: tint, interactive: interactive))
    }

    func argusGlassButtonStyle(prominent: Bool = false) -> some View {
        modifier(ArgusGlassButtonStyleModifier(prominent: prominent))
    }

    func argusSoftScrollEdge() -> some View {
        modifier(ArgusSoftScrollEdgeModifier())
    }
}

// MARK: - Components (SYSTEM.md §4)

/// Flat content panel: `surfaceRaised`, 1 px hairline border, `Radius.md`.
/// No shadow, no nested panels.
struct ArgusPanel<Content: View>: View {
    var padding: CGFloat = ArgusTheme.Space.lg
    @ViewBuilder var content: Content

    init(padding: CGFloat = ArgusTheme.Space.lg, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ArgusTheme.Radius.md, style: .continuous)
        content
            .padding(padding)
            .background(ArgusTheme.surfaceRaised, in: shape)
            .overlay {
                shape.strokeBorder(ArgusTheme.hairline, lineWidth: 1)
            }
    }
}

/// Status square (6×6) + word. `unknown` renders a hollow square.
/// No glow, no pulse; colour always comes with the word.
struct ArgusStatusIndicator: View {
    enum State: String {
        case ok, warn, down, unknown
    }

    let state: State

    @ViewBuilder
    private var square: some View {
        switch state {
        case .ok:
            Rectangle().fill(ArgusTheme.ok).frame(width: 6, height: 6)
        case .warn:
            Rectangle().fill(ArgusTheme.warn).frame(width: 6, height: 6)
        case .down:
            Rectangle().fill(ArgusTheme.bad).frame(width: 6, height: 6)
        case .unknown:
            Rectangle()
                .strokeBorder(ArgusTheme.hairline, lineWidth: 1)
                .frame(width: 6, height: 6)
        }
    }

    var body: some View {
        HStack(spacing: ArgusTheme.Space.xs) {
            square
            Text(state.rawValue)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }
}

/// Neutral tag: caption text, 1 px hairline border, `Radius.sm`.
/// Never a filled coloured pill.
struct ArgusNeutralTag: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(ArgusTheme.Space.xs)
            .overlay {
                RoundedRectangle(cornerRadius: ArgusTheme.Radius.sm, style: .continuous)
                    .strokeBorder(ArgusTheme.hairline, lineWidth: 1)
            }
    }
}

/// Inline destructive confirmation: names the target and PID, offers a quiet
/// Stop in `ArgusTheme.bad` and a Cancel. No modal for single-process actions.
struct ArgusInlineConfirm: View {
    let name: String
    let pid: Int32
    let onStop: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: ArgusTheme.Space.sm) {
            Text(verbatim: "Stop \(name) (pid \(pid))?")
                .font(.callout)
                .lineLimit(1)
            Button("Stop", action: onStop)
                .foregroundStyle(ArgusTheme.bad)
                .fontWeight(.semibold)
                .buttonStyle(.plain)
            Button("Cancel", action: onCancel)
                .buttonStyle(.plain)
        }
    }
}

/// SYSTEM.md §4 Metric: label · value (tabular digits, always `.primary`
/// unless the state is warn/bad) · unit (a step lighter) · optional 60 s
/// sparkline carrying the metric hue · optional detail line.
struct ArgusMetric: View {
    let label: String
    let value: String
    var unit: String? = nil
    var detail: String? = nil
    var hue: Color? = nil
    var series: [Double] = []
    var valueState: ArgusTheme.ValueState = .normal

    var body: some View {
        VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: ArgusTheme.Space.xs) {
                Text(value)
                    .font(.title3.monospacedDigit().weight(.medium))
                    .foregroundStyle(valueState.color)
                    .lineLimit(1)
                if let unit {
                    Text(unit)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            if series.count > 1, let hue {
                Chart(Array(series.enumerated()), id: \.offset) { sample in
                    LineMark(
                        x: .value("T", sample.offset),
                        y: .value(label, sample.element)
                    )
                    .foregroundStyle(hue)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(height: 20)
            }
            if let detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

extension ArgusTheme {
    /// Value text colouring: `.primary` while healthy; hue only for a state.
    enum ValueState {
        case normal, good, warn, bad

        var color: Color {
            switch self {
            case .normal: .primary
            case .good: ArgusTheme.ok
            case .warn: ArgusTheme.warn
            case .bad: ArgusTheme.bad
            }
        }
    }
}
