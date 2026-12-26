import AppKit
import SwiftData
import SwiftUI

/// The menu-bar panel: the song and its controls in the colors of its cover, then
/// where it is shared, then a line about today.
struct MenuBarControlCenterView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @Query(Self.newest) private var newestPlays: [ActivityRecord]
    @State private var lastCover: NSImage?

    /// A few, because Demo Mode samples are left out.
    private static var newest: FetchDescriptor<ActivityRecord> {
        var descriptor = FetchDescriptor<ActivityRecord>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        descriptor.fetchLimit = 12
        return descriptor
    }

    private var lastPlay: ActivityRecord? {
        model.snapshot.track == nil ? newestPlays.withoutDemoPlays(unless: false).first : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BrandSpacing.md) {
            MenuBarNowPlaying(lastPlay: lastPlay) { lastCover = $0 }
            sharing
            MenuBarTotals()
            footer
        }
        .padding(BrandSpacing.md)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(CoverLitPage(cover: model.snapshot.track == nil ? lastCover : model.artworkImage))
        // A menu bar window does not close on Escape by itself.
        .background {
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .hidden()
        }
        .task { model.start() }
    }

    private var sharing: some View {
        VStack(spacing: 0) {
            MenuToggleRow(
                name: "Discord",
                symbol: "bubble.left.and.bubble.right.fill",
                detail: detail(isOn: model.preferences.discordEnabled, status: model.discordStatus),
                isOn: Binding(get: { model.preferences.discordEnabled }, set: { model.setDiscordEnabled($0) })
            )
            RowDivider(inset: 46)
            MenuToggleRow(
                name: "Last.fm",
                symbol: "dot.radiowaves.left.and.right",
                detail: detail(isOn: model.preferences.lastFMEnabled, status: model.lastFMStatus),
                isOn: Binding(get: { model.preferences.lastFMEnabled }, set: { model.setLastFMEnabled($0) })
            )
            RowDivider(inset: 46)
            MenuToggleRow(
                name: "Private Mode",
                symbol: model.isPrivate ? "eye.slash.fill" : "eye",
                detail: privateDetail,
                tint: BrandColors.warning,
                isOn: Binding(
                    get: { model.isPrivate },
                    set: { $0 ? model.setPrivate(until: nil) : model.endPrivateMode() })
            ) {
                if !model.isPrivate {
                    Menu {
                        Button("For 15 Minutes") { model.setPrivate(until: .now.addingTimeInterval(900)) }
                        Button("For 1 Hour") { model.setPrivate(until: .now.addingTimeInterval(3_600)) }
                        Button("Until Resumed") { model.setPrivate(until: nil) }
                    } label: {
                        Image(systemName: "clock")
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .foregroundStyle(.secondary)
                    .help("Go private for a while")
                    .accessibilityLabel("Go private for a set time")
                }
            }
        }
        .auraSurface(radius: BrandRadius.sm)
    }

    private func detail(isOn: Bool, status: ServiceStatus) -> String {
        guard isOn else { return "Off" }
        return model.isPrivate ? "Paused" : status.presentationLabel
    }

    private var privateDetail: String {
        guard model.isPrivate else { return "Off" }
        if let until = model.privateUntil { return "On until \(until.formatted(date: .omitted, time: .shortened))" }
        return "On until you resume"
    }

    private var footer: some View {
        HStack(spacing: BrandSpacing.xs) {
            Button {
                NSApp.showDashboard(using: openWindow)
            } label: {
                Label("Open Aura", systemImage: "macwindow")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("menu.dashboard")
            SettingsLink {
                Label("Settings", systemImage: "gearshape")
                    .labelStyle(.iconOnly)
            }
            .help("Settings")
            .accessibilityIdentifier("menu.settings")
            Button("Quit Aura", systemImage: "power") {
                NSApp.terminate(nil)
            }
            .labelStyle(.iconOnly)
            .help("Quit Aura")
        }
        .auraButton()
        .controlSize(.large)
    }
}

private struct MenuBarNowPlaying: View {
    let lastPlay: ActivityRecord?
    let onLastCover: (NSImage?) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme
    @State private var seekPosition: TimeInterval = 0
    @State private var isSeeking = false

    var body: some View {
        VStack(spacing: BrandSpacing.md) {
            HStack(spacing: BrandSpacing.md) {
                if let track = model.snapshot.track {
                    ArtworkView(image: model.artworkImage, size: 96, isPlaying: model.snapshot.state == .playing)
                        .accessibilityHidden(true)
                        .shadow(color: .black.opacity(0.3), radius: 12, y: 6)
                    words(
                        label: model.snapshot.state == .playing ? track.platform.rawValue : "Paused",
                        title: track.title, artist: track.artist)
                } else if let lastPlay {
                    StoredCover(play: lastPlay, size: 96, onLoad: onLastCover)
                        .accessibilityHidden(true)
                        .shadow(color: .black.opacity(0.3), radius: 12, y: 6)
                    words(
                        label: "Played \(lastPlay.startedAt.formatted(.relative(presentation: .named)))",
                        title: lastPlay.title, artist: lastPlay.artist)
                } else {
                    SweepingBrandMark().frame(width: 64, height: 64)
                    words(label: "Watching for music", title: "Nothing playing", artist: "Start a song in a music app.")
                }
                Spacer(minLength: 0)
            }

            if let track = model.snapshot.track, track.supportsFiniteProgress {
                if model.canControlPlayback {
                    seekControl(duration: track.duration)
                } else {
                    PlaybackProgress(snapshot: model.snapshot, duration: track.duration)
                }
            }

            if model.canControlPlayback {
                transport
            }
        }
    }

    private func words(label: String, title: String, artist: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).auraLabel().lineLimit(1)
            Text(title)
                .font(BrandTypography.cardTitle)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Text(artist).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private var transport: some View {
        HStack(spacing: 0) {
            iconButton("speaker.minus.fill", label: "Lower Volume", size: 12) { model.adjustPlaybackVolume(by: -10) }
            Spacer()
            TransportButton(title: "Previous Track", symbol: "backward.fill", diameter: 34) {
                model.performPlaybackControl(.previous)
            }
            Spacer()
            TransportButton(
                title: model.snapshot.state == .playing ? "Pause" : "Play",
                symbol: model.snapshot.state == .playing ? "pause.fill" : "play.fill",
                diameter: 44,
                prominent: true
            ) {
                model.performPlaybackControl(.toggle)
            }
            Spacer()
            TransportButton(title: "Next Track", symbol: "forward.fill", diameter: 34) {
                model.performPlaybackControl(.next)
            }
            Spacer()
            iconButton("speaker.plus.fill", label: "Raise Volume", size: 12) { model.adjustPlaybackVolume(by: 10) }
        }
        .padding(.horizontal, BrandSpacing.xs)
    }

    private func iconButton(_ symbol: String, label: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .frame(width: 32, height: 32)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary.opacity(0.8))
        .help(label)
        .accessibilityLabel(label)
    }

    private func seekControl(duration: TimeInterval) -> some View {
        TimelineView(.animation(minimumInterval: 1, paused: model.snapshot.state != .playing || isSeeking)) { context in
            let live = PlaybackProgressPresentation.position(for: model.snapshot, at: context.date, duration: duration)
            let position = isSeeking ? seekPosition : live
            VStack(spacing: 2) {
                Slider(
                    value: Binding(get: { position }, set: { seekPosition = $0 }),
                    in: 0...max(duration, 1)
                ) { editing in
                    if editing { seekPosition = live }
                    isSeeking = editing
                    if !editing { model.seekPlayback(to: seekPosition) }
                }
                .controlSize(.small)
                .tint(theme.primaryColor)
                .accessibilityLabel("Playback position")
                .accessibilityValue(PlaybackProgressPresentation.accessibilityValue(position: position, duration: duration))
                HStack {
                    Text(position.formattedDuration)
                    Spacer()
                    Text("−\(max(0, duration - position).formattedDuration)")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }
        }
    }
}

private struct MenuToggleRow<Extra: View>: View {
    let name: String
    let symbol: String
    let detail: String
    var tint: Color?
    @Binding var isOn: Bool
    @ViewBuilder var extra: Extra
    @Environment(\.appTheme) private var theme

    var body: some View {
        HStack(spacing: BrandSpacing.sm) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(name).font(.callout.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .accessibilityHidden(true)
            Spacer(minLength: 0)
            extra
            Toggle(name, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(tint ?? theme.primaryColor)
                .accessibilityValue(detail)
        }
        .padding(.horizontal, BrandMetrics.cardPaddingCompact)
        .padding(.vertical, BrandSpacing.xs + 2)
    }
}

extension MenuToggleRow where Extra == EmptyView {
    init(name: String, symbol: String, detail: String, isOn: Binding<Bool>) {
        self.init(name: name, symbol: symbol, detail: detail, isOn: isOn, extra: { EmptyView() })
    }
}

/// Today on one line; the week and a copyable recap when opened.
private struct MenuBarTotals: View {
    @Environment(AppModel.self) private var model
    @Query private var records: [ActivityRecord]

    init() {
        // The recap covers seven days. Loading all of history to show it made the
        // menu slower the longer someone had used Aura.
        let calendar = Calendar.current
        let cutoff = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: .now)) ?? .now
        _records = Query(filter: #Predicate { $0.startedAt >= cutoff }, sort: \.startedAt, order: .reverse)
    }

    var body: some View {
        let plays = records.withoutDemoPlays(unless: model.demoModeEnabled)
        let listening = HomeListening(records: plays)
        if listening.week.listens > 0 {
            VStack(alignment: .leading, spacing: BrandSpacing.sm) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { model.preferences.menuBarExpanded.toggle() }
                } label: {
                    HStack {
                        line("Today", listening.today)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(model.preferences.menuBarExpanded ? 90 : 0))
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint(model.preferences.menuBarExpanded ? "Hides the last 7 days" : "Shows the last 7 days")
                if model.preferences.menuBarExpanded {
                    line("Last 7 days", listening.week)
                    HStack {
                        if let artist = listening.topArtist {
                            Text("Mostly \(artist)").lineLimit(1)
                        }
                        Spacer()
                        Button("Copy Recap") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(WeeklyListeningRecap(records: plays).shareText, forType: .string)
                        }
                        .buttonStyle(.plain)
                        .underline()
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private func line(_ label: String, _ totals: HomeListening.Totals) -> some View {
        HStack(spacing: BrandSpacing.xs) {
            Text(label).fontWeight(.semibold)
            Text("\(totals.listens == 1 ? "1 song" : "\(totals.listens.formatted()) songs"), \(HomeListening.time(totals.seconds))")
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .font(.callout.monospacedDigit())
        .accessibilityElement(children: .combine)
    }
}
