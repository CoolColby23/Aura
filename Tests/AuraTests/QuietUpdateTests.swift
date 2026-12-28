import AppKit
import Darwin
import Foundation
import Testing

@testable import Aura

@Suite("Quiet updates")
struct QuietUpdateTests {
    private let start = Date(timeIntervalSince1970: 5_000)

    private func track(_ id: String = "a", platform: PlaybackPlatform = .spotify) -> TrackMetadata {
        .init(
            identity: .init(persistentID: id), title: "Song \(id)", artist: "Artist", album: nil, duration: 200,
            source: .localFile, appleMusicURL: nil, artworkReference: nil, platform: platform)
    }

    private func playback(_ position: Double, at seconds: Double, id: String = "a", state: PlaybackState = .playing) -> PlaybackSnapshot {
        .init(track: track(id), state: state, position: position, observedAt: start.addingTimeInterval(seconds), confidence: .high)
    }

    @Test func steadyPlaybackDoesNotRedrawWindows() {
        let shown = playback(10, at: 0)
        #expect(!AppModel.looksDifferent(playback(70, at: 60), from: shown))
        #expect(!AppModel.looksDifferent(playback(71, at: 60), from: shown))
        #expect(AppModel.looksDifferent(playback(100, at: 60), from: shown))
        #expect(AppModel.looksDifferent(playback(70, at: 60, state: .paused), from: shown))
        #expect(AppModel.looksDifferent(playback(70, at: 60, id: "b"), from: shown))
        let paused = playback(10, at: 0, state: .paused)
        #expect(!AppModel.looksDifferent(playback(10, at: 600, state: .paused), from: paused))
        let nothing = PlaybackSnapshot(track: nil, state: .stopped, position: 0, observedAt: start, confidence: .high)
        #expect(!AppModel.looksDifferent(.init(track: nil, state: .stopped, position: 0, observedAt: .now, confidence: .high), from: nothing))
    }

    @Test @MainActor func theWidgetReloadsOnlyForChangesItCannotWorkOut() {
        func widget(_ value: PlaybackSnapshot, isPrivate: Bool = false) -> AuraWidgetSnapshot {
            WidgetSnapshotService.snapshot(value, isPrivate: isPrivate)
        }
        let shown = widget(playback(10, at: 0))
        #expect(!WidgetSnapshotService.needsReload(widget(playback(100, at: 90)), after: shown))
        #expect(WidgetSnapshotService.needsReload(widget(playback(150, at: 90)), after: shown))
        #expect(WidgetSnapshotService.needsReload(widget(playback(100, at: 90, state: .paused)), after: shown))
        #expect(WidgetSnapshotService.needsReload(widget(playback(100, at: 90), isPrivate: true), after: shown))
        // Changing songs in Private Mode must not even cause a visible refresh.
        let hidden = widget(playback(10, at: 0), isPrivate: true)
        #expect(!WidgetSnapshotService.needsReload(widget(playback(0, at: 90, id: "b"), isPrivate: true), after: hidden))
    }

    @Test func privateModeNeverSearchesTheCatalog() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let requests = RequestLog()
        let service = ArtworkService(
            directory: directory,
            fetch: { request in
                await requests.add(request.url!)
                return (Data(#"{"results":[]}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
        #expect(await service.artworkResult(for: track(), allowsNetwork: false) == nil)
        #expect(await requests.urls.isEmpty)
        _ = await service.artworkResult(for: track(), allowsNetwork: true)
        #expect(await requests.urls.first?.host() == "itunes.apple.com")
    }

    @Test func discordIsLeftAloneWhileIdleAndItsRepliesAreRead() async throws {
        // A short root keeps the socket path within sockaddr_un's limit.
        let root = URL(fileURLWithPath: "/tmp/aura-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let discord = try FakeDiscord(directory: root)
        let client = DiscordPresenceClient(applicationID: "1", runtimeRoots: [root.path])
        #expect(await client.probeAvailability())
        for _ in 0..<5 { await client.clear() }
        #expect(discord.activities.isEmpty)

        // More than a socket buffer holds: only a client that reads it lets the
        // server keep writing.
        for _ in 0..<64 {
            #expect(discord.sendFiller(bytes: 4_096))
            #expect(await client.probeAvailability())
        }
        discord.stop()
        #expect(await client.probeAvailability() == false)
    }

    @Test func historyLoadsTheComparisonPeriodAndNoMore() {
        let now = Date()
        #expect(HistoryPeriod.all.queryCutoff(from: now) == .distantPast)
        #expect(now.timeIntervalSince(HistoryPeriod.month.queryCutoff(from: now)) == 61 * 86_400)
        #expect(now.timeIntervalSince(HistoryPeriod.week.queryCutoff(from: now)) == 15 * 86_400)
    }
}

private actor RequestLog {
    private(set) var urls: [URL] = []
    func add(_ url: URL) { urls.append(url) }
}
