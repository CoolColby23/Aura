import AppKit
import Foundation
import SwiftData
import Testing

@testable import Aura

@MainActor
@Suite("History preservation")
struct HistoryPreservationTests {
    private func session(_ index: Int, id: UUID = UUID(), outcome: SessionOutcome = .played, listened: Double = 100) -> PlaybackSession {
        PlaybackSession(
            id: id,
            track: .init(
                identity: .init(persistentID: "track-\(index)"), title: "Track \(index)", artist: "Artist", album: nil,
                duration: 180, source: .localFile, appleMusicURL: nil, artworkReference: nil),
            startedAt: Date(timeIntervalSinceNow: Double(index - 10_000)),
            accumulatedPlayTime: listened, lastPosition: listened, eligibility: .eligible, outcome: outcome)
    }

    private func largeCover(_ side: Int = 700) throws -> Data {
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        // Noise keeps the PNG large, like a real cover.
        var generator = SystemRandomNumberGenerator()
        let bytes = try #require(bitmap.bitmapData)
        for index in 0..<(bitmap.bytesPerRow * side) { bytes[index] = UInt8.random(in: 0...255, using: &generator) }
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func recordingPastFiveThousandPlaysNeverDropsTheOldest() throws {
        let store = try PersistenceStore(inMemory: true)
        for index in 0..<5_000 { store.context.insert(ActivityRecord(session: session(index))) }
        store.save()
        store.record(session(5_000))
        #expect(try store.context.fetchCount(FetchDescriptor<ActivityRecord>()) == 5_001)
        let first = "Track 0"
        #expect(try store.context.fetchCount(FetchDescriptor<ActivityRecord>(predicate: #Predicate { $0.title == first })) == 1)
    }

    @Test func recordingTheSameSessionAgainUpdatesItInPlace() throws {
        let store = try PersistenceStore(inMemory: true)
        let id = UUID()
        store.record(session(1, id: id, outcome: .interrupted, listened: 40))
        store.record(session(1, id: id, outcome: .played, listened: 120))
        let rows = try store.context.fetch(FetchDescriptor<ActivityRecord>())
        #expect(rows.count == 1)
        #expect(rows.first?.listenedTime == 120)
        #expect(rows.first?.outcomeRaw == SessionOutcome.played.rawValue)
    }

    @Test func largeCoversAreStoredAsSmallThumbnails() throws {
        let cover = try largeCover()
        let store = try PersistenceStore(inMemory: true)
        store.record(session(1), artworkData: cover)
        let stored = try #require(store.context.fetch(FetchDescriptor<ActivityRecord>()).first?.artworkData)
        #expect(stored.count < 60_000)
        #expect(cover.count > 500_000)
        let image = try #require(NSBitmapImageRep(data: stored))
        #expect(max(image.pixelsWide, image.pixelsHigh) == HistoryArtwork.maximumPixelSize)
        #expect(HistoryArtwork.thumbnail(from: Data(repeating: 7, count: 50_000)) == nil)
    }

    @Test func compactionShrinksOldCoversAndKeepsEveryPlay() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Aura.store")
        let store = try PersistenceStore(storeURL: url, legacyStoreURL: directory.appendingPathComponent("none.store"))
        let cover = try largeCover()
        for index in 0..<7 { store.context.insert(ActivityRecord(session: session(index), artworkData: index == 3 ? nil : cover)) }
        store.save()
        #expect(await store.compactStoredArtwork(batchSize: 3, pause: .zero))
        let rows = try store.context.fetch(FetchDescriptor<ActivityRecord>(sortBy: [SortDescriptor(\.startedAt)]))
        #expect(rows.map(\.title) == (0..<7).map { "Track \($0)" })
        #expect(rows.map { $0.artworkData == nil } == [false, false, false, true, false, false, false])
        #expect(rows.compactMap(\.artworkData).allSatisfy { $0.count < 60_000 })
    }

    @Test func recoveryAddsOnlyMissingPlaysAndLeavesTheOldStoreAlone() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let none = directory.appendingPathComponent("none.store")
        let legacyURL = directory.appendingPathComponent("PresenceFM/PresenceFM.store")
        let originalURL = directory.appendingPathComponent("Original/PresenceFM.store")
        let shared = session(2)
        try autoreleasepool {
            let legacy = try PersistenceStore(storeURL: originalURL, legacyStoreURL: none)
            for value in [session(1), shared] { legacy.context.insert(ActivityRecord(session: value)) }
            legacy.save()
            // Work from a detached copy: SQLite may still checkpoint the store
            // this test created after its container is released.
            try FileManager.default.createDirectory(
                at: legacyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PersistenceRecovery.copyStoreBundle(from: originalURL, to: legacyURL, fileManager: .default)
        }
        let before = try Data(contentsOf: legacyURL)

        let storeURL = directory.appendingPathComponent("Aura/Aura.store")
        let store = try PersistenceStore(storeURL: storeURL, legacyStoreURL: none)
        store.record(shared)
        store.record(session(3))
        let candidates = HistoryRecovery.candidateStores(storeURL: storeURL, legacyStoreURL: legacyURL)
        #expect(candidates.contains(legacyURL))
        let found = HistoryRecovery.plays(in: candidates)
        let missing = try store.missingPlays(from: found, retentionDays: 0)
        #expect(missing.map(\.title) == ["Track 1"])
        try store.insertRecovered(missing)
        #expect(try store.missingPlays(from: found, retentionDays: 0).isEmpty)
        #expect(try store.context.fetchCount(FetchDescriptor<ActivityRecord>()) == 3)
        #expect(try store.context.fetchCount(FetchDescriptor<ScrobbleRecord>()) == 0)
        #expect(try Data(contentsOf: legacyURL) == before)
    }

    @Test func recoveryHonorsTheRetentionPeriod() throws {
        let store = try PersistenceStore(inMemory: true)
        let old = HistoryRecovery.RecoveredPlay(
            id: UUID(), title: "Old", artist: "Artist", album: nil, startedAt: .now.addingTimeInterval(-60 * 86_400),
            outcomeRaw: "played", persistentID: nil, duration: nil, trackDuration: nil, listenedTime: nil,
            finalizedAt: nil, platformRaw: nil)
        #expect(try store.missingPlays(from: [old], retentionDays: 30).isEmpty)
        #expect(try store.missingPlays(from: [old], retentionDays: 90).count == 1)
    }

    @Test func aBackupFolderWithoutADatabaseDoesNotDisplaceTheStore() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appendingPathComponent("Aura.store")
        try Data("live".utf8).write(to: store)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("StoreBackups/empty"), withIntermediateDirectories: true)
        #expect(throws: PersistenceRecoveryError.self) { try PersistenceRecovery.restoreLatestBackup(storeURL: store) }
        #expect(try String(contentsOf: store, encoding: .utf8) == "live")
    }

    @Test func copyingAStoreBringsItsExternalArtworkAlong() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("PresenceFM.store")
        try Data("db".utf8).write(to: source)
        let external = PersistenceRecovery.supportDirectory(source).appendingPathComponent("_EXTERNAL_DATA")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try Data("cover".utf8).write(to: external.appendingPathComponent("A"))
        let destination = directory.appendingPathComponent("Aura.store")
        try PersistenceRecovery.copyStoreBundle(from: source, to: destination, fileManager: .default)
        let copied = directory.appendingPathComponent(".Aura_SUPPORT/_EXTERNAL_DATA/A")
        #expect(try String(contentsOf: copied, encoding: .utf8) == "cover")
    }
}
