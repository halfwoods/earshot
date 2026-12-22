import AppKit
import Foundation

/// Connects Earshot's read-only MCP server to Claude and other AI apps.
enum ClaudeConnection {
    static let serverName = "earshot"

    static var executablePath: String {
        Bundle.main.executableURL?.path ?? "/Applications/Earshot.app/Contents/MacOS/Earshot"
    }

    static var claudeCodeCommand: String {
        "claude mcp add --scope user \(serverName) -- \"\(executablePath)\" --mcp"
    }

    static var codexCommand: String {
        "codex mcp add \(serverName) -- \"\(executablePath)\" --mcp"
    }

    private static var serverConfig: [String: Any] {
        ["command": executablePath, "args": ["--mcp"]]
    }

    /// What MCP apps such as LM Studio, Windsurf or Zed take in their settings.
    static var mcpConfigJSON: String {
        let json = ["mcpServers": [serverName: serverConfig]]
        let data = (try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(data: data, encoding: .utf8) ?? ""
    }

    static var cursorInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.todesktop.230313mzl4w4u92") != nil
    }

    /// Cursor's install link carries the server's settings as Base64 JSON.
    static var cursorInstallURL: URL? {
        guard let data = try? JSONSerialization.data(withJSONObject: serverConfig, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        var components = URLComponents()
        components.scheme = "cursor"
        components.host = "anysphere.cursor-deeplink"
        components.path = "/mcp/install"
        components.queryItems = [URLQueryItem(name: "name", value: serverName), URLQueryItem(name: "config", value: data.base64EncodedString())]
        return components.url
    }

    private static var desktopConfig: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
    }

    static var claudeDesktopInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") != nil
    }

    static var addedToClaudeDesktop: Bool {
        guard let json = readDesktopConfig(), let servers = json["mcpServers"] as? [String: Any] else { return false }
        return servers[serverName] != nil
    }

    /// Adds Earshot to Claude Desktop's MCP servers, keeping every other
    /// setting in the file. Claude Desktop reads it when it next starts.
    static func addToClaudeDesktop() throws {
        var json = readDesktopConfig() ?? [:]
        var servers = json["mcpServers"] as? [String: Any] ?? [:]
        servers[serverName] = ["command": executablePath, "args": ["--mcp"]]
        json["mcpServers"] = servers
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try FileManager.default.createDirectory(at: desktopConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: desktopConfig, options: .atomic)
    }

    private static func readDesktopConfig() -> [String: Any]? {
        guard let data = try? Data(contentsOf: desktopConfig) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Shown in Settings so people know what they can ask once connected.
    static let exampleQuestions = [
        "What did I agree to on my last call?",
        "Summarise yesterday's call with Acme and list the next steps.",
        "What has Jane said about pricing across our calls?",
        "Which calls this week mentioned the renewal?",
        "Write a follow-up email from my last call.",
        "What questions came up most in this month's calls?",
    ]

    /// Prompts for Claude scheduled tasks. Claude reads calls through the
    /// MCP tools and writes notes into the notes folder the task runs in.
    /// Transcripts are recognised by their type property, so the prompts
    /// work wherever the transcripts sit.
    static func meetingNotesPrompt(obsidian: Bool, subfolder: String) -> String {
        """
        Every weekday at 6 pm: use the Earshot tools to list today's calls. For each call that doesn't yet have a note in "Meeting notes/", read its transcript with get_call and write "Meeting notes/<the transcript's file name>.md" containing: a short summary, decisions made, and action items with owners. Link back to the transcript with \(transcriptLink(obsidian: obsidian, subfolder: subfolder)) and copy its attendees property. Never edit Earshot's transcripts (notes with "type: call-transcript").
        """
    }

    static func attendeesPrompt(obsidian: Bool, subfolder: String) -> String {
        """
        Every Friday at 5 pm: use the Earshot tools to list this week's calls. For each attendee listed by name (the name inside the brackets if it's written as a [[link]]; skip email addresses, and any name containing "/", "\\" or ":" or starting with "."), make sure "People/<name>.md" exists, creating it with a "## Calls" heading if not. Under "## Calls", add one line per call they were on that isn't listed yet: a link to the call (\(transcriptLink(obsidian: obsidian, subfolder: subfolder))), its date, and a one-sentence summary of what was discussed with them. Only create or edit files directly inside "People/", don't change anything else on a person's page, and never edit Earshot's transcripts (notes with "type: call-transcript").
        """
    }

    private static func transcriptLink(obsidian: Bool, subfolder: String) -> String {
        obsidian
            ? "[[\(subfolder.isEmpty ? "" : subfolder + "/")<the transcript's file name>]]"
            : "a relative Markdown link to the transcript's file"
    }
}
