import Foundation
import WidgetKit

struct AuraWidgetSnapshot: Codable, Equatable {
    let title: String
    let artist: String
    let platform: String
    let state: String
    let position: TimeInterval
    let duration: TimeInterval
    let observedAt: Date
    let isPrivate: Bool
}

@MainActor
enum WidgetSnapshotService {
    static let kind = "AuraNowPlaying"
    static let suiteName = "group.fm.aura.Aura"
    static let storageKey = "widgetSnapshot"
    private static var lastPublished: (snapshot: AuraWidgetSnapshot, trackID: String)?

    static func snapshot(_ playback: PlaybackSnapshot, isPrivate: Bool) -> AuraWidgetSnapshot {
        AuraWidgetSnapshot(
            title: isPrivate ? "Private Mode" : playback.track?.title ?? "Nothing Playing",
            artist: isPrivate ? "" : playback.track?.artist ?? "Open Aura to start listening",
            platform: isPrivate ? "Aura" : playback.track?.platform.rawValue ?? "Aura",
            state: isPrivate ? "stopped" : playback.state.rawValue,
            position: isPrivate ? 0 : playback.position,
            duration: isPrivate ? 0 : playback.track?.duration ?? 0,
            observedAt: playback.observedAt,
            isPrivate: isPrivate
        )
    }

    /// The widget advances progress by itself, so it only needs a reload when the
    /// song, state, or privacy changes, or someone seeks.
    static func needsReload(_ next: AuraWidgetSnapshot, after last: AuraWidgetSnapshot) -> Bool {
        guard next.title == last.title, next.artist == last.artist, next.platform == last.platform,
            next.state == last.state, next.isPrivate == last.isPrivate, next.duration == last.duration
        else { return true }
        guard !next.isPrivate, next.duration > 0 else { return false }
        let elapsed = last.state == "playing" ? next.observedAt.timeIntervalSince(last.observedAt) : 0
        return abs(next.position - (last.position + elapsed)) > 5
    }

    /// Leaves the widget in a truthful state once nothing is watching playback.
    static func publishStopped(isPrivate: Bool, at date: Date) {
        publish(.init(track: nil, state: .stopped, position: 0, observedAt: date, confidence: .high), isPrivate: isPrivate)
    }

    static func publish(_ playback: PlaybackSnapshot, isPrivate: Bool) {
        let snapshot = snapshot(playback, isPrivate: isPrivate)
        let trackID = isPrivate ? "" : playback.track?.identity.persistentID ?? ""
        if let lastPublished, lastPublished.trackID == trackID, !needsReload(snapshot, after: lastPublished.snapshot) { return }
        guard let defaults = UserDefaults(suiteName: suiteName),
            let data = try? JSONEncoder().encode(snapshot)
        else { return }
        defaults.set(data, forKey: storageKey)
        lastPublished = (snapshot, trackID)
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
    }
}
