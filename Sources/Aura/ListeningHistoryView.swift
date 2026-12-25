import AppKit
import Charts
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct ListeningHistoryView: View {
    @State private var range = HistoryRange.period(.month)

    var body: some View { ListeningHistoryContent(range: $range) }
}

private struct ListeningHistoryContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.modelContext) private var modelContext
    /// The chosen range and the one before it, which comparisons need. History
    /// has no size limit, so only "All Time" loads all of it.
    @Query private var storedRecords: [ActivityRecord]
    @Binding private var range: HistoryRange
    @State private var years: [Int] = []
    @State private var reviewYear = Calendar.current.component(.year, from: .now)
    @State private var searchText = ""
    @State private var status: PlayStatus?
    @State private var tab: HistoryTab = .overview
    @State private var includeLastFMInActivity = false
    @State private var showingClearConfirmation = false
    @State private var exportDocument: HistoryCSVDocument?
    @State private var showingExporter = false

    init(range: Binding<HistoryRange>) {
        _range = range
        let (start, end) = range.wrappedValue.queryBounds()
        _storedRecords = Query(filter: #Predicate { $0.startedAt >= start && $0.startedAt < end }, sort: \.startedAt, order: .reverse)
    }

    private var records: [ActivityRecord] { storedRecords.withoutDemoPlays(unless: model.demoModeEnabled) }

    /// Every calendar year since the first play, newest first.
    private func loadYears() {
        var descriptor = FetchDescriptor<ActivityRecord>(sortBy: [SortDescriptor(\.startedAt)])
        descriptor.fetchLimit = 1
        guard let first = try? modelContext.fetch(descriptor).first?.startedAt else { return }
        let thisYear = Calendar.current.component(.year, from: .now)
        years = Array((min(Calendar.current.component(.year, from: first), thisYear)...thisYear).reversed())
    }

    private var hasNoHistory: Bool {
        records.isEmpty && ((try? modelContext.fetchCount(FetchDescriptor<ActivityRecord>())) ?? 0) == 0
    }

    var body: some View {
        Group {
            if hasNoHistory && !hasLastFMConnection && tab != .lastFM {
                AuraEmptyState(
                    title: "No listening history yet",
                    message: "Play music in a supported app and your private listening history will appear here."
                ) {
                    if model.preferences.lastFMEnabled == false {
                        Button("Connect Last.fm for History from Every Device") {
                            model.openSettings(.lastFM)
                        }
                        .auraButton(prominent: true)
                    }
                }
                .frame(maxHeight: .infinity)
            } else {
                AuraPage(title: tab.pageTitle, subtitle: headerDetail) {
                    headerControls
                } content: {
                    switch tab {
                    case .overview:
                        overview
                    case .insights:
                        insights
                    case .review:
                        YearInReviewView(year: reviewYear)
                    case .activity:
                        if includeLastFMInActivity { lastFMRemoteSection }
                        historyList
                    case .lastFM:
                        lastFMRemoteSection
                    }
                }
            }
        }
        .searchable(text: $searchText, prompt: "Search title, artist, or album")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("History View", selection: $tab) {
                    ForEach(HistoryTab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("history.view-mode")
            }
            ToolbarItem {
                Menu("More", systemImage: "ellipsis") {
                    if tab == .lastFM || includeLastFMInActivity {
                        Button("Refresh Last.fm", systemImage: "arrow.clockwise") {
                            Task { await model.refreshLastFMRemoteHistory(force: true) }
                        }
                        .disabled(!hasLastFMConnection || model.lastFMRemoteTracksLoading)
                    }
                    if tab != .lastFM, tab != .review {
                        Button("Export Local History…", systemImage: "square.and.arrow.up") { exportLocalHistory() }
                            .help("Exports Aura’s local listening history matching the current filters. Last.fm scrobbles aren’t included.")
                            .disabled(exportableRecords.isEmpty)
                    }
                    Divider()
                    Button("Clear Listening History…", systemImage: "trash", role: .destructive) { showingClearConfirmation = true }
                        .disabled(hasNoHistory)
                }
                .menuIndicator(.hidden)
            }
        }
        .confirmationDialog(
            "Clear all listening history?",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear History", role: .destructive) { model.clearListeningHistory() }
        } message: {
            Text("This permanently removes local listening activity. It does not change Last.fm history.")
        }
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: .commaSeparatedText,
            defaultFilename: "Aura-Local-History"
        ) { _ in exportDocument = nil }
        .task(id: records.last?.id) { loadYears() }
        .task(id: tab == .lastFM || includeLastFMInActivity) {
            if tab == .lastFM || includeLastFMInActivity {
                await model.refreshLastFMRemoteHistory()
            }
        }
    }

    // MARK: Header

    @ViewBuilder
    private var headerControls: some View {
        switch tab {
        case .overview, .insights:
            rangePicker
        case .review:
            Picker("Year", selection: $reviewYear) {
                ForEach(years.isEmpty ? [reviewYear] : years, id: \.self) { Text(String($0)).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        case .activity:
            HStack(spacing: BrandSpacing.sm) {
                Menu {
                    Picker("Status", selection: $status) {
                        Text("All Plays").tag(PlayStatus?.none)
                        ForEach(PlayStatus.allCases) { Text($0.rawValue).tag(PlayStatus?.some($0)) }
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Toggle("Include Last.fm Scrobbles", isOn: $includeLastFMInActivity)
                } label: {
                    Label(status?.rawValue ?? "Filter", systemImage: "line.3.horizontal.decrease")
                }
                .menuStyle(.button)
                .auraButton()
                .fixedSize()
                rangePicker
            }
        case .lastFM:
            if model.lastFMRemoteTracksLoading {
                ProgressView().controlSize(.small)
            } else {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await model.refreshLastFMRemoteHistory(force: true) }
                }
                .auraButton()
                .disabled(!hasLastFMConnection)
            }
        }
    }

    private var rangePicker: some View { HistoryRangePicker(range: $range, years: years) }

    private var headerDetail: String {
        switch tab {
        case .overview, .insights:
            return "\(range.sentence) on this Mac. It never leaves this Mac."
        case .review:
            return "Your listening for the whole year. It never leaves this Mac."
        case .activity:
            return "Every play Aura recorded, newest first."
        case .lastFM:
            if model.lastFMUsername.isEmpty {
                return "Connect Last.fm to see scrobbles from your phone and other devices."
            }
            if let updated = model.lastFMRemoteTracksUpdatedAt {
                return "Recent scrobbles for \(model.lastFMUsername) from every device · Updated \(updated.formatted(date: .omitted, time: .shortened))"
            }
            return "Recent scrobbles for \(model.lastFMUsername), including other devices."
        }
    }

    private var hasLastFMConnection: Bool {
        model.preferences.lastFMEnabled && !model.lastFMUsername.isEmpty
    }

    // MARK: Overview

    @ViewBuilder
    private var overview: some View {
        let insights = extendedInsights
        let summary = self.summary
        let timeline = ListeningTimeline(
            dates: periodAndSearchRecords.filter(\.countsAsListen).map(\.startedAt), bounds: range.bounds())
        StatBand(
            items: [
                .init(
                    label: "Listens", value: insights.comparison.current.listens.formatted(),
                    delta: comparison(insights.comparison.listenDelta)),
                .init(
                    label: "Minutes", value: insights.comparison.current.minutes.formatted(),
                    delta: comparison(insights.comparison.minuteDelta)),
                .init(
                    label: "Artists", value: insights.comparison.current.uniqueArtists.formatted(),
                    delta: comparison(insights.comparison.artistDelta)),
                .init(
                    label: "Early skips",
                    value: insights.comparison.current.skipRate.formatted(.percent.precision(.fractionLength(0))),
                    delta: nil,
                    help:
                        "The share of eligible tracks changed before they reached the Last.fm listening threshold. Pauses and interrupted sessions are excluded."
                ),
            ],
            footnote: periodComparisonDetail(insights)
        )

        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 340), spacing: BrandMetrics.gridSpacing, alignment: .top)],
            alignment: .leading,
            spacing: BrandMetrics.gridSpacing
        ) {
            timelineChart(timeline)
            ChartSurface(title: "Top artists", caption: "By listens") {
                if summary.topArtists.isEmpty {
                    Text("No played tracks in this period.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 180, alignment: .center)
                } else {
                    RankedList(
                        items: summary.topArtists.map { RankedListen(name: $0.artist, detail: nil, plays: $0.plays) },
                        showsBars: true
                    )
                }
            }
        }

        if case .period = range { weeklyRecap }
    }

    private func timelineChart(_ timeline: ListeningTimeline) -> some View {
        ChartSurface(title: "Listens over time", caption: timeline.unitName) {
            Chart(timeline.bars) { bar in
                BarMark(x: .value("Date", bar.start, unit: timeline.unit), y: .value("Listens", bar.plays), width: .ratio(0.6))
                    .foregroundStyle(theme.primaryColor.gradient)
                    .clipShape(.rect(cornerRadius: 4, style: .continuous))
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: min(timeline.bars.count, 7))) { _ in
                    AxisValueLabel(format: timeline.labelFormat)
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) {
                    AxisGridLine().foregroundStyle(BrandColors.hairline)
                    AxisValueLabel()
                }
            }
            .frame(height: 180)
            .accessibilityLabel("Listens over time, \(timeline.unitName.lowercased()), using the active filters")
        }
    }

    private var weeklyRecap: some View {
        let recap = WeeklyListeningRecap(records: records)
        return AuraSection(title: "This week", detail: "The last seven days, ready to share.") {
            Button("Copy Recap", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(recap.shareText, forType: .string)
            }
            .auraButton()
            .controlSize(.small)
            .disabled(recap.listens == 0)
        } content: {
            VStack(alignment: .leading, spacing: BrandSpacing.md) {
                if recap.listens == 0 {
                    Text("Your weekly recap appears after you finish a listen.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text(recapHeadline(recap))
                        .font(BrandTypography.cardTitle)
                        .fixedSize(horizontal: false, vertical: true)
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 170), spacing: BrandSpacing.md, alignment: .topLeading)],
                        alignment: .leading,
                        spacing: BrandSpacing.md
                    ) {
                        if let value = recap.topTrack { RecapFact(label: "Top track", value: value) }
                        if let value = recap.topAlbum { RecapFact(label: "Top album", value: value) }
                        if let value = recap.topPlatform { RecapFact(label: "Mostly on", value: value) }
                        if let value = recap.busiestDay { RecapFact(label: "Busiest day", value: value) }
                    }
                }
            }
            .padding(BrandMetrics.cardPaddingSpacious)
            .frame(maxWidth: .infinity, alignment: .leading)
            .auraSurface(.raised)
            .accessibilityElement(children: .contain)
        }
    }

    private func recapHeadline(_ recap: WeeklyListeningRecap) -> String {
        var line = "\(recap.listens.formatted()) listens across \(recap.minutes.formatted()) minutes and \(recap.uniqueArtists.formatted()) artists."
        if let artist = recap.topArtist { line += " \(artist) led the week." }
        return line
    }

    // MARK: Insights

    @ViewBuilder
    private var insights: some View {
        let insights = extendedInsights
        // Two columns when the pane is wide enough for both minimums, one
        // otherwise: at the window's minimum width the pane is narrower than two
        // 260-point columns, and a fixed two-column grid ran off the edge.
        ViewThatFits(in: .horizontal) {
            LazyVGrid(columns: twoColumns, alignment: .leading, spacing: BrandMetrics.gridSpacing) {
                insightCards(insights)
            }
            LazyVGrid(columns: oneColumn, alignment: .leading, spacing: BrandMetrics.gridSpacing) {
                insightCards(insights)
            }
        }
        Text(
            "Comparisons use the equal stretch of time just before and all available local history. Search does not change comparison values; retention settings may limit older data."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func insightCards(_ insights: ExtendedListeningInsights) -> some View {
        ChartSurface(title: "Top tracks") {
            if insights.topTracks.isEmpty {
                emptyInsight
            } else {
                RankedList(items: insights.topTracks)
            }
        }
        ChartSurface(title: "Top albums") {
            if insights.topAlbums.isEmpty {
                emptyInsight
            } else {
                RankedList(items: insights.topAlbums)
            }
        }
        ChartSurface(title: "Listening by hour", caption: peakHourCaption(insights)) {
            Chart(insights.hourlyCounts) { item in
                BarMark(x: .value("Hour", item.hour), y: .value("Listens", item.plays))
                    .foregroundStyle(theme.primaryColor.gradient)
                    .clipShape(.rect(cornerRadius: 3, style: .continuous))
            }
            .chartXAxis {
                AxisMarks(values: [0, 6, 12, 18, 23]) { value in
                    AxisValueLabel {
                        if let hour = value.as(Int.self) { Text(hourLabel(hour)) }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) {
                    AxisGridLine().foregroundStyle(BrandColors.hairline)
                    AxisValueLabel()
                }
            }
            .frame(height: 150)
            .accessibilityLabel(hourlyAccessibilitySummary(insights))
        }
        ChartSurface(title: "Music apps") {
            if insights.platformCounts.isEmpty {
                emptyInsight
            } else {
                VStack(spacing: BrandSpacing.md) {
                    ForEach(insights.platformCounts) { item in
                        VStack(spacing: BrandSpacing.xs) {
                            HStack {
                                Text(item.platform).font(.callout.weight(.medium))
                                Spacer()
                                Text(item.plays.formatted())
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            AuraProgressBar(
                                value: Double(item.plays),
                                total: Double(max(insights.comparison.current.listens, 1))
                            )
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private var emptyInsight: some View {
        Text("No played tracks in this period.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
    }

    private var oneColumn: [GridItem] {
        [GridItem(.flexible(), spacing: BrandMetrics.gridSpacing, alignment: .top)]
    }

    private var twoColumns: [GridItem] {
        [
            GridItem(.flexible(minimum: 260), spacing: BrandMetrics.gridSpacing, alignment: .top),
            GridItem(.flexible(minimum: 260), spacing: BrandMetrics.gridSpacing, alignment: .top),
        ]
    }

    private func hourLabel(_ hour: Int) -> String {
        var components = DateComponents()
        components.hour = hour
        let date = Calendar.current.date(from: components) ?? .now
        return date.formatted(.dateTime.hour())
    }

    private func peakHourCaption(_ insights: ExtendedListeningInsights) -> String? {
        guard let peak = insights.hourlyCounts.max(by: { $0.plays < $1.plays }), peak.plays > 0 else { return nil }
        return "Busiest around \(hourLabel(peak.hour))"
    }

    private func hourlyAccessibilitySummary(_ insights: ExtendedListeningInsights) -> String {
        guard let peak = insights.hourlyCounts.max(by: { $0.plays < $1.plays }), peak.plays > 0 else {
            return "No hourly listening activity in the selected period"
        }
        return "Hourly listening activity. The busiest hour begins at \(peak.hour):00 with \(peak.plays) listens."
    }

    // MARK: Activity

    @ViewBuilder
    private var historyList: some View {
        let visible = filteredRecords
        if visible.isEmpty {
            AuraEmptyState(
                symbol: "magnifyingglass",
                title: "No matches",
                message: "Adjust the search, the period, or the status filter."
            )
        } else {
            LazyVStack(alignment: .leading, spacing: BrandSpacing.lg) {
                ForEach(dayGroups(visible), id: \.day) { group in
                    VStack(alignment: .leading, spacing: BrandSpacing.sm) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(dayTitle(group.day))
                                .font(BrandTypography.groupTitle)
                                .accessibilityAddTraits(.isHeader)
                            Spacer()
                            Text("\(group.records.count) \(group.records.count == 1 ? "play" : "plays")")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        RowGroup {
                            ForEach(Array(group.records.enumerated()), id: \.element.id) { index, record in
                                if index > 0 { RowDivider(inset: BrandMetrics.rowArtwork + BrandMetrics.cardContentSpacing) }
                                HistoryRow(record: record, currentArtwork: isCurrent(record) ? model.artworkData : nil)
                                    .contextMenu { rowMenu(for: record) }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func rowMenu(for record: ActivityRecord) -> some View {
        if [.waiting, .notAccepted].contains(record.status) {
            Button("Show in Pending Plays", systemImage: "tray.full") { model.navigate(to: .queue) }
        }
        DontScrobbleMenu(
            title: record.title, artist: record.artist, platform: record.platformRaw.flatMap(PlaybackPlatform.init(rawValue:)))
    }

    private struct DayGroup {
        let day: Date
        var records: [ActivityRecord]
    }

    private func dayGroups(_ records: [ActivityRecord]) -> [DayGroup] {
        let calendar = Calendar.current
        var groups: [DayGroup] = []
        for record in records {
            let day = calendar.startOfDay(for: record.startedAt)
            if groups.last?.day == day {
                groups[groups.count - 1].records.append(record)
            } else {
                groups.append(DayGroup(day: day, records: [record]))
            }
        }
        return groups
    }

    private func dayTitle(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: .now)).day, days < 7 {
            return day.formatted(.dateTime.weekday(.wide))
        }
        let isThisYear = calendar.isDate(day, equalTo: .now, toGranularity: .year)
        let style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day()
        return day.formatted(isThisYear ? style : style.year())
    }

    // MARK: Last.fm

    private var profileLibraryURL: URL? {
        guard !model.lastFMUsername.isEmpty else { return nil }
        return URL(string: "https://www.last.fm/user")?
            .appending(path: model.lastFMUsername).appending(path: "library")
    }

    private var lastFMRemoteSection: some View {
        let tracks = filteredRemoteTracks
        return AuraSection(
            title: tab == .lastFM ? "Recent scrobbles" : "From Last.fm",
            detail: "Includes listens recorded outside Aura."
        ) {
            if !hasLastFMConnection {
                AuraEmptyState(
                    symbol: "person.crop.circle.badge.questionmark",
                    title: "Last.fm isn’t connected",
                    message: "Authorize Last.fm to see scrobbles from your phone and other devices."
                ) {
                    Button("Open Last.fm Settings") { model.openSettings(.lastFM) }
                        .auraButton(prominent: true)
                }
                .auraSurface()
            } else if model.lastFMHistoryNeedsPro, tracks.isEmpty {
                AuraEmptyState(
                    symbol: "lock",
                    title: "Last.fm limits this list to Pro",
                    message:
                        "Last.fm only shares recent scrobbles when the owner of the API key has a Pro subscription. Scrobbling uses a separate request."
                ) {
                    if let url = profileLibraryURL {
                        Link("View Scrobbles on Last.fm", destination: url)
                            .auraButton(prominent: true)
                    }
                }
                .auraSurface()
            } else if let error = model.lastFMRemoteTracksError, tracks.isEmpty {
                AuraEmptyState(symbol: "exclamationmark.triangle", title: "Couldn’t load Last.fm", message: error)
                    .auraSurface()
            } else if tracks.isEmpty {
                AuraEmptyState(
                    symbol: "magnifyingglass",
                    title: model.lastFMRemoteTracksLoading ? "Loading Last.fm…" : "No matching scrobbles",
                    message: searchText.isEmpty ? "Finished scrobbles from Last.fm will show here." : "Try a different search."
                )
                .auraSurface()
            } else {
                RowGroup {
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        if index > 0 { RowDivider(inset: BrandMetrics.rowArtwork + BrandMetrics.cardContentSpacing) }
                        LastFMRemoteHistoryRow(track: track)
                    }
                }
            }
        }
    }

    // MARK: Data

    private var summary: ListeningSummary { ListeningSummary(records: periodAndSearchRecords) }
    private var extendedInsights: ExtendedListeningInsights {
        ExtendedListeningInsights(records: records, range: range)
    }

    private func periodComparisonDetail(_ insights: ExtendedListeningInsights) -> String {
        guard let earlier = range.comparisonName else { return "Totals across all listening history on this Mac." }
        if insights.comparison.listenDelta == nil { return "There is nothing from \(earlier) to compare with." }
        return "Changes are against \(earlier)."
    }

    private func comparison(_ delta: Int?) -> StatBand.Delta? {
        guard let delta else { return nil }
        return StatBand.Delta(value: delta)
    }

    /// Records matching the shared period and search controls. Overview and Insights read from this.
    private var periodAndSearchRecords: [ActivityRecord] {
        let bounds = range.bounds()
        return records.filter { record in
            let matchesPeriod = bounds.contains(record.startedAt)
            let matchesSearch =
                searchText.isEmpty
                || [record.title, record.artist, record.album ?? ""]
                    .contains { $0.localizedCaseInsensitiveContains(searchText) }
            return matchesPeriod && matchesSearch
        }
    }

    /// Activity-tab records: the shared controls plus the Activity-only status filter.
    private var filteredRecords: [ActivityRecord] {
        guard let status else { return periodAndSearchRecords }
        return periodAndSearchRecords.filter { $0.status == status }
    }

    /// What "Export Local History" writes: local Aura records only, never Last.fm scrobbles, using the
    /// current period/search filters (plus the status filter where it is visible). The Last.fm tab shows
    /// no local rows, so nothing is exportable there.
    private var exportableRecords: [ActivityRecord] {
        switch tab {
        case .activity: filteredRecords
        case .overview, .insights: periodAndSearchRecords
        case .lastFM, .review: []
        }
    }

    private var filteredRemoteTracks: [LastFMRemoteTrack] {
        model.lastFMRemoteTracks.filter { track in
            searchText.isEmpty
                || [track.title, track.artist, track.album ?? ""]
                    .contains { $0.localizedCaseInsensitiveContains(searchText) }
        }
    }

    private func isCurrent(_ record: ActivityRecord) -> Bool {
        record.title == model.snapshot.track?.title && record.artist == model.snapshot.track?.artist
    }

    private func exportLocalHistory() {
        exportDocument = HistoryCSVDocument(text: HistoryCSVExporter.csv(records: exportableRecords))
        showingExporter = true
    }
}

private enum HistoryTab: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case insights = "Insights"
    case review = "Year"
    case activity = "Activity"
    case lastFM = "Last.fm"

    var id: Self { self }

    var pageTitle: String {
        switch self {
        case .overview: "Your listening"
        case .insights: "Insights"
        case .review: "Year in review"
        case .activity: "Activity"
        case .lastFM: "Last.fm"
        }
    }
}

// MARK: - Components

/// The headline numbers for a period, set as one band rather than four boxes.
private struct StatBand: View {
    struct Delta {
        let value: Int
    }

    struct Item: Identifiable {
        let label: String
        let value: String
        let delta: Delta?
        var help: String?
        var id: String { label }
    }

    let items: [Item]
    let footnote: String

    var body: some View {
        VStack(alignment: .leading, spacing: BrandSpacing.md) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Rectangle().fill(BrandColors.hairline).frame(width: 1, height: 56)
                        }
                        StatBlock(item: item)
                            .padding(.horizontal, BrandSpacing.lg)
                    }
                }
                Grid(alignment: .leading, horizontalSpacing: BrandSpacing.lg, verticalSpacing: BrandSpacing.lg) {
                    GridRow {
                        ForEach(items.prefix(2)) { StatBlock(item: $0) }
                    }
                    GridRow {
                        ForEach(items.dropFirst(2)) { StatBlock(item: $0) }
                    }
                }
                .padding(.horizontal, BrandSpacing.lg)
            }
            Text(footnote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, BrandSpacing.lg)
        }
        .padding(.vertical, BrandSpacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .auraSurface(.raised, radius: BrandRadius.lg)
    }
}

private struct StatBlock: View {
    let item: StatBand.Item
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: BrandSpacing.xs) {
            HStack(spacing: 4) {
                Text(item.label)
                    .auraEyebrow()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                if item.help != nil {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            Text(item.value)
                .font(BrandTypography.statValue)
                .monospacedDigit()
                .contentTransition(.numericText())
            Group {
                if let delta = item.delta {
                    Label(deltaText(delta.value), systemImage: deltaSymbol(delta.value))
                        .foregroundStyle(delta.value > 0 ? theme.readablePrimary(for: colorScheme) : Color.secondary)
                } else {
                    Text(" ")
                }
            }
            .font(.caption.weight(.semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(item.help ?? "")
        .accessibilityElement(children: .combine)
        .accessibilityHint(item.help ?? "")
    }

    private func deltaText(_ value: Int) -> String {
        value == 0 ? "Same as before" : "\(abs(value).formatted()) \(value > 0 ? "more" : "fewer")"
    }

    private func deltaSymbol(_ value: Int) -> String {
        value == 0 ? "equal" : (value > 0 ? "arrow.up.right" : "arrow.down.right")
    }
}

struct ChartSurface<Content: View>: View {
    let title: String
    var caption: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: BrandSpacing.md) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(BrandTypography.groupTitle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let caption {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            content
        }
        .padding(BrandMetrics.cardPaddingSpacious - 4)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .auraSurface()
    }
}

struct RankedList: View {
    let items: [RankedListen]
    var showsBars = false
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let top = Double(max(items.first?.plays ?? 1, 1))
        VStack(alignment: .leading, spacing: BrandSpacing.sm) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                HStack(alignment: .center, spacing: BrandSpacing.sm) {
                    Text("\(index + 1)")
                        .font(.callout.weight(.bold).monospacedDigit())
                        .foregroundStyle(index == 0 ? theme.readablePrimary(for: colorScheme) : Color.secondary)
                        .frame(width: 22, alignment: .leading)
                    VStack(alignment: .leading, spacing: showsBars ? BrandSpacing.xs : 1) {
                        Text(item.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        if let detail = item.detail {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if showsBars {
                            AuraProgressBar(
                                value: Double(item.plays), total: top, height: 4,
                                tint: index == 0 ? theme.primaryColor : BrandColors.neutral.opacity(0.6))
                        }
                    }
                    Spacer(minLength: BrandSpacing.sm)
                    Text(item.plays.formatted())
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

struct RecapFact: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .auraEyebrow()
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.weight(.medium))
                .lineLimit(2)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct HistoryRow: View {
    let record: ActivityRecord
    let currentArtwork: Data?

    var body: some View {
        HStack(spacing: BrandMetrics.cardContentSpacing) {
            ArtworkView(data: currentArtwork ?? record.artworkData, size: BrandMetrics.rowArtwork)
            // In a narrow window the status moves under the song, so neither is cut off.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: BrandSpacing.sm) {
                    song.frame(minWidth: 150, idealWidth: 150, maxWidth: .infinity, alignment: .leading)
                    status(alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: BrandSpacing.xs) {
                    song
                    status(alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(record.startedAt, format: .dateTime.hour().minute())
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 64, alignment: .trailing)
        }
        .padding(.vertical, BrandSpacing.xs + 2)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private var song: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(record.title)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
            Text([record.artist, record.album].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func status(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            PlayStatusPill(status: record.status)
            if let reason = record.statusReason {
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize()
        .help(record.status.help)
    }
}

private struct LastFMRemoteHistoryRow: View {
    let track: LastFMRemoteTrack
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: BrandMetrics.cardContentSpacing) {
            remoteArtwork
            VStack(alignment: .leading, spacing: 1) {
                Text(track.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text([track.artist, track.album].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: BrandSpacing.sm)
            if track.isNowPlaying {
                StatusPill(title: "Now", symbol: nil, tint: BrandColors.blush)
            }
            Group {
                if let listenedAt = track.listenedAt {
                    Text(listenedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                } else if track.isNowPlaying {
                    Text("Playing")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.tertiary)
            .frame(width: BrandMetrics.rowTrailingColumn, alignment: .trailing)
        }
        .padding(.vertical, BrandSpacing.xs + 2)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var remoteArtwork: some View {
        let size = BrandMetrics.rowArtwork
        Group {
            if let url = track.imageURL {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image): image.resizable().scaledToFill()
                    default: remotePlaceholder
                    }
                }
            } else {
                remotePlaceholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size * ArtworkView.cornerRatio, style: .continuous))
    }

    private var remotePlaceholder: some View {
        ZStack {
            theme.primaryColor.opacity(0.12)
            BrandMark().padding(BrandSpacing.sm)
        }
    }
}

private struct PlayStatusPill: View {
    let status: PlayStatus

    var body: some View {
        StatusPill(title: status.rawValue, symbol: status.symbol, tint: tint)
    }

    /// Color follows the question people ask: green reached Last.fm, amber is on
    /// its way, red needs a look, and grey stayed here.
    private var tint: Color {
        switch status {
        case .scrobbled: BrandColors.success
        case .waiting: BrandColors.warning
        case .notAccepted: BrandColors.error
        case .notScrobbled, .skipped, .stoppedEarly, .unknown: BrandColors.neutral
        }
    }
}

struct HistoryCSVDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    let text: String

    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
