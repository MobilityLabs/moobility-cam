import AppKit
import SwiftUI

/// Owns secondary AppKit windows so they can be opened reliably from `NSApplicationDelegate`
/// (e.g. reopening the app from Spotlight when the menu bar is full) as well as from menus and views.
@MainActor final class WindowCoordinator: NSObject, NSWindowDelegate {
    enum WindowID: String {
        case settings
        case preview
        case backgrounds
        case clips
        case diagnostics
        case setup
    }

    private var windows: [WindowID: NSWindow] = [:]

    func show<Content: View>(
        _ id: WindowID,
        title: String,
        size: NSSize,
        minSize: NSSize? = nil,
        resizable: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        if let existing = windows[id] {
            bringToFront(existing)
            return
        }
        let host = NSHostingController(rootView: content())
        let window = NSWindow(contentViewController: host)
        window.title = title
        window.styleMask = resizable ? [.titled, .closable, .miniaturizable, .resizable] : [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.setContentSize(size)
        if let minSize { window.contentMinSize = minSize }
        let autosave = "MoobilityCam.Window.\(id.rawValue)"
        if !window.setFrameUsingName(autosave) {
            window.center()
        }
        window.setFrameAutosaveName(autosave)
        window.delegate = self
        windows[id] = window
        bringToFront(window)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if let id = windows.first(where: { $0.value === closing })?.key {
            windows[id] = nil
        }
        // Tear down the SwiftUI view hierarchy immediately so Preview/Diagnostics stop background work on close.
        closing.contentViewController = nil
    }

    private func bringToFront(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
}
