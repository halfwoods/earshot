import SwiftUI

@main
enum Launcher {
    /// Claude starts the same binary with `--mcp` to read calls over stdio.
    static func main() {
        if CommandLine.arguments.contains("--mcp") {
            MCPServer.run()
        } else {
            EarshotApp.main()
        }
    }
}

/// Clicking Earshot's Dock icon opens Settings, since it has no main window.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// SwiftUI only hands out its Settings opener inside a view.
    @MainActor static var openSettings: (() -> Void)?

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows {
            MainActor.assumeIsolated { Self.showSettings() }
        }
        return true
    }

    /// A menu-bar app isn't made active when its Settings window opens, so an
    /// already open window would stay behind other apps' windows.
    @MainActor static func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        openSettings?()
        DispatchQueue.main.async {
            let window = NSApp.windows.first { $0.identifier?.rawValue == "com_apple_SwiftUI_Settings_window" }
            window?.makeKeyAndOrderFront(nil)
            window?.orderFrontRegardless()
        }
    }
}

private struct KeepsSettingsOpener: ViewModifier {
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.onAppear { AppDelegate.openSettings = { openSettings() } }
    }
}

struct EarshotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var state: AppState
    @StateObject private var updater: Updater

    init() {
        let state = AppState()
        _state = StateObject(wrappedValue: state)
        _updater = StateObject(wrappedValue: Updater(isIdle: { state.isIdle }, isTranscribing: { state.isTranscribing }))
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(state: state, updater: updater)
        } label: {
            MenuBarIcon(light: state.light, isBusy: state.phase != .watching)
                .modifier(KeepsSettingsOpener())
        }

        Settings {
            SettingsView(settings: state.settings, updates: Binding(get: { updater.automatic }, set: { updater.automatic = $0 }))
        }
    }
}

private struct MenuContent: View {
    @ObservedObject var state: AppState
    @ObservedObject var updater: Updater

    var body: some View {
        switch state.phase {
        case .watching:
            if let prompt = state.detectedPrompt {
                Text(prompt.title)
                Button("Transcribe this call") { state.answer(prompt, transcribe: true) }
                Button("Not now") { state.answer(prompt, transcribe: false) }
            } else {
                Text("Watching for calls")
                Button("Transcribe now") { state.transcribeNow() }
            }
        case .starting:
            Text("Starting…")
        case .recording(let title, let since):
            Text("\(state.isPaused ? "Paused" : "Transcribing"): \(title), since \(since.formatted(date: .omitted, time: .shortened))")
            Text(status)
            Button("View transcript so far…") { LiveTranscriptWindow.show(state: state) }
            Button("Copy transcript so far") { state.copyTranscriptSoFar() }
                .disabled(state.progress.myLines + state.progress.theirLines == 0)
            Button(state.isPaused ? "Resume" : "Pause") { state.togglePause() }
            Button("Stop and save") { state.stop() }
        case .saving:
            Text("Saving note…")
        }

        if state.notificationsOff {
            Divider()
            Text("Earshot's notifications are off")
            Button("Turn them on to hear about calls…") { state.openNotificationSettings() }
        }
        if let error = state.lastError {
            Divider()
            Text(error)
        }
        if !state.recentCalls.isEmpty {
            Divider()
            Section("Recent calls") {
                ForEach(state.recentCalls, id: \.url) { call in
                    Button(label(for: call)) { state.open(call) }
                }
            }
        }

        Divider()
        if state.settings.folderPath == nil {
            Text("Choose where to save notes in Settings")
        }
        Button("Settings…") { AppDelegate.showSettings() }
            .keyboardShortcut(",")
        Button("Set up Earshot…") { SetupWindow.show(state: state) }
        Button("Check for updates…") { updater.check() }
            .disabled(!updater.canCheck)
        Button("Quit Earshot") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private var status: String {
        let progress = state.progress
        if progress.recognizerFailed { return "Apple Speech stopped. Stop and start again to continue." }
        if state.heardNothing { return "Nothing heard yet. Check your microphone and sound output." }
        guard let line = progress.lastLine else { return "Listening…" }
        return "You: \(progress.myLines) lines, \(state.otherPersonName ?? "them"): \(progress.theirLines). “\(shortened(line))”"
    }

    private func label(for call: CallNote) -> String {
        "\(shortened(call.title)) — \(call.date) \(call.start)"
    }

    private func shortened(_ text: String) -> String {
        text.count > 40 ? text.prefix(39).trimmingCharacters(in: .whitespaces) + "…" : text
    }
}
