import AppKit
import AudioBridgeCore
import SwiftUI

@main
struct MacAudioBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuPanel()
                .environmentObject(model)
        } label: {
            Image(systemName: model.state == .running ? "waveform.circle.fill" : "waveform.circle")
                .accessibilityLabel("Mac Ses Köprüsü")
        }
        .menuBarExtraStyle(.window)

        Window("Mac Ses Köprüsü Ayarları", id: "settings") {
            SettingsView()
                .environmentObject(model)
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        SelfTest.runIfRequested()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Tears down capture, the aggregate device, the helper process and all receivers.
        MainActor.assumeIsolated { AppModel.shared.stop() }
    }
}

/// Self-test modes for verifying real capture through the signed app bundle (macOS attributes
/// audio capture permission to the app only when it is launched as an app, e.g. with `open`).
///
///   open -n MacAudioBridge.app --args --selftest-capture 10 /path/report.json [system|tone|app:BUNDLE]
///   open -n MacAudioBridge.app --args --selftest-serve 25 /path/urlfile
enum SelfTest {
    static func runIfRequested() {
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--selftest-capture"), i + 2 < a.count {
            let seconds = Int(a[i + 1]) ?? 5
            let out = URL(fileURLWithPath: a[i + 2])
            let spec = i + 3 < a.count ? a[i + 3] : "system"
            let source: SourceChoice
            if spec == "tone" {
                source = .testTone
            } else if spec.hasPrefix("app:") {
                let id = String(spec.dropFirst(4))
                source = .app(bundleID: id, name: id)
            } else {
                source = .system
            }
            DispatchQueue.global().async {
                let report = CaptureProbe.run(source: source, seconds: seconds)
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let d = try? enc.encode(report) { try? d.write(to: out) }
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
        } else if let i = a.firstIndex(of: "--selftest-serve"), i + 2 < a.count {
            serve(seconds: Int(a[i + 1]) ?? 20, urlFile: URL(fileURLWithPath: a[i + 2]))
        } else if let i = a.firstIndex(of: "--selftest-snapshot"), i + 1 < a.count {
            MainActor.assumeIsolated { snapshot(to: URL(fileURLWithPath: a[i + 1])) }
        }
    }

    /// Renders the menu panel while streaming the test tone into a PNG (for screenshots and
    /// visual checks without clicking the menu bar). Restores the saved source afterwards.
    @MainActor private static func snapshot(to out: URL) {
        let model = AppModel.shared
        let saved = model.source
        model.source = .testTone
        model.start()
        let host = NSHostingView(rootView: MenuPanel().environmentObject(model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 330, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        // Off screen: the snapshot needs a window, the user does not need to see it.
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            model.pull()
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            window.setContentSize(size)
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: out)
            }
            model.stop()
            model.source = saved
            NSApp.terminate(nil)
        }
    }

    private static func serve(seconds: Int, urlFile: URL) {
        let info = urlFile.appendingPathExtension("info")
        func write(_ s: String, to url: URL) {
            FileManager.default.createFile(atPath: url.path, contents: Data(s.utf8), attributes: [.posixPermissions: 0o600])
        }
        guard let exe = Bundle.main.url(forAuxiliaryExecutable: "mab-transport"),
              let web = Bundle.main.resourceURL?.appendingPathComponent("Web") else {
            write("state=failed note=bundle incomplete\n", to: info)
            NSApp.terminate(nil)
            return
        }
        let engine = BridgeEngine()
        var cfg = EngineConfig()
        cfg.source = .system
        cfg.port = 18900
        cfg.loopbackICE = true
        engine.onEvent = { ev in
            if case .pairing = ev {
                write("http://127.0.0.1:\(engine.port)/#t=\(engine.token)\n", to: urlFile)
            }
        }
        engine.onChange = {
            if case let .failed(msg) = engine.state {
                write("state=failed note=\(msg)\n", to: info)
            }
        }
        engine.start(config: cfg, transportExecutable: exe, webDirectory: web)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) {
            let s = engine.pipelineStats
            write("state=\(engine.state) format=\(engine.sourceFormat) rate=\(s?.inputRate ?? 0) encoded=\(s?.packetsEncoded ?? 0) callbacks=\(s?.ioCallbacks ?? 0) note=\(engine.captureNote ?? "-")\n", to: info)
            engine.stop()
            NSApp.terminate(nil)
        }
        selfTestEngine = engine
    }

    nonisolated(unsafe) private static var selfTestEngine: BridgeEngine?
}
