import CoreGraphics
import CoreImage
import Foundation

/// Stabilizes and refines low-resolution person segmentation masks across 3 layers:
/// 1. Adaptive Room-Plate Rescue: silently learns the static room behind the user from definite-background
///    pixels and promotes non-room foreground objects connected to the person (e.g., mugs, phones, books),
///    with shadow suppression and automatic reset on camera movement or lighting shifts.
/// 2. Interior Hole-Filling: fills enclosed dark holes punched inside the person silhouette (works from frame 1,
///    while respecting genuine background gaps like arm-on-hip openings once the room plate has learned them).
/// 3. Motion-Adaptive Temporal Smoothing: heavily damps frame-to-frame mask flicker on static regions
///    (hair, shoulders, clothes) while staying instantly responsive during real movement (zero ghosting).
///
/// Not thread-safe: confine each instance to one serial queue (e.g., `sink.queue`).
public final class MaskStabilizer {
    public static let defaultWidth = 256
    public static let defaultHeight = 144

    public let width: Int
    public let height: Int
    private let pixelCount: Int

    // Preallocated working buffers (zero per-frame heap allocations).
    private var camRGBA: [UInt8]
    private var rawMaskBytes: [UInt8]
    private var prevCamLuma: [Float]
    private var smoothedMask: [Float]
    private var hasPreviousFrame = false

    // Adaptive room-plate state.
    private var plateR: [Float]
    private var plateG: [Float]
    private var plateB: [Float]
    private var plateConf: [UInt8]
    private var prevRescued: [Bool]

    // Scratch buffers for BFS connectivity, island filtering & hole-filling.
    private var combinedMask: [Float]
    private var componentID: [Int32]
    private var isNonRoom: [Bool]
    private var visited: [Bool]
    private var rescued: [Bool]
    private var bfsQueue: [Int]
    private var outputBytes: [UInt8]

    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private let linearGray = CGColorSpace(name: CGColorSpace.linearGray)!

    public init(width: Int = MaskStabilizer.defaultWidth, height: Int = MaskStabilizer.defaultHeight) {
        self.width = width
        self.height = height
        let count = width * height
        self.pixelCount = count

        self.camRGBA = [UInt8](repeating: 0, count: count * 4)
        self.rawMaskBytes = [UInt8](repeating: 0, count: count)
        self.prevCamLuma = [Float](repeating: 0, count: count)
        self.smoothedMask = [Float](repeating: 0, count: count)

        self.plateR = [Float](repeating: 0, count: count)
        self.plateG = [Float](repeating: 0, count: count)
        self.plateB = [Float](repeating: 0, count: count)
        self.plateConf = [UInt8](repeating: 0, count: count)
        self.prevRescued = [Bool](repeating: false, count: count)

        self.combinedMask = [Float](repeating: 0, count: count)
        self.componentID = [Int32](repeating: 0, count: count)
        self.isNonRoom = [Bool](repeating: false, count: count)
        self.visited = [Bool](repeating: false, count: count)
        self.rescued = [Bool](repeating: false, count: count)
        self.bfsQueue = [Int](repeating: 0, count: count)
        self.outputBytes = [UInt8](repeating: 0, count: count)
    }

    /// Clears all temporal state and learned room background (call on camera switch, replay seam, or manual reset).
    public func reset() {
        hasPreviousFrame = false
        for i in 0..<pixelCount {
            smoothedMask[i] = 0
            prevCamLuma[i] = 0
            plateConf[i] = 0
            prevRescued[i] = false
        }
    }

    /// Clears only the learned room background while preserving temporal smoothing state.
    public func resetRoomPlate() {
        for i in 0..<pixelCount {
            plateConf[i] = 0
            prevRescued[i] = false
        }
    }

    /// Refines `rawMask` (at any resolution/aspect) using `aspectFilledCamera` (already aspect-filled to 16:9 output)
    /// and returns a stabilized `(width × height)` grayscale `CIImage` ready for `Compositor`.
    public func stabilize(
        rawMask: CIImage,
        cameraExtent: CGRect,
        aspectFilledCamera: CIImage,
        context: CIContext,
        keepHeldObjects: Bool = true
    ) -> CIImage {
        let targetSize = CGSize(width: width, height: height)
        let targetBounds = CGRect(origin: .zero, size: targetSize)

        // Downsample aspect-filled camera to working grid.
        let camScaleX = targetSize.width / max(aspectFilledCamera.extent.width, 1)
        let camScaleY = targetSize.height / max(aspectFilledCamera.extent.height, 1)
        let smallCam = aspectFilledCamera
            .transformed(by: CGAffineTransform(translationX: -aspectFilledCamera.extent.minX,
                                               y: -aspectFilledCamera.extent.minY)
                .concatenating(CGAffineTransform(scaleX: camScaleX, y: camScaleY)))
            .cropped(to: targetBounds)

        // Crop rawMask to match aspect-fill of the original camera frame, then scale to working grid.
        let alignedMask = Compositor.cropMaskToMatchAspectFill(rawMask, cameraExtent: cameraExtent, targetSize: Compositor.outputSize)
        let maskScaleX = targetSize.width / max(alignedMask.extent.width, 1)
        let maskScaleY = targetSize.height / max(alignedMask.extent.height, 1)
        let smallMask = alignedMask
            .transformed(by: CGAffineTransform(translationX: -alignedMask.extent.minX,
                                               y: -alignedMask.extent.minY)
                .concatenating(CGAffineTransform(scaleX: maskScaleX, y: maskScaleY)))
            .cropped(to: targetBounds)

        camRGBA.withUnsafeMutableBytes { buf in
            guard let ptr = buf.baseAddress else { return }
            context.render(smallCam, toBitmap: ptr, rowBytes: width * 4, bounds: targetBounds,
                           format: .RGBA8, colorSpace: sRGB)
        }
        rawMaskBytes.withUnsafeMutableBytes { buf in
            guard let ptr = buf.baseAddress else { return }
            context.render(smallMask, toBitmap: ptr, rowBytes: width, bounds: targetBounds,
                           format: .L8, colorSpace: linearGray)
        }

        processInPlace(keepHeldObjects: keepHeldObjects)

        let data = Data(outputBytes)
        return CIImage(bitmapData: data, bytesPerRow: width, size: targetSize, format: .L8, colorSpace: linearGray)
    }

    /// Pure pixel-grid entry point for deterministic unit testing.
    /// `rawMask` has `width * height` bytes (0…255); `cameraRGBA` has `width * height * 4` bytes.
    public func processFrame(rawMask: [UInt8], cameraRGBA: [UInt8], keepHeldObjects: Bool = true) -> [UInt8] {
        precondition(rawMask.count == pixelCount)
        precondition(cameraRGBA.count == pixelCount * 4)
        for i in 0..<pixelCount {
            rawMaskBytes[i] = rawMask[i]
        }
        for i in 0..<(pixelCount * 4) {
            camRGBA[i] = cameraRGBA[i]
        }
        processInPlace(keepHeldObjects: keepHeldObjects)
        return outputBytes
    }

    // MARK: - 3-Layer Core

    private func processInPlace(keepHeldObjects: Bool) {
        let count = pixelCount
        let w = width
        let h = height

        // 0. Initialize combinedMask from raw Vision output and clear per-frame flags.
        for i in 0..<count {
            combinedMask[i] = Float(rawMaskBytes[i]) * (1.0 / 255.0)
            isNonRoom[i] = false
            rescued[i] = false
        }

        // Remove small disconnected Vision false-positive islands (e.g., sweaters, plushies, or chair backs
        // at the edge of frame) before room-plate rescue or hole-filling so they can't seed foreground rescue.
        removeSmallDisconnectedIslands(count: count, w: w, h: h)

        if keepHeldObjects {
            runRoomPlateAndRescue(count: count, w: w, h: h)
            runInteriorHoleFill(count: count, w: w, h: h)
        } else {
            for i in 0..<count { prevRescued[i] = false }
        }

        // 3. Motion-Adaptive Temporal Smoothing (Layer 1).
        for i in 0..<count {
            let base = i * 4
            let r = Float(camRGBA[base])
            let g = Float(camRGBA[base + 1])
            let b = Float(camRGBA[base + 2])
            let luma = 0.299 * r + 0.587 * g + 0.114 * b
            let target = combinedMask[i]

            if !hasPreviousFrame {
                smoothedMask[i] = target
            } else {
                let prev = smoothedMask[i]
                let camDelta = abs(luma - prevCamLuma[i]) * (1.0 / 255.0)
                let maskDelta = abs(target - prev)

                // Low alpha on static pixels kills flicker; high alpha on moving pixels prevents ghosting.
                let motion = min(max((camDelta - 0.025) / 0.10, 0.0), 1.0)
                let maskJump = min(max((maskDelta - 0.35) / 0.45, 0.0), 1.0)
                let reactivity = max(motion, maskJump * 0.65)
                let alpha: Float = 0.22 + reactivity * 0.73
                smoothedMask[i] = prev + alpha * (target - prev)
            }
            prevCamLuma[i] = luma
            let quantized = Int((smoothedMask[i] * 255.0).rounded())
            outputBytes[i] = UInt8(clamping: quantized)
        }
        hasPreviousFrame = true
    }

    /// Drops small disconnected foreground blobs from Vision's raw mask (such as a sweater, chair back,
    /// or plushie on the edge of the room). Always keeps the largest component (the primary person) and
    /// any secondary component covering at least 12% of the frame (a second real person sitting in frame).
    private func removeSmallDisconnectedIslands(count: Int, w: Int, h: Int) {
        let islandThreshold: Float = 0.20
        let minSecondaryPixels = Int(Float(count) * 0.12)

        for i in 0..<count { componentID[i] = 0 }

        var nextID: Int32 = 0
        var largestID: Int32 = 0
        var largestSize = 0
        var componentSizes: [Int] = [0]  // 1-indexed by componentID

        for start in 0..<count where componentID[start] == 0 && combinedMask[start] >= islandThreshold {
            nextID += 1
            componentID[start] = nextID
            var head = 0
            var tail = 0
            bfsQueue[tail] = start
            tail += 1

            while head < tail {
                let idx = bfsQueue[head]
                head += 1
                let x = idx % w
                let y = idx / w

                if x > 0 {
                    let n = idx - 1
                    if componentID[n] == 0 && combinedMask[n] >= islandThreshold {
                        componentID[n] = nextID; bfsQueue[tail] = n; tail += 1
                    }
                }
                if x + 1 < w {
                    let n = idx + 1
                    if componentID[n] == 0 && combinedMask[n] >= islandThreshold {
                        componentID[n] = nextID; bfsQueue[tail] = n; tail += 1
                    }
                }
                if y > 0 {
                    let n = idx - w
                    if componentID[n] == 0 && combinedMask[n] >= islandThreshold {
                        componentID[n] = nextID; bfsQueue[tail] = n; tail += 1
                    }
                }
                if y + 1 < h {
                    let n = idx + w
                    if componentID[n] == 0 && combinedMask[n] >= islandThreshold {
                        componentID[n] = nextID; bfsQueue[tail] = n; tail += 1
                    }
                }
            }

            componentSizes.append(tail)
            if tail > largestSize {
                largestSize = tail
                largestID = nextID
            }
        }

        // Fast path: 0 or 1 component total.
        guard nextID > 1 else { return }

        for i in 0..<count {
            let id = componentID[i]
            if id == 0 || id == largestID { continue }
            if componentSizes[Int(id)] < minSecondaryPixels {
                combinedMask[i] = 0
            }
        }
    }

    /// Layer 3: Learns static empty-room pixels and rescues non-room foreground objects connected to the person.
    private func runRoomPlateAndRescue(count: Int, w: Int, h: Int) {
        let minConfidence: UInt8 = 16

        // 3a. Detect camera move or drastic lighting shift across definite background pixels.
        var confidentBg = 0
        var shiftedBg = 0
        for i in 0..<count {
            guard combinedMask[i] < 0.08, !prevRescued[i], plateConf[i] >= minConfidence else { continue }
            confidentBg += 1
            let base = i * 4
            let dr = abs(Float(camRGBA[base]) - plateR[i])
            let dg = abs(Float(camRGBA[base + 1]) - plateG[i])
            let db = abs(Float(camRGBA[base + 2]) - plateB[i])
            if max(dr, max(dg, db)) > 42.0 {
                shiftedBg += 1
            }
        }
        if confidentBg >= 80 && Float(shiftedBg) / Float(confidentBg) > 0.35 {
            resetRoomPlate()
        }

        // 3b. Classify non-room pixels against the learned plate (with shadow suppression) and update plate on empty room.
        for i in 0..<count {
            let base = i * 4
            let r = Float(camRGBA[base])
            let g = Float(camRGBA[base + 1])
            let b = Float(camRGBA[base + 2])
            let conf = plateConf[i]

            var nonRoom = false
            if conf >= minConfidence {
                let pr = plateR[i], pg = plateG[i], pb = plateB[i]
                let dr = abs(r - pr)
                let dg = abs(g - pg)
                let db = abs(b - pb)
                let maxDiff = max(dr, max(dg, db))

                if maxDiff > 32.0 {
                    let lumaCam = 0.299 * r + 0.587 * g + 0.114 * b
                    let lumaPlate = 0.299 * pr + 0.587 * pg + 0.114 * pb

                    var chromaDiff = maxDiff
                    if lumaPlate > 18.0 && lumaCam > 12.0 {
                        let ratio = lumaPlate / lumaCam
                        let cr = abs(r * ratio - pr)
                        let cg = abs(g * ratio - pg)
                        let cb = abs(b * ratio - pb)
                        chromaDiff = max(cr, max(cg, cb))
                    }
                    // Suppress gentle wall shadows (proportional darkening with low chroma change).
                    if chromaDiff > 22.0 || lumaCam > lumaPlate + 28.0 || lumaCam < lumaPlate * 0.50 {
                        nonRoom = true
                    }
                }
            }
            isNonRoom[i] = nonRoom

            // Learn room plate only from definite background pixels not currently rescued as a held object.
            if combinedMask[i] < 0.06 && !prevRescued[i] && !nonRoom {
                if conf == 0 {
                    plateR[i] = r; plateG[i] = g; plateB[i] = b
                    plateConf[i] = 1
                } else {
                    let rate: Float = conf < minConfidence ? 0.18 : 0.025
                    plateR[i] += rate * (r - plateR[i])
                    plateG[i] += rate * (g - plateG[i])
                    plateB[i] += rate * (b - plateB[i])
                    if conf < 255 { plateConf[i] = conf + 1 }
                }
            } else if combinedMask[i] < 0.06 && !prevRescued[i] && conf < minConfidence {
                // Still warming up: keep updating.
                let rate: Float = 0.18
                plateR[i] += rate * (r - plateR[i])
                plateG[i] += rate * (g - plateG[i])
                plateB[i] += rate * (b - plateB[i])
                plateConf[i] = conf + 1
            }
        }

        // 3c. Connected-component BFS starting from solid person pixels into adjacent non-room pixels.
        var head = 0
        var tail = 0
        for i in 0..<count {
            if combinedMask[i] >= 0.65 {
                visited[i] = true
                bfsQueue[tail] = i
                tail += 1
            } else {
                visited[i] = false
            }
        }

        var rescuedCount = 0
        while head < tail {
            let idx = bfsQueue[head]
            head += 1
            let x = idx % w
            let y = idx / w

            if x > 0 {
                let n = idx - 1
                if !visited[n] && isNonRoom[n] {
                    visited[n] = true; rescued[n] = true; rescuedCount += 1
                    bfsQueue[tail] = n; tail += 1
                }
            }
            if x + 1 < w {
                let n = idx + 1
                if !visited[n] && isNonRoom[n] {
                    visited[n] = true; rescued[n] = true; rescuedCount += 1
                    bfsQueue[tail] = n; tail += 1
                }
            }
            if y > 0 {
                let n = idx - w
                if !visited[n] && isNonRoom[n] {
                    visited[n] = true; rescued[n] = true; rescuedCount += 1
                    bfsQueue[tail] = n; tail += 1
                }
            }
            if y + 1 < h {
                let n = idx + w
                if !visited[n] && isNonRoom[n] {
                    visited[n] = true; rescued[n] = true; rescuedCount += 1
                    bfsQueue[tail] = n; tail += 1
                }
            }
        }

        // Safety cap: if rescue tries to claim > 35% of the frame, treat as an uncalibrated lighting/camera shift.
        if rescuedCount > 0 && Float(rescuedCount) / Float(count) <= 0.35 {
            for i in 0..<count where rescued[i] {
                combinedMask[i] = max(combinedMask[i], 0.92)
                prevRescued[i] = true
            }
            for i in 0..<count where !rescued[i] {
                prevRescued[i] = false
            }
        } else {
            if rescuedCount > 0 {
                resetRoomPlate()
            }
            for i in 0..<count { prevRescued[i] = false }
        }
    }

    /// Layer 2: Border flood-fill identifies enclosed holes inside the person silhouette and fills them.
    /// If an enclosed pocket matches a confident learned room plate (e.g. hand-on-hip gap showing the wall),
    /// it stays background; otherwise (mug, phone, book, shirt cutout) it is filled immediately from frame 1.
    private func runInteriorHoleFill(count: Int, w: Int, h: Int) {
        let fgThreshold: Float = 0.45
        let minConfidence: UInt8 = 16

        for i in 0..<count { visited[i] = false }
        var head = 0
        var tail = 0

        @inline(__always)
        func seedIfBackground(_ idx: Int) {
            if !visited[idx] && combinedMask[idx] < fgThreshold {
                visited[idx] = true
                bfsQueue[tail] = idx
                tail += 1
            }
        }

        // Seed top (y = h - 1 in Core Image bottom-up memory), left (x = 0), and right (x = w - 1) borders.
        // Leaving the bottom edge (y = 0) unseeded allows objects held against the lower torso/bottom of frame
        // to be filled as foreground while exterior room still floods freely from left, right, and top.
        for x in 0..<w {
            seedIfBackground((h - 1) * w + x)
        }
        for y in 0..<(h - 1) {
            seedIfBackground(y * w)
            seedIfBackground(y * w + (w - 1))
        }

        while head < tail {
            let idx = bfsQueue[head]
            head += 1
            let x = idx % w
            let y = idx / w

            if x > 0 { seedIfBackground(idx - 1) }
            if x + 1 < w { seedIfBackground(idx + 1) }
            if y > 0 { seedIfBackground(idx - w) }
            if y + 1 < h { seedIfBackground(idx + w) }
        }

        // Any background pixel NOT reachable from the frame border is enclosed inside the person.
        for i in 0..<count where !visited[i] && combinedMask[i] < fgThreshold {
            // Leave transparent only if we confidently learned this pixel as empty room and it still matches the room.
            if plateConf[i] >= minConfidence && !isNonRoom[i] {
                continue
            }
            combinedMask[i] = 0.95
        }
    }
}
