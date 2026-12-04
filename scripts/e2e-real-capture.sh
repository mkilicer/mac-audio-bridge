#!/bin/bash
# Real capture end to end, on this Mac: a quiet 1 kHz left-only tone is played with afplay,
# the signed app captures it with the Core Audio tap and streams it, and headless Chrome checks
# what arrives. Needs a built app (scripts/build.sh) that already has the audio capture
# permission. The tone is played at 5% volume.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${APP:-build/MacAudioBridge.app}"
TMP=$(mktemp -d -t mab-e2e)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$TMP"' EXIT

python3 - "$TMP/tone.wav" <<'PY'
import math, struct, sys, wave
rate, secs = 48000, 40
with wave.open(sys.argv[1], 'wb') as w:
    w.setnchannels(2); w.setsampwidth(2); w.setframerate(rate)
    frames = bytearray()
    for i in range(rate * secs):
        v = int(0.5 * 32767 * math.sin(2 * math.pi * 1000 * i / rate))
        frames += struct.pack('<hh', v, 0)
    w.writeframes(bytes(frames))
PY

afplay -v 0.05 "$TMP/tone.wav" &
open -n "$APP" --args --selftest-serve 25 "$TMP/url"
node scripts/e2e-browser.mjs --url-file "$TMP/url" --freq 1000 || STATUS=$?
for _ in $(seq 1 40); do [ -f "$TMP/url.info" ] && break; sleep 1; done
echo "--- app report"
cat "$TMP/url.info" 2>/dev/null || echo "(no report written)"
exit "${STATUS:-0}"
