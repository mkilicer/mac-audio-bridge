import AppKit
import AudioBridgeCore
import Combine
import ServiceManagement
import SwiftUI

/// UI-facing state. Wraps BridgeEngine and keeps the user's settings in UserDefaults.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let engine = BridgeEngine()

    @Published var source: SourceChoice { didSet { save(); engine.updateCapture(source: source, muteLocal: muteLocal) } }
    @Published var muteLocal: Bool { didSet { save(); engine.updateCapture(source: source, muteLocal: muteLocal) } }
    @Published var port: Int { didSet { save() } }
    @Published var maxClients: Int { didSet { save(); engine.setMaxClients(maxClients) } }
    @Published var preferredInterface: String { didSet { save() } }

    @Published private(set) var state: EngineState = .stopped
    @Published private(set) var apps: [AudioApp] = []
    @Published private(set) var stats = PipelineStats()
    @Published private(set) var status = TransportStatus()
    @Published private(set) var tick = Date()
    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled

    private var timer: Timer?
    private let defaults = UserDefaults.standard

    private init() {
        if let data = defaults.data(forKey: "source"), let s = try? JSONDecoder().decode(SourceChoice.self, from: data) {
            source = s
        } else {
            source = .system
        }
        muteLocal = defaults.bool(forKey: "muteLocal")
        let p = defaults.integer(forKey: "port")
        port = (1024...65000).contains(p) ? p : 8765
        let m = defaults.integer(forKey: "maxClients")
        maxClients = (1...4).contains(m) ? m : 1
        preferredInterface = defaults.string(forKey: "interface") ?? ""
        engine.onChange = { [weak self] in
            MainActor.assumeIsolated { self?.pull() }
        }
        refreshApps()
    }

    private func save() {
        if let d = try? JSONEncoder().encode(source) { defaults.set(d, forKey: "source") }
        defaults.set(muteLocal, forKey: "muteLocal")
        defaults.set(port, forKey: "port")
        defaults.set(maxClients, forKey: "maxClients")
        defaults.set(preferredInterface, forKey: "interface")
    }

    var transportExecutable: URL? { Bundle.main.url(forAuxiliaryExecutable: "mab-transport") }
    var webDirectory: URL? { Bundle.main.resourceURL?.appendingPathComponent("Web") }

    func start() {
        guard let exe = transportExecutable, let web = webDirectory else {
            state = .failed("Uygulama paketi eksik (mab-transport veya Web klasörü bulunamadı). scripts/build.sh ile yeniden oluştur.")
            return
        }
        var cfg = EngineConfig()
        cfg.source = source
        cfg.muteLocal = muteLocal
        cfg.port = port
        cfg.maxClients = maxClients
        engine.start(config: cfg, transportExecutable: exe, webDirectory: web)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pull() }
        }
        pull()
    }

    func stop() {
        engine.stop()
        timer?.invalidate()
        timer = nil
        pull()
    }

    func toggle() { engine.isActive ? stop() : start() }

    func pull() {
        let newState = engine.state
        if newState == .running, state != .running { startedAt = Date() }
        if newState != .running { startedAt = nil }
        state = newState
        status = engine.transportStatus
        stats = engine.pipelineStats ?? PipelineStats()
        tick = Date()
        if case .failed = state { timer?.invalidate(); timer = nil }
    }

    func refreshApps() { apps = AudioProcessList.apps() }

    // MARK: Connection

    var addresses: [NetworkAddress] { engine.addresses }

    var chosenAddress: NetworkAddress? {
        let a = engine.addresses
        return a.first { $0.interface == preferredInterface } ?? a.first { $0.interface.hasPrefix("en") } ?? a.first
    }

    var url: String? {
        guard state == .running, let ip = chosenAddress?.ip, !engine.token.isEmpty else { return nil }
        return "http://\(ip):\(engine.port)/#t=\(engine.token)"
    }

    /// Shown to the user without the secret part.
    var displayAddress: String? {
        guard state == .running, let ip = chosenAddress?.ip else { return nil }
        return "http://\(ip):\(engine.port)"
    }

    var tokenExpires: Date { engine.tokenExpires }
    var latencyTestURL: URL? {
        guard state == .running else { return nil }
        return URL(string: "http://127.0.0.1:\(engine.port)/latency.html")
    }

    var connectedCount: Int { status.peers.filter { $0.state == "connected" }.count }
    var captureNote: String? { engine.captureNote }
    var sourceFormat: String { engine.sourceFormat }
    var outputDeviceName: String { engine.outputDeviceName }
    var senderDropped: UInt64 { engine.senderDropped }

    /// Callbacks arrive but every sample is exactly zero: typical when capture permission is
    /// missing (macOS then delivers silence instead of an error) or nothing is playing.
    var silenceWarning: Bool {
        if case .testTone = source { return false }
        return state == .running && stats.ioCallbacks > 0 && stats.silentSeconds >= 5
    }

    var noCallbacksWarning: Bool {
        guard state == .running, captureNote == nil else { return false }
        if case .testTone = source { return false }
        return stats.ioCallbacks == 0 && Date().timeIntervalSince(startedAt ?? Date()) > 4
    }

    private var startedAt: Date?

    func copyURL() {
        guard let url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    func rotateToken() { engine.rotateToken() }
    func revokeSessions() { engine.revokeSessions() }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("MacAudioBridge: launch at login: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func openPrivacySettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy",
        ]
        for s in urls {
            if let u = URL(string: s), NSWorkspace.shared.open(u) { return }
        }
    }
}
