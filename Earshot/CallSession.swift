import Foundation

enum CallSessionError: LocalizedError {
    case permissionDenied(String)
    case speechUnavailable(Int32)
    case speechStartFailed
    case captureFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .permissionDenied(let what):
            return "\(what) access is off. Turn it on in System Settings → Privacy & Security."
        case .speechUnavailable(let code):
            return "Apple Speech can't transcribe English on this Mac (readiness \(code))."
        case .speechStartFailed:
            return "Apple Speech didn't start."
        case .captureFailed(let status):
            return "Audio capture didn't start (status \(status))."
        }
    }
}

/// One call: split mic and system capture feeds an Apple Speech session.
/// Audio only passes through memory on its way to the recognizers.
/// Sendable because every mutable field is guarded by `handleLock` or `stateLock`.
final class CallSession: @unchecked Sendable {
    private static let locale = "en-US"
    /// Apple Speech codes 0 (ready) and 9 (legacy recognizer ready on a
    /// quarantined macOS 26 build) can both transcribe.
    private static let usableReadiness: Set<Int32> = [0, 9]
    private static let micChannel: UInt8 = 0
    private static let systemChannel: UInt8 = 1
    private static let timestampValidFlag: UInt32 = 1 << 0

    let app: String
    let calendar: CalendarMatch?
    let startedAt = Date()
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
    private var recognizerFailed = false
    private var journal: CallJournal?

    /// Capture callbacks are C function pointers without a context argument,
    /// so they reach the running session through this reference.
    private static let activeLock = NSLock()
    private static var active: CallSession?

    init(app: String, calendar: CalendarMatch?) {
        self.app = app
        self.calendar = calendar
    }

    /// Blocks while macOS shows permission prompts, so call it off the main thread.
    static func requestPermissions() throws {
        guard requestMicPermission() else { throw CallSessionError.permissionDenied("Microphone") }
        guard requestSystemAudioPermission() else { throw CallSessionError.permissionDenied("System audio recording") }
        guard requestSpeechPermission() else { throw CallSessionError.permissionDenied("Speech recognition") }
    }

    func start() throws {
        let readiness = Self.locale.withCString { speechReadinessForLocale($0) }
        guard Self.usableReadiness.contains(readiness) else { throw CallSessionError.speechUnavailable(readiness) }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let handle = Self.locale.withCString { locale in
            speechStart(Self.onSegment, Self.onStartup, Self.onRecognizerFailure, context, locale, nil)
        }
        guard let handle else { throw CallSessionError.speechStartFailed }
        handleLock.lock()
        speechHandle = handle
        handleLock.unlock()

        let journal = CallJournal(app: app, calendar: calendar, startedAt: startedAt)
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
        let failed = recognizerFailed
        journal?.close()
        stateLock.unlock()
        return CallTranscript(app: app, calendar: calendar, startedAt: startedAt, endedAt: Date(), segments: buffer.snapshot(), endedEarly: failed ? .speechStopped : nil)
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

    private func push(_ samples: UnsafePointer<Int16>, count: Int32, hostNs: UInt64, flags: UInt32, channel: UInt8) {
        handleLock.lock()
        defer { handleLock.unlock() }
        guard let handle = speechHandle else { return }
        stateLock.lock()
        if channelOffsetMs[channel] == nil {
            let firstNs = flags & Self.timestampValidFlag != 0 ? hostNs : currentHostTimeNs()
            channelOffsetMs[channel] = firstNs > startHostNs ? (firstNs - startHostNs) / 1_000_000 : 0
        }
        stateLock.unlock()
        speechPushSamples(handle, samples, count, channel)
    }

    private func receive(text: String, startMs: UInt64, endMs: UInt64, channel: String) {
        let speaker: Speaker = channel == "rep" ? .me : .them
        let channelId = speaker == .me ? Self.micChannel : Self.systemChannel
        stateLock.lock()
        let offset = channelOffsetMs[channelId] ?? 0
        let journal = journal
        stateLock.unlock()
        let segment = Segment(speaker: speaker, startMs: startMs + offset, endMs: endMs + offset, text: text)
        buffer.append(segment)
        journal?.append(segment)
    }

    private func markRecognizerFailed() {
        stateLock.lock()
        recognizerFailed = true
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
        guard isFinal == 1, let context else { return }
        let session = Unmanaged<CallSession>.fromOpaque(context).takeUnretainedValue()
        session.receive(text: String(cString: text), startMs: startMs, endMs: endMs, channel: String(cString: channel))
    }

    private static let onStartup: StartupCallback = { _, _ in }

    private static let onRecognizerFailure: RuntimeFailureCallback = { code, context in
        NSLog("[Earshot] Apple Speech stopped mid-call (code \(code))")
        guard let context else { return }
        Unmanaged<CallSession>.fromOpaque(context).takeUnretainedValue().markRecognizerFailed()
    }
}
