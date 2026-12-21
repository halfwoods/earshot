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

struct EarshotApp: App {
    @StateObject private var state: AppState
    @StateObject private var updater: Updater

    init() {
        let state = AppState()
        _state = StateObject(wrappedValue: state)
        _updater = StateObject(wrappedValue: Updater { state.isIdle })
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(state: state, updater: updater)
        } label: {
            MenuBarIcon(light: state.light, isBusy: state.phase != .watching)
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
            Text("Watching for calls")
            Button("Transcribe now") { state.transcribeNow() }
        case .starting:
            Text("Starting…")
        case .recording(let title, let since):
            Text("\(state.isPaused ? "Paused" : "Transcribing"): \(title), since \(since.formatted(date: .omitted, time: .shortened))")
            Text(status)
            Button(state.isPaused ? "Resume" : "Pause") { state.togglePause() }
            Button("Stop and save") { state.stop() }
        case .saving:
            Text("Saving note…")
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
        SettingsLink { Text("Settings…") }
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
        return "You: \(progress.myLines) lines, them: \(progress.theirLines). “\(shortened(line))”"
    }

    private func label(for call: CallNote) -> String {
        "\(shortened(call.title)) — \(call.date) \(call.start)"
    }

    private func shortened(_ text: String) -> String {
        text.count > 40 ? text.prefix(39).trimmingCharacters(in: .whitespaces) + "…" : text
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
        case .transcribing: return .systemGreen
        case .paused: return .systemOrange
        case .trouble: return .systemRed
        }
    }

    private var description: String {
        switch light {
        case .off: return "Earshot"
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
