import Foundation
import Speech

struct SpeechLanguage: Identifiable, Hashable {
    let id: String
    let name: String

    /// Languages Apple can transcribe on this Mac without sending audio away.
    static func available() async -> [SpeechLanguage] {
        var locales: [Locale] = []
        if #available(macOS 26.0, *) {
            locales = await SpeechTranscriber.supportedLocales
        }
        if locales.isEmpty {
            locales = SFSpeechRecognizer.supportedLocales().filter {
                SFSpeechRecognizer(locale: $0)?.supportsOnDeviceRecognition == true
            }
        }
        return Set(locales.map { $0.identifier(.bcp47) })
            .map { SpeechLanguage(id: $0, name: name(of: $0)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func name(of id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }
}

/// Setup's check that both sides of a call can be heard: the user speaks, then
/// the Mac does. Runs the same capture and recognizers as a real call and
/// saves nothing.
@MainActor
final class SpeechTest: ObservableObject {
    enum Phase: Equatable {
        case idle
        case preparing
        case listeningToYou
        case listeningToMac
        case finished
        case failed(String)
    }

    static let shared = SpeechTest()

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var mine = ""
    @Published private(set) var theirs = ""

    private nonisolated static let limit: TimeInterval = 15
    private let stop = Flag()

    var isRunning: Bool {
        switch phase {
        case .preparing, .listeningToYou, .listeningToMac: return true
        case .idle, .finished, .failed: return false
        }
    }

    func run(language: String) {
        guard !isRunning else { return }
        phase = .preparing
        mine = ""
        theirs = ""
        stop.value = false
        let stop = stop
        CallDetector.shared.setRecording(true)
        CallSession.queue.async {
            let session = CallSession(app: "Test", calendar: nil, language: language, keepsJournal: false) { speaker, text in
                Task { @MainActor in self.heard(speaker, text) }
            }
            var failure: String?
            do {
                try CallSession.requestPermissions()
                try session.start()
                self.show(.listeningToYou)
                self.wait(stop) { !$0.mine.isEmpty }
                self.show(.listeningToMac)
                if !stop.value { Self.speak(language: language) }
                self.wait(stop) { !$0.theirs.isEmpty }
                _ = session.finish()
            } catch {
                failure = error.localizedDescription
            }
            DispatchQueue.main.async {
                self.phase = failure.map(Phase.failed) ?? .finished
                // A call that interrupted the test has already claimed the detector.
                if !stop.value { CallDetector.shared.setRecording(false) }
            }
        }
    }

    /// Makes way for a real call, which waits its turn on the session queue.
    func interruptForCall() {
        if isRunning { stop.value = true }
    }

    private func heard(_ speaker: Speaker, _ text: String) {
        switch (phase, speaker) {
        case (.listeningToYou, .me): mine = text
        // The Mac's voice reaches the mic too, so only its own channel counts here.
        case (.listeningToMac, .them): theirs = text
        default: break
        }
    }

    private nonisolated func show(_ phase: Phase) {
        DispatchQueue.main.async { self.phase = phase }
    }

    /// Waits for words, then a moment longer so the rest of the sentence shows.
    private nonisolated func wait(_ stop: Flag, until heard: @escaping @MainActor (SpeechTest) -> Bool) {
        let deadline = Date().addingTimeInterval(Self.limit)
        while Date() < deadline, !stop.value {
            if DispatchQueue.main.sync(execute: { MainActor.assumeIsolated { heard(self) } }) {
                Thread.sleep(forTimeInterval: 2.5)
                return
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// A separate process, because Earshot leaves its own sound out of calls.
    private nonisolated static func speak(language: String) {
        let phrases = ["en": "This is the other side of the call.", "fr": "Voici l'autre côté de l'appel.", "de": "Das ist die andere Seite des Anrufs.", "es": "Este es el otro lado de la llamada."]
        let code = String(language.prefix(2))
        guard let phrase = phrases[code] else { return }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = (["en": ["-v", "Samantha"], "fr": ["-v", "Thomas"], "de": ["-v", "Anna"], "es": ["-v", "Mónica"]][code] ?? []) + [phrase]
        try? say.run()
    }

    /// Whether the Mac speaks a phrase itself for this language.
    nonisolated static func speaksPhrase(in language: String) -> Bool {
        ["en", "fr", "de", "es"].contains(String(language.prefix(2)))
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }
}
