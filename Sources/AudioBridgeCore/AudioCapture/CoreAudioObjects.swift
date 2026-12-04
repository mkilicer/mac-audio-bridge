import AppKit
import CoreAudio
import Foundation

/// Thin helpers over the Core Audio HAL property API.
enum CA {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func get<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> T {
        var addr = address(selector, scope)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let st = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
        guard st == noErr else { throw CaptureError.coreAudio("AudioObjectGetPropertyData '\(fourCC(selector))'", st) }
        return value
    }

    static func getString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let st = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
        guard st == noErr else { throw CaptureError.coreAudio("AudioObjectGetPropertyData '\(fourCC(selector))'", st) }
        return (value?.takeRetainedValue() as String?) ?? ""
    }

    static func getArray(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> [AudioObjectID] {
        var addr = address(selector)
        var size: UInt32 = 0
        var st = AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size)
        guard st == noErr else { throw CaptureError.coreAudio("GetPropertyDataSize '\(fourCC(selector))'", st) }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        if ids.isEmpty { return [] }
        st = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids)
        guard st == noErr else { throw CaptureError.coreAudio("GetPropertyData '\(fourCC(selector))'", st) }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    /// The device apps play to (not the alert/system device).
    static func defaultOutputDevice() throws -> AudioObjectID {
        let id: AudioObjectID = try get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                                        AudioObjectID(kAudioObjectUnknown))
        guard id != kAudioObjectUnknown else { throw CaptureError.noOutputDevice }
        return id
    }

    static func deviceUID(_ device: AudioObjectID) throws -> String {
        try getString(device, kAudioDevicePropertyDeviceUID)
    }

    /// Number of input buffers (streams) a device exposes; 0 for a plain speaker.
    static func inputBufferCount(_ device: AudioObjectID) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.filter { $0.mNumberChannels > 0 }.count
    }

    static func deviceName(_ device: AudioObjectID) -> String {
        (try? getString(device, kAudioObjectPropertyName)) ?? "?"
    }

    /// The HAL process object for a PID, or nil if that process has not touched audio.
    static func processObject(pid: pid_t) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return (st == noErr && obj != kAudioObjectUnknown) ? obj : nil
    }

    static func fourCC(_ v: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xff) }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) else { return String(v) }
        return String(bytes: bytes, encoding: .ascii) ?? String(v)
    }
}

/// An audio-producing process as the HAL sees it. Note the difference from a PID: Core Audio
/// identifies processes by AudioObjectID, and one app (Chrome) may have several helper processes.
public struct AudioProcess: Hashable, Sendable {
    public let objectID: AudioObjectID
    public let pid: pid_t
    public let bundleID: String
    public let isRunningOutput: Bool
}

/// A user-facing app that owns one or more audio processes.
public struct AudioApp: Hashable, Identifiable, Sendable {
    public var id: String { bundleID }
    public let bundleID: String
    public let name: String
    public var processObjects: [AudioObjectID]
    public var isPlaying: Bool
}

public enum AudioProcessList {
    public static func processes() -> [AudioProcess] {
        let ids = (try? CA.getArray(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)) ?? []
        return ids.compactMap { id in
            guard let pid: pid_t = try? CA.get(id, kAudioProcessPropertyPID, pid_t(0)) else { return nil }
            let bundle = (try? CA.getString(id, kAudioProcessPropertyBundleID)) ?? ""
            let running: UInt32 = (try? CA.get(id, kAudioProcessPropertyIsRunningOutput, UInt32(0))) ?? 0
            return AudioProcess(objectID: id, pid: pid, bundleID: bundle, isRunningOutput: running != 0)
        }
    }

    /// Groups audio processes under the regular app they belong to. Helper processes are matched
    /// by bundle-ID prefix (com.google.Chrome.helper -> com.google.Chrome) or by PID. Processes
    /// no regular app owns (e.g. com.apple.WebKit.GPU) are listed under their own bundle ID.
    public static func apps() -> [AudioApp] {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
        let own = Bundle.main.bundleIdentifier
        var byBundle: [String: AudioApp] = [:]
        for p in processes() {
            let owner = owningApp(for: p, among: running)
            guard let bid = owner?.bundleIdentifier ?? (p.bundleID.isEmpty ? nil : p.bundleID), bid != own else { continue }
            var app = byBundle[bid] ?? AudioApp(bundleID: bid, name: owner?.localizedName ?? bid, processObjects: [], isPlaying: false)
            app.processObjects.append(p.objectID)
            app.isPlaying = app.isPlaying || p.isRunningOutput
            byBundle[bid] = app
        }
        return byBundle.values.sorted { ($0.isPlaying ? 0 : 1, $0.name) < ($1.isPlaying ? 0 : 1, $1.name) }
    }

    public static func processObjects(forBundleID bid: String) -> [AudioObjectID] {
        apps().first { $0.bundleID == bid }?.processObjects ?? []
    }

    static func owningApp(for p: AudioProcess, among apps: [NSRunningApplication]) -> NSRunningApplication? {
        if let exact = apps.first(where: { $0.processIdentifier == p.pid }) { return exact }
        if !p.bundleID.isEmpty {
            let matches = apps.filter { p.bundleID.hasPrefix($0.bundleIdentifier! + ".") }
            if let best = matches.max(by: { $0.bundleIdentifier!.count < $1.bundleIdentifier!.count }) { return best }
        }
        return nil
    }
}
