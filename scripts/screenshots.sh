#!/bin/bash
# Renders the README screenshots into .github/assets from the real setup views,
# with sample vaults and paths.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# SetupView is private and always opens on its first step; this copy opens it
# on the step being rendered.
perl -pe 's/^private struct SetupView/struct SetupView/; s/\@State private var step = 0/\@State private var step = SnapshotStep.value/' \
  Earshot/Views.swift > "$work/Views.swift"
grep -q "SnapshotStep.value" "$work/Views.swift"
grep -q "^struct SetupView" "$work/Views.swift"
# The speech test step is shown finished, with sample words.
perl -pe 's/private\(set\) var (phase|mine|theirs)/var $1/' Earshot/SpeechTest.swift > "$work/SpeechTest.swift"

# Two sample vaults for the vault picker.
home="$work/home"
mkdir -p "$home/Documents/Work" "$home/Documents/Personal" "$home/Library/Application Support/obsidian"
cat > "$home/Library/Application Support/obsidian/obsidian.json" <<EOF
{"vaults":{"a":{"path":"$home/Documents/Work"},"b":{"path":"$home/Documents/Personal"}}}
EOF

# Notification settings need a real app bundle.
app="$work/Screenshots.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.halfwoods.earshot.screenshots</string>
<key>CFBundleExecutable</key><string>Screenshots</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
EOF

sources=()
for file in Earshot/*.swift Earshot/System/*.swift; do
  case "$file" in Earshot/EarshotApp.swift|Earshot/Updater.swift|Earshot/Views.swift|Earshot/SpeechTest.swift) ;; *) sources+=("$file") ;; esac
done
cp scripts/Screenshots.swift "$work/main.swift"
swiftc -swift-version 5 -o "$app/Contents/MacOS/Screenshots" \
  "$work/main.swift" "$work/Views.swift" "$work/SpeechTest.swift" "${sources[@]}" 2>&1 | grep -E "error" || true
test -x "$app/Contents/MacOS/Screenshots"

mkdir -p .github/assets
"$app/Contents/MacOS/Screenshots" "$PWD/.github/assets" "$home"
ls .github/assets
