import Combine
import EarshotCore
import Foundation
import MediaPlayer

/// Lets earbud buttons (and the keyboard's media keys) control a reading:
/// press to pause and resume, next and previous to skip.
///
/// macOS sends those buttons to the app that is "now playing". Earshot takes
/// that place only while it reads something you asked for, and gives it back
/// as soon as the reading ends, so your music and videos keep the buttons the
/// rest of the time.
@MainActor
final class MediaKeys {
    private let reader: Reader
    private let settings: Settings
    private var bag = Set<AnyCancellable>()
    private var listening = false
    private var letGo: DispatchWorkItem?

    /// A paused reading keeps the buttons this long, so a press can resume it.
    private static let keepWhilePaused: TimeInterval = 5 * 60

    init(reader: Reader, settings: Settings) {
        self.reader = reader
        self.settings = settings
        reader.$state.removeDuplicates().sink { [weak self] in self?.follow($0) }.store(in: &bag)
        // A press during a call must never bring the reading back into your ear.
        CallWatch.shared.onStart.append { [weak self] in self?.release() }
        CallWatch.shared.onEnd.append { [weak self] in
            guard let self else { return }
            self.follow(self.reader.state)
        }
        settings.$mediaKeysControl.dropFirst().removeDuplicates().sink { [weak self] on in
            guard let self else { return }
            self.follow(on ? self.reader.state : .idle, allowed: on)
        }.store(in: &bag)
    }

    private func follow(_ state: Reader.State, allowed: Bool? = nil) {
        letGo?.cancel()
        letGo = nil
        guard allowed ?? settings.mediaKeysControl, reader.takesMediaKeys, !CallWatch.shared.inCall else { release(); return }
        switch state {
        case .idle:
            release()
        case .preparing:
            break  // not heard yet; a gap between sentences changes nothing
        case .speaking:
            claim(.playing)
        case .paused:
            claim(.paused)
            let work = DispatchWorkItem { [weak self] in self?.release() }
            letGo = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.keepWhilePaused, execute: work)
        }
    }

    private func claim(_ state: MPNowPlayingPlaybackState) {
        if !listening { listen() }
        let center = MPNowPlayingInfoCenter.default()
        // Never the text itself: this is shown in Control Center and sent to the earbuds.
        center.nowPlayingInfo = [
            MPMediaItemPropertyTitle: "Reading aloud",
            MPMediaItemPropertyArtist: "Earshot",
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: state == .playing ? 1.0 : 0.0,
        ]
        center.playbackState = state
    }

    private func release() {
        guard listening else { return }
        listening = false
        for command in commands { command.removeTarget(nil) }
        let center = MPNowPlayingInfoCenter.default()
        center.playbackState = .stopped
        center.nowPlayingInfo = nil
    }

    private var commands: [MPRemoteCommand] {
        let c = MPRemoteCommandCenter.shared()
        return [c.togglePlayPauseCommand, c.playCommand, c.pauseCommand, c.stopCommand, c.nextTrackCommand, c.previousTrackCommand]
    }

    private func listen() {
        listening = true
        let c = MPRemoteCommandCenter.shared()
        on(c.togglePlayPauseCommand) { $0.togglePause() }
        on(c.playCommand) { if $0.state == .paused { $0.togglePause() } }
        on(c.pauseCommand) { if $0.state != .paused { $0.togglePause() } }
        on(c.stopCommand) { $0.stop() }
        on(c.nextTrackCommand) { [settings] in settings.mediaKeysSkip == .paragraph ? $0.skipParagraph(1) : $0.skip(1) }
        on(c.previousTrackCommand) { [settings] in settings.mediaKeysSkip == .paragraph ? $0.skipParagraph(-1) : $0.skip(-1) }
    }

    private func on(_ command: MPRemoteCommand, _ run: @escaping @MainActor (Reader) -> Void) {
        command.addTarget { [weak self] event in
            // Earshot itself presses play/pause to pause a video for a reading:
            // that press is never meant for the reading.
            guard !MediaControl.isPressingKey else { return .noActionableNowPlayingItem }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.listening, self.reader.isActive, !CallWatch.shared.inCall else { return }
                    Log.write("media key: \(event.command.label)")
                    run(self.reader)
                }
            }
            return .success
        }
    }
}

private extension MPRemoteCommand {
    var label: String {
        let c = MPRemoteCommandCenter.shared()
        return switch self {
        case c.togglePlayPauseCommand: "play/pause"
        case c.playCommand: "play"
        case c.pauseCommand: "pause"
        case c.stopCommand: "stop"
        case c.nextTrackCommand: "next"
        case c.previousTrackCommand: "previous"
        default: "other"
        }
    }
}
