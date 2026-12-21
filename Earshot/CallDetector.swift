import Foundation

/// Decides when a call has started. Pure state, so the rules can be exercised without Core Audio or AppKit.
struct DetectionMachine {
    static let cooldown: TimeInterval = 45
    static let extendedCooldown: TimeInterval = 150
    /// After "Not now", the same app stays quiet this long, so a call that
    /// drops and reconnects isn't offered twice. Any other app is still offered.
    static let debounce: TimeInterval = 60
    /// Dismissing a browser detection debounces longer: a dismissed false
    /// positive (dictation with a browser frontmost) mustn't re-fire.
    static let browserDebounce: TimeInterval = 300
    /// The user may click "join" and switch to notes straight away, so a
    /// browser or gated app frontmost this recently still counts.
    static let recentFrontmostWindow: TimeInterval = 10

    struct Prompt: Equatable {
        let id: String
        let bundleId: String
        let appName: String
        let isBrowser: Bool

        var title: String { isBrowser ? "Call detected in \(appName)" : "\(appName) call detected" }
    }

    enum Action: Equatable {
        case show(Prompt)
        case withdraw(promptId: String)
    }

    enum State: Equatable {
        case idle
        case active(Prompt)
        case cooldown(Prompt, since: Date, extended: Bool)
    }

    private(set) var state: State = .idle
    private(set) var micActive = false
    /// Earshot is transcribing, so no new prompts.
    var recording = false

    private var running: Set<String> = []
    private var frontmost: String?
    private var lastActivated: String?
    private var browserFrontmostAt: (bundleId: String, at: Date)?
    private var gatedActivatedAt: [String: Date] = [:]
    private var lastDismissal: (at: Date, bundleId: String, browser: Bool)?
    private var promptCount = 0

    mutating func micChanged(_ active: Bool, now: Date) -> [Action] {
        micActive = active
        if active {
            switch state {
            case .idle:
                if let action = detectNative(now: now) { return [action] }
                if let browser = candidateBrowser(now: now) { return detect(bundleId: browser, now: now) }
                return []
            case .cooldown(let prompt, _, _):
                state = .active(prompt)
                return []
            case .active:
                return []
            }
        }
        if case .active(let prompt) = state {
            state = .cooldown(prompt, since: now, extended: false)
        }
        return []
    }

    mutating func appLaunched(_ bundleId: String, now: Date) -> [Action] {
        guard let app = WatchedApp.named(bundleId), app.kind != .browser else { return [] }
        running.insert(bundleId)
        if micActive, state == .idle, let action = detectNative(now: now) { return [action] }
        return []
    }

    mutating func appTerminated(_ bundleId: String) -> [Action] {
        running.remove(bundleId)
        return endIfOwned(by: bundleId)
    }

    mutating func appActivated(_ bundleId: String, now: Date) -> [Action] {
        frontmost = bundleId
        lastActivated = bundleId
        guard let app = WatchedApp.named(bundleId) else { return [] }
        switch app.kind {
        case .browser:
            browserFrontmostAt = (bundleId, now)
        case .activationGated:
            gatedActivatedAt[bundleId] = now
            // A call answered before switching to Phone/FaceTime only
            // qualifies once that app comes to the front.
            if micActive, state == .idle, let action = detectNative(now: now) { return [action] }
        case .native:
            break
        }
        return []
    }

    mutating func tick(now: Date) -> [Action] {
        guard case .cooldown(let prompt, let since, let extended) = state else { return [] }
        let limit = extended ? Self.extendedCooldown : Self.cooldown
        guard now.timeIntervalSince(since) >= limit else { return [] }
        if !extended, !running.isEmpty {
            state = .cooldown(prompt, since: now, extended: true)
            return []
        }
        // After the extended cooldown the call is over even if the app stays open.
        state = .idle
        return [.withdraw(promptId: prompt.id)]
    }

    mutating func dismissed(promptId: String, now: Date) {
        guard let prompt = currentPrompt, prompt.id == promptId else { return }
        lastDismissal = (now, prompt.bundleId, prompt.isBrowser)
    }

    /// The call Earshot transcribed has ended; the next mic use is a new call.
    mutating func callEnded() {
        state = .idle
    }

    var currentPrompt: Prompt? {
        switch state {
        case .idle: return nil
        case .active(let prompt), .cooldown(let prompt, _, _): return prompt
        }
    }

    /// The app a call started by hand most likely belongs to.
    func likelyCallApp(now: Date) -> String? {
        if let currentPrompt { return currentPrompt.bundleId }
        guard micActive else { return nil }
        return nativeCandidate(now: now) ?? candidateBrowser(now: now)
    }

    private mutating func endIfOwned(by bundleId: String) -> [Action] {
        guard let prompt = currentPrompt, prompt.bundleId == bundleId else { return [] }
        state = .idle
        return [.withdraw(promptId: prompt.id)]
    }

    private mutating func detectNative(now: Date) -> Action? {
        nativeCandidate(now: now).flatMap { detect(bundleId: $0, now: now).first }
    }

    private func nativeCandidate(now: Date) -> String? {
        let candidates = running.filter { isNativeCandidate($0, now: now) }
        return lastActivated.flatMap { candidates.contains($0) ? $0 : nil } ?? candidates.min()
    }

    private mutating func detect(bundleId: String, now: Date) -> [Action] {
        guard !recording, !recentlyDismissed(bundleId, now: now), let app = WatchedApp.named(bundleId) else { return [] }
        promptCount += 1
        let prompt = Prompt(id: "detect:\(promptCount)", bundleId: bundleId, appName: app.name, isBrowser: app.kind == .browser)
        state = .active(prompt)
        return [.show(prompt)]
    }

    private func recentlyDismissed(_ bundleId: String, now: Date) -> Bool {
        guard let lastDismissal, lastDismissal.bundleId == bundleId else { return false }
        let window = lastDismissal.browser ? Self.browserDebounce : Self.debounce
        return now.timeIntervalSince(lastDismissal.at) < window
    }

    private func isNativeCandidate(_ bundleId: String, now: Date) -> Bool {
        guard WatchedApp.named(bundleId)?.kind == .activationGated else { return true }
        if frontmost == bundleId { return true }
        return gatedActivatedAt[bundleId].map { now.timeIntervalSince($0) <= Self.recentFrontmostWindow } ?? false
    }

    private func candidateBrowser(now: Date) -> String? {
        if let frontmost, WatchedApp.named(frontmost)?.kind == .browser { return frontmost }
        guard let recent = browserFrontmostAt, now.timeIntervalSince(recent.at) <= Self.recentFrontmostWindow else { return nil }
        return recent.bundleId
    }
}

/// Feeds the mic and app monitors into `DetectionMachine` on one queue.
final class CallDetector {
    static let shared = CallDetector()

    /// Called on the main thread.
    var onAction: ((DetectionMachine.Action) -> Void)?

    private let queue = DispatchQueue(label: "com.halfwoods.earshot.detector")
    private var machine = DetectionMachine()
    private var timer: DispatchSourceTimer?

    private init() {}

    func start() {
        let watched = WatchedApp.all.map(\.bundleId).joined(separator: ",")
        _ = AppWatcher.shared.start(bundleIdsCsv: watched, cb: Self.onAppEvent)
        let micStatus = MicStateMonitor.shared.start(cb: Self.onMicChanged)
        if micStatus != 0 {
            NSLog("[Earshot] Mic monitor didn't start (status \(micStatus))")
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.update { $0.tick(now: Date()) } }
        timer.resume()
        self.timer = timer
    }

    func setRecording(_ recording: Bool) {
        queue.async { self.machine.recording = recording }
    }

    func dismissed(promptId: String) {
        queue.async { self.machine.dismissed(promptId: promptId, now: Date()) }
    }

    func callEnded() {
        queue.async { self.machine.callEnded() }
    }

    var likelyCallApp: WatchedApp? {
        queue.sync { machine.likelyCallApp(now: Date()) }.flatMap(WatchedApp.named)
    }

    var micActive: Bool {
        queue.sync { machine.micActive }
    }

    private func update(_ change: (inout DetectionMachine) -> [DetectionMachine.Action]) {
        let actions = change(&machine)
        guard !actions.isEmpty else { return }
        DispatchQueue.main.async {
            actions.forEach { self.onAction?($0) }
        }
    }

    private static let onMicChanged: MicStateCallback = { active in
        CallDetector.shared.queue.async {
            CallDetector.shared.update { $0.micChanged(active, now: Date()) }
        }
    }

    /// The C strings are only valid during the call, so copy them first.
    private static let onAppEvent: AppEventCallback = { bundlePtr, eventPtr in
        let bundleId = String(cString: bundlePtr)
        let event = String(cString: eventPtr)
        CallDetector.shared.queue.async {
            CallDetector.shared.update { machine in
                switch event {
                case "launched", "already_running": return machine.appLaunched(bundleId, now: Date())
                case "terminated": return machine.appTerminated(bundleId)
                case "activated": return machine.appActivated(bundleId, now: Date())
                default: return []
                }
            }
        }
    }
}
