// abtool: command-line diagnostics for MacAudioBridge.
//
//   abtool apps                                   list audio processes grouped by app
//   abtool capture-check [--seconds N] [--system|--tone|--app BUNDLE_ID] [--mute]
//   abtool serve [--tone|--system|--app ID] [--left-only] [--mute] [--port P]
//                [--max-clients N] [--loopback] [--seconds N] [--transport PATH] [--web DIR]
//
// Capture from a terminal is attributed to the terminal app by macOS privacy (TCC); real
// capture checks are more reliable through the app bundle (MacAudioBridge --selftest-capture).
import AudioBridgeCore
import Foundation

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

func flag(_ name: String) -> Bool { CommandLine.arguments.contains(name) }

func json(_ obj: Any) -> String {
    guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return "{}" }
    return String(decoding: d, as: UTF8.self)
}

func sourceFromArgs(default def: SourceChoice) -> SourceChoice {
    if flag("--tone") { return .testTone }
    if flag("--system") { return .system }
    if let id = arg("--app") { return .app(bundleID: id, name: id) }
    return def
}

setvbuf(stdout, nil, _IOLBF, 0)
let command = CommandLine.arguments.dropFirst().first ?? "help"

switch command {
case "apps":
    for app in AudioProcessList.apps() {
        print("\(app.isPlaying ? "▶︎" : " ") \(app.name) [\(app.bundleID)] processes=\(app.processObjects)")
    }

case "capture-check":
    let seconds = Int(arg("--seconds") ?? "5") ?? 5
    let source = sourceFromArgs(default: .system)
    let report = CaptureProbe.run(source: source, muteLocal: flag("--mute"), seconds: seconds) { s in
        print(json(["peakDB": Double(s.peakDB), "rmsDB": Double(s.rmsDB), "ioCallbacks": s.ioCallbacks,
                    "framesPerSecond": s.framesPerSecond, "opusPackets": s.opusPackets,
                    "backlogMs": (s.backlogMs * 10).rounded() / 10, "overflowFrames": s.overflowFrames,
                    "discardedFrames": s.discardedFrames, "silentSeconds": s.silentSeconds]))
    }
    if let e = report.error {
        print(json(["error": e]))
        exit(1)
    }
    print(json(["summary": true, "format": report.format, "device": report.device,
                "measuredRate": report.measuredRate.rounded(), "opusBytes": report.opusBytes]))

case "serve":
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let transport = arg("--transport").map { URL(fileURLWithPath: $0) }
        ?? exe.deletingLastPathComponent().appendingPathComponent("mab-transport")
    let web = arg("--web").map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent("Resources/Web")
    guard FileManager.default.isExecutableFile(atPath: transport.path) else {
        FileHandle.standardError.write("mab-transport not found at \(transport.path) (use --transport)\n".data(using: .utf8)!)
        exit(2)
    }
    var cfg = EngineConfig()
    cfg.source = sourceFromArgs(default: .testTone)
    cfg.muteLocal = flag("--mute")
    cfg.port = Int(arg("--port") ?? "8765") ?? 8765
    cfg.maxClients = Int(arg("--max-clients") ?? "1") ?? 1
    cfg.loopbackICE = flag("--loopback")
    if flag("--left-only") { cfg.tonePattern = .leftOnly }
    let seconds = Int(arg("--seconds") ?? "0") ?? 0

    let engine = BridgeEngine()
    var printedURL = ""
    engine.onEvent = { ev in
        switch ev {
        case .pairing:
            let host = cfg.loopbackICE ? "127.0.0.1" : (engine.addresses.first?.ip ?? "127.0.0.1")
            let url = "http://\(host):\(engine.port)/#t=\(engine.token)"
            if url != printedURL {
                printedURL = url
                print(json(["event": "url", "url": url]))
            }
        case let .status(st):
            let peers: [[String: Any]] = st.peers.map { p in
                var d: [String: Any] = ["id": p.id, "state": p.state, "seconds": p.seconds]
                if let v = p.rttMs { d["rttMs"] = v }
                if let v = p.jitterBufferMs { d["jitterBufferMs"] = v }
                if let v = p.packetsLost { d["packetsLost"] = v }
                if let v = p.packetsReceived { d["packetsReceived"] = v }
                return d
            }
            let ps = engine.pipelineStats
            print(json(["event": "status", "peers": peers, "packetsIn": st.packetsIn, "seqGaps": st.seqGaps,
                        "encoded": ps?.packetsEncoded ?? 0, "format": engine.sourceFormat]))
        case let .portError(e), let .fatal(e):
            print(json(["event": "error", "error": e]))
        default:
            break
        }
    }
    engine.onChange = {
        if case let .failed(msg) = engine.state {
            print(json(["event": "failed", "error": msg]))
            exit(1)
        }
    }
    let web2 = web
    DispatchQueue.main.async {
        engine.start(config: cfg, transportExecutable: transport, webDirectory: web2)
    }
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let stopSources = [SIGINT, SIGTERM].map { sig -> DispatchSourceSignal in
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler { engine.stop(); exit(0) }
        s.resume()
        return s
    }
    _ = stopSources
    if seconds > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { engine.stop(); exit(0) }
    }
    dispatchMain()

default:
    print("""
    abtool apps
    abtool capture-check [--seconds N] [--system|--tone|--app BUNDLE_ID] [--mute]
    abtool serve [--tone|--system|--app ID] [--left-only] [--mute] [--port P] [--max-clients N] [--loopback] [--seconds N] [--transport PATH] [--web DIR]
    """)
}
