#!/bin/sh
# Builds "build/Card Safe.app" (Apple silicon, macOS 14 or newer), signed locally.
set -e
cd "$(dirname "$0")"
app="build/Card Safe.app/Contents"
mkdir -p "$app/MacOS"
cp Info.plist "$app/Info.plist"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.0 Engine.swift Folders.swift History.swift Backup.swift Icon.swift Panel.swift App.swift -o "$app/MacOS/CardSafe"
codesign --force -s - "build/Card Safe.app"
