import AppKit

@MainActor
final class AppRouter: ObservableObject {
    @Published private(set) var selection: AppShellDestination = .overview

    func navigate(to destination: AppShellDestination) {
        selection = destination
    }

    /// Brings MacVoice forward before a window opens. While only the menu-bar
    /// item is showing the app is an accessory, so it gets its Dock icon back
    /// first; otherwise the new window can open behind other apps.
    func activateApplication() {
        if NSApplication.shared.activationPolicy() != .regular {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func openSystemSettings(for permission: AppPermission) {
        let anchor: String
        switch permission {
        case .microphone: anchor = "Privacy_Microphone"
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        case .accessibility: anchor = "Privacy_Accessibility"
        }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }
}
