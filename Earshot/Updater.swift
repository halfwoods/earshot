import AppKit
import Sparkle

/// Automatic updates from GitHub releases. An update is only installed while
/// Earshot is idle, so it never interrupts a call.
@MainActor
final class Updater: NSObject, ObservableObject {
    @Published private(set) var canCheck = false
    private var controller: SPUStandardUpdaterController!
    private let isIdle: () -> Bool
    private var install: (() -> Void)?

    init(isIdle: @escaping () -> Bool) {
        self.isIdle = isIdle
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

    private func installWhenIdle(_ handler: @escaping () -> Void) {
        install = handler
        tryInstall()
    }

    private func tryInstall() {
        guard let install else { return }
        guard isIdle() else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.tryInstall() }
            return
        }
        self.install = nil
        install()
    }
}

extension Updater: SPUUpdaterDelegate {
    /// A menu-bar app may not quit for weeks, so a downloaded update is
    /// installed at the next idle moment instead of at quit.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated { installWhenIdle(immediateInstallHandler) }
        return true
    }

    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated {
            guard !isIdle() else { return false }
            installWhenIdle(installHandler)
            return true
        }
    }
}

extension Updater: SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }
}
