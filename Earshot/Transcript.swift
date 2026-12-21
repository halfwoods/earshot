import Foundation

enum Speaker: String, Codable {
    case me = "Me"
    case them = "Them"
}

struct Segment: Codable {
    let speaker: Speaker
    /// Milliseconds from the start of the call.
    let startMs: UInt64
    let endMs: UInt64
    let text: String
}

/// A stretch the user asked Earshot not to transcribe.
struct Pause: Codable, Equatable {
    let pausedMs: UInt64
    /// Nil when the call ended while still paused.
    let resumedMs: UInt64?
}

/// Final segments from both recognizers. Callbacks arrive on recognizer
/// threads, so every access goes through the lock.
final class TranscriptBuffer {
    private let lock = NSLock()
    private var segments: [Segment] = []

    func append(_ segment: Segment) {
        let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lock.lock()
        segments.append(Segment(speaker: segment.speaker, startMs: segment.startMs, endMs: segment.endMs, text: text))
        lock.unlock()
    }

    func snapshot() -> [Segment] {
        lock.lock()
        let all = segments
        lock.unlock()
        return EchoFilter.removeEchoes(from: all).sorted { $0.startMs < $1.startMs }
    }
}

/// Without headphones the other side's voice leaks from the speakers into the
/// mic and comes back as a Me line repeating a Them line. Lines are compared
/// by text only.
enum EchoFilter {
    static let windowMs: UInt64 = 5_000
    static let minTokens = 3
    static let jaccard = 0.6
    static let containment = 0.8

    static func removeEchoes(from segments: [Segment]) -> [Segment] {
        let theirs = segments.filter { $0.speaker == .them }.map { ($0, tokens($0.text)) }
        return segments.filter { segment in
            guard segment.speaker == .me else { return true }
            let mine = tokens(segment.text)
            guard mine.count >= minTokens else { return true }
            return !theirs.contains { other, theirTokens in
                near(segment, other) && repeats(mine, theirTokens)
            }
        }
    }

    private static func near(_ a: Segment, _ b: Segment) -> Bool {
        a.startMs <= b.endMs + windowMs && b.startMs <= a.endMs + windowMs
    }

    private static func repeats(_ mine: Set<String>, _ theirs: Set<String>) -> Bool {
        guard theirs.count >= minTokens else { return false }
        let shared = Double(mine.intersection(theirs).count)
        return shared / Double(mine.union(theirs).count) >= jaccard
            || shared / Double(mine.count) >= containment
    }

    private static func tokens(_ text: String) -> Set<String> {
        // Word enumeration also splits languages written without spaces.
        var words = Set<String>()
        text.enumerateSubstrings(in: text.startIndex..., options: .byWords) { word, _, _, _ in
            if let word { words.insert(word.lowercased()) }
        }
        return words
    }
}

struct CallTranscript {
    /// The app name for a call started by hand with no call app found.
    static let unknownApp = "Call"

    /// The title of a call that matched no calendar event.
    static func title(app: String) -> String {
        app == unknownApp ? app : "\(app) call"
    }

    let app: String
    let calendar: CalendarMatch?
    let startedAt: Date
    let endedAt: Date
    let segments: [Segment]
    let pauses: [Pause]
    /// Set when the transcript stops before the call did; the note keeps what
    /// arrived before that.
    let endedEarly: EarlyEnd?

    enum EarlyEnd {
        case speechStopped
        /// Earshot quit or crashed, or the Mac shut down, mid-call; the note
        /// was recovered from the call's journal at the next launch.
        case earshotStopped
    }
}
