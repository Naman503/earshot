import AppKit
import EarshotCore
import SwiftUI

/// Asks for the Return key before something that costs money, touches passwords or deletes
/// a lot, held down for a moment. It works as soon as the user isn't typing somewhere else.
@MainActor
final class ChatConfirm {
    /// Return counts only when it's held down: one pressed for something else is a short tap.
    private final class Panel: NSPanel {
        var onHeld: (() -> Void)?, onOther: (() -> Void)?
        private var armed = Date.distantFuture, hold: Timer?
        override var canBecomeKey: Bool { true }
        override func becomeKey() {
            super.becomeKey()
            armed = Date().addingTimeInterval(1)
        }
        override func resignKey() {
            super.resignKey()
            letGo()
        }
        private func letGo() {
            hold?.invalidate()
            hold = nil
        }
        override func sendEvent(_ event: NSEvent) {
            guard event.type == .keyDown || event.type == .keyUp else { super.sendEvent(event); return }
            let isReturn = event.keyCode == 36 || event.keyCode == 76
            if event.type == .keyUp { if isReturn { letGo() } }
            else if !isReturn { letGo(); onOther?() }
            else if !event.isARepeat, Date() >= armed, hold == nil {
                let t = Timer(timeInterval: 0.8, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.hold = nil; self?.onHeld?() } }
                RunLoop.main.add(t, forMode: .common)
                hold = t
            }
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
        p.onHeld = { [weak self] in if self?.asked == mine { self?.close(true) } }
        // They're typing: the keys go back to where they were.
        p.onOther = { [weak self, weak p] in
            guard let self, let p, self.asked == mine, p.isKeyWindow else { return }
            p.orderOut(nil)
            p.orderFrontRegardless()
            self.takeKeys(mine)
        }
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
    /// Keys given to the window itself, never to the system: a tap, typing, then Return held.
    static func tryKeys() async {
        let c = ChatConfirm()
        var said: Bool?
        func key(_ code: UInt16, _ type: NSEvent.EventType) {
            guard let p = c.panel, let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: p.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: code) else { return }
            p.sendEvent(e)
        }
        func rest(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        c.ask("test", title: "test") { said = $0 }
        c.panel?.becomeKey()
        key(36, .keyDown); await rest(1.2)
        let early = said
        key(36, .keyUp); key(36, .keyDown); await rest(0.2); key(36, .keyUp); await rest(1)
        let tap = said
        key(36, .keyDown); await rest(0.2); key(0, .keyDown); await rest(1)
        let typing = said
        key(36, .keyUp); c.panel?.becomeKey(); await rest(1.1)
        key(36, .keyDown); await rest(1)
        Log.write("confirm-keys: early \(early.map(String.init) ?? "-"), tap \(tap.map(String.init) ?? "-"), typing \(typing.map(String.init) ?? "-"), held \(said.map(String.init) ?? "-")")
        c.close(false)
    }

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
            Text("Hold Return to allow it, or say no.").font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Don't") { done(false) }
                Button("Allow") { done(true) }.buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(width: 340, height: 210)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.1)))
    }
}
