import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import Speech
import Darwin

// MARK: - Notes on the SpeechAnalyzer API (macOS 26+, WWDC25 Session 277)
//
// API shape verified against the macOS 26 SDK swiftinterface on 2026-06-30:
//
//   SpeechAnalyzer   — actor; init(modules: [any SpeechModule])
//   SpeechTranscriber — class : SpeechModule; init(locale:preset:)
//                       Preset: .progressiveTranscription  (streaming delivery)
//   AnalyzerInput    — struct; init(buffer: AVAudioPCMBuffer)
//   SpeechAnalyzer.start(inputSequence:) async throws — starts autonomous input
//   SpeechAnalyzer.finalizeAndFinishThroughEndOfInput() — flushes the tail
//   SpeechTranscriber.results — AsyncSequence<Result, Error>
//   Result.text      — AttributedString  (String(result.text.characters))
//   Result.range     — CMTimeRange  (range.start.seconds = offset in audio)
//
// Earshot supplies 16kHz mono Int16. Each live analyzer asks
// bestAvailableAudioFormat and converts only when the runtime requests a
// different compatible format.

// MARK: - Callback type

/// Segment callback.
/// Parameters: text (UTF-8 C-string), start_ms, end_ms, is_final (1=yes),
/// confidence (0–1), channel ("rep" | "prospect"), opaque caller context pointer.
public typealias SegmentCallback = @convention(c) (
    UnsafePointer<CChar>,
    UInt64,
    UInt64,
    Int32,
    Double,
    UnsafePointer<CChar>,
    UnsafeMutableRawPointer?
) -> Void

/// Content-free startup acknowledgement emitted after one source recognizer
/// has finished native model preparation and is ready to consume buffered PCM.
/// Channel 0 is microphone/rep and channel 1 is system/prospect.
public typealias StartupCallback = @convention(c) (
    UInt8,
    UnsafeMutableRawPointer?
) -> Void

/// One-shot, content-free runtime failure callback. Code 1 means an active
/// recognizer terminated after startup.
public typealias RuntimeFailureCallback = @convention(c) (
    Int32,
    UnsafeMutableRawPointer?
) -> Void

/// Bounded graceful-drain policy shared by both native recognizer backends.
///
/// A normally warmed session needs only the existing tail-flush allowance. If
/// the call closes before both source analyzers acknowledge readiness, the
/// already-buffered opening must first be allowed the same five-second cold
/// preparation budget enforced by the caller, then receive the ordinary tail drain.
/// Explicit cancellation remains a separate, immediate path.
private enum GracefulDrainPolicy {
    static let nativePreparationMilliseconds: UInt64 = 5_000
    static let preparedTailMilliseconds: UInt64 = 3_000
    static let allSourcesReadyMask: UInt8 = 0b11

    static func timeoutMilliseconds(readyMask: UInt8) -> UInt64 {
        if readyMask & allSourcesReadyMask == allSourcesReadyMask {
            return preparedTailMilliseconds
        }
        return nativePreparationMilliseconds &+ preparedTailMilliseconds
    }
}

private final class RuntimeFailureGate: @unchecked Sendable {
    private let lock = NSLock()
    private let callback: RuntimeFailureCallback
    private let ctx: UnsafeMutableRawPointer?
    private var acceptingAudio = true
    private var reported = false
    private var cancelled = false

    init(callback: @escaping RuntimeFailureCallback, ctx: UnsafeMutableRawPointer?) {
        self.callback = callback
        self.ctx = ctx
    }

    func reportRecognizerTerminated(closing callbackGate: CallbackGate) {
        lock.lock()
        defer { lock.unlock() }
        guard acceptingAudio, !reported, !cancelled else {
            return
        }
        reported = true
        acceptingAudio = false

        // Close transcript delivery before the caller observes the failure. This is
        // the handoff fence that prevents a late Apple revision from racing a
        // replacement session. Keep this gate locked through the
        // caller's callback so `close()` is also a hard callback-lifetime barrier
        // before the caller is allowed to reclaim `ctx`.
        callbackGate.close()
        callback(1, ctx)
    }

    func acceptsAudio() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return acceptingAudio && !reported && !cancelled
    }

    /// Stop accepting new PCM while leaving analysis of already-buffered PCM
    /// enabled. A normal end-of-call can race locale/model preparation; that
    /// closed AsyncStream still has to be consumed and finalized.
    func beginFinalization() {
        lock.lock()
        acceptingAudio = false
        lock.unlock()
    }

    func canAnalyzeBufferedInput() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !reported && !cancelled
    }

    func close() {
        lock.lock()
        acceptingAudio = false
        cancelled = true
        lock.unlock()
    }
}

/// Serializes calls into the caller and provides a hard callback-lifetime barrier.
///
/// `close()` waits for any callback already inside `emit` and rejects every
/// later result. the caller can therefore join its bridge and reclaim the opaque
/// callback context after `SessionBox.finalize()` returns.
private final class CallbackGate: @unchecked Sendable {
    private let lock = NSLock()
    private let callback: SegmentCallback
    private let ctx: UnsafeMutableRawPointer?
    private var accepting = true

    init(callback: @escaping SegmentCallback, ctx: UnsafeMutableRawPointer?) {
        self.callback = callback
        self.ctx = ctx
    }

    func emit(
        text: String,
        startMs: UInt64,
        endMs: UInt64,
        isFinal: Bool,
        confidence: Double,
        channel: String
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return }

        text.withCString { textPtr in
            channel.withCString { channelPtr in
                callback(
                    textPtr,
                    startMs,
                    max(endMs, startMs &+ 1),
                    isFinal ? 1 : 0,
                    min(1.0, max(0.0, confidence)),
                    channelPtr,
                    ctx
                )
            }
        }
    }

    func close() {
        lock.lock()
        accepting = false
        lock.unlock()
    }
}

/// One-shot-per-lane startup delivery with the same lifetime barrier as result
/// callbacks. the caller uses this to avoid announcing Apple as ready while model
/// preparation is still asynchronous.
private final class StartupGate: @unchecked Sendable {
    private let lock = NSLock()
    private let callback: StartupCallback
    private let ctx: UnsafeMutableRawPointer?
    private var accepting = true
    private var readyMask: UInt8 = 0
    /// Mono mode: the single session serves BOTH capture sources, so
    /// channel 0 becoming ready truthfully makes channel 1's source served —
    /// mirroring keeps every ready-mask consumer (the caller startup snapshot, the
    /// graceful-drain warm path) on unchanged dual-mask semantics.
    private var mirrorReadyToChannel1 = false

    init(callback: @escaping StartupCallback, ctx: UnsafeMutableRawPointer?) {
        self.callback = callback
        self.ctx = ctx
    }

    func enableMonoReadyMirror() {
        lock.lock()
        mirrorReadyToChannel1 = true
        lock.unlock()
    }

    func markReady(channel: UInt8) {
        guard channel < 2 else { return }
        lock.lock()
        defer { lock.unlock() }
        markReadyLocked(channel: channel)
        if channel == 0, mirrorReadyToChannel1 {
            markReadyLocked(channel: 1)
        }
    }

    private func markReadyLocked(channel: UInt8) {
        let bit = UInt8(1 << channel)
        guard accepting, readyMask & bit == 0 else { return }
        readyMask |= bit
        callback(channel, ctx)
    }

    /// Close delivery and atomically return the readiness state observed at
    /// the close boundary. Finalization uses this to preserve the short warm
    /// drain while granting a still-cold analyzer its bounded startup budget.
    func closeAndSnapshotReadyMask() -> UInt8 {
        lock.lock()
        accepting = false
        let mask = readyMask
        lock.unlock()
        return mask
    }

    func close() {
        _ = closeAndSnapshotReadyMask()
    }
}

// MARK: - Runtime failure barrier probe

/// Deterministic, content-free ABI probe for the callback-lifetime guarantee
/// above. It is intentionally not reachable through any
/// app runtime path; native tests call the exported symbol directly.
private final class RuntimeFailureBarrierProbe: @unchecked Sendable {
    let reportEntered = DispatchSemaphore(value: 0)
    let releaseReport = DispatchSemaphore(value: 0)
}

private final class LifecycleCloseOrderingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var inputClosed = false
    private var waiterObservedClosedInput = false

    func markInputClosed() {
        lock.lock()
        inputClosed = true
        lock.unlock()
    }

    func recordWaiterWake() {
        lock.lock()
        waiterObservedClosedInput = inputClosed
        lock.unlock()
    }

    func waiterWokeAfterInputClosed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return waiterObservedClosedInput
    }
}

// MARK: - Availability

/// Stable locale support lookup shared by readiness and session startup.
///
/// SpeechTranscriber exposes locale support asynchronously. Keeping the task
/// (rather than just a short-lived positive result) means a cold call start can
/// optimistically choose Apple while the same lookup continues in the
/// background. Session startup then awaits that exact task without blocking the
/// C ABI or guessing a nearby locale.
@available(macOS 26.0, *)
private final class SpeechLocaleResolver: @unchecked Sendable {
    private struct Entry {
        let generation: UInt64
        let task: Task<Locale?, Never>
    }

    private let lock = NSLock()
    private var resolutions: [String: Entry] = [:]
    private var nextGeneration: UInt64 = 0

    func resolution(for requested: Locale) -> Task<Locale?, Never> {
        let key = requested.identifier
        lock.lock()
        if let existing = resolutions[key] {
            lock.unlock()
            return existing.task
        }
        nextGeneration &+= 1
        let generation = nextGeneration
        let task = Task.detached(priority: .userInitiated) {
            let direct = await SpeechTranscriber.supportedLocale(equivalentTo: requested)
            let supported: Locale?
            if let direct {
                supported = direct
            } else {
                // `equivalentTo:` can be strict about region variants (for
                // example, the system locale may be en-CA while the installed
                // transcriber is en-US). Prefer the same language and region,
                // then a deterministic same-language locale so `auto` remains
                // usable instead of failing outright.
                let requestedLanguage = requested.language.languageCode?.identifier
                let requestedRegion = requested.region?.identifier
                let sameLanguage = await SpeechTranscriber.supportedLocales
                    .filter {
                        $0.language.languageCode?.identifier == requestedLanguage
                    }
                    .sorted { $0.identifier < $1.identifier }
                supported = sameLanguage.first {
                    $0.region?.identifier == requestedRegion
                } ?? sameLanguage.first {
                    requestedLanguage == "en" && $0.region?.identifier == "US"
                } ?? sameLanguage.first
                if let supported {
                    NSLog(
                        "[LiveSpeech] Using compatible regional speech locale: requested=%@ resolved=%@",
                        requested.identifier,
                        supported.identifier
                    )
                }
            }
            if let supported {
                NSLog(
                    "[LiveSpeech] Locale supported: requested=%@ resolved=%@",
                    requested.identifier,
                    supported.identifier
                )
            } else {
                NSLog(
                    "[LiveSpeech] Locale unsupported by SpeechAnalyzer: requested=%@",
                    requested.identifier
                )
            }
            return supported
        }
        resolutions[key] = Entry(generation: generation, task: task)
        lock.unlock()

        // A transient framework/asset-service failure can surface as an empty
        // locale list. Never poison this process-wide cache with that result;
        // the next readiness/prewarm request must be allowed to self-heal.
        let resolver = self
        Task.detached(priority: .utility) {
            if await task.value == nil {
                resolver.removeFailedResolution(key: key, generation: generation)
            }
        }
        return task
    }

    private func removeFailedResolution(key: String, generation: UInt64) {
        lock.lock()
        if resolutions[key]?.generation == generation {
            resolutions.removeValue(forKey: key)
        }
        lock.unlock()
    }
}

@available(macOS 26.0, *)
private enum SpeechPreparationError: Error, CustomStringConvertible {
    case localeUnsupported(String)
    case assetsUnsupported(String)
    case assetsUnavailable(String, String)
    case compatibilityQuarantined(String)

    var description: String {
        switch self {
        case .localeUnsupported(let identifier):
            return "locale_unsupported(\(identifier))"
        case .assetsUnsupported(let identifier):
            return "assets_unsupported(\(identifier))"
        case .assetsUnavailable(let identifier, let status):
            return "assets_unavailable(\(identifier), status=\(status))"
        case .compatibilityQuarantined(let build):
            return "compatibility_quarantined(\(build))"
        }
    }
}

/// SpeechAnalyzer fatally asserts (SIGTRAP) on the affected macOS 26.3
/// runtime. This predicate is intentionally independent of authorization and
/// server policy: no remote assignment may construct SpeechAnalyzer there.
private func speechAnalyzerCompatibilityQuarantined(
    major: Int,
    minor: Int,
    build: String?
) -> Bool {
    if major == 26 && minor == 3 { return true }
    return build?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .uppercased()
        .hasPrefix("25D") == true
}

private func currentDarwinBuild() -> String? {
    var size = 0
    guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else {
        return nil
    }
    var value = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.osversion", &value, &size, nil, 0) == 0 else {
        return nil
    }
    return String(cString: value)
}

private let speechAnalyzerIsCompatibilityQuarantined: Bool = {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return speechAnalyzerCompatibilityQuarantined(
        major: version.majorVersion,
        minor: version.minorVersion,
        build: currentDarwinBuild()
    )
}()

/// Native backend realized for one call, in ladder order: the macOS 26+
/// `SpeechAnalyzer` rung first, then the legacy `SFSpeechRecognizer` rung that
/// also serves compatibility-quarantined macOS 26+ runtimes.
private enum SpeechBackendChoice: Int32 {
    case analyzer = 0
    case legacy = 1
    case unavailable = 2
}

/// Pure call-start backend policy. It constructs nothing and reads no state, so
/// both the live entry points and the deterministic probe below share one
/// decision.
///
/// A quarantined macOS 26+ runtime falls through to the legacy rung when
/// readiness reports it capable. The mono fallback serves that case with a single-task
/// mono session; macOS 14–25 keeps the historical dual legacy sessions.
/// `SpeechAnalyzer` must never be constructed on a quarantined runtime (see
/// the SIGTRAP note above). The analyzer rung's outcome does not depend on
/// `legacyCapable`, so a healthy macOS 26 start never has to probe the legacy
/// recognizer.
private func speechBackendChoice(
    analyzerRuntimeAvailable: Bool,
    legacyRuntimeAvailable: Bool,
    quarantined: Bool,
    legacyCapable: Bool
) -> SpeechBackendChoice {
    if analyzerRuntimeAvailable, !quarantined {
        return .analyzer
    }
    guard legacyRuntimeAvailable, legacyCapable else {
        return .unavailable
    }
    return .legacy
}

@available(macOS 26.0, *)
private func liveSpeechTranscriberPreset() -> SpeechTranscriber.Preset {
    let progressive = SpeechTranscriber.Preset.progressiveTranscription
    return SpeechTranscriber.Preset(
        transcriptionOptions: progressive.transcriptionOptions,
        // Apple's live preset intentionally combines volatile revisions with
        // fast results. Signed A/B measured the first partial at 697 ms versus
        // 4,014 ms without this responsiveness bias; finals still corrected
        // the rough opening and retained high confidence.
        reportingOptions: progressive.reportingOptions,
        attributeOptions: progressive.attributeOptions.union([
            .audioTimeRange,
            .transcriptionConfidence,
        ])
    )
}

@available(macOS 26.0, *)
private func makeLiveSpeechTranscriber(locale: Locale) -> SpeechTranscriber {
    SpeechTranscriber(locale: locale, preset: liveSpeechTranscriberPreset())
}

@available(macOS 26.0, *)
private func naturalSpeechAnalyzerAudioFormat() -> AVAudioFormat? {
    AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )
}

@available(macOS 26.0, *)
private func convertAnalyzerInput(
    _ input: AnalyzerInput,
    to targetFormat: AVAudioFormat,
    with converter: AVAudioConverter?
) -> AnalyzerInput? {
    guard let converter else { return input }
    let source = input.buffer
    let ratio = targetFormat.sampleRate / source.format.sampleRate
    let capacity = AVAudioFrameCount(max(
        1,
        Int(ceil(Double(source.frameLength) * ratio)) + 32
    ))
    guard let output = AVAudioPCMBuffer(
        pcmFormat: targetFormat,
        frameCapacity: capacity
    ) else { return nil }
    var conversionError: NSError?
    var suppliedInput = false
    converter.convert(to: output, error: &conversionError) { _, status in
        guard !suppliedInput else {
            status.pointee = .noDataNow
            return nil
        }
        suppliedInput = true
        status.pointee = .haveData
        return source
    }
    guard conversionError == nil, output.frameLength > 0 else { return nil }
    return AnalyzerInput(buffer: output, bufferStartTime: input.bufferStartTime)
}

@available(macOS 26.0, *)
private func averageTranscriptionConfidence(_ text: AttributedString) -> Double {
    var weightedConfidence = 0.0
    var totalWeight = 0
    for run in text.runs {
        guard let confidence = run.attributes[
            AttributeScopes.SpeechAttributes.ConfidenceAttribute.self
        ] else { continue }
        let weight = max(1, text[run.range].characters.count)
        weightedConfidence += min(1.0, max(0.0, confidence)) * Double(weight)
        totalWeight += weight
    }
    return totalWeight > 0 ? weightedConfidence / Double(totalWeight) : 0.0
}

/// Process-wide, retryable preparation for SpeechAnalyzer language assets.
///
/// A single task is shared by both source recognizers and by overlapping
/// readiness/start calls. Failed preparations are removed so a later call can
/// self-heal after connectivity or system-asset state changes. Successful
/// preparation is retained for the process and the locale is reserved on a
/// best-effort basis to reduce cold starts and asset eviction.
@available(macOS 26.0, *)
private final class SpeechAssetPreparationCoordinator: @unchecked Sendable {
    private struct Entry {
        let generation: UInt64
        let task: Task<Locale, Error>
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var preparedLocales: [String: String] = [:]
    private var nextGeneration: UInt64 = 0

    func preparation(
        for requested: Locale,
        resolution: Task<Locale?, Never>
    ) -> Task<Locale, Error> {
        guard !speechAnalyzerIsCompatibilityQuarantined else {
            let build = currentDarwinBuild() ?? "unknown"
            return Task {
                throw SpeechPreparationError.compatibilityQuarantined(build)
            }
        }
        let key = requested.identifier
        lock.lock()
        if let existing = entries[key] {
            lock.unlock()
            return existing.task
        }
        nextGeneration &+= 1
        let generation = nextGeneration
        let task = Task.detached(priority: .userInitiated) {
            guard let supported = await resolution.value else {
                throw SpeechPreparationError.localeUnsupported(key)
            }

            let transcriber = makeLiveSpeechTranscriber(locale: supported)
            let modules: [any SpeechModule] = [transcriber]
            let initialStatus = await AssetInventory.status(forModules: modules)
            var finalStatus = initialStatus
            switch initialStatus {
            case .installed:
                NSLog(
                    "[LiveSpeech] Speech assets already installed: locale=%@",
                    supported.identifier
                )
            case .unsupported:
                throw SpeechPreparationError.assetsUnsupported(supported.identifier)
            case .supported, .downloading:
                NSLog(
                    "[LiveSpeech] Preparing speech assets: locale=%@ status=%@",
                    supported.identifier,
                    String(describing: initialStatus)
                )
                if let request = try await AssetInventory.assetInstallationRequest(
                    supporting: modules
                ) {
                    let startedAt = DispatchTime.now().uptimeNanoseconds
                    try await request.downloadAndInstall()
                    let finishedAt = DispatchTime.now().uptimeNanoseconds
                    let elapsedMs = finishedAt >= startedAt
                        ? (finishedAt - startedAt) / 1_000_000
                        : 0
                    NSLog(
                        "[LiveSpeech] Speech asset installation completed: locale=%@ elapsed_ms=%llu",
                        supported.identifier,
                        elapsedMs
                    )
                }
                finalStatus = await AssetInventory.status(forModules: modules)
            @unknown default:
                throw SpeechPreparationError.assetsUnavailable(
                    supported.identifier,
                    String(describing: initialStatus)
                )
            }

            // A nil installation request can mean another process/task already
            // owns the download. Poll its content-free status rather than
            // treating that normal race as a permanent Apple failure.
            var pollCount = 0
            while finalStatus == .downloading && pollCount < 240 {
                try await Task.sleep(nanoseconds: 250_000_000)
                pollCount += 1
                finalStatus = await AssetInventory.status(forModules: modules)
            }
            guard finalStatus == .installed else {
                throw SpeechPreparationError.assetsUnavailable(
                    supported.identifier,
                    String(describing: finalStatus)
                )
            }

            // Reservation only affects future warm starts, so it must not hold
            // today's analyzer behind another system-asset operation.
            Task.detached(priority: .utility) {
                do {
                    let reserved = try await AssetInventory.reserve(locale: supported)
                    if !reserved {
                        NSLog(
                            "[LiveSpeech] Speech assets installed but locale reservation was unavailable: locale=%@",
                            supported.identifier
                        )
                    }
                } catch {
                    NSLog(
                        "[LiveSpeech] Speech locale reservation failed (continuing): locale=%@ error=%@",
                        supported.identifier,
                        String(describing: error)
                    )
                }
            }
            return supported
        }
        entries[key] = Entry(generation: generation, task: task)
        lock.unlock()

        let coordinator = self
        Task.detached(priority: .utility) {
            do {
                let resolved = try await task.value
                coordinator.recordSuccess(
                    requestedIdentifier: key,
                    generation: generation,
                    resolved: resolved
                )
            } catch {
                coordinator.recordFailure(
                    requestedIdentifier: key,
                    generation: generation,
                    error: error
                )
            }
        }
        return task
    }

    func isPrepared(for requested: Locale) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return preparedLocales[requested.identifier] != nil
    }

    func invalidate(for requested: Locale, reason: String) {
        lock.lock()
        entries.removeValue(forKey: requested.identifier)
        preparedLocales.removeValue(forKey: requested.identifier)
        lock.unlock()
        NSLog(
            "[LiveSpeech] Invalidated speech preparation: locale=%@ reason=%@",
            requested.identifier,
            reason
        )
    }

    private func recordSuccess(
        requestedIdentifier: String,
        generation: UInt64,
        resolved: Locale
    ) {
        lock.lock()
        guard entries[requestedIdentifier]?.generation == generation else {
            lock.unlock()
            return
        }
        preparedLocales[requestedIdentifier] = resolved.identifier
        lock.unlock()
    }

    private func recordFailure(
        requestedIdentifier: String,
        generation: UInt64,
        error: Error
    ) {
        lock.lock()
        if entries[requestedIdentifier]?.generation == generation {
            entries.removeValue(forKey: requestedIdentifier)
            preparedLocales.removeValue(forKey: requestedIdentifier)
        }
        lock.unlock()
        NSLog(
            "[LiveSpeech] Speech preparation failed: locale=%@ error=%@",
            requestedIdentifier,
            String(describing: error)
        )
    }
}

/// Carries an async SpeechAnalyzer preflight result across a bounded,
/// synchronous C ABI call without racing on a captured local variable.
private final class SpeechReadinessResult: @unchecked Sendable {
    private let lock = NSLock()
    private var resolvedLocale: Locale?
    private var reasonCode: Int32 = 2

    func store(_ locale: Locale?, reasonCode: Int32) {
        lock.lock()
        resolvedLocale = locale
        self.reasonCode = reasonCode
        lock.unlock()
    }

    func load() -> (Locale?, Int32) {
        lock.lock()
        defer { lock.unlock() }
        return (resolvedLocale, reasonCode)
    }
}

@available(macOS 26.0, *)
private let speechLocaleResolver = SpeechLocaleResolver()
@available(macOS 26.0, *)
private let speechAssetPreparation = SpeechAssetPreparationCoordinator()
private let speechLocalePreflightTimeout = DispatchTimeInterval.milliseconds(150)

/// Return the same nanosecond host clock used by AudioCapture capture
/// timestamps. the caller compares recognizer callback time with captured audio time
/// so queueing and conditioning delay remain visible in latency telemetry.
public func currentHostTimeNs() -> UInt64 {
    return AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
}

private func requestedSpeechLocale(_ languageBcp47: UnsafePointer<CChar>?) -> Locale {
    guard let languageBcp47 else { return Locale.current }
    let identifier = String(cString: languageBcp47)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return identifier.isEmpty ? Locale.current : Locale(identifier: identifier)
}

/// the caller passes the already-sanitized, call-latched vocabulary as one
/// newline-delimited UTF-8 string. Terms are bounded again at the native edge
/// so a malformed future caller cannot grow Speech framework context without
/// limit.
private func requestedContextualStrings(_ encoded: UnsafePointer<CChar>?) -> [String] {
    guard let encoded else { return [] }
    var seen = Set<String>()
    return String(cString: encoded)
        .split(separator: "\n", omittingEmptySubsequences: true)
        .map { part in
            part
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
        }
        .filter { !$0.isEmpty }
        .filter { term in
            let key = term.lowercased()
            return seen.insert(key).inserted
        }
        .prefix(100)
        .map { String($0.prefix(100)) }
}

/// Readiness for the legacy `SFSpeechRecognizer` rung on macOS 14–25 and for
/// the mono rung on analyzer-quarantined macOS 26.3. The caller owns
/// the authorization check.
@available(macOS 14.0, *)
private func legacySpeechReadiness(for requested: Locale) -> (Locale?, Int32) {
    guard let recognizer = SFSpeechRecognizer(locale: requested) else {
        NSLog(
            "[LiveSpeech] Speech readiness denied: locale=%@ reason=locale_unsupported",
            requested.identifier
        )
        return (nil, 2) // locale_unsupported
    }
    guard recognizer.isAvailable else {
        NSLog(
            "[LiveSpeech] Speech readiness denied: locale=%@ reason=recognizer_unavailable",
            requested.identifier
        )
        return (nil, 3) // recognizer_unavailable
    }
    guard recognizer.supportsOnDeviceRecognition else {
        NSLog(
            "[LiveSpeech] Speech readiness denied: locale=%@ reason=on_device_unsupported",
            requested.identifier
        )
        return (nil, 4) // on_device_unsupported
    }
    return (requested, 0)
}

/// Qualify Apple Speech by authorization and locale support.
///
/// Missing/downloading assets are deliberately *preparable*, not unavailable:
/// readiness starts the shared installation task and returns without waiting
/// for it. If the asynchronous locale lookup misses this small fast-path
/// budget, startup remains optimistic and the session awaits the exact result;
/// any eventual failure is replay-safe through the caller's runtime handoff.
///
/// On the affected macOS 26.3 train, only `SpeechAnalyzer` is quarantined.
/// The mono fallback offers the reverified legacy rung: `permission_denied` (1) before
/// the Speech grant so the prompt stays reachable, then
/// `compatibility_legacy` (9) when its readiness probe succeeds. It is
/// realized as a single-task mono session because that runtime permits one
/// legacy recognition task per process. A failed legacy readiness probe still
/// fails closed to its specific unavailable reason.
private func speechReadiness(for requested: Locale) -> (Locale?, Int32) {
    if #available(macOS 26.0, *), speechAnalyzerIsCompatibilityQuarantined {
        let build = currentDarwinBuild() ?? "unknown"
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            // Report permission_denied (not quarantined) so the session-start
            // permission step still offers the prompt; returning 8 here made
            // authorization unreachable — the prompt-skip keys off the
            // quarantine code, and the legacy rung below requires .authorized.
            NSLog(
                "[LiveSpeech] Speech readiness denied: locale=%@ reason=permission_denied legacy=prompt_allowed_under_analyzer_quarantine build=%@",
                requested.identifier,
                build
            )
            return (nil, 1) // permission_denied
        }
        // the "result delivery
        // quarantined" finding was a probe artifact, not an OS defect — the
        // 2026-08-08 probe blocked its main thread while SFSpeechRecognizer
        // delivers on the main queue by default, so results queued forever.
        // A runloop-pumping re-probe on the same 25D125 build showed every
        // legacy API shape delivering (first partial ~0.6-0.8 s, final
        // ~0.2 s after endpoint, on-device). The legacy rung is therefore
        // offered on quarantined-analyzer builds after the same readiness
        // probe used on macOS 14-25; the analyzer generation stays
        // quarantined.
        let legacy = legacySpeechReadiness(for: requested)
        guard legacy.1 == 0, let locale = legacy.0 else {
            return legacy
        }
        NSLog(
            "[LiveSpeech] Speech readiness: locale=%@ reason=compatibility_legacy legacy=delivery_reverified build=%@",
            requested.identifier,
            build
        )
        return (locale, 9) // compatibility_legacy
    }
    guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
        NSLog(
            "[LiveSpeech] Speech readiness denied: locale=%@ reason=permission_denied",
            requested.identifier
        )
        return (nil, 1) // permission_denied
    }

    if #available(macOS 26.0, *) {
        let resolution = speechLocaleResolver.resolution(for: requested)
        _ = speechAssetPreparation.preparation(for: requested, resolution: resolution)
        let completion = DispatchSemaphore(value: 0)
        let result = SpeechReadinessResult()
        Task.detached(priority: .userInitiated) {
            defer { completion.signal() }
            guard let supported = await resolution.value else {
                result.store(nil, reasonCode: 2) // locale_unsupported
                return
            }
            result.store(supported, reasonCode: 0)
        }

        guard completion.wait(timeout: .now() + speechLocalePreflightTimeout) == .success else {
            NSLog(
                "[LiveSpeech] Locale support lookup still pending; Apple remains preparable: locale=%@",
                requested.identifier
            )
            return (requested, 0)
        }
        let readiness = result.load()
        if readiness.1 != 0 {
            NSLog(
                "[LiveSpeech] Speech readiness denied: locale=%@ reason=locale_unsupported",
                requested.identifier
            )
        }
        return readiness
    }

    if #available(macOS 14.0, *) {
        return legacySpeechReadiness(for: requested)
    }
    return (nil, 7) // unsupported_os
}

private func readySpeechLocale(for requested: Locale) -> Locale? {
    return speechReadiness(for: requested).0
}

/// Content-free readiness diagnosis used in session transcription status.
/// 0 ready, 1 permission_denied, 2 locale_unsupported,
/// 3 recognizer_unavailable, 4 on_device_unsupported, 5 assets_missing
/// (legacy ABI), 6 preflight_timeout (legacy ABI), 7 unsupported_os,
/// 8 compatibility_quarantined, 9 compatibility_legacy. Code 9 is produced on
/// analyzer-quarantined runtimes whose legacy mono rung is ready.
public func speechReadinessForLocale(
    _ languageBcp47: UnsafePointer<CChar>?
) -> Int32 {
    return speechReadiness(for: requestedSpeechLocale(languageBcp47)).1
}

// MARK: - Speech Recognition authorization

/// Speech Recognition (`SFSpeechRecognizer`) authorization status. Does not
/// prompt. 0 = authorized, 1 = denied, 2 = not determined, 3 = restricted.
/// `SFSpeechRecognizer` authorization is macOS 10.15+, so this is NOT gated
/// behind an `@available` type — the macOS 26+ SpeechAnalyzer backend, the
/// macOS 14–25 SFSpeechRecognizer backend, and the legacy rung serving
/// compatibility-quarantined macOS 26+ runtimes all gate on this same grant.
///
/// It therefore reports the real authorization state on every runtime,
/// including analyzer-quarantined ones, where the grant can unlock the
/// legacy mono rung. A synthetic denial would corrupt the real TCC
/// picture the permission surfaces rely on.
public func checkSpeechPermission() -> Int32 {
    switch SFSpeechRecognizer.authorizationStatus() {
    case .authorized: return 0
    case .denied: return 1
    case .notDetermined: return 2
    case .restricted: return 3
    @unknown default: return 1
    }
}

/// Request Speech Recognition authorization. Blocks the calling thread until the
/// user responds, so call it off the main thread. Returns true if
/// authorized. Mirrors the microphone request in AudioCapture.swift.
///
/// The primitive stays version-agnostic; callers that know readiness is
/// `compatibility_quarantined` skip the prompt instead (nothing to unlock).
public func requestSpeechPermission() -> Bool {
    let current = SFSpeechRecognizer.authorizationStatus()
    if current == .authorized { return true }
    if current == .denied || current == .restricted { return false }

    let semaphore = DispatchSemaphore(value: 0)
    var granted = false
    SFSpeechRecognizer.requestAuthorization { status in
        granted = (status == .authorized)
        semaphore.signal()
    }
    semaphore.wait()
    return granted
}

// MARK: - Session class

/// Manages one source-specific speech recognition session.
///
/// Design: owns an AsyncStream<AnalyzerInput> continuation that acts as the
/// push point for audio buffers. Autonomous `start(inputSequence:)` registers
/// the stream, Earshot waits for input closure, and matching autonomous
/// finalization flushes the tail while `transcriber.results` delivers volatile
/// and final revisions through C.
///
/// A C session handle owns two implementations of this protocol: one receives
/// only microphone audio and always emits "rep"; the other receives only system
/// audio and always emits "prospect". Keeping independent recognition timelines
/// prevents a delayed result from inheriting the other source's label.
///
/// Shared interface both OS-specific backends implement, so the C entry points
/// can dispatch uniformly without knowing which backend is live:
/// SpeechAnalyzer on macOS 26+, SFSpeechRecognizer on macOS 14–25.
private protocol SpeechSession: AnyObject {
    func appendSamples(_ samples: UnsafePointer<Int16>, count: Int32)
    func finishInput()
    /// Returns true only when this source reaches a successful terminal state
    /// before the shared graceful-finalization deadline. Framework errors and
    /// cancellation are failures even though their tasks/semaphores completed.
    func waitForFinalResults(until deadline: DispatchTime) -> Bool
    func cancel()
}

/// A recognition task can stop without producing a clean terminal result.
/// Keep that distinction explicit so finalization-time framework failures are
/// not mistaken for successful drains merely because a task or semaphore woke.
private enum SpeechTaskTerminalOutcome: Sendable {
    case pending
    case succeeded
    case failed

    var succeeded: Bool {
        if case .succeeded = self {
            return true
        }
        return false
    }
}

/// A fail-closed cell used to carry an async task's terminal result back to the
/// blocking C ABI finalization boundary after its completion semaphore wakes.
private final class SpeechTaskTerminalOutcomeCell: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: SpeechTaskTerminalOutcome = .failed

    func store(_ outcome: SpeechTaskTerminalOutcome) {
        lock.lock()
        self.outcome = outcome
        lock.unlock()
    }

    func load() -> SpeechTaskTerminalOutcome {
        lock.lock()
        defer { lock.unlock() }
        return outcome
    }
}

private func analyzerFinalizationOutcome(
    analyzerSucceeded: Bool,
    conversionSucceeded: Bool,
    resultsSucceeded: Bool
) -> SpeechTaskTerminalOutcome {
    if analyzerSucceeded && conversionSucceeded && resultsSucceeded {
        return .succeeded
    }
    return .failed
}

private func sfFinalizationSucceeded(
    waitCompleted: Bool,
    terminalOutcome: SpeechTaskTerminalOutcome
) -> Bool {
    return waitCompleted && terminalOutcome.succeeded
}

private func sfRecognitionCallbackOutcome(
    isFinal: Bool,
    hasError: Bool
) -> SpeechTaskTerminalOutcome {
    if hasError {
        return .failed
    }
    if isFinal {
        return .succeeded
    }
    return .pending
}

/// Small synchronization cell shared with the analyzer/result tasks. It lets
/// normal finalization end their async sequences without being misreported as
/// an active-call runtime failure.
private final class SpeechSessionLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var inputEnding = false
    private var inputClosed = false
    private var cancelled = false
    private var inputFinishedWaiters: [CheckedContinuation<Void, Never>] = []

    /// Publish shutdown before closing the stream so result termination is not
    /// misclassified as an active failure, but release analyzer waiters only
    /// after the stream is synchronously closed.
    private func endInput(cancelled: Bool, closingInput: () -> Void) {
        lock.lock()
        inputEnding = true
        if cancelled {
            self.cancelled = true
        }
        lock.unlock()

        closingInput()

        lock.lock()
        inputClosed = true
        let waiters = inputFinishedWaiters
        inputFinishedWaiters.removeAll()
        lock.unlock()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func markInputFinished(closingInput: () -> Void = {}) {
        endInput(cancelled: false, closingInput: closingInput)
    }

    func markCancelled(closingInput: () -> Void = {}) {
        endInput(cancelled: true, closingInput: closingInput)
    }

    /// Suspend without blocking a cooperative Swift executor until the C ABI
    /// closes this source's input stream. `start(inputSequence:)` is autonomous
    /// and returns as soon as it has accepted the sequence, so normal session
    /// finalization owns the subsequent wait.
    func waitUntilInputFinished(
        waiterRegistered: (@Sendable () -> Void)? = nil
    ) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if inputClosed {
                lock.unlock()
                continuation.resume()
            } else {
                inputFinishedWaiters.append(continuation)
                lock.unlock()
                waiterRegistered?()
            }
        }
    }

    func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func isEnding() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inputEnding || cancelled
    }
}

@available(macOS 26.0, *)
private final class AnalyzerSpeechSession: SpeechSession, @unchecked Sendable {
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var sessionTask: Task<SpeechTaskTerminalOutcome, Never>?
    private let channelLabel: String
    private let callbackGate: CallbackGate
    private let startupGate: StartupGate
    private let runtimeFailureGate: RuntimeFailureGate
    private let channelIndex: UInt8
    private let inputAudioFormat: AVAudioFormat
    private let lifecycle = SpeechSessionLifecycle()

    // Asset installation and model preparation happen asynchronously after
    // the C handle is returned. This buffer retains roughly 24 seconds of 10 ms
    // conditioned frames while that work completes. If it fills, Swift reports
    // a runtime failure before discarding silently; the caller's 30-second replay
    // buffer then hands the complete opening audio to the fallback engine.
    private static let preparationBufferFrameCapacity = 2_400

    init(
        requestedLocale: Locale,
        assetPreparation: Task<Locale, Error>,
        inputAudioFormat: AVAudioFormat,
        contextualStrings: [String],
        channelLabel: String,
        channelIndex: UInt8,
        callbackGate: CallbackGate,
        startupGate: StartupGate,
        runtimeFailureGate: RuntimeFailureGate
    ) {
        self.channelLabel = channelLabel
        self.channelIndex = channelIndex
        self.callbackGate = callbackGate
        self.startupGate = startupGate
        self.runtimeFailureGate = runtimeFailureGate
        self.inputAudioFormat = inputAudioFormat

        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.preparationBufferFrameCapacity)
        )
        self.continuation = cont

        let fixedChannelLabel = self.channelLabel
        let lifecycle = self.lifecycle
        self.sessionTask = Task.detached(
            priority: .userInitiated
        ) { () -> SpeechTaskTerminalOutcome in
            let resolvedLocale: Locale
            do {
                resolvedLocale = try await assetPreparation.value
            } catch {
                if !Task.isCancelled && !lifecycle.isEnding() {
                    NSLog(
                        "[LiveSpeech] Asset preparation failed during session startup: source=%@ locale=%@ error=%@",
                        fixedChannelLabel,
                        requestedLocale.identifier,
                        String(describing: error)
                    )
                    runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
                }
                return .failed
            }
            // A graceful finish may arrive while assets are still resolving.
            // Continue so the closed stream's buffered opening is analyzed;
            // only explicit cancellation/failure may discard it.
            guard !Task.isCancelled, !lifecycle.isCancelled() else { return .failed }

            let transcriber = makeLiveSpeechTranscriber(locale: resolvedLocale)
            let modules: [any SpeechModule] = [transcriber]
            guard let analysisFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: modules,
                considering: inputAudioFormat
            ) else {
                if !Task.isCancelled && !lifecycle.isEnding() {
                    NSLog(
                        "[LiveSpeech] No compatible SpeechAnalyzer audio format: source=%@ locale=%@",
                        fixedChannelLabel,
                        resolvedLocale.identifier
                    )
                    runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
                }
                return .failed
            }
            let converter: AVAudioConverter?
            if inputAudioFormat == analysisFormat {
                converter = nil
            } else {
                guard let negotiatedConverter = AVAudioConverter(
                    from: inputAudioFormat,
                    to: analysisFormat
                ) else {
                    if !Task.isCancelled && !lifecycle.isEnding() {
                        NSLog(
                            "[LiveSpeech] SpeechAnalyzer format conversion unavailable: source=%@ input=%@ target=%@",
                            fixedChannelLabel,
                            String(describing: inputAudioFormat),
                            String(describing: analysisFormat)
                        )
                        runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
                    }
                    return .failed
                }
                converter = negotiatedConverter
            }
            let options = SpeechAnalyzer.Options(
                priority: .userInitiated,
                // Keep the model warm across nearby calls without pinning two
                // simultaneous analysis allocations for the entire process.
                modelRetention: .lingering
            )
            let analyzer = SpeechAnalyzer(modules: modules, options: options)
            if !contextualStrings.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = contextualStrings
                do {
                    try await analyzer.setContext(context)
                } catch {
                    // Context is an accuracy enhancement, never a reason to
                    // suppress otherwise healthy on-device transcription.
                    NSLog(
                        "[LiveSpeech] Speech context unavailable; continuing: source=%@ term_count=%d error=%@",
                        fixedChannelLabel,
                        contextualStrings.count,
                        String(describing: error)
                    )
                }
            }
            let preparationStartedAt = DispatchTime.now().uptimeNanoseconds
            do {
                try await analyzer.prepareToAnalyze(in: analysisFormat)
                let finishedAt = DispatchTime.now().uptimeNanoseconds
                let elapsedMs = finishedAt >= preparationStartedAt
                    ? (finishedAt - preparationStartedAt) / 1_000_000
                    : 0
                NSLog(
                    "[LiveSpeech] SpeechAnalyzer prepared: source=%@ locale=%@ elapsed_ms=%llu",
                    fixedChannelLabel,
                    resolvedLocale.identifier,
                    elapsedMs
                )
            } catch {
                if !Task.isCancelled && !lifecycle.isEnding() {
                    speechAssetPreparation.invalidate(
                        for: requestedLocale,
                        reason: "analyzer_prepare_failed"
                    )
                    NSLog(
                        "[LiveSpeech] SpeechAnalyzer preparation failed: source=%@ locale=%@ error=%@",
                        fixedChannelLabel,
                        resolvedLocale.identifier,
                        String(describing: error)
                    )
                    runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
                }
                return .failed
            }
            guard !Task.isCancelled, !lifecycle.isCancelled() else { return .failed }
            guard runtimeFailureGate.canAnalyzeBufferedInput() else { return .failed }

            // Audio may arrive while assets/model preparation is pending. Keep
            // the producer-facing stream in the stable 16 kHz Int16
            // format, then translate it to the exact format negotiated with
            // this analyzer before registration.
            let (analysisStream, analysisContinuation) = AsyncStream<AnalyzerInput>.makeStream(
                bufferingPolicy: .bufferingNewest(Self.preparationBufferFrameCapacity)
            )
            let conversionTask = Task.detached(
                priority: .userInitiated
            ) { () -> Bool in
                defer { analysisContinuation.finish() }
                for await input in stream {
                    guard !Task.isCancelled else { return false }
                    guard let converted = convertAnalyzerInput(
                        input,
                        to: analysisFormat,
                        with: converter
                    ) else {
                        NSLog(
                            "[LiveSpeech] SpeechAnalyzer input conversion failed: source=%@",
                            fixedChannelLabel
                        )
                        runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
                        return false
                    }
                    switch analysisContinuation.yield(converted) {
                    case .enqueued:
                        break
                    case .dropped:
                        NSLog(
                            "[LiveSpeech] SpeechAnalyzer converted-input buffer overflow: source=%@",
                            fixedChannelLabel
                        )
                        runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
                        return false
                    case .terminated:
                        NSLog(
                            "[LiveSpeech] SpeechAnalyzer converted-input stream terminated before source EOF: source=%@",
                            fixedChannelLabel
                        )
                        return false
                    @unknown default:
                        return false
                    }
                }
                return !Task.isCancelled
            }

            // Start result collection before the analyzer consumes the buffered
            // opening audio. The source label is immutable for this recognizer.
            let resultTask = Task.detached(
                priority: .userInitiated
            ) { () -> Bool in
                do {
                    for try await result in transcriber.results {
                        guard !Task.isCancelled else { return false }
                        // the caller preserves one utterance identity across these
                        // volatile revisions, so forwarding them is safe and
                        // removes the multi-second final-only display delay.
                        // An empty volatile result explicitly revokes Apple's
                        // prior result for the range. Forward it so the caller can
                        // retract the matching interim without persisting text
                        // or advancing Script Assist.
                        let text = String(result.text.characters)

                        // Timestamp from analyzer's CMTime offset in the audio.
                        let startSecs = max(0.0, result.range.start.seconds)
                        let endSecs = max(startSecs, result.range.end.seconds)
                        let startMs = UInt64(startSecs * 1000)
                        let endMs = UInt64(endSecs * 1000)

                        callbackGate.emit(
                            text: text,
                            startMs: startMs,
                            endMs: endMs,
                            isFinal: result.isFinal,
                            confidence: averageTranscriptionConfidence(result.text),
                            channel: fixedChannelLabel
                        )
                    }
                    let failedWhileActive = !Task.isCancelled && !lifecycle.isEnding()
                    if failedWhileActive {
                        NSLog(
                            "[LiveSpeech] Results stream ended during active input: source=%@ locale=%@",
                            fixedChannelLabel,
                            resolvedLocale.identifier
                        )
                        runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
                    }
                    return !failedWhileActive
                        && !Task.isCancelled
                        && !lifecycle.isCancelled()
                } catch {
                    let failedWhileActive = !Task.isCancelled && !lifecycle.isEnding()
                    NSLog(
                        "[LiveSpeech] Results stream failed: source=%@ locale=%@ active=%d error=%@",
                        fixedChannelLabel,
                        resolvedLocale.identifier,
                        failedWhileActive ? 1 : 0,
                        String(describing: error)
                    )
                    if failedWhileActive {
                        runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
                    }
                    return false
                }
            }

            var analyzerFailedWhileActive = false
            var analyzerSucceeded = false
            do {
                // On macOS 26.3, `analyzeSequence(_:)` can fatally assert inside
                // SpeechRecognizerWorker after a prepared live analyzer begins
                // consuming input. The failure is SIGTRAP, not a thrown Error,
                // so the caller cannot hand off to another engine. Autonomous start
                // follows Apple's alternate documented lifecycle and avoids
                // that observed structured path; ordinary thrown errors remain
                // on this async boundary for the caller's fallback handling.
                try await analyzer.start(inputSequence: analysisStream)

                // The sequence is now registered and the analyzer was already
                // prepared above. PCM is retained by the AsyncStream, so this is
                // the native readiness boundary observed by the caller's watchdog.
                startupGate.markReady(channel: channelIndex)

                // `start` deliberately returns immediately. Wait for the C ABI
                // to close the stream, then use the matching autonomous flush
                // API so final volatile revisions are delivered before teardown.
                await lifecycle.waitUntilInputFinished()
                if lifecycle.isCancelled() || Task.isCancelled {
                    await analyzer.cancelAndFinishNow()
                } else {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                    analyzerSucceeded = true
                }
            } catch {
                analyzerFailedWhileActive = !Task.isCancelled && !lifecycle.isEnding()
                NSLog(
                    "[LiveSpeech] Analyzer failed: source=%@ locale=%@ active=%d error=%@",
                    fixedChannelLabel,
                    resolvedLocale.identifier,
                    analyzerFailedWhileActive ? 1 : 0,
                    String(describing: error)
                )
            }
            if analyzerFailedWhileActive {
                runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
            }
            if !analyzerSucceeded {
                conversionTask.cancel()
                resultTask.cancel()
            }
            let conversionSucceeded = await conversionTask.value
            let resultsSucceeded = await resultTask.value
            return analyzerFinalizationOutcome(
                analyzerSucceeded: analyzerSucceeded,
                conversionSucceeded: conversionSucceeded,
                resultsSucceeded: resultsSucceeded
            )
        }
    }

    /// Append i16 PCM samples for this session's fixed source. `SessionBox`
    /// serializes append with finalize/cancel, so the continuation cannot be
    /// finished concurrently with this method.
    func appendSamples(_ samples: UnsafePointer<Int16>, count: Int32) {
        let frames = AVAudioFrameCount(count)
        guard frames > 0 else { return }
        guard runtimeFailureGate.acceptsAudio(), let continuation else { return }
        guard let buf = AVAudioPCMBuffer(
            pcmFormat: inputAudioFormat,
            frameCapacity: frames
        ) else {
            NSLog("[LiveSpeech] Failed to allocate AVAudioPCMBuffer (source=\(channelLabel))")
            runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
            return
        }
        buf.frameLength = frames
        guard let ch = buf.int16ChannelData else {
            NSLog("[LiveSpeech] Input buffer exposed no Int16 channel (source=\(channelLabel))")
            runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
            return
        }
        memcpy(ch[0], samples, Int(count) * MemoryLayout<Int16>.stride)
        switch continuation.yield(AnalyzerInput(buffer: buf)) {
        case .enqueued:
            break
        case .dropped:
            NSLog(
                "[LiveSpeech] Analyzer preparation/input buffer overflow: source=%@ capacity_frames=%d",
                channelLabel,
                Self.preparationBufferFrameCapacity
            )
            continuation.finish()
            self.continuation = nil
            runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
        case .terminated:
            self.continuation = nil
            runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
        @unknown default:
            self.continuation = nil
            runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
        }
    }

    /// Signal end of audio without waiting. SessionBox calls this for both
    /// sources before waiting on either, so they drain concurrently.
    func finishInput() {
        lifecycle.markInputFinished {
            continuation?.finish()
            continuation = nil
        }
    }

    /// BLOCK until remaining segments are delivered, bounded by a shared
    /// deadline supplied by SessionBox.
    func waitForFinalResults(until deadline: DispatchTime) -> Bool {
        guard let session = sessionTask else { return false }
        let sem = DispatchSemaphore(value: 0)
        let outcome = SpeechTaskTerminalOutcomeCell()
        Task.detached {
            outcome.store(await session.value)
            sem.signal()
        }
        guard sem.wait(timeout: deadline) == .success else { return false }
        return outcome.load().succeeded
    }

    /// Cancel async tasks. Called after `finalize()` once the caller has waited for
    /// its bridge task to drain and is ready to release the session.
    func cancel() {
        lifecycle.markCancelled {
            continuation?.finish()
            continuation = nil
        }
        sessionTask?.cancel()
    }
}

// MARK: - SFSpeechRecognizer backend (macOS 14–25 and quarantined 26+)

/// On-device transcription via `SFSpeechRecognizer`, serving macOS 14–25 as
/// dual sessions and analyzer-quarantined macOS 26.3 as a single mono
/// session. Implements the same `SpeechSession` contract so the C entry points
/// dispatch uniformly.
///
/// SFSpeech is utterance-oriented: a recognition task delivers a cumulative
/// transcript and ends on an endpoint (a pause) with `isFinal`. To transcribe a
/// continuous call we emit the finalized transcript as one segment, then restart
/// the task for the next utterance.
///
/// 🔨 LOCAL-BUILD TUNING (cannot be verified headlessly): the restart-on-final
/// cadence, the ~1-minute on-device task ceiling, and error recovery all need
/// validation on a real macOS 14–25 device. Speech authorization should be
/// granted ahead of time by the permission flow; an unauthorized session emits
/// no segments (the same silent-failure class as missing SpeechAnalyzer
/// assets).
private struct LegacyPendingRevision {
    let text: String
    let startMs: UInt64
    let endMs: UInt64
    let confidence: Double
}

/// Best native revision that is visible but not durable yet.
///
/// SFSpeechRecognizer occasionally completes a graceful `endAudio()` without
/// sending the promised `isFinal` callback on the quarantined macOS 26 legacy
/// rung. Keep exactly one latest revision so graceful stop can promote it only
/// after the framework's bounded drain has had its full chance to correct it.
/// A real final always clears the buffer and remains authoritative.
private struct LegacyFinalizationBuffer {
    private var pending: LegacyPendingRevision?

    mutating func observe(_ revision: LegacyPendingRevision, isFinal: Bool) {
        pending = isFinal ? nil : revision
    }

    mutating func takeForGracefulFinish() -> LegacyPendingRevision? {
        defer { pending = nil }
        return pending
    }
}

@available(macOS 14.0, *)
private final class LegacySpeechSession: SpeechSession, @unchecked Sendable {
    private let recognizer: SFSpeechRecognizer
    private let stateQueue: DispatchQueue
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var taskCompletion: DispatchSemaphore?
    private var finalizationCompletion: DispatchSemaphore?
    private var finalizationGeneration: UInt64?
    private var taskGeneration: UInt64 = 0
    private var activeTaskCompleted = false
    private var taskTerminalOutcome: SpeechTaskTerminalOutcome = .pending
    private let callbackGate: CallbackGate
    private let runtimeFailureGate: RuntimeFailureGate
    private let channelLabel: String
    private let contextualStrings: [String]
    /// Source-local PCM clock. Result offsets and the caller replay watermarks both
    /// use accepted 16 kHz samples, so startup probes, callback delay, and task
    /// restarts cannot make a wall clock falsely finalize audio not yet seen.
    private var acceptedSampleCount: UInt64 = 0
    private var finalizationBuffer = LegacyFinalizationBuffer()
    private var finishing = false
    private var stopped = false

    // 16kHz mono Int16 — matches the format Swift hands across the callback boundary.
    private static let audioFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!

    init?(
        locale: Locale,
        contextualStrings: [String],
        channelLabel: String,
        channelIndex: UInt8,
        startTime: Date,
        callbackGate: CallbackGate,
        startupGate: StartupGate,
        runtimeFailureGate: RuntimeFailureGate
    ) {
        // A locale with no on-device model is refused outright rather than
        // started and left to Apple's server recognizer. `isAvailable` is the
        // remaining transient gate and is checked by `speechReadiness`, which
        // every start path resolves the locale through.
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = SFSpeechRecognizer(locale: locale),
              recognizer.supportsOnDeviceRecognition else {
            return nil
        }
        self.callbackGate = callbackGate
        self.runtimeFailureGate = runtimeFailureGate
        self.channelLabel = channelLabel
        self.contextualStrings = contextualStrings
        _ = startTime // retained in the ABI-compatible initializer
        // SFSpeechRecognizer delivers task callbacks on `queue`, which
        // defaults to the MAIN queue — a starved host main loop then holds
        // every partial/final forever (the exact failure the 2026-08-08 probe
        // mistook for an OS defect; ). A
        // dedicated serial queue removes that failure class for every host;
        // session state is already synchronized through `stateQueue`.
        let callbackQueue = OperationQueue()
        callbackQueue.maxConcurrentOperationCount = 1
        callbackQueue.name = "com.halfwoods.earshot.speech.sf.callbacks.\(channelLabel)"
        recognizer.queue = callbackQueue
        self.recognizer = recognizer
        self.stateQueue = DispatchQueue(
            label: "com.halfwoods.earshot.speech.sf.\(channelLabel)",
            qos: .userInitiated
        )
        let started = stateQueue.sync {
            startTaskLocked()
        }
        guard started else { return nil }
        startupGate.markReady(channel: channelIndex)
    }

    /// Open a fresh recognition request + task. SFSpeech ends each task on an
    /// endpoint, so the result handler calls this again to keep transcribing.
    /// Must run on `stateQueue`.
    @discardableResult
    private func startTaskLocked() -> Bool {
        taskCompletion = nil
        taskTerminalOutcome = .failed
        guard !stopped,
              !finishing,
              recognizer.supportsOnDeviceRecognition else { return false }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        // "Apple Speech runs on the Mac" is a privacy claim, not a preference:
        // without this flag SFSpeech silently streams call audio to Apple's
        // servers. The `supportsOnDeviceRecognition` guard above keeps that
        // from turning into a locale that simply never transcribes.
        req.requiresOnDeviceRecognition = true
        req.taskHint = .dictation
        req.contextualStrings = contextualStrings
        req.addsPunctuation = true
        self.request = req

        let completion = DispatchSemaphore(value: 0)
        self.taskCompletion = completion
        self.taskGeneration &+= 1
        self.activeTaskCompleted = false
        self.taskTerminalOutcome = .pending
        let generation = self.taskGeneration
        let taskStartMs = acceptedSampleCount &* 1000 / 16000
        self.task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let hasResult = result != nil
            let isFinal = result?.isFinal == true
            let recognizedText = result?.bestTranscription.formattedString
            let recognizedSegments = result?.bestTranscription.segments
            let recognizedConfidence: Double? = recognizedSegments.flatMap { segments in
                guard !segments.isEmpty else { return nil }
                return Double(
                    segments.reduce(0.0) { $0 + $1.confidence }
                        / Float(segments.count)
                )
            }
            let startMs = recognizedSegments?.first.map {
                taskStartMs &+ UInt64(max(0.0, $0.timestamp) * 1000)
            } ?? taskStartMs
            let endMs = recognizedSegments?.last.map {
                taskStartMs &+ UInt64(max(0.0, $0.timestamp + $0.duration) * 1000)
            } ?? taskStartMs &+ 1
            let errorDescription = error.map { String(describing: $0) }

            guard let self = self else {
                completion.signal()
                return
            }
            self.stateQueue.async { [weak self] in
                self?.handleResultLocked(
                    generation: generation,
                    completion: completion,
                    isFinal: isFinal,
                    recognizedText: recognizedText,
                    recognizedConfidence: recognizedConfidence,
                    startMs: hasResult ? startMs : nil,
                    endMs: hasResult ? endMs : nil,
                    errorDescription: errorDescription
                )
            }
        }
        return true
    }

    /// Must run on `stateQueue`.
    private func handleResultLocked(
        generation: UInt64,
        completion: DispatchSemaphore,
        isFinal: Bool,
        recognizedText: String?,
        recognizedConfidence: Double?,
        startMs: UInt64?,
        endMs: UInt64?,
        errorDescription: String?
    ) {
        guard generation == taskGeneration,
              !activeTaskCompleted else { return }
        guard !stopped else {
            activeTaskCompleted = true
            taskTerminalOutcome = .failed
            completion.signal()
            return
        }

        if let text = recognizedText,
           let startMs = startMs,
           let endMs = endMs,
           !text.trimmingCharacters(in: .whitespaces).isEmpty {
            let confidence = recognizedConfidence ?? 0.0
            callbackGate.emit(
                text: text,
                startMs: startMs,
                endMs: endMs,
                isFinal: isFinal,
                confidence: confidence,
                channel: channelLabel
            )
            finalizationBuffer.observe(
                LegacyPendingRevision(
                    text: text,
                    startMs: startMs,
                    endMs: endMs,
                    confidence: confidence
                ),
                isFinal: isFinal
            )
        }

        let callbackOutcome = sfRecognitionCallbackOutcome(
            isFinal: isFinal,
            hasError: errorDescription != nil
        )
        switch callbackOutcome {
        case .failed:
            activeTaskCompleted = true
            taskTerminalOutcome = callbackOutcome
            // A callback may contain both a result and an error. Preserve any
            // text above, but the task did not finalize cleanly and retained
            // source audio must be replayed before the session becomes idle.
            NSLog(
                "[LiveSpeech/SF] recognition error: \(errorDescription ?? "unknown")"
            )
            completion.signal()
            taskCompletion = nil
            request?.endAudio()
            request = nil
            task = nil
            if !finishing {
                runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
            }
        case .succeeded:
            activeTaskCompleted = true
            taskTerminalOutcome = callbackOutcome
            completion.signal()
            taskCompletion = nil
            request?.endAudio()
            request = nil
            task = nil
            if !finishing {
                if !startTaskLocked() {
                    runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
                }
            }
        case .pending:
            break
        }
    }

    func appendSamples(_ samples: UnsafePointer<Int16>, count: Int32) {
        let frames = AVAudioFrameCount(count)
        guard frames > 0 else { return }
        guard let buf = AVAudioPCMBuffer(
            pcmFormat: LegacySpeechSession.audioFormat,
            frameCapacity: frames
        ) else {
            NSLog("[LiveSpeech/SF] Failed to allocate input buffer (source=\(channelLabel))")
            runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
            return
        }
        buf.frameLength = frames
        guard let chData = buf.int16ChannelData else {
            NSLog("[LiveSpeech/SF] Input buffer exposed no Int16 channel (source=\(channelLabel))")
            runtimeFailureGate.reportRecognizerTerminated(closing: callbackGate)
            return
        }
        memcpy(chData[0], samples, Int(count) * MemoryLayout<Int16>.stride)
        stateQueue.sync {
            guard !stopped, !finishing else { return }
            guard let request = request else { return }
            request.append(buf)
            acceptedSampleCount &+= UInt64(count)
        }
    }

    func finishInput() {
        stateQueue.sync {
            guard !stopped, !finishing else { return }
            finishing = true
            finalizationCompletion = taskCompletion
            finalizationGeneration = taskGeneration
            request?.endAudio()
        }
    }

    func waitForFinalResults(until deadline: DispatchTime) -> Bool {
        let finalization = stateQueue.sync {
            (finalizationCompletion, finalizationGeneration)
        }
        guard let generation = finalization.1 else { return false }
        let waitCompleted: Bool
        if let completion = finalization.0 {
            waitCompleted = completion.wait(timeout: deadline) == .success
        } else {
            waitCompleted = false
        }
        let terminalOutcome = stateQueue.sync { () -> SpeechTaskTerminalOutcome in
            guard generation == taskGeneration else { return .failed }
            if finishing,
               let pending = finalizationBuffer.takeForGracefulFinish() {
                NSLog(
                    "[LiveSpeech/SF] Promoting the last native partial after graceful finalization omitted a final callback"
                )
                callbackGate.emit(
                    text: pending.text,
                    startMs: pending.startMs,
                    endMs: pending.endMs,
                    isFinal: true,
                    confidence: pending.confidence,
                    channel: channelLabel
                )
            }
            return taskTerminalOutcome
        }
        return sfFinalizationSucceeded(
            waitCompleted: waitCompleted,
            terminalOutcome: terminalOutcome
        )
    }

    func cancel() {
        let resources = stateQueue.sync {
            stopped = true
            finishing = true
            activeTaskCompleted = true
            taskTerminalOutcome = .failed
            let resources = (task, request, taskCompletion)
            task = nil
            request = nil
            taskCompletion = nil
            finalizationCompletion = nil
            finalizationGeneration = nil
            return resources
        }
        resources.0?.cancel()
        resources.1?.endAudio()
        resources.2?.signal()
    }
}

// MARK: - C-compatible session handle

/// Opaque wrapper holding one independent recognizer for each capture source.
///
/// The source mapping is structural rather than mutable state:
/// - microphone/channel 0 always reaches `rep`
/// - system audio/channel 1 always reaches `prospect`
///
/// Results may arrive concurrently, but every callback is source-fixed by the
/// recognizer that produced it.
private final class SessionBox {
    private let rep: SpeechSession
    /// `nil` in Mono mode (quarantined-analyzer 26.x): the one-task
    /// regime permits a single legacy recognition task, so `rep` carries the
    /// conditioned mono stream and there is no prospect session.
    private let prospect: SpeechSession?
    private let callbackGate: CallbackGate
    private let startupGate: StartupGate
    private let runtimeFailureGate: RuntimeFailureGate
    /// Serializes append, finalize, and cancel. Finalize holds this lock until
    /// both recognizers have reached their bounded drain point, so no append
    /// can overlap or follow `finishInput`.
    private let lifecycleLock = NSLock()
    private var acceptingSamples = true
    private var finalized = false
    private var finalizationDrained = true
    private var warnedMonoProspectAppend = false

    init(
        rep: SpeechSession,
        prospect: SpeechSession?,
        callbackGate: CallbackGate,
        startupGate: StartupGate,
        runtimeFailureGate: RuntimeFailureGate
    ) {
        self.rep = rep
        self.prospect = prospect
        self.callbackGate = callbackGate
        self.startupGate = startupGate
        self.runtimeFailureGate = runtimeFailureGate
    }

    func appendSamples(
        _ samples: UnsafePointer<Int16>,
        count: Int32,
        channel: UInt8
    ) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard acceptingSamples else { return }

        switch channel {
        case 0:
            rep.appendSamples(samples, count: count)
        case 1:
            guard let prospect else {
                // Mono mode has no channel-1 session by design; a push here is
                // a caller routing bug, surfaced loudly once rather than
                // silently double-feeding the single recognizer.
                if !warnedMonoProspectAppend {
                    warnedMonoProspectAppend = true
                    NSLog(
                        "[LiveSpeech] Rejecting channel-1 samples in mono mode (routing bug: mono sessions accept channel 0 only)"
                    )
                }
                return
            }
            prospect.appendSamples(samples, count: count)
        default:
            // Unknown sources are rejected instead of being guessed as the
            // prospect, which could silently corrupt transcript attribution.
            NSLog("[LiveSpeech] Dropping samples for unknown channel \(channel)")
        }
    }

    func finalize() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard !finalized else { return finalizationDrained }
        acceptingSamples = false
        finalized = true
        runtimeFailureGate.beginFinalization()
        let readyMask = startupGate.closeAndSnapshotReadyMask()

        // End both inputs first so neither recognizer waits behind the other.
        rep.finishInput()
        prospect?.finishInput()

        // Both analyzers drain concurrently under one shared deadline. Warm
        // sessions retain the three-second tail bound. A call that closes
        // during cold preparation receives the same five-second startup budget
        // as the caller plus that tail bound, preventing a valid short opening from
        // being hard-closed before analysis starts. Explicit cancel() never
        // enters this wait path.
        let timeoutMs = GracefulDrainPolicy.timeoutMilliseconds(readyMask: readyMask)
        let deadline = DispatchTime.now() + .milliseconds(Int(timeoutMs))
        let repDrained = rep.waitForFinalResults(until: deadline)
        let prospectDrained = prospect?.waitForFinalResults(until: deadline) ?? true
        finalizationDrained = repDrained && prospectDrained

        // Establish the callback-lifetime barrier before the caller stops its bridge.
        // Late framework results after the bounded drain are deliberately
        // rejected rather than touching a reclaimed the caller context.
        callbackGate.close()
        return finalizationDrained
    }

    func cancel() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        acceptingSamples = false
        runtimeFailureGate.close()
        startupGate.close()
        callbackGate.close()
        rep.cancel()
        prospect?.cancel()
    }
}

/// Permission-free behavioral probe for the cold graceful-finalize barrier.
///
/// The fake sessions do not sleep. Instead they inspect the absolute deadline
/// SessionBox supplied and synchronously emit a final while `finalize()` is in
/// its drain phase. This proves three independent parts of the production
/// wiring: a cold session receives a deadline beyond the former three-second
/// cutoff, callbacks remain open during that drain, and the callback gate is a
/// hard barrier again before `finalize()` returns.
private final class ColdFinalizeCallbackProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var acceptedCallbacks = 0

    func recordCallback() {
        lock.lock()
        acceptedCallbacks += 1
        lock.unlock()
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return acceptedCallbacks
    }
}

private final class ColdFinalizeProbeSession: SpeechSession {
    private let callbackGate: CallbackGate
    private let channel: String
    private(set) var inputFinished = false
    private(set) var deadlinePassedOldCutoff = false

    init(callbackGate: CallbackGate, channel: String) {
        self.callbackGate = callbackGate
        self.channel = channel
    }

    func appendSamples(_: UnsafePointer<Int16>, count _: Int32) {}

    func finishInput() {
        inputFinished = true
    }

    func waitForFinalResults(until deadline: DispatchTime) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        let justPastOldCutoff = now &+ (
            (GracefulDrainPolicy.preparedTailMilliseconds &+ 1) * 1_000_000
        )
        deadlinePassedOldCutoff = deadline.uptimeNanoseconds >= justPastOldCutoff
        callbackGate.emit(
            text: "cold-final",
            startMs: 0,
            endMs: 1,
            isFinal: true,
            confidence: 1,
            channel: channel
        )
        return true
    }

    func cancel() {}

    func emitAfterFinalize() {
        callbackGate.emit(
            text: "too-late",
            startMs: 1,
            endMs: 2,
            isFinal: true,
            confidence: 1,
            channel: channel
        )
    }
}

/// Permission-free ABI probe for the finalization outcome. One fake source
/// reports that it missed the shared deadline; SessionBox and the exported C
/// function must preserve that false result instead of treating callback-gate
/// closure as a clean drain.
private final class FinalizeOutcomeProbeSession: SpeechSession {
    private let drainResult: Bool
    private(set) var inputFinished = false

    init(drainResult: Bool) {
        self.drainResult = drainResult
    }

    func appendSamples(_: UnsafePointer<Int16>, count _: Int32) {}

    func finishInput() {
        inputFinished = true
    }

    func waitForFinalResults(until _: DispatchTime) -> Bool {
        return drainResult
    }

    func cancel() {}
}

// MARK: - C entry points

/// Start a transcription session. Returns opaque handle or NULL on failure.
/// The caller must release the handle with exactly one `speechStop`.
public func speechStart(
    _ cb: SegmentCallback,
    _ startupCb: StartupCallback,
    _ failureCb: RuntimeFailureCallback,
    _ ctx: UnsafeMutableRawPointer?,
    _ languageBcp47: UnsafePointer<CChar>?,
    _ contextualVocabulary: UnsafePointer<CChar>?
) -> UnsafeMutableRawPointer? {
    let requestedLocale = requestedSpeechLocale(languageBcp47)
    let contextualStrings = requestedContextualStrings(contextualVocabulary)
    var analyzerRuntimeAvailable = false
    var quarantined = false
    if #available(macOS 26.0, *) {
        analyzerRuntimeAvailable = true
        quarantined = speechAnalyzerIsCompatibilityQuarantined
        if quarantined {
            // Mono fallback: the analyzer generation stays quarantined, but the
            // legacy rung is offered in SINGLE-TASK mono mode — the 26.3
            // legacy stack kills the older of two concurrent recognition
            // tasks ~75 ms in (, 25D125 probe
            // 2026-08-09), while one task delivers healthy streaming results.
            NSLog(
                "[LiveSpeech] speechStart quarantined analyzer: locale=%@ legacy=single_task_mono_regime build=%@",
                requestedLocale.identifier,
                currentDarwinBuild() ?? "unknown"
            )
        }
    }
    guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
        NSLog(
            "[LiveSpeech] speechStart rejected: locale=%@ reason=permission_denied",
            requestedLocale.identifier
        )
        return nil
    }
    let callbackGate = CallbackGate(callback: cb, ctx: ctx)
    let startupGate = StartupGate(callback: startupCb, ctx: ctx)
    let runtimeFailureGate = RuntimeFailureGate(callback: failureCb, ctx: ctx)
    // Resolve the legacy candidate only when the analyzer rung cannot win, so a
    // healthy macOS 26 start still constructs nothing but the analyzer.
    let analyzerRungWins = speechBackendChoice(
        analyzerRuntimeAvailable: analyzerRuntimeAvailable,
        legacyRuntimeAvailable: true,
        quarantined: quarantined,
        legacyCapable: false
    ) == .analyzer
    let legacyLocale = analyzerRungWins ? nil : readySpeechLocale(for: requestedLocale)
    let backend = speechBackendChoice(
        analyzerRuntimeAvailable: analyzerRuntimeAvailable,
        legacyRuntimeAvailable: true,
        quarantined: quarantined,
        legacyCapable: legacyLocale != nil
    )
    let repSession: SpeechSession
    let prospectSession: SpeechSession
    if #available(macOS 26.0, *), backend == .analyzer {
        guard let inputAudioFormat = naturalSpeechAnalyzerAudioFormat() else {
            runtimeFailureGate.close()
            callbackGate.close()
            NSLog(
                "[LiveSpeech] speechStart rejected: locale=%@ reason=input_format_unavailable",
                requestedLocale.identifier
            )
            return nil
        }
        let resolution = speechLocaleResolver.resolution(for: requestedLocale)
        let assetPreparation = speechAssetPreparation.preparation(
            for: requestedLocale,
            resolution: resolution
        )
        NSLog(
            "[LiveSpeech] Opening dual SpeechAnalyzer session without blocking for assets: locale=%@ assets_prepared=%d",
            requestedLocale.identifier,
            speechAssetPreparation.isPrepared(for: requestedLocale) ? 1 : 0
        )
        let repAnalyzer = AnalyzerSpeechSession(
            requestedLocale: requestedLocale,
            assetPreparation: assetPreparation,
            inputAudioFormat: inputAudioFormat,
            contextualStrings: contextualStrings,
            channelLabel: "rep",
            channelIndex: 0,
            callbackGate: callbackGate,
            startupGate: startupGate,
            runtimeFailureGate: runtimeFailureGate
        )
        let prospectAnalyzer = AnalyzerSpeechSession(
            requestedLocale: requestedLocale,
            assetPreparation: assetPreparation,
            inputAudioFormat: inputAudioFormat,
            contextualStrings: contextualStrings,
            channelLabel: "prospect",
            channelIndex: 1,
            callbackGate: callbackGate,
            startupGate: startupGate,
            runtimeFailureGate: runtimeFailureGate
        )
        repSession = repAnalyzer
        prospectSession = prospectAnalyzer
    } else {
        guard backend == .legacy, let locale = legacyLocale else {
            runtimeFailureGate.close()
            callbackGate.close()
            NSLog(
                "[LiveSpeech] speechStart rejected: locale=%@ reason=backend_not_ready",
                requestedLocale.identifier
            )
            return nil
        }
        if quarantined {
            // Mono mode: the 26.3 one-task regime permits exactly one
            // legacy recognition task per process, so the quarantined-analyzer
            // rung runs a SINGLE session fed the conditioned mono provider
            // stream. Speaker attribution falls to the
            // caller; channel 1 pushes are rejected in SessionBox.
            NSLog(
                "[LiveSpeech] Starting MONO SFSpeechRecognizer session (one-task regime): locale=\(locale.identifier)"
            )
            startupGate.enableMonoReadyMirror()
            guard let monoRecognizer = LegacySpeechSession(
                locale: locale,
                contextualStrings: contextualStrings,
                channelLabel: "mono",
                channelIndex: 0,
                startTime: Date(),
                callbackGate: callbackGate,
                startupGate: startupGate,
                runtimeFailureGate: runtimeFailureGate
            ) else {
                runtimeFailureGate.close()
                callbackGate.close()
                NSLog("[LiveSpeech] Mono SFSpeechRecognizer failed during synchronous startup")
                return nil
            }
            let box = SessionBox(
                rep: monoRecognizer,
                prospect: nil,
                callbackGate: callbackGate,
                startupGate: startupGate,
                runtimeFailureGate: runtimeFailureGate
            )
            return Unmanaged.passRetained(box).toOpaque()
        }
        NSLog("[LiveSpeech] Starting dual SFSpeechRecognizer session: locale=\(locale.identifier)")
        let sharedStartTime = Date()
        guard let repRecognizer = LegacySpeechSession(
            locale: locale,
            contextualStrings: contextualStrings,
            channelLabel: "rep",
            channelIndex: 0,
            startTime: sharedStartTime,
            callbackGate: callbackGate,
            startupGate: startupGate,
            runtimeFailureGate: runtimeFailureGate
        ) else {
            runtimeFailureGate.close()
            callbackGate.close()
            NSLog("[LiveSpeech] Rep SFSpeechRecognizer failed during synchronous startup")
            return nil
        }
        guard let prospectRecognizer = LegacySpeechSession(
            locale: locale,
            contextualStrings: contextualStrings,
            channelLabel: "prospect",
            channelIndex: 1,
            startTime: sharedStartTime,
            callbackGate: callbackGate,
            startupGate: startupGate,
            runtimeFailureGate: runtimeFailureGate
        ) else {
            repRecognizer.cancel()
            runtimeFailureGate.close()
            callbackGate.close()
            NSLog("[LiveSpeech] Prospect SFSpeechRecognizer failed during synchronous startup")
            return nil
        }
        repSession = repRecognizer
        prospectSession = prospectRecognizer
    }
    let box = SessionBox(
        rep: repSession,
        prospect: prospectSession,
        callbackGate: callbackGate,
        startupGate: startupGate,
        runtimeFailureGate: runtimeFailureGate
    )
    return Unmanaged.passRetained(box).toOpaque()
}

/// Append i16 PCM samples to the session.
/// `channel`: 0 = microphone ("rep"), 1 = system audio ("prospect").
public func speechPushSamples(
    _ handle: UnsafeMutableRawPointer,
    _ samples: UnsafePointer<Int16>,
    _ count: Int32,
    _ channel: UInt8
) {
    let box = Unmanaged<SessionBox>.fromOpaque(handle).takeUnretainedValue()
    box.appendSamples(samples, count: count, channel: channel)
}

/// Signal end of audio to both recognizers and wait (bounded) for final results.
/// Callback acceptance is closed before this returns. False means at least one
/// source timed out, was cancelled, or ended with a framework error; its
/// retained audio must be recovered before the call becomes idle.
public func speechFinalize(_ handle: UnsafeMutableRawPointer) -> Bool {
    let box = Unmanaged<SessionBox>.fromOpaque(handle).takeUnretainedValue()
    return box.finalize()
}

/// Stop and release the session. No callbacks fire after this returns.
/// Must be called exactly once per `speechStart`.
public func speechStop(_ handle: UnsafeMutableRawPointer) {
    let box = Unmanaged<SessionBox>.fromOpaque(handle).takeRetainedValue()
    box.cancel()
    NSLog("[LiveSpeech] Session stopped")
}
