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
    private static var lastSignature = ""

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

    /// Leaves the widget in a truthful state once nothing is watching playback.
    static func publishStopped(isPrivate: Bool, at date: Date) {
        publish(.init(track: nil, state: .stopped, position: 0, observedAt: date, confidence: .high), isPrivate: isPrivate)
    }

    static func publish(_ playback: PlaybackSnapshot, isPrivate: Bool) {
        let snapshot = snapshot(playback, isPrivate: isPrivate)
        let signature = [
            playback.track?.identity.persistentID ?? "none",
            playback.state.rawValue,
            String(Int(playback.position / 30)),
            isPrivate ? "private" : "public",
        ].joined(separator: "|")
        guard signature != lastSignature else { return }
        guard let defaults = UserDefaults(suiteName: suiteName),
            let data = try? JSONEncoder().encode(snapshot)
        else { return }
        defaults.set(data, forKey: storageKey)
        lastSignature = signature
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
    }
}
