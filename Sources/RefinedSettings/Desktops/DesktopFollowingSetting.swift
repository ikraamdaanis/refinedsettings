import Foundation

/// Whether Refined Settings, rather than macOS, switches to an app's desktop when you pick the app, off by default.
enum DesktopFollowingSetting {
    static let key = "switchesDesktopOnlyWhenPickingApp"

    static var isOn: Bool {
        UserDefaults.standard.bool(forKey: key)
    }
}
