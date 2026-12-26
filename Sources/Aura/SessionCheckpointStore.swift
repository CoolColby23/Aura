import Foundation

/// A small owner-only file holding the play in progress, so quitting, updating,
/// or crashing mid-song neither loses that play nor counts it twice.
struct SessionCheckpointStore: Sendable {
    struct Contents: Codable, Sendable, Equatable {
        var tracker: PlaybackSessionTracker.Checkpoint
        /// Sessions approved for Last.fm when they reached the listening threshold.
        var approvedSessionIDs: Set<UUID>
    }

    let url: URL

    init(storeURL: URL) {
        url = storeURL.deletingLastPathComponent().appendingPathComponent("playback-session.json")
    }

    func load() -> Contents? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Contents.self, from: data)
    }

    func save(_ contents: Contents) {
        var contents = contents
        contents.tracker.active = contents.tracker.active?.withoutArtworkReference
        guard let data = try? JSONEncoder().encode(contents) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}
