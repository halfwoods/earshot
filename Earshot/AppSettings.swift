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
        static let copiesToAppleNotes = "copiesToAppleNotes"
        static let indexesForSpotlight = "indexesForSpotlight"
        static let keepsCallsForDays = "keepsCallsForDays"
        static let consentMessage = "consentMessage"
        static let hidesFromScreenSharing = "hidesFromScreenSharing"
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

    /// Each saved call is also added to Apple Notes, in an Earshot folder.
    @Published var copiesToAppleNotes: Bool {
        didSet { UserDefaults.standard.set(copiesToAppleNotes, forKey: Key.copiesToAppleNotes) }
    }

    /// Earshot's windows are left out of screen shares and recordings.
    @Published var hidesFromScreenSharing: Bool {
        didSet { UserDefaults.standard.set(hidesFromScreenSharing, forKey: Key.hidesFromScreenSharing) }
    }

    /// For windows Earshot makes, set before they're first shown.
    static var windowSharing: NSWindow.SharingType {
        UserDefaults.standard.object(forKey: Key.hidesFromScreenSharing) as? Bool ?? true ? .none : .readOnly
    }

    @Published var indexesForSpotlight: Bool {
        didSet { UserDefaults.standard.set(indexesForSpotlight, forKey: Key.indexesForSpotlight) }
    }

    /// Calls older than this many days go to the Trash; 0 keeps them all.
    @Published var keepsCallsForDays: Int {
        didSet { UserDefaults.standard.set(keepsCallsForDays, forKey: Key.keepsCallsForDays) }
    }

    static let keepOptions = [0, 30, 90, 365]

    /// Copied from the menu during a call, to paste into the call's chat.
    @Published var consentMessage: String {
        didSet { UserDefaults.standard.set(consentMessage, forKey: Key.consentMessage) }
    }

    static let defaultConsentMessage = "Heads up: I'm transcribing this call on my Mac so I can keep notes. No audio is saved. Let me know if you'd rather I didn't."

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
        copiesToAppleNotes = UserDefaults.standard.bool(forKey: Key.copiesToAppleNotes)
        indexesForSpotlight = UserDefaults.standard.object(forKey: Key.indexesForSpotlight) as? Bool ?? true
        hidesFromScreenSharing = UserDefaults.standard.object(forKey: Key.hidesFromScreenSharing) as? Bool ?? true
        keepsCallsForDays = UserDefaults.standard.integer(forKey: Key.keepsCallsForDays)
        consentMessage = UserDefaults.standard.string(forKey: Key.consentMessage) ?? Self.defaultConsentMessage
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

    static let obsidianID = "md.obsidian"

    static var obsidianInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: obsidianID) != nil
    }

    private static var obsidianConfig: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/obsidian/obsidian.json")
    }

    enum VaultResult {
        /// Obsidian knows the vault and was asked to open it.
        case opened
        /// Obsidian is running, so it has to be pointed at the folder by hand.
        case openByHand(URL)
    }

    /// Makes Documents/Earshot an Obsidian vault and opens it, so nobody has
    /// to know what a vault is. Obsidian keeps its vault list in its own
    /// file and rewrites it while running, so the vault is only added there
    /// while Obsidian is closed.
    func makeObsidianVault() throws -> VaultResult {
        let folder = Self.defaultFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        destination = .obsidian
        folderPath = folder.path
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.obsidianID).first
        guard let id = try Self.knownVaultID(for: folder) ?? (running == nil ? Self.addVault(folder) : nil) else {
            running?.activate()
            return .openByHand(folder)
        }
        var components = URLComponents()
        components.scheme = "obsidian"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "vault", value: id)]
        if let url = components.url { NSWorkspace.shared.open(url) }
        return .opened
    }

    private static func readObsidianConfig() throws -> [String: Any] {
        guard let data = try? Data(contentsOf: obsidianConfig) else { return [:] }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return json
    }

    private static func knownVaultID(for folder: URL) throws -> String? {
        let vaults = try readObsidianConfig()["vaults"] as? [String: [String: Any]] ?? [:]
        return vaults.first { ($0.value["path"] as? String) == folder.path }?.key
    }

    /// Adds the folder to Obsidian's vault list, keeping everything else in it.
    private static func addVault(_ folder: URL) throws -> String {
        var json = try readObsidianConfig()
        var vaults = json["vaults"] as? [String: Any] ?? [:]
        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
        vaults[id] = ["path": folder.path, "ts": Int(Date().timeIntervalSince1970 * 1000), "open": true]
        json["vaults"] = vaults
        let data = try JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])
        try FileManager.default.createDirectory(at: obsidianConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: obsidianConfig, options: .atomic)
        return id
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
        guard let data = try? Data(contentsOf: obsidianConfig),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vaults = json["vaults"] as? [String: [String: Any]] else { return [] }
        return vaults.values
            .compactMap { $0["path"] as? String }
            .filter { FileManager.default.fileExists(atPath: $0) }
            .sorted()
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
}
