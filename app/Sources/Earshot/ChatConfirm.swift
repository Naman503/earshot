import AppKit
import EarshotCore
import SwiftUI

/// Asks for a typed yes before a spoken request that could do lasting harm goes to a chat.
/// It never takes the keyboard by itself: the user clicks into it.
@MainActor
final class ChatConfirm {
    private final class Panel: NSPanel { override var canBecomeKey: Bool { true } }
    private var panel: Panel?
    private var answer: ((Bool) -> Void)?
    private static let patience: TimeInterval = 90
    private var asked = 0

    func ask(_ text: String, title: String, _ then: @escaping (Bool) -> Void) {
        close(false)
        asked += 1
        let mine = asked
        answer = then
        let view = ChatConfirmView(text: text, title: title) { [weak self] in self?.close($0) }
        let p = Panel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 210), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = HUD.overlayBehavior
        p.contentView = NSHostingView(rootView: view)
        panel = p
        if !AppDelegate.isSecondCopy {
            let area = NSScreen.main?.visibleFrame ?? .zero
            p.setFrameOrigin(NSPoint(x: area.maxX - 354, y: area.maxY - TalkPill.size.height - 18 - 210))
            p.orderFrontRegardless()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.patience) { [weak self] in if self?.asked == mine { self?.close(false) } }
    }

    var isAsking: Bool { answer != nil }

    func close(_ yes: Bool) {
        panel?.orderOut(nil)
        panel = nil
        let a = answer
        answer = nil
        a?(yes)
    }

    #if TEST_COMMANDS
    static func save(to url: URL) {
        let v = NSHostingView(rootView: ChatConfirmView(text: "Delete the old migration files and push it to production.", title: "Platform: clean up the database") { _ in })
        v.frame = NSRect(x: 0, y: 0, width: 340, height: 210)
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
    #endif
}

private struct ChatConfirmView: View {
    let text: String, title: String
    let done: (Bool) -> Void
    @State private var typed = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Send this to “\(title)”?").font(.system(size: 13, weight: .semibold)).lineLimit(2)
            ScrollView { Text(text).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: .infinity)
            Text("It could change something for good. Type yes and press Return.").font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                TextField("Type yes here", text: $typed).textFieldStyle(.roundedBorder).onSubmit { if TalkChat.isTypedYes(typed) { done(true) } }
                Button("Don't send") { done(false) }
            }
        }
        .padding(14)
        .frame(width: 340, height: 210)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.1)))
    }
}
