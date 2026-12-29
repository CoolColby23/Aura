import SwiftData
import SwiftUI

enum QueueFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case waiting = "Waiting"
    case blocked = "Needs Attention"

    var id: String { rawValue }

    func includes(_ record: ScrobbleRecord) -> Bool {
        switch self {
        case .all: record.state != .submitted
        case .waiting: record.state == .pending || record.state == .retrying
        case .blocked: record.state == .permanentlyFailed
        }
    }
}

/// Why the whole queue is standing still, as opposed to one play failing.
enum QueueHold: Equatable {
    case privateMode, lastFMOff, needsReconnection

    static func current(isPrivate: Bool, lastFMEnabled: Bool, status: ServiceStatus) -> QueueHold? {
        if isPrivate { return .privateMode }
        if !lastFMEnabled { return .lastFMOff }
        return status == .authorizationExpired ? .needsReconnection : nil
    }

    var symbol: String { self == .privateMode ? "eye.slash.fill" : "pause.circle.fill" }
    var title: String {
        switch self {
        case .privateMode: "Paused by Private Mode"
        case .lastFMOff: "Last.fm is turned off"
        case .needsReconnection: "Last.fm needs to be reconnected"
        }
    }
    var message: String {
        switch self {
        case .privateMode: "These plays stay on this Mac and are sent when Private Mode ends."
        case .lastFMOff: "These plays stay on this Mac and are sent when you turn Last.fm back on."
        case .needsReconnection: "These plays stay on this Mac and are sent once you connect your account again."
        }
    }
}

struct QueueView: View {
    @Environment(AppModel.self) private var model
    @Query(sort: \ScrobbleRecord.startedAt, order: .reverse) private var records: [ScrobbleRecord]
    @State private var pendingRemoval: QueueRemoval?
    @State private var correction: QueueCorrection?
    @State private var filter: QueueFilter = .all
    @State private var searchText = ""
    @State private var confirmingRetryAll = false
    @State private var confirmingRemoveBlocked = false
    @State private var pendingTransfer: HeldPlays?

    var body: some View {
        // Read once per render: each of these filters the full query result.
        let queued = queuedRecords
        let visible = visibleRecords
        let blocked = queued.count { $0.state == .permanentlyFailed }
        let sharedError = blocked > 0 ? commonError(in: queued) : nil
        let held = model.heldScrobbleOwners(in: queued)
        AuraPage(title: "Pending Plays", subtitle: subtitle(queued: queued, blocked: blocked)) {
            if !queued.isEmpty {
                Button("Retry All", systemImage: "arrow.clockwise") { confirmingRetryAll = true }
                    .auraButton()
            }
        } content: {
            if !queued.isEmpty, let hold = model.queueHold {
                AuraCallout(symbol: hold.symbol, tint: BrandColors.warning, title: hold.title, message: hold.message) {
                    switch hold {
                    case .privateMode:
                        Button("Resume Sharing") { model.endPrivateMode() }.auraButton()
                    case .lastFMOff, .needsReconnection:
                        Button("Last.fm Settings") { model.openSettings(.lastFM) }.auraButton()
                    }
                }
            }
            ForEach(held) { plays in
                AuraCallout(
                    symbol: "person.crop.circle.badge.questionmark",
                    tint: BrandColors.warning,
                    title: plays.title,
                    message: plays.message(account: model.lastFMUsername)
                ) {
                    Button("Send to \(model.lastFMUsername)…") { pendingTransfer = plays }.auraButton()
                }
            }
            if blocked > 0 {
                AuraCallout(
                    symbol: "exclamationmark.triangle.fill",
                    tint: BrandColors.warning,
                    title: "\(blocked) \(blocked == 1 ? "play needs" : "plays need") attention",
                    message: sharedError ?? "Correct the details and retry, or remove them."
                ) {
                    if filter != .blocked {
                        Button("Show") { filter = .blocked }
                            .auraButton()
                            .accessibilityLabel("Show the \(blocked) plays that need attention")
                    }
                    Button("Last.fm Settings") { model.openSettings(.lastFM) }
                        .auraButton()
                }
            }

            if queued.isEmpty {
                AuraEmptyState(
                    symbol: "checkmark",
                    title: "Everything is synced",
                    message: "If Last.fm is unavailable, finished plays wait here and retry automatically."
                )
                .padding(.top, BrandSpacing.xxl)
            } else if visible.isEmpty {
                AuraEmptyState(
                    symbol: "line.3.horizontal.decrease",
                    title: "No matching plays",
                    message: searchText.isEmpty
                        ? "None of the \(queued.count) pending plays are in “\(filter.rawValue)”."
                        : "No pending plays match “\(searchText)”."
                ) {
                    Button("Show All Pending Plays") {
                        filter = .all
                        searchText = ""
                    }
                    .auraButton()
                }
            } else {
                RowGroup {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, record in
                        if index > 0 { RowDivider(inset: BrandMetrics.rowArtwork + BrandMetrics.cardContentSpacing) }
                        QueueRow(
                            record: record,
                            isHeld: !model.lastFMUsername.isEmpty && !record.belongs(to: model.lastFMUsername),
                            showsInlineError: record.state != .permanentlyFailed || record.lastError != sharedError
                        ) {
                            queueActions(for: record)
                        }
                        .contextMenu { queueActions(for: record) }
                    }
                }
                .accessibilityIdentifier("queue.list")
            }
        }
        .modifier(QueueTools(isShown: !queued.isEmpty, searchText: $searchText, filter: $filter, hasBlocked: blocked > 0) { confirmingRemoveBlocked = true })
        .confirmationDialog(
            "Retry every pending play now?",
            isPresented: $confirmingRetryAll,
            titleVisibility: .visible
        ) {
            Button("Retry \(queued.count) \(queued.count == 1 ? "Play" : "Plays")") {
                model.retryAllScrobbles()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears each play's backoff and error, including plays that previously stopped retrying.")
        }
        .confirmationDialog(
            pendingTransfer.map { "Send \($0.countText) to \($0.account)?" } ?? "",
            isPresented: Binding(get: { pendingTransfer != nil }, set: { if !$0 { pendingTransfer = nil } }),
            titleVisibility: .visible,
            presenting: pendingTransfer
        ) { plays in
            Button("Send to \(plays.account)") { Task { await model.sendHeldScrobbles(plays) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("They are added to that Last.fm profile. Aura can’t move or remove them afterward.")
        }
        .confirmationDialog(
            "Remove every play that needs attention?",
            isPresented: $confirmingRemoveBlocked,
            titleVisibility: .visible
        ) {
            Button("Remove \(blocked) \(blocked == 1 ? "Play" : "Plays")", role: .destructive) {
                model.removeBlockedScrobbles()
                if filter == .blocked { filter = .all }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Aura stops trying to scrobble them. Plays that are still retrying are kept.")
        }
        .confirmationDialog(
            "Remove this pending play?",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { removal in
            Button("Remove \(removal.title)", role: .destructive) {
                model.removeScrobble(id: removal.id)
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { removal in
            Text("This stops Aura from retrying “\(removal.title)” with Last.fm.")
        }
        .sheet(item: $correction) { draft in
            QueueCorrectionView(draft: draft) { updated in
                let isSaved = model.correctScrobble(
                    id: updated.id,
                    title: updated.title,
                    artist: updated.artist,
                    album: updated.album
                )
                if isSaved { correction = nil }
                return isSaved
            }
        }
    }

    private var queuedRecords: [ScrobbleRecord] { records.filter { $0.state != .submitted } }

    private var visibleRecords: [ScrobbleRecord] {
        let matchingFilter = records.filter(filter.includes)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return matchingFilter }
        return matchingFilter.filter { record in
            [record.title, record.artist, record.album ?? ""].contains {
                $0.localizedCaseInsensitiveContains(query)
            }
        }
    }

    /// Says when the queue moves on its own, so the page never implies the
    /// person has to do something when Aura is already handling it.
    private func subtitle(queued: [ScrobbleRecord], blocked: Int) -> String {
        guard !queued.isEmpty else {
            return "Plays that couldn’t reach Last.fm wait here and retry on their own."
        }
        let waiting = "\(queued.count) \(queued.count == 1 ? "play is" : "plays are") waiting for Last.fm."
        if blocked > 0 {
            return "\(waiting) \(blocked) \(blocked == 1 ? "needs" : "need") a correction before \(blocked == 1 ? "it" : "they") can be submitted."
        }
        if model.queueHold != nil { return waiting }
        // Key on the scheduled attempt, not the state: a retryable failure stays
        // `.pending` with a future `nextAttemptAt`.
        let next =
            queued
            .filter { ($0.state == .pending || $0.state == .retrying) && $0.belongs(to: model.lastFMUsername) }
            .map(\.nextAttemptAt)
            .min()
        // Everything left belongs to another account, so nothing is being retried.
        guard let next else { return waiting }
        guard next > .now else { return "\(waiting) Aura keeps retrying in the background." }
        return "\(waiting) Next attempt around \(next.formatted(date: .omitted, time: .shortened))."
    }

    private func commonError(in queued: [ScrobbleRecord]) -> String? {
        let errors = queued.compactMap(\.lastError)
        guard let first = errors.first, errors.count == queued.count, errors.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    @ViewBuilder
    private func queueActions(for record: ScrobbleRecord) -> some View {
        if record.state == .permanentlyFailed {
            Button("Edit and Retry…", systemImage: "pencil") { requestCorrection(of: record) }
            Button("Retry Without Changes", systemImage: "arrow.clockwise") { model.retryScrobble(id: record.id) }
        }
        Button("Remove…", systemImage: "trash", role: .destructive) { requestRemoval(of: record) }
    }

    private func requestRemoval(of record: ScrobbleRecord) {
        pendingRemoval = QueueRemoval(id: record.id, title: record.title)
    }

    private func requestCorrection(of record: ScrobbleRecord) {
        correction = QueueCorrection(
            id: record.id,
            title: record.title,
            artist: record.artist,
            album: record.album ?? ""
        )
    }
}

/// Search and filters, only while there is something to search.
private struct QueueTools: ViewModifier {
    let isShown: Bool
    @Binding var searchText: String
    @Binding var filter: QueueFilter
    let hasBlocked: Bool
    let removeBlocked: () -> Void

    func body(content: Content) -> some View {
        if isShown {
            content
                .searchable(text: $searchText, prompt: "Search title, artist, or album")
                .toolbar {
                    ToolbarItemGroup {
                        Picker("Show", selection: $filter) {
                            ForEach(QueueFilter.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        Menu("More", systemImage: "ellipsis") {
                            Button("Remove All That Need Attention…", systemImage: "trash", role: .destructive, action: removeBlocked)
                                .disabled(!hasBlocked)
                        }
                        .menuIndicator(.hidden)
                    }
                }
        } else {
            content
        }
    }
}

/// Plays that wait for an account other than the one signed in.
struct HeldPlays: Identifiable, Equatable {
    /// `nil` when the plays were queued before Aura kept track of accounts.
    let owner: String?
    let count: Int
    /// What the person is shown and confirms: the signed-in account, these plays,
    /// and the stored data they came from.
    var account = ""
    var recordIDs: Set<UUID> = []
    var generation = 0
    var id: String { owner?.lowercased() ?? "" }

    var countText: String { "\(count) \(count == 1 ? "play" : "plays")" }
    var title: String {
        guard let owner else { return "\(countText) from before this update" }
        return "\(countText) for \(owner)"
    }
    func message(account: String) -> String {
        guard let owner else {
            return "Earlier versions didn’t record which Last.fm account a waiting play was for. Confirm that these belong to \(account)."
        }
        return "Sign in as \(owner) to send them, or send them to \(account) instead."
    }
}

private struct QueueRemoval: Identifiable {
    let id: UUID
    let title: String
}

private struct QueueRow<Actions: View>: View {
    let record: ScrobbleRecord
    /// Waiting for a different account, so nothing is being retried.
    let isHeld: Bool
    let showsInlineError: Bool
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: BrandMetrics.cardContentSpacing) {
            QueuedCover(record: record)
            VStack(alignment: .leading, spacing: 1) {
                Text(record.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(record.album.map { "\(record.artist) · \($0)" } ?? record.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if showsInlineError, let error = record.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(record.state == .permanentlyFailed ? BrandColors.error : .secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: BrandMetrics.cardContentSpacing)
            VStack(alignment: .trailing, spacing: BrandSpacing.xs) {
                Label(isHeld ? "On hold" : record.stateRaw.queueDisplayName, systemImage: isHeld ? "pause.circle" : symbol)
                    .font(.callout)
                    .foregroundStyle(isHeld ? BrandColors.neutral : tint)
                Text(timingDetail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .frame(width: BrandMetrics.rowTrailingColumn, alignment: .trailing)
            .accessibilityElement(children: .combine)
            Menu("Actions", systemImage: "ellipsis.circle", content: actions)
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .labelStyle(.iconOnly)
                .fixedSize()
                .foregroundStyle(.secondary)
                .accessibilityLabel("Actions for \(record.title)")
        }
        .padding(.vertical, BrandSpacing.sm)
        .contentShape(.rect)
    }

    private var timingDetail: String {
        if !isHeld, record.state != .permanentlyFailed, record.nextAttemptAt > .now {
            return "Retry \(record.nextAttemptAt.formatted(date: .omitted, time: .shortened))"
        }
        return record.startedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    private var symbol: String {
        switch record.state {
        case .pending: "clock"
        case .retrying: "arrow.clockwise"
        case .permanentlyFailed: "exclamationmark.triangle.fill"
        case .submitted: "checkmark.circle.fill"
        }
    }

    private var tint: Color {
        switch record.state {
        case .pending: BrandColors.neutral
        case .retrying: BrandColors.warning
        case .permanentlyFailed: BrandColors.error
        case .submitted: BrandColors.success
        }
    }
}

/// The queue keeps no artwork, so the cover comes from the same play in History.
private struct QueuedCover: View {
    @Query private var plays: [ActivityRecord]

    init(record: ScrobbleRecord) {
        let startedAt = record.startedAt, title = record.title
        // A corrected title no longer matches History, so prefer the direct link.
        var descriptor =
            if let id = record.activityID {
                FetchDescriptor<ActivityRecord>(predicate: #Predicate { $0.id == id })
            } else {
                FetchDescriptor<ActivityRecord>(predicate: #Predicate { $0.startedAt == startedAt && $0.title == title })
            }
        descriptor.fetchLimit = 1
        _plays = Query(descriptor)
    }

    var body: some View {
        CoverOf(plays: plays, size: BrandMetrics.rowArtwork) { _ in true }
    }
}

private extension String {
    var queueDisplayName: String {
        switch self {
        case "permanentlyFailed": "Needs attention"
        case "retrying": "Retrying"
        case "pending": "Waiting"
        default: capitalized
        }
    }
}
