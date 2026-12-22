import SwiftUI

/// What the menu-bar panel shows, kept apart from `AppState` so every state
/// can be drawn with sample data.
struct MenuPanelModel {
    enum Call {
        case idle
        case detected(title: String)
        case starting
        case recording(title: String, since: Date, paused: Bool)
        case saving
    }

    var call: Call
    var light: AppState.Light
    var myLines = 0
    var theirLines = 0
    var theirName = Speaker.them.rawValue
    var lastLine: String?
    var warning: String?
    var notificationsOff = false
    var error: String?
    var needsFolder = false
    var upcomingMeetings: [UpcomingMeeting] = []
    /// The last call with someone on each upcoming meeting, by meeting id.
    var lastCalls: [String: LastCall] = [:]
    var recentCalls: [CallNote] = []
    var canCheckForUpdates = true
}

struct MenuPanelActions {
    var transcribeDetected: () -> Void = {}
    var dismissDetected: () -> Void = {}
    var transcribeNow: () -> Void = {}
    var togglePause: () -> Void = {}
    var stop: () -> Void = {}
    var viewTranscript: () -> Void = {}
    var copyTranscript: () -> Void = {}
    var copyConsentMessage: () -> Void = {}
    var transcribeMeeting: (UpcomingMeeting) -> Void = { _ in }
    var openCall: (CallNote) -> Void = { _ in }
    var showAllCalls: () -> Void = {}
    var turnOnNotifications: () -> Void = {}
    var settings: () -> Void = {}
    var setUp: () -> Void = {}
    var checkForUpdates: () -> Void = {}
    var quit: () -> Void = {}
}

struct MenuPanel: View {
    let model: MenuPanelModel
    let actions: MenuPanelActions
    @State private var copied = false
    @State private var copiedConsent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            callCard
            notices
            if showsUpcoming { upcomingMeetings }
            if !model.recentCalls.isEmpty { recentCalls }
            footer
        }
        .padding(12)
        .frame(width: 330)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(LinearGradient(colors: [tint.opacity(0.9), tint.opacity(0.6)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "waveform")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .symbolEffect(.variableColor.iterative, isActive: isLive)
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("Earshot").font(.headline)
                HStack(spacing: 5) {
                    Circle().fill(tint).frame(width: 7, height: 7)
                    Text(statusText)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            IconButton(systemImage: "gearshape", help: "Settings…", action: actions.settings)
                .keyboardShortcut(",")
        }
    }

    private var tint: Color {
        switch model.light {
        case .off: return .accentColor
        case .detected: return .blue
        case .transcribing: return .green
        case .paused: return .orange
        case .trouble: return .red
        }
    }

    private var isLive: Bool {
        if case .recording(_, _, let paused) = model.call { return !paused }
        return false
    }

    private var statusText: String {
        switch model.call {
        case .idle: return "Watching for calls"
        case .detected: return "Call detected"
        case .starting: return "Starting…"
        case .recording(_, _, let paused): return model.light == .trouble ? "Needs attention" : (paused ? "Paused" : "Transcribing")
        case .saving: return "Saving note…"
        }
    }

    // MARK: Current call

    @ViewBuilder
    private var callCard: some View {
        switch model.call {
        case .idle:
            Card {
                HStack(spacing: 10) {
                    Image(systemName: "ear")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .frame(width: 28)
                    Text("Earshot asks when a call starts. It can also transcribe any audio now.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                PanelButton(title: "Transcribe now", systemImage: "record.circle", style: .primary, action: actions.transcribeNow)
            }
        case .detected(let title):
            Card(tint: .blue) {
                HStack(spacing: 10) {
                    Image(systemName: "phone.bubble.fill")
                        .font(.title2)
                        .foregroundStyle(.blue)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.headline)
                        Text("Transcribe this call?").font(.callout).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 8) {
                    PanelButton(title: "Transcribe", systemImage: "waveform", style: .primary, action: actions.transcribeDetected)
                    PanelButton(title: "Not now", systemImage: "xmark", style: .secondary, action: actions.dismissDetected)
                }
            }
        case .starting, .saving:
            Card {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(statusText).font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .recording(let title, let since, let paused):
            Card(tint: tint) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(1)
                    HStack(alignment: .firstTextBaseline) {
                        Text(since, style: .timer)
                            .font(.system(size: 30, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(paused ? .secondary : .primary)
                        Text("since \(since.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 6) {
                    SpeakerChip(name: Speaker.me.rawValue, lines: model.myLines, color: .accentColor)
                    SpeakerChip(name: model.theirName, lines: model.theirLines, color: .teal)
                }
                if let warning = model.warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let line = model.lastLine {
                    Text("“\(line)”")
                        .font(.callout)
                        .italic()
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    TileButton(title: paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill", action: actions.togglePause)
                    TileButton(title: "Transcript", systemImage: "text.bubble", action: actions.viewTranscript)
                    TileButton(title: copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        actions.copyTranscript()
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                    }
                    .disabled(model.myLines + model.theirLines == 0)
                }
                PanelButton(title: "Stop and save", systemImage: "stop.fill", style: .destructive, action: actions.stop)
                Button {
                    actions.copyConsentMessage()
                    copiedConsent = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedConsent = false }
                } label: {
                    Label(copiedConsent ? "Copied. Paste it into the call's chat." : "Copy “I'm transcribing” message",
                          systemImage: copiedConsent ? "checkmark" : "hand.wave")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Copies a message telling the others you're transcribing. Edit it in Settings.")
            }
        }
    }

    // MARK: Notices

    @ViewBuilder
    private var notices: some View {
        if model.needsFolder {
            Notice(systemImage: "folder.badge.questionmark", color: .orange, text: "Choose where to save notes.", button: "Choose…", action: actions.settings)
        }
        if model.notificationsOff {
            Notice(systemImage: "bell.slash.fill", color: .orange, text: "Notifications are off, so Earshot can't ask about calls.", button: "Turn on", action: actions.turnOnNotifications)
        }
        if let error = model.error {
            Notice(systemImage: "exclamationmark.octagon.fill", color: .red, text: error)
        }
    }

    // MARK: Upcoming meetings

    /// Only while nothing is being transcribed, since a click starts a call.
    private var showsUpcoming: Bool {
        switch model.call {
        case .idle, .detected: return !model.upcomingMeetings.isEmpty
        default: return false
        }
    }

    private var upcomingMeetings: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionTitle(title: "Upcoming")
                .padding(.horizontal, 6)
            // Re-renders so "In 5 min" and "Now" stay right while the panel is open.
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(spacing: 0) {
                    ForEach(model.upcomingMeetings) { meeting in
                        MeetingRow(meeting: meeting, lastCall: model.lastCalls[meeting.id], now: context.date) { actions.transcribeMeeting(meeting) }
                    }
                }
            }
        }
    }

    // MARK: Recent calls

    private var recentCalls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SectionTitle(title: "Recent calls")
                Spacer()
                Button(action: actions.showAllCalls) {
                    Label("Show all", systemImage: "list.bullet.rectangle")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Open every call, with search")
            }
            .padding(.horizontal, 6)
            VStack(spacing: 0) {
                ForEach(model.recentCalls.prefix(5), id: \.url) { call in
                    CallRow(call: call) { actions.openCall(call) }
                }
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 8) {
            Divider()
            HStack(spacing: 4) {
                FooterButton(title: "Set up", systemImage: "checklist", action: actions.setUp)
                FooterButton(title: "Updates", systemImage: "arrow.down.circle", action: actions.checkForUpdates)
                    .disabled(!model.canCheckForUpdates)
                Spacer()
                FooterButton(title: "Quit", systemImage: "power", action: actions.quit)
                    .keyboardShortcut("q")
            }
        }
    }
}

// MARK: - Pieces

private struct SectionTitle: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
    }
}

private struct MeetingRow: View {
    let meeting: UpcomingMeeting
    let lastCall: LastCall?
    let now: Date
    let action: () -> Void
    @State private var hovering = false

    private var color: Color {
        meeting.calendarColor.map { Color(cgColor: $0) } ?? .accentColor
    }

    private var isNow: Bool { meeting.start <= now }

    /// What was said last time, so it's at hand before the meeting.
    private var help: String {
        let action = meeting.joinURL == nil
            ? "Start transcribing “\(meeting.title)” now"
            : "Join “\(meeting.title)” in \(meeting.platformName ?? "its app") and start transcribing"
        guard let lastCall else { return action }
        let recap = lastCall.call.overview ?? "“\(lastCall.call.title)”. Turn on summaries in Settings to see what was said here."
        return "\(lastCall.label()): \(recap)\n\n\(action)"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: meeting.platformName == nil ? "person.2.fill" : "video.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(color)
                    .frame(width: 28, height: 28)
                    .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(meeting.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text([meeting.when(now: now), meeting.platformName].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(isNow ? Color.green : .secondary)
                        .lineLimit(1)
                    if let lastCall {
                        Label(lastCall.label(), systemImage: "clock.arrow.circlepath")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if hovering {
                    Label(meeting.joinURL == nil ? "Transcribe" : "Join and transcribe", systemImage: meeting.joinURL == nil ? "record.circle" : "video.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.gradient, in: Capsule())
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(hovering ? 1 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
    }
}

private struct Card<Content: View>: View {
    var tint: Color?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.background.opacity(0.6))
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill((tint ?? .clear).opacity(0.08))
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder((tint ?? .primary).opacity(tint == nil ? 0.08 : 0.25))
            }
    }
}

private struct PanelButton: View {
    enum Style { case primary, secondary, destructive }
    let title: String
    let systemImage: String
    let style: Style
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.callout.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .foregroundStyle(style == .secondary ? Color.primary : .white)
                .background(background.opacity(hovering ? 0.85 : 1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var background: AnyShapeStyle {
        switch style {
        case .primary: return AnyShapeStyle(Color.accentColor.gradient)
        case .secondary: return AnyShapeStyle(.quaternary)
        case .destructive: return AnyShapeStyle(Color.red.gradient)
        }
    }
}

private struct TileButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .medium))
                    .frame(height: 18)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(hovering && isEnabled ? 1.6 : 1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct IconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 28, height: 28)
                .background(.quaternary.opacity(hovering ? 1 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .onHover { hovering = $0 }
    }
}

private struct FooterButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(hovering && isEnabled ? 1 : 0), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .opacity(isEnabled ? 1 : 0.5)
        .onHover { hovering = $0 }
    }
}

private struct SpeakerChip: View {
    let name: String
    let lines: Int
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "person.fill")
                .font(.system(size: 9))
                .foregroundStyle(color)
            Text(name).lineLimit(1)
            Text("\(lines)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.12), in: Capsule())
        .help("\(lines) \(lines == 1 ? "line" : "lines") from \(name)")
    }
}

private struct Notice: View {
    let systemImage: String
    let color: Color
    let text: String
    var button: String?
    var action: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(color)
                .frame(width: 18)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let button {
                Button(button, action: action)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private struct CallRow: View {
    let call: CallNote
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(call.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text([call.date, call.start, call.duration].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .opacity(hovering ? 1 : 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(hovering ? 1 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open “\(call.title)”")
        .onHover { hovering = $0 }
    }
}
