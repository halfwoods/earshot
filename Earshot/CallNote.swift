import Foundation

/// A saved call, read back from the properties at the top of its note.
struct CallNote: Equatable {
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

    /// Every call in the folder, newest first.
    static func all(in folder: URL, root: String) -> [CallNote] {
        markdownFiles(in: folder)
            .compactMap { parse($0, root: root) }
            .sorted { ($0.date, $0.start, $0.relativePath) > ($1.date, $1.start, $1.relativePath) }
    }

    /// File names start with the call's date and time, so the newest calls are
    /// found without opening every note.
    static func recent(_ count: Int, in folder: URL, root: String) -> [CallNote] {
        var notes: [CallNote] = []
        for file in markdownFiles(in: folder).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            guard file.lastPathComponent.prefixMatch(of: datedName) != nil, let note = parse(file, root: root) else { continue }
            notes.append(note)
            if notes.count == count { break }
        }
        return notes
    }

    private static let datedName = #/\d{4}-\d{2}-\d{2} \d{4} /#

    private static func markdownFiles(in folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "md" }
    }

    /// Reads the properties Earshot writes; skips notes it didn't write.
    private static func parse(_ url: URL, root: String) -> CallNote? {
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
        return CallNote(
            url: url,
            relativePath: relative,
            title: fields["title"] ?? CallTranscript.title(app: fields["app"] ?? "Unknown"),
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
}
