import SwiftUI

extension View {
    /// The one surface: a soft fill that lets the page's color through. It has no
    /// outline and no glow, so covers stay the brightest thing on a page.
    func auraSurface(radius: CGFloat = BrandRadius.md) -> some View {
        background(.primary.opacity(0.06), in: .rect(cornerRadius: radius, style: .continuous))
    }

    func auraButton(prominent: Bool = false) -> some View {
        modifier(AuraButtonModifier(prominent: prominent))
    }

    /// The page canvas: the theme's canvas color, lit softly from the top
    /// corner. One light source, never a pattern of blobs.
    func auraPanelBackground() -> some View {
        modifier(AuraPanelBackground())
    }

    /// The small label above a value.
    func auraLabel() -> some View {
        font(BrandTypography.label)
            .foregroundStyle(.secondary)
    }
}

private struct AuraButtonModifier: ViewModifier {
    let prominent: Bool
    @Environment(\.appTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlActiveState) private var controlActiveState

    func body(content: Content) -> some View {
        if prominent {
            // Cover colors range from near white to near black, so the label is
            // chosen against the fill. A window in the background drops the fill.
            let label = content.foregroundStyle(isEnabled && controlActiveState != .inactive ? AnyShapeStyle(theme.onPrimaryColor) : AnyShapeStyle(.secondary))
            if #available(macOS 26, *) {
                label.buttonStyle(.glassProminent).tint(theme.primaryColor)
            } else {
                label.buttonStyle(.borderedProminent).tint(theme.primaryColor)
            }
        } else if #available(macOS 26, *) {
            content.buttonStyle(.glass)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

private struct AuraPanelBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme

    func body(content: Content) -> some View {
        content.background {
            ZStack {
                theme.canvas(for: colorScheme)
                RadialGradient(
                    colors: [theme.secondaryColor.opacity(colorScheme == .dark ? 0.12 : 0.10), .clear],
                    center: .topTrailing,
                    startRadius: 0,
                    endRadius: 720
                )
                RadialGradient(
                    colors: [theme.primaryColor.opacity(colorScheme == .dark ? 0.08 : 0.05), .clear],
                    center: .bottomLeading,
                    startRadius: 0,
                    endRadius: 640
                )
            }
            .ignoresSafeArea()
        }
    }
}
