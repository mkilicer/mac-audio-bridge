# Mac Audio Bridge

Play your Mac's sound on an Android phone on the same Wi-Fi, live. The video stays on the Mac; the phone becomes the speaker or headphone jack. The phone needs no app: it opens a page in Chrome.

Made for a Mac mini on a TV or monitor with no speakers, when you want to listen through the phone's headphones.

- Captures **all system sound** or **one app** with a Core Audio process tap (macOS 14.2+). No BlackHole, no virtual driver, no microphone, no screen recording.
- Streams **Opus over WebRTC**, stereo, 48 kHz, about 128 kbit/s, with a small jitter buffer.
- **Local network only.** No internet, no account, no telemetry, nothing recorded.
- **Several phones at once** (up to 4): everyone scans the same QR code and listens on their own headphones.
- Menu bar app in Turkish: start/stop, source, mute the Mac, QR code, live stats.

> Status: version 0.1, early. Used daily on one Mac mini (Apple Silicon, macOS 26.3) with one Android phone and wired headphones: YouTube in Chrome on the Mac, sound on the phone. See [What was tested](#what-was-tested).

## Requirements

- A Mac with Apple Silicon, macOS 14.2 or later.
- An Android phone with Chrome, on the same Wi-Fi/LAN as the Mac.

## Install

1. Download `MacAudioBridge.zip` from [Releases](https://github.com/mkilicer/mac-audio-bridge/releases/latest), unzip it, move `MacAudioBridge.app` to `Applications`.
2. The app is not notarized by Apple, so the first launch is blocked. Open **System Settings > Privacy & Security**, scroll down and click **Open Anyway** next to MacAudioBridge (on macOS 14 a right-click > **Open** also works). Or run:

   ```sh
   xattr -dr com.apple.quarantine /Applications/MacAudioBridge.app
   ```

3. A waveform icon appears in the menu bar.

### Build from source

Command Line Tools, Go 1.22+ and Node 22+ (tests only). Xcode is not needed.

```sh
git clone https://github.com/mkilicer/mac-audio-bridge.git
cd mac-audio-bridge
./scripts/make-dev-cert.sh   # optional, see below
./scripts/build.sh --install
```

macOS remembers the audio capture permission per code signature. An ad-hoc signed build gets a new signature every time, so macOS asks again after each rebuild. `scripts/make-dev-cert.sh` creates a self-signed signing identity in its own keychain (`~/Library/Keychains/macaudiobridge-dev.keychain-db`, random password in `~/.config/macaudiobridge/`, mode 600) and `build.sh` uses it, so the permission survives rebuilds. Set `MAB_SIGN_IDENTITY` to use your own identity instead.

## Use

1. Click the menu bar icon and press **Başlat** (Start).
2. The first time, macOS asks for permission to record system audio. Allow it. It is in **System Settings > Privacy & Security > Screen & System Audio Recording > System Audio Recording Only**. Without it, macOS delivers silence instead of an error; the app then warns that the captured audio is completely silent.
3. Scan the QR code with the phone (or copy the link and send it to yourself). It opens `http://<mac-ip>:8765/#t=<code>` in Chrome.
4. On the phone, tap **Dinlemeye başla** (Start listening). Sound plays only after this tap: browsers do not allow sound without one.

Settings in the menu:

- **Kaynak** (Source): all system sound, one app (playing apps are marked), or a test tone (left/right beeps) to check the phone without playing anything.
- **Mac'in kendi sesini kapat**: mutes the Mac's own output while streaming (the tap's "muted when tapped" mode). The sound comes back when you stop.
- **Ayarlar…**: port (default 8765; the next 9 are tried if taken), how many phones may listen at once (default 1, up to 4), which network address goes into the QR code, launch at login (off by default).
- **Cihazları ayır** (Disconnect devices): forgets every paired phone and makes a new code.

The phone page has Start/Stop, a volume slider (only this page's volume; the phone's volume keys work too), connection info, and **Yeniden bağlan** (Reconnect). It reconnects by itself after a drop (0.5 s, 1 s, 2 s … up to 5 s), always with a fresh connection, so no stale audio is played afterwards.

**Several listeners:** set **Aynı anda dinleyebilecek cihaz** in Ayarlar… to 2–4, then everyone scans the same QR code (valid for 10 minutes; phones already paired stay paired when it changes). Each phone has its own volume. One more phone than the limit gets a "busy" message.

### Android notes

- Android may stop sound when the screen turns off or Chrome goes to the background. The page keeps the screen on while playing (**Ekranı açık tut**, on by default). The Wake Lock API needs HTTPS, so on this plain-HTTP LAN page it plays a tiny silent, looping video instead, which keeps the screen on the same way a video player does. **Ekranı karart** (Dim screen) turns the page black to save the display; tap to come back.
- If the sound still stops when the screen goes off, raise the phone's screen timeout. A small Android app with a background service would be the real fix; it is not built.
- The page asks for no permissions: no microphone, no camera.
- Phone and Mac must be on the same network. Guest Wi-Fi networks often block devices from reaching each other ("client isolation"); then nothing connects.

## Latency

What adds up, roughly: capture buffer (a few ms) + encoder frame (20 ms) + Mac-side buffering (shown in the menu, normally under 25 ms, capped at 60 ms; older audio is dropped) + Wi-Fi + the browser's jitter buffer (shown in the menu and on the phone; 30–50 ms on loopback in tests) + Android's audio output (often 20–100 ms, depends on the phone and headphones; Bluetooth adds much more).

**The end-to-end figure has not been measured yet** on a real phone. The menu shows each part separately and labels what kind of number it is (calculated on the Mac, or measured by the phone's browser). To measure it, use **Gecikme testi** (Latency test) in the menu and follow [docs/TESTING.md](docs/TESTING.md#latency): a flash and a click every second, filmed with a second camera.

For lip-sync with video, the result decides whether it is good enough; a delay of more than ~80–100 ms is usually noticeable on speech.

## Security model

- Everything stays on the local network. The Mac runs a small HTTP server and WebRTC endpoint on one port (TCP and UDP, default 8765). Nothing is sent to the internet. There are no STUN/TURN servers, no analytics, no update checks.
- **Pairing.** The QR code holds a random 128-bit code in the URL **fragment** (`#t=…`). Fragments are not sent in HTTP requests, so the code is not in any server log. The page posts it once, gets an HttpOnly, SameSite=Strict session cookie, and removes it from the address bar. The code expires after 10 minutes and a new one is generated; **Yeni kod** replaces it immediately. Codes and cookies are never logged.
- Wrong codes are rate-limited (10 per minute per address, 60 per minute in total). Cookies are stored hashed; at most 16 paired sessions are remembered.
- API and WebSocket requests must come from the same origin (Origin header check); the page sends a strict Content-Security-Policy. Only the listed static files are served. Request sizes are bounded.
- One listener at a time by default. Stopping drops all listeners and forgets all sessions.
- **Plain HTTP.** Traffic between phone and Mac is not encrypted at the HTTP level (pairing, signaling). The audio itself is WebRTC, which is always encrypted (DTLS-SRTP). Someone on the same network could see the page and the signaling messages, and could try to pair while a code is valid. For a home network that is the trade-off for "no certificates, no app". Do not use it on untrusted networks.
- The audio is not recorded, written to disk or kept anywhere.

## How it works

```
Core Audio tap ─▶ IOProc (real-time) ─▶ lock-free ring ─▶ worker: resample to 48 kHz ─▶ Opus (Apple encoder)
   ─▶ unix socket ─▶ mab-transport (Go + Pion): HTTP, pairing, WebSocket signaling, WebRTC ─▶ Chrome on the phone
```

Details: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

### Why WebRTC, Pion, and a Go helper

- Android Chrome plays a WebRTC audio track with its own adaptive jitter buffer, packet-loss concealment and Opus decoder, with no app install. The alternatives were worse for live audio: HLS/DASH add seconds; MSE has no low-latency mode for this; a WebSocket + Web Audio player would need its own jitter buffer and concealment, and `AudioWorklet` needs HTTPS (a secure context), which a LAN page does not have.
- There is no maintained WebRTC stack for Swift that builds without Xcode and without a large binary (Google's libwebrtc is huge and hard to build). [Pion](https://github.com/pion/webrtc) is a complete, pure-Go WebRTC implementation, MIT licensed, widely used. Go builds a single static binary with no cgo.
- So the Mac app does audio (Swift, Apple frameworks) and the helper does networking (Go). They talk over a unix datagram socket (audio, non-blocking, drops instead of queueing) and JSON lines on stdin/stdout (control). The helper quits when the app's pipe closes, so it cannot outlive the app. Dependency versions are pinned in `go.mod`/`go.sum`.
- Opus is encoded with Apple's built-in encoder (`kAudioFormatOpus` in AudioToolbox), so no codec library is bundled.

## What was tested

Automated (`scripts/test.sh`, all passing on a Mac mini M4, macOS 26.3, Chrome 158 headless):

- Go: packet format, pairing (valid/invalid/expired/rotated code, rate limits, revoke, bounded sessions), static file allow-list and headers, Origin checks, WebSocket auth, a full WebRTC session with a Pion receiver (busy refusal, reconnect, revoke), port fallback. Run with the race detector.
- Swift: ring buffer (wrap-around, mono/planar/multichannel, overflow, discard, concurrent producer/consumer), packet format (same golden vector as Go), resampler (44.1/96/32 kHz → 48 kHz, pitch and channel separation), Opus output (stereo, 20 ms, bitrate), the encode pipeline (packet rate, sequence numbers, stale audio dropped), helper event parsing, socket directory cleanup.
- Web player: reconnect state machine and SDP stereo rewrite (node --test).
- End to end, synthetic: test tone → engine → helper → headless Chrome running the real page: pairing, playback, stereo (left-only tone stays left), pitch, keep-screen-on, reconnect after a forced drop, no growing buffer, stop. 15/15, also over the LAN address (plain HTTP, where the video fallback is used).
- End to end, real capture (`scripts/e2e-real-capture.sh`): a 1 kHz left-only tone played with `afplay` at 5% volume, captured by the signed app's Core Audio tap, received by headless Chrome: level 0.0176 RMS (expected 0.0177), 999.9 Hz, right channel silent.

By hand:

- One Android phone with Chrome on home Wi-Fi, wired headphones, YouTube playing in Chrome on the Mac: pairing by QR code, playback, sound in sync enough to watch videos.

Not tested yet:

- Whether the keep-screen-on video keeps the sound going with the screen untouched for a long time on real phones.
- More than one real phone at once (tested only with automated receivers).
- End-to-end latency in numbers (procedure in docs/TESTING.md).
- Long runs (30 min / 2 h), sleep/wake, switching output devices while streaming.
- Other phones, Intel Macs and macOS versions other than 26.3. Feedback welcome: phone model, Android/Chrome version, what worked.

## Known limits

- The phone should keep the page in front; Android may pause background audio (see Android notes).
- Plain HTTP on the LAN: see the security model above.
- macOS may show its screen/audio recording indicator in the menu bar while capturing. That is expected.
- Per-app capture follows the app's audio processes; a browser that plays through a shared helper process may need "all system sound".
- With **mute the Mac** off and the phone near the Mac, you hear both, slightly offset.
- If the Mac's output device changes, capture restarts (a short gap).
- If the Mac moves to another network (new IP address), streaming restarts with a new QR code; scan it again.
- Latency depends heavily on the phone; Bluetooth headphones add 100–300 ms.

## License

MIT, see [LICENSE](LICENSE). Third-party licenses: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Türkçe

Mac'te çalan sesi aynı Wi-Fi'deki Android telefona canlı gönderir. Görüntü Mac'te kalır, ses telefondan (örneğin kulaklıktan) çıkar. Telefona uygulama kurulmaz: Chrome'da bir sayfa açılır.

Kurulum: [Releases](https://github.com/mkilicer/mac-audio-bridge/releases/latest) sayfasından `MacAudioBridge.zip`'i indir, `MacAudioBridge.app`'i Uygulamalar'a taşı. Uygulama Apple onaylı olmadığı için ilk açılış engellenir: **Sistem Ayarları > Gizlilik ve Güvenlik**'te aşağıdaki **Yine de Aç** düğmesine bas ya da `xattr -dr com.apple.quarantine /Applications/MacAudioBridge.app` çalıştır. Apple Silicon ve macOS 14.2+ gerekir.

Kullanım: menü çubuğundaki dalga simgesine tıkla, **Başlat**'a bas. İlk seferde macOS sistem sesini kaydetme izni ister, izin ver (Sistem Ayarları > Gizlilik ve Güvenlik > Ekran ve Sistem Sesi Kaydı). QR kodu telefonla okut, Chrome'da açılan sayfada **Dinlemeye başla**'ya dokun. Telefon ve Mac aynı ağda olmalı; Chrome önde kalmalı. Sayfa çalarken telefon ekranını açık tutar; **Ekranı karart** ekranı siyaha çevirir, ses devam eder.

Birden çok kişi: **Ayarlar…**'da "Aynı anda dinleyebilecek cihaz"ı 2–4 yap, herkes aynı QR kodu okutsun. Herkes kendi kulaklığından dinler.

Her şey yerel ağda kalır: internete veri gitmez, ses kaydedilmez, hesap yok. Bağlantı kodu 10 dakikada bir yenilenir; **Cihazları ayır** tüm eşleşmeleri iptal eder.

Durum: 0.1, erken sürüm. Mac tarafı otomatik testlerle doğrulandı; bir Android telefonda kablolu kulaklıkla günlük kullanılıyor. Uçtan uca gecikme henüz sayıyla ölçülmedi, birden çok gerçek telefon aynı anda denenmedi.
