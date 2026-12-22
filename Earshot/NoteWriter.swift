import Foundation

enum NoteWriter {
    /// Writes the note into the chosen folder, or into Application Support
    /// when none is set or it can't be reached. Returns where it landed.
    /// `obsidianLinks` writes attendees as [[links]] rather than plain names.
    static func save(_ transcript: CallTranscript, to callsFolder: URL?, obsidianLinks: Bool) throws -> URL {
        let markdown = render(transcript, obsidianLinks: obsidianLinks)
        let name = fileName(for: transcript)
        if let folder = callsFolder {
            do {
                return try write(markdown, named: name, in: folder)
            } catch {
                NSLog("[Earshot] Notes folder write failed, saving locally: \(error.localizedDescription)")
            }
        }
        return try write(markdown, named: name, in: fallbackFolder())
    }

    static func render(_ transcript: CallTranscript, obsidianLinks: Bool) -> String {
        let day = format(transcript.startedAt, "yyyy-MM-dd")
        let start = format(transcript.startedAt, "HH:mm")
        let minutes = max(1, Int(transcript.endedAt.timeIntervalSince(transcript.startedAt) / 60))
        var lines = ["---", "type: call-transcript"]
        if let calendar = transcript.calendar {
            lines.append("title: \(yaml(calendar.title))")
        }
        lines += [
            "date: \(day)",
            "start: \"\(start)\"",
            "end: \"\(format(transcript.endedAt, "HH:mm"))\"",
            "duration: \(minutes)m",
            "app: \(yaml(transcript.app))",
        ]
        let attendees = transcript.calendar?.attendees ?? []
        if !attendees.isEmpty {
            lines.append("attendees:")
            lines += attendees.map { "  - \(yaml(obsidianLinks ? link(for: $0) : name(of: $0)))" }
        }
        if transcript.endedEarly != nil {
            lines.append("status: incomplete")
        }
        lines += ["tags: [call]", "---", "", "# \(title(of: transcript)) — \(day) \(start)", ""]
        switch transcript.endedEarly {
        case .speechStopped:
            lines += ["> Apple Speech stopped during this call, so the transcript ends early.", ""]
        case .earshotStopped:
            lines += ["> Earshot stopped before this call ended, so the transcript ends early and the end time is when the last words were heard.", ""]
        case nil:
            break
        }
        if transcript.segments.isEmpty {
            lines.append("_No speech was transcribed._")
        }
        lines += conversation(transcript)
        return lines.joined(separator: "\n")
    }

    /// The transcript's turns and pauses as Markdown paragraphs, each followed
    /// by a blank line. Also what the menu shows and copies during a call.
    static func conversation(_ transcript: CallTranscript) -> [String] {
        markdown(conversationItems(transcript))
    }

    static func markdown(_ items: [ConversationItem]) -> [String] {
        items.flatMap { item -> [String] in
            switch item {
            case .turn(let speaker, _, let startMs, let text):
                return ["**\(speaker)** [\(timestamp(startMs))]: \(singleLine(text))", ""]
            case .pause(let pause):
                let end = pause.resumedMs.map { "to \(timestamp($0))" } ?? "until the call ended"
                return ["_Paused from \(timestamp(pause.pausedMs)) \(end)._", ""]
            }
        }
    }

    enum ConversationItem: Equatable {
        case turn(speaker: String, isMe: Bool, startMs: UInt64, text: String)
        case pause(Pause)
    }

    /// Turns and pauses in order, with the other person's name when the
    /// invite has one. The note and the window during a call both use this.
    static func conversationItems(_ transcript: CallTranscript) -> [ConversationItem] {
        var items: [ConversationItem] = []
        let them = otherPerson(in: transcript.calendar) ?? Speaker.them.rawValue
        func write(_ segments: [Segment]) {
            for turn in turns(segments) {
                let isMe = turn.speaker == .me
                items.append(.turn(speaker: isMe ? Speaker.me.rawValue : them, isMe: isMe, startMs: turn.startMs, text: turn.text))
            }
        }
        var rest = transcript.segments[...]
        for pause in transcript.pauses {
            let before = rest.prefix { $0.startMs < pause.pausedMs }
            write(Array(before))
            rest = rest.dropFirst(before.count)
            items.append(.pause(pause))
        }
        write(Array(rest))
        return items
    }

    /// The name to use instead of Them when the calendar lists exactly one
    /// other person. Asterisks and underscores would break the bold label.
    static func otherPerson(in calendar: CalendarMatch?) -> String? {
        guard let attendees = calendar?.attendees, attendees.count == 1,
              let name = personName(attendees[0]) else { return nil }
        let label = singleLine(clean(name, removing: "*_`"))
        return label.isEmpty || label.lowercased() == Speaker.me.rawValue.lowercased() ? nil : label
    }

    /// Puts a summary above the transcript and returns true. Does nothing when
    /// the note has changed since Earshot wrote it, so an edit is never overwritten.
    @discardableResult
    static func add(_ summary: CallSummary, to note: URL, written markdown: String) throws -> Bool {
        guard try String(contentsOf: note, encoding: .utf8) == markdown,
              let heading = markdown.range(of: "\n# "),
              let headingEnd = markdown.range(of: "\n\n", range: heading.upperBound..<markdown.endIndex) else { return false }
        var lines = ["## Summary", "", singleLine(summary.overview), ""]
        let items = summary.actionItems.map(singleLine).filter { !$0.isEmpty }
        if !items.isEmpty {
            lines += ["## Action items", ""] + items.map { "- \($0)" } + [""]
        }
        lines += ["_Written on this Mac by Apple Intelligence. Check it against the transcript._", "", "## Transcript", "", ""]
        var updated = markdown
        updated.insert(contentsOf: lines.joined(separator: "\n"), at: headingEnd.upperBound)
        try updated.write(to: note, atomically: true, encoding: .utf8)
        return true
    }

    /// Only notes with a summary have a Transcript heading to jump to.
    static func hasSummary(_ note: URL) -> Bool {
        (try? String(contentsOf: note, encoding: .utf8))?.contains("\n## Transcript\n") ?? false
    }

    /// Opens the note in Obsidian, at a heading if given. Obsidian finds the
    /// vault from the path and drops the .md, so the heading follows the name.
    static func obsidianURL(for note: URL, heading: String? = nil) -> URL? {
        var path = note.path
        if let heading { path = note.deletingPathExtension().path + "#" + heading }
        var components = URLComponents()
        components.scheme = "obsidian"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: path)]
        return components.url
    }

    /// Consecutive segments from one speaker read as a single turn.
    private static func turns(_ segments: [Segment]) -> [Segment] {
        var result: [Segment] = []
        for segment in segments {
            if let last = result.last, last.speaker == segment.speaker {
                result[result.count - 1] = Segment(
                    speaker: last.speaker,
                    startMs: last.startMs,
                    endMs: segment.endMs,
                    text: last.text + " " + segment.text
                )
            } else {
                result.append(segment)
            }
        }
        return result
    }

    static func timestamp(_ ms: UInt64) -> String {
        let seconds = ms / 1000
        let (h, m, s) = (seconds / 3600, seconds / 60 % 60, seconds % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    private static func title(of transcript: CallTranscript) -> String {
        singleLine(transcript.calendar?.title ?? CallTranscript.title(app: transcript.app))
    }

    private static func fileName(for transcript: CallTranscript) -> String {
        let name = singleLine(transcript.calendar?.title ?? transcript.app)
        let safe = clean(name, removing: "/\\:*?\"<>|#^[]").prefix(80)
        return "\(format(transcript.startedAt, "yyyy-MM-dd HHmm")) \(safe)"
    }

    /// Attendees with a name become Obsidian links, so each person's page
    /// lists their calls in its backlinks. Email-only attendees stay plain
    /// text rather than creating pages named after addresses.
    static func link(for attendee: Attendee) -> String {
        if let target = personName(attendee) { return "[[\(target)]]" }
        return plainEmail(of: attendee)
    }

    /// Outside Obsidian a link would show as literal brackets, so attendees
    /// are written as their names.
    static func name(of attendee: Attendee) -> String {
        personName(attendee) ?? plainEmail(of: attendee)
    }

    /// Names come from whoever sent the invite, and Claude's people-pages
    /// task turns them into file names, so no path characters survive in
    /// either note style.
    private static func personName(_ attendee: Attendee) -> String? {
        guard let name = attendee.name else { return nil }
        let cleaned = clean(singleLine(name), removing: "[]#^|\\/:")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Calendar addresses come from invites too, so anything that isn't a
    /// plain address is dropped rather than written into the note.
    private static func plainEmail(of attendee: Attendee) -> String {
        guard let email = attendee.email, email.wholeMatch(of: plainEmail) != nil else { return "" }
        return email
    }

    private static let plainEmail = #/[A-Za-z0-9_%+\-][A-Za-z0-9._%+\-]*@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+/#

    /// Calendar titles and names can carry line breaks that would otherwise
    /// start new Markdown lines, such as fake headings or speaker turns.
    static func singleLine(_ text: String) -> String {
        text.components(separatedBy: CharacterSet.newlines.union(.controlCharacters))
            .joined(separator: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
    }

    private static func clean(_ text: String, removing characters: String) -> String {
        text.components(separatedBy: CharacterSet(charactersIn: characters))
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A double-quoted YAML scalar, safe for titles with colons or quotes.
    private static func yaml(_ value: String) -> String {
        let escaped = singleLine(value)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// Writes to a temporary file first so Obsidian never sees a half-written note.
    private static func write(_ markdown: String, named name: String, in folder: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var target = folder.appendingPathComponent("\(name).md")
        var copy = 2
        while fm.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(name) (\(copy)).md")
            copy += 1
        }
        let temp = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        try markdown.write(to: temp, atomically: false, encoding: .utf8)
        try fm.moveItem(at: temp, to: target)
        return target
    }

    static func fallbackFolder() throws -> URL {
        try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Earshot/Notes", isDirectory: true)
    }

    private static func format(_ date: Date, _ pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
