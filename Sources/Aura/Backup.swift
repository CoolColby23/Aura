import Foundation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let auraBackup = UTType(exportedAs: "fm.aura.backup", conformingTo: .json)
    /// Backups written by PresenceFM builds. Imported so existing backup files stay
    /// restorable after the rebrand; Aura never writes this type.
    static let legacyPresenceFMBackup = UTType(importedAs: "fm.presence.backup", conformingTo: .json)
}

struct AuraBackup: Codable {
    static let currentFormatVersion = 1

    let formatVersion: Int
    let createdAt: Date
    let appVersion: String
    let activity: [ActivityBackupRecord]
    let queue: [QueueBackupRecord]
    let preferences: PreferenceBackup
}

struct ActivityBackupRecord: Codable {
    let id: UUID
    let title: String
    let artist: String
    let album: String?
    let startedAt: Date
    let finalizedAt: Date?
    let outcome: String
    let persistentID: String?
    let platform: String?
    let duration: Double?
    let listeningTime: Double?
}

struct QueueBackupRecord: Codable {
    let id: UUID
    let duplicateKey: String
    let title: String
    let artist: String
    let album: String?
    let startedAt: Date
    let duration: Double
    let attempts: Int
    let nextAttemptAt: Date
    let lastError: String?
    let state: String
    /// Absent in backups from earlier versions, which kept neither.
    var account: String?
    var activityID: UUID?
}

struct PreferenceBackup: Codable, Equatable {
    let onboardingComplete: Bool
    let discordEnabled: Bool
    let sendNowPlaying: Bool
    let privateMode: Bool
    let privateUntil: Date?
    let showAlbum: Bool
    let showTimer: Bool
    let showLink: Bool
    let discordLineOne: String
    let discordLineTwo: String
    let discordCustomLineOne: String
    let discordCustomLineTwo: String
    let discordButtonLabel: String
    let discordSmallImage: String
    let discordLargeImage: String?
    let discordActivityType: String?
    let discordActivityName: String?
    let discordTimerStyle: String?
    let discordLargeImageText: String?
    let discordSmallImageText: String?
    let discordSharePaused: Bool?
    let discordPausedText: String?
    let launchAtLogin: Bool
    let historyRetentionDays: Int
    let discordPresenceProfiles: [DiscordPresenceProfile]?
    let selectedDiscordProfileID: UUID?
    let excludedScrobbleArtists: String?
    let excludedScrobbleAlbums: String?
    let excludedScrobbleTitleTerms: String?
    let excludedScrobblePlatforms: [String]?
    var scrobbleExclusions: [ScrobbleExclusion]?
}

struct AuraBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.auraBackup, .legacyPresenceFMBackup, .json] }
    let backup: AuraBackup

    init(backup: AuraBackup) { self.backup = backup }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw BackupError.invalidDocument }
        backup = try BackupService.decode(data)
        try BackupService.validate(backup)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try BackupService.encode(backup))
    }
}

enum BackupError: LocalizedError {
    case invalidDocument
    case unsupportedVersion(Int)
    case invalidRecord(String)

    var errorDescription: String? {
        switch self {
        case .invalidDocument: "This is not a valid Aura backup."
        case .unsupportedVersion(let version): "Backup format \(version) is newer than this version of Aura supports."
        case .invalidRecord(let message): "The backup contains an invalid record: \(message)"
        }
    }
}

@MainActor
enum BackupService {
    nonisolated private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    nonisolated static func encode(_ backup: AuraBackup) throws -> Data {
        try makeEncoder().encode(backup)
    }

    nonisolated static func decode(_ data: Data) throws -> AuraBackup {
        try makeDecoder().decode(AuraBackup.self, from: data)
    }

    static func make(store: PersistenceStore, preferences: Preferences, now: Date = .now) throws -> AuraBackup {
        let activity = try store.context.fetch(FetchDescriptor<ActivityRecord>()).map {
            ActivityBackupRecord(
                id: $0.id, title: $0.title, artist: $0.artist, album: $0.album,
                startedAt: $0.startedAt, finalizedAt: $0.finalizedAt, outcome: $0.outcomeRaw,
                persistentID: $0.persistentID, platform: $0.platformRaw,
                duration: $0.trackDuration ?? $0.duration, listeningTime: $0.listenedTime
            )
        }
        let queue = try store.context.fetch(FetchDescriptor<ScrobbleRecord>()).compactMap { record -> QueueBackupRecord? in
            guard record.state != .submitted else { return nil }
            return QueueBackupRecord(
                id: record.id, duplicateKey: record.duplicateKey, title: record.title,
                artist: record.artist, album: record.album, startedAt: record.startedAt,
                duration: record.duration, attempts: record.attempts,
                nextAttemptAt: record.nextAttemptAt, lastError: record.lastError.map(Redactor.redact),
                state: record.stateRaw, account: record.account, activityID: record.activityID
            )
        }
        return AuraBackup(
            formatVersion: AuraBackup.currentFormatVersion, createdAt: now,
            appVersion: ReleaseConfiguration.version, activity: activity, queue: queue,
            preferences: snapshot(preferences)
        )
    }

    nonisolated static func validate(_ backup: AuraBackup) throws {
        guard backup.formatVersion <= AuraBackup.currentFormatVersion else {
            throw BackupError.unsupportedVersion(backup.formatVersion)
        }
        guard backup.formatVersion > 0 else { throw BackupError.invalidDocument }
        for record in backup.activity {
            // Sums and labels of these are shown as whole minutes.
            for length in [record.duration, record.listeningTime].compactMap({ $0 }) {
                guard abs(length) < 1e9 else { throw BackupError.invalidRecord("a play has an impossible length") }
            }
        }
        for record in backup.queue {
            guard QueueState(rawValue: record.state) != nil, (0...TrackMetadata.longestDuration).contains(record.duration) else {
                throw BackupError.invalidRecord("a queue state or duration is invalid")
            }
        }
    }

    static func restore(_ backup: AuraBackup, store: PersistenceStore, preferences: Preferences) throws {
        try validate(backup)
        if !store.isTemporary {
            try writeAutomaticBackup(make(store: store, preferences: preferences))
        } else if let storeURL = store.storeURL {
            // Plays from recovery mode get a folder of their own, so they cannot push
            // out a backup of the real database.
            let current = try make(store: store, preferences: preferences)
            if !current.activity.isEmpty || !current.queue.isEmpty {
                try writeAutomaticBackup(current, in: recoveryBackupDirectory(storeURL: storeURL))
            }
        }
        let context = store.context
        let oldActivity = try context.fetch(FetchDescriptor<ActivityRecord>())
        let oldQueue = try context.fetch(FetchDescriptor<ScrobbleRecord>())
        oldActivity.forEach(context.delete)
        oldQueue.forEach(context.delete)

        do {
            for value in backup.activity { context.insert(makeActivity(value)) }
            for value in backup.queue { context.insert(makeQueue(value)) }
            try context.save()
            store.beginGeneration()
            apply(backup.preferences, to: preferences)
        } catch {
            context.rollback()
            throw error
        }
    }

    /// Outside the stand-in's own folder, which is deleted once its plays are merged.
    static func recoveryBackupDirectory(storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Backups/Recovery Mode", isDirectory: true)
    }

    static func automaticBackupDirectory() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        ).appendingPathComponent("Aura/Backups", isDirectory: true)
    }

    /// Keeps the two newest automatic backups. Any other file in the folder belongs
    /// to the person and is left alone.
    static func writeAutomaticBackup(_ backup: AuraBackup, in directory: URL? = nil) throws {
        let base = try directory ?? automaticBackupDirectory()
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let name = "automatic-\(Int(backup.createdAt.timeIntervalSince1970))-\(UUID().uuidString).aurabackup"
        try encode(backup).write(to: base.appendingPathComponent(name), options: .atomic)
        let existing = try FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles
        ).filter { isAutomaticBackup($0.lastPathComponent) }.sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return lhs > rhs
        }
        for url in existing.dropFirst(2) { try? FileManager.default.removeItem(at: url) }
    }

    /// Exactly the names Aura writes: a time and, in newer versions, a unique suffix.
    static func isAutomaticBackup(_ name: String) -> Bool {
        name.wholeMatch(of: /automatic-\d+(-[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12})?\.aurabackup/) != nil
    }

    private static func makeActivity(_ value: ActivityBackupRecord) -> ActivityRecord {
        let platform = PlaybackPlatform(rawValue: value.platform ?? "") ?? .appleMusic
        let track = TrackMetadata(
            identity: .init(persistentID: value.persistentID ?? "backup:\(value.id.uuidString)"),
            title: value.title, artist: value.artist, album: value.album,
            duration: value.duration ?? 0, source: .appleMusicCatalog,
            appleMusicURL: nil, artworkReference: nil, platform: platform
        )
        let stored = StoredOutcome(raw: value.outcome)
        let outcome = stored.outcome ?? .played
        let session = PlaybackSession(
            id: value.id, track: track, startedAt: value.startedAt,
            accumulatedPlayTime: value.listeningTime ?? 0, lastPosition: value.listeningTime ?? 0,
            eligibility: outcome == .skipped ? .listening : .eligible, outcome: outcome, scrobbleNote: stored.note
        )
        let record = ActivityRecord(session: session)
        record.finalizedAt = value.finalizedAt
        record.platformRaw = value.platform
        return record
    }

    private static func makeQueue(_ value: QueueBackupRecord) -> ScrobbleRecord {
        let track = TrackMetadata(
            identity: .init(persistentID: value.duplicateKey), title: value.title,
            artist: value.artist, album: value.album, duration: value.duration,
            source: .appleMusicCatalog, appleMusicURL: nil, artworkReference: nil
        )
        let session = PlaybackSession(
            id: UUID(), track: track, startedAt: value.startedAt,
            accumulatedPlayTime: value.duration, lastPosition: value.duration,
            eligibility: .eligible, outcome: .queued
        )
        let record = ScrobbleRecord(session: session)
        record.id = value.id
        record.duplicateKey = value.duplicateKey
        record.attempts = value.attempts
        record.nextAttemptAt = value.nextAttemptAt
        record.lastError = value.lastError.map(Redactor.redact)
        record.stateRaw = value.state
        record.account = value.account
        record.activityID = value.activityID
        return record
    }

    private static func snapshot(_ preferences: Preferences) -> PreferenceBackup {
        PreferenceBackup(
            onboardingComplete: preferences.onboardingComplete,
            discordEnabled: preferences.discordEnabled, sendNowPlaying: preferences.sendNowPlaying,
            privateMode: preferences.privateMode, privateUntil: preferences.privateUntil,
            showAlbum: preferences.showAlbum, showTimer: preferences.showTimer, showLink: preferences.showLink,
            discordLineOne: preferences.discordLineOne.rawValue,
            discordLineTwo: preferences.discordLineTwo.rawValue,
            discordCustomLineOne: preferences.discordCustomLineOne,
            discordCustomLineTwo: preferences.discordCustomLineTwo,
            discordButtonLabel: preferences.discordButtonLabel,
            discordSmallImage: preferences.discordSmallImage.rawValue,
            discordLargeImage: preferences.discordLargeImage.rawValue,
            discordActivityType: preferences.discordActivityType.rawValue,
            discordActivityName: preferences.discordActivityName,
            discordTimerStyle: preferences.discordTimerStyle.rawValue,
            discordLargeImageText: preferences.discordLargeImageText,
            discordSmallImageText: preferences.discordSmallImageText,
            discordSharePaused: preferences.discordSharePaused,
            discordPausedText: preferences.discordPausedText,
            launchAtLogin: preferences.launchAtLogin,
            historyRetentionDays: preferences.historyRetentionDays,
            discordPresenceProfiles: preferences.discordPresenceProfiles,
            selectedDiscordProfileID: preferences.selectedDiscordProfileID,
            excludedScrobbleArtists: preferences.excludedScrobbleArtists,
            excludedScrobbleAlbums: preferences.excludedScrobbleAlbums,
            excludedScrobbleTitleTerms: preferences.excludedScrobbleTitleTerms,
            excludedScrobblePlatforms: preferences.excludedScrobblePlatforms.map(\.rawValue).sorted(),
            scrobbleExclusions: preferences.scrobbleExclusions
        )
    }

    private static func apply(_ value: PreferenceBackup, to preferences: Preferences) {
        preferences.onboardingComplete = value.onboardingComplete
        preferences.discordEnabled = value.discordEnabled
        preferences.lastFMEnabled = false
        preferences.sendNowPlaying = value.sendNowPlaying
        preferences.privateMode = value.privateMode
        preferences.privateUntil = value.privateUntil
        preferences.showAlbum = value.showAlbum
        preferences.showTimer = value.showTimer
        preferences.showLink = value.showLink
        preferences.discordLineOne = DiscordLineFormat(rawValue: value.discordLineOne) ?? .title
        preferences.discordLineTwo = DiscordLineFormat(rawValue: value.discordLineTwo) ?? .artistAndAlbum
        preferences.discordCustomLineOne = value.discordCustomLineOne
        preferences.discordCustomLineTwo = value.discordCustomLineTwo
        preferences.discordButtonLabel = value.discordButtonLabel
        preferences.discordSmallImage = DiscordSmallImage(rawValue: value.discordSmallImage) ?? .playbackPlatform
        preferences.discordLargeImage = DiscordLargeImage(rawValue: value.discordLargeImage ?? "") ?? .artwork
        preferences.discordActivityType = DiscordActivityType(rawValue: value.discordActivityType ?? "") ?? .listening
        preferences.discordActivityName = value.discordActivityName ?? "Aura"
        preferences.discordTimerStyle =
            DiscordTimerStyle(rawValue: value.discordTimerStyle ?? "")
            ?? (value.showTimer ? .remaining : .hidden)
        preferences.discordLargeImageText = value.discordLargeImageText ?? "{album}"
        preferences.discordSmallImageText = value.discordSmallImageText ?? "Playing on {platform}"
        preferences.discordSharePaused = value.discordSharePaused ?? false
        preferences.discordPausedText = value.discordPausedText ?? "Paused • {artist}"
        // Opening at login is registered with macOS, not stored by Aura, so a
        // restored file leaves it as it is.
        preferences.historyRetentionDays = value.historyRetentionDays
        preferences.discordPresenceProfiles = value.discordPresenceProfiles ?? []
        preferences.selectedDiscordProfileID = value.selectedDiscordProfileID
        preferences.excludedScrobbleArtists = value.excludedScrobbleArtists ?? ""
        preferences.excludedScrobbleAlbums = value.excludedScrobbleAlbums ?? ""
        preferences.excludedScrobbleTitleTerms = value.excludedScrobbleTitleTerms ?? ""
        preferences.scrobbleExclusions = value.scrobbleExclusions ?? []
        preferences.excludedScrobblePlatforms = Set(
            value.excludedScrobblePlatforms?.compactMap(PlaybackPlatform.init(rawValue:)) ?? []
        )
    }
}
