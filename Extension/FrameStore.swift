import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import os

/// Newest frame from the app (sink) plus the idle fallback, shared with the source timer.
final class FrameStore: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CMSampleBuffer?
    private var arrivalNs: UInt64 = 0
    let idlePixelBuffer: CVPixelBuffer?

    init() {
        idlePixelBuffer = FrameStore.loadIdle()
    }

    func store(_ buffer: CMSampleBuffer, at nowNs: UInt64) {
        lock.lock(); latest = buffer; arrivalNs = nowNs; lock.unlock()
    }

    func clear() {
        lock.lock(); latest = nil; arrivalNs = 0; lock.unlock()
    }

    /// The live frame, or nil when there is none or it is older than 0.5 s (dropping stale buffers immediately).
    func current(now nowNs: UInt64) -> CMSampleBuffer? {
        lock.lock(); defer { lock.unlock() }
        guard let latest else { return nil }
        guard nowNs &- arrivalNs <= MoobilityCamIDs.staleAfterNs else {
            self.latest = nil
            arrivalNs = 0
            return nil
        }
        return latest
    }

    /// Renders `idle.png` directly with CoreGraphics into a BGRA `CVPixelBuffer` so the extension never initializes Metal/CoreImage.
    private static func loadIdle() -> CVPixelBuffer? {
        let log = Logger(subsystem: "com.mobilitylabs.MoobilityCam.Extension", category: "FrameStore")
        guard let url = Bundle.main.url(forResource: "idle", withExtension: "png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            log.error("idle.png missing from extension bundle")
            return nil
        }
        let w = Int(MoobilityCamIDs.width), h = Int(MoobilityCamIDs.height)
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard let pb else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: colorSpace,
                                  bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        let iw = CGFloat(cgImage.width), ih = CGFloat(cgImage.height)
        let scale = max(CGFloat(w) / iw, CGFloat(h) / ih)
        let drawW = iw * scale, drawH = ih * scale
        let drawRect = CGRect(x: (CGFloat(w) - drawW) / 2, y: (CGFloat(h) - drawH) / 2, width: drawW, height: drawH)
        ctx.draw(cgImage, in: drawRect)
        return pb
    }
}
