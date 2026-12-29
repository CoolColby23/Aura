import Foundation
import SQLite3

struct PersistencePreparation: Sendable {
    let storeURL: URL
    let importedLegacyStore: Bool
    let backupURL: URL?
}

enum PersistenceRecoveryError: LocalizedError {
    case noBackup
    case missingStore
    case damagedBackup(String)

    var errorDescription: String? {
        switch self {
        case .noBackup: "No automatic database backup is available."
        case .missingStore: "The local database could not be found."
        case .damagedBackup(let reason): "The database backup is not usable. \(reason)"
        }
    }
}

enum PersistenceRecovery {
    static let schemaVersion = 2

    static func applicationDirectory(fileManager: FileManager = .default) throws -> URL {
        try fileManager.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        ).appendingPathComponent("Aura", isDirectory: true)
    }

    static func defaultStoreURL(fileManager: FileManager = .default) throws -> URL {
        try applicationDirectory(fileManager: fileManager).appendingPathComponent("Aura.store")
    }

    /// The store a fresh Aura install imports from, if one is present.
    ///
    /// The app shipped as PresenceFM through v1.3, so that store is preferred over
    /// the older flat `default.store`. `prepare(storeURL:legacyStoreURL:)` copies it
    /// forward once and then writes a sentinel, so this only runs on first launch
    /// after the rebrand.
    static func legacyStoreURL(fileManager: FileManager = .default) throws -> URL {
        let support = try fileManager.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        let presenceFM =
            support
            .appendingPathComponent("PresenceFM", isDirectory: true)
            .appendingPathComponent("PresenceFM.store")
        if fileManager.fileExists(atPath: presenceFM.path) { return presenceFM }
        return support.appendingPathComponent("default.store")
    }

    static func prepare(
        storeURL: URL,
        legacyStoreURL: URL?,
        schemaVersion: Int = schemaVersion,
        fileManager: FileManager = .default
    ) throws -> PersistencePreparation {
        let directory = storeURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        // A quit or crash halfway through a restore must not look like a missing
        // database, which would start an empty one.
        try finishInterruptedReplacement(storeURL: storeURL, fileManager: fileManager)
        let legacySentinel = directory.appendingPathComponent(".legacy-store-imported")
        var importedLegacy = false

        if !fileManager.fileExists(atPath: storeURL.path),
            !fileManager.fileExists(atPath: legacySentinel.path),
            let legacyStoreURL, fileManager.fileExists(atPath: legacyStoreURL.path)
        {
            try copyStoreBundle(from: legacyStoreURL, to: storeURL, fileManager: fileManager)
            try Data().write(to: legacySentinel, options: .atomic)
            importedLegacy = true
        }

        let marker = directory.appendingPathComponent("store-schema-version")
        let storedVersion = (try? String(contentsOf: marker, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let backupURL: URL?
        // One backup per upgrade. When a store keeps failing to open, a copy on each
        // launch would push out the good backup made before the trouble began.
        let attempt = attemptURL(storeURL)
        let attemptedVersion = (try? String(contentsOf: attempt, encoding: .utf8)).flatMap { Int($0) }
        if fileManager.fileExists(atPath: storeURL.path), storedVersion != schemaVersion, attemptedVersion != schemaVersion {
            backupURL = try createStoreBackup(storeURL: storeURL, fileManager: fileManager)
            try? Data("\(schemaVersion)".utf8).write(to: attempt, options: .atomic)
        } else {
            backupURL = nil
        }

        return PersistencePreparation(storeURL: storeURL, importedLegacyStore: importedLegacy, backupURL: backupURL)
    }

    static func markMigrationSuccessful(
        storeURL: URL, schemaVersion: Int = schemaVersion
    ) throws {
        let marker = storeURL.deletingLastPathComponent().appendingPathComponent("store-schema-version")
        try Data("\(schemaVersion)\n".utf8).write(to: marker, options: .atomic)
        try? FileManager.default.removeItem(at: attemptURL(storeURL))
    }

    private static func attemptURL(_ storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent(".store-backup-version")
    }

    /// Replaces the database with the newest backup that passes `validate`.
    ///
    /// The whole replacement is copied and checked first, so nothing that goes
    /// wrong before the swap can touch the current files.
    static func restoreLatestBackup(
        storeURL: URL? = nil, fileManager: FileManager = .default,
        validate: (URL) throws -> Void = validateDatabase
    ) throws {
        let storeURL = try storeURL ?? defaultStoreURL(fileManager: fileManager)
        let backups = try backupDirectories(for: storeURL, fileManager: fileManager)
            .map { $0.appendingPathComponent(storeURL.lastPathComponent) }
            .filter { fileManager.fileExists(atPath: $0.path) }
        guard !backups.isEmpty else { throw PersistenceRecoveryError.noBackup }
        // An earlier attempt that could not be undone still describes files on disk.
        try finishInterruptedReplacement(storeURL: storeURL, fileManager: fileManager)
        let directory = storeURL.deletingLastPathComponent()
        for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(".restore-") {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
        }

        var lastFailure: any Error = PersistenceRecoveryError.noBackup
        for backup in backups {
            let staging = directory.appendingPathComponent(".restore-\(UUID().uuidString)", isDirectory: true)
            do {
                try fileManager.createDirectory(
                    at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let staged = staging.appendingPathComponent(storeURL.lastPathComponent)
                try copyStoreBundle(from: backup, to: staged, fileManager: fileManager)
                try validate(staged)
            } catch {
                try? fileManager.removeItem(at: staging)
                lastFailure = error
                continue
            }
            try replaceStore(storeURL: storeURL, staging: staging, fileManager: fileManager)
            return
        }
        throw lastFailure
    }

    static func prepareFreshStore(
        storeURL: URL? = nil, fileManager: FileManager = .default
    ) throws {
        let storeURL = try storeURL ?? defaultStoreURL(fileManager: fileManager)
        try finishInterruptedReplacement(storeURL: storeURL, fileManager: fileManager)
        // Written first: a fresh start must never import the old store again.
        let sentinel = storeURL.deletingLastPathComponent().appendingPathComponent(".legacy-store-imported")
        if !fileManager.fileExists(atPath: sentinel.path) { try Data().write(to: sentinel, options: .atomic) }
        try replaceStore(storeURL: storeURL, staging: nil, fileManager: fileManager)
        try? fileManager.removeItem(at: storeURL.deletingLastPathComponent().appendingPathComponent("store-schema-version"))
    }

    /// Opens a copied database and asks SQLite whether it is sound. Only ever used
    /// on a copy, because opening one can fold its write-ahead log into it.
    static func validateDatabase(_ url: URL) throws {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw PersistenceRecoveryError.damagedBackup("It could not be opened.")
        }
        func firstValue(_ sql: String) -> String? {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
                sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0)
            else { return nil }
            return String(cString: text)
        }
        guard firstValue("PRAGMA quick_check(1)") == "ok" else {
            throw PersistenceRecoveryError.damagedBackup("It is damaged.")
        }
        guard firstValue("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'ZACTIVITYRECORD'") != nil else {
            throw PersistenceRecoveryError.damagedBackup("It holds no listening history.")
        }
    }

    // MARK: Replacing the store

    /// Written before the first file moves, so a swap cut short by a crash is
    /// finished on the next launch.
    private struct Replacement: Codable {
        enum Phase: String, Codable { case movingOriginal, placing, undoing }
        var phase: Phase
        let staging: String?
        let preserved: String
    }

    private static func journalURL(_ storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent(".store-replacement.json")
    }

    private static func bundleURLs(_ storeURL: URL) -> [URL] { storeBundleURLs(storeURL) + [supportDirectory(storeURL)] }

    /// Moves the current files to `FailedStores` and the staged ones, if any, into
    /// their place. Undone completely when a move fails.
    private static func replaceStore(storeURL: URL, staging: URL?, fileManager: FileManager) throws {
        let preserved = "FailedStores/failed-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString)"
        let replacement = Replacement(phase: .movingOriginal, staging: staging?.lastPathComponent, preserved: preserved)
        do {
            try JSONEncoder().encode(replacement).write(to: journalURL(storeURL), options: .atomic)
            try finishInterruptedReplacement(storeURL: storeURL, fileManager: fileManager)
        } catch {
            undo(storeURL: storeURL, fileManager: fileManager)
            throw error
        }
    }

    /// Carries a recorded replacement through to the end. Each step can be repeated.
    private static func finishInterruptedReplacement(storeURL: URL, fileManager: FileManager) throws {
        let journal = journalURL(storeURL)
        guard fileManager.fileExists(atPath: journal.path) else { return }
        var replacement = try JSONDecoder().decode(Replacement.self, from: Data(contentsOf: journal))
        let directory = storeURL.deletingLastPathComponent()
        let preserved = directory.appendingPathComponent(replacement.preserved, isDirectory: true)

        if replacement.phase == .movingOriginal {
            let originals = bundleURLs(storeURL).filter { fileManager.fileExists(atPath: $0.path) }
            if !originals.isEmpty { try fileManager.createDirectory(at: preserved, withIntermediateDirectories: true) }
            for original in originals {
                try fileManager.moveItem(at: original, to: preserved.appendingPathComponent(original.lastPathComponent))
            }
            replacement.phase = .placing
            try JSONEncoder().encode(replacement).write(to: journal, options: .atomic)
        }
        if replacement.phase == .undoing {
            try returnPreserved(from: preserved, storeURL: storeURL, fileManager: fileManager)
        }
        if let name = replacement.staging {
            let staging = directory.appendingPathComponent(name, isDirectory: true)
            for destination in bundleURLs(storeURL) where replacement.phase == .placing {
                let staged = staging.appendingPathComponent(destination.lastPathComponent)
                guard fileManager.fileExists(atPath: staged.path) else { continue }
                try fileManager.moveItem(at: staged, to: destination)
            }
            try? fileManager.removeItem(at: staging)
        }
        try fileManager.removeItem(at: journal)
    }

    /// Puts everything back. If that fails too, the journal stays and the next
    /// launch finishes whichever direction was last recorded.
    private static func undo(storeURL: URL, fileManager: FileManager) {
        let journal = journalURL(storeURL)
        do {
            guard fileManager.fileExists(atPath: journal.path) else { return }
            var replacement = try JSONDecoder().decode(Replacement.self, from: Data(contentsOf: journal))
            if replacement.phase == .placing, let name = replacement.staging {
                // Every original has moved by now, so what is in place was staged.
                let staging = storeURL.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
                try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
                for placed in bundleURLs(storeURL) where fileManager.fileExists(atPath: placed.path) {
                    try fileManager.moveItem(at: placed, to: staging.appendingPathComponent(placed.lastPathComponent))
                }
            }
            replacement.phase = .undoing
            try JSONEncoder().encode(replacement).write(to: journal, options: .atomic)
            try finishInterruptedReplacement(storeURL: storeURL, fileManager: fileManager)
        } catch {}
    }

    private static func returnPreserved(from preserved: URL, storeURL: URL, fileManager: FileManager) throws {
        for original in bundleURLs(storeURL) {
            let kept = preserved.appendingPathComponent(original.lastPathComponent)
            guard fileManager.fileExists(atPath: kept.path) else { continue }
            try fileManager.moveItem(at: kept, to: original)
        }
        if (try? fileManager.contentsOfDirectory(atPath: preserved.path))?.isEmpty == true { try? fileManager.removeItem(at: preserved) }
    }

    private static func createStoreBackup(storeURL: URL, fileManager: FileManager) throws -> URL {
        let root = storeURL.deletingLastPathComponent().appendingPathComponent("StoreBackups", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        // Hidden until complete, so a copy cut short is never offered as a backup.
        for name in (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix(".partial-") {
            try? fileManager.removeItem(at: root.appendingPathComponent(name))
        }
        let name = "migration-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString)"
        let partial = root.appendingPathComponent(".partial-\(name)", isDirectory: true)
        let backup = root.appendingPathComponent(name, isDirectory: true)
        try fileManager.createDirectory(at: partial, withIntermediateDirectories: true)
        try copyStoreBundle(from: storeURL, to: partial.appendingPathComponent(storeURL.lastPathComponent), fileManager: fileManager)
        try fileManager.moveItem(at: partial, to: backup)
        for old in try backupDirectories(for: storeURL, fileManager: fileManager).dropFirst(2) {
            try? fileManager.removeItem(at: old)
        }
        return backup
    }

    private static func backupDirectories(for storeURL: URL, fileManager: FileManager) throws -> [URL] {
        let root = storeURL.deletingLastPathComponent().appendingPathComponent("StoreBackups", isDirectory: true)
        guard fileManager.fileExists(atPath: root.path) else { return [] }
        return try fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles
        ).filter { $0.hasDirectoryPath }.sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return lhs > rhs
        }
    }

    static func copyStoreBundle(
        from source: URL, to destination: URL, fileManager: FileManager, includingArtwork: Bool = true
    ) throws {
        // Large artwork lives beside the store in a hidden support folder named
        // after it. Without that folder a copied database points at missing files.
        var pairs = Array(zip(storeBundleURLs(source), storeBundleURLs(destination)))
        if includingArtwork { pairs.append((supportDirectory(source), supportDirectory(destination))) }
        // The main file goes last: its presence is what marks a store as there.
        for (sourceFile, destinationFile) in pairs.reversed() {
            guard fileManager.fileExists(atPath: sourceFile.path) else { continue }
            let temporary = destinationFile.deletingLastPathComponent().appendingPathComponent(".\(destinationFile.lastPathComponent).\(UUID().uuidString).tmp")
            try fileManager.copyItem(at: sourceFile, to: temporary)
            if fileManager.fileExists(atPath: destinationFile.path) { try fileManager.removeItem(at: destinationFile) }
            try fileManager.moveItem(at: temporary, to: destinationFile)
        }
    }

    /// Core Data keeps externally stored attributes in `.<store name>_SUPPORT`.
    static func supportDirectory(_ storeURL: URL) -> URL {
        let name = storeURL.deletingPathExtension().lastPathComponent
        return storeURL.deletingLastPathComponent().appendingPathComponent(".\(name)_SUPPORT", isDirectory: true)
    }

    private static func storeBundleURLs(_ storeURL: URL) -> [URL] {
        [
            storeURL,
            URL(fileURLWithPath: storeURL.path + "-wal"),
            URL(fileURLWithPath: storeURL.path + "-shm"),
        ]
    }
}
