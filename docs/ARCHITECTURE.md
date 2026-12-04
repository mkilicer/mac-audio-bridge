# Architecture

```
┌──────────────────────── MacAudioBridge.app (Swift) ────────────────────────┐
│ Core Audio process tap ─▶ private aggregate device ─▶ IOProc (RT thread)   │
│                                                        │ lock-free write    │
│                                                        ▼                    │
│                                         SPSC ring (C, 32768 frames)         │
│                                                        │                    │
│ worker thread: drain every 4 ms ─▶ meter ─▶ resample to 48 kHz ─▶           │
│                Opus 20 ms (AudioToolbox) ─▶ 16-byte header ─▶ sendto()       │
│ SwiftUI MenuBarExtra ◀── BridgeEngine (main thread) ──▶ child process       │
└───────────────────────────────────────┬──────────────────────┬─────────────┘
                    unixgram socket (audio, 0600, private dir)   stdin/stdout (JSON lines)
┌───────────────────────────────────────▼──────────────────────▼─────────────┐
│ mab-transport (Go + Pion)                                                   │
│  HTTP: static allow-list, /api/pair, /api/session, /ws (signaling)           │
│  Pairing: token, sessions, rate limits                                       │
│  Hub: one shared Opus track ─▶ one PeerConnection per phone                  │
│  ICE: UDP mux on the same port number as HTTP, LAN IPv4 host candidates      │
└──────────────────────────────────────────┬──────────────────────────────────┘
                                            │ WebRTC (DTLS-SRTP, Opus/48000/2)
                                  Chrome on Android: index.html + player.js
```

## Mac app (Swift)

`Sources/AudioBridgeCore` holds everything testable; `Sources/MacAudioBridge` is the UI;
`Sources/abtool` is a CLI for diagnostics and the synthetic end-to-end test.

### Capture: `CoreAudioTap`

Follows Apple's "Capturing system audio with Core Audio taps" lifecycle:

1. `CATapDescription` — `stereoGlobalTapButExcludeProcesses: [own process]` for system sound, or
   `stereoMixdownOfProcesses:` for one app (all of its HAL process objects, including helpers
   matched by bundle-ID prefix). Private tap; `muteBehavior` is `.mutedWhenTapped` when "mute the
   Mac" is on.
2. `AudioHardwareCreateProcessTap`.
3. A private, non-stacked aggregate device with the default output device as main sub-device
   (clock) and the tap in its tap list (drift compensation on, auto-start). An aggregate with only
   the tap and no sub-device produced no IO callbacks in testing. The sub-device's own input
   streams, if it has any, come first in the buffer list and are skipped, so a device with a
   microphone input can never leak into the stream.
4. `AudioDeviceCreateIOProcIDWithBlock` + `AudioDeviceStart`.

Teardown runs in reverse: stop, destroy IOProc, destroy aggregate, destroy tap. Any failure in
`start()` runs the same teardown.

**Sample rate.** The IOProc runs at the aggregate's rate, which follows the clock device. On a
Mac mini the internal speaker runs at 44.1 kHz while `kAudioTapPropertyFormat` reports 48 kHz.
The real rate is read from the aggregate's input stream format and nominal sample rate. Using the
tap's rate made the stream play 9% fast in an early version; the real-capture test caught it.

**Listeners** (`BridgeEngine`): default output device, the clock device's nominal sample rate,
the tap format, the process list (per-app mode, to attach when the app starts playing) and
system wake. Each triggers a debounced (0.4 s) rebuild of the capture side only; receivers stay
connected.

### Real-time path

The IOProc block does only pointer arithmetic and one call into `mab_ring_write_stereo` (C11
atomics, no locks, no allocation, no logging, no Objective-C/Swift runtime calls that can block).
If the ring is full, the frames are counted as overflow and dropped.

### Worker: `AudioPipeline`

One thread, `userInteractive` QoS. Every 4 ms it drains the ring:

- On start it discards whatever is already in the ring.
- If more than 60 ms is waiting (e.g. the thread was starved), it drops all but the newest 20 ms.
  Live audio must never drift behind; old audio is worthless.
- Level meter (peak/RMS over 100 ms) and a digital-silence counter (exact zeros). Missing capture
  permission shows up as callbacks with all-zero samples, so the UI warns after 5 s of that.
- `AudioFormatConverter`: `AVAudioConverter` to 48 kHz planar (high quality), passthrough at 48 kHz.
- A 960-frame FIFO feeds `OpusEncoder` (AudioToolbox `kAudioFormatOpus`, 128 kbit/s, 20 ms).
- Each packet gets a header and goes to `AudioSocketSender` (non-blocking `sendto`; on EAGAIN the
  packet is dropped and counted).

### Packet format (Swift ⇄ Go)

```
offset size
0      1    version = 1
1      1    type = 1 (Opus)
2      2    frameCount, uint16 LE (960)
4      4    sequence, uint32 LE (wraps)
8      8    sampleTime, uint64 LE, 48 kHz frames since start
16     n    Opus packet, 1..1276 bytes
```

Both sides test the same golden vector.

### Helper process: `TransportProcess`

Starts `Contents/MacOS/mab-transport` with `-port -web -socket -max-clients`. The socket lives in
a fresh `mkdtemp` directory under `NSTemporaryDirectory()` (0700). Cleanup only unlinks that one
socket file (checked with `lstat` to be a socket) and `rmdir`s the directory, which fails
harmlessly unless it is empty — it can never remove anything else. (An earlier version computed
the directory path from a dangling `mkdtemp` buffer and then removed it recursively; in a release
build that resolved to the current directory. The current code copies the path inside the
buffer's scope, validates it, and never removes recursively. `PacketAndEventTests` covers it.)

Events on stdout: `listening`, `pairing`, `paired`, `revoked`, `status`, `portError`, `fatal`,
`stopped`. Commands on stdin: `rotate`, `revoke`, `maxClients`, `status`, `shutdown`. EOF on stdin
shuts the helper down, so quitting or crashing the app also stops the server.

## Transport helper (Go, `TransportService/`)

- `main.go` — flags, listeners, event/command loop, audio socket reader.
- `ipc.go` — packet parsing (bounds-checked).
- `pairing.go` — token (16 random bytes, base64url), expiry (10 min, auto-rotated), sessions
  (cookie = 32 random bytes, stored as SHA-256, at most 16), rate limits (10/min per IP,
  60/min global), constant-time comparison.
- `server.go` — HTTP. Static allow-list (no directory listing, no path joins from the request),
  CSP and other headers, `/api/pair` (Origin required and must match Host, 1 KiB body limit),
  `/api/session`, `/ws` (session cookie + Origin required). No `ReadTimeout` on purpose (it would
  cut WebSockets); `ReadHeaderTimeout` 5 s.
- `hub.go` — one `TrackLocalStaticSample` (Opus 48000/2, `stereo=1`) shared by all peers. Per
  WebSocket: limit check (`busy` error when full; the same session reconnecting replaces its own
  old peer), non-trickle sendonly offer, answer with a timeout, ICE state handling, phone stats
  relayed into `status`. ICE: host candidates only, IPv4, LAN interfaces (VPN/AirDrop interfaces
  excluded), mDNS off, UDP mux on the HTTP port number, timeouts 4 s disconnected / 10 s failed.
  Sequence gaps from the Mac side are counted.

## Web player (`Resources/Web/`)

- `player.js` — pairing from the URL fragment (then `history.replaceState`), session check,
  WebSocket signaling, `RTCPeerConnection` (no ICE servers), answer with `stereo=1`
  (`sdp.js`), `jitterBufferTarget = 0` and `playoutDelayHint = 0` (the browser still adapts),
  stats every 2 s (sent back to the Mac for the menu), volume (saved in `localStorage`), Wake Lock
  only where the API exists (secure contexts).
- `reconnect.js` — pure state machine: `idle → connecting → playing`, `lost → retrying` with
  backoff 0.5/1/2/4/5 s, `busy` waits 5 s, `unauthorized` stops and asks to re-pair, `stop` wins
  over late events. Every reconnect tears down the old peer connection first.
- `latency.html` / `latency.js` — flash + click page for latency measurement, opened on the Mac.

## Threads

| Thread | Work | Blocking allowed |
|---|---|---|
| Core Audio IOProc | ring write | no |
| `MacAudioBridge.Encoder` | resample, Opus, send | short (4 ms sleep) |
| main | UI, engine state, Core Audio listeners, helper events | yes |
| helper stdout reader | line parsing → main | yes |
