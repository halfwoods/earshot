import Foundation

enum CallSessionError: LocalizedError {
    case permissionDenied(String)
    case speechUnavailable(Int32)
    case speechStartFailed
    case captureFailed(Int32)
    case busy

    var errorDescription: String? {
        switch self {
        case .permissionDenied(let what):
            return "\(what) access is off. Turn it on in System Settings → Privacy & Security."
        case .speechUnavailable(let code):
            return "Apple Speech can't transcribe the chosen language on this Mac (readiness \(code))."
        case .speechStartFailed:
            return "Apple Speech didn't start."
        case .captureFailed(let status):
            return "Audio capture didn't start (status \(status))."
        case .busy:
            return "Earshot is already transcribing a call."
        }
    }
}

/// One call: split mic and system capture feeds an Apple Speech session.
/// Audio only passes through memory on its way to the recognizers.
/// Sendable because every mutable field is guarded by `handleLock` or `stateLock`.
final class CallSession: @unchecked Sendable {
    /// Apple Speech codes 0 (ready) and 9 (legacy recognizer ready on a
    /// quarantined macOS 26 build) can both transcribe.
    private static let usableReadiness: Set<Int32> = [0, 9]
    private static let micChannel: UInt8 = 0
    private static let systemChannel: UInt8 = 1
    private static let timestampValidFlag: UInt32 = 1 << 0

    /// What the menu shows while a call is transcribed.
    struct Progress: Equatable {
        var myLines = 0
        var theirLines = 0
        var lastLine: String?
        var recognizerFailed = false
    }

    /// Capture is process-wide, so calls and the setup test take turns here.
    static let queue = DispatchQueue(label: "com.halfwoods.earshot.session")

    let app: String
    let calendar: CalendarMatch?
    let startedAt = Date()
    private let language: String
    private let keepsJournal: Bool
    /// Every recognized line, including ones still being revised. Called on
    /// recognizer threads.
    private let onHeard: ((Speaker, String) -> Void)?
    private let buffer = TranscriptBuffer()
    private let startHostNs = currentHostTimeNs()
    /// Held across each push so `finish` can't release the recognizers mid-push.
    private let handleLock = NSLock()
    private var speechHandle: UnsafeMutableRawPointer?
    /// Separate from `handleLock` because segment callbacks may fire while a
    /// push is in progress.
    private let stateLock = NSLock()
    /// Each recognizer's clock starts at the first sample it receives; these
    /// shift it onto the call's clock.
    private var channelOffsetMs: [UInt8: UInt64] = [:]
    private var progressNow = Progress()
    private var journal: CallJournal?
    private var pauses: [Pause] = []
    private var pausedAtMs: UInt64?
    private var theyLastSpokeAt: Date?
    /// Words each recognizer is still working on, before they become a line.
    private var partialsNow: [Speaker: String] = [:]

    /// Capture callbacks are C function pointers without a context argument,
    /// so they reach the running session through this reference.
    private static let activeLock = NSLock()
    private static var active: CallSession?

    init(app: String, calendar: CalendarMatch?, language: String, keepsJournal: Bool = true, onHeard: ((Speaker, String) -> Void)? = nil) {
        self.app = app
        self.calendar = calendar
        self.language = language
        self.keepsJournal = keepsJournal
        self.onHeard = onHeard
    }

    static var isRunning: Bool {
        activeLock.lock()
        defer { activeLock.unlock() }
        return active != nil
    }

    var progress: Progress {
        stateLock.lock()
        defer { stateLock.unlock() }
        return progressNow
    }

    /// Blocks while macOS shows permission prompts, so call it off the main thread.
    static func requestPermissions() throws {
        guard requestMicPermission() else { throw CallSessionError.permissionDenied("Microphone") }
        guard requestSystemAudioPermission() else { throw CallSessionError.permissionDenied("System audio recording") }
        guard requestSpeechPermission() else { throw CallSessionError.permissionDenied("Speech recognition") }
    }

    func start() throws {
        guard !Self.isRunning else { throw CallSessionError.busy }
        let readiness = language.withCString { speechReadinessForLocale($0) }
        guard Self.usableReadiness.contains(readiness) else { throw CallSessionError.speechUnavailable(readiness) }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let handle = language.withCString { locale in
            speechStart(Self.onSegment, Self.onStartup, Self.onRecognizerFailure, context, locale, nil)
        }
        guard let handle else { throw CallSessionError.speechStartFailed }
        handleLock.lock()
        speechHandle = handle
        handleLock.unlock()

        let journal = keepsJournal ? CallJournal(app: app, calendar: calendar, startedAt: startedAt) : nil
        stateLock.lock()
        self.journal = journal
        stateLock.unlock()

        Self.activeLock.lock()
        Self.active = self
        Self.activeLock.unlock()

        let status = AudioCaptureManager.shared.startCapture(
            timestampedSystemCb: Self.onSystemAudio,
            errorCb: Self.onCaptureError,
            timestampedMicCb: Self.onMicAudio
        )
        if status != 0 {
            _ = finish()
            discardJournal()
            throw CallSessionError.captureFailed(status)
        }
    }

    /// Stops capture, waits (bounded) for the recognizers to flush their last
    /// words, and returns the transcript. Blocks; call it off the main thread.
    func finish() -> CallTranscript {
        AudioCaptureManager.shared.stopCapture()
        Self.activeLock.lock()
        if Self.active === self { Self.active = nil }
        Self.activeLock.unlock()

        handleLock.lock()
        let handle = speechHandle
        speechHandle = nil
        handleLock.unlock()
        if let handle {
            if !speechFinalize(handle) {
                NSLog("[Earshot] Apple Speech did not finish cleanly; keeping the text it returned")
            }
            speechStop(handle)
        }

        stateLock.lock()
        let failed = progressNow.recognizerFailed
        if let pausedAtMs { record(Pause(pausedMs: pausedAtMs, resumedMs: nil)) }
        pausedAtMs = nil
        let pauses = pauses
        journal?.close()
        stateLock.unlock()
        return CallTranscript(app: app, calendar: calendar, startedAt: startedAt, endedAt: Date(), segments: buffer.snapshot(), pauses: pauses, endedEarly: failed ? .speechStopped : nil)
    }

    /// When the other side last said anything, counting words still being
    /// recognised. Safe to read from any thread.
    var theyLastSpoke: Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return theyLastSpokeAt
    }

    var partials: [Speaker: String] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return partialsNow
    }

    private func heard(_ speaker: Speaker, _ text: String) {
        guard !text.isEmpty else { return }
        stateLock.lock()
        partialsNow[speaker] = text
        if speaker == .them { theyLastSpokeAt = Date() }
        stateLock.unlock()
    }

    /// The final lines heard so far, for reading during the call. A pause
    /// still running is left out: the menu already says the call is paused.
    func transcriptSoFar() -> CallTranscript {
        stateLock.lock()
        let pauses = pauses
        stateLock.unlock()
        return CallTranscript(app: app, calendar: calendar, startedAt: startedAt, endedAt: Date(), segments: buffer.snapshot(), pauses: pauses, endedEarly: nil)
    }

    /// Call once the note is saved; until then the journal is the only copy
    /// that survives a crash.
    func discardJournal() {
        stateLock.lock()
        let journal = journal
        self.journal = nil
        stateLock.unlock()
        journal?.delete()
    }

    /// While paused the recognizers hear silence instead of the call, which
    /// keeps their clocks in step with it.
    func setPaused(_ paused: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let now = (currentHostTimeNs() - startHostNs) / 1_000_000
        if paused, pausedAtMs == nil {
            pausedAtMs = now
        } else if !paused, let start = pausedAtMs {
            pausedAtMs = nil
            record(Pause(pausedMs: start, resumedMs: now))
        }
    }

    /// Call with `stateLock` held.
    private func record(_ pause: Pause) {
        pauses.append(pause)
        journal?.append(pause)
    }

    private func push(_ samples: UnsafePointer<Int16>, count: Int32, hostNs: UInt64, flags: UInt32, channel: UInt8) {
        handleLock.lock()
        defer { handleLock.unlock() }
        guard let handle = speechHandle else { return }
        stateLock.lock()
        if channelOffsetMs[channel] == nil {
            let firstNs = flags & Self.timestampValidFlag != 0 ? hostNs : currentHostTimeNs()
            channelOffsetMs[channel] = firstNs > startHostNs ? (firstNs - startHostNs) / 1_000_000 : 0
        }
        let paused = pausedAtMs != nil
        stateLock.unlock()
        if paused {
            speechPushSamples(handle, [Int16](repeating: 0, count: Int(count)), count, channel)
        } else {
            speechPushSamples(handle, samples, count, channel)
        }
    }

    private func receive(text: String, startMs: UInt64, endMs: UInt64, channel: String) {
        let speaker: Speaker = channel == "rep" ? .me : .them
        let channelId = speaker == .me ? Self.micChannel : Self.systemChannel
        stateLock.lock()
        let offset = channelOffsetMs[channelId] ?? 0
        let journal = journal
        if speaker == .me { progressNow.myLines += 1 } else { progressNow.theirLines += 1 }
        partialsNow[speaker] = nil
        progressNow.lastLine = text.trimmingCharacters(in: .whitespacesAndNewlines)
        stateLock.unlock()
        let segment = Segment(speaker: speaker, startMs: startMs + offset, endMs: endMs + offset, text: text)
        buffer.append(segment)
        journal?.append(segment)
    }

    private func markRecognizerFailed() {
        stateLock.lock()
        progressNow.recognizerFailed = true
        stateLock.unlock()
    }

    private static func withActive(_ body: (CallSession) -> Void) {
        activeLock.lock()
        let session = active
        activeLock.unlock()
        if let session { body(session) }
    }

    // MARK: C callbacks

    private static let onSystemAudio: TimestampedAudioDataCallback = { samples, count, hostNs, _, _, _, flags in
        CallSession.withActive { $0.push(samples, count: count, hostNs: hostNs, flags: flags, channel: CallSession.systemChannel) }
    }

    private static let onMicAudio: TimestampedAudioDataCallback = { samples, count, hostNs, _, _, _, flags in
        CallSession.withActive { $0.push(samples, count: count, hostNs: hostNs, flags: flags, channel: CallSession.micChannel) }
    }

    private static let onCaptureError: ErrorCallback = { message in
        NSLog("[Earshot] Capture error: \(String(cString: message))")
    }

    private static let onSegment: SegmentCallback = { text, startMs, endMs, isFinal, _, channel, context in
        guard let context else { return }
        let session = Unmanaged<CallSession>.fromOpaque(context).takeUnretainedValue()
        let (text, channel) = (String(cString: text), String(cString: channel))
        let speaker: Speaker = channel == "rep" ? .me : .them
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        session.heard(speaker, trimmed)
        session.onHeard?(speaker, trimmed)
        guard isFinal == 1 else { return }
        session.receive(text: text, startMs: startMs, endMs: endMs, channel: channel)
    }

    private static let onStartup: StartupCallback = { _, _ in }

    private static let onRecognizerFailure: RuntimeFailureCallback = { code, context in
        NSLog("[Earshot] Apple Speech stopped mid-call (code \(code))")
        guard let context else { return }
        Unmanaged<CallSession>.fromOpaque(context).takeUnretainedValue().markRecognizerFailed()
    }
}
