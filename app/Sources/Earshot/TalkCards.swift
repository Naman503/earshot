import AppKit
import SwiftUI

/// What came back, or needs an answer, while no voice conversation was on. Silent, and
/// there until it's dealt with: a session can take a while, and nobody may be looking.
@MainActor
final class TalkCards {
    struct Card: Identifiable, Equatable {
        enum Kind { case answer, asks, trouble }
        let id: String, kind: Kind, title: String, text: String, session: String?, when: Date
        var isRead = false
    }
    enum Press { case read, talk, close }

    final class Model: ObservableObject {
        @Published var cards: [Card] = []
        var press: (Press, Card) -> Void = { _, _ in }
    }
    private let model = Model(), history: TalkHistory
    private static let width: CGFloat = 340, most = 3
    private lazy var view = NSHostingView(rootView: TalkCardsView(model: model, history: history, most: Self.most, width: Self.width))
    private lazy var panel: NSPanel = {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 100), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = HUD.overlayBehavior
        p.contentView = view
        return p
    }()

    init(history: TalkHistory, press: @escaping (Press, Card) -> Void) {
        self.history = history
        model.press = press
    }

    var count: Int { model.cards.count }

    /// `pill`: they go below it.
    func show(_ cards: [Card], below pill: NSRect?) {
        if model.cards != cards { model.cards = cards }
        guard !AppDelegate.isSecondCopy else { return }
        guard !cards.isEmpty else { panel.orderOut(nil); return }
        // (Its new height is known once SwiftUI has laid it out.)
        view.layoutSubtreeIfNeeded()
        let height = view.fittingSize.height, area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        let top = pill.map { $0.minY - 8 } ?? area.maxY - 10, right = pill?.maxX ?? area.maxX - 14
        panel.setFrame(NSRect(x: right - Self.width, y: top - height, width: Self.width, height: height), display: true)
        panel.orderFrontRegardless()
    }

    #if TEST_COMMANDS
    func save(_ cards: [Card], to url: URL) {
        model.cards = cards
        view.layoutSubtreeIfNeeded()
        panel.setContentSize(NSSize(width: Self.width, height: view.fittingSize.height))
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// Presses a button of the first card.
    func press(_ what: Press) { if let c = model.cards.first { model.press(what, c) } }
    #endif
}

/// These windows never become the active one, where macOS greys its own prominent buttons.
struct TalkButton: ButtonStyle {
    var isMain = false

    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.system(size: 11.5, weight: isMain ? .semibold : .regular)).lineLimit(1).fixedSize()
            .foregroundStyle(isMain ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, 10).frame(height: 24)
            .background(isMain ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary.opacity(0.1)), in: Capsule())
            .opacity(c.isPressed ? 0.6 : 1)
            .contentShape(Capsule())
    }
}

private struct TalkCardsView: View {
    @ObservedObject var model: TalkCards.Model
    let history: TalkHistory, most: Int, width: CGFloat

    var body: some View {
        VStack(spacing: 8) {
            ForEach(model.cards.prefix(most)) { c in card(c) }
            if model.cards.count > most {
                Text("and \(model.cards.count - most) more").font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 4).background(.regularMaterial, in: Capsule())
            }
        }
        .frame(width: width)
    }

    private static func ago(_ d: Date, _ now: Date) -> String {
        let m = Int(now.timeIntervalSince(d) / 60)
        return m < 1 ? "now" : m < 60 ? "\(m) min" : m < 1440 ? "\(m / 60) h" : "\(m / 1440) d"
    }

    private func card(_ c: TalkCards.Card) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Group {
                switch c.kind {
                case .answer: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .asks: Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
                case .trouble: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 15)).frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
              HStack(spacing: 6) {
                Text(c.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 2)
                TimelineView(.periodic(from: .now, by: 30)) { t in
                    Text(Self.ago(c.when, t.date)).font(.system(size: 10.5)).foregroundStyle(.tertiary).fixedSize()
                }
                Button { model.press(.close, c) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                    .buttonStyle(.borderless).help("Dismiss").accessibilityLabel("Dismiss")
              }
            if !c.text.isEmpty { Text(c.text).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true) }
            HStack(spacing: 6) {
                // (What went wrong is all on the card.)
                if c.kind == .answer {
                    Button { model.press(.read, c) } label: { Label(c.isRead ? "Read again" : "Read", systemImage: "speaker.wave.2.fill") }.buttonStyle(TalkButton(isMain: !c.isRead)).help("Read it aloud; the microphone stays off")
                }
                Button { model.press(.talk, c) } label: { Label(c.kind == .asks ? "Answer" : "Talk", systemImage: "mic.fill") }.buttonStyle(TalkButton(isMain: c.kind == .asks || c.isRead)).help("Turn the microphone on and go on talking")
                Spacer(minLength: 0)
                // (While it waits for an answer only Earshot can give that.)
                if c.kind != .asks, let s = c.session { OpenInClaude(id: s, history: history) }
            }
            .padding(.top, 4)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.1)))
    }
}
