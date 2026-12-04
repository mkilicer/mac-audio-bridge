#!/bin/bash
# Runs every automated test. Needs Go, Swift (Command Line Tools are enough) and Node 22+.
# The browser end-to-end test runs when Google Chrome is installed.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
LOG=$(mktemp -t mab-test)
trap 'rm -f "$LOG"' EXIT

echo "==> Go: vet + tests (race detector)"
(cd TransportService && go vet ./... && go test -race -count=1 ./...)

echo "==> Swift tests"
# Swift Testing ships in the Command Line Tools frameworks folder; without Xcode it must be
# added to the search paths explicitly.
FW=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
SWIFT_FLAGS=()
if [ -d "$FW/Testing.framework" ]; then
    SWIFT_FLAGS=(-Xswiftc -F"$FW" -Xlinker -F"$FW" -Xlinker -rpath -Xlinker "$FW"
                 -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays)
fi
if ! swift test ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} >"$LOG" 2>&1; then
    grep -E "error:|✘|failed" "$LOG" | head -40
    exit 1
fi
grep -E "Test run with" "$LOG"

echo "==> Web player tests (node --test)"
node --test Tests/web/reconnect.test.mjs 2>&1 | grep -E "^ℹ (tests|pass|fail)"

CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
if [ -x "$CHROME" ]; then
    echo "==> End to end: abtool (test tone) -> mab-transport -> headless Chrome"
    swift build --product abtool >/dev/null
    BIN=$(swift build --show-bin-path)
    (cd TransportService && go build -o "$BIN/mab-transport" .)
    node scripts/e2e-browser.mjs --abtool "$BIN/abtool" --transport "$BIN/mab-transport" --web "$ROOT/Resources/Web"
else
    echo "==> Skipped browser end-to-end test: Google Chrome not found"
fi
echo "All tests passed."
