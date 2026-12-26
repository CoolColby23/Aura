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

    func body(content: Content) -> some View {
        if prominent {
            if #available(macOS 26, *) {
                content.buttonStyle(.glassProminent).tint(theme.fillUnderWhite)
            } else {
                content.buttonStyle(.borderedProminent).tint(theme.fillUnderWhite)
            }
        } else if #available(macOS 26, *) {
            // Glass takes on an inherited tint in the active window, which would
            // fill every plain button with the accent under a white label.
            content.buttonStyle(.glass).tint(nil as Color?)
        } else {
            content.buttonStyle(.bordered).tint(nil as Color?)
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
