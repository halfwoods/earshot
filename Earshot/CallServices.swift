import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

extension CallNote {
    /// "Fri 19 Dec 2026 · 14:30 · 32m · Zoom", for headings and plain text.
    var details: String {
        var parts: [String] = []
        if let day {
            let formatter = DateFormatter()
            formatter.setLocalizedDateFormatFromTemplate("EEEdMMMyyyy")
            parts.append(formatter.string(from: day))
        } else if !date.isEmpty {
            parts.append(date)
        }
        parts += [start, duration, app].filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    func document() -> CallDocument? {
        body().map(CallDocument.parse)
    }
}

/// Adds saved calls to Apple Notes. Notes has no API for other apps, so this
/// goes through AppleScript, and macOS asks once for permission.
enum AppleNotes {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    /// The title and note are passed as arguments, never as script text.
    private static let script = """
        on run argv
            set noteBody to read (POSIX file (item 1 of argv)) as «class utf8»
            tell application "Notes"
                set notesAccount to default account
                if not (exists folder "Earshot" of notesAccount) then make new folder at notesAccount with properties {name:"Earshot"}
                make new note at folder "Earshot" of notesAccount with properties {body:noteBody}
            end tell
        end run
        """

    static func add(_ call: CallNote, document: CallDocument) throws {
        // The note goes through a file only this user can read, since any
        // process can see another's arguments.
        let body = FileManager.default.temporaryDirectory.appendingPathComponent("earshot-note-\(UUID().uuidString).html")
        guard FileManager.default.createFile(atPath: body.path, contents: Data(html(for: call, document: document).utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw Failure(errorDescription: "Earshot couldn't prepare the note for Apple Notes.")
        }
        defer { try? FileManager.default.removeItem(at: body) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, body.path]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let output = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw Failure(errorDescription: output.contains("-1743")
                ? "Earshot isn't allowed to use Notes. Turn it on in System Settings → Privacy & Security → Automation."
                : "Apple Notes didn't take the call. \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    /// Notes takes simple HTML: its first line becomes the note's title.
    static func html(for call: CallNote, document: CallDocument) -> String {
        var parts = ["<div><h1>\(escape(call.title))</h1></div>", "<div>\(escape(call.details))</div>"]
        if !call.attendeeNames.isEmpty {
            parts.append("<div>With \(escape(call.attendeeNames.joined(separator: ", ")))</div>")
        }
        if let overview = document.overview {
            parts += ["<div><br></div>", "<div><h2>Summary</h2></div>", "<div>\(escape(overview))</div>"]
        }
        if !document.actionItems.isEmpty {
            parts += ["<div><br></div>", "<div><h2>Action items</h2></div>",
                      "<ul>" + document.actionItems.map { "<li>\(escape($0))</li>" }.joined() + "</ul>"]
        }
        parts += ["<div><br></div>", "<div><h2>Transcript</h2></div>"]
        for item in document.items {
            switch item {
            case .turn(let speaker, let time, let text):
                parts.append("<div><b>\(escape(speaker))</b> <span style=\"color:#888\">\(escape(time))</span>: \(escape(text))</div>")
            case .text(let text):
                parts.append("<div><i>\(escape(text))</i></div>")
            }
        }
        return parts.joined()
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// Puts calls in Spotlight, so ⌘Space finds them by title, person or
/// anything said. Choosing one opens it in Earshot.
enum CallSearchIndex {
    private static let domain = "calls"

    static func replaceAll(with calls: [CallNote]) {
        let items = calls.compactMap(item)
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in
            CSSearchableIndex.default().indexSearchableItems(items) { error in
                if let error { NSLog("[Earshot] Spotlight indexing failed: \(error.localizedDescription)") }
            }
        }
    }

    static func add(_ call: CallNote) {
        guard let item = item(for: call) else { return }
        CSSearchableIndex.default().indexSearchableItems([item]) { error in
            if let error { NSLog("[Earshot] Spotlight indexing failed: \(error.localizedDescription)") }
        }
    }

    static func remove(_ urls: [URL]) {
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: urls.map(\.path)) { _ in }
    }

    static func removeAll() {
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in }
    }

    private static func item(for call: CallNote) -> CSSearchableItem? {
        guard let document = call.document() else { return nil }
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = call.title
        attributes.displayName = call.title
        attributes.contentDescription = [call.details, call.overview].compactMap { $0 }.joined(separator: "\n")
        attributes.textContent = document.plainText(title: call.title, details: call.details)
        attributes.keywords = call.attendeeNames + ["call", "transcript"]
        attributes.contentCreationDate = call.day
        return CSSearchableItem(uniqueIdentifier: call.url.path, domainIdentifier: domain, attributeSet: attributes)
    }
}

/// Moves calls past the chosen age to the Trash, where they can still be restored.
enum CallCleanup {
    static func expired(_ calls: [CallNote], keepingDays days: Int, now: Date, calendar: Calendar = .current) -> [CallNote] {
        guard days > 0, let cutoff = calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now)) else { return [] }
        return calls.filter { call in call.day.map { $0 < cutoff } ?? false }
    }

    /// The notes that went to the Trash.
    static func moveToTrash(_ calls: [CallNote]) -> [URL] {
        calls.compactMap { call in
            do {
                try FileManager.default.trashItem(at: call.url, resultingItemURL: nil)
                return call.url
            } catch {
                NSLog("[Earshot] Couldn't move an old call to the Trash: \(error.localizedDescription)")
                return nil
            }
        }
    }
}
