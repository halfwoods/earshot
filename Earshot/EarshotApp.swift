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
    @StateObject private var state = AppState()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(state: state)
        } label: {
            Image(systemName: state.phase == .watching ? "waveform" : "waveform.circle.fill")
        }

        Settings {
            SettingsView(settings: state.settings)
        }
    }
}

private struct MenuContent: View {
    @ObservedObject var state: AppState

    var body: some View {
        switch state.phase {
        case .watching:
            Text("Watching for calls")
        case .starting:
            Text("Starting…")
        case .recording(let title, let since):
            Text("Transcribing \(title) since \(since.formatted(date: .omitted, time: .shortened))")
            Button("Stop") { state.stop() }
        case .saving:
            Text("Saving note…")
        }

        if let error = state.lastError {
            Divider()
            Text(error)
        }
        if let note = state.lastNote {
            Divider()
            Button("Open \(note.deletingPathExtension().lastPathComponent)") { state.openLastNote() }
        }

        Divider()
        if state.settings.folderPath == nil {
            Text("Choose where to save notes in Settings")
        }
        SettingsLink { Text("Settings…") }
            .keyboardShortcut(",")
        Button("Set up Earshot…") { SetupWindow.show(state: state) }
        Button("Quit Earshot") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
