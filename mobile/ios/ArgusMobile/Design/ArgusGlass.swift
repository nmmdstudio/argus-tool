import ArgusShared
import SwiftUI

// Argus design layer for iOS — see docs/design/DESIGN.md §2.
//
// Two layers:
//   - Content (metric values, charts, port rows, forms) is solid and crisp. Use `argusContentCard()`.
//   - Functional chrome that floats over content (status / route / permission pills, floating
//     bars, camera overlay controls) is Liquid Glass on iOS 26+, with a Material fallback on
//     iOS 17–25. Use the `argusGlass…` helpers below.
//
// Rules the helpers exist to enforce:
//   - Glass never sits on glass: sibling glass surfaces share one `ArgusGlassContainer`.
//   - No `.opacity(_:)` below 1 on a glass view or any of its ancestors.
//   - Availability is handled inside `ViewModifier`s, never with an `.if` helper.

// MARK: - Semantic palette

/// Semantic colour roles. Views ask for a role, never a raw colour, so every platform can map
/// the same role to its own system palette (which also adapts to dark mode and Increase Contrast).
enum ArgusTheme {
    /// CPU load — the primary accent.
    static let cpu = Color.blue

    static let networkDownload = Color.teal
    static let networkUpload = Color.indigo

    /// Metrics without a dedicated role (GPU, Neural Engine, brightness) stay neutral so the
    /// roles above keep their meaning.
    static let neutralMetric = Color.secondary

    static let destructive = Color.red
    static let positive = Color.green

    static func memoryPressure(_ pressure: MemoryMetrics.Pressure) -> Color {
        switch pressure {
        case .nominal: .green
        case .warning: .orange
        case .critical: .red
        }
    }

    /// Calm neutral below `thermalWarm`, amber up to `thermalCritical`, red above.
    static func thermal(celsius: Double) -> Color {
        if celsius >= thermalCritical { return .red }
        if celsius >= thermalWarm { return .orange }
        return .secondary
    }

    static let thermalWarm = 70.0
    static let thermalCritical = 90.0

    static func route(_ route: NetworkRoute) -> Color {
        switch route {
        case .lan: .blue
        case .tailscale: .purple
        }
    }

    /// Read-only is the safe default and stays neutral; read-write can stop processes, so it
    /// carries the caution colour.
    static func permission(_ permission: SyncPermission) -> Color {
        switch permission {
        case .ro: .secondary
        case .rw: .orange
        }
    }

    static func connection(_ state: SyncConnectionState) -> Color {
        switch state {
        case .connected: .green
        case .connecting: .orange
        case .failed: .red
        case .disconnected: .gray
        }
    }

    /// Fill for solid content cards on top of the ambient canvas.
    static let contentFill = Color(.secondarySystemGroupedBackground)
    static let contentCornerRadius: CGFloat = 20
    /// Smallest interactive target, per the iOS Human Interface Guidelines.
    static let minimumHitTarget: CGFloat = 44
}

// MARK: - Ambient canvas

/// Calm full-screen backdrop that gives floating glass real colour and depth to refract.
///
/// It stays low-contrast so solid telemetry cards read cleanly on top of it, follows light and
/// dark mode, and collapses to the flat system background when Reduce Transparency or Increase
/// Contrast is on.
struct ArgusAmbientBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var base: Color { Color(.systemGroupedBackground) }

    var body: some View {
        Group {
            if reduceTransparency || contrast == .increased {
                base
            } else if #available(iOS 18.0, *) {
                mesh
            } else {
                radial
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    /// How strongly the accent hues tint the base; dark mode needs more to register.
    private var strength: Double {
        colorScheme == .dark ? 1.6 : 1
    }

    @available(iOS 18.0, *)
    private var mesh: some View {
        func tinted(_ color: Color, _ amount: Double) -> Color {
            base.mix(with: color, by: min(amount * strength, 1))
        }
        return MeshGradient(
            width: 3,
            height: 3,
            points: [
                [0, 0], [0.5, 0], [1, 0],
                [0, 0.45], [0.6, 0.38], [1, 0.55],
                [0, 1], [0.5, 1], [1, 1],
            ],
            colors: [
                tinted(.blue, 0.22), tinted(.indigo, 0.12), tinted(.teal, 0.18),
                tinted(.indigo, 0.08), base, tinted(.blue, 0.10),
                tinted(.teal, 0.14), tinted(.blue, 0.06), tinted(.indigo, 0.20),
            ]
        )
    }

    private var radial: some View {
        ZStack {
            base
            RadialGradient(
                colors: [Color.blue.opacity(0.20 * strength), .clear],
                center: .topLeading,
                startRadius: 0,
                endRadius: 520
            )
            RadialGradient(
                colors: [Color.indigo.opacity(0.16 * strength), .clear],
                center: .bottomTrailing,
                startRadius: 0,
                endRadius: 560
            )
            RadialGradient(
                colors: [Color.teal.opacity(0.12 * strength), .clear],
                center: .topTrailing,
                startRadius: 0,
                endRadius: 380
            )
        }
    }
}

// MARK: - Glass container

/// Groups sibling glass surfaces so they render (and blend) as one layer.
///
/// Glass cannot sample other glass, so every set of adjacent `argusGlassSurface` /
/// `argusGlassButtonStyle` views belongs in a single container. On iOS 17–25 it is a plain group.
struct ArgusGlassContainer<Content: View>: View {
    private let spacing: CGFloat?
    private let content: Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

// MARK: - Glass modifiers

extension View {
    /// Puts this view on a floating chrome surface: Liquid Glass on iOS 26+, `.ultraThinMaterial`
    /// on iOS 17–25. Both adapt to Reduce Transparency on their own.
    ///
    /// The surface is the view's background, so pad the content first. Never apply it to a view
    /// that already sits on glass, and wrap sibling surfaces in one `ArgusGlassContainer`.
    func argusGlassSurface(
        in shape: some Shape = Capsule(),
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(ArgusGlassSurfaceModifier(shape: shape, tint: tint, interactive: interactive))
    }

    /// Glass button for chrome-layer actions: `.glass` / `.glassProminent` on iOS 26+,
    /// `.bordered` / `.borderedProminent` on iOS 17–25.
    func argusGlassButtonStyle(prominent: Bool = false) -> some View {
        modifier(ArgusGlassButtonStyleModifier(prominent: prominent))
    }

    /// Softens content as it scrolls under the top bar (iOS 26+; no-op earlier).
    func argusSoftScrollEdge() -> some View {
        modifier(ArgusSoftScrollEdgeModifier())
    }

    /// Pins floating chrome above scrolling content. On iOS 26+ it is a safe-area bar, so the
    /// scroll edge effect extends beneath it; earlier it is a safe-area inset.
    func argusFloatingHeader(@ViewBuilder content: () -> some View) -> some View {
        modifier(ArgusFloatingHeaderModifier(header: content()))
    }

    /// Solid, crisp surface for content-layer cards (metrics, charts, lists). Never glass.
    func argusContentCard(cornerRadius: CGFloat = ArgusTheme.contentCornerRadius) -> some View {
        background(
            ArgusTheme.contentFill,
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
    }
}

private struct ArgusGlassSurfaceModifier<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
                // Custom glass shapes do not define the hit area on their own.
                .contentShape(shape)
        } else {
            content
                .background {
                    shape.fill(.ultraThinMaterial)
                    if let tint {
                        shape.fill(tint.opacity(0.18))
                    }
                }
                .overlay {
                    shape.stroke(Color.primary.opacity(0.10), lineWidth: 0.5)
                }
                .contentShape(shape)
        }
    }
}

private struct ArgusGlassButtonStyleModifier: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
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
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content
        }
    }
}

private struct ArgusFloatingHeaderModifier<Header: View>: ViewModifier {
    let header: Header

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.safeAreaBar(edge: .top, spacing: 0) {
                header
            }
        } else {
            content.safeAreaInset(edge: .top, spacing: 0) {
                header
            }
        }
    }
}
