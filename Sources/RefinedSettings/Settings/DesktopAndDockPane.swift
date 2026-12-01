import ApplicationServices
import SwiftUI

struct DesktopAndDockPane: View {
    @AppStorage(DesktopCyclingSetting.key) private var isCycling = false
    @AppStorage(DesktopFollowingSetting.key) private var isFollowing = false
    @State private var shortcuts = DesktopShortcut.loadAll()
    @State private var hasAccessibilityAccess = AXIsProcessTrusted()
    @ObservedObject private var store = SystemPreferenceStore.shared

    /// macOS's own "switch to a Space with open windows" still switches when an app closes, so it has to go off.
    private var macOSStillSwitches: Bool {
        store.bool(.spacesSwitchOnActivate, whenUnset: true)
    }

    /// Asks for Accessibility access as the switch goes on, when it's missing.
    private func requestingAccess(_ isOn: Binding<Bool>) -> Binding<Bool> {
        Binding(
            get: { isOn.wrappedValue },
            set: { isNowOn in
                isOn.wrappedValue = isNowOn

                if isNowOn && !AXIsProcessTrusted() {
                    SafariProfiles.requestAccess()
                }
            }
        )
    }

    /// Uses one of their real shortcuts, because "the shortcut for the desktop you're on" is hard to picture.
    private var cyclingExplanation: String {
        guard let shortcut = shortcuts.first else { return "Pressing the shortcut for the desktop you're on normally does nothing. With this on, each press brings another of its windows to the front." }

        return "On Desktop \(shortcut.desktopNumber), pressing \(shortcut.displayName) normally does nothing. With this on, each press brings another window on that desktop to the front."
    }

    var body: some View {
        Form {
            Section {
                PaneSummary(pane: .desktopAndDock)
            }
            DockSection()
            Section {
                SystemPreferenceToggleRow(
                    title: "Drag windows from anywhere",
                    detail: "Hold ⌃⌘ and drag any part of a window to move it. In some apps ⌃⌘-click also opens a menu.",
                    preference: .windowsDragOnGesture,
                    unsetValue: false
                )
            } header: {
                PaneSectionHeader(title: "Windows", help: "Apps you already have open need reopening to pick this up.")
            }
            Section("Mission Control") {
                Toggle(isOn: requestingAccess($isCycling)) {
                    Text("Cycle through windows")
                    Text(cyclingExplanation)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                Toggle(isOn: requestingAccess($isFollowing)) {
                    Text("Switch desktops only when you pick an app")
                    Text("Clicking an app in the Dock, choosing it with ⌘Tab or using its app shortcut takes you to its desktop. Closing a window or quitting an app keeps you where you are.")
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                if isFollowing && macOSStillSwitches {
                    LabeledContent {
                        Button("Open Desktop & Dock…") {
                            AppInfo.openSystemSettings(paneID: "com.apple.Desktop-Settings.extension")
                        }
                    } label: {
                        Text("macOS still switches desktops itself")
                        Text("Under Mission Control, turn off \"When switching to an application, switch to a Space with open windows for the application\". Refined Settings does that switching from here on.")
                    }
                }
                if (isCycling || isFollowing) && !hasAccessibilityAccess {
                    AccessibilityAccessRow(reason: "Refined Settings can't bring windows forward without it.")
                }
            }
            Section {
                if shortcuts.isEmpty {
                    LabeledContent {
                        Button("Open Keyboard Settings…") {
                            AppInfo.openSystemSettings(paneID: "com.apple.Keyboard-Settings.extension")
                        }
                    } label: {
                        Text("No desktop shortcuts turned on")
                        Text("Under Keyboard Shortcuts > Mission Control, turn on the Switch to Desktop shortcuts. They only appear once you have more than one desktop.")
                    }
                } else {
                    ForEach(shortcuts, id: \.desktopNumber) { shortcut in
                        LabeledContent("Desktop \(shortcut.desktopNumber)", value: shortcut.displayName)
                    }
                }
            } header: {
                PaneSectionHeader(title: "Your Shortcuts", help: "From System Settings > Keyboard > Keyboard Shortcuts > Mission Control. Pressing the shortcut for a different desktop still takes you there.")
            }
        }
        .paneFormStyle()
        .refreshesSystemPreferences()
        .task {
            // Only while this pane is showing, so a changed shortcut or a grant being made shows up here.
            while !Task.isCancelled {
                shortcuts = DesktopShortcut.loadAll()
                hasAccessibilityAccess = AXIsProcessTrusted()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
