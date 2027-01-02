import AppKit
import EarshotCore
import SwiftUI

/// Shown at the top right for as long as a voice conversation is on: whose turn it is,
/// what was understood, a way to end it, and below that the conversation so far.
@MainActor
final class TalkPill {
    final class Model: ObservableObject {
        @Published var phase = TalkFlow.Phase.listening
        @Published var text = ""
        /// The microphone is off, the conversation kept.
        @Published var isOff = false
        var end: () -> Void = {}, mic: () -> Void = {}
        @Published var shows = true
        var fold: () -> Void = {}
        /// Waits for a yes or a no, said or pressed.
        @Published var question: Question?
        var answer: (UUID, Bool) -> Void = { _, _ in }
    }
    struct Question: Equatable {
        let id: UUID, text: String, question: String, isHeard: Bool
        var isLong: Bool { text.count > 120 }
        /// Too long to take in at a glance: no yes before it was read out.
        var waits: Bool { isLong && !isHeard }
        var height: CGFloat { isLong ? 176 : 112 }
    }

    static let size = NSSize(width: 340, height: 52), linesHeight: CGFloat = 260
    /// How tall it is now.
    private(set) static var height = size.height
    private let model = Model(), history: TalkHistory, settings: Settings
    private lazy var panel: NSPanel = {
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = HUD.overlayBehavior
        p.contentView = NSHostingView(rootView: TalkPillView(model: model, history: history))
        return p
    }()
    init(history: TalkHistory, settings: Settings) {
        self.history = history
        self.settings = settings
        model.shows = settings.talkShows
        Self.height = Self.size.height + (model.shows ? Self.linesHeight : 0)
        model.fold = { [weak self] in
            guard let self else { return }
            // (Off, it starts small every time.)
            if self.model.isOff { self.model.shows.toggle() } else {
                self.settings.talkShows.toggle()
                self.model.shows = self.settings.talkShows
            }
            self.place()
            self.onMoved?()
        }
    }

    private var asked = Date()
    var onAnswer: ((UUID, Bool) -> Void)? {
        didSet {
            model.answer = { [weak self] id, yes in
                // A click meant for what was there a moment ago isn't an answer.
                guard let self, self.model.question?.id == id, Date().timeIntervalSince(self.asked) > 0.5 else { return }
                self.onAnswer?(id, yes)
            }
        }
    }

    func ask(_ q: Question?) {
        guard model.question != q else { return }
        if q?.id != model.question?.id { asked = Date() }
        let moves = q?.height != model.question?.height
        model.question = q
        guard moves else { return }
        if panel.isVisible { place() } else { Self.height = height }
        onMoved?()
    }

    private var height: CGFloat { Self.size.height + (model.question?.height ?? 0) + (model.shows ? Self.linesHeight : 0) }

    /// Keeps its top right corner where it is.
    private func place() {
        let area = NSScreen.main?.visibleFrame ?? .zero
        let corner = panel.isVisible ? NSPoint(x: panel.frame.maxX, y: panel.frame.maxY) : NSPoint(x: area.maxX - 14, y: area.maxY - 10)
        Self.height = height
        panel.setFrame(NSRect(x: corner.x - Self.size.width, y: corner.y - Self.height, width: Self.size.width, height: Self.height), display: true)
    }

    var onEnd: (() -> Void)? { didSet { model.end = { [weak self] in self?.onEnd?() } } }
    var onMic: (() -> Void)? { didSet { model.mic = { [weak self] in self?.onMic?() } } }
    var onMoved: (() -> Void)?
    var text: String { model.text }
    /// Where it is, while it's there.
    var frame: NSRect? { panel.isVisible ? panel.frame : nil }

    /// Small, out of the way, with the button that turns the microphone on again.
    func showOff(_ text: String) {
        if !model.isOff {
            model.isOff = true
            model.shows = false
            if panel.isVisible { place() }
        }
        show(.listening, text, off: true)
    }

    func show(_ phase: TalkFlow.Phase, _ text: String, off: Bool = false) {
        if !off, model.isOff {
            model.isOff = false
            model.shows = settings.talkShows
            if panel.isVisible { place() }
        }
        if model.phase != phase { model.phase = phase }
        if model.text != text { model.text = text }
        guard !AppDelegate.isSecondCopy, !panel.isVisible else { return }
        place()
        panel.orderFrontRegardless()
    }

    func hide() { if !AppDelegate.isSecondCopy { panel.orderOut(nil) } }

    #if TEST_COMMANDS
    func save(_ phase: TalkFlow.Phase, _ text: String, off: Bool = false, to url: URL) {
        if off { showOff(text) } else { show(phase, text) }
        panel.setContentSize(NSSize(width: Self.size.width, height: height))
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
    @ObservedObject var history: TalkHistory

    private var icon: String {
        if model.isOff { return "mic.slash.fill" }
        return switch model.phase {
        case .listening, .hearing: "mic.fill"
        case .thinking: "ellipsis"
        case .speaking: "speaker.wave.2.fill"
        }
    }
    private var label: String {
        if model.isOff { return "Microphone off" }
        return switch model.phase {
        case .listening, .hearing: "Hearing you"
        case .thinking: "Thinking"
        case .speaking: "Speaking"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            bar
            if let q = model.question {
                Divider()
                question(q)
            }
            if model.shows {
                Divider()
                if history.now.isEmpty, history.live.isEmpty {
                    Text("What you both say shows here. It's kept only on this Mac.").font(.system(size: 11)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { TalkLines(history: history, lines: history.now, live: history.live) }
            }
        }
        .frame(width: TalkPill.size.width, height: TalkPill.size.height + (model.question?.height ?? 0) + (model.shows ? TalkPill.linesHeight : 0))
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.1)))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func question(_ q: TalkPill.Question) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(q.question).font(.system(size: 12.5, weight: .semibold)).lineLimit(2)
            ScrollView { Text(q.text).font(.system(size: 11.5)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
            HStack(spacing: 8) {
                Button { model.answer(q.id, true) } label: { Text("Yes").frame(minWidth: 44) }.buttonStyle(TalkButton(isMain: true)).disabled(q.waits).opacity(q.waits ? 0.45 : 1)
                Button { model.answer(q.id, false) } label: { Text("No").frame(minWidth: 44) }.buttonStyle(TalkButton())
                Spacer()
                Text(q.waits ? "Yes works once it's read out" : "or say it").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, 44).padding(.trailing, 12).padding(.vertical, 10)
        .frame(width: TalkPill.size.width, height: q.height, alignment: .topLeading)
    }

    private var bar: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(model.phase == .hearing ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 22)
                .accessibilityLabel(label)
            // The end of what was said is what's new.
            Text(model.text)
                .font(.system(size: 12, weight: model.isOff ? .medium : .regular))
                .lineLimit(2)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: model.fold) { Image(systemName: model.shows ? "chevron.up" : "chevron.down") }
                .buttonStyle(.borderless).help(model.shows ? "Hide the conversation" : "Show the conversation")
                .accessibilityLabel(model.shows ? "Hide the conversation" : "Show the conversation")
            if model.isOff { Button("Mic on", action: model.mic).buttonStyle(TalkButton(isMain: true)).help("Go on with this conversation") } else {
                Button("Mic off", action: model.mic).buttonStyle(TalkButton()).help("Turn the microphone off. Tasks go on")
            }
            Button("End", action: model.end).buttonStyle(TalkButton()).help("End the conversation. Tasks go on")
        }
        .padding(.horizontal, 12)
        .frame(width: TalkPill.size.width, height: TalkPill.size.height)
    }
}
