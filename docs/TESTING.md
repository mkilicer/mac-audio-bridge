# Testing

## Automated

```sh
./scripts/test.sh
```

Runs, in order:

1. `go vet` and `go test -race` in `TransportService/` (unit + integration, including a real
   WebRTC session with a Pion receiver on loopback).
2. `swift test` (Swift Testing; with Command Line Tools only, the script adds the framework
   search paths that Xcode would normally provide).
3. `node --test Tests/web/reconnect.test.mjs` (reconnect state machine, SDP stereo rewrite).
4. If Google Chrome is installed: `scripts/e2e-browser.mjs` — `abtool serve --tone --left-only`
   → `mab-transport` → headless Chrome with the real page. 14 checks: pairing, token removed from
   the URL, playing, autoplay not blocked, packets arriving, stereo Opus negotiated, left level,
   right silent, pitch 440 Hz ±3%, reconnect with a new peer connection, audio after reconnect,
   jitter buffer below 150 ms, stop.

Real capture through the signed app (needs `scripts/build.sh` and the capture permission
already granted):

```sh
./scripts/e2e-real-capture.sh
```

It plays a 1 kHz left-only tone with `afplay` at 5% volume, starts the app with
`--selftest-serve 25 <urlfile>`, and runs the browser test against it with expected pitch
1000 Hz. Chrome runs with `--mute-audio` here, otherwise the system tap would record Chrome's own
playback and feed it back. Expected level: 0.5 × 0.05 / √2 ≈ 0.0177 RMS on the left.

Capture only, no network (writes a JSON report per second):

```sh
open -n build/MacAudioBridge.app --args --selftest-capture 10 /tmp/report.json system
```

`abtool capture-check` does the same from a terminal, but macOS attributes capture permission to
the terminal app there, so it may record silence.

## Manual: Android phone

Record the phone model, Android and Chrome versions, Wi-Fi band, and headphones (wired/Bluetooth).

1. Mac: Start. Phone: scan the QR code. Expect "Hazır" and an enabled **Dinlemeye başla**.
2. Tap it. Expect "Çalıyor" within ~2 s and sound. Menu shows "Yayında", 1 connected device.
3. Source **Test sesi**: beeps alternate left/right in headphones (checks stereo).
4. Volume slider changes loudness; Stop stops sound; Start resumes.
5. Turn the phone's Wi-Fi off for 10 s and on again: the page shows "Yeniden bağlanıyor…" and
   recovers by itself, with no burst of old audio.
6. Mac: **Durdur**. Phone: reconnect attempts, then Mac Start again: the phone resumes (same
   session cookie until **Cihazları ayır**).
7. **Cihazları ayır**: the phone shows "Eşleşme gerekli"; scanning the new QR works again.
8. A second phone while the limit is 1: it shows that another device is connected.
9. An old QR link (after **Yeni kod** or after 10 minutes): "Kod geçersiz" / "süresi dolmuş".
10. Leave the phone untouched past its screen timeout with **Ekranı açık tut** on: the screen should
    stay on and sound continue. Try **Ekranı karart** too. Then lock the phone for 30 s, unlock: note
    whether sound continued (Android-dependent).
10a. Limit 2–4 in Ayarlar…, two phones scan the same QR: both play, each with its own volume.
11. Per-app source: play in Safari, select Safari, then play in another app — only Safari is heard.
12. Change the Mac's output device while streaming: short gap, then sound continues.
13. Sleep the Mac, wake it: the stream recovers (or note what happens).

## Endurance

- **30 minutes**: stream music. Every 10 minutes note from the menu: Mac buffer, phone buffer,
  RTT, dropped frames, lost packets, and whether audio and video still line up. The phone
  buffer must not grow over time.
- **2 hours**: same, notes every 30 minutes; also Activity Monitor memory for MacAudioBridge and
  mab-transport at start and end (should be flat).

## Latency

What is measured: time from the Mac producing a sound to the phone's headphones/speaker playing it.

1. On the Mac, start streaming (source: all system sound) and connect the phone.
2. Menu > **Gecikme testi** opens `http://127.0.0.1:<port>/latency.html` in the Mac's browser.
   Click **Başlat**. Every second the screen flashes white and a short 2 kHz click plays at the
   same moment (the flash waits for the browser's reported output latency).
3. Turn on **Mac'in kendi sesini kapat** so the only click is from the phone. Use the phone's
   speaker, or put a wired earbud right next to the second camera's microphone.
4. Film the Mac's screen and the phone with a second device, ideally 240 fps slow motion
   (≈4 ms per frame); 60 fps (≈17 ms) is still useful.
5. In a video editor, for 10 clicks: find the first bright frame of the flash and the start of the
   click in the audio waveform. Latency = click time − flash time.
6. Report median and spread, plus the menu values at that moment (Mac buffer, phone buffer, RTT)
   and phone/headphone model.

The flash includes the Mac display's own latency (a few ms to tens of ms on TVs in non-game mode),
so the result is an upper bound for audio vs. picture on that display — which is what matters for
lip-sync.

## Not verified so far

- One Android phone over home Wi-Fi with wired headphones works (pairing, playback, watching
  YouTube on the Mac). Not yet checked on a phone: the keep-screen-on video over a long time,
  lock-screen behaviour, two real phones at once. End-to-end latency not measured in numbers.
- No 30-minute or 2-hour run.
- Sleep/wake, output-device switching, per-app capture with real apps.
