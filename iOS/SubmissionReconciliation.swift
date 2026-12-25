import AuraCore
import Foundation

/// Decides what became of a submission whose answer never arrived, using the
/// listening history Last.fm itself reports.
enum SubmissionReconciliation {
    enum Outcome: Equatable { case submitted(Date), missing, unknown }

    /// How long Last.fm gets to list a play before its absence means anything.
    static let settlingTime: TimeInterval = 3_600

    static func outcome(for listen: CanonicalListen, tracks: [CompanionLastFMTrack], now: Date = .now) -> Outcome {
        guard listen.state == .submitting, let startedAt = listen.canonicalMetadata.startedAt else { return .unknown }
        let played = tracks.compactMap { $0.isNowPlaying ? nil : $0.playedAt }
        // Aura sends whole seconds, and Last.fm returns the timestamp it was sent.
        if let match = played.first(where: { abs($0.timeIntervalSince(startedAt)) <= 1 }) { return .submitted(match) }
        // Absence counts only when the loaded history reaches back past the play.
        let end = startedAt.addingTimeInterval(listen.canonicalMetadata.duration ?? 0)
        guard now.timeIntervalSince(end) > settlingTime, let oldest = played.min(), oldest < startedAt else { return .unknown }
        return .missing
    }
}
