import AppKit
import EarshotCore
import SwiftUI

/// Asks for the Return key before something that costs money, touches passwords or deletes
/// a lot. Return works as soon as the user isn't typing somewhere else.
@MainActor
final class ChatConfirm {
    /// Return counts only when it's pressed by itself: not as the end of something being typed.
    private final class Panel: NSPanel {
        var armed = Date.distantFuture
        override var canBecomeKey: Bool { true }
        override func becomeKey() {
            super.becomeKey()
            armed = Date().addingTimeInterval(1)
        }
        override func sendEvent(_ event: NSEvent) {
            if event.type == .keyDown {
                let isReturn = event.keyCode == 36 || event.keyCode == 76
                guard isReturn, !event.isARepeat, Date() >= armed else {
                    armed = Date().addingTimeInterval(2)
                    return
                }
            }
            super.sendEvent(event)
        }
        // (Return arrives as a key equivalent, too.)
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            Date() >= armed && !event.isARepeat ? super.performKeyEquivalent(with: event) : true
        }
    }
    private var panel: Panel?
    private var answer: ((Bool) -> Void)?
    private static let patience: TimeInterval = 180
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
            p.setFrameOrigin(NSPoint(x: area.maxX - 354, y: area.maxY - TalkPill.height - 18 - 210))
            p.orderFrontRegardless()
            takeKeys(mine)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.patience) { [weak self] in if self?.asked == mine { self?.close(false) } }
    }

    /// Not while they're typing: a Return meant for something else must not land here.
    private func takeKeys(_ mine: Int) {
        guard asked == mine, let panel, !panel.isKeyWindow else { return }
        let quiet = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        guard quiet > 3 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.takeKeys(mine) }
            return
        }
        panel.makeKey()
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
        let v = NSHostingView(rootView: ChatConfirmView(text: "Pay the hosting invoice with the card on file.", title: "Platform: hosting") { _ in })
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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Allow this in “\(title)”?").font(.system(size: 13, weight: .semibold)).lineLimit(2)
            ScrollView { Text(text).font(.system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: .infinity)
            Text("Press Return to allow it, or say no.").font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Don't") { done(false) }
                Button("Allow") { done(true) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 340, height: 210)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.1)))
    }
}
