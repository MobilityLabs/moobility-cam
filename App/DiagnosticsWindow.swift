import AppKit
import SwiftUI

/// Live telemetry & state-machine inspector for troubleshooting camera, segmentation, and extension health.
struct DiagnosticsWindow: View {
    @ObservedObject var model: AppModel
    @State private var snapshot: DiagnosticsSnapshot?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let s = snapshot {
                Form {
                    Section("Virtual Camera Extension") {
                        row("Status", s.extensionStatus)
                        row("Version", s.extensionVersion)
                        row("Connected apps", "\(s.clientCount)")
                    }
                    Section("State Machines") {
                        row("Capture lifecycle", s.captureState)
                        row("Replay machine", s.replayState)
                        row("Output mode", s.modeTitle)
                    }
                    Section("Video Pipeline") {
                        row("Active webcam", s.stats.activeDeviceName ?? "Off")
                        row("Source resolution", s.stats.sourceWidth > 0 ? "\(s.stats.sourceWidth) × \(s.stats.sourceHeight)" : "—")
                        row("Output frame rate", s.stats.fps > 0 ? String(format: "%.1f fps", s.stats.fps) : "—")
                        row("Cutout quality", s.qualityTitle)
                        row("Segmentation time", s.stats.segmentationMs > 0 ? String(format: "%.1f ms / frame", s.stats.segmentationMs) : "—")
                        row("Mirrored", s.mirrored ? "Yes" : "No")
                    }
                    Section("Recent Video Buffer") {
                        row("Codec", s.stats.heldBytes > 0 ? (s.stats.usesHEVC ? "HEVC (Hardware)" : "H.264") : "Idle")
                        row("Buffered duration", String(format: "%.1f s", s.stats.heldSeconds))
                        row("Memory usage", ByteCountFormatter.string(fromByteCount: Int64(s.stats.heldBytes), countStyle: .memory))
                    }
                }
                .formStyle(.grouped)
            }

            HStack {
                Spacer()
                Button(copied ? "Copied!" : "Copy Diagnostics") { copyReport() }
                    .disabled(snapshot == nil)
            }
            .padding([.horizontal, .bottom], 14)
        }
        .frame(minWidth: 440, minHeight: 400)
        .task {
            while !Task.isCancelled {
                snapshot = model.diagnosticsSnapshot()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit().textSelection(.enabled)
        }
    }

    private func copyReport() {
        guard let s = snapshot else { return }
        let mem = ByteCountFormatter.string(fromByteCount: Int64(s.stats.heldBytes), countStyle: .memory)
        let text = """
        Moobility Cam Diagnostics
        Extension: \(s.extensionStatus) (\(s.extensionVersion))
        Clients: \(s.clientCount)
        Capture: \(s.captureState)
        Replay: \(s.replayState)
        Mode: \(s.modeTitle) | Quality: \(s.qualityTitle) | Mirrored: \(s.mirrored)
        Webcam: \(s.stats.activeDeviceName ?? "Off") (\(s.stats.sourceWidth)x\(s.stats.sourceHeight))
        FPS: \(String(format: "%.1f", s.stats.fps)) | Segmentation: \(String(format: "%.1f ms", s.stats.segmentationMs))
        Recent buffer: \(String(format: "%.1f s", s.stats.heldSeconds)) (\(mem), \(s.stats.usesHEVC ? "HEVC" : "H.264"))
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
    }
}
