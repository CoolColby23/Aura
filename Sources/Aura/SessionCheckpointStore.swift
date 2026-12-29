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

    /// Forgets ended plays. Called before their rows in History are deleted, so a
    /// quit in between cannot bring a deleted play back.
    func forgetFinishedSessions() {
        guard var contents = load() else { return remove() }
        contents.tracker.finished = []
        // Only what follows the song in progress is still wanted.
        remove()
        if contents.tracker.active != nil { save(contents) }
    }

    func save(_ contents: Contents) { try? write(contents) }

    func write(_ contents: Contents) throws {
        var contents = contents
        contents.tracker.active = contents.tracker.active?.withoutArtworkReference
        try JSONEncoder().encode(contents).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}
