import AppKit
import CryptoKit
import Foundation
import os

/// Holds readings the app has not looked at yet. A newer one replaces the last only
/// if it says the same song simply played on, so a slow moment in the app cannot
/// hide a song that came and went.
final class PlaybackUpdateBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [PlaybackMonitorUpdate] = []
    private var waiter: CheckedContinuation<PlaybackMonitorUpdate?, Never>?
    private var isFinished = false
    static let limit = 200

    func push(_ update: PlaybackMonitorUpdate) {
        let waiting = lock.withLock { () -> CheckedContinuation<PlaybackMonitorUpdate?, Never>? in
            guard !isFinished else { return nil }
            if let waiter {
                self.waiter = nil
                return waiter
            }
            if let last = pending.last, Self.continues(update.playback, last.playback) { pending.removeLast() }
            pending.append(update)
            if pending.count > Self.limit { pending.removeFirst() }
            return nil
        }
        waiting?.resume(returning: update)
    }

    func next() async -> PlaybackMonitorUpdate? {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> (value: PlaybackMonitorUpdate?, CheckedContinuation<PlaybackMonitorUpdate?, Never>?)? in
                if !pending.isEmpty { return (pending.removeFirst(), continuation) }
                if isFinished { return (nil, continuation) }
                // Only one reader is expected; never leave an earlier one hanging.
                let earlier = waiter
                waiter = continuation
                return earlier.map { (nil, $0) }
            }
            if let (value, reader) = ready { reader?.resume(returning: value) }
        }
    }

    func finish() {
        let waiting = lock.withLock {
            isFinished = true
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(returning: nil)
    }

    private static func continues(_ next: PlaybackSnapshot, _ last: PlaybackSnapshot) -> Bool {
        next.track?.identity == last.track?.identity && next.state == last.state && next.confidence == last.confidence
            && next.position >= last.position - 1
    }
}

actor PlaybackMonitor: PlaybackProviding {
    private let clock: any AppClock
    private let providers: [PlaybackProviderID: any PlaybackProvider]
    private let coordinator = PlaybackCoordinator()
    private var updates: PlaybackUpdateBuffer?
    private var monitoringTask: Task<Void, Never>?
    private var enabledProviders = Set(PlaybackProviderID.allCases)
    private var providerPriority = PlaybackProviderID.allCases
    private var demoStartedAt: Date?
    private var latestHealth = Dictionary(
        uniqueKeysWithValues: PlaybackProviderID.allCases.map { ($0, ProviderHealth.inactive) }
    )
    private var lastFullHealthRefresh = Date.distantPast
    private var healthTask: Task<Void, Never>?
    private var readings: [PlaybackProviderID: Task<ProviderSnapshot, Never>] = [:]
    private var currentSleep: Task<Void, Never>?
    private var pollRequested = false
    private let playerEvents: PlayerEventObserver?
    private let performanceLog = OSLog(subsystem: "fm.aura.Aura", category: "PlaybackPolling")

    init(
        credentials: CredentialStore,
        clock: any AppClock = SystemAppClock(),
        providers: [PlaybackProviderID: any PlaybackProvider]? = nil
    ) {
        self.clock = clock
        // Injected providers are test doubles; only live players post events.
        playerEvents = providers == nil ? PlayerEventObserver() : nil
        self.providers =
            providers ?? [
                .appleMusic: ScriptedPlaybackProvider.appleMusic(),
                .spotify: ScriptedPlaybackProvider.spotify(),
                .youtubeMusic: YTMDesktopPlaybackProvider(credentials: credentials, clock: clock),
                .tidal: TidalPlaybackProvider(clock: clock),
            ]
    }

    func snapshots() -> AsyncStream<PlaybackMonitorUpdate> {
        let updates = PlaybackUpdateBuffer()
        self.updates?.finish()
        self.updates = updates
        monitoringTask?.cancel()
        monitoringTask = Task { await poll(into: updates) }
        playerEvents?.start { [weak self] in Task { await self?.requestPoll() } }
        return AsyncStream(unfolding: { await updates.next() }, onCancel: { updates.finish() })
    }

    func stop() {
        monitoringTask?.cancel()
        healthTask?.cancel()
        currentSleep?.cancel()
        playerEvents?.stop()
        updates?.finish()
    }

    /// Reads the players right away instead of waiting for the next poll.
    func requestPoll() {
        pollRequested = true
        currentSleep?.cancel()
    }

    func setEnabledProviders(_ providers: Set<PlaybackProviderID>) {
        enabledProviders = providers
        for id in PlaybackProviderID.allCases where !providers.contains(id) { latestHealth[id] = .disabled }
        requestPoll()
    }

    func setProviderPriority(_ priority: [PlaybackProviderID]) {
        providerPriority = PlaybackProviderID.normalizedOrder(priority)
    }

    func setDemoModeEnabled(_ enabled: Bool) {
        demoStartedAt = enabled ? clock.now : nil
        if let demoStartedAt {
            updates?.push(
                PlaybackMonitorUpdate(
                    playback: DemoPlaybackSequence.snapshot(at: clock.now, startedAt: demoStartedAt),
                    providerHealth: Dictionary(uniqueKeysWithValues: PlaybackProviderID.allCases.map { ($0, .disabled) }),
                    metrics: PlaybackPollMetrics(totalDuration: 0, providerDurations: [:])
                ))
        }
    }

    private func poll(into updates: PlaybackUpdateBuffer) async {
        while !Task.isCancelled {
            let update = await readPlayback()
            guard !Task.isCancelled else { return }
            updates.push(update)
            let followsRequest = pollRequested
            pollRequested = false
            await pause(for: Self.pollInterval(after: update.playback, followsPlayerEvent: followsRequest))
        }
    }

    /// Music and Spotify announce track and play state changes, which wake the
    /// loop early. Polling only has to catch seeks and players that announce
    /// nothing, so it can be slower without transitions feeling late.
    nonisolated static func pollInterval(after playback: PlaybackSnapshot, followsPlayerEvent: Bool = false) -> TimeInterval {
        // The announcement can arrive just before the player updates its state.
        if followsPlayerEvent { return IntegrationPolicy.playerEventFollowUpInterval }
        guard playback.state == .playing, let track = playback.track else { return IntegrationPolicy.idlePollInterval }
        guard track.supportsFiniteProgress else { return IntegrationPolicy.playingPollInterval }
        let remaining = track.duration - playback.position
        guard remaining > 0 else { return 1 }
        return min(IntegrationPolicy.playingPollInterval, max(0.5, remaining + 0.3))
    }

    private func pause(for interval: TimeInterval) async {
        guard !pollRequested else { return }
        let sleep = Task { [clock] in _ = try? await clock.sleep(until: clock.now.addingTimeInterval(interval)) }
        currentSleep = sleep
        await withTaskCancellationHandler {
            await sleep.value
        } onCancel: {
            sleep.cancel()
        }
        currentSleep = nil
    }

    private func readPlayback() async -> PlaybackMonitorUpdate {
        if let demoStartedAt {
            return PlaybackMonitorUpdate(
                playback: DemoPlaybackSequence.snapshot(at: clock.now, startedAt: demoStartedAt),
                providerHealth: Dictionary(uniqueKeysWithValues: PlaybackProviderID.allCases.map { ($0, .disabled) }),
                metrics: PlaybackPollMetrics(totalDuration: 0, providerDurations: [:])
            )
        }
        let pollStartedAt = Date()
        let refreshesAllHealth =
            clock.now.timeIntervalSince(lastFullHealthRefresh)
            >= IntegrationPolicy.providerHealthRefreshInterval
        let signpostID = OSSignpostID(log: performanceLog)
        os_signpost(.begin, log: performanceLog, name: "Playback poll", signpostID: signpostID)
        var snapshots: [ProviderSnapshot] = []
        var durations: [PlaybackProviderID: TimeInterval] = [:]
        // The player already in use goes first, so another one starting up does not
        // interrupt it. The chosen order settles the rest.
        let current = await coordinator.activeProvider
        let readingOrder = [current].compactMap { $0 } + providerPriority.filter { $0 != current }
        for id in readingOrder where enabledProviders.contains(id) {
            if let provider = providers[id] {
                let measured = await measuredSnapshot(provider)
                snapshots.append(measured.snapshot); durations[id] = measured.duration
            }
            // Choosing between paused or silent players needs every reading. Only a
            // playing one can settle it early. The rest are checked behind its back, so
            // one that is slow to answer never holds up the song that is playing.
            if snapshots.last?.playback?.state == .playing {
                if refreshesAllHealth { refreshHealth(of: readingOrder.filter { enabledProviders.contains($0) && durations[$0] == nil }) }
                let selected = await coordinator.select(snapshots, priority: providerPriority, now: clock.now)
                return finishUpdate(selected, startedAt: pollStartedAt, durations: durations, signpostID: signpostID)
            }
        }
        let playback = await coordinator.select(snapshots, priority: providerPriority, now: clock.now)
        if refreshesAllHealth { lastFullHealthRefresh = clock.now }
        return finishUpdate(playback, startedAt: pollStartedAt, durations: durations, signpostID: signpostID)
    }

    private func measuredSnapshot(_ provider: any PlaybackProvider) async -> (snapshot: ProviderSnapshot, duration: TimeInterval) {
        let startedAt = Date()
        // A background health check may already be asking this player.
        let reading = readings[provider.id] ?? Task { await provider.snapshot() }
        readings[provider.id] = reading
        let result = await reading.value
        if readings[provider.id] == reading { readings[provider.id] = nil }
        latestHealth[provider.id] = result.health
        return (result, Date().timeIntervalSince(startedAt))
    }

    private func refreshHealth(of ids: [PlaybackProviderID]) {
        guard healthTask == nil else { return }
        lastFullHealthRefresh = clock.now
        healthTask = Task {
            for id in ids where !Task.isCancelled {
                if let provider = providers[id] { _ = await measuredSnapshot(provider) }
            }
            healthTask = nil
        }
    }

    private func finishUpdate(
        _ playback: PlaybackSnapshot, startedAt: Date,
        durations: [PlaybackProviderID: TimeInterval], signpostID: OSSignpostID
    ) -> PlaybackMonitorUpdate {
        for id in PlaybackProviderID.allCases where !enabledProviders.contains(id) { latestHealth[id] = .disabled }
        let duration = Date().timeIntervalSince(startedAt)
        os_signpost(.end, log: performanceLog, name: "Playback poll", signpostID: signpostID, "duration_ms=%{public}.2f", duration * 1_000)
        return PlaybackMonitorUpdate(
            playback: playback, providerHealth: latestHealth,
            metrics: PlaybackPollMetrics(totalDuration: duration, providerDurations: durations)
        )
    }

    nonisolated static let musicScript = """
        tell application "Music"
          set s to player state as text
          if s is "stopped" then return "stopped"
          set t to current track
          set sep to ASCII character 30
          set trackName to ""
          set trackArtist to ""
          set trackAlbum to ""
          set trackDuration to "0"
          set trackPosition to "0"
          set trackID to ""
          set trackClass to ""
          set trackAddress to ""
          try
            set trackName to name of t as text
          end try
          try
            set trackArtist to artist of t as text
          end try
          try
            set trackAlbum to album of t as text
          end try
          try
            set trackDuration to duration of t as text
          end try
          try
            set trackPosition to player position as text
          end try
          try
            set trackID to persistent ID of t as text
          end try
          try
            set trackClass to class of t as text
          end try
          try
            if class of t is URL track then set trackAddress to address of t as text
          end try
          return s & sep & trackName & sep & trackArtist & sep & trackAlbum & sep & trackDuration & sep & trackPosition & sep & trackID & sep & trackClass & sep & trackAddress
        end tell
        """

    nonisolated static func parseMusic(_ value: String, observedAt: Date = .now) -> PlaybackSnapshot {
        if value == "stopped" { return PlaybackSnapshot(track: nil, state: .stopped, position: 0, observedAt: observedAt, confidence: .high) }
        let fields = value.components(separatedBy: CharacterSet(charactersIn: String(UnicodeScalar(30)!)))
        guard fields.count >= 8 else {
            return PlaybackSnapshot(track: nil, state: .stopped, position: 0, observedAt: observedAt, confidence: .low)
        }
        let duration = scriptNumber(fields[4]) ?? 0
        let position = scriptNumber(fields[5]) ?? 0
        let state: PlaybackState = fields[0] == "playing" ? .playing : .paused
        let kind = fields[7].lowercased()
        let isRadio = kind.contains("url")
        let trackSource: TrackSource = isRadio ? .radioStream : (kind.contains("file") ? .localFile : .appleMusicCatalog)
        let title = fields[1].trimmingCharacters(in: .whitespacesAndNewlines)
        let album = fields[3].trimmingCharacters(in: .whitespacesAndNewlines)
        let rawArtist = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = rawArtist.isEmpty && isRadio ? (album.isEmpty ? "Apple Music Radio" : album) : rawArtist
        let address = fields.count > 8 ? fields[8].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let addressFingerprint = SHA256.hash(data: Data(address.utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        let identity =
            isRadio
            ? "apple-radio:\(addressFingerprint)|\(artist)|\(title)"
            : (fields[6].isEmpty ? "apple:\(artist)|\(title)|\(album)" : fields[6])
        let searchTerms = "\(title) \(artist)"
        let searchQuery = searchTerms.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        var streamComponents = URLComponents(string: address)
        streamComponents?.query = nil
        streamComponents?.fragment = nil
        let streamURL = streamComponents?.url
        let appleMusicURL =
            isRadio
            ? (streamURL?.host?.hasSuffix("music.apple.com") == true ? streamURL : nil)
            : URL(string: "https://music.apple.com/us/search?term=\(searchQuery)")
        let track = TrackMetadata(
            identity: TrackIdentity(persistentID: identity), title: title, artist: artist,
            album: album.isEmpty ? nil : album, duration: duration, source: trackSource,
            appleMusicURL: appleMusicURL, artworkReference: nil
        )
        let hasUsableMetadata = !title.isEmpty && (isRadio || (duration > 0 && !artist.isEmpty))
        return PlaybackSnapshot(
            track: track, state: state, position: position, observedAt: observedAt,
            confidence: hasUsableMetadata ? .high : .low)
    }

    /// AppleScript writes decimals with the system's separator, so half the world
    /// sees "215,3" here.
    nonisolated static func scriptNumber(_ text: String) -> Double? {
        Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
    }

    nonisolated static let spotifyScript = """
        tell application "Spotify"
          set s to player state as text
          if s is "stopped" then return "stopped"
          set t to current track
          set sep to ASCII character 30
          set artworkAddress to ""
          try
            set artworkAddress to artwork url of t as text
          end try
          return s & sep & (name of t as text) & sep & (artist of t as text) & sep & (album of t as text) & sep & (duration of t as text) & sep & (player position as text) & sep & (id of t as text) & sep & (spotify url of t as text) & sep & artworkAddress
        end tell
        """

    nonisolated static func parseSpotify(_ value: String, observedAt: Date = .now) -> PlaybackSnapshot? {
        if value == "stopped" { return nil }
        let fields = value.components(separatedBy: CharacterSet(charactersIn: String(UnicodeScalar(30)!)))
        guard fields.count >= 8, let durationMilliseconds = scriptNumber(fields[4]), let position = scriptNumber(fields[5]) else { return nil }
        let link = URL(string: fields[7])
        let artworkURL = fields.count > 8 ? URL(string: fields[8]) : nil
        let track = TrackMetadata(
            identity: .init(persistentID: "spotify:\(fields[6])"), title: fields[1], artist: fields[2],
            album: fields[3].isEmpty ? nil : fields[3], duration: durationMilliseconds / 1_000,
            // Spotify reports advertisements as tracks. They are not listens.
            source: fields[6].hasPrefix("spotify:ad") ? .unsupportedStream : .appleMusicCatalog, appleMusicURL: link,
            artworkReference: artworkURL.map(ArtworkReference.remote), platform: .spotify
        )
        return PlaybackSnapshot(
            track: track, state: fields[0] == "playing" ? .playing : .paused,
            position: position, observedAt: observedAt, confidence: .high
        )
    }
}

/// Listens for the play state announcements Music and Spotify broadcast.
final class PlayerEventObserver: @unchecked Sendable {
    private static let names = ["com.apple.Music.playerInfo", "com.spotify.client.PlaybackStateChanged"]
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    func start(_ handler: @escaping @Sendable () -> Void) {
        stop()
        let added = Self.names.map { name in
            DistributedNotificationCenter.default().addObserver(forName: .init(name), object: nil, queue: nil) { _ in handler() }
        }
        lock.withLock { tokens = added }
    }

    func stop() {
        let removed = lock.withLock {
            defer { tokens = [] }
            return tokens
        }
        removed.forEach(DistributedNotificationCenter.default().removeObserver)
    }

    deinit { stop() }
}
