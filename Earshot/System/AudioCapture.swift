import Foundation
import AppKit
import CoreAudio
import AudioToolbox
import AVFoundation
import Darwin
import IOKit.pwr_mgt
import os

// MARK: - Audio Capture Configuration

/// Target audio format: 16kHz mono 16-bit signed integer PCM (S16LE)
private let kTargetSampleRate: Double = 16000.0
private let kTargetChannels: Int = 1
private let kTargetBitDepth: Int = 16

/// First watchdog check after startMic. The tap should be delivering buffers
/// by this point; if not, format negotiation silently failed.
private let kMicWatchdogInitialDelaySeconds: Double = 1.5
/// Interval between subsequent watchdog checks so mid-session tap death
/// (engine suspend, device disconnect, VP I/O collapse) is also caught.
private let kMicWatchdogIntervalSeconds: Double = 0.25
/// Silence threshold: if the most recent tap buffer was older than this when
/// the watchdog fires, surface the diagnostic. A rebuild costs the user roughly
/// a second of mic audio, so this must clear the worst transient stall — a
/// Bluetooth re-route, an audio-session interruption, or a scheduling hiccup —
/// rather than the shortest one that still catches real tap death.
private let kMicSilenceThresholdSeconds: Double = 2.0

/// System capture is required for every transcription backend, so a silently
/// dead process tap must not leave transcription manufacturing a system-silence
/// lane while customer playback leaks through the microphone. That is why the
/// steady-state silence budget matches `kMicSilenceThresholdSeconds` exactly
/// the lane nobody can recover must not get a longer liveness budget than the
/// lane that rebuilds itself, and nothing downstream corrects an undetected
/// dead tap.
///
/// The initial delay is both the first watchdog fire and the cold-start grace
/// for the first tap callback. That clock starts immediately before
/// `AudioDeviceStart`, so it only has to cover HAL start latency up to the first
/// IO cycle — half a second wider than the steady-state budget, because a first
/// callback that is merely late is not yet a dead tap.
private let kSystemWatchdogInitialDelaySeconds: Double = 2.5
private let kSystemWatchdogIntervalSeconds: Double = 0.25
private let kSystemSilenceThresholdSeconds: Double = 2.0
/// Consecutive fatal ticks required before the process tap is declared dead.
/// Declaring it ends the call, so one tick must not be enough: a stalled queue
/// or briefly suspended IO proc can produce a single tick and then resume. Two
/// ticks one poll apart mean the tap really stopped.
private let kSystemWatchdogFatalTickThreshold: Int = 2

/// A few isolated converter misses can occur while a device route settles.
/// Three consecutive misses indicate that the route-scoped converter is no
/// longer producing usable PCM and should enter the existing recovery funnel.
private let kPersistentMicConverterFailureThreshold: UInt8 = 3

/// Keep native conversion work bounded before it reaches the serial dispatch
/// queue. Admission is lock-free and drop-newest; a stopped producer therefore
/// has a finite number of jobs ahead of the synchronous teardown barrier.
private let kMaxInFlightConversionJobs: Int64 = 64

/// Native stop/rebuild remains bounded even if an audio callback or converter
/// stops making progress. Callback admission is closed before this wait begins,
/// so reaching zero is a stable producer barrier rather than a sampled queue
/// depth.
private let kConversionDrainTimeoutNanoseconds: UInt64 = 500_000_000
private let kConversionDrainTimeoutMilliseconds =
    kConversionDrainTimeoutNanoseconds / 1_000_000

/// Maximum consecutive mic-engine rebuilds the watchdog will attempt before
/// giving up and surfacing the degraded toast. The counter resets to 0 on a
/// healthy tap or on a genuine route change, so this is a per-incident budget,
/// not a per-session one.
private let kMicMaxRecoveryAttempts: Int = 3
/// Trailing-edge debounce for AVAudioEngineConfigurationChange. macOS posts a
/// burst of these while a Bluetooth route settles (HFP/A2DP + sample-rate +
/// default-device renegotiation); coalescing them into one rebuild after the
/// route quiesces avoids rebuilding against a transient, mid-settle device.
private let kMicConfigChangeDebounceSeconds: Double = 0.4
/// Suppression window after a rebuild we initiate. startMic's own
/// inputNode.auAudioUnit.setDeviceID()/engine.start() can itself post an
/// AVAudioEngineConfigurationChange; observing all engines (object: nil) means
/// we'd otherwise re-trigger on our own emission and loop every debounce period.
/// Ignoring changes within this window of our last rebuild breaks the self-loop.
/// Kept below the debounce window, and shorter than the watchdog interval so a
/// genuine change that coincidentally lands here is still caught by the watchdog.
private let kMicSelfRebuildSuppressionSeconds: Double = 0.3

/// AEC via Voice Processing I/O is currently disabled. VPIO requires a
/// functioning output render path which conflicts with the ScreenCaptureKit
/// aggregate device; the tap silently produces no buffers.
/// Software AEC over the mic + system channels is the planned replacement.
/// Flip to true only if VPIO is known to work in the current environment —
/// when false, the standard installTap path runs and the AVAudioSinkNode
/// workaround is skipped.
private let kEnableVoiceProcessing = false

// MARK: - Callback Types

/// Callback function type for delivering PCM audio data to the caller.
/// Parameters: pointer to PCM data, length in samples
public typealias AudioDataCallback = @convention(c) (UnsafePointer<Int16>, Int32) -> Void

/// Callback function type for delivering mic-only PCM data to the caller in split mode.
/// Parameters: pointer to PCM data, length in samples
public typealias MicDataCallback = @convention(c) (UnsafePointer<Int16>, Int32) -> Void

/// Version 2 split-stream callback. Audio is always exact 16 kHz mono S16LE.
///
/// Parameters:
///   1. pointer to PCM data (valid only for the duration of the callback)
///   2. length in samples
///   3. host-clock time, in nanoseconds, represented by the first output sample
///   4. monotonically increasing sequence number within the format generation
///   5. source-format generation (changes after a mic route/converter rebuild)
///   6. hardware/source sample rate before conversion, rounded to whole Hz
///   7. capture flags (`kCaptureFlag*` below)
public typealias TimestampedAudioDataCallback = @convention(c) (
    UnsafePointer<Int16>,
    Int32,
    UInt64,
    UInt64,
    UInt32,
    UInt32,
    UInt32
) -> Void

/// The supplied host timestamp came from the audio subsystem. When absent, the
/// timestamp is a callback-time monotonic fallback and must not be used for
/// precise cross-device alignment.
private let kCaptureFlagTimestampValid: UInt32 = 1 << 0
/// First output in a new source-format generation, or first output after a
/// detected input-timeline discontinuity.
private let kCaptureFlagDiscontinuity: UInt32 = 1 << 1
/// A larger input-clock jump indicates a real device interruption rather than
/// normal callback jitter. Reset the streaming converter/timeline at that point.
private let kCaptureTimelineDiscontinuityNanoseconds: UInt64 = 50_000_000

/// Callback function type for reporting capture errors to the caller.
/// Parameter: null-terminated UTF-8 error message
public typealias ErrorCallback = @convention(c) (UnsafePointer<CChar>) -> Void

/// Callback for sleep/wake events. Bool = true means going to sleep, false = waking up.
public typealias SleepWakeCallback = @convention(c) (Bool) -> Void

// MARK: - Lock-Free Ring Buffer for Mic Samples

/// Single-producer single-consumer ring buffer for Int16 PCM samples.
/// Writer: AVAudioEngine tap (mic). Reader: processing queue (dispatched from IO proc).
///
/// Write side is protected by os_unfair_lock. Read side is lock-free — it reads
/// a snapshot of writeIndex without a lock. This relies on ARM64 naturally-atomic
/// aligned 64-bit loads (Apple Silicon only, per CLAUDE.md). Worst case: reader
/// sees a stale writeIndex and reads fewer samples this cycle, catching up next.
///
/// Capacity: 1 second of 16kHz mono audio = 16000 samples.
/// This allows the IO proc (firing every ~5ms) to drain mic samples
/// without overflow, even with slight scheduling jitter.
final class AudioRingBuffer {
    private let capacity: Int
    private let buffer: UnsafeMutablePointer<Int16>
    private var writeIndex: Int = 0
    private var readIndex: Int = 0
    /// Protects writes from concurrent AVAudioEngine callbacks.
    private let writeLock = os_unfair_lock_t.allocate(capacity: 1)

    init(capacity: Int = 16000) {
        self.capacity = capacity
        self.buffer = .allocate(capacity: capacity)
        self.buffer.initialize(repeating: 0, count: capacity)
        writeLock.initialize(to: os_unfair_lock())
    }

    deinit {
        buffer.deallocate()
        writeLock.deallocate()
    }

    /// Write samples into the ring buffer. Called from AVAudioEngine tap thread.
    func write(_ samples: UnsafePointer<Int16>, count: Int) {
        os_unfair_lock_lock(writeLock)
        defer { os_unfair_lock_unlock(writeLock) }
        for i in 0..<count {
            buffer[writeIndex % capacity] = samples[i]
            writeIndex += 1
        }
    }

    /// Read all available samples into the destination buffer.
    /// Called from the IO proc processing queue. Returns number of samples read.
    func read(into dest: UnsafeMutablePointer<Int16>, maxCount: Int) -> Int {
        let available = writeIndex - readIndex
        let toRead = min(available, min(maxCount, capacity))
        guard toRead > 0 else { return 0 }
        for i in 0..<toRead {
            dest[i] = buffer[(readIndex + i) % capacity]
        }
        readIndex += toRead
        return toRead
    }

    /// Discard all pending samples (e.g. on stop).
    func reset() {
        os_unfair_lock_lock(writeLock)
        defer { os_unfair_lock_unlock(writeLock) }
        readIndex = writeIndex
    }
}

/// Pure output-clock accumulator shared by streaming resamplers.
///
/// Input callbacks are not guaranteed to map one-to-one to converter output
/// buffers. Timestamps therefore advance only by frames actually emitted at the
/// target rate; a new input timestamp changes the origin only when a genuine
/// discontinuity starts a fresh timeline.
struct OutputFrameTimeline {
    private(set) var originHostTimeNs: UInt64?
    private(set) var timestampValid = false
    private(set) var emittedFrames: UInt64 = 0

    mutating func startIfNeeded(originHostTimeNs: UInt64, timestampValid: Bool) {
        guard self.originHostTimeNs == nil else { return }
        reset(originHostTimeNs: originHostTimeNs, timestampValid: timestampValid)
    }

    mutating func reset(originHostTimeNs: UInt64, timestampValid: Bool) {
        self.originHostTimeNs = originHostTimeNs
        self.timestampValid = timestampValid
        self.emittedFrames = 0
    }

    /// A change in timestamp provenance starts a new output epoch. In
    /// particular, valid -> invalid must not keep extrapolating an old trusted
    /// host clock and marking those fallback timestamps as authoritative.
    func timestampValidityChanged(to timestampValid: Bool) -> Bool {
        originHostTimeNs != nil && self.timestampValid != timestampValid
    }

    func nextOutputHostTimeNs(sampleRate: UInt64) -> UInt64? {
        guard let originHostTimeNs, sampleRate > 0 else { return nil }
        let wholeSeconds = emittedFrames / sampleRate
        let remainderFrames = emittedFrames % sampleRate
        let offsetNs = wholeSeconds &* 1_000_000_000
            &+ (remainderFrames &* 1_000_000_000 / sampleRate)
        return originHostTimeNs &+ offsetNs
    }

    mutating func didEmit(frameCount: Int) {
        guard frameCount > 0 else { return }
        emittedFrames &+= UInt64(frameCount)
    }
}

/// Generation token used to reject conversion jobs queued by a prior capture.
/// Zero is never returned as a live token.
struct CaptureGenerationGate {
    private(set) var generation: UInt64 = 0
    private(set) var active = false

    mutating func begin() -> UInt64 {
        generation &+= 1
        if generation == 0 {
            generation = 1
        }
        active = true
        return generation
    }

    mutating func begin(generation candidate: UInt64) -> UInt64 {
        precondition(candidate != 0)
        generation = candidate
        active = true
        return candidate
    }

    mutating func invalidate() {
        active = false
        generation &+= 1
        if generation == 0 {
            generation = 1
        }
    }

    func accepts(_ candidate: UInt64) -> Bool {
        active && candidate == generation
    }
}

/// Serial lifecycle state for the native capture graph. The manager mutates
/// this value only on its dedicated lifecycle queue; the value type is kept
/// independent of Core Audio so transition and stale-token behaviour can be
/// exercised without TCC or audio hardware.
struct CaptureLifecycleStateMachine {
    enum Phase: Equatable {
        case idle
        case starting(UInt64)
        case running(UInt64)
        case stopping(UInt64)
    }

    private(set) var phase: Phase = .idle
    private(set) var generation: UInt64 = 0

    mutating func beginStart() -> UInt64? {
        guard phase == .idle else { return nil }
        generation &+= 1
        if generation == 0 { generation = 1 }
        phase = .starting(generation)
        return generation
    }

    mutating func markRunning(_ candidate: UInt64) -> Bool {
        guard phase == .starting(candidate) else { return false }
        phase = .running(candidate)
        return true
    }

    mutating func beginStop(_ candidate: UInt64) -> Bool {
        switch phase {
        case .starting(candidate), .running(candidate):
            phase = .stopping(candidate)
            return true
        default:
            return false
        }
    }

    mutating func finishStop(_ candidate: UInt64) -> Bool {
        guard phase == .stopping(candidate) else { return false }
        phase = .idle
        return true
    }

    func acceptsWork(_ candidate: UInt64) -> Bool {
        phase == .starting(candidate) || phase == .running(candidate)
    }

    var activeGeneration: UInt64? {
        switch phase {
        case .starting(let generation), .running(let generation):
            return generation
        case .idle, .stopping:
            return nil
        }
    }

    var runningGeneration: UInt64? {
        guard case .running(let generation) = phase else { return nil }
        return generation
    }
}

/// A mic route generation is meaningful only inside its owning capture
/// generation. This prevents an orphaned tap, watchdog, debounce, or retry from
/// a retired capture from being mistaken for work belonging to a replacement.
struct MicGenerationGate {
    private(set) var captureGeneration: UInt64 = 0
    private(set) var generation: UInt64 = 0
    private(set) var active = false

    mutating func begin(captureGeneration: UInt64) -> UInt64 {
        generation &+= 1
        if generation == 0 { generation = 1 }
        self.captureGeneration = captureGeneration
        active = true
        return generation
    }

    mutating func invalidate() {
        active = false
        captureGeneration = 0
        generation &+= 1
        if generation == 0 { generation = 1 }
    }

    func accepts(captureGeneration: UInt64, micGeneration: UInt64) -> Bool {
        active
            && self.captureGeneration == captureGeneration
            && generation == micGeneration
    }

    func matchesGeneration(_ candidate: UInt64) -> Bool {
        generation == candidate
    }
}

enum MicTapAdmission: Equatable {
    case stale
    case unusable
    case accepted(UInt64)
}

enum MicTapWatchdogState: Equatable {
    case neverDeliveredUsableAudio
    case awaitingFirstConverterOutput
    case converterNeverDeliveredUsableAudio
    case healthy
    case stopped
    case converterStopped
}

/// A callback proves mic liveness only when it contains an addressable,
/// positive-length PCM buffer. Sample energy is deliberately irrelevant:
/// all-zero PCM is a healthy muted microphone and must not trigger rebuilds.
struct MicTapLiveness {
    var tapCount: UInt64 = 0
    var firstTapTime: DispatchTime?
    var lastTapTime: DispatchTime = .now()
    var outputCount: UInt64 = 0
    var lastOutputTime: DispatchTime = .now()
    var gate = MicGenerationGate()
    private(set) var acceptingCallbacks = false

    mutating func begin(captureGeneration: UInt64, now: DispatchTime = .now()) -> UInt64 {
        let generation = gate.begin(captureGeneration: captureGeneration)
        tapCount = 0
        firstTapTime = nil
        lastTapTime = now
        outputCount = 0
        lastOutputTime = now
        acceptingCallbacks = true
        return generation
    }

    mutating func admitTap(
        captureGeneration: UInt64,
        micGeneration: UInt64,
        hasFloatChannelData: Bool,
        frameCount: Int,
        now: DispatchTime = .now()
    ) -> MicTapAdmission {
        guard acceptingCallbacks,
              gate.accepts(
            captureGeneration: captureGeneration,
            micGeneration: micGeneration
        ) else { return .stale }
        guard hasFloatChannelData, frameCount > 0 else { return .unusable }
        if tapCount == 0 {
            firstTapTime = now
        }
        tapCount &+= 1
        lastTapTime = now
        return .accepted(tapCount)
    }

    /// A positive-length converter output proves the complete mic path is
    /// alive. Sample energy is deliberately not inspected: valid all-zero PCM
    /// is the hardware/software mute contract and must remain healthy.
    mutating func admitOutput(
        captureGeneration: UInt64,
        micGeneration: UInt64,
        frameCount: Int,
        now: DispatchTime = .now()
    ) -> MicTapAdmission {
        guard gate.accepts(
            captureGeneration: captureGeneration,
            micGeneration: micGeneration
        ) else { return .stale }
        guard frameCount > 0 else { return .unusable }
        outputCount &+= 1
        lastOutputTime = now
        return .accepted(outputCount)
    }

    func watchdogState(now: DispatchTime, silenceThresholdNanoseconds: UInt64) -> MicTapWatchdogState {
        guard tapCount > 0 else { return .neverDeliveredUsableAudio }
        let tapSilentNanoseconds = now.uptimeNanoseconds &- lastTapTime.uptimeNanoseconds
        guard tapSilentNanoseconds < silenceThresholdNanoseconds else { return .stopped }
        if outputCount == 0 {
            guard let firstTapTime else { return .neverDeliveredUsableAudio }
            let converterStartupNanoseconds =
                now.uptimeNanoseconds &- firstTapTime.uptimeNanoseconds
            return converterStartupNanoseconds >= silenceThresholdNanoseconds
                ? .converterNeverDeliveredUsableAudio
                : .awaitingFirstConverterOutput
        }
        let outputSilentNanoseconds = now.uptimeNanoseconds &- lastOutputTime.uptimeNanoseconds
        return outputSilentNanoseconds >= silenceThresholdNanoseconds
            ? .converterStopped
            : .healthy
    }

    mutating func invalidate(now: DispatchTime = .now()) {
        acceptingCallbacks = false
        gate.invalidate()
        tapCount = 0
        firstTapTime = nil
        lastTapTime = now
        outputCount = 0
        lastOutputTime = now
    }

    mutating func closeCallbackAdmission() {
        acceptingCallbacks = false
    }
}

enum SystemTapWatchdogState: Equatable {
    case awaitingFirstUsableAudio
    case awaitingFirstDeliveredOutput
    case neverDeliveredUsableAudio
    case outputNeverDeliveredUsableAudio
    case healthy
    case stopped
    case outputStopped
}

/// Energy-agnostic liveness for the required Core Audio process tap. This is
/// updated in the existing system-generation lock acquisition made by the IO
/// proc, so the real-time thread takes no additional lock.
struct SystemTapLiveness {
    private(set) var startedAt: DispatchTime = .now()
    private(set) var callbackCount: UInt64 = 0
    private(set) var firstCallbackTime: DispatchTime?
    private(set) var lastCallbackTime: DispatchTime = .now()
    private(set) var outputCount: UInt64 = 0
    private(set) var lastOutputTime: DispatchTime = .now()

    mutating func begin(now: DispatchTime = .now()) {
        startedAt = now
        callbackCount = 0
        firstCallbackTime = nil
        lastCallbackTime = now
        outputCount = 0
        lastOutputTime = now
    }

    mutating func admitUsableCallback(now: DispatchTime = .now()) {
        if callbackCount == 0 {
            firstCallbackTime = now
        }
        callbackCount &+= 1
        lastCallbackTime = now
    }

    /// Count only positive-length PCM that was delivered to the current
    /// callback. Energy is irrelevant, so an all-zero mute buffer is healthy.
    mutating func admitDeliveredOutput(
        frameCount: Int,
        now: DispatchTime = .now()
    ) -> Bool {
        guard frameCount > 0 else { return false }
        outputCount &+= 1
        lastOutputTime = now
        return true
    }

    func watchdogState(
        now: DispatchTime,
        initialGraceNanoseconds: UInt64,
        silenceThresholdNanoseconds: UInt64
    ) -> SystemTapWatchdogState {
        if callbackCount == 0 {
            let elapsed = now.uptimeNanoseconds &- startedAt.uptimeNanoseconds
            return elapsed >= initialGraceNanoseconds
                ? .neverDeliveredUsableAudio
                : .awaitingFirstUsableAudio
        }
        let inputSilentNanoseconds = now.uptimeNanoseconds &- lastCallbackTime.uptimeNanoseconds
        guard inputSilentNanoseconds < silenceThresholdNanoseconds else {
            return .stopped
        }
        if outputCount == 0 {
            guard let firstCallbackTime else { return .neverDeliveredUsableAudio }
            let converterStartupNanoseconds =
                now.uptimeNanoseconds &- firstCallbackTime.uptimeNanoseconds
            return converterStartupNanoseconds >= silenceThresholdNanoseconds
                ? .outputNeverDeliveredUsableAudio
                : .awaitingFirstDeliveredOutput
        }
        let outputSilentNanoseconds = now.uptimeNanoseconds &- lastOutputTime.uptimeNanoseconds
        return outputSilentNanoseconds >= silenceThresholdNanoseconds
            ? .outputStopped
            : .healthy
    }
}

enum ConversionLane {
    case system
    case mic
}

/// Per-generation signal written only when queue admission drops PCM. The next
/// accepted job snapshots this epoch and the serial converter consumes the
/// change as an unconditional discontinuity, even when source timestamps are
/// unavailable or the missing callback represented less than 50 ms.
final class ConversionDropSignal: @unchecked Sendable {
    private let storage = UnsafeMutablePointer<Int64>.allocate(capacity: 1)

    init() {
        storage.initialize(to: 0)
    }

    deinit {
        storage.deinitialize(count: 1)
        storage.deallocate()
    }

    func recordDrop() {
        _ = OSAtomicIncrement64Barrier(storage)
    }

    var epoch: UInt64 {
        UInt64(bitPattern: OSAtomicAdd64Barrier(0, storage))
    }
}

struct ConversionDropEpochTracker {
    private(set) var consumedEpoch: UInt64 = 0

    mutating func consume(_ epoch: UInt64) -> Bool {
        // Callback submission can race across native producer threads. Never
        // let a late job carrying an older snapshot roll this tracker backward
        // and manufacture a second discontinuity for the same admission drop.
        guard epoch > consumedEpoch else { return false }
        consumedEpoch = epoch
        return true
    }
}

/// Strict, process-local admission bound for conversion jobs. The deprecated
/// OSAtomic primitives remain available on the app's macOS 14.2 deployment
/// target and operate on separately allocated storage, avoiding Swift's dynamic
/// exclusivity checks while callbacks race. `tryAdmit` never waits.
final class BoundedConversionWorkAdmission: @unchecked Sendable {
    private let limit: Int64
    private let inFlight = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
    private let dropped = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
    private let systemCallbacks = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
    private let micCallbacks = UnsafeMutablePointer<Int64>.allocate(capacity: 1)

    init(limit: Int64) {
        precondition(limit > 0)
        self.limit = limit
        inFlight.initialize(to: 0)
        dropped.initialize(to: 0)
        systemCallbacks.initialize(to: 0)
        micCallbacks.initialize(to: 0)
    }

    deinit {
        inFlight.deinitialize(count: 1)
        dropped.deinitialize(count: 1)
        systemCallbacks.deinitialize(count: 1)
        micCallbacks.deinitialize(count: 1)
        inFlight.deallocate()
        dropped.deallocate()
        systemCallbacks.deallocate()
        micCallbacks.deallocate()
    }

    /// Register callback ownership while the source generation lock still has
    /// callback admission open. Stop closes that admission under the same lock,
    /// then waits on this count, covering the pre-copy/pre-enqueue window that a
    /// dispatch-queue barrier alone cannot observe.
    func beginCallback(_ lane: ConversionLane) {
        _ = OSAtomicIncrement64Barrier(callbackStorage(for: lane))
    }

    func tryAdmit() -> Bool {
        let admittedCount = OSAtomicIncrement64Barrier(inFlight)
        guard admittedCount <= limit else {
            _ = OSAtomicDecrement64Barrier(inFlight)
            _ = OSAtomicIncrement64Barrier(dropped)
            return false
        }
        return true
    }

    func completeAcceptedCallback(_ lane: ConversionLane) {
        let remaining = OSAtomicDecrement64Barrier(inFlight)
        if remaining < 0 {
            // Defensive repair; every admitted closure owns exactly one defer.
            _ = OSAtomicIncrement64Barrier(inFlight)
        }
        completeCallback(lane)
    }

    func completeRejectedCallback(_ lane: ConversionLane) {
        completeCallback(lane)
    }

    var inFlightCount: UInt64 {
        UInt64(max(0, OSAtomicAdd64Barrier(0, inFlight)))
    }

    var droppedCount: UInt64 {
        UInt64(max(0, OSAtomicAdd64Barrier(0, dropped)))
    }

    func outstandingCallbackCount(_ lane: ConversionLane) -> UInt64 {
        UInt64(max(0, OSAtomicAdd64Barrier(0, callbackStorage(for: lane))))
    }

    /// Wait only from the lifecycle queue, never from `processingQueue`. Jobs
    /// complete on the latter, so this bounded poll cannot form a queue cycle.
    func waitForCallbacks(
        system: Bool,
        mic: Bool,
        timeoutNanoseconds: UInt64
    ) -> Bool {
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = started &+ timeoutNanoseconds
        while true {
            let systemDrained = !system || outstandingCallbackCount(.system) == 0
            let micDrained = !mic || outstandingCallbackCount(.mic) == 0
            if systemDrained && micDrained { return true }
            if DispatchTime.now().uptimeNanoseconds >= deadline { return false }
            usleep(250)
        }
    }

    func resetDroppedCount() {
        while true {
            let current = OSAtomicAdd64Barrier(0, dropped)
            if OSAtomicCompareAndSwap64Barrier(current, 0, dropped) {
                return
            }
        }
    }
    private func callbackStorage(for lane: ConversionLane) -> UnsafeMutablePointer<Int64> {
        switch lane {
        case .system: return systemCallbacks
        case .mic: return micCallbacks
        }
    }

    private func completeCallback(_ lane: ConversionLane) {
        let storage = callbackStorage(for: lane)
        let remaining = OSAtomicDecrement64Barrier(storage)
        if remaining < 0 {
            _ = OSAtomicIncrement64Barrier(storage)
        }
    }
}

/// Processing-queue-confined policy for converter failures. Recovery is armed
/// once for a route generation; constructing the replacement conversion state
/// grants the rebuilt route a fresh budget.
struct ConversionOutputFailureTracker {
    private(set) var consecutiveFailures: UInt8 = 0
    private(set) var recoveryScheduled = false

    mutating func recordFailure(threshold: UInt8) -> Bool {
        precondition(threshold > 0)
        if consecutiveFailures < UInt8.max {
            consecutiveFailures += 1
        }
        guard consecutiveFailures >= threshold, !recoveryScheduled else {
            return false
        }
        recoveryScheduled = true
        return true
    }

    mutating func recordSuccess() {
        consecutiveFailures = 0
    }
}

enum ConversionOutputAttemptResult: String, Equatable {
    case success
    case converterError = "converter error"
    case emptyOutput = "empty converter output"
    case pipelineFailure = "conversion pipeline failure"
}

/// Processing-queue-confined continuity handoff between conversion attempts.
/// Any accepted input that fails to produce delivered PCM leaves a loss marker.
/// The next attempt consumes that marker before conversion, resets its converter
/// and output clock to the new input boundary, and marks the first recovered
/// chunk discontinuous instead of compressing the lost input out of time.
struct ConversionOutputContinuityTracker {
    private(set) var pendingLoss: ConversionOutputAttemptResult?

    mutating func beginAttempt() -> ConversionOutputAttemptResult? {
        defer { pendingLoss = nil }
        return pendingLoss
    }

    mutating func finishAttempt(_ result: ConversionOutputAttemptResult) {
        guard result != .success else { return }
        pendingLoss = result
    }
}

/// Content-free counters sampled by the caller for per-capture audio-health
/// diagnostics. All access is protected by `captureIntegrity`.
fileprivate struct NativeCaptureIntegrityCounters {
    var staleWorkRejected: UInt64 = 0
    var conversionQueueDrops: UInt64 = 0
    var converterEmptyIncidents: UInt64 = 0
    var routeRebuilds: UInt64 = 0
    var watchdogRecoveries: UInt64 = 0
    var currentMicEngines: UInt64 = 0
    var maxSimultaneousMicEngines: UInt64 = 0
}

/// Streaming system converter state. A fresh instance is created for every
/// capture generation and all mutable fields are confined to `processingQueue`.
private final class SystemConversionState: @unchecked Sendable {
    let converter: AVAudioConverter
    let inputFormat: AVAudioFormat
    let hardwareSampleRateHz: UInt32
    let formatGeneration: UInt32
    let captureGeneration: UInt64
    let audioCallback: AudioDataCallback?
    let timestampedCallback: TimestampedAudioDataCallback?
    let errorCallback: ErrorCallback
    let splitCaptureEnabled: Bool
    let admissionDropSignal = ConversionDropSignal()

    var sequence: UInt64 = 0
    var outputTimeline = OutputFrameTimeline()
    var discontinuityPending = true
    var lastInputHostTimeNs: UInt64?
    var lastInputFrameCount: AVAudioFrameCount = 0
    var consecutiveEmptyOutputs: UInt8 = 0
    var emptyOutputReported = false
    var admissionDropTracker = ConversionDropEpochTracker()
    var outputContinuityTracker = ConversionOutputContinuityTracker()

    init(
        converter: AVAudioConverter,
        inputFormat: AVAudioFormat,
        hardwareSampleRateHz: UInt32,
        formatGeneration: UInt32,
        captureGeneration: UInt64,
        audioCallback: AudioDataCallback?,
        timestampedCallback: TimestampedAudioDataCallback?,
        errorCallback: @escaping ErrorCallback,
        splitCaptureEnabled: Bool
    ) {
        self.converter = converter
        self.inputFormat = inputFormat
        self.hardwareSampleRateHz = hardwareSampleRateHz
        self.formatGeneration = formatGeneration
        self.captureGeneration = captureGeneration
        self.audioCallback = audioCallback
        self.timestampedCallback = timestampedCallback
        self.errorCallback = errorCallback
        self.splitCaptureEnabled = splitCaptureEnabled
    }
}

/// Core Audio owns the pointed-to storage for the duration of the synchronous
/// callback below. The lock closure is `@Sendable` in Swift 6, so carry the
/// pointer through an explicitly unchecked wrapper instead of weakening the
/// generation check around callback delivery.
private struct SendableInt16Pointer: @unchecked Sendable {
    let value: UnsafeMutablePointer<Int16>
}

/// Streaming microphone converter state. A fresh instance is created for every
/// input-route generation and is then confined to `processingQueue`.
private final class MicConversionState: @unchecked Sendable {
    let converter: AVAudioConverter
    let inputFormat: AVAudioFormat
    let hardwareSampleRateHz: UInt32
    let formatGeneration: UInt32
    let captureGeneration: UInt64
    let micGeneration: UInt64
    let micCallback: MicDataCallback?
    let timestampedMicCallback: TimestampedAudioDataCallback?
    let errorCallback: ErrorCallback
    let admissionDropSignal = ConversionDropSignal()

    var sequence: UInt64 = 0
    var outputTimeline = OutputFrameTimeline()
    var discontinuityPending = true
    var lastInputHostTimeNs: UInt64?
    var lastInputFrameCount: AVAudioFrameCount = 0
    var outputFailureTracker = ConversionOutputFailureTracker()
    var emptyOutputReported = false
    var admissionDropTracker = ConversionDropEpochTracker()
    var outputContinuityTracker = ConversionOutputContinuityTracker()

    init(
        converter: AVAudioConverter,
        inputFormat: AVAudioFormat,
        hardwareSampleRateHz: UInt32,
        formatGeneration: UInt32,
        captureGeneration: UInt64,
        micGeneration: UInt64,
        micCallback: MicDataCallback?,
        timestampedMicCallback: TimestampedAudioDataCallback?,
        errorCallback: @escaping ErrorCallback
    ) {
        self.converter = converter
        self.inputFormat = inputFormat
        self.hardwareSampleRateHz = hardwareSampleRateHz
        self.formatGeneration = formatGeneration
        self.captureGeneration = captureGeneration
        self.micGeneration = micGeneration
        self.micCallback = micCallback
        self.timestampedMicCallback = timestampedMicCallback
        self.errorCallback = errorCallback
    }
}

private struct SystemCaptureLifecycle {
    var gate = CaptureGenerationGate()
    var conversionState: SystemConversionState?
    var tapLiveness = SystemTapLiveness()
    var acceptingCallbacks = false
}

// MARK: - Audio Capture Manager

/// Manages Core Audio Tap capture and delivers PCM data via callback.
final class AudioCaptureManager: NSObject, @unchecked Sendable {
    static let shared = AudioCaptureManager()

    /// Sole owner of Core Audio/AVAudioEngine graph mutation. C exports enter
    /// synchronously; notifications, watchdogs, and retries enqueue work with a
    /// capture token and revalidate it on this queue before touching the graph.
    private let lifecycleQueue = DispatchQueue(
        label: "com.halfwoods.earshot.audio.lifecycle",
        qos: .userInitiated
    )
    private let lifecycleQueueKey = DispatchSpecificKey<UInt8>()
    private var captureLifecycle = CaptureLifecycleStateMachine()

    // Core Audio Tap state
    private var tapObjectID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?

    // Callbacks
    private var audioCallback: AudioDataCallback?
    /// Versioned system callback used by timestamped split capture.
    private var timestampedSystemCallback: TimestampedAudioDataCallback?
    private var errorCallback: ErrorCallback?
    /// Mic callback for split-stream mode. When non-nil, mic samples bypass the
    /// mixing path and are delivered directly to this callback, leaving
    /// audioCallback to receive system-only audio. Used to keep the speaker
    /// channels apart for transcription.
    private var micCallback: MicDataCallback?
    /// Versioned mic callback used by timestamped split capture.
    private var timestampedMicCallback: TimestampedAudioDataCallback?

    /// Atomically scopes IO-proc jobs to one capture generation. Conversion
    /// state is immutable outside `processingQueue`; the lock protects only
    /// generation admission and the current-state pointer.
    private let systemCaptureLifecycle = OSAllocatedUnfairLock<SystemCaptureLifecycle>(
        initialState: SystemCaptureLifecycle()
    )
    private let captureIntegrity = OSAllocatedUnfairLock<NativeCaptureIntegrityCounters>(
        initialState: NativeCaptureIntegrityCounters()
    )

    /// Power assertion ID for preventing idle sleep during capture.
    private var powerAssertionID: IOPMAssertionID = 0
    private var sleepPrevented = false

    private var sleepWakeCallback: SleepWakeCallback?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    /// Thread-safe capturing flag protected by NSLock.
    private let _captureLock = NSLock()
    private var _isCapturing = false

    private var isCapturing: Bool {
        get {
            _captureLock.lock()
            defer { _captureLock.unlock() }
            return _isCapturing
        }
        set {
            _captureLock.lock()
            _isCapturing = newValue
            _captureLock.unlock()
        }
    }

    private let outputFormat: AVAudioFormat

    /// Processing queue for format conversion (off the real-time audio thread)
    fileprivate let processingQueue = DispatchQueue(label: "com.halfwoods.earshot.audio.processing", qos: .userInteractive)
    /// Shared admission bound for mic and system jobs entering processingQueue.
    /// A single bound also caps the maximum work ahead of either teardown
    /// barrier when both producers are active.
    fileprivate let conversionWorkAdmission = BoundedConversionWorkAdmission(
        limit: kMaxInFlightConversionJobs
    )

    /// Required Core Audio process-tap liveness. Unlike the mic watchdog, this
    /// failure is session-fatal because every backend needs the system lane.
    private var systemWatchdogTimer: DispatchSourceTimer?
    /// Fatal ticks observed back to back for the armed generation. Reset by any
    /// non-fatal tick so the threshold means "still dead one poll later", not
    /// "dead twice at some point". Lifecycle-queue confined.
    private var systemWatchdogFatalTicks: Int = 0

    // Mic capture state
    private var micEngine: AVAudioEngine?
    /// Observer for AVAudioEngineConfigurationChange. A hardware route change
    /// mid-call (e.g. AirPods connect/disconnect, default input device switch)
    /// makes AVAudioEngine reconfigure its graph and orphan the installed tap —
    /// the engine keeps running but stops delivering buffers. We observe the
    /// notification and rebuild the tap on the new route. Registered once per
    /// session (installConfigChangeObserver) and removed in stopCapture, so it
    /// survives mic rebuilds and can revive a mic that failed to restart.
    private var micConfigChangeObserver: NSObjectProtocol?
    /// Pending trailing-edge debounced rebuild scheduled by the config-change
    /// observer. Coalesces the OS's burst of route-settling notifications into a
    /// single rebuild. Confined to the lifecycle queue; cancelled in stopMic.
    ///
    private var micConfigChangeDebounce: DispatchWorkItem?
    /// Delayed watchdog retry after an engine failed to start. Stored so stop
    /// and route replacement can cancel it instead of leaving an untracked
    /// closure to race a later capture.
    private var micRecoveryRetry: DispatchWorkItem?
    /// Timestamp of the last mic engine we started ourselves. Used to ignore the
    /// AVAudioEngineConfigurationChange that our own startMic (setDeviceID/start)
    /// can emit, so observing all engines (object: nil) does not self-loop.
    /// Lifecycle-queue confined. nil until the first start.
    private var lastSelfRebuildTime: DispatchTime?
    /// Consecutive watchdog-driven rebuild attempts for the current failure
    /// incident. Reset to 0 at session start (startCapture), on a healthy tap
    /// (noteMicHealthy), and on a genuine route change
    /// (performMicRebuildAfterRouteChange). Lifecycle-queue confined for
    /// recovery reads/writes, so no lock is needed.
    private var micRecoveryAttempts: Int = 0
    /// Gain multiplier applied to mic samples before mixing (0.0–1.0).
    var micGain: Float = 1.0
    /// Whether mic capture is active (can be false if mic unavailable mid-session).
    private var micActive = false

    /// True for either legacy or timestamped split capture. In split mode the
    /// system callback must remain pristine; mic samples are never mixed into it.
    private var splitCaptureEnabled: Bool {
        micCallback != nil || timestampedMicCallback != nil
    }

    /// Buffered mic samples awaiting mixing into system audio.
    /// Accessed only on processingQueue (serial) — no lock needed.
    private var micSampleBuffer: [Int16] = []
    /// Maximum mic buffer size (1 second at 16kHz) to prevent unbounded growth.
    private let maxMicBufferSamples = 16000

    /// Liveness state shared between the AVAudioEngine tap callback (audio
    /// render thread) and the startMic watchdog (lifecycle queue). `generation`
    /// increments on every startMic so an orphaned watchdog from a prior
    /// startMic call bails out instead of reporting against stale state.
    private let micTapLiveness = OSAllocatedUnfairLock<MicTapLiveness>(
        initialState: MicTapLiveness()
    )

    /// Recurring watchdog for the AVAudioEngine mic tap. Fires once at
    /// kMicWatchdogInitialDelaySeconds, then every kMicWatchdogIntervalSeconds.
    /// Cancels itself on first reported failure or on generation mismatch
    /// (i.e. when it belongs to a startMic call that has since been replaced).
    /// Always cancelled in stopMic.
    private var micWatchdogTimer: DispatchSourceTimer?

    override init() {
        // Output format: 16kHz, mono, Int16
        self.outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: kTargetSampleRate,
            channels: AVAudioChannelCount(kTargetChannels),
            interleaved: true
        )!
        super.init()
        lifecycleQueue.setSpecific(key: lifecycleQueueKey, value: 1)
    }

    private func lifecycleSync<T>(_ operation: () -> T) -> T {
        if DispatchQueue.getSpecific(key: lifecycleQueueKey) != nil {
            return operation()
        }
        return lifecycleQueue.sync(execute: operation)
    }

    private func assertOnLifecycleQueue() {
        dispatchPrecondition(condition: .onQueue(lifecycleQueue))
    }

    private func recordStaleWorkRejected() {
        captureIntegrity.withLock { counters in
            counters.staleWorkRejected &+= 1
        }
    }

    private func resetCaptureIntegrity() {
        captureIntegrity.withLock { counters in
            counters = NativeCaptureIntegrityCounters()
        }
        conversionWorkAdmission.resetDroppedCount()
    }

    fileprivate func captureIntegritySnapshot() -> NativeCaptureIntegrityCounters {
        var snapshot = captureIntegrity.withLock { $0 }
        snapshot.conversionQueueDrops = conversionWorkAdmission.droppedCount
        return snapshot
    }

    // MARK: - Start Capture

    /// Start capturing system audio via Core Audio Tap.
    /// Synchronous — all Core Audio calls are blocking.
    /// Returns 0 on success, positive OSStatus on tap creation failure, -1 on other failure.
    ///
    /// When neither mic callback is supplied (legacy single-stream path), mic
    /// samples are mixed into system audio and delivered through `callback`.
    /// Supplying either mic callback enables split mode and leaves the system
    /// stream pristine. The v2 callbacks additionally carry timestamps and
    /// source-format metadata.
    func startCapture(
        callback: AudioDataCallback? = nil,
        timestampedSystemCb: TimestampedAudioDataCallback? = nil,
        errorCb: @escaping ErrorCallback,
        micCb: MicDataCallback? = nil,
        timestampedMicCb: TimestampedAudioDataCallback? = nil
    ) -> Int32 {
        lifecycleSync {
            startCaptureLocked(
                callback: callback,
                timestampedSystemCb: timestampedSystemCb,
                errorCb: errorCb,
                micCb: micCb,
                timestampedMicCb: timestampedMicCb
            )
        }
    }

    private func startCaptureLocked(
        callback: AudioDataCallback? = nil,
        timestampedSystemCb: TimestampedAudioDataCallback? = nil,
        errorCb: @escaping ErrorCallback,
        micCb: MicDataCallback? = nil,
        timestampedMicCb: TimestampedAudioDataCallback? = nil
    ) -> Int32 {
        assertOnLifecycleQueue()
        guard callback != nil || timestampedSystemCb != nil else { return -1 }
        guard let captureGeneration = captureLifecycle.beginStart() else { return -1 }
        resetCaptureIntegrity()

        self.audioCallback = callback
        self.timestampedSystemCallback = timestampedSystemCb
        self.errorCallback = errorCb
        self.micCallback = micCb
        self.timestampedMicCallback = timestampedMicCb
        self.micRecoveryAttempts = 0
        systemCaptureLifecycle.withLock { lifecycle in
            _ = lifecycle.gate.begin(generation: captureGeneration)
            lifecycle.conversionState = nil
            lifecycle.acceptingCallbacks = false
        }
        var systemFormatGeneration = UInt32(truncatingIfNeeded: captureGeneration)
        // Reserve zero as "metadata unavailable" for defensive consumers.
        if systemFormatGeneration == 0 {
            systemFormatGeneration = 1
        }

        // 1. Create tap — captures all system audio except our own process
        var excludeList: [AudioObjectID] = []
        if let selfObjectID = processObjectID(for: ProcessInfo.processInfo.processIdentifier) {
            excludeList.append(selfObjectID)
            NSLog("[AudioCapture] Excluding self (Process Object ID: %d, PID: %d)",
                  selfObjectID, ProcessInfo.processInfo.processIdentifier)
        } else {
            NSLog("[AudioCapture] Self not registered with Core Audio, no exclusion needed")
        }

        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludeList)

        var status = AudioHardwareCreateProcessTap(tapDesc, &tapObjectID)
        guard status == noErr && tapObjectID != kAudioObjectUnknown else {
            NSLog("[AudioCapture] Failed to create process tap: OSStatus \(status)")
            reportError("Failed to create audio tap (status \(status))")
            cleanupLocked()
            return status
        }
        NSLog("[AudioCapture] Process tap created: \(tapObjectID)")

        // 2. Get the tap UID (taps use kAudioTapPropertyUID, not kAudioDevicePropertyDeviceUID)
        guard let tapUID = getTapUID(tapObjectID) else {
            NSLog("[AudioCapture] Failed to get tap UID")
            reportError("Failed to get tap UID")
            cleanupLocked()
            return -1
        }
        guard !tapUID.isEmpty else {
            NSLog("[AudioCapture] Tap UID is empty for tap object %d", tapObjectID)
            reportError("Invalid tap UID — empty string")
            cleanupLocked()
            return -1
        }
        NSLog("[AudioCapture] Tap UID: \(tapUID)")

        // 3. Create private aggregate device with the tap in its tap list.
        //    Taps go in kAudioAggregateDeviceTapListKey (not SubDeviceList).
        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Earshot Audio Tap",
            kAudioAggregateDeviceUIDKey: "com.halfwoods.earshot.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: tapUID],
            ],
            kAudioAggregateDeviceIsPrivateKey: true,
        ]

        status = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &aggregateDeviceID)
        guard status == noErr && aggregateDeviceID != kAudioObjectUnknown else {
            NSLog("[AudioCapture] Failed to create aggregate device: OSStatus \(status)")
            reportError("Failed to create aggregate device (status \(status))")
            cleanupLocked()
            return -1
        }
        NSLog("[AudioCapture] Aggregate device created: \(aggregateDeviceID)")

        // Log aggregate sub-device list for debugging device routing issues
        logAggregateSubDevices(aggregateDeviceID)

        // 4. Query the device's input stream format for the converter
        guard let streamFormat = getInputStreamFormat(aggregateDeviceID) else {
            NSLog("[AudioCapture] Failed to get input stream format")
            reportError("Failed to get audio stream format")
            cleanupLocked()
            return -1
        }
        guard let systemConverter = AVAudioConverter(
            from: streamFormat,
            to: outputFormat
        ) else {
            NSLog("[AudioCapture] Failed to create system audio converter")
            reportError("Failed to create system audio converter")
            cleanupLocked()
            return -1
        }
        systemConverter.primeMethod = .none
        let systemHardwareSampleRateHz = UInt32(
            max(0, min(Double(UInt32.max), streamFormat.sampleRate.rounded()))
        )
        let systemState = SystemConversionState(
            converter: systemConverter,
            inputFormat: streamFormat,
            hardwareSampleRateHz: systemHardwareSampleRateHz,
            formatGeneration: systemFormatGeneration,
            captureGeneration: captureGeneration,
            audioCallback: callback,
            timestampedCallback: timestampedSystemCb,
            errorCallback: errorCb,
            splitCaptureEnabled: micCb != nil || timestampedMicCb != nil
        )
        NSLog("[AudioCapture] Input format: \(streamFormat)")

        // 5. Register IO Proc callback
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        status = AudioDeviceCreateIOProcID(aggregateDeviceID, audioIOProc, selfPtr, &ioProcID)
        guard status == noErr, ioProcID != nil else {
            NSLog("[AudioCapture] Failed to create IO proc: OSStatus \(status)")
            reportError("Failed to register audio callback (status \(status))")
            cleanupLocked()
            return -1
        }

        // Publish this generation before starting the device: Core Audio may
        // invoke the IO proc synchronously from AudioDeviceStart.
        systemCaptureLifecycle.withLock { lifecycle in
            guard lifecycle.gate.accepts(captureGeneration) else { return }
            // Start the watchdog clock immediately before AudioDeviceStart,
            // excluding tap/device construction time from the startup budget.
            lifecycle.tapLiveness.begin()
            lifecycle.conversionState = systemState
            lifecycle.acceptingCallbacks = true
        }

        // 6. Start audio delivery
        status = AudioDeviceStart(aggregateDeviceID, ioProcID)
        guard status == noErr else {
            NSLog("[AudioCapture] Failed to start device: OSStatus \(status)")
            reportError("Failed to start audio device (status \(status))")
            cleanupLocked()
            return -1
        }

        armSystemWatchdogLocked(captureGeneration: captureGeneration)
        isCapturing = true
        preventSleep()

        // Start mic capture when it is already authorized. A not-determined
        // microphone grant is deliberately deferred: the caller starts this permitted
        // system lane first, requests TCC behind its replay queue, then calls
        // `attachMicIfPermitted()` without restarting system capture.
        NSLog("[AudioCapture] Initiating startMic()...")
        if !startMicLocked(captureGeneration: captureGeneration) {
            let micAuth = AVCaptureDevice.authorizationStatus(for: .audio)
            if micAuth == .notDetermined {
                NSLog("[AudioCapture] Mic authorization pending — system capture remains active")
            } else {
                NSLog("[AudioCapture] WARNING: Mic capture failed to start — system audio only")
                reportError("Microphone capture failed to start — recording system audio only")
            }
        }

        // Install the route-change observer AFTER the initial startMic so it is
        // not live on .main while startMic runs on this (caller's) thread, and so the
        // initial engine's own setDeviceID/start emission is ignored (no observer
        // yet). A genuine route change before this point is caught by the watchdog
        // startMic just armed.
        installConfigChangeObserverLocked(captureGeneration: captureGeneration)

        guard captureLifecycle.markRunning(captureGeneration) else {
            NSLog("[AudioCapture] Capture lifecycle rejected running transition")
            cleanupLocked()
            return -1
        }

        NSLog("[AudioCapture] Capture started successfully")
        return 0
    }

    /// Attach the optional microphone after an in-flight TCC prompt succeeds.
    /// System capture remains on the same generation throughout, so the call's
    /// opening far-end audio never pays for or falls through the prompt wait.
    func attachMicIfPermitted() -> Bool {
        lifecycleSync { attachMicIfPermittedLocked() }
    }

    private func attachMicIfPermittedLocked() -> Bool {
        assertOnLifecycleQueue()
        guard let captureGeneration = captureLifecycle.runningGeneration else {
            NSLog("[AudioCapture] Deferred mic attach ignored: capture is no longer active")
            return false
        }
        if micActive { return true }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            NSLog("[AudioCapture] Deferred mic attach rejected: permission is not authorized")
            return false
        }
        let attached = startMicLocked(captureGeneration: captureGeneration)
        if attached {
            NSLog("[AudioCapture] Deferred mic attach completed")
        } else {
            NSLog("[AudioCapture] WARNING: deferred mic attach failed — system audio continues")
            reportError("Microphone capture failed to start after permission grant — recording system audio only")
        }
        return attached
    }

    // MARK: - Audio Processing (dispatched from IO Proc)

    /// Mix buffered mic samples into system audio in-place.
    /// Called on processingQueue. Sums system + mic sample-by-sample with clamping.
    private func mixMicSamples(into ptr: UnsafeMutablePointer<Int16>, count: Int) {
        let mixCount = min(count, micSampleBuffer.count)
        guard mixCount > 0 else { return }

        for i in 0..<mixCount {
            let mixed = Int32(ptr[i]) + Int32(micSampleBuffer[i])
            ptr[i] = Int16(clamping: mixed)
        }

        micSampleBuffer.removeFirst(mixCount)
    }

    /// Snapshot the currently admitted system conversion generation for an
    /// IO-proc job. The state object travels with the copied buffers, so a
    /// delayed job can never adopt a newer session's converter or callbacks.
    fileprivate func snapshotSystemConversionJob() -> (
        generation: UInt64,
        state: SystemConversionState
    )? {
        systemCaptureLifecycle.withLock { lifecycle in
            guard lifecycle.acceptingCallbacks,
                  lifecycle.gate.active,
                  let state = lifecycle.conversionState,
                  lifecycle.gate.accepts(state.captureGeneration) else {
                return nil
            }
            lifecycle.tapLiveness.admitUsableCallback()
            conversionWorkAdmission.beginCallback(.system)
            return (state.captureGeneration, state)
        }
    }

    /// Arm the backend-independent process-tap watchdog. A fatal tick reports
    /// through the existing callback and then synchronously stops this native
    /// generation on the lifecycle queue. the caller can subsequently call stop as
    /// usual; that second call observes an idle lifecycle and is a no-op.
    private func armSystemWatchdogLocked(captureGeneration: UInt64) {
        assertOnLifecycleQueue()
        systemWatchdogTimer?.cancel()
        systemWatchdogFatalTicks = 0

        let timer = DispatchSource.makeTimerSource(queue: lifecycleQueue)
        timer.schedule(
            deadline: .now() + kSystemWatchdogInitialDelaySeconds,
            repeating: kSystemWatchdogIntervalSeconds,
            leeway: .milliseconds(25)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.captureLifecycle.acceptsWork(captureGeneration) else {
                self.recordStaleWorkRejected()
                return
            }

            let state = self.systemCaptureLifecycle.withLock { lifecycle -> SystemTapWatchdogState? in
                guard lifecycle.gate.accepts(captureGeneration),
                      lifecycle.conversionState != nil else { return nil }
                return lifecycle.tapLiveness.watchdogState(
                    now: .now(),
                    initialGraceNanoseconds: UInt64(
                        kSystemWatchdogInitialDelaySeconds * 1_000_000_000
                    ),
                    silenceThresholdNanoseconds: UInt64(
                        kSystemSilenceThresholdSeconds * 1_000_000_000
                    )
                )
            }

            guard let state else {
                self.recordStaleWorkRejected()
                return
            }
            let failureReason: String?
            switch state {
            case .awaitingFirstUsableAudio, .awaitingFirstDeliveredOutput, .healthy:
                failureReason = nil
            case .neverDeliveredUsableAudio:
                failureReason = "process tap never delivered usable audio"
            case .outputNeverDeliveredUsableAudio:
                failureReason = "process tap produced no deliverable PCM"
            case .stopped:
                failureReason = "process tap callbacks stopped"
            case .outputStopped:
                failureReason = "process tap stopped producing deliverable PCM"
            }
            guard let failureReason else {
                self.systemWatchdogFatalTicks = 0
                return
            }

            self.systemWatchdogFatalTicks += 1
            guard self.systemWatchdogFatalTicks >= kSystemWatchdogFatalTickThreshold else {
                NSLog("[AudioCapture] WATCHDOG: system \(failureReason) — confirming on next tick")
                return
            }

            NSLog("[AudioCapture] WATCHDOG: system \(failureReason)")
            self.reportError("[system_capture_failed] \(failureReason)")
            // Do not leave the mic producer running while the caller's session
            // monitor observes the fatal callback and tears down its senders.
            self.stopCaptureLocked()
        }
        timer.resume()
        systemWatchdogTimer = timer
    }

    private func stopSystemWatchdogLocked() {
        assertOnLifecycleQueue()
        systemWatchdogTimer?.cancel()
        systemWatchdogTimer = nil
    }

    private func systemJobIsCurrent(
        generation: UInt64,
        state: SystemConversionState
    ) -> Bool {
        systemCaptureLifecycle.withLock { lifecycle in
            lifecycle.gate.accepts(generation)
                && lifecycle.conversionState === state
        }
    }

    @discardableResult
    private func reportSystemConversionFailureIfCurrent(
        _ message: String,
        generation: UInt64,
        state: SystemConversionState
    ) -> Bool {
        let reported = systemCaptureLifecycle.withLock { lifecycle -> Bool in
            guard lifecycle.gate.accepts(generation),
                  lifecycle.conversionState === state else { return false }
            message.withCString { state.errorCallback($0) }
            return true
        }
        if !reported { recordStaleWorkRejected() }
        return reported
    }

    @discardableResult
    private func reportMicConversionFailureIfCurrent(
        _ message: String,
        state: MicConversionState
    ) -> Bool {
        let reported = micTapLiveness.withLock { liveness -> Bool in
            guard liveness.gate.accepts(
                captureGeneration: state.captureGeneration,
                micGeneration: state.micGeneration
            ) else { return false }
            message.withCString { state.errorCallback($0) }
            return true
        }
        if !reported { recordStaleWorkRejected() }
        return reported
    }

    /// Called on processingQueue after the route-scoped failure tracker crosses
    /// its persistence threshold. The lifecycle hop is asynchronous so the
    /// serial conversion job can return before recovery stops the producer and
    /// drains that same queue. `attemptMicRecoveryLocked` revalidates both
    /// generations, making an already-replaced route a harmless stale no-op.
    private func scheduleMicRecoveryAfterPersistentConversionFailure(
        reason: String,
        state: MicConversionState
    ) {
        let captureGeneration = state.captureGeneration
        let micGeneration = state.micGeneration
        lifecycleQueue.async { [weak self] in
            self?.attemptMicRecoveryLocked(
                reason: reason,
                captureGeneration: captureGeneration,
                micGeneration: micGeneration
            )
        }
    }

    /// Update the input-clock side of the system conversion timeline. Converter
    /// output timing is advanced separately, only after frames are emitted.
    private func prepareSystemInputTimeline(
        state: SystemConversionState,
        firstInputSampleHostTimeNs: UInt64,
        timestampValid: Bool,
        inputFrameCount: AVAudioFrameCount,
        forceAdmissionDropDiscontinuity: Bool,
        priorOutputLoss: ConversionOutputAttemptResult?
    ) {
        var resetTimeline = forceAdmissionDropDiscontinuity || priorOutputLoss != nil
            || state.outputTimeline.timestampValidityChanged(to: timestampValid)
        if forceAdmissionDropDiscontinuity {
            NSLog(
                "[AudioCapture] System conversion admission drop forced timeline reset generation=%u",
                state.formatGeneration
            )
        }
        if let priorOutputLoss {
            NSLog(
                "[AudioCapture] System \(priorOutputLoss.rawValue) forced timeline reset generation=\(state.formatGeneration)"
            )
        }
        if timestampValid && !resetTimeline {
            if let lastHostTimeNs = state.lastInputHostTimeNs {
                let inputRate = state.inputFormat.sampleRate
                if inputRate > 0 {
                    let priorDurationNs = UInt64(
                        (Double(state.lastInputFrameCount) * 1_000_000_000.0 / inputRate)
                            .rounded()
                    )
                    let expectedHostTimeNs = lastHostTimeNs &+ priorDurationNs
                    let delta = firstInputSampleHostTimeNs >= expectedHostTimeNs
                        ? firstInputSampleHostTimeNs - expectedHostTimeNs
                        : expectedHostTimeNs - firstInputSampleHostTimeNs
                    if delta > kCaptureTimelineDiscontinuityNanoseconds {
                        resetTimeline = true
                        NSLog(
                            "[AudioCapture] System input timeline discontinuity: delta=%llu ns generation=%u",
                            delta,
                            state.formatGeneration
                        )
                    }
                }
            }
        }

        if resetTimeline {
            state.converter.reset()
            state.outputTimeline.reset(
                originHostTimeNs: firstInputSampleHostTimeNs,
                timestampValid: timestampValid
            )
            state.discontinuityPending = true
        } else {
            state.outputTimeline.startIfNeeded(
                originHostTimeNs: firstInputSampleHostTimeNs,
                timestampValid: timestampValid
            )
        }

        if timestampValid {
            state.lastInputHostTimeNs = firstInputSampleHostTimeNs
            state.lastInputFrameCount = inputFrameCount
        } else {
            state.lastInputHostTimeNs = nil
            state.lastInputFrameCount = 0
        }
    }

    /// Deliver one exact-16-kHz system chunk. Sequence assignment, timeline
    /// advancement, and callback delivery happen on `processingQueue`.
    private func deliverSystemSamples(
        _ samples: UnsafeMutablePointer<Int16>,
        count: Int,
        generation: UInt64,
        state: SystemConversionState
    ) {
        guard count > 0,
              let firstOutputSampleHostTimeNs = state.outputTimeline.nextOutputHostTimeNs(
                  sampleRate: UInt64(kTargetSampleRate)
              ) else { return }
        if !state.splitCaptureEnabled {
            mixMicSamples(into: samples, count: count)
        }

        let sequence = state.sequence
        var mutableFlags: UInt32 = state.outputTimeline.timestampValid
            ? kCaptureFlagTimestampValid
            : 0
        if state.discontinuityPending {
            mutableFlags |= kCaptureFlagDiscontinuity
        }
        let flags = mutableFlags
        let sendableSamples = SendableInt16Pointer(value: samples)

        let delivered = systemCaptureLifecycle.withLock { lifecycle -> Bool in
            guard lifecycle.gate.accepts(generation),
                  lifecycle.conversionState === state else {
                return false
            }
            if let callback = state.timestampedCallback {
                callback(
                    sendableSamples.value,
                    Int32(count),
                    firstOutputSampleHostTimeNs,
                    sequence,
                    state.formatGeneration,
                    state.hardwareSampleRateHz,
                    flags
                )
                _ = lifecycle.tapLiveness.admitDeliveredOutput(frameCount: count)
                return true
            }
            if let callback = state.audioCallback {
                callback(sendableSamples.value, Int32(count))
                _ = lifecycle.tapLiveness.admitDeliveredOutput(frameCount: count)
                return true
            }
            return false
        }
        if delivered {
            state.sequence &+= 1
            state.outputTimeline.didEmit(frameCount: count)
            state.discontinuityPending = false
        }
    }

    /// Process copied audio buffers on the processing queue.
    /// Converts to 16kHz mono Int16, mixes in buffered mic samples,
    /// and delivers via the callback.
    fileprivate func processAudioBuffers(
        _ buffers: [(UnsafeMutableRawPointer, Int)],
        firstSampleHostTimeNs: UInt64,
        timestampValid: Bool,
        admissionDropEpoch: UInt64,
        generation: UInt64,
        state: SystemConversionState
    ) {
        defer {
            for (ptr, _) in buffers { ptr.deallocate() }
        }

        guard systemJobIsCurrent(generation: generation, state: state) else {
            recordStaleWorkRejected()
            return
        }

        let inFormat = state.inputFormat
        let converter = state.converter
        let asbd = inFormat.streamDescription.pointee
        let bytesPerFrame = Int(asbd.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return }

        let firstBufferSize = buffers[0].1
        let inputFrameCount = AVAudioFrameCount(firstBufferSize / bytesPerFrame)
        guard inputFrameCount > 0 else { return }
        let forceAdmissionDropDiscontinuity = state.admissionDropTracker.consume(
            admissionDropEpoch
        )
        let priorOutputLoss = state.outputContinuityTracker.beginAttempt()
        prepareSystemInputTimeline(
            state: state,
            firstInputSampleHostTimeNs: firstSampleHostTimeNs,
            timestampValid: timestampValid,
            inputFrameCount: inputFrameCount,
            forceAdmissionDropDiscontinuity: forceAdmissionDropDiscontinuity,
            priorOutputLoss: priorOutputLoss
        )

        var attemptResult = ConversionOutputAttemptResult.pipelineFailure
        defer { state.outputContinuityTracker.finishAttempt(attemptResult) }

        // Direct delivery if already in target format
        if asbd.mSampleRate == kTargetSampleRate &&
           asbd.mChannelsPerFrame == UInt32(kTargetChannels) &&
           asbd.mBitsPerChannel == UInt32(kTargetBitDepth) &&
           asbd.mFormatID == kAudioFormatLinearPCM {
            let (ptr, size) = buffers[0]
            let sampleCount = size / MemoryLayout<Int16>.size
            let mutablePtr = ptr.bindMemory(to: Int16.self, capacity: sampleCount)
            deliverSystemSamples(
                mutablePtr,
                count: sampleCount,
                generation: generation,
                state: state
            )
            attemptResult = .success
            return
        }

        // Create input buffer and populate with copied data
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: inputFrameCount) else { return }
        inputBuffer.frameLength = inputFrameCount

        if inFormat.isInterleaved {
            let (ptr, size) = buffers[0]
            let copySize = min(size, Int(inputFrameCount) * bytesPerFrame)
            switch inFormat.commonFormat {
            case .pcmFormatFloat32:
                if let ch = inputBuffer.floatChannelData?[0] { memcpy(ch, ptr, copySize) }
            case .pcmFormatInt16:
                if let ch = inputBuffer.int16ChannelData?[0] { memcpy(ch, ptr, copySize) }
            case .pcmFormatInt32:
                if let ch = inputBuffer.int32ChannelData?[0] { memcpy(ch, ptr, copySize) }
            default:
                NSLog("[AudioCapture] Unsupported interleaved format: \(inFormat.commonFormat.rawValue)")
                return
            }
        } else {
            // Non-interleaved: one buffer per channel
            let channelCount = min(Int(asbd.mChannelsPerFrame), buffers.count)
            for ch in 0..<channelCount {
                let (ptr, size) = buffers[ch]
                let copySize = min(size, Int(inputFrameCount) * bytesPerFrame)
                switch inFormat.commonFormat {
                case .pcmFormatFloat32:
                    if let chData = inputBuffer.floatChannelData { memcpy(chData[ch], ptr, copySize) }
                case .pcmFormatInt16:
                    if let chData = inputBuffer.int16ChannelData { memcpy(chData[ch], ptr, copySize) }
                case .pcmFormatInt32:
                    if let chData = inputBuffer.int32ChannelData { memcpy(chData[ch], ptr, copySize) }
                default:
                    return
                }
            }
        }

        // Convert to output format (16kHz mono Int16)
        let expectedOutputFrames = ceil(
            Double(inputFrameCount) * (kTargetSampleRate / asbd.mSampleRate)
        )
        let outputCapacity = AVAudioFrameCount(max(1, expectedOutputFrames + 32))
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: outputCapacity
        ) else { return }

        var error: NSError?
        var suppliedInput = false
        converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            guard !suppliedInput else {
                outStatus.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if let err = error {
            attemptResult = .converterError
            NSLog("[AudioCapture] Conversion error: \(err)")
            reportSystemConversionFailureIfCurrent(
                "[system_conversion_failed] Audio format conversion failed: \(err.localizedDescription)",
                generation: generation,
                state: state
            )
            return
        }

        let outputCount = Int(outputBuffer.frameLength)
        guard outputCount > 0,
              let channelData = outputBuffer.int16ChannelData?[0] else {
            attemptResult = .emptyOutput
            if state.consecutiveEmptyOutputs < UInt8.max {
                state.consecutiveEmptyOutputs += 1
            }
            if state.consecutiveEmptyOutputs >= 3 && !state.emptyOutputReported {
                let message = "[system_conversion_failed] Audio converter produced repeated empty output"
                if reportSystemConversionFailureIfCurrent(
                    message,
                    generation: generation,
                    state: state
                ) {
                    state.emptyOutputReported = true
                    captureIntegrity.withLock { counters in
                        counters.converterEmptyIncidents &+= 1
                    }
                }
            }
            return
        }
        state.consecutiveEmptyOutputs = 0
        deliverSystemSamples(
            channelData,
            count: outputCount,
            generation: generation,
            state: state
        )
        attemptResult = .success
    }

    // MARK: - Stop Capture

    /// Stop capturing audio. Synchronous teardown.
    func stopCapture() {
        lifecycleSync { stopCaptureLocked() }
    }

    private func stopCaptureLocked() {
        assertOnLifecycleQueue()
        guard let captureGeneration = captureLifecycle.activeGeneration,
              captureLifecycle.beginStop(captureGeneration) else { return }
        // `teardownCoreAudio` clears `errorCallback`, and the drain result is
        // only known after it runs. Capturing the outgoing callback here is safe
        // because `.stopping` is already published and this transaction owns the
        // lifecycle queue until `finishStop`, so no later generation can have
        // installed a different callback by the time it is invoked.
        let stopErrorCallback = errorCallback

        stopSystemWatchdogLocked()
        // Entering `.stopping` rejects lifecycle/watchdog work. Keep the two
        // conversion-generation gates open until native producers are stopped
        // and the serial processing queue drains, so PCM already copied from a
        // callback reaches the old the caller senders before the handoff watermark.
        removeConfigChangeObserverLocked()
        stopMicLocked(drainQueuedWorkBeforeInvalidation: false)
        teardownCoreAudio()
        let conversionTailDrained = drainProcessingQueueLocked()
        isCapturing = false
        invalidateSystemCapture()
        invalidateMicCapture()
        if !conversionTailDrained {
            // Gates are closed before this block is submitted. Any callback that
            // missed the bounded deadline can only reject stale work, while this
            // ordered clear prevents legacy mixed mic PCM crossing generations.
            processingQueue.async { [weak self] in
                self?.micSampleBuffer.removeAll(keepingCapacity: true)
            }
            // Losing the bounded tail is acceptable on a stop that is already
            // retiring this generation, so this is reported under its own
            // non-fatal prefix: `[system_capture_failed]` would kill the call
            // during a deliberate mid-call engine handoff, while staying silent
            // would hide a drain timeout from the caller entirely.
            let message = "[system_stop_tail_drain_timeout] native conversion tail did not drain within \(kConversionDrainTimeoutMilliseconds) ms"
            message.withCString { stopErrorCallback?($0) }
            NSLog("[AudioCapture] WARNING: \(message)")
        }
        allowSleep()
        removeSleepWakeObservers()
        _ = captureLifecycle.finishStop(captureGeneration)
        NSLog("[AudioCapture] Capture stopped")
    }

    // MARK: - Mic Capture

    /// Start capturing mic input via AVAudioEngine.
    /// Resamples to 16kHz mono Int16 and writes to the ring buffer.
    /// Returns true on success, false on failure (session continues without mic).
    private func startMicLocked(captureGeneration: UInt64) -> Bool {
        assertOnLifecycleQueue()
        guard captureLifecycle.acceptsWork(captureGeneration) else {
            recordStaleWorkRejected()
            return false
        }
        if micActive, micEngine != nil { return true }
        if micEngine != nil {
            guard stopMicLocked() else { return false }
        }
        // Defense-in-depth permission guard. the caller already calls
        // checkMicPermission / requestMicPermission before
        // invoking startCapture, but a TCC revocation between that check and here
        // would produce a zero-rate dummy format from inputNode and a silent failure.
        let micAuth = AVCaptureDevice.authorizationStatus(for: .audio)
        guard micAuth == .authorized else {
            NSLog("[AudioCapture] startMic: permission not authorized (rawValue=%d) — aborting", micAuth.rawValue)
            return false
        }
        NSLog("[AudioCapture] startMic() called — permission authorized")

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        // Apply user-selected input device BEFORE querying format or installing tap,
        // so that hwFormat reflects the selected device (not the default).
        if let uid = selectedInputDeviceUID {
            var devAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var devDataSize: UInt32 = 0
            AudioObjectGetPropertyDataSize(
                AudioObjectID(kAudioObjectSystemObject), &devAddress, 0, nil, &devDataSize
            )
            let devCount = Int(devDataSize) / MemoryLayout<AudioObjectID>.size
            var allDeviceIDs = [AudioObjectID](repeating: 0, count: devCount)
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &devAddress, 0, nil, &devDataSize, &allDeviceIDs
            )

            var deviceFound = false
            for deviceID in allDeviceIDs {
                var uidAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDeviceUID,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                var devUID: CFString = "" as CFString
                var uidSize = UInt32(MemoryLayout<CFString>.size)
                if AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, &devUID) == noErr,
                   (devUID as String) == uid {
                    do {
                        try inputNode.auAudioUnit.setDeviceID(deviceID)
                        NSLog("[AudioCapture] Set mic input device to: \(uid) (ID: \(deviceID))")
                        deviceFound = true
                    } catch {
                        NSLog("[AudioCapture] Failed to set input device \(uid): \(error)")
                    }
                    break
                }
            }
            // Selected device isn't connected (e.g. an unplugged USB mic), so the
            // engine stays on the system default. Surface a non-fatal warning so
            // the user knows their choice wasn't used. The
            // "mic_device_unavailable" token marks the error as non-fatal.
            if !deviceFound {
                NSLog("[AudioCapture] Selected mic device not found: \(uid) — using system default")
                reportError("[mic_device_unavailable] selected microphone not connected — using system default")
            }
        }

        // Enable Voice Processing I/O (AEC + noise suppression + AGC).
        // Uses the system output device as the echo reference to cancel
        // speaker bleed from the mic — critical when the user isn't wearing
        // headphones. Must be set BEFORE querying format, as VP changes it.
        // Gated by kEnableVoiceProcessing (default false).
        if kEnableVoiceProcessing {
            do {
                try inputNode.setVoiceProcessingEnabled(true)
                NSLog("[AudioCapture] Voice Processing enabled (AEC + noise suppression)")
            } catch {
                NSLog("[AudioCapture] Voice Processing unavailable: \(error) — no AEC")
            }
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)

        guard hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 else {
            NSLog("[AudioCapture] Mic input format invalid: \(hwFormat)")
            return false
        }
        NSLog("[AudioCapture] Mic hardware format: \(hwFormat)")

        // VPIO-only workaround: connect input → sink node instead of input →
        // mainMixer → outputNode. AVAudioEngine.start() validates the output
        // hardware format, which fails (-10875) when the process tap's
        // aggregate device disrupts output routing while VP is enabled. A
        // sink node receives audio without needing a valid output device.
        //
        // When VP is disabled (default), inputNode is left unconnected; the
        // tap on bus 0 fires regardless of outbound connections in standard
        // AVAudioEngine mode. Keeping the workaround under the flag preserves
        // the code path for a future VP-with-fix re-enablement.
        if kEnableVoiceProcessing {
            let sinkNode = AVAudioSinkNode { _, _, _ -> OSStatus in
                // Data consumed by the tap installed below — sink is a no-op
                return noErr
            }
            engine.attach(sinkNode)
            engine.connect(inputNode, to: sinkNode, format: hwFormat)
            NSLog("[AudioCapture] Mic graph: inputNode → sinkNode (VPIO output workaround)")
        } else {
            NSLog("[AudioCapture] Mic graph: inputNode tap-only (VP disabled)")
        }

        // Log the actual node format right before installing the tap so we can
        // correlate first-tap-buffer diagnostics with the engine's view of the
        // input. Voice Processing I/O reshapes inputNode into a multi-channel
        // deinterleaved Float32 layout (channel 0 = processed mic, remaining
        // channels = AEC references). Installing a tap whose AVAudioFormat
        // lacks the canonical-format flag against that node silently produces
        // zero buffers — the engine accepts the tap but its internal converter
        // pipeline never runs.
        let preTapNodeFormat = inputNode.outputFormat(forBus: 0)
        NSLog(
            "[AudioCapture] Pre-tap: inputNode.outputFormat=\(preTapNodeFormat) hwFormat=\(hwFormat)"
        )

        // Prefer the canonical mono Float32 format via standardFormatWithSampleRate.
        // Unlike the manual AVAudioFormat(commonFormat:...) constructor, this one
        // sets the engine's canonical-format flag, which is what makes
        // AVAudioEngine's internal converter actually downmix the multi-channel
        // VP I/O output into our mono tap. Fall back to the node's native format
        // only if the standard constructor returns nil — the tap closure reads
        // floatChannelData[0] which is the processed mic channel in both cases.
        let tapFormat: AVAudioFormat
        if let mono = AVAudioFormat(standardFormatWithSampleRate: hwFormat.sampleRate, channels: 1) {
            tapFormat = mono
            NSLog("[AudioCapture] Pre-tap: chose mono tapFormat=\(mono)")
        } else {
            tapFormat = hwFormat
            NSLog("[AudioCapture] Pre-tap: standardFormat unavailable, falling back to native tapFormat=\(hwFormat)")
        }

        // Bump the liveness generation and reset counters so the watchdog
        // installed below — and the tap callback — both key off the same
        // current generation. A prior startMic's orphaned watchdog will see
        // a generation mismatch and bail.
        let micGeneration: UInt64 = micTapLiveness.withLock { state in
            state.begin(captureGeneration: captureGeneration)
        }
        var formatGeneration = UInt32(truncatingIfNeeded: micGeneration)
        if formatGeneration == 0 {
            formatGeneration = 1
        }
        guard let micConverter = AVAudioConverter(from: tapFormat, to: outputFormat) else {
            NSLog("[AudioCapture] Failed to create mic converter: \(tapFormat) → \(outputFormat)")
            return false
        }
        // Streaming, low-latency conversion: do not ask the converter to prepend
        // priming samples. Its state persists for the entire route generation.
        micConverter.primeMethod = .none
        let hardwareSampleRateHz = UInt32(
            max(0, min(Double(UInt32.max), hwFormat.sampleRate.rounded()))
        )
        guard let captureErrorCallback = errorCallback else {
            NSLog("[AudioCapture] Mic converter missing capture error callback")
            return false
        }
        let conversionState = MicConversionState(
            converter: micConverter,
            inputFormat: tapFormat,
            hardwareSampleRateHz: hardwareSampleRateHz,
            formatGeneration: formatGeneration,
            captureGeneration: captureGeneration,
            micGeneration: micGeneration,
            micCallback: micCallback,
            timestampedMicCallback: timestampedMicCallback,
            errorCallback: captureErrorCallback
        )
        NSLog(
            "[AudioCapture] Mic converter ready: \(tapFormat.sampleRate) → \(kTargetSampleRate), generation=\(formatGeneration)"
        )

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: tapFormat) { [weak self] buffer, when in
            guard let self = self else { return }
            let frameCount = Int(buffer.frameLength)
            let floatData = buffer.floatChannelData?[0]
            let workAdmission = self.conversionWorkAdmission
            // Only usable PCM advances liveness. A nil/empty callback must not
            // keep the watchdog alive forever; an addressable all-zero buffer
            // still does, because zero energy is the expected mute contract.
            let admission = self.micTapLiveness.withLock { state in
                let admission = state.admitTap(
                    captureGeneration: captureGeneration,
                    micGeneration: micGeneration,
                    hasFloatChannelData: floatData != nil,
                    frameCount: frameCount
                )
                if case .accepted = admission {
                    // Register while the same generation lock still has callback
                    // admission open. Teardown closes it under this lock before
                    // waiting, so a pre-enqueue callback cannot escape the drain.
                    workAdmission.beginCallback(.mic)
                }
                return admission
            }
            let tapCount: UInt64
            switch admission {
            case .stale:
                self.recordStaleWorkRejected()
                return
            case .unusable:
                if floatData == nil {
                    NSLog("[AudioCapture] Mic tap: floatChannelData nil (frameLength=\(buffer.frameLength))")
                } else {
                    NSLog("[AudioCapture] Mic tap: empty buffer")
                }
                return
            case .accepted(let count):
                tapCount = count
            }
            if tapCount == 1 {
                NSLog("[AudioCapture] First mic tap buffer: channels=\(buffer.format.channelCount) sampleRate=\(buffer.format.sampleRate) frames=\(buffer.frameLength)")
            }
            guard let floatData else {
                workAdmission.completeRejectedCallback(.mic)
                return
            }
            if tapCount % 100 == 1 {
                let peak = (0..<frameCount).map { abs(floatData[$0]) }.max() ?? 0
                NSLog("[AudioCapture] Mic tap #\(tapCount): frames=\(frameCount) peak=\(String(format: "%.4f", peak))")
            }

            // AVAudioEngine owns `buffer`; copy channel 0 before returning from
            // the real-time tap and perform conversion/callback work on the
            // existing serial processing queue. This retains the former single
            // bounded allocation on the tap while removing resampling and
            // callback work from the audio render thread.
            guard workAdmission.tryAdmit() else {
                conversionState.admissionDropSignal.recordDrop()
                workAdmission.completeRejectedCallback(.mic)
                return
            }
            let admissionDropEpoch = conversionState.admissionDropSignal.epoch
            let inputSamples = Array(
                UnsafeBufferPointer(start: floatData, count: frameCount)
            )
            let timestampValid = when.isHostTimeValid && when.hostTime != 0
            let firstInputSampleHostTimeNs = timestampValid
                ? AudioConvertHostTimeToNanos(when.hostTime)
                : DispatchTime.now().uptimeNanoseconds

            self.processingQueue.async { [weak self, workAdmission] in
                defer { workAdmission.completeAcceptedCallback(.mic) }
                self?.processMicSamples(
                    inputSamples,
                    firstInputSampleHostTimeNs: firstInputSampleHostTimeNs,
                    timestampValid: timestampValid,
                    admissionDropEpoch: admissionDropEpoch,
                    micGeneration: micGeneration,
                    state: conversionState
                )
            }
        }

        do {
            try engine.start()
        } catch {
            NSLog("[AudioCapture] AVAudioEngine start failed: \(error)")
            inputNode.removeTap(onBus: 0)
            return false
        }

        micEngine = engine
        micActive = true
        captureIntegrity.withLock { counters in
            counters.currentMicEngines &+= 1
            counters.maxSimultaneousMicEngines = max(
                counters.maxSimultaneousMicEngines,
                counters.currentMicEngines
            )
        }
        // Mark this as a self-initiated start so the config-change observer can
        // ignore the notification our own setDeviceID/start may emit.
        lastSelfRebuildTime = .now()
        NSLog("[AudioCapture] Mic capture started (gain=\(micGain))")

        // NOTE: the AVAudioEngineConfigurationChange observer is registered once
        // per capture session in startCapture (not here), so it survives mic
        // rebuilds and can revive a mic that previously failed to restart. See
        // installConfigChangeObserver / handleMicConfigurationChange.

        // Recurring watchdog: verify the tap is actually delivering buffers,
        // and keep verifying for the lifetime of the mic so mid-session tap
        // death is also caught (not just startup format-negotiation failure).
        // Snapshot the formats now so the diagnostic shows what was installed,
        // not whatever state the node ends up in when the failure is detected.
        //
        // Catches both raw-tap cessation and a converter that keeps receiving
        // tap callbacks but stops producing positive-length 16-kHz output.
        //
        // The generation guard makes the watchdog robust to fast stop/restart:
        // if startMic ran again before this fires, the captured generation
        // won't match current state and the timer cancels itself. On a detected
        // failure the timer cancels itself (so it can't fire again before the
        // rebuild re-arms it) and hands off to attemptMicRecovery, which rebuilds
        // up to kMicMaxRecoveryAttempts times before surfacing the degraded
        // toast. A healthy tick clears the recovery budget. Unconditionally
        // cancelled in stopMic.
        micWatchdogTimer?.cancel()
        let watchdogTapFormat = "\(tapFormat)"
        let watchdogNodeFormat = "\(inputNode.outputFormat(forBus: 0))"
        let timer = DispatchSource.makeTimerSource(queue: lifecycleQueue)
        timer.schedule(
            deadline: .now() + kMicWatchdogInitialDelaySeconds,
            repeating: kMicWatchdogIntervalSeconds,
            leeway: .milliseconds(25)
        )
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let state = self.micTapLiveness.withLock { liveness -> MicTapWatchdogState? in
                guard liveness.gate.accepts(
                    captureGeneration: captureGeneration,
                    micGeneration: micGeneration
                ) else { return nil }
                return liveness.watchdogState(
                    now: .now(),
                    silenceThresholdNanoseconds: UInt64(
                        kMicSilenceThresholdSeconds * 1_000_000_000
                    )
                )
            }
            guard let state else {
                self.recordStaleWorkRejected()
                return
            }

            // Classify this tick: nil reason = healthy, non-nil = failure.
            let failureReason: String?
            switch state {
            case .neverDeliveredUsableAudio:
                let initialStr = String(format: "%.1f", kMicWatchdogInitialDelaySeconds)
                failureReason = "tap never fired after \(initialStr)s (tapFormat=\(watchdogTapFormat) nodeFormat=\(watchdogNodeFormat))"
            case .awaitingFirstConverterOutput:
                // A raw tap that first arrives near the watchdog deadline still
                // receives one bounded converter-output grace period. Do not
                // mark the route healthy until output has actually arrived.
                return
            case .converterNeverDeliveredUsableAudio:
                let outputGraceStr = String(format: "%.2f", kMicSilenceThresholdSeconds)
                failureReason = "converter produced no usable output within \(outputGraceStr)s of the first tap (tapFormat=\(watchdogTapFormat))"
            case .stopped:
                failureReason = "tap callbacks stopped for at least \(kMicSilenceThresholdSeconds)s (tapFormat=\(watchdogTapFormat))"
            case .converterStopped:
                failureReason = "converter output stopped for at least \(kMicSilenceThresholdSeconds)s (tapFormat=\(watchdogTapFormat))"
            case .healthy:
                failureReason = nil
            }

            self.handleMicWatchdogTickLocked(
                captureGeneration: captureGeneration,
                micGeneration: micGeneration,
                failureReason: failureReason
            )
        }
        timer.resume()
        micWatchdogTimer = timer

        return true
    }

    private func handleMicWatchdogTickLocked(
        captureGeneration: UInt64,
        micGeneration: UInt64,
        failureReason: String?
    ) {
        assertOnLifecycleQueue()
        let micIsCurrent = micTapLiveness.withLock { state in
            state.gate.accepts(
                captureGeneration: captureGeneration,
                micGeneration: micGeneration
            )
        }
        guard captureLifecycle.acceptsWork(captureGeneration),
              micIsCurrent,
              micActive else {
            recordStaleWorkRejected()
            return
        }

        guard let reason = failureReason else {
            noteMicHealthyLocked(
                captureGeneration: captureGeneration,
                micGeneration: micGeneration
            )
            return
        }

        NSLog("[AudioCapture] WATCHDOG: mic \(reason)")
        micWatchdogTimer?.cancel()
        micWatchdogTimer = nil
        attemptMicRecoveryLocked(
            reason: reason,
            captureGeneration: captureGeneration,
            micGeneration: micGeneration
        )
    }

    /// Convert one copied mic tap buffer through the persistent route-scoped
    /// converter. Confined to `processingQueue`.
    private func processMicSamples(
        _ inputSamples: [Float],
        firstInputSampleHostTimeNs: UInt64,
        timestampValid: Bool,
        admissionDropEpoch: UInt64,
        micGeneration: UInt64,
        state: MicConversionState
    ) {
        guard isCapturing else {
            recordStaleWorkRejected()
            return
        }
        let generationIsCurrent = micTapLiveness.withLock {
            $0.gate.accepts(
                captureGeneration: state.captureGeneration,
                micGeneration: micGeneration
            )
        }
        guard generationIsCurrent else {
            recordStaleWorkRejected()
            return
        }
        guard !inputSamples.isEmpty else { return }

        // Detect source-clock provenance changes and true discontinuities.
        // Normal callback jitter does not affect audio timestamps; a >50 ms
        // jump or valid/invalid transition starts a fresh converter epoch.
        let forceAdmissionDropDiscontinuity = state.admissionDropTracker.consume(
            admissionDropEpoch
        )
        let priorOutputLoss = state.outputContinuityTracker.beginAttempt()
        var resetTimeline = forceAdmissionDropDiscontinuity || priorOutputLoss != nil
            || state.outputTimeline.timestampValidityChanged(to: timestampValid)
        if forceAdmissionDropDiscontinuity {
            NSLog(
                "[AudioCapture] Mic conversion admission drop forced timeline reset generation=%u",
                state.formatGeneration
            )
        }
        if let priorOutputLoss {
            NSLog(
                "[AudioCapture] Mic \(priorOutputLoss.rawValue) forced timeline reset generation=\(state.formatGeneration)"
            )
        }
        if timestampValid && !resetTimeline {
            if let lastHostTimeNs = state.lastInputHostTimeNs {
                let inputRate = state.inputFormat.sampleRate
                if inputRate > 0 {
                    let priorDurationNs = UInt64(
                        (Double(state.lastInputFrameCount) * 1_000_000_000.0 / inputRate).rounded()
                    )
                    let expectedHostTimeNs = lastHostTimeNs &+ priorDurationNs
                    let delta = firstInputSampleHostTimeNs >= expectedHostTimeNs
                        ? firstInputSampleHostTimeNs - expectedHostTimeNs
                        : expectedHostTimeNs - firstInputSampleHostTimeNs
                    if delta > kCaptureTimelineDiscontinuityNanoseconds {
                        resetTimeline = true
                        NSLog(
                            "[AudioCapture] Mic input timeline discontinuity: delta=%llu ns generation=%u",
                            delta,
                            state.formatGeneration
                        )
                    }
                }
            }
        }

        if resetTimeline {
            state.converter.reset()
            state.outputTimeline.reset(
                originHostTimeNs: firstInputSampleHostTimeNs,
                timestampValid: timestampValid
            )
            state.discontinuityPending = true
        } else {
            state.outputTimeline.startIfNeeded(
                originHostTimeNs: firstInputSampleHostTimeNs,
                timestampValid: timestampValid
            )
        }

        if timestampValid {
            state.lastInputHostTimeNs = firstInputSampleHostTimeNs
            state.lastInputFrameCount = AVAudioFrameCount(inputSamples.count)
        } else {
            // Do not compare a future authoritative timestamp against a
            // callback-time fallback.
            state.lastInputHostTimeNs = nil
            state.lastInputFrameCount = 0
        }

        var attemptResult = ConversionOutputAttemptResult.pipelineFailure
        defer { state.outputContinuityTracker.finishAttempt(attemptResult) }

        let inputFrameCount = AVAudioFrameCount(inputSamples.count)
        guard let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: state.inputFormat,
            frameCapacity: inputFrameCount
        ) else { return }
        inputBuffer.frameLength = inputFrameCount
        guard let inputChannel = inputBuffer.floatChannelData?[0] else {
            NSLog("[AudioCapture] Mic converter input is not Float32")
            return
        }
        inputSamples.withUnsafeBytes { bytes in
            if let baseAddress = bytes.baseAddress {
                memcpy(inputChannel, baseAddress, bytes.count)
            }
        }

        let expectedOutputFrames = ceil(
            Double(inputFrameCount) * (kTargetSampleRate / state.inputFormat.sampleRate)
        )
        let outputCapacity = AVAudioFrameCount(max(1, expectedOutputFrames + 32))
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: outputCapacity
        ) else { return }

        var error: NSError?
        var suppliedInput = false
        state.converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            guard !suppliedInput else {
                outStatus.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if let error {
            attemptResult = .converterError
            NSLog("[AudioCapture] Mic conversion error: \(error)")
            let shouldRecover = state.outputFailureTracker.recordFailure(
                threshold: kPersistentMicConverterFailureThreshold
            )
            let reported = reportMicConversionFailureIfCurrent(
                "[mic_conversion_failed] Audio format conversion failed: \(error.localizedDescription)",
                state: state
            )
            if shouldRecover && reported {
                scheduleMicRecoveryAfterPersistentConversionFailure(
                    reason: "converter returned persistent errors",
                    state: state
                )
            }
            return
        }

        let outputCount = Int(outputBuffer.frameLength)
        guard outputCount > 0,
              let outputSamples = outputBuffer.int16ChannelData?[0] else {
            attemptResult = .emptyOutput
            let shouldRecover = state.outputFailureTracker.recordFailure(
                threshold: kPersistentMicConverterFailureThreshold
            )
            if state.outputFailureTracker.consecutiveFailures
                >= kPersistentMicConverterFailureThreshold,
               !state.emptyOutputReported {
                let message = "[mic_conversion_failed] Audio converter produced repeated empty output"
                if reportMicConversionFailureIfCurrent(message, state: state) {
                    state.emptyOutputReported = true
                    captureIntegrity.withLock { counters in
                        counters.converterEmptyIncidents &+= 1
                    }
                    if shouldRecover {
                        scheduleMicRecoveryAfterPersistentConversionFailure(
                            reason: "converter produced persistent empty output",
                            state: state
                        )
                    }
                }
            }
            return
        }
        state.outputFailureTracker.recordSuccess()
        guard let firstOutputSampleHostTimeNs = state.outputTimeline.nextOutputHostTimeNs(
            sampleRate: UInt64(kTargetSampleRate)
        ) else { return }

        let gain = max(0, min(1, micGain))
        if gain != 1 {
            for index in 0..<outputCount {
                let scaled = Float(outputSamples[index]) * gain
                outputSamples[index] = Int16(
                    clamping: Int32(max(-32768, min(32767, scaled.rounded())))
                )
            }
        }

        let sequence = state.sequence
        var mutableFlags: UInt32 = state.outputTimeline.timestampValid
            ? kCaptureFlagTimestampValid
            : 0
        if state.discontinuityPending {
            mutableFlags |= kCaptureFlagDiscontinuity
        }
        let flags = mutableFlags
        let sendableSamples = SendableInt16Pointer(value: outputSamples)

        let delivered = micTapLiveness.withLock { liveness -> Bool in
            guard liveness.gate.accepts(
                captureGeneration: state.captureGeneration,
                micGeneration: micGeneration
            ) else { return false }
            if let callback = state.timestampedMicCallback {
                callback(
                    sendableSamples.value,
                    Int32(outputCount),
                    firstOutputSampleHostTimeNs,
                    sequence,
                    state.formatGeneration,
                    state.hardwareSampleRateHz,
                    flags
                )
            } else if let callback = state.micCallback {
                callback(sendableSamples.value, Int32(outputCount))
            } else {
                // Legacy single-stream mode: both mic and system processing are
                // serialized on this queue, so no additional lock is needed.
                micSampleBuffer.append(
                    contentsOf: UnsafeBufferPointer(
                        start: sendableSamples.value,
                        count: outputCount
                    )
                )
                if micSampleBuffer.count > maxMicBufferSamples {
                    micSampleBuffer.removeFirst(micSampleBuffer.count - maxMicBufferSamples)
                }
            }
            _ = liveness.admitOutput(
                captureGeneration: state.captureGeneration,
                micGeneration: micGeneration,
                frameCount: outputCount
            )
            return true
        }

        if delivered {
            state.sequence &+= 1
            state.outputTimeline.didEmit(frameCount: outputCount)
            state.discontinuityPending = false
            attemptResult = .success
        }
    }

    /// Stop mic capture and release AVAudioEngine resources.
    /// Does NOT remove the config-change observer — that is owned by
    /// startCapture/stopCapture so it survives rebuilds and can revive a mic
    /// that previously failed to restart. The pending debounce IS cancelled here
    /// so a queued rebuild cannot fire mid-teardown.
    @discardableResult
    private func stopMicLocked(drainQueuedWorkBeforeInvalidation: Bool = true) -> Bool {
        assertOnLifecycleQueue()
        micWatchdogTimer?.cancel()
        micWatchdogTimer = nil
        micConfigChangeDebounce?.cancel()
        micConfigChangeDebounce = nil
        micRecoveryRetry?.cancel()
        micRecoveryRetry = nil
        if let engine = micEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            micEngine = nil
            captureIntegrity.withLock { counters in
                if counters.currentMicEngines > 0 {
                    counters.currentMicEngines -= 1
                }
            }
        }
        micActive = false
        closeMicCallbackAdmission()
        if drainQueuedWorkBeforeInvalidation {
            // The producer is now stopped, so no new old-route job can enter.
            // Wait for every already-copied mic buffer to reach the outgoing
            // callback before retiring its generation. System jobs may continue
            // on the same serial queue; the lane-scoped wait does not retire or
            // block their generation.
            let drained = drainAcceptedMicWorkLocked()
            invalidateMicCapture()
            if !drained {
                reportError("[mic_capture_failed] native mic conversion tail did not drain within \(kConversionDrainTimeoutMilliseconds) ms")
                NSLog("[AudioCapture] Mic conversion drain timed out")
                return false
            }
        }
        NSLog("[AudioCapture] Mic capture stopped")
        return true
    }

    /// Register the AVAudioEngineConfigurationChange observer for the lifetime of
    /// the capture session (paired with removeConfigChangeObserver in
    /// stopCapture). Registered once — not per mic engine — so it survives
    /// rebuilds and can revive a mic that previously failed to restart. Observes
    /// all engines (object: nil); the mic engine is the only AVAudioEngine this
    /// process creates, and the debounce coalesces the route-settling burst, so a
    /// per-engine identity guard is unnecessary.
    private func installConfigChangeObserverLocked(captureGeneration: UInt64) {
        assertOnLifecycleQueue()
        if let obs = micConfigChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        micConfigChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.lifecycleQueue.async { [weak self] in
                self?.handleMicConfigurationChangeLocked(
                    captureGeneration: captureGeneration
                )
            }
        }
    }

    /// Remove the config-change observer. Called from stopCapture.
    private func removeConfigChangeObserverLocked() {
        assertOnLifecycleQueue()
        if let obs = micConfigChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            micConfigChangeObserver = nil
        }
    }

    /// Schedule a debounced mic rebuild after an AVAudioEngine configuration
    /// change. macOS posts a burst of these while a route settles (AirPods
    /// connect, default input switch, device unplug — with BT profile/sample-rate
    /// renegotiation), so we coalesce them into a single rebuild against the
    /// settled route rather than rebuilding against a transient mid-settle
    /// device. The main-queue observer hands off immediately to the lifecycle
    /// queue; all state below is lifecycle-queue confined.
    private func handleMicConfigurationChangeLocked(captureGeneration: UInt64) {
        assertOnLifecycleQueue()
        guard captureLifecycle.acceptsWork(captureGeneration) else {
            recordStaleWorkRejected()
            return
        }
        // Ignore the notification our own recent rebuild (setDeviceID/start) may
        // have emitted — otherwise object:nil observation self-loops every debounce
        // period. A genuine change landing in this short window is rare and still
        // caught by the watchdog.
        if let last = lastSelfRebuildTime {
            let sinceSeconds = Double(DispatchTime.now().uptimeNanoseconds &- last.uptimeNanoseconds) / 1_000_000_000
            if sinceSeconds < kMicSelfRebuildSuppressionSeconds {
                NSLog("[AudioCapture] Ignoring config change within self-rebuild window (\(String(format: "%.2f", sinceSeconds))s)")
                return
            }
        }
        NSLog("[AudioCapture] AVAudioEngine configuration changed — scheduling mic rebuild")
        micConfigChangeDebounce?.cancel()
        let micGeneration = micTapLiveness.withLock { $0.gate.generation }
        let work = DispatchWorkItem { [weak self] in
            self?.performMicRebuildAfterRouteChangeLocked(
                captureGeneration: captureGeneration,
                micGeneration: micGeneration
            )
        }
        micConfigChangeDebounce = work
        lifecycleQueue.asyncAfter(
            deadline: .now() + kMicConfigChangeDebounceSeconds, execute: work
        )
    }

    /// Trailing-edge action for handleMicConfigurationChange: rebuild the mic on
    /// the now-settled route. Lifecycle queue.
    private func performMicRebuildAfterRouteChangeLocked(
        captureGeneration: UInt64,
        micGeneration: UInt64
    ) {
        assertOnLifecycleQueue()
        micConfigChangeDebounce = nil
        let micGenerationIsCurrent = micTapLiveness.withLock {
            $0.gate.matchesGeneration(micGeneration)
        }
        guard captureLifecycle.acceptsWork(captureGeneration),
              micGenerationIsCurrent else {
            recordStaleWorkRejected()
            return
        }
        NSLog("[AudioCapture] Rebuilding mic after route change settled")
        captureIntegrity.withLock { counters in
            counters.routeRebuilds &+= 1
        }
        // A genuine route change is a new situation: grant a fresh recovery
        // budget so a prior exhaustion does not permanently disable the mic.
        micRecoveryAttempts = 0
        guard stopMicLocked() else { return }
        if !startMicLocked(captureGeneration: captureGeneration) {
            NSLog("[AudioCapture] WARNING: mic rebuild after route change failed")
            reportError("Microphone capture failed to recover after an audio device change")
        }
    }

    /// Clear the recovery budget once the rebuilt tap is confirmed healthy.
    /// Lifecycle queue.
    private func noteMicHealthyLocked(
        captureGeneration: UInt64,
        micGeneration: UInt64
    ) {
        assertOnLifecycleQueue()
        let micIsCurrent = micTapLiveness.withLock {
            $0.gate.accepts(
                captureGeneration: captureGeneration,
                micGeneration: micGeneration
            )
        }
        guard captureLifecycle.acceptsWork(captureGeneration), micIsCurrent else {
            recordStaleWorkRejected()
            return
        }
        guard micRecoveryAttempts != 0 else { return }
        NSLog("[AudioCapture] Mic tap healthy again — resetting recovery budget")
        micRecoveryAttempts = 0
    }

    /// Watchdog-driven recovery funnel. Rebuilds the mic engine up to
    /// kMicMaxRecoveryAttempts times for the current failure incident, then
    /// gives up and surfaces the degraded toast (the config-change observer can
    /// still revive recovery later if the user fixes the device). Lifecycle queue.
    /// The message keeps the "Microphone capture failed" substring so the
    /// error callback can treat it as non-fatal (mic-degraded), not a reason
    /// to end the call.
    private func attemptMicRecoveryLocked(
        reason: String,
        captureGeneration: UInt64,
        micGeneration: UInt64
    ) {
        assertOnLifecycleQueue()
        micRecoveryRetry = nil
        let micGenerationIsCurrent = micTapLiveness.withLock {
            $0.gate.matchesGeneration(micGeneration)
        }
        guard captureLifecycle.acceptsWork(captureGeneration),
              micGenerationIsCurrent else {
            recordStaleWorkRejected()
            return
        }
        guard micRecoveryAttempts < kMicMaxRecoveryAttempts else {
            NSLog("[AudioCapture] Mic recovery exhausted after \(micRecoveryAttempts) attempts — giving up")
            reportError("Microphone capture failed to recover after \(micRecoveryAttempts) attempts — recording system audio only")
            return
        }
        // A route-change rebuild would do the same work; cancel it so we don't
        // rebuild twice in the debounce window.
        micConfigChangeDebounce?.cancel()
        micConfigChangeDebounce = nil
        micRecoveryAttempts += 1
        captureIntegrity.withLock { counters in
            counters.watchdogRecoveries &+= 1
        }
        NSLog("[AudioCapture] Attempting mic recovery (attempt \(micRecoveryAttempts)/\(kMicMaxRecoveryAttempts)) — \(reason)")
        // Do NOT reset micRecoveryAttempts here: a rebuild must not refill its own
        // budget. It clears via noteMicHealthy when the new tap delivers buffers,
        // or via performMicRebuildAfterRouteChange on a genuine route change.
        guard stopMicLocked() else { return }
        if startMicLocked(captureGeneration: captureGeneration) {
            // startMic re-armed the watchdog; if the new tap is also silent, the
            // next tick re-enters this funnel (attempts spaced by the watchdog
            // cadence) until the budget is exhausted.
            return
        }
        // Engine failed to even start — no watchdog was armed, so nothing will
        // re-trigger recovery. Escalate now if exhausted, else retry after the
        // watchdog interval to give the device a moment to settle.
        NSLog("[AudioCapture] Mic recovery rebuild failed to start engine")
        if micRecoveryAttempts >= kMicMaxRecoveryAttempts {
            reportError("Microphone capture failed to recover after \(micRecoveryAttempts) attempts — recording system audio only")
        } else {
            let retryMicGeneration = micTapLiveness.withLock { $0.gate.generation }
            let retry = DispatchWorkItem { [weak self] in
                self?.attemptMicRecoveryLocked(
                    reason: "engine failed to restart",
                    captureGeneration: captureGeneration,
                    micGeneration: retryMicGeneration
                )
            }
            micRecoveryRetry = retry
            lifecycleQueue.asyncAfter(
                deadline: .now() + kMicWatchdogIntervalSeconds,
                execute: retry
            )
        }
    }

    // MARK: - Input Device Selection

    /// UID of the user-selected input device. Nil = system default.
    private var selectedInputDeviceUID: String?

    /// Set the input device by UID. Pass nil or empty string for system default.
    /// Takes effect on next startMic() call.
    func setInputDevice(uid: String?) {
        lifecycleSync {
            selectedInputDeviceUID = (uid?.isEmpty ?? true) ? nil : uid
            NSLog("[AudioCapture] Input device set to: \(selectedInputDeviceUID ?? "system default")")
        }
    }

    /// Get available input devices as (uid, name) pairs.
    static func getInputDevices() -> [(uid: String, name: String)] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize
        )
        guard status == noErr, dataSize > 0 else { return [] }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var deviceIDs = [AudioObjectID](repeating: 0, count: deviceCount)
        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs
        )
        guard status == noErr else { return [] }

        var result: [(uid: String, name: String)] = []

        for deviceID in deviceIDs {
            // Check if device has input streams
            var inputAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            let streamStatus = AudioObjectGetPropertyDataSize(deviceID, &inputAddress, 0, nil, &streamSize)
            guard streamStatus == noErr, streamSize > 0 else { continue }

            // Get device UID
            var uidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var uid: CFString = "" as CFString
            var uidSize = UInt32(MemoryLayout<CFString>.size)
            guard AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, &uid) == noErr else { continue }

            // Get device name
            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var name: CFString = "" as CFString
            var nameSize = UInt32(MemoryLayout<CFString>.size)
            guard AudioObjectGetPropertyData(deviceID, &nameAddress, 0, nil, &nameSize, &name) == noErr else { continue }

            result.append((uid: uid as String, name: name as String))
        }

        return result
    }

    // MARK: - Teardown

    /// Destroy all Core Audio resources and nil callbacks.
    /// Shared by stopCapture (normal path) and cleanup (error path).
    private func teardownCoreAudio() {
        assertOnLifecycleQueue()
        if let procID = ioProcID {
            AudioDeviceStop(aggregateDeviceID, procID)
            closeSystemCallbackAdmission()
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
            ioProcID = nil
        } else {
            closeSystemCallbackAdmission()
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapObjectID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapObjectID)
            tapObjectID = kAudioObjectUnknown
        }
        audioCallback = nil
        timestampedSystemCallback = nil
        errorCallback = nil
        micCallback = nil
        timestampedMicCallback = nil
    }

    /// Error-path cleanup during startCapture (isCapturing still false).
    private func cleanupLocked() {
        assertOnLifecycleQueue()
        let stopErrorCallback = errorCallback
        let captureGeneration = captureLifecycle.activeGeneration
        if let captureGeneration {
            _ = captureLifecycle.beginStop(captureGeneration)
        }
        stopSystemWatchdogLocked()
        isCapturing = false
        invalidateSystemCapture()
        removeConfigChangeObserverLocked()
        stopMicLocked()
        teardownCoreAudio()
        let conversionTailDrained = drainProcessingQueueLocked()
        if !conversionTailDrained {
            processingQueue.async { [weak self] in
                self?.micSampleBuffer.removeAll(keepingCapacity: true)
            }
            let message = "[system_capture_failed] native conversion tail did not drain within \(kConversionDrainTimeoutMilliseconds) ms"
            message.withCString { stopErrorCallback?($0) }
        }
        allowSleep()
        if let captureGeneration {
            _ = captureLifecycle.finishStop(captureGeneration)
        }
    }

    /// Stop is a callback barrier: native producers are stopped, every already
    /// admitted conversion job completes against the outgoing callbacks, and
    /// only then are generation gates invalidated. The legacy mix buffer is
    /// cleared on its owning queue before another capture can begin.
    @discardableResult
    private func drainProcessingQueueLocked() -> Bool {
        assertOnLifecycleQueue()
        guard conversionWorkAdmission.waitForCallbacks(
            system: true,
            mic: true,
            timeoutNanoseconds: kConversionDrainTimeoutNanoseconds
        ) else {
            return false
        }
        processingQueue.sync {
            micSampleBuffer.removeAll(keepingCapacity: true)
        }
        return true
    }

    private func drainAcceptedMicWorkLocked() -> Bool {
        assertOnLifecycleQueue()
        return conversionWorkAdmission.waitForCallbacks(
            system: false,
            mic: true,
            timeoutNanoseconds: kConversionDrainTimeoutNanoseconds
        )
    }

    private func closeSystemCallbackAdmission() {
        systemCaptureLifecycle.withLock { lifecycle in
            lifecycle.acceptingCallbacks = false
        }
    }

    private func closeMicCallbackAdmission() {
        micTapLiveness.withLock { state in
            state.closeCallbackAdmission()
        }
    }

    private func invalidateSystemCapture() {
        systemCaptureLifecycle.withLock { lifecycle in
            lifecycle.acceptingCallbacks = false
            lifecycle.gate.invalidate()
            lifecycle.conversionState = nil
            lifecycle.tapLiveness.begin()
        }
    }

    private func invalidateMicCapture() {
        micTapLiveness.withLock { state in
            state.invalidate()
        }
    }

    // MARK: - Helpers

    private func getDeviceUID(_ deviceID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid)
        guard status == noErr else { return nil }
        return uid as String
    }

    /// Log the sub-devices of an aggregate device for debugging.
    private func logAggregateSubDevices(_ deviceID: AudioObjectID) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyActiveSubDeviceList,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard status == noErr, dataSize > 0 else {
            NSLog("[AudioCapture] Aggregate sub-device query: no active sub-devices (status=%d)", status)
            return
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var subDevices = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &subDevices)
        guard status == noErr else {
            NSLog("[AudioCapture] Failed to get aggregate sub-devices: OSStatus %d", status)
            return
        }

        NSLog("[AudioCapture] Aggregate device has %d active sub-device(s): %@",
              count, subDevices.map { String($0) }.joined(separator: ", "))
    }

    /// Get the UID of a Core Audio Tap object.
    /// Taps use kAudioTapPropertyUID, not kAudioDevicePropertyDeviceUID.
    private func getTapUID(_ tapID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &uid)
        guard status == noErr else {
            NSLog("[AudioCapture] kAudioTapPropertyUID query failed: OSStatus \(status)")
            return nil
        }
        return uid as String
    }

    private func getInputStreamFormat(_ deviceID: AudioObjectID) -> AVAudioFormat? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &asbd)
        guard status == noErr else { return nil }
        return AVAudioFormat(streamDescription: &asbd)
    }

    /// Translate a Unix PID to a Core Audio Process Object AudioObjectID.
    ///
    /// Core Audio maintains a separate namespace of "process objects" that are
    /// distinct from Unix PIDs. APIs like CATapDescription expect AudioObjectIDs
    /// from this namespace, not raw PIDs. Returns nil if the process has no
    /// registered audio object (e.g., it produces no audio).
    private func processObjectID(for pid: pid_t) -> AudioObjectID? {
        var pid = pid
        var objectID: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &objectID
        )
        guard status == noErr, objectID != kAudioObjectUnknown else { return nil }
        return objectID
    }

    private func reportError(_ message: String) {
        if let errorCb = errorCallback {
            message.withCString { ptr in
                errorCb(ptr)
            }
        }
    }

    // MARK: - Power Management

    /// Prevent system idle sleep while audio capture is active.
    private func preventSleep() {
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Earshot: Active call in progress" as CFString,
            &powerAssertionID
        )
        sleepPrevented = (result == kIOReturnSuccess)
        if sleepPrevented {
            NSLog("[AudioCapture] Idle sleep prevention enabled")
        } else {
            NSLog("[AudioCapture] Warning: Could not prevent idle sleep (IOReturn=\(result))")
        }
    }

    /// Release the idle sleep prevention assertion.
    private func allowSleep() {
        if sleepPrevented && powerAssertionID != 0 {
            IOPMAssertionRelease(powerAssertionID)
            powerAssertionID = 0
            sleepPrevented = false
            NSLog("[AudioCapture] Idle sleep prevention released")
        }
    }

    // MARK: - Sleep/Wake Observers

    func setSleepWakeCallback(_ callback: @escaping SleepWakeCallback) {
        self.sleepWakeCallback = callback

        let workspace = NSWorkspace.shared
        sleepObserver = workspace.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] (_: Notification) in
            NSLog("[AudioCapture] System will sleep")
            self?.sleepWakeCallback?(true)
        }
        wakeObserver = workspace.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] (_: Notification) in
            NSLog("[AudioCapture] System woke")
            self?.sleepWakeCallback?(false)
        }
    }

    func removeSleepWakeObservers() {
        if let obs = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            sleepObserver = nil
        }
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        sleepWakeCallback = nil
    }

    var capturing: Bool { isCapturing }
}

// MARK: - IO Proc (Real-Time Audio Thread)

/// Core Audio IO Proc callback — runs on the real-time audio thread.
/// Copies buffer data quickly and dispatches to the processing queue.
private let audioIOProc: AudioDeviceIOProc = { (
    device, now, inputData, inputTime, outputData, outputTime, clientData
) -> OSStatus in
    guard let clientData = clientData else { return noErr }
    let manager = Unmanaged<AudioCaptureManager>.fromOpaque(clientData).takeUnretainedValue()

    let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
    guard abl.count > 0 else { return noErr }

    // A usable callback proves process-tap liveness even when the PCM is all
    // zeros or the conversion queue is currently saturated. Snapshot before
    // admission so drop-newest pressure cannot masquerade as a dead tap.
    guard abl.contains(where: { buffer in
        buffer.mData != nil && buffer.mDataByteSize > 0
    }) else { return noErr }
    guard let job = manager.snapshotSystemConversionJob() else { return noErr }

    // Admit before allocating or copying. This keeps memory and the serial
    // queue bounded under conversion pressure while leaving the IO callback
    // nonblocking.
    let workAdmission = manager.conversionWorkAdmission
    guard workAdmission.tryAdmit() else {
        job.state.admissionDropSignal.recordDrop()
        workAdmission.completeRejectedCallback(.system)
        return noErr
    }
    let admissionDropEpoch = job.state.admissionDropSignal.epoch

    // Copy buffer data off the real-time thread
    var copiedBuffers: [(UnsafeMutableRawPointer, Int)] = []
    copiedBuffers.reserveCapacity(abl.count)

    for buffer in abl {
        guard let src = buffer.mData, buffer.mDataByteSize > 0 else { continue }
        let size = Int(buffer.mDataByteSize)
        let dst = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4)
        dst.copyMemory(from: src, byteCount: size)
        copiedBuffers.append((dst, size))
    }

    guard !copiedBuffers.isEmpty else {
        workAdmission.completeAcceptedCallback(.system)
        return noErr
    }

    // `inputTime` identifies the first source frame in this buffer. Preserve it
    // across the asynchronous conversion hop; callback arrival time would
    // include queue jitter and cannot align independent mic/system clocks.
    let sourceTime = inputTime.pointee
    let timestampValid = sourceTime.mFlags.contains(.hostTimeValid)
        && sourceTime.mHostTime != 0
    let firstSampleHostTimeNs = timestampValid
        ? AudioConvertHostTimeToNanos(sourceTime.mHostTime)
        : DispatchTime.now().uptimeNanoseconds

    manager.processingQueue.async { [workAdmission] in
        defer { workAdmission.completeAcceptedCallback(.system) }
        manager.processAudioBuffers(
            copiedBuffers,
            firstSampleHostTimeNs: firstSampleHostTimeNs,
            timestampValid: timestampValid,
            admissionDropEpoch: admissionDropEpoch,
            generation: job.generation,
            state: job.state
        )
    }

    return noErr
}

// MARK: - C-compatible exports

// MARK: - Mic Permission

/// Check microphone permission status.
/// Returns: 0 = authorized, 1 = denied, 2 = not determined, 3 = restricted
public func checkMicPermission() -> Int32 {
    let status = AVCaptureDevice.authorizationStatus(for: .audio)
    switch status {
    case .authorized: return 0
    case .denied: return 1
    case .notDetermined: return 2
    case .restricted: return 3
    @unknown default: return 1
    }
}

/// Request microphone permission. Blocks the calling thread until the user responds.
/// Returns true if authorized, false if denied.
public func requestMicPermission() -> Bool {
    let current = AVCaptureDevice.authorizationStatus(for: .audio)
    if current == .authorized { return true }
    if current == .denied || current == .restricted { return false }

    let semaphore = DispatchSemaphore(value: 0)
    var granted = false
    AVCaptureDevice.requestAccess(for: .audio) { result in
        granted = result
        semaphore.signal()
    }
    semaphore.wait()
    return granted
}

// MARK: - System Audio Recording Permission (TCC)

/// Capturing other apps' audio through a Core Audio process tap is gated by the
/// `kTCCServiceAudioCapture` TCC service — the "System Audio Recording" privacy
/// category that Granola, AudioCap, and similar meeting tools use. This is NOT
/// the Screen Recording service (`kTCCServiceScreenCapture` /
/// `CGRequestScreenCaptureAccess`): that one has no inline grant, routes the
/// user to System Settings, and only applies after a relaunch. The audio-capture
/// service instead supports an inline Allow/Don't-Allow prompt that takes effect
/// immediately in the running process — exactly like the microphone prompt.
///
/// There is no PUBLIC API to check or request it, so we load the two stable TCC
/// SPI entry points dynamically (same approach as insidegui/AudioCap). Earshot
/// ships notarized via direct download — not the Mac App Store — where private
/// framework symbols are permitted.
private enum SystemAudioTCC {
    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int32
    private typealias RequestFn = @convention(c) (CFString, CFDictionary?, @escaping (Bool) -> Void) -> Void

    private static let service = "kTCCServiceAudioCapture" as CFString

    private static let handle: UnsafeMutableRawPointer? = {
        let h = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
        if h == nil {
            NSLog("[AudioCapture] TCC SPI: dlopen failed — system-audio permission degrades to the System Settings fallback")
        }
        return h
    }()

    private static let preflightFn: PreflightFn? = {
        guard let handle, let sym = dlsym(handle, "TCCAccessPreflight") else {
            NSLog("[AudioCapture] TCC SPI: TCCAccessPreflight symbol unavailable")
            return nil
        }
        return unsafeBitCast(sym, to: PreflightFn.self)
    }()

    private static let requestFn: RequestFn? = {
        guard let handle, let sym = dlsym(handle, "TCCAccessRequest") else {
            NSLog("[AudioCapture] TCC SPI: TCCAccessRequest symbol unavailable")
            return nil
        }
        return unsafeBitCast(sym, to: RequestFn.self)
    }()

    /// Current authorization without prompting.
    /// Returns: 0 = authorized, 1 = denied, 2 = not-yet-determined, 3 = unknown.
    /// `Int32` matches the C `int` return of `TCCAccessPreflight` exactly.
    static func status() -> Int32 {
        guard let preflightFn else { return 3 }
        let raw = preflightFn(service, nil)
        return raw == 0 || raw == 1 || raw == 2 ? raw : 3
    }

    /// Show the inline system prompt (only when undetermined) and return the
    /// user's decision. If TCC already has a recorded decision it returns that
    /// without re-prompting. Blocks the calling thread until the user responds;
    /// the completion fires on an internal TCC queue, so the semaphore cannot
    /// deadlock. Mirrors `requestMicPermission`.
    static func requestBlocking() -> Bool {
        guard let requestFn else { return false }
        let semaphore = DispatchSemaphore(value: 0)
        var granted = false
        requestFn(service, nil) { result in
            granted = result
            semaphore.signal()
        }
        semaphore.wait()
        return granted
    }
}

/// Check system-audio recording permission status WITHOUT prompting.
/// Returns the normalized TCC status: 0 = granted, 1 = denied,
/// 2 = not-yet-determined, 3 = unknown/unavailable.
public func checkSystemAudioPermission() -> Int32 {
    return SystemAudioTCC.status()
}

/// Request system-audio recording permission. Shows the macOS inline prompt the
/// first time and returns the user's decision; a grant applies immediately to
/// this process — no System Settings round-trip, no relaunch. Once the user has
/// denied, macOS records the decision and returns false without re-prompting
/// (recovery is then via System Settings). Returns true if granted.
public func requestSystemAudioPermission() -> Bool {
    if SystemAudioTCC.status() == 0 { return true }
    return SystemAudioTCC.requestBlocking()
}

// MARK: - Input Device Management

