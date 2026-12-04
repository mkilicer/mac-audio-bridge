#!/bin/bash
# Builds build/MacAudioBridge.app (Apple Silicon) with Command Line Tools only (no Xcode).
#   scripts/build.sh            build and sign
#   scripts/build.sh --install  also copy to /Applications and open it
#
# Signing, in order of preference:
#   MAB_SIGN_IDENTITY="Developer ID Application: ..."   your own identity
#   the local dev identity from scripts/make-dev-cert.sh  (stable signature, so the macOS audio
#                                                          capture permission survives rebuilds)
#   ad-hoc ("-")                                         works, but macOS may ask for permission
#                                                          again after every rebuild
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
VERSION=$(cat VERSION)
BUILD_NUMBER=$(git rev-list --count HEAD 2>/dev/null || echo 1)
APP=build/MacAudioBridge.app

echo "==> Swift (release, arm64)"
swift build -c release --arch arm64 --product MacAudioBridge
swift build -c release --arch arm64 --product abtool
BIN=$(swift build -c release --arch arm64 --show-bin-path)

echo "==> Go transport (mab-transport)"
mkdir -p build
(cd TransportService && CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -trimpath \
    -ldflags "-s -w -X main.version=$VERSION" -o "$ROOT/build/mab-transport" .)

echo "==> Bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Web"
cp "$BIN/MacAudioBridge" "$APP/Contents/MacOS/MacAudioBridge"
cp build/mab-transport "$APP/Contents/MacOS/mab-transport"
cp Resources/Web/*.html Resources/Web/*.js Resources/Web/*.css Resources/Web/*.mp4 "$APP/Contents/Resources/Web/"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD_NUMBER/" Resources/Info.plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
cp "$BIN/abtool" build/abtool

echo "==> Sign"
SIGN="${MAB_SIGN_IDENTITY:-}"
DEV_KC="$HOME/Library/Keychains/macaudiobridge-dev.keychain-db"
DEV_PW="$HOME/.config/macaudiobridge/dev-keychain-password"
KC_ARGS=()
if [ -z "$SIGN" ] && [ -f "$DEV_KC" ] && [ -f "$DEV_PW" ]; then
    security unlock-keychain -p "$(cat "$DEV_PW")" "$DEV_KC"
    SIGN="MacAudioBridge Local Signing"
    KC_ARGS=(--keychain "$DEV_KC")
fi
SIGN="${SIGN:--}"
echo "    identity: $SIGN"
codesign --force --timestamp=none ${KC_ARGS[@]+"${KC_ARGS[@]}"} -s "$SIGN" \
    --identifier io.github.mkilicer.macaudiobridge.transport "$APP/Contents/MacOS/mab-transport"
codesign --force --timestamp=none ${KC_ARGS[@]+"${KC_ARGS[@]}"} -s "$SIGN" "$APP"
codesign --verify --deep --strict "$APP"

echo "==> Zip"
(cd build && rm -f MacAudioBridge.zip && ditto -c -k --norsrc --noextattr --keepParent MacAudioBridge.app MacAudioBridge.zip)
ls -lh build/MacAudioBridge.zip | awk '{print "    " $5 "  build/MacAudioBridge.zip"}'

if [ "${1:-}" = "--install" ]; then
    echo "==> Install"
    osascript -e 'quit app "MacAudioBridge"' 2>/dev/null || true
    sleep 1
    rm -rf /Applications/MacAudioBridge.app
    cp -R "$APP" /Applications/
    open /Applications/MacAudioBridge.app
fi
echo "Done: $APP"
