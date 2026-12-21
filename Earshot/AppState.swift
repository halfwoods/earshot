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
    @Published private(set) var recentCalls: [CallNote] = []
    @Published private(set) var progress = CallSession.Progress()
    @Published private(set) var isPaused = false
    /// Nothing at all has been transcribed a minute into the call.
    @Published private(set) var heardNothing = false
    private static let silenceLimit: TimeInterval = 60
    @Published private(set) var lastError: String?

    let settings = AppSettings()
    private var session: CallSession?
    private var callEndWatcher: CallEndWatcher?
    /// Detection prompts currently on screen, by notification route.
    private var prompts: [String: DetectionMachine.Prompt] = [:]
    private var progressTimer: Timer?
    private let worker = CallSession.queue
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
        refreshRecentCalls()
        // Notes can be added, renamed or deleted outside Earshot, so look again
        // each time the menu opens.
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRecentCalls() }
        }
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

    /// Started from the menu, for calls whose notification was missed or that
    /// Earshot didn't notice.
    func transcribeNow() {
        startTranscribing(app: CallDetector.shared.likelyCallApp)
    }

    private func startTranscribing(app: WatchedApp?) {
        guard phase == .watching else { return }
        phase = .starting
        lastError = nil
        SpeechTest.shared.interruptForCall()
        CallDetector.shared.setRecording(true)
        let shown = Array(prompts.keys)
        prompts = [:]
        notices.async { shown.forEach { _ = MeetingNotifier.shared.clear(route: $0) } }
        let appName = app?.name ?? CallTranscript.unknownApp
        let language = settings.language
        worker.async {
            let calendar = CalendarMatcher.match(app: app)
            let session = CallSession(app: appName, calendar: calendar, language: language)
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
        progress = session.progress
        progressTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateProgress() }
        }
        guard let app else { return }
        let watcher = CallEndWatcher { [weak self] _ in self?.stop(callEnded: true) }
        if watcher.start(app: app) {
            callEndWatcher = watcher
        }
    }

    private func updateProgress() {
        guard let session else { return }
        let latest = session.progress
        if latest != progress { progress = latest }
        let silent = latest.lastLine == nil && !isPaused && Date().timeIntervalSince(session.startedAt) > Self.silenceLimit
        if silent != heardNothing { heardNothing = silent }
    }

    func togglePause() {
        guard let session else { return }
        isPaused.toggle()
        session.setPaused(isPaused)
    }

    /// What the menu-bar icon's colour says.
    enum Light {
        case off, transcribing, paused, trouble
    }

    var light: Light {
        guard case .recording = phase else { return .off }
        if progress.recognizerFailed || heardNothing { return .trouble }
        return isPaused ? .paused : .transcribing
    }

    var isIdle: Bool {
        phase == .watching && prompts.isEmpty && !SpeechTest.shared.isRunning && !CallDetector.shared.micActive
    }

    /// `callEnded` is true when the call app hung up, so the next mic use
    /// counts as a new call; a manual stop leaves the current call ignored.
    func stop(callEnded: Bool = false) {
        guard case .recording = phase, let session else { return }
        phase = .saving
        self.session = nil
        callEndWatcher?.stop()
        callEndWatcher = nil
        progressTimer?.invalidate()
        progressTimer = nil
        isPaused = false
        heardNothing = false
        let callsFolder = settings.callsFolder
        let obsidianLinks = settings.usesObsidian
        let summaryLanguage = settings.addsSummaries ? settings.language : nil
        worker.async {
            let transcript = session.finish()
            let result = Result { try NoteWriter.save(transcript, to: callsFolder, obsidianLinks: obsidianLinks) }
            Task { @MainActor in
                CallDetector.shared.setRecording(false)
                if callEnded { CallDetector.shared.callEnded() }
                switch result {
                case .success(let url):
                    session.discardJournal()
                    self.refreshRecentCalls()
                    if let summaryLanguage {
                        self.addSummary(of: transcript, to: url, obsidianLinks: obsidianLinks, language: summaryLanguage)
                    }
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
                self.refreshRecentCalls()
                let body = notes.count == 1
                    ? last.deletingPathExtension().lastPathComponent
                    : "\(notes.count) calls were cut off; their notes are saved."
                self.post(title: "Recovered an unfinished call", body: body, route: notes.count == 1 ? "note:\(last.path)" : nil)
            }
        }
    }

    // MARK: Notes and notices

    /// The note is saved first; the summary joins it when it's ready.
    private func addSummary(of transcript: CallTranscript, to note: URL, obsidianLinks: Bool, language: String) {
        guard !transcript.segments.isEmpty else { return }
        Task.detached {
            guard let summary = await Summarizer.summarize(transcript, language: language) else { return }
            do {
                try NoteWriter.add(summary, to: note, written: NoteWriter.render(transcript, obsidianLinks: obsidianLinks))
            } catch {
                NSLog("[Earshot] Couldn't add the summary: \(error.localizedDescription)")
            }
        }
    }

    private func refreshRecentCalls() {
        guard let root = settings.folderPath, let folder = settings.callsFolder else { return }
        notices.async {
            let calls = CallNote.recent(5, in: folder, root: root)
            Task { @MainActor in
                if calls != self.recentCalls { self.recentCalls = calls }
            }
        }
    }

    func open(_ call: CallNote) {
        open(note: call.url)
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
