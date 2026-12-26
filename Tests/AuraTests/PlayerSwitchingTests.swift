import Foundation
import SwiftData
import Testing

@testable import Aura

private func track(_ id: String, platform: PlaybackPlatform = .spotify, title: String? = nil) -> TrackMetadata {
    .init(
        identity: .init(persistentID: id), title: title ?? id, artist: "Artist", album: nil, duration: 200,
        source: .localFile, appleMusicURL: nil, artworkReference: nil, platform: platform)
}

/// Several players open at once, and players that were paused before Aura opened.
@Suite("Switching players")
struct PlayerSwitchingTests {
    private func snapshot(_ track: TrackMetadata?, _ position: Double, _ state: PlaybackState, at seconds: Double = 0) -> PlaybackSnapshot {
        .init(
            track: track, state: state, position: position, observedAt: Date(timeIntervalSince1970: 1_000_000 + seconds), confidence: .high)
    }

    private func monitor(_ music: ScriptedPlayer, _ spotify: ScriptedPlayer) -> PlaybackMonitor {
        let clock = ClosureAppClock(now: { Date() }, sleep: { _ in try await Task.sleep(for: .milliseconds(1)) })
        return PlaybackMonitor(credentials: CredentialStore(), clock: clock, providers: [.appleMusic: music, .spotify: spotify])
    }

    /// The first update whose song or state differs from what came before it.
    private func updates(_ monitor: PlaybackMonitor, count: Int) async -> [PlaybackSnapshot] {
        var values: [PlaybackSnapshot] = []
        for await update in await monitor.snapshots() {
            values.append(update.playback)
            if values.count == count { break }
        }
        await monitor.stop()
        return values
    }

    @Test(.timeLimit(.minutes(1))) func pausingSpotifyDoesNotSwitchToAPausedAppleMusic() async {
        let music = ScriptedPlayer(.appleMusic, [.init(snapshot(track("music", platform: .appleMusic), 150, .paused), .available)])
        let spotify = ScriptedPlayer(
            .spotify, [.init(snapshot(track("spotify"), 20, .playing), .available), .init(snapshot(track("spotify"), 23, .paused), .available)])
        let values = await updates(monitor(music, spotify), count: 12)
        #expect(Set(values.compactMap { $0.track?.identity.persistentID }) == ["spotify"])
    }

    @Test(.timeLimit(.minutes(1))) func aMissedAnswerFromSpotifyHoldsItsSong() async {
        for musicState in [ProviderReading(nil, .inactive), .init(snapshot(track("music", platform: .appleMusic), 150, .paused), .available)] {
            let music = ScriptedPlayer(.appleMusic, [musicState])
            let playing = ProviderReading(snapshot(track("spotify"), 20, .playing), .available)
            let spotify = ScriptedPlayer(.spotify, [playing, .init(nil, .notResponding), playing])
            let values = await updates(monitor(music, spotify), count: 12)
            #expect(!values.contains { $0.track?.identity.persistentID == "music" })
            #expect(!values.contains { $0.track == nil && $0.confidence == .high })
        }
    }

    @Test(.timeLimit(.minutes(1))) func aSecondPlayerStartingDoesNotInterruptTheFirst() async {
        let other = track("music", platform: .appleMusic)
        let music = ScriptedPlayer(.appleMusic, [.init(nil, .inactive), .init(nil, .inactive), .init(snapshot(other, 1, .playing), .available)])
        let spotify = ScriptedPlayer(.spotify, [.init(snapshot(track("spotify"), 20, .playing), .available)])
        let values = await updates(monitor(music, spotify), count: 12)
        #expect(Set(values.compactMap { $0.track?.identity.persistentID }) == ["spotify"])
    }

    @Test func aSongPausedBeforeAuraOpenedIsNotAPlay() async {
        let tracker = PlaybackSessionTracker()
        var events: [PlaybackSessionTracker.Event] = []
        for second in stride(from: 0.0, through: 60, by: 5) { events += await tracker.ingest(snapshot(track("a"), 150, .paused, at: second)) }
        events += await tracker.ingest(snapshot(track("b"), 0, .playing, at: 65))
        for event in events {
            switch event {
            case .eligible: Issue.record("A song that never played qualified for Last.fm")
            case .finalized(let session): #expect(session.accumulatedPlayTime == 0)
            default: break
            }
        }
    }

    @Test func aSongResumedAfterAuraOpenedCountsWhatCameBefore() async {
        let tracker = PlaybackSessionTracker()
        var eligible = 0
        func ingest(_ position: Double, _ state: PlaybackState, _ second: Double) async {
            for event in await tracker.ingest(snapshot(track("a"), position, state, at: second)) { if case .eligible = event { eligible += 1 } }
        }
        await ingest(90, .paused, 0)
        await ingest(90, .paused, 5)
        #expect(eligible == 0)
        for second in 0...15 { await ingest(90 + Double(second), .playing, 6 + Double(second)) }
        #expect(eligible == 1)
        #expect(await tracker.active?.accumulatedPlayTime ?? 0 < 110)
    }

    /// Counts how often a song first seen paused at 150 of 200 seconds qualifies once it plays.
    private func timesQualified(after interruption: (inout PlaybackSessionTracker) async throws -> Void) async rethrows -> Int {
        var tracker = PlaybackSessionTracker()
        _ = await tracker.ingest(snapshot(track("a"), 150, .paused))
        try await interruption(&tracker)
        var eligible = 0
        for second in 0...5 {
            for event in await tracker.ingest(snapshot(track("a"), 150 + Double(second), .playing, at: 20 + Double(second))) {
                if case .eligible = event { eligible += 1 }
            }
        }
        return eligible
    }

    @Test func aPausedSongKeepsItsPlaceWhenAuraRestarts() async throws {
        let times = try await timesQualified { tracker in
            let saved = try JSONEncoder().encode(try #require(await tracker.checkpoint()))
            tracker = PlaybackSessionTracker()
            await tracker.restore(try JSONDecoder().decode(PlaybackSessionTracker.Checkpoint.self, from: saved))
        }
        #expect(times == 1)
    }

    @Test func aPausedSongKeepsItsPlaceWhenAnotherPlaysInBetween() async {
        let times = await timesQualified { tracker in
            _ = await tracker.ingest(snapshot(track("b"), 0, .playing, at: 5))
        }
        #expect(times == 1)
    }

    @Test func rewindingAPausedSongBeforePlayingItEarnsNothing() async {
        let tracker = PlaybackSessionTracker()
        _ = await tracker.ingest(snapshot(track("a"), 150, .paused))
        _ = await tracker.ingest(snapshot(track("a"), 0, .paused, at: 3))
        _ = await tracker.ingest(snapshot(track("a"), 1, .playing, at: 5))
        #expect(await tracker.active?.accumulatedPlayTime ?? 99 <= 2)
    }
}

@MainActor
@Suite("Restoring a backup")
struct RestoringBackupTests {
    private func session(_ title: String, _ id: String, artist: String = "Artist") -> PlaybackSession {
        .init(
            id: UUID(), track: track(id, title: title), startedAt: .now, accumulatedPlayTime: 120, lastPosition: 120,
            eligibility: .eligible, outcome: .played)
    }

    private func preferences() -> Preferences {
        Preferences(defaults: UserDefaults(suiteName: temporarySuite(UUID().uuidString))!)
    }

    @Test func restoringOverTheSamePlaysKeepsThemAll() throws {
        let store = try PersistenceStore(inMemory: true), preferences = preferences()
        for index in 0..<20 {
            let play = session("Song \(index)", "s\(index)")
            store.record(play)
            store.enqueue(play)
        }
        let backup = try BackupService.decode(BackupService.encode(BackupService.make(store: store, preferences: preferences)))
        try BackupService.restore(backup, store: store, preferences: preferences)
        #expect(try store.context.fetchCount(FetchDescriptor<ActivityRecord>()) == 20)
        #expect(try store.context.fetchCount(FetchDescriptor<ScrobbleRecord>()) == 20)
        #expect(try Set(store.context.fetch(FetchDescriptor<ActivityRecord>()).map(\.title)).count == 20)
    }

    @Test func aBackupWithAnUntitledPlayStillRestores() throws {
        let store = try PersistenceStore(inMemory: true), preferences = preferences()
        store.record(session("Song", "a"))
        store.record(session("", "b"))
        let backup = try BackupService.make(store: store, preferences: preferences)
        #expect(throws: Never.self) { try BackupService.restore(backup, store: store, preferences: preferences) }
        #expect(try store.context.fetchCount(FetchDescriptor<ActivityRecord>()) == 2)
    }
}

struct ProviderReading: Sendable {
    let playback: PlaybackSnapshot?
    let health: ProviderHealth
    init(_ playback: PlaybackSnapshot?, _ health: ProviderHealth) { self.playback = playback; self.health = health }
}

/// Gives each reading in turn, then repeats the last.
actor ScriptedPlayer: PlaybackProvider {
    let id: PlaybackProviderID
    private var readings: [ProviderReading]
    init(_ id: PlaybackProviderID, _ readings: [ProviderReading]) { self.id = id; self.readings = readings }
    func snapshot() async -> ProviderSnapshot {
        let next = readings.count > 1 ? readings.removeFirst() : readings[0]
        return .init(provider: id, playback: next.playback, health: next.health, observedAt: .now)
    }
}
