import Foundation

/// Who has the floor in a voice conversation: takes what was heard, written and
/// played, and says what to do about it. No timers, sound or processes in here.
public struct TalkFlow: Sendable {
    public enum Phase: String, Sendable { case listening, hearing, thinking, speaking }

    public enum Event: Equatable, Sendable {
        /// Sound that may be speech.
        case sound
        /// Words so far, and the words once the turn is over.
        case partial(String), final(String)
        /// Nothing more came after a turn that stopped half-way.
        case waited
        /// From Claude: a sentence of the reply, and its end.
        case sentence(String), replyEnded
        /// From the voice: a sentence was heard to its end; nothing is left to play.
        case played(String), voiceEmpty
        /// Something to say that Claude on the call didn't write, and what to tell it with the user's next words.
        case announce([String], note: String)
        /// Esc.
        case hush
        /// Never mind any of it: also what was said and not sent yet. Claude is told `note` with the user's next words.
        case forget(note: String)
    }

    public enum Act: Equatable, Sendable {
        case holdVoice, resumeVoice
        /// Forget the reply: stop writing it, stop playing it.
        case dropReply
        case speak(String), send(String)
        /// Tell me (`waited`) if nothing more is said for a moment.
        case waitForMore
        case hangUp, micOff
    }

    /// Being spoken to right now.
    private var hearing = false
    private var writing = false
    private var voicing = false
    /// The voice is held, until it's clear whether that sound was words.
    private var held = false
    private var said = ""
    private var given: [String] = [], heard: [String] = []
    private var note = ""
    /// The user's words that were sent last, as they were heard.
    public private(set) var lastSaid = ""

    public init() {}

    public var phase: Phase { hearing ? .hearing : voicing ? .speaking : writing ? .thinking : .listening }

    /// Nobody is saying anything, and nothing half said is waiting for its rest.
    public var isFree: Bool { phase == .listening && said.isEmpty }

    public mutating func on(_ event: Event) -> [Act] {
        switch event {
        case .sound:
            hearing = true
            guard voicing, !held else { return [] }
            held = true
            return [.holdVoice]
        case .partial(let text):
            // Words, not a cough: whatever is being said or written gives way.
            guard SpokenTurn(text) != .nothing else { return [] }
            return drop()
        case .final(let text):
            hearing = false
            switch SpokenTurn(text) {
            case .nothing:
                guard held else { return said.isEmpty ? [] : [.waitForMore] }
                held = false
                return [.resumeVoice]
            case .hush:
                said = ""
                return drop()
            case .hangUp:
                said = ""
                return drop() + [.hangUp]
            case .micOff:
                // A half sentence before it was all there was to say.
                return drop() + (said.isEmpty ? [] : send()) + [.micOff]
            case .unfinished:
                add(text)
                return drop() + [.waitForMore]
            case .say:
                add(text)
                return drop() + send()
            }
        case .waited:
            return hearing || said.isEmpty ? [] : send()
        case .sentence(let text):
            guard writing else { return [] }
            voicing = true
            given.append(text)
            // Someone is making a sound: not over them, until it's clear what that is.
            guard hearing, !held else { return [.speak(text)] }
            held = true
            return [.holdVoice, .speak(text)]
        case .replyEnded:
            writing = false
            return []
        case .played(let text):
            // (Not what Earshot says of its own accord.)
            if heard.count < given.count, given[heard.count] == text { heard.append(text) }
            return []
        case .voiceEmpty:
            voicing = false
            held = false
            return []
        case .announce(let sentences, let more):
            note += more
            guard isFree, !sentences.isEmpty else { return [] }
            voicing = true
            given = sentences
            heard = []
            return sentences.map { .speak($0) }
        case .hush:
            return drop()
        case .forget(let more):
            hearing = false
            said = ""
            let acts = drop()
            note += more
            return acts
        }
    }

    private mutating func add(_ text: String) {
        said = (said + " " + text.trimmingCharacters(in: .whitespacesAndNewlines)).trimmingCharacters(in: .whitespaces)
    }

    private mutating func drop() -> [Act] {
        guard writing || voicing else { return [] }
        // Claude has the whole reply in its memory, but only part of it was heard.
        if heard.count < given.count {
            note += heard.last.map { "[You were interrupted. The last sentence they heard was: “\($0)”]\n" } ?? "[You were interrupted before they heard any of that.]\n"
        }
        writing = false
        voicing = false
        held = false
        given = []
        heard = []
        return [.dropReply]
    }

    private mutating func send() -> [Act] {
        let text = note + said
        lastSaid = said
        note = ""
        said = ""
        given = []
        heard = []
        writing = true
        return [.send(text)]
    }
}
