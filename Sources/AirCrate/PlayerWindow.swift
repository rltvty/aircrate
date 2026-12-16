import SwiftUI

@MainActor @Observable
final class PlayerWindow {
    enum Tab: String { case stations = "STATIONS", recent = "RECENT" }

    private let defaults: UserDefaults
    private(set) var menuOnly = false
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
        drawerOpen = defaults.object(forKey: "drawerOpen") as? Bool ?? true
        selectedTab = Tab(rawValue: defaults.string(forKey: "selectedTab") ?? "") ?? .recent
        pinned = defaults.bool(forKey: "alwaysOnTop")
    }

    @ObservationIgnored weak var window: NSWindow? {
        didSet { window?.level = pinned ? .floating : .normal }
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
        guard let window else { return }
        if menuOnly {
            showInDock()
            menuOnly = false
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            menuOnly = true
            window.orderOut(nil)
            NSApp.setActivationPolicy(.accessory)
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
