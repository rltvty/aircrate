import SwiftUI

@MainActor @Observable
final class PlayerWindow {
    enum Tab: String { case stations = "STATIONS", recent = "RECENT", trash = "TRASH" }

    private let defaults: UserDefaults
    private(set) var menuOnly: Bool {
        didSet { defaults.set(menuOnly, forKey: "menuOnly") }
    }
    var drawerOpen: Bool {
        didSet { defaults.set(drawerOpen, forKey: "drawerOpen") }
    }
    var selectedTab: Tab {
        didSet { defaults.set(selectedTab.rawValue, forKey: "selectedTab") }
    }
    var pinned: Bool {
        didSet {
            defaults.set(pinned, forKey: "alwaysOnTop")
            window?.level = pinned ? .floating : .normal
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        menuOnly = defaults.bool(forKey: "menuOnly")
        drawerOpen = defaults.object(forKey: "drawerOpen") as? Bool ?? true
        selectedTab = Tab(rawValue: defaults.string(forKey: "selectedTab") ?? "") ?? .recent
        pinned = defaults.bool(forKey: "alwaysOnTop")
    }

    @ObservationIgnored weak var window: NSWindow? {
        didSet {
            window?.level = pinned ? .floating : .normal
            // Ask before closing so Keep Running leaves the player in place.
            let close = window?.standardWindowButton(.closeButton)
            close?.target = NSApp
            close?.action = #selector(NSApplication.terminate(_:))
            if menuOnly {
                // SwiftUI can order the window front after attaching the content.
                window?.alphaValue = 0
                DispatchQueue.main.async { [weak self] in
                    if let self, self.menuOnly { self.window?.orderOut(nil) }
                }
            }
        }
    }

    func toggleDrawer() {
        let top = window?.frame.maxY
        drawerOpen.toggle()
        // SwiftUI negotiates the new content size after the state change.
        DispatchQueue.main.async { [weak window] in
            guard let window, let top, let screen = window.screen else { return }
            var frame = window.frame
            frame.origin.y = max(screen.visibleFrame.minY, top - frame.height)
            window.setFrameOrigin(frame.origin)
        }
    }

    func showInDock() {
        NSApp.setActivationPolicy(.regular)
        if let url = Bundle.main.url(forResource: "AirCrate", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
    }

    func toggleMenuOnly() {
        menuOnly.toggle()
        if window != nil { restoreVisibility() }
    }

    func restoreVisibility() {
        if menuOnly {
            window?.orderOut(nil)
            NSApp.setActivationPolicy(.accessory)
        } else {
            showInDock()
            window?.alphaValue = 1
            if window?.isMiniaturized == true { window?.deminiaturize(nil) }
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

// Capture only the player window. The status item has its own transient window.
struct WindowReader: NSViewRepresentable {
    let player: PlayerWindow

    final class Reader: NSView {
        weak var player: PlayerWindow?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { player?.window = window }
        }
    }

    func makeNSView(context: Context) -> Reader {
        let reader = Reader()
        reader.player = player
        return reader
    }

    func updateNSView(_ nsView: Reader, context: Context) {}
}
