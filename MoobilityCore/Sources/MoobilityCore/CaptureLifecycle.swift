import Foundation

/// Explicit state machine for the app's sink-connection and capture lifecycle.
/// Prevents overlapping async connects and stale callbacks after camera permission or client loss.
public struct CaptureLifecycle: Sendable {
    public enum CameraSubstate: Equatable, Sendable {
        case notNeeded
        case waitingForDevice
        case running
    }

    public enum State: Equatable, Sendable {
        case idle
        case connecting(generation: Int)
        case active(camera: CameraSubstate)
        case waitingToRetry
    }

    public enum Action: Equatable, Sendable {
        case startConnect(generation: Int)
        case disconnectSink
        case startSending(hasDevice: Bool, needsCamera: Bool)
        case stopSending
        case startWatchdog
        case stopWatchdog
        case scheduleRetry
        case cancelRetry
        case updateCameraSource
    }

    public private(set) var state: State = .idle
    public private(set) var wantsCapture = false
    private var generation = 0

    public init() {}

    public var isActive: Bool {
        if case .active = state { return true }
        return false
    }

    public var isConnecting: Bool {
        if case .connecting = state { return true }
        return false
    }

    /// Client watcher changed whether a call app wants frames.
    public mutating func setWantsCapture(_ wants: Bool, needsCamera: Bool, cameraAuthorized: Bool) -> [Action] {
        wantsCapture = wants
        if wants {
            return startIfPossible(needsCamera: needsCamera, cameraAuthorized: cameraAuthorized)
        } else {
            return stop()
        }
    }

    /// Starts connecting if idle/waitingToRetry and preconditions are met.
    public mutating func startIfPossible(needsCamera: Bool, cameraAuthorized: Bool) -> [Action] {
        guard wantsCapture else { return [] }
        guard !needsCamera || cameraAuthorized else { return [] }
        switch state {
        case .idle, .waitingToRetry:
            generation += 1
            state = .connecting(generation: generation)
            return [.cancelRetry, .startConnect(generation: generation)]
        case .connecting, .active:
            return []
        }
    }

    /// Result of an asynchronous `sink.connect()` call.
    public mutating func connectFinished(
        generation: Int,
        succeeded: Bool,
        hasDevice: Bool,
        needsCamera: Bool,
        cameraAuthorized: Bool
    ) -> [Action] {
        guard case .connecting(generation) = state else {
            // Stale connect finished after stop/cancel/supersede.
            return succeeded ? [.disconnectSink] : []
        }
        guard wantsCapture, !needsCamera || cameraAuthorized else {
            state = .idle
            return succeeded ? [.disconnectSink] : []
        }
        guard succeeded else {
            state = .waitingToRetry
            return [.scheduleRetry]
        }
        let camera: CameraSubstate = !needsCamera ? .notNeeded : (hasDevice ? .running : .waitingForDevice)
        state = .active(camera: camera)
        var actions: [Action] = [.startSending(hasDevice: hasDevice, needsCamera: needsCamera)]
        if needsCamera {
            actions.append(hasDevice ? .startWatchdog : .scheduleRetry)
        }
        return actions
    }

    /// Mode changed while idle, connecting, or active.
    public mutating func modeChanged(needsCamera: Bool, hasDevice: Bool, cameraAuthorized: Bool) -> [Action] {
        switch state {
        case .idle, .waitingToRetry:
            return startIfPossible(needsCamera: needsCamera, cameraAuthorized: cameraAuthorized)
        case .connecting:
            if needsCamera && !cameraAuthorized {
                generation += 1
                state = .idle
                return [.cancelRetry]
            }
            return []
        case .active:
            if needsCamera {
                if !cameraAuthorized {
                    return stop()
                }
                if !hasDevice {
                    state = .active(camera: .waitingForDevice)
                    return [.stopWatchdog, .updateCameraSource, .scheduleRetry]
                }
                state = .active(camera: .running)
                return [.cancelRetry, .startWatchdog]
            } else {
                state = .active(camera: .notNeeded)
                return [.cancelRetry, .stopWatchdog]
            }
        }
    }

    /// Camera authorization changed.
    public mutating func cameraAuthorizationChanged(authorized: Bool, needsCamera: Bool) -> [Action] {
        if authorized {
            return startIfPossible(needsCamera: needsCamera, cameraAuthorized: true)
        } else if needsCamera {
            return stop()
        } else {
            return []
        }
    }

    /// Active sink failed (queue full / enqueue error).
    public mutating func sinkFailed() -> [Action] {
        generation += 1
        let wasActive = isActive
        state = wantsCapture ? .waitingToRetry : .idle
        var actions: [Action] = []
        if wasActive {
            actions.append(contentsOf: [.stopWatchdog, .stopSending])
        }
        if wantsCapture {
            actions.append(.scheduleRetry)
        }
        return actions
    }

    /// Device availability changed while active (source switch, disconnect, retry).
    public mutating func deviceRefreshed(hasDevice: Bool, needsCamera: Bool) -> [Action] {
        guard case .active = state, needsCamera else { return [] }
        if hasDevice {
            state = .active(camera: .running)
            return [.cancelRetry, .startWatchdog]
        } else {
            state = .active(camera: .waitingForDevice)
            return [.stopWatchdog, .scheduleRetry]
        }
    }

    /// Stops capture cleanly from any state, invalidating any in-flight connect.
    public mutating func stop() -> [Action] {
        generation += 1
        switch state {
        case .idle:
            return [.cancelRetry]
        case .waitingToRetry:
            state = .idle
            return [.cancelRetry]
        case .connecting:
            // In-flight connect will see a stale generation and disconnect if it succeeded.
            state = .idle
            return [.cancelRetry]
        case .active:
            state = .idle
            return [.cancelRetry, .stopWatchdog, .stopSending, .disconnectSink]
        }
    }
}
