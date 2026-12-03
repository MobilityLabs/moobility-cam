import AppKit
@preconcurrency import CoreVideo
@preconcurrency import IOSurface
import MoobilityCore
import SwiftUI

/// Live composited preview of what call apps see (works even with no call app connected).
struct PreviewWindow: View {
    @ObservedObject var model: AppModel
    @StateObject private var surface = PreviewSurfaceController()

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                IOSurfacePreviewView(controller: surface)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .background(Color.black)
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.isReplaying ? Color.orange : Color.green)
                        .frame(width: 7, height: 7)
                    Text(model.isReplaying ? "Replaying" : model.mode.title)
                        .font(.caption.weight(.medium))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(14)

            Divider()

            VStack(spacing: 8) {
                HStack(spacing: 14) {
                    Picker("Mode", selection: $model.mode) {
                        ForEach(CameraMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .frame(maxWidth: 250)

                    Picker("Cutout", selection: $model.segmentationQuality) {
                        ForEach(SegmentationQuality.allCases, id: \.self) { q in
                            Text(q.title).tag(q)
                        }
                    }
                    .frame(maxWidth: 230)

                    Spacer()
                }

                HStack(spacing: 16) {
                    Toggle("Mirror", isOn: $model.mirrorCamera)
                    Toggle("Keep held objects", isOn: $model.keepHeldObjects)
                    Spacer()
                    if model.keepHeldObjects {
                        Button("Re-learn empty room") { model.resetRoomMemory() }
                            .controlSize(.small)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(minWidth: 640, minHeight: 420)
        .onAppear {
            let receiver = surface
            model.setPreviewOpen(true) { buffer in
                receiver.present(buffer)
            }
        }
        .onDisappear {
            model.setPreviewOpen(false)
        }
    }
}

/// Zero-copy IOSurface presenter for 30 fps `CVPixelBuffer` frames.
private final class PreviewSurfaceController: ObservableObject, @unchecked Sendable {
    private let lock = NSLock()
    private weak var layer: CALayer?

    func attach(_ layer: CALayer) {
        lock.lock()
        self.layer = layer
        lock.unlock()
    }

    func present(_ buffer: CVPixelBuffer) {
        guard let ioSurface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let target = self.layer
            self.lock.unlock()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            target?.contents = ioSurface
            CATransaction.commit()
        }
    }
}

private struct IOSurfacePreviewView: NSViewRepresentable {
    let controller: PreviewSurfaceController

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = CALayer()
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        view.layer = layer
        view.wantsLayer = true
        controller.attach(layer)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
