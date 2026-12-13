import AppKit
import StatusCore
import SwiftUI

/// A borderless, transparent panel that floats above other windows on every
/// Space (full-screen apps included), never takes focus, and sizes itself to
/// the SwiftUI content.
final class AvatarPanel: NSPanel {
    init<Content: View>(rootView: Content) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 220, height: 150),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        // SwiftUI's text field does not tell the panel it needs key status, so
        // `becomesKeyOnlyIfNeeded` would leave typing with the other app.
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow

        let host = NSHostingController(rootView: rootView)
        host.sizingOptions = [.preferredContentSize]
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = .clear
        contentViewController = host
    }

    /// Key after a click, so the chat's text field takes typing; the panel is
    /// non-activating, so the app you were in stays the active one.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Where a press in the tile row started, until it turns into a drag.
    private var pressAt: NSPoint?

    /// Dragging the tile row hands the move to the window server
    /// (`performDrag`), so the window follows the pointer without a round trip
    /// through SwiftUI and the app for every mouse event. A press that does
    /// not move stays a click for the tile under it.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            pressAt = PanelMover.shared.dragZone.contains(event.locationInWindow) ? event.locationInWindow : nil
        case .leftMouseDragged:
            if let start = pressAt, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 3 {
                pressAt = nil
                performDrag(with: event)
                PanelMover.shared.save()
                // The view saw the press but not its release; release it far
                // away, so nothing under the pointer takes it for a click.
                if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: -10_000, y: -10_000),
                                               modifierFlags: [], timestamp: event.timestamp, windowNumber: windowNumber,
                                               context: nil, eventNumber: event.eventNumber, clickCount: 1, pressure: 0) {
                    super.sendEvent(up)
                }
                return
            }
        case .leftMouseUp:
            pressAt = nil
        default:
            break
        }
        super.sendEvent(event)
    }
}

/// Remembers where the panel was left (the window server moves it while the
/// tile row is dragged, see `AvatarPanel.sendEvent`) and keeps it on screen
/// when the chat panel makes it bigger.
@MainActor
final class PanelMover {
    static let shared = PanelMover()
    weak var window: NSWindow?
    /// The tile row, in window coordinates: a drag that starts there moves
    /// the window.
    var dragZone: NSRect = .zero
    private let key = "panelTopLeft"

    /// The top-left corner is what is kept: the panel grows to the right and
    /// down as projects appear, so that corner stays put.
    private var anchor: NSPoint?

    func save() {
        guard let f = window?.frame else { return }
        anchor = NSPoint(x: f.minX, y: f.maxY)
        UserDefaults.standard.set([f.minX, f.maxY], forKey: key)
    }

    func restoreOrPlace() {
        guard let window else { return }
        if let saved = UserDefaults.standard.array(forKey: key) as? [Double], saved.count == 2 {
            let topLeft = NSPoint(x: saved[0], y: saved[1])
            if NSScreen.screens.contains(where: { $0.visibleFrame.insetBy(dx: -20, dy: -20).contains(topLeft) }) {
                anchor = topLeft
                window.setFrameTopLeftPoint(topLeft)
                return
            }
        }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // The content may not have sized the window yet: assume a tile's width.
        let width = max(window.frame.width, 260)
        let topLeft = NSPoint(x: screen.maxX - width - 24, y: screen.maxY - 24)
        anchor = topLeft
        place(window)
    }

    /// Called after the content resized the window: put the top-left corner
    /// back, moved only as far as needed to keep the window on its screen (the
    /// chat panel makes it wider and taller). The remembered corner stays, so
    /// the window goes back there when it shrinks.
    func windowDidResize() {
        guard let window else { return }
        place(window)
    }

    private func place(_ window: NSWindow) {
        guard let anchor else { return }
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let topLeft = PanelFit.topLeft(anchor: anchor, size: window.frame.size, visible: visible)
        if abs(window.frame.maxY - topLeft.y) > 0.5 || abs(window.frame.minX - topLeft.x) > 0.5 {
            window.setFrameTopLeftPoint(topLeft)
        }
    }
}
