import Foundation

/// A read-only MCP server over stdio (newline-delimited JSON-RPC 2.0) that
/// serves the call notes in the notes folder. Claude starts it as `Earshot --mcp`.
enum MCPServer {
    private static let protocolVersion = "2025-06-18"
    private static let defaultLimit = 20

    static func run() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8),
                  let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
                continue
            }
            // Notifications carry no id and get no reply.
            guard let id = message["id"] else { continue }
            let method = message["method"] as? String ?? ""
            let params = message["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                let requested = params["protocolVersion"] as? String
                reply(id, [
                    "protocolVersion": requested ?? protocolVersion,
                    "capabilities": ["tools": [:]],
                    "serverInfo": ["name": "earshot", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"],
                    "instructions": "Read-only access to call transcripts that Earshot saved as Markdown notes on the user's Mac. Speakers are labelled Me (the user) and Them (everyone else on the call).",
                ])
            case "ping":
                reply(id, [:])
            case "tools/list":
                reply(id, ["tools": tools])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                do {
                    reply(id, ["content": [["type": "text", "text": try call(name, arguments)]]])
                } catch {
                    reply(id, ["content": [["type": "text", "text": error.localizedDescription]], "isError": true])
                }
            default:
                send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
            }
        }
        exit(0)
    }

    // MARK: Tools

    private static let tools: [[String: Any]] = [
        tool("list_calls",
             "List saved calls, newest first, with title, date, duration, app, attendees and path.",
             [
                "since": ["type": "string", "description": "Earliest date, YYYY-MM-DD"],
                "until": ["type": "string", "description": "Latest date, YYYY-MM-DD"],
                "attendee": ["type": "string", "description": "Only calls with an attendee whose name or email contains this"],
                "limit": ["type": "integer", "description": "Maximum calls to return (default 20)"],
             ]),
        tool("get_call",
             "Return one call's full note: properties and transcript.",
             ["path": ["type": "string", "description": "The path list_calls or search_calls returned"]],
             required: ["path"]),
        tool("search_calls",
             "Find transcript lines containing the query (case-insensitive), with their call.",
             [
                "query": ["type": "string", "description": "Words to find"],
                "limit": ["type": "integer", "description": "Maximum matching lines (default 20)"],
             ],
             required: ["query"]),
        tool("latest_call", "Return the most recent call's full note.", [:]),
    ]

    private static func tool(_ name: String, _ description: String, _ properties: [String: Any], required: [String] = []) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": ["type": "object", "properties": properties, "required": required],
            "annotations": ["readOnlyHint": true],
        ]
    }

    private struct ToolError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func call(_ name: String, _ arguments: [String: Any]) throws -> String {
        let notes = try loadNotes()
        let limit = max(1, arguments["limit"] as? Int ?? defaultLimit)
        switch name {
        case "list_calls":
            let since = arguments["since"] as? String
            let until = arguments["until"] as? String
            let attendee = (arguments["attendee"] as? String)?.lowercased()
            let matches = notes.filter { note in
                (since.map { note.date >= $0 } ?? true)
                    && (until.map { note.date <= $0 } ?? true)
                    && (attendee.map { query in note.attendees.contains { $0.lowercased().contains(query) } } ?? true)
            }
            guard !matches.isEmpty else { return "No calls match." }
            return matches.prefix(limit).map(\.summary).joined(separator: "\n\n")
        case "get_call":
            guard let path = arguments["path"] as? String else { throw ToolError("path is required.") }
            guard let note = notes.first(where: { $0.url.path == path || $0.relativePath == path }) else {
                throw ToolError("No call at \(path). Use list_calls to find paths.")
            }
            return try String(contentsOf: note.url, encoding: .utf8)
        case "search_calls":
            guard let query = (arguments["query"] as? String)?.lowercased(), !query.isEmpty else { throw ToolError("query is required.") }
            var hits: [String] = []
            for note in notes {
                let text = (try? String(contentsOf: note.url, encoding: .utf8)) ?? ""
                for line in text.components(separatedBy: "\n") where line.hasPrefix("**") && line.lowercased().contains(query) {
                    hits.append("\(note.title) (\(note.date), \(note.relativePath)):\n\(line)")
                    if hits.count >= limit { return hits.joined(separator: "\n\n") }
                }
            }
            return hits.isEmpty ? "No transcript lines contain “\(query)”." : hits.joined(separator: "\n\n")
        case "latest_call":
            guard let note = notes.first else { return "No calls saved yet." }
            return try String(contentsOf: note.url, encoding: .utf8)
        default:
            throw ToolError("Unknown tool \(name).")
        }
    }

    // MARK: Notes

    private struct Note {
        let url: URL
        let relativePath: String
        let title: String
        let date: String
        let start: String
        let duration: String
        let app: String
        let attendees: [String]

        var summary: String {
            var lines = ["\(title) — \(date) \(start), \(duration), \(app)"]
            if !attendees.isEmpty { lines.append("Attendees: \(attendees.joined(separator: ", "))") }
            lines.append("Path: \(relativePath)")
            return lines.joined(separator: "\n")
        }
    }

    private static func loadNotes() throws -> [Note] {
        let settings = AppSettings()
        guard let root = settings.folderPath, let folder = settings.callsFolder else {
            throw ToolError("Earshot has no notes folder set. Open Earshot → Settings and choose where to save notes.")
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "md" }
            .compactMap { parse($0, root: root) }
            .sorted { ($0.date, $0.start, $0.relativePath) > ($1.date, $1.start, $1.relativePath) }
    }

    /// Reads the properties Earshot writes; skips notes it didn't write.
    private static func parse(_ url: URL, root: String) -> Note? {
        guard let text = try? String(contentsOf: url, encoding: .utf8), text.hasPrefix("---\n") else { return nil }
        let body = text.dropFirst(4)
        guard let end = body.range(of: "\n---") else { return nil }
        var fields: [String: String] = [:]
        var attendees: [String] = []
        var inAttendees = false
        for line in body[..<end.lowerBound].components(separatedBy: "\n") {
            if line.hasPrefix("  - "), inAttendees {
                attendees.append(unquote(String(line.dropFirst(4))))
                continue
            }
            inAttendees = false
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon])
            let value = unquote(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            if key == "attendees" { inAttendees = true } else { fields[key] = value }
        }
        guard fields["type"] == "call-transcript" else { return nil }
        let relative = url.path.hasPrefix(root + "/") ? String(url.path.dropFirst(root.count + 1)) : url.lastPathComponent
        return Note(
            url: url,
            relativePath: relative,
            title: fields["title"] ?? "\(fields["app"] ?? "Unknown") call",
            date: fields["date"] ?? "",
            start: fields["start"] ?? "",
            duration: fields["duration"] ?? "",
            app: fields["app"] ?? "",
            attendees: attendees
        )
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return value }
        return String(value.dropFirst().dropLast())
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    // MARK: Transport

    private static func reply(_ id: Any, _ result: [String: Any]) {
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]),
              let line = String(data: data, encoding: .utf8) else { return }
        print(line)
    }
}
