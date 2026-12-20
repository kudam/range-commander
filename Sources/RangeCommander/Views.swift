import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum GlassPalette {
    static func canvasTint(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x202124, opacity: 0.30) : Color(hex: 0xE9EEF5, opacity: 0.30)
    }

    static func chrome(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x292B2E, opacity: 0.94) : Color(hex: 0xF1F3F6, opacity: 0.94)
    }

    static func field(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x3A3B3D, opacity: 0.58) : Color(hex: 0xFFFFFF, opacity: 0.58)
    }

    static func pane(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x1C1E21, opacity: 0.98) : Color(hex: 0xF8F9FB, opacity: 0.97)
    }

    static func table(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x27292C, opacity: 0.99) : Color(hex: 0xFCFCFD, opacity: 0.98)
    }

    static func inactiveSelection(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x44474C) : Color(hex: 0xDCE1E8)
    }

    static let activeOutlineWidth: CGFloat = 1.05

    static func activeOutline(for scheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> Color {
        contrast == .increased ? Color.accentColor : Color.accentColor.opacity(scheme == .dark ? 0.72 : 0.78)
    }

    static func hairlineOpacity(for scheme: ColorScheme, contrast: ColorSchemeContrast) -> Double {
        if contrast == .increased { return scheme == .dark ? 0.5 : 0.6 }
        return scheme == .dark ? 0.10 : 0.22
    }

    /// Increase Contrast darkens (or, in Dark Mode, brightens) every pane line.
    static func hairline(for scheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> Color {
        let opacity = hairlineOpacity(for: scheme, contrast: contrast)
        if scheme == .dark { return Color.white.opacity(opacity) }
        return Color(hex: contrast == .increased ? 0x3E4651 : 0x87909D, opacity: opacity)
    }

    /// The default look keeps the accent tint and a slightly heavier active line. With Increase
    /// Contrast or Differentiate Without Colour the active pane also has a clearly thicker
    /// outline, so it can be told apart without colour. The pane clips the outer half of the
    /// stroke: 3 pt shows as 1.5 pt beside a 0.5 pt inactive line.
    static func paneOutline(isActive: Bool, for scheme: ColorScheme, contrast: ColorSchemeContrast,
                            differentiateWithoutColor: Bool) -> PaneOutlineStyle {
        let accommodates = contrast == .increased || differentiateWithoutColor
        if isActive {
            return PaneOutlineStyle(color: activeOutline(for: scheme, contrast: contrast),
                                    lineWidth: accommodates ? 3 : activeOutlineWidth)
        }
        return PaneOutlineStyle(color: hairline(for: scheme, contrast: contrast), lineWidth: accommodates ? 1 : 0.7)
    }

    /// The selected tab of the active pane continues its outline; it is not clipped.
    static func activeTabOutlineWidth(contrast: ColorSchemeContrast, differentiateWithoutColor: Bool) -> CGFloat {
        contrast == .increased || differentiateWithoutColor ? 1.75 : activeOutlineWidth
    }
}

struct PaneOutlineStyle: Equatable {
    let color: Color
    let lineWidth: CGFloat
}

/// Matches the V16 pane contour: square at the shared/leading edge, rounded at
/// the trailing and lower corners.
struct PaneOutline: Shape {
    var activeTabLeadingEdge: CGFloat
    var activeTabTrailingEdge: CGFloat

    func path(in rect: CGRect) -> Path {
        let topTrailingRadius: CGFloat = 9
        let bottomRadius: CGFloat = 10
        var path = Path()
        // When the selected tab is not first (or is absent), retain the top
        // border before its join instead of leaving that whole segment open.
        path.move(to: CGPoint(x: min(max(activeTabLeadingEdge, 0), rect.maxX), y: 0))
        path.addLine(to: .zero)
        path.addLine(to: CGPoint(x: 0, y: rect.maxY - bottomRadius))
        path.addQuadCurve(to: CGPoint(x: bottomRadius, y: rect.maxY), control: CGPoint(x: 0, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - bottomRadius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRadius), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: topTrailingRadius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - topTrailingRadius, y: 0), control: CGPoint(x: rect.maxX, y: 0))
        path.addLine(to: CGPoint(x: min(max(activeTabTrailingEdge, 0), rect.maxX), y: 0))
        return path
    }
}

struct PaneSurfaceShape: Shape {
    func path(in rect: CGRect) -> Path {
        let topTrailingRadius: CGFloat = 9
        let bottomRadius: CGFloat = 10
        var path = Path()
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: 0, y: rect.maxY - bottomRadius))
        path.addQuadCurve(to: CGPoint(x: bottomRadius, y: rect.maxY), control: CGPoint(x: 0, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - bottomRadius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRadius), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: topTrailingRadius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - topTrailingRadius, y: 0), control: CGPoint(x: rect.maxX, y: 0))
        path.closeSubpath()
        return path
    }
}

struct ActiveTabBoundsPreferenceKey: PreferenceKey {
    static var defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

private extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}

/// Uses AppKit's window backdrop so the native material can sample the actual
/// desktop wallpaper. SwiftUI glass alone only composites with app content.
struct DesktopWindowBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = WindowBackdropEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
    }

    private final class WindowBackdropEffectView: NSVisualEffectView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            makeWindowBackgroundTransparent()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            state = .active
        }

        private func makeWindowBackgroundTransparent() {
            guard let window else { return }
            window.titleVisibility = .hidden
            window.isOpaque = false
            window.backgroundColor = .clear

            // NSHostingView can otherwise leave an opaque backing layer between
            // the window and this behind-window visual effect.
            if let contentView = window.contentView {
                contentView.wantsLayer = true
                contentView.layer?.isOpaque = false
                contentView.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}

struct GlassToolbarButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .regular))
            .padding(.horizontal, 8)
            .frame(minWidth: 28, minHeight: 28, alignment: .center)
            .contentShape(Rectangle())
            .background(
                Color.primary.opacity(configuration.isPressed ? (colorScheme == .dark ? 0.16 : 0.10) : 0),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .opacity(isEnabled ? 1 : 0.5)
    }
}
private struct SecondaryScreenStyle: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .font(.system(size: 13))
            .controlSize(.regular)
            .textFieldStyle(.roundedBorder)
            .background {
                Rectangle().fill(.regularMaterial)
                    .overlay(GlassPalette.chrome(for: colorScheme).opacity(0.78))
            }
    }
}

private struct SecondaryContentStyle: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(GlassPalette.table(for: colorScheme), in: RoundedRectangle(cornerRadius: 8))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(GlassPalette.hairline(for: colorScheme, contrast: contrast), lineWidth: 0.65)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func secondaryScreenStyle() -> some View { modifier(SecondaryScreenStyle()) }
    func secondaryContentStyle() -> some View { modifier(SecondaryContentStyle()) }
}

struct SecondaryEmptyState: View {
    let title: String
    let systemImage: String
    var message: String? = nil

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 26)).foregroundStyle(.secondary)
            Text(title).font(.system(size: 14, weight: .semibold))
            if let message {
                Text(message).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct RangeCommanderPrimaryButton: ViewModifier {
    func body(content: Content) -> some View {
        content.buttonStyle(.glassProminent)
    }
}
