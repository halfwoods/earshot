import Foundation

/// A call's finished lines, written to disk as they arrive so a crash, a quit
/// or a power cut mid-call doesn't lose the transcript. Deleted once the note
/// is saved; any left over are turned into notes at the next launch.
/// One JSON object per line: a header, then one per segment or pause.
final class CallJournal: @unchecked Sendable {
    private struct Header: Codable {
        let app: String
        let startedAt: Date
        let calendar: CalendarMatch?
    }

    let url: URL
    /// Segments arrive on recognizer threads.
    private let lock = NSLock()
    private var handle: FileHandle?

    /// Returns nil when the file can't be created; the call still transcribes,
    /// it just isn't protected against a crash.
    init?(app: String, calendar: CalendarMatch?, startedAt: Date, in folder: URL? = nil) {
        do {
            let folder = try folder ?? Self.defaultFolder()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            url = folder.appendingPathComponent("\(UUID().uuidString).jsonl")
            let header = try Self.line(Header(app: app, startedAt: startedAt, calendar: calendar))
            guard FileManager.default.createFile(atPath: url.path, contents: header, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            handle = try FileHandle(forWritingTo: url)
            try handle?.seekToEnd()
        } catch {
            NSLog("[Earshot] Crash recovery is off for this call: \(error.localizedDescription)")
            return nil
        }
    }

    func append(_ segment: Segment) {
        write(segment)
    }

    private func write(_ value: some Encodable) {
        guard let data = try? Self.line(value) else { return }
        lock.lock()
        defer { lock.unlock() }
        do {
            try handle?.write(contentsOf: data)
            // Flushed per line so a power cut loses at most the line in progress.
            try handle?.synchronize()
        } catch {
            NSLog("[Earshot] Couldn't add a line to the recovery file: \(error.localizedDescription)")
        }
    }

    func append(_ pause: Pause) {
        write(pause)
    }

    func close() {
        lock.lock()
        try? handle?.close()
        handle = nil
        lock.unlock()
    }

    func delete() {
        close()
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Recovery

    /// Saves a note for every call that was cut off, and returns where they
    /// landed. A file whose note can't be saved stays for the next launch.
    static func recoverAll(from folder: URL? = nil, to callsFolder: URL?, obsidianLinks: Bool) -> [URL] {
        guard let folder = folder ?? (try? defaultFolder()),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return [] }
        var notes: [URL] = []
        for file in files where file.pathExtension == "jsonl" {
            guard let transcript = transcript(at: file) else {
                // Nothing was said before it stopped, so there's nothing to keep.
                try? FileManager.default.removeItem(at: file)
                continue
            }
            do {
                notes.append(try NoteWriter.save(transcript, to: callsFolder, obsidianLinks: obsidianLinks))
                try? FileManager.default.removeItem(at: file)
            } catch {
                NSLog("[Earshot] Couldn't save a recovered call: \(error.localizedDescription)")
            }
        }
        return notes
    }

    /// The transcript in a leftover file, or nil when it holds no speech.
    /// A line cut short by the crash is skipped.
    static func transcript(at file: URL) -> CallTranscript? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let lines = data.split(separator: UInt8(ascii: "\n"))
        let decoder = JSONDecoder()
        guard let first = lines.first, let header = try? decoder.decode(Header.self, from: first) else { return nil }
        let buffer = TranscriptBuffer()
        var pauses: [Pause] = []
        for line in lines.dropFirst() {
            if let segment = try? decoder.decode(Segment.self, from: line) {
                buffer.append(segment)
            } else if let pause = try? decoder.decode(Pause.self, from: line) {
                pauses.append(pause)
            }
        }
        let segments = buffer.snapshot()
        guard let lastEndMs = segments.map(\.endMs).max() else { return nil }
        return CallTranscript(
            app: header.app,
            calendar: header.calendar,
            startedAt: header.startedAt,
            endedAt: header.startedAt.addingTimeInterval(Double(lastEndMs) / 1000),
            segments: segments,
            pauses: pauses,
            endedEarly: .earshotStopped
        )
    }

    private static func line(_ value: some Encodable) throws -> Data {
        try JSONEncoder().encode(value) + Data("\n".utf8)
    }

    private static func defaultFolder() throws -> URL {
        try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Earshot/Unfinished", isDirectory: true)
    }
}
