import CoreGraphics
import CoreImage
import CoreVideo
import Foundation

/// Puts the masked person from a camera frame over a background, at the fixed output size.
public final class Compositor: @unchecked Sendable {
    public static let outputSize = CGSize(width: 1280, height: 720)
    // Guided upsampling: how far it looks, and how different in brightness two pixels can be and still count as one surface.
    static let maskSpatialSigma: Double = 3
    static let maskLumaSigma: Double = 0.15
    // Mask values at or below `maskFloor` become background, at or above `maskCeiling` person.
    // Slightly gentler ramp now that MaskStabilizer removes temporal jitter before upsampling.
    static let maskFloor: Double = 0.28
    static let maskCeiling: Double = 0.82
    public static let defaultBlurRadius: Double = 16

    public let context: CIContext
    private let lock = NSLock()
    private var background: CIImage?
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    public init(context: CIContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])) {
        self.context = context
    }

    /// Scales `image` to cover `size` without distortion, centre-crops, and moves the result to the origin.
    public static func aspectFill(_ image: CIImage, to size: CGSize) -> CIImage {
        let e = image.extent
        let scale = max(size.width / e.width, size.height / e.height)
        let tx = (size.width - e.width * scale) / 2
        let ty = (size.height - e.height * scale) / 2
        let t = CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: tx, y: ty))
        return image.transformed(by: t).cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Horizontally flips an image sitting at `(0, 0, size.width, size.height)`.
    public static func mirrored(_ image: CIImage, size: CGSize) -> CIImage {
        image.transformed(by: CGAffineTransform(scaleX: -1, y: 1)
            .concatenating(CGAffineTransform(translationX: size.width, y: 0)))
            .cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Pre-bakes the aspect-filled background at `outputSize` so live compositing doesn't resample a large bitmap every frame.
    public func setBackground(_ image: CIImage) {
        let filled = Self.aspectFill(image, to: Self.outputSize)
        let baked: CIImage
        if let cg = context.createCGImage(filled, from: CGRect(origin: .zero, size: Self.outputSize),
                                          format: .RGBA8, colorSpace: sRGB) {
            baked = CIImage(cgImage: cg)
        } else {
            baked = filled
        }
        lock.lock(); background = baked; lock.unlock()
    }

    /// The aspect-filled background, or opaque black at the output size when none is set.
    public func backgroundFrame() -> CIImage {
        lock.lock(); let bg = background; lock.unlock()
        return bg ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0))
            .cropped(to: CGRect(origin: .zero, size: Self.outputSize))
    }

    /// The camera alone, aspect-filled to the output size.
    public func plain(camera: CIImage, mirror: Bool = false) -> CIImage {
        let filled = Self.aspectFill(camera, to: Self.outputSize)
        return mirror ? Self.mirrored(filled, size: Self.outputSize) : filled
    }

    /// `mask` is a full-frame person mask at any resolution (white = person). `nil` returns the
    /// background alone (black when none is set): the raw camera is never returned. With a mask
    /// but no background, the person is blended over opaque black.
    public func composite(camera: CIImage, mask: CIImage?, mirror: Bool = false) -> CIImage {
        guard let mask else { return backgroundFrame() }
        let size = Self.outputSize
        let bg = backgroundFrame()
        let (cam, softMask) = Self.preparedPerson(camera: camera, mask: mask, size: size, mirror: mirror)

        return cam.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: bg,
            kCIInputMaskImageKey: softMask,
        ]).cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Keeps the person sharp over a blurred version of the camera frame. With a nil mask, returns the
    /// fully blurred camera so the unblurred room behind the person is never shown.
    public func blurred(camera: CIImage, mask: CIImage?, radius: Double = Compositor.defaultBlurRadius, mirror: Bool = false) -> CIImage {
        let size = Self.outputSize
        let bounds = CGRect(origin: .zero, size: size)
        let baseCam = plain(camera: camera, mirror: mirror)
        let blurredBg = baseCam
            .clampedToExtent()
            .applyingGaussianBlur(sigma: radius)
            .cropped(to: bounds)
        guard let mask else { return blurredBg }
        let (cam, softMask) = Self.preparedPerson(camera: camera, mask: mask, size: size, mirror: mirror)
        return cam.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: blurredBg,
            kCIInputMaskImageKey: softMask,
        ]).cropped(to: bounds)
    }

    /// Aspect-fills `camera` to `size` first and crops `mask` to the matching field-of-view before guided upsampling,
    /// so `CIEdgePreserveUpsampleFilter` never runs above `outputSize` or on cropped-off margins.
    private static func preparedPerson(camera: CIImage, mask: CIImage, size: CGSize, mirror: Bool) -> (camera: CIImage, mask: CIImage) {
        var cam = aspectFill(camera, to: size)
        var alignedMask = cropMaskToMatchAspectFill(mask, cameraExtent: camera.extent, targetSize: size)
        if mirror {
            cam = mirrored(cam, size: size)
            alignedMask = mirrored(alignedMask, size: alignedMask.extent.size)
        }
        let softMask = refinedMask(alignedMask, guide: cam)
        return (cam, softMask)
    }

    static func cropMaskToMatchAspectFill(_ mask: CIImage, cameraExtent ce: CGRect, targetSize size: CGSize) -> CIImage {
        let me = mask.extent
        guard ce.width > 0, ce.height > 0, me.width > 0, me.height > 0 else {
            return aspectFill(mask, to: size)
        }
        let scale = max(size.width / ce.width, size.height / ce.height)
        let visibleW = size.width / scale
        let visibleH = size.height / scale
        let fracX = (ce.width - visibleW) / (2 * ce.width)
        let fracY = (ce.height - visibleH) / (2 * ce.height)
        let fracW = visibleW / ce.width
        let fracH = visibleH / ce.height

        let cropRect = CGRect(
            x: me.minX + fracX * me.width,
            y: me.minY + fracY * me.height,
            width: fracW * me.width,
            height: fracH * me.height
        )
        var cropped = mask.cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
        // Guided upsample expects the small image not to exceed the guide dimensions.
        if cropped.extent.width > size.width || cropped.extent.height > size.height {
            let down = min(size.width / cropped.extent.width, size.height / cropped.extent.height)
            cropped = cropped.transformed(by: CGAffineTransform(scaleX: down, y: down))
        }
        return cropped
    }

    /// `mask`, at `guide`'s size and position, with its edge moved onto the edges in `guide` and its faint rim removed.
    static func refinedMask(_ mask: CIImage, guide: CIImage) -> CIImage {
        let ge = guide.extent, me = mask.extent
        let upsampled = guide.transformed(by: CGAffineTransform(translationX: -ge.minX, y: -ge.minY))
            .applyingFilter("CIEdgePreserveUpsampleFilter", parameters: [
                "inputSmallImage": mask.transformed(by: CGAffineTransform(translationX: -me.minX, y: -me.minY)),
                "inputSpatialSigma": maskSpatialSigma,
                "inputLumaSigma": maskLumaSigma,
            ])
        let gain = CGFloat(1 / (maskCeiling - maskFloor))
        let offset = CGFloat(-maskFloor) * gain
        return upsampled
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
                "inputBiasVector": CIVector(x: offset, y: offset, z: offset, w: 0),
            ])
            .applyingFilter("CIColorClamp")
            .transformed(by: CGAffineTransform(translationX: ge.minX, y: ge.minY))
    }

    /// `from` dissolving into `to`: `from` at mix 0, `to` at mix 1.
    public func blend(from: CIImage, to: CIImage, mix: Double) -> CIImage {
        from.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: to,
            kCIInputTimeKey: mix,
        ]).cropped(to: CGRect(origin: .zero, size: Self.outputSize))
    }

    public func render(_ image: CIImage, into buffer: CVPixelBuffer) {
        context.render(image, to: buffer, bounds: CGRect(origin: .zero, size: Self.outputSize), colorSpace: sRGB)
    }
}
