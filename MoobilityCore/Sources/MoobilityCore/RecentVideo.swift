import Foundation

public enum ReplayConstants {
    public static let maxLength = 300.0
    public static let minLength = 3.0
    public static let fadeLength = 0.5
    public static let countdown = 3.0
    public static let maxBytes = 256 * 1024 * 1024
    public static let bitRate = 3_000_000
    /// The last frame's own duration can end a full-length clip just past 300 s.
    public static let readSlack = 0.1
    static let provisionalDuration = 1.0 / 30
    static let durationLimits = (1.0 / 120)...0.1
}

/// One encoded frame and how long it shows.
public struct TimedFrame<Payload> {
    public let payload: Payload
    public var duration: Double
    public let isKeyframe: Bool
    public let startsRun: Bool
    public let byteCount: Int

    public init(payload: Payload, duration: Double, isKeyframe: Bool, startsRun: Bool, byteCount: Int) {
        self.payload = payload
        self.duration = duration
        self.isKeyframe = isKeyframe
        self.startsRun = startsRun
        self.byteCount = byteCount
    }
}

extension TimedFrame: Sendable where Payload: Sendable {}

/// The rolling store of recent frames. It always starts on a keyframe, and a frame's duration is
/// the gap to the next frame in its run, so a break in capture doesn't count as footage.
/// Uses a head-indexed buffer so trimming oldest keyframe groups is O(1) amortized instead of shifting thousands of elements.
public struct RecentVideo<Payload> {
    private let maxDuration: Double
    private let maxBytes: Int
    private var lastCaptureTime: Double?
    private var storage: [TimedFrame<Payload>?] = []
    private var head = 0

    public private(set) var totalDuration: Double = 0
    public private(set) var totalBytes: Int = 0

    public var isEmpty: Bool { head >= storage.count }
    public var count: Int { storage.count - head }

    /// Snapshot of all currently held frames in order.
    public var frames: [TimedFrame<Payload>] {
        guard head < storage.count else { return [] }
        return storage[head...].compactMap { $0 }
    }

    public init(maxDuration: Double = ReplayConstants.maxLength, maxBytes: Int = ReplayConstants.maxBytes) {
        self.maxDuration = maxDuration
        self.maxBytes = maxBytes
    }

    public mutating func append(_ payload: Payload, captureTime: Double, isKeyframe: Bool, startsRun: Bool, byteCount: Int) {
        if !startsRun, let previous = lastCaptureTime, head < storage.count, var lastFrame = storage[storage.count - 1] {
            let limits = ReplayConstants.durationLimits
            let gap = min(max(captureTime - previous, limits.lowerBound), limits.upperBound)
            totalDuration += gap - lastFrame.duration
            lastFrame.duration = gap
            storage[storage.count - 1] = lastFrame
        }
        let duration = ReplayConstants.provisionalDuration
        storage.append(TimedFrame(payload: payload, duration: duration, isKeyframe: isKeyframe,
                                  startsRun: startsRun, byteCount: byteCount))
        totalDuration += duration
        totalBytes += byteCount
        lastCaptureTime = captureTime
        trim()
    }

    /// Newest frames covering `seconds`, starting at the keyframe at or before that point; everything held if shorter.
    public func window(last seconds: Double) -> [TimedFrame<Payload>] {
        guard head < storage.count else { return [] }
        var covered = 0.0
        var start = storage.count
        while start > head, covered < seconds {
            start -= 1
            if let frame = storage[start] {
                covered += frame.duration
            }
        }
        while start > head, storage[start]?.isKeyframe != true {
            start -= 1
        }
        return storage[start...].compactMap { $0 }
    }

    public mutating func removeAll() {
        storage.removeAll(keepingCapacity: false)
        head = 0
        totalDuration = 0
        totalBytes = 0
        lastCaptureTime = nil
    }

    private mutating func trim() {
        var drop = head
        var duration = totalDuration
        var bytes = totalBytes
        while duration > maxDuration || bytes > maxBytes {
            var next = drop + 1
            while next < storage.count, storage[next]?.isKeyframe != true { next += 1 }
            guard next < storage.count else { break }
            for index in drop..<next {
                if let frame = storage[index] {
                    duration -= frame.duration
                    bytes -= frame.byteCount
                }
            }
            drop = next
        }
        if drop > head {
            for index in head..<drop {
                storage[index] = nil  // release payloads immediately
            }
            head = drop
            totalDuration = duration
            totalBytes = bytes
            if head >= 512 && head * 2 >= storage.count {
                storage.removeFirst(head)
                head = 0
            }
        }
    }
}
