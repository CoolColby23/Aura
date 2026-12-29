import SwiftUI

/// Why a play did not go to Last.fm.
enum ScrobbleNote: String, Codable, Sendable, CaseIterable {
    case privateMode = "private"
    case demo
    case scrobblingOff = "off"
    case excludedSong = "song"
    case excludedArtist = "artist"
    case excludedAlbum = "album"
    case excludedTitle = "title"
    case excludedApp = "app"
    case heldWhenItQualified = "held"
    case notEnoughPlayed = "early"
    case stream
    case tooShort = "short"
    case missingDetails = "details"
    case queueFull = "full"
    case removed
    case notSaved = "unsaved"

    var explanation: String {
        switch self {
        case .privateMode: "Private Mode was on"
        case .demo: "Demo playback"
        case .scrobblingOff: "Scrobbling was off"
        case .excludedSong: "You chose not to scrobble this song"
        case .excludedArtist: "You chose not to scrobble this artist"
        case .excludedAlbum: "You chose not to scrobble this album"
        case .excludedTitle: "The title matches one of your rules"
        case .excludedApp: "You chose not to scrobble this app"
        case .heldWhenItQualified: "Sharing was off when it qualified"
        case .notEnoughPlayed: "Not enough of it played"
        case .stream: "Live streams can’t be scrobbled"
        case .tooShort: "Shorter than 30 seconds"
        case .missingDetails: "Title or artist was missing"
        case .queueFull: "The waiting list was full"
        case .removed: "You removed it from Pending Plays"
        case .notSaved: "Aura couldn’t save it to wait for Last.fm"
        }
    }

    /// The person's own rules, which they can change while a song still plays.
    var isExclusion: Bool {
        [.excludedSong, .excludedArtist, .excludedAlbum, .excludedTitle, .excludedApp].contains(self)
    }
}

/// How a play is stored: its outcome, optionally followed by the reason it did
/// not scrobble, such as `played:private`. Keeping both in the existing column
/// means older databases open without a migration.
struct StoredOutcome: Equatable {
    let outcome: SessionOutcome?
    let note: ScrobbleNote?

    init(_ outcome: SessionOutcome, note: ScrobbleNote? = nil) {
        self.outcome = outcome
        self.note = note
    }

    init(raw: String) {
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        outcome = parts.first.flatMap(SessionOutcome.init(rawValue:))
        note = parts.count > 1 ? ScrobbleNote(rawValue: parts[1]) : nil
    }

    var raw: String {
        [outcome?.rawValue, note?.rawValue].compactMap { $0 }.joined(separator: ":")
    }
}

/// What History says about a play. Each case answers one question: did it reach
/// Last.fm, and if not, why?
enum PlayStatus: String, CaseIterable, Identifiable {
    case scrobbled = "Scrobbled"
    case waiting = "Waiting"
    case notAccepted = "Not accepted"
    case notScrobbled = "Not scrobbled"
    case skipped = "Skipped"
    case stoppedEarly = "Stopped early"
    /// Recorded by an earlier version, which did not keep track.
    case unknown = "Played"

    var id: Self { self }

    init(_ stored: StoredOutcome) {
        switch stored.outcome {
        case .submitted: self = .scrobbled
        case .queued: self = .waiting
        case .failed: self = .notAccepted
        case .listened: self = .notScrobbled
        case .played: self = stored.note == nil ? .unknown : .notScrobbled
        case .skipped: self = .skipped
        case .interrupted: self = .stoppedEarly
        case .active, nil: self = .unknown
        }
    }

    var symbol: String {
        switch self {
        case .scrobbled: "checkmark"
        case .waiting: "clock"
        case .notAccepted: "exclamationmark"
        case .notScrobbled: "minus"
        case .skipped: "forward.fill"
        case .stoppedEarly: "stop.fill"
        case .unknown: "music.note"
        }
    }

    var help: String {
        switch self {
        case .scrobbled: "Sent to Last.fm."
        case .waiting: "Waiting to be sent to Last.fm. Aura keeps trying."
        case .notAccepted: "Last.fm refused this play. Open Pending Plays to correct it."
        case .notScrobbled: "Kept on this Mac and not sent to Last.fm."
        case .skipped: "You changed songs before enough had played to scrobble."
        case .stoppedEarly: "Playback stopped before enough had played to scrobble."
        case .unknown: "Recorded by an earlier version of Aura, which didn’t note whether plays were scrobbled."
        }
    }
}

extension ActivityRecord {
    var storedOutcome: StoredOutcome { StoredOutcome(raw: outcomeRaw) }
    var status: PlayStatus { PlayStatus(storedOutcome) }

    /// The short reason shown under a play that did not scrobble.
    var statusReason: String? {
        let stored = storedOutcome
        if let note = stored.note { return note.explanation }
        guard stored.outcome == .listened else { return nil }
        // Earlier versions kept no reason, but the listening time usually tells.
        return (listenedTime ?? 0) < 30 ? ScrobbleNote.notEnoughPlayed.explanation : "Radio, a stream, or a very short track"
    }
}

/// One song or artist the person never wants on Last.fm. Kept as separate values
/// because names such as “Tyler, The Creator” contain commas.
struct ScrobbleExclusion: Codable, Hashable, Identifiable, Sendable {
    /// `nil` covers everything by the artist.
    let title: String?
    let artist: String

    var id: String { "\(title ?? "")\u{1F}\(artist)" }

    func matches(title otherTitle: String, artist otherArtist: String) -> Bool {
        Self.normalized(artist) == Self.normalized(otherArtist)
            && (title.map { Self.normalized($0) == Self.normalized(otherTitle) } ?? true)
    }

    /// Treats spellings that differ only in case or accents as the same rule.
    var normalizedKey: String { "\(title.map(Self.normalized) ?? "")\u{1F}\(Self.normalized(artist))" }

    static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// “Don’t Scrobble” choices for one song, shared by Now Playing and History.
struct DontScrobbleMenu: View {
    let title: String
    let artist: String
    let platform: PlaybackPlatform?
    @Environment(AppModel.self) private var model

    var body: some View {
        let song = ScrobbleExclusion(title: title, artist: artist)
        let everything = ScrobbleExclusion(title: nil, artist: artist)
        Menu("Don’t Scrobble", systemImage: "nosign") {
            if !title.isEmpty, !artist.isEmpty {
                Toggle("This Song", isOn: binding(song))
                Toggle("Anything by \(artist)", isOn: binding(everything))
            }
            if let platform {
                Toggle(
                    "Anything from \(platform.rawValue)",
                    isOn: Binding(
                        get: { model.preferences.excludedScrobblePlatforms.contains(platform) },
                        set: { model.setScrobbling(from: platform, excluded: $0) }
                    ))
            }
            Divider()
            Button("Edit Rules…") { model.openSettings(.lastFM) }
        }
    }

    private func binding(_ exclusion: ScrobbleExclusion) -> Binding<Bool> {
        Binding(
            get: { model.isExcluded(exclusion) },
            set: { model.setExclusion(exclusion, excluded: $0) }
        )
    }
}
