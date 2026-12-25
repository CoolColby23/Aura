import AppKit
import SwiftUI

/// The Aura palette. Values are canonical in `brand/design-tokens.md`; change them
/// there first, then here and in `iOS/CompanionTheme.swift`.
enum BrandColors {
    // The Aura sweep. Warm entry through to cool exit; used for the halo mark and
    // live playback state, and nowhere else.
    static let peach = Color(hex: "#FFC49B")!
    static let blush = Color(hex: "#FF9AA8")!
    static let lilac = Color(hex: "#A78BFA")!
    static let indigo = Color(hex: "#5B5BF5")!

    /// Indigo dark enough to serve as body text on a light surface (6.05:1 on Haze).
    static let indigoText = Color(hex: "#4B45E0")!

    // Neutrals, tinted very slightly violet so they sit under the sweep cleanly.
    static let ink = Color(hex: "#121219")!
    static let graphite = Color(hex: "#55546B")!
    static let haze = Color(hex: "#F7F6FB")!
    static let veil = Color.white
    static let dusk = Color(hex: "#0F0F17")!
    static let onyx = Color(hex: "#17171F")!
    static let vapor = Color(hex: "#A9A7BC")!

    /// The four sweep stops in order, closed back to Peach so an angular gradient
    /// has no seam.
    static let sweepStops: [Color] = [peach, blush, lilac, indigo, peach]

    /// The halo sweep as an angular gradient. `angle` drives the motion signature.
    static func sweep(angle: Angle = .zero) -> AngularGradient {
        AngularGradient(
            gradient: Gradient(stops: [
                .init(color: peach, location: 0.00),
                .init(color: blush, location: 0.22),
                .init(color: lilac, location: 0.48),
                .init(color: indigo, location: 0.74),
                .init(color: peach, location: 1.00),
            ]),
            center: .center,
            angle: angle
        )
    }

    // Status colors resolve per appearance so body-size text clears WCAG AA on
    // whichever canvas it lands on. See the status table in the brand guide.
    static let success = adaptive(light: "#0F7A43", dark: "#3FD483")
    static let warning = adaptive(light: "#8A5300", dark: "#F0A93B")
    static let error = adaptive(light: "#B3242E", dark: "#FF7A85")
    static let neutral = adaptive(light: "#5A5970", dark: "#A9A7BC")

    /// Separation is normally a material step or a glow. This hairline is the
    /// fallback for the few places where neither is possible.
    static let hairline = adaptiveColor(
        light: NSColor.black.withAlphaComponent(0.06),
        dark: NSColor.white.withAlphaComponent(0.08)
    )

    private static func adaptive(light: String, dark: String) -> Color {
        adaptiveColor(light: NSColor(Color(hex: light)!), dark: NSColor(Color(hex: dark)!))
    }

    private static func adaptiveColor(light: NSColor, dark: NSColor) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            })
    }
}

enum BrandSpacing {
    static let xs: CGFloat = 6
    static let sm: CGFloat = 10
    static let md: CGFloat = 16
    static let lg: CGFloat = 24
    static let xl: CGFloat = 32
    static let xxl: CGFloat = 44
    static let xxxl: CGFloat = 60
}

/// All rounding is continuous — never `.circular`, which is the default for
/// `RoundedRectangle` and `.rect(cornerRadius:)` and so has to be asked for
/// explicitly at every call site.
///
/// `xxs` and `xs` exist for the sub-chip details that would otherwise reach for a
/// literal; nothing card-sized or larger is squarer than `sm`.
enum BrandRadius {
    static let xxs: CGFloat = 6
    static let xs: CGFloat = 8
    static let sm: CGFloat = 12
    static let md: CGFloat = 18
    static let lg: CGFloat = 26
    static let xl: CGFloat = 34
    static let xxl: CGFloat = 44

    /// Symbol tiles — the small tinted squares that front service cards, queue
    /// rows, metrics, and command-palette results — hold a constant corner-to-edge
    /// ratio rather than a fixed radius, so a 28-point menu-bar tile and a
    /// 36-point card tile read as the same shape. Sizes are in `BrandMetrics`.
    static func tile(_ size: CGFloat) -> CGFloat { (size * 0.28).rounded() }
}

/// Measurements for the small components that repeat across the app: the status
/// dot, the tinted status capsule, the symbol tile, a card's interior, and the
/// gap between sibling cards.
///
/// The scales above answer "how far apart"; these answer "how big is this
/// particular thing". They are named because every one of them used to be a
/// literal at its call site, and the call sites had drifted — four status-dot
/// diameters, five capsule paddings, and seven card paddings all describing the
/// same component. A new call site should inherit the decision, not re-guess it.
enum BrandMetrics {
    /// The filled dot in front of a connection status label.
    static let statusDot: CGFloat = 7

    /// The interior of a tinted status or tag capsule — the `caption2`-sized
    /// chips that label a queue state, an outcome, a source, or a connection.
    static let capsuleHorizontal: CGFloat = 9
    static let capsuleVertical: CGFloat = 5

    /// Symbol tiles. Three sizes, by the surface the tile sits on: a card in a
    /// grid, a list row or command result, and the narrow menu-bar panel.
    /// `BrandRadius.tile` keeps all three the same shape.
    static let tileLarge: CGFloat = 36
    static let tileMedium: CGFloat = 32
    static let tileSmall: CGFloat = 28

    /// Card interiors. `compact` is for the narrow menu-bar and sidebar columns,
    /// `spacious` for panel-scale surfaces such as an onboarding step; every
    /// other card takes the standard value.
    static let cardPaddingCompact: CGFloat = 12
    static let cardPadding = BrandSpacing.md
    static let cardPaddingSpacious = BrandSpacing.lg

    /// Between a heading and the caption directly beneath it.
    static let titleDetailSpacing: CGFloat = 3

    /// Between the stacked blocks inside a card.
    static let cardContentSpacing: CGFloat = 12

    /// Grid gutters, and the gap between sibling cards in a stack.
    static let gridSpacing: CGFloat = 14

    /// The trailing status-and-timestamp column of a list row. The queue, local
    /// history, and Last.fm history rows can appear one under another, so they
    /// reserve the same width and their timestamps line up.
    static let rowTrailingColumn: CGFloat = 124

    /// The outer padding of a scrolling detail screen, so switching sidebar
    /// sections does not shift the content inset.
    static let screenPadding = BrandSpacing.xl

    /// Between the blocks of a page: the header, then each titled section.
    static let sectionSpacing = BrandSpacing.xl

    /// The leading inset of a divider inside a row group, so it starts under the
    /// row's text rather than under its artwork or symbol tile.
    static let rowDividerInset: CGFloat = 60

    /// The now-playing artwork on the dashboard stage, wide and narrow.
    static let stageArtwork: CGFloat = 264
    static let stageArtworkCompact: CGFloat = 200

    /// The artwork thumbnail at the front of a history or queue row.
    static let rowArtwork: CGFloat = 40
}

enum BrandTypography {
    static let heroTitle = Font.system(size: 40, weight: .bold, design: .rounded)
    /// The large title that opens every dashboard page. The window toolbar no
    /// longer repeats it, so this is the one place a page names itself.
    static let pageTitle = Font.system(size: 30, weight: .bold, design: .rounded)
    static let sectionTitle = Font.system(size: 24, weight: .semibold, design: .rounded)
    static let cardTitle = Font.system(size: 18, weight: .semibold, design: .rounded)
    /// A heading for a group of rows or a surface within a page.
    static let groupTitle = Font.system(size: 15, weight: .semibold, design: .rounded)
    /// Headline numbers — listen counts, minutes, the recap. Always paired with
    /// `.monospacedDigit()` so a changing value does not jitter.
    static let statValue = Font.system(size: 30, weight: .semibold, design: .rounded)
    static let body = Font.system(size: 15, weight: .regular, design: .rounded)
    static let caption = Font.system(size: 12, weight: .medium, design: .rounded)
    /// All-caps label. Applied through `auraEyebrow()`, which adds the 1.05
    /// tracking the brand guide specifies for capitals.
    static let eyebrow = Font.system(size: 11, weight: .semibold, design: .rounded)
    static let mono = Font.system(size: 12, weight: .regular, design: .monospaced)
}

/// Elevation is a tinted glow, never a hard black drop shadow.
///
/// Applied by `auraCard` and `auraHeroGlow` in `Compatibility.swift`. The tint is
/// the active theme's primary rather than a fixed indigo, so custom themes stay
/// coherent instead of glowing the wrong colour.
enum BrandElevation {
    case low, high

    var radius: CGFloat { self == .low ? 12 : 28 }
    var y: CGFloat { self == .low ? 4 : 10 }

    func color(tint: Color, scheme: ColorScheme) -> Color {
        switch (self, scheme) {
        case (.low, .dark): tint.opacity(0.22)
        case (.low, _): tint.opacity(0.10)
        case (.high, .dark): tint.opacity(0.30)
        case (.high, _): tint.opacity(0.14)
        }
    }
}

/// The Aura halo: a soft gradient ring with a small core, drawn natively so it
/// stays crisp at every size. The glow is part of the mark, not a shadow behind it.
struct BrandMark: View {
    var monochrome = false
    /// Rotates the sweep. Driven by `SweepingBrandMark`; static callers leave it at zero.
    var sweep: Angle = .zero

    @Environment(\.appTheme) private var theme

    // Proportions match brand/aura-symbol.svg on its 64-point canvas.
    private let ringDiameter: CGFloat = 46.0 / 64.0
    private let ringWidth: CGFloat = 5.5 / 64.0
    private let glowWidth: CGFloat = 8.0 / 64.0
    private let glowBlur: CGFloat = 3.4 / 64.0
    private let coreDiameter: CGFloat = 11.0 / 64.0

    var body: some View {
        GeometryReader { proxy in
            let size = min(proxy.size.width, proxy.size.height)
            ZStack {
                if monochrome {
                    ring(size: size, width: ringWidth, shading: AnyShapeStyle(Color.primary))
                    core(size: size, shading: AnyShapeStyle(Color.primary))
                } else {
                    ring(size: size, width: glowWidth, shading: shading)
                        .blur(radius: size * glowBlur)
                        .opacity(0.45)
                    ring(size: size, width: ringWidth, shading: shading)
                    core(size: size, shading: shading)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityLabel("Aura")
    }

    private var shading: AnyShapeStyle { theme.haloShading(angle: sweep) }

    private func ring(size: CGFloat, width: CGFloat, shading: AnyShapeStyle) -> some View {
        Circle()
            .stroke(shading, lineWidth: size * width)
            .frame(width: size * ringDiameter, height: size * ringDiameter)
    }

    private func core(size: CGFloat, shading: AnyShapeStyle) -> some View {
        Circle()
            .fill(shading)
            .frame(width: size * coreDiameter, height: size * coreDiameter)
    }
}

extension AppTheme {
    /// The halo's shading: the brand sweep for the default theme, and a two-stop
    /// sweep in the theme's own colors otherwise, so custom themes still tint the
    /// mark and the live artwork glow.
    func haloShading(angle: Angle = .zero) -> AnyShapeStyle {
        if id == AppTheme.defaultID { return AnyShapeStyle(BrandColors.sweep(angle: angle)) }
        return AnyShapeStyle(
            AngularGradient(
                gradient: Gradient(colors: [secondaryColor, primaryColor, secondaryColor]),
                center: .center,
                angle: angle
            )
        )
    }
}

/// The brand motion signature: one revolution of the sweep every 12 seconds,
/// while and only while something is playing. Freezes in place — never hides —
/// under Reduce Motion or in a window the person is not using, where it would
/// only cost power. Shared by the halo mark and the live artwork glow so the
/// two always turn together.
struct BrandSweep<Content: View>: View {
    var isPlaying: Bool
    @ViewBuilder var content: (Angle) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState

    /// One revolution every 12 seconds.
    static var period: TimeInterval { 12 }
    /// The sweep turns 30° a second behind a blur, so 12 frames look the same as
    /// 30 and cost far less.
    static var frameInterval: TimeInterval { 1.0 / 12.0 }

    var body: some View {
        TimelineView(
            .animation(
                minimumInterval: isTurning ? Self.frameInterval : 1_000_000,
                paused: !isTurning
            )
        ) { context in
            content(sweepAngle(at: context.date))
        }
    }

    private var isTurning: Bool { isPlaying && !reduceMotion && controlActiveState != .inactive }

    private func sweepAngle(at date: Date) -> Angle {
        guard isPlaying, !reduceMotion else { return .zero }
        let phase = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period)
        return .degrees(phase / Self.period * 360)
    }
}

struct SweepingBrandMark: View {
    var isPlaying = false
    var monochrome = false

    var body: some View {
        BrandSweep(isPlaying: isPlaying) { angle in
            BrandMark(monochrome: monochrome, sweep: angle)
        }
    }
}

/// A template image for macOS status items.
///
/// `MenuBarExtra` labels are hosted by AppKit, so use an image-backed view here
/// instead of `Canvas`. Marking the image as a template lets macOS apply the
/// correct menu-bar tint for the current appearance and selection state.
struct MenuBarBrandMark: View {
    var body: some View {
        Image(nsImage: Self.image)
    }

    private static let statusItemSize = NSSize(width: 18, height: 18)

    static let image: NSImage = {
        guard
            let url = menuBarSymbolURL(),
            let image = NSImage(contentsOf: url)
        else {
            let fallback =
                NSImage(systemSymbolName: "circle.circle", accessibilityDescription: "Aura")
                ?? NSImage(size: statusItemSize)
            fallback.size = statusItemSize
            fallback.isTemplate = true
            return fallback
        }

        // MenuBarExtra uses the NSImage's intrinsic point size when sizing its
        // AppKit status item. The SVG is authored on a 64 × 64 canvas, so a
        // SwiftUI frame alone leaves AppKit with an oversized 64-point label.
        image.size = statusItemSize
        image.isTemplate = true
        return image
    }()

    /// Do not use `Bundle.module` while constructing the menu-bar label. SwiftPM's
    /// generated accessor traps when a damaged or concurrently replaced app bundle
    /// is missing its resource bundle, which would make a cosmetic asset prevent
    /// the entire app from launching. The system symbol remains a safe fallback.
    private static func menuBarSymbolURL() -> URL? {
        let fileName = "aura-symbol-mono.svg"
        if let resourceURL = Bundle.main.resourceURL {
            let packagedBundleURL = resourceURL.appendingPathComponent("Aura_Aura.bundle")
            if let packagedBundle = Bundle(url: packagedBundleURL),
                let url = packagedBundle.url(forResource: "aura-symbol-mono", withExtension: "svg")
            {
                return url
            }
            let directURL = resourceURL.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: directURL.path) { return directURL }
        }
        return nil
    }
}
