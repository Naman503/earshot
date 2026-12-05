import AppKit
import Combine
import SwiftUI

/// A small floating card under the menu bar icon while auto-read is reading
/// by itself: stop this reply, pause auto-read for an hour, or switch it off.
@MainActor
final class AutoReadNudge {
    private let panel: NSPanel
    private let watcher: PageWatcher
    private let anchor: () -> NSRect?
    private var watch: AnyCancellable?

    init(watcher: PageWatcher, anchor: @escaping () -> NSRect?) {
        self.watcher = watcher
        self.anchor = anchor
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 330, height: 74),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = HUD.overlayBehavior
        panel.contentView = NSHostingView(rootView: NudgeView(watcher: watcher))
        watch = watcher.$readingAuto.removeDuplicates().sink { [weak self] on in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.show(on) } }
        }
    }

    /// Debug: the card as a PNG, and where it sits on screen.
    func snapshot(to url: URL) -> String {
        guard let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "no view" }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        return "visible=\(panel.isVisible) frame=\(panel.frame) screen=\(NSScreen.main?.frame ?? .zero)"
    }

    private func show(_ on: Bool) {
        guard on else {
            if panel.isVisible { Log.write("auto-read: card hidden") }
            panel.orderOut(nil)
            return
        }
        // Right under the menu bar icon, kept on screen.
        let screen = NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let size = panel.frame.size
        let icon = anchor() ?? NSRect(x: area.maxX - 60, y: area.maxY, width: 24, height: 24)
        let x = min(max(icon.midX - size.width / 2, area.minX + 8), area.maxX - size.width - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: area.maxY - size.height - 6))
        panel.orderFrontRegardless()
        Log.write("auto-read: card shown (Stop, Pause 1 hour, Turn off)")
    }
}

private struct NudgeView: View {
    @ObservedObject var watcher: PageWatcher

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "waveform").foregroundStyle(.tint)
                Text("Auto-reading the new reply").font(.system(size: 12, weight: .semibold))
                Spacer()
            }
            HStack(spacing: 6) {
                Button("Stop") { watcher.stopAutoReading() }
                    .keyboardShortcut(.cancelAction)
                Button("Pause 1 hour") { watcher.pause(minutes: 60) }
                Button("Turn off") { if watcher.isEnabled { watcher.toggleEnabled() } else { watcher.stopAutoReading() } }
                Spacer()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 330, height: 74)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.12)))
    }
}
