import AVFoundation
import Foundation
import MoobilityCore

/// Isolated controller for the Record sheet, backed by `RecordingSession`.
/// Owns the 0.25 s timer so countdown and elapsed-time ticks don't re-render the menu bar or other windows.
@MainActor final class RecordingController: ObservableObject {
    @Published private(set) var isOpen = false
    @Published private(set) var countdown: Int?
    @Published private(set) var isRecording = false
    @Published private(set) var isSaving = false
    @Published private(set) var elapsed = 0.0
    @Published private(set) var cameraQuiet = false
    @Published private(set) var message: String?

    private var session = RecordingSession()
    private var timer: Timer?

    private let clipStore: ClipStore
    private let pipeline: CameraPipeline
    private let canRecordCheck: () -> Bool
    private let recordProblemCheck: () -> String?
    private let currentDevice: () -> AVCaptureDevice?
    private let onClipPublished: () -> Void
    private let onErrorNotice: (String) -> Void

    init(
        clipStore: ClipStore,
        pipeline: CameraPipeline,
        canRecordCheck: @escaping () -> Bool,
        recordProblemCheck: @escaping () -> String?,
        currentDevice: @escaping () -> AVCaptureDevice?,
        onClipPublished: @escaping () -> Void,
        onErrorNotice: @escaping (String) -> Void
    ) {
        self.clipStore = clipStore
        self.pipeline = pipeline
        self.canRecordCheck = canRecordCheck
        self.recordProblemCheck = recordProblemCheck
        self.currentDevice = currentDevice
        self.onClipPublished = onClipPublished
        self.onErrorNotice = onErrorNotice
    }

    var canRecord: Bool { canRecordCheck() && !cameraQuiet }

    var problemText: String? {
        if let base = recordProblemCheck() { return base }
        if cameraQuiet { return "Camera unavailable" }
        return nil
    }

    var canStartCountdown: Bool {
        canRecord && session.canBeginCountdown
    }

    var captureSession: AVCaptureSession { pipeline.captureSession }

    func open() {
        guard session.open(at: Date()) else { return }
        message = nil
        cameraQuiet = false
        elapsed = 0
        countdown = nil
        syncPublished()
        pipeline.setCameraWanted(true, device: currentDevice())
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func close() {
        let partToSave = session.requestClose()
        countdown = nil
        if let part = partToSave {
            syncPublished()
            finalizeRecording(partURL: part.partURL, base: part.base)
        } else if !session.isOpen {
            tearDownOpenResources()
            syncPublished()
        } else {
            // Already saving: `closeAfterSave` is now set; will tear down on completion.
            syncPublished()
        }
    }

    func beginCountdown() {
        message = nil
        guard let initial = session.beginCountdown(at: Date(), canRecord: canRecord) else { return }
        countdown = initial
        syncPublished()
    }

    func stopRecording() {
        guard let part = session.beginSaving() else { return }
        syncPublished()
        finalizeRecording(partURL: part.partURL, base: part.base)
    }

    /// Called when the webcam disconnects or switches.
    func sourceLeaving() {
        session.cancelCountdown()
        countdown = nil
        if session.isRecording {
            stopRecording()
        } else {
            syncPublished()
        }
    }

    private func tick() {
        let result = session.tick(now: Date(), lastFrameAt: pipeline.lastFrameAt, canRecord: canRecordCheck())
        if result.cameraQuiet != cameraQuiet { cameraQuiet = result.cameraQuiet }
        if result.countdownDisplay != countdown { countdown = result.countdownDisplay }
        if result.elapsed != elapsed { elapsed = result.elapsed }
        if result.shouldStartRecording {
            startRecording()
        } else if result.shouldStopRecording {
            stopRecording()
        }
    }

    private func startRecording() {
        let base = ClipStore.defaultBase("Recording", at: Date(), timeZone: .current)
        do {
            let url = try clipStore.newPartURL(base: base)
            session.beginRecording(at: Date(), partURL: url, base: base)
            elapsed = 0
            countdown = nil
            syncPublished()
            pipeline.beginRecording(to: url)
        } catch {
            session.cancelCountdown()
            message = "Couldn't save the clip"
            onErrorNotice("Couldn't save the clip")
            syncPublished()
        }
    }

    private func finalizeRecording(partURL: URL, base: String) {
        let store = clipStore
        pipeline.finishRecording { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch result {
                case .success(let seconds) where seconds >= ReplayConstants.minLength:
                    do {
                        _ = try store.publish(part: partURL, base: base)
                        self.message = nil
                        self.onClipPublished()
                    } catch {
                        try? FileManager.default.removeItem(at: partURL)
                        self.message = "Couldn't save the clip"
                        self.onErrorNotice("Couldn't save the clip")
                    }
                case .success:
                    try? FileManager.default.removeItem(at: partURL)
                    self.message = "Clip too short"
                    self.onErrorNotice("Clip too short")
                case .failure(let error):
                    try? FileManager.default.removeItem(at: partURL)
                    let text = error as? ClipWriteError == .noFrames ? "Clip too short" : "Couldn't save the clip"
                    self.message = text
                    self.onErrorNotice(text)
                }
                self.session.finishSaving(at: Date())
                if !self.session.isOpen {
                    self.tearDownOpenResources()
                }
                self.syncPublished()
            }
        }
    }

    private func tearDownOpenResources() {
        timer?.invalidate()
        timer = nil
        pipeline.setCameraWanted(false, device: nil)
    }

    private func syncPublished() {
        isOpen = session.isOpen
        isRecording = session.isRecording
        isSaving = session.isSaving
    }
}
