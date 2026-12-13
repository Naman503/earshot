import AppKit
import SwiftUI

/// A small pill at the top right of the Claude window while one of its long
/// replies is being read: "Summarize" swaps the reading for a short summary;
/// while the summary plays, "Read all" goes back to the whole reply.
@MainActor
final class SummaryPill {
    enum Phase: Equatable { case offer, working, summary }

    final class Model: ObservableObject {
        @Published var phase = Phase.offer
        @Published var hovering = false
        var summarize: () -> Void = {}
        var readAll: () -> Void = {}
        var close: () -> Void = {}
    }

    private let panel: NSPanel
    private let model = Model()
    private var hideWork: DispatchWorkItem?
    static let size = NSSize(width: 214, height: 36)
    var isShown: Bool { panel.isVisible }

    init() {
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = HUD.overlayBehavior
        panel.contentView = NSHostingView(rootView: SummaryPillView(model: model))
    }

    func show(pid: pid_t, phase: Phase, summarize: @escaping () -> Void, readAll: @escaping () -> Void) {
        model.summarize = summarize
        model.readAll = readAll
        model.close = { [weak self] in self?.hide() }
        set(phase)
        let s = Self.size
        let area = Self.windowFrame(pid: pid) ?? NSScreen.main?.visibleFrame ?? .zero
        // Top right, below the window's own toolbar.
        panel.setFrameOrigin(NSPoint(x: area.maxX - s.width - 18, y: area.maxY - s.height - 58))
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    func set(_ phase: Phase) {
        model.phase = phase
        // The offer goes away by itself; working and the summary stay until done.
        if phase == .offer { scheduleHide(after: 20) } else { hideWork?.cancel() }
    }

    func hide() {
        hideWork?.cancel()
        panel.orderOut(nil)
    }

    private func scheduleHide(after seconds: Double) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.model.hovering { self.scheduleHide(after: 3) } else { self.hide() }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// The app's biggest ordinary window on screen, in AppKit coordinates.
    private static func windowFrame(pid: pid_t) -> NSRect? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let frames = list.compactMap { w -> CGRect? in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                  r.width > 300, r.height > 200 else { return nil }
            return r
        }
        guard let r = frames.max(by: { $0.width * $0.height < $1.width * $1.height }),
              let primary = NSScreen.screens.first?.frame.height else { return nil }
        return NSRect(x: r.minX, y: primary - r.maxY, width: r.width, height: r.height)
    }

    func snapshot(to url: URL) -> String {
        guard let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "no view" }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        return "visible=\(panel.isVisible) frame=\(panel.frame)"
    }
}

private struct SummaryPillView: View {
    @ObservedObject var model: SummaryPill.Model

    var body: some View {
        HStack(spacing: 8) {
            switch model.phase {
            case .offer:
                Image(systemName: "text.badge.star").foregroundStyle(.tint)
                Text("Long reply").font(.system(size: 11.5)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Summarize", action: model.summarize).controlSize(.small).buttonStyle(.borderedProminent)
            case .working:
                ProgressView().controlSize(.small)
                Text("Summarizing…").font(.system(size: 11.5, weight: .medium))
                Spacer(minLength: 0)
                Button("Read all", action: model.readAll).controlSize(.small)
            case .summary:
                Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint)
                Text("Summary").font(.system(size: 11.5, weight: .medium))
                Spacer(minLength: 0)
                Button("Read all", action: model.readAll).controlSize(.small).buttonStyle(.borderedProminent)
            }
            if model.hovering {
                Button(action: model.close) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary).frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)
                .help("Hide")
            }
        }
        .padding(.horizontal, 10)
        .frame(width: SummaryPill.size.width, height: SummaryPill.size.height)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.primary.opacity(0.1)))
        .onHover { model.hovering = $0 }
    }
}
