import AppKit
@preconcurrency import AVFoundation
import Foundation
import MoobilityCore
import os

/// Cached clips list, thumbnail/duration cache, and folder watcher for `~/Movies/Moobility Cam`.
@MainActor final class ClipLibraryController: ObservableObject {
    struct Details: Sendable {
        let duration: Double?
        let thumbnail: CGImage?
    }

    @Published private(set) var clips: [Clip] = []

    let store: ClipStore
    private var cache: [String: Details] = [:]
    private var folderWatcher: DispatchSourceFileSystemObject?
    private var rescanPending = false
    private let log = Logger(subsystem: "com.mobilitylabs.MoobilityCam", category: "Clips")

    init(store: ClipStore = ClipStore()) {
        self.store = store
    }

    func start() {
        store.removeLeftoverParts()
        refresh()
    }

    func url(of clip: Clip) -> URL {
        store.url(of: clip.file)
    }

    func cacheKey(for clip: Clip) -> String {
        "\(clip.file)|\(clip.modified.timeIntervalSince1970)"
    }

    func refresh() {
        let listed = store.list()
        if listed != clips {
            clips = listed
        }
        let validKeys = Set(listed.map(cacheKey(for:)))
        cache = cache.filter { validKeys.contains($0.key) }
        armFolderWatcher()
    }

    func details(for clip: Clip) async -> Details {
        let key = cacheKey(for: clip)
        if let existing = cache[key] { return existing }
        let fileURL = store.url(of: clip.file)
        let loaded: Details = await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: fileURL)
            let duration = (try? await asset.load(.duration))?.seconds
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 180)
            let cgImage = try? await generator.image(at: .zero).image
            return Details(duration: duration, thumbnail: cgImage)
        }.value
        cache[key] = loaded
        return loaded
    }

    /// Losslessly trims `clip` to `[start, end]`, saving either as a new clip or replacing `clip` atomically.
    func trim(_ clip: Clip, start: Double, end: Double, replace: Bool) async throws -> String {
        let sourceURL = store.url(of: clip.file)
        let base = replace ? clip.title : "\(clip.title) (trimmed)"
        let part = try store.newPartURL(base: base)
        do {
            _ = try await ClipFile.trim(from: sourceURL, to: part, startSeconds: start, endSeconds: end)
            let resultFile: String
            if replace {
                let backup = store.folder.appendingPathComponent(".\(clip.file).bak-\(UUID().uuidString)")
                try FileManager.default.moveItem(at: sourceURL, to: backup)
                do {
                    try FileManager.default.moveItem(at: part, to: sourceURL)
                    try? FileManager.default.removeItem(at: backup)
                } catch {
                    try? FileManager.default.moveItem(at: backup, to: sourceURL)
                    throw error
                }
                resultFile = clip.file
            } else {
                resultFile = try store.publish(part: part, base: base)
            }
            refresh()
            return resultFile
        } catch {
            try? FileManager.default.removeItem(at: part)
            throw error
        }
    }

    private func armFolderWatcher() {
        guard folderWatcher == nil else { return }
        let fd = open(store.folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !source.data.isDisjoint(with: [.rename, .delete]) {
                    source.cancel()
                    self.folderWatcher = nil
                }
                self.scheduleRescan()
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        folderWatcher = source
    }

    private func scheduleRescan() {
        guard !rescanPending else { return }
        rescanPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated {
                self?.rescanPending = false
                self?.refresh()
            }
        }
    }
}
