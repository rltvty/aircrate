import SwiftUI
import Testing
@testable import AirCrate

@Test @MainActor func playerLayouts() throws {
    _ = NSApplication.shared
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let player = PlayerWindow(defaults: defaults)
    let library = Library(radio: Radio(history: History(defaults: defaults)))
    let main = PlayerView(library: library, player: player, mini: false)
    let host = NSHostingView(rootView: main.mainPlayer.background(WindowReader(player: player)))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: true)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    defer { window.contentView = nil }
    #expect(player.window === window)
    player.pinned = true
    #expect(window.level == .floating)
    player.pinned = false
    #expect(window.level == .normal)
    let expanded = host.fittingSize
    player.selectedTab = .stations
    #expect(NSHostingView(rootView: main.mainPlayer).fittingSize == expanded)
    player.drawerOpen = false
    let compact = NSHostingView(rootView: main.mainPlayer).fittingSize
    let mini = NSHostingView(rootView: PlayerView(library: library, player: player, mini: true)).fittingSize
    #expect(expanded.width == compact.width)
    #expect(compact.height + 28 <= 220) // Include the hidden title bar.
    #expect(expanded.height >= compact.height + 175)
    #expect(mini.width < compact.width && mini.height < compact.height)
    #expect(!library.radio.active)
}

@Test @MainActor func statusMenuUsesSharedSettings() throws {
    _ = NSApplication.shared
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let player = PlayerWindow(defaults: defaults)
    let library = Library(radio: Radio(history: History(defaults: defaults)))
    let status = StatusItem(library: library, player: player)
    func titles() -> [String] {
        status.contextMenu().items.filter { !$0.isSeparatorItem }.map(\.title)
    }
    #expect(titles() == ["Mute", "Hide Player", "Quit AirCrate"])
    let volume = library.volume
    status.contextMenu().performActionForItem(at: 0)
    #expect(library.muted && library.volume == volume)
    status.contextMenu().performActionForItem(at: 1)
    #expect(titles() == ["Unmute", "Show Player", "Quit AirCrate"])
    #expect(PlayerWindow(defaults: defaults).menuOnly)
    library.muted = false
    #expect(titles() == ["Mute", "Show Player", "Quit AirCrate"])
    status.contextMenu().performActionForItem(at: 1)
    #expect(!PlayerWindow(defaults: defaults).menuOnly)
}

@Test @MainActor func statusIconFollowsMute() async throws {
    _ = NSApplication.shared
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "playerMuted")
    let library = Library(radio: Radio(history: History(defaults: defaults)))
    let status = StatusItem(library: library, player: PlayerWindow(defaults: defaults))
    let button = NSButton()
    status.observeMute(on: button)
    let muted = try #require(button.image?.tiffRepresentation)
    #expect(button.image?.isTemplate == true)
    #expect(button.accessibilityLabel() == "AirCrate, muted")
    status.contextMenu().performActionForItem(at: 0)
    await Task.yield()
    let normal = try #require(button.image?.tiffRepresentation)
    #expect(normal != muted)
    #expect(button.accessibilityLabel() == "AirCrate")
    library.muted = true
    await Task.yield()
    #expect(button.image?.tiffRepresentation == muted)
}
