import SwiftUI
import AppKit

@MainActor
final class FontifyAppDelegate: NSObject, NSApplicationDelegate {
    var onLaunchOrReopen: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Open the main inspector window on launch so the user always sees Fontify
        // even if macOS hides the menu bar icon behind the notch/overflow.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.onLaunchOrReopen?()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        onLaunchOrReopen?()
        return true
    }
}

@main
struct FontifyApp: App {
    @NSApplicationDelegateAdaptor(FontifyAppDelegate.self) private var appDelegate
    @State private var appState: AppState

    init() {
        let state = AppState()
        _appState = State(initialValue: state)
        // Wire reopen/launch callback immediately (don't rely on menu bar label onAppear)
        DispatchQueue.main.async {
            if let delegate = NSApp.delegate as? FontifyAppDelegate {
                delegate.onLaunchOrReopen = {
                    state.openScreenshotInspectorWindow()
                }
            }
            state.openScreenshotInspectorWindow()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(appState: appState)
        } label: {
            Image(systemName: appState.isLiveInspecting ? "viewfinder.circle.fill" : "viewfinder")
                .accessibilityLabel("Fontify Inspector")
        }
        .menuBarExtraStyle(.window)
    }
}
