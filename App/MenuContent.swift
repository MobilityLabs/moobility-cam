import AVFoundation
import MoobilityCore
import SwiftUI

struct MenuContent: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Text("Now: \(model.background.current.title)\(model.background.isOverridden ? " (override)" : "")")

        Button("Settings…") { model.showSettings() }
            .keyboardShortcut(",")
        Button("Preview…") { model.showPreview() }
        Button("Backgrounds…") { model.showBackgrounds() }

        Menu("Override background") {
            Button("Use schedule") { model.background.override(nil) }
            Divider()
            ForEach(model.background.library.photos, id: \.file) { photo in
                overrideButton(.photo(photo))
            }
            Divider()
            ForEach(Season.allCases, id: \.self) { season in
                overrideButton(.season(season))
            }
        }

        Divider()
        if case .playing(let target) = model.replay.state {
            Text("Replaying: \(target.title)")
            Button("Go live") { model.goLive() }
            if case .last = target {
                Button(model.keptCurrentReplay ? "Kept" : "Keep this clip") { model.keepReplay() }
                    .disabled(model.keptCurrentReplay)
            }
        } else if case .loading = model.replay.state {
            Text("Loading replay…")
            Button("Go live") { model.goLive() }
        }
        Menu("Replay") {
            ForEach(ReplayTarget.presets, id: \.self) { target in
                Button(checked(model.replayTarget == target, target.title)) { model.play(target) }
            }
            let clips = model.clips
            if !clips.isEmpty {
                Divider()
                ForEach(clips, id: \.file) { clip in
                    let target = ReplayTarget.clip(file: clip.file)
                    Button(checked(model.replayTarget == target, clip.title)) { model.play(target) }
                }
            }
        }
        Button("Clips…") { model.showClips() }
        Toggle("Hold recent video for replay", isOn: $model.holdRecent)
        Toggle("Show replay indicator", isOn: $model.showReplayHUD)

        Divider()
        ForEach(CameraMode.allCases, id: \.self) { mode in
            Button(checked(model.mode == mode, mode.title)) { model.mode = mode }
        }
        Toggle("Mirror camera", isOn: $model.mirrorCamera)
        Toggle("Keep held objects", isOn: $model.keepHeldObjects)

        Menu("Cutout quality") {
            ForEach(SegmentationQuality.allCases, id: \.self) { quality in
                Button(checked(model.segmentationQuality == quality, quality.title)) {
                    model.segmentationQuality = quality
                }
            }
        }

        Menu("Source camera") {
            Button(checked(model.selectedSourceID == nil, "Automatic")) { model.selectSource(nil) }
            Divider()
            ForEach(model.availableSources, id: \.uniqueID) { device in
                Button(checked(model.selectedSourceID == device.uniqueID, device.localizedName)) {
                    model.selectSource(device)
                }
            }
        }

        if let status = model.statusLine {
            Divider()
            Button("⚠︎ \(status)") {
                if let url = model.statusURL { NSWorkspace.shared.open(url) }
            }
            .disabled(model.statusURL == nil)
        }

        Divider()
        Button("Setup…") { model.showSetup() }
        Button("Diagnostics…") { model.showDiagnostics() }
        Button("Check for Updates…") { model.updater.checkForUpdates() }
            .disabled(!model.updater.isRunning)
        Toggle("Launch at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
        Button("Quit Moobility Cam") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func overrideButton(_ candidate: Candidate) -> some View {
        Button(checked(model.background.current == candidate, candidate.title)) {
            model.background.override(candidate.id)
        }
    }

    private func checked(_ on: Bool, _ title: String) -> String { on ? "✓ \(title)" : "    \(title)" }
}
