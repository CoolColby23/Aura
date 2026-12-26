import AppKit
import Foundation

/// Reads a scriptable player and turns script failures into the right status.
actor ScriptedPlaybackProvider: PlaybackProvider {
    typealias Runner = @Sendable (String) async -> AppleScriptRunner.Output

    nonisolated let id: PlaybackProviderID
    private let source: String
    private let isPlayerRunning: @Sendable () -> Bool
    private let run: Runner
    private let parse: @Sendable (String, Date) -> PlaybackSnapshot?
    private var consecutiveFailures = 0
    /// One slow answer is normal while a player launches or syncs its library.
    static let toleratedFailures = 4

    init(
        id: PlaybackProviderID, source: String,
        isPlayerRunning: @escaping @Sendable () -> Bool,
        run: @escaping Runner = { await AppleScriptRunner.shared.run($0, keepsCompiled: true) },
        parse: @escaping @Sendable (String, Date) -> PlaybackSnapshot?
    ) {
        self.id = id
        self.source = source
        self.isPlayerRunning = isPlayerRunning
        self.run = run
        self.parse = parse
    }

    static func appleMusic() -> ScriptedPlaybackProvider {
        .init(
            id: .appleMusic, source: PlaybackMonitor.musicScript,
            isPlayerRunning: { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty },
            parse: { PlaybackMonitor.parseMusic($0, observedAt: $1) })
    }

    static func spotify() -> ScriptedPlaybackProvider {
        .init(
            id: .spotify, source: PlaybackMonitor.spotifyScript,
            isPlayerRunning: { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").isEmpty },
            parse: { PlaybackMonitor.parseSpotify($0, observedAt: $1) })
    }

    func snapshot() async -> ProviderSnapshot {
        guard isPlayerRunning() else {
            consecutiveFailures = 0
            return result(nil, .inactive)
        }
        let output = await run(source)
        if let errorNumber = output.errorNumber {
            switch PlayerScriptFailure(errorNumber: errorNumber) {
            case .permission: return result(nil, .permissionRequired)
            case .nothingPlaying: return result(nil, .inactive)
            case .temporary:
                consecutiveFailures += 1
                return result(
                    nil,
                    consecutiveFailures <= Self.toleratedFailures
                        ? .notResponding : .unavailable("\(id.displayName) is not responding. Try reopening it."))
            }
        }
        consecutiveFailures = 0
        // The position was read as the script finished, not when it was requested.
        guard let playback = output.string.flatMap({ parse($0, Date()) }), playback.track != nil else {
            return result(nil, .inactive)
        }
        return result(playback, .available)
    }

    private func result(_ playback: PlaybackSnapshot?, _ health: ProviderHealth) -> ProviderSnapshot {
        ProviderSnapshot(provider: id, playback: playback, health: health, observedAt: playback?.observedAt ?? Date())
    }
}

actor YTMDesktopPlaybackProvider: PlaybackProvider {
    let id = PlaybackProviderID.youtubeMusic
    private let credentials: CredentialStore
    private let client: YTMDesktopClient
    private let clock: any AppClock
    private var lastSnapshot: PlaybackSnapshot?
    private var lastHealth: ProviderHealth = .inactive
    private var lastPoll = Date.distantPast

    init(credentials: CredentialStore, client: YTMDesktopClient = YTMDesktopClient(), clock: any AppClock = SystemAppClock()) {
        self.credentials = credentials; self.client = client; self.clock = clock
    }

    func snapshot() async -> ProviderSnapshot {
        guard let token = await credentials.value(for: .ytmDesktopToken) else {
            lastSnapshot = nil
            lastHealth = .inactive
            return ProviderSnapshot(provider: id, playback: nil, health: .inactive, observedAt: clock.now)
        }
        if clock.now.timeIntervalSince(lastPoll) < IntegrationPolicy.youtubePollInterval {
            return ProviderSnapshot(provider: id, playback: extrapolated(lastSnapshot), health: lastHealth, observedAt: clock.now)
        }
        lastPoll = clock.now
        do {
            lastSnapshot = try await client.snapshot(token: token)
            lastHealth = lastSnapshot == nil ? .inactive : .available
            return ProviderSnapshot(
                provider: id, playback: extrapolated(lastSnapshot),
                health: lastHealth, observedAt: clock.now
            )
        } catch {
            // A disconnected companion cannot confirm that the old track is
            // still playing. Keeping it would create phantom listening time.
            lastSnapshot = nil
            lastHealth = .unavailable(error.localizedDescription)
            return ProviderSnapshot(
                provider: id, playback: nil,
                health: lastHealth, observedAt: clock.now
            )
        }
    }

    private func extrapolated(_ snapshot: PlaybackSnapshot?) -> PlaybackSnapshot? {
        guard let snapshot, snapshot.state == .playing else { return snapshot }
        return PlaybackSnapshot(
            track: snapshot.track, state: snapshot.state,
            position: snapshot.position + clock.now.timeIntervalSince(snapshot.observedAt),
            observedAt: clock.now, confidence: snapshot.confidence
        )
    }
}

/// TIDAL has no scripting support, so Aura reads what it tells macOS Now Playing.
actor TidalPlaybackProvider: PlaybackProvider {
    typealias Reader = @Sendable () async -> SystemNowPlaying.Reading

    let id = PlaybackProviderID.tidal
    private let isPlayerRunning: @Sendable () -> Bool
    private let read: Reader
    private let clock: any AppClock
    private var last: PlaybackSnapshot?
    private var lastReadAt = Date.distantPast
    private var consecutiveFailures = 0

    init(
        isPlayerRunning: @escaping @Sendable () -> Bool = {
            NSWorkspace.shared.runningApplications.contains { TidalPlaybackProvider.isTidal($0.bundleIdentifier) }
        },
        read: @escaping Reader = { await SystemNowPlaying.read() },
        clock: any AppClock = SystemAppClock()
    ) {
        self.isPlayerRunning = isPlayerRunning
        self.read = read
        self.clock = clock
    }

    static func isTidal(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier?.localizedCaseInsensitiveContains("tidal") == true
    }

    func snapshot() async -> ProviderSnapshot {
        guard isPlayerRunning() else {
            last = nil
            consecutiveFailures = 0
            return result(nil, .inactive)
        }
        if let recent = advanced(last), clock.now.timeIntervalSince(lastReadAt) < IntegrationPolicy.tidalReadInterval {
            return result(recent, .available)
        }
        let reading = await read()
        lastReadAt = clock.now
        switch reading {
        case .playing(let info) where Self.isTidal(info.bundleIdentifier):
            consecutiveFailures = 0
            last = Self.playback(from: info, now: clock.now)
            return result(last, last == nil ? .inactive : .available)
        case .playing, .nothing:
            // Another app has taken over Now Playing, or TIDAL has nothing loaded.
            consecutiveFailures = 0
            last = nil
            return result(nil, .inactive)
        case .failed:
            // One missed answer must not end the song that is playing.
            consecutiveFailures += 1
            last = nil
            return result(
                nil,
                consecutiveFailures <= ScriptedPlaybackProvider.toleratedFailures
                    ? .notResponding : .unavailable("macOS isn’t sharing what TIDAL is playing."))
        }
    }

    /// The last reading moved on to now, or `nil` once the song should have ended
    /// and only a new reading can say what follows.
    private func advanced(_ snapshot: PlaybackSnapshot?) -> PlaybackSnapshot? {
        guard let snapshot, let track = snapshot.track, snapshot.state == .playing else { return nil }
        let position = snapshot.position + clock.now.timeIntervalSince(snapshot.observedAt)
        guard track.duration <= 0 || position < track.duration else { return nil }
        return PlaybackSnapshot(
            track: track, state: .playing, position: position, observedAt: clock.now, confidence: snapshot.confidence)
    }

    private func result(_ playback: PlaybackSnapshot?, _ health: ProviderHealth) -> ProviderSnapshot {
        ProviderSnapshot(provider: id, playback: playback, health: health, observedAt: playback?.observedAt ?? clock.now)
    }

    /// A playing song has moved on since macOS last heard its position.
    static func position(elapsed: TimeInterval, reportedAt: Date?, rate: Double, duration: TimeInterval, now: Date) -> TimeInterval {
        guard rate > 0, let reportedAt else { return elapsed }
        let moved = elapsed + max(0, now.timeIntervalSince(reportedAt)) * rate
        return duration > 0 ? min(moved, duration) : moved
    }

    static func playback(from info: SystemNowPlaying, now: Date) -> PlaybackSnapshot? {
        // While a song loads, TIDAL reports the name of the page it is on ("TIDAL",
        // "Viral Hits - TIDAL") with no artist. That is not something being played.
        guard let title = info.title, !title.isEmpty,
            let artist = info.artist, !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let duration = info.duration ?? 0
        let rate = info.rate ?? 0
        let search = "\(artist) \(title)".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let track = TrackMetadata(
            // The length and album can arrive a moment after the title. Leaving them
            // out keeps one song from being counted as two.
            identity: .init(persistentID: "tidal:\(artist)|\(title)"), title: title, artist: artist,
            album: info.album, duration: duration, source: .appleMusicCatalog,
            appleMusicURL: URL(string: "https://listen.tidal.com/search?q=\(search)"),
            artworkReference: nil, platform: .tidal
        )
        return PlaybackSnapshot(
            track: track, state: rate > 0 ? .playing : .paused,
            position: position(elapsed: info.elapsed ?? 0, reportedAt: info.reportedAt, rate: rate, duration: duration, now: now),
            observedAt: now, confidence: .high)
    }
}

enum YTMDesktopError: LocalizedError {
    case unavailable, authorizationDisabled, authorizationDenied, invalidResponse, unauthorized

    var errorDescription: String? {
        switch self {
        case .unavailable: "YTMDesktop Companion Server is unavailable. Enable it in YTMDesktop settings."
        case .authorizationDisabled: "Enable companion authorization in YTMDesktop, then try again."
        case .authorizationDenied: "YTMDesktop authorization was denied or timed out."
        case .invalidResponse: "YTMDesktop returned an invalid response."
        case .unauthorized: "Reconnect YTMDesktop in Aura settings."
        }
    }
}

actor YTMDesktopClient {
    private let baseURL = URL(string: "http://127.0.0.1:9863/api/v1/")!
    private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    func authorize() async throws -> String {
        let codeResponse = try await post(
            "auth/requestcode",
            body: ["appId": "aura", "appName": "Aura", "appVersion": ReleaseConfiguration.version]
        )
        guard let code = codeResponse["code"] as? String else { throw YTMDesktopError.invalidResponse }
        let tokenResponse = try await post("auth/request", body: ["appId": "aura", "code": code], timeout: 35)
        guard let token = tokenResponse["token"] as? String, !token.isEmpty else { throw YTMDesktopError.authorizationDenied }
        return token
    }

    func snapshot(token: String) async throws -> PlaybackSnapshot? {
        var request = URLRequest(url: baseURL.appendingPathComponent("state"))
        request.timeoutInterval = 2
        request.setValue(token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw YTMDesktopError.invalidResponse }
        if http.statusCode == 401 { throw YTMDesktopError.unauthorized }
        guard (200...299).contains(http.statusCode) else { return nil }
        return try Self.parseSnapshot(data)
    }

    nonisolated static func parseSnapshot(_ data: Data, observedAt: Date = .now) throws -> PlaybackSnapshot? {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let player = object["player"] as? [String: Any],
            let video = object["video"] as? [String: Any]
        else { return nil }
        let state = player["trackState"] as? Int ?? -1
        guard state == 0 || state == 1 || state == 2 else { return nil }
        guard let title = video["title"] as? String, let artist = video["author"] as? String,
            let duration = (video["durationSeconds"] as? NSNumber)?.doubleValue,
            let id = video["id"] as? String
        else { throw YTMDesktopError.invalidResponse }
        let position = (player["videoProgress"] as? NSNumber)?.doubleValue ?? 0
        let isLive = video["isLive"] as? Bool ?? false
        let thumbnailURL = Self.bestThumbnailURL(from: video)
        let track = TrackMetadata(
            identity: .init(persistentID: "youtube:\(id)"), title: title, artist: artist,
            album: video["album"] as? String, duration: duration,
            source: isLive ? .radioStream : .appleMusicCatalog,
            appleMusicURL: URL(string: "https://music.youtube.com/watch?v=\(id)"),
            artworkReference: thumbnailURL.map(ArtworkReference.remote), platform: .youtubeMusic
        )
        return PlaybackSnapshot(
            track: track, state: state == 1 ? .playing : .paused, position: position,
            observedAt: observedAt, confidence: .high
        )
    }

    nonisolated private static func bestThumbnailURL(from video: [String: Any]) -> URL? {
        if let thumbnails = video["thumbnails"] as? [[String: Any]] {
            return thumbnails.reversed().compactMap { ($0["url"] as? String).flatMap(URL.init(string:)) }.first
        }
        if let thumbnail = video["thumbnail"] as? String { return URL(string: thumbnail) }
        if let thumbnail = video["thumbnail"] as? [String: Any], let value = thumbnail["url"] as? String {
            return URL(string: value)
        }
        return nil
    }

    private func post(_ path: String, body: [String: String], timeout: TimeInterval = 4) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw YTMDesktopError.invalidResponse }
            if http.statusCode == 403 { throw YTMDesktopError.authorizationDisabled }
            guard (200...299).contains(http.statusCode),
                let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                throw YTMDesktopError.authorizationDenied
            }
            return object
        } catch let error as YTMDesktopError { throw error } catch { throw YTMDesktopError.unavailable }
    }
}
