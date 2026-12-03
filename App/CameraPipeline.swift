@preconcurrency import AVFoundation
@preconcurrency import CoreMedia
import CoreImage
import MoobilityCore
import os
import Vision

/// Snapshot of live pipeline metrics for the Diagnostics window.
struct PipelineStats: Sendable {
    var fps: Double = 0
    var segmentationMs: Double = 0
    var sourceWidth: Int = 0
    var sourceHeight: Int = 0
    var activeDeviceName: String?
    var usesHEVC: Bool = false
    var heldSeconds: Double = 0
    var heldBytes: Int = 0
}

/// Webcam → person mask → composite over the background → SinkConnection.
/// Camera frames and filler frames are produced on `sink.queue`, so `sink.send` is called on its own queue.
/// Until the webcam delivers (and in Background only mode, always) a 30 fps filler sends the background,
/// so the raw camera never goes out and clients never fall back to the extension's idle image.
final class CameraPipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let compositor = Compositor()
    let replay: ReplayEngine
    private let sink: SinkConnection
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.mobilitylabs.MoobilityCam.session")
    private let log = Logger(subsystem: "com.mobilitylabs.MoobilityCam", category: "Pipeline")

    private let request: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    private var sequenceHandler = VNSequenceRequestHandler()
    private let maskStabilizer = MaskStabilizer()            // sink.queue
    private var lastMask: CIImage?
    private var pool: CVPixelBufferPool?
    private var cachedOutputFormat: CMFormatDescription?     // sink.queue
    private var cachedStaticBackground: CVPixelBuffer?       // sink.queue; reused when fade == nil
    private var lastOutput: CVPixelBuffer?                   // sink.queue; the most recent frame sent
    private var fadeFrom: CVPixelBuffer?                     // sink.queue
    private var fade: ReplayFade?                            // sink.queue

    // Diagnostics accumulators (sink.queue)
    private var fpsWindowStart: Double = 0
    private var fpsFrameCount: Int = 0
    private var emaSegMs: Double = 0

    private let flagLock = NSLock()
    private var _mode: CameraMode = .overBackground
    private var _mirror = false
    private var _quality: SegmentationQuality = .balanced
    private var _keepHeldObjects = true
    private var _lastFrameAt: Date?
    private var _sending = false
    private var _previewing = false
    private var _activeDeviceID: String?
    private var _activeDeviceName: String?
    private var _onPreviewBuffer: (@Sendable (CVPixelBuffer) -> Void)?
    private var _stats = PipelineStats()

    var mode: CameraMode {
        flagLock.lock(); defer { flagLock.unlock() }; return _mode
    }

    var mirror: Bool {
        flagLock.lock(); defer { flagLock.unlock() }; return _mirror
    }

    var segmentationQuality: SegmentationQuality {
        flagLock.lock(); defer { flagLock.unlock() }; return _quality
    }

    var keepHeldObjects: Bool {
        flagLock.lock(); defer { flagLock.unlock() }; return _keepHeldObjects
    }

    /// Thread-safe active camera unique ID (replaces unsynchronized `activeDevice`).
    var activeDeviceID: String? {
        flagLock.lock(); defer { flagLock.unlock() }; return _activeDeviceID
    }

    /// When the webcam last delivered a frame; read from main by AppModel's stall check.
    var lastFrameAt: Date? {
        flagLock.lock(); defer { flagLock.unlock() }; return _lastFrameAt
    }

    /// Thread-safe snapshot of live pipeline telemetry.
    func stats() -> PipelineStats {
        flagLock.lock(); var s = _stats; s.activeDeviceName = _activeDeviceName; flagLock.unlock()
        s.usesHEVC = replay.usesHEVC
        s.heldSeconds = replay.heldSeconds
        s.heldBytes = replay.heldBytes
        return s
    }

    /// Registers a live composited preview callback (invoked only while `previewWanted` is true).
    func setPreviewHandler(_ handler: (@Sendable (CVPixelBuffer) -> Void)?) {
        flagLock.lock(); _onPreviewBuffer = handler; flagLock.unlock()
    }

    private var device: AVCaptureDevice?  // sessionQueue
    private var cameraWanted = false      // sessionQueue; the Record sheet's demand
    private var previewWanted = false     // sessionQueue; the Live Preview window's demand
    private var filler: DispatchSourceTimer?  // sink.queue
    /// For the Record sheet's preview layer.
    var captureSession: AVCaptureSession { session }
    static let fillerAfter: TimeInterval = 0.25

    init(sink: SinkConnection) {
        self.sink = sink
        replay = ReplayEngine(compositor: compositor)
        super.init()
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Int(Compositor.outputSize.width),
            kCVPixelBufferHeightKey: Int(Compositor.outputSize.height),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
    }

    /// Prefers an external or Continuity camera, then the built-in one. Never returns Moobility Cam itself.
    static func defaultSource() -> AVCaptureDevice? {
        let devices = availableSources()
        for type in [AVCaptureDevice.DeviceType.external, .continuityCamera, .builtInWideAngleCamera] {
            if let d = devices.first(where: { $0.deviceType == type }) { return d }
        }
        return devices.first
    }

    static func availableSources() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .continuityCamera, .builtInWideAngleCamera],
                                         mediaType: .video, position: .unspecified)
            .devices
            .filter { $0.uniqueID != CMIOLookup.deviceUID && $0.localizedName != "Moobility Cam" }
    }

    func setBackground(_ image: CIImage) {
        compositor.setBackground(image)
        sink.queue.async { [self] in
            cachedStaticBackground = nil
        }
    }

    /// Starts sending frames to the virtual camera sink. With `device` nil the filler sends the background.
    func startSending(device: AVCaptureDevice?) {
        flagLock.lock(); _sending = true; flagLock.unlock()
        sessionQueue.async { [self] in
            self.device = device
            updateCamera()
        }
        sink.queue.async { [self] in ensureFillerRunning() }
    }

    func stopSending() {
        flagLock.lock(); _sending = false; flagLock.unlock()
        sessionQueue.async { [self] in updateCamera() }
        sink.queue.async { [self] in
            stopFillerIfUnused()
            // Nothing from this call may fade into the next one.
            lastOutput = nil
            fadeFrom = nil
            fade = nil
            replay.releaseEncoderIfIdle()
        }
    }

    /// Turns on/off live composited preview (works even with no call app connected, without touching the sink).
    func setPreviewWanted(_ wanted: Bool, device: AVCaptureDevice?) {
        flagLock.lock(); _previewing = wanted; flagLock.unlock()
        sessionQueue.async { [self] in
            previewWanted = wanted
            if wanted, device?.uniqueID != self.device?.uniqueID {
                stopSession()
                self.device = device
            } else if wanted, self.device == nil {
                self.device = device
            }
            updateCamera()
        }
        sink.queue.async { [self] in
            if wanted { ensureFillerRunning() } else { stopFillerIfUnused() }
        }
    }

    // MARK: Replay. AppModel decides; these hand the work to sink.queue, so live and replay output can't interleave.

    func beginReplay(_ footage: ReplayEngine.Footage, mode: CameraMode) {
        flagLock.lock(); let mir = _mirror, qual = _quality, held = _keepHeldObjects; flagLock.unlock()
        nonisolated(unsafe) let clips = footage
        sink.queue.async { [self] in
            startFade()
            replay.startPlayback(clips, mode: mode, mirror: mir, quality: qual, keepHeldObjects: held)
        }
    }

    func endReplay(fade fades: Bool) {
        sink.queue.async { [self] in
            replay.stopPlayback()
            if fades { startFade() }
            sequenceHandler = VNSequenceRequestHandler()
            maskStabilizer.reset()
            lastMask = nil
        }
    }

    func snapshotRecent(seconds: Double, completion: @escaping @Sendable (ReplayEngine.Footage) -> Void) {
        sink.queue.async { [self] in completion(replay.snapshot(last: seconds)) }
    }

    func beginRecording(to url: URL) {
        sink.queue.async { [self] in replay.beginRecording(to: url) }
    }

    func finishRecording(completion: @escaping @Sendable (Result<Double, Error>) -> Void) {
        sink.queue.async { [self] in replay.finishRecording(completion: completion) }
    }

    func wipeRecent() {
        sink.queue.async { [self] in replay.wipe() }
    }

    /// Switches mode while running: Background only turns the webcam off, unless the Record sheet holds it.
    func setMode(_ newMode: CameraMode) {
        flagLock.lock(); _mode = newMode; flagLock.unlock()
        sessionQueue.async { [self] in updateCamera() }
    }

    func setMirror(_ enabled: Bool) {
        flagLock.lock(); _mirror = enabled; flagLock.unlock()
        sink.queue.async { [self] in
            replay.updatePlaybackSettings(mirror: enabled, quality: segmentationQuality, keepHeldObjects: keepHeldObjects)
        }
    }

    func setSegmentationQuality(_ quality: SegmentationQuality) {
        flagLock.lock(); _quality = quality; flagLock.unlock()
        sink.queue.async { [self] in
            request.qualityLevel = quality.vnQualityLevel
            sequenceHandler = VNSequenceRequestHandler()
            maskStabilizer.reset()
            replay.updatePlaybackSettings(mirror: mirror, quality: quality, keepHeldObjects: keepHeldObjects)
        }
    }

    func setKeepHeldObjects(_ enabled: Bool) {
        flagLock.lock(); _keepHeldObjects = enabled; flagLock.unlock()
        sink.queue.async { [self] in
            maskStabilizer.resetRoomPlate()
            replay.updatePlaybackSettings(mirror: mirror, quality: segmentationQuality, keepHeldObjects: enabled)
        }
    }

    func resetRoomMemory() {
        sink.queue.async { [self] in
            maskStabilizer.resetRoomPlate()
        }
    }

    /// The Record sheet's demand, which doesn't need the sink.
    func setCameraWanted(_ wanted: Bool, device: AVCaptureDevice?) {
        sessionQueue.async { [self] in
            cameraWanted = wanted
            if wanted {
                if device?.uniqueID != self.device?.uniqueID { stopSession() }
                self.device = device
            }
            updateCamera()
        }
    }

    /// Always stops and restarts the session when the camera should be running, even with the same device,
    /// because a stalled session can report that it's running. Doesn't touch the sink.
    func setSource(_ device: AVCaptureDevice?) {
        sessionQueue.async { [self] in
            self.device = device
            stopSession()
            updateCamera()
        }
    }

    private func updateCamera() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        flagLock.lock(); let sending = _sending, mode = _mode; flagLock.unlock()
        let needForOutput = (sending || previewWanted) && mode.needsCamera
        if needForOutput || cameraWanted {
            if !session.isRunning, let device { runSession(on: device) }
        } else {
            stopSession()
        }
    }

    private func runSession(on device: AVCaptureDevice) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        session.beginConfiguration()
        session.inputs.forEach(session.removeInput)
        session.outputs.forEach(session.removeOutput)
        session.sessionPreset = session.canSetSessionPreset(.hd1280x720) ? .hd1280x720 : .high
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { throw CocoaError(.featureUnsupported) }
            session.addInput(input)
        } catch {
            log.error("camera input failed: \(error.localizedDescription, privacy: .public)")
            session.commitConfiguration()
            return  // no frames; AppModel's stall check retries
        }
        let output = AVCaptureVideoDataOutput()
        // Prefer native YUV bi-planar to avoid redundant YUV→BGRA→YUV conversion across capture, Vision, CI, and VideoToolbox.
        let preferredFormats: [OSType] = [
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_32BGRA,
        ]
        let chosen = preferredFormats.first { output.availableVideoPixelFormatTypes.contains($0) } ?? kCVPixelFormatType_32BGRA
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: chosen]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: sink.queue)
        if session.canAddOutput(output) {
            session.addOutput(output)
        } else {
            log.error("camera output could not be added")  // no frames; AppModel's stall check retries
        }
        session.commitConfiguration()
        flagLock.lock()
        _activeDeviceID = device.uniqueID
        _activeDeviceName = device.localizedName
        flagLock.unlock()
        sink.queue.async { [self] in
            lastMask = nil
            maskStabilizer.reset()
        }
        session.startRunning()
        log.info("capture started on \(device.localizedName, privacy: .public)")
    }

    private func stopSession() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard session.isRunning else { return }
        session.stopRunning()
        flagLock.lock()
        _activeDeviceID = nil
        _activeDeviceName = nil
        _stats.fps = 0
        _stats.sourceWidth = 0
        _stats.sourceHeight = 0
        flagLock.unlock()
        log.info("capture stopped")
    }

    // MARK: Frames (on sink.queue)

    private func ensureFillerRunning() {
        guard filler == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: sink.queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        filler = timer
    }

    private func stopFillerIfUnused() {
        flagLock.lock(); let active = _sending || _previewing; flagLock.unlock()
        guard !active else { return }
        filler?.cancel()
        filler = nil
    }

    /// The only thing that sends during replay: replay comes before the filler's freshness check,
    /// so a healthy webcam can't silence the output and a stalled one can't let the background through.
    private func tick() {
        flagLock.lock(); let sending = _sending, previewing = _previewing; flagLock.unlock()
        guard sending || previewing else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if let next = replay.nextImage(at: now.seconds) {
            if next.crossedSeam { startFade() }
            emit(next.image, at: now, duration: CMTime(value: 1, timescale: 30), toSink: sending, toPreview: previewing)
            return
        }
        fillIfNeeded(toSink: sending, toPreview: previewing)
    }

    private func fillIfNeeded(toSink: Bool, toPreview: Bool) {
        let now = Date()
        if mode.needsCamera, let last = lastFrameAt, now.timeIntervalSince(last) < Self.fillerAfter { return }
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        let duration = CMTime(value: 1, timescale: 30)
        // Fast path: when there is no active dissolve fade, reuse the cached rendered static background buffer (zero GPU render).
        if fade == nil, let cached = cachedStaticBackground {
            lastOutput = cached
            deliver(cached, at: pts, duration: duration, toSink: toSink, toPreview: toPreview)
            return
        }
        let bg = compositor.backgroundFrame()
        let rendered = emit(bg, at: pts, duration: duration, toSink: toSink, toPreview: toPreview)
        if fade == nil, let rendered {
            cachedStaticBackground = rendered
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = Date()
        flagLock.lock()
        _lastFrameAt = now
        let sending = _sending, previewing = _previewing, mode = _mode, mir = _mirror, keepHeld = _keepHeldObjects
        flagLock.unlock()

        replay.cameraFrame(pixels, at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        guard (sending || previewing), mode.needsCamera, !replay.isPlaying else { return }

        let camera = CIImage(cvPixelBuffer: pixels)
        let image: CIImage
        switch mode {
        case .plainCamera:
            image = compositor.plain(camera: camera, mirror: mir)
        case .blurredBackground:
            let cam = Compositor.aspectFill(camera, to: Compositor.outputSize)
            segment(pixels, cameraExtent: camera.extent, aspectFilledCamera: cam, keepHeldObjects: keepHeld)
            image = compositor.blurred(camera: cam, mask: lastMask, mirror: mir)
        case .overBackground:
            let cam = Compositor.aspectFill(camera, to: Compositor.outputSize)
            segment(pixels, cameraExtent: camera.extent, aspectFilledCamera: cam, keepHeldObjects: keepHeld)
            image = compositor.composite(camera: cam, mask: lastMask, mirror: mir)  // nil mask → background, never raw camera
        case .backgroundOnly:
            return
        }
        recordTelemetry(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        emit(image, at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
             duration: CMSampleBufferGetDuration(sampleBuffer), toSink: sending, toPreview: previewing)
    }

    private func segment(_ pixels: CVPixelBuffer, cameraExtent: CGRect, aspectFilledCamera: CIImage, keepHeldObjects: Bool) {
        let start = CFAbsoluteTimeGetCurrent()
        do {
            try sequenceHandler.perform([request], on: pixels)
            if let m = request.results?.first?.pixelBuffer {
                let rawMask = CIImage(cvPixelBuffer: m)
                lastMask = maskStabilizer.stabilize(
                    rawMask: rawMask,
                    cameraExtent: cameraExtent,
                    aspectFilledCamera: aspectFilledCamera,
                    context: compositor.context,
                    keepHeldObjects: keepHeldObjects
                )
            }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            emaSegMs = emaSegMs == 0 ? elapsedMs : (emaSegMs * 0.85 + elapsedMs * 0.15)
        } catch {
            log.debug("segmentation failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func recordTelemetry(width: Int, height: Int) {
        let now = CFAbsoluteTimeGetCurrent()
        if fpsWindowStart == 0 { fpsWindowStart = now }
        fpsFrameCount += 1
        let dt = now - fpsWindowStart
        if dt >= 1.0 {
            let fps = Double(fpsFrameCount) / dt
            fpsWindowStart = now
            fpsFrameCount = 0
            flagLock.lock()
            _stats.fps = fps
            _stats.segmentationMs = emaSegMs
            _stats.sourceWidth = width
            _stats.sourceHeight = height
            flagLock.unlock()
        }
    }

    /// Holds the most recent output and dissolves from it, for the loop seam, run breaks, entering replay and going live.
    private func startFade() {
        guard let lastOutput else { return }
        fadeFrom = lastOutput
        fade = ReplayFade(start: CMClockGetTime(CMClockGetHostTimeClock()).seconds)
    }

    private func faded(_ image: CIImage, at seconds: Double) -> CIImage {
        guard let fade, let fadeFrom else { return image }
        if fade.isDone(at: seconds) {
            self.fade = nil
            self.fadeFrom = nil
            return image
        }
        return compositor.blend(from: CIImage(cvPixelBuffer: fadeFrom), to: image, mix: fade.mix(at: seconds))
    }

    @discardableResult
    private func emit(_ image: CIImage, at pts: CMTime, duration: CMTime, toSink: Bool, toPreview: Bool) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var outPixels: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPixels)
        guard let outPixels else { return nil }
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        compositor.render(faded(image, at: hostNow), into: outPixels)
        lastOutput = outPixels
        deliver(outPixels, at: pts, duration: duration, toSink: toSink, toPreview: toPreview)
        return outPixels
    }

    private func deliver(_ outPixels: CVPixelBuffer, at pts: CMTime, duration: CMTime, toSink: Bool, toPreview: Bool) {
        if toPreview {
            flagLock.lock(); let handler = _onPreviewBuffer; flagLock.unlock()
            handler?(outPixels)
        }
        guard toSink else { return }
        guard let format = outputFormatDescription(for: outPixels) else { return }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: outPixels,
                                                 formatDescription: format, sampleTiming: &timing, sampleBufferOut: &out)
        if let out { sink.send(out) }
    }

    private func outputFormatDescription(for pixels: CVPixelBuffer) -> CMFormatDescription? {
        if let cached = cachedOutputFormat { return cached }
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                     formatDescriptionOut: &format)
        cachedOutputFormat = format
        return format
    }
}
