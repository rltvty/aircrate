import SwiftUI

@MainActor
final class StatusItem: NSObject {
    private let library: Library
    private let player: PlayerWindow
    private let popover = NSPopover()
    private var item: NSStatusItem?

    init(library: Library, player: PlayerWindow) {
        self.library = library
        self.player = player
        super.init()
        popover.behavior = .transient
        popover.animates = false
        let host = NSHostingController(rootView: PlayerView(library: library, player: player, mini: true))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
    }

    // Match the Dock waveform and let macOS tint it for the menu bar.
    private static func waveform(muted: Bool) -> NSImage {
        let icon = NSImage(size: NSSize(width: 19, height: 18), flipped: false) { bounds in
            NSColor.black.setFill()
            let heights: [CGFloat] = [5, 10, 16, 8, 4]
            for (index, height) in heights.enumerated() {
                let bar = NSRect(x: CGFloat(index * 4), y: bounds.midY - height / 2, width: 3, height: height)
                NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
            }
            if muted, let context = NSGraphicsContext.current?.cgContext {
                // Cut a transparent gap so the slash stays distinct over the bars.
                context.saveGState()
                context.setLineCap(.round)
                for width: CGFloat in [4, 2] {
                    context.setBlendMode(width == 4 ? .clear : .normal)
                    context.setStrokeColor(gray: 0, alpha: 1)
                    context.setLineWidth(width)
                    context.move(to: CGPoint(x: 2, y: 16.5))
                    context.addLine(to: CGPoint(x: 17, y: 1.5))
                    context.strokePath()
                }
                context.restoreGState()
            }
            return true
        }
        icon.isTemplate = true
        return icon
    }

    func observeMute(on button: NSButton) {
        let muted = withObservationTracking {
            library.muted
        } onChange: { [weak self, weak button] in
            Task { @MainActor in
                if let button { self?.observeMute(on: button) }
            }
        }
        button.image = Self.waveform(muted: muted)
        button.setAccessibilityLabel(muted ? "AirCrate, muted" : "AirCrate")
    }

    func install() {
        guard item == nil else { return }
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item = status
        guard let button = status.button else { return }
        observeMute(on: button)
        button.target = self
        button.action = #selector(clicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func clicked(_ button: NSStatusBarButton) {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            popover.close()
            NSMenu.popUpContextMenu(contextMenu(), with: event, for: button)
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            if let view = popover.contentViewController?.view {
                popover.contentSize = view.fittingSize
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        add(library.muted ? "Unmute" : "Mute", #selector(toggleMute))
        add(player.menuOnly ? "Show Player" : "Hide Player", #selector(togglePlayer))
        menu.addItem(.separator())
        add("Quit AirCrate", #selector(quit))
        return menu
    }

    @objc private func togglePlayer() { player.toggleMenuOnly() }
    @objc private func toggleMute() { library.muted.toggle() }
    @objc private func quit() { NSApp.terminate(nil) }
}
