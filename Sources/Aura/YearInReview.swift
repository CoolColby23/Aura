import AppKit
import Charts
import SwiftData
import SwiftUI

struct YearInReview: Equatable {
    let year: Int
    let listens: Int
    let minutes: Int
    let artists: Int
    let songs: Int
    let topArtists: [RankedListen]
    let topSongs: [RankedListen]
    let topAlbums: [RankedListen]
    /// Listens in each of the twelve months.
    let months: [ListeningTimeline.Bar]
    let busiestDay: Date?
    let busiestDayListens: Int
    /// The most days in a row with at least one listen.
    let longestStreak: Int
    let topApp: String?
    let firstPlay: Date?
    let isUnderWay: Bool

    @MainActor
    init(records: [ActivityRecord], year: Int, now: Date = .now, calendar: Calendar = .current) {
        self.year = year
        let bounds = HistoryRange.year(year).bounds(now: now, calendar: calendar)
        let played = records.filter { bounds.contains($0.startedAt) && $0.countsAsListen }
        listens = played.count
        let seconds = played.reduce(0.0) { $0 + $1.secondsHeard }
        minutes = Int((seconds / 60).rounded())
        artists = Set(played.map { $0.artist.localizedLowercase }).count
        songs = Set(played.map { "\($0.title)|\($0.artist)".localizedLowercase }).count
        topArtists = ExtendedListeningInsights.rank(played) { ($0.artist, nil) }
        topSongs = ExtendedListeningInsights.rank(played) { ($0.title, $0.artist) }
        topAlbums = ExtendedListeningInsights.rank(played.filter { $0.album?.isEmpty == false }) { ($0.album ?? "", $0.artist) }
        let byMonth = Dictionary(grouping: played) { calendar.component(.month, from: $0.startedAt) }
        months = (1...12).compactMap { month in
            calendar.date(from: DateComponents(year: year, month: month))
                .map { ListeningTimeline.Bar(start: $0, plays: byMonth[month]?.count ?? 0) }
        }
        let byDay = Dictionary(grouping: played) { calendar.startOfDay(for: $0.startedAt) }
        // On a tie, the earlier day wins so the answer never changes by itself.
        let busiest = byDay.max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }
        busiestDay = busiest?.key
        busiestDayListens = busiest?.value.count ?? 0
        var streak = 0, best = 0
        var previous: Date?
        for day in byDay.keys.sorted() {
            let follows = previous.flatMap { calendar.date(byAdding: .day, value: 1, to: $0) } == day
            streak = follows ? streak + 1 : 1
            best = max(best, streak)
            previous = day
        }
        longestStreak = best
        topApp = ExtendedListeningInsights.rank(played.filter { $0.platformRaw != nil }) { ($0.platformRaw ?? "", nil) }.first?.name
        firstPlay = played.map(\.startedAt).min()
        isUnderWay = bounds.contains(now)
    }

    var headline: String {
        var line = "\(listens.formatted()) listens, \(minutes.formatted()) minutes and \(artists.formatted()) artists"
        line += isUnderWay ? " so far in \(year)." : " in \(year)."
        if let artist = topArtists.first { line += " \(artist.name) led the year." }
        return line
    }

    var shareText: String {
        var lines = ["My \(year) in music\(isUnderWay ? " so far" : ""): \(listens.formatted()) listens, \(minutes.formatted()) minutes."]
        func list(_ title: String, _ items: [RankedListen]) {
            guard !items.isEmpty else { return }
            let names = items.prefix(3).map { item in item.detail.map { "\(item.name) – \($0)" } ?? item.name }
            lines.append("\(title): \(names.joined(separator: ", "))")
        }
        list("Top artists", topArtists)
        list("Top songs", topSongs)
        return lines.joined(separator: "\n")
    }
}

struct YearInReviewView: View {
    let year: Int
    let onLoad: (NSImage?) -> Void
    @Query private var records: [ActivityRecord]
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme

    init(year: Int, onLoad: @escaping (NSImage?) -> Void) {
        self.year = year
        self.onLoad = onLoad
        let bounds = HistoryRange.year(year).bounds()
        let start = bounds.start ?? .distantPast, end = bounds.end ?? .distantFuture
        _records = Query(filter: #Predicate { $0.startedAt >= start && $0.startedAt < end }, sort: \.startedAt, order: .reverse)
    }

    var body: some View {
        let review = YearInReview(records: records.withoutDemoPlays(unless: model.demoModeEnabled), year: year)
        if review.listens == 0 {
            AuraEmptyState(
                symbol: "calendar", title: "Nothing from \(String(year)) yet",
                message: "Your year in review fills in as you listen.")
        } else {
            VStack(alignment: .leading, spacing: BrandMetrics.sectionSpacing) {
                TopArtists(artists: review.topArtists, plays: records, onLoad: onLoad)
                summary(review)
                ChartSurface(title: "Month by month", caption: "Listens") { monthsChart(review) }
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 340), spacing: BrandMetrics.gridSpacing, alignment: .top)],
                    alignment: .leading, spacing: BrandMetrics.gridSpacing
                ) {
                    ChartSurface(title: "Top songs") {
                        RankedList(items: review.topSongs, plays: records) { $0.title == $1.name && $0.artist == $1.detail }
                    }
                    if !review.topAlbums.isEmpty {
                        ChartSurface(title: "Top albums") {
                            RankedList(items: review.topAlbums, plays: records) { $0.album == $1.name && $0.artist == $1.detail }
                        }
                    }
                }
                if let note = coverageNote(review) {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func summary(_ review: YearInReview) -> some View {
        VStack(alignment: .leading, spacing: BrandSpacing.md) {
            HStack(alignment: .top, spacing: BrandSpacing.md) {
                Text(review.headline)
                    .font(BrandTypography.cardTitle)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Copy Recap", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(review.shareText, forType: .string)
                }
                .auraButton()
                .controlSize(.small)
                .fixedSize()
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 150), spacing: BrandSpacing.md, alignment: .topLeading)],
                alignment: .leading, spacing: BrandSpacing.md
            ) {
                RecapFact(label: "Different songs", value: review.songs.formatted())
                if let day = review.busiestDay {
                    RecapFact(
                        label: "Busiest day", value: "\(day.formatted(.dateTime.month(.wide).day())) · \(review.busiestDayListens.formatted()) listens")
                }
                RecapFact(label: "Longest streak", value: "\(review.longestStreak) \(review.longestStreak == 1 ? "day" : "days")")
                if let app = review.topApp { RecapFact(label: "Mostly on", value: app) }
            }
        }
        .padding(BrandMetrics.cardPaddingSpacious)
        .frame(maxWidth: .infinity, alignment: .leading)
        .auraSurface()
    }

    private func monthsChart(_ review: YearInReview) -> some View {
        Chart(review.months) { bar in
            BarMark(x: .value("Month", bar.start, unit: .month), y: .value("Listens", bar.plays), width: .ratio(0.6))
                .foregroundStyle(theme.primaryColor.gradient)
                .clipShape(.rect(cornerRadius: 5, style: .continuous))
                .accessibilityLabel(bar.start.formatted(.dateTime.month(.wide)))
                .accessibilityValue(bar.plays == 1 ? "1 listen" : "\(bar.plays.formatted()) listens")
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .month)) { _ in
                AxisValueLabel(format: .dateTime.month(.narrow), centered: true)
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) {
                AxisGridLine().foregroundStyle(BrandColors.hairline)
                AxisValueLabel()
            }
        }
        .frame(height: 180)
        .accessibilityLabel("Listens in each month of \(String(year))")
    }

    /// Says so when Aura only saw part of the year.
    private func coverageNote(_ review: YearInReview) -> String? {
        guard let first = review.firstPlay, let start = HistoryRange.year(year).bounds().start,
            first.timeIntervalSince(start) > 14 * 86_400
        else { return nil }
        return "The first play Aura has from \(String(year)) is \(first.formatted(.dateTime.month(.wide).day())). Earlier listening isn’t included."
    }
}
