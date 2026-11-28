@preconcurrency import AVFoundation
import Foundation

/// Caches available video capture devices and updates on connect/disconnect notifications,
/// so SwiftUI menus never run `AVCaptureDevice.DiscoverySession` synchronously on every redraw.
@MainActor final class SourceMonitor: ObservableObject {
    @Published private(set) var sources: [AVCaptureDevice] = []
    var onDisconnected: ((String?) -> Void)?

    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    init() {
        refresh()
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func start() {
        guard observers.isEmpty else { return }
        let connected = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        let disconnected = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main
        ) { [weak self] note in
            let id = (note.object as? AVCaptureDevice)?.uniqueID
            MainActor.assumeIsolated {
                self?.refresh()
                self?.onDisconnected?(id)
            }
        }
        observers = [connected, disconnected]
        refresh()
    }

    func refresh() {
        sources = CameraPipeline.availableSources()
    }
}
