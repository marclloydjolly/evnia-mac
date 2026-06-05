#!/bin/bash
# Builds Evnia KVM.app — a menu-bar app to switch the Philips Evnia KVM input.
set -euo pipefail

cd "$(dirname "$0")"

APP="Evnia KVM.app"
EXE="EvniaKVM"

echo "==> Compiling…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -O \
    -framework Cocoa \
    -o "$APP/Contents/MacOS/$EXE" \
    Sources/main.swift

cp Info.plist "$APP/Contents/Info.plist"

echo "==> Ad-hoc codesigning…"
codesign --force --sign - "$APP" 2>/dev/null || true

echo "==> Built: $(pwd)/$APP"
echo "    Run with:  open \"$APP\""
