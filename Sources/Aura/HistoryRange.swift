import Foundation
import SwiftUI

/// The stretch of time History shows: a recent period, a calendar year, or dates
/// the person picked.
enum HistoryRange: Hashable {
    case period(HistoryPeriod)
    case year(Int)
    /// Whole days, including both ends.
    case days(from: Date, to: Date)

    struct Bounds: Equatable {
        /// `nil` reaches back to the first play.
        let start: Date?
        /// Exclusive; `nil` runs up to now.
        let end: Date?

        func contains(_ date: Date) -> Bool {
            (start.map { date >= $0 } ?? true) && (end.map { date < $0 } ?? true)
        }
    }

    func bounds(now: Date = .now, calendar: Calendar = .current) -> Bounds {
        switch self {
        case .period(let period):
            return Bounds(start: period.cutoff(from: now, calendar: calendar), end: nil)
        case .year(let year):
            let start = calendar.date(from: DateComponents(year: year))
            return Bounds(start: start, end: start.flatMap { calendar.date(byAdding: .year, value: 1, to: $0) })
        case .days(let from, let to):
            let first = calendar.startOfDay(for: min(from, to)), last = calendar.startOfDay(for: max(from, to))
            return Bounds(start: first, end: calendar.date(byAdding: .day, value: 1, to: last))
        }
    }

    /// The stretch just before this one, equally long, to compare against.
    func previousBounds(now: Date = .now, calendar: Calendar = .current) -> Bounds? {
        let current = bounds(now: now, calendar: calendar)
        guard let start = current.start else { return nil }
        switch self {
        case .period(let period):
            guard let days = period.dayCount else { return nil }
            return Bounds(start: calendar.date(byAdding: .day, value: -days, to: start), end: start)
        case .year:
            // A year still under way is compared with the same part of last year.
            let end = min(current.end ?? now, now)
            return Bounds(
                start: calendar.date(byAdding: .year, value: -1, to: start), end: calendar.date(byAdding: .year, value: -1, to: end))
        case .days:
            guard let end = current.end, let days = calendar.dateComponents([.day], from: start, to: end).day else { return nil }
            return Bounds(start: calendar.date(byAdding: .day, value: -days, to: start), end: start)
        }
    }

    /// What to load: this range, the one before it, and for recent periods the
    /// weekly recap, with a day to spare for calendar changes.
    func queryBounds(now: Date = .now, calendar: Calendar = .current) -> (start: Date, end: Date) {
        let end = bounds(now: now, calendar: calendar).end ?? .distantFuture
        if case .period(let period) = self { return (period.queryCutoff(from: now), end) }
        return (previousBounds(now: now, calendar: calendar)?.start ?? .distantPast, end)
    }

    var label: String {
        switch self {
        case .period(let period): return period.rawValue
        case .year(let year): return String(year)
        case .days(let from, let to):
            let first = min(from, to), last = max(from, to)
            if Calendar.current.isDate(first, inSameDayAs: last) { return first.formatted(date: .abbreviated, time: .omitted) }
            return (first..<last).formatted(.interval.month(.abbreviated).day().year())
        }
    }

    /// Completes “… on this Mac.”
    var sentence: String {
        switch self {
        case .period(.all): "Everything Aura has recorded"
        case .period(.year): "The last year"
        case .period(let period): "The last \(period.rawValue.lowercased())"
        case .year(let year): "Everything from \(String(year))"
        case .days: label
        }
    }

    var comparisonName: String? {
        switch self {
        case .period(.all): nil
        case .period(.year): "the year before"
        case .period(let period): "the previous \(period.dayCount ?? 0) days"
        case .year(let year): "the same part of \(String(year - 1))"
        case .days: "the same number of days before"
        }
    }
}

/// Listens over a range, in bars wide enough to read: days, weeks, months, or years.
struct ListeningTimeline: Equatable {
    struct Bar: Identifiable, Equatable {
        let start: Date
        let plays: Int
        var id: Date { start }
    }

    let unit: Calendar.Component
    let bars: [Bar]

    init(dates: [Date], bounds: HistoryRange.Bounds, now: Date = .now, calendar: Calendar = .current) {
        // The end is exclusive, so step back to the last moment inside the range.
        let last = min(bounds.end?.addingTimeInterval(-1) ?? now, max(now, dates.max() ?? now))
        let first = min(bounds.start ?? dates.min() ?? last, last)
        let days = calendar.dateComponents([.day], from: first, to: last).day ?? 0
        let unit: Calendar.Component =
            switch days {
            case ...31: .day
            case ...186: .weekOfYear
            case ...1_100: .month
            default: .year
            }
        self.unit = unit
        func barStart(_ date: Date) -> Date { calendar.dateInterval(of: unit, for: date)?.start ?? date }
        let counts = Dictionary(grouping: dates.filter(bounds.contains), by: barStart).mapValues(\.count)
        var result: [Bar] = []
        var start = barStart(first)
        while start <= last {
            result.append(Bar(start: start, plays: counts[start] ?? 0))
            guard let next = calendar.date(byAdding: unit, value: 1, to: start), next > start else { break }
            start = next
        }
        bars = result
    }

    var unitName: String {
        switch unit {
        case .day: "By day"
        case .weekOfYear: "By week"
        case .month: "By month"
        default: "By year"
        }
    }

    /// The full date a bar stands for, for people who hear the chart instead of seeing it.
    func spokenDate(_ start: Date) -> String {
        switch unit {
        case .day: start.formatted(.dateTime.weekday(.wide).month(.wide).day())
        case .weekOfYear: "Week of \(start.formatted(.dateTime.month(.wide).day()))"
        case .month: start.formatted(.dateTime.month(.wide).year())
        default: start.formatted(.dateTime.year())
        }
    }

    /// Few enough labels that they never collide in a narrow window.
    var labelFormat: Date.FormatStyle {
        switch unit {
        case .day: bars.count <= 8 ? .dateTime.weekday(.abbreviated) : .dateTime.month(.abbreviated).day()
        case .weekOfYear: .dateTime.month(.abbreviated).day()
        case .month: bars.count <= 12 ? .dateTime.month(.abbreviated) : .dateTime.month(.abbreviated).year(.twoDigits)
        default: .dateTime.year()
        }
    }
}

/// One control for every way to choose a range. A menu stays readable in the
/// narrowest window, where a row of segments did not.
struct HistoryRangePicker: View {
    @Binding var range: HistoryRange
    let years: [Int]
    @State private var choosingDates = false
    @State private var from = Date.now
    @State private var to = Date.now

    var body: some View {
        Menu {
            Picker("Period", selection: $range) {
                ForEach(HistoryPeriod.allCases) { Text($0.rawValue).tag(HistoryRange.period($0)) }
            }
            .pickerStyle(.inline)
            if !years.isEmpty {
                Picker("Year", selection: $range) {
                    ForEach(years, id: \.self) { Text(String($0)).tag(HistoryRange.year($0)) }
                }
                .pickerStyle(.inline)
            }
            Button("Choose Dates…", systemImage: "calendar") {
                let bounds = range.bounds()
                from = bounds.start ?? Calendar.current.date(byAdding: .day, value: -30, to: .now) ?? .now
                to = min(bounds.end?.addingTimeInterval(-1) ?? .now, .now)
                choosingDates = true
            }
        } label: {
            Label(range.label, systemImage: "calendar")
        }
        .menuStyle(.button)
        .auraButton()
        .fixedSize()
        .accessibilityLabel("Dates: \(range.label)")
        .accessibilityIdentifier("history.range")
        .popover(isPresented: $choosingDates, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: BrandSpacing.md) {
                Text("Choose dates").font(BrandTypography.groupTitle)
                DatePicker("From", selection: $from, in: ...Date.now, displayedComponents: .date)
                DatePicker("To", selection: $to, in: ...Date.now, displayedComponents: .date)
                HStack {
                    Spacer()
                    Button("Cancel") { choosingDates = false }
                        .keyboardShortcut(.cancelAction)
                    Button("Show") {
                        range = .days(from: min(from, to), to: max(from, to))
                        choosingDates = false
                    }
                    .auraButton(prominent: true)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(BrandSpacing.lg)
            .frame(width: 280)
        }
    }
}
