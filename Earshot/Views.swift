import AppKit
import SwiftUI
import UserNotifications

// MARK: - Sections shared by Settings and the setup walkthrough

struct NotesSection: View {
    @ObservedObject var settings: AppSettings
    private let knownVaults = AppSettings.obsidianVaults()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Earshot saves each call as a Markdown note: a plain text file you can open in Obsidian or any text editor.")
            Picker("Save notes to", selection: Binding(
                get: { settings.destination },
                set: { choose($0) }
            )) {
                Text("An Obsidian vault").tag(AppSettings.Destination.obsidian)
                Text("A folder").tag(AppSettings.Destination.folder)
            }
            .pickerStyle(.segmented)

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
                Spacer()
                Button(settings.usesObsidian && !knownVaults.isEmpty ? "Other folder…" : "Choose folder…") { settings.chooseFolder() }
            }
            if settings.usesObsidian {
                TextField("Folder for calls", text: $settings.subfolder)
                Text("Notes go in \(settings.subfolder.isEmpty ? "the top of the vault" : "“\(settings.subfolder)” inside the vault"), created on the first call, with attendees as links. No Obsidian plugin is needed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("Notes go straight into this folder, created on the first call. Clicking **Call saved** opens the note in your default app for Markdown files.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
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
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect Earshot to Claude, then ask about your calls in your own words. Claude can list, read and search your transcripts. It can't change or delete them.")

            GroupBox("1. Connect Claude") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Claude Desktop").font(.headline)
                    if addedToDesktop {
                        Label("Connected. Quit and reopen Claude Desktop if Earshot doesn't show up yet.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("Add Earshot to Claude Desktop") {
                            do {
                                try ClaudeConnection.addToClaudeDesktop()
                                addedToDesktop = true
                            } catch {
                                message = "Couldn't update Claude Desktop's settings: \(error.localizedDescription)"
                            }
                        }
                        Text(ClaudeConnection.claudeDesktopInstalled
                             ? "Then quit and reopen Claude Desktop."
                             : "Claude Desktop isn't installed. You can add Earshot now and install it later.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                    Text("Claude Code").font(.headline)
                    Text("Run this once in Terminal:").font(.callout)
                    copyable(ClaudeConnection.claudeCodeCommand, label: "Copy command")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            GroupBox("2. Ask about your calls") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Start a new chat and ask anything, for example:").font(.callout)
                    ForEach(ClaudeConnection.exampleQuestions, id: \.self) { question in
                        HStack {
                            Text("“\(question)”")
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            CopyButton(text: question, label: "Copy")
                        }
                    }
                    Text("Claude finds the right calls by date, attendee or what was said. If it doesn't use Earshot, check that Earshot is turned on in the chat's connectors.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            GroupBox("3. Have Claude write notes for you (optional)") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("A scheduled task runs a prompt for you at set times, so notes appear without you asking.")
                        .font(.callout)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("1. In Claude Desktop, open **Code** and start a session in your notes folder")
                            + (folderName.map { Text(", ") + Text($0).bold() } ?? Text(""))
                            + Text(".")
                        Text("2. Copy one of the prompts below and send it.")
                        Text("3. Ask Claude to “make this a scheduled task”.")
                    }
                    .font(.callout)
                    prompt("Meeting notes", detail: "Every weekday at 6 pm, writes a note for each new call with a summary, decisions and action items, in a “Meeting notes” folder.",
                           text: ClaudeConnection.meetingNotesPrompt(obsidian: settings.usesObsidian, subfolder: settings.callsSubfolder))
                    prompt("People pages", detail: "Every Friday at 5 pm, keeps a page for each person in a “People” folder, listing the calls they were on.",
                           text: ClaudeConnection.attendeesPrompt(obsidian: settings.usesObsidian, subfolder: settings.callsSubfolder))
                    Text("You can change the times or folders in the prompt before sending it. Scheduled tasks run while your Mac is awake and Claude is open.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            GroupBox("Without Claude") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Add a short summary to each note", isOn: $settings.addsSummaries)
                        .disabled(summariesUnavailable != nil)
                    Text(summariesUnavailable ?? "Written on this Mac by Apple Intelligence, with any action items. Claude's meeting notes are more thorough.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            if let message {
                Text(message).foregroundStyle(.red)
            }
        }
    }

    private var folderName: String? {
        settings.folderPath.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    private func prompt(_ title: String, detail: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(.secondary)
            copyable(text, label: "Copy prompt")
        }
    }

    private var summariesUnavailable: String? { Summarizer.unavailableReason }

    private func copyable(_ text: String, label: String) -> some View {
        HStack(alignment: .top) {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(3)
                .truncationMode(.tail)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            CopyButton(text: text, label: label)
        }
    }
}

private struct CopyButton: View {
    let text: String
    let label: String
    @State private var copied = false

    var body: some View {
        Button(copied ? "Copied" : label) {
            ClaudeConnection.copy(text)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @Binding var updates: Bool

    var body: some View {
        TabView {
            Form {
                NotesSection(settings: settings)
                Toggle("Open Earshot at login", isOn: $settings.launchAtLogin)
                Toggle("Show Earshot in the Dock", isOn: $settings.showsInDock)
                Toggle("Install updates automatically", isOn: $updates)
            }
            .padding(20)
            .tabItem { Label("General", systemImage: "gearshape") }

            ScrollView { CalendarSection().padding(20) }
                .tabItem { Label("Calendar", systemImage: "calendar") }

            ScrollView { PermissionsSection().padding(20) }
                .tabItem { Label("Permissions", systemImage: "lock") }

            ScrollView { SpeechTestSection(settings: settings, test: .shared).padding(20) }
                .tabItem { Label("Speech", systemImage: "waveform") }

            ScrollView { ClaudeSection(settings: settings).padding(20) }
                .tabItem { Label("Claude", systemImage: "sparkles") }
        }
        .frame(width: 560, height: 520)
    }
}

// MARK: - Transcript during a call

enum LiveTranscriptWindow {
    private static var window: NSWindow?

    @MainActor
    static func show(state: AppState, title: String) {
        let window = window ?? NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        if self.window == nil {
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        window.title = title
        window.contentView = NSHostingView(rootView: LiveTranscriptView(state: state))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct LiveTranscriptView: View {
    @ObservedObject var state: AppState
    @State private var paragraphs: [String] = []
    @State private var copied = false
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var isRecording: Bool {
        if case .recording = state.phase { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if paragraphs.isEmpty {
                            Text(isRecording ? "Nothing transcribed yet. Lines appear here as they're heard." : "No call is being transcribed.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(paragraphs.indices, id: \.self) { index in
                            Text((try? AttributedString(markdown: paragraphs[index])) ?? AttributedString(paragraphs[index]))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                    }
                    .padding(16)
                }
                .onChange(of: paragraphs.count) { _, count in
                    if count > 0 { withAnimation { reader.scrollTo(count - 1, anchor: .bottom) } }
                }
            }
            Divider()
            HStack {
                Text(isRecording ? "Updates as the call goes on" : "The call has ended. Its note is in your notes folder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(copied ? "Copied" : "Copy transcript") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(paragraphs.joined(separator: "\n\n"), forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                }
                .disabled(paragraphs.isEmpty)
            }
            .padding(12)
        }
        .frame(minWidth: 380, minHeight: 300)
        .onAppear(perform: refresh)
        .onReceive(tick) { _ in refresh() }
    }

    /// Keeps the last transcript on screen after the call ends.
    private func refresh() {
        guard isRecording else { return }
        let latest = state.conversationSoFar().components(separatedBy: "\n").filter { !$0.isEmpty }
        if latest != paragraphs { paragraphs = latest }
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

    private let titles = ["Welcome", "Notes", "Calendar", "Permissions", "Test", "Claude", "Done"]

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
                Label("Optionally, Claude can search your calls and write meeting notes from them.", systemImage: "sparkles")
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
