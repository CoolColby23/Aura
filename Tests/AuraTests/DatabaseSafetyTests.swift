import Foundation
import SwiftData
import Testing

@testable import Aura

private func session(_ title: String, startedAt: Date = .now, duration: Double = 200, outcome: SessionOutcome = .played) -> PlaybackSession {
    .init(
        id: UUID(),
        track: .init(
            identity: .init(persistentID: title), title: title, artist: "Artist", album: nil, duration: duration, source: .localFile,
            appleMusicURL: nil, artworkReference: nil, platform: .spotify),
        startedAt: startedAt, accumulatedPlayTime: 150, lastPosition: 150, eligibility: .eligible, outcome: outcome)
}

private func withFolder(_ work: (URL) throws -> Void) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AuraDB-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try work(folder)
}

/// Fails one chosen move, the way a full disk or a permission change would.
private final class FailingFileManager: FileManager, @unchecked Sendable {
    var movesBeforeFailure = Int.max
    override func moveItem(at source: URL, to destination: URL) throws {
        movesBeforeFailure -= 1
        if movesBeforeFailure < 0 { throw CocoaError(.fileWriteOutOfSpace) }
        try super.moveItem(at: source, to: destination)
    }
}

@MainActor
@Suite("Restoring the database")
struct DatabaseRestoreTests {
    private func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    private func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    /// A live store of three files and a backup of two, all recognizable.
    private func layOut(_ folder: URL) throws -> URL {
        let store = folder.appendingPathComponent("Aura.store")
        try write("live", store)
        try write("live-wal", folder.appendingPathComponent("Aura.store-wal"))
        try write("live-cover", PersistenceRecovery.supportDirectory(store).appendingPathComponent("cover"))
        try write("saved", folder.appendingPathComponent("StoreBackups/one/Aura.store"))
        try write("saved-cover", folder.appendingPathComponent("StoreBackups/one/.Aura_SUPPORT/cover"))
        return store
    }

    @Test func aFailureAtAnyMoveLeavesTheOriginalComplete() throws {
        // Enough steps to cover every move, and then the one where none fails.
        var completed = false
        for step in 0..<20 where !completed {
            try withFolder { folder in
                let store = try layOut(folder)
                let files = FailingFileManager()
                files.movesBeforeFailure = step
                do {
                    try PersistenceRecovery.restoreLatestBackup(storeURL: store, fileManager: files, validate: { _ in })
                    completed = true
                } catch {
                    // The disk works again on the next launch, which finishes the job.
                    _ = try PersistenceRecovery.prepare(storeURL: store, legacyStoreURL: nil)
                    let state = [read(store), read(PersistenceRecovery.supportDirectory(store).appendingPathComponent("cover"))]
                    #expect(state == ["live", "live-cover"] || state == ["saved", "saved-cover"], "mixed files after step \(step): \(state)")
                    if state.first == "live" { #expect(read(folder.appendingPathComponent("Aura.store-wal")) == "live-wal") }
                }
                let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".store-replacement") }
                #expect(leftovers.isEmpty)
            }
        }
        #expect(completed)
    }

    @Test func aRestoreReplacesEveryFileAndKeepsTheOldOnes() throws {
        try withFolder { folder in
            let store = try layOut(folder)
            try PersistenceRecovery.restoreLatestBackup(storeURL: store, validate: { _ in })
            #expect(read(store) == "saved")
            // The old write-ahead log must never be applied to the restored file.
            #expect(!FileManager.default.fileExists(atPath: store.path + "-wal"))
            #expect(read(PersistenceRecovery.supportDirectory(store).appendingPathComponent("cover")) == "saved-cover")
            let failedRoot = folder.appendingPathComponent("FailedStores")
            let failed = failedRoot.appendingPathComponent(try #require(FileManager.default.contentsOfDirectory(atPath: failedRoot.path).first))
            #expect(read(failed.appendingPathComponent("Aura.store-wal")) == "live-wal")
            #expect(read(failed.appendingPathComponent(".Aura_SUPPORT/cover")) == "live-cover")
        }
    }

    @Test func aDamagedBackupIsSkippedForAnOlderSoundOne() throws {
        try withFolder { folder in
            let store = folder.appendingPathComponent("Aura.store")
            let good = folder.appendingPathComponent("StoreBackups/old/Aura.store")
            try FileManager.default.createDirectory(at: good.deletingLastPathComponent(), withIntermediateDirectories: true)
            try autoreleasepool {
                let original = try PersistenceStore(storeURL: good, legacyStoreURL: folder.appendingPathComponent("none"))
                original.record(session("Kept"))
            }
            Thread.sleep(forTimeInterval: 0.05)
            try write("not a database", folder.appendingPathComponent("StoreBackups/new/Aura.store"))
            try write("broken", store)
            try PersistenceRecovery.restoreLatestBackup(storeURL: store)
            let reopened = try PersistenceStore(storeURL: store, legacyStoreURL: folder.appendingPathComponent("none"))
            #expect(try reopened.context.fetch(FetchDescriptor<ActivityRecord>()).map(\.title) == ["Kept"])
        }
    }

    @Test func onlyDamagedBackupsLeaveTheCurrentFilesAlone() throws {
        try withFolder { folder in
            let store = try layOut(folder)
            #expect(throws: PersistenceRecoveryError.self) { try PersistenceRecovery.restoreLatestBackup(storeURL: store) }
            #expect(read(store) == "live")
            #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("FailedStores").path))
            #expect(try !FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".restore-") })
        }
    }

    /// Each launch used to back up the store that would not open, and two launches
    /// were enough to push out the last good copy.
    @Test func aStoreThatKeepsFailingToOpenDoesNotReplaceGoodBackups() throws {
        try withFolder { folder in
            let store = try layOut(folder)
            for _ in 0..<5 { _ = try PersistenceRecovery.prepare(storeURL: store, legacyStoreURL: nil) }
            #expect(read(folder.appendingPathComponent("StoreBackups/one/Aura.store")) == "saved")
        }
    }

    @Test func aDatabaseFromTheLastReleaseOpensWithEverything() throws {
        try withFolder { folder in
            let url = folder.appendingPathComponent("Aura.store")
            let start = Date(timeIntervalSince1970: 1_700_000_000)
            try autoreleasepool {
                let schema = Schema(versionedSchema: AuraSchemaV1.self)
                let old = try ModelContainer(for: schema, configurations: ModelConfiguration("Aura", schema: schema, url: url))
                old.mainContext.insert(AuraSchemaV1.ActivityRecord(session: session("Heard", startedAt: start, outcome: .queued)))
                old.mainContext.insert(
                    AuraSchemaV1.ScrobbleRecord(duplicateKey: "k", title: "Heard", artist: "Artist", album: nil, startedAt: start, duration: 200))
                try old.mainContext.save()
            }
            let store = try PersistenceStore(storeURL: url, legacyStoreURL: folder.appendingPathComponent("none"))
            let entry = try #require(try store.context.fetch(FetchDescriptor<ScrobbleRecord>()).first)
            #expect(entry.title == "Heard" && entry.startedAt == start && entry.state == .pending)
            #expect(entry.account == nil && entry.activityID == nil)
            #expect(store.activity(for: entry)?.title == "Heard")
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("StoreBackups").path).count == 1)
        }
    }
}

/// Reads a database written by the released app, when one is supplied. See
/// `Documentation/PERSISTENCE.md`.
@MainActor
struct ReleasedDatabaseTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AURA_RELEASED_STORE"] != nil))
    func opensACopyOfAReleasedDatabase() throws {
        let source = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AURA_RELEASED_STORE"]))
        try withFolder { folder in
            let copy = folder.appendingPathComponent("Aura.store")
            try PersistenceRecovery.copyStoreBundle(from: source, to: copy, fileManager: .default)
            let store = try PersistenceStore(storeURL: copy, legacyStoreURL: folder.appendingPathComponent("none"))
            #expect(try store.context.fetchCount(FetchDescriptor<ActivityRecord>()) > 0)
            #expect(try store.context.fetchCount(FetchDescriptor<ScrobbleRecord>()) > 0)
        }
    }
}

@MainActor
@Suite("Recovery mode")
struct RecoverySessionTests {
    @Test func playsCapturedInRecoveryModeReachTheRealDatabaseOnce() throws {
        try withFolder { folder in
            let mainURL = folder.appendingPathComponent("Aura.store")
            let none = folder.appendingPathComponent("none")
            let play = session("While away", outcome: .queued)
            try autoreleasepool {
                let standIn = try RecoverySession.openStore(beside: mainURL)
                #expect(standIn.isTemporary && !standIn.isInMemory)
                let permissions = try FileManager.default.attributesOfItem(atPath: RecoverySession.directory(storeURL: mainURL).path)[.posixPermissions]
                #expect(permissions as? Int == 0o700)
                _ = standIn.admit(play, account: "tester")
                #expect(standIn.record(play))
            }
            // A second launch in recovery mode continues with the same plays.
            try autoreleasepool {
                let again = try RecoverySession.openStore(beside: mainURL)
                #expect(try again.context.fetchCount(FetchDescriptor<ActivityRecord>()) == 1)
            }
            let copy = folder.appendingPathComponent("copy")
            try FileManager.default.copyItem(at: RecoverySession.directory(storeURL: mainURL), to: copy)

            let store = try PersistenceStore(storeURL: mainURL, legacyStoreURL: none)
            #expect(try RecoverySession.merge(into: store) == 1)
            let entry = try #require(try store.context.fetch(FetchDescriptor<ScrobbleRecord>()).first)
            #expect(entry.account == "tester" && entry.activityID == play.id && entry.state == .pending)
            #expect(!FileManager.default.fileExists(atPath: RecoverySession.directory(storeURL: mainURL).path))
            #expect(try RecoverySession.merge(into: store) == 0)
            // Quitting after the save but before the removal adds nothing twice.
            try FileManager.default.moveItem(at: copy, to: RecoverySession.directory(storeURL: mainURL))
            #expect(try RecoverySession.merge(into: store) == 0)
            #expect(try store.context.fetchCount(FetchDescriptor<ActivityRecord>()) == 1)
            #expect(try store.context.fetchCount(FetchDescriptor<ScrobbleRecord>()) == 1)
        }
    }

    @Test func mergingKeepsANewerSongInProgress() throws {
        try withFolder { folder in
            let mainURL = folder.appendingPathComponent("Aura.store")
            try autoreleasepool { _ = try RecoverySession.openStore(beside: mainURL) }
            let old = session("Cut off"), current = session("Now")
            func checkpoint(_ seconds: Double) -> SessionCheckpointStore.Contents {
                let active = seconds < 2_000 ? old : current
                return .init(
                    tracker: .init(active: active, observedAt: Date(timeIntervalSince1970: seconds), finished: []), approvedSessionIDs: [active.id])
            }
            let main = SessionCheckpointStore(storeURL: mainURL)
            main.save(checkpoint(2_000))
            SessionCheckpointStore(storeURL: RecoverySession.storeURL(for: mainURL)).save(checkpoint(1_000))
            let store = try PersistenceStore(storeURL: mainURL, legacyStoreURL: folder.appendingPathComponent("none"))
            try RecoverySession.merge(into: store)
            #expect(main.load()?.tracker.active?.id == current.id)
            // The older song is not lost: it is in History, waiting for its owner.
            let row = try #require(try store.context.fetch(FetchDescriptor<ActivityRecord>()).first)
            #expect(row.id == old.id && row.storedOutcome.outcome == .queued)
            let entry = try #require(try store.context.fetch(FetchDescriptor<ScrobbleRecord>()).first)
            #expect(entry.activityID == old.id && entry.account == nil)
        }
    }

    @Test func recoveryPlaysStayWhenTheSongInProgressCannotBeCopied() throws {
        try withFolder { folder in
            let mainURL = folder.appendingPathComponent("Aura.store")
            try autoreleasepool { _ = try RecoverySession.openStore(beside: mainURL) }
            let source = SessionCheckpointStore(storeURL: RecoverySession.storeURL(for: mainURL))
            source.save(.init(tracker: .init(active: nil, observedAt: .now, finished: []), approvedSessionIDs: []))
            // A folder in its place makes the file impossible to write.
            let main = SessionCheckpointStore(storeURL: mainURL)
            try FileManager.default.createDirectory(at: main.url.appendingPathComponent("blocked"), withIntermediateDirectories: true)
            let store = try PersistenceStore(storeURL: mainURL, legacyStoreURL: folder.appendingPathComponent("none"))
            #expect(throws: (any Error).self) { try RecoverySession.merge(into: store) }
            #expect(source.load() != nil)
        }
    }

    @Test func restoringInRecoveryModeBacksUpItsPlaysFirst() throws {
        try withFolder { folder in
            let mainURL = folder.appendingPathComponent("Aura.store")
            let preferences = Preferences(defaults: UserDefaults(suiteName: temporarySuite(UUID().uuidString))!)
            let empty = try BackupService.make(store: PersistenceStore(inMemory: true), preferences: preferences)
            let standIn = try RecoverySession.openStore(beside: mainURL)
            standIn.record(session("While away"))
            try BackupService.restore(empty, store: standIn, preferences: preferences)
            let backups = BackupService.recoveryBackupDirectory(storeURL: try #require(standIn.storeURL))
            #expect(backups.path.hasPrefix(folder.path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: backups.path).count == 1)
        }
    }
}

@MainActor
@Suite("Backup files")
struct BackupFileTests {
    private func preferences() -> Preferences { Preferences(defaults: UserDefaults(suiteName: temporarySuite(UUID().uuidString))!) }

    @Test func rotationOnlyRemovesFilesAuraWrote() throws {
        try withFolder { folder in
            let mine = ["My library.aurabackup", "automatic-copy.aurabackup", "automatic-12 (keep).aurabackup"]
            for name in mine { try Data("mine".utf8).write(to: folder.appendingPathComponent(name)) }
            try Data("old".utf8).write(to: folder.appendingPathComponent("automatic-1700000000.aurabackup"))
            let backup = try BackupService.make(store: PersistenceStore(inMemory: true), preferences: preferences())
            // Written within the same second, so each needs a name of its own.
            for _ in 0..<4 { try BackupService.writeAutomaticBackup(backup, in: folder) }
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(Set(mine).isSubset(of: names))
            #expect(names.filter(BackupService.isAutomaticBackup).count == 2)
        }
    }

    @Test(arguments: [1e300, .infinity, -1]) func anImpossibleQueueLengthIsRefused(duration: Double) throws {
        let store = try PersistenceStore(inMemory: true), preferences = preferences()
        let row = ScrobbleRecord(duplicateKey: "k", title: "T", artist: "A", album: nil, startedAt: .now, duration: duration)
        store.context.insert(row)
        let backup = try BackupService.make(store: store, preferences: preferences)
        #expect(throws: BackupError.self) { try BackupService.validate(backup) }
    }

    @Test func aBackupKeepsWhichAccountAPlayIsFor() throws {
        let store = try PersistenceStore(inMemory: true), preferences = preferences()
        let play = session("Song")
        store.enqueue(play, account: "tester")
        let backup = try BackupService.decode(BackupService.encode(BackupService.make(store: store, preferences: preferences)))
        try BackupService.restore(backup, store: store, preferences: preferences)
        let entry = try #require(try store.context.fetch(FetchDescriptor<ScrobbleRecord>()).first)
        #expect(entry.account == "tester" && entry.activityID == play.id)
    }
}
