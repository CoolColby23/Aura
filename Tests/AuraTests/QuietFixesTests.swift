import AppKit
import Foundation
import Testing

@testable import Aura

private func track(_ id: String, artwork: ArtworkReference? = nil) -> TrackMetadata {
    .init(
        identity: .init(persistentID: id), title: id, artist: "Artist", album: nil, duration: 200, source: .localFile,
        appleMusicURL: nil, artworkReference: artwork, platform: .spotify)
}

private func playing(_ id: String, at position: Double = 10, state: PlaybackState = .playing) -> PlaybackSnapshot {
    .init(track: track(id), state: state, position: position, observedAt: .now, confidence: .high)
}

/// Answers only when told to.
private actor StuckPlayer: PlaybackProvider {
    let id: PlaybackProviderID
    private(set) var asked = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(_ id: PlaybackProviderID) { self.id = id }
    func release() { waiters.forEach { $0.resume() }; waiters = [] }
    func snapshot() async -> ProviderSnapshot {
        asked += 1
        await withCheckedContinuation { waiters.append($0) }
        return .init(provider: id, playback: nil, health: .available, observedAt: .now)
    }
}

@Suite("Reading players")
struct MonitorDeliveryTests {
    private let clock = ClosureAppClock(now: { Date() }, sleep: { _ in try await Task.sleep(for: .milliseconds(1)) })

    @Test(.timeLimit(.minutes(1))) func aStuckPlayerDoesNotDelayTheOnePlaying() async throws {
        let stuck = StuckPlayer(.tidal)
        let spotify = ScriptedPlayer(.spotify, [.init(playing("song"), .available)])
        let monitor = PlaybackMonitor(credentials: CredentialStore(), clock: clock, providers: [.spotify: spotify, .tidal: stuck])
        await monitor.setEnabledProviders([.spotify, .tidal])
        var updates = await monitor.snapshots().makeAsyncIterator()
        for _ in 0..<5 { #expect(await updates.next()?.playback.track?.title == "song") }
        while await stuck.asked == 0 { await Task.yield() }
        #expect(await stuck.asked == 1)
        // Its health still arrives once it answers.
        await stuck.release()
        var health: ProviderHealth?
        for _ in 0..<500 where health != .available { health = await updates.next()?.providerHealth[.tidal] }
        #expect(health == .available)
        await monitor.stop()
        await stuck.release()
    }

    private func update(_ playback: PlaybackSnapshot) -> PlaybackMonitorUpdate {
        .init(playback: playback, providerHealth: [:], metrics: .init(totalDuration: 0, providerDurations: [:]))
    }

    @Test(.timeLimit(.minutes(1))) func changesSurviveASlowReader() async {
        let buffer = PlaybackUpdateBuffer()
        let readings = [
            playing("a", at: 1), playing("a", at: 4), playing("a", at: 7), playing("b", at: 0), playing("b", at: 3), playing("b", at: 3, state: .paused),
            playing("b", at: 4), playing("b", at: 0), playing("c", at: 1),
        ]
        for reading in readings { buffer.push(update(reading)) }
        buffer.finish()
        var seen: [String] = []
        while let next = await buffer.next() { seen.append("\(next.playback.track?.title ?? "") \(Int(next.playback.position)) \(next.playback.state)") }
        #expect(seen == ["a 7 playing", "b 3 playing", "b 3 paused", "b 4 playing", "b 0 playing", "c 1 playing"])
    }

    @Test(.timeLimit(.minutes(1))) func aWaitingReaderIsToldWhenItEnds() async {
        let buffer = PlaybackUpdateBuffer()
        let reader = Task { await buffer.next() == nil }
        await Task.yield()
        buffer.finish()
        #expect(await reader.value)
    }
}

@Suite("Artwork limits")
struct ArtworkLimitTests {
    private func png(width: Int, height: Int) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let image = try #require(context.makeImage())
        return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    @Test(arguments: [true, false]) func anOversizedDownloadIsAbandoned(declaresLength: Bool) async throws {
        let web = ScriptedWeb.session { _, _ in (200, declaresLength ? ["Content-Length": "5000"] : [:], Data(count: 5_000)) }
        let request = URLRequest(url: URL(string: "https://example.com/cover.png")!)
        await #expect(throws: URLError(.dataLengthExceedsMaximum)) { try await ArtworkDownload.data(for: request, limit: 4_999, session: web) }
        #expect(try await ArtworkDownload.data(for: request, limit: 5_000, session: web).0.count == 5_000)
    }

    @Test func aSmallFileDescribingAHugePictureIsRefused() throws {
        #expect(ArtworkService.isImage(try png(width: 64, height: 64)))
        let huge = try png(width: IntegrationPolicy.artworkPixelSideLimit + 1, height: 8)
        #expect(huge.count < 100_000)
        #expect(!ArtworkService.isImage(huge))
    }

    @Test func privateModeAsksNobodyForACover() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let counter = Counter()
        let image = try png(width: 64, height: 64)
        let service = ArtworkService(
            directory: folder,
            fetch: { request in
                await counter.add()
                return (image, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
        let song = track("song", artwork: .remote(URL(string: "https://i.scdn.co/image/abc")!))
        #expect(await service.artworkResult(for: song, allowsNetwork: false) == nil)
        #expect(await counter.value == 0)
        // Not remembered as a cover that failed: it loads once sharing resumes.
        #expect(await service.artworkResult(for: song, allowsNetwork: true)?.source == .playerURL)
    }

    private actor Counter { private(set) var value = 0; func add() { value += 1 } }
}

@MainActor
@Suite("Notifications that fail")
struct NotificationRetryTests {
    private final class Delivery: NotificationDelivering {
        var works = false, attempts = 0
        var duringDelivery: () -> Void = {}
        func requestAuthorization() async -> Bool { works = true; return true }
        func deliver(identifier: String, title: String, body: String, section: DashboardSection) async -> Bool {
            attempts += 1
            await Task.yield()
            duringDelivery()
            return works
        }
    }

    private final class Time { var now = Date(timeIntervalSince1970: 1_000) }

    private func notify(_ coordinator: NotificationCoordinator) async {
        await coordinator.notifyOnce(key: "k", title: "T", body: "B", section: .queue)
    }

    @Test func aFailedNotificationIsTriedAgainLaterButNotConstantly() async {
        let delivery = Delivery(), time = Time()
        let coordinator = NotificationCoordinator(delivery: delivery, now: { time.now })
        for _ in 0..<5 { await notify(coordinator) }
        #expect(delivery.attempts == 1)
        time.now += 61
        delivery.works = true
        for _ in 0..<5 { await notify(coordinator) }
        #expect(delivery.attempts == 2)
    }

    @Test func allowingNotificationsRetriesRightAway() async {
        let delivery = Delivery()
        let coordinator = NotificationCoordinator(delivery: delivery)
        await notify(coordinator)
        #expect(await coordinator.requestAuthorization())
        await notify(coordinator)
        #expect(delivery.attempts == 2)
    }

    @Test func aProblemThatReturnsDuringDeliveryIsAnnouncedAgain() async {
        let delivery = Delivery()
        delivery.works = true
        let coordinator = NotificationCoordinator(delivery: delivery)
        delivery.duringDelivery = { coordinator.reset("k") }
        await notify(coordinator)
        delivery.duringDelivery = {}
        await notify(coordinator)
        await notify(coordinator)
        #expect(delivery.attempts == 2)
    }
}

@MainActor
struct CSVFormulaTests {
    @Test(arguments: ["=1+1", "+44", "-x", "@name", "\tx", "\r\nx"]) func textThatLooksLikeAFormulaIsMadeInert(title: String) throws {
        let store = try PersistenceStore(inMemory: true)
        let song = TrackMetadata(
            identity: .init(persistentID: "id"), title: title, artist: "A-ha", album: "1+1", duration: 200, source: .localFile, appleMusicURL: nil,
            artworkReference: nil, platform: .spotify)
        let row = ActivityRecord(
            session: .init(
                id: UUID(), track: song, startedAt: .now, accumulatedPlayTime: 150, lastPosition: 150, eligibility: .eligible, outcome: .played))
        store.context.insert(row)
        let csv = HistoryCSVExporter.csv(records: [row])
        #expect(csv.contains("\"'\(title)\""))
        #expect(csv.contains("\"A-ha\",\"1+1\""))
    }
}
