import CoreImage
import CoreVideo
import Foundation
import Testing
@testable import MoobilityCore

private func makeRGBA(width: Int, height: Int, fill: (Int, Int) -> (UInt8, UInt8, UInt8)) -> [UInt8] {
    var out = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let (r, g, b) = fill(x, y)
            let i = (y * width + x) * 4
            out[i] = r; out[i + 1] = g; out[i + 2] = b; out[i + 3] = 255
        }
    }
    return out
}

private func makeMask(width: Int, height: Int, fill: (Int, Int) -> UInt8) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: width * height)
    for y in 0..<height {
        for x in 0..<width {
            out[y * width + x] = fill(x, y)
        }
    }
    return out
}

private func solidCI(_ color: CIColor, _ w: CGFloat, _ h: CGFloat) -> CIImage {
    CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
}

private func makeBuffer(_ w: Int = 1280, _ h: Int = 720) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
    return pb!
}

private func pixel(_ pb: CVPixelBuffer, _ x: Int, _ y: Int) -> (Int, Int, Int) {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let row = CVPixelBufferGetBaseAddress(pb)!.advanced(by: y * CVPixelBufferGetBytesPerRow(pb))
    let p = row.assumingMemoryBound(to: UInt8.self).advanced(by: x * 4)
    return (Int(p[2]), Int(p[1]), Int(p[0]))  // BGRA -> RGB
}

@Suite struct MaskStabilizerTests {
    @Test func staticPixelFlickerIsHeavilyDamped() {
        let w = 32, h = 18
        let stab = MaskStabilizer(width: w, height: h)
        let cam = makeRGBA(width: w, height: h) { _, _ in (120, 120, 120) }
        // Frame 1: solid person pixel (220).
        let base = makeMask(width: w, height: h) { x, y in (x >= 10 && x < 22 && y >= 4) ? 220 : 0 }
        let f1 = stab.processFrame(rawMask: base, cameraRGBA: cam, keepHeldObjects: false)
        let idx = 10 * w + 16
        #expect(f1[idx] == 220)

        // Frame 2: camera didn't move at all, but Vision flickered down to 140 (-80).
        var flickered = base
        flickered[idx] = 140
        let f2 = stab.processFrame(rawMask: flickered, cameraRGBA: cam, keepHeldObjects: false)
        // Motion-adaptive EMA on a static pixel moves only ~22% (~18 units), not 80!
        #expect(f2[idx] >= 195, "expected static flicker to be damped, got \(f2[idx])")
    }

    @Test func movingPixelsTrackImmediatelyWithoutGhosting() {
        let w = 32, h = 18
        let stab = MaskStabilizer(width: w, height: h)
        // Frame 1: person on left half (dark), wall on right half (bright).
        let cam1 = makeRGBA(width: w, height: h) { x, _ in x < 16 ? (30, 30, 30) : (220, 220, 220) }
        let mask1 = makeMask(width: w, height: h) { x, _ in x < 16 ? 255 : 0 }
        _ = stab.processFrame(rawMask: mask1, cameraRGBA: cam1, keepHeldObjects: false)

        // Frame 2: person moves arm into right half (camera changes dramatically 220 -> 30).
        let cam2 = makeRGBA(width: w, height: h) { x, _ in x < 24 ? (30, 30, 30) : (220, 220, 220) }
        let mask2 = makeMask(width: w, height: h) { x, _ in x < 24 ? 255 : 0 }
        let out = stab.processFrame(rawMask: mask2, cameraRGBA: cam2, keepHeldObjects: false)
        // Moving pixels should jump > 90% of the way on frame 2 (no trailing ghost).
        #expect(out[9 * w + 20] >= 235, "expected fast motion tracking, got \(out[9 * w + 20])")
    }

    @Test func enclosedHoleFromHeldObjectIsFilledOnFrameOne() {
        let w = 32, h = 18
        let stab = MaskStabilizer(width: w, height: h)
        let cam = makeRGBA(width: w, height: h) { _, _ in (150, 100, 80) }
        // Person occupies x 6..26, y 3..15, with a mug-shaped hole at x 12..20, y 7..12.
        let mask = makeMask(width: w, height: h) { x, y in
            let inPerson = x >= 6 && x < 26 && y >= 3 && y < 15
            let inMugHole = x >= 12 && x < 20 && y >= 7 && y < 12
            return (inPerson && !inMugHole) ? 255 : 0
        }
        let out = stab.processFrame(rawMask: mask, cameraRGBA: cam, keepHeldObjects: true)
        #expect(out[9 * w + 16] >= 230, "interior mug hole should be filled, got \(out[9 * w + 16])")
        #expect(out[1 * w + 1] == 0, "exterior background must remain 0")
    }

    @Test func lowerChestHeldObjectTouchingBottomEdgeIsFilled() {
        let w = 32, h = 18
        let stab = MaskStabilizer(width: w, height: h)
        let cam = makeRGBA(width: w, height: h) { _, _ in (120, 90, 70) }
        // In Core Image bottom-up coordinates, y=0 is the bottom edge of the webcam frame.
        // Torso spans x 6..26, y 0..14; held tablet/book punches a hole at x 12..20, y 0..8 touching the bottom edge.
        let mask = makeMask(width: w, height: h) { x, y in
            let inPerson = x >= 6 && x < 26 && y < 14
            let inHeldObject = x >= 12 && x < 20 && y < 8
            return (inPerson && !inHeldObject) ? 255 : 0
        }
        let out = stab.processFrame(rawMask: mask, cameraRGBA: cam, keepHeldObjects: true)
        #expect(out[4 * w + 16] >= 230, "lower-chest object touching bottom edge should be filled, got \(out[4 * w + 16])")
        #expect(out[4 * w + 2] == 0, "room to left of torso must remain 0")
    }

    @Test func roomPlateRescuesHeldObjectToTheSideAndRejectsShadowsAndDisconnectedBlobs() {
        let w = 40, h = 24
        let stab = MaskStabilizer(width: w, height: h)
        let wall: (UInt8, UInt8, UInt8) = (200, 200, 200)
        let personColor: (UInt8, UInt8, UInt8) = (40, 60, 140)
        let mugColor: (UInt8, UInt8, UInt8) = (200, 40, 40)       // bright red mug
        let shadowColor: (UInt8, UInt8, UInt8) = (155, 155, 155)  // gentle proportional shadow on wall

        let baseCam = makeRGBA(width: w, height: h) { x, y in
            (x >= 14 && x < 26 && y >= 6) ? personColor : wall
        }
        let baseMask = makeMask(width: w, height: h) { x, y in
            (x >= 14 && x < 26 && y >= 6) ? 255 : 0
        }

        // Warm up the adaptive room plate for 20 frames.
        for _ in 0..<20 {
            _ = stab.processFrame(rawMask: baseMask, cameraRGBA: baseCam, keepHeldObjects: true)
        }

        // Now hold a red mug directly touching the right side of the person (x 26..31, y 10..16),
        // cast a soft shadow touching the left side (x 10..14, y 10..16),
        // and put a disconnected bright object across the room (x 2..5, y 2..5).
        let heldCam = makeRGBA(width: w, height: h) { x, y in
            if x >= 14 && x < 26 && y >= 6 { return personColor }
            if x >= 26 && x < 31 && y >= 10 && y < 16 { return mugColor }
            if x >= 10 && x < 14 && y >= 10 && y < 16 { return shadowColor }
            if x >= 2 && x < 5 && y >= 2 && y < 5 { return mugColor }
            return wall
        }
        // Vision still only masks the person, not the mug.
        let out = stab.processFrame(rawMask: baseMask, cameraRGBA: heldCam, keepHeldObjects: true)
        #expect(out[12 * w + 28] >= 180, "connected red mug should be rescued, got \(out[12 * w + 28])")
        #expect(out[12 * w + 12] <= 20, "gentle shadow on wall must be suppressed, got \(out[12 * w + 12])")
        #expect(out[3 * w + 3] == 0, "disconnected object across room must stay background, got \(out[3 * w + 3])")
    }

    @Test func cameraMoveAutomaticallyResetsRoomPlateWithoutLeakingBackground() {
        let w = 40, h = 24
        let stab = MaskStabilizer(width: w, height: h)
        let baseCam = makeRGBA(width: w, height: h) { x, y in
            (x >= 14 && x < 26 && y >= 8) ? (40, 60, 140) : (200, 200, 200)
        }
        let baseMask = makeMask(width: w, height: h) { x, y in
            (x >= 14 && x < 26 && y >= 8) ? 255 : 0
        }
        for _ in 0..<20 {
            _ = stab.processFrame(rawMask: baseMask, cameraRGBA: baseCam, keepHeldObjects: true)
        }

        // Camera suddenly shifts to a totally different dark room background everywhere.
        let movedCam = makeRGBA(width: w, height: h) { x, y in
            (x >= 14 && x < 26 && y >= 8) ? (40, 60, 140) : (40, 90, 50)
        }
        let out = stab.processFrame(rawMask: baseMask, cameraRGBA: movedCam, keepHeldObjects: true)
        // Background next to person must NOT leak into foreground.
        #expect(out[12 * w + 28] == 0, "room shift must reset plate instead of leaking, got \(out[12 * w + 28])")
    }

    /// Empirically verifies CoreImage bitmap orientation (not vertically flipped) and L8 luminance scaling.
    @Test func coreImageStabilizePreservesVerticalOrientationAndLuminance() {
        let compositor = Compositor()
        let stabilizer = MaskStabilizer()
        let red = CIColor(red: 1, green: 0, blue: 0)
        let blue = CIColor(red: 0, green: 0, blue: 1)
        let white = CIColor(red: 1, green: 1, blue: 1)
        let black = CIColor(red: 0, green: 0, blue: 0)

        compositor.setBackground(solidCI(blue, 1280, 720))
        // In CoreImage coordinates, y=360..720 is the TOP half of the image (rendered to top rows y=0..359 of CVPixelBuffer).
        let topWhite = solidCI(white, 1280, 360).transformed(by: CGAffineTransform(translationX: 0, y: 360))
        let mask = topWhite.composited(over: solidCI(black, 1280, 720))
        let camera = solidCI(red, 1280, 720)

        let stabilized = stabilizer.stabilize(
            rawMask: mask,
            cameraExtent: camera.extent,
            aspectFilledCamera: camera,
            context: compositor.context,
            keepHeldObjects: true
        )
        let out = compositor.composite(camera: camera, mask: stabilized)
        let pb = makeBuffer()
        compositor.render(out, into: pb)

        let topPixel = pixel(pb, 640, 180)     // top half (person -> red)
        let bottomPixel = pixel(pb, 640, 540)  // bottom half (background -> blue)
        #expect(topPixel.0 > 220 && topPixel.2 < 30, "top half should be red person, got \(topPixel)")
        #expect(bottomPixel.2 > 220 && bottomPixel.0 < 30, "bottom half should be blue background, got \(bottomPixel)")
    }

    @Test func smallDisconnectedFalsePositiveIslandsAreRemovedWhileSecondPersonStays() {
        let w = 40, h = 24  // 960 pixels; 12% = 115 pixels
        let stab = MaskStabilizer(width: w, height: h)
        let cam = makeRGBA(width: w, height: h) { _, _ in (120, 120, 120) }

        // Primary person on left (~240 px = 25%), plus two small false-positive islands on far right (~20 px & ~12 px).
        let maskWithClutter = makeMask(width: w, height: h) { x, y in
            let primary = x >= 2 && x < 17 && y < 16         // 15*16 = 240 px
            let islandA = x >= 35 && x < 40 && y < 4         // 20 px (~2%)
            let islandB = x >= 36 && x < 40 && y >= 7 && y < 10  // 12 px (~1.2%)
            return (primary || islandA || islandB) ? 255 : 0
        }
        let cleaned = stab.processFrame(rawMask: maskWithClutter, cameraRGBA: cam, keepHeldObjects: true)
        #expect(cleaned[8 * w + 8] == 255, "primary person must stay")
        #expect(cleaned[2 * w + 37] == 0, "small corner false-positive island must be removed, got \(cleaned[2 * w + 37])")
        #expect(cleaned[8 * w + 38] == 0, "small side false-positive island must be removed, got \(cleaned[8 * w + 38])")

        // A genuine second large person (~140 px = 14.5% of frame) should still be preserved.
        let stab2 = MaskStabilizer(width: w, height: h)
        let twoPeople = makeMask(width: w, height: h) { x, y in
            let personA = x >= 2 && x < 16 && y < 16         // 224 px
            let personB = x >= 24 && x < 34 && y < 14        // 140 px (> 12%)
            return (personA || personB) ? 255 : 0
        }
        let both = stab2.processFrame(rawMask: twoPeople, cameraRGBA: cam, keepHeldObjects: true)
        #expect(both[8 * w + 8] == 255)
        #expect(both[6 * w + 28] == 255, "large second person should be preserved")
    }
}
