import ArgusShared
import SwiftUI

/// Argus iOS design layer — the app's single theme file (SYSTEM.md §7).
///
/// v3 native-first rules enforced here:
///   - System surfaces and the system accent only. No brand colours, no gradients, no
///     ambient mesh backgrounds — content sits on the system grouped background.
///   - Metric hues (Activity Monitor convention) appear on sparklines and icons ONLY,
///     never on value text.
///   - Spacing and corner radii come from `Space` / `Radius`; views never use literals.
///   - Status is a 6×6 square plus a word — colour is never the only signal.
///   - Chrome that floats over rich content (camera controls) is Liquid Glass on iOS 26+
///     with an `.ultraThinMaterial` fallback on iOS 17–25. Content is never glass.

enum ArgusTheme {
    /// Spacing scale (SYSTEM.md §2.4): 4, 8, 12, 16, 24, 32, 48. Nothing else.
    enum Space {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
        static let xxxl: CGFloat = 48
    }

    /// Corner radii (SYSTEM.md §2.4): tags 4, cards and panels 8, sheets 12.
    enum Radius {
        static let sm: CGFloat = 4
        static let md: CGFloat = 8
        static let lg: CGFloat = 12
    }

    /// Smallest interactive target, per the iOS Human Interface Guidelines.
    static let minimumHitTarget: CGFloat = 44

    /// Edge length of the status square (SYSTEM.md §4 Status: 6 px square + word).
    static let statusSquareSide: CGFloat = 6

    // MARK: Surfaces and lines — system colours only

    /// Fill for solid content cards on the grouped background.
    static let contentFill = Color(.secondarySystemGroupedBackground)
    /// Hairline dividers and neutral tag borders.
    static let hairline = Color(.separator)
    /// The one accent: the system accent. Argus has no brand colour.
    static let accent = Color.accentColor

    // MARK: Metric hues — sparklines and icons ONLY, never value text

    static let cpu = Color(.systemBlue)
    static let memory = Color(.systemGreen)
    static let gpu = Color(.systemPurple)
    static let network = Color(.systemTeal)
    static let temperature = Color(.systemOrange)

    // MARK: Status colours — always paired with a word or shape

    static let ok = Color(.systemGreen)
    static let warn = Color(.systemOrange)
    static let bad = Color(.systemRed)
    static let destructive = bad
    static let positive = ok

    /// Memory pressure maps onto the status roles.
    static func memoryPressure(_ pressure: MemoryMetrics.Pressure) -> Color {
        switch pressure {
        case .nominal: ok
        case .warning: warn
        case .critical: bad
        }
    }

    /// Connection state maps onto the status roles; disconnected stays neutral.
    static func connection(_ state: SyncConnectionState) -> Color {
        switch state {
        case .connected: ok
        case .connecting: warn
        case .failed: bad
        case .disconnected: Color(.systemGray)
        }
    }
}

// MARK: - Status and tag components

/// Status indicator: a 6×6 square plus a word (SYSTEM.md §4 Status). Colour is never the
/// only signal, and nothing glows or pulses.
struct ArgusStatusSquare: View {
    let color: Color
    let word: String

    var body: some View {
        HStack(spacing: ArgusTheme.Space.xs) {
            Rectangle()
                .fill(color)
                .frame(width: ArgusTheme.statusSquareSide, height: ArgusTheme.statusSquareSide)
            Text(word)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Neutral tag: text with a 1 px hairline border and `Radius.sm` corners (SYSTEM.md §4
/// Tag). Never a filled coloured pill — route, permission, project and transport labels
/// all use this.
struct ArgusNeutralTag: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, ArgusTheme.Space.sm)
            .padding(.vertical, ArgusTheme.Space.xs)
            .background(
                RoundedRectangle(cornerRadius: ArgusTheme.Radius.sm, style: .continuous)
                    .stroke(ArgusTheme.hairline, lineWidth: 1)
            )
    }
}

// MARK: - Glass container

/// Groups sibling glass surfaces so they render (and blend) as one layer. Only for chrome
/// floating over rich content (camera controls) — never for content. Glass cannot sample
/// other glass, so adjacent glass views share one container. On iOS 17–25 it is a plain group.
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
    /// The shape must be `InsettableShape` so the fallback can stroke inside its bounds.
    func argusGlassSurface(
        in shape: some InsettableShape = Capsule(),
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
    func argusContentCard(cornerRadius: CGFloat = ArgusTheme.Radius.md) -> some View {
        background(
            ArgusTheme.contentFill,
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
    }
}

private struct ArgusGlassSurfaceModifier<S: InsettableShape>: ViewModifier {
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
                    shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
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
