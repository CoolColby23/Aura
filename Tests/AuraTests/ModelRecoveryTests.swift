import AppKit
import Foundation
import SwiftData
import Testing

@testable import Aura

/// What the running app shows and keeps when a player or Last.fm misbehaves.
@MainActor
@Suite("App state during trouble")
struct ModelRecoveryTests {
    private struct Setup {
        let model: AppModel
        let store: PersistenceStore
        let player: SettablePlayer
        let directory: URL
        func finish() async {
            await model.finishShutdown()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func setUp(lastFM: Bool = false) async throws -> Setup {
        let preferences = Preferences(defaults: UserDefaults(suiteName: temporarySuite(UUID().uuidString))!)
        preferences.discordEnabled = false
        preferences.lastFMEnabled = lastFM
        preferences.privateMode = false
        preferences.enabledPlaybackProviders = [.spotify]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let credentials = CredentialStore(baseDirectory: directory)
        if lastFM {
            for (key, value) in [(Credential.lastFMAPIKey, "key"), (.lastFMSecret, "secret"), (.lastFMSessionKey, "session"), (.lastFMUsername, "tester")] {
                try await credentials.set(value, for: key)
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ExpiredLoginProtocol.self]
        let player = SettablePlayer()
        let clock = ClosureAppClock(now: { Date() }, sleep: { _ in try await Task.sleep(for: .milliseconds(10)) })
        let store = try PersistenceStore(inMemory: true)
        let model = AppModel(
            store: store, preferences: preferences, notifications: NotificationCoordinator(delivery: QuietDelivery()), clock: clock,
            playbackMonitor: PlaybackMonitor(credentials: credentials, clock: clock, providers: [.spotify: player]),
            artworkService: ArtworkService(directory: directory, fetch: { _ in throw URLError(.notConnectedToInternet) }),
            credentials: credentials, lastFMSession: URLSession(configuration: configuration))
        model.start()
        return .init(model: model, store: store, player: player, directory: directory)
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), "Timed out waiting for \(what)")
    }

    private func song() throws -> TrackMetadata {
        let image = NSImage(size: NSSize(width: 8, height: 8))
        image.lockFocus(); NSColor.systemRed.setFill(); NSRect(x: 0, y: 0, width: 8, height: 8).fill(); image.unlockFocus()
        let png = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]))
        return .init(
            identity: .init(persistentID: "song"), title: "Title", artist: "Artist", album: nil, duration: 200, source: .localFile,
            appleMusicURL: nil, artworkReference: .embedded(png), platform: .spotify)
    }

    @Test(.timeLimit(.minutes(1))) func aSongStoppedEarlyKeepsItsCover() async throws {
        let setup = try await setUp()
        await setup.player.play(try song(), at: 20)
        try await wait("the cover") { setup.model.artworkData != nil }
        await setup.player.stop()
        try await wait("the play to be recorded") { !setup.model.recentSessions.isEmpty }
        let row = try #require(try setup.store.context.fetch(FetchDescriptor<ActivityRecord>()).first)
        #expect(row.artworkData != nil)
        await setup.finish()
    }

    @Test func restoringABackupTurnsLastFMOffEverywhere() async throws {
        let setup = try await setUp(lastFM: true)
        try await wait("the login to load") { setup.model.lastFMStatus == .connected }
        let backup = try BackupService.make(store: setup.store, preferences: setup.model.preferences)
        try BackupService.restore(backup, store: setup.store, preferences: setup.model.preferences)
        setup.model.backupWasRestored()
        #expect(setup.model.lastFMStatus == .disabled)
        await setup.finish()
    }

    @Test(.timeLimit(.minutes(1))) func aMissedAnswerLeavesTheSongOnScreen() async throws {
        let setup = try await setUp()
        await setup.player.play(try song(), at: 20)
        try await wait("the cover") { setup.model.artworkData != nil }
        await setup.player.goSilent()
        let before = await setup.player.readings
        while await setup.player.readings < before + 5 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(setup.model.snapshot.track?.title == "Title")
        #expect(setup.model.artworkData != nil)
        await setup.finish()
    }

    @Test(.timeLimit(.minutes(1))) func readingHistoryDoesNotHideAnExpiredLogin() async throws {
        let setup = try await setUp(lastFM: true)
        try await wait("the login to load") { setup.model.lastFMUsername == "tester" }
        let play = PlaybackSession(
            id: UUID(), track: try song(), startedAt: .now.addingTimeInterval(-300), accumulatedPlayTime: 150, lastPosition: 150,
            eligibility: .eligible, outcome: .active)
        await setup.model.handle([.eligible(play)], finalizedArtworkData: nil)
        var ended = play
        ended.outcome = .played
        await setup.model.handle([.finalized(ended)], finalizedArtworkData: nil)
        try await wait("Last.fm to refuse the login") { setup.model.lastFMStatus == .authorizationExpired }
        await setup.model.refreshLastFMRemoteHistory(force: true)
        #expect(setup.model.lastFMRemoteTracksError == nil)
        #expect(setup.model.lastFMStatus == .authorizationExpired)
        #expect(setup.model.queueHold != nil)
        await setup.finish()
    }
}

private actor SettablePlayer: PlaybackProvider {
    let id = PlaybackProviderID.spotify
    private var playback: PlaybackSnapshot?
    private var health = ProviderHealth.inactive
    private(set) var readings = 0
    func play(_ track: TrackMetadata, at position: Double) {
        playback = .init(track: track, state: .playing, position: position, observedAt: .now, confidence: .high)
        health = .available
    }
    func stop() { playback = nil; health = .inactive }
    func goSilent() { playback = nil; health = .notResponding }
    func snapshot() async -> ProviderSnapshot {
        readings += 1
        return .init(provider: id, playback: playback, health: health, observedAt: .now)
    }
}

/// Last.fm with a revoked session: reading public history works, sending does not.
private final class ExpiredLoginProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(buffer, count: count) }
            stream.close()
        }
        let readsHistory = String(decoding: body, as: UTF8.self).contains("user.getRecentTracks")
        let answer = readsHistory ? #"{"recenttracks":{"track":[]}}"# : #"{"error":9,"message":"Invalid session key"}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: readsHistory ? 200 : 403, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class QuietDelivery: NotificationDelivering {
    func requestAuthorization() async -> Bool { false }
    func deliver(identifier: String, title: String, body: String, section: DashboardSection) async -> Bool { true }
}
