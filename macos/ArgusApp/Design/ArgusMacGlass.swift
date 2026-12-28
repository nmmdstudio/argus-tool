import ArgusCore
import SwiftUI

/// Shared semantic palette for Argus macOS views (never hardcode raw hex in views).
enum ArgusPalette {
    static let cpu: Color = .blue
    static let memoryNominal: Color = .green
    static let memoryWarning: Color = .orange
    static let memoryCritical: Color = .red
    static let netDownload: Color = .teal
    static let netUpload: Color = .indigo
    static let thermal: Color = .red
    static let gpu: Color = .purple
    static let npu: Color = .pink
    static let brightness: Color = .yellow
    static let routeLAN: Color = .blue
    static let routeTailscale: Color = .purple

    static func memoryPressure(_ pressure: MemoryMetrics.Pressure?) -> Color {
        switch pressure {
        case .critical: memoryCritical
        case .warning: memoryWarning
        default: memoryNominal
        }
    }
}

/// Subtle ambient backdrop so macOS 26+/27 Liquid Glass chrome refracts real depth
/// while keeping telemetry cards and charts crisp and legible.
struct ArgusMacAmbientBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if reduceTransparency {
            Color(nsColor: .windowBackgroundColor)
                .ignoresSafeArea()
        } else {
            let base = Color(nsColor: .windowBackgroundColor)
            let glowA = colorScheme == .dark ? Color.blue.opacity(0.14) : Color.blue.opacity(0.08)
            let glowB = colorScheme == .dark ? Color.teal.opacity(0.11) : Color.teal.opacity(0.07)
            let glowC = colorScheme == .dark ? Color.indigo.opacity(0.10) : Color.purple.opacity(0.06)

            ZStack {
                base
                RadialGradient(
                    colors: [glowA, .clear],
                    center: .topLeading,
                    startRadius: 20,
                    endRadius: 560
                )
                RadialGradient(
                    colors: [glowB, .clear],
                    center: .bottomTrailing,
                    startRadius: 20,
                    endRadius: 520
                )
                RadialGradient(
                    colors: [glowC, .clear],
                    center: .topTrailing,
                    startRadius: 40,
                    endRadius: 460
                )
            }
            .ignoresSafeArea()
            .modifier(BackgroundExtensionModifier())
        }
    }
}

private struct BackgroundExtensionModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.backgroundExtensionEffect()
        } else {
            content
        }
    }
}

/// Groups adjacent glass chrome elements so they sample the same shared layer.
struct ArgusGlassContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: Content

    init(spacing: CGFloat = 10, @ViewBuilder content: () -> Content) {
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

/// Applies Liquid Glass on macOS 26+ and falls back to `.ultraThinMaterial` on macOS 14–25.
/// Keep glass strictly on the functional chrome layer (pills, floating bars, controls),
/// never stacked on top of other glass or dense content cards.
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

/// Crisp content-layer card surface (NOT glass — keeps charts and telemetry legible).
struct ArgusContentCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let padding: CGFloat
    @ViewBuilder let content: Content

    init(padding: CGFloat = 14, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        let fill = colorScheme == .dark
            ? Color(nsColor: .controlBackgroundColor).opacity(0.84)
            : Color(nsColor: .controlBackgroundColor).opacity(0.92)
        content
            .padding(padding)
            .background(fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.separator.opacity(colorScheme == .dark ? 0.55 : 0.45), lineWidth: 0.5)
            }
    }
}
