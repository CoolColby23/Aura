import SwiftData
import SwiftUI

/// What the home page says about recent listening, worked out from plays that
/// are already loaded.
struct HomeListening {
    struct Totals: Equatable {
        var listens = 0
        var seconds: TimeInterval = 0
    }

    let today: Totals
    let week: Totals
    let topArtist: String?

    @MainActor
    init(records: [ActivityRecord], now: Date = .now, calendar: Calendar = .current) {
        let startOfDay = calendar.startOfDay(for: now)
        var today = Totals()
        var week = Totals()
        var artists: [String: Int] = [:]
        for record in records where record.countsAsListen {
            week.listens += 1
            week.seconds += record.secondsHeard
            artists[record.artist, default: 0] += 1
            if record.startedAt >= startOfDay {
                today.listens += 1
                today.seconds += record.secondsHeard
            }
        }
        self.today = today
        self.week = week
        topArtist = artists.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
    }

    /// The newest plays with repeats of the same song collapsed into one.
    @MainActor
    static func shelf(_ records: [ActivityRecord], limit: Int = 12) -> [ActivityRecord] {
        var seen = Set<String>()
        var shelf: [ActivityRecord] = []
        for record in records where seen.insert("\(record.title)|\(record.artist)".localizedLowercase).inserted {
            shelf.append(record)
            if shelf.count == limit { break }
        }
        return shelf
    }

    static func time(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) hr \(minutes % 60) min"
    }
}

/// Today and this week, as plain numbers on the canvas.
struct HomeTotals: View {
    @Environment(AppModel.self) private var model
    @Query private var stored: [ActivityRecord]

    init(now: Date = .now) {
        // Midnight, so the query stays the same however often the page redraws.
        let calendar = Calendar.current
        let start = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)) ?? now
        _stored = Query(filter: #Predicate { $0.startedAt >= start }, sort: \.startedAt, order: .reverse)
    }

    var body: some View {
        let listening = HomeListening(records: stored.withoutDemoPlays(unless: model.demoModeEnabled))
        if listening.week.listens > 0 {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: BrandSpacing.xxl) { items(listening) }
                VStack(alignment: .leading, spacing: BrandSpacing.md) { items(listening) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func items(_ listening: HomeListening) -> some View {
        item("Today", Self.songs(listening.today.listens), HomeListening.time(listening.today.seconds))
        item("Last 7 days", Self.songs(listening.week.listens), HomeListening.time(listening.week.seconds))
        if let artist = listening.topArtist { item("Most played", artist, "in the last 7 days") }
    }

    private static func songs(_ count: Int) -> String { count == 1 ? "1 song" : "\(count.formatted()) songs" }

    private func item(_ label: String, _ value: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(value)
                .font(BrandTypography.sectionTitle)
                .monospacedDigit()
                .lineLimit(1)
            Text(detail).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The latest songs as a shelf of covers. Each says whether it reached Last.fm.
struct RecentShelf: View {
    /// The song already shown large above, so it is not repeated.
    var hidden: ActivityRecord?
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Query(Self.newest) private var stored: [ActivityRecord]

    private static var newest: FetchDescriptor<ActivityRecord> {
        var descriptor = FetchDescriptor<ActivityRecord>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        descriptor.fetchLimit = 60
        return descriptor
    }

    var body: some View {
        let plays = HomeListening.shelf(
            stored.withoutDemoPlays(unless: model.demoModeEnabled)
                .filter { $0.title != hidden?.title || $0.artist != hidden?.artist })
        if !plays.isEmpty {
            AuraSection(title: "Recently played") {
                Button("Show All") { model.navigate(to: .history) }
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.readablePrimary(for: colorScheme))
            } content: {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: BrandSpacing.md) {
                        ForEach(plays) { ShelfItem(play: $0) }
                    }
                }
                .scrollIndicators(.never)
            }
        }
    }
}

private struct ShelfItem: View {
    let play: ActivityRecord
    @Environment(AppModel.self) private var model
    static let width: CGFloat = 128

    var body: some View {
        Button {
            model.navigate(to: .history)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                StoredCover(play: play, size: Self.width)
                    .padding(.bottom, BrandSpacing.xs)
                Text(play.title).font(.callout.weight(.semibold))
                Text(play.artist).font(.callout).foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    Image(systemName: play.status.symbol).imageScale(.small)
                    Text(play.status.rawValue)
                }
                .font(.caption)
                .foregroundStyle(play.status == .notAccepted ? AnyShapeStyle(BrandColors.error) : AnyShapeStyle(.secondary))
            }
            .lineLimit(1)
            .frame(width: Self.width, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("\(play.startedAt.formatted(.relative(presentation: .named))). \(play.statusReason ?? play.status.help)")
        .contextMenu {
            DontScrobbleMenu(
                title: play.title, artist: play.artist, platform: play.platformRaw.flatMap(PlaybackPlatform.init(rawValue:)))
        }
        // The button stays the element, so VoiceOver can still press it.
        .accessibilityLabel("\(play.title), \(play.artist)")
        .accessibilityValue([play.status.rawValue, play.statusReason].compactMap { $0 }.joined(separator: ". "))
    }
}

/// A cover from history. Rows keep small thumbnails, so larger spots use the
/// full cover for as long as Aura still has it.
struct StoredCover: View {
    let play: ActivityRecord
    let size: CGFloat
    /// Reports the image that is showing, for pages that take their color from it.
    var onLoad: (NSImage?) -> Void = { _ in }
    @Environment(AppModel.self) private var model
    @State private var image: NSImage?

    var body: some View {
        ArtworkView(image: image, size: size, accessibilityDescription: "Album artwork for \(play.title)")
            .task(id: play.id) {
                image = play.artworkData.flatMap(NSImage.init(data:))
                onLoad(image)
                guard let id = play.persistentID, let full = await model.savedCover(for: id), !Task.isCancelled else { return }
                image = full
                onLoad(full)
            }
    }
}
