<div align="center">

<img src=".github/assets/icon.png" alt="" width="128">

# Earshot

**Your calls, transcribed on your Mac and saved as notes, in Obsidian or any folder.**

A free menu-bar app that notices when a call starts, transcribes both sides live with Apple's on-device speech recognition, and saves a Markdown note when you hang up: into your Obsidian vault, or into any folder if you don't use Obsidian.

<a href="https://github.com/halfwoods/earshot/releases/latest/download/Earshot.dmg"><img src="https://img.shields.io/github/v/release/halfwoods/earshot?style=for-the-badge&logo=apple&logoColor=white&label=Download%20for%20Mac&color=1f6feb" alt="Download for Mac" width="410"></a>

![macOS 14.2+](https://img.shields.io/badge/macOS-14.2%2B-555?logo=apple) ![Apple silicon](https://img.shields.io/badge/Apple_silicon-M1%2B-555) ![Notarized](https://img.shields.io/badge/notarized-by_Apple-2ea44f) [![MIT license](https://img.shields.io/badge/license-MIT-555)](LICENSE)

<img src=".github/assets/demo.gif" alt="Demo: a call starts, Earshot offers to transcribe it, the menu-bar icon turns green while it does, and the note opens after hanging up" width="800">

</div>

## What it does

<table>
  <tr><td width="26%">🔔 <b>Notices calls</b></td><td>When Zoom, Teams, Webex, Slack, FaceTime, Phone, WhatsApp, Signal, Discord, Telegram, a dialer (Aircall, Dialpad, RingCentral, Outreach, Salesloft) or a browser meeting starts using your microphone, Earshot shows a notification with <b>Transcribe</b> and turns its menu-bar icon blue.</td></tr>
  <tr><td width="26%">🎙️ <b>Transcribes on your Mac</b></td><td>Your side (microphone) and the other side (system audio) are transcribed live with Apple's speech recognition. No audio is saved and nothing goes to a server.</td></tr>
  <tr><td width="26%">📝 <b>Files the note</b></td><td>When the call ends, the transcript is saved as a Markdown note named after the Apple Calendar event, listing the attendees. In an Obsidian vault, attendees become <code>[[links]]</code>.</td></tr>
  <tr><td width="26%">✳️ <b>Works with Claude</b></td><td>Claude Desktop and Claude Code can search and read your calls, and scheduled tasks can turn them into meeting notes.</td></tr>
</table>

<table>
  <tr>
    <td width="33%"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/notes-dark.png"><img src=".github/assets/notes-light.png" alt="Choosing where to save notes: an Obsidian vault or a folder"></picture></td>
    <td width="33%"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/test-dark.png"><img src=".github/assets/test-light.png" alt="Testing that Earshot hears both sides of a call"></picture></td>
    <td width="33%"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/claude-dark.png"><img src=".github/assets/claude-light.png" alt="Connecting Claude"></picture></td>
  </tr>
  <tr>
    <td align="center">Pick a vault or folder</td>
    <td align="center">Check it hears both sides</td>
    <td align="center">Connect Claude</td>
  </tr>
</table>

## Requirements

- A Mac with Apple Silicon (M1 or later).
- macOS 14.2 or later. macOS 26 or later gives the best transcription, from Apple's newer speech engine.
- Optional: [Obsidian](https://obsidian.md). Without it, notes go in any folder you choose.
- Calls in a language Apple can transcribe on your Mac, such as English, French, German, Spanish, Portuguese, Italian, Japanese, Korean, Chinese or Hindi. macOS 26 has the longest list; you choose one in setup.

## Install

1. Download [Earshot.dmg](https://github.com/halfwoods/earshot/releases/latest/download/Earshot.dmg) from the latest release.
2. Open it and drag **Earshot** into **Applications**.
3. Open Earshot from Applications. A waveform icon appears in the menu bar and the setup walkthrough opens.

Earshot is signed with a Developer ID and notarized by Apple, so it opens like any other downloaded app. It keeps itself up to date, and never installs an update during a call. You can turn that off in **Settings → General**.

Prefer [Homebrew](https://brew.sh)? These commands install the same app. Homebrew 7 asks you to trust apps from outside its own list, which is what the second one does; skip it on older versions.

```bash
brew tap halfwoods/tap
```

```bash
brew trust --cask halfwoods/tap/earshot
```

```bash
brew install --cask halfwoods/tap/earshot
```

## Setup

The walkthrough takes about three minutes. You can run it again from the menu bar with **Set up Earshot…**.

1. **Notes.** Choose where notes go:
   - **An Obsidian vault:** pick your vault from the list Earshot finds, or choose its folder. Calls go in a `Calls` folder inside it; you can rename that folder.
   - **A folder:** no Obsidian needed. Notes go straight into the folder you choose (`~/Documents/Earshot` to start with), and open in your default app for Markdown files.
2. **Calendar.** Earshot reads **Apple Calendar** to name notes and list attendees. If your meetings are in Google Calendar or Outlook, add that account in **System Settings → Internet Accounts** and turn on **Calendars**, then check your meetings appear in the Calendar app. Then allow Earshot to read your calendar.
   Call detection works without a calendar. Without one, notes are named after the call app and have no attendees.
3. **Permissions.** Allow notifications, the microphone, system audio recording and speech recognition. Earshot only listens after you choose **Transcribe**.
4. **Test.** Choose the language spoken on your calls, then say a sentence. Your words appear, then your Mac speaks to check the other side. Nothing from the test is saved.
5. **Claude** (optional). See [Use your calls with Claude](#use-your-calls-with-claude).

## How a call works

1. A call starts and Earshot shows **Zoom call detected** (or the name of the app). Choose **Transcribe**, or click the notification. The menu-bar icon also turns **blue** and the menu offers **Transcribe this call**, so a missed or blocked notification doesn't lose the call. If Earshot didn't notice the call at all, choose **Transcribe now**. If notifications are turned off for Earshot, the menu says so, with a button to turn them back on.
2. The menu-bar icon then shows how it's going: **green** while Earshot transcribes, **orange** while paused, and **red** if it hears nothing for the first minute or Apple's speech recognition stops. The menu shows the latest line it heard.
3. Choose **Pause** in the menu for anything you don't want in the note, then **Resume**. The note marks the gap.
4. When the call app hangs up (or quits), Earshot stops by itself, saves the note and shows **Call saved**. Click it to open the note, or use its buttons: **View summary** and **View transcript** jump straight to that part of the note in Obsidian, and **Show in Finder** shows the file. In a plain folder the buttons are **Open note** and **Show in Finder**. With summaries turned on, the notification waits until the summary is written. You can also choose **Stop and save** in the menu at any time; a call started with **Transcribe now** when no call app was found needs this.

The menu also lists your five most recent calls.

<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/menu-dark.png"><img src=".github/assets/menu-light.png" alt="Earshot's menu during a call: what it's transcribing, the latest line it heard, Pause, Stop and save, and recent calls" width="560"></picture></p>

If Earshot quits or crashes, or the Mac shuts down, during a call, the transcript up to that point isn't lost. The next time Earshot opens, it saves that note, marked as incomplete, and shows **Recovered an unfinished call**.

If you choose **Not now**, Earshot won't ask again for that call, and waits a minute before asking about the same app again (five minutes for a browser, so dictation in a browser doesn't keep triggering it). A call in a different app is always offered. WhatsApp, Signal, Discord, Telegram, FaceTime and Phone count only while they're the app in front, because they also use the microphone for voice messages.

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

- **Me** is you (your microphone) and **Them** is everyone else (system audio). When the calendar event has exactly one other person, their name is used instead of **Them**.
- In an Obsidian vault, attendees with a name become links, so each person's page lists every call with them in its backlinks. In a plain folder they're written as names. Attendees known only by email stay as plain text.
- If Apple's speech recognition stops during a call, the note is marked `status: incomplete` and keeps everything up to that point.

## Use your calls with Claude

This is the best way to get summaries, meeting notes and answers from your calls.

Earshot includes a small read-only [MCP](https://modelcontextprotocol.io) server. It gives Claude four tools: `list_calls` (filter by date or attendee), `get_call`, `search_calls` and `latest_call`. It can't change, delete or send anything.

### Claude Desktop

Open Earshot's **Settings → Claude** and choose **Add Earshot to Claude Desktop**, then quit and reopen Claude Desktop. Start a new chat and ask about your calls in your own words. Claude finds the right ones by date, attendee or what was said. For example:

- "What did I agree to on my last call?"
- "Summarise yesterday's call with Acme and list the next steps."
- "What has Jane said about pricing across our calls?"
- "Which calls this week mentioned the renewal?"
- "Write a follow-up email from my last call."
- "What questions came up most in this month's calls?"

Settings → Claude has a copy button for each. If Claude doesn't use Earshot, check that Earshot is turned on in the chat's connectors.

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

### Without Claude: short summaries

If you don't use Claude, turn on **Settings → Claude → Add a short summary to each note**. Apple Intelligence writes a few sentences and any action items above the transcript, on your Mac. It needs macOS 26 and a Mac with Apple Intelligence turned on. It's off to begin with, and simpler than what Claude writes: check it against the transcript.

## Privacy

- Transcription runs on your Mac with Apple's speech recognition. Audio is held in memory for a few seconds while it's transcribed, then discarded. It is never written to disk.
- While a call is being transcribed, each finished line is also kept in `~/Library/Application Support/Earshot/Unfinished`, readable only by your account, so a crash doesn't lose the call. That file is deleted as soon as the note is saved.
- Notes are plain files in the folder you choose. Earshot has no account, server or analytics. The only thing it connects to by itself is GitHub, once a day, to check for a new version. macOS may download a language from Apple the first time you use it.
- Earshot reads your calendar only to name the note and list attendees.
- Some places require everyone on a call to agree to it being recorded or transcribed. Earshot only transcribes after you choose **Transcribe**; telling the other people is up to you.

## Limitations

- On group calls everyone on the other end is labelled **Them**; Earshot doesn't tell remote speakers apart.
- Each call is transcribed in one language, the one chosen in Settings.
- Without headphones, the other side's voice can reach your microphone. Earshot drops most of these repeats, but headphones give the cleanest transcript.
- Earshot transcribes all system audio during a call, so music or videos playing at the same time end up in the note.
- Browser calls are detected when a browser was in front as the microphone came on, which can occasionally fire on dictation or voice memos.

## For developers

Earshot is a native SwiftUI menu-bar app. Its only dependency is [Sparkle](https://sparkle-project.org), for updates, so you can read exactly what it does with your audio and build it yourself.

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
