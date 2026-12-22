import AppKit
import Sparkle
import UserNotifications

/// Automatic updates from GitHub releases. An update is only installed while
/// Earshot is idle, so it never interrupts a call.
@MainActor
final class Updater: NSObject, ObservableObject {
    @Published private(set) var canCheck = false
    private var controller: SPUStandardUpdaterController!
    private let isIdle: () -> Bool
    private let isTranscribing: () -> Bool
    private var install: (() -> Void)?

    init(isIdle: @escaping () -> Bool, isTranscribing: @escaping () -> Bool) {
        self.isIdle = isIdle
        self.isTranscribing = isTranscribing
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    }

    var automatic: Bool {
        get { controller.updater.automaticallyChecksForUpdates && controller.updater.automaticallyDownloadsUpdates }
        set {
            objectWillChange.send()
            controller.updater.automaticallyChecksForUpdates = newValue
            controller.updater.automaticallyDownloadsUpdates = newValue
        }
    }

    func check() {
        NSApp.activate(ignoringOtherApps: true)
        controller.updater.checkForUpdates()
    }

    private func install(_ handler: @escaping () -> Void, when ready: @escaping () -> Bool) {
        install = handler
        tryInstall(when: ready)
    }

    private func tryInstall(when ready: @escaping () -> Bool) {
        guard let install else { return }
        guard ready() else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.tryInstall(when: ready) }
            return
        }
        self.install = nil
        install()
    }

    private func announceUpdateAfterCall() {
        let content = UNMutableNotificationContent()
        content.title = "Earshot will update after this call"
        content.body = "It installs the update and reopens once the call's note is saved."
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

extension Updater: SPUUpdaterDelegate {
    /// A menu-bar app may not quit for weeks, so a downloaded update is
    /// installed at the next idle moment instead of at quit.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated { install(immediateInstallHandler) { [weak self] in self?.isIdle() ?? false } }
        return true
    }

    /// Reached when Install and Relaunch is chosen, and by the automatic
    /// install above once Earshot is idle. Only a call being transcribed holds
    /// it, and the person is told: a held install that is overtaken by quitting
    /// Earshot finishes without reopening it.
    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated {
            guard isTranscribing() else { return false }
            install(installHandler) { [weak self] in !(self?.isTranscribing() ?? true) }
            announceUpdateAfterCall()
            return true
        }
    }
}

extension Updater: SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }
}
