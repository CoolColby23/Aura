import Foundation
import Testing

@testable import Aura

@Suite("Reading players")
struct PlayerReadingTests {
    private static let separator = String(UnicodeScalar(30)!)

    private func provider(_ outputs: [AppleScriptRunner.Output], running: Bool = true) -> ScriptedPlaybackProvider {
        let script = ScriptedOutputs(outputs)
        return .init(
            id: .appleMusic, source: "", isPlayerRunning: { running }, run: { _ in await script.next() },
            parse: { PlaybackMonitor.parseMusic($0, observedAt: $1) })
    }

    @Test func onlyADeniedAppleEventAsksForPermission() async {
        #expect(await provider([.init(errorNumber: -1743)]).snapshot().health == .permissionRequired)
        #expect(await provider([.init(errorNumber: -600)]).snapshot().health == .inactive)
        #expect(await provider([.init(errorNumber: -1728)]).snapshot().health == .inactive)
        #expect(await provider([.init(errorNumber: -1712)]).snapshot().health == .notResponding)
        #expect(await provider([.init(errorNumber: -1743)], running: false).snapshot().health == .inactive)
    }

    @Test func aPlayerThatStaysSilentIsEventuallyReported() async {
        let provider = provider([.init(errorNumber: -1712)])
        for _ in 0..<ScriptedPlaybackProvider.toleratedFailures {
            #expect(await provider.snapshot().health == .notResponding)
        }
        guard case .unavailable = await provider.snapshot().health else {
            Issue.record("Expected a lasting failure to be reported")
            return
        }
    }

    @Test func aSongWithoutAnArtistIsNotAPermissionProblem() async {
        let fields = ["playing", "Demo", "", "", "215.3", "10", "ABC", "file track", ""].joined(separator: Self.separator)
        let result = await provider([.init(string: fields)]).snapshot()
        #expect(result.health == .available)
        #expect(result.playback?.track?.title == "Demo")
    }

    @Test func decimalCommasAreUnderstood() throws {
        let music = ["playing", "Song", "Artist", "", "215,3", "12,75", "ABC", "file track", ""].joined(separator: Self.separator)
        let snapshot = PlaybackMonitor.parseMusic(music)
        #expect(snapshot.track?.duration == 215.3)
        #expect(snapshot.position == 12.75)
        #expect(snapshot.confidence == .high)
        let spotify = ["playing", "Song", "Artist", "Album", "200000", "3,5", "spotify:track:1", "https://x"].joined(separator: Self.separator)
        #expect(PlaybackMonitor.parseSpotify(spotify)?.position == 3.5)
    }

    @Test func spotifyAdvertisementsAreNeverScrobbled() throws {
        let ad = ["playing", "Ad", "Sponsor", "", "45000", "3", "spotify:ad:1", "https://x"].joined(separator: Self.separator)
        #expect(try #require(PlaybackMonitor.parseSpotify(ad)?.track).isScrobbleable == false)
    }

    @Test func tidalPositionAdvancesFromItsLastReport() {
        let reported = Date(timeIntervalSince1970: 1_000), now = reported.addingTimeInterval(30)
        #expect(TidalNowPlayingProvider.position(elapsed: 10, reportedAt: reported, rate: 1, duration: 200, now: now) == 40)
        #expect(TidalNowPlayingProvider.position(elapsed: 10, reportedAt: reported, rate: 0, duration: 200, now: now) == 10)
        #expect(TidalNowPlayingProvider.position(elapsed: 190, reportedAt: reported, rate: 1, duration: 200, now: now) == 200)
        #expect(TidalNowPlayingProvider.position(elapsed: 10, reportedAt: nil, rate: 1, duration: 200, now: now) == 10)
    }

    private func track(_ duration: Double = 200) -> TrackMetadata {
        .init(
            identity: .init(persistentID: "a"), title: "a", artist: "Artist", album: nil, duration: duration,
            source: .localFile, appleMusicURL: nil, artworkReference: nil)
    }

    private func snapshot(_ state: PlaybackState, position: Double = 10) -> PlaybackSnapshot {
        .init(track: track(), state: state, position: position, observedAt: .now, confidence: .high)
    }

    @Test func pollingSpeedsUpOnlyNearTheEndOrAfterAnEvent() {
        #expect(PlaybackMonitor.pollInterval(after: snapshot(.playing)) == IntegrationPolicy.playingPollInterval)
        #expect(PlaybackMonitor.pollInterval(after: snapshot(.paused)) == IntegrationPolicy.idlePollInterval)
        #expect(abs(PlaybackMonitor.pollInterval(after: snapshot(.playing, position: 199)) - 1.3) < 0.001)
        #expect(PlaybackMonitor.pollInterval(after: snapshot(.paused), followsPlayerEvent: true) == IntegrationPolicy.playerEventFollowUpInterval)
    }

    @Test func aMissedAnswerHoldsTheCurrentPlay() async {
        let coordinator = PlaybackCoordinator()
        let now = Date()
        _ = await coordinator.select([.init(provider: .appleMusic, playback: snapshot(.playing), health: .available, observedAt: now)])
        let silent = ProviderSnapshot(provider: .appleMusic, playback: nil, health: .notResponding, observedAt: now)
        #expect(await coordinator.select([silent]).confidence == .low)
        let closed = ProviderSnapshot(provider: .appleMusic, playback: nil, health: .inactive, observedAt: now)
        #expect(await coordinator.select([closed]).confidence == .high)
        #expect(await coordinator.select([silent]).confidence == .high)
    }

    @Test(.timeLimit(.minutes(1))) func aPlayerEventIsReadWithoutWaitingForThePoll() async throws {
        let provider = CountingProvider()
        let clock = ClosureAppClock(now: { Date() }, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) })
        let monitor = PlaybackMonitor(credentials: CredentialStore(), clock: clock, providers: [.spotify: provider])
        var updates = await monitor.snapshots().makeAsyncIterator()
        _ = await updates.next()
        await monitor.requestPoll()
        _ = await updates.next()
        #expect(await provider.count == 2)
        await monitor.stop()
    }

    @Test func scriptsRunAndReportErrors() async {
        let runner = AppleScriptRunner()
        #expect(await runner.run("return \"a\" & \"b\"", keepsCompiled: true).string == "ab")
        #expect(await runner.run("return \"a\" & \"b\"", keepsCompiled: true).string == "ab")
        #expect(await runner.run("error \"no\" number -1743").errorNumber == -1743)
    }
}

private actor ScriptedOutputs {
    private var outputs: [AppleScriptRunner.Output]
    init(_ outputs: [AppleScriptRunner.Output]) { self.outputs = outputs }
    func next() -> AppleScriptRunner.Output { outputs.count > 1 ? outputs.removeFirst() : outputs[0] }
}

private actor CountingProvider: PlaybackProvider {
    let id = PlaybackProviderID.spotify
    private(set) var count = 0
    func snapshot() async -> ProviderSnapshot {
        count += 1
        return .init(provider: id, playback: nil, health: .inactive, observedAt: .now)
    }
}
