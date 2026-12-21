import AppKit
import Foundation
import UserNotifications

let callPromptNotificationIdentifierNamespace = "EARSHOT_CALL_PROMPT:"
let callPromptNotificationCategoryIdentifiers: Set<String> = [
    "EARSHOT_MEETING_DETECTED",
    "EARSHOT_CALENDAR_JOIN_REMINDER",
    "EARSHOT_CALENDAR_START_REMINDER",
]

func staleCallPromptNotificationIdentifiers(
    _ notifications: [(identifier: String, categoryIdentifier: String)],
    currentInstancePrefix: String
) -> [String] {
    notifications.compactMap { notification in
        guard !notification.identifier.hasPrefix(currentInstancePrefix) else {
            return nil
        }
        let isVersionedCallPrompt = notification.identifier
            .hasPrefix(callPromptNotificationIdentifierNamespace)
        let isLegacyCallPrompt = callPromptNotificationCategoryIdentifiers
            .contains(notification.categoryIdentifier)
        return (isVersionedCallPrompt || isLegacyCallPrompt)
            ? notification.identifier
            : nil
    }
}

// MARK: - Callback type

/// Invoked when the user acts on a notification. `token` is a stable action verb
/// ("start" or "dismiss") — never the localized button title — and `route` is
/// the opaque, versioned occurrence identity the banner was posted with, so
/// the caller can dispatch without re-deriving it.
public typealias NotificationActionCallback = @convention(c) (
    UnsafePointer<CChar>, UnsafePointer<CChar>
) -> Void

// MARK: - MeetingNotifier

/// Native macOS notifications for both passive meeting detection and calendar
/// reminders. This uses `UNUserNotificationCenter`
/// so banners carry real action buttons and surface over a frontmost call.
///
/// Authorization, the delegate, and the action categories are configured once
/// via `setup`; `show` posts a banner tagged with a `route`. The delegate
/// forwards (action verb, route) to the caller, which dispatches to the matching
/// start/join/dismiss path.
final class MeetingNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = MeetingNotifier()

    private var actionCallback: NotificationActionCallback?
    private let operationTimeout: DispatchTimeInterval = .seconds(2)
    private let routeAttempts = RouteAttemptRegistry()
    private let actionCallbackQueue = DispatchQueue(
        label: "com.halfwoods.earshot.meeting-notifier.actions",
        qos: .userInitiated
    )

    private let detectionCategoryId = "EARSHOT_MEETING_DETECTED"
    private let calendarJoinCategoryId = "EARSHOT_CALENDAR_JOIN_REMINDER"
    private let calendarStartCategoryId = "EARSHOT_CALENDAR_START_REMINDER"
    private let startActionId = "EARSHOT_START_RECORDING"
    private let joinActionId = "EARSHOT_JOIN"
    private let dismissActionId = "EARSHOT_DISMISS"
    private let viewSummaryActionId = "EARSHOT_VIEW_SUMMARY"
    private let viewTranscriptActionId = "EARSHOT_VIEW_TRANSCRIPT"
    private let openNoteActionId = "EARSHOT_OPEN_NOTE"
    private let revealActionId = "EARSHOT_SHOW_IN_FINDER"
    /// "Call saved" notifications. A note in an Obsidian vault can open at a
    /// heading; a note in a plain folder can only open whole.
    static let savedCategoryId = "EARSHOT_CALL_SAVED"
    static let savedWithSummaryCategoryId = "EARSHOT_CALL_SAVED_SUMMARY"
    static let savedFileCategoryId = "EARSHOT_CALL_SAVED_FILE"
    private let routeKey = "route"

    // `UNUserNotificationCenter.current()` aborts the process with
    // NSInternalInconsistencyException ("bundleProxyForCurrentProcess is nil")
    // when there is no surrounding `.app` bundle — for example a bare
    // debug binary run outside its app bundle.
    // A bundled, signed build always has a bundle identifier; the bare dev
    // binary has none. Gate every notification-center entry point on this so
    // dev builds degrade to "no native notifications" instead of crashing on
    // launch.
    private static let isBundled = Bundle.main.bundleIdentifier != nil

    private override init() {}

    @discardableResult
    func clear(route: String) -> Bool {
        guard MeetingNotifier.isBundled, !route.isEmpty else { return false }
        let center = UNUserNotificationCenter.current()
        let identifiers = routeAttempts.clear(route: route)
        if !identifiers.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: identifiers)
            center.removeDeliveredNotifications(withIdentifiers: identifiers)
        }
        return true
    }

    private func clearTimedOutAttempt(
        route: String,
        attempt: UInt64,
        identifier: String,
        center: UNUserNotificationCenter
    ) {
        let identifier = routeAttempts.withdraw(
            route: route,
            attempt: attempt,
            identifier: identifier
        )
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    private func authorizationAllowsDelivery(
        _ center: UNUserNotificationCenter
    ) -> Bool {
        let completed = DispatchSemaphore(value: 0)
        let allowed = SynchronizedValue(false)
        center.getNotificationSettings { settings in
            let isAllowed: Bool
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                isAllowed = true
            case .denied, .notDetermined:
                isAllowed = false
            @unknown default:
                isAllowed = false
            }
            allowed.set(isAllowed)
            completed.signal()
        }

        guard completed.wait(timeout: .now() + operationTimeout) == .success else {
            NSLog("[MeetingNotifier] Timed out while reading notification authorization")
            return false
        }
        guard allowed.get() else {
            NSLog("[MeetingNotifier] Notification delivery is not authorized")
            return false
        }
        return true
    }

    func setup(
        callback: @escaping NotificationActionCallback,
        dismissTitle: String,
        startTitle: String,
        joinTitle: String
    ) {
        actionCallback = callback

        guard MeetingNotifier.isBundled else {
            NSLog("[MeetingNotifier] No app bundle (dev binary) — skipping notification setup")
            return
        }

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        clearPersistedCallPromptNotifications(center)
        registerCategories(
            dismissTitle: dismissTitle,
            startTitle: startTitle,
            joinTitle: joinTitle
        )

        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error = error {
                NSLog("[MeetingNotifier] Authorization error: %@", error.localizedDescription)
            }
            NSLog("[MeetingNotifier] Notification authorization granted=%d", granted ? 1 : 0)
        }
    }

    /// Notification Center retains delivered banners across process restarts,
    /// while the in-memory route registry intentionally does not. Every
    /// process gets a unique identifier prefix, so asynchronous startup cleanup
    /// can withdraw all older Earshot call prompts without racing and deleting
    /// a new request posted by this process.
    private func clearPersistedCallPromptNotifications(
        _ center: UNUserNotificationCenter
    ) {
        let currentPrefix = routeAttempts.currentInstancePrefix
        center.getPendingNotificationRequests { requests in
            let stale = staleCallPromptNotificationIdentifiers(
                requests.map {
                    (
                        identifier: $0.identifier,
                        categoryIdentifier: $0.content.categoryIdentifier
                    )
                },
                currentInstancePrefix: currentPrefix
            )
            if !stale.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: stale)
            }
        }
        center.getDeliveredNotifications { notifications in
            let stale = staleCallPromptNotificationIdentifiers(
                notifications.map {
                    (
                        identifier: $0.request.identifier,
                        categoryIdentifier: $0.request.content.categoryIdentifier
                    )
                },
                currentInstancePrefix: currentPrefix
            )
            if !stale.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: stale)
            }
        }
    }

    func registerCategories(dismissTitle: String, startTitle: String, joinTitle: String) {
        guard MeetingNotifier.isBundled else { return }
        let center = UNUserNotificationCenter.current()

        let dismiss = UNNotificationAction(
            identifier: dismissActionId,
            title: dismissTitle,
            options: []
        )
        let detection = UNNotificationCategory(
            identifier: detectionCategoryId,
            actions: [
                UNNotificationAction(
                    identifier: startActionId,
                    title: startTitle,
                    options: [.foreground]
                ),
                dismiss,
            ],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        let calendarJoin = UNNotificationCategory(
            identifier: calendarJoinCategoryId,
            actions: [
                UNNotificationAction(
                    identifier: joinActionId,
                    title: joinTitle,
                    options: [.foreground]
                ),
                dismiss,
            ],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        let calendarStart = UNNotificationCategory(
            identifier: calendarStartCategoryId,
            actions: [
                UNNotificationAction(
                    identifier: startActionId,
                    title: startTitle,
                    options: [.foreground]
                ),
                dismiss,
            ],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        func action(_ identifier: String, _ title: String) -> UNNotificationAction {
            UNNotificationAction(identifier: identifier, title: title, options: [])
        }
        let summary = action(viewSummaryActionId, "View summary")
        let transcript = action(viewTranscriptActionId, "View transcript")
        let reveal = action(revealActionId, "Show in Finder")
        let saved = [
            UNNotificationCategory(identifier: Self.savedCategoryId, actions: [transcript, reveal], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.savedWithSummaryCategoryId, actions: [summary, transcript, reveal], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.savedFileCategoryId, actions: [action(openNoteActionId, "Open note"), reveal], intentIdentifiers: []),
        ]
        center.setNotificationCategories(Set([detection, calendarJoin, calendarStart] + saved))
    }

    func show(title: String, body: String, route: String, joinAction: Bool) -> Bool {
        guard MeetingNotifier.isBundled else {
            NSLog("[MeetingNotifier] No app bundle — native notification unavailable")
            return false
        }
        guard !route.isEmpty else {
            NSLog("[MeetingNotifier] Refusing notification without a route identity")
            return false
        }

        let center = UNUserNotificationCenter.current()
        guard authorizationAllowsDelivery(center) else { return false }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if route.hasPrefix("calendar:") {
            content.categoryIdentifier =
                joinAction ? calendarJoinCategoryId : calendarStartCategoryId
        } else {
            content.categoryIdentifier = detectionCategoryId
        }
        content.userInfo = [routeKey: route]

        // Replace any prior fallback for this exact occurrence. This removes
        // both already-delivered and pending retries before enqueueing the
        // current copy.
        clear(route: route)
        let attempt = routeAttempts.begin(route: route)

        // nil trigger → deliver immediately.
        let request = UNNotificationRequest(
            identifier: attempt.identifier,
            content: content,
            trigger: nil
        )

        let completed = DispatchSemaphore(value: 0)
        let succeeded = SynchronizedValue(false)
        let timedOut = SynchronizedValue(false)
        center.add(request) { error in
            if let error = error {
                NSLog("[MeetingNotifier] Failed to post notification: %@", error.localizedDescription)
            }

            let completion = self.routeAttempts.finish(
                route: route,
                attempt: attempt.generation,
                identifier: attempt.identifier,
                enqueueSucceeded: error == nil
            )
            switch completion {
            case .accepted:
                succeeded.set(true)
            case .withdraw(let identifier):
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
                succeeded.set(false)
            }

            // A timeout is a failed enqueue from the caller's perspective. If the
            // system completes late, withdraw that late request so it cannot
            // appear after native state has released or retried the prompt.
            if timedOut.get() {
                self.clearTimedOutAttempt(
                    route: route,
                    attempt: attempt.generation,
                    identifier: attempt.identifier,
                    center: center
                )
            }
            completed.signal()
        }

        guard completed.wait(timeout: .now() + operationTimeout) == .success else {
            timedOut.set(true)
            clearTimedOutAttempt(
                route: route,
                attempt: attempt.generation,
                identifier: attempt.identifier,
                center: center
            )
            NSLog("[MeetingNotifier] Timed out while enqueueing notification")
            return false
        }
        if !succeeded.get() {
            clearTimedOutAttempt(
                route: route,
                attempt: attempt.generation,
                identifier: attempt.identifier,
                center: center
            )
        }
        return succeeded.get()
    }

    // Present even when Earshot itself is frontmost (the user may have tabbed
    // back to it); without this the banner is suppressed for the active app.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let route = response.notification.request.content.userInfo[routeKey] as? String ?? ""
        clear(route: route)
        let responseIdentifier = response.notification.request.identifier
        center.removePendingNotificationRequests(withIdentifiers: [responseIdentifier])
        center.removeDeliveredNotifications(withIdentifiers: [responseIdentifier])
        let token: String
        switch response.actionIdentifier {
        case viewSummaryActionId:
            token = "summary"
        case viewTranscriptActionId:
            token = "transcript"
        case revealActionId:
            token = "reveal"
        case startActionId, joinActionId, openNoteActionId, UNNotificationDefaultActionIdentifier:
            // An explicit action button or a tap on the banner body both mean "yes".
            token = "start"
        default:
            // Dismiss button, swipe-away, or Clear All.
            token = "dismiss"
        }
        let callback = actionCallback
        actionCallbackQueue.async {
            token.withCString { tokenPtr in
                route.withCString { routePtr in
                    callback?(tokenPtr, routePtr)
                }
            }
        }
        completionHandler()
    }
}

/// Small lock-backed box used by notification-center callbacks while the
/// caller synchronously waits for a bounded result.
private final class SynchronizedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ value: Value) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
}

struct RouteNotificationAttempt: Equatable {
    let generation: UInt64
    let identifier: String
}

enum RouteAttemptCompletion: Equatable {
    case accepted
    case withdraw(String)
}

private struct RouteAttemptState {
    var currentGeneration: UInt64
    var identifiers: [UInt64: String]
}

/// Tracks every pending or delivered request identifier for an exact route.
/// Each enqueue generation uses a unique Notification Center identifier, so a
/// late completion can withdraw only itself and can never overwrite or delete
/// a newer retry for the same occurrence.
final class RouteAttemptRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var nextAttempt: UInt64 = 0
    private var attempts: [String: RouteAttemptState] = [:]
    let currentInstancePrefix =
        "\(callPromptNotificationIdentifierNamespace)\(UUID().uuidString):"

    func begin(route: String) -> RouteNotificationAttempt {
        lock.lock()
        defer { lock.unlock() }
        nextAttempt &+= 1
        let generation = nextAttempt
        let identifier = "\(currentInstancePrefix)\(route):\(generation)"
        var state = attempts[route] ?? RouteAttemptState(
            currentGeneration: generation,
            identifiers: [:]
        )
        state.currentGeneration = generation
        state.identifiers[generation] = identifier
        attempts[route] = state
        return RouteNotificationAttempt(
            generation: generation,
            identifier: identifier
        )
    }

    func clear(route: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return attempts
            .removeValue(forKey: route)?
            .identifiers
            .sorted { $0.key < $1.key }
            .map(\.value) ?? []
    }

    /// Complete one enqueue while atomically validating its generation.
    ///
    /// An exact clear removes the generation before withdrawing Notification
    /// Center state. If `add` completes afterward, the missing generation
    /// causes this method to withdraw that late request again. A different
    /// generation belongs to a newer retry, so the old completion is rejected
    /// without touching that retry's unique identifier.
    func finish(
        route: String,
        attempt: UInt64,
        identifier: String,
        enqueueSucceeded: Bool,
    ) -> RouteAttemptCompletion {
        lock.lock()
        defer { lock.unlock() }
        guard var state = attempts[route] else {
            return .withdraw(identifier)
        }
        let isCurrent = state.currentGeneration == attempt
        if isCurrent && enqueueSucceeded {
            return .accepted
        }
        state.identifiers.removeValue(forKey: attempt)
        if state.identifiers.isEmpty {
            attempts.removeValue(forKey: route)
        } else {
            attempts[route] = state
        }
        return .withdraw(identifier)
    }

    /// Forget one failed/timed-out generation and return its unique identifier
    /// for exact Notification Center withdrawal. The caller-supplied identity
    /// is retained even if an explicit clear already removed registry state.
    func withdraw(route: String, attempt: UInt64, identifier: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        guard var state = attempts[route] else {
            return identifier
        }
        state.identifiers.removeValue(forKey: attempt)
        if state.identifiers.isEmpty {
            attempts.removeValue(forKey: route)
        } else {
            attempts[route] = state
        }
        return identifier
    }
}
// MARK: - Prompt Window Presentation

private final class PromptWindowPresentationGate: @unchecked Sendable {
    private enum State {
        case pending
        case started
        case cancelled
    }

    private let lock = NSLock()
    private var state = State.pending

    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard case .pending = state else { return false }
        state = .started
        return true
    }

    /// Returns true when presentation already started and therefore cannot
    /// become a late, unacknowledged window.
    func cancelUnlessStarted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .started = state {
            return true
        }
        state = .cancelled
        return false
    }
}
