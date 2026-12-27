import AppKit
import ApplicationServices
import EarshotCore
import os
import ScreenCaptureKit
import Vision

/// Text picked from the screen, plus where it is (top-left screen coordinates)
/// for the highlight.
struct Grab {
    var text: String
    var frame: CGRect?
    var source: String
    /// Text above / below a paragraph, so a tap can read more than one.
    var before: String? = nil
    var after: String? = nil
    /// Finds the spoken words on screen, for the follow-along highlight.
    var locator: WordLocator? = nil
    /// Where the word under the pointer is in a paragraph's `text` (UTF-16).
    var tapAt: Int? = nil

    /// The paragraph from the sentence under the pointer on.
    var fromTap: String { tapAt.map { TextUnits.fromSentence(in: text, at: $0) } ?? text }
}

/// A spoken word's place in the reading: the sentence, and where in its text (UTF-16).
struct SpokenPlace: Equatable, Sendable {
    var sentence: Int
    var range: NSRange
}

/// Finds where a spoken word is on screen (top-left screen coordinates).
/// Called off the main thread, one word after another, in reading order.
protocol WordLocator: AnyObject, Sendable {
    /// `next`: the words spoken right after, to tell apart repeats of a word.
    func locate(_ phrase: String, next: String) -> CGRect?
    /// All that will be read, sentence by sentence, before the first word.
    func follow(_ sentences: [String])
    /// Does the slow part of finding `sentence` ahead of its first word.
    func prepare(sentence: Int)
    /// The word at `place` in what `follow` was given (else as `locate`).
    func locate(at place: SpokenPlace, _ phrase: String, next: String) -> CGRect?
    /// The voice skips to another place: look for the next words on the whole page.
    func expectJump()
    /// Where the last word found is now (after the page scrolled or moved).
    func remeasure() -> CGRect?
    /// The app the words are in (the marker only shows while it's in front).
    var pid: pid_t { get }
    /// Debug: the visible area and the last word's box.
    var debugView: String { get }
    /// The visible part of the page (top-left screen coordinates).
    func visibleArea() -> CGRect?
    /// The bottom of the lowest text on the whole page that lies below the
    /// visible area (nil when nothing is below: the page's end is in view).
    func pageBottom(below view: CGRect) -> CGFloat?
    /// The area that scrolls the text being read, if `point` is over it: not
    /// over a sidebar, another pane, the message box or another window.
    func scrollArea(under point: CGPoint) -> CGRect?
    /// Whether word boxes stay correct while the page scrolls (OCR boxes don't).
    var tracksScrolling: Bool { get }
    /// About 80 characters of the page's text starting at the word under `point`
    /// (for click-to-jump), or nil when no word is there.
    func textNear(point: CGPoint) -> String?
}

extension WordLocator {
    func prepare(sentence: Int) {}
}

/// Letters and digits only, lowercased: "Earshot's," → "earshots".
func normalizedWord(_ s: String) -> String {
    String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
}

enum GrabUnit: String { case sentence, paragraph, fromHere, section, visible, window, selection }

/// Reads text from any app with the Accessibility API — including web pages in
/// Safari and Chromium browsers, via text markers — and falls back to OCR.
final class TextGrabber {
    private let system = AXUIElementCreateSystemWide()
    private var enabledPIDs = Set<pid_t>()
    private let lock = NSLock()
    private let maxChars = 60_000
    /// Where reading "to the end" stops (set from Settings).
    nonisolated(unsafe) var readScope: ReadScope = .message

    init() {
        AXUIElementSetMessagingTimeout(system, 1.0)
    }

    /// Current pointer position in top-left screen coordinates.
    static var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    func grab(_ unit: GrabUnit, at point: CGPoint) async -> Grab? {
        if unit == .selection { return selection() }
        if !Self.debugForceOCR, let g = axGrab(unit, at: point), !g.text.isEmpty { return g }
        // Claude redraws its chat often (a reply streaming in, a session
        // switching); for a moment the page is an empty shell. Look again
        // twice before reading the screen.
        if !Self.debugForceOCR {
            for wait in [150, 300] {
                try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
                // It was a double tap (to stop, say): nobody wants this text.
                if Task.isCancelled { return nil }
                if let g = axGrab(unit, at: point), !g.text.isEmpty {
                    Log.write("grab: page text found on a second look (after \(wait) ms)")
                    return g
                }
            }
        }
        if Task.isCancelled { return nil }
        Log.write("grab: no accessible text at \(point), trying OCR")
        return await ocrGrab(unit, at: point)
    }

    // MARK: Selection

    /// The current selection. With `near`, only a selection the pointer is on
    /// (or, when its position is unknown, one in the app under the pointer) —
    /// so a tap reads a fresh selection, not one left behind elsewhere.
    func selection(near point: CGPoint? = nil) -> Grab? {
        guard let grab = currentSelection() else { return nil }
        guard let point else { return grab }
        if let f = grab.frame { return f.insetBy(dx: -60, dy: -40).contains(point) ? grab : nil }
        var focused: CFTypeRef?
        AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused)
        var focusedPID: pid_t = 0, pointerPID: pid_t = 0
        if let f = focused { AXUIElementGetPid(f as! AXUIElement, &focusedPID) }
        if let el = element(at: point) { AXUIElementGetPid(el, &pointerPID) }
        return focusedPID != 0 && focusedPID == pointerPID ? grab : nil
    }

    private func currentSelection() -> Grab? {
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let el = focused.map({ $0 as! AXUIElement }) else { return nil }
        if let s = string(el, kAXSelectedTextAttribute), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let rangeValue = attr(el, kAXSelectedTextRangeAttribute)
            let rect = rangeValue.flatMap { paramRect(el, kAXBoundsForRangeParameterizedAttribute, $0) }
            var grab = Grab(text: s, frame: rect, source: "selection")
            var r = CFRange()
            if let web = ancestor(of: el, role: "AXWebArea"), let marked = attr(web, "AXSelectedTextMarkerRange"),
               CFGetTypeID(marked) == AXTextMarkerRangeGetTypeID() {
                grab.locator = webLocator(web: web, start: AXTextMarkerRangeCopyStartMarker(marked as! AXTextMarkerRange), element: el, wholePage: false)
            } else if let full = string(el, kAXValueAttribute), let rangeValue, AXValueGetValue(rangeValue as! AXValue, .cfRange, &r) {
                grab.locator = textViewLocator(el, text: full, start: r.location)
            }
            return grab
        }
        // Web content: the selection lives on the web area as a text-marker range.
        if let web = ancestor(of: el, role: "AXWebArea") ?? (role(el) == "AXWebArea" ? el : nil),
           let range = attr(web, "AXSelectedTextMarkerRange"),
           let s = paramString(web, "AXStringForTextMarkerRange", range), !s.isEmpty {
            var grab = Grab(text: s, frame: paramRect(web, "AXBoundsForTextMarkerRange", range), source: "web selection")
            if CFGetTypeID(range) == AXTextMarkerRangeGetTypeID() {
                grab.locator = webLocator(web: web, start: AXTextMarkerRangeCopyStartMarker(range as! AXTextMarkerRange), element: nil, wholePage: false)
            }
            return grab
        }
        return nil
    }

    // MARK: Accessibility

    /// True when `el` is the line of text picked for a tap in the margin beside
    /// it, and `found` (the text it gave) really is that line's.
    private func isBeside(_ point: CGPoint, _ el: AXUIElement, in found: CGRect) -> Bool {
        guard role(el) == "AXStaticText", let line = frame(el), !line.contains(point), found.intersects(line) else { return false }
        return TapAim.distance(to: line, from: point, inColumn: true) != nil
    }

    private func axGrab(_ unit: GrabUnit, at point: CGPoint) -> Grab? {
        guard var el = element(at: point) else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        let first = enableWebAccessibility(pid: pid)
        let chromium = hasWebTree(pid: pid)
        let inPage = role(el) == "AXWebArea" || ancestor(of: el, role: "AXWebArea") != nil
        if first || (!inPage && chromium) {
            // The page tree is being (re)built — Chromium apps switch it off on their
            // own, and Claude rebuilds parts of it as replies update. Wait until the
            // text under the pointer is connected to its page again.
            if !first { Log.write("grab: text not connected to its page yet — waiting") }
            for _ in 0..<10 {
                usleep(100_000)
                el = element(at: point) ?? el
                if ancestor(of: el, role: "AXWebArea") != nil || role(el) == "AXWebArea" { break }
            }
        }

        if let web = role(el) == "AXWebArea" ? el : ancestor(of: el, role: "AXWebArea"),
           let g = webGrab(unit, web: web, el: el, at: point) {
            // A page can answer with text from somewhere else entirely (LinkedIn
            // gave a nav badge for a tap on a job description). A sentence or
            // paragraph must be under the pointer; otherwise keep looking.
            if [.sentence, .paragraph].contains(unit), let f = g.frame,
               !f.insetBy(dx: -80, dy: -80).contains(point), !isBeside(point, el, in: f) {
                Log.write("grab: web text was at \(f), not under the pointer \(point) — using the element instead")
            } else {
                return g
            }
        }
        // Outside web pages, "visible" is exactly what OCR sees.
        if unit == .visible { return nil }
        // In a Chromium app a loose piece of page text isn't a text box: reading it
        // as one gave "a word or two". Only real text fields count there.
        if !chromium || ["AXTextArea", "AXTextField", "AXComboBox"].contains(role(el) ?? ""),
           let g = textAreaGrab(unit, el: el, at: point) { return g }
        if unit == .section { return nil }
        // Still a loose fragment of a Chromium page: reading the screen gets the
        // whole paragraph; this element alone would be a word or two.
        if chromium, role(el) == "AXStaticText", unit != .window {
            // A long static text is the paragraph itself (LinkedIn job pages):
            // read it directly. Only a genuine word-or-two fragment goes to OCR.
            if ownText(el).count >= 60, let g = elementGrab(unit, el: el) { return g }
            Log.write("grab: page text still not connected — reading the screen instead")
            return nil
        }
        if unit == .window, let win = attrElement(el, kAXWindowAttribute) {
            let text = collectText(win, limit: maxChars)
            return text.isEmpty ? nil : Grab(text: text, frame: frame(win), source: "window tree")
        }
        let g = elementGrab(unit, el: el)
        // In a web page, an element whose text sits far from the pointer is the
        // wrong one (Claude gave a message 300 px above the tap): read the
        // screen instead.
        if inPage, [.sentence, .paragraph].contains(unit), let f = g?.frame, !f.insetBy(dx: -80, dy: -80).contains(point) {
            Log.write("grab: element text was at \(f), not under the pointer \(point) — reading the screen instead")
            return nil
        }
        return g
    }

    /// Chromium and Electron only expose web content after an assistive app asks.
    /// Called ahead of time for running apps so the first tap is already fast.
    @discardableResult
    func enableWebAccessibility(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        let first = lock.withLock { enabledPIDs.insert(pid).inserted }
        // Asked every time, not once: Chromium/Electron apps switch their page
        // tree off again on their own (after a while, or when the page reloads),
        // and then a tap found no text — a word or OCR — and no highlight.
        let app = AXUIElementCreateApplication(pid)
        let r = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return first && r == .success
    }

    /// True when the app answers the request that switches a page tree on
    /// (Chromium, Electron).
    private func hasWebTree(pid: pid_t) -> Bool {
        if let known = lock.withLock({ chromiumPIDs[pid] }) { return known }
        var chromium = false
        if let url = NSRunningApplication(processIdentifier: pid)?.bundleURL?.appendingPathComponent("Contents/Frameworks"),
           let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) {
            chromium = names.contains { $0 == "Electron Framework.framework" || ($0.hasSuffix(" Framework.framework") && !$0.hasPrefix("Sparkle")) }
        }
        lock.withLock { chromiumPIDs[pid] = chromium }
        return chromium
    }
    private var chromiumPIDs: [pid_t: Bool] = [:]
    /// Per app, for `estimatedBounds`: font size per line height, and line height.
    private var fitRatio: [pid_t: CGFloat] = [:]
    private var lineGlyph: [pid_t: CGFloat] = [:]

    nonisolated(unsafe) static var debugMarkers = true
    /// Test only: read the screen even where page text is available.
    nonisolated(unsafe) static var debugForceOCR = false
    func webGrab(_ unit: GrabUnit, web: AXUIElement, el: AXUIElement, at point: CGPoint) -> Grab? {
        // WebKit answers AXTextMarkerForPosition; Chromium doesn't, so walk the
        // element's lines and words to find the spot under the pointer.
        // Last resort: the start of the tapped text itself. Its paragraph is
        // still the right one to read, where giving up meant reading the
        // screen (slower, a weaker highlight, side panels mixed in).
        var how = "position"
        var found: CFTypeRef? = paramValue(web, "AXTextMarkerForPosition", axPoint(point))
        // Walk to the word only when the pointer is on this text; when it was
        // the nearest line to a tap beside it, start at its beginning.
        if found == nil, frame(el).map({ $0.insetBy(dx: -2, dy: -2).contains(point) }) ?? true {
            how = "walking"
            found = markerByWalking(web: web, el: el, to: point)
        }
        if found == nil, role(el) == "AXStaticText",
           let r = paramValue(web, "AXTextMarkerRangeForUIElement", el), CFGetTypeID(r) == AXTextMarkerRangeGetTypeID() {
            how = "element start"
            found = AXTextMarkerRangeCopyStartMarker(r as! AXTextMarkerRange)
        }
        guard let marker = found else {
            if Self.debugMarkers {
                let kids = children(el).prefix(6).map { "\(role($0) ?? "?")\(frame($0).map { " \(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "")" }
                Log.write("grab: no marker (\(role(el) ?? "?") \(frame(el).map { "\($0)" } ?? "") at \(point), \(children(el).count) kids: \(kids.joined(separator: "; ")))")
            }
            return nil
        }
        if Self.debugMarkers {
            let word = paramValue(web, "AXNextWordEndTextMarkerForTextMarker", marker)
                .flatMap { paramValue(web, "AXTextMarkerRangeForUnorderedTextMarkers", [marker, $0] as CFArray) }
                .flatMap { paramString(web, "AXStringForTextMarkerRange", $0) } ?? "?"
            Log.write("grab: marker by \(how), word there \(Log.quote(word, 30)), element \(Log.quote(string(el, kAXValueAttribute) ?? "", 30))")
        }
        var range: CFTypeRef?
        switch unit {
        case .sentence:
            range = paramValue(web, "AXSentenceTextMarkerRangeForTextMarker", marker)
        case .paragraph:
            // Take the first candidate that actually yields text.
            let candidates: [() -> CFTypeRef?] = [
                { self.paramValue(web, "AXParagraphTextMarkerRangeForTextMarker", marker) },
                { self.paragraphAround(marker, web: web) },
                { self.blockRange(of: el, web: web) },
                { self.paramValue(web, "AXTextMarkerRangeForUIElement", el) },
                { self.paramValue(el, "AXTextMarkerRangeForUIElement", el) },
            ]
            let t0 = Date()
            for (n, make) in candidates.enumerated() {
                defer { if Self.debugMarkers, range != nil || n == candidates.count - 1 { Log.write("grab: paragraph range from way \(n + 1) in \(Int(Date().timeIntervalSince(t0) * 1000)) ms") } }
                guard let r = make() else { continue }
                let t = paramString(web, "AXStringForTextMarkerRange", r) ?? paramString(el, "AXStringForTextMarkerRange", r)
                // Real words only: a tap beside a list item can come back as just
                // its bullet ("•"), which was then read instead of the paragraph.
                if let t, t.contains(where: { $0.isLetter || $0.isNumber }) { range = r; break }
            }
        case .fromHere:
            let sentence = paramValue(web, "AXSentenceTextMarkerRangeForTextMarker", marker)
            let start: CFTypeRef = sentence.map { AXTextMarkerRangeCopyStartMarker($0 as! AXTextMarkerRange) } ?? marker
            if let (_, end) = boundaryMarkers(of: el, web: web) {
                range = AXTextMarkerRangeCreate(nil, start as! AXTextMarker, end as! AXTextMarker)
            }
        case .window:
            if let start = attr(web, "AXStartTextMarker"), let end = attr(web, "AXEndTextMarker") {
                range = AXTextMarkerRangeCreate(nil, start as! AXTextMarker, end as! AXTextMarker)
            }
        case .section:
            // Join the section's blocks with line breaks so a heading isn't glued to its text.
            guard let (r, text) = sectionRange(of: el, web: web) else { return nil }
            var grab = Grab(text: String(text.prefix(maxChars)), frame: paramRect(web, "AXBoundsForTextMarkerRange", r), source: "web section")
            grab.locator = webLocator(web: web, start: AXTextMarkerRangeCopyStartMarker(r as! AXTextMarkerRange), element: el, wholePage: false)
            return grab
        case .visible:
            let text = visibleText(web: web)
            return text.isEmpty ? nil : Grab(text: text, frame: nil, source: "web visible")
        case .selection:
            return nil
        }
        guard let range, var text = paramString(web, "AXStringForTextMarkerRange", range) else {
            if Self.debugMarkers { Log.write("grab: no \(unit.rawValue) text at the marker") }
            return nil
        }
        text = String(text.prefix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let rect = [.paragraph, .sentence, .section].contains(unit) ? paramRect(web, "AXBoundsForTextMarkerRange", range) : nil
        var grab = Grab(text: text, frame: rect, source: "web text markers")
        if CFGetTypeID(range) == AXTextMarkerRangeGetTypeID() {
            grab.locator = webLocator(web: web, start: AXTextMarkerRangeCopyStartMarker(range as! AXTextMarkerRange), element: el,
                                      wholePage: unit == .fromHere || unit == .window)
        }
        let t1 = Date()
        defer { if Self.debugMarkers { Log.write("grab: neighbour paragraphs in \(Int(Date().timeIntervalSince(t1) * 1000)) ms") } }
        let run = unit == .paragraph ? runUnderPointer(el, at: point) : el
        if unit == .paragraph, let n = blockNeighbours(of: run, tappedAt: wordOffset(in: run, at: point)) {
            // Chromium ends "the paragraph" at inline code (and some other inline
            // elements), which lost the rest of the sentence every time. The page's
            // own block holding the pointer has it all: use it when it contains
            // what Chromium returned.
            if let whole = n.current, normalizedWord(whole).contains(normalizedWord(text)) {
                grab.text = whole
                grab.tapAt = n.tapAt
            } else if let whole = n.current, let tap = n.tapAt {
                // A numbered item: Chromium's text has its "2." in front.
                let r = (text as NSString).range(of: whole)
                if r.location != NSNotFound {
                    grab.tapAt = r.location + tap
                } else if !normalizedWord(text).contains(normalizedWord(whole)), let own = paramValue(web, "AXTextMarkerRangeForUIElement", el),
                          CFGetTypeID(own) == AXTextMarkerRangeGetTypeID() {
                    // Chromium answered with another paragraph than the one under
                    // the pointer (a card's button, the next row's date).
                    Log.write("grab: Chromium's paragraph \(Log.quote(text)) isn't the one under the pointer; using \(Log.quote(whole))")
                    grab.text = whole
                    grab.tapAt = tap
                    grab.frame = frame(el)
                    grab.locator = webLocator(web: web, start: AXTextMarkerRangeCopyStartMarker(own as! AXTextMarkerRange), element: el, wholePage: false)
                }
            }
            grab.before = n.before
            // A tap between lines starts "below" at the tapped paragraph itself.
            var after = n.after.components(separatedBy: "\n")
            if let first = after.first, normalizedWord(first) == normalizedWord(text) { after.removeFirst() }
            grab.after = after.joined(separator: "\n")
        } else if unit == .paragraph, CFGetTypeID(range) == AXTextMarkerRangeGetTypeID(),
           let (docStart, docEnd) = boundaryMarkers(of: el, web: web) {
            let r = range as! AXTextMarkerRange
            grab.before = paramString(web, "AXStringForTextMarkerRange",
                                      AXTextMarkerRangeCreate(nil, docStart as! AXTextMarker, AXTextMarkerRangeCopyStartMarker(r))).map { String($0.suffix(30_000)) }
            grab.after = paramString(web, "AXStringForTextMarkerRange",
                                     AXTextMarkerRangeCreate(nil, AXTextMarkerRangeCopyEndMarker(r), docEnd as! AXTextMarker)).map { String($0.prefix(maxChars)) }
        }
        return grab
    }

    /// True when these children are a container's, not a paragraph's: they
    /// include lists, tables or headings, or two or more paragraph-sized groups.
    /// (A reply's container can also hold a loose line like "Created 4 files";
    /// that alone used to make the whole reply count as one paragraph.)
    private func holdsBlocks(_ kids: [AXUIElement]) -> Bool {
        let blockRoles: Set<String> = ["AXList", "AXTable", "AXGrid", "AXOutline", "AXHeading", "AXRow"]
        var paragraphs = 0
        for k in kids {
            let r = role(k) ?? ""
            if blockRoles.contains(r) { return true }
            guard r == "AXGroup" else { continue }
            let own = children(k).filter { role($0) == "AXStaticText" }.compactMap { string($0, kAXValueAttribute) }.joined()
            if own.count > 60 { paragraphs += 1 }
            if paragraphs >= 2 { return true }
        }
        return false
    }

    /// The text range of the paragraph holding `el`: climbs out of links into
    /// the enclosing block, but only while that block holds nothing except
    /// inline text, so a list row or a card never counts as one paragraph.
    private func blockRange(of el: AXUIElement, web: AXUIElement) -> CFTypeRef? {
        let inline: Set<String> = ["AXStaticText", "AXLink", "AXImage"]
        var best: CFTypeRef?
        var cur = el
        for _ in 0..<4 {
            guard let parent = attrElement(cur, kAXParentAttribute), let r = role(parent), r != "AXWebArea" else { break }
            if r == "AXLink" { cur = parent; continue }
            guard children(parent).allSatisfy({ inline.contains(role($0) ?? "") }),
                  let range = paramValue(web, "AXTextMarkerRangeForUIElement", parent),
                  let t = paramString(web, "AXStringForTextMarkerRange", range), t.count < 4000 else { break }
            best = range
            cur = parent
        }
        return best
    }

    /// The blocks before and after the one holding `el`, one per line, kept
    /// inside the post or message it belongs to (an `article`, else the page's
    /// main area), so "paragraphs above / below" never runs into the rest of
    /// the chat, the sidebar or the message box.
    /// The element reading "to the end" stays inside: the reply or post
    /// (`article`), the conversation (`feed`, else the main area), or the page.
    /// Side panels, the message box and other panes are outside the first two.
    func readBoundary(of el: AXUIElement, scope: ReadScope) -> AXUIElement? {
        var cur = el
        var main: AXUIElement?
        for _ in 0..<60 {
            guard let parent = attrElement(cur, kAXParentAttribute) else { break }
            let sub = string(parent, kAXSubroleAttribute)
            if role(parent) == "AXWebArea" { return main ?? parent }
            switch scope {
            case .message:
                if sub == "AXDocumentArticle" || sub == "AXLandmarkMain" { return parent }
            case .conversation:
                if sub == "AXApplicationGroup", string(parent, "AXRoleDescription") == "feed" { return parent }
                if sub == "AXLandmarkMain" { main = main ?? parent }
            case .page:
                break
            }
            cur = parent
        }
        return main
    }

    /// `tappedAt`: the tapped word's place in `el`; comes back as its place in `current`.
    func blockNeighbours(of el: AXUIElement, tappedAt: Int? = nil) -> (before: String, current: String?, after: String, tapAt: Int?)? {
        guard let boundary = readBoundary(of: el, scope: readScope) else { return nil }
        // el and its ancestors up to the boundary, to place a tap that landed
        // between lines or on a tool row.
        var chain: [AXUIElement] = []
        var up: AXUIElement? = el
        while let u = up, !CFEqual(u, boundary), chain.count < 30 { chain.append(u); up = attrElement(u, kAXParentAttribute) }
        var startAt: Int?
        let inline: Set<String> = ["AXStaticText", "AXLink", "AXImage", "AXListMarker"]
        let skip: Set<String> = ["AXButton", "AXTextField", "AXTextArea", "AXComboBox", "AXCheckBox", "AXRadioButton",
                                 "AXPopUpButton", "AXMenuButton", "AXToolbar", "AXMenu", "AXImage"]
        var blocks: [String] = []
        var current: Int?
        var tapAt: Int?
        /// Stands where `el`'s own text begins while a block is put together.
        let mark = "\u{E000}"
        var visited = 0
        func text(_ e: AXUIElement, holds: inout Bool) -> String {
            visited += 1
            if CFEqual(e, el) { holds = true }
            if role(e) == "AXStaticText" { return (CFEqual(e, el) ? mark : "") + (string(e, kAXValueAttribute) ?? "") }
            let r = role(e)
            if r == "AXListMarker" { return "" }
            // A button inside a sentence (Claude shows file names that way) is
            // part of the sentence: read its label. Other controls stay silent.
            if r == "AXButton" {
                let inner = children(e).map { text($0, holds: &holds) }.joined()
                let label = inner.isEmpty ? (string(e, kAXTitleAttribute) ?? string(e, kAXDescriptionAttribute) ?? "") : inner
                return label.isEmpty ? "" : " " + label + " "  // not glued to the words around it
            }
            if skip.contains(r ?? "") { return "" }
            return readingChildren(e, role: r).map { text($0, holds: &holds) }.joined()
        }
        /// A table, row by row, each value with its column's name.
        func walkTable(_ table: AXUIElement, rows: [AXUIElement]) {
            var tapped: Int?
            let cells = rows.enumerated().map { i, row in
                var holds = CFEqual(row, el)
                let texts = children(row).map { text($0, holds: &holds).replacingOccurrences(of: mark, with: "") }
                if holds, tapped == nil { tapped = i }
                return texts
            }
            for (i, line) in TableSpeech.lines(cells, header: hasColumnNames(table, rows: rows)).enumerated() {
                if i == tapped, current == nil { current = blocks.count } else if line.isEmpty { continue }
                blocks.append(line)
            }
        }
        func walk(_ e: AXUIElement) {
            guard visited < 12000 else { return }
            visited += 1
            let r = role(e) ?? ""
            // An editable area holding the tapped text is what's being read (a
            // document editor, like Claude's doc panel): go into it. Other text
            // boxes (a message being typed) and controls are skipped.
            let editable = r == "AXTextArea" || r == "AXTextField"
            let holdsTap = (skip.contains(r) || editable) && chain.contains { CFEqual($0, e) }
            if startAt == nil, current == nil, CFEqual(e, el) || (holdsTap && !editable) {
                startAt = blocks.count
            }
            if skip.contains(r), !(editable && holdsTap) { return }
            // Status pop-ups and alerts shown inside the page ("… reloaded",
            // "Received message from …") aren't part of what you're reading.
            if r == "AXGroup", let sub = string(e, kAXSubroleAttribute),
               ["AXApplicationStatus", "AXApplicationAlert", "AXApplicationAlertDialog", "AXApplicationLog", "AXApplicationTimer", "AXApplicationMarquee"].contains(sub) {
                return
            }
            let kids = readingChildren(e, role: r)
            if r == "AXTable" || r == "AXGrid", !kids.isEmpty, kids.allSatisfy({ role($0) == "AXRow" }) {
                walkTable(e, rows: kids)
                return
            }
            // A block that has its own text runs is one paragraph, whatever
            // inline groups (bold, code, links) sit between those runs.
            let ownText = kids.contains { role($0) == "AXStaticText" && !(string($0, kAXValueAttribute) ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
                && !holdsBlocks(kids)
            let leaf = r == "AXHeading" || r == "AXRow" || r == "AXStaticText" || ownText
                || (!kids.isEmpty && kids.allSatisfy { inline.contains(role($0) ?? "") })
            if leaf {
                var holds = false
                let t = r == "AXRow"
                    ? kids.map { var h = false; let s = text($0, holds: &h); if h { holds = true }; return s }
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: ", ")
                    : text(e, holds: &holds)
                var clean = t.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                if let m = clean.range(of: mark) {
                    if let tappedAt { tapAt = clean[..<m.lowerBound].utf16.count + tappedAt }
                    clean.removeSubrange(m)
                }
                if holds, current == nil { current = blocks.count; blocks.append(clean); return }
                if !clean.isEmpty { blocks.append(clean) }
                return
            }
            kids.forEach(walk)
        }
        walk(boundary)
        guard visited < 12000 else { Log.write("blocks: gave up after \(visited) elements"); return nil }
        if current == nil, startAt == nil { Log.write("blocks: the tapped element wasn't found among \(blocks.count) blocks") }
        if let i = current { return (blocks[..<i].joined(separator: "\n"), blocks[i], blocks[(i + 1)...].joined(separator: "\n"), tapAt) }
        guard let i = startAt else { return nil }
        return (blocks[..<i].joined(separator: "\n"), nil, blocks[i...].joined(separator: "\n"), nil)
    }

    /// Start and end of the text reading stays inside (see `readBoundary`).
    private func boundaryMarkers(of el: AXUIElement, web: AXUIElement) -> (CFTypeRef, CFTypeRef)? {
        if let b = readBoundary(of: el, scope: readScope), !CFEqual(b, web),
           let r = paramValue(web, "AXTextMarkerRangeForUIElement", b), CFGetTypeID(r) == AXTextMarkerRangeGetTypeID() {
            return (AXTextMarkerRangeCopyStartMarker(r as! AXTextMarkerRange), AXTextMarkerRangeCopyEndMarker(r as! AXTextMarkerRange))
        }
        guard let start = attr(web, "AXStartTextMarker"), let end = attr(web, "AXEndTextMarker") else { return nil }
        return (start, end)
    }

    /// The heading-to-heading run of blocks around `el`: find the nearest
    /// ancestor that has headings among its children, then take the children
    /// from the heading before the pointer up to the next heading.
    private func sectionRange(of el: AXUIElement, web: AXUIElement) -> (CFTypeRef, String)? {
        var child = el
        for _ in 0..<14 {
            guard let parent = attrElement(child, kAXParentAttribute), role(parent) != "AXWindow" else { return nil }
            let kids = children(parent)
            let isHeading = { (k: AXUIElement) in self.role(k) == "AXHeading" || self.children(k).first.map { self.role($0) == "AXHeading" } == true }
            if let at = kids.firstIndex(where: { CFEqual($0, child) }), kids.contains(where: isHeading) {
                var start = at
                while start > 0, !isHeading(kids[start]) { start -= 1 }
                var end = at
                while end + 1 < kids.count, !isHeading(kids[end + 1]) { end += 1 }
                let ranges = kids[start...end].compactMap { paramValue(web, "AXTextMarkerRangeForUIElement", $0) }
                guard let first = ranges.first, let last = ranges.last else { return nil }
                let text = ranges.compactMap { paramString(web, "AXStringForTextMarkerRange", $0)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }.joined(separator: "\n")
                let whole = AXTextMarkerRangeCreate(nil, AXTextMarkerRangeCopyStartMarker(first as! AXTextMarkerRange),
                                                    AXTextMarkerRangeCopyEndMarker(last as! AXTextMarkerRange))
                return (whole, text)
            }
            if role(parent) == "AXWebArea" { return nil }
            child = parent
        }
        return nil
    }

    /// Text on screen: the page's text pieces whose frames fall inside the
    /// visible part of the page, in reading order. Pieces on the same line or
    /// in the same paragraph are joined with spaces, separate blocks with breaks.
    private func visibleText(web: AXUIElement) -> String {
        guard var rect = frame(web) else { return "" }
        if let window = attrElement(web, kAXWindowAttribute), let wf = frame(window) { rect = rect.intersection(wf) }
        guard rect.width > 0, rect.height > 0 else { return "" }
        var pieces: [(String, CGRect)] = []
        var visited = 0
        func walk(_ el: AXUIElement) {
            guard visited < 6000 else { return }
            visited += 1
            if role(el) == "AXStaticText" {
                if let f = frame(el), f.intersects(rect), let t = string(el, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                    pieces.append((t, f))
                }
                return
            }
            // Skip whole subtrees that are scrolled out of view.
            if let f = frame(el), f.height > 0, !f.intersects(rect) { return }
            for c in readingChildren(el, role: role(el)) { walk(c) }
        }
        walk(web)
        var out = ""
        var prev: CGRect?
        for (t, f) in pieces {
            if let p = prev {
                let sameLine = abs(f.minY - p.minY) < p.height * 0.5
                let wrapped = f.minY - p.maxY < p.height * 0.6 && f.minY > p.minY
                out += sameLine || wrapped ? " " : "\n"
            }
            out += t
            prev = f
        }
        return out
    }

    /// Chromium has no paragraph-range call, but it can find paragraph edges.
    private func paragraphAround(_ marker: CFTypeRef, web: AXUIElement) -> CFTypeRef? {
        // Step one forward first so a marker sitting on a paragraph start stays in that paragraph.
        let probe = paramValue(web, "AXNextTextMarkerForTextMarker", marker) ?? marker
        guard let start = paramValue(web, "AXPreviousParagraphStartTextMarkerForTextMarker", probe),
              let end = paramValue(web, "AXNextParagraphEndTextMarkerForTextMarker", marker) else { return nil }
        return AXTextMarkerRangeCreate(nil, start as! AXTextMarker, end as! AXTextMarker)
    }

    /// The text marker nearest `point`: step through the lines of the element
    /// under the pointer, then through the words of the matching line.
    private func markerByWalking(web: AXUIElement, el: AXUIElement, to point: CGPoint) -> CFTypeRef? {
        guard let elRange = paramValue(web, "AXTextMarkerRangeForUIElement", el) else { return nil }
        let elEnd = AXTextMarkerRangeCopyEndMarker(elRange as! AXTextMarkerRange)
        var m: CFTypeRef = AXTextMarkerRangeCopyStartMarker(elRange as! AXTextMarkerRange)
        // Stay inside the element: Chromium's "next line" runs on past its end.
        let budget = (paramString(web, "AXStringForTextMarkerRange", elRange)?.count ?? 0) + 2
        var walked = 0
        for _ in 0..<400 {
            guard let line = paramValue(web, "AXLineTextMarkerRangeForTextMarker", m),
                  let box = paramRect(web, "AXBoundsForTextMarkerRange", line) else { break }
            let lineStart = AXTextMarkerRangeCopyStartMarker(line as! AXTextMarkerRange)
            walked += paramString(web, "AXStringForTextMarkerRange", line)?.count ?? 0
            if walked > budget + 40 { break }
            // A "line" taller than a few lines of text is a placeholder whose box
            // is the whole panel (Claude's hidden "Loading..." at the top of the
            // chat): it contains every point, so it was picked for every tap.
            if box.height <= 80, point.y <= box.maxY + 2, point.y >= box.minY - 40 {
                return wordMarker(web: web, from: lineStart, lineEnd: AXTextMarkerRangeCopyEndMarker(line as! AXTextMarkerRange), x: point.x) ?? lineStart
            }
            // Next line: one past this line's end, staying inside the element.
            let lineEnd = AXTextMarkerRangeCopyEndMarker(line as! AXTextMarkerRange)
            guard let next = paramValue(web, "AXNextTextMarkerForTextMarker", lineEnd),
                  let check = paramValue(web, "AXTextMarkerRangeForUnorderedTextMarkers", [next, elEnd] as CFArray),
                  (paramString(web, "AXStringForTextMarkerRange", check)?.isEmpty == false) else { break }
            m = next
        }
        return nil  // never reached the pointer's line; let the caller fall back
    }

    private func wordMarker(web: AXUIElement, from start: AXTextMarker, lineEnd: AXTextMarker, x: CGFloat) -> CFTypeRef? {
        var m: CFTypeRef = start
        for _ in 0..<60 {
            guard let wordEnd = paramValue(web, "AXNextWordEndTextMarkerForTextMarker", m),
                  let word = paramValue(web, "AXTextMarkerRangeForUnorderedTextMarkers", [m, wordEnd] as CFArray),
                  let box = paramRect(web, "AXBoundsForTextMarkerRange", word) else { return m }
            if box.maxX >= x { return wordEnd }
            if CFEqual(wordEnd, lineEnd) { return m }
            m = wordEnd
        }
        return m
    }

    /// The piece of text really under `point`. Bold words or a link that wrap
    /// onto the next line have a box covering the text around them too, and the
    /// hit test then names them. When none of `el`'s own words is there, look at
    /// the other pieces of its paragraph.
    private func runUnderPointer(_ el: AXUIElement, at point: CGPoint) -> AXUIElement {
        func isUnder(_ e: AXUIElement) -> Bool {
            guard let i = wordOffset(in: e, at: point), let text = string(e, kAXValueAttribute) as NSString? else { return false }
            let word = text.rangeOfCharacter(from: .whitespacesAndNewlines, range: NSRange(location: i, length: text.length - i))
            let end = word.location == NSNotFound ? text.length : word.location
            return textBounds(e, NSRange(location: i, length: max(1, end - i)))?.insetBy(dx: -4, dy: -3).contains(point) ?? false
        }
        guard role(el) == "AXStaticText", !isUnder(el) else { return el }
        var block = el
        for _ in 0..<3 {
            guard let parent = attrElement(block, kAXParentAttribute), role(parent) != "AXWebArea" else { break }
            block = parent
            let kids = children(block)
            guard kids.count < 200 else { break }
            let pieces = kids.flatMap { role($0) == "AXStaticText" ? [$0] : children($0).filter { role($0) == "AXStaticText" } }
            if let hit = pieces.first(where: { frame($0)?.insetBy(dx: -4, dy: -3).contains(point) == true && isUnder($0) }) { return hit }
        }
        return el
    }

    /// Where the word under `point` starts in the text of `el` (UTF-16), found
    /// from the words' boxes: Chromium can't say which text is at a point. Beside
    /// a line, that line's nearest word; nil above or below the text.
    func wordOffset(in el: AXUIElement, at point: CGPoint) -> Int? {
        guard role(el) == "AXStaticText", let value = string(el, kAXValueAttribute), let f = frame(el),
              point.y > f.minY - 6, point.y < f.maxY + 6 else { return nil }
        let text = value as NSString
        var words: [NSRange] = []
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: [.byWords, .substringNotRequired]) { _, r, _, _ in words.append(r) }
        // The last word that starts at or before the point, in reading order.
        var low = 0, high = words.count
        while low < high {
            let mid = (low + high) / 2
            guard let box = textBounds(el, words[mid]) else { return nil }
            let onLine = point.y >= box.minY - 4 && point.y <= box.maxY + 4
            if onLine ? box.minX <= point.x : box.midY < point.y { low = mid + 1 } else { high = mid }
        }
        guard !words.isEmpty else { return nil }
        // Left of a line, the last word before the point is on the line above.
        if low > 0, low < words.count, let box = textBounds(el, words[low - 1]), box.maxY + 4 < point.y,
           let next = textBounds(el, words[low]), point.y >= next.minY - 4 { return words[low].location }
        return words[max(0, low - 1)].location
    }

    /// Native text views (Notes, Mail, TextEdit, Xcode…): index under the pointer → unit.
    private func textAreaGrab(_ unit: GrabUnit, el: AXUIElement, at point: CGPoint) -> Grab? {
        guard let full = string(el, kAXValueAttribute), full.count > 0,
              let rangeValue = paramValue(el, kAXRangeForPositionParameterizedAttribute, axPoint(point)) else { return nil }
        var r = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &r) else { return nil }
        let u: TextUnits.Unit = switch unit {
        case .sentence: .sentence
        case .paragraph: .paragraph
        case .fromHere: .fromHere
        case .section: .section
        default: .all
        }
        let ns = TextUnits.range(of: u, in: full, at: r.location)
        let text = (full as NSString).substring(with: ns).trimmingCharacters(in: .whitespacesAndNewlines)
        var cf = CFRange(location: ns.location, length: ns.length)
        let rect = AXValueCreate(.cfRange, &cf).flatMap { paramRect(el, kAXBoundsForRangeParameterizedAttribute, $0) }
        guard !text.isEmpty else { return nil }
        var grab = Grab(text: String(text.prefix(maxChars)), frame: rect, source: "text view")
        grab.locator = textViewLocator(el, text: full, start: ns.location)
        if unit == .paragraph {
            let s = full as NSString
            let lead = s.substring(with: ns).prefix { $0.isWhitespace }.utf16.count
            grab.tapAt = max(0, r.location - ns.location - lead)
            grab.before = String(s.substring(to: ns.location).suffix(30_000))
            grab.after = String(s.substring(from: NSMaxRange(ns)).prefix(maxChars))
        }
        return grab
    }

    /// Anything else: the element's own text, widened to its container when that
    /// is still paragraph-sized (a text run inside a list item, a label in a cell…).
    private func elementGrab(_ unit: GrabUnit, el: AXUIElement) -> Grab? {
        var best = el
        var text = ownText(el)
        var current = el
        for _ in 0..<3 {
            guard let parent = attrElement(current, kAXParentAttribute), role(parent) != "AXWindow" else { break }
            let t = collectText(parent, limit: 2500)
            if t.count > 2400 || t.count < text.count { break }
            best = parent
            text = t
            current = parent
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if unit == .sentence, !text.isEmpty { text = TextUnits.substring(.sentence, in: text, at: 0) }
        return text.isEmpty ? nil : Grab(text: text, frame: frame(best), source: "element \(role(best) ?? "?")")
    }

    private func ownText(_ el: AXUIElement) -> String {
        for key in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let s = string(el, key), !s.trimmingCharacters(in: .whitespaces).isEmpty { return s }
        }
        return ""
    }

    /// Depth-first text of an element subtree, one line per text-bearing node.
    func collectText(_ root: AXUIElement, limit: Int) -> String {
        var lines: [String] = []
        var total = 0
        var visited = 0
        func walk(_ el: AXUIElement, depth: Int) {
            guard total < limit, visited < 4000, depth < 40 else { return }
            visited += 1
            let r = role(el) ?? ""
            if ["AXStaticText", "AXTextArea", "AXTextField", "AXHeading"].contains(r) || r == "AXLink" && children(el).isEmpty {
                let t = ownText(el).trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { lines.append(t); total += t.count }
                if r != "AXHeading" { return }
            }
            for c in readingChildren(el, role: r) { walk(c, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return lines.joined(separator: "\n")
    }

    /// What auto-read compares from one second to the next.
    struct PageSnapshot {
        var app: String
        var windowID: Int
        var url: String?
        var title: String
        var text: String
        /// Text in the app's focused input field (so the user's own typing isn't read).
        var typed: String?
        /// For a chat with its own message list: the latest reply, and whether it's finished.
        var chat: ChatState?
        /// A chat app's window showing something other than a conversation
        /// (settings, a menu page): nothing there is read by itself.
        var chatAppOther = false

        var host: String? { url.flatMap { URL(string: $0)?.host } }
        /// Identifies "the same page": URL without fragment, else the window title.
        var key: String {
            guard let url, var c = URLComponents(string: url) else { return "\(app)|\(windowID)|\(title)" }
            c.fragment = nil
            return "\(app)|\(c.string ?? url)"
        }
    }

    private var webAreaCache: [Int: AXUIElement] = [:]

    /// Text of a window: its main web area via text markers, else its
    /// accessibility tree. `window` nil means the app's focused window.
    /// Which app and site is in front, without reading the page: cheap enough
    /// to check every second (the page web area is found once per window).
    func pageIdentity(pid: pid_t) -> (app: String, host: String?)? {
        let root = AXUIElementCreateApplication(pid)
        guard let win = attrElement(root, kAXFocusedWindowAttribute) else { return nil }
        let windowID = Int(CFHash(win))
        let app = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
        if webAreaCache[windowID] == nil, !identityChecked.contains(windowID) {
            identityChecked.insert(windowID)
            webAreaCache[windowID] = largestWebArea(in: win)
        }
        let url = webAreaCache[windowID].flatMap { (attr($0, "AXURL") as? URL)?.absoluteString ?? attr($0, "AXURL") as? String }
        return (app, url.flatMap { URL(string: $0)?.host })
    }
    private var identityChecked = Set<Int>()

    func pageSnapshot(pid: pid_t, window: AXUIElement? = nil) -> PageSnapshot? {
        let root = AXUIElementCreateApplication(pid)
        guard let win = window ?? attrElement(root, kAXFocusedWindowAttribute) else { return nil }
        let windowID = Int(CFHash(win))
        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
        let title = string(win, kAXTitleAttribute) ?? ""
        var focused: CFTypeRef?
        AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focused)
        let typed = focused.flatMap { f -> String? in
            let el = f as! AXUIElement
            guard ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"].contains(role(el) ?? "") else { return nil }
            return string(el, kAXValueAttribute).flatMap { $0.isEmpty ? nil : $0 }
        }

        var web = webAreaCache[windowID]
        if web == nil || webText(web!) == nil {
            web = largestWebArea(in: win)
            webAreaCache[windowID] = web
        }
        if let web, let text = webText(web) {
            let url = (attr(web, "AXURL") as? URL)?.absoluteString ?? attr(web, "AXURL") as? String
            // A chat app's conversation, when it has a container of its own:
            // without it, opening a menu or switching the sidebar counted as
            // "new text" and was read aloud.
            let chat = transcriptText(web: web, windowID: windowID)
            let chatApp = appName == "Claude" || hadTranscript.contains(windowID) || url.flatMap { URL(string: $0)?.host } == "claude.ai"
            return PageSnapshot(app: appName, windowID: windowID, url: url, title: title, text: chat ?? text, typed: typed,
                                chat: chat == nil ? nil : chatState(web: web, windowID: windowID),
                                chatAppOther: chat == nil && chatApp)
        }
        return PageSnapshot(app: appName, windowID: windowID, url: nil, title: title,
                            text: collectText(win, limit: 30_000), typed: typed)
    }

    /// The hint Claude gives screen readers at the top of its message list.
    private static let transcriptHint = "Use the up and down arrow keys to move between messages"
    private var transcriptCache: [Int: AXUIElement] = [:]
    private var transcriptSearched: [Int: Date] = [:]
    private var hadTranscript = Set<Int>()

    /// The text of just the conversation (no sidebar, menus or message box),
    /// for apps that mark their message list. Nil when there's no such list.
    func transcriptText(web: AXUIElement, windowID: Int) -> String? {
        func text(of el: AXUIElement) -> String? {
            // U+FFFC marks embedded objects (buttons, blocks): treat as line breaks.
            guard let raw = textInside(el, web: web)?.replacingOccurrences(of: "\u{FFFC}", with: "\n") else { return nil }
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.hasPrefix(Self.transcriptHint) ? t : nil
        }
        if let cached = transcriptCache[windowID] {
            if let t = text(of: cached) { return t }
            transcriptCache[windowID] = nil  // the app rebuilt its page
        }
        // Looking for it walks the page: at most once every few seconds.
        // (A window that had a message list gets it back quickly after a session switch.)
        let wait: TimeInterval = hadTranscript.contains(windowID) ? 0.4 : 4
        if let last = transcriptSearched[windowID], Date().timeIntervalSince(last) < wait { return nil }
        transcriptSearched[windowID] = Date()
        var queue = [web]
        var visited = 0
        var best: AXUIElement?
        while !queue.isEmpty, visited < 4000 {
            let el = queue.removeFirst()
            visited += 1
            if text(of: el) != nil {
                // The smallest container that still holds the messages: step
                // into a child only if it, too, starts with the hint and has
                // more than the hint in it.
                best = el
                queue = children(el).filter { (text(of: $0)?.count ?? 0) > Self.transcriptHint.count + 20 }
                continue
            }
            if best == nil { queue.append(contentsOf: children(el)) }
        }
        transcriptCache[windowID] = best
        if best != nil { hadTranscript.insert(windowID) }
        return best.flatMap(text)
    }

    /// The latest reply in a chat's message list.
    struct ChatState {
        /// The app says the session is still working (its sidebar row shows
        /// "Running"); nil when the app doesn't say.
        var running: Bool?
        /// The final message of the latest reply ("" when there is none yet).
        var final: String
        /// Minutes since it finished, when a time line shows under it.
        var age: Int?
        /// Debug: how the message list ends.
        var tail = ""
        /// Finds the words of `final` on screen, for the follow-along highlight.
        var locator: WordLocator?
    }

    private var currentRowCache: [Int: AXUIElement] = [:]
    private var currentRowSearched: [Int: (at: Date, misses: Int)] = [:]

    /// Whether the session on screen is still working, from its sidebar row
    /// (the row marked as the current page ends with "Running" while it works).
    func sessionRunning(web: AXUIElement, windowID: Int) -> Bool? {
        func isCurrent(_ el: AXUIElement) -> Bool { string(el, "AXARIACurrent") == "page" }
        var row = currentRowCache[windowID].flatMap { isCurrent($0) ? $0 : nil }
        if row == nil {
            // Walking the page costs; quick retries right after a switch, slow
            // ones when there's no sidebar at all.
            if let last = currentRowSearched[windowID], Date().timeIntervalSince(last.at) < (last.misses < 6 ? 0.25 : 5) { return nil }
            var stack = [web]
            var visited = 0
            while let el = stack.popLast(), visited < 2500 {
                visited += 1
                let r = role(el)
                if r == "AXLink" {
                    if isCurrent(el) { row = el; break }
                    continue
                }
                if r == "AXButton" || r == "AXStaticText" { continue }
                stack.append(contentsOf: children(el).reversed())
            }
            currentRowCache[windowID] = row
            // A few misses in a row are a switch in progress; more, no sidebar.
            currentRowSearched[windowID] = (Date(), row != nil ? 0 : (currentRowSearched[windowID]?.misses ?? 0) + 1)
        }
        guard let row else { return nil }
        let title = (string(row, kAXTitleAttribute).flatMap { $0.isEmpty ? nil : $0 } ?? string(row, kAXDescriptionAttribute).flatMap { $0.isEmpty ? nil : $0 }
                     ?? textInside(row, web: web) ?? "").replacingOccurrences(of: "\u{FFFC}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return title.hasSuffix("Running")
    }

    func chatState(web: AXUIElement, windowID: Int) -> ChatState? {
        guard let container = transcriptCache[windowID],
              let list = children(container).last(where: { !children($0).isEmpty && (textInside($0, web: web)?.count ?? 0) > 60 }) else { return nil }
        func text(_ el: AXUIElement) -> String {
            (textInside(el, web: web) ?? "").replacingOccurrences(of: "\u{FFFC}", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func raw(_ el: AXUIElement) -> String { (textInside(el, web: web) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        /// Tool rows and cards start with an embedded object, not with text.
        func isWidget(_ r: String) -> Bool { r.hasPrefix("\u{FFFC}") }
        /// One paragraph-level block of a message as lines to speak.
        func lines(of block: AXUIElement) -> [String] {
            switch role(block) {
            case "AXButton":
                return []
            case "AXList":
                // A list of buttons is a widget (changed files), not text.
                return children(block).filter { item in children(item).first.map { role($0) != "AXButton" } ?? true }
                    .map { text($0) }.filter { !$0.isEmpty }
            case "AXTable":
                let rows = children(block).filter { role($0) == "AXRow" }
                return TableSpeech.lines(rows.map { children($0).map(text) }, header: hasColumnNames(block, rows: rows)).filter { !$0.isEmpty }
            default:
                let r = raw(block)
                return r.isEmpty || isWidget(r) ? [] : [text(block)]
            }
        }
        /// A message block: step through its wrappers to the paragraphs.
        func message(_ el: AXUIElement) -> String {
            var node = el
            for _ in 0..<3 {
                let kids = children(node)
                guard kids.count == 1, role(kids[0]) == "AXGroup", (string(kids[0], kAXSubroleAttribute) ?? "").isEmpty else { break }
                node = kids[0]
            }
            let kids = children(node)
            if kids.isEmpty || kids.contains(where: { role($0) == "AXStaticText" }) { return text(node) }  // one paragraph
            return kids.flatMap(lines).joined(separator: "\n")
        }
        // Only the last few items matter; long chats have hundreds. Walk back
        // from the end and stop at the first real message. The very last item
        // is a footer box (recap, buttons, a time), never the message.
        var items: [(text: String, article: Bool)] = []
        /// The page elements each item's text came from.
        var sources: [[AXUIElement]] = []
        var footer = ""
        func isMessage(_ t: String) -> Bool { !ChatFinal.isToolRow(t) && ChatFooter.split(t).age == nil }
        let all = children(list)
        scan: for (index, el) in all.enumerated().suffix(10).reversed() {
            let r = raw(el)
            if r.isEmpty { continue }
            if index == all.count - 1, role(el) == "AXGroup", children(el).count >= 3 { footer = text(el); continue }
            if isWidget(r) { continue }
            let article = string(el, kAXSubroleAttribute) == "AXDocumentArticle"
            guard article else {
                let t = message(el)
                if t.isEmpty { continue }
                items.insert((t, false), at: 0)
                sources.insert([el], at: 0)
                if isMessage(t) { break }
                continue
            }
            if r.hasPrefix("You said") { items.insert((r, true), at: 0); sources.insert([], at: 0); break }
            // A reply without tool use keeps its text inside the article,
            // after a hidden "Claude responded: …" heading; tool rows sit
            // between the paragraphs. Split it into runs of text.
            var kids = children(el)
            if kids.count == 1 { kids = children(kids[0]) }
            var blocks: [(text: String, article: Bool)] = [("Claude responded", true)]
            var blockSources: [[AXUIElement]] = [[]]
            var run: [String] = []
            var runSources: [AXUIElement] = []
            func flush() {
                if !run.isEmpty { blocks.append((run.joined(separator: "\n"), false)); blockSources.append(runSources) }
                run = []
                runSources = []
            }
            for kid in kids {
                let kr = raw(kid)
                if kr.isEmpty { continue }
                if role(kid) == "AXHeading", kr.hasPrefix("Claude responded") { continue }
                if role(kid) == "AXButton" || isWidget(kr) || ChatFinal.isToolRow(kr) { flush(); continue }
                let l = lines(of: kid)
                if !l.isEmpty { run.append(contentsOf: l); runSources.append(kid) }
            }
            flush()
            items.insert(contentsOf: blocks, at: 0)
            sources.insert(contentsOf: blockSources, at: 0)
            if blocks.contains(where: { !$0.article && isMessage($0.text) }) { break scan }
        }
        if !footer.isEmpty { items.append((footer, false)) }
        guard !items.isEmpty else { return nil }
        let picked = ChatFinal.pick(items, footer: !footer.isEmpty)
        let tail = items.suffix(3).map { "[\($0.article ? "article" : "block") \($0.text.count)] …" + $0.text.suffix(50).replacingOccurrences(of: "\n", with: "⏎") }.joined(separator: "  ")
        let from = items.indices.last { items[$0].text.trimmingCharacters(in: .whitespacesAndNewlines) == picked.final && $0 < sources.count }
            .map { sources[$0] } ?? []
        return ChatState(running: sessionRunning(web: web, windowID: windowID), final: picked.final, age: picked.age, tail: tail,
                         locator: from.isEmpty ? nil : elementsLocator(web: web, roots: from, column: list))
    }

    private func webText(_ web: AXUIElement) -> String? {
        guard let start = attr(web, "AXStartTextMarker"), let end = attr(web, "AXEndTextMarker") else { return nil }
        return paramString(web, "AXStringForTextMarkerRange", AXTextMarkerRangeCreate(nil, start as! AXTextMarker, end as! AXTextMarker))
    }

    /// Apps like Claude wrap their content in an inner web area; take the one with the most text.
    private func largestWebArea(in win: AXUIElement) -> AXUIElement? {
        var best: (AXUIElement, Int)?
        var queue = [win]
        var visited = 0
        while !queue.isEmpty, visited < 2500 {
            let el = queue.removeFirst()
            visited += 1
            if role(el) == "AXWebArea" {
                let text = webText(el)
                let n = text?.count ?? 0
                // A chat app can show another page beside the chat (Claude's
                // browser pane): the chat is the page we want, however long
                // the other one is.
                if text?.contains(Self.transcriptHint) == true { return el }
                if n > (best?.1 ?? -1) { best = (el, n) }
                if n >= 200 { continue }  // a real page; don't look inside it
            }
            queue.append(contentsOf: children(el))
        }
        return best?.0
    }

    /// Whole text of the web page in the named app's front window (for --summarize-app).
    func pageText(inApp name: String) -> String? { pageInfo(inApp: name)?.text }

    func pageInfo(inApp name: String) -> (text: String, url: String?)? {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.localizedName == name }
        guard let app = apps.first(where: { $0.activationPolicy == .regular }) ?? apps.first else { return nil }
        enableWebAccessibility(pid: app.processIdentifier)
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let win = attrElement(root, kAXFocusedWindowAttribute) ?? (attr(root, kAXWindowsAttribute) as? [AXUIElement])?.first else { return nil }
        var queue = [win]
        var visited = 0
        while !queue.isEmpty, visited < 3000 {
            let el = queue.removeFirst()
            visited += 1
            if role(el) == "AXWebArea", let start = attr(el, "AXStartTextMarker"), let end = attr(el, "AXEndTextMarker") {
                let range = AXTextMarkerRangeCreate(nil, start as! AXTextMarker, end as! AXTextMarker)
                guard let text = paramString(el, "AXStringForTextMarkerRange", range) else { return nil }
                return (text, (attr(el, "AXURL") as? URL)?.absoluteString ?? attr(el, "AXURL") as? String)
            }
            queue.append(contentsOf: children(el))
        }
        return nil
    }

    /// The static text containing `needle` in the named app's front window (debug).
    func findText(inApp name: String, needle: String) -> AXUIElement? {
        // "pid:123" targets one process (e.g. a test browser beside the user's own).
        let named = NSWorkspace.shared.runningApplications.filter {
            name.hasPrefix("pid:") ? "pid:\($0.processIdentifier)" == name : $0.localizedName == name
        }
        guard !named.isEmpty else { Log.write("findText: no app \(name)"); return nil }
        named.forEach { enableWebAccessibility(pid: $0.processIdentifier) }
        if name.hasPrefix("pid:") {
            // Test browsers only: plain Chrome builds its page tree for this request.
            named.forEach { AXUIElementSetAttributeValue(AXUIElementCreateApplication($0.processIdentifier), "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
        }
        usleep(800_000)
        // Every app of that name (a test browser may run beside the user's own).
        let wins = named.flatMap { (attr(AXUIElementCreateApplication($0.processIdentifier), kAXWindowsAttribute) as? [AXUIElement]) ?? [] }
        var found: AXUIElement?
        var visited = 0
        func walk(_ el: AXUIElement) {
            guard found == nil, visited < 40000 else { return }
            visited += 1
            if role(el) == "AXStaticText", let v = string(el, kAXValueAttribute) {
                if needle == "*" ? (v.count > 80 && (frame(el)?.minY ?? 0) > 150) : v.contains(needle) { found = el }
                return
            }
            for c in children(el) { walk(c) }
        }
        wins.forEach(walk)
        Log.write("findText: \(wins.count) windows, visited \(visited)")
        return found
    }

    /// Text of everything inside `el` (web content), via its text-marker range.
    func textInside(_ el: AXUIElement, web: AXUIElement) -> String? {
        guard let range = paramValue(web, "AXTextMarkerRangeForUIElement", el) else { return nil }
        return paramString(web, "AXStringForTextMarkerRange", range)
    }

    /// Debug: how the named app marks assistant messages (the hidden
    /// "Claude responded:" labels) and what surrounds the last ones.
    func messageProbe(inApp name: String) -> String {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.localizedName == name }
        apps.forEach { enableWebAccessibility(pid: $0.processIdentifier) }
        usleep(600_000)
        var out: [String] = []
        for app in apps {
            let wins = (attr(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) as? [AXUIElement]) ?? []
            for win in wins {
                var labels: [(el: AXUIElement, chain: [AXUIElement], web: AXUIElement?)] = []
                var visited = 0
                func walk(_ el: AXUIElement, _ chain: [AXUIElement], _ web: AXUIElement?) {
                    guard visited < 40000 else { return }
                    visited += 1
                    let r = role(el)
                    let w = r == "AXWebArea" ? el : web
                    if r == "AXStaticText" {
                        if let v = string(el, kAXValueAttribute), v.range(of: #"^(Claude responded|You said):"#, options: .regularExpression) != nil {
                            labels.append((el, chain, w))
                        }
                        return
                    }
                    for c in children(el) { walk(c, chain + [el], w) }
                }
                walk(win, [], nil)
                out.append("window “\(string(win, kAXTitleAttribute) ?? "")”: \(labels.count) labels, visited \(visited)")
                if let web = largestWebArea(in: win) {
                    let t0 = Date()
                    let t = transcriptText(web: web, windowID: Int(CFHash(win)))
                    let t1 = Date()
                    _ = transcriptText(web: web, windowID: Int(CFHash(win)))
                    out.append("  transcript: \(t.map { "\($0.count) chars" } ?? "none") found in \(Int(t1.timeIntervalSince(t0) * 1000)) ms, again in \(Int(Date().timeIntervalSince(t1) * 1000)) ms; ends “\((t ?? "").suffix(160).replacingOccurrences(of: "\n", with: "⏎"))”")
                }
                for l in labels.suffix(3) {
                    out.append("  label “\((string(l.el, kAXValueAttribute) ?? "").prefix(70))” frame \(frame(l.el).map { "\($0)" } ?? "nil")")
                    for (depth, a) in l.chain.reversed().prefix(7).enumerated() {
                        let t = l.web.flatMap { textInside(a, web: $0) } ?? ""
                        out.append("    up\(depth + 1) \(role(a) ?? "?")/\(string(a, kAXSubroleAttribute) ?? "") kids \(children(a).count) chars \(t.count) “\(t.prefix(60).replacingOccurrences(of: "\n", with: "⏎"))” … “\(t.suffix(50).replacingOccurrences(of: "\n", with: "⏎"))”")
                    }
                }
            }
        }
        return out.joined(separator: "\n")
    }

    /// Test rig: the clickable rows of the named app's sidebar (links and
    /// buttons left of x = `maxX`), so a test can open sessions without the pointer.
    func sidebarItems(inApp name: String, maxX: CGFloat = 520, minWidth: CGFloat = 60) -> [(title: String, role: String, element: AXUIElement)] {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.localizedName == name }
        apps.forEach { enableWebAccessibility(pid: $0.processIdentifier) }
        var out: [(String, String, AXUIElement)] = []
        for app in apps {
            for win in (attr(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
                guard let web = largestWebArea(in: win), let wf = frame(win) else { continue }
                var visited = 0
                func walk(_ el: AXUIElement) {
                    guard visited < 6000 else { return }
                    visited += 1
                    let r = role(el) ?? ""
                    if r == "AXLink" || r == "AXButton" {
                        if let f = frame(el), f.minX < wf.minX + maxX, f.width > minWidth {
                            let t = (string(el, kAXTitleAttribute).flatMap { $0.isEmpty ? nil : $0 } ?? string(el, kAXDescriptionAttribute).flatMap { $0.isEmpty ? nil : $0 }
                                     ?? textInside(el, web: web) ?? "").replacingOccurrences(of: "\u{FFFC}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                            if t.count >= (minWidth == 0 ? 0 : 3), t.count <= 400 { out.append((t, r, el)) }
                        }
                        return
                    }
                    for c in children(el) { walk(c) }
                }
                walk(web)
            }
        }
        return out
    }

    /// Debug: every link and button in the app's windows with its place and URL.
    func controlsProbe(inApp name: String) -> String {
        var out: [String] = []
        for item in sidebarItems(inApp: name, maxX: 100000, minWidth: 0) {
            let f = frame(item.element) ?? .zero
            let url = (attr(item.element, kAXURLAttribute) as? URL)?.absoluteString ?? ""
            let sel = attr(item.element, kAXSelectedAttribute) as? Bool
            let cur = string(item.element, "AXARIACurrent") ?? ""
            out.append("  \(item.role) x=\(Int(f.minX)) y=\(Int(f.minY)) w=\(Int(f.width)) “\(item.title.prefix(80))” \(url.suffix(50)) sel=\(sel.map(String.init) ?? "-") cur=\(cur)")
        }
        return out.joined(separator: "\n")
    }

    /// Test rig: the sidebar row of the session that's open now.
    func currentSidebarElement(inApp name: String) -> (title: String, element: AXUIElement)? {
        sidebarItems(inApp: name).first { string($0.element, "AXARIACurrent") == "page" }.map { ($0.title, $0.element) }
    }

    func press(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    /// Test rig: opens the sidebar row whose title contains `needle` (AXPress; the pointer doesn't move).
    @discardableResult
    func pressSidebarItem(inApp name: String, containing needle: String) -> String? {
        guard let item = sidebarItems(inApp: name).first(where: { $0.title.localizedCaseInsensitiveContains(needle) }) else { return nil }
        return AXUIElementPerformAction(item.element, kAXPressAction as CFString) == .success ? item.title : nil
    }

    /// Debug: the chat's message list item by item, and the buttons on the page
    /// (to tell "still working" from "finished").
    func chatProbe(inApp name: String) -> String {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.localizedName == name }
        apps.forEach { enableWebAccessibility(pid: $0.processIdentifier) }
        usleep(600_000)
        var out: [String] = []
        for app in apps {
            for win in (attr(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
                guard let web = largestWebArea(in: win) else { out.append("window: no web area"); continue }
                let id = Int(CFHash(win))
                _ = transcriptText(web: web, windowID: id)
                out.append("window url=\((attr(web, "AXURL") as? URL)?.absoluteString ?? "nil")")
                if let c = chatState(web: web, windowID: id) {
                    out.append("  chat state: running=\(c.running.map(String.init) ?? "?") age=\(c.age.map(String.init) ?? "?") min, final \(c.final.count) chars “\(c.final.prefix(90).replacingOccurrences(of: "\n", with: "⏎"))”…“\(c.final.suffix(60).replacingOccurrences(of: "\n", with: "⏎"))”")
                    let listEl = transcriptCache[id].flatMap { children($0).last }
                    let area = listEl.map { elementsLocator(web: web, roots: [$0], column: $0) }?.visibleArea()
                    out.append("  chat column: \(area.map { "x \(Int($0.minX))–\(Int($0.maxX)), y \(Int($0.minY))–\(Int($0.maxY))" } ?? "none"); whole page: \(visibleFrame(of: web).map { "x \(Int($0.minX))–\(Int($0.maxX))" } ?? "?")")
                } else { out.append("  chat state: none") }
                if let list = transcriptCache[id] {
                    func describe(_ el: AXUIElement, _ depth: Int) {
                        let t = (textInside(el, web: web) ?? "").replacingOccurrences(of: "\u{FFFC}", with: "¦").replacingOccurrences(of: "\n", with: "⏎")
                        out.append(String(repeating: "  ", count: depth) + "\(role(el) ?? "?")/\(string(el, kAXSubroleAttribute) ?? "") kids \(children(el).count) chars \(t.count) “\(t.prefix(70))”…“\(t.suffix(40))”")
                    }
                    for top in children(list) {
                        describe(top, 1)
                        let kids = children(top)
                        for k in kids.suffix(8) {
                            describe(k, 2)
                            for g in children(k).prefix(4) { describe(g, 3) }
                        }
                        // The last two real items in full depth.
                        func deep(_ el: AXUIElement, _ depth: Int) {
                            describe(el, depth)
                            if depth < 8 { for c in children(el).prefix(12) { deep(c, depth + 1) } }
                        }
                        out.append("  --- deep:")
                        for k in kids.filter({ !(textInside($0, web: web) ?? "").isEmpty }).suffix(2) { deep(k, 2) }
                    }
                } else { out.append("  no message list") }
                var buttons: [String] = []
                var visited = 0
                func walk(_ el: AXUIElement) {
                    guard visited < 6000 else { return }
                    visited += 1
                    if role(el) == "AXButton" {
                        let label = string(el, kAXDescriptionAttribute) ?? string(el, kAXTitleAttribute) ?? ""
                        if !label.isEmpty, label.count < 40 { buttons.append(label) }
                        return
                    }
                    for c in children(el) { walk(c) }
                }
                walk(web)
                out.append("  buttons (last 30 of \(buttons.count)): " + buttons.suffix(30).joined(separator: " | "))
            }
        }
        return out.joined(separator: "\n")
    }

    /// All text in the named app's windows, one text piece per line, with each
    /// piece's role path (debug, to see what gets read).
    func dumpTexts(inApp name: String) -> String {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.localizedName == name }
        guard let app = apps.first(where: { $0.activationPolicy == .regular }) else { return "" }
        enableWebAccessibility(pid: app.processIdentifier)
        usleep(800_000)  // Chromium builds its tree on first request
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var out = ""
        var visited = 0
        func walk(_ el: AXUIElement, _ path: String) {
            guard visited < 40000 else { return }
            visited += 1
            let r = role(el) ?? "?"
            if r == "AXStaticText" {
                if let v = string(el, kAXValueAttribute), !v.trimmingCharacters(in: .whitespaces).isEmpty { out += "[\(path)] \(v)\n" }
                return
            }
            let classes = (attr(el, "AXDOMClassList") as? [String])?.prefix(2).joined(separator: ".") ?? ""
            let tag = (string(el, kAXSubroleAttribute) ?? r).replacingOccurrences(of: "AX", with: "") + (classes.isEmpty ? "" : ".\(classes)")
            for c in children(el) { walk(c, String((path + ">" + tag).suffix(90))) }
        }
        let wins = (attr(root, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        wins.forEach { walk($0, "") }
        Log.write("dumpTexts: \(apps.count) apps, \(wins.count) windows, visited \(visited)")
        return out
    }

    /// Children of the ancestor `up` levels above `el`: role, subrole and text (debug).
    func describeChildren(of el: AXUIElement, up: Int) -> String {
        var cur = el
        for _ in 0..<up { if let p = attrElement(cur, kAXParentAttribute) { cur = p } }
        return children(cur).enumerated().map { i, c in
            let v = (string(c, kAXValueAttribute) ?? string(c, kAXDescriptionAttribute) ?? "").prefix(50)
            return "\(i) \(role(c) ?? "?")/\(string(c, kAXSubroleAttribute) ?? "") kids=\(children(c).count) “\(v)”"
        }.joined(separator: "\n")
    }

    /// Ancestor chain of `el` with roles, DOM classes and child counts (debug).
    func describeAncestors(_ el: AXUIElement) -> String {
        var out = ""
        var cur: AXUIElement? = el
        for depth in 0..<16 {
            guard let c = cur else { break }
            let kids = children(c)
            let classes = (attr(c, "AXDOMClassList") as? [String])?.prefix(4).joined(separator: ".") ?? ""
            let kidRoles = kids.prefix(8).map { role($0) ?? "?" }.joined(separator: ",")
            out += "\(depth) \(role(c) ?? "?")/\(string(c, kAXSubroleAttribute) ?? "")/\(string(c, "AXRoleDescription") ?? "") .\(classes) kids=\(kids.count) [\(kidRoles)]\n"
            if role(c) == "AXWebArea" { break }
            cur = attrElement(c, kAXParentAttribute)
        }
        return out
    }

    /// Center of a long static text in the named app's front window (for --probe-app).
    func samplePoint(inApp name: String) -> CGPoint? {
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == name }) else { return nil }
        enableWebAccessibility(pid: app.processIdentifier)
        usleep(500_000)
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let win = attrElement(root, kAXFocusedWindowAttribute) ?? (attr(root, kAXWindowsAttribute) as? [AXUIElement])?.first else { return nil }
        var found: CGPoint?
        var visited = 0
        func walk(_ el: AXUIElement) {
            guard found == nil, visited < 6000 else { return }
            visited += 1
            if role(el) == "AXStaticText", let t = string(el, kAXValueAttribute), t.count > 80, let f = frame(el),
               f.width > 100, f.height > 8, f.minY > 80 {
                found = CGPoint(x: f.minX + min(f.width / 2, 120), y: f.minY + min(f.height / 2, 8))
                if let web = ancestor(of: el, role: "AXWebArea") {
                    for unit in [GrabUnit.sentence, .paragraph, .section, .visible, .fromHere] {
                        let t0 = Date()
                        let g = webGrab(unit, web: web, el: el, at: found!)
                        Log.write("sample \(unit.rawValue): \(Int(Date().timeIntervalSince(t0) * 1000)) ms, \(g?.text.count ?? -1) chars, frame=\(String(describing: g?.frame)), starts \"\(g?.text.prefix(25) ?? "")\"")
                    }
                }
                return
            }
            for c in children(el) { walk(c) }
        }
        walk(win)
        return found
    }

    /// Describes what Accessibility exposes at `point` (for --probe).
    /// Short description of what's under the pointer and its ancestors (for
    /// taps that grab almost nothing).
    func chainAt(_ point: CGPoint) -> String {
        guard let el = element(at: point) else { return "no element" }
        var out: [String] = []
        var cur: AXUIElement? = el
        while let c = cur, out.count < 14 {
            let cls = (attr(c, "AXDOMClassList") as? [String])?.prefix(2).joined(separator: ".") ?? ""
            let text = (string(c, kAXValueAttribute) ?? string(c, kAXTitleAttribute) ?? string(c, kAXDescriptionAttribute) ?? "")
            let f = frame(c).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "-"
            out.append("\(role(c) ?? "?")/\(string(c, kAXSubroleAttribute) ?? "") .\(cls) kids=\(children(c).count) [\(f)] \(Log.quote(text, 30))")
            cur = attrElement(c, kAXParentAttribute)
        }
        return out.joined(separator: "\n  < ")
    }

    func diagnose(at point: CGPoint) -> String {
        guard let el = element(at: point) else { return "no element" }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        var chain: [String] = []
        var cur: AXUIElement? = el
        while let c = cur, chain.count < 12 {
            chain.append(role(c) ?? "?")
            cur = attrElement(c, kAXParentAttribute)
        }
        var names: CFArray?
        AXUIElementCopyParameterizedAttributeNames(el, &names)
        let web = role(el) == "AXWebArea" ? el : ancestor(of: el, role: "AXWebArea")
        let flipped = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y)
        var tries: [String] = []
        for (name, target) in [("el", el), ("web", web)] {
            guard let target else { continue }
            for (pname, p) in [("topLeft", point), ("flipped", flipped)] {
                let m = paramValue(target, "AXTextMarkerForPosition", axPoint(p))
                let para = m.flatMap { paramValue(target, "AXParagraphTextMarkerRangeForTextMarker", $0) }
                    .flatMap { paramString(target, "AXStringForTextMarkerRange", $0) }
                tries.append("\(name)/\(pname): marker=\(m != nil) para=\(para.map { String($0.prefix(60)) } ?? "nil")")
            }
        }
        for size in [6.0, 24.0, 60.0] {
            for (name, target) in [("el", el), ("web", web)] {
                guard let target else { continue }
                var rect = CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
                let m = AXValueCreate(.cgRect, &rect).flatMap { paramValue(target, "AXStartTextMarkerForBounds", $0) }
                let para = m.flatMap { paramValue(target, "AXParagraphTextMarkerRangeForTextMarker", $0) }
                    .flatMap { paramString(target, "AXStringForTextMarkerRange", $0) }
                tries.append("bounds\(Int(size))/\(name): marker=\(m != nil) para=\(para.map { String($0.prefix(60)) } ?? "nil")")
            }
        }
        return "pid=\(pid) app=\(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?") chain=\(chain.joined(separator: "<")) "
            + "webArea=\(web != nil) | " + tries.joined(separator: " | ")
    }

    // MARK: OCR fallback

    private func ocrGrab(_ unit: GrabUnit, at point: CGPoint) async -> Grab? {
        guard let (image, windowFrame, pid) = await captureWindow(at: point) else { return nil }
        let lines = await recognize(image, in: windowFrame)
        let all = OCRLayout.blocks(lines)
        guard !all.isEmpty else { return nil }
        func locator(_ chosen: ArraySlice<OCRLayout.Block>, tapped: Int? = nil) -> OCRLocator {
            // Lines before the tapped block, so the first word is looked for there.
            let hintLine = tapped.map { t in chosen.prefix(while: { $0.rect != all[t].rect }).reduce(0) { $0 + $1.lines.count } } ?? 0
            return OCRLocator(lines: chosen.flatMap(\.lines), pid: pid, hintLine: hintLine)
        }
        if unit == .window || unit == .visible {
            let blocks = all
            return Grab(text: blocks.map(\.text).joined(separator: "\n"), frame: windowFrame, source: "OCR",
                        locator: locator(blocks[...]))
        }
        guard let tappedIndex = OCRLayout.blockIndex(at: point, in: all) else { return nil }
        // Only the tapped text's column: a sidebar beside it was read in
        // between its paragraphs.
        let inColumn = OCRLayout.column(of: tappedIndex, in: all)
        let blocks = inColumn.map { all[$0] }
        guard let i = inColumn.firstIndex(of: tappedIndex) else { return nil }
        switch unit {
        case .fromHere:
            return Grab(text: blocks[i...].map(\.text).joined(separator: "\n"), frame: blocks[i].rect, source: "OCR",
                        locator: locator(blocks[i...]))
        case .section:
            let r = OCRLayout.sectionRange(blocks, around: i)
            let rect = blocks[r].dropFirst().reduce(blocks[r.lowerBound].rect) { $0.union($1.rect) }
            return Grab(text: blocks[r].map(\.text).joined(separator: "\n"), frame: rect, source: "OCR",
                        locator: locator(blocks[r]))
        case .sentence:
            return Grab(text: TextUnits.substring(.sentence, in: blocks[i].text, at: 0), frame: blocks[i].rect, source: "OCR",
                        locator: locator(blocks[i...i]))
        default:
            // The reading may expand to neighbouring paragraphs, so the word
            // boxes cover the whole page; the first match finds its own start.
            // Below the reply sit buttons, the message box and status lines:
            // what follows stops at the first of those.
            let end = blocks.indices.dropFirst(i + 1).first { isControl(at: blocks[$0].rect, pid: pid) } ?? blocks.endIndex
            if end < blocks.endIndex { Log.write("grab: screen text stops before \(Log.quote(blocks[end].text)) (a control or the message box)") }
            return Grab(text: blocks[i].text, frame: blocks[i].rect, source: "OCR",
                        before: blocks[..<i].map(\.text).joined(separator: "\n"),
                        after: blocks[(i + 1)..<end].map(\.text).joined(separator: "\n"),
                        locator: locator(blocks[..<end], tapped: tappedIndex))
        }
    }

    /// True when the screen text at `rect` belongs to a control rather than
    /// page text: a button, the message box, a toolbar, a menu.
    private func isControl(at rect: CGRect, pid: pid_t) -> Bool {
        var el: AXUIElement?
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementCopyElementAtPosition(app, Float(rect.minX + min(rect.width / 2, 20)), Float(rect.midY), &el) == .success,
              let hit = el else { return false }
        let controls: Set<String> = ["AXButton", "AXTextArea", "AXTextField", "AXToolbar", "AXPopUpButton", "AXMenuButton",
                                     "AXCheckBox", "AXRadioButton", "AXComboBox", "AXMenuBar", "AXTabGroup"]
        var cur: AXUIElement? = hit
        var depth = 0
        while let c = cur, depth < 8 {
            let r = role(c) ?? ""
            if controls.contains(r) { return true }
            if r == "AXWebArea" { return false }
            cur = attrElement(c, kAXParentAttribute)
            depth += 1
        }
        return false
    }

    /// Screenshot of the topmost normal window under the pointer.
    private func captureWindow(at point: CGPoint) async -> (CGImage, CGRect, pid_t)? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let me = ProcessInfo.processInfo.processIdentifier
            // SCShareableContent lists windows front to back.
            let only = Self.testHitPID
            guard let window = content.windows.first(where: { w in
                let owner = w.owningApplication?.processID
                return w.windowLayer == 0 && w.frame.contains(point) && (only.map { owner == $0 } ?? (owner != me))
            }) else { return nil }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            let scale = NSScreen.screens.first { $0.frame.contains(NSPoint(x: point.x, y: $0.frame.midY)) }?.backingScaleFactor ?? 2
            config.width = Int(window.frame.width * scale)
            config.height = Int(window.frame.height * scale)
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            await MainActor.run { Permissions.shared.markScreenRecordingGranted() }
            return (image, window.frame, window.owningApplication?.processID ?? 0)
        } catch {
            Log.write("grab: screen capture failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func recognize(_ image: CGImage, in frame: CGRect) async -> [OCRLayout.Line] {
        await withCheckedContinuation { c in
            let request = VNRecognizeTextRequest { req, _ in
                let obs = req.results as? [VNRecognizedTextObservation] ?? []
                let lines = obs.compactMap { o -> OCRLayout.Line? in
                    guard let text = o.topCandidates(1).first?.string else { return nil }
                    let b = o.boundingBox  // normalized, bottom-left origin
                    let rect = CGRect(x: frame.minX + b.minX * frame.width,
                                      y: frame.minY + (1 - b.maxY) * frame.height,
                                      width: b.width * frame.width, height: b.height * frame.height)
                    return OCRLayout.Line(text: text, rect: rect)
                }
                c.resume(returning: lines)
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            do {
                try VNImageRequestHandler(cgImage: image).perform([request])
            } catch {
                c.resume(returning: [])
            }
        }
    }

    // MARK: AX helpers

    /// Tests only: hit-test this app's own windows (it may sit behind others).
    nonisolated(unsafe) static var testHitPID: pid_t?

    func elementForTest(at p: CGPoint) -> AXUIElement? { element(at: p) }
    func frameForTest(_ el: AXUIElement) -> CGRect? { frame(el) }
    func describeForTest(_ el: AXUIElement, at p: CGPoint) -> String {
        let n = blockNeighbours(of: runUnderPointer(el, at: p), tappedAt: wordOffset(in: runUnderPointer(el, at: p), at: p))
        return "\(role(el) ?? "?") “\((string(el, kAXValueAttribute) ?? "").prefix(40))” word at \(wordOffset(in: el, at: p).map(String.init) ?? "nil"), block “\((n?.current ?? "nil").prefix(70))” tap \(n?.tapAt.map(String.init) ?? "nil")"
    }

    /// Test only: every `n`th word in view in long texts of an app's front window,
    /// with a point on it and the text it's in.
    func visibleWords(pid: pid_t, every n: Int) -> [(point: CGPoint, word: String, text: String)] {
        let app = AXUIElementCreateApplication(pid)
        let windows = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        guard let (window, view) = windows.compactMap({ w in frame(w).map { (w, $0) } }).max(by: { $0.1.width * $0.1.height < $1.1.width * $1.1.height }) else {
            Log.write("visible words: no window (\(windows.map { "\(role($0) ?? "?") \(string($0, kAXTitleAttribute) ?? "")" }))")
            return []
        }
        var out: [(CGPoint, String, String)] = []
        var visited = 0
        func walk(_ e: AXUIElement) {
            guard visited < 30000, out.count < 400 else { return }
            visited += 1
            if role(e) == "AXStaticText" {
                guard let t = string(e, kAXValueAttribute), t.count > 60, !t.hasPrefix("You said:"), !t.hasPrefix("Claude responded:"),  // hidden labels
                      let f = frame(e), view.insetBy(dx: 0, dy: 160).contains(f) else { return }
                var i = 0
                (t as NSString).enumerateSubstrings(in: NSRange(location: 0, length: (t as NSString).length), options: .byWords) { word, r, _, _ in
                    i += 1
                    guard i % n == 0, let word, let b = self.textBounds(e, r), b.height < 40 else { return }
                    out.append((CGPoint(x: b.midX, y: b.midY), word, t))
                }
                return
            }
            children(e).forEach(walk)
        }
        walk(window)
        Log.write("visible words: \(out.count) in a window at \(view), \(visited) elements")
        return out
    }

    private func element(at p: CGPoint) -> AXUIElement? {
        var el: AXUIElement?
        let target = Self.testHitPID.map { AXUIElementCreateApplication($0) } ?? system
        guard AXUIElementCopyElementAtPosition(target, Float(p.x), Float(p.y), &el) == .success, let hit = el else { return nil }
        return deepest(at: p, from: hit)
    }

    /// The system's hit test stops at some containers — a page embedded in
    /// another page (Claude's doc panel) comes back as the whole embedded page,
    /// and reading then started at its top ("Tab 1"). From a page or a large
    /// box, step down to the smallest child under the point.
    private func deepest(at p: CGPoint, from hit: AXUIElement) -> AXUIElement {
        let r = role(hit) ?? ""
        let big = frame(hit).map { $0.width > 260 && $0.height > 80 } ?? false
        // Lists, list items and small groups too: a tap between their lines
        // used to read their parent, often a message far above.
        let inWeb = r != "AXWebArea" && ancestor(of: hit, role: "AXWebArea") != nil
        let container = ["AXGroup", "AXList", "AXListItem", "AXTable", "AXRow", "AXCell"].contains(r)
        guard r == "AXWebArea" || (r == "AXGroup" && big) || r == "AXScrollArea" || (inWeb && container) else { return hit }
        // Search the box for the line of text under the point. Only branches
        // whose box contains the point are opened, and empty overlays (Claude
        // lays a transparent one over its doc panel) are skipped.
        var best: (AXUIElement, CGFloat)?
        var visited = 0
        func walk(_ e: AXUIElement) {
            guard visited < 4000 else { return }
            visited += 1
            for c in children(e) {
                guard let f = frame(c), f.contains(p) else { continue }
                if string(c, kAXSubroleAttribute) == "AXEmptyGroup" { continue }
                if role(c) == "AXStaticText" {
                    let area = f.width * f.height
                    if best == nil || area < best!.1 { best = (c, area) }
                } else {
                    walk(c)
                }
            }
        }
        walk(hit)
        // Chromium sometimes reports a stale box for a block (Claude's reply
        // article came back 50 px tall while its text ran far below), so its
        // children were never opened and the whole chat was "the paragraph".
        // Look again opening every branch, trusting only the text's own box.
        if best == nil, r != "AXScrollArea" {
            let deadline = Date().addingTimeInterval(0.35)
            visited = 0
            // A tap in the gap between paragraphs or in the margin beside the
            // text hits no text at all: then take the line level with it.
            var near: (AXUIElement, CGFloat)?
            // First skipping blocks whose box is plainly elsewhere (fast); then,
            // if that found nothing, every block (a box can also be stale).
            var prune = true
            func walkAll(_ e: AXUIElement) {
                guard visited < 6000, Date() < deadline else { return }
                visited += 1
                for c in children(e) {
                    if string(c, kAXSubroleAttribute) == "AXEmptyGroup" { continue }
                    if prune, role(c) != "AXStaticText", let f = frame(c), f.height >= 8,
                       p.y < f.minY - 40 || p.y > f.maxY + 40 { continue }
                    if role(c) == "AXStaticText" {
                        guard let f = frame(c), f.height < 400 else { continue }
                        if f.contains(p) {
                            let area = f.width * f.height
                            if best == nil || area < best!.1 { best = (c, area) }
                        } else {
                            if let d = TapAim.distance(to: f, from: p, inColumn: r != "AXWebArea"), near == nil || d < near!.1 { near = (c, d) }
                        }
                    } else {
                        walkAll(c)
                    }
                }
            }
            walkAll(hit)
            if best == nil, near == nil {
                prune = false
                walkAll(hit)
            }
            if best == nil, let near {
                best = (near.0, 0)
                Log.write("grab: no text right under the pointer — using the nearest line (\(Int(near.1)) px off)")
            } else if best != nil {
                Log.write("grab: found the text under the pointer below a block with a wrong box (\(visited) looked at)")
            }
        }
        // An empty layer over the whole page (ChatGPT lays one across its
        // window) catches the hit but holds no text: search the page instead.
        if best == nil, string(hit, kAXSubroleAttribute) == "AXEmptyGroup" || children(hit).isEmpty,
           let web = r == "AXWebArea" ? hit : ancestor(of: hit, role: "AXWebArea") {
            visited = 0
            walk(web)
        }
        return best?.0 ?? hit
    }

    private func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private func attrElement(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = attr(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private func string(_ el: AXUIElement, _ name: String) -> String? { attr(el, name) as? String }
    func debugString(_ el: AXUIElement) -> String { string(el, kAXValueAttribute) ?? "" }
    private func role(_ el: AXUIElement) -> String? { string(el, kAXRoleAttribute) }
    private func children(_ el: AXUIElement) -> [AXUIElement] { attr(el, kAXChildrenAttribute) as? [AXUIElement] ?? [] }

    /// Children to read through: a table lists its rows *and* its columns, so
    /// walking every child read each cell twice (row by row, then column by
    /// column). Tables give just their rows.
    func readingChildren(_ el: AXUIElement, role r: String?) -> [AXUIElement] {
        if r == "AXTable" || r == "AXGrid" || r == "AXOutline", let rows = attr(el, "AXRows") as? [AXUIElement], !rows.isEmpty {
            return rows
        }
        return children(el)
    }

    /// The table's first row holds its column names.
    private func hasColumnNames(_ table: AXUIElement, rows: [AXUIElement]) -> Bool {
        guard let first = rows.first, let name = (attr(table, "AXColumnHeaderUIElements") as? [AXUIElement])?.first else { return false }
        return children(first).contains { CFEqual($0, name) }
    }

    private func frame(_ el: AXUIElement) -> CGRect? {
        guard let v = attr(el, "AXFrame") else { return nil }
        var r = CGRect.zero
        return AXValueGetValue(v as! AXValue, .cgRect, &r) ? r : nil
    }

    private func ancestor(of el: AXUIElement, role wanted: String) -> AXUIElement? {
        var cur = el
        for _ in 0..<60 {
            guard let p = attrElement(cur, kAXParentAttribute) else { return nil }
            if role(p) == wanted { return p }
            cur = p
        }
        return nil
    }

    private func axPoint(_ p: CGPoint) -> AXValue {
        var pt = p
        return AXValueCreate(.cgPoint, &pt)!
    }

    private func paramValue(_ el: AXUIElement, _ name: String, _ param: CFTypeRef) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(el, name as CFString, param, &v) == .success ? v : nil
    }

    private func paramString(_ el: AXUIElement, _ name: String, _ param: CFTypeRef) -> String? {
        paramValue(el, name, param) as? String
    }

    private func paramRect(_ el: AXUIElement, _ name: String, _ param: CFTypeRef) -> CGRect? {
        guard let v = paramValue(el, name, param), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        return AXValueGetValue(v as! AXValue, .cgRect, &r) && r.width > 0 ? r : nil
    }
}

// MARK: Follow-along word finding

extension TextGrabber {
    func elementFrame(_ el: AXUIElement) -> CGRect? { frame(el) }
    func elementText(_ el: AXUIElement) -> String? { string(el, kAXValueAttribute) }

    /// The bottom of the lowest page text below `view` (the app reports text
    /// boxes unclipped, so text scrolled out of sight still has its true
    /// place). Walks the page from its end backwards and stops once it's back
    /// in the upper half of the view, so it only looks at the last stretch.
    func pageBottom(from el: AXUIElement, below view: CGRect, column: ClosedRange<CGFloat>? = nil, within scroller: AXUIElement? = nil) -> CGFloat? {
        var web: AXUIElement? = el
        while let w = web, role(w) != "AXWebArea" { web = attr(w, kAXParentAttribute).map { $0 as! AXUIElement } }
        // Only the scrolling box's own text: a message box or status bar
        // floating over the page's bottom isn't page left to scroll to.
        guard let root = scroller ?? web else { return nil }
        var lowest: CGFloat?
        var done = false
        var seen = 0
        var upper = 0
        func walk(_ e: AXUIElement, depth: Int) {
            guard !done, depth < 80, seen < 3000 else { return }
            seen += 1
            if role(e) == "AXStaticText" {
                let len = ((string(e, kAXValueAttribute) ?? "") as NSString).length
                guard len > 0, let b = textBounds(e, NSRange(location: 0, length: len)) ?? frame(e) else { return }
                if let c = column, b.maxX < c.lowerBound - 40 || b.minX > c.upperBound + 40 { return }  // another column
                if b.maxY > view.maxY + 2 { lowest = max(lowest ?? 0, b.maxY) }
                // Several texts in a row back up in the page: nothing lower is
                // left (one alone could be a header or overlay out of order).
                if b.maxY < view.midY { upper += 1; if upper >= 5 { done = true } } else { upper = 0 }
                return
            }
            for c in children(e).reversed() { walk(c, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return lowest
    }

    /// The lowest point of `view` where the page itself shows. Apps like
    /// Claude float the message box (and bars above it) over the bottom of
    /// the conversation, so the window's bottom isn't where reading can be
    /// seen. Finds the scrolling box holding `content` (its frame is clipped
    /// while the text inside it isn't), then hit-tests up from the bottom
    /// along the text's left side until a point lands inside that box again.
    func uncoveredBottom(of view: CGRect, pid: pid_t, content: AXUIElement) -> CGFloat? {
        guard let box = scroller(of: content), let sf = frame(box) else { return nil }
        return uncoveredBottom(of: view, pid: pid, content: content, scroller: box, frame: sf)
    }

    /// The scrolling box holding `content`: the innermost ancestor shorter
    /// than its own child (its frame is clipped, the text inside isn't).
    func scroller(of content: AXUIElement) -> AXUIElement? {
        var chain: [AXUIElement] = []
        var cur: AXUIElement? = content
        while let c = cur, chain.count < 40 {
            chain.append(c)
            if role(c) == "AXWebArea" { break }
            cur = attrElement(c, kAXParentAttribute)
        }
        // The innermost ancestor shorter than its own child: the scroller.
        var scroller: AXUIElement?
        var childHeight = chain.first.flatMap { frame($0) }?.height ?? 0
        for c in chain.dropFirst() {
            // Claude has wrappers that report a 1-px-tall frame while their
            // text spans the page; those aren't the scrolling box. (Taken
            // for it, the whole page counted as "covered" and every word of
            // the highlight was hidden.)
            guard let f = frame(c), f.height >= 120 else { continue }
            if f.height < childHeight - 40 { scroller = c; break }
            childHeight = max(childHeight, f.height)
        }
        return scroller
    }

    /// The visible frame of the box that scrolls `content`, if a scroll at
    /// `point` would move that same box. `column`: the text's own, for pages
    /// that don't say what scrolls it.
    func scrollArea(of content: AXUIElement, under point: CGPoint, pid: pid_t, column: () -> CGRect) -> CGRect? {
        /// A box that clips what's in it, as `scroller(of:)` tells them.
        func clips(_ f: CGRect?, _ inside: CGFloat) -> Bool { f.map { $0.height >= 120 && $0.height < inside - 40 } ?? false }

        // Every box that moves the text: a code block's own, the chat, the page.
        var boxes: [AXUIElement] = []
        var top = content
        var tallest: CGFloat = 0
        var cur: AXUIElement? = content
        for _ in 0..<40 {
            guard let c = cur else { break }
            let f = frame(c)
            if clips(f, tallest) { boxes.append(c); tallest = f?.height ?? 0 } else { tallest = max(tallest, f?.height ?? 0) }
            if role(c) == "AXWebArea" { top = c; break }
            cur = attrElement(c, kAXParentAttribute)
        }
        let known = !boxes.isEmpty
        // None known: the page itself, or a native text view. Only then: Claude's
        // sidebar doesn't look like a scroller, and would pass as "the page".
        if !known { boxes = [top] }

        // Out from what's under the pointer: the first box that scrolls has to be one of them.
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(point.x), Float(point.y), &hit) == .success else { return nil }
        tallest = 0
        for _ in 0..<60 {
            guard let e = hit else { return nil }
            if boxes.contains(where: { CFEqual($0, e) }) { break }
            let f = frame(e)
            if clips(f, tallest) { return nil }  // a sidebar's, another pane's, a list's own
            tallest = max(tallest, f?.height ?? 0)
            hit = attrElement(e, kAXParentAttribute)
        }
        guard let holder = hit, boxes.contains(where: { CFEqual($0, holder) }), var area = visibleFrame(of: holder) else { return nil }
        // A page that isn't taller than its window doesn't scroll itself: some
        // pane in it does, and Safari doesn't say which. Only the text's own
        // column then, never the pane next to it.
        if !known, let whole = frame(holder), whole.height < area.height + 40 {
            let c = column()
            guard !c.isNull else { return nil }
            area = CGRect(x: c.minX - 24, y: area.minY, width: c.width + 48, height: area.height).intersection(area)
        }
        return area.contains(point) ? area : nil
    }

    private func uncoveredBottom(of view: CGRect, pid: pid_t, content: AXUIElement, scroller box: AXUIElement, frame sf: CGRect) -> CGFloat? {
        let app = AXUIElementCreateApplication(pid)
        let column = frame(content) ?? sf
        let x = max(sf.minX + 8, min(sf.maxX - 8, column.minX + 30))
        func inside(_ y: CGFloat) -> Bool {
            var el: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(x), Float(y), &el) == .success, var e = el else { return true }
            for _ in 0..<40 {
                if CFEqual(e, box) { return true }
                if role(e) == "AXWebArea" || role(e) == "AXWindow" { return false }
                guard let p = attrElement(e, kAXParentAttribute) else { return false }
                e = p
            }
            return false
        }
        // A scroller that ends in the top half of the view can't be the chat's.
        guard sf.height >= 120, sf.maxY > view.midY else { return nil }
        let bottom = min(view.maxY, sf.maxY)
        var y = bottom - 4
        let limit = bottom - view.height * 0.5
        while y > limit {
            if inside(y) { return y == bottom - 4 ? bottom : y + 4 }
            y -= 12
        }
        return bottom  // nothing found: don't guess
    }

    func webAreaFrame(of el: AXUIElement) -> CGRect? {
        var web: AXUIElement? = el
        while let w = web, role(w) != "AXWebArea" { web = attr(w, kAXParentAttribute).map { $0 as! AXUIElement } }
        return web.flatMap { frame($0) }
    }

    /// Debug: the last texts in the page (document order) with their real
    /// (unclipped) text boxes.
    func lastTexts(near el: AXUIElement, count: Int) -> [String] {
        var web: AXUIElement? = el
        while let w = web, role(w) != "AXWebArea" { web = attr(w, kAXParentAttribute).map { $0 as! AXUIElement } }
        guard let root = web else { return ["no web area"] }
        var texts: [AXUIElement] = []
        func walk(_ e: AXUIElement, depth: Int) {
            guard depth < 80, texts.count < 20000 else { return }
            if role(e) == "AXStaticText" { texts.append(e); return }
            for c in children(e) { walk(c, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return texts.suffix(count).map { t in
            let v = string(t, kAXValueAttribute) ?? ""
            let b = textBounds(t, NSRange(location: 0, length: (v as NSString).length))
            return "\(b.map { "\($0)" } ?? "?") frame \(frame(t).map { "\($0)" } ?? "?") “\(v.prefix(40))”"
        } + ["\(texts.count) texts in all"]
    }

    /// Debug: role, subrole and frame of each ancestor.
    func ancestorChain(_ el: AXUIElement) -> [String] {
        var out: [String] = []
        var cur: AXUIElement? = el
        while let c = cur, out.count < 40 {
            let r = role(c) ?? "?"
            let sub = string(c, kAXSubroleAttribute) ?? ""
            let names = (try? { () -> [String] in
                var n: CFArray?
                AXUIElementCopyAttributeNames(c, &n)
                return (n as? [String]) ?? []
            }()) ?? []
            let scrolly = names.filter { $0.lowercased().contains("scroll") }
            out.append("\(r)/\(sub) \(frame(c).map { "\($0)" } ?? "?") \(scrolly)")
            cur = attr(c, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        return out
    }

    /// The part of `el` that's visible: its frame within its window's.
    func visibleFrame(of el: AXUIElement) -> CGRect? {
        guard let f = frame(el) else { return nil }
        guard let w = attrElement(el, kAXWindowAttribute), let wf = frame(w) else { return f }
        let v = f.intersection(wf)
        return v.isNull ? nil : v
    }

    func textBounds(_ el: AXUIElement, _ range: NSRange) -> CGRect? {
        var cf = CFRange(location: range.location, length: range.length)
        if let r = AXValueCreate(.cfRange, &cf).flatMap({ paramRect(el, kAXBoundsForRangeParameterizedAttribute, $0) }) { return r }
        return estimatedBounds(el, range)
    }

    /// Pages that report no word boxes at all (ChatGPT's app) still give each
    /// text's frame. Lay the text out in the system font, sized to fit that
    /// frame, and read the word's spot from the layout: within a few pixels,
    /// which is all a highlight needs.
    private func estimatedBounds(_ el: AXUIElement, _ range: NSRange, depth: Int = 0) -> CGRect? {
        guard role(el) == "AXStaticText", let f = frame(el), f.width > 2, f.height > 4 else { return nil }
        let text = (string(el, kAXValueAttribute) ?? "") as NSString
        guard text.length > 0, range.location >= 0, NSMaxRange(range) <= text.length else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        let (k, g0) = lock.withLock { (fitRatio[pid] ?? 0.82, lineGlyph[pid] ?? 14) }
        let probe = NSFont.systemFont(ofSize: 14)
        func width(_ t: String, _ font: NSFont) -> CGFloat { (t as NSString).size(withAttributes: [.font: font]).width }
        if f.height < g0 * 1.6 {
            // One line: the text spans the frame's width.
            let full = width(text as String, probe)
            guard full > 0 else { return nil }
            if text.length >= 12 {
                // Learn this page's font size against its line height.
                let ratio = 14 * f.width / full / f.height
                if ratio > 0.5, ratio < 1.2 {
                    lock.withLock {
                        fitRatio[pid] = (fitRatio[pid] ?? ratio) * 0.8 + ratio * 0.2
                        lineGlyph[pid] = (lineGlyph[pid] ?? f.height) * 0.8 + f.height * 0.2
                    }
                }
            }
            let scale = f.width / full
            let x = width(text.substring(to: range.location), probe) * scale
            let w = width(text.substring(with: range), probe) * scale
            return CGRect(x: f.minX + x, y: f.minY, width: max(w, 2), height: f.height)
        }
        // Several lines: line height and spacing from how tall the frame is.
        let lines = max(2, Int(((f.height / g0) - 1) / 1.32 + 1.5))
        let g = f.height / (1 + 1.32 * CGFloat(lines - 1))
        let pitch = 1.32 * g
        let font = NSFont.systemFont(ofSize: k * g)
        // A text that continues a line (after a link or bold words) starts
        // where the text before it ends.
        var indent: CGFloat = 0
        if depth < 2, let parent = attrElement(el, kAXParentAttribute) {
            let kids = children(parent)
            if let i = kids.firstIndex(where: { CFEqual($0, el) }), i > 0, let pf = frame(kids[i - 1]) {
                let prev = kids[i - 1]
                if pf.height < g * 1.6, abs(pf.minY - f.minY) < 4, pf.maxX > f.minX {
                    indent = pf.maxX - f.minX
                } else if pf.height >= g * 1.6, abs(pf.maxY - g - f.minY) < 5,
                          let len = string(prev, kAXValueAttribute).map({ ($0 as NSString).length }), len > 0,
                          let end = estimatedBounds(prev, NSRange(location: len - 1, length: 1), depth: depth + 1) {
                    indent = max(0, end.maxX - f.minX)
                }
            }
        }
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = min(indent, f.width - 10)
        let storage = NSTextStorage(string: text as String, attributes: [.font: font, .paragraphStyle: style])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: f.width + 1, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
        var line = 0
        var found = false
        layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { _, _, _, r, stop in
            if NSLocationInRange(glyphs.location, r) { found = true; stop.pointee = true } else { line += 1 }
        }
        guard found else { return nil }
        return CGRect(x: f.minX + rect.minX, y: f.minY + CGFloat(min(line, lines - 1)) * pitch, width: max(rect.width, 2), height: g)
    }
}


extension WordLocator {
    func expectJump() {}
    func follow(_ sentences: [String]) {}
    func locate(at place: SpokenPlace, _ phrase: String, next: String) -> CGRect? { locate(phrase, next: next) }
}

/// Finds spoken words by searching ahead through the text from where the
/// reading started, then asks the element holding the word for its box.
/// The text is a run of elements: a native text view is one run; a web page is
/// its text pieces in order (Chromium only gives exact boxes per element).
final class TextRunLocator: WordLocator, @unchecked Sendable {
    struct Run { let element: AXUIElement; let start: Int; let length: Int }

    private let grabber: TextGrabber
    /// The page's text; `cursor`: where reading starts in it, nil when unknown.
    typealias Page = (runs: [Run], text: String, cursor: Int?)
    /// Where the text may be, likeliest area first, each read only when asked.
    private let areas: () -> [() -> Page?]
    private var runs: [Run] = []
    private var finder = WordFinder()
    private var text: NSString { finder.text }
    private var loaded = false
    /// The page's text is read again when it no longer fits what's said or shown
    /// (the app rebuilt it), at most this often: walking a long page takes a while.
    private var loadedAt = Date.distantPast
    /// How long the last read took: a slow page is read again less often.
    private var readTook: TimeInterval = 0
    /// Reads in a row that didn't bring a word back.
    private var emptyReads = 0
    /// A rebuilt page is tried again quickly at first (its text is back within a
    /// second or two), then calmly. The long wait is for a page that is still
    /// the same: the words just aren't on it.
    private static let quickWait: TimeInterval = 0.4, calmWait: TimeInterval = 2, sameWait: TimeInterval = 8
    private static let quickReads = 6
    /// The page text just before the last word found, kept until the place is found again.
    private var placeText: String?
    /// Misses in a row that suggest the text itself is out of date.
    private static let missesBeforeReload = 6
    /// Where the last word was found (debug).
    var lastRange: NSRange?

    let pid: pid_t
    /// The visible part of the page (top-left screen coordinates).
    private let viewport: () -> CGRect?

    init(grabber: TextGrabber, pid: pid_t, viewport: @escaping () -> CGRect? = { nil },
         areas: @escaping () -> [() -> Page?]) {
        self.grabber = grabber
        self.pid = pid
        self.viewport = viewport
        self.areas = areas
    }

    func visibleArea() -> CGRect? {
        guard let v = viewport() else { return nil }
        coverLock.lock()
        let cached = cover
        coverLock.unlock()
        let bottom: CGFloat
        if let c = cached, c.view == v, Date().timeIntervalSince(c.at) < 3 {
            bottom = c.bottom
        } else {
            let current = lastRange.flatMap { r in runs.first { NSMaxRange(r) > $0.start && r.location < $0.start + $0.length } }
            let el = loaded ? (current ?? runs.first)?.element : nil
            let found = el.flatMap { grabber.uncoveredBottom(of: v, pid: pid, content: $0) } ?? v.maxY
            // The message box and bars cover a strip at the bottom, never most
            // of the window: an answer above the middle is a wrong guess.
            if found < v.midY { Log.write("highlight: ignored a covered-bottom guess of y \(Int(found)) (above the middle)") }
            bottom = found < v.midY ? v.maxY : found
            if cached.map({ abs($0.bottom - bottom) > 8 || $0.view != v }) ?? true, bottom < v.maxY - 8 {
                Log.write("highlight: page shows down to y \(Int(bottom)); the bottom \(Int(v.maxY - bottom)) px are covered (message box or bars)")
            }
            coverLock.lock()
            cover = (v, bottom, Date())
            coverLock.unlock()
        }
        guard bottom < v.maxY, bottom > v.minY + 80 else { return v }
        return CGRect(x: v.minX, y: v.minY, width: v.width, height: bottom - v.minY)
    }
    /// Where the page stops showing above floating boxes, measured now and then.
    private var cover: (view: CGRect, bottom: CGFloat, at: Date)?
    private let coverLock = NSLock()

    var tracksScrolling: Bool { true }

    /// The page text from the word you clicked: hit the text line under the
    /// point, then find which word's box holds it.
    func textNear(point: CGPoint) -> String? {
        guard loaded else { return nil }
        for run in runs {
            guard run.length > 0, let f = grabber.elementFrame(run.element), f.insetBy(dx: -2, dy: -2).contains(point) else { continue }
            var hit: Int?
            var looked = 0
            text.enumerateSubstrings(in: NSRange(location: run.start, length: run.length), options: .byWords) { _, r, _, stop in
                looked += 1
                if looked > 600 { stop.pointee = true; return }
                let local = NSRange(location: r.location - run.start, length: r.length)
                if let b = self.grabber.textBounds(run.element, local), b.insetBy(dx: -1, dy: -2).contains(point) {
                    hit = r.location
                    stop.pointee = true
                }
            }
            if let at = hit {
                return text.substring(with: NSRange(location: at, length: min(90, text.length - at)))
            }
        }
        return nil
    }

    func pageBottom(below view: CGRect) -> CGFloat? {
        guard loaded, let el = runs.last?.element else { return nil }
        // Asked for every word in the lower half of the window: reuse a fresh
        // answer (it walks the page's last stretch) so word lookups stay quick.
        if let c = bottomCache, c.view == view, Date().timeIntervalSince(c.at) < 0.35 { return c.bottom }
        // The reading's own column, so side panels and pop-ups don't count.
        let current = lastRange.flatMap { r in runs.first { NSMaxRange(r) > $0.start && r.location < $0.start + $0.length } }
        let column = (current?.element).flatMap { grabber.elementFrame($0) } ?? grabber.elementFrame(el)
        let content = (current ?? runs.last)?.element
        if scrollerAt.map({ Date().timeIntervalSince($0) > 5 }) ?? true {
            scrollerBox = content.flatMap { grabber.scroller(of: $0) }
            scrollerAt = Date()
        }
        let bottom = grabber.pageBottom(from: el, below: view, column: column.map { $0.minX...$0.maxX }, within: scrollerBox)
        bottomCache = (view, bottom, Date())
        return bottom
    }
    private var bottomCache: (view: CGRect, bottom: CGFloat?, at: Date)?
    private var scrollerBox: AXUIElement?
    private var scrollerAt: Date?

    /// Test only: where the page's covered strip is judged to start, for the first run.
    func debugCover(view v: CGRect) -> String {
        guard let el = runs.first?.element else { return "no runs" }
        let raw = grabber.uncoveredBottom(of: v, pid: pid, content: el)
        return "scroller=\(grabber.scroller(of: el).flatMap { grabber.elementFrame($0) }.map { "\($0)" } ?? "none") bottom=\(raw.map { "\(Int($0))" } ?? "none")"
    }

    var debugRuns: String {
        let v = viewport() ?? .zero
        let shown = runs.filter { r in grabber.elementFrame(r.element).map { v.intersects($0) && $0.minY > v.minY + 100 } ?? false }
        return "\(runs.count) runs, cursor \(finder.cursor), \(shown.count) on screen:\n" + shown.prefix(25).map { r in
            "   \(grabber.elementFrame(r.element).map { "\($0)" } ?? "?") “\(text.substring(with: NSRange(location: r.start, length: r.length)).prefix(110))”"
        }.joined(separator: "\n")
    }

    var debugView: String {
        "visible area \(viewport().map { "\($0)" } ?? "unknown")\(cover.map { ", shown down to y \(Int($0.bottom))" } ?? ""), last word \(lastRange.flatMap { box(for: $0) }.map { "\($0)" } ?? "none")"
    }

    func scrollArea(under point: CGPoint) -> CGRect? {
        guard loaded, let range = lastRange,
              let at = runs.firstIndex(where: { NSMaxRange(range) > $0.start && range.location < $0.start + $0.length }) else { return nil }
        let run = runs[at]
        // Asked for every word: a pointer at rest gets the same answer for a moment.
        if let c = areaCache, c.point == point, CFEqual(c.element, run.element), Date().timeIntervalSince(c.at) < 0.5 { return c.area }
        let area = grabber.scrollArea(of: run.element, under: point, pid: pid) { [self] in
            // The column: how wide the texts above and below this one run.
            guard let own = grabber.elementFrame(run.element) else { return .null }
            return runs[max(0, at - 12)..<min(runs.count, at + 13)].compactMap { grabber.elementFrame($0.element) }
                .filter { $0.minX < own.maxX && $0.maxX > own.minX }
                .reduce(own) { $0.union($1) }
        }
        areaCache = (point, run.element, area, Date())
        return area
    }
    private var areaCache: (point: CGPoint, element: AXUIElement, area: CGRect?, at: Date)?

    /// Set from the main thread, taken by the next lookup on the finder's queue.
    private let jump = OSAllocatedUnfairLock(initialState: false)
    func expectJump() { jump.withLock { $0 = true } }

    func locate(_ phrase: String, next: String) -> CGRect? {
        if jump.withLock({ defer { $0 = false }; return $0 }) { finder.expectJump() }
        guard loaded || (reloadDue && reload(at: finder.cursor)) else { return nil }
        let range = place(phrase, next: next)
        if let box = range.flatMap(box(for:)) {
            emptyReads = 0
            return box
        }
        // Not in the text for a while, or in it but nothing to measure: the page
        // rebuilt its elements (scrolled, re-rendered). Read it afresh and carry on.
        guard range != nil || finder.misses >= Self.missesBeforeReload, reloadDue,
              reload(at: range?.location ?? finder.cursor) else { return nil }
        return place(phrase, next: next).flatMap(box(for:))
    }

    /// A rebuilt page is read again soon, so the highlight is back as soon as
    /// the text is; never so often that reading it keeps the app busy.
    private var reloadDue: Bool {
        let waited = Date().timeIntervalSince(loadedAt)
        guard waited >= max(emptyReads < Self.quickReads ? Self.quickWait : Self.calmWait, readTook * 4) else { return false }
        return waited >= Self.sameWait || !loaded || finder.lost || rebuilt
    }

    /// The text piece reading was in is gone or says something else now.
    private var rebuilt: Bool {
        guard let run = runs.first(where: { finder.cursor <= $0.start + $0.length }) ?? runs.last else { return true }
        return grabber.elementText(run.element) != text.substring(with: NSRange(location: run.start, length: run.length))
    }

    private func place(_ phrase: String, next: String) -> NSRange? {
        let from = finder.cursor, following = finder.started
        guard let range = finder.locate(phrase, next: next) else { return nil }
        // Evidence for "the highlight ran ahead": a jump well past the last word.
        if following, abs(range.location - from) > 150 {
            Log.write("highlight: moved \(range.location - from) chars to \(Log.quote(text.substring(with: range)))")
        }
        lastRange = range
        return range
    }

    /// Reads the page's text. A page that isn't readable yet (being rebuilt) is
    /// tried again on a later word. Once a word has been found, carries on after
    /// the words before `position` in the old text, in the first area that holds
    /// them, rather than from the beginning, where a repeated phrase could win.
    /// Nowhere yet: any later phrase that stands once on the page settles it.
    private func reload(at position: Int) -> Bool {
        let began = Date()
        let again = loadedAt != .distantPast
        if finder.started, let before = anchor(before: position) { placeText = before }
        let jumping = finder.jumped
        var page: Page?
        var fresh = WordFinder()
        for area in areas() {
            guard let p = area() else { continue }
            page = p
            fresh = WordFinder(text: p.text, cursor: p.cursor)
            if let placeText {
                if fresh.resume(after: placeText) { break }
                fresh = WordFinder(text: p.text, cursor: nil)
            } else if !fresh.lost { break }
        }
        readTook = Date().timeIntervalSince(began)
        loadedAt = Date()
        emptyReads += 1
        lastRange = nil
        loaded = page != nil
        if again, emptyReads <= Self.quickReads {
            Log.write("highlight: page read again in \(Int(readTook * 1000)) ms — \(page == nil ? "no text there yet" : fresh.lost ? "looking for the place" : "carrying on")")
        }
        guard let page else { return false }
        runs = page.runs
        finder = fresh
        if jumping { finder.expectJump() }
        return true
    }

    /// The text just before `cursor`, long enough to be told apart. Within one
    /// text run when possible: a rebuilt page may split its runs differently.
    private func anchor(before cursor: Int) -> String? {
        let lo = max(0, cursor - 80)
        let before = text.substring(with: NSRange(location: lo, length: cursor - lo))
        let sameRun = before.components(separatedBy: "\n").last ?? before
        return [sameRun, before].first { $0.count >= 20 }
    }

    func remeasure() -> CGRect? { lastRange.flatMap { box(for: $0) } }

    // MARK: Following a whole reading

    /// What's being read (set from the main thread), and where its words are on
    /// the page as last read.
    private let reading = OSAllocatedUnfairLock<(sentences: [String], version: Int)?>(initialState: nil)
    private var map: ReadingMap?
    /// The `reading` that `map` was made for.
    private var mapVersion = 0
    /// The page was read by `prepare`, and no word has been looked for since.
    private var readAhead = false
    /// Times in a row the page was read again and said just the same.
    private var sameReads = 0

    func follow(_ sentences: [String]) { reading.withLock { $0 = (sentences, ($0?.version ?? 0) + 1) } }

    func locate(at place: SpokenPlace, _ phrase: String, next: String) -> CGRect? {
        guard let version = reading.withLock({ $0?.version }) else { return locate(phrase, next: next) }
        lineUpAnew(for: version)
        let ahead = readAhead
        readAhead = false
        if let box = mapped(place) {
            emptyReads = 0
            return box
        }
        // Read ahead of the first word, but the page has changed since: once more, at once.
        if ahead { return readPage(for: place) ? mapped(place) : nil }
        // The page was rebuilt (scrolled, a new reply), or this part of the text
        // wasn't on it yet: read it afresh.
        // A page that stays the same is asked ever less often.
        let waited = Date().timeIntervalSince(loadedAt)
        let calm = min(Self.sameWait, Self.calmWait * Double(1 << min(sameReads, 2)))
        guard waited >= max(emptyReads < Self.quickReads ? Self.quickWait : 1, readTook * 4) else { return nil }
        // Sooner once it says something else: you're back from another chat.
        guard emptyReads < Self.quickReads || waited >= calm || changed else { return nil }
        return readPage(for: place) ? mapped(place) : nil
    }

    func prepare(sentence: Int) {
        guard let version = reading.withLock({ $0?.version }), version != mapVersion else { return }
        lineUpAnew(for: version)
        _ = readPage(for: SpokenPlace(sentence: sentence, range: NSRange(location: 0, length: 1)))
        readAhead = true
    }

    /// Another reading, or this one cut differently: forget how the last one lined up.
    private func lineUpAnew(for version: Int) {
        guard version != mapVersion else { return }
        mapVersion = version
        readAhead = false
        map = nil
        loadedAt = .distantPast
        emptyReads = 0
        sameReads = 0
    }

    /// The page isn't the one last read any more, judged by a text in its middle.
    private var changed: Bool {
        guard !runs.isEmpty else { return false }
        let run = runs[runs.count / 2]
        return grabber.elementText(run.element) != text.substring(with: NSRange(location: run.start, length: run.length))
    }

    /// The word's box, if the page still says there what it said when it was read.
    private func mapped(_ place: SpokenPlace) -> CGRect? {
        let range: NSRange
        switch map?.spot(sentence: place.sentence, range: place.range) {
        case .word(let r), .near(let r): range = r
        case .missing, nil: return nil
        }
        guard let run = runs.first(where: { range.location < $0.start + $0.length }),
              grabber.elementText(run.element) == text.substring(with: NSRange(location: run.start, length: run.length)),
              let box = box(for: range) else { return nil }
        if let last = lastRange, range.location < last.location - 150 || range.location > last.location + 1500 {
            Log.write("highlight: moved \(range.location - last.location) chars, with the voice, to \(Log.quote(text.substring(with: range)))")
        }
        lastRange = range
        return box
    }

    /// Reads the page and lines the whole reading up with it: the first area
    /// that has this word, or else the one with most of the reading.
    private func readPage(for place: SpokenPlace) -> Bool {
        guard let sentences = reading.withLock({ $0?.sentences }) else { return false }
        let began = Date(), again = loadedAt != .distantPast
        var best: (page: Page, map: ReadingMap)?
        for area in areas() {
            guard let page = area() else { continue }
            let map = ReadingMap(sentences: sentences, page: page.text, start: page.cursor)
            if best == nil || map.found > best!.map.found { best = (page, map) }
            if map.spot(sentence: place.sentence, range: place.range) != .missing {
                best = (page, map)
                break
            }
        }
        readTook = Date().timeIntervalSince(began)
        loadedAt = Date()
        emptyReads += 1
        let same = best.map { text.isEqual(to: $0.page.text) } ?? false
        sameReads = same ? sameReads + 1 : 0
        if !same { lastRange = nil }
        loaded = best != nil
        map = best?.map
        if !again || emptyReads <= Self.quickReads {
            Log.write("highlight: page read\(again ? " again" : "") in \(Int(readTook * 1000)) ms — \(best.map { "\(Int($0.map.found * 100))% of the reading is on it" } ?? "no text there yet")")
        }
        guard let best else { return false }
        runs = best.page.runs
        finder = WordFinder(text: best.page.text, cursor: best.page.cursor)
        return true
    }

    /// Debug: the page text around the current position.
    var debugContext: String {
        let lo = max(0, finder.cursor - 60), hi = min(text.length, finder.cursor + 160)
        return text.substring(with: NSRange(location: lo, length: hi - lo)).replacingOccurrences(of: "\n", with: "⏎") + " (at \(finder.cursor) of \(text.length))"
    }

    /// Box of a text range, piece by piece across elements, kept to one line.
    private func box(for range: NSRange) -> CGRect? {
        var boxes: [CGRect] = []
        for run in runs where run.start < NSMaxRange(range) && run.start + run.length > range.location {
            let lo = max(range.location, run.start), hi = min(NSMaxRange(range), run.start + run.length)
            // Word by word: a range that wraps onto the next line would
            // otherwise come back as one box covering both lines.
            text.enumerateSubstrings(in: NSRange(location: lo, length: hi - lo), options: .byWords) { _, r, _, _ in
                if let b = self.grabber.textBounds(run.element, NSRange(location: r.location - run.start, length: r.length)) { boxes.append(b) }
            }
        }
        guard let first = boxes.first else { return nil }
        return boxes.dropFirst().reduce(first) { acc, b in abs(b.midY - acc.midY) < acc.height * 0.5 ? acc.union(b) : acc }
    }
}

extension TextGrabber {
    /// A native text view: one run, starting at `start`.
    func textViewLocator(_ el: AXUIElement, text: String, start: Int) -> TextRunLocator {
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return TextRunLocator(grabber: self, pid: pid, viewport: { [weak self] in self?.visibleFrame(of: el) }) {
            [{ ([TextRunLocator.Run(element: el, start: 0, length: (text as NSString).length)], text, start) }]
        }
    }

    /// The text pieces inside the given page elements, from the first one on
    /// (auto-read: the message it picked).
    /// `column`: the chat's own panel. The page also holds a sidebar and side
    /// panes; a glide scrolls whatever is under the pointer, so the visible
    /// area is narrowed to the chat's column.
    func elementsLocator(web: AXUIElement, roots: [AXUIElement], column: AXUIElement? = nil) -> WordLocator {
        var pid: pid_t = 0
        AXUIElementGetPid(web, &pid)
        let viewport: () -> CGRect? = { [weak self] in
            guard let self, let v = self.visibleFrame(of: web) else { return nil }
            guard let c = column.flatMap({ self.frame($0) }), c.width > 100 else { return v }
            let narrowed = CGRect(x: c.minX, y: v.minY, width: c.width, height: v.height).intersection(v)
            return narrowed.isNull || narrowed.width < 100 ? v : narrowed
        }
        return TextRunLocator(grabber: self, pid: pid, viewport: viewport) { [self] in
            // The message's own elements are gone once the chat redraws it: then
            // look through the chat's whole column.
            var areas: [() -> TextRunLocator.Page?] = [{ [self] in textRuns(in: roots) }]
            if let column { areas.append { [self] in textRuns(in: [column]).map { ($0.runs, $0.text, nil) } } }
            return areas + rebuiltAreas(web)
        }
    }

    /// Where to look once the elements known at the start are gone: the page's
    /// conversation (or main part) as it is now, then the whole page. Where
    /// reading is in them isn't known.
    private func rebuiltAreas(_ web: AXUIElement) -> [() -> TextRunLocator.Page?] {
        func anywhere(_ el: AXUIElement?) -> TextRunLocator.Page? {
            el.flatMap { textRuns(in: [$0]) }.map { ($0.runs, $0.text, nil) }
        }
        return [{ [self] in anywhere(mainArea(of: web)) }, { anywhere(web) }]
    }

    /// The page's conversation, else its main part, looked up afresh.
    private func mainArea(of web: AXUIElement) -> AXUIElement? {
        var queue = [web], main: AXUIElement?
        var i = 0
        while i < queue.count, i < 4000 {
            let e = queue[i]
            i += 1
            let sub = string(e, kAXSubroleAttribute)
            if readScope == .conversation, sub == "AXApplicationGroup", string(e, "AXRoleDescription") == "feed" { return e }
            if main == nil, sub == "AXLandmarkMain" {
                main = e
                if readScope != .conversation { return e }
                queue = [e]  // the feed, if there is one, is inside
                i = 0
            }
            if role(e) != "AXStaticText" { queue.append(contentsOf: children(e)) }
        }
        return main
    }

    /// The text pieces inside `roots`, in reading order, and where `start` begins
    /// among them (nil when it isn't there any more).
    private func textRuns(in roots: [AXUIElement], from start: AXUIElement? = nil) -> TextRunLocator.Page? {
        var runs: [TextRunLocator.Run] = []
        var text = ""
        var length = 0
        var cursor: Int?
        var visited = 0
        func walk(_ e: AXUIElement) {
            guard visited < 20000 else { return }
            visited += 1
            if cursor == nil, let start, CFEqual(e, start) { cursor = length }
            let r = role(e)
            guard r == "AXStaticText" else {
                for c in readingChildren(e, role: r) { walk(c) }
                return
            }
            let v = string(e, kAXValueAttribute) ?? ""
            let n = (v as NSString).length
            guard n > 0 else { return }
            runs.append(.init(element: e, start: length, length: n))
            text += v + "\n"
            length += n + 1
        }
        roots.forEach(walk)
        return runs.isEmpty ? nil : (runs, text, start == nil ? 0 : cursor)
    }

    /// A web page: the text pieces of the post or message holding the start
    /// (or of the whole page for page-long reads), searching from that piece.
    func webLocator(web: AXUIElement, start marker: CFTypeRef?, element hint: AXUIElement?, wholePage: Bool) -> WordLocator {
        var pid: pid_t = 0
        AXUIElementGetPid(web, &pid)
        return TextRunLocator(grabber: self, pid: pid, viewport: { [weak self] in self?.visibleFrame(of: web) }) { [self] in
            // The area reading covers (the reply, or the whole conversation, as set);
            // failing that, the conversation area — never the whole window first, whose
            // sidebar and history used up the walk before the later text.
            func tapped() -> TextRunLocator.Page? {
                let fromMarker = marker.flatMap { paramValue(web, "AXUIElementForTextMarker", $0) }
                    .flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
                // The element tapped decides the area: a paragraph's start position is
                // often reported as the end of the element before it — sometimes the
                // previous reply, whose article then hid everything being read.
                guard let start = hint ?? fromMarker else { return nil }
                if wholePage { return textRuns(in: [web], from: start) }
                var root = readBoundary(of: start, scope: readScope)
                if readScope != .page, root.map({ CFEqual($0, web) }) ?? true { root = readBoundary(of: start, scope: .conversation) }
                return root.flatMap { textRuns(in: [$0], from: start) } ?? textRuns(in: [web], from: start)
            }
            // The tapped element goes when the page redraws its text (chats do as
            // they scroll). The area it was in goes too, so that is looked up again:
            // holding on to it lost the highlight for the rest of the reading.
            return [tapped] + rebuiltAreas(web)
        }
    }

    /// Debug: the paragraph grab a tap on `el` would make (as webGrab does).
    /// Debug: the named app's front window and the chain of roles at a point in it.
    func windowFrame(inApp name: String) -> (pid_t, CGRect)? {
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == name }) else { return nil }
        enableWebAccessibility(pid: app.processIdentifier)
        usleep(800_000)
        let wins = (attr(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) as? [AXUIElement]) ?? []
        guard let f = wins.compactMap({ frame($0) }).max(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
        return (app.processIdentifier, f)
    }

    /// Debug: what lies under the element hit at `p`, a few levels down.
    func treeReport(at p: CGPoint) -> String {
        var el: AXUIElement?
        let target = Self.testHitPID.map { AXUIElementCreateApplication($0) } ?? system
        guard AXUIElementCopyElementAtPosition(target, Float(p.x), Float(p.y), &el) == .success, let hit = el else { return "no hit" }
        var out: [String] = []
        func dump(_ e: AXUIElement, _ depth: Int) {
            guard out.count < 60 else { return }
            let f = frame(e).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "-"
            let kids = children(e)
            let t = (string(e, kAXValueAttribute) ?? "").prefix(30)
            out.append(String(repeating: "  ", count: depth) + "\(role(e) ?? "?")/\(string(e, kAXSubroleAttribute) ?? "") [\(f)] kids=\(kids.count) “\(t)”")
            guard depth < 7 else { return }
            for c in kids.prefix(4) { dump(c, depth + 1) }
        }
        dump(hit, 0)
        return out.joined(separator: "\n")
    }

    /// Debug: the screen box of the first page text containing `needle`.
    func findText(_ needle: String, pid: pid_t) -> CGRect? {
        var queue: [AXUIElement] = (attr(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var seen = 0
        while !queue.isEmpty, seen < 30000 {
            let e = queue.removeFirst()
            seen += 1
            if role(e) == "AXStaticText", let v = string(e, kAXValueAttribute), v.contains(needle) { return frame(e) }
            queue.append(contentsOf: children(e))
        }
        return nil
    }

    /// Debug: the raw hit, its children, and every page text whose box holds the point.
    func hitReport(at p: CGPoint) -> String {
        var el: AXUIElement?
        let target = Self.testHitPID.map { AXUIElementCreateApplication($0) } ?? system
        guard AXUIElementCopyElementAtPosition(target, Float(p.x), Float(p.y), &el) == .success, let hit = el else { return "no hit" }
        var out = "hit \(role(hit) ?? "?")/\(string(hit, kAXSubroleAttribute) ?? "") \(frame(hit).map { "\($0)" } ?? "?") kids:"
        for c in children(hit).prefix(12) { out += "\n   \(role(c) ?? "?") \(frame(c).map { "\($0)" } ?? "?") “\((string(c, kAXValueAttribute) ?? "").prefix(30))”" }
        guard let web = ancestor(of: hit, role: "AXWebArea") else { return out + "\n no web" }
        var hits: [String] = []
        var n = 0
        func walk(_ e: AXUIElement, _ path: String) {
            guard n < 20000 else { return }
            n += 1
            if role(e) == "AXStaticText" {
                if let f = frame(e), f.insetBy(dx: 0, dy: -6).contains(p) {
                    var names: CFArray?
                    AXUIElementCopyParameterizedAttributeNames(e, &names)
                    var cf = CFRange(location: 0, length: 4)
                    var b: CFTypeRef?
                    let err = AXUIElementCopyParameterizedAttributeValue(e, kAXBoundsForRangeParameterizedAttribute as CFString, AXValueCreate(.cfRange, &cf)!, &b)
                    let dbg = " est=\(textBounds(e, NSRange(location: 0, length: min(4, (string(e, kAXValueAttribute) ?? "").utf16.count))).map { "\($0)" } ?? "nil")"
                    hits.append(dbg + " \(path.suffix(40)) \(f) “\((string(e, kAXValueAttribute) ?? "").prefix(40))” bounds err \(err.rawValue) \(b.map { "\($0)" }?.suffix(60) ?? "") params \((names as? [String]) ?? [])")
                }
                return
            }
            for c in children(e) { walk(c, path + ">" + (role(c) ?? "?").replacingOccurrences(of: "AX", with: "")) }
        }
        walk(web, "")
        return out + "\n texts at point (\(n) visited):\n   " + hits.suffix(6).joined(separator: "\n   ")
    }

    /// Test only: a locator that knows none of the page's elements, as after a rebuild.
    func rebuiltLocatorForTest(_ el: AXUIElement) -> TextRunLocator? {
        guard let web = ancestor(of: el, role: "AXWebArea") else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(web, &pid)
        return TextRunLocator(grabber: self, pid: pid, viewport: { [weak self] in self?.visibleFrame(of: web) }) { [self] in rebuiltAreas(web) }
    }

    func grabForTest(_ el: AXUIElement) -> Grab? {
        guard let web = ancestor(of: el, role: "AXWebArea"), let f = frame(el) else { return nil }
        return webGrab(.paragraph, web: web, el: el, at: CGPoint(x: f.minX + 5, y: f.minY + min(f.height / 2, 8)))
    }

    /// Debug: a web locator starting at `el`'s paragraph, plus that paragraph's text.
    func locatorForTest(_ el: AXUIElement) -> (locator: WordLocator, text: String)? {
        guard let web = ancestor(of: el, role: "AXWebArea"),
              let r = paramValue(web, "AXTextMarkerRangeForUIElement", attrElement(el, kAXParentAttribute) ?? el),
              let text = paramString(web, "AXStringForTextMarkerRange", r) else { return nil }
        return (webLocator(web: web, start: AXTextMarkerRangeCopyStartMarker(r as! AXTextMarkerRange), element: el, wholePage: false), text)
    }
}

/// Word highlight for OCR readings: Vision gives a box per printed line, and
/// each word's share of its line gives a close-enough box for the marker.
/// The boxes come from one screenshot, so they can't follow scrolling — the
/// highlight hides if the page moves.
final class OCRLocator: WordLocator, @unchecked Sendable {
    private struct Word { let norm: String; let rect: CGRect; let textAfter: String }
    private let words: [Word]
    private var cursor = 0
    private var found = false
    private var lastBox: CGRect?
    let pid: pid_t

    /// Word index where the tapped paragraph starts: the first word is looked
    /// for there before anywhere else.
    private let hint: Int

    init(lines: [OCRLayout.Line], pid: pid_t, hintLine: Int = 0) {
        self.pid = pid
        let before = lines.prefix(max(0, hintLine)).reduce(0) { $0 + $1.text.split(separator: " ").count }
        var out: [Word] = []
        for (li, line) in lines.enumerated() {
            let parts = line.text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            let total = max(line.text.count, 1)
            var consumed = 0
            for (i, part) in parts.enumerated() {
                let share = line.rect.width / CGFloat(total)
                let x = line.rect.minX + CGFloat(consumed) * share
                let w = max(CGFloat(part.count) * share, 8)
                let after = (parts[i...].joined(separator: " ") + " " + lines[(li + 1)...].prefix(2).map(\.text).joined(separator: " ")).prefix(90)
                out.append(Word(norm: normalizedWord(part), rect: CGRect(x: x, y: line.rect.minY, width: w, height: line.rect.height),
                                textAfter: String(after)))
                consumed += part.count + 1
            }
        }
        words = out
        hint = min(before, max(out.count - 1, 0))
    }

    func locate(_ phrase: String, next: String) -> CGRect? {
        let wanted = phrase.split(separator: " ").map { normalizedWord(String($0)) }.filter { !$0.isEmpty }
        guard let first = wanted.first else { return nil }
        if !found {
            // The first word: a short word like "The" is on the screen many
            // times, and taking the topmost put the highlight far above the
            // text. Take the place where the most of the following words agree,
            // nearest to the tapped paragraph.
            let ahead = (wanted + next.split(separator: " ").map { normalizedWord(String($0)) }.filter { !$0.isEmpty }).prefix(8)
            var best: (i: Int, score: Int, distance: Int)?
            for i in words.indices where words[i].norm == first {
                var score = 1
                for (k, w) in ahead.enumerated().dropFirst() {
                    guard i + k < words.count, words[i + k].norm == w else { break }
                    score += 1
                }
                let distance = abs(i - hint)
                if best == nil || score > best!.score || (score == best!.score && distance < best!.distance) {
                    best = (i, score, distance)
                }
            }
            // One lone matching word far from the tap is a guess, not a match.
            guard let b = best, b.score >= min(3, ahead.count) || b.distance < 40 else { return nil }
            cursor = b.i
        }
        let window = found ? min(cursor + 30, words.count) : min(cursor + 1, words.count)
        for i in cursor..<window where words[i].norm == first {
            var box = words[i].rect
            var j = i
            for w in wanted.dropFirst() {
                guard j + 1 < words.count, words[j + 1].norm == w else { break }
                j += 1
                if abs(words[j].rect.midY - box.midY) < box.height { box = box.union(words[j].rect) }
            }
            cursor = j + 1
            found = true
            lastBox = box
            return box
        }
        return nil
    }

    func remeasure() -> CGRect? { lastBox }
    func visibleArea() -> CGRect? { nil }
    func pageBottom(below view: CGRect) -> CGFloat? { nil }
    func scrollArea(under point: CGPoint) -> CGRect? { nil }
    var tracksScrolling: Bool { false }
    var debugView: String { "OCR boxes: \(words.count) words, cursor \(cursor)" }

    func textNear(point: CGPoint) -> String? {
        words.first { $0.rect.insetBy(dx: -1, dy: -2).contains(point) }?.textAfter
    }
}
