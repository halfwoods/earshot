import Foundation
import AppKit

// MARK: - Callback type

/// Args: (bundle_id C string, event_type C string)
/// event_type: "launched" | "terminated" | "activated" | "already_running"
public typealias AppEventCallback = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Void

// MARK: - AppWatcher

/// Monitors NSWorkspace for meeting/dialer app launches, terminations, and
/// foreground activations. Event-driven via NotificationCenter — zero CPU
/// when idle. Separate from AudioCapture to keep concerns decoupled.
final class AppWatcher {
    static let shared = AppWatcher()

    private var callback: AppEventCallback?
    private var watchedBundleIds: Set<String> = []
    private var isRunning = false

    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var activateObserver: NSObjectProtocol?
    /// Background queue for notification delivery. Avoids blocking the main
    /// thread with Mutex contention in the callback. NSWorkspace
    /// notifications don't require the main thread when no UI work is done.
    private let observerQueue = OperationQueue()

    private init() {}

    func start(bundleIdsCsv: String, cb: @escaping AppEventCallback) -> Int32 {
        guard !isRunning else { return -1 }
        callback = cb
        isRunning = true

        watchedBundleIds = Set(
            bundleIdsCsv.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        )

        NSLog("[AppWatcher] Monitoring %d bundle IDs", watchedBundleIds.count)

        registerObservers()
        scanRunningApps()

        return 0
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false

        // Nil callback before removing observers — an in-flight notification
        // on the background queue may still deliver after removeObservers().
        callback = nil
        removeObservers()
        watchedBundleIds.removeAll()
    }

    func updateWatchList(bundleIdsCsv: String) {
        watchedBundleIds = Set(
            bundleIdsCsv.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        )
        NSLog("[AppWatcher] Watch list updated: %d bundle IDs", watchedBundleIds.count)
    }

    // MARK: - NSWorkspace Observers

    private func registerObservers() {
        let center = NSWorkspace.shared.notificationCenter

        launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: observerQueue
        ) { [weak self] notification in
            self?.handleAppEvent(notification: notification, eventType: "launched")
        }

        terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: observerQueue
        ) { [weak self] notification in
            self?.handleAppEvent(notification: notification, eventType: "terminated")
        }

        activateObserver = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: observerQueue
        ) { [weak self] notification in
            self?.handleAppEvent(notification: notification, eventType: "activated")
        }
    }

    private func removeObservers() {
        let center = NSWorkspace.shared.notificationCenter
        if let obs = launchObserver { center.removeObserver(obs) }
        if let obs = terminateObserver { center.removeObserver(obs) }
        if let obs = activateObserver { center.removeObserver(obs) }
        launchObserver = nil
        terminateObserver = nil
        activateObserver = nil
    }

    // MARK: - Event Handling

    private func handleAppEvent(notification: Notification, eventType: String) {
        guard isRunning else { return }
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleId = app.bundleIdentifier else { return }

        // Activation events flow for EVERY app so the coordinator can track
        // the genuinely frontmost app (the browser-meeting heuristic needs
        // "is a browser frontmost", and a watched-only stream goes stale the
        // moment the user switches to an unwatched app). Launch/terminate
        // stay filtered to the allowlist.
        if eventType != "activated" {
            guard watchedBundleIds.contains(bundleId) else { return }
            NSLog("[AppWatcher] %@ %@", bundleId, eventType)
        }
        sendCallback(bundleId: bundleId, eventType: eventType)
    }

    private func scanRunningApps() {
        for app in NSWorkspace.shared.runningApplications {
            guard let bundleId = app.bundleIdentifier else { continue }
            if watchedBundleIds.contains(bundleId) {
                NSLog("[AppWatcher] Already running: %@", bundleId)
                sendCallback(bundleId: bundleId, eventType: "already_running")
            }
        }
        // Seed frontmost-app tracking: no activation notification fires until
        // the user switches apps, so report the current frontmost app once.
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           let bundleId = frontmost.bundleIdentifier {
            sendCallback(bundleId: bundleId, eventType: "activated")
        }
    }

    /// Invoke the callback synchronously. The C string pointers are
    /// valid only within the nested withCString closures — the callback
    /// MUST copy them into owned Strings before returning. Do not dispatch
    /// this call asynchronously or store the pointers.
    private func sendCallback(bundleId: String, eventType: String) {
        guard let cb = callback else { return }
        bundleId.withCString { bundleIdPtr in
            eventType.withCString { eventTypePtr in
                cb(bundleIdPtr, eventTypePtr)
            }
        }
    }
}
