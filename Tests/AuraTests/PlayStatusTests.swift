import Foundation
import SwiftData
import Testing

@testable import Aura

private func track(
    _ title: String = "Song", artist: String = "Artist", duration: Double = 200, source: TrackSource = .appleMusicCatalog,
    platform: PlaybackPlatform = .spotify
) -> TrackMetadata {
    .init(
        identity: .init(persistentID: "\(artist)|\(title)"), title: title, artist: artist, album: "Album", duration: duration,
        source: source, appleMusicURL: nil, artworkReference: nil, platform: platform)
}

private func session(
    _ track: TrackMetadata = track(), id: UUID = UUID(), startedAt: Date = .now, outcome: SessionOutcome = .played,
    note: ScrobbleNote? = nil
) -> PlaybackSession {
    .init(
        id: id, track: track, startedAt: startedAt, accumulatedPlayTime: 120, lastPosition: 120, eligibility: .eligible, outcome: outcome,
        scrobbleNote: note)
}

private actor ScriptedLastFM: ScrobbleSubmitting {
    var failure: LastFMError?
    init(_ failure: LastFMError? = nil) { self.failure = failure }
    func fail(with failure: LastFMError?) { self.failure = failure }
    func scrobble(title: String, artist: String, album: String?, duration: Double, startedAt: Date) async throws {
        if let failure { throw failure }
    }
}

@MainActor
@Suite("Play status")
struct PlayStatusTests {
    private func row(_ store: PersistenceStore) throws -> ActivityRecord {
        try #require(try store.context.fetch(FetchDescriptor<ActivityRecord>()).first)
    }

    @Test func everyReasonSurvivesBeingStored() {
        for note in ScrobbleNote.allCases {
            let stored = StoredOutcome(.played, note: note)
            #expect(StoredOutcome(raw: stored.raw) == stored)
            #expect(PlayStatus(stored) == .notScrobbled)
        }
        #expect(PlayStatus(StoredOutcome(raw: "played")) == .unknown)
        #expect(PlayStatus(StoredOutcome(raw: "listened")) == .notScrobbled)
        #expect(PlayStatus(StoredOutcome(raw: "submitted")) == .scrobbled)
        #expect(StoredOutcome(raw: "played:fromTheFuture") == StoredOutcome(.played))
    }

    @Test func aPlayWithAReasonStillCountsAsAListen() throws {
        let store = try PersistenceStore(inMemory: true)
        store.record(session(note: .privateMode))
        let row = try row(store)
        #expect(row.countsAsListen)
        #expect(row.outcomeLabel == "Played")
        #expect(row.statusReason == "Private Mode was on")
    }

    @Test func historyFollowsAPlayThroughTheQueue() async throws {
        let store = try PersistenceStore(inMemory: true)
        let client = ScriptedLastFM(.rejected("Filtered"))
        let queue = ScrobbleQueue(store: store, client: client)
        let play = session(outcome: .queued)
        store.record(play)
        store.enqueue(play)
        #expect(try row(store).status == .waiting)
        await queue.process()
        #expect(try row(store).status == .notAccepted)
        let id = try #require(try store.context.fetch(FetchDescriptor<ScrobbleRecord>()).first?.id)
        #expect(store.correctScrobble(id: id, title: "Corrected", artist: "Artist", album: nil))
        #expect(try row(store).status == .waiting)
        await client.fail(with: nil)
        await queue.process()
        #expect(try row(store).status == .scrobbled)
        #expect(try store.context.fetchCount(FetchDescriptor<ActivityRecord>()) == 1)
    }

    @Test func removingAWaitingPlayIsExplained() throws {
        let store = try PersistenceStore(inMemory: true)
        let play = session(outcome: .queued)
        store.record(play)
        store.enqueue(play)
        store.removeScrobble(id: try #require(try store.context.fetch(FetchDescriptor<ScrobbleRecord>()).first?.id))
        #expect(try row(store).storedOutcome == StoredOutcome(.played, note: .removed))
    }

    @Test func removingAnAcceptedPlayStillSaysScrobbled() async throws {
        let store = try PersistenceStore(inMemory: true)
        let queue = ScrobbleQueue(store: store, client: ScriptedLastFM())
        let play = session(outcome: .queued)
        store.record(play)
        store.enqueue(play)
        await queue.process()
        let id = try #require(try store.context.fetch(FetchDescriptor<ScrobbleRecord>()).first?.id)
        store.removeScrobble(id: id)
        #expect(try row(store).status == .scrobbled)
    }

    @Test func aPlayAcceptedWhileBeingRemovedSaysScrobbled() throws {
        let store = try PersistenceStore(inMemory: true)
        let play = session(outcome: .queued)
        store.record(play)
        store.enqueue(play)
        let id = try #require(try store.context.fetch(FetchDescriptor<ScrobbleRecord>()).first?.id)
        store.removeScrobble(id: id)
        store.updateHistory(activityID: play.id, to: .submitted)
        #expect(try row(store).status == .scrobbled)
    }

    @Test func recoveredPlaysDoNotLookLikeTheyAreWaiting() throws {
        let store = try PersistenceStore(inMemory: true)
        try store.insertRecovered([
            .init(
                id: UUID(), title: "Song", artist: "Artist", album: nil, startedAt: .now, outcomeRaw: "queued", persistentID: nil,
                duration: 200, trackDuration: 200, listenedTime: 120, finalizedAt: nil, platformRaw: nil)
        ])
        #expect(try row(store).status == .unknown)
    }

    /// Nothing proves Last.fm accepted them, so they must not claim it.
    @Test func waitingPlaysWithoutAQueueEntryBecomeUnknown() throws {
        let store = try PersistenceStore(inMemory: true)
        let sent = session(track("Sent"), startedAt: .now.addingTimeInterval(-900), outcome: .queued)
        let waiting = session(track("Waiting"), outcome: .queued)
        store.record(sent)
        store.record(waiting)
        store.enqueue(waiting)
        #expect(store.settleWaitingPlays() == 1)
        let rows = try store.context.fetch(FetchDescriptor<ActivityRecord>(sortBy: [SortDescriptor(\.startedAt)]))
        #expect(rows.map(\.status) == [.unknown, .waiting])
        #expect(store.settleWaitingPlays() == 0)
    }

    @Test func aResumedPlayKeepsWhatAlreadyHappened() throws {
        let store = try PersistenceStore(inMemory: true)
        let id = UUID(), startedAt = Date.now
        store.record(session(id: id, startedAt: startedAt, outcome: .submitted))
        store.record(session(id: id, startedAt: startedAt, note: .heldWhenItQualified))
        #expect(try store.context.fetchCount(FetchDescriptor<ActivityRecord>()) == 1)
        #expect(try row(store).status == .scrobbled)
    }

    @Test func leftoverDemoPlaysStayOutOfHistory() throws {
        let store = try PersistenceStore(inMemory: true)
        let demo = try #require(DemoPlaybackSequence.snapshot(at: .now, startedAt: .now).track)
        store.record(session(demo))
        store.record(session())
        let rows = try store.context.fetch(FetchDescriptor<ActivityRecord>())
        #expect(rows.withoutDemoPlays(unless: false).map(\.title) == ["Song"])
        #expect(rows.withoutDemoPlays(unless: true).count == 2)
    }

    @Test func shortTracksAndStreamsSayWhy() {
        #expect(session(track(duration: 20), outcome: .listened).unscrobbledNote == .tooShort)
        #expect(session(track(source: .radioStream), outcome: .listened).unscrobbledNote == .stream)
        #expect(session(track(artist: ""), outcome: .listened).unscrobbledNote == .missingDetails)
        #expect(session(track(source: .radioStream, platform: .appleMusic), outcome: .listened).unscrobbledNote == .notEnoughPlayed)
        #expect(session(outcome: .skipped).unscrobbledNote == nil)
    }
}

@MainActor
@Suite("Don’t scrobble rules")
struct ScrobbleExclusionTests {
    private func rules(_ exclusions: [ScrobbleExclusion]) -> ScrobbleExclusionRules {
        .init(artistsText: "", albumsText: "", titleTermsText: "", platforms: [], exclusions: exclusions)
    }

    @Test func aSongRuleLeavesTheArtistAlone() {
        let rules = rules([.init(title: "Song", artist: "Beyoncé")])
        #expect(rules.match(for: track("song", artist: "Beyonce")) == .excludedSong)
        #expect(rules.match(for: track("Another", artist: "Beyoncé")) == nil)
        #expect(rules.match(for: track("Song", artist: "Someone")) == nil)
    }

    @Test func anArtistWithACommaIsOneArtist() {
        let rules = rules([.init(title: nil, artist: "Tyler, The Creator")])
        #expect(rules.match(for: track(artist: "Tyler, The Creator")) == .excludedArtist)
        #expect(rules.match(for: track(artist: "Tyler")) == nil)
    }

    private func model(_ preferences: Preferences, store: PersistenceStore) -> AppModel {
        AppModel(store: store, preferences: preferences, notifications: NotificationCoordinator(delivery: SilentDelivery()))
    }

    @Test func aPlayFollowsTheRulesInForceWhenItEnds() async throws {
        let name = temporarySuite("aura-tests-\(UUID().uuidString)")
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.lastFMEnabled = true
        preferences.sendNowPlaying = false
        preferences.privateMode = false
        let store = try PersistenceStore(inMemory: true)
        let model = model(preferences, store: store)
        let song = ScrobbleExclusion(title: "Song", artist: "Artist")

        func play(_ offset: TimeInterval, whilePlaying change: () -> Void = {}) async throws -> StoredOutcome {
            var value = session(startedAt: .now.addingTimeInterval(offset - 3_600), outcome: .active)
            await model.handle([.started(value), .eligible(value)], finalizedArtworkData: nil)
            change()
            value.outcome = .played
            await model.handle([.finalized(value)], finalizedArtworkData: nil)
            let id = value.id
            return try #require(try store.context.fetch(FetchDescriptor<ActivityRecord>(predicate: #Predicate { $0.id == id })).first).storedOutcome
        }

        #expect(try await play(0) == StoredOutcome(.queued))
        #expect(try await play(300, whilePlaying: { model.setExclusion(song, excluded: true) }) == StoredOutcome(.played, note: .excludedSong))
        #expect(try await play(600) == StoredOutcome(.played, note: .excludedSong))
        // Changing one's mind before the song ends lets it through.
        #expect(try await play(900, whilePlaying: { model.setExclusion(song, excluded: false) }) == StoredOutcome(.queued))
        #expect(try await play(1_200, whilePlaying: { preferences.privateMode = true }) == StoredOutcome(.played, note: .privateMode))
        // Leaving Private Mode late must not publish what was played privately.
        #expect(try await play(1_500, whilePlaying: { preferences.privateMode = false }) == StoredOutcome(.played, note: .privateMode))
        #expect(try store.context.fetchCount(FetchDescriptor<ScrobbleRecord>()) == 2)
    }

    @Test func aSongFlashingBackToItsStartIsNotASecondPlay() async throws {
        let name = temporarySuite("aura-tests-\(UUID().uuidString)")
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = try PersistenceStore(inMemory: true)
        let model = model(Preferences(defaults: defaults), store: store)
        let start = Date.now.addingTimeInterval(-600)
        var first = session(startedAt: start)
        first.accumulatedPlayTime = 198
        var flash = session(startedAt: start.addingTimeInterval(200), outcome: .skipped)
        flash.accumulatedPlayTime = 0
        // Choosing the same song again later and skipping it is still a skip.
        var later = session(startedAt: start.addingTimeInterval(400), outcome: .skipped)
        later.accumulatedPlayTime = 2
        await model.handle([.finalized(first), .finalized(flash), .finalized(later)], finalizedArtworkData: nil)
        #expect(try store.context.fetchCount(FetchDescriptor<ActivityRecord>()) == 2)
    }

    @Test func flippingPastAStationSongIsASkip() async {
        let tracker = PlaybackSessionTracker()
        let now = Date.now
        func snapshot(_ title: String, at offset: TimeInterval) -> PlaybackSnapshot {
            .init(
                track: track(title, source: .radioStream, platform: .appleMusic), state: .playing, position: 0,
                observedAt: now.addingTimeInterval(offset), confidence: .high)
        }
        _ = await tracker.ingest(snapshot("One", at: 0))
        let finished = await tracker.ingest(snapshot("Two", at: 3)).compactMap { event -> SessionOutcome? in
            if case .finalized(let session) = event { return session.outcome }
            return nil
        }
        #expect(finished == [.skipped])
    }

    @Test func rulesArePersistedAndCanBeUndone() throws {
        let name = temporarySuite("aura-tests-\(UUID().uuidString)")
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        let model = model(preferences, store: try PersistenceStore(inMemory: true))
        let rule = ScrobbleExclusion(title: "Song", artist: "Artist")
        model.setExclusion(rule, excluded: true)
        model.setExclusion(.init(title: "SONG", artist: "artist"), excluded: true)
        #expect(Preferences(defaults: defaults).scrobbleExclusions.count == 1)
        #expect(model.isExcluded(rule))
        model.setExclusion(rule, excluded: false)
        #expect(Preferences(defaults: defaults).scrobbleExclusions.isEmpty)
    }
}

private final class SilentDelivery: NotificationDelivering {
    func requestAuthorization() async -> Bool { false }
    func deliver(identifier: String, title: String, body: String, section: DashboardSection) async -> Bool { true }
}

@Suite("TIDAL")
struct TidalTests {
    private static let now = Date(timeIntervalSince1970: 10_000)

    private func info(_ app: String = "com.tidal.desktop", rate: Double = 1) -> SystemNowPlaying.Reading {
        .playing(
            .init(
                bundleIdentifier: app, title: "Song", artist: "Artist", album: "Album", duration: 200, elapsed: 10, reportedAt: Self.now,
                rate: rate))
    }

    @Test func nowPlayingOutputIsUnderstood() {
        let json = #"{"app":"com.tidal.desktop","title":"夜","artist":"A","album":null,"duration":200.5,"elapsed":3,"rate":1,"reportedAt":10000}"#
        #expect(
            SystemNowPlaying.parse(Data(json.utf8))
                == .playing(
                    .init(
                        bundleIdentifier: "com.tidal.desktop", title: "夜", artist: "A", duration: 200.5, elapsed: 3, reportedAt: Self.now, rate: 1)))
        #expect(SystemNowPlaying.parse(Data("{}".utf8)) == .nothing)
        #expect(SystemNowPlaying.parse(Data(#"{"unsupported":true}"#.utf8)) == .failed)
        #expect(SystemNowPlaying.parse(Data("oops".utf8)) == .failed)
    }

    @Test func readingsAreReusedBrieflyAndMovedForward() async {
        let clock = SteppingClock(Self.now), reader = ScriptedReader([info()])
        let provider = TidalPlaybackProvider(isPlayerRunning: { true }, read: { await reader.next() }, clock: clock)
        #expect(await provider.snapshot().playback?.position == 10)
        clock.advance(by: 3)
        #expect(await provider.snapshot().playback?.position == 13)
        #expect(await reader.count == 1)
        clock.advance(by: 3)
        #expect(await provider.snapshot().playback?.position == 16)
        #expect(await reader.count == 2)
    }

    @Test func aMissedAnswerIsNotAStop() async {
        let clock = SteppingClock(Self.now), reader = ScriptedReader([.failed])
        let provider = TidalPlaybackProvider(isPlayerRunning: { true }, read: { await reader.next() }, clock: clock)
        for _ in 0..<ScriptedPlaybackProvider.toleratedFailures { #expect(await provider.snapshot().health == .notResponding) }
        guard case .unavailable = await provider.snapshot().health else {
            Issue.record("A lasting failure should be reported")
            return
        }
    }

    /// Seen in TIDAL 2.49: these became plays without an artist in History.
    @Test(arguments: [nil, "", " "]) func pageNamesAreNotSongs(artist: String?) async {
        let page = SystemNowPlaying.Reading.playing(
            .init(
                bundleIdentifier: "com.tidal.desktop", title: "Viral Hits - TIDAL", artist: artist, duration: 30, elapsed: 0,
                reportedAt: Self.now, rate: 1))
        let clock = SteppingClock(Self.now), reader = ScriptedReader([page, info()])
        let provider = TidalPlaybackProvider(isPlayerRunning: { true }, read: { await reader.next() }, clock: clock)
        #expect(await provider.snapshot().playback == nil)
        clock.advance(by: 1)
        #expect(await provider.snapshot().playback?.track?.title == "Song")
    }

    @Test func otherAppsAreNotMistakenForTidal() async {
        let other = ScriptedReader([info("com.apple.Safari")])
        let provider = TidalPlaybackProvider(isPlayerRunning: { true }, read: { await other.next() })
        #expect(await provider.snapshot().health == .inactive)
        let closed = ScriptedReader([info()])
        let quit = TidalPlaybackProvider(isPlayerRunning: { false }, read: { await closed.next() })
        #expect(await quit.snapshot().playback == nil)
        #expect(await closed.count == 0)
    }

    @Test func aLateLengthDoesNotLookLikeANewSong() {
        var early = SystemNowPlaying(bundleIdentifier: "com.tidal.desktop", title: "Song", artist: "Artist", rate: 1)
        let first = TidalPlaybackProvider.playback(from: early, now: Self.now)?.track
        early.duration = 200
        #expect(first?.identity == TidalPlaybackProvider.playback(from: early, now: Self.now)?.track?.identity)
    }
}

private actor ScriptedReader {
    private var readings: [SystemNowPlaying.Reading]
    private(set) var count = 0
    init(_ readings: [SystemNowPlaying.Reading]) { self.readings = readings }
    func next() -> SystemNowPlaying.Reading {
        count += 1
        return readings.count > 1 ? readings.removeFirst() : readings[0]
    }
}

private final class SteppingClock: AppClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.withLock { value } }
    func advance(by seconds: TimeInterval) { lock.withLock { value += seconds } }
    func sleep(until deadline: Date) async throws { lock.withLock { value = max(value, deadline) } }
}

@MainActor
@Suite("History ranges")
struct HistoryRangeTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    private func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    @Test func chosenDatesIncludeBothEnds() {
        let bounds = HistoryRange.days(from: day(2026, 3, 9), to: day(2026, 3, 7)).bounds(calendar: calendar)
        #expect(bounds.contains(day(2026, 3, 7, hour: 0)))
        #expect(bounds.contains(day(2026, 3, 9, hour: 23)))
        #expect(!bounds.contains(day(2026, 3, 10, hour: 0)))
        let previous = HistoryRange.days(from: day(2026, 3, 7), to: day(2026, 3, 9)).previousBounds(calendar: calendar)
        #expect(previous?.start == day(2026, 3, 4, hour: 0))
        #expect(previous?.end == bounds.start)
    }

    @Test func aYearUnderWayIsComparedWithTheSamePartOfLastYear() {
        let now = day(2026, 6, 1)
        let previous = HistoryRange.year(2026).previousBounds(now: now, calendar: calendar)
        #expect(previous?.start == day(2025, 1, 1, hour: 0))
        #expect(previous?.end == day(2025, 6, 1))
        #expect(HistoryRange.period(.all).previousBounds() == nil)
    }

    @Test func barsMatchTheLengthOfTheRange() {
        let now = day(2026, 12, 24)
        func timeline(_ range: HistoryRange, _ dates: [Date]) -> ListeningTimeline {
            .init(dates: dates, bounds: range.bounds(now: now, calendar: calendar), now: now, calendar: calendar)
        }
        let recent = [day(2026, 12, 20), day(2026, 12, 20), day(2026, 12, 24)]
        #expect(timeline(.period(.month), recent).unit == .day)
        #expect(timeline(.period(.quarter), recent).unit == .weekOfYear)
        let year = timeline(.year(2025), [day(2025, 1, 1, hour: 0), day(2025, 12, 31, hour: 23), day(2026, 1, 1)])
        #expect(year.bars.count == 12)
        #expect(year.bars.map(\.plays).reduce(0, +) == 2)
        #expect(timeline(.period(.all), recent + [day(2015, 5, 1)]).unit == .year)
        #expect(timeline(.period(.all), []).bars.count == 1)
        #expect(timeline(.period(.month), recent).bars.map(\.plays).reduce(0, +) == 3)
    }

    @Test func yearInReviewCountsOnlyThatYear() throws {
        let store = try PersistenceStore(inMemory: true)
        // Streak across the switch to daylight saving time.
        for value in [day(2026, 3, 7), day(2026, 3, 8), day(2026, 3, 9), day(2026, 3, 9, hour: 15), day(2026, 7, 1), day(2025, 12, 31)] {
            store.record(session(startedAt: value))
        }
        store.record(session(track("Skipped"), startedAt: day(2026, 8, 1), outcome: .skipped))
        let rows = try store.context.fetch(FetchDescriptor<ActivityRecord>())
        let review = YearInReview(records: rows, year: 2026, now: day(2026, 12, 24), calendar: calendar)
        #expect(review.listens == 5)
        #expect(review.minutes == 10)
        #expect(review.songs == 1)
        #expect(review.longestStreak == 3)
        #expect(review.busiestDayListens == 2)
        #expect(review.busiestDay == day(2026, 3, 9, hour: 0))
        #expect(review.months.map(\.plays) == [0, 0, 4, 0, 0, 0, 1, 0, 0, 0, 0, 0])
        #expect(review.isUnderWay)
        #expect(review.shareText.contains("My 2026 in music so far: 5 listens"))
    }
}
