import AppKit
import EventKit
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
    /// Notifications are blocked, so calls can only be announced in the menu bar.
    @Published private(set) var notificationsOff = false
    @Published private(set) var upcomingMeetings: [UpcomingMeeting] = []

    let settings = AppSettings()
    private var session: CallSession?
    private var callEndWatcher: CallEndWatcher?
    /// Detection prompts currently on screen, by notification route. Also
    /// shown in the menu, in case the notification was missed or blocked.
    @Published private(set) var prompts: [String: DetectionMachine.Prompt] = [:]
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
        refreshUpcomingMeetings()
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            guard (note.object as? NSWindow)?.className.contains("MenuBarExtra") == true else { return }
            MainActor.assumeIsolated { self?.panelOpened() }
        }
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshUpcomingMeetings() }
        }
        checkNotifications()
        DispatchQueue.main.async { if self.settings.showsInDock { self.settings.applyDockVisibility() } }
        if !settings.hasCompletedSetup {
            DispatchQueue.main.async { SetupWindow.show(state: self) }
        }
    }

    // MARK: Detection

    private func handle(_ action: DetectionMachine.Action) {
        switch action {
        case .show(let prompt):
            prompts[prompt.id] = prompt
            let title = prompt.title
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

    /// The call shown in the menu while its notification is up.
    var detectedPrompt: DetectionMachine.Prompt? {
        prompts.values.max { $0.id < $1.id }
    }

    /// Answers a detected call from the menu instead of its notification.
    func answer(_ prompt: DetectionMachine.Prompt, transcribe: Bool) {
        notices.async { _ = MeetingNotifier.shared.clear(route: prompt.id) }
        handleNotification(token: transcribe ? "start" : "dismiss", route: prompt.id)
    }

    private func checkNotifications() {
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            notificationsOff = settings.authorizationStatus == .denied || settings.alertStyle == .none
        }
    }

    func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? "com.halfwoods.earshot"
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func handleNotification(token: String, route: String) {
        if route.hasPrefix("note:") {
            let note = URL(fileURLWithPath: String(route.dropFirst("note:".count)))
            switch token {
            case "summary": open(note: note, heading: "Summary")
            case "transcript": open(note: note, heading: NoteWriter.hasSummary(note) ? "Transcript" : nil)
            case "reveal": NSWorkspace.shared.activateFileViewerSelecting([note])
            case "start": open(note: note)
            default: break
            }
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

    /// Started from an upcoming meeting in the menu, so the note uses that
    /// invite even when the call starts early or late. The meeting's call app
    /// is watched for the hang-up when no app is using the mic yet. The call
    /// is joined too when the invite has a link.
    func transcribe(_ meeting: UpcomingMeeting) {
        let app = CallDetector.shared.likelyCallApp ?? meeting.callApps
            .filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
            .lazy.compactMap(WatchedApp.named).first
        startTranscribing(app: app, calendar: meeting.match)
        if let link = meeting.joinURL {
            let appLink = CalendarMatcher.appLink(for: link).flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) == nil ? nil : $0 }
            NSWorkspace.shared.open(appLink ?? link)
        }
    }

    private func startTranscribing(app: WatchedApp?, calendar chosen: CalendarMatch? = nil) {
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
            let calendar = chosen ?? CalendarMatcher.match(app: app)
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
        let watcher = CallEndWatcher(theyLastSpoke: { [session] in session.theyLastSpoke }) { [weak self] _ in self?.stop(callEnded: true) }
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

    /// The call's transcript so far, as the note will show it; empty when
    /// nothing has been transcribed or no call is running.
    func conversationSoFar() -> String {
        guard let session else { return "" }
        let transcript = session.transcriptSoFar()
        return transcript.segments.isEmpty ? "" : NoteWriter.conversation(transcript).joined(separator: "\n")
    }

    struct LiveTranscript {
        var items: [NoteWriter.ConversationItem] = []
        /// What each side is saying right now, before it becomes a line.
        var mine: String?
        var theirs: String?
    }

    /// The call so far, for the window shown during it.
    func liveTranscript() -> LiveTranscript? {
        guard let session else { return nil }
        let partials = session.partials
        return LiveTranscript(items: NoteWriter.conversationItems(session.transcriptSoFar()), mine: partials[.me], theirs: partials[.them])
    }

    /// Who "Them" is on a one-to-one call, from the calendar invite.
    var otherPersonName: String? {
        NoteWriter.otherPerson(in: session?.calendar)
    }

    func copyTranscriptSoFar() {
        let text = conversationSoFar()
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func togglePause() {
        guard let session else { return }
        isPaused.toggle()
        session.setPaused(isPaused)
    }

    /// What the menu-bar icon's colour says.
    enum Light {
        case off, detected, transcribing, paused, trouble
    }

    var light: Light {
        guard case .recording = phase else { return phase == .watching && !prompts.isEmpty ? .detected : .off }
        if progress.recognizerFailed || heardNothing { return .trouble }
        return isPaused ? .paused : .transcribing
    }

    var isIdle: Bool {
        !isTranscribing && prompts.isEmpty && !CallDetector.shared.micActive
    }

    /// A call or the setup test is using Earshot's capture right now.
    var isTranscribing: Bool {
        phase != .watching || SpeechTest.shared.isRunning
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
                    // With summaries on, the notification waits for the summary so
                    // its View summary button has something to show.
                    Task {
                        var hasSummary = false
                        if let summaryLanguage {
                            hasSummary = await Self.addSummary(of: transcript, to: url, obsidianLinks: obsidianLinks, language: summaryLanguage)
                        }
                        self.postSaved(url, title: "Call saved", hasSummary: hasSummary)
                    }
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
                if notes.count == 1 {
                    self.postSaved(last, title: "Recovered an unfinished call", hasSummary: false)
                } else {
                    self.post(title: "Recovered unfinished calls", body: "\(notes.count) calls were cut off; their notes are saved.", route: nil)
                }
            }
        }
    }

    // MARK: Notes and notices

    /// The note is saved first; the summary joins it when it's ready.
    /// Whether a summary was added to the note.
    private nonisolated static func addSummary(of transcript: CallTranscript, to note: URL, obsidianLinks: Bool, language: String) async -> Bool {
        guard !transcript.segments.isEmpty,
              let summary = await Summarizer.summarize(transcript, language: language) else { return false }
        do {
            return try NoteWriter.add(summary, to: note, written: NoteWriter.render(transcript, obsidianLinks: obsidianLinks))
        } catch {
            NSLog("[Earshot] Couldn't add the summary: \(error.localizedDescription)")
            return false
        }
    }

    /// Notes and calendars change outside Earshot, so look again each time
    /// the menu-bar panel opens.
    func panelOpened() {
        refreshRecentCalls()
        refreshUpcomingMeetings()
        checkNotifications()
    }

    private func refreshUpcomingMeetings() {
        notices.async {
            let meetings = CalendarMatcher.upcoming()
            Task { @MainActor in
                if meetings != self.upcomingMeetings { self.upcomingMeetings = meetings }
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

    /// The calls folder only exists after the first call, so fall back to its parent.
    func openNotesFolder() {
        guard let root = settings.folderPath else { return }
        let folder = settings.callsFolder.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        NSWorkspace.shared.open(folder ?? URL(fileURLWithPath: root))
    }

    /// Opens the note in Obsidian when it's inside the vault, and in the
    /// default Markdown app otherwise (including in folder mode).
    private func open(note: URL, heading: String? = nil) {
        NSWorkspace.shared.open(obsidianURL(for: note, heading: heading) ?? note)
    }

    /// nil when the note isn't in the Obsidian vault or Obsidian isn't installed.
    private func obsidianURL(for note: URL, heading: String? = nil) -> URL? {
        guard settings.usesObsidian, let vault = settings.folderPath, note.path.hasPrefix(vault),
              let url = NoteWriter.obsidianURL(for: note, heading: heading),
              NSWorkspace.shared.urlForApplication(toOpen: url) != nil else { return nil }
        return url
    }

    private func postSaved(_ note: URL, title: String, hasSummary: Bool) {
        let category = obsidianURL(for: note) == nil ? MeetingNotifier.savedFileCategoryId
            : hasSummary ? MeetingNotifier.savedWithSummaryCategoryId : MeetingNotifier.savedCategoryId
        post(title: title, body: note.deletingPathExtension().lastPathComponent, route: "note:\(note.path)", category: category)
    }

    private func report(_ message: String, title: String) {
        lastError = message
        post(title: title, body: message, route: nil)
    }

    private func post(title: String, body: String, route: String?, category: String? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let category { content.categoryIdentifier = category }
        if let route { content.userInfo = ["route": route] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
