import Foundation
import SwiftData

@MainActor
final class ScrobbleQueue {
    private let store: PersistenceStore
    private let client: any ScrobbleSubmitting
    private let clock: any AppClock
    private var processingTask: Task<Void, Never>?
    private var isProcessing = false
    var onStuck: ((String) -> Void)?
    var onCapacity: ((String) -> Void)?
    /// Reports the duplicate key of a record Last.fm accepted, so the model can
    /// move the matching recent session to its submitted state.
    var onSubmitted: ((String) -> Void)?
    /// Whether plays may leave the Mac right now. Private Mode, Demo Mode, and a
    /// disabled Last.fm connection hold the queue without touching its records.
    var canSubmit: () -> Bool = { true }
    /// Reports how the connection itself is doing, separate from any one play.
    var onConnectionIssue: ((LastFMError) -> Void)?

    /// The signed-in Last.fm account. New plays are kept for it, and only its own
    /// plays are sent.
    var account: () -> String? = { nil }

    /// Set when Last.fm refuses the account rather than a play. Submitting more
    /// plays cannot help until the person reconnects or asks for a retry.
    private(set) var isWaitingForAccount = false
    /// Counts refusals, so an older success arriving late cannot clear a newer one.
    private(set) var accountRefusals = 0
    private var consecutiveConnectionFailures = 0
    private var connectionPausedUntil = Date.distantPast
    /// Last.fm asked for a pause. A manual retry does not shorten it.
    private(set) var rateLimitedUntil = Date.distantPast
    private var suspensions = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    init(store: PersistenceStore, client: any ScrobbleSubmitting, clock: any AppClock = SystemAppClock()) {
        self.store = store
        self.client = client
        self.clock = clock
    }

    convenience init(store: PersistenceStore, client: any ScrobbleSubmitting, now: @escaping @Sendable () -> Date) {
        self.init(store: store, client: client, clock: ClosureAppClock(now: now))
    }

    /// Adds a play and saves it. Sending starts only once it is on disk.
    @discardableResult
    func enqueue(_ session: PlaybackSession) -> QueueAdmission {
        let admission = store.enqueue(session, now: clock.now, account: account())
        report(admission)
        processSoon(after: admission)
        return admission
    }

    /// Adds a play without saving it, for a caller that saves its row in History
    /// in the same transaction and then calls `processSoon(after:)`.
    /// `owner` is the account it was played under, if not the one signed in now.
    func admit(_ session: PlaybackSession, for owner: String? = nil) -> QueueAdmission {
        let admission = store.admit(session, now: clock.now, account: owner ?? account())
        report(admission)
        return admission
    }

    func processSoon(after admission: QueueAdmission) {
        switch admission {
        case .accepted, .warning: Task { await process() }
        case .duplicate, .rejected, .notSaved: break
        }
    }

    private func report(_ admission: QueueAdmission) {
        switch admission {
        case .warning(let message), .rejected(let message): onCapacity?(message)
        case .accepted, .duplicate, .notSaved: break
        }
    }

    /// Holds the queue while `work` replaces the stored plays. A request already on
    /// its way settles first, so its answer reaches the play it was about.
    func whileSuspended<Result>(_ work: () throws -> Result) async rethrows -> Result {
        suspensions += 1
        defer { suspensions -= 1 }
        while isProcessing { await withCheckedContinuation { drainWaiters.append($0) } }
        return try work()
    }

    func start() {
        guard processingTask == nil else { return }
        processingTask = Task {
            while !Task.isCancelled {
                await process()
                try? await clock.sleep(until: clock.now.addingTimeInterval(IntegrationPolicy.scrobbleWorkerInterval))
            }
        }
    }

    func stop() { processingTask?.cancel(); processingTask = nil }

    /// Last.fm just accepted the signed-in account for something else, so plays held
    /// back by an earlier refusal can go out again.
    func accountWasAccepted() {
        guard isWaitingForAccount else { return }
        resume()
        Task { await process() }
    }

    /// Clears connection-level pauses after the person reconnects or retries.
    func resume() {
        isWaitingForAccount = false
        consecutiveConnectionFailures = 0
        connectionPausedUntil = .distantPast
    }

    func retry(id: UUID) {
        guard store.retryScrobble(id: id, now: clock.now) else { return }
        resume()
        Task { await process() }
    }
    func remove(id: UUID) { store.removeScrobble(id: id) }

    @discardableResult
    func retryAll() -> Int {
        let count = store.retryAllScrobbles(now: clock.now)
        if count > 0 {
            resume()
            Task { await process() }
        }
        return count
    }

    @discardableResult
    func removeAll(in state: QueueState) -> Int { store.removeScrobbles(in: state) }

    func correct(id: UUID, title: String, artist: String, album: String?) -> Bool {
        guard
            store.correctScrobble(
                id: id,
                title: title,
                artist: artist,
                album: album,
                now: clock.now
            )
        else { return false }
        Task { await process() }
        return true
    }

    func process() async {
        // enqueue(), the periodic worker, startup recovery, and manual retries can all
        // request processing at once. Main-actor methods are reentrant across awaits,
        // so explicitly keep a single queue drain in flight to avoid submitting the
        // same persisted record multiple times and tripping Last.fm's rate limit.
        guard !isProcessing else { return }
        isProcessing = true
        defer {
            isProcessing = false
            let waiters = drainWaiters
            drainWaiters = []
            waiters.forEach { $0.resume() }
        }
        guard suspensions == 0 else { return }

        // A successful row remains observable until the next drain so the UI can
        // render its terminal state before bounded cleanup removes it.
        store.deleteSubmittedScrobbles()
        let now = clock.now
        guard mayContinue, !isWaitingForAccount, now >= connectionPausedUntil, now >= rateLimitedUntil else { return }
        // Sending something this Mac has no durable record of risks losing or repeating it.
        guard store.isSaved() else { return }
        let owner = account()
        let generation = store.generation
        let descriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { ($0.stateRaw == "pending" || $0.stateRaw == "retrying") && $0.nextAttemptAt <= now },
            sortBy: [SortDescriptor(\.startedAt)]
        )
        guard let records = try? store.context.fetch(descriptor) else { return }
        // Re-fetch each row after suspension: users can remove or reschedule
        // later rows while an earlier network request is in flight.
        for id in records.filter({ $0.belongs(to: owner) }).map(\.id) {
            guard !Task.isCancelled, mayContinue, LastFMAccount.isSame(account(), owner) else { break }
            guard let record = storedRecord(id), record.belongs(to: owner),
                (record.state == .pending || record.state == .retrying), record.nextAttemptAt <= clock.now
            else { continue }
            let duplicateKey = record.duplicateKey
            let activityID = record.activityID ?? store.activity(for: record)?.id
            record.state = .retrying
            do {
                try await client.scrobble(
                    ScrobbleSubmission(
                        title: record.title, artist: record.artist, album: record.album,
                        duration: record.duration, startedAt: record.startedAt, account: record.account),
                    permit: { [weak self] in
                        guard let self else { return false }
                        return self.mayContinue && LastFMAccount.isSame(self.account(), owner) && self.storedRecord(id) != nil
                    })
                // The stored plays were replaced meanwhile. This answer is about a
                // play that is no longer here, even if one looks just like it.
                guard generation == store.generation else { return }
                consecutiveConnectionFailures = 0
                onSubmitted?(duplicateKey)
                if let activityID { store.updateHistory(activityID: activityID, to: .submitted) }
                guard let record = storedRecord(id) else {
                    store.save()
                    continue
                }
                record.state = .submitted
                record.lastError = nil
            } catch {
                guard generation == store.generation else { return }
                let failure = error as? LastFMError ?? .transport(Redactor.redact(error.localizedDescription))
                if failure == .withheld || error is CancellationError {
                    // Never sent, so nothing about the play changes.
                    // The person may simply have removed it while it waited its turn.
                    guard let record = storedRecord(id) else { continue }
                    record.state = .pending
                    store.save()
                    break
                }
                let stopsDrain = failure.isAccountIssue || failure.isConnectionIssue || failure.rateLimitDelay != nil
                if failure.isAccountIssue {
                    isWaitingForAccount = true
                    accountRefusals += 1
                }
                if failure.isConnectionIssue {
                    // Every other play would hit the same wall, each after its own
                    // timeout. Pause the queue briefly instead of failing them all.
                    consecutiveConnectionFailures += 1
                    let pause = min(
                        IntegrationPolicy.connectionPauseMaximum,
                        ScrobbleRetryPolicy.shared.nextDelaySeconds(attempt: consecutiveConnectionFailures))
                    connectionPausedUntil = clock.now.addingTimeInterval(pause)
                }
                if let delay = failure.rateLimitDelay { rateLimitedUntil = clock.now.addingTimeInterval(delay) }
                if failure.isAccountIssue || failure.isConnectionIssue { onConnectionIssue?(failure) }
                guard let record = storedRecord(id) else {
                    if stopsDrain { break } else { continue }
                }
                apply(failure, to: record)
                if record.state == .permanentlyFailed { store.updateHistory(for: record, to: .failed) }
                store.save()
                if stopsDrain { break } else { continue }
            }
            store.save()
        }
    }

    private var mayContinue: Bool { suspensions == 0 && canSubmit() }

    private func apply(_ failure: LastFMError, to record: ScrobbleRecord) {
        record.lastError = failure.localizedDescription
        if failure.isAccountIssue {
            // The play is fine; the account is not. Leave its attempts alone so it
            // goes out as soon as Last.fm is connected again.
            record.state = .pending
            return
        }
        if failure.rateLimitDelay != nil {
            // Last.fm is slowing everything down, which says nothing about this play.
            record.state = .pending
            record.nextAttemptAt = rateLimitedUntil
            return
        }
        record.attempts += 1
        switch failure {
        case .rejected:
            record.state = .permanentlyFailed
        case .api(let code, _) where Self.permanentLastFMCodes.contains(code):
            record.state = .permanentlyFailed
        case .retryLater(_, let minimumDelay):
            // A daily limit or future timestamp is expected to clear. Don't
            // announce it as stuck while the scheduled wait is still running.
            scheduleRetry(record, minimumDelay: minimumDelay)
        default:
            scheduleRetry(record, minimumDelay: 0)
            if record.attempts >= IntegrationPolicy.stuckScrobbleAttempts { onStuck?(record.title) }
        }
    }

    private func storedRecord(_ id: UUID) -> ScrobbleRecord? {
        try? store.context.fetch(FetchDescriptor<ScrobbleRecord>(predicate: #Predicate { $0.id == id })).first
    }

    /// Last.fm API error codes that describe the request itself and will not
    /// succeed if the same play is submitted again unchanged.
    private static let permanentLastFMCodes: Set<Int> = [6, 7, 13]

    /// Outages end, so a play keeps its place however long one lasts. Only an
    /// explicit refusal from Last.fm stops the retries.
    private func scheduleRetry(_ record: ScrobbleRecord, minimumDelay: TimeInterval) {
        record.state = .pending
        let backoff = ScrobbleRetryPolicy.shared.nextDelaySeconds(attempt: record.attempts)
        record.nextAttemptAt = clock.now.addingTimeInterval(max(backoff, minimumDelay))
    }
}
