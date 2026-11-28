import Foundation

/// What the virtual camera sends out.
public enum CameraMode: String, CaseIterable, Sendable {
    case overBackground, blurredBackground, plainCamera, backgroundOnly

    /// Whether sending this mode needs the webcam. Only background-only output doesn't. The Record sheet can hold it on regardless.
    public var needsCamera: Bool {
        self != .backgroundOnly
    }

    public var title: String {
        switch self {
        case .overBackground: "Me over background"
        case .blurredBackground: "Blurred background"
        case .plainCamera: "Plain camera"
        case .backgroundOnly: "Background only"
        }
    }
}

/// Person segmentation accuracy/performance tradeoff.
public enum SegmentationQuality: String, CaseIterable, Sendable {
    case fast, balanced, accurate

    public var title: String {
        switch self {
        case .fast: "Fast (lower battery)"
        case .balanced: "Balanced"
        case .accurate: "Accurate"
        }
    }
}
