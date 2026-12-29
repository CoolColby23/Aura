import Foundation
import SwiftData

/// Where plays go while the real database cannot be opened. They are kept in a
/// small database of their own and added to the real one once it opens again, so
/// nothing shown as waiting disappears when Aura quits.
enum RecoverySession {
    static func directory(storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent("RecoverySession", isDirectory: true)
    }

    static func storeURL(for storeURL: URL) -> URL {
        directory(storeURL: storeURL).appendingPathComponent("Recovery.store")
    }

    /// Falls back to memory when the disk itself is the problem.
    @MainActor
    static func openStore(beside storeURL: URL) throws -> PersistenceStore {
        let directory = directory(storeURL: storeURL)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Only this person may read what they listened to.
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            return try PersistenceStore(
                storeURL: Self.storeURL(for: storeURL),
                // Older databases are imported into the real store, never this one.
                legacyStoreURL: directory.appendingPathComponent("none"), isTemporary: true)
        } catch {
            return try PersistenceStore(inMemory: true)
        }
    }

    /// Adds what was captured to `store`, then removes the stand-in. Safe to repeat:
    /// plays already there are skipped, so an interruption cannot duplicate them.
    @MainActor
    @discardableResult
    static func merge(into store: PersistenceStore) throws -> Int {
        guard !store.isTemporary, let mainURL = store.storeURL else { return 0 }
        let source = storeURL(for: mainURL)
        guard FileManager.default.fileExists(atPath: source.path) else { return 0 }
        let added = try autoreleasepool {
            let schema = Schema(versionedSchema: AuraSchemaV2.self)
            let container = try ModelContainer(
                for: schema, migrationPlan: AuraMigrationPlan.self,
                configurations: ModelConfiguration("AuraRecoverySession", schema: schema, url: source))
            return try store.adopt(from: ModelContext(container))
        }
        // The song in progress was usually last followed there. After an earlier merge
        // that failed, the real database may have followed a newer one since.
        if let checkpoint = SessionCheckpointStore(storeURL: source).load() {
            let main = SessionCheckpointStore(storeURL: mainURL)
            if let current = main.load(), current.tracker.observedAt > checkpoint.tracker.observedAt {
                try store.recordCutOff(in: checkpoint, unlessIn: current)
            } else {
                try main.write(checkpoint)
            }
        }
        try FileManager.default.removeItem(at: directory(storeURL: mainURL))
        return added
    }
}

extension PersistenceStore {
    /// Files the song a recovery checkpoint was following, when a newer song has
    /// taken its place and it can no longer continue.
    fileprivate func recordCutOff(in old: SessionCheckpointStore.Contents, unlessIn current: SessionCheckpointStore.Contents) throws {
        guard var session = old.tracker.active, session.accumulatedPlayTime > 0,
            session.id != current.tracker.active?.id, !current.tracker.finished.contains(where: { $0.session.id == session.id })
        else { return }
        let id = session.id
        guard try context.fetchCount(FetchDescriptor<ActivityRecord>(predicate: #Predicate { $0.id == id })) == 0 else { return }
        session.outcome = PlaybackSessionTracker.outcomeWhenCutOff(session)
        session.scrobbleNote = session.unscrobbledNote
        if session.outcome == .played {
            session.scrobbleNote = .heldWhenItQualified
            // The checkpoint does not say whose play it was, so the person decides.
            if old.approvedSessionIDs.contains(id) {
                switch admit(session) {
                case .accepted, .warning: session.outcome = .queued; session.scrobbleNote = nil
                case .rejected: session.scrobbleNote = .queueFull
                case .notSaved: session.scrobbleNote = .notSaved
                case .duplicate: session.scrobbleNote = nil
                }
            }
        }
        guard record(session) else { throw lastError ?? PersistenceError.save("The interrupted play could not be saved.") }
    }

    fileprivate func adopt(from other: ModelContext) throws -> Int {
        let known = Set(try context.fetch(FetchDescriptor<ActivityRecord>()).map(\.id))
        let queued = Set(try context.fetch(FetchDescriptor<ScrobbleRecord>()).map(\.duplicateKey))
        // Read everything first: a failure halfway must not leave plays without their
        // queue entries for some later save to write.
        let plays = try other.fetch(FetchDescriptor<ActivityRecord>())
        let entries = try other.fetch(FetchDescriptor<ScrobbleRecord>())
        var added = 0
        for play in plays where !known.contains(play.id) {
            context.insert(ActivityRecord(copying: play))
            added += 1
        }
        for entry in entries where entry.state != .submitted {
            // A play already in this database has its own queue entry, or was sent.
            if queued.contains(entry.duplicateKey) { continue }
            if let id = entry.activityID, known.contains(id) { continue }
            context.insert(ScrobbleRecord(copying: entry))
        }
        do { try context.save() } catch {
            context.rollback()
            throw error
        }
        return added
    }
}

extension ActivityRecord {
    fileprivate convenience init(copying other: ActivityRecord) {
        self.init(
            recovered: .init(
                id: other.id, title: other.title, artist: other.artist, album: other.album, startedAt: other.startedAt,
                outcomeRaw: other.outcomeRaw, persistentID: other.persistentID, duration: other.duration,
                trackDuration: other.trackDuration, listenedTime: other.listenedTime, finalizedAt: other.finalizedAt,
                platformRaw: other.platformRaw))
        artworkData = other.artworkData
    }
}

extension ScrobbleRecord {
    fileprivate convenience init(copying other: ScrobbleRecord) {
        self.init(
            duplicateKey: other.duplicateKey, title: other.title, artist: other.artist, album: other.album,
            startedAt: other.startedAt, duration: other.duration)
        id = other.id
        attempts = other.attempts
        nextAttemptAt = other.nextAttemptAt
        lastError = other.lastError
        stateRaw = other.stateRaw
        account = other.account
        activityID = other.activityID
    }
}
