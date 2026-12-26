import Foundation
import SwiftUI
import Testing

@testable import Aura

@Suite("Now Playing home")
@MainActor
struct NowPlayingHomeTests {
    private func pixels(_ groups: [(count: Int, red: UInt8, green: UInt8, blue: UInt8)]) -> [UInt8] {
        groups.flatMap { group in (0..<group.count).flatMap { _ in [group.red, group.green, group.blue, 255] } }
    }

    private func play(_ title: String, _ artist: String, at date: Date, heard: Double = 180, outcome: SessionOutcome = .submitted) -> ActivityRecord {
        let track = TrackMetadata(
            identity: .init(persistentID: UUID().uuidString), title: title, artist: artist, album: nil, duration: 200,
            source: .appleMusicCatalog, appleMusicURL: nil, artworkReference: nil)
        return ActivityRecord(
            session: .init(
                id: UUID(), track: track, startedAt: date, accumulatedPlayTime: heard, lastPosition: heard, eligibility: .listening,
                outcome: outcome))
    }

    @Test("A small vivid shape sets the color of a mostly dark cover")
    func vividShape() {
        let palette = CoverPalette(rgba: pixels([(900, 12, 12, 14), (124, 220, 30, 40)]))
        #expect(palette.main.red > 0.8 && palette.main.green < 0.2)
    }

    @Test("Black-and-white covers stay neutral")
    func neutral() {
        let palette = CoverPalette(rgba: pixels([(512, 20, 20, 20), (512, 230, 230, 230)]))
        #expect(abs(palette.main.red - palette.main.blue) < 0.01)
        #expect(palette.main == palette.second)
    }

    @Test(
        "Controls stand out from the page for any cover",
        arguments: [(0, 0, 0), (255, 255, 255), (250, 240, 60), (10, 10, 90), (128, 128, 128), (200, 230, 90)] as [(UInt8, UInt8, UInt8)])
    func contrast(color: (UInt8, UInt8, UInt8)) {
        let palette = CoverPalette(rgba: pixels([(1024, color.0, color.1, color.2)]))
        for scheme in [ColorScheme.light, .dark] {
            let theme = palette.theme(for: scheme)
            #expect(theme.primaryColor.contrastRatio(with: theme.canvas(for: scheme)) >= 3)
            #expect(Color.white.contrastRatio(with: theme.fillUnderWhite) >= 4.5)
        }
    }

    @Test("The shelf shows each song once, newest first, up to its limit")
    func shelf() {
        let now = Date()
        let plays = [
            play("A", "One", at: now), play("a", "one", at: now.addingTimeInterval(-10)),
            play("B", "One", at: now.addingTimeInterval(-20)), play("A", "Two", at: now.addingTimeInterval(-30)),
        ]
        #expect(HomeListening.shelf(plays).map(\.title) == ["A", "B", "A"])
        #expect(HomeListening.shelf(plays, limit: 2).count == 2)
        #expect(HomeListening.shelf([]).isEmpty)
    }

    @Test("Totals separate today from the week and leave out skips")
    func totals() {
        let calendar = Calendar(identifier: .gregorian)
        let noon = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 12))!
        let listening = HomeListening(
            records: [
                play("A", "One", at: noon), play("B", "Two", at: noon.addingTimeInterval(-86_400)),
                play("C", "Two", at: noon.addingTimeInterval(-172_800)), play("D", "Three", at: noon, heard: 4, outcome: .skipped),
            ], now: noon, calendar: calendar)
        #expect(listening.today == .init(listens: 1, seconds: 180))
        #expect(listening.week == .init(listens: 3, seconds: 540))
        #expect(listening.topArtist == "Two")
        #expect(HomeListening.time(540) == "9 min")
        #expect(HomeListening.time(7_500) == "2 hr 5 min")
    }
}
