import AppKit
import SwiftUI

/// The two colors a cover is remembered by. Now Playing lights itself with them,
/// so the page looks like the record that is on.
struct CoverPalette: Equatable, Sendable {
    struct RGB: Equatable, Sendable {
        var red: Double
        var green: Double
        var blue: Double

        var hex: String {
            func byte(_ value: Double) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
            return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
        }

        func mixed(with other: RGB, amount: Double) -> RGB {
            RGB(
                red: red + (other.red - red) * amount,
                green: green + (other.green - green) * amount,
                blue: blue + (other.blue - blue) * amount)
        }
    }

    static let themeID = "cover"

    let main: RGB
    let second: RGB

    /// Reads a 32-pixel copy of the cover. `nil` only when it cannot be drawn.
    init?(cover: CGImage) {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer in
            guard
                let space = CGColorSpace(name: CGColorSpace.sRGB),
                let context = CGContext(
                    data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(cover, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        self.init(rgba: pixels)
    }

    /// Groups pixels by hue and lets vivid ones count for more, because a small
    /// bright shape is what people remember of a mostly dark cover.
    init(rgba pixels: [UInt8]) {
        let hueCount = 12
        var weights = [Double](repeating: 0, count: hueCount)
        var sums = [RGB](repeating: RGB(red: 0, green: 0, blue: 0), count: hueCount)
        var average = RGB(red: 0, green: 0, blue: 0)
        let count = Double(max(pixels.count / 4, 1))
        for index in stride(from: 0, to: pixels.count - 3, by: 4) {
            let color = RGB(
                red: Double(pixels[index]) / 255, green: Double(pixels[index + 1]) / 255, blue: Double(pixels[index + 2]) / 255)
            average.red += color.red / count
            average.green += color.green / count
            average.blue += color.blue / count
            let high = max(color.red, color.green, color.blue)
            let chroma = high - min(color.red, color.green, color.blue)
            guard high > 0.12, chroma / high > 0.18 else { continue }
            let hue: Double =
                if high == color.red {
                    ((color.green - color.blue) / chroma + 6).truncatingRemainder(dividingBy: 6)
                } else if high == color.green {
                    (color.blue - color.red) / chroma + 2
                } else {
                    (color.red - color.green) / chroma + 4
                }
            let bin = Int((hue / 6 * Double(hueCount)).rounded()) % hueCount
            let weight = chroma * chroma
            weights[bin] += weight
            sums[bin].red += color.red * weight
            sums[bin].green += color.green * weight
            sums[bin].blue += color.blue * weight
        }
        func color(_ bin: Int) -> RGB {
            RGB(red: sums[bin].red / weights[bin], green: sums[bin].green / weights[bin], blue: sums[bin].blue / weights[bin])
        }
        let ranked = weights.indices.sorted { weights[$0] > weights[$1] }
        // Black-and-white covers have no hue worth amplifying.
        guard weights[ranked[0]] / count > 0.0015 else {
            main = average
            second = average
            return
        }
        main = color(ranked[0])
        let distant = ranked.dropFirst().first { bin in
            let distance = abs(bin - ranked[0])
            return min(distance, hueCount - distance) >= 2 && weights[bin] > weights[ranked[0]] * 0.2
        }
        second = distant.map(color) ?? main
    }

    /// A theme in the cover's colors. Every shared component reads the theme from
    /// the environment, so controls and progress follow the cover by themselves.
    func theme(for scheme: ColorScheme) -> AppTheme {
        let black = RGB(red: 0, green: 0, blue: 0)
        let white = RGB(red: 1, green: 1, blue: 1)
        let dark = main.mixed(with: black, amount: 0.88)
        let light = main.mixed(with: white, amount: 0.93)
        var accent = main
        if scheme == .dark {
            // A dark accent would vanish on a dark page, so lift it to a usable brightness.
            let lift = max(1, 0.82 / max(main.red, main.green, main.blue, 0.01))
            accent = RGB(red: min(main.red * lift, 1), green: min(main.green * lift, 1), blue: min(main.blue * lift, 1))
        }
        // 3:1 is what a control needs to stand out from the page.
        let page = Color(hex: scheme == .dark ? dark.hex : light.hex) ?? .gray
        let ink = scheme == .dark ? white : black
        for _ in 0..<16 where (Color(hex: accent.hex) ?? .gray).contrastRatio(with: page) < 3 {
            accent = accent.mixed(with: ink, amount: 0.1)
        }
        return AppTheme(
            id: Self.themeID, name: "Cover", description: "Colors of the playing cover",
            primaryHex: accent.hex, secondaryHex: second.hex,
            darkBackgroundHex: dark.hex, lightBackgroundHex: light.hex)
    }
}
