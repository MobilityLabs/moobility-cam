@preconcurrency import CoreMedia
@preconcurrency import CoreMediaIO
import Foundation
import os

/// Input stream the Moobility Cam app feeds composited frames into.
final class SinkStream: NSObject, CMIOExtensionStreamSource, @unchecked Sendable {
    private enum State {
        case stopped
        case running(generation: Int, client: CMIOExtensionClient)
    }

    private(set) var stream: CMIOExtensionStream!
    private let frames: FrameStore
    private let queue = DispatchQueue(label: "com.mobilitylabs.MoobilityCam.Extension.sink")
    private let log = Logger(subsystem: "com.mobilitylabs.MoobilityCam.Extension", category: "Sink")
    private var authorizedClient: CMIOExtensionClient?
    private var state: State = .stopped
    private var nextGeneration = 0
    private var emptyPolls = 0

    init(frames: FrameStore) {
        self.frames = frames
        super.init()
        stream = CMIOExtensionStream(localizedName: "\(MoobilityCamIDs.deviceName) Input",
                                     streamID: MoobilityCamIDs.sinkStreamUID,
                                     direction: .sink, clockType: .hostTime, source: self)
    }

    // MARK: CMIOExtensionStreamSource

    var formats: [CMIOExtensionStreamFormat] { [MoobilityCamIDs.streamFormat] }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize,
         .streamSinkBuffersRequiredForStartup, .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { props.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { props.frameDuration = MoobilityCamIDs.frameDuration }
        if properties.contains(.streamSinkBufferQueueSize) { props.sinkBufferQueueSize = 3 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { props.sinkBuffersRequiredForStartup = 1 }
        if properties.contains(.streamSinkBufferUnderrunCount) { props.sinkBufferUnderrunCount = 0 }
        if properties.contains(.streamSinkEndOfData) { props.sinkEndOfData = 0 }
        return props
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        guard ClientCheck.isOurApp(client) else { return false }
        queue.sync { self.authorizedClient = client }
        return true
    }

    func startStream() throws {
        queue.async { [self] in
            guard let client = authorizedClient else { return }
            nextGeneration &+= 1
            let generation = nextGeneration
            state = .running(generation: generation, client: client)
            emptyPolls = 0
            log.info("sink started (gen \(generation, privacy: .public))")
            consumeNext(generation: generation)
        }
    }

    func stopStream() throws {
        queue.async { [self] in
            state = .stopped
            authorizedClient = nil
            emptyPolls = 0
            frames.clear()
            log.info("sink stopped")
        }
    }

    // MARK: Consume loop

    private func consumeNext(generation: Int) {
        guard case let .running(currentGen, client) = state, currentGen == generation else { return }
        stream.consumeSampleBuffer(from: client) { [weak self] buffer, sequence, _, hasMore, error in
            guard let self else { return }
            nonisolated(unsafe) let sampleBuffer = buffer
            self.queue.async {
                guard case let .running(activeGen, _) = self.state, activeGen == generation else { return }
                let now = hostTimeNs()
                let gotFrame = sampleBuffer != nil
                if let sampleBuffer {
                    self.emptyPolls = 0
                    self.frames.store(sampleBuffer, at: now)
                    self.stream.notifyScheduledOutputChanged(
                        CMIOExtensionScheduledOutput(sequenceNumber: sequence, hostTimeInNanoseconds: now))
                } else {
                    self.emptyPolls = min(self.emptyPolls + 1, 16)
                }
                if let error { self.log.debug("consume error: \(error.localizedDescription, privacy: .public)") }
                if hasMore {
                    self.consumeNext(generation: generation)
                } else {
                    // Align near the 30 fps frame cadence when active; back off when idle.
                    let delayMs = gotFrame ? 28 : (self.emptyPolls < 4 ? 25 : 50)
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
                        self.consumeNext(generation: generation)
                    }
                }
            }
        }
    }
}
