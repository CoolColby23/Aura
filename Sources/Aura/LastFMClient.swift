import AuraCore
import CryptoKit
import Foundation

enum LastFMError: LocalizedError, Equatable {
    case missingCredentials, unauthenticated, invalidResponse, approvalTimedOut, rejected(String)
    /// Last.fm refused this play for a reason that can clear. `after` is the minimum wait before another attempt.
    case retryLater(String, after: TimeInterval)
    /// Last.fm asked every request to slow down, whatever it was about.
    case rateLimited(String, after: TimeInterval)
    /// Aura held this back itself: sharing was turned off or the account changed
    /// before it went out.
    case withheld
    case api(Int, String), transport(String)
    var errorDescription: String? {
        switch self {
        case .missingCredentials: "Enter a Last.fm API key and shared secret."
        case .unauthenticated: "Connect your Last.fm account."
        case .approvalTimedOut: "Aura stopped waiting for approval. Try again when you’re ready."
        case .invalidResponse: "Last.fm returned an invalid response."
        case .withheld: "Sharing was turned off before this was sent."
        case .rejected(let message), .retryLater(let message, _), .rateLimited(let message, _), .api(_, let message), .transport(let message): message
        }
    }
}

extension LastFMError {
    /// Last.fm refused the account or application, so no play can be accepted
    /// until the person reconnects.
    var isAccountIssue: Bool {
        switch self {
        case .missingCredentials, .unauthenticated: true
        case .api(let code, _): [4, 9, 10, 14, 15, 17, 26].contains(code)
        default: false
        }
    }

    /// Waiting for the browser: not approved yet, or a hiccup worth another try.
    var mayStillBeApproved: Bool {
        switch self {
        case .api(let code, _): [8, 11, 14, 16].contains(code)
        case .transport, .retryLater, .rateLimited: true
        default: false
        }
    }

    /// The person can fix this by authorizing Aura again.
    var needsReauthorization: Bool {
        switch self {
        case .unauthenticated, .missingCredentials: true
        case .api(let code, _): [4, 9, 14, 15, 17].contains(code)
        default: false
        }
    }

    /// Last.fm limits some read-only requests to API keys whose owner subscribes to
    /// Pro. Scrobbling is not one of them, so the account itself is healthy.
    var requiresProSubscription: Bool {
        guard case .api(_, let message) = self else { return false }
        return message.localizedCaseInsensitiveContains("pro required")
            || message.localizedCaseInsensitiveContains("pro subscription")
    }

    var rateLimitDelay: TimeInterval? { if case .rateLimited(_, let delay) = self { delay } else { nil } }

    var isConnectionIssue: Bool { if case .transport = self { true } else { false } }
}

actor LastFMClient: Scrobbling, ScrobbleSubmitting {
    private let credentialsStore: CredentialStore
    private let session: URLSession
    private let clock: any AppClock
    private var earliestRequestAt = Date.distantPast

    init(credentials: CredentialStore, session: URLSession = .shared, clock: any AppClock = SystemAppClock()) {
        self.credentialsStore = credentials; self.session = session; self.clock = clock
    }

    /// Starting, cancelling, or signing out makes every earlier attempt stale, so
    /// an answer that arrives late cannot sign anyone in.
    private var authorizationEpoch = 0
    private var pendingCommit: Task<Void, any Error>?

    func beginAuthorization() async throws -> URL {
        authorizationEpoch += 1
        let epoch = authorizationEpoch
        let credentials = try await credentials(requireSession: false)
        let response = try await call(method: "auth.getToken", parameters: [:], signed: true, sessionKey: nil, credentials: credentials)
        guard let token = response["token"] as? String,
            let url = URL(string: "https://www.last.fm/api/auth/?api_key=\(credentials.key)&token=\(token)")
        else {
            throw LastFMError.invalidResponse
        }
        // The short-lived authorization token is not a session key. Keeping the
        // values separate prevents reconnecting from destroying a working session.
        try await commit([.lastFMAuthToken: token], epoch: epoch)
        return url
    }

    func completeAuthorization() async throws -> String { try await completeAuthorization(epoch: authorizationEpoch) }

    private func completeAuthorization(epoch: Int) async throws -> String {
        let credentials = try await credentials(requireSession: false)
        guard let token = await credentialsStore.value(for: .lastFMAuthToken) else { throw LastFMError.unauthenticated }
        let response = try await call(method: "auth.getSession", parameters: ["token": token], signed: true, sessionKey: nil, credentials: credentials)
        guard let sessionObject = response["session"] as? [String: Any],
            let key = sessionObject["key"] as? String, let name = sessionObject["name"] as? String
        else {
            throw LastFMError.invalidResponse
        }
        try await commit([.lastFMSessionKey: key, .lastFMUsername: name, .lastFMAuthToken: nil], epoch: epoch)
        return name
    }

    private func commit(_ changes: [Credential: String?], epoch: Int) async throws {
        guard epoch == authorizationEpoch else { throw CancellationError() }
        let task = Task { [credentialsStore] in try await credentialsStore.update(changes) }
        pendingCommit = task
        try await task.value
    }

    /// Stops an approval that is still pending. A working login is left alone.
    func cancelAuthorization() async throws { try await invalidateAuthorization(removing: [.lastFMAuthToken]) }

    func signOut() async throws {
        try await invalidateAuthorization(removing: [.lastFMAuthToken, .lastFMSessionKey, .lastFMUsername])
    }

    private func invalidateAuthorization(removing credentials: [Credential]) async throws {
        authorizationEpoch += 1
        // A login being written at this moment must land before it is removed.
        _ = await pendingCommit?.result
        try await credentialsStore.update(Dictionary(uniqueKeysWithValues: credentials.map { ($0, nil) }))
    }

    /// Finishes signing in once the person approves Aura in the browser. Last.fm has
    /// no way to call back into a Mac app, so Aura asks until it hears yes.
    func waitForApproval(
        every interval: TimeInterval = IntegrationPolicy.lastFMApprovalInterval,
        timeout: TimeInterval = IntegrationPolicy.lastFMApprovalTimeout
    ) async throws -> String {
        let deadline = clock.now.addingTimeInterval(timeout)
        let epoch = authorizationEpoch
        while true {
            try Task.checkCancellation()
            guard epoch == authorizationEpoch else { throw CancellationError() }
            do { return try await completeAuthorization(epoch: epoch) } catch let error as LastFMError {
                guard error.mayStillBeApproved else { throw error }
                guard clock.now < deadline else { throw LastFMError.approvalTimedOut }
            }
            try await clock.sleep(until: clock.now.addingTimeInterval(interval))
        }
    }

    func updateNowPlaying(_ playback: PlaybackSession, permit: @escaping SendPermit = { true }) async throws {
        let credentials = try await credentials(requireSession: true)
        var values = trackParameters(playback)
        if let seconds = Self.wholeSeconds(playback.track.duration) { values["duration"] = String(seconds) }
        _ = try await call(
            method: "track.updateNowPlaying", parameters: values, signed: true,
            sessionKey: credentials.sessionKey, credentials: credentials, permit: permit)
    }

    func enqueueScrobble(_ session: PlaybackSession) async {}

    func scrobble(title: String, artist: String, album: String?, duration: Double, startedAt: Date) async throws {
        try await scrobble(
            .init(title: title, artist: artist, album: album, duration: duration, startedAt: startedAt, account: nil), permit: { true })
    }

    func scrobble(_ play: ScrobbleSubmission, permit: @escaping SendPermit) async throws {
        let credentials = try await credentials(requireSession: true)
        if let account = play.account, !LastFMAccount.isSame(account, credentials.username) { throw LastFMError.withheld }
        let values = Self.scrobbleParameters(
            title: play.title, artist: play.artist, album: play.album, duration: play.duration, startedAt: play.startedAt
        )
        let response = try await call(
            method: "track.scrobble", parameters: values, signed: true,
            sessionKey: credentials.sessionKey, credentials: credentials, permit: permit)
        try Self.validateScrobbleResponse(response)
    }

    /// Fetches recent scrobbles from the connected Last.fm account, including listens
    /// recorded on other devices. Requires an authorized session and username.
    func recentTracks(limit: Int = 50) async throws -> [LastFMRemoteTrack] {
        let credentials = try await credentials(requireSession: true)
        guard let username = await credentialsStore.value(for: .lastFMUsername), !username.isEmpty else {
            throw LastFMError.unauthenticated
        }
        let response = try await call(
            method: "user.getRecentTracks",
            parameters: [
                "user": username,
                "limit": String(min(max(limit, 1), 200)),
                "extended": "1",
            ],
            signed: false,
            sessionKey: nil,
            credentials: credentials
        )
        return try Self.parseRecentTracks(response)
    }

    nonisolated static func parseRecentTracks(_ response: [String: Any]) throws -> [LastFMRemoteTrack] {
        guard let recent = response["recenttracks"] as? [String: Any] else {
            throw LastFMError.invalidResponse
        }
        let rawTracks: [[String: Any]]
        if let array = recent["track"] as? [[String: Any]] {
            rawTracks = array
        } else if let single = recent["track"] as? [String: Any] {
            rawTracks = [single]
        } else {
            return []
        }
        return rawTracks.compactMap(LastFMRemoteTrack.init(json:))
    }

    private struct Credentials { let key: String; let secret: String; let sessionKey: String?; let username: String? }

    nonisolated static func scrobbleParameters(
        title: String, artist: String, album: String?, duration: Double, startedAt: Date
    ) -> [String: String] {
        var values = [
            "track": title, "artist": artist,
            "timestamp": String(Int(exactly: startedAt.timeIntervalSince1970.rounded(.down)) ?? 0),
        ]
        if let seconds = wholeSeconds(duration) {
            values["duration"] = String(seconds)
        } else if !(duration > 0) {
            values["chosenByUser"] = "0"
        }
        if let album, !album.isEmpty { values["album"] = album }
        return values
    }

    /// `nil` when the length is unknown or impossible. The play itself is still good.
    nonisolated static func wholeSeconds(_ duration: TimeInterval) -> Int? {
        guard duration > 0, duration <= TrackMetadata.longestDuration else { return nil }
        return Int(duration)
    }

    private func credentials(requireSession: Bool) async throws -> Credentials {
        guard let key = await credentialsStore.value(for: .lastFMAPIKey), !key.isEmpty,
            let secret = await credentialsStore.value(for: .lastFMSecret), !secret.isEmpty
        else {
            throw LastFMError.missingCredentials
        }
        let sessionKey = await credentialsStore.value(for: .lastFMSessionKey)
        if requireSession && (sessionKey?.isEmpty != false) { throw LastFMError.unauthenticated }
        return Credentials(key: key, secret: secret, sessionKey: sessionKey, username: await credentialsStore.value(for: .lastFMUsername))
    }

    private func trackParameters(_ session: PlaybackSession) -> [String: String] {
        var values = ["track": session.track.title, "artist": session.track.artist]
        if let album = session.track.album { values["album"] = album }
        return values
    }

    private func call(
        method: String, parameters: [String: String], signed: Bool, sessionKey: String?, credentials: Credentials,
        permit: SendPermit? = nil
    ) async throws -> [String: Any] {
        // Reserve the request slot before suspending. Actors are reentrant, so merely
        // sleeping until earliestRequestAt lets every waiting call wake together and
        // send a burst that Last.fm rejects with error 29.
        let now = clock.now
        let requestAt = max(now, earliestRequestAt)
        earliestRequestAt = requestAt.addingTimeInterval(0.35)
        let delay = requestAt.timeIntervalSince(now)
        if permit != nil, delay > 5 {
            // Last.fm asked for a long pause. Let the caller reschedule rather than
            // hold a play here and send it long after the moment has passed.
            earliestRequestAt = requestAt
            throw LastFMError.rateLimited("Last.fm is busy. Aura will retry automatically.", after: delay)
        }
        if delay > 0 { try await clock.sleep(until: requestAt) }
        let values = Self.requestValues(
            method: method, parameters: parameters, apiKey: credentials.key,
            secret: credentials.secret, sessionKey: sessionKey, signed: signed
        )
        var request = URLRequest(url: URL(string: "https://ws.audioscrobbler.com/2.0/")!)
        request.httpMethod = "POST"; request.timeoutInterval = IntegrationPolicy.lastFMTimeout
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.encodedBody(values)
        // Loading credentials and waiting for a turn both take time. Sharing may have
        // been turned off, or another account signed in, since this was asked for.
        if let permit {
            if let sessionKey, await credentialsStore.value(for: .lastFMSessionKey) != sessionKey { throw LastFMError.withheld }
            guard await permit() else { throw LastFMError.withheld }
        }
        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 429 {
                let parsedDelay = TimeInterval(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 30
                // A malformed or excessive server delay must not stall every Last.fm operation.
                let retryAfter = parsedDelay.isFinite ? min(300, max(5, parsedDelay)) : 30
                earliestRequestAt = clock.now.addingTimeInterval(retryAfter)
                throw LastFMError.rateLimited("Last.fm is busy. Aura will retry automatically.", after: retryAfter)
            }
            // Last.fm reports API errors, such as an expired session, with an HTTP
            // error status and a JSON body. Read the body before judging the status.
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if !(200...299).contains(status), parsed?["error"] == nil {
                throw LastFMError.transport("Last.fm returned HTTP \(status).")
            }
            guard let object = parsed else { throw LastFMError.invalidResponse }
            let code = (object["error"] as? Int) ?? (object["error"] as? String).flatMap(Int.init)
            if let code {
                if code == 29 {
                    earliestRequestAt = clock.now.addingTimeInterval(30)
                    throw LastFMError.rateLimited("Last.fm is busy. Aura will retry automatically.", after: 30)
                }
                throw LastFMError.api(code, object["message"] as? String ?? "Last.fm error \(code)")
            }
            return object
        } catch let error as LastFMError { throw error } catch {
            if Task.isCancelled { throw CancellationError() }
            throw LastFMError.transport(error.localizedDescription)
        }
    }

    static func signature(_ parameters: [String: String], secret: String) -> String {
        let material =
            parameters.filter { $0.key != "format" && $0.key != "callback" }
            .sorted { $0.key < $1.key }.map { $0.key + $0.value }.joined() + secret
        return Insecure.MD5.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func requestValues(
        method: String, parameters: [String: String], apiKey: String, secret: String,
        sessionKey: String?, signed: Bool
    ) -> [String: String] {
        var values = parameters
        values["method"] = method
        values["api_key"] = apiKey
        if let sessionKey { values["sk"] = sessionKey }
        if signed { values["api_sig"] = signature(values, secret: secret) }
        values["format"] = "json"
        return values
    }

    static func encodedBody(_ values: [String: String]) -> Data {
        values.sorted { $0.key < $1.key }
            .map { "\($0.key.formEncoded)=\($0.value.formEncoded)" }
            .joined(separator: "&").data(using: .utf8) ?? Data()
    }

    static func validateScrobbleResponse(_ response: [String: Any]) throws {
        switch LastFMScrobbleResponse.interpret(response) {
        case .accepted:
            return
        case .rejected(let message):
            throw LastFMError.rejected(message)
        case .retryLater(let message, let minimumDelay):
            throw LastFMError.retryLater(message, after: minimumDelay)
        case nil:
            throw LastFMError.invalidResponse
        }
    }
}

private extension String {
    var formEncoded: String { addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? self }
}

private extension CharacterSet {
    static let urlQueryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics; set.insert(charactersIn: "-._~"); return set
    }()
}
