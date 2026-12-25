import AuraCore
import BackgroundTasks
import Foundation
import MusicKit
import OSLog
import Observation
import UIKit

@MainActor @Observable
final class CompanionAppModel {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "fm.aura.Aura",
        category: "history-import"
    )
    private(set) var snapshot = CompanionSnapshot.empty
    private(set) var nowPlaying: PlaybackEvidence?
    private(set) var lastFMUsername: String?
    private(set) var musicAuthorization = MusicAuthorization.currentStatus
    private(set) var cloudStatus = "Preparing"
    private(set) var hasLastFMCredentials = false
    private(set) var hasPendingLastFMAuthorization = false
    private(set) var lastFMTracks: [CompanionLastFMTrack] = []
    private(set) var isLoadingLastFMHistory = false
    private(set) var isImportingAppleMusicHistory = false
    private(set) var lastAppleMusicImportCount: Int?
    private(set) var captureIssue: String?
    private(set) var readinessAcknowledged = false
    /// False until the saved account is known, so launch never shows the
    /// sign-in screen to someone who is already connected.
    private(set) var hasLoadedAccount = false
    var statusMessage: String?
    var presentedEditor: CanonicalListen?
    var diagnosticsURL: URL?

    private let configuration = CompanionBuildConfiguration.current
    private let keychain = CompanionKeychain()
    private let store = CompanionStore()
    private var source: AppleMusicEvidenceSource?
    private var lastFM: CompanionLastFMClient?
    private var cloud: CloudSubmissionCoordinator?
    private var pollTask: Task<Void, Never>?
    private var startTask: Task<Bool, Never>?
    private var lastNowPlayingID: String?
    private var lastCaptured: (id: String, state: ListenState)?
    private var lastDrain = Date.distantPast
    /// Holds a play back after Last.fm refuses it. Capture polls about once a
    /// second, which would otherwise resubmit a daily-limit failure immediately.
    private var submissionNotBefore: [String: Date] = [:]
    private var submissionsInFlight: Set<String> = []
    /// Holds the whole queue after a failure that is not about one play, such as
    /// a lost connection or a refused account.
    private var queueNotBefore = Date.distantPast
    /// Why queued plays are waiting, when that is more than ordinary delay.
    private(set) var submissionIssue: String?
    private(set) var needsLastFMReconnection = false

    var history: [CanonicalListen] {
        snapshot.listens.filter { $0.state != .dismissed }.sorted {
            ($0.canonicalMetadata.startedAt ?? .distantPast) > ($1.canonicalMetadata.startedAt ?? .distantPast)
        }
    }
    var reviewItems: [CanonicalListen] { history.filter { $0.state == .review } }
    var historicalImportItems: [CanonicalListen] {
        reviewItems.filter { $0.reviewReason == .historicalImport }
    }
    /// Plays Aura captured but could not judge. Apple Music history candidates
    /// are chosen on the Scan screen instead.
    var uncertainItems: [CanonicalListen] {
        reviewItems.filter { $0.reviewReason != .historicalImport }
    }
    /// Plays captured on this iPhone, without unselected history candidates.
    var capturedPlays: [CanonicalListen] {
        history.filter { !($0.state == .review && $0.reviewReason == .historicalImport) }
    }
    var waitingCount: Int { snapshot.listens.count { $0.state == .queued || $0.state == .submitting } }
    var needsOnboarding: Bool { lastFMUsername == nil || !readinessAcknowledged }
    var isReadyForCapture: Bool { lastFMUsername != nil && musicAuthorization == .authorized }

    var captureStatus: CaptureStatusPresentation {
        if lastFMUsername == nil {
            return CaptureStatusPresentation(
                status: .needsAttention,
                headline: "Connect Last.fm",
                explanation: "Connect an account before Aura can submit scrobbles.",
                recoveryAction: .reconnectLastFM
            )
        }
        if needsLastFMReconnection {
            return CaptureStatusPresentation(
                status: .needsAttention,
                headline: "Reconnect Last.fm",
                explanation: "Last.fm no longer accepts this connection. Plays are kept on this iPhone until you reconnect.",
                recoveryAction: .reconnectLastFM
            )
        }
        if musicAuthorization != .authorized {
            // Once access is denied, `MusicAuthorization.request()` resolves to
            // denied again without prompting, so the only real fix is Settings.
            let denied = musicAuthorization == .denied || musicAuthorization == .restricted
            return CaptureStatusPresentation(
                status: .needsAttention,
                headline: "Apple Music access needed",
                explanation: denied
                    ? "Music access is turned off for Aura. Turn it back on in Settings so plays can be identified."
                    : "Allow Music access so Aura can identify and qualify plays.",
                recoveryAction: denied ? .openSettings : .grantPlaybackPermission
            )
        }
        if snapshot.privateMode {
            return CaptureStatusPresentation(
                status: .privateMode,
                headline: "Private Mode is on",
                explanation: "Aura can detect playback, but nothing is sent to Last.fm.",
                recoveryAction: .disablePrivateMode
            )
        }
        if let captureIssue {
            return CaptureStatusPresentation(
                status: .needsAttention,
                headline: "Capture needs attention",
                explanation: captureIssue,
                recoveryAction: .recheckNow
            )
        }
        guard let evidence = nowPlaying else {
            if let submitted = history.first(where: { $0.state == .submitted }) {
                return CaptureStatusPresentation(
                    status: .submitted,
                    headline: "Last scrobble submitted",
                    explanation: "Open Aura while listening for the strongest capture. iOS may pause background observation.",
                    timestamp: submitted.submittedAt ?? submitted.canonicalMetadata.startedAt
                )
            }
            return CaptureStatusPresentation(
                status: .detecting,
                headline: "Ready for playback",
                explanation: "No song is detected right now. iOS background suspension is normal, and recent plays are checked when the app runs."
            )
        }
        let listen = history.first { item in
            item.evidence.contains { prior in
                prior.id == evidence.id || (prior.sourceTrackID != nil && prior.sourceTrackID == evidence.sourceTrackID)
            }
        }
        switch listen?.state {
        case .queued, .submitting:
            return CaptureStatusPresentation(
                status: .queued,
                headline: "Scrobble queued",
                explanation: submissionIssue.map { "\($0) The play is safe on this iPhone and will be retried automatically." }
                    ?? "The play is safe on this iPhone and will be retried automatically.",
                progress: 1,
                timestamp: evidence.capturedAt,
                recoveryAction: .retryQueue
            )
        case .submitted:
            return CaptureStatusPresentation(
                status: .submitted,
                headline: "Scrobbled to Last.fm",
                explanation: "This play was accepted by Last.fm.",
                progress: 1,
                timestamp: listen?.submittedAt ?? evidence.capturedAt
            )
        case .privateListen:
            return CaptureStatusPresentation(
                status: .privateMode,
                headline: "This play stayed private",
                explanation: "Private Mode prevented submission to Last.fm.",
                timestamp: evidence.capturedAt,
                recoveryAction: .disablePrivateMode
            )
        case .review:
            return CaptureStatusPresentation(
                status: .needsAttention,
                headline: "This play needs review",
                explanation: reviewExplanation(listen?.reviewReason),
                timestamp: evidence.capturedAt,
                recoveryAction: .recheckNow
            )
        case .failed:
            if let reason = listen?.failureReason {
                return CaptureStatusPresentation(
                    status: .excluded,
                    headline: "Last.fm would not accept this play",
                    explanation: "\(reason) Editing the track details lets Aura try again.",
                    timestamp: evidence.capturedAt
                )
            }
            return CaptureStatusPresentation(
                status: .needsAttention,
                headline: "Submission failed",
                explanation: "The play is still stored locally and can be retried.",
                timestamp: evidence.capturedAt,
                recoveryAction: .retryQueue
            )
        case .dismissed:
            return CaptureStatusPresentation(
                status: .excluded,
                headline: "This play will not scrobble",
                explanation: "The track did not meet Last.fm eligibility requirements.",
                timestamp: evidence.capturedAt
            )
        case .listening, .none:
            let baseline = snapshot.baseline ?? CaptureBaseline(establishedAt: evidence.capturedAt)
            switch ScrobbleEligibilityPolicy.evaluate(evidence, baseline: baseline) {
            case .listening(let progress, let remaining):
                return CaptureStatusPresentation(
                    status: .progressing,
                    headline: "Listening toward a scrobble",
                    explanation: "Keep playing for \(Self.durationText(remaining)) to make this track eligible.",
                    progress: progress,
                    timestamp: evidence.capturedAt
                )
            case .eligible:
                return CaptureStatusPresentation(
                    status: .queued, headline: "Ready to scrobble", explanation: "The listening threshold has been reached.", progress: 1,
                    timestamp: evidence.capturedAt)
            case .ineligible(let reason):
                return CaptureStatusPresentation(
                    status: .excluded, headline: "This play will not scrobble", explanation: reason, timestamp: evidence.capturedAt)
            case .review(let reason):
                return CaptureStatusPresentation(
                    status: .needsAttention, headline: "This play needs review", explanation: reviewExplanation(reason), timestamp: evidence.capturedAt,
                    recoveryAction: .recheckNow)
            }
        }
    }

    /// Safe to call from every launch path. A background refresh can run before
    /// any window exists, so it cannot rely on the window having started Aura.
    func start() async {
        let task = startTask ?? Task { await performStart() }
        startTask = task
        // Keychain is locked until the first unlock after a restart. Let the
        // next launch path try again.
        if await !task.value { startTask = nil }
    }

    private func performStart() async -> Bool {
        if ProcessInfo.processInfo.arguments.contains("-AuraVisualDemo") {
            seedVisualDemo()
            hasLoadedAccount = true
            return true
        }
        let deviceID: UUID
        do {
            deviceID = try await keychain.stableDeviceID()
        } catch {
            hasLoadedAccount = true
            show(error)
            return false
        }
        let source = AppleMusicEvidenceSource(deviceID: deviceID); self.source = source
        let credentials = await storedLastFMCredentials()
        hasLastFMCredentials = credentials.isConfigured
        let lastFM = CompanionLastFMClient(credentials: credentials, keychain: keychain); self.lastFM = lastFM
        hasPendingLastFMAuthorization = await lastFM.hasPendingAuthorization()
        let cloud = CloudSubmissionCoordinator(
            containerIdentifier: configuration.cloudContainerIdentifier, deviceID: deviceID, localOnly: !configuration.isCloudConfigured
        ) { [keychain] in await keychain.value(for: .lastFMUsername) }
        self.cloud = cloud
        snapshot = await store.current(); lastFMUsername = await lastFM.username()
        if let stored = UserDefaults.standard.object(forKey: "companionReadinessAcknowledged") as? Bool {
            readinessAcknowledged = stored
        } else {
            readinessAcknowledged = lastFMUsername != nil
        }
        hasLoadedAccount = true
        do {
            try await cloud.prepare()
            cloudStatus = configuration.isCloudConfigured ? "Connected" : "Local only"
        } catch {
            cloudStatus = "Unavailable — using local queue"
            try? await store.log("cloud", "Cloud coordination unavailable during startup.")
        }
        await source.beginNotifications { [weak self] in Task { @MainActor in await self?.captureNow() } }
        guard lastFMUsername != nil else { return true }
        await refreshLastFMHistory()
        if musicAuthorization == .authorized {
            do { try await establishBaselineAndReconcile() } catch { try? await store.log("reconcile", "Startup reconciliation deferred.") }
        }
        scheduleBackgroundRefresh()
        await drainQueue()
        startPolling()
        return true
    }

    /// Saves listening progress before iOS suspends the app.
    func prepareForSuspension() async {
        let task = UIApplication.shared.beginBackgroundTask(withName: "Save listening progress")
        try? await store.flush()
        UIApplication.shared.endBackgroundTask(task)
    }

    func requestMusicAccess() async {
        guard let source else { return }; musicAuthorization = await source.requestAuthorization()
        if musicAuthorization == .authorized { do { try await establishBaselineAndReconcile() } catch { show(error) } }
    }

    func captureNow() async {
        guard musicAuthorization == .authorized, let source, let evidence = await source.currentEvidence() else {
            if nowPlaying != nil { nowPlaying = nil }
            return
        }
        // Nothing was heard since the last look, for example while paused.
        if let nowPlaying, nowPlaying.originalMetadata == evidence.originalMetadata, nowPlaying.observedPlayTime == evidence.observedPlayTime,
            captureIssue == nil
        {
            return
        }
        nowPlaying = evidence
        do {
            let listen = try await store.ingest(evidence)
            if lastCaptured.map({ $0 != (listen.id, listen.state) }) ?? true {
                lastCaptured = (listen.id, listen.state)
                try await store.log("capture", "Observed \(evidence.sourceTrackID ?? "metadata-only") as \(listen.state.rawValue).")
                await reload()
            }
            if lastNowPlayingID != listen.id, !snapshot.privateMode, !needsLastFMReconnection, lastFMUsername != nil {
                lastNowPlayingID = listen.id
                try? await lastFM?.updateNowPlaying(listen.canonicalMetadata)
            }
            if listen.state == .queued { await submit(listen) }
            if captureIssue != nil { captureIssue = nil }
        } catch {
            let issue = friendlyDescription(for: error)
            guard captureIssue != issue else { return }
            captureIssue = issue
            try? await store.log("capture", "Passive capture deferred: \(String(describing: type(of: error))).")
        }
    }

    func reconcile(reportErrors: Bool = true) async {
        do {
            try await establishBaselineAndReconcile()
            captureIssue = nil
        } catch {
            captureIssue = friendlyDescription(for: error)
            try? await store.log("reconcile", "Passive reconciliation deferred: \(String(describing: type(of: error))).")
            if reportErrors { show(error) }
        }
    }

    func approve(_ listen: CanonicalListen, refreshHistory: Bool = true) async {
        submissionNotBefore.removeValue(forKey: listen.id)
        do {
            try await store.setState(.queued, for: listen.id); await reload();
            if let updated = history.first(where: { $0.id == listen.id }) {
                await submit(updated, refreshHistory: refreshHistory, isRequested: true)
            }
        } catch { show(error) }
    }
    func dismiss(_ listen: CanonicalListen) async { do { try await store.setState(.dismissed, for: listen.id); await reload() } catch { show(error) } }
    func approveAll() async { for item in uncertainItems where item.canonicalMetadata.startedAt != nil { await approve(item) } }
    func approveHistoricalImports(ids: Set<String>) async {
        for item in historicalImportItems where ids.contains(item.id) {
            await approve(item, refreshHistory: false)
        }
        await refreshLastFMHistory(latestOnly: true)
    }
    func dismissAll() async { for item in uncertainItems { await dismiss(item) } }
    func saveCorrection(id: String, title: String, artist: String, album: String?) async -> Bool {
        do {
            try await store.correct(id: id, title: title, artist: artist, album: album); await reload(); presentedEditor = nil
            return true
        } catch { return false }
    }

    func setPrivateMode(_ enabled: Bool) async {
        let date = Date()
        do {
            // Going private must never wait for the network. Leaving Private
            // Mode does, so the other devices cannot be left more private.
            if enabled {
                try await store.setPrivateMode(true, effectiveAt: date)
                await reload()
                do { try await cloud?.setPrivateMode(true, effectiveAt: date) } catch {
                    statusMessage = "Private Mode is on for this iPhone. Aura could not reach iCloud to tell your other devices."
                }
            } else {
                try await cloud?.setPrivateMode(false, effectiveAt: date)
                try await store.setPrivateMode(false, effectiveAt: date)
                await reload()
            }
        } catch { show(error) }
    }

    func connectLastFM() async {
        guard let lastFM else { return }
        do {
            let url = try await lastFM.authorizationURL()
            hasPendingLastFMAuthorization = true
            await UIApplication.shared.open(url)
        } catch { show(error) }
    }

    func handleLastFMCallback(_ url: URL) async {
        guard let lastFM else { return }
        do {
            try await lastFM.acceptCallback(url)
            hasPendingLastFMAuthorization = true
            await finishLastFMConnection()
        } catch { show(error) }
    }

    func saveLastFMCredentials(apiKey: String, sharedSecret: String) async -> Bool {
        let credentials = CompanionLastFMCredentials(
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            sharedSecret: sharedSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard credentials.isConfigured else {
            statusMessage = "Enter both the Last.fm API key and shared secret."
            return false
        }
        do {
            try await keychain.set(credentials.apiKey, for: .lastFMAPIKey)
            try await keychain.set(credentials.sharedSecret, for: .lastFMSharedSecret)
            await lastFM?.updateCredentials(credentials)
            hasLastFMCredentials = true
            clearSubmissionHold()
            return true
        } catch {
            show(error)
            return false
        }
    }

    func clearLastFMCredentials() async {
        do {
            await disconnectLastFM()
            try await keychain.set(nil, for: .lastFMAPIKey)
            try await keychain.set(nil, for: .lastFMSharedSecret)
            await lastFM?.updateCredentials(.init(apiKey: "", sharedSecret: ""))
            hasLastFMCredentials = false
        } catch { show(error) }
    }

    func finishLastFMConnection() async {
        do {
            lastFMUsername = try await lastFM?.completeAuthorization()
            hasPendingLastFMAuthorization = false
            clearSubmissionHold()
            statusMessage = "Connected to Last.fm."
            await refreshLastFMHistory()
            if musicAuthorization == .authorized { try await establishBaselineAndReconcile() }
            scheduleBackgroundRefresh()
            await drainQueue()
            startPolling()
        } catch { show(error) }
    }
    private func clearSubmissionHold() {
        needsLastFMReconnection = false
        submissionIssue = nil
        queueNotBefore = .distantPast
        submissionNotBefore = [:]
    }
    /// `latestOnly` asks for one page instead of ten and keeps the older plays
    /// already loaded, unless there is a gap between the two.
    func refreshLastFMHistory(latestOnly: Bool = false) async {
        guard let username = lastFMUsername, let lastFM, !isLoadingLastFMHistory else { return }
        isLoadingLastFMHistory = true
        defer { isLoadingLastFMHistory = false }
        do {
            let latest = latestOnly && !lastFMTracks.isEmpty ? try await lastFM.recentTracks(username: username, maxPages: 1) : []
            if let merged = Self.merge(latest: latest, into: lastFMTracks) {
                lastFMTracks = merged
            } else {
                lastFMTracks = try await lastFM.recentTracks(username: username)
            }
            guard lastFMUsername == username else { lastFMTracks = []; return }
            await settleUnansweredSubmissions()
        } catch {
            if lastFMTracks.isEmpty { show(error) }
        }
    }
    /// Joins a fresh first page to the plays already loaded. Returns nil when
    /// the page does not reach them, because plays in between would be missing.
    static func merge(latest: [CompanionLastFMTrack], into loaded: [CompanionLastFMTrack]) -> [CompanionLastFMTrack]? {
        guard let oldestLatest = latest.compactMap(\.playedAt).min(),
            let newestLoaded = loaded.compactMap(\.playedAt).max(), oldestLatest <= newestLoaded
        else { return nil }
        return latest + loaded.filter { ($0.playedAt ?? .distantFuture) < oldestLatest }
    }

    private func settleUnansweredSubmissions() async {
        for listen in snapshot.listens where listen.state == .submitting && !submissionsInFlight.contains(listen.id) {
            switch SubmissionReconciliation.outcome(for: listen, tracks: lastFMTracks) {
            case .submitted(let date): try? await store.setState(.submitted, for: listen.id, submittedAt: date)
            case .missing: try? await store.requireReview(.unconfirmedSubmission, for: listen.id)
            case .unknown: continue
            }
        }
        await reload()
    }
    func disconnectLastFM() async {
        do {
            try await lastFM?.disconnect(); lastFMUsername = nil; hasPendingLastFMAuthorization = false
            pollTask?.cancel(); pollTask = nil
            clearSubmissionHold()
            lastFMTracks = []
            readinessAcknowledged = false
            UserDefaults.standard.set(false, forKey: "companionReadinessAcknowledged")
        } catch { show(error) }
    }
    func exportDiagnostics() async { do { diagnosticsURL = try await store.diagnosticsExport() } catch { show(error) } }

    func importAvailableAppleMusicHistory() async {
        guard !isImportingAppleMusicHistory else { return }
        if musicAuthorization != .authorized {
            await requestMusicAccess()
            guard musicAuthorization == .authorized else { return }
        }
        guard let source else { return }
        isImportingAppleMusicHistory = true
        defer { isImportingAppleMusicHistory = false }
        do {
            let existingIDs = Set(snapshot.listens.map(\.id))
            let result = try await source.reconcile(since: .init(lastCheckedAt: .distantPast))
            try await store.ingest(result.evidence)
            try await store.setCursor(result.cursor)
            await source.confirmReconciled()
            await reload()
            await refreshLastFMHistory()
            let remoteDuplicates = historicalImportItems.filter(isLikelyOnLastFM)
            try await store.setState(.dismissed, for: Set(remoteDuplicates.map(\.id)))
            await reload()
            lastAppleMusicImportCount = Set(historicalImportItems.map(\.id)).subtracting(existingIDs).count
            try await store.log("history-import", "Found \(result.evidence.count) MusicKit history candidates.")
        } catch {
            let failure = error as NSError
            Self.logger.error(
                "Apple Music history import failed: domain=\(failure.domain, privacy: .public) code=\(failure.code) description=\(failure.localizedDescription, privacy: .public)"
            )
            captureIssue = friendlyDescription(for: error)
            show(error)
        }
    }

    func completeReadiness() {
        readinessAcknowledged = true
        UserDefaults.standard.set(true, forKey: "companionReadinessAcknowledged")
    }

    func performCaptureRecovery(_ action: CaptureStatusPresentation.RecoveryAction) async {
        switch action {
        case .grantPlaybackPermission:
            await requestMusicAccess()
        case .reconnectLastFM:
            await connectLastFM()
        case .retryQueue:
            await drainQueue(isRequested: true)
        case .disablePrivateMode:
            await setPrivateMode(false)
        case .recheckNow:
            await reconcile()
        case .openSettings:
            // Nothing in-app to open: the states that offer this are resolved in
            // iOS Settings, so the button is only shown when it can lead there.
            if let url = URL(string: UIApplication.openSettingsURLString) {
                await UIApplication.shared.open(url)
            }
        }
    }

    func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: "fm.aura.companion.refresh")
        request.earliestBeginDate = Date().addingTimeInterval(15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func establishBaselineAndReconcile() async throws {
        guard let source else { return }
        if snapshot.baseline == nil { try await store.establishBaselineIfNeeded(try await source.establishBaseline()) }
        await reload(); let cursor = snapshot.cursor ?? .init(lastCheckedAt: snapshot.baseline?.establishedAt ?? .now)
        let result = try await source.reconcile(since: cursor)
        try await store.ingest(result.evidence)
        try await store.setCursor(result.cursor); await source.confirmReconciled();
        try await store.log("reconcile", "Processed \(result.evidence.count) recently played candidates.")
        await reload()
        scheduleBackgroundRefresh()
        await drainQueue()
    }

    /// Sends waiting plays. Only a person's own request reports problems in an
    /// alert; the rest are explained by the capture status.
    private func drainQueue(isRequested: Bool = false) async {
        lastDrain = .now
        await reload()
        if isRequested { queueNotBefore = .distantPast }
        var hasSubmitted = false
        for listen in snapshot.listens where listen.state == .queued {
            if await submit(listen, refreshHistory: false, isRequested: isRequested) { hasSubmitted = true }
            if queueNotBefore > .now { break }
        }
        if hasSubmitted { await refreshLastFMHistory(latestOnly: true) }
    }

    /// Returns true when Last.fm accepted the play.
    @discardableResult
    private func submit(_ listen: CanonicalListen, refreshHistory: Bool = true, isRequested: Bool = false) async -> Bool {
        guard !snapshot.privateMode, lastFMUsername != nil, let cloud, let lastFM else { return false }
        if !isRequested {
            if queueNotBefore > .now || needsLastFMReconnection { return false }
            if let notBefore = submissionNotBefore[listen.id], notBefore > .now { return false }
        }
        let id = listen.id
        guard submissionsInFlight.insert(id).inserted else { return false }
        defer { submissionsInFlight.remove(id) }
        // Capture and queue drains can resume with stale values after any await.
        let current = await store.current()
        let matches = current.listens.filter { $0.id == id }
        guard !current.privateMode, matches.count == 1, let listen = matches.first, listen.state == .queued else { return false }
        var isAccepted = false
        do {
            // Set before the request so that a failure of any kind waits.
            submissionNotBefore[id] = Date().addingTimeInterval(60)
            let lease = try await cloud.acquireLease(for: listen); try await store.setState(.submitting, for: listen.id)
            do {
                try await lastFM.scrobble(listen.canonicalMetadata, expectedUsername: lease.accountUsername); let date = Date()
                submissionNotBefore.removeValue(forKey: listen.id)
                isAccepted = true
                submissionIssue = nil
                needsLastFMReconnection = false
                // Acceptance must never fall through the retry path if saving
                // the cloud receipt fails. A stale cloud lease remains uncertain.
                do {
                    try await store.setState(.submitted, for: listen.id, submittedAt: date)
                    try await cloud.complete(lease, result: .accepted(date))
                } catch { report(error, isRequested: isRequested) }
                if refreshHistory { await refreshLastFMHistory(latestOnly: true) }
            } catch let rejection as CompanionLastFMError where rejection.isTerminal {
                // Retrying cannot change the outcome, so the play stops here with
                // the reason attached instead of cycling through the queue forever.
                submissionNotBefore.removeValue(forKey: listen.id)
                try? await cloud.complete(lease, result: .rejected(rejection.localizedDescription))
                try await store.setState(.failed, for: listen.id, failureReason: rejection.localizedDescription)
                throw rejection
            } catch {
                let delay = (error as? CompanionLastFMError)?.retryDelay ?? 30
                submissionNotBefore[listen.id] = Date().addingTimeInterval(delay)
                if Self.holdsWholeQueue(error) { queueNotBefore = Date().addingTimeInterval(delay) }
                if (error as? CompanionLastFMError)?.needsReconnection == true { needsLastFMReconnection = true }
                // Only definite refusals and connection-establishment failures
                // can release the lease; timeouts/lost responses remain uncertain.
                let safeToRetry = CompanionSubmissionRetryPolicy.isSafeToRetry(error)
                if safeToRetry {
                    try? await cloud.complete(lease, result: .deferred("Last.fm deferred this submission."))
                    try await store.setState(.queued, for: listen.id)
                }
                // Otherwise keep the durable local .submitting state too,
                // including local-only builds, until the outcome is reconciled.
                throw error
            }
            await reload()
        } catch CloudCoordinationError.alreadySubmitted(let date) {
            submissionNotBefore.removeValue(forKey: listen.id)
            do { try await store.setState(.submitted, for: listen.id, submittedAt: date); await reload() } catch { show(error) }
        } catch {
            try? await store.log("submission", "Deferred \(listen.id): \(String(describing: type(of: error))).")
            await reload()
            report(error, isRequested: isRequested)
        }
        return isAccepted
    }

    /// Problems with the connection, the account or Last.fm itself affect every
    /// waiting play, so trying the next one straight away would only repeat them.
    static func holdsWholeQueue(_ error: any Error) -> Bool {
        if error is URLError { return true }
        return switch error as? CompanionLastFMError {
        case .retryLater, .account, .accountChanged, .configuration, .invalidResponse: true
        default: false
        }
    }

    private func report(_ error: any Error, isRequested: Bool) {
        if isRequested {
            show(error)
        } else if (error as? CompanionLastFMError)?.isTerminal != true {
            submissionIssue = friendlyDescription(for: error)
        }
    }

    private func startPolling() {
        pollTask?.cancel();
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.captureNow()
                if self.waitingCount > 0, Date.now.timeIntervalSince(self.lastDrain) > 30 { await self.drainQueue() }
                // The player announces song and play state changes, so a slower
                // check is enough when there is nothing to time.
                try? await Task.sleep(for: .seconds(self.nowPlaying == nil ? 5 : 1))
            }
        }
    }
    private func storedLastFMCredentials() async -> CompanionLastFMCredentials {
        let stored = CompanionLastFMCredentials(
            apiKey: await keychain.value(for: .lastFMAPIKey) ?? "",
            sharedSecret: await keychain.value(for: .lastFMSharedSecret) ?? ""
        )
        if stored.isConfigured { return stored }
        return .init(apiKey: configuration.apiKey, sharedSecret: configuration.sharedSecret)
    }
    private func reload() async { snapshot = await store.current() }

    private func seedVisualDemo() {
        let samples: [(String, String, String, TimeInterval)] = [
            ("Runaway", "Daniel Seavey", "Dancing In The Dark", 0),
            ("Confident (feat. Chance the Rapper)", "Justin Bieber", "Journals", -29 * 60),
            ("When Did You Get Hot?", "Sabrina Carpenter", "Man's Best Friend", -32 * 60),
            ("Bite Me", "Naomi Jon", "Villain of Your Dreams", -35 * 60),
            ("Eastside", "benny blanco, Halsey & Khalid", "Eastside", -38 * 60),
            ("Run the World (Girls)", "Beyoncé", "4", -42 * 60),
            ("MESSY", "Rhea Raj", "HUNTER", -44 * 60),
            ("Unholy", "Sam Smith & Kim Petras", "Gloria", -47 * 60),
            ("ALIEN SUPERSTAR", "Beyoncé", "RENAISSANCE", -2 * 60 * 60),
        ]
        lastFMUsername = "listener"
        readinessAcknowledged = true
        musicAuthorization = .authorized
        cloudStatus = "Local only"
        lastFMTracks = samples.enumerated().map { index, item in
            CompanionLastFMTrack(
                title: item.0,
                artist: item.1,
                album: item.2,
                artworkURL: nil,
                playedAt: index == 0 ? nil : Date().addingTimeInterval(item.3),
                isNowPlaying: index == 0
            )
        }
        // Populate completed periods only in the isolated visual demo so report navigation and charts can be inspected.
        for offset in [-1, 0] {
            let interval = ListeningRange.week.interval(offset: offset)
            for day in 0..<7 {
                for play in 0..<(day % 3 + 1) {
                    let item = samples[(day + play) % samples.count]
                    let date = Calendar.current.date(byAdding: .day, value: day, to: interval.start)!
                        .addingTimeInterval(Double(12 * 3600 + play * 240))
                    lastFMTracks.append(
                        .init(
                            title: item.0, artist: item.1, album: item.2,
                            artworkURL: nil, playedAt: date, isNowPlaying: false))
                }
            }
        }
        lastFMTracks.sort { ($0.playedAt ?? .distantFuture) > ($1.playedAt ?? .distantFuture) }
        let candidates = samples.dropFirst(1).prefix(6).enumerated().map { index, item -> CanonicalListen in
            let metadata = ScrobbleMetadata(
                title: item.0,
                artist: item.1,
                album: item.2,
                duration: 210,
                startedAt: Date().addingTimeInterval(item.3 - Double(index) * 60)
            )
            return CanonicalListen(
                id: "visual-demo-\(index)",
                evidence: [],
                metadata: metadata,
                state: .review,
                reviewReason: .historicalImport
            )
        }
        snapshot = CompanionSnapshot(
            baseline: CaptureBaseline(),
            cursor: nil,
            listens: candidates,
            privateMode: false,
            privateModeEffectiveAt: nil,
            diagnostics: []
        )
    }
    private func show(_ error: Error) {
        statusMessage = friendlyDescription(for: error)
    }
    private func friendlyDescription(for error: Error) -> String {
        if let description = (error as? LocalizedError)?.errorDescription,
            !description.isEmpty, description != "Unknown error"
        {
            return description
        }
        let description = (error as NSError).localizedDescription
        if description == "Unknown error" || description == "The operation couldn’t be completed. (Swift.Error error 1.)" {
            return "Apple Music history is temporarily unavailable. Aura will retry automatically."
        }
        return description
    }

    func reviewExplanation(_ reason: ReviewReason?) -> String {
        switch reason {
        case .missingTimestamp: "A reliable play time was unavailable."
        case .missingDuration: "The track duration was unavailable."
        case .insufficientPlayTime: "Aura could not verify enough listening time."
        case .ambiguousDuplicate: "This play may duplicate another captured play."
        case .conflictingMetadata: "Music reported conflicting track details."
        case .beforeBaseline: "The play began before capture was established."
        case .historicalImport: "Apple Music reports this as recently played. Select it to scrobble it."
        case .unconfirmedSubmission: "Last.fm did not confirm this play and does not list it. Approve it to send it again."
        case .unrecognized: "This play was flagged by a newer version of Aura."
        case .none: "Aura needs confirmation before submitting this play."
        }
    }

    private static func durationText(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded(.up)))
        return seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s"
    }

    private func isLikelyOnLastFM(_ listen: CanonicalListen) -> Bool {
        guard let startedAt = listen.canonicalMetadata.startedAt else { return false }
        let title = listen.canonicalMetadata.title.presenceNormalized
        let artist = listen.canonicalMetadata.artist.presenceNormalized
        let tolerance = max(180, (listen.canonicalMetadata.duration ?? 0) + 120)
        return lastFMTracks.contains { track in
            guard !track.isNowPlaying, let playedAt = track.playedAt else { return false }
            return track.title.presenceNormalized == title
                && track.artist.presenceNormalized == artist
                && abs(playedAt.timeIntervalSince(startedAt)) <= tolerance
        }
    }
}
