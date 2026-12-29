import AppKit
import EarshotCore

// `claude` runs this for the tools of a voice conversation: no app, only answers.
if CommandLine.arguments.dropFirst().first == TalkTools.flag {
    while let line = readLine(strippingNewline: true) {
        if let answer = TalkTools.reply(to: Data(line.utf8), chat: CommandLine.arguments.contains(TalkTools.withChat)) { try? FileHandle.standardOutput.write(contentsOf: answer) }
    }
    exit(0)
}

// Puts the screen's brightness back should Earshot die while it holds it dark.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == DarkScreen.guardianFlag, let app = pid_t(CommandLine.arguments[2]) {
    DarkScreen.guardBrightness(of: app)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.mainMenu = MainMenu.make()
    // Accessory = menu-bar only, no Dock icon.
    app.setActivationPolicy(.accessory)
    app.run()
}
