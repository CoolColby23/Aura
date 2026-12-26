import SwiftData
import SwiftUI

struct DashboardView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            DashboardSidebar()
                .navigationSplitViewColumnWidth(min: 200, ideal: 216, max: 280)
        } detail: {
            detail
                // On the page, not the whole window, where it covered the sidebar.
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let issue = model.persistenceIssue {
                        PersistenceRecoveryBanner(message: issue)
                    }
                }
                .toolbar(removing: .title)
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        Button("Quick Open", systemImage: "magnifyingglass") {
                            model.commandPalettePresented = true
                        }
                        .help("Quick Open (⌘K)")
                    }
                }
        }
        .task { model.start() }
        .sheet(isPresented: $model.onboardingPresented) { OnboardingView().environment(model) }
        .sheet(isPresented: $model.commandPalettePresented) {
            CommandPaletteView().environment(model)
        }
        .frame(minWidth: DashboardLayout.minimumWidth, minHeight: DashboardLayout.minimumHeight)
    }

    @ViewBuilder
    private var detail: some View {
        Group {
            switch model.selectedSection {
            case .nowPlaying: NowPlayingView()
            case .history: ListeningHistoryView()
            case .queue: QueueView()
            case .diagnostics: DiagnosticsView()
            case .settings: SettingsView()
            }
        }
        .environment(model)
        .auraPanelBackground()
        .navigationTitle(detailTitle)
    }

    /// Still set for the Window menu and VoiceOver, even though the toolbar no
    /// longer shows it — each page opens with its own large title instead.
    private var detailTitle: String {
        model.selectedSection == .settings ? model.selectedSettingsCategory.rawValue : model.selectedSection.title
    }
}

private struct DashboardSidebar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme
    @Query(filter: #Predicate<ScrobbleRecord> { $0.stateRaw != "submitted" }) private var pendingRecords: [ScrobbleRecord]

    var body: some View {
        // The header and Private Mode control sit beside the list, not over it, so
        // rows never scroll underneath them in a short window.
        VStack(spacing: 0) {
            SidebarHeader()
                .padding(.horizontal, BrandSpacing.md)
                .padding(.top, BrandSpacing.xs)
                .padding(.bottom, BrandSpacing.sm)
            navigationList
            SidebarPrivacyBar()
                .padding(.horizontal, BrandSpacing.sm)
                .padding(.vertical, BrandSpacing.sm)
        }
    }

    /// Drawn here rather than with a sidebar list, whose selection takes the system
    /// accent color and fights with the cover beside it.
    private var navigationList: some View {
        let sections = visibleSections([.nowPlaying, .history, .queue, .diagnostics, .settings])
        return VStack(spacing: 2) {
            ForEach(sections) { row(for: $0) }
        }
        .padding(.horizontal, BrandSpacing.sm)
        .frame(maxHeight: .infinity, alignment: .top)
        .focusable(interactions: .activate)
        .onMoveCommand { direction in
            guard let index = sections.firstIndex(of: model.selectedSection) else { return }
            switch direction {
            case .up where index > 0: model.navigate(to: sections[index - 1])
            case .down where index < sections.count - 1: model.navigate(to: sections[index + 1])
            default: break
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar")
        .accessibilityIdentifier("dashboard.navigation")
    }

    private func row(for section: DashboardSection) -> some View {
        let isSelected = model.selectedSection == section
        return Button {
            model.navigate(to: section)
        } label: {
            HStack(spacing: BrandSpacing.sm) {
                Image(systemName: section.symbol)
                    .frame(width: 22)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                Text(section.title)
                Spacer(minLength: 0)
                if section == .queue, !pendingRecords.isEmpty {
                    Text(pendingRecords.count.formatted())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(pendingRecords.count == 1 ? "1 play waiting" : "\(pendingRecords.count.formatted()) plays waiting")
                }
            }
            .fontWeight(isSelected ? .semibold : .regular)
            .lineLimit(1)
            .padding(.horizontal, BrandSpacing.sm)
            .padding(.vertical, 7)
            .background(.primary.opacity(isSelected ? 0.12 : 0), in: .rect(cornerRadius: BrandRadius.xs, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("dashboard.section.\(section.id.rawValue)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            if section.canBeHidden {
                Button("Hide from Sidebar", systemImage: "eye.slash") {
                    model.preferences.toggleDashboardSection(section)
                    if model.selectedSection == section { model.navigate(to: .nowPlaying) }
                }
            }
        }
    }

    private func visibleSections(_ sections: [DashboardSection]) -> [DashboardSection] {
        sections.filter(model.preferences.isDashboardSectionVisible)
    }
}

struct SidebarHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: BrandSpacing.sm) {
            SweepingBrandMark(isPlaying: model.snapshot.state == .playing && !model.isPrivate)
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("Aura")
                    .font(BrandTypography.cardTitle)
                HStack(spacing: 5) {
                    StatusDot(tint: headerStatusColor, size: 6)
                    Text(headerDetail)
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Aura, \(headerDetail)")
    }

    private var headerDetail: String {
        if model.isPrivate { return "Private Mode" }
        if model.snapshot.state == .playing, let platform = model.snapshot.track?.platform {
            return "Listening on \(platform.rawValue)"
        }
        if model.snapshot.state == .paused { return "Paused" }
        return "Watching for music"
    }

    private var headerStatusColor: Color {
        if model.isPrivate { return BrandColors.warning }
        return model.snapshot.state == .playing ? BrandColors.blush : BrandColors.neutral
    }
}

/// The one privacy control the dashboard always shows. Private Mode is meant to
/// be close at hand, so it lives at the foot of the sidebar on every page and
/// says plainly what is on.
struct SidebarPrivacyBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: BrandSpacing.sm) {
            ModuleToggleCircle(
                symbol: model.isPrivate ? "eye.slash.fill" : "eye",
                isOn: model.isPrivate,
                tint: BrandColors.warning
            ) {
                model.isPrivate ? model.endPrivateMode() : model.setPrivate(until: nil)
            }
            .help(model.isPrivate ? "End Private Mode" : "Go Private until you resume")
            .accessibilityLabel(model.isPrivate ? "End Private Mode" : "Go Private")
            VStack(alignment: .leading, spacing: 1) {
                Text(model.isPrivate ? "Private" : "Sharing")
                    .font(.callout.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if !model.isPrivate {
                Menu {
                    Button("Private for 15 Minutes") { model.setPrivate(until: .now.addingTimeInterval(900)) }
                    Button("Private for 1 Hour") { model.setPrivate(until: .now.addingTimeInterval(3600)) }
                    Button("Private Until Resumed") { model.setPrivate(until: nil) }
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
        .padding(BrandSpacing.sm)
        .auraSurface(radius: BrandRadius.md)
        .accessibilityElement(children: .contain)
    }

    private var detail: String {
        if model.isPrivate {
            if let until = model.privateUntil { return "Until \(until.formatted(date: .omitted, time: .shortened))" }
            return "Until you resume"
        }
        return model.preferences.sharingSummary
    }
}

extension Preferences {
    /// What leaves the Mac right now, in the fewest words.
    var sharingSummary: String {
        switch (discordEnabled, lastFMEnabled) {
        case (true, true): "Discord · Last.fm"
        case (true, false): "Discord"
        case (false, true): "Last.fm"
        case (false, false): "Nothing is shared"
        }
    }
}
