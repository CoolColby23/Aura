import Foundation
import SwiftData

enum QueueState: String, Codable, Sendable { case pending, retrying, permanentlyFailed, submitted }

enum AuraSchemaV0: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static var models: [any PersistentModel.Type] {
        [ActivityRecord.self, ScrobbleRecord.self, DiagnosticRecord.self]
    }

    @Model final class ActivityRecord {
        @Attribute(.unique) var id: UUID
        var title: String
        var artist: String
        var album: String?
        var startedAt: Date
        var outcomeRaw: String
        var persistentID: String?
        var duration: Double?
        var listenedTime: Double?
        @Attribute(.externalStorage) var artworkData: Data?

        init(
            id: UUID, title: String, artist: String, album: String?, startedAt: Date,
            outcomeRaw: String, persistentID: String?, duration: Double?, listenedTime: Double?
        ) {
            self.id = id; self.title = title; self.artist = artist; self.album = album
            self.startedAt = startedAt; self.outcomeRaw = outcomeRaw; self.persistentID = persistentID
            self.duration = duration; self.listenedTime = listenedTime
        }
    }

    @Model final class ScrobbleRecord {
        @Attribute(.unique) var id: UUID
        @Attribute(.unique) var duplicateKey: String
        var title: String
        var artist: String
        var album: String?
        var startedAt: Date
        var duration: Double
        var attempts: Int
        var nextAttemptAt: Date
        var lastError: String?
        var stateRaw: String

        init(id: UUID, duplicateKey: String, title: String, artist: String, startedAt: Date, duration: Double) {
            self.id = id; self.duplicateKey = duplicateKey; self.title = title; self.artist = artist
            self.startedAt = startedAt; self.duration = duration; attempts = 0
            nextAttemptAt = startedAt; stateRaw = QueueState.pending.rawValue
        }
    }

    @Model final class DiagnosticRecord {
        @Attribute(.unique) var id: UUID
        var timestamp: Date
        var category: String
        var message: String
        init(category: String, message: String) {
            id = UUID(); timestamp = .now; self.category = category; self.message = message
        }
    }
}

enum AuraSchemaV1: VersionedSchema {
    static let versionIdentifier = Schema.Version(2, 0, 0)
    static var models: [any PersistentModel.Type] {
        [ActivityRecord.self, ScrobbleRecord.self, DiagnosticRecord.self, IntegrationHealthEvent.self]
    }

    @Model final class ActivityRecord {
        @Attribute(.unique) var id: UUID
        var title: String
        var artist: String
        var album: String?
        var startedAt: Date
        var outcomeRaw: String
        var persistentID: String?
        var duration: Double?
        var trackDuration: Double?
        var listenedTime: Double?
        var finalizedAt: Date?
        var platformRaw: String?
        @Attribute(.externalStorage) var artworkData: Data?

        init(session: PlaybackSession, artworkData: Data? = nil) {
            id = session.id; title = session.track.title; artist = session.track.artist
            album = session.track.album; startedAt = session.startedAt
            outcomeRaw = StoredOutcome(session.outcome, note: session.scrobbleNote).raw
            persistentID = session.track.identity.persistentID
            duration = session.track.duration; trackDuration = session.track.duration
            listenedTime = session.accumulatedPlayTime; finalizedAt = .now
            platformRaw = session.track.platform.rawValue; self.artworkData = artworkData
        }

        init(recovered play: HistoryRecovery.RecoveredPlay) {
            id = play.id; title = play.title; artist = play.artist; album = play.album
            startedAt = play.startedAt; outcomeRaw = play.outcomeRaw; persistentID = play.persistentID
            duration = play.duration; trackDuration = play.trackDuration
            listenedTime = play.listenedTime; finalizedAt = play.finalizedAt; platformRaw = play.platformRaw
        }

        /// The outcome names used by the frozen CSV format.
        var outcomeLabel: String {
            switch StoredOutcome(raw: outcomeRaw).outcome {
            case .played, .queued, .submitted: "Played"
            case .listened: "Listened"
            case .skipped: "Skipped"
            case .interrupted: "Interrupted"
            case .failed: "Failed"
            case .active: "Playing"
            case nil: outcomeRaw.capitalized
            }
        }
    }

    @Model final class ScrobbleRecord {
        @Attribute(.unique) var id: UUID
        @Attribute(.unique) var duplicateKey: String
        var title: String
        var artist: String
        var album: String?
        var startedAt: Date
        var duration: Double
        var attempts: Int
        var nextAttemptAt: Date
        var lastError: String?
        var stateRaw: String

        init(duplicateKey: String, title: String, artist: String, album: String?, startedAt: Date, duration: Double) {
            id = UUID(); self.duplicateKey = duplicateKey; self.title = title; self.artist = artist; self.album = album
            self.startedAt = startedAt; self.duration = duration; attempts = 0
            nextAttemptAt = startedAt; stateRaw = QueueState.pending.rawValue
        }
    }

    @Model final class DiagnosticRecord {
        @Attribute(.unique) var id: UUID
        var timestamp: Date
        var category: String
        var message: String
        init(category: String, message: String) {
            id = UUID(); timestamp = .now; self.category = category; self.message = message
        }
    }

    @Model final class IntegrationHealthEvent {
        @Attribute(.unique) var id: UUID
        var timestamp: Date
        var integrationRaw: String
        var stateRaw: String

        init(integration: IntegrationID, state: IntegrationState, timestamp: Date = .now) {
            id = UUID(); self.timestamp = timestamp
            integrationRaw = integration.rawValue; stateRaw = state.rawValue
        }
    }
}

/// Adds who a waiting play belongs to and which play in History it came from.
/// Everything else is unchanged from `AuraSchemaV1`.
enum AuraSchemaV2: VersionedSchema {
    static let versionIdentifier = Schema.Version(3, 0, 0)
    static var models: [any PersistentModel.Type] {
        [
            AuraSchemaV1.ActivityRecord.self, ScrobbleRecord.self,
            AuraSchemaV1.DiagnosticRecord.self, AuraSchemaV1.IntegrationHealthEvent.self,
        ]
    }

    @Model final class ScrobbleRecord {
        @Attribute(.unique) var id: UUID
        @Attribute(.unique) var duplicateKey: String
        var title: String
        var artist: String
        var album: String?
        var startedAt: Date
        var duration: Double
        var attempts: Int
        var nextAttemptAt: Date
        var lastError: String?
        var stateRaw: String
        /// The Last.fm account this play is for. `nil` when nobody was signed in, or
        /// when an earlier version, which kept no owner, saved the play.
        var account: String?
        /// The `ActivityRecord` for the same play. `nil` for plays from earlier versions.
        var activityID: UUID?

        init(session: PlaybackSession, now: Date = .now, account: String? = nil) {
            id = UUID(); duplicateKey = session.duplicateKey
            title = session.track.title; artist = session.track.artist; album = session.track.album
            startedAt = session.startedAt
            // A zero duration is the queue's durable signal for Apple Music Radio:
            // the Last.fm client omits unknown duration and marks it as radio-selected.
            duration = session.track.isAppleMusicRadio ? 0 : session.track.duration
            attempts = 0; nextAttemptAt = now; stateRaw = QueueState.pending.rawValue
            self.account = account; activityID = session.id
        }

        init(duplicateKey: String, title: String, artist: String, album: String?, startedAt: Date, duration: Double) {
            id = UUID(); self.duplicateKey = duplicateKey; self.title = title; self.artist = artist; self.album = album
            self.startedAt = startedAt; self.duration = duration; attempts = 0
            nextAttemptAt = startedAt; stateRaw = QueueState.pending.rawValue
        }

        var state: QueueState {
            get { QueueState(rawValue: stateRaw) ?? .pending }
            set { stateRaw = newValue.rawValue }
        }

        func belongs(to other: String?) -> Bool { LastFMAccount.isSame(account, other) }
    }
}

enum LastFMAccount {
    /// Last.fm names are not case sensitive.
    static func isSame(_ lhs: String?, _ rhs: String?) -> Bool { lhs?.lowercased() == rhs?.lowercased() }
}

typealias ActivityRecord = AuraSchemaV1.ActivityRecord
typealias ScrobbleRecord = AuraSchemaV2.ScrobbleRecord
typealias DiagnosticRecord = AuraSchemaV1.DiagnosticRecord
typealias IntegrationHealthEvent = AuraSchemaV1.IntegrationHealthEvent

enum AuraMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [AuraSchemaV0.self, AuraSchemaV1.self, AuraSchemaV2.self] }
    static var stages: [MigrationStage] {
        [
            .lightweight(fromVersion: AuraSchemaV0.self, toVersion: AuraSchemaV1.self),
            .lightweight(fromVersion: AuraSchemaV1.self, toVersion: AuraSchemaV2.self),
        ]
    }
}

enum PersistenceError: LocalizedError {
    case save(String)
    case queueCapacity(String)

    var errorDescription: String? {
        switch self {
        case .save(let message): "Local data could not be saved: \(message)"
        case .queueCapacity(let message): message
        }
    }
}

enum QueueAdmission: Equatable {
    case accepted
    case duplicate
    case warning(String)
    case rejected(String)
    /// The play could not be written to disk. It is retried with the next save, but
    /// must not be described as safely waiting until then.
    case notSaved(String)
}

@MainActor
final class PersistenceStore {
    struct QueueLimits {
        let pendingWarning: Int
        let pendingLimit: Int
        let permanentWarning: Int
        let permanentLimit: Int

        static let production = QueueLimits(
            pendingWarning: IntegrationPolicy.pendingQueueWarning,
            pendingLimit: IntegrationPolicy.pendingQueueLimit,
            permanentWarning: IntegrationPolicy.permanentQueueWarning,
            permanentLimit: IntegrationPolicy.permanentQueueLimit
        )
    }

    let container: ModelContainer
    let isInMemory: Bool
    let storeURL: URL?
    /// True for the stand-in store used while the real database cannot be opened.
    let isTemporary: Bool
    private let queueLimits: QueueLimits
    private let write: @MainActor (ModelContext) throws -> Void
    /// Counts wholesale replacements of the stored data. Work that began against an
    /// earlier generation must not apply its result to this one.
    private(set) var generation = 0
    /// Plays admitted to the queue that have not reached the disk yet.
    private var unsavedAdmissions: Set<UUID> = []
    var context: ModelContext { container.mainContext }
    private(set) var lastError: PersistenceError?
    var onError: ((PersistenceError) -> Void)?

    init(
        inMemory: Bool = false,
        storeURL: URL? = nil,
        legacyStoreURL: URL? = nil,
        queueLimits: QueueLimits = .production,
        isTemporary: Bool = false,
        write: @escaping @MainActor (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        isInMemory = inMemory
        self.isTemporary = isTemporary || inMemory
        self.write = write
        self.queueLimits = queueLimits
        let schema = Schema(versionedSchema: AuraSchemaV2.self)
        let resolvedStoreURL: URL?
        let configuration: ModelConfiguration
        if inMemory {
            resolvedStoreURL = nil
            configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        } else {
            let resolved = try storeURL ?? PersistenceRecovery.defaultStoreURL()
            let legacy = try legacyStoreURL ?? PersistenceRecovery.legacyStoreURL()
            _ = try PersistenceRecovery.prepare(storeURL: resolved, legacyStoreURL: legacy)
            resolvedStoreURL = resolved
            configuration = ModelConfiguration("Aura", schema: schema, url: resolved)
        }
        container = try ModelContainer(
            for: schema,
            migrationPlan: AuraMigrationPlan.self,
            configurations: configuration
        )
        self.storeURL = resolvedStoreURL
        if let resolvedStoreURL { try PersistenceRecovery.markMigrationSuccessful(storeURL: resolvedStoreURL) }
    }

    /// Returns whether the play, and any queue entry admitted with it, reached the disk.
    @discardableResult
    func record(_ session: PlaybackSession, artworkData: Data? = nil) -> Bool {
        // A play already on file (for example after recovering an interrupted
        // session) is replaced rather than recorded twice; `id` is unique.
        let row = ActivityRecord(session: session, artworkData: artworkData.flatMap(HistoryArtwork.thumbnail))
        // What already happened with Last.fm outlives a play that was resumed.
        if session.outcome == .played, let earlier = activity(id: session.id)?.storedOutcome,
            [.queued, .submitted, .failed].contains(earlier.outcome)
        {
            row.outcomeRaw = earlier.raw
        }
        context.insert(row)
        // The retention setting is the only thing that may remove plays. Covers
        // are decoration, so just the newest rows keep one.
        dropArtworkBeyondLimit()
        removeActivity(olderThanDays: Preferences.shared.historyRetentionDays)
        if save() { return true }
        if session.outcome == .queued {
            // Not waiting safely until a later save succeeds.
            unsavedAdmissions.insert(session.id)
            row.outcomeRaw = StoredOutcome(.played, note: .notSaved).raw
        }
        return false
    }

    private func activity(id: UUID) -> ActivityRecord? {
        try? context.fetch(FetchDescriptor<ActivityRecord>(predicate: #Predicate { $0.id == id })).first
    }

    /// The play in History a queue entry came from. Entries from earlier versions
    /// only share its exact start time, so a match counts when nothing else fits.
    func activity(for record: ScrobbleRecord) -> ActivityRecord? {
        if let id = record.activityID { return activity(id: id) }
        let startedAt = record.startedAt
        let candidates =
            (try? context.fetch(FetchDescriptor<ActivityRecord>(predicate: #Predicate { $0.startedAt == startedAt }))) ?? []
        if candidates.count == 1 { return candidates[0] }
        let named = candidates.filter { $0.title == record.title && $0.artist == record.artist }
        return named.count == 1 ? named[0] : nil
    }

    /// Carries what happened to a queued play over to its row in History.
    func updateHistory(for record: ScrobbleRecord, to outcome: SessionOutcome, note: ScrobbleNote? = nil) {
        guard let row = activity(for: record) else { return }
        updateHistory(row, to: outcome, note: note)
    }

    /// For an entry that left the queue while Last.fm was answering.
    func updateHistory(activityID: UUID, to outcome: SessionOutcome) {
        guard let row = activity(id: activityID) else { return }
        updateHistory(row, to: outcome, note: nil)
    }

    private func updateHistory(_ row: ActivityRecord, to outcome: SessionOutcome, note: ScrobbleNote?) {
        let stored = row.storedOutcome
        // Last.fm can accept a play just as it is removed from the queue.
        let wasSentAnyway = outcome == .submitted && stored.note == .removed
        // One that could not be saved can still be removed before it is.
        let wasRemovedUnsaved = stored.note == .notSaved && note == .removed
        guard wasSentAnyway || wasRemovedUnsaved || [.queued, .submitted, .failed].contains(stored.outcome) else { return }
        row.outcomeRaw = StoredOutcome(outcome, note: note).raw
    }

    /// Earlier versions left every play marked as waiting. One with no queue entry
    /// is not waiting, but nothing says Last.fm accepted it either, so it becomes a
    /// play whose fate was not recorded.
    @discardableResult
    func settleWaitingPlays() -> Int {
        let queuedRaw = SessionOutcome.queued.rawValue
        guard
            let rows = try? context.fetch(FetchDescriptor<ActivityRecord>(predicate: #Predicate { $0.outcomeRaw == queuedRaw })),
            !rows.isEmpty,
            let entries = try? context.fetch(FetchDescriptor<ScrobbleRecord>())
        else { return 0 }
        let rowsByStart = Dictionary(grouping: rows, by: \.startedAt)
        var states: [UUID: QueueState] = [:]
        // An entry that cannot be told apart from another still means "waiting".
        var ambiguous: Set<Date> = []
        for entry in entries {
            if let id = entry.activityID { states[id] = entry.state; continue }
            let candidates = rowsByStart[entry.startedAt] ?? []
            let named = candidates.filter { $0.title == entry.title && $0.artist == entry.artist }
            if let match = candidates.count == 1 ? candidates.first : (named.count == 1 ? named.first : nil) {
                states[match.id] = entry.state
            } else {
                ambiguous.insert(entry.startedAt)
            }
        }
        var changed = 0
        for row in rows {
            switch states[row.id] {
            case nil where ambiguous.contains(row.startedAt): continue
            case nil: row.outcomeRaw = SessionOutcome.played.rawValue
            case .permanentlyFailed: row.outcomeRaw = SessionOutcome.failed.rawValue
            case .submitted: row.outcomeRaw = SessionOutcome.submitted.rawValue
            default: continue
            }
            changed += 1
        }
        if changed > 0 { save() }
        return changed
    }

    private func dropArtworkBeyondLimit() {
        guard let count = try? context.fetchCount(FetchDescriptor<ActivityRecord>()),
            count > IntegrationPolicy.historyArtworkRecordLimit
        else { return }
        var descriptor = FetchDescriptor<ActivityRecord>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        descriptor.fetchOffset = IntegrationPolicy.historyArtworkRecordLimit
        // One play is added at a time, so a short window past the limit is enough.
        descriptor.fetchLimit = 5
        guard let rows = try? context.fetch(descriptor) else { return }
        for row in rows where row.artworkData != nil { row.artworkData = nil }
    }

    func backfillArtwork(for persistentID: String, artworkData: Data) {
        let descriptor = FetchDescriptor<ActivityRecord>(
            predicate: #Predicate { $0.persistentID == persistentID && $0.artworkData == nil },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        guard let missingArtwork = try? context.fetch(descriptor), !missingArtwork.isEmpty,
            let thumbnail = HistoryArtwork.thumbnail(from: artworkData)
        else { return }
        missingArtwork.forEach { $0.artworkData = thumbnail }
        save()
    }

    func clearActivity() {
        guard let records = try? context.fetch(FetchDescriptor<ActivityRecord>()) else { return }
        records.forEach(context.delete)
        save()
    }

    @discardableResult
    func clearDemoActivity() -> Int {
        guard let records = try? context.fetch(FetchDescriptor<ActivityRecord>()) else { return 0 }
        let demoRecords = records.filter { DemoPlaybackSequence.contains(persistentID: $0.persistentID) }
        guard !demoRecords.isEmpty else { return 0 }
        demoRecords.forEach(context.delete)
        save()
        return demoRecords.count
    }

    func applyHistoryRetention(days: Int) {
        removeActivity(olderThanDays: days)
        save()
    }

    /// Adds a play to the queue and saves it.
    @discardableResult
    func enqueue(_ session: PlaybackSession, now: Date = .now, account: String? = nil) -> QueueAdmission {
        let admission = admit(session, now: now, account: account)
        switch admission {
        case .accepted, .warning:
            if save() { return admission }
            return .notSaved(lastError?.localizedDescription ?? "Local data could not be saved.")
        case .duplicate, .rejected, .notSaved: return admission
        }
    }

    /// Adds a play to the queue without saving, so its row in History can be
    /// written in the same transaction by `record(_:artworkData:)`.
    func admit(_ session: PlaybackSession, now: Date = .now, account: String? = nil) -> QueueAdmission {
        let key = session.duplicateKey
        let legacyKey = session.legacyDuplicateKey
        let startedAt = session.startedAt
        let descriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { $0.duplicateKey == key || ($0.duplicateKey == legacyKey && $0.startedAt == startedAt) }
        )
        do {
            guard try context.fetchCount(descriptor) == 0 else { return .duplicate }
        } catch {
            // A failed lookup is not evidence of a duplicate. Say so instead of
            // silently dropping the play.
            return rejectQueue("Aura could not read its scrobble queue. \(Redactor.redact(error.localizedDescription))")
        }

        let pendingRaw = QueueState.pending.rawValue
        let retryingRaw = QueueState.retrying.rawValue
        let permanentRaw = QueueState.permanentlyFailed.rawValue
        let pendingDescriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { $0.stateRaw == pendingRaw || $0.stateRaw == retryingRaw }
        )
        let permanentDescriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { $0.stateRaw == permanentRaw }
        )
        let pending = (try? context.fetchCount(pendingDescriptor)) ?? 0
        let permanent = (try? context.fetchCount(permanentDescriptor)) ?? 0
        if pending >= queueLimits.pendingLimit {
            return rejectQueue("Scrobble queue is full. Reconnect Last.fm or remove queued items before new listens can be queued.")
        }
        if permanent >= queueLimits.permanentLimit {
            return rejectQueue("Too many scrobbles need attention. Retry or remove failed items before new listens can be queued.")
        }
        context.insert(ScrobbleRecord(session: session, now: now, account: account))
        if pending + 1 == queueLimits.pendingWarning {
            return .warning("The offline scrobble queue is approaching its 5,000-item limit.")
        }
        if permanent == queueLimits.permanentWarning {
            return .warning("The failed scrobble queue is approaching its 500-item limit.")
        }
        return .accepted
    }

    @discardableResult
    func retryScrobble(id: UUID, now: Date = .now) -> Bool {
        let descriptor = FetchDescriptor<ScrobbleRecord>(predicate: #Predicate { $0.id == id })
        guard let record = try? context.fetch(descriptor).first else { return false }
        record.state = .pending
        record.attempts = 0
        record.nextAttemptAt = now
        record.lastError = nil
        updateHistory(for: record, to: .queued)
        save()
        return true
    }

    func removeScrobble(id: UUID) {
        let descriptor = FetchDescriptor<ScrobbleRecord>(predicate: #Predicate { $0.id == id })
        guard let record = try? context.fetch(descriptor).first else { return }
        // An accepted play stays listed for a moment; removing it takes nothing back.
        if record.state != .submitted { updateHistory(for: record, to: .played, note: .removed) }
        context.delete(record)
        save()
    }

    /// Rearms every unsubmitted play at once. A single Last.fm outage can strand
    /// hundreds of plays for the same reason, and clearing that one record at a
    /// time is the kind of work a person should never have to do by hand.
    /// Returns how many records were rearmed.
    @discardableResult
    func retryAllScrobbles(now: Date = .now) -> Int {
        let submittedRaw = QueueState.submitted.rawValue
        let descriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { $0.stateRaw != submittedRaw }
        )
        guard let records = try? context.fetch(descriptor), !records.isEmpty else { return 0 }
        for record in records {
            record.state = .pending
            record.attempts = 0
            record.nextAttemptAt = now
            record.lastError = nil
            updateHistory(for: record, to: .queued)
        }
        save()
        return records.count
    }

    /// Versions before 2.1 gave up after ten failed attempts even when Last.fm was
    /// simply unreachable. Puts those plays back in line; plays Last.fm refused
    /// outright stopped on an earlier attempt and stay where they are.
    @discardableResult
    func rearmScrobblesAbandonedByAttemptLimit(now: Date = .now) -> Int {
        let failedRaw = QueueState.permanentlyFailed.rawValue
        let descriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { $0.stateRaw == failedRaw && $0.attempts >= 10 }
        )
        guard let records = try? context.fetch(descriptor), !records.isEmpty else { return 0 }
        for record in records {
            record.state = .pending
            record.attempts = 0
            record.nextAttemptAt = now
            updateHistory(for: record, to: .queued)
        }
        save()
        return records.count
    }

    /// Discards every play in one queue state, used to clear a block of listens
    /// that Last.fm will never accept. Returns how many records were removed.
    @discardableResult
    func removeScrobbles(in state: QueueState) -> Int {
        let stateRaw = state.rawValue
        let descriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { $0.stateRaw == stateRaw }
        )
        guard let records = try? context.fetch(descriptor), !records.isEmpty else { return 0 }
        for record in records {
            if state != .submitted { updateHistory(for: record, to: .played, note: .removed) }
            context.delete(record)
        }
        save()
        return records.count
    }

    @discardableResult
    func correctScrobble(
        id: UUID,
        title: String,
        artist: String,
        album: String?,
        now: Date = .now
    ) -> Bool {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, !cleanArtist.isEmpty else { return false }
        let descriptor = FetchDescriptor<ScrobbleRecord>(predicate: #Predicate { $0.id == id })
        guard let record = try? context.fetch(descriptor).first,
            record.state == .permanentlyFailed
        else { return false }
        // Find the original before its title changes here.
        if record.activityID == nil { record.activityID = activity(for: record)?.id }
        record.title = cleanTitle
        record.artist = cleanArtist
        let cleanAlbum = album?.trimmingCharacters(in: .whitespacesAndNewlines)
        record.album = cleanAlbum?.isEmpty == false ? cleanAlbum : nil
        record.state = .pending
        record.attempts = 0
        record.nextAttemptAt = now
        record.lastError = nil
        updateHistory(for: record, to: .queued)
        save()
        return true
    }

    func log(_ category: String, _ message: String) {
        context.insert(DiagnosticRecord(category: category, message: Redactor.redact(message)))
        trim(DiagnosticRecord.self, limit: IntegrationPolicy.diagnosticRecordLimit, oldestFirst: [SortDescriptor(\.timestamp)])
        save()
    }

    func recordHealth(_ integration: IntegrationID, state: IntegrationState, at timestamp: Date = .now) {
        let integrationRaw = integration.rawValue
        var descriptor = FetchDescriptor<IntegrationHealthEvent>(
            predicate: #Predicate { $0.integrationRaw == integrationRaw },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        if let latest = try? context.fetch(descriptor).first,
            latest.stateRaw == state.rawValue
        {
            return
        }
        context.insert(IntegrationHealthEvent(integration: integration, state: state, timestamp: timestamp))
        trim(IntegrationHealthEvent.self, limit: IntegrationPolicy.healthEventLimit, oldestFirst: [SortDescriptor(\.timestamp)])
        save()
    }

    func lastSuccessfulIntegrationDate(_ integration: IntegrationID) -> Date? {
        let integrationRaw = integration.rawValue
        let connected = IntegrationState.connected.rawValue
        var descriptor = FetchDescriptor<IntegrationHealthEvent>(
            predicate: #Predicate { $0.integrationRaw == integrationRaw && $0.stateRaw == connected },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first?.timestamp
    }

    func deleteSubmittedScrobbles() {
        let descriptor = FetchDescriptor<ScrobbleRecord>(predicate: #Predicate { $0.stateRaw == "submitted" })
        guard let records = try? context.fetch(descriptor), !records.isEmpty else { return }
        records.forEach(context.delete)
        save()
    }

    /// Unsaved changes stay in the context after a failure, so the next save that
    /// succeeds includes them.
    @discardableResult
    func save() -> Bool {
        // These wait once this save works, so History says so in the same transaction
        // as their queue entries.
        let admitted = unsavedAdmissions.compactMap(activity(id:)).filter { $0.storedOutcome.note == .notSaved }
        for row in admitted { row.outcomeRaw = SessionOutcome.queued.rawValue }
        do {
            try write(context)
            unsavedAdmissions.removeAll()
            lastError = nil
            return true
        } catch {
            for row in admitted { row.outcomeRaw = StoredOutcome(.played, note: .notSaved).raw }
            let wrapped = PersistenceError.save(Redactor.redact(error.localizedDescription))
            lastError = wrapped
            onError?(wrapped)
            return false
        }
    }

    /// Nothing may leave the Mac before the record of it is on disk.
    func isSaved() -> Bool { (!context.hasChanges && unsavedAdmissions.isEmpty) || save() }

    /// Call when all stored plays are about to be replaced.
    func beginGeneration() {
        generation += 1
        unsavedAdmissions.removeAll()
    }

    /// Assigns waiting plays from one owner to another account, after the person
    /// has said that is where they belong.
    @discardableResult
    func reassignScrobbles(from owner: String?, to account: String, only ids: Set<UUID>? = nil, now: Date = .now) -> Int {
        let submittedRaw = QueueState.submitted.rawValue
        let descriptor = FetchDescriptor<ScrobbleRecord>(predicate: #Predicate { $0.stateRaw != submittedRaw })
        guard let waiting = try? context.fetch(descriptor) else { return 0 }
        let records = waiting.filter { $0.belongs(to: owner) && ids?.contains($0.id) != false }
        guard !records.isEmpty else { return 0 }
        for record in records {
            record.account = account
            if record.state != .permanentlyFailed { record.nextAttemptAt = now }
        }
        save()
        return records.count
    }

    private func rejectQueue(_ message: String) -> QueueAdmission {
        let error = PersistenceError.queueCapacity(message)
        lastError = error
        onError?(error)
        return .rejected(message)
    }

    private func trim<T: PersistentModel>(
        _ type: T.Type,
        limit: Int,
        oldestFirst: [SortDescriptor<T>]
    ) {
        let countDescriptor = FetchDescriptor<T>()
        guard let count = try? context.fetchCount(countDescriptor), count > limit else { return }
        var overflowDescriptor = FetchDescriptor<T>(sortBy: oldestFirst)
        overflowDescriptor.fetchLimit = count - limit
        guard let overflow = try? context.fetch(overflowDescriptor) else { return }
        overflow.forEach(context.delete)
    }

    func activityCount(olderThanDays days: Int) -> Int {
        guard days > 0, let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: .now) else { return 0 }
        return (try? context.fetchCount(FetchDescriptor<ActivityRecord>(predicate: #Predicate { $0.startedAt < cutoff }))) ?? 0
    }

    private func removeActivity(olderThanDays days: Int) {
        guard days > 0, let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: .now) else { return }
        let descriptor = FetchDescriptor<ActivityRecord>(predicate: #Predicate { $0.startedAt < cutoff })
        guard let records = try? context.fetch(descriptor) else { return }
        records.forEach(context.delete)
    }
}

enum Redactor {
    static func redact(_ input: String) -> String {
        var value = input
        for key in ["api_key", "api_sig", "sk", "token", "secret", "session"] {
            value = value.replacingOccurrences(of: "(?i)(\(key)[=: ]+)[^&\\s]+", with: "$1<redacted>", options: .regularExpression)
        }
        value = value.replacingOccurrences(of: "(?i)(authorization[=: ]+bearer[ ]+)[^&\\s]+", with: "$1<redacted>", options: .regularExpression)
        value = value.replacingOccurrences(of: "/Users/[^/\\s]+", with: "/Users/<redacted>", options: .regularExpression)
        return value
    }
}
