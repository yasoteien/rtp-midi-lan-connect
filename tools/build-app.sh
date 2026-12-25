#!/bin/bash
# 配布用の .app と zip を dist/ に作る（Apple シリコンと Intel の両対応、ad-hoc 署名）。Xcode が必要。
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=en_US.UTF-8
NAME="RTP-MIDI LAN接続"
VERSION=$(plutil -extract CFBundleShortVersionString raw Info.plist)
APP="dist/${NAME}.app"
ZIP="dist/RTP-MIDI-LAN-Connect-${VERSION}-macOS.zip"
ARGS=(-c release --arch arm64 --arch x86_64 -Xswiftc -gnone -Xswiftc -file-prefix-map -Xswiftc "$PWD=/src")
rm -rf dist && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swift build "${ARGS[@]}"
BIN="$APP/Contents/MacOS/RTPMIDILANSetup"
cp "$(swift build "${ARGS[@]}" --show-bin-path)/RTPMIDILANSetup" "$BIN"
strip -x "$BIN"
# SwiftPM は SDK の版として下限の版を記録する。実際の SDK の版にしないと、画面が古い見た目になる。
xcrun vtool -set-build-version macos 14.0 "$(xcrun --sdk macosx --show-sdk-version)" -replace -output "$BIN" "$BIN" 2>/dev/null
cp Info.plist "$APP/Contents/Info.plist"
swift tools/make_icon.swift dist/AppIcon.iconset
iconutil -c icns -o "$APP/Contents/Resources/AppIcon.icns" dist/AppIcon.iconset
rm -r dist/AppIcon.iconset
cp LICENSE "$APP/Contents/Resources/LICENSE.txt"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
mkdir "dist/${NAME}"; mv "$APP" "dist/${NAME}/"; cp LICENSE TERMS.md "dist/${NAME}/"
ditto -c -k --norsrc --keepParent "dist/${NAME}" "$ZIP"
shasum -a 256 "$ZIP"
