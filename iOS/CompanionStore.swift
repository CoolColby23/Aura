import AuraCore
import Foundation

struct CompanionSnapshot: Codable, Sendable {
    var baseline: CaptureBaseline?
    var cursor: ReconciliationCursor?
    var listens: [CanonicalListen]
    var privateMode: Bool
    var privateModeEffectiveAt: Date?
    var diagnostics: [DiagnosticEntry]

    static let empty = CompanionSnapshot(baseline: nil, cursor: nil, listens: [], privateMode: false, privateModeEffectiveAt: nil, diagnostics: [])
}

struct DiagnosticEntry: Identifiable, Codable, Sendable {
    let id: UUID
    let date: Date
    let category: String
    let message: String
    init(category: String, message: String) { id = UUID(); date = .now; self.category = category; self.message = message }
}

enum CompanionStoreError: LocalizedError {
    case invalidScrobbleMetadata, ambiguousListenID

    var errorDescription: String? {
        switch self {
        case .invalidScrobbleMetadata: "A title and artist are required before retrying this scrobble."
        case .ambiguousListenID: "Legacy listens share an ID. Back up the ledger and follow the compatibility recovery runbook before retrying these plays."
        }
    }
}

actor CompanionStore {
    /// Listening progress alone changes about once a second. Writing it this
    /// often is enough: a crash loses at most this much progress, never a play.
    private static let progressWriteInterval: TimeInterval = 15
    private let fileURL: URL
    private var snapshot: CompanionSnapshot
    private var lastWrite = Date.distantPast
    private var hasUnwrittenProgress = false

    init(fileURL: URL? = nil) {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let currentURL = applicationSupport.appendingPathComponent("Aura", isDirectory: true).appendingPathComponent("ledger.json")
        let legacyURL = applicationSupport.appendingPathComponent("AuraCompanion", isDirectory: true).appendingPathComponent("ledger.json")
        self.fileURL = fileURL ?? currentURL
        let readableURL = fileURL ?? ([currentURL, legacyURL].first { FileManager.default.isReadableFile(atPath: $0.path) } ?? currentURL)
        if let data = try? Data(contentsOf: readableURL) {
            if let decoded = try? JSONDecoder.companion.decode(CompanionSnapshot.self, from: data) {
                snapshot = decoded
                snapshot.listens = decoded.listens.map(EvidenceReducer.compact)
            } else {
                // A ledger this build cannot read is not an empty ledger. Starting
                // from `.empty` here would let the next persist() overwrite real
                // listens, so set the file aside first and keep it recoverable.
                snapshot = .empty
                quarantinedLedgerURL = Self.quarantine(readableURL)
            }
        } else {
            snapshot = .empty
        }
    }

    /// Set when the on-disk ledger could not be decoded and was preserved under a
    /// new name instead of being overwritten.
    private(set) var quarantinedLedgerURL: URL?

    private static func quarantine(_ url: URL) -> URL? {
        let stamp = ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
        let destination = url.deletingLastPathComponent()
            .appendingPathComponent("ledger-unreadable-\(stamp).json")
        do {
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        } catch {
            return nil
        }
    }

    func current() -> CompanionSnapshot { snapshot }

    func establishBaselineIfNeeded(_ baseline: CaptureBaseline) throws {
        guard snapshot.baseline == nil else { return }; snapshot.baseline = baseline
        snapshot.cursor = ReconciliationCursor(lastCheckedAt: baseline.establishedAt); try persist()
    }

    @discardableResult func ingest(_ evidence: PlaybackEvidence) throws -> CanonicalListen {
        let original = snapshot
        do {
            let listen = try ingestWithoutPersisting(evidence)
            let prior = original.listens.first { $0.id == listen.id }
            let isOnlyProgress =
                original.listens.count == snapshot.listens.count && prior?.state == listen.state
                && prior?.reviewReason == listen.reviewReason && prior?.canonicalMetadata == listen.canonicalMetadata
            let sinceWrite = Date.now.timeIntervalSince(lastWrite)
            if isOnlyProgress, (0..<Self.progressWriteInterval).contains(sinceWrite) {
                hasUnwrittenProgress = true
            } else {
                try persist()
            }
            return listen
        } catch {
            snapshot = original
            throw error
        }
    }

    /// Writes progress that `ingest` held back. Call before the app is suspended.
    func flush() throws {
        if hasUnwrittenProgress { try persist() }
    }

    func ingest(_ evidence: [PlaybackEvidence]) throws {
        guard !evidence.isEmpty else { return }
        let original = snapshot
        do {
            for item in evidence { _ = try ingestWithoutPersisting(item) }
            try persist()
        } catch {
            // Roll back the whole batch, including evidence staged before a
            // collision, so reconciliation cannot partly advance its ledger.
            snapshot = original
            throw error
        }
    }

    private func ingestWithoutPersisting(_ evidence: PlaybackEvidence) throws -> CanonicalListen {
        let metadata = evidence.originalMetadata
        let samePlay = snapshot.listens.filter {
            SamePlayWindow.contains($0.canonicalMetadata, metadata)
                && $0.canonicalMetadata.title.presenceNormalized == metadata.title.presenceNormalized
                && $0.canonicalMetadata.artist.presenceNormalized == metadata.artist.presenceNormalized
        }
        guard samePlay.allSatisfy({ match in snapshot.listens.count { $0.id == match.id } == 1 })
        else { throw CompanionStoreError.ambiguousListenID }
        let merger = DefaultEvidenceMerger(); let decision = merger.merge(evidence, into: snapshot.listens)
        let baseline = snapshot.baseline ?? CaptureBaseline(establishedAt: evidence.capturedAt)
        let eligibility = ScrobbleEligibilityPolicy.evaluate(evidence, baseline: baseline)
        let state: ListenState; let reason: ReviewReason?
        switch eligibility {
        case .eligible: state = snapshot.privateMode ? .privateListen : .queued; reason = nil
        case .review(let value): state = .review; reason = value
        case .ineligible: state = .dismissed; reason = nil
        case .listening: state = .listening; reason = nil
        }
        switch decision {
        case .merge(let id):
            let index = snapshot.listens.firstIndex(where: { $0.id == id })!
            var merged = EvidenceReducer.add(evidence, to: snapshot.listens[index])
            if merged.state == .listening || merged.state == .review { merged.state = state; merged.reviewReason = reason }
            snapshot.listens[index] = merged; return merged
        case .review(_, let mergeReason):
            let id = CanonicalListenIdentity.make(for: evidence)
            guard !snapshot.listens.contains(where: { $0.id == id }) else { throw CompanionStoreError.ambiguousListenID }
            let listen = CanonicalListen(id: id, evidence: [evidence], metadata: evidence.originalMetadata, state: .review, reviewReason: mergeReason)
            snapshot.listens.append(listen); return listen
        case .newListen(let id):
            guard !snapshot.listens.contains(where: { $0.id == id }) else { throw CompanionStoreError.ambiguousListenID }
            let listen = CanonicalListen(id: id, evidence: [evidence], metadata: evidence.originalMetadata, state: state, reviewReason: reason)
            snapshot.listens.append(listen); return listen
        }
    }

    func setCursor(_ cursor: ReconciliationCursor) throws { snapshot.cursor = cursor; try persist() }
    func setState(_ state: ListenState, for id: String, submittedAt: Date? = nil, failureReason: String? = nil) throws {
        guard snapshot.listens.filter({ $0.id == id }).count <= 1 else { throw CompanionStoreError.ambiguousListenID }
        guard let index = snapshot.listens.firstIndex(where: { $0.id == id }) else { return }
        snapshot.listens[index].state = state; snapshot.listens[index].submittedAt = submittedAt
        snapshot.listens[index].failureReason = failureReason
        try persist()
    }
    /// Hands a play back to the person because its earlier submission can be
    /// neither confirmed nor ruled out.
    func requireReview(_ reason: ReviewReason, for id: String) throws {
        guard snapshot.listens.filter({ $0.id == id }).count == 1,
            let index = snapshot.listens.firstIndex(where: { $0.id == id })
        else { return }
        snapshot.listens[index].state = .review
        snapshot.listens[index].reviewReason = reason
        try persist()
    }
    func setState(_ state: ListenState, for ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        for index in snapshot.listens.indices where ids.contains(snapshot.listens[index].id) {
            snapshot.listens[index].state = state
        }
        try persist()
    }
    func correct(id: String, title: String, artist: String, album: String?) throws {
        guard snapshot.listens.filter({ $0.id == id }).count <= 1 else { throw CompanionStoreError.ambiguousListenID }
        guard let index = snapshot.listens.firstIndex(where: { $0.id == id }) else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, !cleanArtist.isEmpty else {
            throw CompanionStoreError.invalidScrobbleMetadata
        }
        snapshot.listens[index].canonicalMetadata.title = cleanTitle
        snapshot.listens[index].canonicalMetadata.artist = cleanArtist
        let cleanAlbum = album?.trimmingCharacters(in: .whitespacesAndNewlines)
        snapshot.listens[index].canonicalMetadata.album = cleanAlbum?.isEmpty == false ? cleanAlbum : nil
        // A permanent rejection is about the metadata Last.fm saw. Correcting it
        // produces a different submission, so the play earns another attempt.
        if snapshot.listens[index].state == .failed, snapshot.listens[index].failureReason != nil {
            snapshot.listens[index].state = .queued
            snapshot.listens[index].failureReason = nil
        }
        try persist()
    }
    func setPrivateMode(_ enabled: Bool, effectiveAt: Date = .now) throws {
        snapshot.privateMode = enabled; snapshot.privateModeEffectiveAt = effectiveAt
        if enabled {
            for index in snapshot.listens.indices where [.listening, .queued].contains(snapshot.listens[index].state) {
                snapshot.listens[index].state = .privateListen
            }
        } else {
            // Part of this play was heard in Private Mode, so it stays private
            // even if it reaches the scrobble threshold afterwards.
            for index in snapshot.listens.indices where snapshot.listens[index].state == .listening {
                snapshot.listens[index].state = .privateListen
            }
        }
        try persist()
    }
    func log(_ category: String, _ message: String) throws {
        snapshot.diagnostics.append(.init(category: category, message: message))
        if snapshot.diagnostics.count > 1_000 { snapshot.diagnostics.removeFirst(snapshot.diagnostics.count - 1_000) }
        try persist()
    }

    func diagnosticsExport() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Aura-iOS-Diagnostics.json")
        let data = try JSONEncoder.pretty.encode(snapshot.diagnostics); try data.write(to: url, options: .atomic); return url
    }

    private func persist() throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder.ledger.encode(snapshot).write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        lastWrite = .now
        hasUnwrittenProgress = false
    }
}

private extension JSONEncoder {
    static var ledger: JSONEncoder {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; encoder.dateEncodingStrategy = .iso8601; return encoder
    }
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601; return encoder
    }
}
private extension JSONDecoder { static var companion: JSONDecoder { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder } }
