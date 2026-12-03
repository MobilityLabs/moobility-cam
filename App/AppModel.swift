import AppKit
@preconcurrency import AVFoundation
@preconcurrency import CoreMedia
import Combine
import Foundation
import MoobilityCore
import os
import Security
import ServiceManagement
import SwiftUI

struct DiagnosticsSnapshot: Sendable {
    let extensionStatus: String
    let extensionVersion: String
    let clientCount: Int
    let captureState: String
    let replayState: String
    let modeTitle: String
    let qualityTitle: String
    let mirrored: Bool
    let stats: PipelineStats
}

/// Wires the watcher, sink, pipeline, background, clips, recording and installer together and owns app-wide status.
@MainActor final class AppModel: ObservableObject {
    let installer = ExtensionInstaller()
    let background = BackgroundController()
    let clipsController = ClipLibraryController()
    let sourceMonitor = SourceMonitor()
    let updater = Updater()

    private let watcher = ClientWatcher()
    private nonisolated let sink = SinkConnection()
    private lazy var pipeline = CameraPipeline(sink: sink)
    private let log = Logger(subsystem: "com.mobilitylabs.MoobilityCam", category: "App")
    private let hotKey = HotKey()
    private let replayHUD = ReplayHUDController()
    private let windows = WindowCoordinator()

    private(set) lazy var recording: RecordingController = RecordingController(
        clipStore: clipsController.store,
        pipeline: pipeline,
        canRecordCheck: { [weak self] in
            guard let self else { return false }
            return self.cameraAuthorized == true && self.currentSource() != nil
        },
        recordProblemCheck: { [weak self] in
            guard let self else { return "Camera unavailable" }
            if self.cameraAuthorized != true { return "Camera access needed" }
            if self.currentSource() == nil { return "Camera unavailable" }
            return nil
        },
        currentDevice: { [weak self] in self?.currentSource() },
        onClipPublished: { [weak self] in self?.clipsController.refresh() },
        onErrorNotice: { [weak self] message in self?.setClipNotice(message) }
    )

    @Published var mode: CameraMode = CameraMode(rawValue: UserDefaults.standard.string(forKey: "cameraMode") ?? "")
        ?? .overBackground {
        didSet { modeChanged(from: oldValue) }
    }
    @Published var mirrorCamera: Bool = UserDefaults.standard.bool(forKey: "mirrorCamera") {
        didSet {
            UserDefaults.standard.set(mirrorCamera, forKey: "mirrorCamera")
            pipeline.setMirror(mirrorCamera)
        }
    }
    @Published var segmentationQuality: SegmentationQuality =
        SegmentationQuality(rawValue: UserDefaults.standard.string(forKey: "segmentationQuality") ?? "") ?? .balanced {
        didSet {
            UserDefaults.standard.set(segmentationQuality.rawValue, forKey: "segmentationQuality")
            pipeline.setSegmentationQuality(segmentationQuality)
        }
    }
    @Published var keepHeldObjects: Bool = UserDefaults.standard.object(forKey: "keepHeldObjects") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(keepHeldObjects, forKey: "keepHeldObjects")
            pipeline.setKeepHeldObjects(keepHeldObjects)
        }
    }
    @Published var showReplayHUD: Bool = UserDefaults.standard.object(forKey: "showReplayHUD") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showReplayHUD, forKey: "showReplayHUD")
            updateReplayHUD()
        }
    }

    @Published private(set) var cameraDenied = false
    @Published private(set) var cameraAccess = AppModel.currentCameraAccess()
    @Published private(set) var setupMessage: String?
    @Published private(set) var setupRevealPath: URL?
    /// The extension is approved, but macOS isn't running it. Replacing a running one can leave this until a restart.
    @Published private(set) var restartNeeded = false
    @Published private(set) var isMoving = false
    private var extensionActiveSince: Date?
    @Published private(set) var cameraUnavailable = false
    @Published private(set) var notReady = false
    @Published private(set) var selectedSourceID: String?
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    @Published private(set) var replay = ReplayMachine() {
        didSet { updateReplayHUD() }
    }
    @Published private(set) var replayTarget = ReplayTarget(stored: UserDefaults.standard.string(forKey: "replayTarget") ?? "")
        ?? .default
    @Published private(set) var replayMessage: String?
    @Published private(set) var keptCurrentReplay = false
    @Published private(set) var hotKeyCombo = HotKeyCombo(stored: UserDefaults.standard.string(forKey: "replayHotKey") ?? "")
        ?? .default
    @Published private(set) var backgroundHotKeyCombo = HotKeyCombo(
        stored: UserDefaults.standard.string(forKey: "backgroundOnlyHotKey") ?? "")
    @Published private(set) var hotKeyProblem: String?
    @Published private(set) var clipMessage: String?
    @Published var holdRecent = UserDefaults.standard.object(forKey: "holdRecentVideo") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(holdRecent, forKey: "holdRecentVideo")
            if !holdRecent { pipeline.wipeRecent() }
            updateRecentHolding()
        }
    }

    /// True while the virtual camera is sending looped footage. Stays true while switching to another target.
    var isReplaying: Bool { replay.isOutputReplay }
    var clips: [Clip] { clipsController.clips }
    var availableSources: [AVCaptureDevice] { sourceMonitor.sources }
    var heldSeconds: Double { pipeline.replay.heldSeconds }
    func clipURL(_ clip: Clip) -> URL { clipsController.url(of: clip) }

    /// A load in flight, and what's on screen for Keep this clip.
    private var loadCancel: CancelFlag?
    private var playingFootage: ReplayEngine.Footage?

    private var lifecycle = CaptureLifecycle()
    private var modeBeforeBackgroundOnly: CameraMode = .overBackground
    private var previewOpen = false

    /// nil until the camera permission prompt is answered; capture waits for `true`.
    private var cameraAuthorized: Bool? {
        switch cameraAccess {
        case .granted: true
        case .denied: false
        case .notAsked: nil
        }
    }

    /// 4 s, not less: Continuity cameras can take a few seconds to deliver a first frame.
    private var watchdog = FrameWatchdog(timeout: 4)
    private var sinkFailures = FailureClock()
    private var retryTimer: Timer?
    private var noticeTimer: Timer?
    private var bag: Set<AnyCancellable> = []
    private nonisolated(unsafe) var activeObserver: NSObjectProtocol?
    private nonisolated(unsafe) var reopenObserver: NSObjectProtocol?

    deinit {
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
        if let reopenObserver {
            DistributedNotificationCenter.default().removeObserver(reopenObserver)
        }
    }

    var statusLine: String? {
        if restartNeeded || installer.status == .needsRestart { return Self.restartMessage }
        if cameraDenied { return "Camera access needed" }
        switch installer.status {
        case .needsApproval, .failed: return "Allow Moobility Cam extension in System Settings"
        default: break
        }
        if cameraUnavailable { return "Camera unavailable" }
        if notReady { return "Moobility Cam not ready" }
        return replayMessage ?? hotKeyProblem ?? clipMessage ?? background.problem?.message
    }

    var statusURL: URL? {
        switch statusLine {
        case "Camera access needed":
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
        case "Allow Moobility Cam extension in System Settings":
            URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
        default: nil
        }
    }

    func start() {
        installer.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
            DispatchQueue.main.async { self?.setupProgressed() }
        }.store(in: &bag)
        background.$current.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        background.$isOverridden.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        background.$problem.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        clipsController.$clips.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        sourceMonitor.$sources.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        recording.$isOpen.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)

        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshCameraAccess() }
        }
        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.reopenNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleReopen() }
        }
        cameraDenied = cameraAccess == .denied
        if SetupState(setupFacts).opensAtLaunch(finishedBefore: setupFinished) { showSetup() }
        // Outside Applications, nothing else starts: macOS refuses the extension from there,
        // and a copy on a DMG mustn't feed an extension an installed copy already set up.
        guard inApplications else { return }

        if LoginItemPolicy.shouldRegister(Self.loginItemState(), userOptedOut: UserDefaults.standard.bool(forKey: Self.optOutKey),
                                          bundlePath: Bundle.main.bundlePath) {
            do { try SMAppService.mainApp.register() } catch { log.error("login item: \(error.localizedDescription, privacy: .public)") }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }

        background.onChange = { [weak self] image in self?.pipeline.setBackground(image) }
        background.start()
        clipsController.start()
        sourceMonitor.onDisconnected = { [weak self] id in self?.sourceDisconnected(id) }
        sourceMonitor.start()

        pipeline.setMode(mode)
        pipeline.setMirror(mirrorCamera)
        pipeline.setSegmentationQuality(segmentationQuality)
        pipeline.setKeepHeldObjects(keepHeldObjects)

        replayHUD.onGoLive = { [weak self] in self?.goLive() }

        hotKey.onSlotPress = { [weak self] slot in
            switch slot {
            case .replay: self?.toggleReplay()
            case .backgroundOnly: self?.toggleBackgroundOnly()
            }
        }
        if !hotKey.register(hotKeyCombo, for: .replay) { hotKeyProblem = Self.hotKeyInUse }
        if let bgCombo = backgroundHotKeyCombo {
            _ = hotKey.register(bgCombo, for: .backgroundOnly)
        }

        pipeline.replay.onRecordingMustStop = { [weak self] in
            Task { @MainActor [weak self] in self?.recording.stopRecording() }
        }
        pipeline.replay.onPlaybackFailed = { [weak self] in
            Task { @MainActor [weak self] in self?.playbackFailed() }
        }

        installer.onActivated = { [weak self] in
            self?.extensionActiveSince = Date()
            self?.watcher.retryNow()
        }
        installer.activate()

        sink.setOnFailure { [weak self] in
            Task { @MainActor [weak self] in self?.captureFailed() }
        }
        watcher.onChange = { [weak self] capture in self?.setWantsCapture(capture) }
        watcher.onLookupStateChange = { [weak self] in self?.checkHealth() }

        watcher.start()
        updater.start()
        // A first run asks from the setup window, with the reason on screen.
        if setupFinished, cameraAccess == .notAsked { allowCamera() }
    }

    // MARK: Live preview & diagnostics

    func setPreviewOpen(_ open: Bool, onFrame: (@Sendable (CVPixelBuffer) -> Void)? = nil) {
        previewOpen = open
        pipeline.setPreviewHandler(open ? onFrame : nil)
        pipeline.setPreviewWanted(open, device: open ? currentSource() : nil)
    }

    func resetRoomMemory() {
        pipeline.resetRoomMemory()
    }

    func diagnosticsSnapshot() -> DiagnosticsSnapshot {
        let extStatus: String = switch installer.status {
        case .unknown: "Unknown"
        case .needsApproval: "Needs approval in System Settings"
        case .needsRestart: "Needs Mac restart"
        case .active: "Active"
        case .failed(let reason): "Failed (\(reason))"
        }
        let captureDesc: String = switch lifecycle.state {
        case .idle: "Idle"
        case .connecting(let gen): "Connecting (gen \(gen))"
        case .active(let cam): "Active (camera: \(cam))"
        case .waitingToRetry: "Waiting to retry"
        }
        let replayDesc: String = switch replay.state {
        case .idle: "Live"
        case .loading(_, let target, _): "Loading \(target.title)"
        case .playing(let target): "Playing \(target.title)"
        }
        let extInfo = Bundle(url: Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/SystemExtensions/com.mobilitylabs.MoobilityCam.Extension.systemextension"))?
            .infoDictionary
        let extVer = [extInfo?["CFBundleShortVersionString"] as? String, extInfo?["CFBundleVersion"] as? String]
            .compactMap { $0 }.joined(separator: " (") + (extInfo?["CFBundleVersion"] != nil ? ")" : "")
        return DiagnosticsSnapshot(
            extensionStatus: extStatus,
            extensionVersion: extVer.isEmpty ? "Unknown" : extVer,
            clientCount: watcher.lastClientCount,
            captureState: captureDesc,
            replayState: replayDesc,
            modeTitle: mode.title,
            qualityTitle: segmentationQuality.title,
            mirrored: mirrorCamera,
            stats: pipeline.stats()
        )
    }

    // MARK: Windows & Setup

    static let reopenNotification = Notification.Name("com.mobilitylabs.MoobilityCam.reopen")
    private static let installedApp = URL(fileURLWithPath: "/Applications/MoobilityCam.app")
    private static let restartMessage = "Restart your Mac to finish updating the camera"
    private static let relaunchedForDeviceKey = "relaunchedForDevice"
    private static let hasSeenClientKey = "hasSeenClient"
    private static let setupFinishedKey = "setupFinished"

    private var setupFinished: Bool {
        get { UserDefaults.standard.bool(forKey: Self.setupFinishedKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.setupFinishedKey) }
    }

    var inApplications: Bool {
        Bundle.main.bundleURL.standardizedFileURL == Self.installedApp.standardizedFileURL
    }

    var setupFacts: SetupFacts {
        SetupFacts(inApplications: inApplications, camera: cameraAccess, extensionActive: installer.status == .active,
                   hasSeenClient: UserDefaults.standard.bool(forKey: Self.hasSeenClientKey))
    }

    private static func currentCameraAccess() -> CameraAccess {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: .granted
        case .notDetermined: .notAsked
        default: .denied
        }
    }

    /// A grant in System Settings doesn't reach the app any other way.
    func refreshCameraAccess() {
        let current = Self.currentCameraAccess()
        guard current != cameraAccess else { return }
        cameraAccess = current
        cameraDenied = current == .denied
        guard inApplications else { return }
        let actions = lifecycle.cameraAuthorizationChanged(authorized: current == .granted, needsCamera: mode.needsCamera)
        run(actions)
        setupProgressed()
    }

    func allowCamera() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshCameraAccess() }
        }
    }

    private func setupProgressed() {
        if SetupState(setupFacts).isComplete, !setupFinished { setupFinished = true }
    }

    /// Opening Moobility Cam while already running opens Settings (or Setup if still outside Applications).
    func handleReopen() {
        if inApplications {
            showSettings()
        } else {
            showSetup()
        }
    }

    func showSettings() {
        windows.show(.settings, title: "Moobility Cam Settings", size: NSSize(width: 540, height: 620),
                     minSize: NSSize(width: 480, height: 500)) {
            SettingsWindow(model: self, background: self.background)
        }
    }

    func showPreview() {
        windows.show(.preview, title: "Preview", size: NSSize(width: 760, height: 520),
                     minSize: NSSize(width: 640, height: 420)) {
            PreviewWindow(model: self)
        }
    }

    func showBackgrounds() {
        windows.show(.backgrounds, title: "Backgrounds", size: NSSize(width: 920, height: 680),
                     minSize: NSSize(width: 720, height: 520)) {
            BackgroundsWindow(background: self.background)
        }
    }

    func showClips() {
        windows.show(.clips, title: "Clips", size: NSSize(width: 720, height: 520),
                     minSize: NSSize(width: 640, height: 380)) {
            ClipsWindow(model: self)
        }
    }

    func showDiagnostics() {
        windows.show(.diagnostics, title: "Diagnostics", size: NSSize(width: 480, height: 440),
                     minSize: NSSize(width: 440, height: 400)) {
            DiagnosticsWindow(model: self)
        }
    }

    func showSetup() {
        windows.show(.setup, title: "Set up Moobility Cam", size: NSSize(width: 520, height: 360), resizable: false) {
            SetupWindow(model: self)
        }
    }

    func openSettings(_ link: String) {
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }

    func revealForDragging() {
        NSWorkspace.shared.activateFileViewerSelecting([setupRevealPath ?? Bundle.main.bundleURL])
    }

    func moveToApplications() {
        guard !isMoving else { return }
        setupMessage = nil
        setupRevealPath = nil
        let source = Bundle.main.bundleURL
        let destination = Self.installedApp
        let myBuild = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
        switch AppMover.decide(runningFrom: source, destination: destination, myBuild: myBuild,
                               installed: Self.installedCopy(at: destination)) {
        case .alreadyInPlace:
            return
        case .openInstalled:
            handOff(to: destination, isMove: true)
        case .blockedByUnreadable:
            setupMessage = "There's a Moobility Cam in Applications that can't be verified. Move it to the Trash, then try again."
            setupRevealPath = destination
        case .installFresh, .replaceOlder:
            isMoving = true
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try AppMover.install(from: source, to: destination, ops: .live)
                    await self?.handOff(to: destination, isMove: true)
                } catch let error as AppMover.MoveError {
                    await self?.moveFailed(error)
                } catch {
                    await self?.moveFailed(.copyFailed)
                }
            }
        }
    }

    private static func installedCopy(at url: URL) -> InstalledCopy {
        guard FileManager.default.fileExists(atPath: url.path) else { return .none }
        guard isSignedLikeThisApp(url) else { return .unreadable }
        let version = Bundle(url: url)?.infoDictionary?["CFBundleVersion"] as? String
        return version.flatMap(Int.init).map(InstalledCopy.build) ?? .unreadable
    }

    /// Handing off launches whatever is at that path, so it has to be this app from this team, whatever its version says.
    private static func isSignedLikeThisApp(_ url: URL) -> Bool {
        var me: SecCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              let myStatic = staticCode(of: me),
              SecCodeCopySigningInformation(myStatic, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              let identifier = Bundle.main.bundleIdentifier else { return false }
        let text = "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func staticCode(of code: SecCode) -> SecStaticCode? {
        var result: SecStaticCode?
        return SecCodeCopyStaticCode(code, [], &result) == errSecSuccess ? result : nil
    }

    private func moveFailed(_ error: AppMover.MoveError) {
        isMoving = false
        if case .restoreFailed(let backup) = error {
            setupMessage = "The older copy couldn't be put back. It's at \(backup)."
            setupRevealPath = URL(fileURLWithPath: backup)
        } else {
            setupMessage = "Couldn't move it. Drag Moobility Cam to Applications."
        }
        log.error("move to Applications failed: \(String(describing: error), privacy: .public)")
    }

    private func checkDevicePresent(at now: Date) {
        guard let since = watcher.lookupFailingSince else {
            if restartNeeded { restartNeeded = false }
            UserDefaults.standard.removeObject(forKey: Self.relaunchedForDeviceKey)
            return
        }
        switch DeviceRecovery.next(missingSince: since, activeSince: extensionActiveSince, now: now,
                                   alreadyRelaunched: UserDefaults.standard.bool(forKey: Self.relaunchedForDeviceKey)) {
        case .wait:
            break
        case .relaunch:
            log.info("device absent; relaunching once")
            UserDefaults.standard.set(true, forKey: Self.relaunchedForDeviceKey)
            handOff(to: Bundle.main.bundleURL, isMove: false)
        case .askForRestart:
            if !restartNeeded {
                log.error("device still absent after relaunching")
                restartNeeded = true
            }
        }
    }

    /// The new copy must start after this one exits, or it would quit as a duplicate and leave nothing running.
    /// Bounded to 30 s so an aborted termination can never leave an orphaned shell loop behind.
    private func handOff(to app: URL, isMove: Bool) {
        let waiter = Process()
        waiter.executableURL = URL(fileURLWithPath: "/bin/sh")
        waiter.arguments = [
            "-c",
            "i=0; while kill -0 \"$1\" 2>/dev/null && [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done; if ! kill -0 \"$1\" 2>/dev/null; then /usr/bin/open \"$2\"; fi",
            "sh",
            String(ProcessInfo.processInfo.processIdentifier),
            app.path,
        ]
        do {
            try waiter.run()
            NSApp.terminate(nil)
        } catch {
            if isMove {
                moveFailed(.copyFailed)
            } else {
                log.error("device recovery relaunch failed: \(error.localizedDescription, privacy: .public)")
                restartNeeded = true
            }
        }
    }

    // MARK: Menu actions

    func selectSource(_ device: AVCaptureDevice?) {
        selectedSourceID = device?.uniqueID
        recording.sourceLeaving()
        endReplay(.sourceChanged)
        pipeline.wipeRecent()
        useCurrentSource()
    }

    func toggleBackgroundOnly() {
        if mode == .backgroundOnly {
            mode = modeBeforeBackgroundOnly
        } else {
            modeBeforeBackgroundOnly = mode
            mode = .backgroundOnly
        }
    }

    // MARK: Replay & Hotkeys

    private static let hotKeyInUse = "That hotkey is in use"

    func setHotKey(_ combo: HotKeyCombo) {
        clipMessage = nil
        guard hotKey.register(combo, for: .replay) else {
            hotKeyProblem = Self.hotKeyInUse
            return
        }
        hotKeyProblem = nil
        hotKeyCombo = combo
        UserDefaults.standard.set(combo.stored, forKey: "replayHotKey")
    }

    func setBackgroundHotKey(_ combo: HotKeyCombo?) {
        clipMessage = nil
        guard let combo else {
            hotKey.unregister(.backgroundOnly)
            backgroundHotKeyCombo = nil
            hotKeyProblem = nil
            UserDefaults.standard.removeObject(forKey: "backgroundOnlyHotKey")
            return
        }
        guard hotKey.register(combo, for: .backgroundOnly) else {
            hotKeyProblem = Self.hotKeyInUse
            return
        }
        hotKeyProblem = nil
        backgroundHotKeyCombo = combo
        UserDefaults.standard.set(combo.stored, forKey: "backgroundOnlyHotKey")
    }

    /// The hotkey: start the target, or go live when a replay is loading or playing.
    func toggleReplay() {
        if replay.isActive { goLive() } else { start(replayTarget, isHotkey: true) }
    }

    /// The menu: choosing an item makes it the target and starts it.
    func play(_ target: ReplayTarget) {
        setReplayTarget(target)
        start(target, isHotkey: false)
    }

    /// The Clips window's Play: starts it without changing what the hotkey plays.
    func playOnly(_ target: ReplayTarget) {
        start(target, isHotkey: false)
    }

    func goLive() {
        clearNotices()
        endReplay(.goLive)
    }

    func keepReplay() {
        guard case .playing(let target) = replay.state, case .last = target, let footage = playingFootage else { return }
        keptCurrentReplay = true
        save(footage, title: target.title)
    }

    /// The Clips window's Save last: keeps recent video without playing it.
    func saveLast(_ seconds: Int) {
        clipMessage = nil
        let target = ReplayTarget.last(seconds: seconds)
        pipeline.snapshotRecent(seconds: Double(seconds)) { [weak self] footage in
            nonisolated(unsafe) let captured = footage
            Task { @MainActor [weak self] in
                guard let self else { return }
                let length = captured.reduce(0) { $0 + $1.duration }
                guard length >= ReplayConstants.minLength else {
                    self.setClipNotice(ReplayRefusal.notEnoughVideo.message)
                    return
                }
                self.save(captured, title: target.title)
            }
        }
    }

    private func save(_ footage: ReplayEngine.Footage, title: String) {
        let store = clipsController.store
        let base = ClipStore.defaultBase(title, at: Date(), timeZone: .current)
        nonisolated(unsafe) let captured = footage
        Task.detached(priority: .utility) { [weak self] in
            do {
                let part = try store.newPartURL(base: base)
                do {
                    try await ClipFile.write(captured, to: part)
                    _ = try store.publish(part: part, base: base)
                } catch {
                    try? FileManager.default.removeItem(at: part)
                    throw error
                }
                await self?.clipsController.refresh()
            } catch {
                await self?.showClipProblem("Couldn't save the clip")
            }
        }
    }

    private func showClipProblem(_ message: String) {
        setClipNotice(message)
        keptCurrentReplay = false  // a failed Keep can be tried again
    }

    // MARK: Clips

    /// Returns a message when the name is refused; the old name stays.
    func renameClip(_ clip: Clip, to title: String) -> String? {
        do {
            var wasLoading = false
            if case .loading(_, .clip(clip.file), _) = replay.state { wasLoading = true }
            let newFile = try clipsController.store.rename(clip.file, to: title)
            replay.clipRenamed(from: clip.file, to: newFile)
            setReplayTarget(replayTarget.afterRenaming(clip.file, to: newFile))
            // The read in flight has the old path, so start it again under the new one.
            if wasLoading { start(.clip(file: newFile), isHotkey: false) }
            clipsController.refresh()
            return nil
        } catch let error as ClipNameError {
            return error.message
        } catch {
            return "Couldn't rename the clip"
        }
    }

    /// Deletes on disk first so a failed Trash operation never cancels an in-flight replay load.
    func deleteClip(_ clip: Clip) {
        do {
            try clipsController.store.delete(clip.file)
        } catch {
            setClipNotice("Couldn't delete the clip")
            return
        }
        if case .loading(_, .clip(clip.file), _) = replay.state {
            loadCancel?.cancel()
            loadCancel = nil
        }
        replay.clipRemoved(file: clip.file)
        setReplayTarget(replayTarget.afterRemoving(file: clip.file))
        clipsController.refresh()
    }

    func useForHotkey(_ clip: Clip) {
        setReplayTarget(.clip(file: clip.file))
    }

    // MARK: Recording

    func openRecordSheet() {
        guard !replay.isActive else { return }
        clipMessage = nil
        recording.open()
    }

    private func setReplayTarget(_ target: ReplayTarget) {
        guard target != replayTarget else { return }
        replayTarget = target
        UserDefaults.standard.set(target.stored, forKey: "replayTarget")
    }

    private func start(_ target: ReplayTarget, isHotkey: Bool) {
        clearNotices()
        let conditions = ReplayConditions(hasClient: lifecycle.isActive, recordSheetOpen: recording.isOpen, recentVideoOn: holdRecent,
                                          mode: mode, heldSeconds: pipeline.replay.heldSeconds)
        log.info("replay start \(target.stored, privacy: .public): held \(conditions.heldSeconds, privacy: .public) s, client \(conditions.hasClient, privacy: .public)")
        if let refusal = ReplayRules.refusal(for: target, given: conditions) {
            log.info("replay refused: \(refusal.message, privacy: .public)")
            setReplayNotice(refusal.message)
            if isHotkey { NSSound.beep() }
            return
        }
        loadCancel?.cancel()
        let requestID = replay.begin(target)
        switch target {
        case .last(let seconds):
            pipeline.snapshotRecent(seconds: Double(seconds)) { [weak self] footage in
                nonisolated(unsafe) let captured = footage
                Task { @MainActor [weak self] in self?.loaded(captured, requestID: requestID) }
            }
        case .clip(let file):
            let cancel = CancelFlag()
            loadCancel = cancel
            let url = clipsController.store.url(of: file)
            Task.detached(priority: .utility) { [weak self] in
                do {
                    let footage = try await ClipFile.read(from: url, isCancelled: { cancel.isCancelled })
                    await self?.loaded(footage, requestID: requestID)
                } catch let error as ClipReadError {
                    await self?.loadFailed(ReplayRefusal(error), requestID: requestID)
                } catch {
                    await self?.loadFailed(.badFile, requestID: requestID)
                }
            }
        }
    }

    private func loaded(_ footage: ReplayEngine.Footage, requestID: Int) {
        guard !footage.isEmpty else {
            loadFailed(.notEnoughVideo, requestID: requestID)
            return
        }
        guard replay.loadFinished(requestID: requestID) else { return }  // cancelled or replaced while it loaded
        log.info("replay playing \(footage.count, privacy: .public) frames")
        playingFootage = footage
        keptCurrentReplay = false
        watchdog.stop()
        pipeline.beginReplay(footage, mode: mode)
    }

    private func loadFailed(_ refusal: ReplayRefusal?, requestID: Int) {
        guard replay.loadFailed(requestID: requestID), let refusal else { return }
        setReplayNotice(refusal.message)
    }

    private func playbackFailed() {
        guard replay.isOutputReplay else { return }
        endReplay(.goLive)
        setReplayNotice(ReplayRefusal.badFile.message)
    }

    private func endReplay(_ reason: ReplayEnd) {
        loadCancel?.cancel()
        loadCancel = nil
        let wasOutput = replay.isOutputReplay
        if replay.isActive { log.info("replay ended: \(String(describing: reason), privacy: .public)") }
        let fades = replay.end(reason)
        playingFootage = nil
        guard wasOutput else { return }
        pipeline.endReplay(fade: fades)
        guard lifecycle.isActive, mode.needsCamera else { return }
        if currentSource() != nil { watchdog.start(at: Date()) } else { useCurrentSource() }
    }

    private func updateReplayHUD() {
        if showReplayHUD, case .playing(let target) = replay.state {
            replayHUD.update(visible: true, title: target.title)
        } else if showReplayHUD, case .loading(_, _, let replacing?) = replay.state {
            replayHUD.update(visible: true, title: replacing.title)
        } else {
            replayHUD.update(visible: false, title: nil)
        }
    }

    private func updateRecentHolding() {
        pipeline.replay.holdsRecentVideo = ReplayRules.holdsRecentVideo(
            hasClient: lifecycle.isActive, toggle: holdRecent, mode: mode)
    }

    private func setReplayNotice(_ message: String) {
        replayMessage = message
        scheduleNoticeClear()
    }

    private func setClipNotice(_ message: String) {
        clipMessage = message
        scheduleNoticeClear()
    }

    private func clearNotices() {
        noticeTimer?.invalidate()
        noticeTimer = nil
        replayMessage = nil
        clipMessage = nil
    }

    private func scheduleNoticeClear() {
        noticeTimer?.invalidate()
        noticeTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.replayMessage = nil
                self?.clipMessage = nil
            }
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        UserDefaults.standard.set(!on, forKey: Self.optOutKey)
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log.error("login item toggle: \(error.localizedDescription, privacy: .public)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Capture lifecycle

    private func currentSource() -> AVCaptureDevice? {
        if let id = selectedSourceID, let d = AVCaptureDevice(uniqueID: id) { return d }
        return CameraPipeline.defaultSource()
    }

    private func setWantsCapture(_ wants: Bool) {
        if wants {
            if !UserDefaults.standard.bool(forKey: Self.hasSeenClientKey) {
                UserDefaults.standard.set(true, forKey: Self.hasSeenClientKey)
                setupProgressed()
            }
        } else {
            endReplay(.clientLost)
            replayMessage = nil
            sinkFailures.reset()
            pipeline.wipeRecent()
        }
        let actions = lifecycle.setWantsCapture(wants, needsCamera: mode.needsCamera, cameraAuthorized: cameraAuthorized == true)
        run(actions)
    }

    private static let optOutKey = "loginItemOptedOut"

    private static func loginItemState() -> LoginItemPolicy.State {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        default: .notRegistered
        }
    }

    /// Runs on every watcher tick (1 s): folds sink-connect failures into "not ready"
    /// and restarts capture when the webcam has gone silent.
    private func checkHealth() {
        let now = Date()
        refreshCameraAccess()  // a menu click doesn't activate this app, so didBecomeActive alone would miss a grant
        checkDevicePresent(at: now)
        let failing = watcher.notReady || sinkFailures.isFailing(at: now)
        if notReady != failing { notReady = failing }
        guard lifecycle.isActive, mode.needsCamera, !replay.isOutputReplay else { return }
        if let last = pipeline.lastFrameAt { watchdog.frameDelivered(at: last) }
        if watchdog.isStalled(at: now) { captureStalled() }
    }

    private func modeChanged(from oldMode: CameraMode) {
        if oldMode != .backgroundOnly {
            modeBeforeBackgroundOnly = oldMode
        }
        UserDefaults.standard.set(mode.rawValue, forKey: "cameraMode")
        replayMessage = nil
        endReplay(.modeChanged)
        pipeline.setMode(mode)
        if !mode.needsCamera { cameraUnavailable = false }
        let device = currentSource()
        let actions = lifecycle.modeChanged(
            needsCamera: mode.needsCamera,
            hasDevice: device != nil,
            cameraAuthorized: cameraAuthorized == true
        )
        run(actions)
    }

    private func run(_ actions: [CaptureLifecycle.Action]) {
        updateRecentHolding()
        for action in actions {
            switch action {
            case .cancelRetry:
                retryTimer?.invalidate()
                retryTimer = nil

            case let .startConnect(generation):
                let needsCamera = mode.needsCamera
                let device = currentSource()
                cameraUnavailable = needsCamera && device == nil
                let sink = self.sink
                sink.queue.async { [weak self] in
                    let ok = sink.connect()
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.sinkFailures.record(success: ok, at: Date())
                        let currentDevice = self.currentSource()
                        let nextActions = self.lifecycle.connectFinished(
                            generation: generation,
                            succeeded: ok,
                            hasDevice: currentDevice != nil,
                            needsCamera: self.mode.needsCamera,
                            cameraAuthorized: self.cameraAuthorized == true
                        )
                        self.run(nextActions)
                    }
                }

            case .disconnectSink:
                sink.queue.async { [sink] in sink.disconnect() }

            case let .startSending(_, needsCamera):
                let device = currentSource()
                cameraUnavailable = needsCamera && device == nil
                pipeline.startSending(device: device)

            case .stopSending:
                pipeline.stopSending()

            case .startWatchdog:
                watchdog.start(at: Date())

            case .stopWatchdog:
                watchdog.stop()

            case .scheduleRetry:
                scheduleRetry()

            case .updateCameraSource:
                useCurrentSource()
            }
        }
    }

    private func captureFailed() {
        log.info("sink failed; retrying")
        endReplay(.sinkFailed)
        run(lifecycle.sinkFailed())
    }

    /// No webcam frames since capture started or for the watchdog timeout: input setup failed,
    /// the session died, or a disconnect was missed. The sink keeps sending the background; retry the webcam.
    private func captureStalled() {
        log.error("no camera frames; restarting the webcam")
        useCurrentSource()
    }

    /// Points the webcam at the current source and restarts it, leaving the sink alone.
    private func useCurrentSource() {
        guard lifecycle.isActive || recording.isOpen || previewOpen else { return }
        if replay.isOutputReplay { return }
        let device = currentSource()
        pipeline.setSource(device)
        guard lifecycle.isActive, mode.needsCamera else { return }
        cameraUnavailable = device == nil
        run(lifecycle.deviceRefreshed(hasDevice: device != nil, needsCamera: mode.needsCamera))
    }

    private func scheduleRetry() {
        retryTimer?.invalidate()
        guard lifecycle.wantsCapture else { return }
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.lifecycle.isActive {
                    self.useCurrentSource()
                } else {
                    let actions = self.lifecycle.startIfPossible(
                        needsCamera: self.mode.needsCamera,
                        cameraAuthorized: self.cameraAuthorized == true
                    )
                    self.run(actions)
                }
            }
        }
    }

    private func sourceDisconnected(_ uniqueID: String?) {
        guard lifecycle.isActive || recording.isOpen || previewOpen,
              uniqueID == pipeline.activeDeviceID || uniqueID == selectedSourceID else { return }
        if uniqueID == selectedSourceID { selectedSourceID = nil }
        recording.sourceLeaving()
        if replay.isOutputReplay {
            // A camera problem can't interrupt the loop. Going live re-arms the watchdog, which finds the webcam dead.
            pipeline.wipeRecent()
            return
        }
        useCurrentSource()
    }
}

/// Cancels one clip read, from any thread.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}
