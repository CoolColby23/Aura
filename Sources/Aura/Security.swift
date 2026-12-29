import Foundation

enum Credential: String, CaseIterable, Sendable {
    case discordApplicationID, lastFMAPIKey, lastFMSecret, lastFMAuthToken, lastFMSessionKey, lastFMUsername, ytmDesktopToken
}

/// Stores credentials without invoking macOS Keychain. Ad-hoc signed builds change
/// identity between releases, which makes Keychain repeatedly request the user's
/// password. This owner-only file works consistently for free, unsigned distribution.
actor CredentialStore {
    private let fileURL: URL
    private var values: [String: String]

    init(baseDirectory: URL? = nil) {
        let directory = baseDirectory ?? Self.defaultDirectory
        fileURL = directory.appendingPathComponent("credentials.json")
        if let data = try? Data(contentsOf: fileURL),
            let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        {
            values = decoded
        } else if let adopted = Self.legacyValues(newDirectory: directory) {
            // The app shipped as PresenceFM through v1.3. Adopt that credential
            // file once so a rebranded build keeps the user signed in to Last.fm
            // and Discord instead of silently starting disconnected.
            values = adopted
            try? Self.write(adopted, to: fileURL)
        } else {
            values = [:]
        }
    }

    /// Tests must never act as the signed-in person, so a test process gets an
    /// empty folder of its own instead of the real credentials.
    static let defaultDirectory: URL = {
        if isTestProcess {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("AuraTests-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("Aura", isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("Aura", isDirectory: true)
    }()

    static let isTestProcess: Bool = {
        let process = ProcessInfo.processInfo
        return ["xctest", "swiftpm-testing-helper"].contains(process.processName)
            || process.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }()

    /// Credentials written by PresenceFM builds, read only when this build has
    /// none of its own. Returns `nil` when the legacy file is absent or unreadable.
    private static func legacyValues(newDirectory: URL) -> [String: String]? {
        let legacyURL =
            newDirectory
            .deletingLastPathComponent()
            .appendingPathComponent("PresenceFM", isDirectory: true)
            .appendingPathComponent("credentials.json")
        guard let data = try? Data(contentsOf: legacyURL),
            let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return nil }
        return decoded
    }

    func set(_ value: String, for credential: Credential) throws {
        var updated = values
        if value.isEmpty { updated.removeValue(forKey: credential.rawValue) } else { updated[credential.rawValue] = value }
        try Self.write(updated, to: fileURL)
        values = updated
    }

    func value(for credential: Credential) -> String? {
        values[credential.rawValue]
    }

    func remove(_ credential: Credential) throws {
        var updated = values
        updated.removeValue(forKey: credential.rawValue)
        try Self.write(updated, to: fileURL)
        values = updated
    }

    /// Applies several changes in one write, so a login is never half stored.
    /// A `nil` value removes the credential.
    func update(_ changes: [Credential: String?]) throws {
        var updated = values
        for (credential, value) in changes { updated[credential.rawValue] = value?.isEmpty == false ? value : nil }
        try Self.write(updated, to: fileURL)
        values = updated
    }

    private static func write(_ values: [String: String], to fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try JSONEncoder().encode(values)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
