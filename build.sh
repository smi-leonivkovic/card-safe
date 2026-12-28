#!/bin/sh
# Builds "build/Card Safe.app" (Apple silicon, macOS 14 or newer), signed locally.
set -e
cd "$(dirname "$0")"
app="build/Card Safe.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
cp bin/cardsafe-job "$app/Resources/cardsafe-job"
cp Info.plist "$app/Info.plist"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.0 Engine.swift Folders.swift History.swift Backup.swift Jobs.swift NAS.swift Office.swift Icon.swift Panel.swift App.swift -o "$app/MacOS/CardSafe"
# a fixed certificate (made once, only on this Mac) lets macOS remember "Allow" across updates; without it: ad hoc
keys="$HOME/Library/Application Support/Card Safe/signing.keychain-db"
if [ -f "$keys" ]; then
  security unlock-keychain -p cardsafe "$keys"
  codesign --force --keychain "$keys" -s "Card Safe Local Signing" "build/Card Safe.app"
else
  codesign --force -s - "build/Card Safe.app"
fi
