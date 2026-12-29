import AppKit
import AuraCore
import Foundation
import Observation
import ServiceManagement
import SwiftData
import SwiftUI
import UserNotifications

@MainActor @Observable
final class AppModel {
    var snapshot = PlaybackSnapshot(track: nil, state: .stopped, position: 0, observedAt: .now, confidence: .high)
    var activeSession: PlaybackSession?
    var recentSessions: [PlaybackSession] = []
    var musicStatus: ServiceStatus = .connecting {
        didSet { if oldValue != musicStatus { recordHealth(playbackIntegrationID, musicStatus) } }
    }
    var discordStatus: ServiceStatus = .disabled {
        didSet { if oldValue != discordStatus { recordHealth(.discord, discordStatus) } }
    }
    var lastFMStatus: ServiceStatus = .disabled {
        didSet { if oldValue != lastFMStatus { recordHealth(.lastFM, lastFMStatus) } }
    }
    var ytmDesktopStatus: ServiceStatus = .disabled {
        didSet { if oldValue != ytmDesktopStatus { recordHealth(.youtubeMusic, ytmDesktopStatus) } }
    }
    var providerStatuses = Dictionary(
        uniqueKeysWithValues: PlaybackProviderID.allCases.map { ($0, ServiceStatus.connecting) }
    )
    var playbackPollMetrics = PlaybackPollMetrics(totalDuration: 0, providerDurations: [:])
    var persistenceIssue: String?
    var usingTemporaryStore = false
    var persistenceRecoveryStatus = ""
    var historyRecovery: HistoryRecoveryState = .idle
    var diagnosticCopyStatus = ""
    var verificationExportStatus = ""
    var onboardingPresented: Bool
    var selectedSection: DashboardSection = .nowPlaying
    var commandPalettePresented = false
    var selectedSettingsCategory: SettingsCategory = .general
    var credentialDraft = CredentialDraft()
    var lastFMUsername = "" {
        didSet {
            guard !oldValue.isEmpty, !LastFMAccount.isSame(oldValue, lastFMUsername) else { return }
            earlierAccounts.append((oldValue, clock.now))
        }
    }
    /// Accounts used earlier while Aura has been running, and when each one ended.
    @ObservationIgnored private var earlierAccounts: [(name: String, until: Date)] = []
    /// The account in use when each play now under way was first seen.
    @ObservationIgnored private var sessionOwners: [UUID: String] = [:]
    var hasStoredLastFMCredentials = false
    var artworkData: Data?
    var artworkImage: NSImage?
    var artworkLoadState: ArtworkLoadState = .idle
    var discordArtworkURL: URL?
    var demoModeEnabled = false
    var lastFMRemoteTracks: [LastFMRemoteTrack] = []
    var lastFMRemoteTracksUpdatedAt: Date?
    var lastFMRemoteTracksError: String?
    var lastFMHistoryNeedsPro = false
    var lastFMApproval = LastFMApproval.idle
    @ObservationIgnored private var approvalTask: Task<Void, Never>?
    /// Counts sign-ins and sign-outs. An answer to a request made before the latest
    /// one is about somebody else and is dropped.
    @ObservationIgnored private var accountGeneration = 0
    @ObservationIgnored private var nowPlayingTask: Task<Void, Never>?
    /// Counts clears, so a checkpoint read before one is not written after it.
    @ObservationIgnored private var historyClears = 0
    /// Brings the dashboard forward, opening a window if none is left.
    @ObservationIgnored var openDashboard: () -> Void = { NSApp?.activate() }
    var lastFMRemoteTracksLoading = false
    let preferences: Preferences

    /// The newest reading, updated on every poll. `snapshot` and `activeSession`
    /// change only when a view would look different, so windows are not redrawn
    /// once per poll. Progress bars advance on their own between changes.
    @ObservationIgnored private var latestSnapshot = PlaybackSnapshot(track: nil, state: .stopped, position: 0, observedAt: .now, confidence: .high)
    @ObservationIgnored private var latestSession: PlaybackSession?
    @ObservationIgnored private var stoppedArtworkData: Data?
    @ObservationIgnored private var metricsPublishedAt = Date.distantPast
    @ObservationIgnored let store: PersistenceStore
    @ObservationIgnored private let clock: any AppClock
    @ObservationIgnored private let credentials: CredentialStore
    @ObservationIgnored private let monitor: PlaybackMonitor
    @ObservationIgnored private let tracker = PlaybackSessionTracker()
    @ObservationIgnored private let artwork: ArtworkService
    @ObservationIgnored private let notifications: NotificationCoordinator
    @ObservationIgnored private lazy var discord = DiscordPresenceClient(applicationID: preferences.discordApplicationID)
    @ObservationIgnored private let lastFM: LastFMClient
    @ObservationIgnored private let ytmDesktop = YTMDesktopClient()
    @ObservationIgnored private lazy var queue = ScrobbleQueue(store: store, client: lastFM, clock: clock)
    @ObservationIgnored private var monitoringTask: Task<Void, Never>?
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private var privacyTask: Task<Void, Never>?
    @ObservationIgnored private var pendingScrobbleSessionIDs: Set<UUID> = []
    /// Why a play that passed the threshold was not approved for Last.fm.
    @ObservationIgnored private var heldScrobbles: [UUID: ScrobbleNote] = [:]
    @ObservationIgnored private var sectionObserver: NSObjectProtocol?
    @ObservationIgnored private var privateModeIntentObserver: NSObjectProtocol?
    @ObservationIgnored private var shutdownTask: Task<Void, Never>?
    @ObservationIgnored private let checkpoints: SessionCheckpointStore?
    @ObservationIgnored private var lastCheckpointAt = Date.distantPast
    @ObservationIgnored private var maintenanceTask: Task<Void, Never>?
    @ObservationIgnored private var discordTask: Task<Void, Never>?
    @ObservationIgnored private var discordNeedsUpdate = false
    @ObservationIgnored private var started = false

    init(
        store: PersistenceStore,
        preferences: Preferences = .shared,
        notifications: NotificationCoordinator = NotificationCoordinator(),
        clock: any AppClock = SystemAppClock(),
        launchInDemoMode: Bool = false,
        playbackMonitor: PlaybackMonitor? = nil,
        artworkService: ArtworkService? = nil,
        credentials: CredentialStore = CredentialStore(),
        lastFMSession: URLSession = .shared
    ) {
        self.store = store
        self.credentials = credentials
        self.lastFM = LastFMClient(credentials: credentials, session: lastFMSession, clock: clock)
        self.checkpoints = store.storeURL.map(SessionCheckpointStore.init(storeURL:))
        self.preferences = preferences
        self.notifications = notifications
        self.clock = clock
        self.monitor = playbackMonitor ?? PlaybackMonitor(credentials: credentials, clock: clock)
        self.artwork = artworkService ?? ArtworkService(clock: clock)
        demoModeEnabled = launchInDemoMode
        onboardingPresented = launchInDemoMode ? false : !preferences.onboardingComplete
        discordStatus = preferences.discordEnabled ? .inactive : .disabled
        lastFMStatus = preferences.lastFMEnabled ? .connecting : .disabled
        schedulePrivacyExpiration()
        sectionObserver = NotificationCenter.default.addObserver(
            forName: .auraOpenSection,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let name = notification.userInfo?["section"] as? String,
                let section = DashboardSection(rawValue: name)
            else { return }
            Task { @MainActor in
                self?.navigate(to: section)
                self?.openDashboard()
            }
        }
        privateModeIntentObserver = NotificationCenter.default.addObserver(
            forName: .auraPrivateModeIntent,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let rawAction = notification.userInfo?["action"] as? String,
                let action = PrivateModeIntentAction(rawValue: rawAction)
            else { return }
            Task { @MainActor in
                switch action {
                case .start: self?.setPrivate(until: nil)
                case .end: self?.endPrivateMode()
                }
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        queue.onStuck = { [weak self] title in
            Task { @MainActor in
                await self?.notifications.notifyOnce(
                    key: "queue-stuck",
                    title: "Scrobble still queued",
                    body: "\(title) could not be submitted after several attempts.",
                    section: .queue
                )
            }
        }
        queue.onSubmitted = { [weak self] duplicateKey in
            guard let self else { return }
            self.markSessionSubmitted(duplicateKey: duplicateKey)
            // The answer may arrive after Last.fm was turned off or disconnected.
            guard self.preferences.lastFMEnabled, !self.lastFMUsername.isEmpty else { return }
            if self.lastFMStatus != .connected { self.lastFMStatus = .connected }
        }
        queue.onConnectionIssue = { [weak self] error in
            guard let self, self.preferences.lastFMEnabled else { return }
            self.updateLastFMStatus(for: error)
        }
        queue.account = { [weak self] in self?.signedInAccount }
        queue.canSubmit = { [weak self] in
            guard let self else { return false }
            return self.started && !self.keepsPlaysOnlyInMemory && self.signedInAccount != nil
                && self.preferences.lastFMEnabled && self.allowsExternalPublishing
        }
        queue.onCapacity = { [weak self] message in
            Task { @MainActor in
                self?.persistenceIssue = message
                await self?.notifications.notifyOnce(
                    key: "queue-capacity", title: "Scrobble queue needs attention",
                    body: message, section: .queue
                )
            }
        }
        store.onError = { [weak self] error in self?.persistenceIssue = error.localizedDescription }
        store.rearmScrobblesAbandonedByAttemptLimit(now: clock.now)
        store.settleWaitingPlays()
        queue.start()
        monitoringTask = Task {
            // Plays are kept for the account they belong to, so know it first.
            await loadLastFMAccount()
            await restoreCheckpoint()
            await monitor.setEnabledProviders(preferences.enabledPlaybackProviders)
            await monitor.setProviderPriority(preferences.playbackProviderOrder)
            await monitor.setDemoModeEnabled(demoModeEnabled)
            let stream = await monitor.snapshots()
            for await update in stream {
                let value = update.playback
                if value.track == nil, value.confidence == .low, update.providerHealth.values.contains(.notResponding) {
                    // The player missed an answer. Keep showing its song until it
                    // answers again or the monitor gives up on it.
                    applyProviderHealth(update.providerHealth)
                    await handle(await tracker.ingest(value), finalizedArtworkData: artworkData)
                    continue
                }
                let changedTrack = latestSnapshot.track?.identity != value.track?.identity
                // The cover of whatever just ended, if anything did.
                let endedArtworkData = artworkData ?? stoppedArtworkData
                latestSnapshot = value
                if Self.looksDifferent(value, from: snapshot) { snapshot = value }
                WidgetSnapshotService.publish(value, isPrivate: isPrivate)
                if value.observedAt.timeIntervalSince(metricsPublishedAt) >= IntegrationPolicy.metricsPublishInterval {
                    metricsPublishedAt = value.observedAt
                    playbackPollMetrics = update.metrics
                }
                applyProviderHealth(update.providerHealth)
                if changedTrack {
                    artworkTask?.cancel()
                    // A stopped song is recorded a moment later, after a grace period.
                    stoppedArtworkData = value.track == nil ? endedArtworkData : nil
                    setArtworkData(nil)
                    artworkLoadState =
                        value.track == nil
                        ? .idle
                        : (demoModeEnabled ? .available(.generatedPlaceholder) : .loading)
                    discordArtworkURL = ArtworkService.directPublicArtworkURL(for: value.track)
                }
                let nextMusicStatus = aggregatePlaybackStatus(for: value)
                if musicStatus != nextMusicStatus { musicStatus = nextMusicStatus }
                await handle(
                    await tracker.ingest(value),
                    finalizedArtworkData: endedArtworkData, observedAt: value.observedAt
                )
                await saveCheckpointIfNeeded(force: changedTrack)
                // Publish the new metadata immediately. Artwork is allowed to arrive in a
                // second update so a catalog lookup never delays the song transition.
                updateDiscordSoon()
                if changedTrack, !demoModeEnabled {
                    artworkTask = Task { [weak self = self] in
                        await self?.updateArtwork(for: value.track)
                    }
                }
                await updateOperationalNotifications()
            }
        }
        Task {
            await loadCredentials(); await queue.process()
        }
        scheduleStorageMaintenance()
    }

    /// Whether a reading differs from what views already show or work out for
    /// themselves by advancing the position while playing.
    nonisolated static func looksDifferent(_ next: PlaybackSnapshot, from shown: PlaybackSnapshot) -> Bool {
        guard next.track == shown.track, next.state == shown.state, next.confidence == shown.confidence else { return true }
        guard next.track != nil else { return false }
        let elapsed = shown.state == .playing ? next.observedAt.timeIntervalSince(shown.observedAt) : 0
        return abs(next.position - (shown.position + elapsed)) > 1.5
    }

    private func show(_ session: PlaybackSession, force: Bool = false) {
        latestSession = session
        let isSameStep =
            activeSession.map {
                $0.id == session.id && $0.track == session.track && $0.eligibility == session.eligibility
                    && (session.eligibility != .listening || abs(session.accumulatedPlayTime - $0.accumulatedPlayTime) < 5)
            } ?? false
        if force || !isSameStep { activeSession = session }
    }

    /// Shrinks covers saved by earlier versions once, well after launch so it
    /// never competes with startup. A marker beside the store records completion.
    private func scheduleStorageMaintenance() {
        guard !store.isTemporary, let storeURL = store.storeURL else { return }
        let marker = storeURL.deletingLastPathComponent().appendingPathComponent(".history-artwork-compacted")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        maintenanceTask = Task { [store] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, await store.compactStoredArtwork() else { return }
            try? Data().write(to: marker, options: .atomic)
        }
    }

    /// Ends the play in progress and records it. Safe to call more than once.
    func shutdown() {
        guard started else { return }
        started = false
        monitoringTask?.cancel()
        artworkTask?.cancel()
        nowPlayingTask?.cancel()
        queue.stop()
        privacyTask?.cancel()
        maintenanceTask?.cancel()
        shutdownTask = Task {
            if let session = await tracker.shutdown(at: clock.now) {
                finalize(session, artworkData: artworkData)
            }
            if demoModeEnabled { store.clearDemoActivity() }
            await saveCheckpointIfNeeded(force: true)
            WidgetSnapshotService.publishStopped(isPrivate: isPrivate, at: clock.now)
            // An update still on its way must not land after the status is cleared.
            await discordTask?.value
            await discord.clear(); await monitor.stop()
        }
    }

    /// Waits for `shutdown()` to finish so quitting cannot cut it short.
    func finishShutdown() async {
        shutdown()
        await shutdownTask?.value
    }

    private func restoreCheckpoint() async {
        // Demo playback must not end, or be mistaken for, a real play.
        guard !demoModeEnabled, let saved = checkpoints?.load() else { return }
        pendingScrobbleSessionIDs.formUnion(saved.approvedSessionIDs)
        await tracker.restore(saved.tracker)
    }

    private func saveCheckpointIfNeeded(force: Bool) async {
        guard let checkpoints, !demoModeEnabled else { return }
        guard force || clock.now.timeIntervalSince(lastCheckpointAt) >= IntegrationPolicy.checkpointInterval else { return }
        lastCheckpointAt = clock.now
        let clears = historyClears
        guard var tracker = await tracker.checkpoint() else { checkpoints.remove(); return }
        if clears != historyClears { tracker.finished = [] }
        checkpoints.save(.init(tracker: tracker, approvedSessionIDs: pendingScrobbleSessionIDs))
    }

    var canControlPlayback: Bool {
        !demoModeEnabled && SystemPlaybackController.supports(snapshot.track?.platform)
    }

    func performPlaybackControl(_ command: PlaybackControlCommand) {
        guard canControlPlayback, let platform = snapshot.track?.platform else { return }
        control { await SystemPlaybackController.perform(command, platform: platform) }
    }

    func seekPlayback(to position: TimeInterval) {
        guard let platform = snapshot.track?.platform, canControlPlayback else { return }
        control { await SystemPlaybackController.seek(to: position, platform: platform) }
    }

    func adjustPlaybackVolume(by amount: Int) {
        guard let platform = snapshot.track?.platform, canControlPlayback else { return }
        control { await SystemPlaybackController.adjustVolume(by: amount, platform: platform) }
    }

    /// Sends a command to the player, then reads the result back immediately.
    private func control(_ command: @escaping @Sendable () async -> Bool) {
        Task { [monitor] in
            _ = await command()
            await monitor.requestPoll()
        }
    }

    func retryCurrentArtwork() {
        guard let track = snapshot.track else { return }
        artworkTask?.cancel()
        artworkTask = Task { [weak self = self] in
            guard let self else { return }
            self.artworkLoadState = .loading
            await self.artwork.invalidateArtwork(for: track.identity)
            await self.updateArtwork(for: track)
        }
    }

    func artworkCacheMetrics() async -> ArtworkCacheMetrics {
        await artwork.cacheMetrics
    }

    func setPrivate(until: Date?) {
        preferences.privateMode = true
        preferences.privateUntil = until
        nowPlayingTask?.cancel()
        schedulePrivacyExpiration()
        WidgetSnapshotService.publish(latestSnapshot, isPrivate: true)
        // Restart any cover search in progress so it stays on this Mac.
        if snapshot.track != nil, artworkLoadState == .loading { reloadArtwork() }
        Task { await discord.clear() }
    }

    func endPrivateMode() {
        privacyTask?.cancel()
        preferences.privateMode = false; preferences.privateUntil = nil
        WidgetSnapshotService.publish(latestSnapshot, isPrivate: false)
        findMissingArtwork()
        Task {
            await updateDiscord(); await updateOperationalNotifications()
            await queue.process()
        }
    }

    func saveCredentials() async {
        do {
            preferences.discordApplicationID = credentialDraft.discordApplicationID
            await discord.setApplicationID(credentialDraft.discordApplicationID)
            let key = credentialDraft.lastFMAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let secret = credentialDraft.lastFMSecret.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty { try await credentials.set(key, for: .lastFMAPIKey) }
            if !secret.isEmpty { try await credentials.set(secret, for: .lastFMSecret) }
            let storedKey = await credentials.value(for: .lastFMAPIKey)
            let storedSecret = await credentials.value(for: .lastFMSecret)
            hasStoredLastFMCredentials = storedKey?.isEmpty == false && storedSecret?.isEmpty == false
            queue.resume()
            store.log("security", "Credentials updated")
        } catch { store.log("security", error.localizedDescription) }
    }

    func beginLastFMAuthorization() async {
        await saveCredentials()
        do {
            NSWorkspace.shared.open(try await lastFM.beginAuthorization())
            lastFMStatus = .connecting
            waitForLastFMApproval()
        } catch is CancellationError {
            // Cancelled, disconnected, or started again meanwhile.
        } catch {
            lastFMApproval = .failed(error.localizedDescription)
            updateLastFMStatus(for: error)
        }
    }

    private func waitForLastFMApproval() {
        approvalTask?.cancel()
        lastFMApproval = .waiting
        approvalTask = Task { [weak self, lastFM] in
            do {
                let name = try await lastFM.waitForApproval()
                // Once the login is stored the account is signed in, even if someone
                // pressed Cancel a moment too late. `syncLastFMAccount` shows that.
                guard !Task.isCancelled else { return }
                // Bring Aura back from the browser to show that it worked.
                NSApp?.activate()
                await self?.finishLastFMAuthorization(as: name)
            } catch {
                guard !Task.isCancelled else { return }
                self?.lastFMApproval = .failed(error.localizedDescription)
                self?.showLastFMSignedOut()
            }
        }
    }

    func cancelLastFMAuthorization() {
        approvalTask?.cancel()
        lastFMApproval = .idle
        Task {
            do { try await lastFM.cancelAuthorization() } catch { lastFMApproval = .failed(Self.credentialFailure(error)) }
            await syncLastFMAccount()
        }
    }

    private func showLastFMSignedOut() {
        lastFMStatus = preferences.lastFMEnabled ? .authorizationExpired : .disabled
    }

    /// The account whose plays may be sent, once its name has been loaded.
    private var signedInAccount: String? { lastFMUsername.isEmpty ? nil : lastFMUsername }

    /// Remembers whose play this is, so it stays theirs even if another account signs
    /// in before it ends. Goes by when it was seen: the start time is worked out from
    /// the player's position, which a seek can move.
    private func rememberOwner(of session: PlaybackSession, seenAt date: Date) {
        guard sessionOwners[session.id] == nil else { return }
        sessionOwners[session.id] = earlierAccounts.first { date <= $0.until }?.name ?? signedInAccount
    }

    /// No disk to save to. Nothing is sent then, as no record of it would last.
    private var keepsPlaysOnlyInMemory: Bool { usingTemporaryStore && store.isInMemory }

    private func loadLastFMAccount() async {
        lastFMUsername = await credentials.value(for: .lastFMUsername) ?? ""
    }

    /// Shows whatever login is really stored after something was cancelled.
    private func syncLastFMAccount() async {
        let previous = lastFMUsername
        let isSignedIn = await credentials.value(for: .lastFMSessionKey)?.isEmpty == false
        await loadLastFMAccount()
        if !LastFMAccount.isSame(previous, lastFMUsername) { forgetAccountState() }
        guard preferences.lastFMEnabled, lastFMApproval != .waiting else { return }
        let isUsable = isSignedIn && !lastFMUsername.isEmpty && !queue.isWaitingForAccount
        lastFMStatus = isUsable ? .connected : .authorizationExpired
    }

    private static func credentialFailure(_ error: any Error) -> String {
        "Aura couldn’t change its saved Last.fm sign-in. \(Redactor.redact(error.localizedDescription))"
    }

    /// Drops everything learned from the previous login, including answers still on
    /// their way.
    private func forgetAccountState() {
        accountGeneration += 1
        nowPlayingTask?.cancel()
        lastFMRemoteTracks = []
        lastFMRemoteTracksUpdatedAt = nil
        lastFMRemoteTracksError = nil
        lastFMRemoteTracksLoading = false
        lastFMHistoryNeedsPro = false
    }

    func finishLastFMAuthorization(as name: String) async {
        forgetAccountState()
        lastFMUsername = name
        lastFMApproval = .idle
        preferences.lastFMEnabled = true
        lastFMStatus = .connected
        queue.resume()
        queue.start()
        await queue.process()
        await refreshLastFMRemoteHistory()
    }

    func disconnectLastFM() async {
        approvalTask?.cancel()
        lastFMApproval = .idle
        preferences.lastFMEnabled = false
        lastFMStatus = .disabled
        forgetAccountState()
        do {
            try await lastFM.signOut()
            lastFMUsername = ""
            store.log("lastfm", "Account disconnected")
        } catch {
            // The login is still on this Mac. Keep showing the account, so it can be
            // disconnected again, rather than claiming it is gone.
            lastFMApproval = .failed(Self.credentialFailure(error))
            store.log("lastfm", error.localizedDescription)
        }
    }

    /// Plays waiting for an account other than the one signed in, by owner.
    /// `nil` is for plays with no recorded owner.
    func heldScrobbleOwners(in records: [ScrobbleRecord]) -> [HeldPlays] {
        guard let account = signedInAccount else { return [] }
        let held = records.filter { $0.state != .submitted && !$0.belongs(to: account) }
        return Dictionary(grouping: held) { $0.account?.lowercased() }
            .map {
                HeldPlays(
                    owner: $0.value.first?.account, count: $0.value.count, account: account,
                    recordIDs: Set($0.value.map(\.id)), generation: store.generation)
            }
            .sorted { ($0.owner ?? "") < ($1.owner ?? "") }
    }

    /// Sends another owner's waiting plays to the signed-in account. Only the person
    /// can decide this, so nothing calls it on its own.
    /// Only the plays and the account that were shown count as confirmed.
    func sendHeldScrobbles(_ plays: HeldPlays) async {
        // A play already being sent for its first owner settles before the rest move.
        await queue.whileSuspended {
            guard let account = signedInAccount, LastFMAccount.isSame(account, plays.account),
                plays.generation == store.generation
            else { return }
            store.reassignScrobbles(from: plays.owner, to: account, only: plays.recordIDs, now: clock.now)
        }
        Task { await queue.process() }
    }

    /// Loads recent scrobbles from the connected Last.fm account so Listening History
    /// can show listens recorded on phones and other devices.
    func refreshLastFMRemoteHistory(force: Bool = false) async {
        guard preferences.lastFMEnabled, !lastFMUsername.isEmpty else {
            lastFMRemoteTracks = []
            lastFMRemoteTracksError = nil
            lastFMRemoteTracksLoading = false
            return
        }
        if lastFMRemoteTracksLoading { return }
        if !force,
            let updatedAt = lastFMRemoteTracksUpdatedAt,
            clock.now.timeIntervalSince(updatedAt) < 45
        {
            return
        }
        lastFMRemoteTracksLoading = true
        let generation = accountGeneration
        // After a sign-out or another sign-in, these belong to the wrong account.
        var isCurrent: Bool { generation == accountGeneration && preferences.lastFMEnabled }
        defer { if generation == accountGeneration { lastFMRemoteTracksLoading = false } }
        do {
            let tracks = try await lastFM.recentTracks(limit: 80)
            guard isCurrent else { return }
            lastFMRemoteTracks = tracks
            lastFMRemoteTracksUpdatedAt = clock.now
            lastFMRemoteTracksError = nil
            lastFMHistoryNeedsPro = false
            // Reading public history works without a valid login, so it cannot
            // clear a refused one.
            if lastFMStatus != .connected, !queue.isWaitingForAccount { lastFMStatus = .connected }
        } catch {
            guard isCurrent else { return }
            let failure = error as? LastFMError
            lastFMRemoteTracksError = error.localizedDescription
            lastFMHistoryNeedsPro = failure?.requiresProSubscription == true
            // Failing to read history says nothing about scrobbling unless the
            // account or the connection is the cause.
            if !lastFMHistoryNeedsPro, failure?.isAccountIssue == true || failure?.isConnectionIssue == true {
                updateLastFMStatus(for: error)
            }
        }
    }

    func connectYTMDesktop() async {
        ytmDesktopStatus = .connecting
        do {
            let token = try await ytmDesktop.authorize()
            try await credentials.set(token, for: .ytmDesktopToken)
            ytmDesktopStatus = .connected
            store.log("youtube-music", "YTMDesktop connected")
        } catch {
            ytmDesktopStatus = .failed(error.localizedDescription)
            store.log("youtube-music", error.localizedDescription)
        }
    }

    func disconnectYTMDesktop() async {
        try? await credentials.remove(.ytmDesktopToken)
        ytmDesktopStatus = .disabled
        store.log("youtube-music", "YTMDesktop disconnected")
    }

    func completeOnboarding() {
        preferences.onboardingComplete = true
        onboardingPresented = false
        if preferences.privateMode { endPrivateMode() }
    }

    func requestNotifications() async {
        _ = await notifications.requestAuthorization()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { store.log("login", error.localizedDescription) }
        syncLaunchAtLogin()
    }

    /// Shows what macOS will really do at login. The person can change it in
    /// System Settings, and registering can fail.
    func syncLaunchAtLogin() {
        let isOn = [.enabled, .requiresApproval].contains(SMAppService.mainApp.status)
        if preferences.launchAtLogin != isOn { preferences.launchAtLogin = isOn }
    }

    var queueHold: QueueHold? {
        QueueHold.current(isPrivate: isPrivate, lastFMEnabled: preferences.lastFMEnabled, status: lastFMStatus)
    }

    private func loadCredentials() async {
        credentialDraft.discordApplicationID = preferences.discordApplicationID
        credentialDraft.lastFMAPIKey = await credentials.value(for: .lastFMAPIKey) ?? ""
        let storedSecret = await credentials.value(for: .lastFMSecret)
        hasStoredLastFMCredentials = !credentialDraft.lastFMAPIKey.isEmpty && storedSecret?.isEmpty == false
        await loadLastFMAccount()
        if !preferences.discordEnabled || (credentialDraft.discordApplicationID.isEmpty && !ReleaseConfiguration.hasDiscordConfiguration) {
            discordStatus = .disabled
        } else {
            discordStatus = await discord.probeAvailability() ? .inactive : .offline
        }
        lastFMStatus = preferences.lastFMEnabled ? (lastFMUsername.isEmpty ? .authorizationExpired : .connected) : .disabled
        ytmDesktopStatus = await credentials.value(for: .ytmDesktopToken) == nil ? .disabled : .connected
    }

    func handle(
        _ events: [PlaybackSessionTracker.Event],
        finalizedArtworkData: Data?,
        observedAt: Date? = nil
    ) async {
        for event in events {
            switch event {
            case .started(let session), .updated(let session), .eligible(let session):
                rememberOwner(of: session, seenAt: observedAt ?? clock.now)
            case .finalized, .none: break
            }
            switch event {
            case .started(let session):
                show(session, force: true)
                if preferences.lastFMEnabled && preferences.sendNowPlaying && allowsExternalPublishing
                    && scrobbleExclusionReason(for: session.track) == nil
                {
                    sendNowPlaying(session)
                }
            case .updated(let session): show(session)
            // Reaching Last.fm's eligibility threshold marks the listen as ready, but
            // submitting while the same track is still "now playing" makes Last.fm
            // render duplicate rows. Submit once playback actually finishes instead.
            case .eligible(let session):
                show(session, force: true)
                if let note = scrobbleHold(for: session.track) {
                    heldScrobbles[session.id] = note
                } else {
                    pendingScrobbleSessionIDs.insert(session.id)
                }
            case .finalized(let session): finalize(session, artworkData: finalizedArtworkData)
            case .none: break
            }
        }
    }

    private func sendNowPlaying(_ session: PlaybackSession) {
        // Only the newest song is worth announcing.
        nowPlayingTask?.cancel()
        let refusals = queue.accountRefusals
        let generation = accountGeneration
        nowPlayingTask = Task { [weak self, lastFM] in
            do {
                try await lastFM.updateNowPlaying(session) { [weak self] in
                    guard let self else { return false }
                    return generation == self.accountGeneration && self.latestSession?.id == session.id
                        && self.preferences.lastFMEnabled && self.preferences.sendNowPlaying && self.allowsExternalPublishing
                        && self.scrobbleExclusionReason(for: session.track) == nil
                }
                guard let self, generation == self.accountGeneration, refusals == self.queue.accountRefusals,
                    self.preferences.lastFMEnabled
                else { return }
                self.lastFMStatus = .connected
                self.queue.accountWasAccepted()
            } catch {
                guard let self, !Task.isCancelled, !(error is CancellationError), generation == self.accountGeneration,
                    self.preferences.lastFMEnabled
                else { return }
                self.updateLastFMStatus(for: error)
            }
        }
    }

    private func finalize(_ session: PlaybackSession, artworkData: Data?) {
        let wasApprovedAtEligibility = pendingScrobbleSessionIDs.remove(session.id) != nil
        let heldNote = heldScrobbles.removeValue(forKey: session.id)
        let owner = sessionOwners.removeValue(forKey: session.id)
        var session = session
        var admitted: QueueAdmission?
        session.scrobbleNote = session.unscrobbledNote
        if session.outcome == .played, let note = scrobbleHold(for: session.track) {
            session.scrobbleNote = note
        } else if session.outcome == .played, !wasApprovedAtEligibility {
            session.scrobbleNote = heldNote ?? .heldWhenItQualified
        } else if session.outcome == .played, keepsPlaysOnlyInMemory {
            session.scrobbleNote = .notSaved
        } else if session.outcome == .played {
            // Saved below, together with the play's row in History.
            let admission = queue.admit(session, for: owner)
            switch admission {
            case .accepted, .warning:
                // Distinguish a play that entered the scrobble queue from one
                // that stayed local. A rejected admission must remain `.played`
                // because there is no durable record available to retry.
                session.outcome = .queued
                admitted = admission
            case .notSaved:
                session.scrobbleNote = .notSaved
            case .rejected:
                session.scrobbleNote = .queueFull
            case .duplicate:
                break
            }
        }
        activeSession = nil
        latestSession = nil
        // A song that was only ever seen paused was never played.
        guard session.outcome != .interrupted || session.accumulatedPlayTime > 0 else { return }
        let isDemoSession = DemoPlaybackSequence.contains(
            persistentID: session.track.identity.persistentID
        )
        guard !isDemoSession || demoModeEnabled else { return }
        // As a song ends, Music can show it back at the start for a moment before
        // moving on. That is not a second play.
        if session.accumulatedPlayTime < 5, session.outcome != .played, session.outcome != .queued,
            let previous = recentSessions.first, previous.id != session.id, previous.track.identity == session.track.identity,
            abs(session.startedAt.timeIntervalSince(previous.startedAt) - previous.accumulatedPlayTime) < 15
        {
            return
        }
        if let index = recentSessions.firstIndex(where: { $0.id == session.id }) {
            // A resumed play: keep what already happened to it.
            let earlier = recentSessions.remove(at: index)
            if session.outcome == .played, earlier.outcome == .queued || earlier.outcome == .submitted {
                session.outcome = earlier.outcome
                session.scrobbleNote = nil
            }
        }
        let isSaved = store.record(session, artworkData: artworkData)
        if let admitted {
            if isSaved {
                queue.processSoon(after: admitted)
            } else {
                // Not waiting safely. The next save that works, or the queue's next
                // turn, tries again.
                session.outcome = .played
                session.scrobbleNote = .notSaved
            }
        }
        recentSessions.insert(session, at: 0)
        if recentSessions.count > 200 { recentSessions.removeLast() }
    }

    /// Promotes the recent session matching a submitted queue record. Submission
    /// happens against `ScrobbleRecord`, so without this the in-memory session
    /// never leaves `.queued` and the submitted state is unreachable.
    private func markSessionSubmitted(duplicateKey: String) {
        guard let index = recentSessions.firstIndex(where: { $0.duplicateKey == duplicateKey })
        else { return }
        recentSessions[index].outcome = .submitted
    }

    /// Discord can take a moment to answer. Song changes and artwork do not wait for
    /// it; readings that arrive meanwhile become one update with the newest state.
    private func updateDiscordSoon() {
        discordNeedsUpdate = true
        guard discordTask == nil else { return }
        discordTask = Task {
            while discordNeedsUpdate, started {
                discordNeedsUpdate = false
                await updateDiscord()
            }
            discordTask = nil
        }
    }

    private func updateDiscord() async {
        guard preferences.discordEnabled, allowsExternalPublishing,
            (latestSnapshot.state == .playing || (latestSnapshot.state == .paused && preferences.discordSharePaused)),
            latestSnapshot.confidence != .low, let session = latestSession
        else {
            await discord.clear()
            await refreshDiscordIdleStatus()
            return
        }
        let presence = DiscordPresenceFactory.make(
            session: session, snapshot: latestSnapshot, preferences: preferences,
            artworkURL: discordArtworkURL, now: clock.now
        )
        do { try await discord.publish(presence); setDiscordStatus(.connected) } catch let error as DiscordError {
            switch error {
            case .unavailable, .writeFailed: setDiscordStatus(.offline)
            default: setDiscordStatus(.failed(error.localizedDescription))
            }
        } catch { setDiscordStatus(.failed(error.localizedDescription)) }
    }

    private func setDiscordStatus(_ status: ServiceStatus) {
        guard discordStatus != status else { return }
        discordStatus = status
    }

    private func refreshDiscordIdleStatus() async {
        guard preferences.discordEnabled else {
            setDiscordStatus(.disabled)
            return
        }
        setDiscordStatus(await discord.probeAvailability() ? .inactive : .offline)
    }

    func retryScrobble(id: UUID) { notifications.reset("queue-stuck"); queue.retry(id: id) }
    func removeScrobble(id: UUID) { queue.remove(id: id) }

    @discardableResult
    func retryAllScrobbles() -> Int {
        notifications.reset("queue-stuck")
        return queue.retryAll()
    }

    @discardableResult
    func removeBlockedScrobbles() -> Int {
        notifications.reset("queue-stuck")
        return queue.removeAll(in: .permanentlyFailed)
    }

    func correctScrobble(id: UUID, title: String, artist: String, album: String?) -> Bool {
        notifications.reset("queue-stuck")
        return queue.correct(id: id, title: title, artist: artist, album: album)
    }
    func clearListeningHistory() {
        historyClears += 1
        checkpoints?.forgetFinishedSessions()
        store.clearActivity()
        recentSessions.removeAll()
        Task {
            await tracker.forgetFinishedSessions()
            await saveCheckpointIfNeeded(force: true)
        }
    }

    /// How many plays a shorter retention period would delete right away.
    func playsOlderThan(days: Int) -> Int { store.activityCount(olderThanDays: days) }

    /// Looks for plays that only older copies of the database still hold.
    /// Nothing is added until the person confirms with `addRecoveredPlays()`.
    func findOlderPlays() async {
        guard historyRecovery != .searching, !store.isTemporary, let storeURL = store.storeURL else { return }
        historyRecovery = .searching
        let legacy = try? PersistenceRecovery.legacyStoreURL()
        let found = await Task.detached(priority: .userInitiated) {
            HistoryRecovery.plays(in: HistoryRecovery.candidateStores(storeURL: storeURL, legacyStoreURL: legacy))
        }.value
        do {
            let missing = try store.missingPlays(from: found, retentionDays: preferences.historyRetentionDays, now: clock.now)
            historyRecovery = missing.isEmpty ? .nothingFound : .found(missing)
        } catch { historyRecovery = .failed(Redactor.redact(error.localizedDescription)) }
    }

    func addRecoveredPlays() {
        guard case .found(let plays) = historyRecovery else { return }
        do {
            // History may have changed since the search, so filter again.
            let missing = try store.missingPlays(from: plays, retentionDays: preferences.historyRetentionDays, now: clock.now)
            try store.insertRecovered(missing)
            historyRecovery = .recovered(missing.count)
            store.log("history", "Recovered \(missing.count) older plays from local copies")
        } catch { historyRecovery = .failed(Redactor.redact(error.localizedDescription)) }
    }
    func applyHistoryRetention() { store.applyHistoryRetention(days: preferences.historyRetentionDays) }

    func openSettings(_ category: SettingsCategory) {
        selectedSettingsCategory = category
        navigate(to: .settings)
    }

    func navigate(to section: DashboardSection) {
        preferences.showDashboardSection(section)
        selectedSection = section
    }

    func setDiscordEnabled(_ enabled: Bool) {
        preferences.discordEnabled = enabled
        Task {
            if enabled { await updateDiscord() } else { await discord.clear(); await discord.disconnect() }
        }
        discordStatus = enabled ? .inactive : .disabled
        if enabled { findMissingArtwork() }
    }

    func setLastFMEnabled(_ enabled: Bool) {
        preferences.lastFMEnabled = enabled
        lastFMStatus = enabled ? (lastFMUsername.isEmpty ? .authorizationExpired : .connected) : .disabled
        if enabled {
            queue.resume()
            Task { await queue.process() }
        } else {
            nowPlayingTask?.cancel()
        }
    }

    /// Replaces local data with a backup. Waits for a play being sent right now, so
    /// Last.fm's answer is never applied to the restored copy of it.
    func restoreBackup(_ backup: AuraBackup) async throws {
        try await queue.whileSuspended {
            try BackupService.restore(backup, store: store, preferences: preferences)
        }
        backupWasRestored()
    }

    /// Brings the running app in line with settings and history that were just
    /// replaced from a backup.
    func backupWasRestored() {
        recentSessions.removeAll()
        store.settleWaitingPlays()
        schedulePrivacyExpiration()
        WidgetSnapshotService.publish(latestSnapshot, isPrivate: isPrivate)
        setLastFMEnabled(preferences.lastFMEnabled)
        setDiscordEnabled(preferences.discordEnabled)
    }

    func refreshDiscord() {
        guard preferences.discordEnabled else { return }
        setDiscordStatus(.connecting)
        Task {
            await discord.disconnect(); await updateDiscord()
        }
    }

    func recoverDiscord() {
        if discordStatus == .offline {
            let bundleIDs = ["com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary"]
            if let url = bundleIDs.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
                NSWorkspace.shared.openApplication(at: url, configuration: .init()) { [weak self] _, _ in
                    Task { @MainActor in self?.refreshDiscord() }
                }
                return
            }
        }
        refreshDiscord()
    }

    func refreshPresenceOptions() {
        findMissingArtwork()
        Task {
            await discord.clear(); await updateDiscord()
        }
    }

    @discardableResult
    func saveDiscordProfile(named name: String) -> UUID? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        let profile = DiscordPresenceProfile.capture(name: trimmedName, preferences: preferences)
        preferences.discordPresenceProfiles.append(profile)
        preferences.selectedDiscordProfileID = profile.id
        return profile.id
    }

    func applyDiscordProfile(id: UUID) {
        guard let profile = preferences.availableDiscordProfiles.first(where: { $0.id == id }) else { return }
        profile.apply(to: preferences)
        preferences.selectedDiscordProfileID = id
        refreshPresenceOptions()
    }

    func deleteDiscordProfile(id: UUID) {
        guard !DiscordPresenceProfile.builtIns.contains(where: { $0.id == id }) else { return }
        preferences.discordPresenceProfiles.removeAll { $0.id == id }
        if preferences.selectedDiscordProfileID == id { preferences.selectedDiscordProfileID = nil }
    }

    func refreshScrobbleRules() {
        guard let session = latestSession, session.eligibility == .eligible else { return }
        if let note = preferences.scrobbleExclusionRules.match(for: session.track) {
            if pendingScrobbleSessionIDs.remove(session.id) != nil { heldScrobbles[session.id] = note }
        } else if heldScrobbles[session.id]?.isExclusion == true, scrobbleHold(for: session.track) == nil {
            // The rule that held this play is gone, so it may scrobble after all.
            heldScrobbles[session.id] = nil
            pendingScrobbleSessionIDs.insert(session.id)
        }
    }

    func isExcluded(_ exclusion: ScrobbleExclusion) -> Bool {
        preferences.scrobbleExclusions.contains { $0.normalizedKey == exclusion.normalizedKey }
    }

    func setExclusion(_ exclusion: ScrobbleExclusion, excluded: Bool) {
        preferences.scrobbleExclusions.removeAll { $0.normalizedKey == exclusion.normalizedKey }
        if excluded { preferences.scrobbleExclusions.append(exclusion) }
        refreshScrobbleRules()
    }

    func setScrobbling(from platform: PlaybackPlatform, excluded: Bool) {
        if excluded {
            preferences.excludedScrobblePlatforms.insert(platform)
        } else {
            preferences.excludedScrobblePlatforms.remove(platform)
        }
        refreshScrobbleRules()
    }

    func setPlaybackProvider(_ provider: PlaybackProviderID, enabled: Bool) {
        if enabled { preferences.enabledPlaybackProviders.insert(provider) } else { preferences.enabledPlaybackProviders.remove(provider) }
        let nextStatus: ServiceStatus = enabled ? .connecting : .disabled
        providerStatuses[provider] = nextStatus
        recordHealth(integrationID(for: provider), nextStatus)
        Task { await monitor.setEnabledProviders(preferences.enabledPlaybackProviders) }
    }

    func movePlaybackProvider(_ provider: PlaybackProviderID, by offset: Int) {
        guard let source = preferences.playbackProviderOrder.firstIndex(of: provider) else { return }
        let destination = source + offset
        guard preferences.playbackProviderOrder.indices.contains(destination) else { return }
        preferences.playbackProviderOrder.swapAt(source, destination)
        Task { await monitor.setProviderPriority(preferences.playbackProviderOrder) }
    }

    func setDemoModeEnabled(_ enabled: Bool) {
        guard demoModeEnabled != enabled else { return }
        demoModeEnabled = enabled
        if enabled { nowPlayingTask?.cancel() }
        pendingScrobbleSessionIDs.removeAll()
        artworkTask?.cancel()
        setArtworkData(nil)
        discordArtworkURL = nil
        if !enabled {
            store.clearDemoActivity()
            recentSessions.removeAll {
                DemoPlaybackSequence.contains(persistentID: $0.track.identity.persistentID)
            }
            // Do not leave synthetic metadata publishable while the monitor switches
            // back to real providers. The next provider snapshot will safely finalize
            // the demo session locally and replace this temporary stopped state.
            snapshot = PlaybackSnapshot(
                track: nil,
                state: .stopped,
                position: 0,
                observedAt: clock.now,
                confidence: .high
            )
            latestSnapshot = snapshot
            musicStatus = .connecting
        }
        Task {
            await monitor.setDemoModeEnabled(enabled)
            await discord.clear()
        }
    }

    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    func copyDiagnosticReport() {
        let descriptor = FetchDescriptor<DiagnosticRecord>(sortBy: [SortDescriptor(\.timestamp, order: .reverse)])
        let records = (try? store.context.fetch(descriptor)) ?? []
        let report = DiagnosticReport.make(
            appVersion: ReleaseConfiguration.version,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            playbackPlatform: playbackServiceName,
            musicStatus: musicStatus, discordStatus: discordStatus, lastFMStatus: lastFMStatus,
            ytmDesktopStatus: ytmDesktopStatus, records: records
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        diagnosticCopyStatus = "Copied a privacy-redacted report. Review it before sharing."
    }

    func copyVerificationReport() {
        Task {
            do {
                let report = try await makeVerificationReport()
                guard let value = String(data: try report.encoded(), encoding: .utf8) else {
                    throw CocoaError(.fileWriteInapplicableStringEncoding)
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
                verificationExportStatus = "Copied a metadata-free verification snapshot."
            } catch {
                verificationExportStatus = Redactor.redact(error.localizedDescription)
            }
        }
    }

    func saveVerificationReport() {
        Task {
            do {
                let data = try await makeVerificationReport().encoded()
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "Aura-Verification-\(ReleaseConfiguration.version).json"
                panel.canCreateDirectories = true
                guard panel.runModal() == .OK, let url = panel.url else { return }
                try data.write(to: url, options: .atomic)
                verificationExportStatus = "Saved a metadata-free verification snapshot."
            } catch {
                verificationExportStatus = Redactor.redact(error.localizedDescription)
            }
        }
    }

    func makeVerificationReport(now: Date = .now) async throws -> VerificationReport {
        let pending = QueueState.pending.rawValue
        let retrying = QueueState.retrying.rawValue
        let permanentlyFailed = QueueState.permanentlyFailed.rawValue
        let queued = try store.context.fetchCount(
            FetchDescriptor<ScrobbleRecord>(
                predicate: #Predicate { $0.stateRaw == pending || $0.stateRaw == retrying }
            ))
        let failed = try store.context.fetchCount(
            FetchDescriptor<ScrobbleRecord>(
                predicate: #Predicate { $0.stateRaw == permanentlyFailed }
            ))
        let cache = await artwork.cacheMetrics
        let statuses = Dictionary(
            uniqueKeysWithValues: integrationHealth.map {
                ($0.integration.displayName, $0.summary)
            })
        return VerificationReport(
            generatedAt: now,
            appVersion: ReleaseConfiguration.version,
            appBuild: ReleaseConfiguration.build,
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            architecture: VerificationReport.currentArchitecture,
            demoMode: demoModeEnabled,
            privateMode: isPrivate,
            enabledProviders: preferences.enabledPlaybackProviders.map(\.displayName).sorted(),
            providerPriority: preferences.playbackProviderOrder.map(\.displayName),
            serviceStatus: statuses,
            polling: .init(
                latestMilliseconds: Int((playbackPollMetrics.totalDuration * 1_000).rounded()),
                providerMilliseconds: Dictionary(
                    uniqueKeysWithValues: playbackPollMetrics.providerDurations.map {
                        ($0.key.displayName, Int(($0.value * 1_000).rounded()))
                    })
            ),
            localData: .init(
                activityRecords: try store.context.fetchCount(FetchDescriptor<ActivityRecord>()),
                queuedScrobbles: queued,
                failedScrobbles: failed,
                diagnosticRecords: try store.context.fetchCount(FetchDescriptor<DiagnosticRecord>()),
                healthEvents: try store.context.fetchCount(FetchDescriptor<IntegrationHealthEvent>()),
                artworkMemoryEntries: cache.memoryEntries,
                artworkDiskEntries: cache.diskEntries
            )
        )
    }

    func restoreLatestDatabaseBackup() {
        guard usingTemporaryStore else { return }
        do {
            try PersistenceRecovery.restoreLatestBackup()
            persistenceRecoveryStatus = "The latest automatic database backup was restored. Restart Aura to open it."
        } catch { persistenceRecoveryStatus = error.localizedDescription }
    }

    func prepareFreshDatabase() {
        guard usingTemporaryStore else { return }
        do {
            try PersistenceRecovery.prepareFreshStore()
            persistenceRecoveryStatus = "The failed database was preserved. Restart Aura to create a new local store."
        } catch { persistenceRecoveryStatus = error.localizedDescription }
    }

    /// Opens the app again only after this copy has exited, so two of them never
    /// share the database. Gives up if it is still running after a minute.
    static func relaunchArguments(waitingFor pid: Int32, opening path: String, with opener: String = "/usr/bin/open -n") -> [String] {
        let script = "n=0; while kill -0 \"$1\" 2>/dev/null; do n=$((n+1)); [ $n -gt 600 ] && exit 1; sleep 0.1; done; \(opener) \"$2\""
        return ["-c", script, "aura-restart", String(pid), path]
    }

    func restartApplication() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = Self.relaunchArguments(
            waitingFor: ProcessInfo.processInfo.processIdentifier, opening: Bundle.main.bundlePath)
        do {
            try process.run()
            NSApp.terminate(nil)
        } catch { persistenceRecoveryStatus = "Quit and reopen Aura to retry. \(error.localizedDescription)" }
    }

    var scrobblePresentation: ScrobblePresentationState? {
        guard let activeSession else { return nil }
        if let reason = scrobbleExclusionReason(for: activeSession.track) { return .ineligible(reason) }
        return activeSession.scrobblePresentation
    }

    var captureStatus: CaptureStatusPresentation {
        if isPrivate {
            return CaptureStatusPresentation(
                status: .privateMode,
                headline: "Private Mode is on",
                explanation: "Aura can detect playback, but nothing is sent to Last.fm.",
                timestamp: clock.now,
                recoveryAction: .disablePrivateMode
            )
        }
        if musicStatus == .awaitingPermission {
            return CaptureStatusPresentation(
                status: .needsAttention,
                headline: "Playback permission needed",
                explanation: "Allow music-player access so Aura can detect what is playing.",
                timestamp: snapshot.observedAt,
                recoveryAction: .grantPlaybackPermission
            )
        }
        if !preferences.lastFMEnabled || lastFMStatus == .disabled {
            return CaptureStatusPresentation(
                status: .excluded,
                headline: "Scrobbling is off",
                explanation: "Playback stays local until Last.fm scrobbling is enabled.",
                timestamp: snapshot.observedAt,
                recoveryAction: .openSettings
            )
        }
        switch lastFMStatus {
        case .authorizationExpired, .failed:
            return CaptureStatusPresentation(
                status: .needsAttention,
                headline: "Reconnect Last.fm",
                explanation: "Detected plays will wait locally until Last.fm is connected again.",
                timestamp: snapshot.observedAt,
                recoveryAction: .reconnectLastFM
            )
        case .offline:
            return CaptureStatusPresentation(
                status: .queued,
                headline: "Last.fm is offline",
                explanation: "Eligible plays are kept on this Mac and retried automatically.",
                timestamp: snapshot.observedAt,
                recoveryAction: .retryQueue
            )
        default:
            break
        }
        guard let session = activeSession else {
            if let submitted = recentSessions.first(where: { $0.outcome == .submitted }) {
                return CaptureStatusPresentation(
                    status: .submitted,
                    headline: "Last scrobble submitted",
                    explanation: "Play music in a supported app to start another scrobble.",
                    timestamp: submitted.startedAt
                )
            }
            return CaptureStatusPresentation(
                status: .detecting,
                headline: "Ready for playback",
                explanation: "Play music in a supported app. Inactivity is normal and is not an error.",
                timestamp: snapshot.observedAt
            )
        }
        if let reason = scrobbleExclusionReason(for: session.track) {
            return CaptureStatusPresentation(
                status: .excluded,
                headline: "This play will stay local",
                explanation: reason,
                timestamp: session.startedAt,
                recoveryAction: .openSettings
            )
        }
        switch session.scrobblePresentation {
        case .ineligible(let reason):
            return CaptureStatusPresentation(
                status: .excluded,
                headline: "This play will not scrobble",
                explanation: reason,
                timestamp: session.startedAt
            )
        case .listening(let progress, let remaining):
            return CaptureStatusPresentation(
                status: .progressing,
                headline: "Listening toward a scrobble",
                explanation: "Keep playing for \(remaining.formattedDuration) to make this track eligible.",
                progress: progress,
                timestamp: session.startedAt
            )
        case .ready:
            return CaptureStatusPresentation(
                status: .queued,
                headline: "Ready to scrobble",
                explanation: "The listening threshold has been reached. Aura will submit this play when the song ends or changes.",
                progress: 1,
                timestamp: session.startedAt
            )
        case .queued:
            return CaptureStatusPresentation(
                status: .queued,
                headline: "Scrobble queued",
                explanation: "The play is safe on this Mac and will be retried automatically.",
                progress: 1,
                timestamp: session.startedAt,
                recoveryAction: .retryQueue
            )
        case .submitted:
            return CaptureStatusPresentation(
                status: .submitted,
                headline: "Scrobbled to Last.fm",
                explanation: "This play was accepted by Last.fm.",
                progress: 1,
                timestamp: session.startedAt
            )
        }
    }

    func performCaptureRecovery(_ action: CaptureStatusPresentation.RecoveryAction) {
        switch action {
        case .grantPlaybackPermission:
            openAutomationSettings()
        case .reconnectLastFM, .openSettings:
            openSettings(.lastFM)
        case .retryQueue:
            navigate(to: .queue)
        case .recheckNow:
            // Playback is observed continuously, so this refreshes the
            // integrations it depends on.
            refreshDiscord()
            Task { await refreshLastFMRemoteHistory(force: true) }
        case .disablePrivateMode:
            endPrivateMode()
        }
    }
    var playbackServiceName: String {
        if demoModeEnabled { return "Demo Playback" }
        return snapshot.track?.platform.rawValue ?? "Music playback"
    }

    var privateUntil: Date? { isPrivate ? preferences.privateUntil : nil }

    private func updateLastFMStatus(for error: Error) {
        let next: ServiceStatus =
            switch error as? LastFMError {
            case .some(let failure) where failure.needsReauthorization: .authorizationExpired
            case .transport: .offline
            // Last.fm asked for a pause. The connection itself is healthy.
            case .retryLater, .rateLimited, .withheld: lastFMStatus
            default: .failed(error.localizedDescription)
            }
        if lastFMStatus != next { lastFMStatus = next }
    }

    private func updateArtwork(for track: TrackMetadata?) async {
        guard let track else {
            setArtworkData(nil); artworkLoadState = .idle; discordArtworkURL = nil
            return
        }
        let identity = track.identity
        let result = await artwork.artworkResult(for: track, allowsNetwork: allowsExternalPublishing)
        let data = result?.data
        guard !Task.isCancelled, snapshot.track?.identity == identity else { return }
        setArtworkData(data)
        artworkLoadState = result.map { .available($0.source) } ?? .loading
        if let data {
            store.backfillArtwork(for: identity.persistentID, artworkData: data)
        }
        if data == nil {
            artworkLoadState = .available(.generatedPlaceholder)
        }
        // Searching the catalog sends the title and artist to Apple. Only do it
        // when the cover is about to be shown on Discord.
        guard needsPublicArtwork else { return }
        let publicURL = await artwork.publicArtworkURL(for: track)
        guard !Task.isCancelled, snapshot.track?.identity == identity else { return }
        discordArtworkURL = publicURL
        await updateDiscord()
    }

    private var needsPublicArtwork: Bool {
        preferences.discordEnabled && allowsExternalPublishing && preferences.discordLargeImage == .artwork
    }

    /// Fills in a cover that was skipped while sharing was off.
    private func findMissingArtwork() {
        guard snapshot.track != nil, !demoModeEnabled,
            artworkData == nil || (needsPublicArtwork && discordArtworkURL == nil)
        else { return }
        reloadArtwork()
    }

    private func reloadArtwork() {
        artworkTask?.cancel()
        let track = snapshot.track
        artworkTask = Task { [weak self] in await self?.updateArtwork(for: track) }
    }

    /// The full-size cover of a recent play, if Aura still has it on this Mac.
    func savedCover(for persistentID: String) async -> NSImage? {
        await artwork.cachedArtwork(for: TrackIdentity(persistentID: persistentID)).flatMap(NSImage.init(data:))
    }

    private func setArtworkData(_ data: Data?) {
        artworkData = data
        artworkImage = data.flatMap(NSImage.init(data:))
    }

    private func schedulePrivacyExpiration() {
        privacyTask?.cancel()
        guard preferences.privateMode, let until = preferences.privateUntil else { return }
        if until <= clock.now { endPrivateMode(); return }
        privacyTask = Task { [weak self] in
            guard let self else { return }
            try? await self.clock.sleep(until: until)
            guard !Task.isCancelled else { return }
            self.endPrivateMode()
        }
    }

    /// Provides a deterministic synchronization point for lifecycle tests without
    /// exposing or polling the underlying task's scheduling state.
    func waitForPendingPrivacyExpiration() async {
        await privacyTask?.value
    }

    private func updateOperationalNotifications() async {
        if musicStatus == .awaitingPermission {
            await notifications.notifyOnce(
                key: "music-permission",
                title: "Apple Music access needed",
                body: "Open Aura to restore Automation permission.",
                section: .diagnostics
            )
        } else {
            notifications.reset("music-permission")
        }

        if lastFMStatus == .authorizationExpired {
            await notifications.notifyOnce(
                key: "lastfm-authorization",
                title: "Reconnect Last.fm",
                body: "Open Aura to sign in to Last.fm. Plays wait until then.",
                section: .settings
            )
        } else {
            notifications.reset("lastfm-authorization")
        }
    }

    var isPrivate: Bool {
        preferences.privateMode && (preferences.privateUntil == nil || preferences.privateUntil! > clock.now)
    }

    var allowsExternalPublishing: Bool { !isPrivate && !demoModeEnabled }

    /// Why nothing may go to Last.fm for this track right now.
    private func scrobbleHold(for track: TrackMetadata) -> ScrobbleNote? {
        if demoModeEnabled { return .demo }
        if isPrivate { return .privateMode }
        if !preferences.lastFMEnabled { return .scrobblingOff }
        return preferences.scrobbleExclusionRules.match(for: track)
    }

    private func scrobbleExclusionReason(for track: TrackMetadata) -> String? {
        preferences.scrobbleExclusionRules.reason(for: track)
    }

    var integrationHealth: [IntegrationHealth] {
        PlaybackProviderID.allCases.map { id in
            health(integrationID(for: id), providerStatuses[id] ?? .connecting)
        } + [health(.discord, discordStatus), health(.lastFM, lastFMStatus)]
    }

    private func applyProviderHealth(_ values: [PlaybackProviderID: ProviderHealth]) {
        for id in PlaybackProviderID.allCases {
            // One missed answer is not worth a status change.
            if values[id] == .notResponding { continue }
            let status: ServiceStatus =
                switch values[id] ?? .inactive {
                case .disabled: .disabled
                case .available: .connected
                case .inactive, .notResponding: .inactive
                case .permissionRequired: .awaitingPermission
                case .unavailable(let message): .failed(Redactor.redact(message))
                }
            if providerStatuses[id] != status {
                providerStatuses[id] = status
                recordHealth(integrationID(for: id), status)
            }
        }
    }

    private func providerID(for platform: PlaybackPlatform?) -> PlaybackProviderID {
        switch platform {
        case .spotify: .spotify
        case .youtubeMusic: .youtubeMusic
        case .tidal: .tidal
        case .appleMusic, nil: .appleMusic
        }
    }

    private func aggregatePlaybackStatus(for value: PlaybackSnapshot) -> ServiceStatus {
        if let platform = value.track?.platform {
            return providerStatuses[providerID(for: platform)]
                ?? (value.confidence == .low ? .awaitingPermission : .connected)
        }
        let statuses = preferences.enabledPlaybackProviders.compactMap { providerStatuses[$0] }
        if statuses.contains(.awaitingPermission) { return .awaitingPermission }
        if let failed = statuses.first(where: { if case .failed = $0 { true } else { false } }) { return failed }
        if statuses.contains(.connected) { return .connected }
        if statuses.contains(.connecting) { return .connecting }
        if statuses.contains(.inactive) { return .inactive }
        return .disabled
    }

    private func integrationID(for provider: PlaybackProviderID) -> IntegrationID {
        switch provider {
        case .appleMusic: .appleMusic
        case .spotify: .spotify
        case .youtubeMusic: .youtubeMusic
        case .tidal: .tidal
        }
    }

    private var playbackIntegrationID: IntegrationID {
        switch snapshot.track?.platform {
        case .spotify: .spotify
        case .youtubeMusic: .youtubeMusic
        case .tidal: .tidal
        case .appleMusic, nil: .appleMusic
        }
    }

    private func health(_ id: IntegrationID, _ status: ServiceStatus) -> IntegrationHealth {
        let action: RecoveryAction? =
            switch (id, status) {
            case (.appleMusic, .awaitingPermission): .openAutomationSettings
            case (.discord, .offline), (.discord, .failed): .reconnectDiscord
            case (.lastFM, .authorizationExpired), (.lastFM, .failed): .reconnectLastFM
            case (.youtubeMusic, .failed): .reconnectYouTubeMusic
            default: nil
            }
        return IntegrationHealth(
            integration: id, state: status.integrationState, summary: status.presentationLabel,
            lastSuccessfulAt: store.lastSuccessfulIntegrationDate(id), recoveryAction: action
        )
    }

    private func recordHealth(_ id: IntegrationID, _ status: ServiceStatus) {
        store.recordHealth(id, state: status.integrationState, at: clock.now)
    }
}

enum HistoryRecoveryState: Equatable {
    case idle, searching, nothingFound
    case found([HistoryRecovery.RecoveredPlay])
    case recovered(Int)
    case failed(String)
}

struct CredentialDraft { var discordApplicationID = ""; var lastFMAPIKey = ""; var lastFMSecret = "" }

enum DashboardSection: String, CaseIterable, Identifiable {
    case nowPlaying = "Now Playing", history = "Listening History", queue = "Queue", diagnostics = "Diagnostics", settings = "Settings"
    var id: Self { self }
    var title: String {
        switch self {
        case .nowPlaying: "Now Playing"
        case .history: "History"
        case .queue: "Pending Plays"
        case .diagnostics: "Status & Support"
        case .settings: "Settings"
        }
    }
    var symbol: String {
        switch self {
        case .nowPlaying: "music.note";
        case .history: "chart.bar.xaxis";
        case .queue: "tray.full";
        case .diagnostics: "stethoscope";
        case .settings: "gear"
        }
    }

    var summary: String {
        switch self {
        case .nowPlaying: "The current song and where it is shared"
        case .history: "Your listens, trends and recent scrobbles"
        case .queue: "Plays waiting to reach Last.fm"
        case .diagnostics: "Connections, checks and support reports"
        case .settings: "Preferences for Aura"
        }
    }

    var canBeHidden: Bool { self != .nowPlaying && self != .settings }
}

@MainActor @Observable
final class Preferences {
    static let shared = Preferences(cloudStore: .default)
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let cloudStore: NSUbiquitousKeyValueStore?
    @ObservationIgnored private var themeCloudObserver: NSObjectProtocol?
    var onboardingComplete: Bool { didSet { defaults.set(onboardingComplete, forKey: "onboardingComplete") } }
    var discordEnabled: Bool { didSet { defaults.set(discordEnabled, forKey: "discordEnabled") } }
    var lastFMEnabled: Bool { didSet { defaults.set(lastFMEnabled, forKey: "lastFMEnabled") } }
    var sendNowPlaying: Bool { didSet { defaults.set(sendNowPlaying, forKey: "sendNowPlaying") } }
    var privateMode: Bool { didSet { defaults.set(privateMode, forKey: "privateMode") } }
    var privateUntil: Date? { didSet { defaults.set(privateUntil, forKey: "privateUntil") } }
    var showAlbum: Bool { didSet { defaults.set(showAlbum, forKey: "showAlbum") } }
    var showTimer: Bool { didSet { defaults.set(showTimer, forKey: "showTimer") } }
    var showLink: Bool { didSet { defaults.set(showLink, forKey: "showLink") } }
    var discordLineOne: DiscordLineFormat { didSet { defaults.set(discordLineOne.rawValue, forKey: "discordLineOne") } }
    var discordLineTwo: DiscordLineFormat { didSet { defaults.set(discordLineTwo.rawValue, forKey: "discordLineTwo") } }
    var discordCustomLineOne: String { didSet { defaults.set(discordCustomLineOne, forKey: "discordCustomLineOne") } }
    var discordCustomLineTwo: String { didSet { defaults.set(discordCustomLineTwo, forKey: "discordCustomLineTwo") } }
    var discordButtonLabel: String { didSet { defaults.set(discordButtonLabel, forKey: "discordButtonLabel") } }
    var discordSmallImage: DiscordSmallImage { didSet { defaults.set(discordSmallImage.rawValue, forKey: "discordSmallImage") } }
    var discordLargeImage: DiscordLargeImage { didSet { defaults.set(discordLargeImage.rawValue, forKey: "discordLargeImage") } }
    var discordActivityType: DiscordActivityType { didSet { defaults.set(discordActivityType.rawValue, forKey: "discordActivityType") } }
    var discordActivityName: String { didSet { defaults.set(discordActivityName, forKey: "discordActivityName") } }
    var discordTimerStyle: DiscordTimerStyle {
        didSet {
            defaults.set(discordTimerStyle.rawValue, forKey: "discordTimerStyle")
            showTimer = discordTimerStyle != .hidden
        }
    }
    var discordLargeImageText: String { didSet { defaults.set(discordLargeImageText, forKey: "discordLargeImageText") } }
    var discordSmallImageText: String { didSet { defaults.set(discordSmallImageText, forKey: "discordSmallImageText") } }
    var discordSharePaused: Bool { didSet { defaults.set(discordSharePaused, forKey: "discordSharePaused") } }
    var discordPausedText: String { didSet { defaults.set(discordPausedText, forKey: "discordPausedText") } }
    var launchAtLogin: Bool { didSet { defaults.set(launchAtLogin, forKey: "launchAtLogin") } }
    var historyRetentionDays: Int { didSet { defaults.set(historyRetentionDays, forKey: "historyRetentionDays") } }
    var discordApplicationID: String { didSet { defaults.set(discordApplicationID, forKey: "discordApplicationID") } }
    var lastBackupAt: Date? { didSet { defaults.set(lastBackupAt, forKey: "lastBackupAt") } }
    var enabledPlaybackProviders: Set<PlaybackProviderID> {
        didSet { defaults.set(enabledPlaybackProviders.map(\.rawValue).sorted(), forKey: "enabledPlaybackProviders") }
    }
    var playbackProviderOrder: [PlaybackProviderID] {
        didSet {
            let normalized = PlaybackProviderID.normalizedOrder(playbackProviderOrder)
            if playbackProviderOrder != normalized { playbackProviderOrder = normalized; return }
            defaults.set(playbackProviderOrder.map(\.rawValue), forKey: "playbackProviderOrder")
        }
    }
    var discordPresenceProfiles: [DiscordPresenceProfile] {
        didSet {
            if let data = try? JSONEncoder().encode(discordPresenceProfiles) {
                defaults.set(data, forKey: "discordPresenceProfiles")
            }
        }
    }
    var selectedDiscordProfileID: UUID? {
        didSet { defaults.set(selectedDiscordProfileID?.uuidString, forKey: "selectedDiscordProfileID") }
    }
    var appearanceMode: AppearanceMode {
        didSet {
            defaults.set(appearanceMode.rawValue, forKey: Self.appearanceModeKey)
            cloudStore?.set(appearanceMode.rawValue, forKey: Self.appearanceModeKey)
        }
    }
    var lightThemeID: String {
        didSet {
            let validID = AppTheme.validatedID(lightThemeID)
            if lightThemeID != validID { lightThemeID = validID; return }
            defaults.set(lightThemeID, forKey: Self.lightThemeKey)
            cloudStore?.set(lightThemeID, forKey: Self.lightThemeKey)
        }
    }
    var darkThemeID: String {
        didSet {
            let validID = AppTheme.validatedID(darkThemeID)
            if darkThemeID != validID { darkThemeID = validID; return }
            defaults.set(darkThemeID, forKey: Self.darkThemeKey)
            cloudStore?.set(darkThemeID, forKey: Self.darkThemeKey)
        }
    }
    /// Pages take their colors from the album cover instead of the theme.
    var matchesCoverColors: Bool { didSet { defaults.set(matchesCoverColors, forKey: "matchesCoverColors") } }
    var menuBarExpanded: Bool { didSet { defaults.set(menuBarExpanded, forKey: "menuBarExpanded") } }
    var hiddenDashboardSections: Set<DashboardSection> {
        didSet {
            let allowed = hiddenDashboardSections.filter(\.canBeHidden)
            if hiddenDashboardSections != Set(allowed) {
                hiddenDashboardSections = Set(allowed)
                return
            }
            defaults.set(hiddenDashboardSections.map(\.rawValue).sorted(), forKey: "hiddenDashboardSections")
        }
    }
    var excludedScrobbleArtists: String {
        didSet { defaults.set(excludedScrobbleArtists, forKey: "excludedScrobbleArtists") }
    }
    var excludedScrobbleAlbums: String {
        didSet { defaults.set(excludedScrobbleAlbums, forKey: "excludedScrobbleAlbums") }
    }
    var excludedScrobbleTitleTerms: String {
        didSet { defaults.set(excludedScrobbleTitleTerms, forKey: "excludedScrobbleTitleTerms") }
    }
    var scrobbleExclusions: [ScrobbleExclusion] {
        didSet { defaults.set(try? JSONEncoder().encode(scrobbleExclusions), forKey: "scrobbleExclusions") }
    }
    var excludedScrobblePlatforms: Set<PlaybackPlatform> {
        didSet {
            defaults.set(excludedScrobblePlatforms.map(\.rawValue).sorted(), forKey: "excludedScrobblePlatforms")
        }
    }

    init(defaults: UserDefaults = .standard, cloudStore: NSUbiquitousKeyValueStore? = nil) {
        self.defaults = defaults
        self.cloudStore = cloudStore
        cloudStore?.synchronize()
        let legacyThemeID = defaults.string(forKey: "selectedThemeID")
        appearanceMode =
            AppearanceMode(
                rawValue: cloudStore?.string(forKey: Self.appearanceModeKey)
                    ?? defaults.string(forKey: Self.appearanceModeKey)
                    ?? ""
            ) ?? .system
        lightThemeID = AppTheme.validatedID(
            cloudStore?.string(forKey: Self.lightThemeKey)
                ?? defaults.string(forKey: Self.lightThemeKey)
                ?? legacyThemeID
        )
        darkThemeID = AppTheme.validatedID(
            cloudStore?.string(forKey: Self.darkThemeKey)
                ?? defaults.string(forKey: Self.darkThemeKey)
                ?? legacyThemeID
        )
        matchesCoverColors = defaults.object(forKey: "matchesCoverColors") as? Bool ?? true
        menuBarExpanded = defaults.object(forKey: "menuBarExpanded") as? Bool ?? true
        hiddenDashboardSections = Set(
            defaults.stringArray(forKey: "hiddenDashboardSections")?
                .compactMap(DashboardSection.init(rawValue:))
                .filter(\.canBeHidden) ?? []
        )
        onboardingComplete = defaults.bool(forKey: "onboardingComplete")
        discordEnabled = defaults.bool(forKey: "discordEnabled")
        lastFMEnabled = defaults.bool(forKey: "lastFMEnabled")
        sendNowPlaying = defaults.object(forKey: "sendNowPlaying") as? Bool ?? true
        privateMode = defaults.object(forKey: "privateMode") as? Bool ?? true
        privateUntil = defaults.object(forKey: "privateUntil") as? Date
        showAlbum = defaults.object(forKey: "showAlbum") as? Bool ?? true
        showTimer = defaults.object(forKey: "showTimer") as? Bool ?? true
        showLink = defaults.object(forKey: "showLink") as? Bool ?? true
        discordLineOne = DiscordLineFormat(rawValue: defaults.string(forKey: "discordLineOne") ?? "") ?? .title
        discordLineTwo = DiscordLineFormat(rawValue: defaults.string(forKey: "discordLineTwo") ?? "") ?? .artistAndAlbum
        discordCustomLineOne = defaults.string(forKey: "discordCustomLineOne") ?? "Listening to {artist}"
        discordCustomLineTwo = defaults.string(forKey: "discordCustomLineTwo") ?? "{title} • {album}"
        discordButtonLabel = defaults.string(forKey: "discordButtonLabel") ?? ""
        discordSmallImage = DiscordSmallImage(rawValue: defaults.string(forKey: "discordSmallImage") ?? "") ?? .playbackPlatform
        discordLargeImage = DiscordLargeImage(rawValue: defaults.string(forKey: "discordLargeImage") ?? "") ?? .artwork
        discordActivityType = DiscordActivityType(rawValue: defaults.string(forKey: "discordActivityType") ?? "") ?? .listening
        discordActivityName = defaults.string(forKey: "discordActivityName") ?? "Aura"
        discordTimerStyle =
            DiscordTimerStyle(rawValue: defaults.string(forKey: "discordTimerStyle") ?? "")
            ?? ((defaults.object(forKey: "showTimer") as? Bool ?? true) ? .progress : .hidden)
        discordLargeImageText = defaults.string(forKey: "discordLargeImageText") ?? "{album}"
        discordSmallImageText = defaults.string(forKey: "discordSmallImageText") ?? "Playing on {platform}"
        discordSharePaused = defaults.object(forKey: "discordSharePaused") as? Bool ?? false
        discordPausedText = defaults.string(forKey: "discordPausedText") ?? "Paused • {artist}"
        launchAtLogin = defaults.bool(forKey: "launchAtLogin")
        historyRetentionDays = defaults.object(forKey: "historyRetentionDays") as? Int ?? 365
        discordApplicationID = defaults.string(forKey: "discordApplicationID") ?? ""
        lastBackupAt = defaults.object(forKey: "lastBackupAt") as? Date
        if let raw = defaults.stringArray(forKey: "enabledPlaybackProviders") {
            enabledPlaybackProviders = Set(raw.compactMap(PlaybackProviderID.init(rawValue:)))
        } else {
            enabledPlaybackProviders = Set(PlaybackProviderID.allCases)
        }
        playbackProviderOrder = PlaybackProviderID.normalizedOrder(
            defaults.stringArray(forKey: "playbackProviderOrder")?.compactMap(PlaybackProviderID.init(rawValue:)) ?? []
        )
        discordPresenceProfiles =
            defaults.data(forKey: "discordPresenceProfiles")
            .flatMap { try? JSONDecoder().decode([DiscordPresenceProfile].self, from: $0) } ?? []
        selectedDiscordProfileID = defaults.string(forKey: "selectedDiscordProfileID").flatMap(UUID.init(uuidString:))
        excludedScrobbleArtists = defaults.string(forKey: "excludedScrobbleArtists") ?? ""
        excludedScrobbleAlbums = defaults.string(forKey: "excludedScrobbleAlbums") ?? ""
        excludedScrobbleTitleTerms = defaults.string(forKey: "excludedScrobbleTitleTerms") ?? ""
        scrobbleExclusions =
            defaults.data(forKey: "scrobbleExclusions")
            .flatMap { try? JSONDecoder().decode([ScrobbleExclusion].self, from: $0) } ?? []
        excludedScrobblePlatforms = Set(
            defaults.stringArray(forKey: "excludedScrobblePlatforms")?.compactMap(PlaybackPlatform.init(rawValue:)) ?? []
        )
        if let cloudStore {
            themeCloudObserver = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: cloudStore,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.applyCloudThemeSelection() }
            }
            // Seed missing cloud values from this device without replacing values
            // that have already synced from another Aura installation.
            if cloudStore.string(forKey: Self.appearanceModeKey) == nil {
                cloudStore.set(appearanceMode.rawValue, forKey: Self.appearanceModeKey)
            }
            if cloudStore.string(forKey: Self.lightThemeKey) == nil {
                cloudStore.set(lightThemeID, forKey: Self.lightThemeKey)
            }
            if cloudStore.string(forKey: Self.darkThemeKey) == nil {
                cloudStore.set(darkThemeID, forKey: Self.darkThemeKey)
            }
            cloudStore.synchronize()
        }
    }

    func theme(for colorScheme: ColorScheme) -> AppTheme {
        AppTheme.find(colorScheme == .dark ? darkThemeID : lightThemeID)
    }

    func isDashboardSectionVisible(_ section: DashboardSection) -> Bool {
        !hiddenDashboardSections.contains(section)
    }

    func toggleDashboardSection(_ section: DashboardSection) {
        guard section.canBeHidden else { return }
        if hiddenDashboardSections.contains(section) {
            hiddenDashboardSections.remove(section)
        } else {
            hiddenDashboardSections.insert(section)
        }
    }

    func showDashboardSection(_ section: DashboardSection) {
        hiddenDashboardSections.remove(section)
    }

    private func applyCloudThemeSelection() {
        guard let cloudStore else { return }
        if let rawMode = cloudStore.string(forKey: Self.appearanceModeKey),
            let mode = AppearanceMode(rawValue: rawMode), mode != appearanceMode
        {
            appearanceMode = mode
        }
        let lightID = AppTheme.validatedID(cloudStore.string(forKey: Self.lightThemeKey))
        if lightID != lightThemeID { lightThemeID = lightID }
        let darkID = AppTheme.validatedID(cloudStore.string(forKey: Self.darkThemeKey))
        if darkID != darkThemeID { darkThemeID = darkID }
    }

    private static let appearanceModeKey = "appearanceMode.v1"
    private static let lightThemeKey = "lightThemeID.v1"
    private static let darkThemeKey = "darkThemeID.v1"
}

enum DiscordLineFormat: String, CaseIterable, Identifiable {
    case title = "Track title"
    case artist = "Artist"
    case album = "Album"
    case artistAndAlbum = "Artist • Album"
    case custom = "Custom"
    var id: Self { self }

    func value(title: String, artist: String, album: String) -> String {
        switch self {
        case .title: title
        case .artist: artist
        case .album: album.isEmpty ? artist : album
        case .artistAndAlbum: album.isEmpty ? artist : "\(artist) • \(album)"
        case .custom: title
        }
    }
}

enum DiscordTemplate {
    static func render(
        _ template: String, title: String, artist: String, album: String,
        platform: PlaybackPlatform, playbackState: String = "Playing",
        position: TimeInterval = 0, duration: TimeInterval = 0
    ) -> String {
        var value = template
        let replacements = [
            "{title}": title, "{artist}": artist, "{album}": album,
            "{platform}": platform.rawValue, "{state}": playbackState,
            "{position}": durationLabel(position), "{duration}": durationLabel(duration),
        ]
        for (token, replacement) in replacements { value = value.replacingOccurrences(of: token, with: replacement) }
        // Avoid dangling separators when optional album metadata is unavailable.
        value = value.replacingOccurrences(of: #"\s*[•|–—-]\s*(?=\s*$)"#, with: "", options: .regularExpression)
        value = value.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func durationLabel(_ interval: TimeInterval) -> String {
        guard interval.isFinite, interval < Double(Int.max) else { return "—" }
        let seconds = Int(max(0, interval))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
