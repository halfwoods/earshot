import CoreSpotlight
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
    @MainActor static var openNote: ((URL) -> Void)?

    /// A call chosen in Spotlight.
    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard userActivity.activityType == CSSearchableItemActionType,
              let path = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String else { return false }
        MainActor.assumeIsolated { Self.openNote?(URL(fileURLWithPath: path)) }
        return true
    }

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
        AppDelegate.openNote = { state.open(note: $0) }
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
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(settings: state.settings, updates: Binding(get: { updater.automatic }, set: { updater.automatic = $0 }))
        }
    }
}

private struct MenuContent: View {
    @ObservedObject var state: AppState
    @ObservedObject var updater: Updater

    var body: some View {
        MenuPanel(model: model, actions: actions)
            .onAppear(perform: state.panelOpened)
    }

    private var model: MenuPanelModel {
        let progress = state.progress
        var model = MenuPanelModel(call: call, light: state.light)
        model.myLines = progress.myLines
        model.theirLines = progress.theirLines
        model.theirName = state.otherPersonName ?? Speaker.them.rawValue
        model.lastLine = progress.lastLine
        if progress.recognizerFailed {
            model.warning = "Apple Speech stopped. Stop and start again to continue."
        } else if state.heardNothing {
            model.warning = "Nothing heard yet. Check your microphone and sound output."
        }
        model.notificationsOff = state.notificationsOff
        model.error = state.lastError
        model.needsFolder = state.settings.folderPath == nil
        model.upcomingMeetings = state.upcomingMeetings
        model.lastCalls = state.lastCalls
        model.recentCalls = state.recentCalls
        model.canCheckForUpdates = updater.canCheck
        return model
    }

    private var call: MenuPanelModel.Call {
        switch state.phase {
        case .watching:
            if let prompt = state.detectedPrompt { return .detected(title: prompt.title) }
            return .idle
        case .starting: return .starting
        case .recording(let title, let since): return .recording(title: title, since: since, paused: state.isPaused)
        case .saving: return .saving
        }
    }

    private var actions: MenuPanelActions {
        let prompt = state.detectedPrompt
        return MenuPanelActions(
            transcribeDetected: { if let prompt { state.answer(prompt, transcribe: true) } },
            dismissDetected: { if let prompt { state.answer(prompt, transcribe: false) } },
            transcribeNow: state.transcribeNow,
            togglePause: state.togglePause,
            stop: { state.stop() },
            viewTranscript: closingPanel { LiveTranscriptWindow.show(state: state) },
            copyTranscript: state.copyTranscriptSoFar,
            copyConsentMessage: state.copyConsentMessage,
            // Joining brings the call app forward, so the panel closes first.
            transcribeMeeting: { meeting in
                if meeting.joinURL == nil { state.transcribe(meeting) } else { closingPanel { state.transcribe(meeting) }() }
            },
            openCall: { call in closingPanel { state.open(call) }() },
            showAllCalls: closingPanel(state.showAllCalls),
            turnOnNotifications: closingPanel(state.openNotificationSettings),
            settings: closingPanel(AppDelegate.showSettings),
            setUp: closingPanel { SetupWindow.show(state: state) },
            checkForUpdates: closingPanel(updater.check),
            quit: { NSApp.terminate(nil) }
        )
    }

    /// The panel stays open after a click, so close it before showing
    /// another window or app in front.
    private func closingPanel(_ action: @escaping () -> Void) -> () -> Void {
        {
            (NSApp.windows.first { $0.className.contains("MenuBarExtra") && $0.isVisible } ?? NSApp.keyWindow)?.close()
            action()
        }
    }
}
