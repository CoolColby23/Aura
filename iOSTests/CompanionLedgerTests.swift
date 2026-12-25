import AuraCore
import Foundation
import XCTest

@testable import AuraiOS

final class CompanionLedgerTests: XCTestCase {
    private var directory: URL!
    private var url: URL { directory.appendingPathComponent("ledger.json") }
    private let device = UUID()
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func observed(_ played: TimeInterval, title: String = "Track", at offset: TimeInterval = 0) -> PlaybackEvidence {
        PlaybackEvidence(
            deviceID: device, sourceTrackID: "song",
            metadata: .init(title: title, artist: "Artist", duration: 200, startedAt: start.addingTimeInterval(offset)),
            observedPlayTime: played, origin: .observed, confidence: .strong, capturedAt: start.addingTimeInterval(offset + played))
    }
    private func openStore() async throws -> CompanionStore {
        let store = CompanionStore(fileURL: url)
        try await store.establishBaselineIfNeeded(.init(establishedAt: start.addingTimeInterval(-60)))
        return store
    }
    private func onDisk() async -> CompanionSnapshot { await CompanionStore(fileURL: url).current() }

    func testLongPlayKeepsOneRecordAndQueuesAtOnce() async throws {
        let store = try await openStore()
        for second in 0..<100 { _ = try await store.ingest(observed(TimeInterval(second))) }
        let listening = await store.current()
        XCTAssertEqual(listening.listens.map(\.state), [.listening])
        XCTAssertEqual(listening.listens.first?.evidence.count, 1)
        // Reaching the threshold is written immediately, not on the next interval.
        _ = try await store.ingest(observed(100))
        let saved = await onDisk()
        XCTAssertEqual(saved.listens.map(\.state), [.queued])
        XCTAssertEqual(saved.listens.first?.evidence.first?.observedPlayTime, 100)
    }

    func testProgressIsHeldBackThenFlushed() async throws {
        let store = try await openStore()
        _ = try await store.ingest(observed(1))
        _ = try await store.ingest(observed(20))
        var saved = await onDisk()
        XCTAssertEqual(saved.listens.first?.evidence.first?.observedPlayTime, 1)
        try await store.flush()
        saved = await onDisk()
        XCTAssertEqual(saved.listens.first?.evidence.first?.observedPlayTime, 20)
    }

    func testOversizedLedgerShrinksWithoutLosingPlaysOrOtherEvidence() async throws {
        let reconciled = PlaybackEvidence(
            deviceID: device, sourceTrackID: "song", metadata: observed(0).originalMetadata,
            observedPlayTime: nil, origin: .reconciled, confidence: .probable, capturedAt: start)
        var listen = CanonicalListen(
            id: "old", evidence: (0..<500).map { observed(TimeInterval($0)) } + [reconciled], metadata: observed(0).originalMetadata, state: .submitted)
        listen.submittedAt = start
        var fixture = CompanionSnapshot.empty
        fixture.listens = [listen]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(fixture).write(to: url)
        let loaded = await CompanionStore(fileURL: url).current()
        XCTAssertEqual(loaded.listens.map(\.id), ["old"])
        XCTAssertEqual(loaded.listens.first?.state, .submitted)
        XCTAssertEqual(loaded.listens.first?.submittedAt, start)
        XCTAssertEqual(loaded.listens.first?.evidence.map(\.origin), [.observed, .reconciled])
        XCTAssertEqual(loaded.listens.first?.evidence.first?.observedPlayTime, 499)
    }

    func testCorrectingTheSongThatIsPlayingSurvivesFurtherCapture() async throws {
        let store = try await openStore()
        let listen = try await store.ingest(observed(10))
        try await store.correct(id: listen.id, title: "Better Title", artist: "Artist", album: nil)
        _ = try await store.ingest(observed(120))
        let state = await store.current()
        XCTAssertEqual(state.listens.count, 1)
        XCTAssertEqual(state.listens.first?.canonicalMetadata.title, "Better Title")
        XCTAssertEqual(state.listens.first?.state, .queued)
    }

    func testPlayHeardInPrivateModeStaysPrivateAfterwards() async throws {
        let store = try await openStore()
        try await store.setPrivateMode(true)
        _ = try await store.ingest(observed(10))
        try await store.setPrivateMode(false)
        _ = try await store.ingest(observed(150))
        let state = await store.current()
        XCTAssertEqual(state.listens.map(\.state), [.privateListen])
    }

    func testUnansweredSubmissionIsSettledOnlyByLastFMHistory() {
        var listen = CanonicalListen(id: "a", evidence: [], metadata: observed(0).originalMetadata, state: .submitting)
        func track(_ offset: TimeInterval) -> CompanionLastFMTrack {
            .init(title: "Any", artist: "Any", album: nil, artworkURL: nil, playedAt: start.addingTimeInterval(offset), isNowPlaying: false)
        }
        let later = start.addingTimeInterval(7_200)
        func outcome(_ tracks: [CompanionLastFMTrack], _ now: Date) -> SubmissionReconciliation.Outcome {
            SubmissionReconciliation.outcome(for: listen, tracks: tracks, now: now)
        }
        XCTAssertEqual(outcome([track(0), track(-500)], later), .submitted(start))
        XCTAssertEqual(outcome([track(900), track(-500)], later), .missing)
        XCTAssertEqual(outcome([track(900)], later), .unknown, "History does not reach the play")
        XCTAssertEqual(outcome([track(900), track(-500)], start.addingTimeInterval(300)), .unknown, "Too soon")
        XCTAssertEqual(outcome([], later), .unknown)
        listen.state = .queued
        XCTAssertEqual(outcome([track(0)], later), .unknown)
    }

    func testLastFMErrorsAreSortedByWhatTheyProve() {
        func failure(_ code: Int) -> CompanionLastFMError? { CompanionLastFMClient.failure(in: ["error": code, "message": "m"]) }
        for code in [4, 9, 10, 14, 15, 17, 26] {
            XCTAssertEqual(failure(code)?.needsReconnection, true)
            XCTAssertTrue(CompanionSubmissionRetryPolicy.isSafeToRetry(failure(code)!))
        }
        for code in [6, 7, 13] { XCTAssertEqual(failure(code)?.isTerminal, true) }
        for code in [11, 16, 29] { XCTAssertTrue(CompanionSubmissionRetryPolicy.isSafeToRetry(failure(code)!)) }
        // "Operation failed" does not say whether the play was recorded.
        XCTAssertFalse(CompanionSubmissionRetryPolicy.isSafeToRetry(failure(8)!))
        XCTAssertNotNil(CompanionLastFMClient.failure(in: ["error": 9]), "An error without a message is still an error")
        XCTAssertNil(CompanionLastFMClient.failure(in: ["scrobbles": [:]]))
    }

    func testLibraryScanOffersOnlyPlaysGainedSinceTheLastScan() {
        XCTAssertEqual(AppleMusicEvidenceSource.newPlays(total: 97, known: nil, isFullScan: true), 97)
        XCTAssertEqual(AppleMusicEvidenceSource.newPlays(total: 97, known: nil, isFullScan: false), 1)
        XCTAssertEqual(AppleMusicEvidenceSource.newPlays(total: 98, known: 97, isFullScan: true), 1)
        XCTAssertEqual(AppleMusicEvidenceSource.newPlays(total: 100, known: 97, isFullScan: true), 3)
        XCTAssertEqual(AppleMusicEvidenceSource.newPlays(total: 97, known: 97, isFullScan: true), 1)
    }

    @MainActor func testLatestPageJoinsLoadedHistoryUnlessThereIsAGap() {
        func track(_ time: TimeInterval) -> CompanionLastFMTrack {
            .init(title: "\(time)", artist: "A", album: nil, artworkURL: nil, playedAt: Date(timeIntervalSince1970: time), isNowPlaying: false)
        }
        let loaded = [track(30), track(20), track(10)]
        XCTAssertEqual(CompanionAppModel.merge(latest: [track(40), track(30)], into: loaded)?.map(\.title), ["40.0", "30.0", "20.0", "10.0"])
        XCTAssertNil(CompanionAppModel.merge(latest: [track(60), track(50)], into: loaded))
        XCTAssertNil(CompanionAppModel.merge(latest: [], into: loaded))
    }
}
