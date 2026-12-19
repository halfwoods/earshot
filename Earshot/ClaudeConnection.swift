import AppKit
import Foundation

/// Connects Earshot's read-only MCP server to Claude Desktop and Claude Code.
enum ClaudeConnection {
    static let serverName = "earshot"

    static var executablePath: String {
        Bundle.main.executableURL?.path ?? "/Applications/Earshot.app/Contents/MacOS/Earshot"
    }

    static var claudeCodeCommand: String {
        "claude mcp add --scope user \(serverName) -- \"\(executablePath)\" --mcp"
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

    /// Prompts for Claude scheduled tasks. Claude reads calls through the
    /// MCP tools and writes notes into the vault folder the task runs in.
    static func meetingNotesPrompt(folder: String) -> String {
        """
        Every weekday at 6 pm: use the Earshot tools to list today's calls. For each call that doesn't yet have a note in "Meeting notes/", read its transcript with get_call and write "Meeting notes/<the transcript's file name>.md" containing: a short summary, decisions made, and action items with owners. Link back to the transcript with [[\(folder)/<the transcript's file name>]] and copy its attendees property. Never edit the transcripts in "\(folder)/".
        """
    }

    static func attendeesPrompt(folder: String) -> String {
        """
        Every Friday at 5 pm: use the Earshot tools to list this week's calls. For each attendee written as an [[Obsidian link]] whose name is plain text (no "/", "\\", ":" or leading "."; skip any other name), make sure "People/<name>.md" exists, creating it with a "## Calls" heading if not. Under "## Calls", add one line per call they were on that isn't listed yet: the call's link ([[\(folder)/<file name>]]), its date, and a one-sentence summary of what was discussed with them. Only create or edit files directly inside "People/", don't change anything else on a person's page, and never edit the transcripts in "\(folder)/".
        """
    }
}
