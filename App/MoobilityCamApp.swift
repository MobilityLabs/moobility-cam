import AppKit
import MoobilityCore
import SwiftUI

@main
struct MoobilityCamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model: AppModel

    init() {
        Self.quitIfAlreadyRunning()
        let model = AppModel()
        _model = StateObject(wrappedValue: model)
        AppDelegate.onReopen = { [weak model] in model?.handleReopen() }
        model.start()
    }

    /// A second copy would delete the first one's part files, so this runs before anything else.
    /// Before exiting, tell the running instance to surface its Settings window.
    private static func quitIfAlreadyRunning() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let me = NSRunningApplication.current
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != me.processIdentifier }
            .map { SingleInstance.Running(pid: $0.processIdentifier, launched: $0.launchDate) }
        let mine = SingleInstance.Running(pid: me.processIdentifier, launched: me.launchDate)
        if SingleInstance.shouldQuit(me: mine, others: others) {
            DistributedNotificationCenter.default().postNotificationName(
                AppModel.reopenNotification, object: nil, userInfo: nil, deliverImmediately: true)
            exit(0)
        }
    }

    var body: some Scene {
        MenuBarExtra("Moobility Cam", systemImage: model.isReplaying ? "repeat.circle.fill" : "camera") {
            MenuContent(model: model)
        }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    static var onReopen: (() -> Void)?

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.onReopen?()
        return true
    }
}
