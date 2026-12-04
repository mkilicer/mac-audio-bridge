# Third-party notices

The Mac app (Swift) uses only Apple system frameworks: Core Audio, AudioToolbox and
AVFoundation (capture, resampling and the Opus encoder), Core Image (QR code), SwiftUI,
ServiceManagement. No third-party code is linked into it.

The bundled helper `mab-transport` (Go) is compiled from these modules, pinned in
`TransportService/go.mod` / `go.sum`. The list is what `go version -m build/mab-transport` reports.

| Module | Version | License |
|---|---|---|
| github.com/pion/webrtc/v4 | v4.2.29 | MIT |
| github.com/pion/ice/v4 | v4.4.10 | MIT |
| github.com/pion/interceptor | v0.1.51 | MIT |
| github.com/pion/datachannel | v1.6.4 | MIT |
| github.com/pion/dtls/v3 | v3.1.16 | MIT |
| github.com/pion/logging | v0.2.4 | MIT |
| github.com/pion/mdns/v2 | v2.2.2 | MIT |
| github.com/pion/randutil | v0.1.0 | MIT |
| github.com/pion/rtcp | v1.2.20 | MIT |
| github.com/pion/rtp | v1.10.6 | MIT |
| github.com/pion/sctp | v1.12.1 | MIT |
| github.com/pion/sdp/v3 | v3.0.20 | MIT |
| github.com/pion/srtp/v3 | v3.1.3 | MIT |
| github.com/pion/stun/v4 | v4.0.1 | MIT |
| github.com/pion/transport/v5 | v5.1.5 | MIT |
| github.com/pion/turn/v5 | v5.1.3 | MIT |
| github.com/coder/websocket | v1.8.15 | ISC |
| github.com/google/uuid | v1.6.0 | BSD-3-Clause |
| github.com/wlynxg/anet | v0.0.5 | BSD-3-Clause |
| golang.org/x/crypto | v0.48.0 | BSD-3-Clause |
| golang.org/x/net | v0.50.0 | BSD-3-Clause |
| golang.org/x/sys | v0.41.0 | BSD-3-Clause |
| golang.org/x/time | v0.14.0 | BSD-3-Clause |

The Go standard library is BSD-3-Clause (Copyright The Go Authors).

The full license texts are in each module's source, e.g. `go mod download -json <module>@<version>`
and the `LICENSE` file in the printed `Dir`. Release zips should ship this file next to the app.

Test-only modules (testify, go-spew, go-difflib, yaml) are not compiled into the binary.
