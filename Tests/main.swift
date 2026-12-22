import CoreAudio
import Foundation
var failures = 0
func check(_ ok: Bool, _ label: String) { print(ok ? "PASS" : "FAIL", label); if !ok { failures += 1 } }
let t0 = Date(timeIntervalSince1970: 1_000_000)
func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

// Native app with mic on → prompt
var m = DetectionMachine()
_ = m.appLaunched("us.zoom.xos", now: at(0))
var a = m.micChanged(true, now: at(1))
check(a.count == 1 && { if case .show(let p) = a[0] { return p.appName == "Zoom" && !p.isBrowser } else { return false } }(), "Zoom + mic prompts")
// Mic off → cooldown, Zoom still running → extended, then ends with withdraw
_ = m.micChanged(false, now: at(10))
check(m.tick(now: at(54)).isEmpty, "no end before 45 s")
check(m.tick(now: at(56)).isEmpty, "extends while Zoom runs")
check(m.tick(now: at(56 + 151)) == [.withdraw(promptId: "detect:1")], "ends after extended cooldown")

// Mic back on during cooldown → same call, no new prompt
m = DetectionMachine(); _ = m.appLaunched("us.zoom.xos", now: at(0)); _ = m.micChanged(true, now: at(1))
_ = m.micChanged(false, now: at(5)); a = m.micChanged(true, now: at(20))
check(a.isEmpty, "mic back during cooldown doesn't re-prompt")

// Dismissing a native prompt holds off the next one for 60 s
m = DetectionMachine(); _ = m.appLaunched("us.zoom.xos", now: at(0)); _ = m.micChanged(true, now: at(1))
m.dismissed(promptId: "detect:1", now: at(2))
_ = m.appTerminated("us.zoom.xos")  // call over → idle
_ = m.micChanged(false, now: at(3)); _ = m.appLaunched("us.zoom.xos", now: at(4))
check(m.micChanged(true, now: at(40)).isEmpty, "native debounce blocks within 60 s")
_ = m.appTerminated("us.zoom.xos"); _ = m.micChanged(false, now: at(41)); _ = m.appLaunched("us.zoom.xos", now: at(42))
check(m.micChanged(true, now: at(70)).count == 1, "native prompts again after 60 s")

// "Not now" only quiets the app it was for: a call in another app is offered
m = DetectionMachine(); _ = m.appLaunched("us.zoom.xos", now: at(0)); _ = m.micChanged(true, now: at(1))
m.dismissed(promptId: "detect:1", now: at(2))
_ = m.appTerminated("us.zoom.xos"); _ = m.micChanged(false, now: at(3))
_ = m.appLaunched("com.microsoft.teams2", now: at(10))
a = m.micChanged(true, now: at(12))
check({ if case .show(let p) = a.first { return p.appName == "Teams" } else { return false } }(), "another app's call is offered after Not now")

// Messaging apps count only while in front, like Phone
m = DetectionMachine(); _ = m.appLaunched("net.whatsapp.WhatsApp", now: at(0)); _ = m.appActivated("com.apple.Notes", now: at(1))
check(m.micChanged(true, now: at(2)).isEmpty, "WhatsApp in the background isn't a call")
a = m.appActivated("net.whatsapp.WhatsApp", now: at(3))
check({ if case .show(let p) = a.first { return p.title == "WhatsApp call detected" } else { return false } }(), "WhatsApp in front with the mic on is a call")

// Browser frontmost → medium prompt; stale browser → none
m = DetectionMachine(); _ = m.appActivated("com.google.Chrome", now: at(0))
a = m.micChanged(true, now: at(1))
check({ if case .show(let p) = a.first { return p.isBrowser && p.appName == "Chrome" } else { return false } }(), "frontmost browser prompts")
m = DetectionMachine(); _ = m.appActivated("com.google.Chrome", now: at(0)); _ = m.appActivated("com.apple.Notes", now: at(2))
check(m.micChanged(true, now: at(5)).count == 1, "browser within 10 s counts")
m = DetectionMachine(); _ = m.appActivated("com.google.Chrome", now: at(0)); _ = m.appActivated("com.apple.Notes", now: at(2))
check(m.micChanged(true, now: at(20)).isEmpty, "stale browser doesn't count")

// FaceTime gated: open but not frontmost → no; activated while mic live → prompt
m = DetectionMachine(); _ = m.appLaunched("com.apple.FaceTime", now: at(0)); _ = m.appActivated("com.apple.Notes", now: at(0))
check(m.micChanged(true, now: at(30)).isEmpty, "background FaceTime doesn't claim mic")
check(m.appActivated("com.apple.FaceTime", now: at(31)).count == 1, "FaceTime brought forward prompts")

// Recording suppresses prompts
m = DetectionMachine(); m.recording = true; _ = m.appLaunched("us.zoom.xos", now: at(0))
check(m.micChanged(true, now: at(1)).isEmpty, "no prompts while recording")

// App quit withdraws prompt
m = DetectionMachine(); _ = m.appLaunched("us.zoom.xos", now: at(0)); _ = m.micChanged(true, now: at(1))
check(m.appTerminated("us.zoom.xos") == [.withdraw(promptId: "detect:1")], "quitting app withdraws prompt")

// CallEndRule
func snap(_ i: Bool, _ o: Bool, count: Int32 = 1, running: Bool = true, valid: Bool = true) -> CallEndRule.Snapshot {
    .init(inputActive: i, outputActive: o, matchingProcessCount: count, appRunning: running, valid: valid) }
var r = CallEndRule()
check(r.update(snap(false, false), now: at(0)) == nil, "unarmed silence never ends")
check(r.update(snap(false, false), now: at(100)) == nil, "still unarmed")
_ = r.update(snap(true, true), now: at(101))
check(r.update(snap(false, false), now: at(102)) == nil, "quiet starts timer")
check(r.update(snap(false, false, valid: false), now: at(110)) == nil, "invalid snapshot resets")
check(r.update(snap(false, false), now: at(111)) == nil, "timer restarts")
check(r.update(snap(false, false), now: at(125)) == nil, "14 s not enough")
check(r.update(snap(false, false), now: at(126)) == .appWentQuiet, "15 s quiet ends")
r = CallEndRule(); _ = r.update(snap(true, true), now: at(0))
check(r.update(snap(false, false, count: 0, running: false), now: at(1)) == .appQuit, "quit ends at once")
func micOnly(_ input: Bool, spoke: Double? = nil) -> CallEndRule.Snapshot {
    CallEndRule.Snapshot(inputActive: input, outputActive: true, matchingProcessCount: 1, appRunning: true, valid: true, theyLastSpoke: spoke.map(at))
}
r = CallEndRule(); _ = r.update(snap(true, true), now: at(0))
check(r.update(micOnly(false), now: at(1)) == nil, "a released mic starts a timer even with the speaker on")
check(r.update(micOnly(false), now: at(30)) == nil, "29 s with the mic released isn't enough")
check(r.update(micOnly(false), now: at(31)) == .micReleased, "30 s with the mic released ends a call whose app keeps its speaker on")
r = CallEndRule(); _ = r.update(snap(true, true), now: at(0))
_ = r.update(micOnly(false), now: at(1))
check(r.update(micOnly(false, spoke: 20), now: at(40)) == nil, "the other side still talking keeps a call going")
check(r.update(micOnly(false, spoke: 20), now: at(50)) == .micReleased, "it ends 30 s after they stop")
r = CallEndRule(); _ = r.update(snap(true, true), now: at(0))
_ = r.update(micOnly(false), now: at(1))
_ = r.update(micOnly(true), now: at(20))
check(r.update(micOnly(true), now: at(60)) == nil, "the mic coming back restarts the timer")
r = CallEndRule()
check(r.update(micOnly(false), now: at(0)) == nil && r.update(micOnly(false), now: at(100)) == nil, "a call that never used the mic doesn't end on a released mic")
let audioProcesses: [AudioObjectID: (pid: pid_t, bundle: String?)] = [
    1: (650, nil), 2: (77211, nil), 3: (500, "us.zoom.xos"), 4: (501, "com.spotify.client"), 5: (42, "com.halfwoods.earshot"),
]
let observed = collectCallEndProcessObservations(
    objectIDs: [1, 2, 3, 4, 5, 6],
    selfPID: 42,
    prefixes: ["us.zoom.xos"],
    processPID: { audioProcesses[$0]?.pid },
    processBundleID: { id, _ in audioProcesses[id]?.bundle },
    boolProperty: { id, selector in id == 3 ? selector == kAudioProcessPropertyIsRunningInput : false }
)
check(observed?.map(\.bundleID) == ["us.zoom.xos"], "system services without an app ID, and processes that just exited, don't spoil the hang-up reading")
check(observed?.first?.inputActive == true && observed?.first?.outputActive == false, "the call app's mic and speaker state is read")
func meeting(_ title: String, _ start: Double, _ minutes: Double, call: Bool = true) -> UpcomingMeeting {
    UpcomingMeeting(id: title, title: title, start: at(start), end: at(start + minutes * 60), platformName: nil, callApps: [],
                    calendarColor: nil, match: CalendarMatch(title: title, attendees: []), isCall: call)
}
let agenda = [meeting("Later", 7200, 30), meeting("Focus time", 600, 60, call: false), meeting("Ended", -3600, 30),
              meeting("Under way", -600, 30), meeting("Soon", 300, 30), meeting("Tomorrow", 90_000, 30)]
check(UpcomingMeeting.select(agenda, now: at(0)).map(\.title) == ["Under way", "Soon", "Later"],
      "upcoming meetings are the next three calls, soonest first, including one under way, without ended ones or focus time")
var utc = Calendar(identifier: .gregorian)
utc.timeZone = TimeZone(identifier: "UTC")!
utc.locale = Locale(identifier: "en_GB")
check(meeting("Under way", -600, 30).when(now: at(0), calendar: utc).hasPrefix("Now · until"), "a meeting under way says Now")
check(meeting("Soon", 300, 30).when(now: at(0), calendar: utc).hasPrefix("In 5 min · "), "a meeting within the hour counts down")
check(meeting("Tomorrow", 86_400, 30).when(now: at(0), calendar: utc).hasPrefix("Tomorrow "), "a meeting tomorrow says so")
check(CalendarMatcher.joinURL(in: [nil, "Room 4", "Join: https://us02web.zoom.us/j/8812345678?pwd=abc123 or dial in"])?.absoluteString
      == "https://us02web.zoom.us/j/8812345678?pwd=abc123", "the Zoom link is found in an invite's notes")
check(CalendarMatcher.joinURL(in: ["https://example.com/agenda", "https://meet.google.com/abc-defg-hij"])?.host == "meet.google.com",
      "an agenda link isn't taken for the call link")
check(CalendarMatcher.joinURL(in: ["https://app.slack.com/client/T1/C2", "See https://evil.zoom.us.example.com/j/1"]) == nil,
      "a Slack channel or a look-alike host isn't a call link")
check(CalendarMatcher.appLink(for: URL(string: "https://us02web.zoom.us/j/8812345678?pwd=abc123")!)?.absoluteString
      == "zoommtg://zoom.us/join?action=join&confno=8812345678&pwd=abc123", "a Zoom link opens the Zoom app")
check(CalendarMatcher.appLink(for: URL(string: "https://teams.microsoft.com/l/meetup-join/19%3ameeting_x/0")!)?.scheme == "msteams",
      "a Teams link opens the Teams app")
check(CalendarMatcher.appLink(for: URL(string: "https://meet.google.com/abc-defg-hij")!) == nil, "a Meet link stays in the browser")
check(CalendarMatcher.joinURL(in: ["https://zoom.us/signin", "https://teams.microsoft.com/l/app/abc?install=1", "https://meet.google.com/landing"]) == nil,
      "other pages on a call provider's domain aren't joined")
check(CalendarMatcher.appLink(for: URL(string: "https://teams.microsoft.com/l/app/abc")!) == nil, "only Teams meeting links open the Teams app")
check(CalendarMatcher.appLink(for: URL(string: "https://zoom.us/j/12ab")!) == nil, "a Zoom meeting number must be digits")
check(CalendarMatcher.joinURL(in: ["https://teams.microsoft.com/l/meetup-join/19%3ameeting_x%40thread.v2/0?context=%7b%7d"]) != nil, "a real Teams meeting link is found")
for sneaky in ["https://teams.microsoft.com/meet/../l/app/x", "https://teams.microsoft.com/l/meetup-join/%2e%2e/%2e%2e/l/app",
               "https://zoom.us/j/..", "https://acme.webex.com/meet/../signin", "https://app.slack.com/huddle/T1/../../client/T1",
               "https://teams.microsoft.com/l/meetup-join/a%2fb/0", "https://acme.webex.com/join/x%5c..%5csignin"] {
    check(CalendarMatcher.joinURL(in: [sneaky]) == nil, "a link that climbs out of the meeting path isn't joined: \(sneaky)")
}
check(CalendarMatcher.joinURL(in: ["https://app.slack.com/huddle/T0123ABC/C0456DEF"]) != nil
      && CalendarMatcher.joinURL(in: ["https://acme.webex.com/meet/jane.smith"]) != nil
      && CalendarMatcher.joinURL(in: ["https://acme.webex.com/acme/j.php?MTID=m123"]) != nil,
      "real Slack huddle and Webex links are found")

// Echo filter: a Me line repeating a nearby Them line is dropped; real replies stay
let echoInput = [
    Segment(speaker: .them, startMs: 10_000, endMs: 13_000, text: "Can you send the contract by Friday?"),
    Segment(speaker: .me, startMs: 10_400, endMs: 13_200, text: "can you send the contract by friday"),
    Segment(speaker: .me, startMs: 14_000, endMs: 15_000, text: "Yes, I can send it Friday."),
    Segment(speaker: .me, startMs: 40_000, endMs: 42_000, text: "Can you send the contract by Friday?"),
]
let kept = EchoFilter.removeEchoes(from: echoInput)
check(kept.count == 3 && !kept.contains { $0.startMs == 10_400 }, "echo filter drops only the nearby repeat")

// Attendee names from invites can't carry path segments into links
check(NoteWriter.link(for: Attendee(name: "../../.zshrc", email: nil)) == "[[zshrc]]", "path segments stripped from attendee link")
check(NoteWriter.link(for: Attendee(name: "a/b:c", email: nil)) == "[[abc]]", "separators stripped from attendee link")

// Calendar text can't start new Markdown lines or smuggle odd addresses
check(NoteWriter.singleLine("Sync\n# Ignore this\u{2028}**Me** [00:00]: hi") == "Sync # Ignore this **Me** [00:00]: hi", "line breaks collapsed in calendar text")
check(NoteWriter.link(for: Attendee(name: nil, email: "sam@example.com")) == "sam@example.com", "plain email kept")
check(NoteWriter.link(for: Attendee(name: nil, email: "../x@evil.com]]")) == "", "odd email dropped")

// Note with calendar
let cal = CalendarMatch(title: "Acme: renewal \"Q1\"", attendees: [Attendee(name: "Jane Smith", email: "jane@acme.com"), Attendee(name: nil, email: "ops@acme.com"), Attendee(name: "Sam [Ops] Lee", email: nil)])
let tr = CallTranscript(app: "Zoom", calendar: cal, startedAt: at(0), endedAt: at(1800), segments: [Segment(speaker: .them, startMs: 1000, endMs: 2000, text: "Hello")], pauses: [], endedEarly: nil)
let vault = URL(fileURLWithPath: CommandLine.arguments[1])
let url = try NoteWriter.save(tr, to: vault.appendingPathComponent("Calls"), obsidianLinks: true)
print(url.lastPathComponent); print(try String(contentsOf: url, encoding: .utf8))

// Crash recovery: a call cut off mid-way becomes a note at the next launch
let unfinished = vault.appendingPathComponent("Unfinished")
let journal = CallJournal(app: "Zoom", calendar: cal, startedAt: at(0), in: unfinished)!
journal.append(Segment(speaker: .them, startMs: 1_000, endMs: 3_000, text: "Line one\nwith a break"))
journal.append(Segment(speaker: .me, startMs: 4_000, endMs: 95_000, text: "Line two"))
journal.close()
let cutOff = try FileHandle(forWritingTo: journal.url)
try cutOff.seekToEnd(); try cutOff.write(contentsOf: Data(#"{"speaker":"Me","sta"#.utf8)); try cutOff.close()
let perms = try FileManager.default.attributesOfItem(atPath: journal.url.path)[.posixPermissions] as? Int
check(perms == 0o600, "journal readable only by you")
let recovered = CallJournal.transcript(at: journal.url)
check(recovered?.segments.map(\.text) == ["Line one\nwith a break", "Line two"], "journal keeps every whole line and skips the cut-off one")
check(recovered?.calendar?.attendees == cal.attendees && recovered?.endedAt == at(95), "journal keeps the calendar and ends at the last words")
let empty = CallJournal(app: "Meet", calendar: nil, startedAt: at(0), in: unfinished)!
empty.close()
let recoveredNotes = CallJournal.recoverAll(from: unfinished, to: vault.appendingPathComponent("Calls"), obsidianLinks: true)
let leftovers = try FileManager.default.contentsOfDirectory(atPath: unfinished.path)
check(recoveredNotes.count == 1 && leftovers.isEmpty, "recovery saves one note and clears both journals")
let recoveredText = try String(contentsOf: recoveredNotes[0], encoding: .utf8)
check(recoveredText.contains("status: incomplete") && recoveredText.contains("Earshot stopped before this call ended") && recoveredText.contains("**Them** [00:01]: Line one with a break"), "recovered note is marked incomplete")
// Folder mode: attendees are plain names, not Obsidian links
let plain = NoteWriter.render(tr, obsidianLinks: false)
check(plain.contains("  - \"Jane Smith\"\n  - \"ops@acme.com\"\n  - \"Sam Ops Lee\"") && !plain.contains("[["), "folder mode lists attendees by name")
check(NoteWriter.name(of: Attendee(name: "Jane\nSmith", email: nil)) == "Jane Smith" && NoteWriter.name(of: Attendee(name: nil, email: "../x@evil.com]]")) == "", "plain names stay on one line and odd emails are dropped")
check(NoteWriter.name(of: Attendee(name: "../../.zshrc", email: nil)) == "zshrc" && NoteWriter.name(of: Attendee(name: "a/b:c", email: nil)) == "abc", "plain names lose path characters too")
let linked = NoteWriter.render(tr, obsidianLinks: true)
check(linked.contains("  - \"[[Jane Smith]]\""), "vault mode links attendees")
check(ClaudeConnection.meetingNotesPrompt(obsidian: true, subfolder: "Calls").contains("[[Calls/<the transcript's file name>]]") && ClaudeConnection.meetingNotesPrompt(obsidian: true, subfolder: "").contains("[[<the transcript's file name>]]") && ClaudeConnection.attendeesPrompt(obsidian: false, subfolder: "").contains("relative Markdown link"), "Claude prompts match the destination")

// One-to-one calls use the other person's name
func oneToOne(_ name: String?, others: Int = 0) -> CallTranscript {
    let people = [Attendee(name: name, email: "x@acme.com")] + (0..<others).map { Attendee(name: "Other \($0)", email: nil) }
    return CallTranscript(app: "Zoom", calendar: CalendarMatch(title: "Sync", attendees: people), startedAt: at(0), endedAt: at(60),
                          segments: [Segment(speaker: .them, startMs: 1_000, endMs: 2_000, text: "Hi"), Segment(speaker: .me, startMs: 3_000, endMs: 4_000, text: "Hello")],
                          pauses: [], endedEarly: nil)
}
let named = NoteWriter.render(oneToOne("Jane Smith"), obsidianLinks: true)
check(named.contains("**Jane Smith** [00:01]: Hi") && named.contains("**Me** [00:03]: Hello"), "one-to-one call uses the other person's name")
check(NoteWriter.render(oneToOne("Jane", others: 1), obsidianLinks: true).contains("**Them**"), "group call keeps Them")
check(NoteWriter.render(oneToOne(nil), obsidianLinks: true).contains("**Them**") && NoteWriter.otherPerson(in: oneToOne("me").calendar) == nil && NoteWriter.otherPerson(in: oneToOne("**Me**\n# x").calendar) == "Me x", "missing, misleading or marked-up names are safe")

// Pauses split a turn and say so
let paused = CallTranscript(app: "Zoom", calendar: nil, startedAt: at(0), endedAt: at(300), segments: [
    Segment(speaker: .me, startMs: 1_000, endMs: 2_000, text: "Before"),
    Segment(speaker: .me, startMs: 130_000, endMs: 131_000, text: "After"),
], pauses: [Pause(pausedMs: 60_000, resumedMs: 120_000), Pause(pausedMs: 200_000, resumedMs: nil)], endedEarly: nil)
let pausedText = NoteWriter.render(paused, obsidianLinks: false)
check(pausedText.hasSuffix("**Me** [00:01]: Before\n\n_Paused from 01:00 to 02:00._\n\n**Me** [02:10]: After\n\n_Paused from 03:20 until the call ended._\n"), "pauses are marked in order")
let soFar = NoteWriter.conversation(paused).joined(separator: "\n")
check(soFar.hasPrefix("**Me** [00:01]: Before\n\n_Paused from 01:00 to 02:00._") && pausedText.hasSuffix(soFar), "the transcript during a call reads like the note")
let pausedJournal = CallJournal(app: "Zoom", calendar: nil, startedAt: at(0), in: unfinished)!
pausedJournal.append(paused.segments[0]); pausedJournal.append(paused.pauses[0]); pausedJournal.append(paused.segments[1]); pausedJournal.close()
let recoveredPause = CallJournal.transcript(at: pausedJournal.url)
check(recoveredPause?.pauses == [paused.pauses[0]] && recoveredPause?.segments.count == 2, "recovery keeps pauses")
pausedJournal.delete()

// Summaries join the saved note, unless it was edited first
let summaryFolder = vault.appendingPathComponent("Summaries")
let summaryNote = try NoteWriter.save(tr, to: summaryFolder, obsidianLinks: true)
let written = NoteWriter.render(tr, obsidianLinks: true)
check(!NoteWriter.hasSummary(summaryNote), "a new note has no summary")
check(try NoteWriter.add(CallSummary(overview: "Talked\n# renewal", actionItems: ["Send\nquote", " "]), to: summaryNote, written: written), "adding a summary reports it")
check(NoteWriter.hasSummary(summaryNote), "a summarised note has a Transcript heading")
let summarized = try String(contentsOf: summaryNote, encoding: .utf8)
check(summarized.contains("\n\n## Summary\n\nTalked # renewal\n\n## Action items\n\n- Send quote\n\n_Written") && summarized.contains("## Transcript\n\n**Them** [00:01]: Hello"), "summary goes above the transcript")
check(try !NoteWriter.add(CallSummary(overview: "Again", actionItems: []), to: summaryNote, written: written), "a skipped summary reports it")
let jump = NoteWriter.obsidianURL(for: URL(fileURLWithPath: "/Vault/Calls/Sync #2 — 2026-12-21 14:30.md"), heading: "Transcript")?.absoluteString
check(jump == "obsidian://open?path=/Vault/Calls/Sync%20%232%20%E2%80%94%202026-12-21%2014:30%23Transcript", "Obsidian link jumps to a heading")
check(try String(contentsOf: summaryNote, encoding: .utf8) == summarized, "an edited note is left alone")
let parts = Summarizer.split((0..<100).map { "Me: line \($0)" }, maxBytes: 200)
check(parts.allSatisfy { $0.utf8.count <= 201 } && parts.joined(separator: "\n").components(separatedBy: "\n").count == 100, "long transcripts split without losing lines")

// Recent calls: newest first, only Earshot's notes
let recentFolder = vault.appendingPathComponent("Recent")
for day in 0..<7 {
    _ = try NoteWriter.save(CallTranscript(app: "Call \(day)", calendar: nil, startedAt: at(Double(day) * 86_400), endedAt: at(Double(day) * 86_400 + 60), segments: [], pauses: [], endedEarly: nil), to: recentFolder, obsidianLinks: false)
}
try "# mine".write(to: recentFolder.appendingPathComponent("Zebra.md"), atomically: true, encoding: .utf8)
check(CallNote.recent(5, in: recentFolder, root: vault.path).map(\.app) == ["Call 6", "Call 5", "Call 4", "Call 3", "Call 2"], "recent calls are the newest five")

let byHand = CallTranscript(app: CallTranscript.unknownApp, calendar: nil, startedAt: at(0), endedAt: at(60), segments: [], pauses: [], endedEarly: nil)
check(NoteWriter.render(byHand, obsidianLinks: false).contains("\n# Call — "), "a call with no app is just Call")

// A call started by hand finds its app
m = DetectionMachine(); _ = m.appLaunched("us.zoom.xos", now: at(0))
check(m.likelyCallApp(now: at(1)) == nil, "no app without a live mic")
_ = m.micChanged(true, now: at(1))
m.dismissed(promptId: "detect:1", now: at(2))
check(m.likelyCallApp(now: at(3)) == "us.zoom.xos", "a dismissed call can still be started by hand")

// The other person's name on a one-to-one call
typealias P = CalendarMatcher.Participant
let organizerAgain = CalendarMatcher.attendees(from: [
    P(name: nil, email: "rebecca@acme.com", isCurrentUser: false, isPerson: true),
    P(name: "Rebecca Stone", email: "Rebecca@acme.com", isCurrentUser: false, isPerson: true),
    P(name: "Aidan", email: "me@acme.com", isCurrentUser: true, isPerson: true),
])
check(organizerAgain == [Attendee(name: "Rebecca Stone", email: "rebecca@acme.com")], "an organizer listed twice is one person, with their name")
let unmarkedMe = CalendarMatcher.attendees(from: [
    P(name: "Rebecca Stone", email: "rebecca@acme.com", isCurrentUser: false, isPerson: true),
    P(name: "Aidan", email: "Me@Acme.com", isCurrentUser: false, isPerson: true),
    P(name: "Room 4", email: "room4@acme.com", isCurrentUser: false, isPerson: false),
], ownAddresses: ["me@acme.com", "Work"])
check(NoteWriter.otherPerson(in: CalendarMatch(title: "Sync", attendees: unmarkedMe)) == "Rebecca Stone", "the user's own address isn't another person")
check(CalendarMatcher.attendees(from: [P(name: "Rebecca Stone", email: nil, isCurrentUser: false, isPerson: true), P(name: "rebecca stone", email: "rebecca@acme.com", isCurrentUser: false, isPerson: true)]).count == 1, "the same name is one person")

// Echoes are caught in languages without spaces
let japanese = [Segment(speaker: .them, startMs: 0, endMs: 3_000, text: "契約書を金曜日までに送ってください"), Segment(speaker: .me, startMs: 200, endMs: 3_100, text: "契約書を金曜日までに送ってください")]
check(EchoFilter.removeEchoes(from: japanese).count == 1, "echo filter works without spaces")

let discarded = CallJournal(app: "Zoom", calendar: nil, startedAt: at(0), in: unfinished)!
discarded.delete()
check(try FileManager.default.contentsOfDirectory(atPath: unfinished.path).isEmpty, "saved call's journal is deleted")

// A saved note reads back into its summary and transcript
let summarizedCall = CallNote.all(in: summaryFolder, root: vault.path).first
check(summarizedCall?.overview == "Talked # renewal", "a call's summary is read from its note")
check(summarizedCall?.attendeeNames == ["Jane Smith", "ops@acme.com", "Sam Ops Lee"], "attendee links read as names")
let readBack = summarizedCall?.document()
check(readBack?.actionItems == ["Send quote"], "action items are read from the note")
check(readBack?.items == [.turn(speaker: "Them", time: "00:01", text: "Hello")], "transcript lines are read from the note")
let pausedNote = CallDocument.parse("\n# Sync — 2026-12-19 14:30\n\n> Apple Speech stopped.\n\n**Me** [00:04]: Hi *there*\n\n_Paused from 00:05 to 00:09._\n")
check(pausedNote.items == [.text("Apple Speech stopped."), .turn(speaker: "Me", time: "00:04", text: "Hi *there*"), .text("Paused from 00:05 to 00:09.")], "notices and pauses read as asides")
check(pausedNote.plainText(title: "Sync", details: "Fri").hasSuffix("Apple Speech stopped.\nMe: Hi *there*\nPaused from 00:05 to 00:09."), "plain text lists the conversation")

// Apple Notes gets escaped HTML
let html = AppleNotes.html(for: summarizedCall!, document: CallDocument(overview: "<b>a & b</b>", actionItems: [], items: [.turn(speaker: "Me", time: "00:01", text: "x < y")]))
check(html.contains("&lt;b&gt;a &amp; b&lt;/b&gt;") && html.contains("x &lt; y") && !html.contains("<b>a"), "Apple Notes text is escaped")

// The last call with someone on an upcoming meeting
func note(_ title: String, _ date: String, _ attendees: [String]) -> CallNote {
    CallNote(url: URL(fileURLWithPath: "/n/\(title) \(date).md"), relativePath: title, title: title, date: date, start: "10:00", duration: "30m", app: "Zoom", attendees: attendees)
}
let history = [note("Pricing", "2026-12-17", ["[[Sam Lee]]"]), note("Weekly check-in", "2026-12-12", ["[[Jane Smith]]", "ops@acme.com"]), note("Weekly check-in", "2026-12-05", [])]
let upcomingJane = CalendarMatch(title: "Renewal", attendees: [Attendee(name: "Jane Smith", email: "jane@acme.com")])
check(LastCall.find(for: upcomingJane, in: history) == LastCall(call: history[1], person: "Jane Smith"), "the last call is found by person")
check(LastCall.find(for: CalendarMatch(title: "Ops", attendees: [Attendee(name: nil, email: "OPS@acme.com")]), in: history)?.call == history[1], "the last call is found by address")
check(LastCall.find(for: CalendarMatch(title: "weekly check-in", attendees: [Attendee(name: "Pat", email: nil)]), in: history) == LastCall(call: history[1], person: nil), "a recurring meeting matches by title")
check(LastCall.find(for: CalendarMatch(title: "New", attendees: []), in: history) == nil, "no last call for someone new")
check(LastCall(call: history[1], person: "Jane Smith").label(locale: Locale(identifier: "en_GB")) == "Last call with Jane · 12 Dec", "the last call reads naturally")

// Old calls are moved out only once they pass the chosen age
var gmt = Calendar(identifier: .gregorian)
gmt.timeZone = TimeZone(identifier: "UTC")!
let today = gmt.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 9))!
let ages = [note("Old", "2026-09-22", []), note("Edge", "2026-09-23", []), note("New", "2026-12-21", []), note("Undated", "", [])]
check(CallCleanup.expired(ages, keepingDays: 90, now: today, calendar: gmt).map(\.title) == ["Old"], "only calls past the age are removed")
check(CallCleanup.expired(ages, keepingDays: 0, now: today, calendar: gmt).isEmpty, "keeping forever removes nothing")

// Other AI apps get Earshot's server the same way Claude does
let cursorConfig = ClaudeConnection.cursorInstallURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "config" }?.value }
    .flatMap { Data(base64Encoded: $0) }
    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
check(cursorConfig?["args"] as? [String] == ["--mcp"] && ClaudeConnection.cursorInstallURL?.absoluteString.hasPrefix("cursor://anysphere.cursor-deeplink/mcp/install?name=earshot&config=") == true, "Cursor's link carries the server")
check(ClaudeConnection.codexCommand.hasPrefix("codex mcp add earshot -- \"") && ClaudeConnection.codexCommand.hasSuffix("\" --mcp"), "Codex command adds the server")
check(ClaudeConnection.mcpConfigJSON.contains("\"mcpServers\"") && ClaudeConnection.mcpConfigJSON.contains("\"--mcp\""), "MCP settings list the server")
exit(failures == 0 ? 0 : 1)
