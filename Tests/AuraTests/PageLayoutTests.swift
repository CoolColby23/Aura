import AppKit
import SwiftData
import SwiftUI
import Testing

@testable import Aura

/// Pages have to fit the smallest window. macOS measures them at their narrowest
/// first, and one that asks for too much height pushes the sidebar off screen.
@MainActor
@Suite("Page layout")
struct PageLayoutTests {
    private func neededHeight(_ page: some View) throws -> CGFloat {
        let preferences = Preferences(defaults: UserDefaults(suiteName: temporarySuite(UUID().uuidString))!)
        preferences.discordEnabled = false
        preferences.lastFMEnabled = false
        let store = try PersistenceStore(inMemory: true)
        let model = AppModel(
            store: store, preferences: preferences, notifications: NotificationCoordinator(delivery: QuietDelivery()))
        let host = NSHostingController(rootView: page.environment(model).modelContainer(store.container))
        return host.sizeThatFits(in: .zero).height
    }

    @Test("History with nothing in it fits the smallest window")
    func emptyHistory() throws {
        #expect(try neededHeight(ListeningHistoryView()) <= DashboardLayout.minimumHeight)
    }

    @Test("The other pages fit the smallest window")
    func otherPages() throws {
        #expect(try neededHeight(NowPlayingView()) <= DashboardLayout.minimumHeight)
        #expect(try neededHeight(QueueView()) <= DashboardLayout.minimumHeight)
        #expect(try neededHeight(DiagnosticsView()) <= DashboardLayout.minimumHeight)
    }
}
