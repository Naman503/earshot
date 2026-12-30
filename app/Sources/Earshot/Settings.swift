import AppKit
import Carbon.HIToolbox
import EarshotCore
import Foundation
import SwiftUI

/// All user preferences, persisted to UserDefaults.
@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard

    // Voice
    @Published var engine: EngineChoice { didSet { save("engine", engine.rawValue) } }
    @Published var voice: String { didSet { save("voice", voice) } }
    @Published var appleVoiceID: String { didSet { save("appleVoiceID", appleVoiceID) } }
    @Published var speed: Double { didSet { save("speed", speed) } }
    /// The speed the boost shortcut switches to.
    @Published var boostSpeed: Double { didSet { save("boostSpeed", boostSpeed) } }
    /// The speed while the slow-down key is held.
    @Published var slowSpeed: Double { didSet { save("slowSpeed", slowSpeed) } }
    /// Long readings climb from the normal speed to a faster one.
    @Published var easeLongReadings: Bool { didSet { save("easeLongReadings", easeLongReadings) } }
    /// Where that climb ends.
    @Published var easeTo: Double { didSet { save("easeTo", easeTo) } }
    /// Single keys that change speed only while held down.
    @Published var holdFasterKey: HoldKey { didSet { save("holdFasterKey", holdFasterKey.rawValue) } }
    @Published var holdSlowerKey: HoldKey { didSet { save("holdSlowerKey", holdSlowerKey.rawValue) } }
    /// 0...2, where values above 1 boost loudness through a limiter.
    @Published var volume: Double { didSet { save("volume", volume) } }

    // Text
    @Published var skipURLs: Bool { didSet { save("skipURLs", skipURLs) } }
    @Published var skipCitations: Bool { didSet { save("skipCitations", skipCitations) } }
    @Published var skipEmoji: Bool { didSet { save("skipEmoji", skipEmoji) } }
    @Published var highlightSource: Bool { didSet { save("highlightSource", highlightSource) } }
    /// Follow-along: light up the word being spoken on the page and in the bar.
    /// Follow-along marker on the page itself.
    @Published var highlightWords: Bool { didSet { save("highlightWords", highlightWords) } }
    /// Also light up the word in the now-reading bar (off: the page is enough).
    @Published var highlightWordsInBar: Bool { didSet { save("highlightWordsInBar", highlightWordsInBar) } }
    /// Briefly light up the whole paragraph that's about to be read.
    @Published var flashParagraph: Bool { didSet { save("flashParagraph", flashParagraph) } }
    @Published var highlightColor: HighlightColor { didSet { save("highlightColor", highlightColor.rawValue) } }
    @Published var highlightStyle: HighlightStyle { didSet { save("highlightStyle", highlightStyle.rawValue) } }
    /// Scroll the page to keep the spoken word in view.
    @Published var autoScroll: Bool { didSet { save("autoScroll", autoScroll) } }
    /// Seconds to wait after you scroll before following again.
    @Published var autoScrollPause: Double { didSet { save("autoScrollPause", autoScrollPause) } }
    /// How long each page glide takes, in seconds (longer is gentler).
    @Published var autoScrollGlide: Double { didSet { save("autoScrollGlide", autoScrollGlide) } }
    /// Scroll when the spoken line is this many lines from the bottom of the window.
    @Published var autoScrollTrigger: Int { didSet { save("autoScrollTrigger", autoScrollTrigger) } }
    /// How many lines each glide moves the page.
    @Published var autoScrollLines: Int { didSet { save("autoScrollLines", autoScrollLines) } }
    /// The shape of each glide: "inOut", "out" or "steady".
    @Published var autoScrollEasing: String { didSet { save("autoScrollEasing", autoScrollEasing) } }
    /// Where the spoken line lands when the page brings it back into view (share of the window from the top).
    @Published var autoScrollReturn: Double { didSet { save("autoScrollReturn", autoScrollReturn) } }
    /// Say IDs, hashes, addresses, keys and long numbers briefly.
    @Published var shortenIDs: Bool { didSet { save("shortenIDs", shortenIDs) } }
    /// In ordinary sentences, say a long file path as just its file name.
    @Published var shortenPaths: Bool { didSet { save("shortenPaths", shortenPaths) } }
    /// Reading a text again carries on from the sentence where it was stopped.
    @Published var resumeReading: Bool { didSet { save("resumeReading", resumeReading) } }
    /// When a Claude session finishes: "off", "flash" (a line on screen) or
    /// "speak" (also its name, in two or three words).
    @Published var sessionDoneCue: String { didSet { save("sessionDoneCue", sessionDoneCue) } }
    /// Where the "reply ready" card shows (ReadyCardPlace raw value), and the
    /// spot it was dragged to.
    @Published var readyCardPlace: String { didSet { save("readyCardPlace", readyCardPlace) } }
    @Published var readyCardOrigin: String { didSet { save("readyCardOrigin", readyCardOrigin) } }
    /// Finished replies are kept in the listening queue.
    @Published var queueReplies: Bool { didSet { save("queueReplies", queueReplies) } }
    /// Stop the voice engine (freeing ~0.8 GB) after this many idle minutes.
    @Published var sleepVoiceWhenIdle: Bool { didSet { save("sleepVoiceWhenIdle", sleepVoiceWhenIdle) } }
    @Published var sleepVoiceAfterMinutes: Int { didSet { save("sleepVoiceAfterMinutes", sleepVoiceAfterMinutes) } }
    /// Seconds to move the word highlight later (+) or earlier (−) than measured.
    @Published var highlightOffset: Double { didSet { save("highlightOffset", highlightOffset) } }
    /// Code, commands, paths and tool rows: read fast, skip, or read normally.
    @Published var technicalText: TextPrep.TechnicalText { didSet { save("technicalText", technicalText.rawValue) } }
    /// Speed for technical text when read fast (never slower than normal).
    @Published var technicalSpeed: Double { didSet { save("technicalSpeed", technicalSpeed) } }
    @Published var showHUD: Bool { didSet { save("showHUD", showHUD) } }

    /// How far a paragraph tap reaches: paragraphs above, and below (-1 = to the end).
    @Published var paragraphsBefore: Int { didSet { save("paragraphsBefore", paragraphsBefore) } }
    @Published var paragraphsAfter: Int { didSet { save("paragraphsAfter", paragraphsAfter) } }
    /// Where "to the end" and "read from here" stop.
    @Published var readScope: ReadScope { didSet { save("readScope", readScope.rawValue) } }
    /// A tap on selected text reads the selection.
    @Published var tapReadsSelection: Bool { didSet { save("tapReadsSelection", tapReadsSelection) } }
    /// A tap in the middle of a paragraph starts at that sentence, not at the paragraph's first.
    @Published var tapStartsAtSentence: Bool { didSet { save("tapStartsAtSentence", tapStartsAtSentence) } }
    @Published var pronunciations: [Pronunciation] { didSet { saveJSON("pronunciations", pronunciations) } }
    /// Pause reading (and hold notifications) while another app uses a microphone.
    /// "centre" keeps the spoken line at one height (a teleprompter); "pages" turns a few lines near the bottom.
    @Published var followStyle: String { didSet { save("followStyle", followStyle) } }
    /// Where "centre" keeps the line, as a fraction down the visible page.
    @Published var followCentre: Double { didSet { save("followCentre", followCentre) } }
    /// "centre": how many lines are read before the page moves them up together.
    @Published var followBlockLines: Int { didSet { save("followBlockLines", followBlockLines) } }
    @Published var pauseForCalls: Bool { didSet { save("pauseForCalls", pauseForCalls) } }

    /// Short pieces of what's read go in the log, to find out why a reading went
    /// wrong. Until Earshot quits: see `Log.keepsText`.
    @Published var logText = Log.keepsText { didSet { Log.keepsText = logText } }

    // Output and media
    @Published var outputPolicy: OutputPolicy { didSet { save("outputPolicy", outputPolicy.rawValue) } }
    /// While the RustDesk Phone app is connected: hear Earshot on the phone only, or on the Mac.
    @Published var audioFrom: AudioFrom { didSet { save("audioFrom", audioFrom.rawValue) } }
    @Published var allowedDeviceUIDs: [String] { didSet { save("allowedDeviceUIDs", allowedDeviceUIDs) } }
    @Published var mediaPolicy: MediaPolicy { didSet { save("mediaPolicy", mediaPolicy.rawValue) } }
    /// How loud other audio stays while ducked (0…1).
    @Published var duckLevel: Double { didSet { save("duckLevel", duckLevel) } }
    /// What a playing video does while a notification is read out.
    @Published var notificationMediaPolicy: NotificationMediaPolicy { didSet { save("notificationMediaPolicy", notificationMediaPolicy.rawValue) } }
    /// The Kokoro voice for Hindi (Devanagari) text; empty = use the main voice.
    @Published var hindiVoice: String { didSet { save("hindiVoice", hindiVoice) } }
    /// Clicking a word while reading jumps the voice there.
    @Published var clickToJump: Bool { didSet { save("clickToJump", clickToJump) } }
    /// Pause reading (instead of stopping) when headphones disconnect mid-read.
    @Published var pauseOnDisconnect: Bool { didSet { save("pauseOnDisconnect", pauseOnDisconnect) } }

    // Input
    @Published var shortcuts: [ReadAction: KeyCombo] { didSet { saveJSON("shortcuts", shortcuts) } }
    @Published var gestures: [TrackpadTap: ReadAction] { didSet { saveJSON("gestures", gestures.map { GestureEntry(gesture: $0.key, action: $0.value) }) } }
    @Published var gesturesEnabled: Bool { didSet { save("gesturesEnabled", gesturesEnabled) } }
    /// Earbud buttons and the keyboard's media keys control Earshot while it reads.
    @Published var mediaKeysControl: Bool { didSet { save("mediaKeysControl", mediaKeysControl) } }
    /// What their "next" and "previous" move by.
    @Published var mediaKeysSkip: SkipUnit { didSet { save("mediaKeysSkip", mediaKeysSkip.rawValue) } }
    @Published var escapeStops: Bool { didSet { save("escapeStops", escapeStops) } }

    // Notifications
    @Published var notificationsEnabled: Bool { didSet { save("notificationsEnabled", notificationsEnabled) } }
    @Published var notificationMode: NotificationMode { didSet { save("notificationMode", notificationMode.rawValue) } }
    @Published var appModes: [String: NotificationMode] { didSet { saveJSON("appModes", appModes) } }
    @Published var knownApps: [String] { didSet { save("knownApps", knownApps) } }
    @Published var readShortInFull: Bool { didSet { save("readShortInFull", readShortInFull) } }
    @Published var summarizeLong: Bool { didSet { save("summarizeLong", summarizeLong) } }
    /// Offer a Haiku summary (the Summarize pill) when you tap a long Claude reply.
    /// The words of a voice conversation show under its bar.
    @Published var talkShows: Bool { didSet { save("talkShows", talkShows) } }
    /// Voice conversations may send what you ask for to the Claude chat on screen. Off until switched on.
    @Published var talkSends: Bool { didSet { save("talkSends", talkSends) } }
    @Published var summarizeReplies: Bool { didSet { save("summarizeReplies", summarizeReplies) } }
    @Published var tapAnswersPrompt: Bool { didSet { save("tapAnswersPrompt", tapAnswersPrompt) } }
    @Published var interruptReading: Bool { didSet { save("interruptReading", interruptReading) } }
    @Published var quietHours: Bool { didSet { save("quietHours", quietHours) } }
    @Published var quietStart: Int { didSet { save("quietStart", quietStart) } }
    @Published var quietEnd: Int { didSet { save("quietEnd", quietEnd) } }

    // Auto-read
    @Published var autoReadEnabled: Bool { didSet { save("autoReadEnabled", autoReadEnabled) } }
    @Published var autoReadRules: [AutoReadRule] { didSet { saveJSON("autoReadRules", autoReadRules) } }


    func mode(for app: String) -> NotificationMode {
        if let m = appModes[app] { return m }
        // Claude's "reply finished" banners repeat what the session card already
        // says, and they cut into what you're listening to: quiet unless chosen.
        if app == "Claude", sessionDoneCue != "off" { return .mute }
        return notificationMode
    }

    struct GestureEntry: Codable { var gesture: TrackpadTap; var action: ReadAction }

    static let defaultShortcuts: [ReadAction: KeyCombo] = {
        let ctrlOpt = UInt32(controlKey | optionKey)
        return [
            .smartRead: KeyCombo(keyCode: UInt32(kVK_ANSI_R), modifiers: ctrlOpt),
            .fromHere: KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: ctrlOpt),
            .window: KeyCombo(keyCode: UInt32(kVK_ANSI_W), modifiers: ctrlOpt),
            .section: KeyCombo(keyCode: UInt32(kVK_ANSI_B), modifiers: ctrlOpt),
            .visible: KeyCombo(keyCode: UInt32(kVK_ANSI_V), modifiers: ctrlOpt),
            .pauseResume: KeyCombo(keyCode: UInt32(kVK_ANSI_P), modifiers: ctrlOpt),
            .stop: KeyCombo(keyCode: UInt32(kVK_ANSI_S), modifiers: ctrlOpt),
            .nextSentence: KeyCombo(keyCode: UInt32(kVK_RightArrow), modifiers: ctrlOpt),
            .previousSentence: KeyCombo(keyCode: UInt32(kVK_LeftArrow), modifiers: ctrlOpt),
            .faster: KeyCombo(keyCode: UInt32(kVK_UpArrow), modifiers: ctrlOpt),
            .slower: KeyCombo(keyCode: UInt32(kVK_DownArrow), modifiers: ctrlOpt),
            .nextParagraph: KeyCombo(keyCode: UInt32(kVK_RightArrow), modifiers: ctrlOpt | UInt32(shiftKey)),
            .previousParagraph: KeyCombo(keyCode: UInt32(kVK_LeftArrow), modifiers: ctrlOpt | UInt32(shiftKey)),
            .clipboard: KeyCombo(keyCode: UInt32(kVK_ANSI_C), modifiers: ctrlOpt),
            .readAgain: KeyCombo(keyCode: UInt32(kVK_ANSI_Z), modifiers: ctrlOpt),
            .readNotification: KeyCombo(keyCode: UInt32(kVK_ANSI_N), modifiers: ctrlOpt),
            .summarize: KeyCombo(keyCode: UInt32(kVK_ANSI_G), modifiers: ctrlOpt),
            .autoReadToggle: KeyCombo(keyCode: UInt32(kVK_ANSI_L), modifiers: ctrlOpt),
            .boost: KeyCombo(keyCode: UInt32(kVK_ANSI_F), modifiers: ctrlOpt),
            .readLatestReply: KeyCombo(keyCode: UInt32(kVK_ANSI_E), modifiers: ctrlOpt),
            .playQueue: KeyCombo(keyCode: UInt32(kVK_ANSI_Q), modifiers: ctrlOpt),
            .whatsNeeded: KeyCombo(keyCode: UInt32(kVK_ANSI_D), modifiers: ctrlOpt),
            .talk: KeyCombo(keyCode: UInt32(kVK_ANSI_T), modifiers: ctrlOpt),
        ]
    }()

    static let defaultGestures: [TrackpadTap: ReadAction] = [
        TrackpadTap(fingers: 4, taps: 1): .paragraph,
        TrackpadTap(fingers: 4, taps: 2): .fromHere,
        TrackpadTap(fingers: 4, taps: 3): .summarize,
        TrackpadTap(fingers: 3, taps: 2): .pauseResume,
        TrackpadTap(fingers: 5, taps: 1): .stop,
    ]

    private init() {
        engine = EngineChoice(rawValue: d.string(forKey: "engine") ?? "") ?? .kokoro
        voice = d.string(forKey: "voice") ?? "af_heart"
        appleVoiceID = d.string(forKey: "appleVoiceID") ?? ""
        speed = d.object(forKey: "speed") as? Double ?? 1.8
        boostSpeed = d.object(forKey: "boostSpeed") as? Double ?? 3.0
        slowSpeed = d.object(forKey: "slowSpeed") as? Double ?? 1.3
        easeLongReadings = d.object(forKey: "easeLongReadings") as? Bool ?? true
        easeTo = d.object(forKey: "easeTo") as? Double ?? 3.1
        holdFasterKey = d.string(forKey: "holdFasterKey").flatMap(HoldKey.init) ?? .fn
        holdSlowerKey = d.string(forKey: "holdSlowerKey").flatMap(HoldKey.init) ?? .control
        volume = d.object(forKey: "volume") as? Double ?? 1.0
        skipURLs = d.object(forKey: "skipURLs") as? Bool ?? true
        skipCitations = d.object(forKey: "skipCitations") as? Bool ?? true
        skipEmoji = d.object(forKey: "skipEmoji") as? Bool ?? true
        highlightSource = d.object(forKey: "highlightSource") as? Bool ?? true
        highlightWords = d.object(forKey: "highlightWords") as? Bool ?? true
        highlightWordsInBar = d.object(forKey: "highlightWordsInBar") as? Bool ?? false
        flashParagraph = d.object(forKey: "flashParagraph") as? Bool ?? true
        autoScroll = d.object(forKey: "autoScroll") as? Bool ?? true
        autoScrollPause = d.object(forKey: "autoScrollPause") as? Double ?? 3
        autoScrollGlide = d.object(forKey: "autoScrollGlide") as? Double ?? 0.9
        autoScrollTrigger = d.object(forKey: "autoScrollTrigger") as? Int ?? 3
        autoScrollLines = d.object(forKey: "autoScrollLines") as? Int ?? 4
        autoScrollEasing = d.string(forKey: "autoScrollEasing") ?? "inOut"
        autoScrollReturn = d.object(forKey: "autoScrollReturn") as? Double ?? 0.33
        let style = d.string(forKey: "highlightStyle").flatMap(HighlightStyle.init) ?? .soft
        highlightStyle = style
        // Soft (the original look) used the accent colour; bold defaults to yellow.
        let defaultColor: HighlightColor = style == .soft ? .accent : .yellow
        highlightColor = d.string(forKey: "highlightColor").flatMap(HighlightColor.init) ?? defaultColor
        shortenIDs = d.object(forKey: "shortenIDs") as? Bool ?? true
        shortenPaths = d.object(forKey: "shortenPaths") as? Bool ?? true
        resumeReading = d.object(forKey: "resumeReading") as? Bool ?? true
        sessionDoneCue = d.string(forKey: "sessionDoneCue") ?? "speak"
        readyCardPlace = d.string(forKey: "readyCardPlace") ?? "bottomRight"
        readyCardOrigin = d.string(forKey: "readyCardOrigin") ?? ""
        queueReplies = d.object(forKey: "queueReplies") as? Bool ?? true
        sleepVoiceWhenIdle = d.object(forKey: "sleepVoiceWhenIdle") as? Bool ?? false
        sleepVoiceAfterMinutes = d.object(forKey: "sleepVoiceAfterMinutes") as? Int ?? 10
        highlightOffset = d.object(forKey: "highlightOffset") as? Double ?? 0
        technicalText = d.string(forKey: "technicalText").flatMap(TextPrep.TechnicalText.init) ?? .fast
        technicalSpeed = d.object(forKey: "technicalSpeed") as? Double ?? 4.0
        paragraphsBefore = d.object(forKey: "paragraphsBefore") as? Int ?? 0
        paragraphsAfter = d.object(forKey: "paragraphsAfter") as? Int ?? 0
        readScope = d.string(forKey: "readScope").flatMap(ReadScope.init) ?? .message
        tapReadsSelection = d.object(forKey: "tapReadsSelection") as? Bool ?? true
        tapStartsAtSentence = d.object(forKey: "tapStartsAtSentence") as? Bool ?? true
        pronunciations = Self.loadJSON("pronunciations", from: d) ?? []
        pauseForCalls = d.object(forKey: "pauseForCalls") as? Bool ?? true
        followStyle = d.string(forKey: "followStyle") ?? "centre"
        followCentre = d.object(forKey: "followCentre") as? Double ?? 0.4
        followBlockLines = d.object(forKey: "followBlockLines") as? Int ?? 6
        showHUD = d.object(forKey: "showHUD") as? Bool ?? true
        outputPolicy = OutputPolicy(rawValue: d.string(forKey: "outputPolicy") ?? "") ?? .headphonesOnly
        audioFrom = AudioFrom(rawValue: d.string(forKey: "audioFrom") ?? "") ?? .phone
        allowedDeviceUIDs = d.stringArray(forKey: "allowedDeviceUIDs") ?? []
        mediaPolicy = MediaPolicy(rawValue: d.string(forKey: "mediaPolicy") ?? "") ?? .duck
        duckLevel = d.object(forKey: "duckLevel") as? Double ?? 0.2
        notificationMediaPolicy = NotificationMediaPolicy(rawValue: d.string(forKey: "notificationMediaPolicy") ?? "") ?? .same
        hindiVoice = d.string(forKey: "hindiVoice") ?? "hf_alpha"
        clickToJump = d.object(forKey: "clickToJump") as? Bool ?? true
        pauseOnDisconnect = d.object(forKey: "pauseOnDisconnect") as? Bool ?? true
        gesturesEnabled = d.object(forKey: "gesturesEnabled") as? Bool ?? true
        escapeStops = d.object(forKey: "escapeStops") as? Bool ?? true
        mediaKeysControl = d.object(forKey: "mediaKeysControl") as? Bool ?? true
        mediaKeysSkip = d.string(forKey: "mediaKeysSkip").flatMap(SkipUnit.init) ?? .paragraph
        notificationsEnabled = d.object(forKey: "notificationsEnabled") as? Bool ?? true
        notificationMode = NotificationMode(rawValue: d.string(forKey: "notificationMode") ?? "") ?? .ask
        appModes = Self.loadJSON("appModes", from: d) ?? [:]
        knownApps = d.stringArray(forKey: "knownApps") ?? []
        readShortInFull = d.object(forKey: "readShortInFull") as? Bool ?? true
        summarizeLong = d.object(forKey: "summarizeLong") as? Bool ?? true
        talkShows = d.object(forKey: "talkShows") as? Bool ?? true
        talkSends = d.object(forKey: "talkSends") as? Bool ?? false
        summarizeReplies = d.object(forKey: "summarizeReplies") as? Bool ?? true
        tapAnswersPrompt = d.object(forKey: "tapAnswersPrompt") as? Bool ?? true
        interruptReading = d.object(forKey: "interruptReading") as? Bool ?? true
        quietHours = d.object(forKey: "quietHours") as? Bool ?? false
        quietStart = d.object(forKey: "quietStart") as? Int ?? 22
        quietEnd = d.object(forKey: "quietEnd") as? Int ?? 8
        autoReadEnabled = d.object(forKey: "autoReadEnabled") as? Bool ?? true
        autoReadRules = Self.loadJSON("autoReadRules", from: d) ?? AutoReadRule.defaults
        var loaded: [ReadAction: KeyCombo] = Self.loadJSON("shortcuts", from: d) ?? Self.defaultShortcuts
        loaded[.dictate] = nil  // removed action: its keys are free again
        // Shortcuts added in later versions get their defaults.
        for (action, combo) in Self.defaultShortcuts where loaded[action] == nil && !loaded.values.contains(combo) {
            loaded[action] = combo
        }
        shortcuts = loaded
        let entries: [GestureEntry]? = Self.loadJSON("gestures", from: d)
        var g = entries.map { Dictionary($0.map { ($0.gesture, $0.action) }, uniquingKeysWith: { a, _ in a }) } ?? Self.defaultGestures
        // Gestures added in later versions get their defaults when still free.
        for (tap, action) in Self.defaultGestures where g[tap] == nil && !g.values.contains(action) { g[tap] = action }
        g = g.filter { $0.value != .dictate }
        gestures = g
    }

    var textOptions: TextPrep.Options {
        var o = TextPrep.Options()
        o.skipURLs = skipURLs
        o.skipCitations = skipCitations
        o.skipEmoji = skipEmoji
        o.shortenIDs = shortenIDs
        o.shortenPaths = shortenPaths
        return o
    }

    /// The auto-read rules for Claude: the desktop app and claude.ai.
    static let claudePatterns = ["app:Claude", "claude.ai"]

    /// "Read new Claude replies by themselves": on when auto-read is on and
    /// both Claude rules read new text. Turning it on adds the rules if needed;
    /// turning it off leaves every other site's rule alone.
    var autoReadClaude: Bool {
        get {
            autoReadEnabled && Self.claudePatterns.allSatisfy { p in
                autoReadRules.contains { $0.pattern == p && $0.enabled && $0.newContent }
            }
        }
        set {
            var rules = autoReadRules
            for p in Self.claudePatterns {
                if let i = rules.firstIndex(where: { $0.pattern == p }) {
                    rules[i].enabled = newValue
                    if newValue { rules[i].newContent = true }
                } else if newValue {
                    rules.append(AutoReadRule(pattern: p, enabled: true, newContent: true, newPage: .nothing))
                }
            }
            autoReadRules = rules
            if newValue { autoReadEnabled = true }
        }
    }

    func resetShortcuts() { shortcuts = Self.defaultShortcuts }
    func resetGestures() { gestures = Self.defaultGestures }

    private func save(_ key: String, _ value: Any?) {
        #if !TEST_COMMANDS  // a test build shares the real app's settings: it may change its own, never yours
        d.set(value, forKey: key)
        #endif
    }
    private func saveJSON<T: Encodable>(_ key: String, _ value: T) { save(key, try? JSONEncoder().encode(value)) }
    private static func loadJSON<T: Decodable>(_ key: String, from d: UserDefaults) -> T? {
        d.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}

extension HighlightColor {
    var color: NSColor {
        switch self {
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .pink: .systemPink
        case .blue: .systemBlue
        case .accent: .controlAccentColor
        }
    }
}
