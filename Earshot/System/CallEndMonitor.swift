import Foundation
import AppKit
import CoreAudio

// MARK: - Callback

/// Delivers a process-family snapshot to the caller.
///
/// Arguments are: input active, output active, matching Core Audio process
/// count, whether the attributed application family is still running, and
/// whether Core Audio supplied a coherent process-object snapshot.
public typealias CallEndMonitorCallback = @convention(c) (
    Bool,
    Bool,
    Int32,
    Bool,
    Bool
) -> Void

struct CallEndProcessObservation: Equatable {
    let pid: pid_t
    let bundleID: String
    let inputActive: Bool
    let outputActive: Bool
}

struct CallEndProcessSnapshot: Equatable {
    let inputActive: Bool
    let outputActive: Bool
    let matchingProcessCount: Int32
    let appRunning: Bool
}

struct CallEndResolvedTarget: Equatable {
    let bundleID: String
    let targetCategory: String
    let usedBrowserFallback: Bool
}

func callEndMonitorBundleMatches(_ bundleID: String, prefixes: [String]) -> Bool {
    let normalizedBundleID = bundleID.lowercased()
    return prefixes.contains { prefix in
        let normalizedPrefix = prefix.lowercased()
        return normalizedBundleID == normalizedPrefix
            || normalizedBundleID.hasPrefix(normalizedPrefix + ".")
    }
}

func callEndMonitorCanonicalNativeBundleIDs(providerFamily: String) -> [String] {
    switch providerFamily {
    case "zoom":
        return ["us.zoom.xos"]
    case "teams":
        return [
            "com.microsoft.teams2",
            "com.microsoft.teams",
        ]
    case "webex":
        return [
            "com.cisco.webex.meetingmanager",
            "Cisco-Systems.Spark",
        ]
    case "slack":
        return ["com.tinyspeck.slackmacgap"]
    default:
        return []
    }
}

func callEndMonitorNativeProvider(bundleID: String) -> String? {
    ["zoom", "teams", "webex", "slack"].first { providerFamily in
        callEndMonitorCanonicalNativeBundleIDs(providerFamily: providerFamily)
            .contains {
                $0.caseInsensitiveCompare(bundleID) == .orderedSame
            }
    }
}

func callEndMonitorTargetIsConsistent(
    providerFamily: String,
    targetCategory: String,
    preferredBundleID: String?
) -> Bool {
    guard [
        "zoom",
        "teams",
        "webex",
        "slack",
        "google_meet",
        "other_meeting",
    ].contains(providerFamily) else {
        return false
    }

    switch targetCategory {
    case "native_meeting_app":
        if providerFamily == "google_meet" {
            return false
        }
        if providerFamily == "other_meeting" {
            guard let preferredBundleID else { return false }
            let knownBrowserRoots = [
                "com.apple.Safari",
                "com.google.Chrome",
                "com.google.Chrome.beta",
                "com.google.Chrome.dev",
                "com.google.Chrome.canary",
            ]
            return callEndMonitorNativeProvider(bundleID: preferredBundleID) == nil
                && !knownBrowserRoots.contains {
                    $0.caseInsensitiveCompare(preferredBundleID) == .orderedSame
                }
        }
        guard let preferredBundleID else {
            return true
        }
        return callEndMonitorCanonicalNativeBundleIDs(
            providerFamily: providerFamily
        ).contains {
            $0.caseInsensitiveCompare(preferredBundleID) == .orderedSame
        }
    case "browser_meeting":
        return preferredBundleID.map {
            callEndMonitorNativeProvider(bundleID: $0) == nil
        } ?? true
    default:
        return false
    }
}

func callEndMonitorNativeBundleCandidates(
    providerFamily: String,
    preferredBundleID: String?
) -> [String] {
    var values: [String] = []
    if let preferredBundleID,
       !preferredBundleID.isEmpty,
       (providerFamily == "other_meeting"
        || callEndMonitorCanonicalNativeBundleIDs(
            providerFamily: providerFamily
        ).contains {
            $0.caseInsensitiveCompare(preferredBundleID) == .orderedSame
        }) {
        values.append(preferredBundleID)
    }
    values.append(contentsOf: callEndMonitorCanonicalNativeBundleIDs(
        providerFamily: providerFamily
    ))

    return values.reduce(into: []) { unique, value in
        if !unique.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
            unique.append(value)
        }
    }
}

func resolveCallEndMonitorTarget(
    providerFamily: String,
    targetCategory: String,
    preferredBundleID: String?,
    runningBundleIDs: [String],
    installedBundleIDs: [String],
    defaultBrowserBundleID: String?
) -> CallEndResolvedTarget? {
    func match(_ candidate: String, in values: [String]) -> String? {
        values.first {
            $0.caseInsensitiveCompare(candidate) == .orderedSame
        }
    }

    guard callEndMonitorTargetIsConsistent(
        providerFamily: providerFamily,
        targetCategory: targetCategory,
        preferredBundleID: preferredBundleID
    ) else {
        return nil
    }

    if targetCategory == "native_meeting_app" {
        let candidates = callEndMonitorNativeBundleCandidates(
            providerFamily: providerFamily,
            preferredBundleID: preferredBundleID
        )
        let runningMatches = candidates.compactMap {
            match($0, in: runningBundleIDs)
        }.reduce(into: [String]()) { unique, value in
            if !unique.contains(where: {
                $0.caseInsensitiveCompare(value) == .orderedSame
            }) {
                unique.append(value)
            }
        }
        // Two running provider roots make attribution ambiguous. Never combine
        // them or guess which app owns the accepted calendar/detection launch.
        guard runningMatches.count <= 1 else {
            return nil
        }
        if let selected = runningMatches.first {
            return CallEndResolvedTarget(
                bundleID: selected,
                targetCategory: "native_meeting_app",
                usedBrowserFallback: false
            )
        }
        if let selected = candidates.compactMap({
            match($0, in: installedBundleIDs)
        }).first {
            return CallEndResolvedTarget(
                bundleID: selected,
                targetCategory: "native_meeting_app",
                usedBrowserFallback: false
            )
        }
    } else if targetCategory == "browser_meeting",
              let preferredBundleID,
              let selected = match(preferredBundleID, in: runningBundleIDs)
                ?? match(preferredBundleID, in: installedBundleIDs) {
        return CallEndResolvedTarget(
            bundleID: selected,
            targetCategory: "browser_meeting",
            usedBrowserFallback: false
        )
    }

    guard let defaultBrowserBundleID,
          !defaultBrowserBundleID.isEmpty else {
        return nil
    }
    return CallEndResolvedTarget(
        bundleID: defaultBrowserBundleID,
        targetCategory: "browser_meeting",
        usedBrowserFallback: targetCategory == "native_meeting_app"
    )
}

func callEndMonitorBundlePrefixes(
    providerFamily: String,
    preferredBundleID: String?,
    targetCategory: String
) -> [String] {
    var values: [String] = []
    if let preferredBundleID, !preferredBundleID.isEmpty {
        values.append(preferredBundleID)
    }

    // Safari audio commonly runs under a WebKit helper that does not use
    // Safari's bundle prefix. Other Chromium/Gecko helpers do.
    if targetCategory == "browser_meeting",
       preferredBundleID?.caseInsensitiveCompare("com.apple.Safari") == .orderedSame {
        values.append("com.apple.WebKit.WebContent")
    }

    // Provider helpers are tied to one selected root. In particular, selecting
    // Teams Classic must not also aggregate Teams 2, and selecting Webex
    // Meetings must not also aggregate the separate Webex App root. Zoom's
    // shipped call helpers do not share the `us.zoom.xos.` root prefix, so they
    // need an explicit allowlist.
    if targetCategory == "native_meeting_app",
       let preferredBundleID {
        switch (providerFamily, preferredBundleID.lowercased()) {
        case ("zoom", "us.zoom.xos"):
            values.append(contentsOf: [
                "us.zoom.CptHost",
                "us.zoom.zCCIMeetingHost",
                "us.zoom.caphost",
                "us.zoom.aomhost",
                "us.zoom.airhost",
            ])
        case ("teams", "com.microsoft.teams2"):
            values.append(contentsOf: [
                "com.microsoft.teams2.notificationcenter",
                "com.microsoft.teams2.respawn",
            ])
        case ("teams", "com.microsoft.teams"):
            values.append("com.microsoft.teams.helper")
        case ("slack", "com.tinyspeck.slackmacgap"):
            values.append("com.tinyspeck.slackmacgap.helper")
        default:
            break
        }
    }

    return values.reduce(into: []) { unique, value in
        if !unique.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
            unique.append(value)
        }
    }
}

func collectCallEndProcessObservations(
    objectIDs: [AudioObjectID],
    selfPID: pid_t,
    prefixes: [String],
    processPID: (AudioObjectID) -> pid_t?,
    processBundleID: (AudioObjectID, pid_t) -> String?,
    boolProperty: (AudioObjectID, AudioObjectPropertySelector) -> Bool?
) -> [CallEndProcessObservation]? {
    var observations: [CallEndProcessObservation] = []
    for objectID in objectIDs {
        // System services such as systemstats and historicalaudiod have no
        // bundle ID, and a process can exit while the list is read. Neither
        // can be the call app, so skipping them keeps the snapshot usable;
        // treating them as errors made every snapshot invalid on most Macs.
        guard let pid = processPID(objectID), pid != selfPID,
              let bundleID = processBundleID(objectID, pid),
              callEndMonitorBundleMatches(bundleID, prefixes: prefixes)
        else {
            continue
        }
        guard let inputActive = boolProperty(
            objectID,
            kAudioProcessPropertyIsRunningInput
        ), let outputActive = boolProperty(
            objectID,
            kAudioProcessPropertyIsRunningOutput
        ) else {
            return nil
        }
        observations.append(CallEndProcessObservation(
            pid: pid,
            bundleID: bundleID,
            inputActive: inputActive,
            outputActive: outputActive
        ))
    }
    return observations
}

/// Pure reconciliation used by the live Core Audio poller and its macOS test
/// executable. Re-enumerating observations on each pass makes helper
/// replacement and HAL resets ordinary snapshot transitions.
func reconcileCallEndProcessActivity(
    observations: [CallEndProcessObservation],
    runningBundleIDs: [String],
    selfPID: pid_t,
    prefixes: [String]
) -> CallEndProcessSnapshot {
    var inputActive = false
    var outputActive = false
    var matchingProcessCount: Int32 = 0

    for observation in observations where
        observation.pid != selfPID
        && callEndMonitorBundleMatches(observation.bundleID, prefixes: prefixes)
    {
        matchingProcessCount = matchingProcessCount == Int32.max
            ? Int32.max
            : matchingProcessCount + 1
        inputActive = inputActive || observation.inputActive
        outputActive = outputActive || observation.outputActive
    }

    return CallEndProcessSnapshot(
        inputActive: inputActive,
        outputActive: outputActive,
        matchingProcessCount: matchingProcessCount,
        // A Core Audio process is stronger liveness evidence than a potentially
        // lagging LaunchServices snapshot. Never report termination while a
        // matching process still exists, even if it is a background helper.
        appRunning: matchingProcessCount > 0 || runningBundleIDs.contains {
            callEndMonitorBundleMatches($0, prefixes: prefixes)
        }
    )
}

func callEndMonitorHALResetSelectors() -> [AudioObjectPropertySelector] {
    [
        kAudioHardwarePropertyServiceRestarted,
        kAudioHardwarePropertyDevices,
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDefaultSystemOutputDevice,
    ]
}

private struct CallEndHALListener {
    var address: AudioObjectPropertyAddress
    let block: AudioObjectPropertyListenerBlock
}

/// Session-scoped, read-only Core Audio process monitor.
///
/// AudioObjectIDs are intentionally enumerated on every tick. Process objects
/// are ephemeral across helper churn and HAL resets, so caching IDs or
/// registering per-object listeners makes this detector less reliable. The
/// one-second polling interval is negligible compared with the 15-second
/// inactivity debounce owned by the caller and naturally reconciles replacements.
final class CallEndMonitor {
    static let shared = CallEndMonitor()

    private let queue = DispatchQueue(
        label: "com.halfwoods.earshot.call-end-monitor",
        qos: .utility
    )
    private let queueKey = DispatchSpecificKey<Void>()
    private var timer: DispatchSourceTimer?
    private var callback: CallEndMonitorCallback?
    private var providerFamily = ""
    private var targetCategory = ""
    private var preferredBundleID: String?
    private var generation: UInt64 = 0
    private var halListeners: [CallEndHALListener] = []
    private var refreshHALListenersOnNextPoll = false

    private init() {
        queue.setSpecific(key: queueKey, value: ())
    }

    func start(
        providerFamily: String,
        targetCategory: String,
        preferredBundleID: String?,
        callback: @escaping CallEndMonitorCallback,
        resolvedTargetForTesting: CallEndResolvedTarget? = nil
    ) -> Int32 {
        queue.sync {
            stopLocked()

            let normalizedBundle = preferredBundleID?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let requestedBundle = normalizedBundle?.isEmpty == false
                ? normalizedBundle
                : nil
            guard callEndMonitorTargetIsConsistent(
                providerFamily: providerFamily,
                targetCategory: targetCategory,
                preferredBundleID: requestedBundle
            ) else {
                NSLog("[CallEndMonitor] Refusing inconsistent meeting target")
                return -3
            }
            let resolvedTarget: CallEndResolvedTarget?
            if let resolvedTargetForTesting {
                resolvedTarget = resolvedTargetForTesting
            } else {
                let defaultBrowserBundleID = resolveDefaultBrowserBundleID()
                let nativeCandidates = callEndMonitorNativeBundleCandidates(
                    providerFamily: providerFamily,
                    preferredBundleID: requestedBundle
                )
                let candidateBundleIDs = nativeCandidates + [requestedBundle]
                    .compactMap { $0 }
                let runningBundleIDs = NSWorkspace.shared.runningApplications
                    .compactMap(\.bundleIdentifier)
                let installedBundleIDs = candidateBundleIDs.reduce(
                    into: [String]()
                ) { installed, candidate in
                    if !installed.contains(where: {
                        $0.caseInsensitiveCompare(candidate) == .orderedSame
                    }), NSWorkspace.shared.urlForApplication(
                        withBundleIdentifier: candidate
                    ) != nil {
                        installed.append(candidate)
                    }
                }
                resolvedTarget = resolveCallEndMonitorTarget(
                    providerFamily: providerFamily,
                    targetCategory: targetCategory,
                    preferredBundleID: requestedBundle,
                    runningBundleIDs: runningBundleIDs,
                    installedBundleIDs: installedBundleIDs,
                    defaultBrowserBundleID: defaultBrowserBundleID
                )
            }
            guard let resolvedTarget else {
                NSLog("[CallEndMonitor] No attributable application for provider %@", providerFamily)
                return -3
            }
            self.providerFamily = providerFamily
            self.targetCategory = resolvedTarget.targetCategory
            self.preferredBundleID = resolvedTarget.bundleID
            self.callback = callback
            generation &+= 1
            let currentGeneration = generation

            guard self.preferredBundleID != Bundle.main.bundleIdentifier else {
                NSLog("[CallEndMonitor] Refusing to monitor Earshot itself")
                self.callback = nil
                return -2
            }

            guard !bundlePrefixes().isEmpty else {
                NSLog("[CallEndMonitor] No attributable bundle for provider %@", providerFamily)
                self.callback = nil
                return -3
            }

            guard installHALListenersLocked(generation: currentGeneration) else {
                NSLog("[CallEndMonitor] Failed to install HAL reset listeners")
                self.callback = nil
                removeHALListenersLocked()
                return -4
            }

            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(
                deadline: .now(),
                repeating: .seconds(1),
                leeway: .milliseconds(150)
            )
            source.setEventHandler { [weak self] in
                guard let self, self.generation == currentGeneration else { return }
                self.poll()
            }
            timer = source
            source.resume()

            NSLog(
                "[CallEndMonitor] Started provider=%@ category=%@",
                providerFamily,
                self.targetCategory
            )
            return resolvedTarget.usedBrowserFallback ? 1 : 0
        }
    }

    /// Synchronous with respect to future callback delivery. The serial queue
    /// barrier ensures no poll still holds the callback when this returns.
    func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopLocked()
        } else {
            queue.sync {
                stopLocked()
            }
        }
    }

    private func stopLocked() {
        generation &+= 1
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
        callback = nil
        removeHALListenersLocked()
        providerFamily = ""
        targetCategory = ""
        preferredBundleID = nil
        refreshHALListenersOnNextPoll = false
    }

    private func poll() {
        guard let callback else { return }
        if refreshHALListenersOnNextPoll {
            guard installHALListenersLocked(generation: generation) else {
                publishInvalidSnapshotLocked()
                return
            }
        }
        let prefixes = bundlePrefixes()
        guard !prefixes.isEmpty else {
            callback(false, false, 0, false, true)
            return
        }

        let runningBundleIDs = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        guard let objectIDs = processObjectIDs() else {
            let appRunning = runningBundleIDs.contains {
                callEndMonitorBundleMatches($0, prefixes: prefixes)
            }
            callback(false, false, 0, appRunning, false)
            return
        }

        guard let observations = collectCallEndProcessObservations(
            objectIDs: objectIDs,
            selfPID: ProcessInfo.processInfo.processIdentifier,
            prefixes: prefixes,
            processPID: processPID,
            processBundleID: { [weak self] objectID, pid in
                self?.processBundleID(objectID, pid: pid)
            },
            boolProperty: { [weak self] objectID, selector in
                self?.boolProperty(objectID, selector: selector)
            }
        ) else {
            publishInvalidSnapshotLocked(appRunning: runningBundleIDs.contains {
                callEndMonitorBundleMatches($0, prefixes: prefixes)
            })
            return
        }
        let snapshot = reconcileCallEndProcessActivity(
            observations: observations,
            runningBundleIDs: runningBundleIDs,
            selfPID: ProcessInfo.processInfo.processIdentifier,
            prefixes: prefixes
        )
        callback(
            snapshot.inputActive,
            snapshot.outputActive,
            snapshot.matchingProcessCount,
            snapshot.appRunning,
            true
        )
    }

    private func processObjectIDs() -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(
            system,
            &address,
            0,
            nil,
            &dataSize
        ) == noErr else {
            return nil
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        if count == 0 {
            return []
        }
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(
            system,
            &address,
            0,
            nil,
            &dataSize,
            &ids
        ) == noErr else {
            return nil
        }
        return ids.filter { $0 != kAudioObjectUnknown }
    }

    private func processPID(_ objectID: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(
            objectID,
            &address,
            0,
            nil,
            &size,
            &pid
        ) == noErr, pid > 0 else {
            return nil
        }
        return pid
    }

    private func processBundleID(_ objectID: AudioObjectID, pid: pid_t) -> String? {
        if let bundleID = NSRunningApplication(
            processIdentifier: pid
        )?.bundleIdentifier {
            return bundleID
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var bundleID: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &bundleID) { pointer in
            AudioObjectGetPropertyData(
                objectID,
                &address,
                0,
                nil,
                &size,
                pointer
            )
        }
        guard status == noErr, let bundleID else {
            return nil
        }
        let value = bundleID as String
        return value.isEmpty ? nil : value
    }

    private func boolProperty(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(
            objectID,
            &address,
            0,
            nil,
            &size,
            &value
        )
        guard status == noErr else {
            return nil
        }
        return value != 0
    }

    /// Prefix matching groups helpers under the one attributed root. Provider
    /// aliases are used only while resolving a missing preferred bundle, never
    /// combined here: input from one application and output from another must
    /// not accidentally arm a synthetic call family.
    private func bundlePrefixes() -> [String] {
        callEndMonitorBundlePrefixes(
            providerFamily: providerFamily,
            preferredBundleID: preferredBundleID,
            targetCategory: targetCategory
        )
    }

    private func resolveDefaultBrowserBundleID() -> String? {
        guard let url = URL(string: "https://meet.google.com"),
              let applicationURL = NSWorkspace.shared.urlForApplication(toOpen: url)
        else {
            return nil
        }
        return Bundle(url: applicationURL)?.bundleIdentifier
    }

    private func publishInvalidSnapshotLocked(appRunning: Bool = false) {
        callback?(false, false, 0, appRunning, false)
    }

    private func installHALListenersLocked(generation listenerGeneration: UInt64) -> Bool {
        removeHALListenersLocked()
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in callEndMonitorHALResetSelectors() {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self,
                      self.generation == listenerGeneration,
                      self.callback != nil else {
                    return
                }
                self.publishInvalidSnapshotLocked()
                if selector == kAudioHardwarePropertyServiceRestarted {
                    // The HAL documents that listeners must be re-established
                    // after a service reset. Reinstall on the next timer turn so
                    // removal never occurs from inside the listener callback.
                    self.refreshHALListenersOnNextPoll = true
                }
            }
            let status = AudioObjectAddPropertyListenerBlock(
                system,
                &address,
                queue,
                block
            )
            guard status == noErr else {
                NSLog(
                    "[CallEndMonitor] Failed to add HAL listener selector=%u status=%d",
                    selector,
                    status
                )
                removeHALListenersLocked()
                refreshHALListenersOnNextPoll = true
                return false
            }
            halListeners.append(CallEndHALListener(address: address, block: block))
        }
        refreshHALListenersOnNextPoll = false
        return true
    }

    private func removeHALListenersLocked() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        for var listener in halListeners {
            AudioObjectRemovePropertyListenerBlock(
                system,
                &listener.address,
                queue,
                listener.block
            )
        }
        halListeners.removeAll()
    }

    /// Deterministic seam for the macOS executable test. Production reset and
    /// route listeners call the same invalid-snapshot publisher.
    func publishResetForTesting() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            publishInvalidSnapshotLocked()
        } else {
            queue.sync {
                publishInvalidSnapshotLocked()
            }
        }
    }
}
