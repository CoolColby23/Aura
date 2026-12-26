import Foundation
import Testing

@testable import Aura

@Suite("Session continuity")
struct SessionContinuityTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func track(_ id: String = "a", duration: Double = 200) -> TrackMetadata {
        .init(
            identity: .init(persistentID: id), title: id, artist: "Artist", album: nil, duration: duration,
            source: .localFile, appleMusicURL: nil, artworkReference: .embedded(Data([1, 2, 3])))
    }

    private func snapshot(_ track: TrackMetadata?, _ position: Double, at seconds: Double, state: PlaybackState = .playing) -> PlaybackSnapshot {
        .init(track: track, state: track == nil ? .stopped : state, position: position, observedAt: start.addingTimeInterval(seconds), confidence: .high)
    }

    private struct Tally {
        var eligible: [UUID] = []
        var finalized: [PlaybackSession] = []
        mutating func add(_ events: [PlaybackSessionTracker.Event]) {
            for event in events {
                switch event {
                case .eligible(let session): eligible.append(session.id)
                case .finalized(let session): finalized.append(session)
                default: break
                }
            }
        }
    }

    /// Plays from one position to another in one-second polls.
    private func play(
        _ tracker: PlaybackSessionTracker, _ track: TrackMetadata, from: Int, to: Int, at seconds: Double, into tally: inout Tally
    ) async {
        for position in from...to { tally.add(await tracker.ingest(snapshot(track, Double(position), at: seconds + Double(position - from)))) }
    }

    @Test func switchingAwayAndBackCountsOnePlay() async {
        let tracker = PlaybackSessionTracker()
        var tally = Tally()
        await play(tracker, track("a"), from: 0, to: 120, at: 0, into: &tally)
        await play(tracker, track("b"), from: 0, to: 20, at: 121, into: &tally)
        await play(tracker, track("a"), from: 120, to: 199, at: 142, into: &tally)
        for second in 0...3 { tally.add(await tracker.ingest(snapshot(nil, 0, at: 230 + Double(second)))) }
        let plays = tally.finalized.filter { $0.track.identity.persistentID == "a" }
        #expect(tally.eligible.count == 1)
        #expect(Set(plays.map(\.id)).count == 1)
        #expect(plays.allSatisfy { $0.outcome == .played })
        #expect(plays.last?.startedAt == start)
    }

    @Test func aShortDropoutDoesNotCountTheSongTwice() async {
        let tracker = PlaybackSessionTracker()
        var tally = Tally()
        await play(tracker, track(), from: 0, to: 150, at: 0, into: &tally)
        for second in 0...5 { tally.add(await tracker.ingest(snapshot(nil, 0, at: 151 + Double(second)))) }
        await play(tracker, track(), from: 156, to: 190, at: 157, into: &tally)
        #expect(tally.eligible.count == 1)
    }

    @Test func partialListensAddUpAcrossAnInterruption() async {
        let tracker = PlaybackSessionTracker()
        var tally = Tally()
        await play(tracker, track(), from: 0, to: 60, at: 0, into: &tally)
        await play(tracker, track("b"), from: 0, to: 5, at: 61, into: &tally)
        #expect(tally.eligible.isEmpty)
        await play(tracker, track(), from: 60, to: 130, at: 67, into: &tally)
        #expect(tally.eligible.count == 1)
    }

    @Test func playingASongAgainFromTheStartIsANewPlay() async {
        let tracker = PlaybackSessionTracker()
        var tally = Tally()
        await play(tracker, track(), from: 0, to: 150, at: 0, into: &tally)
        await play(tracker, track("b"), from: 0, to: 60, at: 151, into: &tally)
        await play(tracker, track(), from: 0, to: 150, at: 212, into: &tally)
        #expect(Set(tally.eligible).count == 2)
    }

    @Test func aFinishedSongIsNeverContinued() async {
        let tracker = PlaybackSessionTracker()
        var tally = Tally()
        await play(tracker, track(), from: 0, to: 199, at: 0, into: &tally)
        await play(tracker, track("b"), from: 0, to: 40, at: 200, into: &tally)
        await play(tracker, track(), from: 1, to: 199, at: 241, into: &tally)
        #expect(Set(tally.eligible).count == 2)
    }

    @Test func quittingAndReopeningMidSongKeepsOnePlay() async throws {
        let first = PlaybackSessionTracker()
        var tally = Tally()
        await play(first, track(), from: 0, to: 120, at: 0, into: &tally)
        let ended = try #require(await first.shutdown(at: start.addingTimeInterval(120)))
        #expect(ended.outcome == .played)
        let saved = try roundTrip(#require(await first.checkpoint()))
        #expect(saved.active == nil)

        let second = PlaybackSessionTracker()
        await second.restore(saved)
        await play(second, track(), from: 150, to: 190, at: 150, into: &tally)
        #expect(tally.eligible.count == 1)
        #expect(await second.active?.id == ended.id)
    }

    @Test func aCrashMidSongStillFinishesThatPlay() async throws {
        let first = PlaybackSessionTracker()
        var tally = Tally()
        await play(first, track(), from: 0, to: 120, at: 0, into: &tally)
        let saved = try roundTrip(#require(await first.checkpoint()))
        let id = try #require(saved.active?.id)

        let second = PlaybackSessionTracker()
        await second.restore(saved)
        tally.add(await second.ingest(snapshot(track("b"), 3, at: 900)))
        #expect(tally.finalized.map(\.id) == [id])
        #expect(tally.finalized.first?.outcome == .played)
        // The hours Aura was closed never count as listening.
        #expect((tally.finalized.first?.accumulatedPlayTime ?? 0) <= 122)
    }

    @Test func aRestoredSongPlayedAgainLaterIsANewPlay() async throws {
        let first = PlaybackSessionTracker()
        var tally = Tally()
        await play(first, track(), from: 0, to: 120, at: 0, into: &tally)
        let saved = try #require(await first.checkpoint())
        let second = PlaybackSessionTracker()
        await second.restore(saved)
        await play(second, track(), from: 0, to: 130, at: 7_200, into: &tally)
        #expect(tally.finalized.count == 1)
        #expect(Set(tally.eligible).count == 2)
    }

    private func roundTrip(_ checkpoint: PlaybackSessionTracker.Checkpoint) throws -> PlaybackSessionTracker.Checkpoint {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SessionCheckpointStore(storeURL: directory.appendingPathComponent("Aura.store"))
        store.save(.init(tracker: checkpoint, approvedSessionIDs: []))
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let loaded = try #require(store.load()?.tracker)
        #expect(loaded.active?.track.artworkReference == nil)
        return loaded
    }
}
