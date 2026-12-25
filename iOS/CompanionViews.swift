import AuraCore
import MusicKit
import SwiftUI

struct CompanionRootView: View {
    let model: CompanionAppModel
    var body: some View {
        Group {
            if !model.hasLoadedAccount {
                CompanionBrandMark()
                    .frame(width: 96, height: 96)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Opening Aura")
            } else if model.needsOnboarding {
                LastFMOnboardingView(model: model)
            } else {
                LastFMAppShell(model: model)
            }
        }
        .tint(CompanionBrand.scrobbleRed)
        .preferredColorScheme(.dark)
        .background(CompanionBrand.canvas.ignoresSafeArea())
        .alert("Aura", isPresented: Binding(get: { model.statusMessage != nil }, set: { if !$0 { model.statusMessage = nil } })) {
            Button("OK") { model.statusMessage = nil }
        } message: {
            Text(model.statusMessage ?? "")
        }
        .sheet(item: Binding(get: { model.presentedEditor }, set: { model.presentedEditor = $0 })) { MetadataEditor(model: model, listen: $0) }
    }
}

struct LastFMOnboardingView: View {
    let model: CompanionAppModel
    @State private var apiKey = ""
    @State private var sharedSecret = ""
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: CompanionSpacing.lg) {
                    header
                    if model.lastFMUsername != nil {
                        CompanionReadinessView(model: model)
                    } else if model.hasLastFMCredentials {
                        authorizationActions
                    } else {
                        credentialForm
                    }
                    footnote
                }
                .companionReadableColumn()
                .padding(.horizontal, CompanionSpacing.lg)
                .padding(.vertical, CompanionSpacing.xl)
            }
            .background(CompanionBrand.canvas.ignoresSafeArea())
        }
    }

    private var header: some View {
        VStack(spacing: CompanionSpacing.md) {
            CompanionBrandMark()
                .frame(width: 96, height: 96)
                .padding(CompanionSpacing.md)
                .background(CompanionBrand.indigo.opacity(0.10), in: Circle())
            VStack(spacing: CompanionSpacing.xs) {
                Text("Connect Last.fm")
                    .font(.largeTitle.bold())
                Text(
                    model.hasLastFMCredentials
                        ? "Your API credentials are saved. Finish by authorizing your Last.fm account."
                        : "Add your own Last.fm API application once, then authorize your account."
                )
                .font(.callout)
                .foregroundStyle(CompanionBrand.secondaryText)
                .multilineTextAlignment(.center)
            }
        }
        .padding(.bottom, CompanionSpacing.xs)
        .accessibilityElement(children: .combine)
    }

    private var authorizationActions: some View {
        VStack(spacing: CompanionSpacing.sm) {
            Button("Authorize with Last.fm") { Task { await model.connectLastFM() } }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .frame(maxWidth: .infinity)
            if model.hasPendingLastFMAuthorization {
                Button("I've Authorized — Finish Connection") { Task { await model.finishLastFMConnection() } }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .frame(maxWidth: .infinity)
                Text("If Last.fm leaves the browser open after approval, return here and tap Finish Connection.")
                    .font(.caption)
                    .foregroundStyle(CompanionBrand.secondaryText)
                    .multilineTextAlignment(.center)
            }
            Button("Use Different API Credentials") { Task { await model.clearLastFMCredentials() } }
                .font(.footnote.weight(.medium))
                .foregroundStyle(CompanionBrand.secondaryText)
                .padding(.top, CompanionSpacing.xs)
        }
        .companionCard(padding: CompanionSpacing.lg)
    }

    private var credentialForm: some View {
        VStack(alignment: .leading, spacing: CompanionSpacing.md) {
            Text("API credentials")
                .font(.subheadline.weight(.semibold))
            VStack(spacing: CompanionSpacing.sm) {
                TextField("API key", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                SecureField("Shared secret", text: $sharedSecret)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
            }
            Button {
                isSaving = true
                Task {
                    if await model.saveLastFMCredentials(apiKey: apiKey, sharedSecret: sharedSecret) {
                        await model.connectLastFM()
                    }
                    isSaving = false
                }
            } label: {
                if isSaving { ProgressView().frame(maxWidth: .infinity) } else { Text("Save and Authorize").frame(maxWidth: .infinity) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(
                isSaving || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || sharedSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Link(destination: URL(string: "https://www.last.fm/api/account/create")!) {
                Label("Create a Last.fm API application", systemImage: "arrow.up.right.square")
                    .font(.footnote.weight(.medium))
            }
        }
        .companionCard(padding: CompanionSpacing.lg)
    }

    private var footnote: some View {
        Label {
            Text("Set the callback URL to https://presence-fm.vercel.app/lastfm-callback.html. Credentials stay in this iPhone's Keychain.")
        } icon: {
            Image(systemName: "lock.fill")
        }
        .font(.caption)
        .foregroundStyle(CompanionBrand.secondaryText)
        .padding(.horizontal, CompanionSpacing.xs)
    }
}

struct CompanionReadinessView: View {
    let model: CompanionAppModel

    var body: some View {
        VStack(spacing: CompanionSpacing.md) {
            HStack {
                CompanionStatusPill(title: "Last.fm connected", symbol: "checkmark.circle.fill", tint: CompanionBrand.success)
                Spacer()
            }
            CompanionCaptureStatusCard(model: model)
            VStack(spacing: CompanionSpacing.sm) {
                if model.musicAuthorization != .authorized {
                    Button("Allow Apple Music Access") { Task { await model.requestMusicAccess() } }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .frame(maxWidth: .infinity)
                }
                Button(model.isReadyForCapture ? "Find Past Plays and Continue" : "Continue with Limited Capture") {
                    Task {
                        if model.isReadyForCapture { await model.importAvailableAppleMusicHistory() }
                        model.completeReadiness()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .frame(maxWidth: .infinity)
                if model.isReadyForCapture {
                    Button("Continue Without Importing") { model.completeReadiness() }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .frame(maxWidth: .infinity)
                }
            }
            Text(
                "iOS may suspend background observation. Aura checks recent plays when the system gives it runtime; keeping the app open provides the strongest evidence."
            )
            .font(.caption)
            .foregroundStyle(CompanionBrand.secondaryText)
            .multilineTextAlignment(.center)
        }
        .companionCard(padding: CompanionSpacing.lg)
    }
}

struct CompanionCaptureStatusCard: View {
    let model: CompanionAppModel

    var body: some View {
        let presentation = model.captureStatus
        VStack(alignment: .leading, spacing: CompanionSpacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: CompanionSpacing.sm) {
                CompanionStatusPill(
                    title: presentation.status.title,
                    symbol: presentation.status.symbol,
                    tint: presentation.status.tint
                )
                Spacer()
                if let timestamp = presentation.timestamp {
                    Text(timestamp, style: .relative)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(CompanionBrand.secondaryText)
                }
            }
            if let evidence = model.nowPlaying {
                HStack(spacing: CompanionSpacing.sm) {
                    // The halo sweeps while a track is actually being observed, which
                    // is the companion's only live-playback surface.
                    SweepingCompanionBrandMark(isPlaying: true)
                        .frame(width: CompanionMetrics.tile, height: CompanionMetrics.tile)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: CompanionMetrics.titleDetailSpacing) {
                        Text(evidence.originalMetadata.title)
                            .font(.title3.weight(.semibold))
                            .lineLimit(1)
                        Text(evidence.originalMetadata.artist)
                            .font(.subheadline)
                            .foregroundStyle(CompanionBrand.secondaryText)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 2)
            }
            if let progress = presentation.progress {
                ProgressView(value: progress)
                    .tint(CompanionBrand.lilac)
                    .accessibilityLabel("Scrobble eligibility")
                    .accessibilityValue(progress.formatted(.percent.precision(.fractionLength(0))))
            }
            VStack(alignment: .leading, spacing: CompanionMetrics.titleDetailSpacing) {
                Text(presentation.headline)
                    .font(.subheadline.weight(.semibold))
                Text(presentation.explanation)
                    .font(.caption)
                    .foregroundStyle(CompanionBrand.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let action = presentation.recoveryAction {
                Button(action.buttonTitle) { Task { await model.performCaptureRecovery(action) } }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 2)
            }
        }
        .companionCard()
        // The pill, headline, explanation, and progress are one statement, so
        // VoiceOver reads them as one stop instead of four fragments. The
        // recovery button stays separately focusable.
        .accessibilityElement(children: .contain)
        .accessibilityRepresentation {
            VStack {
                Text(presentation.accessibilitySummary)
                if let action = presentation.recoveryAction {
                    Button(action.buttonTitle) { Task { await model.performCaptureRecovery(action) } }
                }
            }
        }
    }
}

/// Everything Aura captured on this iPhone: the current play, plays that need a
/// decision, and what happened to the rest.
struct CompanionListeningView: View {
    let model: CompanionAppModel
    @State private var isConfirmingDismissAll = false

    var body: some View {
        // Read once: the model derives these lists on every access.
        let uncertain = model.uncertainItems
        let captured = model.capturedPlays.filter { $0.state != .review }
        return List {
            Section {
                CompanionCaptureStatusCard(model: model)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            if !uncertain.isEmpty {
                Section {
                    ForEach(uncertain) { listen in
                        Menu {
                            Button("Approve and Scrobble", systemImage: "checkmark") { Task { await model.approve(listen) } }
                                .disabled(listen.canonicalMetadata.startedAt == nil)
                            Button("Edit Details", systemImage: "pencil") { model.presentedEditor = listen }
                            Button("Dismiss", systemImage: "xmark", role: .destructive) { Task { await model.dismiss(listen) } }
                        } label: {
                            ListenRow(listen: listen, detail: model.reviewExplanation(listen.reviewReason))
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Approve, edit or dismiss this play")
                    }
                } header: {
                    CompanionSectionHeader(title: "Needs review") {
                        Menu("All") {
                            Button("Approve All", systemImage: "checkmark") { Task { await model.approveAll() } }
                            Button("Dismiss All", systemImage: "trash", role: .destructive) { isConfirmingDismissAll = true }
                        }
                        .textCase(nil)
                    }
                } footer: {
                    Text("Aura could not verify these plays, so nothing is sent until you choose.")
                }
            }
            Section {
                if captured.isEmpty {
                    Text("Songs you play in Apple Music while Aura is running appear here.")
                        .foregroundStyle(CompanionBrand.secondaryText)
                }
                ForEach(captured.prefix(100)) { listen in
                    if listen.state == .failed || listen.state == .queued {
                        Menu {
                            Button("Try Again", systemImage: "arrow.clockwise") { Task { await model.approve(listen) } }
                            Button("Edit Details", systemImage: "pencil") { model.presentedEditor = listen }
                        } label: {
                            ListenRow(listen: listen, detail: listen.failureReason)
                        }
                        .buttonStyle(.plain)
                    } else {
                        ListenRow(listen: listen)
                    }
                }
            } header: {
                CompanionSectionHeader(title: "Captured on this iPhone")
            }
        }
        .listStyle(.insetGrouped)
        .companionCanvas()
        .navigationTitle("Listening")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Dismiss every play that needs review?", isPresented: $isConfirmingDismissAll, titleVisibility: .visible) {
            Button("Dismiss All", role: .destructive) { Task { await model.dismissAll() } }
        } message: {
            Text("Dismissed plays are not sent to Last.fm.")
        }
    }
}

/// One line on the main screen that says whether plays are being captured, and
/// opens the detail behind it.
struct CompanionCaptureStrip: View {
    let model: CompanionAppModel

    var body: some View {
        let presentation = model.captureStatus
        let reviewCount = model.uncertainItems.count
        NavigationLink {
            CompanionListeningView(model: model)
        } label: {
            HStack(spacing: CompanionSpacing.sm) {
                Image(systemName: presentation.status.symbol)
                    .foregroundStyle(presentation.status.tint)
                VStack(alignment: .leading, spacing: CompanionMetrics.titleDetailSpacing) {
                    Text(presentation.headline).font(.subheadline.weight(.semibold))
                    if let evidence = model.nowPlaying {
                        Text("\(evidence.originalMetadata.title) by \(evidence.originalMetadata.artist)")
                            .font(.caption)
                            .foregroundStyle(CompanionBrand.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: CompanionSpacing.xs)
                if reviewCount > 0 {
                    CompanionStatusPill(title: "\(reviewCount) to review", symbol: "questionmark.circle.fill", tint: CompanionBrand.warning)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CompanionBrand.secondaryText)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, CompanionMetrics.headerHorizontal)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(CompanionBrand.surface.opacity(0.55))
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows captured plays and anything that needs review")
    }
}

// Titles, symbols, and tone come from `AuraCore` so the iPhone and Mac
// apps describe the same situation identically. Only the palette is local.
private extension CaptureStatusPresentation.Status {
    var tint: Color {
        switch tone {
        case .positive: CompanionBrand.success
        case .active: CompanionBrand.indigo
        case .paused: CompanionBrand.warning
        case .neutral: CompanionBrand.neutral
        case .critical: CompanionBrand.error
        }
    }
}

/// A list section header in title case with an optional trailing accessory.
struct CompanionSectionHeader<Accessory: View>: View {
    private let title: String
    private let accessory: Accessory

    init(title: String, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.accessory = accessory()
    }

    var body: some View {
        HStack {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .textCase(nil)
            Spacer()
            accessory
        }
    }
}

extension CompanionSectionHeader where Accessory == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}

/// A compact tinted capsule used for scrobble and capture states.
struct CompanionStatusPill: View {
    let title: String
    let symbol: String
    let tint: Color

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, CompanionMetrics.capsuleHorizontal)
            .padding(.vertical, CompanionMetrics.capsuleVertical)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

struct ListenRow: View {
    let listen: CanonicalListen
    /// A sentence about this play, such as why it needs review.
    var detail: String?

    var body: some View {
        HStack(spacing: CompanionSpacing.md) {
            Image(systemName: icon)
                .font(.callout.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: CompanionMetrics.tile, height: CompanionMetrics.tile)
                .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: CompanionRadius.tile(CompanionMetrics.tile), style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: CompanionMetrics.titleDetailSpacing) {
                Text(listen.canonicalMetadata.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(listen.canonicalMetadata.artist)
                    .font(.subheadline)
                    .foregroundStyle(CompanionBrand.secondaryText)
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(CompanionBrand.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: CompanionSpacing.xs)
            VStack(alignment: .trailing, spacing: CompanionMetrics.titleDetailSpacing) {
                Text(stateTitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(color)
                    .padding(.horizontal, CompanionMetrics.capsuleHorizontal)
                    .padding(.vertical, CompanionMetrics.capsuleVertical)
                    .background(color.opacity(0.14), in: Capsule())
                if let date = listen.canonicalMetadata.startedAt {
                    Text(date, style: .time)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, CompanionMetrics.rowVerticalPadding)
        .accessibilityElement(children: .combine)
    }

    private var stateTitle: String {
        switch listen.state {
        case .listening: "Listening"
        case .review: "Review"
        case .queued: "Waiting"
        case .submitting: "Sending"
        case .submitted: "Scrobbled"
        case .failed: "Not accepted"
        case .dismissed: "Dismissed"
        case .privateListen: "Private"
        }
    }

    private var icon: String {
        switch listen.state {
        case .submitted: "checkmark.circle.fill"
        case .review: "questionmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .privateListen: "eye.slash.fill"
        default: "music.note"
        }
    }

    private var color: Color {
        switch listen.state {
        case .submitted: CompanionBrand.success
        case .review: CompanionBrand.warning
        case .failed: CompanionBrand.error
        default: CompanionBrand.indigo
        }
    }
}

struct CompanionSettingsView: View {
    let model: CompanionAppModel
    @State private var isConfirmingCredentialRemoval = false
    @State private var isConfirmingDisconnect = false

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    CompanionListeningView(model: model)
                } label: {
                    LabeledContent {
                        if !model.uncertainItems.isEmpty { Text("\(model.uncertainItems.count) to review") }
                    } label: {
                        Label("Listening", systemImage: "waveform")
                    }
                }
                LabeledContent("Waiting to send", value: String(model.waitingCount))
            } header: {
                CompanionSectionHeader(title: "Captured plays")
            }
            Section {
                LabeledContent("Permission", value: permissionTitle)
                if model.musicAuthorization == .notDetermined {
                    Button("Allow Apple Music Access", systemImage: "music.note") { Task { await model.requestMusicAccess() } }
                }
                Button("Check Recent Plays Now", systemImage: "arrow.triangle.2.circlepath") { Task { await model.reconcile() } }
            } header: {
                CompanionSectionHeader(title: "Apple Music")
            } footer: {
                Text("Looks for recent plays Aura missed and sends anything still waiting.")
            }
            Section {
                if let username = model.lastFMUsername {
                    LabeledContent("Account", value: username)
                    Button("Disconnect", systemImage: "person.crop.circle.badge.xmark", role: .destructive) {
                        isConfirmingDisconnect = true
                    }
                } else {
                    Button("Connect Last.fm", systemImage: "link") { Task { await model.connectLastFM() } }
                }
                Button("Replace API Credentials", systemImage: "key", role: .destructive) {
                    isConfirmingCredentialRemoval = true
                }
            } header: {
                CompanionSectionHeader(title: "Last.fm")
            } footer: {
                Text("Credentials are stored in this device's Keychain and are never synced by Aura.")
            }
            Section {
                Toggle(
                    "Private Mode",
                    isOn: Binding(get: { model.snapshot.privateMode }, set: { value in Task { await model.setPrivateMode(value) } })
                )
                LabeledContent("iCloud", value: model.cloudStatus)
            } header: {
                CompanionSectionHeader(title: "Privacy and sync")
            } footer: {
                Text(
                    "While Private Mode is on, nothing you play on this iPhone is sent to Last.fm. Plays heard during Private Mode stay private after you turn it off."
                )
            }
            Section {
                Button("Prepare Redacted Export", systemImage: "doc.badge.gearshape") { Task { await model.exportDiagnostics() } }
                if let url = model.diagnosticsURL {
                    ShareLink(item: url) { Label("Share Diagnostics", systemImage: "square.and.arrow.up") }
                }
            } header: {
                CompanionSectionHeader(title: "Diagnostics")
            } footer: {
                Text("The export lists Aura's recent activity. It leaves out your account and API credentials.")
            }
        }
        .companionCanvas()
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Disconnect Last.fm?", isPresented: $isConfirmingDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await model.disconnectLastFM() } }
        } message: {
            Text("Aura stops scrobbling from this iPhone. Captured plays stay on it.")
        }
        .confirmationDialog("Replace API credentials?", isPresented: $isConfirmingCredentialRemoval, titleVisibility: .visible) {
            Button("Remove and Disconnect", role: .destructive) { Task { await model.clearLastFMCredentials() } }
        } message: {
            Text("This removes the saved API key and disconnects Last.fm. Captured plays stay on this iPhone.")
        }
    }

    private var permissionTitle: String {
        switch model.musicAuthorization {
        case .authorized: "Allowed"
        case .denied: "Turned off"
        case .restricted: "Restricted"
        case .notDetermined: "Not asked yet"
        @unknown default: "Unknown"
        }
    }
}

struct MetadataEditor: View {
    let model: CompanionAppModel
    let listen: CanonicalListen
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var artist: String
    @State private var album: String
    @State private var isShowingSaveError = false

    init(model: CompanionAppModel, listen: CanonicalListen) {
        self.model = model
        self.listen = listen
        _title = State(initialValue: listen.canonicalMetadata.title)
        _artist = State(initialValue: listen.canonicalMetadata.artist)
        _album = State(initialValue: listen.canonicalMetadata.album ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                    TextField("Artist", text: $artist)
                    TextField("Album", text: $album)
                } header: {
                    CompanionSectionHeader(title: "Submitted metadata")
                } footer: {
                    Text("The original capture remains in the local audit trail. Timestamp, duration, and source identity cannot be changed.")
                }
            }
            .companionCanvas()
            .navigationTitle("Correct Metadata")
            .alert("Could Not Save", isPresented: $isShowingSaveError) {
                Button("OK") {}
            } message: {
                Text("Your changes were not saved. Check the details and try again.")
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            guard await model.saveCorrection(id: listen.id, title: title, artist: artist, album: album.isEmpty ? nil : album) else {
                                isShowingSaveError = true
                                return
                            }
                            dismiss()
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || artist.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

#Preview { CompanionRootView(model: CompanionAppModel()) }
