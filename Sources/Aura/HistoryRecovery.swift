import Foundation
import SwiftData

/// Finds plays that older copies of the database still hold and this one does
/// not. Aura 2.0 kept only the newest 5,000 plays whatever the retention setting
/// said, so the pre-rename store and automatic backups can be the only place the
/// earlier ones survive.
enum HistoryRecovery {
    struct RecoveredPlay: Sendable, Equatable {
        let id: UUID
        let title: String
        let artist: String
        let album: String?
        let startedAt: Date
        let outcomeRaw: String
        let persistentID: String?
        let duration: Double?
        let trackDuration: Double?
        let listenedTime: Double?
        let finalizedAt: Date?
        let platformRaw: String?
    }

    /// Older databases beside the live one, newest layouts first.
    static func candidateStores(storeURL: URL, legacyStoreURL: URL?, fileManager: FileManager = .default) -> [URL] {
        let directory = storeURL.deletingLastPathComponent()
        var candidates: [URL] = []
        for folder in ["StoreBackups", "FailedStores"] {
            let root = directory.appendingPathComponent(folder, isDirectory: true)
            let children = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            candidates += children.sorted { $0.lastPathComponent > $1.lastPathComponent }
                .map { $0.appendingPathComponent(storeURL.lastPathComponent) }
        }
        if let legacyStoreURL { candidates.append(legacyStoreURL) }
        return candidates.filter { fileManager.fileExists(atPath: $0.path) }
    }

    /// Reads every play from the given databases. Each is copied to a temporary
    /// folder first, so opening and migrating it can never alter the original.
    /// Databases that cannot be opened are skipped.
    static func plays(in stores: [URL], fileManager: FileManager = .default) -> [RecoveredPlay] {
        var byID: [UUID: RecoveredPlay] = [:]
        for store in stores {
            let scratch = fileManager.temporaryDirectory.appendingPathComponent("Aura-Recovery-\(UUID().uuidString)", isDirectory: true)
            defer { try? fileManager.removeItem(at: scratch) }
            autoreleasepool {
                do {
                    try fileManager.createDirectory(
                        at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let copy = scratch.appendingPathComponent("Recovery.store")
                    try PersistenceRecovery.copyStoreBundle(from: store, to: copy, fileManager: fileManager, includingArtwork: false)
                    for play in try read(copy) where byID[play.id] == nil { byID[play.id] = play }
                } catch {
                    return
                }
            }
        }
        return byID.values.sorted { $0.startedAt < $1.startedAt }
    }

    private static func read(_ url: URL) throws -> [RecoveredPlay] {
        let schema = Schema(versionedSchema: AuraSchemaV1.self)
        let container = try ModelContainer(
            for: schema, migrationPlan: AuraMigrationPlan.self,
            configurations: ModelConfiguration("AuraRecovery", schema: schema, url: url))
        return try ModelContext(container).fetch(FetchDescriptor<ActivityRecord>()).map {
            RecoveredPlay(
                id: $0.id, title: $0.title, artist: $0.artist, album: $0.album, startedAt: $0.startedAt,
                outcomeRaw: $0.outcomeRaw, persistentID: $0.persistentID, duration: $0.duration,
                trackDuration: $0.trackDuration, listenedTime: $0.listenedTime, finalizedAt: $0.finalizedAt,
                platformRaw: $0.platformRaw)
        }
    }
}

extension PersistenceStore {
    /// Plays that recovery would add: not already here, not demo data, and not
    /// older than the chosen retention period.
    func missingPlays(from plays: [HistoryRecovery.RecoveredPlay], retentionDays: Int, now: Date = .now) throws -> [HistoryRecovery.RecoveredPlay] {
        // Backup files round dates to a second, so a restored play is matched by
        // its track and second as well as by identifier.
        func key(_ title: String, _ artist: String, _ date: Date) -> String {
            "\(title)\u{1f}\(artist)\u{1f}\(Int(date.timeIntervalSince1970))"
        }
        var ids: Set<UUID> = []
        var keys: Set<String> = []
        for row in try context.fetch(FetchDescriptor<ActivityRecord>()) {
            ids.insert(row.id)
            keys.insert(key(row.title, row.artist, row.startedAt))
        }
        let cutoff = retentionDays > 0 ? Calendar.current.date(byAdding: .day, value: -retentionDays, to: now) : nil
        return plays.filter { play in
            if let cutoff, play.startedAt < cutoff { return false }
            guard !DemoPlaybackSequence.contains(persistentID: play.persistentID) else { return false }
            return ids.insert(play.id).inserted && keys.insert(key(play.title, play.artist, play.startedAt)).inserted
        }
    }

    /// Adds recovered plays to history. They are never sent to Last.fm.
    func insertRecovered(_ plays: [HistoryRecovery.RecoveredPlay]) throws {
        for play in plays { context.insert(ActivityRecord(recovered: play)) }
        do { try context.save() } catch {
            context.rollback()
            throw error
        }
        // Older copies marked every sent play as waiting.
        settleSentPlays()
    }
}
