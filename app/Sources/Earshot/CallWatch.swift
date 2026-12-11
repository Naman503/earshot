import Foundation

/// Knows, at any moment, whether you're in a call or meeting (another app has
/// a microphone open). Checked every two seconds off the main thread, so
/// every place that might make a sound can ask instantly, before it does.
@MainActor
final class CallWatch {
    static let shared = CallWatch()
    private(set) var inCall = false
    /// Test only: act as if in a call.
    func debugSet(_ on: Bool) { inCall = on }
    /// Runs on the main thread when a call ends.
    var onEnd: [() -> Void] = []
    private var timer: Timer?
    private var checking = false

    func start() {
        guard timer == nil else { return }
        check()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func check() {
        guard !checking else { return }
        checking = true
        DispatchQueue.global(qos: .utility).async {
            let now = MediaControl.onCall()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.checking = false
                    guard now != self.inCall else { return }
                    self.inCall = now
                    Log.write(now ? "call: started (an app is using the microphone); staying silent" : "call: ended")
                    if !now { self.onEnd.forEach { $0() } }
                }
            }
        }
    }
}
