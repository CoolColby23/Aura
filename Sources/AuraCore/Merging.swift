import CryptoKit
import Foundation

public enum MergeDecision: Sendable, Equatable {
    case newListen(String)
    case merge(String)
    case review(String?, ReviewReason)
}

public protocol EvidenceMerger: Sendable {
    func merge(_ evidence: PlaybackEvidence, into candidates: [CanonicalListen]) -> MergeDecision
}

public struct DefaultEvidenceMerger: EvidenceMerger {
    public init() {}

    public func merge(_ evidence: PlaybackEvidence, into candidates: [CanonicalListen]) -> MergeDecision {
        let identity = CanonicalListenIdentity.make(for: evidence)
        let title = evidence.originalMetadata.title.presenceNormalized
        let artist = evidence.originalMetadata.artist.presenceNormalized
        func names(_ metadata: ScrobbleMetadata) -> Bool {
            metadata.title.presenceNormalized == title && metadata.artist.presenceNormalized == artist
        }
        // The time window is a cheap comparison and rules out nearly all of a
        // long ledger, so check it before normalizing any text. A corrected
        // listen still matches the names the player originally reported.
        let metadataMatches = candidates.filter { candidate in
            SamePlayWindow.contains(candidate.canonicalMetadata, evidence.originalMetadata)
                && (names(candidate.canonicalMetadata) || candidate.evidence.contains { names($0.originalMetadata) })
        }
        if metadataMatches.count == 1 { return .merge(metadataMatches[0].id) }
        if metadataMatches.count > 1 { return .review(nil, .ambiguousDuplicate) }
        return .newListen(identity)
    }

}

/// Bound the matching tolerance by half a short track so a normal repeat
/// cannot be swallowed by the historical 90-second cross-device window.
public enum SamePlayWindow {
    public static func contains(_ lhs: ScrobbleMetadata, _ rhs: ScrobbleMetadata) -> Bool {
        guard let a = lhs.startedAt, let b = rhs.startedAt else { return false }
        let durations = [lhs.duration, rhs.duration].compactMap { $0 }.filter { $0.isFinite && $0 > 30 }
        let tolerance = min(90, durations.min().map { $0 / 2 } ?? 90)
        return abs(a.timeIntervalSince(b)) <= tolerance
    }
}

public enum CanonicalListenIdentity {
    public static func make(for evidence: PlaybackEvidence) -> String {
        let metadata = evidence.originalMetadata
        let timestamp = (metadata.startedAt ?? evidence.capturedAt).timeIntervalSince1970
        // IDs are local ledger keys, not proof that two devices observed one play.
        // Keep full timestamp precision: distinct repeated plays must never alias.
        let source = evidence.sourceTrackID ?? "\(metadata.artist.presenceNormalized)|\(metadata.title.presenceNormalized)"
        return "v2-" + digest("\(source)|\(metadata.artist.presenceNormalized)|\(metadata.title.presenceNormalized)|\(timestamp)")
    }

    public static func legacy(for evidence: PlaybackEvidence, bucketOffset: Int = 0) -> String {
        let metadata = evidence.originalMetadata
        let bucket = Int((metadata.startedAt ?? evidence.capturedAt).timeIntervalSince1970 / 120) + bucketOffset
        let source = evidence.sourceTrackID ?? "\(metadata.artist.presenceNormalized)|\(metadata.title.presenceNormalized)"
        return digest("\(source)|\(bucket)")
    }

    static func cloudIndex(metadata: ScrobbleMetadata, offset: Int = 0) -> String {
        let bucket = Int(metadata.startedAt!.timeIntervalSince1970 / 120) + offset
        return "index-v2-" + digest("\(metadata.artist.presenceNormalized)|\(metadata.title.presenceNormalized)|\(bucket)")
    }

    private static func digest(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

public enum EvidenceReducer {
    public static func add(_ evidence: PlaybackEvidence, to listen: CanonicalListen) -> CanonicalListen {
        var result = listen
        guard !result.evidence.contains(where: { $0.id == evidence.id }) else { return result }
        // Reconciliation creates a fresh evidence UUID on every scan. Treat
        // the same source and play timestamp as the same event so rescanning
        // cannot inflate a song's scrobble count.
        if evidence.origin == .reconciled,
            result.evidence.contains(where: { prior in
                prior.origin == .reconciled
                    && prior.sourceTrackID == evidence.sourceTrackID
                    && sameTimestamp(prior.originalMetadata.startedAt, evidence.originalMetadata.startedAt)
            })
        {
            return result
        }
        // A correction made by the person is not any player's own wording. New
        // observations of the same play must not put the old wording back.
        let isCorrected = !result.evidence.isEmpty && !result.evidence.contains { $0.originalMetadata == result.canonicalMetadata }
        // A live play is observed about once a second. Keep one growing record
        // of it, not one record per second.
        if evidence.origin == .observed,
            let index = result.evidence.lastIndex(where: { sameObservation($0, evidence) })
        {
            result.evidence[index] = combined(result.evidence[index], with: evidence)
        } else {
            result.evidence.append(evidence)
        }
        guard !isCorrected else { return result }
        let strongest = result.evidence.max {
            if $0.confidence.rank != $1.confidence.rank { return $0.confidence.rank < $1.confidence.rank }
            return ($0.observedPlayTime ?? 0) < ($1.observedPlayTime ?? 0)
        }
        if let strongest { result.canonicalMetadata = strongest.originalMetadata }
        return result
    }

    /// Folds repeated observations written by earlier builds into one record per
    /// play, keeping the longest listening time and every other kind of evidence.
    public static func compact(_ listen: CanonicalListen) -> CanonicalListen {
        guard listen.evidence.count > 1 else { return listen }
        struct Key: Hashable { let device: UUID; let source: String?; let startedAt: Date?; let metadata: ScrobbleMetadata }
        var result = listen
        var kept: [PlaybackEvidence] = []
        var positions: [Key: Int] = [:]
        for evidence in listen.evidence {
            guard evidence.origin == .observed else { kept.append(evidence); continue }
            let metadata = evidence.originalMetadata
            let key = Key(device: evidence.deviceID, source: evidence.sourceTrackID, startedAt: metadata.startedAt, metadata: metadata)
            if let index = positions[key] {
                kept[index] = combined(kept[index], with: evidence)
            } else {
                positions[key] = kept.count
                kept.append(evidence)
            }
        }
        result.evidence = kept
        return result
    }

    private static func sameObservation(_ lhs: PlaybackEvidence, _ rhs: PlaybackEvidence) -> Bool {
        lhs.origin == .observed && rhs.origin == .observed && lhs.deviceID == rhs.deviceID
            && lhs.sourceTrackID == rhs.sourceTrackID
            && sameTimestamp(lhs.originalMetadata.startedAt, rhs.originalMetadata.startedAt)
    }

    /// Keeps the first record's identity with the newest details and the longest listening time.
    private static func combined(_ prior: PlaybackEvidence, with latest: PlaybackEvidence) -> PlaybackEvidence {
        PlaybackEvidence(
            id: prior.id, deviceID: prior.deviceID, platform: latest.platform, sourceTrackID: prior.sourceTrackID,
            metadata: latest.originalMetadata,
            observedPlayTime: [prior.observedPlayTime, latest.observedPlayTime].compactMap { $0 }.max(),
            origin: .observed,
            confidence: prior.confidence.rank >= latest.confidence.rank ? prior.confidence : latest.confidence,
            capturedAt: max(prior.capturedAt, latest.capturedAt))
    }

    private static func sameTimestamp(_ lhs: Date?, _ rhs: Date?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return abs(lhs.timeIntervalSince(rhs)) < 1
    }
}
