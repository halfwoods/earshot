#!/bin/bash
# Renders the demo into .github/assets: demo.gif for the README and demo.mp4
# for the website. Needs ffmpeg.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

sources=()
for file in Earshot/*.swift Earshot/System/*.swift; do
  case "$file" in Earshot/EarshotApp.swift|Earshot/Updater.swift) ;; *) sources+=("$file") ;; esac
done
cp scripts/Demo.swift "$work/main.swift"
swiftc -swift-version 5 -suppress-warnings -o "$work/demo" "$work/main.swift" "${sources[@]}"
mkdir "$work/frames"
"$work/demo" "$work/frames"

ffmpeg -loglevel error -y -framerate 24 -i "$work/frames/%04d.png" \
  -c:v libx264 -crf 20 -preset slow -pix_fmt yuv420p -movflags +faststart .github/assets/demo.mp4
ffmpeg -loglevel error -y -framerate 24 -i "$work/frames/%04d.png" \
  -vf "fps=12,scale=960:-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=160[p];[b][p]paletteuse=dither=bayer:bayer_scale=4" .github/assets/demo.gif
ls -lh .github/assets/demo.*
