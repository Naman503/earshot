import AppKit
import SwiftUI

extension String {
    func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}

/// Where the "reply ready" card shows up.
enum ReadyCardPlace: String, CaseIterable, Identifiable {
    case bottomRight, topRight, bottomLeft, topLeft, menuBarIcon, custom, hidden
    var id: String { rawValue }
    var title: String {
        switch self {
        case .bottomRight: "Bottom right corner"
        case .topRight: "Top right corner"
        case .bottomLeft: "Bottom left corner"
        case .topLeft: "Top left corner"
        case .menuBarIcon: "Under the menu bar icon"
        case .custom: "Where I dragged it"
        case .hidden: "Don't show (menu bar count only)"
        }
    }
}

/// A small card that says a Claude session's reply is ready to listen to.
/// Quiet: no focus taken, fades after a few seconds (not while the pointer
/// is on it), drag it anywhere and it stays there.
@MainActor
final class ReadyCard {
    private let panel: NSPanel
    private let model = Model()
    private let settings: Settings
    private let anchor: () -> NSRect?
    private var hideWork: DispatchWorkItem?
    private var moveWatch: NSObjectProtocol?
    private var placing = false

    final class Model: ObservableObject {
        @Published var title = ""
        @Published var detail = ""
        @Published var hovering = false
        var play: () -> Void = {}
        var close: () -> Void = {}
    }

    static let size = NSSize(width: 268, height: 46)

    init(settings: Settings, anchor: @escaping () -> NSRect?, play: @escaping () -> Void) {
        self.settings = settings
        self.anchor = anchor
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = HUD.overlayBehavior
        model.play = { [weak self] in play(); self?.hide() }
        model.close = { [weak self] in self?.hide() }
        panel.contentView = NSHostingView(rootView: ReadyCardView(model: model))
        moveWatch = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.userMoved() }
        }
    }

    /// "Mac storage cleanup is ready", "⌃⌥Q to listen · 2 waiting".
    func show(title: String, detail: String, at forced: ReadyCardPlace? = nil) {
        let place = forced ?? ReadyCardPlace(rawValue: settings.readyCardPlace) ?? .bottomRight
        guard place != .hidden else { return }
        model.title = title
        model.detail = detail
        position(place)
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.18; panel.animator().alphaValue = 1 }
        }
        scheduleHide(after: 6)
    }

    /// Shows a sample where it would appear (from Settings).
    func preview() { show(title: "Mac storage cleanup is ready", detail: "Example — drag it where you like") }

    func hide() {
        hideWork?.cancel()
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; panel.animator().alphaValue = 0 }) { [weak self] in
            MainActor.assumeIsolated { self?.panel.orderOut(nil) }
        }
    }

    func snapshot(to url: URL) -> String {
        guard let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "no view" }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        return "visible=\(panel.isVisible) frame=\(panel.frame) screen=\(NSScreen.main?.visibleFrame ?? .zero)"
    }

    private func scheduleHide(after seconds: Double) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.model.hovering { self.scheduleHide(after: 2) } else { self.hide() }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func position(_ place: ReadyCardPlace) {
        let screen = NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let s = Self.size, m: CGFloat = 14
        var origin: NSPoint
        switch place {
        case .bottomRight, .hidden: origin = NSPoint(x: area.maxX - s.width - m, y: area.minY + m)
        case .topRight: origin = NSPoint(x: area.maxX - s.width - m, y: area.maxY - s.height - m)
        case .bottomLeft: origin = NSPoint(x: area.minX + m, y: area.minY + m)
        case .topLeft: origin = NSPoint(x: area.minX + m, y: area.maxY - s.height - m)
        case .menuBarIcon:
            let icon = anchor() ?? NSRect(x: area.maxX - 60, y: area.maxY, width: 24, height: 24)
            origin = NSPoint(x: min(max(icon.midX - s.width / 2, area.minX + 8), area.maxX - s.width - 8), y: area.maxY - s.height - 6)
        case .custom:
            let saved = NSPointFromString(settings.readyCardOrigin)
            let all = NSScreen.screens.map(\.visibleFrame)
            let fits = all.contains { $0.insetBy(dx: -4, dy: -4).contains(NSRect(origin: saved, size: s)) }
            origin = fits ? saved : NSPoint(x: area.maxX - s.width - m, y: area.minY + m)
        }
        placing = true
        panel.setFrameOrigin(origin)
        placing = false
    }

    /// Dragged by the user: remember the spot.
    private func userMoved() {
        guard !placing, panel.isVisible else { return }
        settings.readyCardOrigin = NSStringFromPoint(panel.frame.origin)
        if settings.readyCardPlace != ReadyCardPlace.custom.rawValue { settings.readyCardPlace = ReadyCardPlace.custom.rawValue }
        scheduleHide(after: 4)
    }
}

private struct ReadyCardView: View {
    @ObservedObject var model: ReadyCard.Model

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.title).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                Text(model.detail).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 2)
            Button(action: model.play) {
                Image(systemName: "play.fill").font(.system(size: 10, weight: .bold))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.accentColor))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .help("Listen now")
            if model.hovering {
                Button(action: model.close) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, 9)
        .frame(width: ReadyCard.size.width, height: ReadyCard.size.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.1)))
        .onHover { model.hovering = $0 }
    }
}
