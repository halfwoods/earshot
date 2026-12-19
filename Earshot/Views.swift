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

struct ClaudeSection: View {
    @ObservedObject var settings: AppSettings
    @State private var addedToDesktop = ClaudeConnection.addedToClaudeDesktop
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Connect Earshot to Claude so you can ask about your calls: “What did Jane say about pricing last week?” Claude gets four read-only tools: list calls, open a call, search calls and get the latest call. It can't change or delete anything.")

            GroupBox("Claude Desktop") {
                VStack(alignment: .leading, spacing: 6) {
                    if addedToDesktop {
                        Label("Connected. Quit and reopen Claude Desktop if Earshot's tools don't show yet.", systemImage: "checkmark.circle.fill")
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
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            GroupBox("Claude Code") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Run this once in Terminal:").font(.callout)
                    copyable(ClaudeConnection.claudeCodeCommand, label: "Copy command")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            GroupBox("Scheduled tasks") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Claude can turn transcripts into meeting notes, or file calls by attendee, on a schedule. In the Claude desktop app, start a Claude Code session in your notes folder, paste one of these, and ask Claude to make it a scheduled task.")
                        .font(.callout)
                    copyable(ClaudeConnection.meetingNotesPrompt(obsidian: settings.usesObsidian, subfolder: settings.callsSubfolder), label: "Copy meeting-notes prompt")
                    copyable(ClaudeConnection.attendeesPrompt(obsidian: settings.usesObsidian, subfolder: settings.callsSubfolder), label: "Copy people-pages prompt")
                    Text("Scheduled tasks run while your Mac is awake and Claude is open.")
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

    var body: some View {
        TabView {
            Form {
                NotesSection(settings: settings)
                Toggle("Open Earshot at login", isOn: $settings.launchAtLogin)
            }
            .padding(20)
            .tabItem { Label("General", systemImage: "gearshape") }

            ScrollView { CalendarSection().padding(20) }
                .tabItem { Label("Calendar", systemImage: "calendar") }

            ScrollView { PermissionsSection().padding(20) }
                .tabItem { Label("Permissions", systemImage: "lock") }

            ScrollView { ClaudeSection(settings: settings).padding(20) }
                .tabItem { Label("Claude", systemImage: "sparkles") }
        }
        .frame(width: 560, height: 520)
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

    private let titles = ["Welcome", "Notes", "Calendar", "Permissions", "Claude", "Done"]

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
                if step == 4 { Button("Skip") { step += 1 } }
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
                Label("When a call starts in Zoom, Teams, Meet, Slack, FaceTime or a dialer, you get a notification with **Transcribe**.", systemImage: "bell")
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
