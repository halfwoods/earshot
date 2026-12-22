import AppKit
import ServiceManagement

final class AppSettings: ObservableObject {
    private enum Key {
        /// Named from when notes could only go to a vault; kept so existing setups carry over.
        static let folderPath = "vaultPath"
        static let destination = "destination"
        static let subfolder = "subfolder"
        static let hasCompletedSetup = "hasCompletedSetup"
        static let language = "language"
        static let addsSummaries = "addsSummaries"
        static let showsInDock = "showsInDock"
    }

    /// Notes are the same Markdown either way; a vault adds attendee links
    /// and opens notes in Obsidian.
    enum Destination: String {
        case obsidian
        case folder
    }

    @Published var destination: Destination {
        didSet { UserDefaults.standard.set(destination.rawValue, forKey: Key.destination) }
    }

    /// The vault, or the plain folder that notes go straight into.
    @Published var folderPath: String? {
        didSet { UserDefaults.standard.set(folderPath, forKey: Key.folderPath) }
    }

    @Published var subfolder: String {
        didSet { UserDefaults.standard.set(subfolder, forKey: Key.subfolder) }
    }

    @Published var hasCompletedSetup: Bool {
        didSet { UserDefaults.standard.set(hasCompletedSetup, forKey: Key.hasCompletedSetup) }
    }

    /// The language spoken on calls, as a BCP 47 tag.
    @Published var language: String {
        didSet { UserDefaults.standard.set(language, forKey: Key.language) }
    }

    @Published var addsSummaries: Bool {
        didSet { UserDefaults.standard.set(addsSummaries, forKey: Key.addsSummaries) }
    }

    @Published var showsInDock: Bool {
        didSet {
            UserDefaults.standard.set(showsInDock, forKey: Key.showsInDock)
            applyDockVisibility()
        }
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
        let savedFolder = UserDefaults.standard.string(forKey: Key.folderPath)
        folderPath = savedFolder
        destination = UserDefaults.standard.string(forKey: Key.destination).flatMap(Destination.init)
            ?? (savedFolder != nil || Self.obsidianInstalled ? .obsidian : .folder)
        subfolder = UserDefaults.standard.string(forKey: Key.subfolder) ?? "Calls"
        hasCompletedSetup = UserDefaults.standard.bool(forKey: Key.hasCompletedSetup)
        language = UserDefaults.standard.string(forKey: Key.language) ?? "en-US"
        addsSummaries = UserDefaults.standard.bool(forKey: Key.addsSummaries)
        showsInDock = UserDefaults.standard.bool(forKey: Key.showsInDock)
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    var usesObsidian: Bool { destination == .obsidian }

    /// LSUIElement keeps Earshot out of the Dock unless this puts it there.
    /// Leaving the Dock deactivates the app, so the open window is brought back.
    func applyDockVisibility() {
        NSApp.setActivationPolicy(showsInDock ? .regular : .accessory)
        if !showsInDock { NSApp.activate(ignoringOtherApps: true) }
    }

    var callsFolder: URL? {
        guard let folderPath else { return nil }
        let folder = URL(fileURLWithPath: folderPath, isDirectory: true)
        guard usesObsidian else { return folder }
        let trimmed = subfolder.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return trimmed.isEmpty ? folder : folder.appendingPathComponent(trimmed, isDirectory: true)
    }

    /// The vault's subfolder for calls, as Claude's prompts refer to it.
    var callsSubfolder: String {
        usesObsidian ? subfolder.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) : ""
    }

    static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Earshot", isDirectory: true)
    }

    static var obsidianInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "md.obsidian") != nil
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.message = usesObsidian ? "Choose your Obsidian vault folder" : "Choose a folder for your call notes"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            folderPath = url.path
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
