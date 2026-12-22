#!/bin/bash
# Runs the detection, hang-up and note-format checks without Xcode's test runner.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swiftc -swift-version 5 -o "$out/rules" Tests/main.swift \
  Earshot/{WatchedApps,CallDetector,CallEndWatcher,CalendarMatch,Transcript,NoteWriter,CallJournal,AppSettings,ClaudeConnection,CallNote,CallServices,Summarizer}.swift \
  Earshot/System/{MicStateMonitor,AppWatcher,CallEndMonitor}.swift
mkdir -p "$out/vault"
"$out/rules" "$out/vault"
