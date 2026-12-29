import Foundation
import Testing

@testable import Aura

/// Discord says whether it accepted an update. Aura must listen before claiming so.
@Suite("Discord answers")
struct DiscordAnswerTests {
    private func directory() throws -> URL {
        // A short root keeps the socket path within the system's limit.
        let root = URL(fileURLWithPath: "/tmp/aura-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @MainActor private func presence(_ title: String) -> DiscordPresence {
        let track = TrackMetadata(
            identity: .init(persistentID: title), title: title, artist: "Artist", album: nil, duration: 200, source: .localFile,
            appleMusicURL: nil, artworkReference: nil, platform: .spotify)
        let start = Date(timeIntervalSince1970: 1_000_000)
        return DiscordPresenceFactory.make(
            session: .init(
                id: UUID(), track: track, startedAt: start, accumulatedPlayTime: 10, lastPosition: 10, eligibility: .listening, outcome: .active),
            snapshot: .init(track: track, state: .playing, position: 10, observedAt: start, confidence: .high),
            preferences: Preferences(defaults: UserDefaults(suiteName: temporarySuite(UUID().uuidString))!), artworkURL: nil, now: start)
    }

    @Test(arguments: [false, true]) func anAcceptedUpdateIsSentOnce(splitsFrames: Bool) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let discord = try FakeDiscord(directory: root, splitsFrames: splitsFrames)
        defer { discord.stop() }
        let client = DiscordPresenceClient(applicationID: "1", runtimeRoots: [root.path])
        let song = await presence("One")
        for _ in 0..<3 { try await client.publish(song) }
        #expect(discord.activities.count == 1)
        try await client.publish(await presence("Two"))
        #expect(discord.activities.compactMap { $0["details"] as? String } == ["One", "Two"])
    }

    @Test func aRefusedUpdateIsAnErrorAndIsNotRepeated() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let discord = try FakeDiscord(directory: root, answer: .refuse("bad asset"))
        defer { discord.stop() }
        let client = DiscordPresenceClient(applicationID: "1", runtimeRoots: [root.path])
        let song = await presence("One")
        for _ in 0..<3 { await #expect(throws: DiscordError.rejected("bad asset")) { try await client.publish(song) } }
        #expect(discord.activities.count == 1)
        discord.respond(.accept)
        try await client.publish(await presence("Two"))
        // The refusal is forgotten once something else has been accepted.
        try await client.publish(song)
        #expect(discord.activities.count == 3)
    }

    @Test func silenceIsNotAcceptanceAndIsNotRepeated() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let discord = try FakeDiscord(directory: root, answer: .silence)
        defer { discord.stop() }
        let client = DiscordPresenceClient(applicationID: "1", runtimeRoots: [root.path], answerTimeout: 0.2)
        let song = await presence("One")
        for _ in 0..<3 { await #expect(throws: DiscordError.notResponding) { try await client.publish(song) } }
        #expect(discord.activities.count == 1)
    }

    @Test func aDiscordThatNeverSaysReadyIsNotAvailableAndIsLeftAlone() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let discord = try FakeDiscord(directory: root, handshake: .silence)
        defer { discord.stop() }
        let client = DiscordPresenceClient(applicationID: "1", runtimeRoots: [root.path], answerTimeout: 0.2)
        for _ in 0..<3 { #expect(await client.probeAvailability() == false) }
        #expect(discord.connections == 1)
        // Asking to reconnect tries again right away.
        await client.disconnect()
        #expect(await client.probeAvailability() == false)
        #expect(discord.connections == 2)
    }

    @Test func aRefusedApplicationSaysWhy() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let discord = try FakeDiscord(directory: root, handshake: .refuse("Invalid Client ID"))
        defer { discord.stop() }
        let client = DiscordPresenceClient(applicationID: "1", runtimeRoots: [root.path])
        let song = await presence("One")
        await #expect(throws: DiscordError.rejected("Invalid Client ID")) { try await client.publish(song) }
    }

    @Test func aPingIsAnswered() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let discord = try FakeDiscord(directory: root)
        defer { discord.stop() }
        let client = DiscordPresenceClient(applicationID: "1", runtimeRoots: [root.path])
        #expect(await client.probeAvailability())
        discord.ping()
        for _ in 0..<100 where discord.pongs == 0 {
            _ = await client.probeAvailability()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(discord.pongs == 1)
    }

    @Test func framesWithAnAbsurdLengthAreRefused() {
        var buffer = Data([1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0x7F])
        #expect(throws: DiscordError.self) { try DiscordFrame.next(from: &buffer) }
    }
}
