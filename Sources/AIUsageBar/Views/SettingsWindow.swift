import AppKit
import SwiftUI

/// Opens Settings in a window the app controls. SwiftUI's SettingsLink doesn't
/// activate a menu-bar-only app, so its window opens behind whatever you were using.
@MainActor
final class SettingsWindow {
    static let shared = SettingsWindow()
    private(set) var window: NSWindow?

    func show(store: UsageStore) {
        let window = self.window ?? makeWindow(store: store)
        self.window = window
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // macOS can refuse to activate the app, which would leave the window behind others.
        window.orderFrontRegardless()
    }

    private func makeWindow(store: UsageStore) -> NSWindow {
        let content = NSHostingController(rootView: SettingsView().environment(store))
        content.sizingOptions = [] // a grouped form reports almost no height of its own
        let window = NSWindow(contentViewController: content)
        window.title = "AI Usage Bar Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 480, height: 560))
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}
