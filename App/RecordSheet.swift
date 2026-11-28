import AVFoundation
import MoobilityCore
import SwiftUI

/// Mirrored raw preview, a 3 s countdown, and recording up to 5 minutes. What a call sees doesn't change.
struct RecordSheet: View {
    @ObservedObject var recording: RecordingController

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                CameraPreview(session: recording.captureSession)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .background(Color.black)
                if let count = recording.countdown {
                    Text("\(count)")
                        .font(.system(size: 96, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .shadow(radius: 8)
                }
                if let problem = recording.problemText {
                    Text(problem)
                        .font(.title3)
                        .foregroundStyle(.white)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))

            HStack {
                if recording.isSaving {
                    ProgressView().controlSize(.small)
                    Text("Saving clip…").foregroundStyle(.secondary)
                } else if recording.isRecording {
                    Label(ClipTime.text(recording.elapsed.rounded(.down)), systemImage: "record.circle")
                        .foregroundStyle(.red)
                        .monospacedDigit()
                    Text("of 5:00").foregroundStyle(.secondary)
                } else {
                    Text(recording.message ?? "Clips stay on this Mac.").foregroundStyle(.secondary)
                }
                Spacer()
                Button(recording.isRecording ? "Done" : "Close") { recording.close() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(recording.isSaving)
                if !recording.isRecording {
                    Button("Start") { recording.beginCountdown() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!recording.canStartCountdown || recording.isSaving)
                } else {
                    Button("Stop") { recording.stopRecording() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16)
        .frame(width: 640)
    }
}

private struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        if let connection = layer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
