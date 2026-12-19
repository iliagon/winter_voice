import AppKit

@MainActor
final class AppLifecycleController: NSObject, NSApplicationDelegate {
    var didBecomeActive: (() -> Void)?
    private var windowObservers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        observeWindows()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        didBecomeActive?()
    }

    /// Closing the main window only tucks MacVoice into the menu bar: the
    /// hot keys, recording panel, and menu-bar item keep running. Quitting
    /// is an explicit action — the menu-bar Quit item or Command-Q.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - Dock icon

    /// The Dock icon shows only while a regular window (the main window or
    /// Settings) is on screen. With every such window closed the app turns
    /// into a menu-bar-only accessory, the way a tray app behaves.
    private func observeWindows() {
        let center = NotificationCenter.default
        let shown = center.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateDockPresence() }
        }
        let closed = center.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // The closing window is still visible during willClose; look
            // again once it is gone.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.updateDockPresence() }
            }
        }
        windowObservers = [shown, closed]
    }

    private func updateDockPresence() {
        let hasRegularWindow = NSApp.windows.contains(where: Self.isRegularWindow)
        let policy: NSApplication.ActivationPolicy = hasRegularWindow ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
    }

    /// A window the user opened and can close: not the recording panel, the
    /// menu-bar item's own window, or other system-owned helper windows.
    private static func isRegularWindow(_ window: NSWindow) -> Bool {
        window.isVisible && window.canBecomeMain && !(window is NSPanel)
    }
}
