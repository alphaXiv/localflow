#!/bin/sh
set -eu
cd "$(dirname "$0")"

app=.build/LocalFlowCapture.app
binary="$app/Contents/MacOS/LocalFlowCapture"
for source in ../../Sources/LocalFlow/WAV.swift Recording.swift Overlay.swift Info.plist run.sh; do
    if [ ! -x "$binary" ] || [ "$source" -nt "$binary" ]; then
        mkdir -p "$app/Contents/MacOS"
        cp Info.plist "$app/Contents/"
        swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" -O ../../Sources/LocalFlow/WAV.swift Recording.swift Overlay.swift -o "$binary"
        codesign --force --sign - "$app"
        break
    fi
done

if [ "${1:-}" != --build-only ]; then
    open "$app"
fi
