import Foundation
import SwiftData
import Testing

@testable import Aura

@MainActor
@Suite("Scrobble queue reliability")
struct ScrobbleQueueReliabilityTests {
    private final class TestTime: @unchecked Sendable { var now = Date(timeIntervalSince1970: 100_000) }

    private func fill(_ store: PersistenceStore, count: Int) {
        for index in 0..<count {
            store.enqueue(
                PlaybackSession(
                    id: UUID(),
                    track: .init(
                        identity: .init(persistentID: "\(index)"), title: "Track \(index)", artist: "Artist", album: nil,
                        duration: 180, source: .localFile, appleMusicURL: nil, artworkReference: nil),
                    startedAt: Date(timeIntervalSince1970: 1_000 + Double(index)), accumulatedPlayTime: 180, lastPosition: 180,
                    eligibility: .eligible, outcome: .played),
                now: Date(timeIntervalSince1970: 1_000))
        }
    }

    private func rows(_ store: PersistenceStore) throws -> [ScrobbleRecord] {
        try store.context.fetch(FetchDescriptor<ScrobbleRecord>(sortBy: [SortDescriptor(\.startedAt)]))
    }

    @Test func aLongOutageNeverTurnsAPlayIntoAFailure() async throws {
        let store = try PersistenceStore(inMemory: true)
        fill(store, count: 1)
        let time = TestTime(), client = ScriptedSubmitter(.transport("Offline"))
        let queue = ScrobbleQueue(store: store, client: client, now: { time.now })
        for _ in 0..<40 {
            await queue.process()
            time.now += 3_700
        }
        let record = try #require(rows(store).first)
        #expect(record.attempts == 40)
        #expect(record.state == .pending)
        await client.set(nil)
        await queue.process()
        #expect(record.state == .submitted)
    }

    @Test func anOutageStopsTheDrainInsteadOfTimingOutEveryPlay() async throws {
        let store = try PersistenceStore(inMemory: true)
        fill(store, count: 30)
        let time = TestTime(), client = ScriptedSubmitter(.transport("Offline"))
        let queue = ScrobbleQueue(store: store, client: client, now: { time.now })
        await queue.process()
        await queue.process()
        #expect(await client.count == 1)
        #expect(try rows(store).filter { $0.attempts > 0 }.count == 1)
        await client.set(nil)
        time.now += 301
        await queue.process()
        #expect(try rows(store).allSatisfy { $0.state == .submitted })
    }

    @Test func anExpiredAccountHoldsEveryPlayUntouchedAndReconnectingSendsThem() async throws {
        let store = try PersistenceStore(inMemory: true)
        fill(store, count: 5)
        let time = TestTime(), client = ScriptedSubmitter(.api(9, "Invalid session key"))
        let queue = ScrobbleQueue(store: store, client: client, now: { time.now })
        for _ in 0..<5 { await queue.process(); time.now += 4_000 }
        #expect(await client.count == 1)
        #expect(try rows(store).allSatisfy { $0.state == .pending && $0.attempts == 0 })
        await client.set(nil)
        queue.resume()
        await queue.process()
        #expect(try rows(store).allSatisfy { $0.state == .submitted })
    }

    @Test func nothingIsSentWhileSubmissionIsHeld() async throws {
        let store = try PersistenceStore(inMemory: true)
        fill(store, count: 3)
        let client = ScriptedSubmitter(nil)
        let queue = ScrobbleQueue(store: store, client: client)
        var held = true
        queue.canSubmit = { !held }
        await queue.process()
        #expect(await client.count == 0)
        held = false
        await queue.process()
        #expect(await client.count == 3)
    }

    @Test func playsAbandonedByTheOldAttemptLimitAreRearmed() throws {
        let store = try PersistenceStore(inMemory: true)
        fill(store, count: 2)
        let records = try rows(store)
        records[0].state = .permanentlyFailed; records[0].attempts = 10
        records[1].state = .permanentlyFailed; records[1].attempts = 1
        #expect(store.rearmScrobblesAbandonedByAttemptLimit() == 1)
        #expect(records[0].state == .pending)
        #expect(records[1].state == .permanentlyFailed)
    }
}

private actor ScriptedSubmitter: ScrobbleSubmitting {
    private var error: LastFMError?
    private(set) var count = 0
    init(_ error: LastFMError?) { self.error = error }
    func set(_ error: LastFMError?) { self.error = error }
    func scrobble(title: String, artist: String, album: String?, duration: Double, startedAt: Date) async throws {
        count += 1
        if let error { throw error }
    }
}

struct QueueHoldTests {
    @Test func explainsTheReasonThatMustBeFixedFirst() {
        #expect(QueueHold.current(isPrivate: true, lastFMEnabled: false, status: .authorizationExpired) == .privateMode)
        #expect(QueueHold.current(isPrivate: false, lastFMEnabled: false, status: .disabled) == .lastFMOff)
        #expect(QueueHold.current(isPrivate: false, lastFMEnabled: true, status: .authorizationExpired) == .needsReconnection)
        #expect(QueueHold.current(isPrivate: false, lastFMEnabled: true, status: .connected) == nil)
        #expect(QueueHold.current(isPrivate: false, lastFMEnabled: true, status: .offline) == nil)
    }
}
