import AppKit
import CAudioRing
import CoreAudio
import Foundation

public enum SourceChoice: Hashable, Sendable, Codable {
    case system
    case app(bundleID: String, name: String)
    case testTone
}

public enum EngineState: Equatable, Sendable {
    case stopped
    case starting
    case running
    case failed(String)
}

public struct EngineConfig: Sendable {
    public var source: SourceChoice = .system
    public var muteLocal = false
    public var port = 8765
    public var maxClients = 1
    public var loopbackICE = false
    public var tonePattern: TestToneSource.Pattern = .leftRight
    public init() {}
}

/// Owns one streaming session: transport helper + capture + encoder. Main thread only.
/// Stop (or any failure) tears down everything: capture, tap, aggregate device, helper process,
/// sockets and all connected receivers.
public final class BridgeEngine {
    public private(set) var state: EngineState = .stopped { didSet { onChange?() } }
    public private(set) var config = EngineConfig()
    public private(set) var port = 0
    public private(set) var addresses: [NetworkAddress] = []
    public private(set) var token = ""
    public private(set) var tokenExpires = Date.distantPast
    public private(set) var transportStatus = TransportStatus()
    /// Why capture is not producing audio right now (e.g. the chosen app is not playing).
    public private(set) var captureNote: String?
    public private(set) var sourceFormat = "–"
    public private(set) var outputDeviceName = "–"
    public private(set) var captureRestarts = 0

    public var onChange: (() -> Void)?
    public var onEvent: ((TransportEvent) -> Void)?

    private var ring: OpaquePointer?
    private var source: AudioSource?
    private var pipeline: AudioPipeline?
    private var sender: AudioSocketSender?
    private var transport: TransportProcess?
    private var generation = 0
    private var listeners: [() -> Void] = []
    /// Listeners on the current tap and its clock device; replaced with every capture rebuild.
    private var captureListeners: [() -> Void] = []
    /// The chosen app's audio processes the current tap was built for.
    private var tappedProcesses: [AudioObjectID] = []
    private var launch: (executable: URL, web: URL)?
    private var restartWork: DispatchWorkItem?

    public init() {
        signal(SIGPIPE, SIG_IGN)
    }

    public var pipelineStats: PipelineStats? { pipeline?.stats }
    public var senderDropped: UInt64 { sender?.dropped ?? 0 }
    public var isActive: Bool { state == .starting || state == .running }

    public func start(config: EngineConfig, transportExecutable: URL, webDirectory: URL) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isActive else { return }
        teardown()
        self.config = config
        launch = (transportExecutable, webDirectory)
        state = .starting
        guard let r = mab_ring_create(1 << 15) else { fail(CaptureError.ringAllocation.localizedDescription); return }
        ring = r
        generation += 1
        let gen = generation
        var opts = TransportProcess.Options(executable: transportExecutable, webDirectory: webDirectory,
                                            port: config.port, maxClients: config.maxClients)
        opts.loopback = config.loopbackICE
        do {
            let t = try TransportProcess(options: opts) { [weak self] ev in
                guard let self, self.generation == gen else { return }
                self.handle(ev)
            }
            transport = t
            try t.run()
        } catch {
            fail("Ağ bileşeni başlatılamadı: \(error.localizedDescription)")
        }
    }

    public func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        teardown()
        state = .stopped
    }

    private func fail(_ message: String) {
        teardown()
        state = .failed(message)
    }

    private func teardown() {
        generation += 1
        restartWork?.cancel()
        restartWork = nil
        removeListeners()
        stopCapture()
        transport?.terminate()
        transport = nil
        sender?.close()
        sender = nil
        if let ring { mab_ring_destroy(ring) }
        ring = nil
        token = ""
        port = 0
        addresses = []
        transportStatus = TransportStatus()
        captureNote = nil
        sourceFormat = "–"
        outputDeviceName = "–"
    }

    private func handle(_ ev: TransportEvent) {
        switch ev {
        case let .listening(p, addrs):
            port = p
            addresses = addrs
            guard let transport else { return }
            do {
                sender = try AudioSocketSender(path: transport.socketPath)
            } catch {
                fail("Ses soketi açılamadı: \(error.localizedDescription)")
                return
            }
            do {
                try startCapture()
            } catch {
                fail(error.localizedDescription)
                return
            }
            installListeners()
            state = .running
        case let .addresses(addrs):
            // The Mac moved to another network: the helper's sockets are bound to the old address and
            // every phone page points at it, so start over and show a new QR code. A short Wi-Fi drop
            // (no address, or the same one again) changes nothing.
            guard isActive, let launch, !addrs.isEmpty, Set(addrs).isDisjoint(with: addresses) else { return }
            stop()
            start(config: config, transportExecutable: launch.executable, webDirectory: launch.web)
        case let .pairing(t, exp):
            token = t
            tokenExpires = exp
        case let .status(st):
            transportStatus = st
        case .portError:
            fail("Port \(config.port)–\(config.port + 9) arası dolu. Ayarlar'dan başka bir port seç.")
        case let .fatal(msg):
            fail("Ağ bileşeni hata verdi: \(msg)")
        case let .exited(code):
            if isActive { fail("Ağ bileşeni beklenmedik şekilde kapandı (kod \(code)).") }
        case .paired, .revoked, .stopped:
            break
        }
        onChange?()
        onEvent?(ev)
    }

    // MARK: Capture

    private func makeSource(ring: OpaquePointer) throws -> AudioSource? {
        switch config.source {
        case .system:
            return CoreAudioTap(ring: ring, target: .system, muteLocal: config.muteLocal)
        case let .app(bid, name):
            let ids = AudioProcessList.processObjects(forBundleID: bid)
            tappedProcesses = ids
            if ids.isEmpty {
                captureNote = CaptureError.noMatchingProcess(name).localizedDescription
                return nil // waits for the process list listener
            }
            return CoreAudioTap(ring: ring, target: .processes(ids, name: name), muteLocal: config.muteLocal)
        case .testTone:
            return TestToneSource(ring: ring, pattern: config.tonePattern)
        }
    }

    private func startCapture() throws {
        guard let ring, let sender else { return }
        captureNote = nil
        guard let src = try makeSource(ring: ring) else { return }
        try src.start()
        source = src
        sourceFormat = src.formatDescription
        if let tap = src as? CoreAudioTap {
            outputDeviceName = tap.outputDeviceName
            addListener(to: \.captureListeners, object: tap.tapID, selector: kAudioTapPropertyFormat) { [weak self] in
                self?.restartCapture(reason: "tap format")
            }
            addListener(to: \.captureListeners, object: tap.clockDeviceID, selector: kAudioDevicePropertyNominalSampleRate) { [weak self] in
                self?.restartCapture(reason: "sample rate")
            }
        } else {
            outputDeviceName = "Test sesi"
        }
        let p = AudioPipeline(ring: ring, inputRate: src.sampleRate) { data in sender.send(data) }
        try p.start()
        pipeline = p
    }

    private func stopCapture() {
        // Order matters: stop the producer (IOProc / tone thread) before the consumer, and both
        // before the ring is destroyed.
        captureListeners.forEach { $0() }
        captureListeners.removeAll()
        source?.stop()
        source = nil
        pipeline?.stop()
        pipeline = nil
    }

    /// Rebuilds the tap (e.g. after the output device or sample rate changed). Debounced.
    /// If that fails (e.g. the output device is not back yet after wake), tries again every 2 s.
    private func restartCapture(reason: String, delay: TimeInterval = 0.4) {
        restartWork?.cancel()
        let gen = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen, self.state == .running else { return }
            self.captureRestarts += 1
            self.stopCapture()
            do {
                try self.startCapture()
            } catch {
                self.stopCapture()
                self.captureNote = error.localizedDescription
                self.restartCapture(reason: "retry", delay: 2)
            }
            self.onChange?()
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: Listeners

    private func installListeners() {
        addListener(object: AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
            guard let self else { return }
            if case .testTone = self.config.source { return }
            self.restartCapture(reason: "output device")
        }
        if case let .app(bid, _) = config.source {
            addListener(object: AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyProcessObjectList) { [weak self] in
                // Fires for every process on the Mac; only the chosen app's matter (a rebuild is an audible gap).
                guard let self, Set(AudioProcessList.processObjects(forBundleID: bid)) != Set(self.tappedProcesses) else { return }
                self.restartCapture(reason: "process list")
            }
        }
        let obs = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.restartCapture(reason: "wake")
        }
        listeners.append { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
    }

    private func addListener(to list: ReferenceWritableKeyPath<BridgeEngine, [() -> Void]> = \.listeners, object: AudioObjectID, selector: AudioObjectPropertySelector, _ handler: @escaping () -> Void) {
        guard object != kAudioObjectUnknown else { return }
        var addr = CA.address(selector)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        guard AudioObjectAddPropertyListenerBlock(object, &addr, DispatchQueue.main, block) == noErr else { return }
        self[keyPath: list].append {
            var a = addr
            AudioObjectRemovePropertyListenerBlock(object, &a, DispatchQueue.main, block)
        }
    }

    private func removeListeners() {
        listeners.forEach { $0() }
        listeners.removeAll()
    }

    // MARK: Commands

    /// Changes source or local mute while running (rebuilds capture only, receivers stay connected).
    public func updateCapture(source: SourceChoice, muteLocal: Bool) {
        let sourceChanged = source != config.source
        config.source = source
        config.muteLocal = muteLocal
        guard state == .running else { return }
        if sourceChanged {
            // The process-list listener only exists in app mode.
            removeListeners()
            installListeners()
        }
        restartCapture(reason: "settings")
    }

    public func rotateToken() { transport?.send(command: "rotate") }
    public func revokeSessions() { transport?.send(command: "revoke") }
    public func setMaxClients(_ n: Int) {
        config.maxClients = n
        transport?.send(command: "maxClients", value: n)
    }
}
