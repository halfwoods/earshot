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
    /// The first paragraph of the note's summary, when it has one.
    var overview: String? = nil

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
        let rest = String(body[end.upperBound...])
        return CallNote(
            url: url,
            relativePath: relative,
            title: fields["title"] ?? CallTranscript.title(app: fields["app"] ?? "Unknown"),
            date: fields["date"] ?? "",
            start: fields["start"] ?? "",
            duration: fields["duration"] ?? "",
            app: fields["app"] ?? "",
            attendees: attendees,
            overview: CallDocument.parse(rest).overview
        )
    }

    /// Attendees as people read them: Obsidian links lose their brackets.
    var attendeeNames: [String] {
        attendees.map(Self.displayName).filter { !$0.isEmpty }
    }

    static func displayName(_ attendee: String) -> String {
        guard attendee.hasPrefix("[["), attendee.hasSuffix("]]") else { return attendee }
        return String(attendee.dropFirst(2).dropLast(2))
    }

    /// The note's text after its properties.
    func body() -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8), text.hasPrefix("---\n"),
              let end = text.dropFirst(4).range(of: "\n---") else { return nil }
        return String(text[end.upperBound...])
    }

    /// The call's date, from its date property.
    var day: Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: date)
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return value }
        return String(value.dropFirst().dropLast())
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }
}

/// A note's text read back into its parts, for showing a call inside
/// Earshot, in Apple Notes and in Spotlight.
struct CallDocument: Equatable {
    enum Item: Equatable {
        case turn(speaker: String, time: String, text: String)
        /// A pause, a warning, or anything else written in the note.
        case text(String)
    }

    var overview: String?
    var actionItems: [String] = []
    var items: [Item] = []

    private static let turn = #/^\*\*(.+?)\*\* \[([0-9:]+)\]: (.*)$/#

    /// `body` is the note after its properties. Summaries Earshot adds sit
    /// under Summary and Action items headings, above a Transcript heading.
    static func parse(_ body: String) -> CallDocument {
        var document = CallDocument()
        var section = ""
        var overview: [String] = []
        for raw in body.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                section = String(line.dropFirst(3)).lowercased()
                continue
            }
            guard !line.isEmpty, !line.hasPrefix("# ") else { continue }
            switch section {
            case "summary":
                if !line.hasPrefix("_Written on this Mac") { overview.append(line) }
            case "action items":
                if line.hasPrefix("- ") { document.actionItems.append(String(line.dropFirst(2))) }
            default:
                if let match = line.wholeMatch(of: turn) {
                    document.items.append(.turn(speaker: String(match.1), time: String(match.2), text: String(match.3)))
                } else {
                    document.items.append(.text(plain(line)))
                }
            }
        }
        document.overview = overview.isEmpty ? nil : overview.joined(separator: " ")
        return document
    }

    /// Italics and quote marks are how the note styles its asides.
    private static func plain(_ line: String) -> String {
        var text = line
        if text.hasPrefix("> ") { text = String(text.dropFirst(2)) }
        if text.count > 1, text.hasPrefix("_"), text.hasSuffix("_") { text = String(text.dropFirst().dropLast()) }
        return text
    }

    /// The conversation as plain lines, "Speaker: text".
    var transcriptLines: [String] {
        items.map { item in
            switch item {
            case .turn(let speaker, _, let text): return "\(speaker): \(text)"
            case .text(let text): return text
            }
        }
    }

    /// The whole call as plain text, for copying and for Spotlight.
    func plainText(title: String, details: String) -> String {
        var lines = [title, details, ""]
        if let overview { lines += ["Summary", overview, ""] }
        if !actionItems.isEmpty { lines += ["Action items"] + actionItems.map { "- \($0)" } + [""] }
        lines += transcriptLines
        return lines.joined(separator: "\n")
    }
}

/// The most recent call with someone on an upcoming meeting, so the menu can
/// say where things were left.
struct LastCall: Equatable {
    let call: CallNote
    /// Who it was with; nil when it only shares the meeting's title.
    let person: String?

    /// `calls` are newest first. People are matched by name or address; a
    /// call with the same title counts when nobody matches.
    static func find(for meeting: CalendarMatch, in calls: [CallNote]) -> LastCall? {
        var wanted: [String: String] = [:]
        for attendee in meeting.attendees {
            let name = NoteWriter.name(of: attendee)
            guard !name.isEmpty else { continue }
            wanted[name.lowercased()] = name
            if let email = attendee.email?.lowercased() { wanted[email] = name }
        }
        for call in calls {
            if let person = call.attendeeNames.lazy.compactMap({ wanted[$0.lowercased()] }).first {
                return LastCall(call: call, person: person)
            }
        }
        let title = meeting.title.lowercased()
        return calls.first { $0.title.lowercased() == title }.map { LastCall(call: $0, person: nil) }
    }

    /// "Last call with Jane · 12 Dec".
    func label(locale: Locale = .current) -> String {
        let who = person.map { "Last call with \($0.components(separatedBy: " ").first ?? $0)" } ?? "Last time"
        guard let day = call.day else { return who }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate("dMMM")
        return "\(who) · \(formatter.string(from: day))"
    }
}
