import AVFoundation
import AVKit
import MoobilityCore
import SwiftUI

/// Lossless keyframe-aligned trim editor for saved clips.
struct ClipTrimSheet: View {
    @ObservedObject var model: AppModel
    let clip: Clip
    @Environment(\.dismiss) private var dismiss

    @State private var player: AVPlayer?
    @State private var totalDuration: Double = 0
    @State private var startTime: Double = 0
    @State private var endTime: Double = 0
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var trimmedLength: Double { max(0, endTime - startTime) }
    private var canSave: Bool {
        !isSaving && totalDuration >= ReplayConstants.minLength && trimmedLength >= ReplayConstants.minLength
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Trim “\(clip.title)”").font(.headline)

            Group {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    Color.black
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            if totalDuration > 0 {
                VStack(spacing: 8) {
                    HStack {
                        Text("Start").frame(width: 42, alignment: .leading)
                        Slider(value: $startTime, in: 0...max(0, totalDuration - ReplayConstants.minLength)) { _ in
                            if endTime - startTime < ReplayConstants.minLength {
                                endTime = min(totalDuration, startTime + ReplayConstants.minLength)
                            }
                            seek(to: startTime)
                        }
                        Text(ClipTime.text(startTime)).monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                    HStack {
                        Text("End").frame(width: 42, alignment: .leading)
                        Slider(value: $endTime, in: min(ReplayConstants.minLength, totalDuration)...totalDuration) { _ in
                            if endTime - startTime < ReplayConstants.minLength {
                                startTime = max(0, endTime - ReplayConstants.minLength)
                            }
                            seek(to: endTime)
                        }
                        Text(ClipTime.text(endTime)).monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                    HStack {
                        Text("Selected length: \(ClipTime.text(trimmedLength))")
                            .font(.callout)
                            .foregroundStyle(trimmedLength >= ReplayConstants.minLength ? Color.secondary : Color.red)
                            .monospacedDigit()
                        Spacer()
                        Text("Snaps to nearest keyframe (~1 s), no re-encoding.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                Spacer()
                if isSaving {
                    ProgressView().controlSize(.small)
                }
                Button("Replace Original") { performTrim(replace: true) }
                    .disabled(!canSave)
                Button("Save as New") { performTrim(replace: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(16)
        .frame(width: 620)
        .task {
            let url = model.clipURL(clip)
            let asset = AVURLAsset(url: url)
            let seconds = (try? await asset.load(.duration))?.seconds ?? 0
            totalDuration = seconds.isFinite && seconds > 0 ? seconds : 0
            startTime = 0
            endTime = totalDuration
            player = AVPlayer(url: url)
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    private func seek(to seconds: Double) {
        player?.pause()
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func performTrim(replace: Bool) {
        isSaving = true
        errorMessage = nil
        player?.pause()
        let start = startTime
        let end = endTime
        Task {
            do {
                _ = try await model.clipsController.trim(clip, start: start, end: end, replace: replace)
                dismiss()
            } catch let error as ClipReadError {
                errorMessage = error == .tooShort ? "Trimmed clip must be at least 3 seconds" : "Couldn't trim the clip"
                isSaving = false
            } catch {
                errorMessage = "Couldn't trim the clip"
                isSaving = false
            }
        }
    }
}
