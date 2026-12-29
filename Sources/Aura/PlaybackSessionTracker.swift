import Foundation

actor PlaybackSessionTracker {
    private static let stoppedGracePeriod: TimeInterval = 2
    private static let finishedLimit = 12
    private static let resumeWindow: TimeInterval = 12 * 3_600
    private(set) var active: PlaybackSession?
    private var lastObservedAt: Date?
    private var lastState: PlaybackState = .stopped
    private var missingTrackSince: Date?
    /// Recently ended sessions, newest last. When the same song picks up where it
    /// stopped, the earlier session continues instead of counting as a new play.
    private var finished: [FinishedSession] = []
    /// True until a session restored from disk is matched against live playback.
    private var needsRestoreCheck = false

    struct FinishedSession: Codable, Sendable, Equatable {
        let session: PlaybackSession
        let endedAt: Date
    }

    /// Everything needed to carry on after a quit, update, or crash.
    struct Checkpoint: Codable, Sendable, Equatable {
        var active: PlaybackSession?
        var observedAt: Date
        var finished: [FinishedSession]
    }

    enum Event: Sendable {
        case started(PlaybackSession)
        case updated(PlaybackSession)
        case eligible(PlaybackSession)
        case finalized(PlaybackSession)
        case none
    }

    func ingest(_ snapshot: PlaybackSnapshot) -> [Event] {
        var events: [Event] = []
        guard snapshot.confidence != .low else {
            // Permission and transient metadata failures must not turn an active listen into a skip.
            lastObservedAt = snapshot.observedAt
            lastState = .paused
            return [.none]
        }
        guard let track = snapshot.track else {
            guard active != nil else {
                lastObservedAt = snapshot.observedAt
                lastState = snapshot.state
                return [.none]
            }
            if active?.eligibility != .eligible {
                if missingTrackSince == nil {
                    missingTrackSince = snapshot.observedAt
                    lastObservedAt = snapshot.observedAt
                    lastState = snapshot.state
                    return [.none]
                }
                guard snapshot.observedAt.timeIntervalSince(missingTrackSince ?? snapshot.observedAt) >= Self.stoppedGracePeriod else {
                    lastObservedAt = snapshot.observedAt
                    lastState = snapshot.state
                    return [.none]
                }
            }
            // The session ended when playback was last seen, not when the grace
            // period ran out.
            let endedAt = missingTrackSince ?? snapshot.observedAt
            if let finalized = finalize(as: finalOutcome(for: active, replacementState: nil), at: endedAt) {
                events.append(.finalized(finalized))
            }
            missingTrackSince = nil
            lastObservedAt = snapshot.observedAt
            lastState = snapshot.state
            return events.isEmpty ? [.none] : events
        }

        missingTrackSince = nil
        // Repeat-one keeps the same metadata identity. Treat the wrap from the
        // end to the beginning as a new play so the finished listen is submitted
        // and Last.fm receives a fresh now-playing update.
        let repeatedTrack: Bool
        if let session = active, let lastObservedAt,
            session.track.identity == track.identity,
            lastState == .playing, snapshot.state == .playing,
            track.duration > 30
        {
            let gap = snapshot.observedAt.timeIntervalSince(lastObservedAt)
            repeatedTrack =
                gap >= 0 && gap <= 15
                && session.lastPosition >= track.duration - 10
                && snapshot.position <= 10
                && session.lastPosition - snapshot.position > track.duration / 2
        } else {
            repeatedTrack = false
        }
        var restoredSessionEnded = false
        if needsRestoreCheck {
            needsRestoreCheck = false
            if let active, let lastObservedAt, active.track.identity == track.identity {
                restoredSessionEnded = !Self.continues(.init(session: active, endedAt: lastObservedAt), with: snapshot)
            }
        }
        if active?.track.identity != track.identity || repeatedTrack || restoredSessionEnded {
            if let finalized = finalize(as: finalOutcome(for: active, replacementState: snapshot.state), at: lastObservedAt ?? snapshot.observedAt) {
                events.append(.finalized(finalized))
            }
            if !repeatedTrack, !restoredSessionEnded,
                let index = finished.lastIndex(where: { Self.continues($0, with: snapshot) })
            {
                var resumed = finished.remove(at: index).session
                resumed.outcome = .active
                resumed.track = track
                resumed.lastPosition = snapshot.position
                let before = resumed.eligibility
                if snapshot.state == .playing {
                    creditPositionWhilePaused(to: &resumed, at: snapshot.position)
                    resumed.eligibility = eligibility(for: resumed)
                }
                active = resumed
                events.append(.started(resumed))
                // Only if it qualifies now. A play that already had was handled the
                // first time and must not be submitted again.
                if before != .eligible, resumed.eligibility == .eligible { events.append(.eligible(resumed)) }
                lastObservedAt = snapshot.observedAt
                lastState = snapshot.state
                return events
            }
            let progress = min(max(0, snapshot.position), max(0, track.duration))
            var session = PlaybackSession(
                id: UUID(), track: track,
                startedAt: snapshot.observedAt.addingTimeInterval(-snapshot.position),
                accumulatedPlayTime: snapshot.state == .playing ? progress : 0, lastPosition: snapshot.position,
                eligibility: track.isScrobbleable ? .listening : .ineligible,
                outcome: .active
            )
            if snapshot.state == .playing { session.eligibility = eligibility(for: session) } else { session.positionWhilePaused = progress }
            active = session
            events.append(.started(session))
            // Opening Aura partway through a song can make the first snapshot
            // eligible already. The model still needs the eligibility event to
            // approve that play for submission when it finishes.
            if session.eligibility == .eligible { events.append(.eligible(session)) }
        } else if var session = active {
            if snapshot.state == .playing { creditPositionWhilePaused(to: &session, at: snapshot.position) }
            if lastState == .playing, snapshot.state == .playing, let lastObservedAt {
                let wallDelta = max(0, snapshot.observedAt.timeIntervalSince(lastObservedAt))
                let positionDelta = snapshot.position - session.lastPosition
                // Count wall time only while playback advances naturally. Forward seeks do not
                // grant listening credit and backward seeks do not erase earned credit.
                if session.track.isAppleMusicRadio, abs(positionDelta) < 1 {
                    // Radio metadata often has no useful player position. Credit only a
                    // bounded observation gap so sleep/wake cannot manufacture a listen.
                    session.accumulatedPlayTime += min(wallDelta, 5)
                } else if positionDelta >= -2, positionDelta <= wallDelta + 4 {
                    session.accumulatedPlayTime += min(wallDelta, max(0, positionDelta + 1))
                }
            }
            // Duration and other metadata can arrive after the first observation.
            // Keep earned play time and identity while reevaluating eligibility.
            session.track = track
            session.lastPosition = snapshot.position
            let before = session.eligibility
            session.eligibility = eligibility(for: session)
            active = session
            events.append(before != .eligible && session.eligibility == .eligible ? .eligible(session) : .updated(session))
        }

        lastObservedAt = snapshot.observedAt
        lastState = snapshot.state
        return events
    }

    func shutdown(at date: Date = .now) -> PlaybackSession? {
        finalize(as: finalOutcome(for: active, replacementState: nil), at: lastObservedAt ?? date)
    }

    func checkpoint() -> Checkpoint? {
        guard active != nil || !finished.isEmpty else { return nil }
        return Checkpoint(active: active, observedAt: lastObservedAt ?? .now, finished: finished)
    }

    func restore(_ checkpoint: Checkpoint) {
        guard active == nil else { return }
        finished = Array(checkpoint.finished.suffix(Self.finishedLimit))
        active = checkpoint.active
        lastObservedAt = checkpoint.observedAt
        // Time while Aura was not running is never credited.
        lastState = .paused
        needsRestoreCheck = active != nil
    }

    func forgetFinishedSessions() { finished.removeAll() }

    /// Whether a snapshot is the same play picking up again: either still at the
    /// position where it stopped, or as far along as real time allows if the
    /// player kept going while Aura could not see it.
    static func continues(_ finished: FinishedSession, with snapshot: PlaybackSnapshot) -> Bool {
        guard let track = snapshot.track, track.identity == finished.session.track.identity else { return false }
        let gap = snapshot.observedAt.timeIntervalSince(finished.endedAt)
        guard gap >= -1, gap <= resumeWindow else { return false }
        // Streams rarely report a real position, so only a short gap is convincing.
        if track.isStream || track.duration <= 0 { return gap <= 120 }
        let last = finished.session.lastPosition
        let advance = snapshot.position - last
        // A play that had reached its end, or one starting over, is a new play.
        guard last < track.duration - 5, advance >= -3 else { return false }
        if snapshot.position < 10 { return gap <= 30 }
        if gap <= 900 { return advance <= gap + 5 }
        return advance <= 5 || abs(advance - gap) <= 8
    }

    private func creditPositionWhilePaused(to session: inout PlaybackSession, at position: TimeInterval) {
        guard let progress = session.positionWhilePaused else { return }
        session.positionWhilePaused = nil
        session.accumulatedPlayTime += min(progress, max(0, position))
    }

    private func eligibility(for session: PlaybackSession) -> ScrobbleEligibility {
        guard session.track.isScrobbleable else { return .ineligible }
        let threshold = session.scrobbleThreshold
        return session.accumulatedPlayTime >= threshold ? .eligible : .listening
    }

    private func finalize(as outcome: SessionOutcome, at endedAt: Date) -> PlaybackSession? {
        guard var session = active else { return nil }
        session.outcome = outcome
        active = nil
        needsRestoreCheck = false
        finished.append(FinishedSession(session: session.withoutArtworkReference, endedAt: endedAt))
        if finished.count > Self.finishedLimit { finished.removeFirst(finished.count - Self.finishedLimit) }
        return session
    }

    private func finalOutcome(
        for session: PlaybackSession?,
        replacementState: PlaybackState?
    ) -> SessionOutcome {
        guard let session else { return .interrupted }
        let outcome = Self.outcomeWhenCutOff(session)
        if outcome == .interrupted, lastState == .playing, replacementState == .playing { return .skipped }
        return outcome
    }

    /// How a play counts if nothing more is known about how it ended.
    static func outcomeWhenCutOff(_ session: PlaybackSession) -> SessionOutcome {
        if session.eligibility == .eligible { return .played }
        // Apple Music stations and mixes report real songs with a length, so
        // flipping past one is a skip like any other.
        let isStationSong = session.track.isAppleMusicRadio && session.track.duration > 30
        if (session.track.isStream && !isStationSong) || !session.track.isScrobbleable { return .listened }
        return .interrupted
    }
}

extension PlaybackSession {
    /// TIDAL covers arrive as embedded image data, which has no place in a small
    /// checkpoint file.
    var withoutArtworkReference: PlaybackSession {
        var copy = self
        copy.track = TrackMetadata(
            identity: track.identity, title: track.title, artist: track.artist, album: track.album,
            duration: track.duration, source: track.source, appleMusicURL: track.appleMusicURL,
            artworkReference: nil, platform: track.platform)
        return copy
    }
}
