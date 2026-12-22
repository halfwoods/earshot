import Foundation

/// Decides when the call app has hung up. Pure state, fed one Core Audio snapshot a second.
struct CallEndRule {
    static let inactivityLimit: TimeInterval = 15
    /// Many call apps keep their speaker output open after a call, so a
    /// released microphone also ends it, once the other side has gone quiet too.
    static let micReleasedLimit: TimeInterval = 30

    struct Snapshot {
        let inputActive: Bool
        let outputActive: Bool
        let matchingProcessCount: Int32
        let appRunning: Bool
        let valid: Bool
        /// When Earshot last heard anyone on the other side, from system audio.
        var theyLastSpoke: Date? = nil
    }

    enum Reason: Equatable {
        case appQuit
        case appWentQuiet
        case micReleased
    }

    private var sawInput = false
    private var sawOutput = false
    /// Only a call that has used both mic and speaker can end; otherwise an
    /// app that hasn't joined yet would look finished.
    private var armed = false
    private var inactiveSince: Date?
    private var micQuietSince: Date?

    mutating func update(_ snapshot: Snapshot, now: Date) -> Reason? {
        // Core Audio resets and device changes must never look like a hang-up.
        guard snapshot.valid else {
            inactiveSince = nil
            micQuietSince = nil
            return nil
        }
        sawInput = sawInput || snapshot.inputActive
        sawOutput = sawOutput || snapshot.outputActive
        armed = armed || (sawInput && sawOutput)

        let active = snapshot.inputActive || snapshot.outputActive
        if active {
            inactiveSince = nil
        } else if armed, inactiveSince == nil {
            inactiveSince = now
        }
        if snapshot.inputActive {
            micQuietSince = nil
        } else if armed, micQuietSince == nil {
            micQuietSince = now
        }
        guard armed else { return nil }

        if !active {
            if !snapshot.appRunning, snapshot.matchingProcessCount == 0 {
                return .appQuit
            }
            if let inactiveSince, now.timeIntervalSince(inactiveSince) >= Self.inactivityLimit {
                return .appWentQuiet
            }
        }
        // Apps keep the microphone while you're muted, so a released one
        // means the call is over, unless the other side is still talking.
        if let micQuietSince, now.timeIntervalSince(micQuietSince) >= Self.micReleasedLimit,
           snapshot.theyLastSpoke.map({ now.timeIntervalSince($0) >= Self.micReleasedLimit }) ?? true {
            return .micReleased
        }
        return nil
    }
}

/// Runs `CallEndMonitor` for the app being transcribed and reports
/// once, on the main thread, when that app's call has ended.
final class CallEndWatcher {
    private static let lock = NSLock()
    private static var active: CallEndWatcher?

    private let onEnded: (CallEndRule.Reason) -> Void
    /// Read on the monitor's queue, so it must be thread-safe.
    private let theyLastSpoke: () -> Date?
    private var rule = CallEndRule()
    private var fired = false

    init(theyLastSpoke: @escaping () -> Date? = { nil }, onEnded: @escaping (CallEndRule.Reason) -> Void) {
        self.theyLastSpoke = theyLastSpoke
        self.onEnded = onEnded
    }

    /// Returns false when the app can't be attributed, so the user stops the call by hand.
    func start(app: WatchedApp) -> Bool {
        Self.lock.lock()
        Self.active = self
        Self.lock.unlock()
        let target = app.callEndTarget
        let status = CallEndMonitor.shared.start(
            providerFamily: target.providerFamily,
            targetCategory: target.targetCategory,
            preferredBundleID: app.bundleId,
            callback: Self.onSnapshot
        )
        if status < 0 {
            NSLog("[Earshot] Call-end monitor didn't start for \(app.bundleId) (status \(status))")
            stop()
            return false
        }
        return true
    }

    func stop() {
        CallEndMonitor.shared.stop()
        Self.lock.lock()
        if Self.active === self { Self.active = nil }
        Self.lock.unlock()
    }

    /// Runs on the monitor's serial queue.
    private func handle(_ snapshot: CallEndRule.Snapshot) {
        var snapshot = snapshot
        snapshot.theyLastSpoke = theyLastSpoke()
        guard !fired, let reason = rule.update(snapshot, now: Date()) else { return }
        fired = true
        let onEnded = onEnded
        DispatchQueue.main.async { onEnded(reason) }
    }

    private static let onSnapshot: CallEndMonitorCallback = { input, output, count, running, valid in
        lock.lock()
        let watcher = active
        lock.unlock()
        watcher?.handle(CallEndRule.Snapshot(
            inputActive: input,
            outputActive: output,
            matchingProcessCount: count,
            appRunning: running,
            valid: valid
        ))
    }
}
