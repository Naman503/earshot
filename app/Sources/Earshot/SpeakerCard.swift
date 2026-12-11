import AppKit
import SwiftUI

/// "No headphones connected" with a "Read anyway" button, next to the pointer.
/// Read anyway plays this one reading on the Mac's own speakers; the next tap
/// asks again.
@MainActor
final class SpeakerCard {
    private var panel: NSPanel
    private let model = Model()
    private var hideWork: DispatchWorkItem?
    static let size = NSSize(width: 330, height: 50)

    final class Model: ObservableObject {
        @Published var hovering = false
        @Published var title = "No headphones connected"
        @Published var detail = "On the speakers, this time only"
        @Published var icon = "headphones.slash"
        var readAnyway: () -> Void = {}
        var cancel: () -> Void = {}
    }

    init() {
        panel = Self.makePanel(model: model)
    }

    /// A fresh window for the card. After the Mac sleeps or the displays
    /// change, an old window can stay "visible" yet never reach the screen
    /// (taps said “offered”, nothing showed); then the card is rebuilt.
    private static func makePanel(model: Model) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = HUD.overlayBehavior
        panel.contentView = NSHostingView(rootView: SpeakerCardView(model: model))
        return panel
    }

    /// The same card for a tap during a call or meeting.
    func showInCall(near point: NSPoint, readAnyway: @escaping () -> Void) {
        show(near: point, title: "You're in a call", detail: "Nothing plays unless you ask, this time only", icon: "phone.fill", readAnyway: readAnyway)
    }

    func show(near point: NSPoint, title: String = "No headphones connected", detail: String = "On the speakers, this time only",
              icon: String = "headphones.slash", rebuilt: Bool = false, readAnyway: @escaping () -> Void) {
        model.title = title
        model.detail = detail
        model.icon = icon
        model.readAnyway = { [weak self] in self?.hide(); readAnyway() }
        model.cancel = { [weak self] in self?.hide() }
        let s = Self.size
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? .zero
        // Just below and right of the pointer, kept on screen.
        var origin = NSPoint(x: point.x + 12, y: point.y - s.height - 16)
        origin.x = min(max(origin.x, area.minX + 8), area.maxX - s.width - 8)
        if origin.y < area.minY + 8 { origin.y = point.y + 16 }
        origin.y = min(origin.y, area.maxY - s.height - 8)
        panel.setFrameOrigin(origin)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        Log.write("output: \(title) — offered “Read anyway” (card visible=\(panel.isVisible), active space=\(panel.isOnActiveSpace), window \(panel.windowNumber), at \(Int(origin.x)),\(Int(origin.y)))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.panel.isVisible else { return }
            let onScreen = self.panel.occlusionState.contains(.visible) && self.panel.isOnActiveSpace
            guard !onScreen, !rebuilt else { return }
            Log.write("output: the card didn't reach the screen; rebuilding it")
            self.panel.orderOut(nil)
            self.panel = Self.makePanel(model: self.model)
            self.show(near: point, title: title, detail: detail, icon: icon, rebuilt: true, readAnyway: readAnyway)
        }
        scheduleHide(after: 8)
    }

    func hide() {
        hideWork?.cancel()
        panel.orderOut(nil)
    }

    func snapshot(to url: URL) -> String {
        guard let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "no view" }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        return "visible=\(panel.isVisible) frame=\(panel.frame)"
    }

    /// Test only: as if the button were pressed.
    func debugPress() { model.readAnyway() }

    private func scheduleHide(after seconds: Double) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.model.hovering { self.scheduleHide(after: 2) } else { self.hide() }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

private struct SpeakerCardView: View {
    @ObservedObject var model: SpeakerCard.Model

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: model.icon)
                .font(.system(size: 15))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.title).lineLimit(1).fixedSize().font(.system(size: 12, weight: .semibold))
                Text(model.detail).lineLimit(1).fixedSize().font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 2)
            Button("Read anyway", action: model.readAnyway)
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            if model.hovering {
                Button(action: model.cancel) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, 9)
        .frame(width: SpeakerCard.size.width, height: SpeakerCard.size.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.1)))
        .onHover { model.hovering = $0 }
    }
}
