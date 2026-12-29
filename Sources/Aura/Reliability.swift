import Foundation

protocol AppClock: Sendable {
    var now: Date { get }
    func sleep(until deadline: Date) async throws
}

struct SystemAppClock: AppClock {
    var now: Date { Date() }

    func sleep(until deadline: Date) async throws {
        try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
    }
}

struct ClosureAppClock: AppClock {
    private let nowProvider: @Sendable () -> Date
    private let sleeper: @Sendable (Date) async throws -> Void

    init(
        now: @escaping @Sendable () -> Date,
        sleep: @escaping @Sendable (Date) async throws -> Void = { deadline in
            try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
        }
    ) {
        nowProvider = now
        sleeper = sleep
    }

    var now: Date { nowProvider() }
    func sleep(until deadline: Date) async throws { try await sleeper(deadline) }
}

enum IntegrationPolicy {
    static let playingPollInterval: TimeInterval = 3
    static let idlePollInterval: TimeInterval = 5
    static let playerEventFollowUpInterval: TimeInterval = 1
    static let youtubePollInterval: TimeInterval = 5
    /// Each reading starts a short-lived helper, so positions in between are worked out.
    static let tidalReadInterval: TimeInterval = 5
    static let lastFMApprovalInterval: TimeInterval = 3
    static let lastFMApprovalTimeout: TimeInterval = 600
    static let providerHealthRefreshInterval: TimeInterval = 15
    static let scrobbleWorkerInterval: TimeInterval = 30
    static let scrobbleRetryMaximum: TimeInterval = 3_600
    static let metricsPublishInterval: TimeInterval = 10
    static let checkpointInterval: TimeInterval = 15
    static let connectionPauseMaximum: TimeInterval = 300
    /// Roughly forty minutes of failed attempts, long enough to outlast a commute
    /// or a short outage before mentioning it.
    static let stuckScrobbleAttempts = 8
    static let lastFMTimeout: TimeInterval = 20
    static let artworkTimeout: TimeInterval = 8
    static let artworkDownloadLimit = 12_000_000
    static let artworkPixelSideLimit = 8_192
    static let artworkMemoryEntries = 12
    static let artworkDiskEntries = 40
    /// Newest plays that keep a cover. History itself has no count limit.
    static let historyArtworkRecordLimit = 5_000
    static let diagnosticRecordLimit = 1_000
    static let healthEventLimit = 200
    static let permanentQueueWarning = 400
    static let permanentQueueLimit = 500
    static let pendingQueueWarning = 4_000
    static let pendingQueueLimit = 5_000
}

enum PlaybackProviderID: String, Codable, CaseIterable, Sendable, Identifiable {
    case appleMusic, spotify, youtubeMusic, tidal
    var id: Self { self }

    var displayName: String {
        switch self {
        case .appleMusic: "Apple Music"
        case .spotify: "Spotify"
        case .youtubeMusic: "YouTube Music"
        case .tidal: "TIDAL"
        }
    }

    var moveEarlierAccessibilityLabel: String { "Move \(displayName) earlier" }
    var moveLaterAccessibilityLabel: String { "Move \(displayName) later" }
}

enum ProviderHealth: Sendable, Equatable {
    case disabled
    case available
    case inactive
    case permissionRequired
    /// A brief failure to answer. The current play is kept on hold, not ended.
    case notResponding
    case unavailable(String)
}

struct PlaybackPollMetrics: Sendable, Equatable {
    let totalDuration: TimeInterval
    let providerDurations: [PlaybackProviderID: TimeInterval]
}

struct PlaybackMonitorUpdate: Sendable {
    let playback: PlaybackSnapshot
    let providerHealth: [PlaybackProviderID: ProviderHealth]
    let metrics: PlaybackPollMetrics
}

struct ProviderSnapshot: Sendable {
    let provider: PlaybackProviderID
    let playback: PlaybackSnapshot?
    let health: ProviderHealth
    let observedAt: Date
}

protocol PlaybackProvider: Sendable {
    var id: PlaybackProviderID { get }
    func snapshot() async -> ProviderSnapshot
}

actor PlaybackCoordinator {
    private(set) var activeProvider: PlaybackProviderID?

    func select(
        _ snapshots: [ProviderSnapshot],
        priority: [PlaybackProviderID] = PlaybackProviderID.allCases,
        now: Date = .now
    ) -> PlaybackSnapshot {
        let byProvider = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.provider, $0) })
        let ordered = PlaybackProviderID.normalizedOrder(priority).compactMap { byProvider[$0] }

        if let activeProvider,
            let active = byProvider[activeProvider]?.playback,
            active.state == .playing
        {
            return active
        }
        if let selected = ordered.compactMap(\.playback).first(where: { $0.state == .playing }) {
            activeProvider = providerID(for: selected)
            return selected
        }
        // A quiet moment from the active player is not proof that playback ended,
        // or that a song paused elsewhere has taken its place.
        if let activeProvider, byProvider[activeProvider]?.health == .notResponding {
            return PlaybackSnapshot(track: nil, state: .stopped, position: 0, observedAt: now, confidence: .low)
        }
        if let activeProvider,
            let active = byProvider[activeProvider]?.playback,
            active.state == .paused
        {
            return active
        }
        if let selected = ordered.compactMap(\.playback).first(where: { $0.state == .paused }) {
            activeProvider = providerID(for: selected)
            return selected
        }

        activeProvider = nil
        let permissionBlocked = ordered.contains { $0.health == .permissionRequired }
        return PlaybackSnapshot(
            track: nil, state: .stopped, position: 0, observedAt: now,
            confidence: permissionBlocked ? .low : .high
        )
    }

    private func providerID(for snapshot: PlaybackSnapshot) -> PlaybackProviderID? {
        guard let platform = snapshot.track?.platform else { return nil }
        switch platform {
        case .appleMusic: return .appleMusic
        case .spotify: return .spotify
        case .youtubeMusic: return .youtubeMusic
        case .tidal: return .tidal
        }
    }
}

extension PlaybackProviderID {
    static func normalizedOrder(_ values: [PlaybackProviderID]) -> [PlaybackProviderID] {
        var seen: Set<PlaybackProviderID> = []
        return (values + allCases).filter { seen.insert($0).inserted }
    }
}

enum IntegrationID: String, Codable, CaseIterable, Sendable, Identifiable {
    case appleMusic, spotify, youtubeMusic, tidal, discord, lastFM
    var id: Self { self }

    var displayName: String {
        switch self {
        case .appleMusic: "Apple Music"
        case .spotify: "Spotify"
        case .youtubeMusic: "YouTube Music"
        case .tidal: "TIDAL"
        case .discord: "Discord"
        case .lastFM: "Last.fm"
        }
    }
}

enum IntegrationState: String, Codable, Sendable {
    case disabled, inactive, connecting, connected, offline, permissionRequired, authorizationExpired, failed

    var title: String {
        switch self {
        case .disabled: "Off"
        case .inactive: "Ready"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .offline: "Offline"
        case .permissionRequired: "Needs permission"
        case .authorizationExpired: "Needs reconnecting"
        case .failed: "Needs attention"
        }
    }
}

enum RecoveryAction: String, Codable, Sendable {
    case openAutomationSettings, reconnectDiscord, reconnectLastFM, reconnectYouTubeMusic
}

extension IntegrationID {
    var recoveryTitle: String? {
        switch self {
        case .appleMusic: "Open Settings"
        case .spotify: nil
        case .discord: "Reconnect"
        case .lastFM: "Reconnect"
        case .youtubeMusic: "Reconnect"
        case .tidal: nil
        }
    }
}

struct IntegrationHealth: Sendable, Identifiable {
    let integration: IntegrationID
    let state: IntegrationState
    let summary: String
    let lastSuccessfulAt: Date?
    let recoveryAction: RecoveryAction?
    var id: IntegrationID { integration }
}
