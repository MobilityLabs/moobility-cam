import AppKit
import AVFoundation
import MoobilityCore
import SwiftUI

/// Full control & settings window opened when reopening Moobility Cam from Spotlight/Applications
/// or choosing Settings… from the menu bar. Gives access to every control even when the menu bar is full.
struct SettingsWindow: View {
    @ObservedObject var model: AppModel
    @ObservedObject var background: BackgroundController

    private var selectedOverrideID: Binding<String> {
        Binding(
            get: { background.isOverridden ? background.current.id : "" },
            set: { background.override($0.isEmpty ? nil : $0) }
        )
    }

    private var selectedSourceBinding: Binding<String> {
        Binding(
            get: { model.selectedSourceID ?? "" },
            set: { id in
                if id.isEmpty {
                    model.selectSource(nil)
                } else if let device = model.availableSources.first(where: { $0.uniqueID == id }) {
                    model.selectSource(device)
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            if let status = model.statusLine {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(status)
                        .font(.callout)
                    Spacer()
                    if let url = model.statusURL {
                        Button("Open Settings") { NSWorkspace.shared.open(url) }
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.orange.opacity(0.12))
                Divider()
            }

            Form {
                Section("Camera") {
                    Picker("Mode", selection: $model.mode) {
                        ForEach(CameraMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }

                    Picker("Source camera", selection: selectedSourceBinding) {
                        Text("Automatic").tag("")
                        ForEach(model.availableSources, id: \.uniqueID) { device in
                            Text(device.localizedName).tag(device.uniqueID)
                        }
                    }

                    Picker("Cutout quality", selection: $model.segmentationQuality) {
                        ForEach(SegmentationQuality.allCases, id: \.self) { quality in
                            Text(quality.title).tag(quality)
                        }
                    }

                    Toggle("Mirror camera", isOn: $model.mirrorCamera)

                    Toggle("Keep held objects", isOn: $model.keepHeldObjects)

                    if model.keepHeldObjects {
                        HStack {
                            Text("Room memory")
                            Spacer()
                            Button("Re-learn empty room") { model.resetRoomMemory() }
                        }
                    }

                    HStack {
                        Text("Live preview")
                        Spacer()
                        Button("Open Preview…") { model.showPreview() }
                    }
                }

                Section("Background") {
                    HStack {
                        Text("Showing now")
                        Spacer()
                        Text("\(background.current.title)\(background.isOverridden ? " (override)" : "")")
                            .foregroundStyle(.secondary)
                    }

                    Picker("Override today", selection: selectedOverrideID) {
                        Text("Use schedule").tag("")
                        if !background.library.photos.isEmpty {
                            Divider()
                            ForEach(background.library.photos, id: \.file) { photo in
                                Text(photo.title).tag(Candidate.photo(photo).id)
                            }
                        }
                        Divider()
                        ForEach(Season.allCases, id: \.self) { season in
                            Text(season.title).tag(Candidate.season(season).id)
                        }
                    }

                    HStack {
                        Text("Photos & schedule")
                        Spacer()
                        Button("Manage Backgrounds…") { model.showBackgrounds() }
                    }
                }

                Section("Replay & Clips") {
                    if case .playing(let target) = model.replay.state {
                        HStack {
                            Label("Replaying: \(target.title)", systemImage: "repeat.circle.fill")
                                .foregroundStyle(.orange)
                            Spacer()
                            if case .last = target {
                                Button(model.keptCurrentReplay ? "Kept" : "Keep clip") { model.keepReplay() }
                                    .disabled(model.keptCurrentReplay)
                            }
                            Button("Go live") { model.goLive() }
                                .buttonStyle(.borderedProminent)
                        }
                    } else if case .loading = model.replay.state {
                        HStack {
                            Text("Loading replay…").foregroundStyle(.secondary)
                            Spacer()
                            Button("Go live") { model.goLive() }
                        }
                    } else {
                        HStack {
                            Text("Quick replay")
                            Spacer()
                            Menu(model.replayTarget.title) {
                                ForEach(ReplayTarget.presets, id: \.self) { target in
                                    Button(target.title) { model.play(target) }
                                }
                                if !model.clips.isEmpty {
                                    Divider()
                                    ForEach(model.clips, id: \.file) { clip in
                                        Button(clip.title) { model.play(.clip(file: clip.file)) }
                                    }
                                }
                            }
                            .fixedSize()
                            Button("Play") { model.play(model.replayTarget) }
                        }
                    }

                    Toggle("Hold recent video for replay", isOn: $model.holdRecent)
                    Toggle("Show floating replay indicator", isOn: $model.showReplayHUD)

                    HStack {
                        Text("Replay hotkey")
                        Spacer()
                        HotKeyRecorder(display: model.hotKeyCombo.display) { model.setHotKey($0) }
                    }

                    HStack {
                        Text("Background-only hotkey")
                        Spacer()
                        if model.backgroundHotKeyCombo != nil {
                            Button("Clear") { model.setBackgroundHotKey(nil) }
                                .buttonStyle(.link)
                        }
                        HotKeyRecorder(display: model.backgroundHotKeyCombo?.display ?? "Not set") {
                            model.setBackgroundHotKey($0)
                        }
                    }

                    HStack {
                        Text("Saved clips")
                        Spacer()
                        Button("Manage Clips…") { model.showClips() }
                    }
                }

                Section("App") {
                    Toggle("Launch at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))

                    HStack {
                        Button("Setup…") { model.showSetup() }
                        Button("Diagnostics…") { model.showDiagnostics() }
                        Button("Check for Updates…") { model.updater.checkForUpdates() }
                            .disabled(!model.updater.isRunning)
                        Spacer()
                        Button("Quit Moobility Cam", role: .destructive) {
                            NSApplication.shared.terminate(nil)
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(minWidth: 500, minHeight: 540)
    }
}
