<div align="center">

<img src=".github/assets/icon.png" alt="" width="112">

# Earshot

**Your calls, transcribed on your Mac and saved as notes.**

Earshot notices when a call starts, transcribes both sides on your Mac,<br>and saves a Markdown note in Obsidian, Apple Notes or any folder when you hang up.

<a href="https://github.com/halfwoods/earshot/releases/latest/download/Earshot.dmg"><img src="https://img.shields.io/github/v/release/halfwoods/earshot?style=for-the-badge&logo=apple&logoColor=white&label=Download%20for%20Mac&color=1f6feb" alt="Download for Mac" width="410"></a>

<sub>Free · macOS 14.2 or later · Apple silicon · Notarized by Apple · [MIT](LICENSE)</sub>

<br>

<img src=".github/assets/demo.gif" alt="Demo: a call starts, Earshot offers to transcribe it, the menu-bar icon turns green while it does, and the note opens after hanging up" width="800">

</div>

## How it works

<table>
  <tr>
    <td width="33%" valign="top"><b>1. A call starts</b><br>Earshot notices your microphone come on in a call app and asks if you want it transcribed.</td>
    <td width="33%" valign="top"><b>2. Earshot transcribes</b><br>Your side and theirs, live, with Apple's speech recognition. Nothing leaves your Mac.</td>
    <td width="33%" valign="top"><b>3. You hang up</b><br>A note is saved, named after the calendar event, with the attendees listed.</td>
  </tr>
</table>

- **Works with** Zoom, Teams, Webex, Slack, FaceTime, Phone, WhatsApp, Signal, Discord, Telegram, Google Meet and other browser calls, and dialers like Aircall, Dialpad and RingCentral.
- **Private.** No audio is saved, and there's no account, server or analytics.
- **Join from the menu.** Your next three meetings are in the menu bar, each with when you last spoke to those people. Click one to open it in Zoom, Teams, Google Meet, Webex or Slack and start transcribing.
- **Every call in one place.** **Show all** opens your calls with search, the summary at the top of each, and buttons to copy it, draft a follow-up email or ask Claude about it. ⌘Space finds them too.
- **Fits your notes.** In Obsidian, attendees become `[[links]]`, so each person's page lists your calls with them. New to Obsidian? Earshot can make a vault for you. Calls can also go to Apple Notes.
- **Read it live.** Open or copy the transcript so far from the menu bar, mid-call.
- **Doesn't lose calls.** Pause anything you want off the record. If Earshot or your Mac crashes mid-call, the transcript is recovered.
- **Works with AI apps.** Ask Claude, Codex, Cursor or any MCP app about your calls, or have Claude write meeting notes for you.

<picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/calls-dark.png"><img src=".github/assets/calls-light.png" alt="Earshot's calls window: calls listed by date with a search box, and the chosen call with its summary, action items and transcript, plus buttons to copy it, write a follow-up email, ask Claude or open it in Obsidian"></picture>

<table>
  <tr>
    <td width="50%"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/upcoming-dark.png"><img src=".github/assets/upcoming-light.png" alt="Earshot's menu-bar panel between calls: a Transcribe now button, the next three meetings from the calendar with their times and call apps, and recent calls"></picture></td>
    <td width="50%"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/menu-dark.png"><img src=".github/assets/menu-light.png" alt="Earshot's menu-bar panel during a call: a live timer, who has spoken, the latest line, buttons to pause, view or copy the transcript, Stop and save, and recent calls"></picture></td>
  </tr>
  <tr>
    <td align="center"><sub>Join and transcribe in one click</sub></td>
    <td align="center"><sub>Pause or stop anytime</sub></td>
  </tr>
  <tr>
    <td width="50%"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/notes-dark.png"><img src=".github/assets/notes-light.png" alt="Choosing where to save notes: an Obsidian vault or a folder"></picture></td>
    <td width="50%"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/claude-dark.png"><img src=".github/assets/claude-light.png" alt="Connecting Claude and other AI apps"></picture></td>
  </tr>
  <tr>
    <td align="center"><sub>Save to Obsidian or a folder</sub></td>
    <td align="center"><sub>Connect Claude or another AI app</sub></td>
  </tr>
  <tr>
    <td colspan="2" align="center"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/settings-dark.png"><img src=".github/assets/settings-light.png" alt="Earshot's General settings: where notes are saved, Apple Notes, Spotlight, how long to keep calls, and Hide Earshot when you share your screen, turned on" width="50%"></picture></td>
  </tr>
  <tr>
    <td colspan="2" align="center"><sub>Hidden when you share your screen</sub></td>
  </tr>
</table>

## Get started

1. [Download Earshot](https://github.com/halfwoods/earshot/releases/latest/download/Earshot.dmg), drag it into **Applications** and open it.
2. Follow the three-minute setup: choose a vault or folder, allow the permissions, and test that it hears both sides of a call.
3. Take a call. Choose **Transcribe** when Earshot asks.

> [!TIP]
> Earshot names notes from **Apple Calendar**. If your meetings are in Google or Outlook, add that account in **System Settings → Internet Accounts** and turn on **Calendars**. Without a calendar, notes are named after the call app.

<details>
<summary>Install with Homebrew instead</summary>

```bash
brew tap halfwoods/tap
```

```bash
brew trust --cask halfwoods/tap/earshot
```

```bash
brew install --cask halfwoods/tap/earshot
```

Skip the `brew trust` step on Homebrew 6 or older.

</details>

## Ask AI apps about your calls

Earshot includes a read-only [MCP](https://modelcontextprotocol.io) server, so Claude and other AI apps can search and read your calls. They can't change, delete or send anything.

- **Claude Desktop:** in Earshot, open **Settings → AI apps** and add Earshot to Claude Desktop with one click, then restart Claude Desktop.
- **Claude Code:** run
  ```bash
  claude mcp add --scope user earshot -- "/Applications/Earshot.app/Contents/MacOS/Earshot" --mcp
  ```
- **Codex:** run
  ```bash
  codex mcp add earshot -- "/Applications/Earshot.app/Contents/MacOS/Earshot" --mcp
  ```
- **Cursor, LM Studio, Windsurf, Zed and other MCP apps:** **Settings → AI apps → Other AI apps** has an **Add to Cursor** button and the settings to paste into any other app.

Then ask in your own words:

> "What did I agree to on my last call?"<br>
> "Summarise yesterday's call with Acme and list the next steps."<br>
> "What has Jane said about pricing across our calls?"<br>
> "Write a follow-up email from my last call."

<details>
<summary>Have Claude write meeting notes and people pages on a schedule</summary>

<br>

In the Claude desktop app, start a Claude Code session in your notes folder, paste one of these prompts, and ask Claude to make it a scheduled task. **Settings → AI apps** in Earshot has copy buttons with the right paths for your setup; the versions below assume a vault with calls in `Calls`. Scheduled tasks run while your Mac is awake and Claude is open.

**Meeting notes, every weekday evening:**

> Every weekday at 6 pm: use the Earshot tools to list today's calls. For each call that doesn't yet have a note in "Meeting notes/", read its transcript with get_call and write "Meeting notes/<the transcript's file name>.md" containing: a short summary, decisions made, and action items with owners. Link back to the transcript with [[Calls/<the transcript's file name>]] and copy its attendees property. Never edit Earshot's transcripts (notes with "type: call-transcript").

**People pages, every Friday:**

> Every Friday at 5 pm: use the Earshot tools to list this week's calls. For each attendee listed by name (the name inside the brackets if it's written as a [[link]]; skip email addresses, and any name containing "/", "\\" or ":" or starting with "."), make sure "People/<name>.md" exists, creating it with a "## Calls" heading if not. Under "## Calls", add one line per call they were on that isn't listed yet: a link to the call ([[Calls/<the transcript's file name>]]), its date, and a one-sentence summary of what was discussed with them. Only create or edit files directly inside "People/", don't change anything else on a person's page, and never edit Earshot's transcripts (notes with "type: call-transcript").

The MCP tools are `list_calls` (filter by date or attendee), `get_call`, `search_calls` and `latest_call`.

</details>

<details>
<summary>No AI app? Turn on short summaries</summary>

<br>

**Settings → AI apps → Add a short summary to each note** has Apple Intelligence write a few sentences and any action items above the transcript, on your Mac. It needs macOS 26 with Apple Intelligence turned on, and it's simpler than what Claude writes, so check it against the transcript.

Apple Intelligence can also draft a follow-up email from any call: choose **Follow-up email** in the calls window. The draft is copied, ready to paste.

</details>

## More details

<details>
<summary>During a call</summary>

<br>

| Menu-bar icon | Meaning |
|---|---|
| 🔵 Blue | A call was detected. The menu offers **Transcribe**, in case you missed the notification. |
| 🟢 Green | Transcribing. The menu shows a timer, how much each person has said, and the latest line it heard. |
| 🟠 Orange | Paused. The note marks the gap. |
| 🔴 Red | Nothing heard for the first minute, or Apple's speech recognition stopped. |

- **Transcript** in the menu opens a window that shows each person's lines as they're heard, with Pause and Copy buttons. **Copy** puts the transcript so far on the clipboard, ready to paste into Claude or a message.
- Earshot stops by itself when the call app hangs up (or quits, or lets go of the microphone and the other side goes quiet), then shows **Call saved** with buttons to view the summary, the transcript, or the file in Finder. **Stop and save** in the menu works at any time.
- Didn't get asked? Choose **Transcribe now** in the menu. If Earshot's notifications are off, the menu says so.
- **Not now** skips that call. Earshot waits a minute before asking about the same app again (five for a browser). WhatsApp, Signal, Discord, Telegram, FaceTime and Phone only count while they're the app in front, since they also record voice messages.
- The menu lists your next three meetings from the calendar. Click one to join it in Zoom, Teams, Google Meet, Webex or Slack and start transcribing, with that invite's title and attendees in the note. Meetings without a call link just start transcribing.
- **Copy “I'm transcribing” message** under **Stop and save** copies a short note you can paste into the call's chat to let the others know. Change its wording in **Settings → General**.
- The menu lists your recent calls, and **Show all** opens the calls window. Under each upcoming meeting is your last call with the same people; hover over it for that call's summary.
- Want Earshot in the Dock too? Turn on **Settings → General → Show Earshot in the Dock**. Clicking its Dock icon opens Settings.

</details>

<details>
<summary>What a note looks like</summary>

<br>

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

- **Me** is your microphone and **Them** is everyone else. When the calendar event has one other person, their name replaces **Them**.
- In a plain folder, attendees are written as names. People known only by email stay as plain text.
- If speech recognition stops mid-call, the note is marked `status: incomplete` and keeps everything up to that point.

</details>

<details>
<summary>Privacy</summary>

<br>

- Audio is held in memory for a few seconds while it's transcribed, then discarded. It is never written to disk.
- During a call, finished lines are kept in `~/Library/Application Support/Earshot/Unfinished` (readable only by you) so a crash doesn't lose the call. The file is deleted once the note is saved.
- Earshot connects only to GitHub, once a day, to check for updates. It never installs one during a call, and you can turn updates off in **Settings → General**. macOS may download a language from Apple the first time you use it.
- Earshot reads your calendar only to name notes, list attendees and show your last call with them.
- Earshot's windows and menu are hidden when you share your screen or record it, so the others on a call don't see the transcript. The menu-bar icon still shows. Turn this off in **Settings → General**. Not every app or macOS version honours this, so try a test share first, or share one window instead of your whole screen.
- Calls are added to Spotlight on your Mac so ⌘Space can find them. Turn that off in **Settings → General**.
- **Settings → General → Keep calls** can move calls older than 30 days, 90 days or a year to the Trash. It's off by default.
- If you turn on Apple Notes, each call is copied there too, and syncs wherever your Notes do, such as iCloud.
- Some places require everyone on a call to agree to it being transcribed. Earshot only transcribes after you choose **Transcribe**; telling the others is up to you, and the menu's **Copy “I'm transcribing” message** helps.

</details>

<details>
<summary>Requirements and limitations</summary>

<br>

- A Mac with Apple silicon (M1 or later) and macOS 14.2 or later. macOS 26 transcribes best.
- Calls in a language Apple can transcribe on your Mac, such as English, French, German, Spanish, Portuguese, Italian, Japanese, Korean, Chinese or Hindi. You choose one in setup.
- On group calls everyone on the other end is **Them**; Earshot doesn't tell remote speakers apart.
- Without headphones, the other side can reach your microphone. Earshot drops most repeats, but headphones give the cleanest transcript.
- All system audio is transcribed, so music or videos playing during the call end up in the note.
- Browser calls are detected when a browser is in front as the microphone comes on, which can occasionally fire on dictation.

</details>

<details>
<summary>Build from source</summary>

<br>

Earshot is a native SwiftUI app. Its only dependency is [Sparkle](https://sparkle-project.org), for updates. You need Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
xcodegen generate
```

```bash
xcodebuild -project Earshot.xcodeproj -scheme Earshot -configuration Debug -derivedDataPath build build
```

```bash
open build/Build/Products/Debug/Earshot.app
```

`project.yml` signs with the maintainer's Developer ID. Change `DEVELOPMENT_TEAM` and `CODE_SIGN_IDENTITY`, or set `CODE_SIGN_IDENTITY` to `-` for an ad-hoc build (macOS asks for permissions again after each rebuild).

Run the rule tests (call detection, hang-up detection, note format) with `./scripts/test.sh`.

`Earshot/System/` holds the low-level parts: Core Audio capture, Apple Speech, mic and app monitoring, hang-up detection and notifications. The rest of `Earshot/` holds the call-detection rules, Calendar matching, the note writer, the calls window, setup and the MCP server.

</details>
