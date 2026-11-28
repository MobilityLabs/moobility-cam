import AppKit
import SwiftUI

/// Small floating non-activating HUD pill shown while a replay loop is active,
/// so you can't forget you're looped when your menu bar is hidden or cluttered.
@MainActor final class ReplayHUDController {
    private var panel: NSPanel?
    private var model = ReplayHUDModel()
    var onGoLive: (() -> Void)?

    func update(visible: Bool, title: String?) {
        guard visible, let title else {
            panel?.orderOut(nil)
            return
        }
        model.title = title
        ensurePanel()
        positionTopRight()
        panel?.orderFrontRegardless()
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let view = ReplayHUDView(model: model) { [weak self] in
            self?.onGoLive?()
        }
        let host = NSHostingController(rootView: view)
        let panel = NSPanel(contentViewController: host)
        panel.styleMask = [.borderless, .nonactivatingPanel]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        self.panel = panel
    }

    private func positionTopRight() {
        guard let panel, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        panel.layoutIfNeeded()
        let size = panel.frame.size
        let visible = screen.visibleFrame
        let origin = NSPoint(x: visible.maxX - size.width - 18, y: visible.maxY - size.height - 14)
        panel.setFrameOrigin(origin)
    }
}

@MainActor private final class ReplayHUDModel: ObservableObject {
    @Published var title: String = ""
}

private struct ReplayHUDView: View {
    @ObservedObject var model: ReplayHUDModel
    let onGoLive: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "repeat.circle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 16, weight: .semibold))
            VStack(alignment: .leading, spacing: 1) {
                Text("Replaying")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(model.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
            }
            Button("Go Live", action: onGoLive)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.45), lineWidth: 1))
        .fixedSize()
    }
}
