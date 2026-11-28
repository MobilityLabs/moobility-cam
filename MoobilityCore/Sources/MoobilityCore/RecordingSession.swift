import Foundation

/// Explicit state machine for the Record sheet: previewing → countingDown → recording → saving → previewing/closed.
/// Prevents overlapping recordings while an asynchronous file write is still finalizing.
public struct RecordingSession: Sendable {
    public enum State: Equatable, Sendable {
        case closed
        case previewing(openedAt: Date)
        case countingDown(endsAt: Date)
        case recording(startedAt: Date, partURL: URL, base: String)
        case saving(partURL: URL, base: String)
    }

    public struct TickResult: Equatable, Sendable {
        public var cameraQuiet: Bool
        public var countdownDisplay: Int?
        public var elapsed: Double
        public var shouldStartRecording: Bool
        public var shouldStopRecording: Bool

        public init(cameraQuiet: Bool, countdownDisplay: Int?, elapsed: Double,
                    shouldStartRecording: Bool, shouldStopRecording: Bool) {
            self.cameraQuiet = cameraQuiet
            self.countdownDisplay = countdownDisplay
            self.elapsed = elapsed
            self.shouldStartRecording = shouldStartRecording
            self.shouldStopRecording = shouldStopRecording
        }
    }

    public private(set) var state: State = .closed
    public private(set) var openedAt: Date = .distantPast
    public private(set) var closeAfterSave = false

    public init() {}

    public var isOpen: Bool { state != .closed }

    public var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    public var isSaving: Bool {
        if case .saving = state { return true }
        return false
    }

    public var isCountingDown: Bool {
        if case .countingDown = state { return true }
        return false
    }

    public var canBeginCountdown: Bool {
        if case .previewing = state { return true }
        return false
    }

    /// Opens the sheet into `.previewing`. Returns false if already open.
    @discardableResult
    public mutating func open(at now: Date) -> Bool {
        guard state == .closed else { return false }
        openedAt = now
        closeAfterSave = false
        state = .previewing(openedAt: now)
        return true
    }

    /// Begins the 3-second countdown from `.previewing`. Returns the initial integer countdown display, or nil if refused.
    public mutating func beginCountdown(at now: Date, canRecord: Bool) -> Int? {
        guard canRecord, case .previewing = state else { return nil }
        let ends = now.addingTimeInterval(ReplayConstants.countdown)
        state = .countingDown(endsAt: ends)
        return Int(ReplayConstants.countdown)
    }

    /// Transitions from `.countingDown` (or `.previewing`) into `.recording`.
    public mutating func beginRecording(at now: Date, partURL: URL, base: String) {
        state = .recording(startedAt: now, partURL: partURL, base: base)
    }

    /// Cancels an active countdown back to `.previewing` (e.g., when camera disconnects).
    public mutating func cancelCountdown() {
        if case .countingDown = state {
            state = .previewing(openedAt: openedAt)
        }
    }

    /// Moves from `.recording` to `.saving` and returns the part info to finalize, or nil if not recording.
    public mutating func beginSaving() -> (partURL: URL, base: String)? {
        guard case let .recording(_, partURL, base) = state else { return nil }
        state = .saving(partURL: partURL, base: base)
        return (partURL, base)
    }

    /// Marks the async save complete. Closes if the sheet was dismissed during save; otherwise returns to `.previewing`.
    public mutating func finishSaving(at now: Date) {
        guard case .saving = state else { return }
        if closeAfterSave {
            closeAfterSave = false
            state = .closed
        } else {
            openedAt = now
            state = .previewing(openedAt: now)
        }
    }

    /// Requests closing the sheet. If currently recording, transitions to `.saving` and returns the part to finalize.
    /// If already `.saving`, marks `closeAfterSave = true` so the sheet closes cleanly as soon as saving finishes.
    public mutating func requestClose() -> (partURL: URL, base: String)? {
        switch state {
        case .closed:
            return nil
        case .previewing, .countingDown:
            state = .closed
            return nil
        case let .recording(_, partURL, base):
            closeAfterSave = true
            state = .saving(partURL: partURL, base: base)
            return (partURL, base)
        case .saving:
            closeAfterSave = true
            return nil
        }
    }

    /// Evaluates periodic timer tick (0.25 s) for quiet detection, countdown progression, and max-length cutoff.
    public mutating func tick(now: Date, lastFrameAt: Date?, canRecord: Bool, quietTimeout: TimeInterval = 4) -> TickResult {
        let last = lastFrameAt ?? .distantPast
        let quiet = now.timeIntervalSince(max(last, openedAt)) >= quietTimeout

        switch state {
        case .closed, .previewing, .saving:
            return TickResult(cameraQuiet: quiet, countdownDisplay: nil, elapsed: 0,
                              shouldStartRecording: false, shouldStopRecording: false)

        case let .countingDown(endsAt):
            let left = Int(endsAt.timeIntervalSince(now).rounded(.up))
            if left <= 0 {
                if canRecord {
                    // Caller starts recording and calls `beginRecording(at:partURL:base:)`.
                    return TickResult(cameraQuiet: quiet, countdownDisplay: nil, elapsed: 0,
                                      shouldStartRecording: true, shouldStopRecording: false)
                } else {
                    state = .previewing(openedAt: openedAt)
                    return TickResult(cameraQuiet: quiet, countdownDisplay: nil, elapsed: 0,
                                      shouldStartRecording: false, shouldStopRecording: false)
                }
            }
            return TickResult(cameraQuiet: quiet, countdownDisplay: left, elapsed: 0,
                              shouldStartRecording: false, shouldStopRecording: false)

        case let .recording(startedAt, _, _):
            let elapsed = max(0, now.timeIntervalSince(startedAt))
            return TickResult(cameraQuiet: quiet, countdownDisplay: nil, elapsed: elapsed,
                              shouldStartRecording: false, shouldStopRecording: elapsed >= ReplayConstants.maxLength)
        }
    }
}
