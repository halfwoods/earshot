import AppKit
import SwiftUI
import UserNotifications

// MARK: - Sections shared by Settings and the setup walkthrough

struct NotesSection: View {
    @ObservedObject var settings: AppSettings
    @State private var knownVaults = AppSettings.obsidianVaults()
    @State private var obsidianInstalled = AppSettings.obsidianInstalled
    @State private var vaultMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Earshot saves each call as a Markdown note: a plain text file you can read in Earshot, Obsidian or any text editor.")
            Picker("Save notes to", selection: Binding(
                get: { settings.destination },
                set: { choose($0) }
            )) {
                Text("An Obsidian vault").tag(AppSettings.Destination.obsidian)
                Text("A folder").tag(AppSettings.Destination.folder)
            }
            .pickerStyle(.segmented)

            if settings.usesObsidian, !obsidianInstalled || knownVaults.isEmpty {
                obsidianHelp
            }

            if settings.usesObsidian, !knownVaults.isEmpty {
                Picker("Vault", selection: Binding(
                    get: { settings.folderPath ?? "" },
                    set: { settings.folderPath = $0.isEmpty ? nil : $0 }
                )) {
                    Text("Choose a vault").tag("")
                    ForEach(knownVaults, id: \.path) { vault in
                        Text(vault.lastPathComponent).tag(vault.path)
                    }
                    if let path = settings.folderPath, !knownVaults.contains(where: { $0.path == path }) {
                        Text((path as NSString).lastPathComponent).tag(path)
                    }
                }
            }
            HStack {
                Text(settings.folderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? (settings.usesObsidian ? "No vault chosen" : "No folder chosen"))
                    .foregroundStyle(settings.folderPath == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(settings.folderPath ?? "")
                if let path = settings.folderPath {
                    CopyButton(text: path, label: "Copy path", iconOnly: true)
                }
                Spacer()
                Button(settings.usesObsidian && !knownVaults.isEmpty ? "Other folder…" : "Choose folder…") { settings.chooseFolder() }
            }
            if settings.usesObsidian {
                HStack {
                    Text("Folder for calls")
                    TextField("Folder for calls", text: $settings.subfolder)
                        .labelsHidden()
                }
                Text("Notes go in \(settings.subfolder.isEmpty ? "the top of the vault" : "“\(settings.subfolder)” inside the vault"), created on the first call, with attendees as links. No Obsidian plugin is needed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("Notes go straight into this folder, created on the first call. Read them in Earshot (**Show all** in the menu), or in any app that opens a folder of Markdown files, such as iA Writer, Typora, Zettlr or VS Code.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Toggle("Also add each call to Apple Notes", isOn: $settings.copiesToAppleNotes)
                .padding(.top, 6)
            Text("In an “Earshot” folder in Notes, with the summary and transcript, so they sync wherever your Notes do, such as iCloud. macOS asks once to let Earshot use Notes.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            obsidianInstalled = AppSettings.obsidianInstalled
            knownVaults = AppSettings.obsidianVaults()
        }
    }

    /// For people new to Obsidian: where to get it, and a vault made for them.
    private var obsidianHelp: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if !obsidianInstalled {
                    Label("Obsidian is a free notes app that turns these calls into linked pages for each person.", systemImage: "link")
                    HStack {
                        Button("Get Obsidian") { NSWorkspace.shared.open(URL(string: "https://obsidian.md/download")!) }
                        Text("Then come back here.").font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Label("New to Obsidian? Earshot can make a vault for your calls: a folder Obsidian keeps its notes in.", systemImage: "sparkles")
                }
                HStack {
                    Button("Make a vault for my calls", action: makeVault)
                        .disabled(!obsidianInstalled)
                    Text("Creates an Earshot folder in Documents and opens it in Obsidian.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let vaultMessage {
                    Text(.init(vaultMessage)).font(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private func makeVault() {
        do {
            switch try settings.makeObsidianVault() {
            case .opened:
                vaultMessage = "Done. Your calls will go in **Earshot** in Obsidian."
            case .openByHand:
                vaultMessage = "Made **Documents/Earshot**. Obsidian is already open, so in Obsidian choose **Manage vaults → Open folder as vault** and pick it."
            }
            knownVaults = AppSettings.obsidianVaults()
        } catch {
            vaultMessage = "Couldn't make the vault: \(error.localizedDescription)"
        }
    }

    /// Switching starts from a sensible folder for the new choice rather than
    /// keeping a vault as a plain folder, or the other way round.
    private func choose(_ destination: AppSettings.Destination) {
        guard destination != settings.destination else { return }
        settings.destination = destination
        switch destination {
        case .obsidian:
            settings.folderPath = knownVaults.count == 1 ? knownVaults[0].path : nil
        case .folder:
            settings.folderPath = AppSettings.defaultFolder.path
        }
    }
}

struct CalendarSection: View {
    @State private var hasAccess = CalendarMatcher.hasAccess
    @State private var calendarCount = CalendarMatcher.calendarCount

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Earshot reads **Apple Calendar** to name each note after the meeting and link its attendees. It works with Google, Outlook and Exchange calendars only once they're added to Apple Calendar.")
            Text("Call detection works without a calendar. Without one, notes are named after the call app and list no attendees.")
                .font(.callout)
                .foregroundStyle(.secondary)
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Label("1. Add your work calendar account to your Mac", systemImage: "person.crop.circle.badge.plus")
                    Text("System Settings → Internet Accounts → add Google or Microsoft Exchange, then turn on Calendars. Check that your meetings appear in the Calendar app.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Open Internet Accounts") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension")!)
                    }
                    Divider()
                    Label("2. Let Earshot read your calendar", systemImage: "calendar")
                    if hasAccess {
                        Label("Allowed. \(calendarCount) calendar\(calendarCount == 1 ? "" : "s") found.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else if CalendarMatcher.accessDenied {
                        Text("Calendar access is off. Turn it on in System Settings → Privacy & Security → Calendars.")
                            .font(.callout)
                        Button("Open Privacy settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
                        }
                    } else {
                        Button("Allow calendar access") {
                            Task {
                                hasAccess = await CalendarMatcher.requestAccess()
                                calendarCount = CalendarMatcher.calendarCount
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
        }
    }
}

struct PermissionsSection: View {
    @State private var mic = checkMicPermission() == 0
    @State private var systemAudio = checkSystemAudioPermission() == 0
    @State private var speech = checkSpeechPermission() == 0
    @State private var notifications = false
    @State private var asking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("macOS asks before an app can hear a call. Earshot only listens after you choose **Transcribe**, and audio never leaves your Mac or touches the disk.")
            row("Notifications", detail: "To offer Transcribe when a call starts", granted: notifications)
            row("Microphone", detail: "Your side of the call", granted: mic)
            row("System audio recording", detail: "The other side of the call", granted: systemAudio)
            row("Speech recognition", detail: "Apple's on-device transcription", granted: speech)
            HStack {
                Button(asking ? "Asking…" : "Allow access") { requestAll() }
                    .disabled(asking || (mic && systemAudio && speech && notifications))
                Button("Open Privacy settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security")!)
                }
            }
        }
        .task { await refresh() }
    }

    private func row(_ title: String, detail: String, granted: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? .green : .secondary)
            VStack(alignment: .leading) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func requestAll() {
        asking = true
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            await Task.detached { try? CallSession.requestPermissions() }.value
            await refresh()
            asking = false
        }
    }

    private func refresh() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notifications = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
        mic = checkMicPermission() == 0
        systemAudio = checkSystemAudioPermission() == 0
        speech = checkSpeechPermission() == 0
    }
}

struct SpeechTestSection: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var test: SpeechTest
    @State private var languages: [SpeechLanguage] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Language on calls", selection: $settings.language) {
                if !languages.contains(where: { $0.id == settings.language }) {
                    Text(SpeechLanguage.name(of: settings.language)).tag(settings.language)
                }
                ForEach(languages) { Text($0.name).tag($0.id) }
            }
            .disabled(test.isRunning)
            Text("Try it before your first call. The test uses the same transcription as a call and saves nothing. A new language may take a minute to download.")
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    side("You", heard: test.mine, waiting: test.phase == .listeningToYou, prompt: "Say something, like “Testing, one two three.”")
                    side("The other side", heard: test.theirs, waiting: test.phase == .listeningToMac,
                         prompt: SpeechTest.speaksPhrase(in: settings.language) ? "Your Mac is saying a sentence…" : "Play a video or voice message in your language.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
            HStack {
                Button(test.phase == .finished ? "Test again" : "Start test") { test.run(language: settings.language) }
                    .disabled(test.isRunning)
                if test.isRunning { ProgressView().controlSize(.small) }
                Text(result).font(.callout).foregroundStyle(.secondary)
            }
        }
        .task { languages = await SpeechLanguage.available() }
    }

    private func side(_ title: String, heard: String, waiting: Bool, prompt: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: heard.isEmpty ? "circle" : "checkmark.circle.fill")
                .foregroundStyle(heard.isEmpty ? Color.secondary : .green)
            VStack(alignment: .leading) {
                Text(title)
                Text(heard.isEmpty ? (waiting ? prompt : "Not tested yet") : "“\(heard)”")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var result: String {
        switch test.phase {
        case .idle, .listeningToYou, .listeningToMac: return ""
        case .preparing: return "Getting ready…"
        case .failed(let message): return message
        case .finished:
            switch (test.mine.isEmpty, test.theirs.isEmpty) {
            case (false, false): return "Both sides work. You're ready for a call."
            case (true, false): return "Earshot didn't hear you. Check the microphone in System Settings → Sound."
            case (false, true): return "Earshot didn't hear your Mac. Check System Audio Recording in System Settings → Privacy & Security."
            case (true, true): return "Earshot heard nothing. Check the permissions in the previous step."
            }
        }
    }
}

struct ClaudeSection: View {
    @ObservedObject var settings: AppSettings
    @State private var addedToDesktop = ClaudeConnection.addedToClaudeDesktop
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Claude and other AI apps can find, read and search your calls, so you can ask about them in your own words. They can't change or delete anything.")
                .foregroundStyle(.secondary)

            ClaudeStep(number: 1, title: "Connect Claude") {
                ClaudeRow(title: "Claude Desktop", detail: desktopDetail) {
                    if addedToDesktop {
                        Label("Connected", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("Add to Claude Desktop") {
                            do {
                                try ClaudeConnection.addToClaudeDesktop()
                                addedToDesktop = true
                            } catch {
                                message = "Couldn't update Claude Desktop's settings: \(error.localizedDescription)"
                            }
                        }
                    }
                }
                Divider()
                ClaudeRow(title: "Claude Code", detail: "Paste the command into Terminal once.") {
                    CopyButton(text: ClaudeConnection.claudeCodeCommand, label: "Copy command")
                        .help(ClaudeConnection.claudeCodeCommand)
                }
            }

            ClaudeStep(number: 2, title: "Ask about your calls") {
                Text("Start a new chat in Claude and ask, for example:")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                ForEach(ClaudeConnection.exampleQuestions.prefix(4), id: \.self) { question in
                    HStack(alignment: .firstTextBaseline) {
                        Text("“\(question)”")
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        CopyButton(text: question, label: "Copy", iconOnly: true)
                    }
                }
                Text("If Claude doesn't look at your calls, check that Earshot is turned on under the chat's connectors.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ClaudeStep(number: 3, title: "Get notes written for you", optional: true) {
                Text("Claude can turn your calls into notes on a schedule.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                ClaudeRow(title: "Meeting notes", detail: "Weekdays at 6 pm: a summary, decisions and action items for each call.") {
                    CopyButton(text: ClaudeConnection.meetingNotesPrompt(obsidian: settings.usesObsidian, subfolder: settings.callsSubfolder), label: "Copy prompt")
                }
                Divider()
                ClaudeRow(title: "People pages", detail: "Fridays at 5 pm: a page for each person, listing your calls with them.") {
                    CopyButton(text: ClaudeConnection.attendeesPrompt(obsidian: settings.usesObsidian, subfolder: settings.callsSubfolder), label: "Copy prompt")
                }
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text("To set one up").font(.callout.weight(.semibold))
                    Text("1. Copy one of the prompts above.")
                    Text("2. In Claude Desktop, open **Code** and choose your notes folder") + (folderName.map { Text(" (") + Text($0).bold() + Text(")") } ?? Text("")) + Text(".")
                    Text("3. Paste the prompt, send it, and ask Claude to make it a scheduled task.")
                    Text("It runs while your Mac is awake and Claude is open. Edit the times or folders in the prompt if you like.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
                .font(.callout)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Other AI apps").font(.headline)
                    Text("Optional").font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 10) {
                    if ClaudeConnection.cursorInstalled {
                        ClaudeRow(title: "Cursor", detail: "Cursor asks you to confirm.") {
                            Button("Add to Cursor") { if let url = ClaudeConnection.cursorInstallURL { NSWorkspace.shared.open(url) } }
                        }
                        Divider()
                    }
                    ClaudeRow(title: "Codex", detail: "Paste the command into Terminal once.") {
                        CopyButton(text: ClaudeConnection.codexCommand, label: "Copy command")
                            .help(ClaudeConnection.codexCommand)
                    }
                    Divider()
                    ClaudeRow(title: "Any app that supports MCP", detail: "Such as LM Studio, Windsurf, Zed or VS Code. Paste this into the app's MCP settings.") {
                        CopyButton(text: ClaudeConnection.mcpConfigJSON, label: "Copy settings")
                            .help(ClaudeConnection.mcpConfigJSON)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("No AI app?").font(.headline)
                Toggle("Add a short summary to each note", isOn: $settings.addsSummaries)
                    .disabled(summariesUnavailable != nil)
                Text(summariesUnavailable ?? "Apple Intelligence writes it on your Mac, with any action items. Claude's notes are more thorough. Summaries also show before your next meeting with the same people.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let message {
                Text(message).foregroundStyle(.red)
            }
        }
    }

    private var desktopDetail: String {
        if addedToDesktop { return "Quit and reopen Claude Desktop if Earshot isn't there yet." }
        return ClaudeConnection.claudeDesktopInstalled
            ? "Then quit and reopen Claude Desktop."
            : "Not installed yet. You can add Earshot now and install it later."
    }

    private var folderName: String? {
        settings.folderPath.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    private var summariesUnavailable: String? { Summarizer.unavailableReason }
}

/// A numbered step of the Claude settings: a heading over a card.
private struct ClaudeStep<Content: View>: View {
    let number: Int
    let title: String
    var optional = false
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(number)")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(Color.accentColor))
                Text(title).font(.headline)
                if optional {
                    Text("Optional").font(.caption).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                content
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
        }
    }
}

/// A title and one line of explanation, with its action on the right.
private struct ClaudeRow<Action: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let action: Action

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action
        }
    }
}

private struct CopyButton: View {
    let text: String
    let label: String
    var iconOnly = false
    @State private var copied = false

    var body: some View {
        if iconOnly {
            Button(action: copy) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .frame(width: 16)
            }
            .buttonStyle(.borderless)
            .help(copied ? "Copied" : label)
            .accessibilityLabel(copied ? "Copied" : label)
        } else {
            Button(copied ? "Copied" : label, action: copy)
        }
    }

    private func copy() {
        ClaudeConnection.copy(text)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @Binding var updates: Bool

    var body: some View {
        TabView {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    NotesSection(settings: settings)
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Show calls in Spotlight search", isOn: $settings.indexesForSpotlight)
                        Text("Find a call with ⌘Space by its title, the people on it or anything said. It opens in Earshot.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Picker("Keep calls", selection: $settings.keepsCallsForDays) {
                            Text("Forever").tag(0)
                            ForEach(AppSettings.keepOptions.filter { $0 > 0 }, id: \.self) { days in
                                Text("For \(AppState.age(days))").tag(days)
                            }
                        }
                        .fixedSize()
                        Text(settings.keepsCallsForDays == 0
                            ? "Earshot never deletes calls."
                            : "Calls older than \(AppState.age(settings.keepsCallsForDays)) move to the Trash, where you can still put them back. Copies in Apple Notes stay.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Hide Earshot when you share your screen", isOn: $settings.hidesFromScreenSharing)
                        Text("Asks macOS to leave Earshot's windows and menu out of screen shares and recordings, so others on the call don't see the transcript. Its menu-bar icon still shows. Not every app or macOS version honours this, so try a test share first, or share one window instead of your whole screen.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Message for others on the call")
                        TextField("Message for others on the call", text: $settings.consentMessage, axis: .vertical)
                            .labelsHidden()
                            .lineLimit(2...4)
                        HStack {
                            Text("During a call, the menu copies this so you can paste it into the call's chat. In some places everyone has to agree before a call is recorded.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            if settings.consentMessage != AppSettings.defaultConsentMessage {
                                Button("Reset") { settings.consentMessage = AppSettings.defaultConsentMessage }
                            }
                        }
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Open Earshot at login", isOn: $settings.launchAtLogin)
                        Toggle("Show Earshot in the Dock", isOn: $settings.showsInDock)
                        Toggle("Install updates automatically", isOn: $updates)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .tabItem { Label("General", systemImage: "gearshape") }

            ScrollView { CalendarSection().padding(20) }
                .tabItem { Label("Calendar", systemImage: "calendar") }

            ScrollView { PermissionsSection().padding(20) }
                .tabItem { Label("Permissions", systemImage: "lock") }

            ScrollView { SpeechTestSection(settings: settings, test: .shared).padding(20) }
                .tabItem { Label("Speech", systemImage: "waveform") }

            ScrollView { ClaudeSection(settings: settings).padding(20) }
                .tabItem { Label("AI apps", systemImage: "sparkles") }
        }
        .frame(width: 620, height: 620)
    }
}

// MARK: - Transcript during a call

enum LiveTranscriptWindow {
    private static var window: NSWindow?

    @MainActor
    static func show(state: AppState) {
        let window = window ?? NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 620),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        if self.window == nil {
            window.sharingType = AppSettings.windowSharing
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        window.title = "Live transcript"
        window.contentView = NSHostingView(rootView: LiveTranscriptView(state: state))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct LiveTranscriptView: View {
    @ObservedObject var state: AppState
    @State private var transcript = AppState.LiveTranscript()
    @State private var title = ""
    @State private var since: Date?
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var isRecording: Bool {
        if case .recording = state.phase { return true }
        return false
    }

    var body: some View {
        LiveTranscriptPanel(
            transcript: transcript,
            title: title,
            since: since,
            isRecording: isRecording,
            isPaused: state.isPaused,
            theirName: state.otherPersonName ?? Speaker.them.rawValue,
            togglePause: state.togglePause
        )
        .onAppear(perform: refresh)
        .onReceive(tick) { _ in refresh() }
    }

    /// Keeps the last transcript on screen after the call ends.
    private func refresh() {
        if case .recording(let current, let start) = state.phase {
            if title != current { title = current }
            if since != start { since = start }
        }
        guard let latest = state.liveTranscript() else {
            if transcript.mine != nil || transcript.theirs != nil {
                transcript.mine = nil
                transcript.theirs = nil
            }
            return
        }
        if latest.items != transcript.items || latest.mine != transcript.mine || latest.theirs != transcript.theirs {
            transcript = latest
        }
    }
}

/// What the window during a call shows, given the call so far.
private struct LiveTranscriptPanel: View {
    let transcript: AppState.LiveTranscript
    let title: String
    let since: Date?
    let isRecording: Bool
    let isPaused: Bool
    let theirName: String
    let togglePause: () -> Void
    @State private var atBottom = true
    @State private var copied = false

    private var isEmpty: Bool {
        transcript.items.isEmpty && transcript.mine == nil && transcript.theirs == nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(transcript.items.indices, id: \.self) { index in
                            row(transcript.items[index])
                        }
                        if let theirs = transcript.theirs { speaking(theirName, text: theirs, isMe: false) }
                        if let mine = transcript.mine { speaking(Speaker.me.rawValue, text: mine, isMe: true) }
                        Color.clear.frame(height: 1).id("end")
                            .onAppear { atBottom = true }
                            .onDisappear { atBottom = false }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }
                .overlay { if isEmpty { emptyState } }
                .overlay(alignment: .bottom) {
                    if !atBottom && !isEmpty {
                        Button { withAnimation { reader.scrollTo("end", anchor: .bottom) } } label: {
                            Label("Jump to latest", systemImage: "arrow.down")
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 12)
                    }
                }
                .onChange(of: transcript.items.count) { _, _ in follow(reader) }
                .onChange(of: transcript.mine) { _, _ in follow(reader) }
                .onChange(of: transcript.theirs) { _, _ in follow(reader) }
            }
        }
        .frame(minWidth: 380, minHeight: 320)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.headline).lineLimit(1)
                HStack(spacing: 4) {
                    Text(statusText)
                    if isRecording, let since {
                        Text("·")
                        Text(since, style: .timer).monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if isRecording {
                Button(action: togglePause) {
                    Label(isPaused ? "Resume" : "Pause", systemImage: isPaused ? "play.fill" : "pause.fill")
                }
            }
            Button {
                ClaudeConnection.copy(copyText)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
            } label: {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .disabled(transcript.items.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var statusColor: Color {
        guard isRecording else { return .secondary }
        return isPaused ? .orange : .green
    }

    private var statusText: String {
        guard isRecording else { return "Call ended. The note is saved." }
        return isPaused ? "Paused" : "Transcribing"
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.system(size: 28))
                .foregroundStyle(.tertiary)
            Text(isRecording ? "Listening…" : "Nothing was transcribed.")
                .font(.headline)
            if isRecording {
                Text("Lines appear here as people speak.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func row(_ item: NoteWriter.ConversationItem) -> some View {
        switch item {
        case .turn(let speaker, let isMe, let startMs, let text):
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(speaker)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(isMe ? Color.accentColor : Color.teal)
                    Text(NoteWriter.timestamp(startMs))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Text(text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .pause(let pause):
            HStack(spacing: 8) {
                VStack { Divider() }
                Text(pauseLabel(pause))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                VStack { Divider() }
            }
        }
    }

    /// Words still being recognised, shown fainter until they become a line.
    private func speaking(_ speaker: String, text: String, isMe: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(speaker)
                .font(.callout.weight(.semibold))
                .foregroundStyle(isMe ? Color.accentColor : Color.teal)
            Text(text + "…")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .opacity(0.8)
    }

    private func pauseLabel(_ pause: Pause) -> String {
        let start = NoteWriter.timestamp(pause.pausedMs)
        guard let end = pause.resumedMs else { return "Paused at \(start)" }
        return "Paused \(start)–\(NoteWriter.timestamp(end))"
    }

    private var copyText: String {
        NoteWriter.markdown(transcript.items).joined(separator: "\n")
    }

    private func follow(_ reader: ScrollViewProxy) {
        guard atBottom else { return }
        withAnimation(.easeOut(duration: 0.2)) { reader.scrollTo("end", anchor: .bottom) }
    }
}

// MARK: - First-run walkthrough

enum SetupWindow {
    private static var window: NSWindow?

    @MainActor
    static func show(state: AppState) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Set up Earshot"
        window.sharingType = AppSettings.windowSharing
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SetupView(settings: state.settings) {
            window.close()
        })
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }
}

private struct SetupView: View {
    @ObservedObject var settings: AppSettings
    let close: () -> Void
    @State private var step = 0

    private let titles = ["Welcome", "Notes", "Calendar", "Permissions", "Test", "AI apps", "Done"]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 6) {
                ForEach(titles.indices, id: \.self) { index in
                    Capsule()
                        .fill(index <= step ? Color.accentColor : Color.secondary.opacity(0.25))
                        .frame(height: 4)
                }
            }
            Text(titles[step]).font(.title2.bold())
            ScrollView {
                content.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if step > 0 { Button("Back") { step -= 1 } }
                Spacer()
                if step == 4 || step == 5 { Button("Skip") { step += 1 } }
                if step < titles.count - 1 {
                    Button("Continue") { step += 1 }
                        .keyboardShortcut(.defaultAction)
                        .disabled(step == 1 && settings.folderPath == nil)
                } else {
                    Button("Finish") {
                        settings.hasCompletedSetup = true
                        close()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 600, height: 560)
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case 0:
            VStack(alignment: .leading, spacing: 12) {
                Text("Earshot turns your calls into Markdown notes, in Obsidian or any folder you choose.")
                Label("When a call starts in Zoom, Teams, Meet, Slack, FaceTime, WhatsApp or a dialer, you get a notification with **Transcribe**, and the menu bar icon turns blue.", systemImage: "bell")
                Label("Both sides are transcribed live on your Mac with Apple's speech recognition. Audio is never saved.", systemImage: "waveform")
                Label("When the call ends, the transcript is saved as a note named after the calendar event, listing its attendees.", systemImage: "doc.text")
                Label("Read and search every call in Earshot, Obsidian, Apple Notes or Spotlight. Optionally, Claude and other AI apps can answer questions about them.", systemImage: "sparkles")
                Text("Earshot lives in the menu bar. Setup takes about two minutes.")
                    .foregroundStyle(.secondary)
            }
        case 1:
            NotesSection(settings: settings)
        case 2:
            CalendarSection()
        case 3:
            PermissionsSection()
        case 4:
            SpeechTestSection(settings: settings, test: .shared)
        case 5:
            ClaudeSection(settings: settings)
        default:
            VStack(alignment: .leading, spacing: 12) {
                Text("You're set. Earshot is watching for calls from the menu bar (the waveform icon).")
                Toggle("Open Earshot at login", isOn: $settings.launchAtLogin)
                Text("You can change any of this later in Settings, or run this walkthrough again from the menu.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A plain icon while waiting. During a call it gets a colour: green while
/// transcribing, orange while paused, red when something needs a look.
struct MenuBarIcon: View {
    let light: AppState.Light
    let isBusy: Bool

    var body: some View {
        if let color {
            Image(nsImage: Self.colored(color))
                .accessibilityLabel(description)
        } else {
            Image(systemName: isBusy ? "waveform.circle.fill" : "waveform")
                .accessibilityLabel("Earshot")
        }
    }

    private var color: NSColor? {
        switch light {
        case .off: return nil
        case .detected: return .systemBlue
        case .transcribing: return .systemGreen
        case .paused: return .systemOrange
        case .trouble: return .systemRed
        }
    }

    private var description: String {
        switch light {
        case .off: return "Earshot"
        case .detected: return "Earshot, call detected"
        case .transcribing: return "Earshot, transcribing"
        case .paused: return "Earshot, paused"
        case .trouble: return "Earshot, needs attention"
        }
    }

    /// The menu bar draws template images in one colour, so this one isn't a template.
    private static func colored(_ color: NSColor) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            .applying(.init(paletteColors: [.white, color]))
        let image = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: nil)!
            .withSymbolConfiguration(configuration)!
        image.isTemplate = false
        return image
    }
}
