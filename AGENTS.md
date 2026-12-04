# Notes for coding agents

- Build: `./scripts/build.sh` (Command Line Tools only, no Xcode project). Test: `./scripts/test.sh`.
  Real capture: `./scripts/e2e-real-capture.sh` (needs the capture permission for the signed app).
- UI text is Turkish; code, identifiers, comments and docs are English.
- The Core Audio IOProc block (`CoreAudioTap.startIO`) must stay real-time safe: no allocation,
  locks, logging, Swift arrays, `print`, Objective-C messaging or I/O. It only writes into the C
  ring (`Sources/CAudioRing`).
- Never remove files with computed paths recursively. The audio socket cleanup unlinks one socket
  and `rmdir`s its directory (`SocketDirectory`). An earlier version deleted the working
  directory because of a dangling `mkdtemp` buffer; keep the test in `PacketAndEventTests`.
- Do not test by running the app binary directly from the repo with destructive flags; use the
  scripts. Capture from a terminal is attributed to the terminal by TCC and records silence.
- The packet header is shared by Swift (`AudioPacket.swift`) and Go (`ipc.go`); change both and
  the golden vector tests together.
- Never log pairing tokens or session cookies (Swift, Go, or the web page).
- No network access beyond the LAN: no STUN/TURN, analytics, update checks or CDNs. The web page
  loads only files from the allow-list in `server.go`; add new files there.
- Go dependencies are pinned in `go.mod`/`go.sum`; update `THIRD_PARTY_NOTICES.md` when they change.
- Don't claim something works on Android unless it was tried on a phone; say what was tested.
