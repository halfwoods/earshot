import AppKit
import ServiceManagement

final class AppSettings: ObservableObject {
    private enum Key {
        static let vaultPath = "vaultPath"
        static let subfolder = "subfolder"
        static let hasCompletedSetup = "hasCompletedSetup"
    }

    @Published var vaultPath: String? {
        didSet { UserDefaults.standard.set(vaultPath, forKey: Key.vaultPath) }
    }

    @Published var subfolder: String {
        didSet { UserDefaults.standard.set(subfolder, forKey: Key.subfolder) }
    }

    @Published var hasCompletedSetup: Bool {
        didSet { UserDefaults.standard.set(hasCompletedSetup, forKey: Key.hasCompletedSetup) }
    }

    @Published var launchAtLogin: Bool {
        didSet {
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("[Earshot] Launch at login change failed: \(error.localizedDescription)")
            }
        }
    }

    init() {
        vaultPath = UserDefaults.standard.string(forKey: Key.vaultPath)
        subfolder = UserDefaults.standard.string(forKey: Key.subfolder) ?? "Calls"
        hasCompletedSetup = UserDefaults.standard.bool(forKey: Key.hasCompletedSetup)
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    var callsFolder: URL? {
        guard let vaultPath else { return nil }
        let vault = URL(fileURLWithPath: vaultPath, isDirectory: true)
        let trimmed = subfolder.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return trimmed.isEmpty ? vault : vault.appendingPathComponent(trimmed, isDirectory: true)
    }

    func chooseVault() {
        let panel = NSOpenPanel()
        panel.message = "Choose your Obsidian vault folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            vaultPath = url.path
        }
    }

    /// Vaults Obsidian already knows about, from its own config file.
    static func obsidianVaults() -> [URL] {
        let config = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/obsidian/obsidian.json")
        guard let data = try? Data(contentsOf: config),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vaults = json["vaults"] as? [String: [String: Any]] else { return [] }
        return vaults.values
            .compactMap { $0["path"] as? String }
            .filter { FileManager.default.fileExists(atPath: $0) }
            .sorted()
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
}
