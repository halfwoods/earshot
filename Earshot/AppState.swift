import AppKit
import Foundation
import UserNotifications

@MainActor
final class AppState: ObservableObject {
    enum Phase: Equatable {
        case watching
        case starting
        case recording(title: String, since: Date)
        case saving
    }

    @Published private(set) var phase: Phase = .watching
    @Published private(set) var lastNote: URL?
    @Published private(set) var lastError: String?

    let settings = AppSettings()
    private var session: CallSession?
    private var callEndWatcher: CallEndWatcher?
    /// Detection prompts currently on screen, by notification route.
    private var prompts: [String: DetectionMachine.Prompt] = [:]
    private let worker = DispatchQueue(label: "com.halfwoods.earshot.session")
    private let notices = DispatchQueue(label: "com.halfwoods.earshot.notices")

    /// Notification actions arrive through a C callback with no context.
    private static weak var current: AppState?

    init() {
        Self.current = self
        MeetingNotifier.shared.setup(
            callback: Self.onNotificationAction,
            dismissTitle: "Not now",
            startTitle: "Transcribe",
            joinTitle: "Transcribe"
        )
        CallDetector.shared.onAction = { [weak self] action in self?.handle(action) }
        CallDetector.shared.start()
        recoverUnfinishedCalls()
        if !settings.hasCompletedSetup {
            DispatchQueue.main.async { SetupWindow.show(state: self) }
        }
    }

    // MARK: Detection

    private func handle(_ action: DetectionMachine.Action) {
        switch action {
        case .show(let prompt):
            prompts[prompt.id] = prompt
            let title = prompt.isBrowser ? "Call detected in \(prompt.appName)" : "\(prompt.appName) call detected"
            let body = settings.usesObsidian ? "Transcribe it into Obsidian?" : "Transcribe it into your notes?"
            notices.async {
                _ = MeetingNotifier.shared.show(
                    title: title,
                    body: body,
                    route: prompt.id,
                    joinAction: false
                )
            }
        case .withdraw(let promptId):
            prompts[promptId] = nil
            notices.async { _ = MeetingNotifier.shared.clear(route: promptId) }
        }
    }

    private func handleNotification(token: String, route: String) {
        if route.hasPrefix("note:") {
            if token == "start" { open(note: URL(fileURLWithPath: String(route.dropFirst("note:".count)))) }
            return
        }
        guard let prompt = prompts.removeValue(forKey: route) else { return }
        if token == "start" {
            startTranscribing(app: WatchedApp.named(prompt.bundleId))
        } else {
            CallDetector.shared.dismissed(promptId: prompt.id)
        }
    }

    private static let onNotificationAction: NotificationActionCallback = { tokenPtr, routePtr in
        let token = String(cString: tokenPtr)
        let route = String(cString: routePtr)
        DispatchQueue.main.async {
            MainActor.assumeIsolated { AppState.current?.handleNotification(token: token, route: route) }
        }
    }

    // MARK: Transcription

    func startTranscribing(app: WatchedApp?) {
        guard phase == .watching else { return }
        phase = .starting
        lastError = nil
        CallDetector.shared.setRecording(true)
        let appName = app?.name ?? "Call"
        worker.async {
            let calendar = CalendarMatcher.match(app: app)
            let session = CallSession(app: appName, calendar: calendar)
            do {
                try CallSession.requestPermissions()
                try session.start()
                Task { @MainActor in self.didStart(session, app: app) }
            } catch {
                Task { @MainActor in
                    CallDetector.shared.setRecording(false)
                    self.phase = .watching
                    self.report(error.localizedDescription, title: "Earshot couldn't start transcribing")
                }
            }
        }
    }

    private func didStart(_ session: CallSession, app: WatchedApp?) {
        self.session = session
        phase = .recording(title: session.calendar?.title ?? session.app, since: session.startedAt)
        guard let app else { return }
        let watcher = CallEndWatcher { [weak self] _ in self?.stop(callEnded: true) }
        if watcher.start(app: app) {
            callEndWatcher = watcher
        }
    }

    /// `callEnded` is true when the call app hung up, so the next mic use
    /// counts as a new call; a manual stop leaves the current call ignored.
    func stop(callEnded: Bool = false) {
        guard case .recording = phase, let session else { return }
        phase = .saving
        self.session = nil
        callEndWatcher?.stop()
        callEndWatcher = nil
        let callsFolder = settings.callsFolder
        let obsidianLinks = settings.usesObsidian
        worker.async {
            let transcript = session.finish()
            let result = Result { try NoteWriter.save(transcript, to: callsFolder, obsidianLinks: obsidianLinks) }
            Task { @MainActor in
                CallDetector.shared.setRecording(false)
                if callEnded { CallDetector.shared.callEnded() }
                switch result {
                case .success(let url):
                    session.discardJournal()
                    self.lastNote = url
                    self.post(title: "Call saved", body: url.deletingPathExtension().lastPathComponent, route: "note:\(url.path)")
                case .failure(let error):
                    self.report("The note wasn't saved: \(error.localizedDescription)", title: "Earshot couldn't save the call")
                }
                self.phase = .watching
            }
        }
    }

    /// Runs on the session queue, so it finishes before any new call creates
    /// its own journal.
    private func recoverUnfinishedCalls() {
        let callsFolder = settings.callsFolder
        let obsidianLinks = settings.usesObsidian
        worker.async {
            let notes = CallJournal.recoverAll(to: callsFolder, obsidianLinks: obsidianLinks)
            guard let last = notes.last else { return }
            Task { @MainActor in
                self.lastNote = last
                let body = notes.count == 1
                    ? last.deletingPathExtension().lastPathComponent
                    : "\(notes.count) calls were cut off; their notes are saved."
                self.post(title: "Recovered an unfinished call", body: body, route: notes.count == 1 ? "note:\(last.path)" : nil)
            }
        }
    }

    // MARK: Notes and notices

    func openLastNote() {
        if let lastNote { open(note: lastNote) }
    }

    /// Opens the note in Obsidian when it's inside the vault, and in the
    /// default Markdown app otherwise (including in folder mode).
    private func open(note: URL) {
        var components = URLComponents()
        components.scheme = "obsidian"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: note.path)]
        let inVault = settings.usesObsidian && (settings.folderPath.map { note.path.hasPrefix($0) } ?? false)
        if inVault, let url = components.url, NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(note)
        }
    }

    private func report(_ message: String, title: String) {
        lastError = message
        post(title: title, body: message, route: nil)
    }

    private func post(title: String, body: String, route: String?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let route { content.userInfo = ["route": route] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
