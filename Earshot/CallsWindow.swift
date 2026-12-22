import AppKit
import SwiftUI

/// Every saved call in one window: a searchable list, and the chosen call
/// shown with its summary and transcript. People without Obsidian read
/// their calls here instead of as raw Markdown.
enum CallsWindow {
    private static var window: NSWindow?
    private static var library: CallLibrary?

    @MainActor
    static func show(settings: AppSettings, selecting note: URL? = nil) {
        let library = self.library ?? CallLibrary(settings: settings)
        self.library = library
        library.reload(selecting: note)
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 940, height: 660),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Calls"
            window.sharingType = AppSettings.windowSharing
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: CallsView(settings: settings, library: library))
            window.center()
            window.setFrameAutosaveName("Calls")
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
final class CallLibrary: ObservableObject {
    @Published private(set) var calls: [CallNote] = []
    @Published var selection: URL?
    @Published private(set) var loaded = false
    /// Each call's words in lower case, for search.
    private var searchText: [URL: String] = [:]
    private let settings: AppSettings
    private var observer: NSObjectProtocol?

    init(settings: AppSettings) {
        self.settings = settings
        observer = NotificationCenter.default.addObserver(forName: .callsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    var hasFolder: Bool { settings.folderPath != nil }

    /// Notes in the vault open in Obsidian when it's installed.
    func obsidianURL(for note: URL) -> URL? {
        guard settings.usesObsidian, let vault = settings.folderPath, AppSettings.obsidianInstalled,
              note.resolvingSymlinksInPath().path.hasPrefix(URL(fileURLWithPath: vault).resolvingSymlinksInPath().path + "/") else { return nil }
        return NoteWriter.obsidianURL(for: note)
    }

    func reload(selecting note: URL? = nil) {
        guard let root = settings.folderPath, let folder = settings.callsFolder else {
            calls = []
            loaded = true
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let calls = CallNote.all(in: folder, root: root)
            var text: [URL: String] = [:]
            for call in calls {
                let words = call.document()?.plainText(title: call.title, details: call.details) ?? call.title
                text[call.url] = (words + " " + call.attendeeNames.joined(separator: " ")).lowercased()
            }
            Task { @MainActor in
                self.calls = calls
                self.searchText = text
                self.loaded = true
                if let note, calls.contains(where: { $0.url == note }) {
                    self.selection = note
                } else if self.selection.map({ current in !calls.contains { $0.url == current } }) ?? true {
                    self.selection = calls.first?.url
                }
            }
        }
    }

    /// Calls whose title, people or words contain every word searched for.
    func matching(_ query: String) -> [CallNote] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return calls }
        return calls.filter { call in
            let text = searchText[call.url] ?? call.title.lowercased()
            return words.allSatisfy(text.contains)
        }
    }
}

struct CallsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var library: CallLibrary
    @State private var query = ""

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 280)
            Divider()
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 820, minHeight: 480)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search calls", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Clear the search")
                }
            }
            .padding(8)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(10)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(months, id: \.title) { month in
                            Text(month.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.top, 10)
                                .padding(.bottom, 2)
                            ForEach(month.calls, id: \.url) { call in
                                CallListRow(call: call, selected: library.selection == call.url) { library.selection = call.url }
                                    .id(call.url)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
                .focusable()
                .focusEffectDisabled()
                .onKeyPress(.downArrow) { move(1, reader) }
                .onKeyPress(.upArrow) { move(-1, reader) }
            }
            .overlay {
                if library.loaded, !library.calls.isEmpty, months.isEmpty {
                    Text("No calls match “\(query)”.")
                        .foregroundStyle(.secondary)
                        .padding()
                }
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let url = library.selection, let call = library.calls.first(where: { $0.url == url }) {
            CallDetailView(call: call, library: library, language: settings.language).id(call.url)
        } else if library.loaded {
            VStack(spacing: 10) {
                Image(systemName: "waveform")
                    .font(.system(size: 34))
                    .foregroundStyle(.tertiary)
                if !library.hasFolder {
                    Text("Choose where Earshot saves calls").font(.title3.weight(.semibold))
                    SettingsLink { Text("Open Settings") }
                } else if library.calls.isEmpty {
                    Text("Your calls will appear here").font(.title3.weight(.semibold))
                    Text("When a call ends, its transcript is saved and shows up in this window.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Choose a call").foregroundStyle(.secondary)
                }
            }
            .padding(40)
        }
    }

    /// Arrow keys step through the calls shown.
    private func move(_ step: Int, _ reader: ScrollViewProxy) -> KeyPress.Result {
        let shown = months.flatMap(\.calls)
        guard !shown.isEmpty else { return .ignored }
        let current = shown.firstIndex { $0.url == library.selection } ?? (step > 0 ? -1 : shown.count)
        let next = shown[min(max(current + step, 0), shown.count - 1)].url
        library.selection = next
        reader.scrollTo(next)
        return .handled
    }

    private struct Month {
        let title: String
        let calls: [CallNote]
    }

    private var months: [Month] {
        var result: [Month] = []
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMMyyyy")
        for call in library.matching(query) {
            let title = call.day.map(formatter.string) ?? "Undated"
            if result.last?.title == title {
                result[result.count - 1] = Month(title: title, calls: result[result.count - 1].calls + [call])
            } else {
                result.append(Month(title: title, calls: [call]))
            }
        }
        return result
    }
}

private struct CallListRow: View {
    let call: CallNote
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(call.title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var background: AnyShapeStyle {
        if selected { return AnyShapeStyle(Color.accentColor) }
        return hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)
    }

    private var subtitle: String {
        var parts: [String] = []
        if let day = call.day {
            let formatter = DateFormatter()
            formatter.setLocalizedDateFormatFromTemplate("EEEdMMM")
            parts.append(formatter.string(from: day))
        }
        parts += [call.start, call.duration].filter { !$0.isEmpty }
        if let first = call.attendeeNames.first {
            parts.append(call.attendeeNames.count > 1 ? "\(first) +\(call.attendeeNames.count - 1)" : first)
        }
        return parts.joined(separator: " · ")
    }
}

private struct CallDetailView: View {
    let call: CallNote
    let library: CallLibrary
    let language: String
    @State private var document: CallDocument?
    @State private var copied = false
    @State private var writingEmail = false

    var body: some View {
        VStack(spacing: 0) {
            actions
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    if let document {
                        if document.overview != nil || !document.actionItems.isEmpty { summary(document) }
                        transcript(document)
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                }
                .textSelection(.enabled)
                .padding(28)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .task {
            let call = call
            document = await Task.detached { call.document() ?? CallDocument() }.value
        }
        .sheet(isPresented: $writingEmail) {
            if let document {
                EmailSheet(call: call, document: document, language: language)
            }
        }
    }

    /// Full labels when they fit, icons with tooltips when the window is narrow.
    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            actionButtons.labelStyle(.titleAndIcon)
            actionButtons.labelStyle(.iconOnly)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var actionButtons: some View {
        HStack(spacing: 8) {
            Button {
                ClaudeConnection.copy(document?.plainText(title: call.title, details: call.details) ?? "")
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
            } label: {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .help("Copy the summary and transcript as text")
            Button { writingEmail = true } label: {
                Label("Follow-up email", systemImage: "envelope")
            }
            .disabled(document == nil || Summarizer.unavailableReason != nil)
            .help(Summarizer.unavailableReason.map { "Apple Intelligence writes a recap email on this Mac. \($0)" }
                ?? "Apple Intelligence writes a recap email on this Mac and copies it")
            if ClaudeConnection.claudeDesktopInstalled {
                Button { askClaude() } label: {
                    Label("Ask Claude", systemImage: "sparkles")
                }
                .help(ClaudeConnection.addedToClaudeDesktop
                    ? "Start a Claude chat about this call"
                    : "Start a Claude chat about this call. Connect Earshot in Settings → AI apps first.")
            }
            Spacer(minLength: 16)
            if let obsidian = library.obsidianURL(for: call.url) {
                Button { NSWorkspace.shared.open(obsidian) } label: {
                    Label("Open in Obsidian", systemImage: "arrow.up.forward.app")
                }
                .help("Open this call in Obsidian")
            }
            Button { NSWorkspace.shared.activateFileViewerSelecting([call.url]) } label: {
                Label("Show in Finder", systemImage: "folder")
            }
            .labelStyle(.iconOnly)
            .help("Show the note in Finder")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(call.title).font(.title.bold())
            Text(call.details).foregroundStyle(.secondary)
            if !call.attendeeNames.isEmpty {
                HStack(spacing: 6) {
                    ForEach(call.attendeeNames, id: \.self) { name in
                        Label(name, systemImage: "person.fill")
                            .font(.callout)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.teal.opacity(0.12), in: Capsule())
                    }
                }
            }
        }
    }

    private func summary(_ document: CallDocument) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Summary", systemImage: "text.alignleft").font(.headline)
            if let overview = document.overview {
                Text(overview).fixedSize(horizontal: false, vertical: true)
            }
            if !document.actionItems.isEmpty {
                Text("Action items").font(.subheadline.weight(.semibold)).padding(.top, 4)
                ForEach(document.actionItems, id: \.self) { item in
                    Label(item, systemImage: "checkmark.circle")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Written on this Mac by Apple Intelligence. Check it against the transcript.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.accentColor.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.accentColor.opacity(0.18)))
    }

    private func transcript(_ document: CallDocument) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Transcript", systemImage: "text.bubble").font(.headline)
            if document.items.isEmpty {
                Text("No speech was transcribed.").foregroundStyle(.secondary)
            }
            ForEach(document.items.indices, id: \.self) { index in
                switch document.items[index] {
                case .turn(let speaker, let time, let text):
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(speaker)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(speaker == Speaker.me.rawValue ? Color.accentColor : Color.teal)
                            Text(time)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        Text(text).fixedSize(horizontal: false, vertical: true)
                    }
                case .text(let text):
                    Text(text)
                        .font(.callout)
                        .italic()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Claude Desktop opens a new chat with the question filled in; Earshot's
    /// tools let it read the call.
    private func askClaude() {
        var components = URLComponents(string: "claude://claude.ai/new")
        // Titles come from calendar invites anyone can send, so the prompt
        // names the call only by when it started.
        components?.queryItems = [URLQueryItem(name: "q", value: """
            Use the Earshot tools to read my call from \(call.date) at \(call.start). \
            What was agreed, and what should I do next?
            """)]
        if let url = components?.url { NSWorkspace.shared.open(url) }
    }
}

/// Writes a follow-up email with Apple Intelligence and copies it.
private struct EmailSheet: View {
    let call: CallNote
    let document: CallDocument
    let language: String
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var failure: String?
    @State private var writing = true
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Follow-up email").font(.title3.bold())
            Text(status)
                .font(.callout)
                .foregroundStyle(.secondary)
            Group {
                if writing {
                    ProgressView("Writing on this Mac…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    TextEditor(text: $text)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                }
            }
            .frame(minHeight: 260)
            HStack {
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Open in Mail", action: openInMail)
                    .disabled(writing || failure != nil)
                Button(copied ? "Copied" : "Copy") {
                    ClaudeConnection.copy(text)
                    copied = true
                }
                .keyboardShortcut(.defaultAction)
                .disabled(writing || failure != nil)
            }
        }
        .padding(20)
        .frame(width: 540, height: 440)
        .task { await write() }
    }

    private var status: String {
        if writing { return "Apple Intelligence is writing a recap of “\(call.title)” for the people on the call." }
        if failure != nil { return "The email couldn't be written." }
        return copied ? "Copied, ready to paste. Check it before you send it." : "Check it before you send it."
    }

    private func write() async {
        do {
            text = try await Summarizer.followUpEmail(title: call.title, document: document, language: language)
            ClaudeConnection.copy(text)
            copied = true
        } catch {
            failure = error.localizedDescription
        }
        writing = false
    }

    private func openInMail() {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = call.attendeeNames.filter { $0.contains("@") }.joined(separator: ",")
        components.queryItems = [
            URLQueryItem(name: "subject", value: "Follow-up: \(call.title)"),
            URLQueryItem(name: "body", value: text),
        ]
        if let url = components.url { NSWorkspace.shared.open(url) }
    }
}
