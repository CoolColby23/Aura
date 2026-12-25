import AuraCore
import SwiftData
import SwiftUI

/// The dashboard's home. The page takes its colors from the cover: the song is
/// the largest thing on it, sharing is one quiet line beneath, and recent
/// listening follows. With nothing playing, the last song keeps its place.
struct NowPlayingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appTheme) private var theme
    @Query(Self.newest) private var newestPlays: [ActivityRecord]
    /// The cover on show and its colors, from the player or from history.
    @State private var lastCover: NSImage?
    @State private var palette: CoverPalette?

    /// A few, because Demo Mode samples are left out.
    private static var newest: FetchDescriptor<ActivityRecord> {
        var descriptor = FetchDescriptor<ActivityRecord>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        descriptor.fetchLimit = 12
        return descriptor
    }

    private var lastPlay: ActivityRecord? { newestPlays.withoutDemoPlays(unless: false).first }
    private var showsLastPlay: Bool { model.snapshot.track == nil && !model.demoModeEnabled && lastPlay != nil }
    private var cover: NSImage? { showsLastPlay ? lastCover : model.artworkImage }

    var body: some View {
        let pageTheme = palette?.theme(for: colorScheme) ?? theme
        ScrollView {
            VStack(alignment: .leading, spacing: BrandSpacing.xl) {
                if model.demoModeEnabled {
                    AuraCallout(
                        symbol: "testtube.2",
                        tint: pageTheme.readablePrimary(for: colorScheme),
                        title: "Demo playback",
                        message: "Sample tracks are running through Aura. Discord and Last.fm publishing are paused."
                    ) {
                        Button("End Demo") { model.setDemoModeEnabled(false) }
                            .auraButton()
                    }
                }
                if model.snapshot.track != nil {
                    stage
                } else if showsLastPlay, let lastPlay {
                    lastPlayedStage(lastPlay)
                } else {
                    emptyStage
                }
                ConnectionStrip()
                HomeTotals()
                    .padding(.top, BrandSpacing.sm)
                RecentShelf(hidden: showsLastPlay ? lastPlay : nil)
            }
            .frame(maxWidth: DashboardLayout.contentWidth, alignment: .leading)
            .padding(.horizontal, BrandMetrics.screenPadding)
            .padding(.top, BrandSpacing.md)
            .padding(.bottom, BrandMetrics.screenPadding)
            .frame(maxWidth: .infinity)
        }
        .background {
            CoverBackdrop(image: cover)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.8), value: palette)
        }
        .environment(\.appTheme, pageTheme)
        .task(id: cover.map(ObjectIdentifier.init)) {
            palette = cover?.cgImage(forProposedRect: nil, context: nil, hints: nil).flatMap(CoverPalette.init(cover:))
        }
    }

    // MARK: Stage

    private var stage: some View {
        let isPlaying = model.snapshot.state == .playing
        return StageLayout { size in
            ArtworkView(
                image: model.artworkImage,
                size: size,
                accessibilityDescription: artworkAccessibilityDescription,
                placeholderText: artworkPlaceholder,
                isPlaying: isPlaying
            )
            .id(currentTrackIdentifier)
            .transition(.opacity)
        } details: {
            VStack(alignment: .leading, spacing: BrandSpacing.lg) {
                TrackHeading(
                    label: eyebrow,
                    title: model.snapshot.track?.title ?? "",
                    artist: model.snapshot.track?.artist ?? "",
                    album: model.snapshot.track?.album)
                if let track = model.snapshot.track, track.supportsFiniteProgress {
                    PlaybackProgress(snapshot: model.snapshot, duration: track.duration)
                }
                HStack(spacing: BrandSpacing.lg) {
                    if model.canControlPlayback { transportControls }
                    moreMenu
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: currentTrackIdentifier)
    }

    private func lastPlayedStage(_ play: ActivityRecord) -> some View {
        StageLayout { size in
            StoredCover(play: play, size: size) { lastCover = $0 }
        } details: {
            VStack(alignment: .leading, spacing: BrandSpacing.lg) {
                TrackHeading(
                    label: "Last played \(play.startedAt.formatted(.relative(presentation: .named)))",
                    title: play.title, artist: play.artist, album: play.album)
                if let app = play.platformRaw.flatMap(PlaybackPlatform.init(rawValue:)), let url = app.applicationURL {
                    Button("Open \(app.rawValue)", systemImage: "arrow.up.forward.app") {
                        NSWorkspace.shared.openApplication(at: url, configuration: .init())
                    }
                    .auraButton(prominent: true)
                    .controlSize(.large)
                }
                Text("Aura is watching for music. The next song shows up here by itself.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var transportControls: some View {
        HStack(spacing: BrandSpacing.md) {
            TransportButton(title: "Previous", symbol: "backward.fill", diameter: 46) {
                model.performPlaybackControl(.previous)
            }
            TransportButton(
                title: model.snapshot.state == .playing ? "Pause" : "Play",
                symbol: model.snapshot.state == .playing ? "pause.fill" : "play.fill",
                diameter: 64,
                prominent: true
            ) {
                model.performPlaybackControl(.toggle)
            }
            .keyboardShortcut(.space, modifiers: [])
            TransportButton(title: "Next", symbol: "forward.fill", diameter: 46) {
                model.performPlaybackControl(.next)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Control \(model.snapshot.track?.platform.rawValue ?? "playback")")
    }

    private var moreMenu: some View {
        Menu {
            if !model.demoModeEnabled {
                Button("Reload Album Artwork", systemImage: "photo.badge.arrow.down") {
                    model.retryCurrentArtwork()
                }
            }
            if let track = model.snapshot.track, !model.demoModeEnabled {
                DontScrobbleMenu(title: track.title, artist: track.artist, platform: track.platform)
            }
            if let url = model.snapshot.track?.appleMusicURL {
                Link(destination: url) {
                    Label("Open in \(model.snapshot.track?.platform.rawValue ?? "Music")", systemImage: "arrow.up.forward.app")
                }
            }
            Button("Discord Settings", systemImage: "bubble.left.and.bubble.right") {
                model.openSettings(.discord)
            }
            Button("Last.fm Settings", systemImage: "dot.radiowaves.left.and.right") {
                model.openSettings(.lastFM)
            }
            Divider()
            Button(model.isPrivate ? "End Private Mode" : "Go Private", systemImage: model.isPrivate ? "eye" : "eye.slash") {
                model.isPrivate ? model.endPrivateMode() : model.setPrivate(until: nil)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Color.primary.opacity(0.85))
                .frame(width: 46, height: 46)
                .background(.primary.opacity(0.08), in: .circle)
                .contentShape(.circle)
        }
        .menuStyle(.button)
        .buttonStyle(RoundButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions")
        .accessibilityLabel("More actions")
    }

    private var emptyStage: some View {
        VStack(spacing: BrandSpacing.lg) {
            BrandMark()
                .frame(width: 96, height: 96)
            VStack(spacing: BrandSpacing.sm) {
                Text(model.demoModeEnabled ? "Starting demo playback…" : "Nothing playing yet")
                    .font(BrandTypography.pageTitle)
                Text(
                    model.demoModeEnabled
                        ? "A sample track will appear here in a moment."
                        : "Start a song in a supported music app and Aura will pick it up."
                )
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }
            if !model.demoModeEnabled {
                HStack(spacing: BrandSpacing.xs) {
                    ForEach(PlaybackPlatform.allCases) { platform in
                        Text(platform.rawValue)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, BrandSpacing.sm)
                            .padding(.vertical, 5)
                            .background(.primary.opacity(0.06), in: .capsule)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Supported apps: \(PlaybackPlatform.allCases.map(\.rawValue).joined(separator: ", "))")
                Button("Try Demo Playback", systemImage: "play.fill") {
                    model.setDemoModeEnabled(true)
                }
                .auraButton(prominent: true)
                .controlSize(.large)
                .help("Try Aura without a music app or service account")
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, BrandSpacing.xxxl)
        .accessibilityElement(children: .contain)
    }

    // MARK: Copy

    private var eyebrow: String {
        let platform = model.snapshot.track?.platform.rawValue
        switch model.snapshot.state {
        case .playing: return ["Now playing", platform].compactMap { $0 }.joined(separator: " · ")
        case .paused: return ["Paused", platform].compactMap { $0 }.joined(separator: " · ")
        case .stopped: return "Stopped"
        }
    }

    private var artworkAccessibilityDescription: String {
        guard let track = model.snapshot.track else { return "Album artwork unavailable" }
        if model.artworkLoadState == .available(.generatedPlaceholder) {
            return "Designed album placeholder for \(track.title)"
        }
        return model.artworkImage == nil ? "Album artwork unavailable for \(track.title)" : "Album artwork for \(track.title)"
    }

    private var artworkPlaceholder: String? {
        guard let track = model.snapshot.track else { return nil }
        let words = track.album?.isEmpty == false ? track.album!.split(separator: " ") : track.title.split(separator: " ")
        let letters = words.prefix(2).compactMap(\.first)
        return letters.isEmpty ? nil : String(letters).uppercased()
    }

    private var currentTrackIdentifier: String {
        model.snapshot.track?.identity.persistentID ?? "empty"
    }
}

/// Cover beside the words when there is room, above them when there is not.
private struct StageLayout<Cover: View, Details: View>: View {
    @ViewBuilder let cover: (CGFloat) -> Cover
    @ViewBuilder let details: Details

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(size: BrandMetrics.stageArtwork, minimum: 420)
            row(size: BrandMetrics.stageArtworkCompact, minimum: 300)
            VStack(alignment: .leading, spacing: BrandSpacing.lg) {
                lit(BrandMetrics.stageArtworkCompact)
                details.environment(\.isCompactStage, true)
            }
        }
        .padding(.vertical, BrandSpacing.lg)
    }

    private func row(size: CGFloat, minimum: CGFloat) -> some View {
        HStack(alignment: .center, spacing: BrandSpacing.xxl) {
            lit(size)
            details.frame(minWidth: minimum, idealWidth: minimum, maxWidth: .infinity, alignment: .leading)
        }
    }

    private func lit(_ size: CGFloat) -> some View {
        cover(size).shadow(color: .black.opacity(0.35), radius: 30, y: 16)
    }
}

extension EnvironmentValues {
    /// Whether the cover sits above the words, in a narrow window.
    @Entry fileprivate var isCompactStage = false
}

private struct TrackHeading: View {
    @Environment(\.isCompactStage) private var isCompact
    let label: String
    let title: String
    let artist: String
    let album: String?

    var body: some View {
        VStack(alignment: .leading, spacing: BrandSpacing.xs) {
            Text(label)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text(title)
                .font(isCompact ? BrandTypography.pageTitle : BrandTypography.heroTitle)
                .lineLimit(3)
                .minimumScaleFactor(0.7)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(artist)
                .font(.title2.weight(.medium))
                .lineLimit(1)
            if let album, !album.isEmpty {
                Text(album)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

extension PlaybackPlatform {
    /// The installed app, or `nil` for services that play in a browser.
    fileprivate var applicationURL: URL? {
        let bundleID: String? =
            switch self {
            case .appleMusic: "com.apple.Music"
            case .spotify: "com.spotify.client"
            case .tidal: "com.tidal.desktop"
            case .youtubeMusic: nil
            }
        return bundleID.flatMap(NSWorkspace.shared.urlForApplication(withBundleIdentifier:))
    }
}

// MARK: - Connections

/// Player, Discord, and Last.fm on one line. Each opens to explain itself, and a
/// problem that needs the person appears underneath with its fix.
private struct ConnectionStrip: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: BrandSpacing.sm) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    sourceStage
                    divider
                    discordStage
                    divider
                    lastFMStage
                }
                VStack(spacing: 0) {
                    sourceStage
                    discordStage
                    lastFMStage
                }
            }
            .background(.primary.opacity(0.06), in: .rect(cornerRadius: BrandRadius.md, style: .continuous))
            problem
        }
    }

    private var divider: some View {
        Rectangle().fill(BrandColors.hairline).frame(width: 1, height: 28)
    }

    @ViewBuilder
    private var problem: some View {
        if model.musicStatus == .awaitingPermission {
            AuraCallout(
                symbol: "lock.fill", tint: BrandColors.warning, title: "Aura can’t see what’s playing",
                message: model.musicStatus.detailLabel ?? "Allow access to your music app to continue."
            ) {
                Button("Allow Access") { model.openAutomationSettings() }.auraButton(prominent: true)
            }
        } else if case .failed(let message) = model.discordStatus, !model.isPrivate, model.preferences.discordEnabled {
            AuraCallout(symbol: "exclamationmark.triangle.fill", tint: BrandColors.warning, title: "Discord isn’t connected", message: message) {
                Button("Try Again") { model.refreshDiscord() }.auraButton()
            }
        } else if model.captureStatus.status.needsPersonAction, let action = model.captureStatus.recoveryAction {
            AuraCallout(
                symbol: "exclamationmark.triangle.fill", tint: BrandColors.error, title: model.captureStatus.headline,
                message: model.captureStatus.explanation
            ) {
                Button(action.buttonTitle) { model.performCaptureRecovery(action) }.auraButton()
            }
        }
    }

    private var sourceStage: some View {
        PipelineStage(
            role: "Player",
            name: model.snapshot.track == nil ? "Player" : model.playbackServiceName,
            symbol: "music.note",
            statusTitle: isWaiting ? "Waiting for music" : model.musicStatus.presentationLabel,
            statusTint: model.musicStatus.tintColor
        ) {
            Text(model.musicStatus.detailLabel ?? sourceDetail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: BrandSpacing.xs) {
                Image(systemName: artworkSymbol)
                    .foregroundStyle(artworkTint)
                    .accessibilityHidden(true)
                Text(artworkDetail)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
                if model.snapshot.track != nil, !model.demoModeEnabled {
                    Button("Reload Artwork", systemImage: "arrow.clockwise") { model.retryCurrentArtwork() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Clear the cached cover and load it again")
                }
            }
            .font(.caption)
            if model.musicStatus == .awaitingPermission {
                Button("Allow Access") { model.openAutomationSettings() }
                    .auraButton(prominent: true)
                    .controlSize(.small)
            }
        }
    }

    private var discordStage: some View {
        PipelineStage(
            role: "Presence",
            name: "Discord",
            symbol: "bubble.left.and.bubble.right.fill",
            statusTitle: model.isPrivate ? "Paused" : model.discordStatus.presentationLabel,
            statusTint: model.isPrivate ? BrandColors.warning : model.discordStatus.tintColor
        ) {
            Text(discordDetail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.isPrivate {
                Button("Resume Sharing") { model.endPrivateMode() }
                    .auraButton()
                    .controlSize(.small)
            } else if !model.preferences.discordEnabled {
                Button("Set Up Discord") { model.openSettings(.discord) }
                    .auraButton()
                    .controlSize(.small)
            } else if let title = discordRecoveryTitle {
                Button(title) { model.refreshDiscord() }
                    .auraButton()
                    .controlSize(.small)
            }
        }
    }

    private var lastFMStage: some View {
        let presentation = model.captureStatus
        let tint = presentation.status.tint(theme, in: colorScheme)
        return PipelineStage(
            role: "Scrobbling",
            name: "Last.fm",
            symbol: "dot.radiowaves.left.and.right",
            statusTitle: model.preferences.lastFMEnabled ? presentation.status.title : "Off",
            statusTint: tint
        ) {
            VStack(alignment: .leading, spacing: BrandMetrics.titleDetailSpacing) {
                Text(presentation.headline)
                    .font(.callout.weight(.semibold))
                    .lineLimit(2)
                Text(presentation.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let progress = presentation.progress {
                HStack(spacing: BrandSpacing.sm) {
                    AuraProgressBar(value: progress, live: model.snapshot.state == .playing, height: 4)
                    if case .listening(_, let remaining) = model.scrobblePresentation {
                        Text(remaining.formattedDuration)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement()
                .accessibilityLabel("Scrobble eligibility")
                .accessibilityValue(progress.formatted(.percent.precision(.fractionLength(0))))
            }
            if let action = presentation.recoveryAction {
                Button(action.buttonTitle) { model.performCaptureRecovery(action) }
                    .auraButton()
                    .controlSize(.small)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(presentation.accessibilitySummary)
    }

    private var isWaiting: Bool { model.snapshot.track == nil && [.inactive, .connected].contains(model.musicStatus) }

    private var sourceDetail: String {
        model.snapshot.track == nil ? "Watching for playback on this Mac" : "Reading playback on this Mac"
    }

    private var discordDetail: String {
        if model.isPrivate { return "Private Mode has cleared your presence." }
        guard model.preferences.discordEnabled else { return "Presence sharing is off." }
        switch model.discordStatus {
        case .connected: return connectionDetail(for: .discord)
        case .offline: return "Discord Desktop is closed. Aura reconnects when it opens."
        case .inactive: return "Ready. Aura shares when music plays."
        case .failed(let message): return message
        default: return connectionDetail(for: .discord)
        }
    }

    private var discordRecoveryTitle: String? {
        switch model.discordStatus {
        case .offline: "Check Again"
        case .failed: "Try Again"
        default: nil
        }
    }

    private var artworkDetail: String {
        switch model.artworkLoadState {
        case .idle: "Artwork appears with the next track"
        case .loading: "Finding the best matching cover…"
        case .available(let source): source.label
        case .unavailable: "No trustworthy cover found"
        }
    }

    private var artworkSymbol: String {
        switch model.artworkLoadState {
        case .idle: "photo"
        case .loading: "arrow.trianglehead.2.clockwise.rotate.90"
        case .available: "photo.fill"
        case .unavailable: "photo.badge.exclamationmark"
        }
    }

    private var artworkTint: Color {
        switch model.artworkLoadState {
        case .available: BrandColors.success
        case .unavailable: BrandColors.warning
        default: BrandColors.neutral
        }
    }

    private func connectionDetail(for id: IntegrationID) -> String {
        guard let health = model.integrationHealth.first(where: { $0.integration == id }) else {
            return "No successful connection yet"
        }
        if let date = health.lastSuccessfulAt {
            return "Last connected \(date.formatted(.relative(presentation: .named)))"
        }
        return health.summary
    }
}

/// One part of the strip: a name and a state in words, with the rest a click away.
private struct PipelineStage<Content: View>: View {
    let role: String
    let name: String
    let symbol: String
    let statusTitle: String
    let statusTint: Color
    @ViewBuilder var content: Content
    @State private var isOpen = false

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: BrandSpacing.sm) {
                Image(systemName: symbol)
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                Text(name).fontWeight(.semibold)
                HStack(spacing: 5) {
                    StatusDot(tint: statusTint)
                    Text(statusTitle).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .font(.callout)
            .lineLimit(1)
            .padding(.horizontal, BrandSpacing.md)
            .padding(.vertical, BrandMetrics.cardPaddingCompact)
            .frame(minWidth: 200, maxWidth: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("\(role): show details")
        .accessibilityLabel("\(role), \(name)")
        .accessibilityValue(statusTitle)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: BrandMetrics.cardContentSpacing) {
                HStack {
                    Text(name).font(.headline)
                    Spacer()
                    StatusPill(title: statusTitle, tint: statusTint)
                }
                content
            }
            .padding(BrandMetrics.cardPadding)
            .frame(width: 300, alignment: .leading)
        }
    }
}

// Titles, symbols, and tone come from `AuraCore` so every view
// apps describe the same situation identically. Only the palette is local.
extension CaptureStatusPresentation.Status {
    /// Status tone is semantic and fixed, with one exception: "active" is the app
    /// speaking about itself, so it follows the chosen theme instead of pinning
    /// the default indigo onto every other palette.
    func tint(_ theme: AppTheme, in scheme: ColorScheme) -> Color {
        switch tone {
        case .positive: BrandColors.success
        case .active: theme.readablePrimary(for: scheme)
        case .paused: BrandColors.warning
        case .neutral: BrandColors.neutral
        case .critical: BrandColors.error
        }
    }
}
