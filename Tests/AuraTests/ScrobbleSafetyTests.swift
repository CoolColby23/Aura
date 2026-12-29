import Foundation
import SwiftData
import Testing

@testable import Aura

private func session(_ title: String = "Song", startedAt: Date = .now, duration: Double = 200, outcome: SessionOutcome = .played) -> PlaybackSession {
    .init(
        id: UUID(),
        track: .init(
            identity: .init(persistentID: title), title: title, artist: "Artist", album: nil, duration: duration, source: .localFile,
            appleMusicURL: nil, artworkReference: nil, platform: .spotify),
        startedAt: startedAt, accumulatedPlayTime: 150, lastPosition: 150, eligibility: .eligible, outcome: outcome)
}

private final class Time: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }

/// Counts what Last.fm would have received, and can hold an answer back.
private actor Receiver: ScrobbleSubmitting {
    private(set) var titles: [String] = []
    private var failure: LastFMError?
    private var isHolding = false
    private var held: CheckedContinuation<Void, Never>?
    private let onAsk: (@MainActor @Sendable () -> Void)?
    init(failure: LastFMError? = nil, holding: Bool = false, onAsk: (@MainActor @Sendable () -> Void)? = nil) {
        self.failure = failure
        isHolding = holding
        self.onAsk = onAsk
    }
    var isWaiting: Bool { held != nil }
    func set(_ failure: LastFMError?) { self.failure = failure }
    func release() { isHolding = false; held?.resume(); held = nil }

    func scrobble(title: String, artist: String, album: String?, duration: Double, startedAt: Date) async throws {}
    func scrobble(_ play: ScrobbleSubmission, permit: @escaping SendPermit) async throws {
        await onAsk?()
        guard await permit() else { throw LastFMError.withheld }
        titles.append(play.title)
        if isHolding { await withCheckedContinuation { held = $0 } }
        if let failure { throw failure }
    }
}

@MainActor
@Suite("Scrobbles are not lost or misdirected")
struct ScrobbleSafetyTests {
    private func rows(_ store: PersistenceStore) throws -> [ScrobbleRecord] {
        try store.context.fetch(FetchDescriptor<ScrobbleRecord>(sortBy: [SortDescriptor(\.startedAt)]))
    }

    private struct DiskFull: Error {}

    @Test func aPlayThatCannotBeSavedIsNeitherCalledWaitingNorSent() async throws {
        var isFull = true
        let store = try PersistenceStore(inMemory: true, write: { if isFull { throw DiskFull() } else { try $0.save() } })
        let receiver = Receiver()
        let queue = ScrobbleQueue(store: store, client: receiver)
        queue.account = { "tester" }
        let play = session(outcome: .queued)
        let admission = queue.admit(play)
        #expect(!store.record(play))
        queue.processSoon(after: admission)
        await queue.process()
        #expect(await receiver.titles.isEmpty)
        let row = try #require(try store.context.fetch(FetchDescriptor<ActivityRecord>()).first)
        #expect(row.storedOutcome == StoredOutcome(.played, note: .notSaved))
        // Room again: the same play is saved, waits, and goes out once.
        isFull = false
        await queue.process()
        #expect(await receiver.titles == ["Song"])
        #expect(row.storedOutcome.outcome == .submitted)
    }

    @Test func aRepairedPlayAndItsQueueEntryAreSavedTogether() throws {
        var isFull = true
        var outcomes: [SessionOutcome?] = []
        let store = try PersistenceStore(
            inMemory: true,
            write: { context in
                if isFull { throw DiskFull() }
                outcomes += try context.fetch(FetchDescriptor<ActivityRecord>()).map(\.storedOutcome.outcome)
                try context.save()
            })
        let play = session(outcome: .queued)
        _ = store.admit(play)
        #expect(!store.record(play))
        isFull = false
        #expect(store.save())
        #expect(outcomes == [.queued])
    }

    @Test func aPlayRemovedBeforeItCouldBeSavedIsNotCalledWaiting() throws {
        var isFull = true
        let store = try PersistenceStore(inMemory: true, write: { if isFull { throw DiskFull() } else { try $0.save() } })
        let play = session(outcome: .queued)
        _ = store.admit(play)
        store.record(play)
        isFull = false
        store.removeScrobble(id: try #require(try rows(store).first).id)
        let row = try #require(try store.context.fetch(FetchDescriptor<ActivityRecord>()).first)
        #expect(row.storedOutcome == StoredOutcome(.played, note: .removed))
    }

    @Test func onlyTheSignedInAccountsPlaysAreSent() async throws {
        let store = try PersistenceStore(inMemory: true)
        let start = Date.now.addingTimeInterval(-3_600)
        store.enqueue(session("Mine", startedAt: start), account: "Tester")
        store.enqueue(session("Theirs", startedAt: start.addingTimeInterval(300)), account: "someone")
        store.enqueue(session("Unknown", startedAt: start.addingTimeInterval(600)))
        let receiver = Receiver()
        let queue = ScrobbleQueue(store: store, client: receiver)
        queue.account = { "tester" }
        await queue.process()
        #expect(await receiver.titles == ["Mine"])
        #expect(try rows(store).filter { $0.state == .pending && $0.attempts == 0 }.map(\.title) == ["Theirs", "Unknown"])
        // The person says the unlabeled play is theirs. The other account's stays put.
        #expect(store.reassignScrobbles(from: nil, to: "tester") == 1)
        await queue.process()
        #expect(await receiver.titles == ["Mine", "Unknown"])
    }

    @Test func turningSharingOffJustBeforeSendingHoldsThePlay() async throws {
        let store = try PersistenceStore(inMemory: true)
        store.enqueue(session())
        let gate = Gate()
        let receiver = Receiver(onAsk: { gate.isOpen = false })
        let queue = ScrobbleQueue(store: store, client: receiver)
        queue.canSubmit = { gate.isOpen }
        await queue.process()
        #expect(await receiver.titles.isEmpty)
        let entry = try #require(try rows(store).first)
        #expect(entry.state == .pending && entry.attempts == 0 && entry.lastError == nil)
    }

    @MainActor private final class Gate: Sendable { var isOpen = true }

    @Test(.timeLimit(.minutes(1))) func restoringWaitsForThePlayBeingSent() async throws {
        let store = try PersistenceStore(inMemory: true)
        let play = session()
        store.record(play)
        store.enqueue(play)
        let receiver = Receiver(holding: true)
        let queue = ScrobbleQueue(store: store, client: receiver)
        let sending = Task { await queue.process() }
        while !(await receiver.isWaiting) { await Task.yield() }
        var didRestore = false
        let restoring = Task { await queue.whileSuspended { didRestore = true } }
        for _ in 0..<50 { await Task.yield() }
        #expect(!didRestore)
        await receiver.release()
        await sending.value
        await restoring.value
        #expect(didRestore)
        #expect(try rows(store).first?.state == .submitted)
    }

    @Test(.timeLimit(.minutes(1))) func anAnswerFromBeforeAReplacementIsIgnored() async throws {
        let store = try PersistenceStore(inMemory: true)
        store.enqueue(session())
        let receiver = Receiver(holding: true)
        let queue = ScrobbleQueue(store: store, client: receiver)
        var submitted = 0
        queue.onSubmitted = { _ in submitted += 1 }
        let sending = Task { await queue.process() }
        while !(await receiver.isWaiting) { await Task.yield() }
        let entry = try #require(try rows(store).first)
        entry.state = .pending
        store.beginGeneration()
        await receiver.release()
        await sending.value
        #expect(submitted == 0)
        #expect(entry.state == .pending)
    }

    @Test func aRateLimitPausesEverythingWithoutBlamingAPlay() async throws {
        let store = try PersistenceStore(inMemory: true)
        for index in 0..<4 { store.enqueue(session("Song \(index)", startedAt: Date(timeIntervalSince1970: 1_000 + Double(index) * 300)), now: .distantPast) }
        let time = Time(), receiver = Receiver(failure: .rateLimited("Busy", after: 120))
        let queue = ScrobbleQueue(store: store, client: receiver, now: { time.now })
        await queue.process()
        queue.resume()
        await queue.process()
        #expect(await receiver.titles.count == 1)
        #expect(try rows(store).allSatisfy { $0.state == .pending && $0.attempts == 0 })
        await receiver.set(nil)
        time.now += 121
        await queue.process()
        #expect(try rows(store).allSatisfy { $0.state == .submitted })
    }

    @Test func aCorrectedPlayStillBelongsToItsRowInHistory() async throws {
        let store = try PersistenceStore(inMemory: true)
        // Two rows with one start time: only the link says which is which.
        let start = Date.now, play = session("Sogn", startedAt: start, outcome: .queued)
        store.record(play)
        store.record(session("Other", startedAt: start))
        store.enqueue(play)
        let entry = try #require(try rows(store).first)
        entry.state = .permanentlyFailed
        #expect(store.correctScrobble(id: entry.id, title: "Song", artist: "Artist", album: nil))
        #expect(store.activity(for: entry)?.title == "Sogn")
        await ScrobbleQueue(store: store, client: Receiver()).process()
        let outcomes = try store.context.fetch(FetchDescriptor<ActivityRecord>()).map { "\($0.title) \($0.outcomeRaw)" }
        #expect(Set(outcomes) == ["Sogn submitted", "Other played"])
    }

    @Test func heldPlaysAreExplainedByOwner() {
        #expect(HeldPlays(owner: nil, count: 1).title.hasPrefix("1 play from"))
        #expect(HeldPlays(owner: "someone", count: 2).title == "2 plays for someone")
        #expect(HeldPlays(owner: "someone", count: 2).message(account: "me").contains("Sign in as someone"))
    }
}

private actor Log {
    private(set) var bodies: [String] = []
    func add(_ body: String) { bodies.append(body) }
}

/// Opens once, for holding a pretend server's answer back.
private actor Latch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0
    func wait() async {
        arrivals += 1
        if !isOpen { await withCheckedContinuation { waiters.append($0) } }
    }
    func open() { isOpen = true; waiters.forEach { $0.resume() }; waiters = [] }
}

@Suite("Last.fm sign-in and sending")
struct LastFMSafetyTests {
    private func credentials(_ values: [Credential: String]) async throws -> CredentialStore {
        let store = CredentialStore(baseDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("AuraTests-\(UUID().uuidString)"))
        try await store.update(values.mapValues { Optional($0) })
        return store
    }
    private let signedIn: [Credential: String] = [
        .lastFMAPIKey: "key", .lastFMSecret: "secret", .lastFMSessionKey: "session", .lastFMUsername: "tester",
    ]
    private let accepted = Data(#"{"scrobbles":{"@attr":{"accepted":"1","ignored":"0"}}}"#.utf8)

    private func play(duration: Double = 180, account: String? = "tester") -> ScrobbleSubmission {
        .init(title: "Song", artist: "Artist", album: nil, duration: duration, startedAt: .now, account: account)
    }

    @Test(arguments: [Double.infinity, .nan, 1e300, -5]) func unusualLengthsAreLeftOutInsteadOfCrashing(duration: Double) async throws {
        let log = Log(), accepted = accepted
        let web = ScriptedWeb.session { _, body in
            await log.add(body); return (200, [:], accepted)
        }
        let client = LastFMClient(credentials: try await credentials(signedIn), session: web)
        try await client.scrobble(play(duration: duration), permit: { true })
        let track = TrackMetadata(
            identity: .init(persistentID: "x"), title: "Song", artist: "Artist", album: nil, duration: duration, source: .localFile,
            appleMusicURL: nil, artworkReference: nil)
        #expect(track.duration == 0)
        #expect(duration.formattedDuration.isEmpty == false)
        #expect(await log.bodies.count == 1)
        #expect(await log.bodies.first?.contains("duration=") == false)
    }

    @Test func nothingIsSentOncePermissionIsWithdrawnOrTheAccountDiffers() async throws {
        let log = Log(), accepted = accepted
        let web = ScriptedWeb.session { _, body in
            await log.add(body); return (200, [:], accepted)
        }
        let client = LastFMClient(credentials: try await credentials(signedIn), session: web)
        await #expect(throws: LastFMError.withheld) { try await client.scrobble(play(), permit: { false }) }
        await #expect(throws: LastFMError.withheld) { try await client.scrobble(play(account: "someone"), permit: { true }) }
        #expect(await log.bodies.isEmpty)
    }

    @Test func aLongRateLimitIsReportedInsteadOfWaitedOutWithAPlayInHand() async throws {
        let log = Log()
        let web = ScriptedWeb.session { _, body in
            await log.add(body); return (429, ["Retry-After": "120"], Data())
        }
        let client = LastFMClient(credentials: try await credentials(signedIn), session: web)
        for _ in 0..<2 {
            do {
                try await client.scrobble(play(), permit: { true })
                Issue.record("Expected a rate limit")
            } catch let error as LastFMError { #expect((error.rateLimitDelay ?? 0) > 100) }
        }
        #expect(await log.bodies.count == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func anApprovalArrivingAfterCancellingSignsNobodyIn(cancels: Bool) async throws {
        let store = try await credentials([.lastFMAPIKey: "key", .lastFMSecret: "secret", .lastFMAuthToken: "token"])
        let latch = Latch()
        let web = ScriptedWeb.session { _, _ in
            await latch.wait()
            return (200, [:], Data(#"{"session":{"name":"late","key":"late-key"}}"#.utf8))
        }
        let client = LastFMClient(credentials: store, session: web)
        let approval = Task { try await client.completeAuthorization() }
        while await latch.arrivals == 0 { await Task.yield() }
        if cancels { try await client.cancelAuthorization() } else { try await client.signOut() }
        await latch.open()
        await #expect(throws: CancellationError.self) { try await approval.value }
        for credential in [Credential.lastFMSessionKey, .lastFMUsername, .lastFMAuthToken] { #expect(await store.value(for: credential) == nil) }
    }

    @Test func cancellingAReconnectKeepsTheWorkingLogin() async throws {
        var values = signedIn
        values[.lastFMAuthToken] = "token"
        let store = try await credentials(values)
        try await LastFMClient(credentials: store).cancelAuthorization()
        #expect(await store.value(for: .lastFMSessionKey) == "session")
        #expect(await store.value(for: .lastFMUsername) == "tester")
        #expect(await store.value(for: .lastFMAuthToken) == nil)
    }
}

@MainActor
@Suite("Account changes in the app")
struct AccountChangeTests {
    private func model(_ web: URLSession, credentials: CredentialStore, store: PersistenceStore? = nil) throws -> AppModel {
        let preferences = Preferences(defaults: UserDefaults(suiteName: temporarySuite(UUID().uuidString))!)
        preferences.discordEnabled = false
        preferences.lastFMEnabled = true
        preferences.privateMode = false
        preferences.enabledPlaybackProviders = []
        return AppModel(
            store: try store ?? PersistenceStore(inMemory: true), preferences: preferences,
            notifications: NotificationCoordinator(delivery: QuietDelivery()),
            playbackMonitor: PlaybackMonitor(credentials: credentials, providers: [:]), credentials: credentials, lastFMSession: web)
    }

    private func signedIn() async throws -> CredentialStore {
        let store = CredentialStore(baseDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("AuraTests-\(UUID().uuidString)"))
        try await store.update([.lastFMAPIKey: "key", .lastFMSecret: "secret", .lastFMSessionKey: "session", .lastFMUsername: "tester"])
        return store
    }

    private func wait(_ what: String, until isDone: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await isDone() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for \(what)")
    }

    private static let recent = Data(
        #"{"recenttracks":{"track":[{"name":"Old account song","artist":{"name":"A"},"date":{"uts":"1700000000"}}]}}"#.utf8)

    @Test(.timeLimit(.minutes(1))) func historyOfADisconnectedAccountNeverAppears() async throws {
        let latch = Latch(), credentials = try await signedIn(), recent = Self.recent
        let web = ScriptedWeb.session { _, _ in
            await latch.wait(); return (200, [:], recent)
        }
        let model = try model(web, credentials: credentials)
        model.start()
        try await wait("the login") { model.lastFMUsername == "tester" }
        let refresh = Task { await model.refreshLastFMRemoteHistory(force: true) }
        try await wait("the request") { await latch.arrivals > 0 }
        await model.disconnectLastFM()
        await latch.open()
        await refresh.value
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.lastFMRemoteTracks.isEmpty)
        #expect(model.lastFMStatus == .disabled)
        #expect(model.lastFMUsername.isEmpty)
        #expect(!model.lastFMRemoteTracksLoading)
        #expect(await credentials.value(for: .lastFMSessionKey) == nil)
        await model.finishShutdown()
    }

    @Test(.timeLimit(.minutes(1))) func playsOfAnotherAccountAreOfferedAndOnlySentWhenConfirmed() async throws {
        let log = Log(), credentials = try await signedIn()
        let web = ScriptedWeb.session { _, body in
            if body.contains("track.scrobble") { await log.add(body) }
            return (200, [:], Data(#"{"scrobbles":{"@attr":{"accepted":"1","ignored":"0"}}}"#.utf8))
        }
        let store = try PersistenceStore(inMemory: true)
        store.enqueue(session("Earlier version"))
        let model = try model(web, credentials: credentials, store: store)
        model.start()
        try await wait("the login") { model.lastFMUsername == "tester" }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await log.bodies.isEmpty)
        let held = model.heldScrobbleOwners(in: try store.context.fetch(FetchDescriptor<ScrobbleRecord>()))
        #expect(held.count == 1 && held.first?.owner == nil && held.first?.count == 1)
        await model.sendHeldScrobbles(try #require(held.first))
        try await wait("the play") { await log.bodies.count == 1 }
        await model.finishShutdown()
    }

    private func rows(_ store: PersistenceStore) throws -> [ScrobbleRecord] {
        try store.context.fetch(FetchDescriptor<ScrobbleRecord>())
    }

    @Test(.timeLimit(.minutes(1))) func aPlayStartedBeforeAnAccountSwitchStaysWithTheFirstAccount() async throws {
        let credentials = try await signedIn()
        let store = try PersistenceStore(inMemory: true)
        let model = try model(ScriptedWeb.session { _, _ in (500, [:], Data()) }, credentials: credentials, store: store)
        model.lastFMUsername = "tester"
        let before = session("Before")
        await model.handle([.started(before)], finalizedArtworkData: nil)
        // Seen before the switch, but only looked at after it.
        let late = session("Late", startedAt: .now.addingTimeInterval(1)), seen = Date.now.addingTimeInterval(-1)
        model.lastFMUsername = ""
        model.lastFMUsername = "someone"
        // A seek can make a new song look as if it started before the switch.
        let after = session("After", startedAt: .now.addingTimeInterval(-300))
        await model.handle([.eligible(before), .finalized(before)], finalizedArtworkData: nil)
        await model.handle([.eligible(late), .finalized(late)], finalizedArtworkData: nil, observedAt: seen)
        await model.handle([.eligible(after), .finalized(after)], finalizedArtworkData: nil)
        let owners = Dictionary(uniqueKeysWithValues: try rows(store).map { ($0.title, $0.account) })
        #expect(owners == ["Before": "tester", "Late": "tester", "After": "someone"])
        await model.finishShutdown()
    }

    @Test(.timeLimit(.minutes(1))) func aPlayBeingSentIsNotHandedToAnotherAccount() async throws {
        let latch = Latch(), credentials = try await signedIn()
        let web = ScriptedWeb.session { _, body in
            if body.contains("track.scrobble") { await latch.wait() }
            return (200, [:], Data(#"{"scrobbles":{"@attr":{"accepted":"1","ignored":"0"}}}"#.utf8))
        }
        let store = try PersistenceStore(inMemory: true)
        store.enqueue(session("Sending"), account: "tester")
        let model = try model(web, credentials: credentials, store: store)
        model.start()
        try await wait("the request") { await latch.arrivals > 0 }
        model.lastFMUsername = "someone"
        let held = try #require(model.heldScrobbleOwners(in: try rows(store)).first)
        let handover = Task { await model.sendHeldScrobbles(held) }
        // Not part of what was confirmed, so it stays where it is.
        store.enqueue(session("Newer", startedAt: .now.addingTimeInterval(-900)), account: "tester")
        try await Task.sleep(for: .milliseconds(50))
        await latch.open()
        await handover.value
        #expect(try rows(store).allSatisfy { $0.account == "tester" })
        await model.finishShutdown()
    }

    @Test(.timeLimit(.minutes(1))) func heldPlaysOnlyGoToTheAccountThatWasConfirmed() async throws {
        let credentials = try await signedIn()
        let store = try PersistenceStore(inMemory: true)
        store.enqueue(session(), account: "tester")
        let model = try model(ScriptedWeb.session { _, _ in (500, [:], Data()) }, credentials: credentials, store: store)
        model.lastFMUsername = "someone"
        let held = try #require(model.heldScrobbleOwners(in: try rows(store)).first)
        model.lastFMUsername = "third"
        await model.sendHeldScrobbles(held)
        #expect(try rows(store).first?.account == "tester")
        model.lastFMUsername = "someone"
        store.beginGeneration()
        await model.sendHeldScrobbles(held)
        #expect(try rows(store).first?.account == "tester")
        await model.finishShutdown()
    }

    @Test(.timeLimit(.minutes(1))) func playsThatCannotBeSavedAnywhereAreNotSent() async throws {
        let credentials = try await signedIn()
        let store = try PersistenceStore(inMemory: true)
        let model = try model(ScriptedWeb.session { _, _ in (500, [:], Data()) }, credentials: credentials, store: store)
        model.usingTemporaryStore = true
        model.lastFMUsername = "tester"
        let play = session()
        await model.handle([.eligible(play), .finalized(play)], finalizedArtworkData: nil)
        #expect(try rows(store).isEmpty)
        #expect(model.recentSessions.first?.scrobbleNote == .notSaved)
        await model.finishShutdown()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func nowPlayingStopsWhenPrivateModeStarts(goesPrivate: Bool) async throws {
        let log = Log(), credentials = try await signedIn()
        let web = ScriptedWeb.session { _, body in
            await log.add(body); return (200, [:], Data("{}".utf8))
        }
        let model = try model(web, credentials: credentials)
        model.preferences.sendNowPlaying = true
        var song = session(outcome: .active)
        song.accumulatedPlayTime = 0
        await model.handle([.started(song)], finalizedArtworkData: nil)
        if goesPrivate {
            model.setPrivate(until: nil)
            try await Task.sleep(for: .milliseconds(300))
            #expect(await log.bodies.isEmpty)
        } else {
            try await wait("Now Playing") { await log.bodies.contains { $0.contains("updateNowPlaying") } }
        }
        await model.finishShutdown()
    }

    @Test func cancellingASignInWithoutALoginSaysSignInIsNeeded() async throws {
        let credentials = CredentialStore(baseDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("AuraTests-\(UUID().uuidString)"))
        let model = try model(ScriptedWeb.session { _, _ in (500, [:], Data()) }, credentials: credentials)
        model.cancelLastFMAuthorization()
        try await wait("the status") { model.lastFMStatus == .authorizationExpired }
    }

    @Test func aNotificationOpensTheDashboardOnItsSection() async throws {
        let credentials = try await signedIn()
        let model = try model(ScriptedWeb.session { _, _ in (500, [:], Data()) }, credentials: credentials)
        var opened: [DashboardSection] = []
        model.openDashboard = { opened.append(model.selectedSection) }
        NotificationCenter.default.post(name: .auraOpenSection, object: nil, userInfo: ["section": DashboardSection.queue.rawValue])
        try await wait("the window") { !opened.isEmpty }
        #expect(opened == [.queue])
    }

    @Test func clearedPlaysCannotComeBackFromTheCheckpoint() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let checkpoints = SessionCheckpointStore(storeURL: folder.appendingPathComponent("Aura.store"))
        let tracker = PlaybackSessionTracker.Checkpoint(
            active: session("Playing"), observedAt: .now, finished: [.init(session: session("Ended"), endedAt: .now)])
        checkpoints.save(.init(tracker: tracker, approvedSessionIDs: []))
        checkpoints.forgetFinishedSessions()
        let left = try #require(checkpoints.load())
        #expect(left.tracker.finished.isEmpty)
        #expect(left.tracker.active?.track.title == "Playing")
        checkpoints.save(.init(tracker: .init(active: nil, observedAt: .now, finished: tracker.finished), approvedSessionIDs: []))
        checkpoints.forgetFinishedSessions()
        #expect(checkpoints.load() == nil)
    }

    /// Two copies sharing one database is what the wait prevents.
    @Test(.timeLimit(.minutes(1))) func reopeningWaitsForTheOldCopyToExit() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Aura restart \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appendingPathComponent("opened").path
        let old = Process()
        old.executableURL = URL(fileURLWithPath: "/bin/sleep")
        old.arguments = ["30"]
        try old.run()
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = AppModel.relaunchArguments(waitingFor: old.processIdentifier, opening: marker, with: "/usr/bin/touch")
        try helper.run()
        try await Task.sleep(for: .milliseconds(500))
        #expect(!FileManager.default.fileExists(atPath: marker))
        old.terminate()
        old.waitUntilExit()
        try await wait("the app to reopen") { FileManager.default.fileExists(atPath: marker) }
    }
}

struct DashboardLinkTests {
    @Test func theAppsOwnLinkOpensItsWindow() { #expect(AuraDeepLink(url: AuraDeepLink.dashboardURL) == .dashboard) }
}
