import AppKit
import EarshotCore
import SwiftUI

/// Shown at the top right for as long as a voice conversation is on: whose turn it is,
/// what was understood, and a way to end it.
@MainActor
final class TalkPill {
    final class Model: ObservableObject {
        @Published var phase = TalkFlow.Phase.listening
        @Published var text = ""
        var end: () -> Void = {}
    }

    static let size = NSSize(width: 340, height: 52)
    private let model = Model()
    private lazy var panel: NSPanel = {
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = HUD.overlayBehavior
        p.contentView = NSHostingView(rootView: TalkPillView(model: model))
        return p
    }()
    var onEnd: (() -> Void)? { didSet { model.end = { [weak self] in self?.onEnd?() } } }
    var text: String { model.text }

    func show(_ phase: TalkFlow.Phase, _ text: String) {
        if model.phase != phase { model.phase = phase }
        if model.text != text { model.text = text }
        guard !AppDelegate.isSecondCopy, !panel.isVisible else { return }
        let area = NSScreen.main?.visibleFrame ?? .zero
        panel.setFrameOrigin(NSPoint(x: area.maxX - Self.size.width - 14, y: area.maxY - Self.size.height - 10))
        panel.orderFrontRegardless()
    }

    func hide() { if !AppDelegate.isSecondCopy { panel.orderOut(nil) } }

    #if TEST_COMMANDS
    func save(_ phase: TalkFlow.Phase, _ text: String, to url: URL) {
        show(phase, text)
        guard let view = panel.contentView else { return }
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
    #endif
}

private struct TalkPillView: View {
    @ObservedObject var model: TalkPill.Model

    private var icon: String {
        switch model.phase {
        case .listening, .hearing: "mic.fill"
        case .thinking: "ellipsis"
        case .speaking: "speaker.wave.2.fill"
        }
    }
    private var label: String {
        switch model.phase {
        case .listening, .hearing: "Hearing you"
        case .thinking: "Thinking"
        case .speaking: "Speaking"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(model.phase == .hearing ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 22)
                .accessibilityLabel(label)
            // The end of what was said is what's new.
            Text(model.text)
                .font(.system(size: 12))
                .lineLimit(2)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("End", action: model.end).controlSize(.small)
        }
        .padding(.horizontal, 12)
        .frame(width: TalkPill.size.width, height: TalkPill.size.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.1)))
    }
}
