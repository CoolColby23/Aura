import AppKit
import SwiftData
import SwiftUI
import UserNotifications

@main
struct AuraApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel
    @State private var updateManager = UpdateManager()

    init() {
        let opened = Self.openModel()
        _model = State(initialValue: opened)
        // Music detection must not depend on a window: at login, Aura may run
        // for days with only its menu-bar icon.
        AppDelegate.startAfterLaunch = { opened.start() }
        opened.openDashboard = { NSApp.openDashboardWindow() }
        // Quitting waits for this, so the play in progress is recorded first.
        AppDelegate.finishBeforeQuit = { await opened.finishShutdown() }
    }

    private static func openModel() -> AppModel {
        let launchInDemoMode = CommandLine.arguments.contains("--demo")
        do {
            let store = try PersistenceStore()
            // Plays captured while this database could not be opened. If they cannot
            // be added now they stay where they are for the next launch.
            do { try RecoverySession.merge(into: store) } catch {
                store.log("persistence", "Plays from recovery mode are still separate: \(error.localizedDescription)")
            }
            return AppModel(store: store, launchInDemoMode: launchInDemoMode)
        } catch {
            do {
                // Without even a folder to use, plays are kept in memory.
                let store =
                    if let storeURL = try? PersistenceRecovery.defaultStoreURL() {
                        try RecoverySession.openStore(beside: storeURL)
                    } else { try PersistenceStore(inMemory: true) }
                let fallback = AppModel(store: store, launchInDemoMode: launchInDemoMode)
                fallback.usingTemporaryStore = true
                fallback.persistenceIssue =
                    "Aura could not open its local database. \(store.isInMemory ? "Plays are only kept until Aura quits." : "New plays are kept separately and added once it opens again.") The original database is untouched. \(Redactor.redact(error.localizedDescription))"
                return fallback
            } catch {
                fatalError("Aura could not create a recovery data store: \(Redactor.redact(error.localizedDescription))")
            }
        }
    }

    var body: some Scene {
        WindowGroup("Aura", id: "dashboard") {
            ThemedSceneRoot(preferences: model.preferences) {
                DashboardView()
                    .environment(model)
                    .environment(updateManager)
                    .modifier(AuraDeepLinkHandler(model: model))
            }
        }
        .defaultSize(width: 1100, height: 760)
        .handlesExternalEvents(matching: [AuraDeepLink.scheme])
        .modelContainer(model.store.container)

        MenuBarExtra {
            ThemedSceneRoot(preferences: model.preferences) {
                MenuBarControlCenterView()
                    .environment(model)
                    .modelContainer(model.store.container)
            }
        } label: {
            MenuBarBrandMark()
                .frame(width: 18, height: 18)
                .accessibilityLabel(model.isPrivate ? "Aura, private" : "Aura")
        }
        .menuBarExtraStyle(.window)

        Settings {
            ThemedSceneRoot(preferences: model.preferences) {
                SettingsWindowView()
                    .environment(model)
                    .environment(updateManager)
                    .frame(minWidth: 620, idealWidth: 680, minHeight: 520, idealHeight: 640)
            }
        }
        .modelContainer(model.store.container)

        .commands {
            AuraCommands(model: model)
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updateManager.checkForUpdates() }
            }
        }
    }
}

private struct AuraCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    let model: AppModel

    var body: some Commands {
        CommandMenu("Navigate") {
            Button("Quick Open…") {
                model.commandPalettePresented = true
                NSApp.showDashboard(using: openWindow)
            }
            .keyboardShortcut("k", modifiers: .command)

            Divider()

            ForEach(Array(DashboardSection.allCases.enumerated()), id: \.element.id) { index, section in
                Button(section.title) {
                    model.navigate(to: section)
                    NSApp.showDashboard(using: openWindow)
                }
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
            }

            Divider()

            if model.isPrivate {
                Button("End Private Mode") { model.endPrivateMode() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
            } else {
                Button("Go Private Until Resumed") { model.setPrivate(until: nil) }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
            }
        }
    }
}

extension NSApplication {
    func showDashboard(using openWindow: OpenWindowAction) {
        if let dashboard = windows.first(where: { $0.identifier?.rawValue.contains("dashboard") == true }) {
            dashboard.makeKeyAndOrderFront(nil)
            dashboard.orderFrontRegardless()
        } else {
            openWindow(id: "dashboard")
        }
        activate(ignoringOtherApps: true)
    }

    /// For notifications and Shortcuts, which have no scene to open a window from.
    /// With every window closed, the app's own link makes SwiftUI create one.
    func openDashboardWindow() {
        if let dashboard = windows.first(where: { $0.identifier?.rawValue.contains("dashboard") == true && ($0.isVisible || $0.isMiniaturized) }) {
            dashboard.makeKeyAndOrderFront(nil)
        } else {
            // Name this copy of Aura, in case another one also handles the link.
            NSWorkspace.shared.open(
                [AuraDeepLink.dashboardURL], withApplicationAt: Bundle.main.bundleURL, configuration: NSWorkspace.OpenConfiguration())
        }
        activate()
    }
}

/// Deep links into the Mac app, such as `aura://now-playing` from the widget.
enum AuraDeepLink: Equatable {
    static let scheme = "aura"

    static let dashboardURL = URL(string: "aura://dashboard")!

    case nowPlaying
    /// Shows the window on whichever page is already selected.
    case dashboard

    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme else { return nil }
        // Accept both `aura://now-playing` (host) and `aura:now-playing` (path).
        let target = (url.host() ?? url.path()).trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        switch target {
        case "now-playing": self = .nowPlaying
        case "dashboard": self = .dashboard
        default: return nil
        }
    }
}

private struct AuraDeepLinkHandler: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    let model: AppModel

    func body(content: Content) -> some View {
        content
            // Reuse the existing dashboard window instead of opening a new one per link.
            .handlesExternalEvents(preferring: [AuraDeepLink.scheme], allowing: ["*"])
            .onOpenURL { url in
                guard let link = AuraDeepLink(url: url) else { return }
                switch link {
                case .nowPlaying:
                    model.commandPalettePresented = false
                    model.navigate(to: .nowPlaying)
                case .dashboard: break
                }
                NSApp.showDashboard(using: openWindow)
            }
    }
}

private struct ThemedSceneRoot<Content: View>: View {
    let preferences: Preferences
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var systemColorScheme

    var body: some View {
        let resolvedScheme = preferences.appearanceMode.preferredColorScheme ?? systemColorScheme
        let theme = preferences.theme(for: resolvedScheme)
        content
            .environment(\.appTheme, theme)
            .preferredColorScheme(preferences.appearanceMode.preferredColorScheme)
            .tint(theme.primaryColor)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        UNUserNotificationCenter.current().delegate = self
        Self.startAfterLaunch?()
    }

    static var startAfterLaunch: (() -> Void)?

    static var finishBeforeQuit: (() async -> Void)?
    private var isFinishing = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let finish = Self.finishBeforeQuit else { return .terminateNow }
        guard !isFinishing else { return .terminateLater }
        isFinishing = true
        var replied = false
        func reply() {
            guard !replied else { return }
            replied = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        Task { @MainActor in
            await finish()
            reply()
        }
        // Never hold up a quit, logout, or update if something is stuck.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            reply()
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let section = response.notification.request.content.userInfo["section"] as? String
        await MainActor.run {
            NotificationCenter.default.post(
                name: .auraOpenSection,
                object: nil,
                userInfo: section.map { ["section": $0] }
            )
        }
    }
}
