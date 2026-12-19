<div align="center">

# Earshot

**Your calls, transcribed on your Mac and saved as notes, in Obsidian or any folder.**

A free menu-bar app that notices when a call starts, transcribes both sides live with Apple's on-device speech recognition, and saves a Markdown note when you hang up: into your Obsidian vault, or into any folder if you don't use Obsidian.

<a href="https://github.com/halfwoods/earshot/releases/latest/download/Earshot.dmg"><img src="https://img.shields.io/github/v/release/halfwoods/earshot?style=for-the-badge&logo=apple&logoColor=white&label=Download%20for%20Mac&color=1f6feb" alt="Download for Mac" width="410"></a>

![macOS 14.2+](https://img.shields.io/badge/macOS-14.2%2B-555?logo=apple) ![Apple silicon](https://img.shields.io/badge/Apple_silicon-M1%2B-555) ![Notarized](https://img.shields.io/badge/notarized-by_Apple-2ea44f) [![MIT license](https://img.shields.io/badge/license-MIT-555)](LICENSE)

<picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/welcome-dark.png"><img src=".github/assets/welcome-light.png" alt="Earshot's setup window: what Earshot does" width="480"></picture>

</div>

## What it does

<table>
  <tr><td width="26%">🔔 <b>Notices calls</b></td><td>When Zoom, Teams, Webex, Slack, FaceTime, Phone, a dialer (Aircall, Dialpad, RingCentral, Outreach, Salesloft) or a browser meeting starts using your microphone, Earshot shows a notification with <b>Transcribe</b>.</td></tr>
  <tr><td width="26%">🎙️ <b>Transcribes on your Mac</b></td><td>Your side (microphone) and the other side (system audio) are transcribed live with Apple's speech recognition. No audio is saved and nothing goes to a server.</td></tr>
  <tr><td width="26%">📝 <b>Files the note</b></td><td>When the call ends, the transcript is saved as a Markdown note named after the Apple Calendar event, listing the attendees. In an Obsidian vault, attendees become <code>[[links]]</code>.</td></tr>
  <tr><td width="26%">✳️ <b>Works with Claude</b></td><td>Claude Desktop and Claude Code can search and read your calls, and scheduled tasks can turn them into meeting notes.</td></tr>
</table>

<table>
  <tr>
    <td width="33%"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/notes-dark.png"><img src=".github/assets/notes-light.png" alt="Choosing where to save notes: an Obsidian vault or a folder"></picture></td>
    <td width="33%"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/calendar-dark.png"><img src=".github/assets/calendar-light.png" alt="Connecting Apple Calendar"></picture></td>
    <td width="33%"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/claude-dark.png"><img src=".github/assets/claude-light.png" alt="Connecting Claude"></picture></td>
  </tr>
  <tr>
    <td align="center">Pick a vault or folder</td>
    <td align="center">Connect your calendar</td>
    <td align="center">Connect Claude</td>
  </tr>
</table>

## Requirements

- A Mac with Apple Silicon (M1 or later).
- macOS 14.2 or later. macOS 26 or later gives the best transcription, from Apple's newer speech engine.
- Optional: [Obsidian](https://obsidian.md). Without it, notes go in any folder you choose.
- English calls.

## Install

1. Download [Earshot.dmg](https://github.com/halfwoods/earshot/releases/latest/download/Earshot.dmg) from the latest release.
2. Open it and drag **Earshot** into **Applications**.
3. Open Earshot from Applications. A waveform icon appears in the menu bar and the setup walkthrough opens.

Earshot is signed with a Developer ID and notarized by Apple, so it opens like any other downloaded app.

## Setup

The walkthrough takes about two minutes. You can run it again from the menu bar with **Set up Earshot…**.

1. **Notes.** Choose where notes go:
   - **An Obsidian vault:** pick your vault from the list Earshot finds, or choose its folder. Calls go in a `Calls` folder inside it; you can rename that folder.
   - **A folder:** no Obsidian needed. Notes go straight into the folder you choose (`~/Documents/Earshot` to start with), and open in your default app for Markdown files.
2. **Calendar.** Earshot reads **Apple Calendar** to name notes and list attendees. If your meetings are in Google Calendar or Outlook, add that account in **System Settings → Internet Accounts** and turn on **Calendars**, then check your meetings appear in the Calendar app. Then allow Earshot to read your calendar.
   Call detection works without a calendar. Without one, notes are named after the call app and have no attendees.
3. **Permissions.** Allow notifications, the microphone, system audio recording and speech recognition. Earshot only listens after you choose **Transcribe**.
4. **Claude** (optional). See [Use your calls with Claude](#use-your-calls-with-claude).

## How a call works

1. A call starts and Earshot shows **Zoom call detected** (or the name of the app). Choose **Transcribe**, or click the notification.
2. The menu-bar icon fills in while Earshot transcribes.
3. When the call app hangs up (or quits), Earshot stops by itself, saves the note and shows **Call saved**. Click it to open the note (in Obsidian if you use a vault). You can also choose **Stop** in the menu bar at any time.

If Earshot quits or crashes, or the Mac shuts down, during a call, the transcript up to that point isn't lost. The next time Earshot opens, it saves that note, marked as incomplete, and shows **Recovered an unfinished call**.

If you choose **Not now**, Earshot won't ask again for that call. For browser calls it waits five minutes before asking again, so dictation in a browser doesn't keep triggering it.

## What a note looks like

`Calls/2026-12-19 1430 Acme renewal.md`:

```markdown
---
type: call-transcript
title: "Acme renewal"
date: 2026-12-19
start: "14:30"
end: "15:02"
duration: 32m
app: "Zoom"
attendees:
  - "[[Jane Smith]]"
  - "[[Sam Lee]]"
  - "ops@acme.com"
tags: [call]
---

# Acme renewal — 2026-12-19 14:30

**Them** [00:04]: Hi, thanks for making the time.

**Me** [00:07]: Of course. Shall we start with where things are?
```

- **Me** is you (your microphone) and **Them** is everyone else (system audio).
- In an Obsidian vault, attendees with a name become links, so each person's page lists every call with them in its backlinks. In a plain folder they're written as names. Attendees known only by email stay as plain text.
- If Apple's speech recognition stops during a call, the note is marked `status: incomplete` and keeps everything up to that point.

## Use your calls with Claude

Earshot includes a small read-only [MCP](https://modelcontextprotocol.io) server. It gives Claude four tools: `list_calls` (filter by date or attendee), `get_call`, `search_calls` and `latest_call`. It can't change, delete or send anything.

### Claude Desktop

Open Earshot's **Settings → Claude** and choose **Add Earshot to Claude Desktop**, then quit and reopen Claude Desktop. Ask things like:

- "What did Jane say about pricing in last week's calls?"
- "Summarize my latest call and list the action items."

### Claude Code

Run once in Terminal:

```bash
claude mcp add --scope user earshot -- "/Applications/Earshot.app/Contents/MacOS/Earshot" --mcp
```

### Scheduled tasks: meeting notes and people pages

Claude can process calls on a schedule. In the Claude desktop app, start a Claude Code session in your notes folder, paste one of these prompts, and ask Claude to make it a scheduled task. **Settings → Claude** has copy buttons for both. The versions below are for a vault with calls in `Calls`; the copy buttons give the right version for your setup, including plain Markdown links for a folder. Scheduled tasks run while your Mac is awake and Claude is open.

**Meeting notes, every weekday evening:**

> Every weekday at 6 pm: use the Earshot tools to list today's calls. For each call that doesn't yet have a note in "Meeting notes/", read its transcript with get_call and write "Meeting notes/<the transcript's file name>.md" containing: a short summary, decisions made, and action items with owners. Link back to the transcript with [[Calls/<the transcript's file name>]] and copy its attendees property. Never edit Earshot's transcripts (notes with "type: call-transcript").

**People pages, every Friday:**

> Every Friday at 5 pm: use the Earshot tools to list this week's calls. For each attendee listed by name (the name inside the brackets if it's written as a [[link]]; skip email addresses, and any name containing "/", "\" or ":" or starting with "."), make sure "People/<name>.md" exists, creating it with a "## Calls" heading if not. Under "## Calls", add one line per call they were on that isn't listed yet: a link to the call ([[Calls/<the transcript's file name>]]), its date, and a one-sentence summary of what was discussed with them. Only create or edit files directly inside "People/", don't change anything else on a person's page, and never edit Earshot's transcripts (notes with "type: call-transcript").

## Privacy

- Transcription runs on your Mac with Apple's speech recognition. Audio is held in memory for a few seconds while it's transcribed, then discarded. It is never written to disk.
- While a call is being transcribed, each finished line is also kept in `~/Library/Application Support/Earshot/Unfinished`, readable only by your account, so a crash doesn't lose the call. That file is deleted as soon as the note is saved.
- Notes are plain files in the folder you choose. Earshot has no account, server or analytics.
- Earshot reads your calendar only to name the note and list attendees.
- Some places require everyone on a call to agree to it being recorded or transcribed. Earshot only transcribes after you choose **Transcribe**; telling the other people is up to you.

## Limitations

- Everyone on the other end is labelled **Them**; Earshot doesn't tell remote speakers apart.
- Without headphones, the other side's voice can reach your microphone. Earshot drops most of these repeats, but headphones give the cleanest transcript.
- Earshot transcribes all system audio during a call, so music or videos playing at the same time end up in the note.
- Browser calls are detected when a browser was in front as the microphone came on, which can occasionally fire on dictation or voice memos.

## For developers

Earshot is a native SwiftUI menu-bar app with no dependencies beyond macOS, so you can read exactly what it does with your audio and build it yourself.

<details>
<summary>Build from source</summary>

Requires Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
xcodegen generate
```

```bash
xcodebuild -project Earshot.xcodeproj -scheme Earshot -configuration Debug -derivedDataPath build build
```

```bash
open build/Build/Products/Debug/Earshot.app
```

`project.yml` signs with the maintainer's Developer ID. To build your own copy, change `DEVELOPMENT_TEAM` and `CODE_SIGN_IDENTITY`, or set `CODE_SIGN_IDENTITY` to `-` for a local ad-hoc build (macOS asks for permissions again after each rebuild).

Run the rule tests (call detection, hang-up detection, note format):

```bash
./scripts/test.sh
```

`Earshot/System/` holds the low-level parts: Core Audio capture, Apple Speech, mic and app monitoring, hang-up detection and notifications. The rest of `Earshot/` holds the call-detection rules, Calendar matching, the note writer, setup and the MCP server.

</details>

## License

[MIT](LICENSE)
