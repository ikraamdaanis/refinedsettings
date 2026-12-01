import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Takes you to an app's desktop when you pick the app, from its Dock icon, the ⌘Tab switcher or one of your app
/// shortcuts, and at no other time.
///
/// It stands in for macOS's "When switching to an application, switch to a Space with open windows for the
/// application", which can't tell picking an app from macOS handing focus to the next app when a window or app
/// closes. With that setting on, closing something on one desktop drops you on whichever desktop the next app is on.
@MainActor
final class DesktopFollower {
    /// How long after you pick an app its coming to the front still counts as your doing.
    private static let pickLifetime: Duration = .seconds(1.5)
    /// Clicking the Dock icon of the app already in front can make it open a window, which keeps you where you are.
    private static let reopenDelay: Duration = .milliseconds(300)
    /// The Dock answers at once; this only guards against it being stuck.
    private static let dockTimeout: Float = 0.1
    private static let applicationDockItemSubrole = "AXApplicationDockItem"
    /// How far the pointer can move between press and release for it to count as a click rather than a drag that
    /// rearranges the Dock.
    private static let clickSlop: CGFloat = 4

    /// The app you last picked with ⌘Tab or an app shortcut, by its path, or nil for whichever app the switcher brings
    /// forward. Dock clicks are handled as they happen instead.
    private var pick: (appPath: String?, at: ContinuousClock.Instant)?
    /// The Dock icon being pressed, with the window to bring forward worked out while the button is down, so letting go
    /// can act at once.
    private var press: (location: CGPoint, processID: pid_t, wasInFront: Bool, window: AXUIElement?)?
    private var activationObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private lazy var tap = EventTapSupervisor(isWanted: { DesktopFollowingSetting.isOn }) { [weak self] in
        Self.makeTap(follower: self)
    }

    func sync() {
        tap.sync()

        guard DesktopFollowingSetting.isOn else {
            stopWatchingActivations()

            return
        }

        startWatchingActivationsIfNeeded()
    }

    /// For app shortcuts, which bring apps forward themselves.
    func didPick(_ appURL: URL) {
        guard DesktopFollowingSetting.isOn else { return }

        pick = (Self.path(of: appURL), .now)
    }

    /// Only clicks and the ⌘Tab keys are looked at, and every event goes on unchanged.
    private static func makeTap(follower: DesktopFollower?) -> EventTap {
        let appSwitcher = AppSwitcherWatch()

        return EventTap(
            location: .cghidEventTap,
            eventTypes: [.leftMouseDown, .leftMouseUp, .keyDown, .flagsChanged],
            threadName: "com.ikraam.refinedsettings.desktop-follow-tap"
        ) { [weak follower] type, event in
            if type == .leftMouseDown || type == .leftMouseUp {
                let location = event.location
                let isDown = type == .leftMouseDown

                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if isDown {
                            follower?.pressed(at: location)
                        } else {
                            follower?.released(at: location)
                        }
                    }
                }
            } else if appSwitcher.didPick(type, event) {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { follower?.pick = (nil, .now) }
                }
            }

            return true
        }
    }

    /// Also notes the windows on each desktop you arrive on, so going back to them later is quick.
    private func startWatchingActivationsIfNeeded() {
        guard activationObserver == nil else { return }

        WindowFocus.rememberWindowsOnActiveDesktop()
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { WindowFocus.rememberWindowsOnActiveDesktop() }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let activatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }

            let processID = activatedApp.processIdentifier
            let appPath = activatedApp.bundleURL.map(Self.path(of:))

            MainActor.assumeIsolated {
                self?.appActivated(processID: processID, appPath: appPath)
                // After the move above, if there was one, so these are the windows on the desktop it ended on.
                WindowFocus.rememberWindowsOnActiveDesktop(of: processID)
            }
        }
    }

    private func stopWatchingActivations() {
        for observer in [activationObserver, spaceObserver].compactMap({ observer in observer }) {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }

        activationObserver = nil
        spaceObserver = nil
        pick = nil
    }

    private func appActivated(processID: pid_t, appPath: String?) {
        guard let pick, ContinuousClock.now - pick.at < Self.pickLifetime else { return }
        if let pickedPath = pick.appPath, pickedPath != appPath { return }

        self.pick = nil
        WindowFocus.goToDesktop(of: processID)
    }

    /// Runs before the Dock does anything, because the Dock acts on the release. So the app in front is still the one
    /// that was in front before the click.
    private func pressed(at location: CGPoint) {
        press = nil

        guard let appURL = Self.dockAppItem(at: location) else { return }

        let appPath = Self.path(of: appURL)

        // An app that isn't running yet has no windows on another desktop to go to.
        guard let app = NSWorkspace.shared.runningApplications.first(where: { runningApp in runningApp.bundleURL.map(Self.path(of:)) == appPath }) else { return }

        let processID = app.processIdentifier
        let wasInFront = processID == NSWorkspace.shared.frontmostApplication?.processIdentifier
        press = (location, processID, wasInFront, wasInFront ? nil : WindowFocus.windowToGoTo(of: processID))
    }

    private func released(at location: CGPoint) {
        guard let press else { return }

        self.press = nil

        guard hypot(location.x - press.location.x, location.y - press.location.y) <= Self.clickSlop else { return }

        guard press.wasInFront else {
            if let window = press.window {
                WindowFocus.focus(window, of: press.processID)
            }

            return
        }

        Task {
            try? await Task.sleep(for: Self.reopenDelay)

            WindowFocus.goToDesktop(of: press.processID)
        }
    }

    /// The app whose Dock icon is at this point, if there is one there.
    private static func dockAppItem(at location: CGPoint) -> URL? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: RestartableApp.dock.rawValue).first else { return nil }

        let dockElement = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(dockElement, dockTimeout)
        var element: AXUIElement?

        guard AXUIElementCopyElementAtPosition(dockElement, Float(location.x), Float(location.y), &element) == .success,
              let element,
              stringAttribute(kAXSubroleAttribute, of: element) == applicationDockItemSubrole
        else { return nil }

        var url: CFTypeRef?

        guard AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &url) == .success else { return nil }

        return url as? URL
    }

    private static func stringAttribute(_ name: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?

        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }

        return value as? String
    }

    /// The Dock and a running app can spell the same app's location differently, such as with a trailing slash.
    private nonisolated static func path(of appURL: URL) -> String {
        appURL.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

/// Follows the ⌘Tab switcher. Only the tap thread touches it.
///
/// macOS hides key presses from taps while Secure Input is on, so an app picked then is left to macOS.
private final class AppSwitcherWatch: @unchecked Sendable {
    private var isOpen = false

    /// Whether this event is ⌘ coming up with the switcher open, which brings forward the app it shows.
    func didPick(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let flags = event.flags

        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

            // ⌃ or ⌥ make it a different shortcut, such as the super key's ⌃⌥⇧⌘Tab.
            if keyCode == Int64(kVK_Tab) && flags.contains(.maskCommand) && flags.isDisjoint(with: [.maskControl, .maskAlternate]) {
                isOpen = true
            } else if keyCode == Int64(kVK_Escape) {
                isOpen = false
            }

            return false
        }

        guard isOpen, !flags.contains(.maskCommand) else { return false }

        isOpen = false

        return true
    }
}
